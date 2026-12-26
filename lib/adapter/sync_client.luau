--!strict
-- Layer 4 (COLA adapter, Window): Host Sync Engine RPC 客户端与轻量 UI 镜像（`lib/adapter/sync_client.luau`）。
-- 职责：
-- 1. 生产模式下将全部扫描、卡片写回、建卡、删卡、冲突修复经 `cx.hosts:send` 委派给 2000ms Host Worker（Single Writer）；
-- 2. 维护每项目的极紧凑镜像（状态栏字段、0-parse `linked_sessions`/`card_lanes`、待自动启动任务列表），Window UI 线程永远 < 1ms；
-- 3. 监听 `KV_SYNC_STATE` 单调 `rev` 变化（捕获 Host 后台周期扫描 / 标题自愈）；
-- 4. 无 Host RPC（如纯内存 `lune` 单测）时自动回退到本地 `source_sync` 直通调用。

local cmd_ports = require("../app/cmd_ports")
local config = require("../domain/config")
local const = require("../domain/const")
local path_util = require("../domain/path_util")
local scanner = require("../app/scanner")
local source_sync = require("../app/source_sync")
local state = require("../domain/state")
local task_properties = require("../domain/task_properties")
local task_writeback = require("../domain/task_writeback")

local sync_client = {}

export type CardLaneMeta = {
	id: string,
	lane: string,
	worktree_branch: string?,
}

export type AutoStartCardHint = {
	id_key: string,
	id: string,
	lane: string,
	raw_text: string,
	clean_title: string,
	body: string,
	tags: { string },
	created: string?,
	due: string?,
	scheduled: string?,
	start_date: string?,
	auto_start: boolean?,
	auto_start_time: string?,
	model: string?,
	source_path: string,
	source_line: number,
}

export type SyncProjectSummary = {
	pid: string,
	root: string,
	name: string,
	rev: number,
	epoch: number,
	scanner_state: state.ScannerState,
	has_sync_conflicts: boolean,
	scan_incomplete: boolean,
	has_scanned: boolean,
	missing_config: boolean?,
	config_sig: string?,
	config_error: string?,
	scan_paths_error: string?,
	inbox_path_error: string?,
	last_scan_ms: number,
	linked_sessions: { [string]: string },
	card_lanes: { [string]: CardLaneMeta },
	auto_start_cards: { AutoStartCardHint },
}

export type RpcTransportFn = (
	cx: WindowCx?,
	payload: { [string]: any },
	on_reply: (answer: any?, err: string?, next_cx: WindowCx?) -> ()
) -> boolean

export type SummaryAppliedCallback = (
	proj: state.ProjectState,
	summary: SyncProjectSummary,
	cx: WindowCx?
) -> ()

local custom_transport: RpcTransportFn? = nil
local host_mode_enabled = false
local last_seen_global_rev = -1
local applied_rev_by_pid: { [string]: number } = {}
local linked_sessions_by_pid: { [string]: { [string]: string } } = {}
local card_lanes_by_pid: { [string]: { [string]: CardLaneMeta } } = {}
local auto_start_by_pid: { [string]: { AutoStartCardHint } } = {}
local available_tags_by_pid: { [string]: { string } } = {}
local last_config_sig_by_pid: { [string]: string } = {}
local on_summary_applied: SummaryAppliedCallback? = nil
local on_config_changed: SummaryAppliedCallback? = nil
local on_ensure_project_mirror: ((root: string) -> state.ProjectState?)? = nil

local HOST_RPC_UNAVAILABLE_ERR = "Host 同步引擎 RPC 未派发，已阻止回退本地直写"

function sync_client.reset()
	custom_transport = nil
	host_mode_enabled = false
	last_seen_global_rev = -1
	table.clear(applied_rev_by_pid)
	table.clear(linked_sessions_by_pid)
	table.clear(card_lanes_by_pid)
	table.clear(auto_start_by_pid)
	table.clear(available_tags_by_pid)
	table.clear(last_config_sig_by_pid)
	on_summary_applied = nil
	on_config_changed = nil
	on_ensure_project_mirror = nil
end

function sync_client.set_transport(fn: RpcTransportFn?)
	custom_transport = fn
	if fn ~= nil then
		host_mode_enabled = true
	end
end

function sync_client.set_hooks(hooks: {
	on_summary_applied: SummaryAppliedCallback?,
	on_config_changed: SummaryAppliedCallback?,
	on_ensure_project_mirror: ((root: string) -> state.ProjectState?)?,
}?)
	if hooks == nil then
		on_summary_applied = nil
		on_config_changed = nil
		on_ensure_project_mirror = nil
		return
	end
	if hooks.on_summary_applied ~= nil then
		on_summary_applied = hooks.on_summary_applied
	end
	if hooks.on_config_changed ~= nil then
		on_config_changed = hooks.on_config_changed
	end
	if hooks.on_ensure_project_mirror ~= nil then
		on_ensure_project_mirror = hooks.on_ensure_project_mirror
	end
end

local function has_native_host_send(cx: WindowCx?): boolean
	if cx == nil then
		return false
	end
	local ok, send_fn = pcall(function()
		local hosts = (cx :: any).hosts
		return if hosts ~= nil then hosts.send else nil
	end)
	return ok and type(send_fn) == "function"
end

local function is_awaitable(obj: any): boolean
	if obj == nil then
		return false
	end
	local ok, next_fn = pcall(function()
		return obj.next
	end)
	return ok and type(next_fn) == "function"
end

function sync_client.is_host_engine_active(_cx: WindowCx?): boolean
	return custom_transport ~= nil or host_mode_enabled
end

local function send_native_host_rpc(
	cx: WindowCx?,
	payload: { [string]: any },
	on_reply: (answer: any?, err: string?, next_cx: WindowCx?) -> ()
): boolean
	if not has_native_host_send(cx) then
		return false
	end
	local hosts = (cx :: any).hosts
	local ok_s, awaitable = pcall(function()
		return hosts:send("local", payload, { timeout_ms = const.SYNC_RPC_TIMEOUT_MS })
	end)
	if ok_s and is_awaitable(awaitable) then
		awaitable:next(function(answer: any, err: string?, next_cx: WindowCx?)
			on_reply(answer, err, next_cx or cx)
		end)
		return true
	end
	return false
end

local function send_rpc(
	cx: WindowCx?,
	op: string,
	body: { [string]: any },
	on_reply: (answer: any?, err: string?, next_cx: WindowCx?) -> ()
): boolean
	local payload: { [string]: any } = {
		kind = const.SYNC_ENGINE_KIND,
		op = op,
	}
	for k, v in pairs(body) do
		payload[k] = v
	end

	if custom_transport ~= nil then
		return custom_transport(cx, payload, on_reply)
	end

	if host_mode_enabled then
		return send_native_host_rpc(cx, payload, on_reply)
	end

	return false
end

-- ============================================================================
-- 轻量镜像同步（0 读盘、0 全量解析）
-- ============================================================================

local function hint_to_source_task(hint: AutoStartCardHint): task_writeback.SourceTask
	local cb = const.LANE_TO_CHECKBOX[hint.lane] or " "
	local props = task_properties.parse_properties(hint.raw_text, cb)
	return {
		path = hint.source_path or "",
		line = hint.source_line or 0,
		end_line = hint.source_line or 0,
		task_indent = 0,
		lead_prefix = "",
		prefix_before_checkbox = "- ",
		checkbox = cb,
		raw_text = hint.raw_text,
		clean_title = if hint.clean_title ~= "" then hint.clean_title else props.clean_title,
		original_task_line = "- [" .. cb .. "] " .. hint.raw_text,
		body = hint.body or "",
		body_prefix = nil,
		has_callout = false,
		lane = hint.lane,
		importable = true,
		id_status = "valid",
		id = hint.id,
		id_key = hint.id_key:lower(),
		invalid_id = nil,
		created = hint.created or props.created,
		due = hint.due or props.due,
		completed = props.completion,
		priority = props.priority,
		start_date = hint.start_date or props.start_date,
		scheduled = hint.scheduled or props.scheduled,
		depends_on = props.depends_on,
		recurrence = props.recurrence,
		on_completion = props.on_completion,
		cancelled_date = props.cancelled_date,
		auto_start = (hint.auto_start == true or props.auto_start == true),
		auto_start_time = hint.auto_start_time or props.auto_start_time,
		model = hint.model or props.model,
		tags = if type(hint.tags) == "table" and #hint.tags > 0 then hint.tags else props.tags,
	}
end

function sync_client.apply_summary(summary: SyncProjectSummary?, cx: WindowCx?): state.ProjectState?
	if type(summary) ~= "table" or type(summary.pid) ~= "string" or summary.pid == "" then
		return nil
	end
	local pid = summary.pid
	local prev_rev = applied_rev_by_pid[pid] or -1
	local incoming_rev = tonumber(summary.rev) or 0

	local proj = state.projects_by_pid[pid]
	if proj == nil and type(summary.root) == "string" and summary.root ~= "" then
		proj = state.projects_by_root[path_util.normalize(summary.root)]
		if proj == nil and on_ensure_project_mirror ~= nil then
			proj = on_ensure_project_mirror(summary.root)
		end
	end
	if proj == nil then
		return nil
	end

	local scanner_changed = summary.scanner_state ~= nil and proj.scanner_state ~= summary.scanner_state
	if incoming_rev < prev_rev then
		return proj
	end

	local rev_advanced = incoming_rev > prev_rev
	applied_rev_by_pid[pid] = incoming_rev
	if rev_advanced then
		table.clear(proj.src_map)
		available_tags_by_pid[pid] = nil
	end

	local prev_config_sig = last_config_sig_by_pid[pid]
	local next_config_sig = summary.config_sig
	local config_meta_changed = (summary.config_error ~= proj.cfg.config_error)
		or (summary.scan_paths_error ~= proj.cfg.scan_paths_error)
		or (summary.inbox_path_error ~= proj.cfg.inbox_path_error)
		or (summary.missing_config == true and proj.cfg.config_error == nil)
	local config_sig_changed = type(next_config_sig) == "string"
		and next_config_sig ~= ""
		and next_config_sig ~= prev_config_sig
	local config_changed = config_sig_changed
		or config_meta_changed
		or (rev_advanced and prev_rev >= 0 and (type(next_config_sig) ~= "string" or next_config_sig == ""))
	if type(next_config_sig) == "string" and next_config_sig ~= "" then
		last_config_sig_by_pid[pid] = next_config_sig
	end

	if summary.scanner_state ~= nil then
		state.set_scanner_state(proj, summary.scanner_state)
	end
	if type(summary.epoch) == "number" and summary.epoch > proj.epoch then
		proj.epoch = summary.epoch
	end
	if type(summary.has_sync_conflicts) == "boolean" then
		proj.has_sync_conflicts = summary.has_sync_conflicts
	end
	if type(summary.scan_incomplete) == "boolean" then
		proj.scan_incomplete = summary.scan_incomplete
	end
	if type(summary.has_scanned) == "boolean" then
		proj.has_scanned = summary.has_scanned
	end
	if type(summary.last_scan_ms) == "number" and summary.last_scan_ms > proj.last_scan_ms then
		proj.last_scan_ms = summary.last_scan_ms
	end

	if type(summary.linked_sessions) == "table" then
		linked_sessions_by_pid[pid] = summary.linked_sessions
	end
	if type(summary.card_lanes) == "table" then
		card_lanes_by_pid[pid] = summary.card_lanes
		proj.card_lanes = summary.card_lanes
	end
	if type(summary.auto_start_cards) == "table" then
		auto_start_by_pid[pid] = summary.auto_start_cards
		for _, hint in ipairs(summary.auto_start_cards) do
			if type(hint) == "table" and type(hint.id_key) == "string" and hint.id_key ~= "" then
				local id_k = hint.id_key:lower()
				if proj.src_map[id_k] == nil or rev_advanced then
					proj.src_map[id_k] = hint_to_source_task(hint)
				end
			end
		end
	end

	if config_changed and on_config_changed ~= nil then
		on_config_changed(proj, summary, cx)
	end
	if (rev_advanced or scanner_changed) and on_summary_applied ~= nil then
		on_summary_applied(proj, summary, cx)
	end

	return proj
end

local function cache_card_detail(
	proj: state.ProjectState,
	src_task: task_writeback.SourceTask?,
	available_tags: { string }?
)
	if src_task ~= nil and src_task.id_key ~= nil and src_task.id_key ~= "" then
		proj.src_map[src_task.id_key:lower()] = src_task
	end
	if type(available_tags) == "table" then
		available_tags_by_pid[proj.cfg.pid] = available_tags
	end
end

function sync_client.get_cached_available_tags(proj: state.ProjectState): { string }?
	return available_tags_by_pid[proj.cfg.pid]
end

-- 0-Parse 会话链接查询：优先命中 Host 推送的轻量 `linked_sessions_by_pid`。
function sync_client.collect_linked_session_ids(
	proj: state.ProjectState,
	extra_links: { { session_id: string } }?,
	exclude_id_key: string?
): ({ [string]: boolean }, { [string]: string })
	local cached_owners = linked_sessions_by_pid[proj.cfg.pid]
	if cached_owners ~= nil then
		local excluded: { [string]: boolean } = {}
		local owners: { [string]: string } = {}
		local skip_key = if exclude_id_key and exclude_id_key ~= "" then exclude_id_key:lower() else nil
		for sid_l, owner_id in pairs(cached_owners) do
			if skip_key == nil or owner_id:lower() ~= skip_key then
				excluded[sid_l] = true
				owners[sid_l] = owner_id
			end
		end
		if extra_links ~= nil then
			for _, link in ipairs(extra_links) do
				if type(link.session_id) == "string" and link.session_id ~= "" then
					excluded[link.session_id:lower()] = true
				end
			end
		end
		return excluded, owners
	end
	return source_sync.collect_linked_session_ids(proj, extra_links, exclude_id_key)
end

function sync_client.lookup_card_lane(proj: state.ProjectState, id_key: string): string?
	local nk = id_key:lower()
	local lanes_map = card_lanes_by_pid[proj.cfg.pid]
	if lanes_map ~= nil and lanes_map[nk] ~= nil then
		return lanes_map[nk].lane
	end
	local st = proj.src_map[nk]
	if st ~= nil then
		return st.lane
	end
	return nil
end

function sync_client.get_auto_start_cards(proj: state.ProjectState): { AutoStartCardHint }?
	return auto_start_by_pid[proj.cfg.pid]
end

-- ============================================================================
-- KV 增量拉取与启动握手
-- ============================================================================

function sync_client.poll_kv_updates(cx: WindowCx?): boolean
	local snap = cmd_ports.fs().kv_get(const.KV_SYNC_STATE)
	if type(snap) ~= "table" or type(snap.projects) ~= "table" then
		return false
	end
	local rev = tonumber(snap.rev) or 0
	if rev <= last_seen_global_rev then
		return false
	end
	last_seen_global_rev = rev
	local any_applied = false
	for _, summary in pairs(snap.projects) do
		if type(summary) == "table" then
			local proj = sync_client.apply_summary(summary :: SyncProjectSummary, cx)
			if proj ~= nil then
				any_applied = true
			end
		end
	end
	return any_applied
end

function sync_client.bootstrap_from_host(
	cx: WindowCx?,
	on_done: ((ok: boolean, next_cx: WindowCx?) -> ())?
)
	local payload: { [string]: any } = {
		kind = const.SYNC_ENGINE_KIND,
		op = "get_snapshot",
	}
	local function handle_reply(answer: any?, err: string?, next_cx: WindowCx?)
		if err == nil and type(answer) == "table" and answer.ok == true then
			host_mode_enabled = true
			if type(answer.rev) == "number" and answer.rev > last_seen_global_rev then
				last_seen_global_rev = answer.rev
			end
			if type(answer.projects) == "table" then
				for _, summary in pairs(answer.projects) do
					if type(summary) == "table" then
						sync_client.apply_summary(summary :: SyncProjectSummary, next_cx)
					end
				end
			end
			if on_done then
				on_done(true, next_cx)
			end
			return
		end
		if custom_transport == nil then
			host_mode_enabled = false
		end
		if on_done then
			on_done(false, next_cx)
		end
	end

	local dispatched = false
	if custom_transport ~= nil then
		host_mode_enabled = true
		dispatched = custom_transport(cx, payload, handle_reply)
	elseif send_native_host_rpc(cx, payload, handle_reply) then
		host_mode_enabled = true
		dispatched = true
	end

	if not dispatched and on_done then
		on_done(false, cx)
	end
end

function sync_client.register_project(
	root: string,
	cx: WindowCx?,
	on_done: ((ok: boolean, summary: SyncProjectSummary?, err: string?, next_cx: WindowCx?) -> ())?
)
	local dispatched = send_rpc(cx, "register_project", { root = root }, function(answer, err, next_cx)
		if err ~= nil then
			if on_done then
				on_done(false, nil, err, next_cx)
			end
			return
		end
		if type(answer) == "table" and answer.ok == true then
			if type(answer.summary) == "table" then
				sync_client.apply_summary(answer.summary :: SyncProjectSummary, next_cx)
			end
			if on_done then
				on_done(true, answer.summary, nil, next_cx)
			end
			return
		end
		local err_msg = if type(answer) == "table" and answer.err then tostring(answer.err) else "register_project failed"
		if on_done then
			on_done(false, nil, err_msg, next_cx)
		end
	end)
	if not dispatched and on_done then
		on_done(false, nil, nil, cx)
	end
end

-- ============================================================================
-- 全量同步与直写 RPC（带无 Host 单测回退）
-- ============================================================================

function sync_client.sync_now(
	proj: state.ProjectState,
	cx: WindowCx?,
	on_done: (res: source_sync.ScanCommitResult, done_cx: WindowCx?) -> ()
)
	local dispatched = send_rpc(cx, "sync_now", {
		pid = proj.cfg.pid,
		root = proj.cfg.root,
	}, function(answer, err, next_cx)
		if err ~= nil or type(answer) ~= "table" or answer.ok ~= true then
			if type(answer) == "table" and type(answer.summary) == "table" then
				sync_client.apply_summary(answer.summary :: SyncProjectSummary, next_cx)
			end
			state.set_scanner_state(proj, "Idle")
			local err_msg = err or (if type(answer) == "table" and answer.err then tostring(answer.err) else "sync_now failed")
			on_done({
				source_files_updated = 0,
				errors = { err_msg },
				src_map = proj.src_map,
				conflicts = {},
				invalidated = false,
				scan_incomplete = false,
			}, next_cx)
			return
		end

		if type(answer.summary) == "table" then
			sync_client.apply_summary(answer.summary :: SyncProjectSummary, next_cx)
		end

		local src_map_proxy: { [string]: any } = proj.src_map
		local count = tonumber(answer.source_count) or 0
		if count > 0 and next(proj.src_map) == nil then
			local placeholder: { [string]: any } = {}
			for i = 1, count do
				placeholder["__host_" .. tostring(i)] = true
			end
			src_map_proxy = placeholder
		end

		on_done({
			source_files_updated = tonumber(answer.source_files_updated) or 0,
			errors = if type(answer.errors) == "table" then answer.errors else {},
			src_map = src_map_proxy,
			conflicts = if type(answer.conflicts) == "table" then answer.conflicts else {},
			invalidated = false,
			scan_incomplete = answer.scan_incomplete == true,
		}, next_cx)
	end)

	if not dispatched then
		if sync_client.is_host_engine_active(cx) then
			state.set_scanner_state(proj, "Idle")
			on_done({
				source_files_updated = 0,
				errors = { HOST_RPC_UNAVAILABLE_ERR },
				src_map = proj.src_map,
				conflicts = {},
				invalidated = false,
				scan_incomplete = false,
			}, cx)
			return
		end
		scanner.run(proj, cx, on_done)
	end
end

function sync_client.mutate_card(
	proj: state.ProjectState,
	id_key: string,
	patch: source_sync.CardMutationPatch,
	cx: WindowCx?,
	on_done: ((ok: boolean, err: string?, next_cx: WindowCx?) -> ())?
)
	local dispatched = send_rpc(cx, "mutate_card", {
		pid = proj.cfg.pid,
		root = proj.cfg.root,
		id_key = id_key,
		patch = patch,
	}, function(answer, err, next_cx)
		if err ~= nil or type(answer) ~= "table" then
			if on_done then
				on_done(false, err or "mutate_card RPC failed", next_cx)
			end
			return
		end
		if type(answer.summary) == "table" then
			sync_client.apply_summary(answer.summary :: SyncProjectSummary, next_cx)
		end
		if answer.ok == true then
			cache_card_detail(proj, answer.src_task, nil)
		end
		if on_done then
			on_done(answer.ok == true, answer.err, next_cx)
		end
	end)

	if not dispatched then
		if sync_client.is_host_engine_active(cx) then
			if on_done then
				on_done(false, HOST_RPC_UNAVAILABLE_ERR, cx)
			end
			return
		end
		local ok_m, err_m = source_sync.mutate_card(proj, id_key, patch, cx)
		if on_done then
			on_done(ok_m, err_m, cx)
		end
	end
end

function sync_client.batch_mutate_cards(
	proj: state.ProjectState,
	updates: { source_sync.BatchCardMutation },
	cx: WindowCx?,
	on_done: (ok: boolean, err: string?, applied_ids: { string }, next_cx: WindowCx?) -> ()
)
	local dispatched = send_rpc(cx, "batch_mutate_cards", {
		pid = proj.cfg.pid,
		root = proj.cfg.root,
		updates = updates,
	}, function(answer, err, next_cx)
		if err ~= nil or type(answer) ~= "table" then
			on_done(false, err or "batch_mutate_cards RPC failed", {}, next_cx)
			return
		end
		if type(answer.summary) == "table" then
			sync_client.apply_summary(answer.summary :: SyncProjectSummary, next_cx)
		end
		if type(answer.tasks) == "table" then
			for _, st in pairs(answer.tasks) do
				cache_card_detail(proj, st, nil)
			end
		end
		local applied = if type(answer.applied_ids) == "table" then answer.applied_ids else {}
		on_done(answer.ok == true, answer.err, applied, next_cx)
	end)

	if not dispatched then
		if sync_client.is_host_engine_active(cx) then
			on_done(false, HOST_RPC_UNAVAILABLE_ERR, {}, cx)
			return
		end
		local ok_b, err_b, applied_ids = source_sync.batch_mutate_cards(proj, updates, cx)
		on_done(ok_b, err_b, applied_ids, cx)
	end
end

function sync_client.create_card(
	proj: state.ProjectState,
	spec: source_sync.CreateCardSpec,
	cx: WindowCx?,
	on_done: (
		ok: boolean,
		err: string?,
		new_card: task_writeback.SourceTask?,
		evicted: boolean?,
		next_cx: WindowCx?
	) -> ()
)
	local dispatched = send_rpc(cx, "create_card", {
		pid = proj.cfg.pid,
		root = proj.cfg.root,
		spec = spec,
	}, function(answer, err, next_cx)
		if err ~= nil or type(answer) ~= "table" then
			on_done(false, err or "create_card RPC failed", nil, false, next_cx)
			return
		end
		if type(answer.summary) == "table" then
			sync_client.apply_summary(answer.summary :: SyncProjectSummary, next_cx)
		end
		if answer.ok == true and answer.src_task ~= nil then
			cache_card_detail(proj, answer.src_task, nil)
		end
		on_done(answer.ok == true, answer.err, answer.src_task, answer.evicted == true, next_cx)
	end)

	if not dispatched then
		if sync_client.is_host_engine_active(cx) then
			on_done(false, HOST_RPC_UNAVAILABLE_ERR, nil, false, cx)
			return
		end
		local ok_c, err_c, new_card, evicted = source_sync.create_card(proj, spec, cx)
		on_done(ok_c, err_c, new_card, evicted, cx)
	end
end

function sync_client.list_linkable_tasks(
	proj: state.ProjectState,
	base_cwd: string?,
	cx: WindowCx?,
	on_done: (res: cmd_ports.ListLinkableTasksResult, next_cx: WindowCx?) -> ()
)
	local dispatched = send_rpc(cx, "list_linkable_tasks", {
		pid = proj.cfg.pid,
		root = proj.cfg.root,
		base_cwd = base_cwd,
	}, function(answer, err, next_cx)
		if err ~= nil or type(answer) ~= "table" or answer.ok ~= true then
			on_done({
				ok = false,
				tasks = {},
				has_scanned = proj.has_scanned == true,
				can_scan = config.can_scan(proj.cfg),
				scan_paths_error = proj.cfg.scan_paths_error,
				config_error = proj.cfg.config_error,
				err = err or (if type(answer) == "table" and answer.err then tostring(answer.err) else "list_linkable_tasks RPC failed"),
			}, next_cx)
			return
		end
		on_done({
			ok = true,
			tasks = if type(answer.tasks) == "table" then answer.tasks else {},
			has_scanned = answer.has_scanned == true,
			can_scan = answer.can_scan ~= false,
			scan_paths_error = if type(answer.scan_paths_error) == "string" then answer.scan_paths_error else nil,
			config_error = if type(answer.config_error) == "string" then answer.config_error else nil,
			err = nil,
		}, next_cx)
	end)

	if not dispatched then
		if sync_client.is_host_engine_active(cx) then
			on_done({
				ok = false,
				tasks = {},
				has_scanned = proj.has_scanned == true,
				can_scan = config.can_scan(proj.cfg),
				scan_paths_error = proj.cfg.scan_paths_error,
				config_error = proj.cfg.config_error,
				err = HOST_RPC_UNAVAILABLE_ERR,
			}, cx)
			return
		end
		local can_scan = config.can_scan(proj.cfg)
		local tasks = if can_scan then source_sync.list_linkable_tasks(proj, base_cwd) else {}
		on_done({
			ok = true,
			tasks = tasks,
			has_scanned = proj.has_scanned == true,
			can_scan = can_scan,
			scan_paths_error = proj.cfg.scan_paths_error,
			config_error = proj.cfg.config_error,
			err = nil,
		}, cx)
	end
end

function sync_client.get_card_detail(
	proj: state.ProjectState,
	id_key: string,
	cx: WindowCx?,
	on_done: (src_task: task_writeback.SourceTask?, next_cx: WindowCx?, ok: boolean?) -> ()
)
	local pid = proj.cfg.pid
	local norm_key = id_key:lower()
	local dispatched = send_rpc(cx, "get_card_detail", {
		pid = pid,
		root = proj.cfg.root,
		id_key = id_key,
		known_rev = applied_rev_by_pid[pid],
		need_tags = (available_tags_by_pid[pid] == nil),
	}, function(answer, err, next_cx)
		if err == nil and type(answer) == "table" and answer.ok == true then
			if type(answer.summary) == "table" then
				sync_client.apply_summary(answer.summary :: SyncProjectSummary, next_cx)
			end
			if answer.src_task ~= nil then
				cache_card_detail(proj, answer.src_task, answer.available_tags)
				on_done(answer.src_task, next_cx, true)
			else
				proj.src_map[norm_key] = nil
				if type(answer.available_tags) == "table" then
					available_tags_by_pid[pid] = answer.available_tags
				end
				on_done(nil, next_cx, true)
			end
			return
		end
		on_done(nil, next_cx, false)
	end)

	if not dispatched then
		if sync_client.is_host_engine_active(cx) then
			on_done(nil, cx, false)
			return
		end
		on_done(proj.src_map[norm_key], cx, true)
	end
end

export type DeleteCardResult = source_sync.DeleteCardResult

function sync_client.delete_card(
	proj: state.ProjectState,
	id_key: string,
	cx: WindowCx?,
	on_done: (res: DeleteCardResult, next_cx: WindowCx?) -> ()
)
	local norm_key = id_key:lower()
	local dispatched = send_rpc(cx, "delete_card", {
		pid = proj.cfg.pid,
		root = proj.cfg.root,
		id_key = norm_key,
	}, function(answer, err, next_cx)
		if err ~= nil or type(answer) ~= "table" then
			on_done({ ok = false, err = err or "delete_card RPC failed" }, next_cx)
			return
		end
		if type(answer.summary) == "table" then
			sync_client.apply_summary(answer.summary :: SyncProjectSummary, next_cx)
		end
		if answer.ok == true then
			proj.src_map[norm_key] = nil
		end
		on_done({
			ok = answer.ok == true,
			not_found = answer.not_found == true,
			duplicate_blocked = answer.duplicate_blocked == true,
			err = answer.err,
			task_label = answer.task_label,
			card_title = answer.card_title,
		}, next_cx)
	end)

	if not dispatched then
		if sync_client.is_host_engine_active(cx) then
			on_done({ ok = false, err = HOST_RPC_UNAVAILABLE_ERR }, cx)
			return
		end
		local res = source_sync.delete_card(proj, norm_key, cx)
		on_done(res, cx)
	end
end

export type CompleteCardOptions = source_sync.CompleteCardOptions
export type CompleteCardResult = source_sync.CompleteCardResult

function sync_client.complete_card(
	proj: state.ProjectState,
	id_key: string,
	opts: CompleteCardOptions?,
	cx: WindowCx?,
	on_done: ((res: CompleteCardResult, next_cx: WindowCx?) -> ())?
)
	local norm_key = id_key:lower()
	local dispatched = send_rpc(cx, "complete_card", {
		pid = proj.cfg.pid,
		root = proj.cfg.root,
		id_key = norm_key,
		opts = opts,
	}, function(answer, err, next_cx)
		if err ~= nil or type(answer) ~= "table" then
			if on_done then
				on_done({ ok = false, err = err or "complete_card RPC failed" }, next_cx)
			end
			return
		end
		if type(answer.summary) == "table" then
			sync_client.apply_summary(answer.summary :: SyncProjectSummary, next_cx)
		end
		if answer.ok == true then
			if answer.deleted == true then
				proj.src_map[norm_key] = nil
			elseif type(answer.completed_card) == "table" then
				proj.src_map[norm_key] = answer.completed_card
			end
			if type(answer.next_card) == "table" and type(answer.next_card.id_key) == "string" then
				proj.src_map[answer.next_card.id_key:lower()] = answer.next_card
			end
		end
		if on_done then
			on_done({
				ok = answer.ok == true,
				deleted = answer.deleted == true,
				not_found = answer.not_found == true,
				duplicate_blocked = answer.duplicate_blocked == true,
				task_label = answer.task_label,
				card_title = answer.card_title,
				completed_card = answer.completed_card,
				next_card = answer.next_card,
				recurrence_warning = answer.recurrence_warning,
				err = answer.err,
			}, next_cx)
		end
	end)

	if not dispatched then
		if sync_client.is_host_engine_active(cx) then
			if on_done then
				on_done({ ok = false, err = HOST_RPC_UNAVAILABLE_ERR }, cx)
			end
			return
		end
		local res = source_sync.complete_card(proj, norm_key, opts, cx)
		if on_done then
			on_done(res, cx)
		end
	end
end

function sync_client.resolve_conflicts(
	proj: state.ProjectState,
	conflicts: { source_sync.DuplicateConflict },
	cx: WindowCx?,
	on_done: (res: source_sync.ConflictResolutionResult, next_cx: WindowCx?) -> ()
)
	local dispatched = send_rpc(cx, "resolve_conflicts", {
		pid = proj.cfg.pid,
		root = proj.cfg.root,
		conflicts = conflicts,
	}, function(answer, err, next_cx)
		if err ~= nil or type(answer) ~= "table" or type(answer.fix_res) ~= "table" then
			on_done({
				merged_deleted = 0,
				source_reassigned = 0,
				session_links_stripped = 0,
				skipped = 0,
				errors = { err or "resolve_conflicts RPC failed" },
			}, next_cx)
			return
		end
		if type(answer.summary) == "table" then
			sync_client.apply_summary(answer.summary :: SyncProjectSummary, next_cx)
		end
		on_done(answer.fix_res :: source_sync.ConflictResolutionResult, next_cx)
	end)

	if not dispatched then
		if sync_client.is_host_engine_active(cx) then
			on_done({
				merged_deleted = 0,
				source_reassigned = 0,
				session_links_stripped = 0,
				skipped = 0,
				errors = { HOST_RPC_UNAVAILABLE_ERR },
			}, cx)
			return
		end
		source_sync.resolve_duplicate_conflicts_async(proj, conflicts, cx, on_done)
	end
end

return sync_client
