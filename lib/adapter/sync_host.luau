--!strict
-- Layer 4 (COLA adapter, Host-only): Host 侧单一事实源直写同步引擎守护服务（`lib/adapter/sync_host.luau`）。
-- 运行在 Tern Host Worker 独立线程（2000ms 预算、全局单实例），作为 Markdown 源文档的唯一写者与内存权威：
-- - 后台驱动 SM04 周期目录扫描与 SM05 无标题会话链接自愈（彻底移除 TASKS.md、Ledger 与 SM08 watcher）；
-- - 向同 VM 内的看板 Block（`board_host`）直接暴露零序列化内存快照、变更订阅回调与纯数据直写入口；
-- - 响应 Window 侧 `cx.hosts:send` 发来的 `kind = "sync_engine"` RPC，并将紧凑 `SyncProjectSummary` 发布至 `KV_SYNC_STATE`。

local cmd_ports = require("../app/cmd_ports")
local config = require("../domain/config")
local const = require("../domain/const")
local id_allocator = require("../domain/id_allocator")
local path_util = require("../domain/path_util")
local scanner = require("../app/scanner")
local source_sync = require("../app/source_sync")
local state = require("../domain/state")
local task_body = require("../domain/task_body")
local task_writeback = require("../domain/task_writeback")
local text = require("../domain/text")

local sync_host = {}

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

export type InVmTasksSnapshot = {
	pid: string,
	root: string,
	name: string,
	rev: number,
	epoch: number,
	missing_config: boolean,
	config_error: string?,
	scan_paths_error: string?,
	inbox_path_error: string?,
	default_tag_conflict_warning: string?,
	has_scanned: boolean,
	is_syncing: boolean,
	scan_incomplete: boolean,
	has_sync_conflicts: boolean,
	src_map: { [string]: task_writeback.SourceTask },
	duplicate_keys: { [string]: boolean },
	available_tags: { string },
}

export type SyncHostPorts = {
	home: () -> string,
	data_dir: () -> string,
	projects_registry_path: () -> string,
	create_id_allocator_storage: () -> id_allocator.IdAllocatorStoragePort,
	read_text: (path: string, max_bytes: number?) -> (string?, string?),
	write_text: (path: string, content: string) -> (boolean, string?),
	write_markdown: (path: string, content: string) -> (boolean, string?),
	file_exists: (path: string) -> boolean,
	is_existing_dir: ((path: string) -> boolean)?,
	fs_list: (path: string) -> { string },
	fs_read: (path: string, max_bytes: number?) -> string,
	kv_set: (key: string, val: any) -> (),
	case_insensitive_fs: boolean?,
	process_run: cmd_ports.ProcessRunFn,
	json_decode: (raw: string) -> any,
	json_encode_array: (arr: { string }) -> string,
	timer: (ms: number, fn: () -> ()) -> (),
	now_ms: () -> number,
	today: (() -> string)?,
	warn: (msg: string) -> (),
	resolve_jsonl_paths_batch: (
		cwd: string,
		home: string,
		requests: { cmd_ports.ResolveJsonlRequest },
		fs_list: (string) -> { string },
		known_worktrees: { any }?
	) -> { cmd_ports.ResolvedJsonlResult },
	list_repo_worktrees: ((
		repo_root: string?,
		fs_list: (string) -> { string },
		fs_read: (string, number?) -> string,
		fs_exists: ((string) -> boolean)?
	) -> { any })?,
	read_first_line_titles_batch: (
		paths_list: { string },
		proc_run: cmd_ports.ProcessRunFn?,
		fs_read: (string, number?) -> string,
		json_decode: (string) -> any,
		cx: any?,
		cb: (titles: { [string]: string }, next_cx: any?) -> ()
	) -> (),
}

export type TasksListener = (pid: string) -> ()

type ProjectConfigFault = {
	missing: boolean,
	err: string,
}

local ports: SyncHostPorts? = nil
local loop_gen = 0
local loops_started = false
local global_rev = 0
local project_revs: { [string]: number } = {}
local project_config_faults: { [string]: ProjectConfigFault } = {}
local task_listeners: { [TasksListener]: boolean } = {}

local function get_ports(): SyncHostPorts
	if ports == nil then
		error("sync_host: ports not configured; call sync_host.set_ports()")
	end
	return ports
end

local function current_today(): string
	local p = get_ports()
	if p.today ~= nil then
		return p.today()
	end
	return os.date("%Y-%m-%d")
end

local function notify_task_listeners(pid: string)
	for listener, _ in pairs(task_listeners) do
		pcall(listener, pid)
	end
end

function sync_host.subscribe_tasks(listener: TasksListener)
	task_listeners[listener] = true
end

function sync_host.unsubscribe_tasks(listener: TasksListener)
	task_listeners[listener] = nil
end

local function bump_project_rev(pid: string): number
	global_rev += 1
	project_revs[pid] = global_rev
	return global_rev
end

local function install_host_runtimes(p: SyncHostPorts)
	id_allocator.set_storage(p.create_id_allocator_storage())

	local is_dir_fn = p.is_existing_dir or function(dir_path: string): boolean
		local ok_l, entries = pcall(p.fs_list, dir_path)
		return ok_l and type(entries) == "table"
	end

	source_sync.set_runtime({
		now_ms = p.now_ms,
		timer = function(ms: number, fn: (cx: WindowCx?) -> ())
			p.timer(ms, function()
				fn(nil)
			end)
		end,
		warn = p.warn,
		file_exists = p.file_exists,
		is_existing_dir = is_dir_fn,
		read_file = function(path: string, max_bytes: number?): (string?, string?)
			return p.read_text(path, max_bytes or const.MAX_FILE_BYTES)
		end,
		write_markdown = function(path: string, content: string): (boolean, string?)
			return p.write_markdown(path, content)
		end,
	})

	scanner.set_runtime({
		now_ms = p.now_ms,
		timer = function(ms: number, fn: (cx: any?) -> ())
			p.timer(ms, function()
				fn(nil)
			end)
		end,
		fs_exists = p.file_exists,
		fs_list = p.fs_list,
		read_file = function(path: string, max_bytes: number?): (string?, string?)
			return p.read_text(path, max_bytes or const.MAX_FILE_BYTES)
		end,
		warn = p.warn,
		case_insensitive_fs = p.case_insensitive_fs,
		on_state_changed = function(proj: state.ProjectState?)
			if proj ~= nil then
				bump_project_rev(proj.cfg.pid)
				sync_host.publish_kv_snapshot()
				notify_task_listeners(proj.cfg.pid)
				return
			end
			global_rev += 1
			sync_host.publish_kv_snapshot()
			for pid, _ in pairs(state.projects_by_pid) do
				notify_task_listeners(pid)
			end
		end,
	})
end

-- ============================================================================
-- 项目摘要投影、KV 发布与可用标签统计
-- ============================================================================

local function build_auto_start_hints(proj: state.ProjectState): { AutoStartCardHint }
	local out: { AutoStartCardHint } = {}
	for id_key, st in pairs(proj.src_map) do
		if st.auto_start == true and st.lane ~= nil and st.lane ~= "Done" then
			local links = if st.body ~= "" then task_body.extract_session_links(st.body) else {}
			if #links == 0 then
				table.insert(out, {
					id_key = id_key,
					id = st.id or id_key:upper(),
					lane = st.lane,
					raw_text = st.raw_text,
					clean_title = st.clean_title,
					body = st.body,
					tags = st.tags,
					created = st.created,
					due = st.due,
					scheduled = st.scheduled,
					start_date = st.start_date,
					auto_start = true,
					auto_start_time = st.auto_start_time,
					model = st.model,
					source_path = st.path,
					source_line = st.line,
				})
			end
		end
	end
	return out
end

local function collect_available_tags(proj: state.ProjectState): { string }
	local seen: { [string]: boolean } = {}
	local out: { string } = {}
	for _, st in pairs(proj.src_map) do
		for _, t in ipairs(st.tags or {}) do
			local norm = text.trim(t):gsub("^#", "")
			if norm ~= "" then
				local k = norm:lower()
				if not seen[k] then
					seen[k] = true
					table.insert(out, norm)
				end
			end
		end
	end
	table.sort(out)
	return out
end

local function compute_config_sig(proj: state.ProjectState, fault: ProjectConfigFault?): string
	local cfg = proj.cfg
	local parts: { string } = {
		if fault ~= nil and fault.missing then "missing" else "ok",
		cfg.name or "",
		cfg.inbox_path or "",
		tostring(cfg.scan_interval_ms or 0),
		cfg.default_tag_key or "",
		cfg.agent_cwd or "",
		cfg.config_error or "",
		cfg.scan_paths_error or "",
		cfg.inbox_path_error or "",
		cfg.default_tag_conflict_warning or "",
		table.concat(cfg.scan_paths or {}, "\1"),
		table.concat(cfg.exclude_tag_keys or {}, "\1"),
	}
	local ts = cfg.tag_sessions
	if type(ts) == "table" then
		local ks: { string } = {}
		for k in pairs(ts) do
			table.insert(ks, k)
		end
		table.sort(ks)
		for _, k in ipairs(ks) do
			local v = ts[k]
			table.insert(parts, k .. "=" .. v.session .. "@" .. v.cwd)
		end
	end
	return table.concat(parts, "\0")
end

function sync_host.build_project_summary(proj: state.ProjectState): SyncProjectSummary
	local _, owners = source_sync.collect_linked_session_ids(proj, nil, nil)
	local card_lanes: { [string]: CardLaneMeta } = {}
	for _, owner_id in pairs(owners) do
		local id_k = owner_id:lower()
		if card_lanes[id_k] == nil then
			local st = proj.src_map[id_k]
			if st ~= nil and st.lane ~= nil then
				local meta = if st.body ~= "" then task_body.parse_body_metadata(st.body) else nil
				local first_branch: string? = nil
				if meta ~= nil then
					for _, link in ipairs(meta.session_links) do
						if link.worktree_branch ~= nil and link.worktree_branch ~= "" then
							first_branch = link.worktree_branch
							break
						end
					end
					if first_branch == nil and #meta.unbound_branches > 0 then
						first_branch = meta.unbound_branches[1]
					end
				end
				card_lanes[id_k] = {
					id = st.id or owner_id,
					lane = st.lane,
					worktree_branch = first_branch,
				}
			end
		end
	end

	local pid = proj.cfg.pid
	local rev = project_revs[pid] or global_rev
	local fault = project_config_faults[pid]
	return {
		pid = pid,
		root = proj.cfg.root,
		name = proj.cfg.name,
		rev = rev,
		epoch = proj.epoch,
		scanner_state = proj.scanner_state,
		has_sync_conflicts = proj.has_sync_conflicts == true,
		scan_incomplete = proj.scan_incomplete == true,
		has_scanned = proj.has_scanned == true,
		missing_config = if fault ~= nil then fault.missing else false,
		config_sig = compute_config_sig(proj, fault),
		config_error = if fault ~= nil then fault.err else proj.cfg.config_error,
		scan_paths_error = proj.cfg.scan_paths_error,
		inbox_path_error = proj.cfg.inbox_path_error,
		last_scan_ms = proj.last_scan_ms,
		linked_sessions = owners,
		card_lanes = card_lanes,
		auto_start_cards = build_auto_start_hints(proj),
	}
end

function sync_host.publish_kv_snapshot()
	if ports == nil then
		return
	end
	local projects_map: { [string]: SyncProjectSummary } = {}
	for pid, proj in pairs(state.projects_by_pid) do
		projects_map[pid] = sync_host.build_project_summary(proj)
	end
	ports.kv_set(const.KV_SYNC_STATE, {
		rev = global_rev,
		updated_ms = ports.now_ms(),
		projects = projects_map,
	})
end

local function publish_project_change(proj: state.ProjectState)
	bump_project_rev(proj.cfg.pid)
	sync_host.publish_kv_snapshot()
	notify_task_listeners(proj.cfg.pid)
end

-- ============================================================================
-- 项目注册与持久化（projects.json）
-- ============================================================================

local function persist_projects_registry()
	local p = get_ports()
	local roots: { string } = {}
	for root, _ in pairs(state.projects_by_root) do
		table.insert(roots, root)
	end
	table.sort(roots)
	local ok_enc, encoded = pcall(p.json_encode_array, roots)
	if ok_enc and type(encoded) == "string" then
		p.write_text(p.projects_registry_path(), encoded)
	end
end

local function mark_existing_project_config_fault(norm_root: string, missing: boolean, err_msg: string)
	local pid = path_util.compute_pid(norm_root)
	local existing = state.projects_by_root[norm_root] or state.projects_by_pid[pid]
	if existing == nil then
		return
	end
	local prev = project_config_faults[existing.cfg.pid]
	local changed = (prev == nil) or (prev.missing ~= missing) or (prev.err ~= err_msg)
	project_config_faults[existing.cfg.pid] = { missing = missing, err = err_msg }
	existing.cfg.config_error = err_msg
	existing.cfg.scan_paths_error = if missing then "Missing .tern/mdboard.json" else err_msg
	existing.cfg.inbox_path_error = if missing then "Missing .tern/mdboard.json" else err_msg
	existing.cfg.default_tag_conflict_warning = nil
	existing.cfg.scan_paths = {}
	existing.cfg.inbox_path = nil
	if changed then
		state.bump_epoch(existing)
		publish_project_change(existing)
	end
end

function sync_host.register_or_refresh_project(root: string): (state.ProjectState?, string?)
	local p = get_ports()
	local norm_root = path_util.normalize(root)
	local cfg_path = path_util.config_in_cwd(norm_root)
	if not p.file_exists(cfg_path) then
		local err_msg = "未找到 " .. cfg_path .. "：请创建配置文件并设置 sync.inbox_path（可选 sync.scan_paths）"
		mark_existing_project_config_fault(norm_root, true, err_msg)
		return nil, err_msg
	end

	local cfg, cfg_err = config.load_config(norm_root, p.home(), p.fs_read, p.json_decode)
	if not cfg then
		local err_msg = cfg_err or "invalid board config"
		mark_existing_project_config_fault(norm_root, false, err_msg)
		return nil, err_msg
	end

	local had_fault = project_config_faults[cfg.pid] ~= nil
	project_config_faults[cfg.pid] = nil

	local existing = state.projects_by_pid[cfg.pid] or state.projects_by_root[norm_root]
	if existing ~= nil then
		if had_fault or not config.configs_equal(existing.cfg, cfg) then
			existing.cfg = cfg
			state.bump_epoch(existing)
			state.register_project(existing)
			persist_projects_registry()
			publish_project_change(existing)
		end
		return existing, nil
	end

	local proj = state.new_project_state(cfg, p.data_dir())
	state.register_project(proj)
	persist_projects_registry()
	publish_project_change(proj)
	return proj, nil
end

local function load_persisted_projects()
	local p = get_ports()
	local raw, _ = p.read_text(p.projects_registry_path(), 65536)
	if not raw or raw == "" then
		return
	end
	local ok_j, reg = pcall(p.json_decode, raw)
	if not ok_j or type(reg) ~= "table" then
		return
	end
	local roots: { string } = {}
	for _, r in ipairs(reg) do
		if type(r) == "string" and r ~= "" then
			table.insert(roots, r)
		end
	end
	for _, r in ipairs(roots) do
		if p.file_exists(path_util.config_in_cwd(r)) then
			pcall(sync_host.register_or_refresh_project, r)
		end
	end
end

local function resolve_project(pid: string?, root: string?): (state.ProjectState?, string?)
	if type(pid) == "string" and pid ~= "" then
		local existing = state.projects_by_pid[pid]
		if existing ~= nil then
			local target_root = if type(root) == "string" and root ~= ""
				then path_util.normalize(root)
				else existing.cfg.root
			local refreshed, ref_err = sync_host.register_or_refresh_project(target_root)
			if refreshed ~= nil then
				return refreshed, nil
			end
			return nil, ref_err or "invalid or missing board config"
		end
	end
	if type(root) == "string" and root ~= "" then
		local norm_root = path_util.normalize(root)
		return sync_host.register_or_refresh_project(norm_root)
	end
	return nil, "project not found"
end

-- ============================================================================
-- SM05 无标题会话链接标题自愈（委托共享 `source_sync.heal_untitled_links_for_project`）
-- ============================================================================

function sync_host.heal_untitled_links_for_project(proj: state.ProjectState)
	if ports == nil then
		return
	end
	local p = get_ports()
	local known_wts: { any }? = nil
	if p.list_repo_worktrees ~= nil then
		local ok_w, list = pcall(p.list_repo_worktrees, proj.cfg.agent_cwd, p.fs_list, p.fs_read, p.file_exists)
		if ok_w and type(list) == "table" then
			known_wts = list
		end
	end
	source_sync.heal_untitled_links_for_project(proj, {
		home = p.home(),
		fs_list = p.fs_list,
		fs_read = p.fs_read,
		process_run = p.process_run,
		json_decode = p.json_decode,
		now_ms = p.now_ms,
		resolve_jsonl_paths_batch = p.resolve_jsonl_paths_batch :: any,
		known_worktrees = known_wts,
		read_first_line_titles_batch = p.read_first_line_titles_batch :: any,
		apply_updates = function(updates)
			local batch: { source_sync.BatchCardMutation } = {}
			for _, u in ipairs(updates) do
				table.insert(batch, {
					id_key = u.id_key,
					patch = {
						session_link_upsert = {
							session_id = u.session_id,
							title = u.title,
							worktree_branch = u.worktree_branch,
							only_if_existing_untitled = true,
						},
					},
				})
			end
			if #batch > 0 then
				local ok_b, _, applied = source_sync.batch_mutate_cards(proj, batch, nil)
				if ok_b and #applied > 0 then
					publish_project_change(proj)
				end
			end
		end,
		cx = nil,
		use_miss_cooldown = true,
	})
end

-- ============================================================================
-- 后台循环：SM04 周期目录扫描（移除 SM08 TASKS.md watcher）
-- ============================================================================

local function run_project_scan_internal(
	proj: state.ProjectState,
	on_done: ((res: source_sync.ScanCommitResult) -> ())?
)
	if not config.can_scan(proj.cfg) then
		local empty_res: source_sync.ScanCommitResult = {
			src_map = proj.src_map,
			source_files_updated = 0,
			invalidated = false,
			scan_incomplete = true,
			conflicts = {},
			errors = { proj.cfg.scan_paths_error or "未配置合法扫描源（sync.inbox_path 或 sync.scan_paths）" },
		}
		if on_done ~= nil then
			on_done(empty_res)
		end
		return
	end
	scanner.run(proj, nil, function(res, _cx)
		publish_project_change(proj)
		sync_host.heal_untitled_links_for_project(proj)
		if on_done ~= nil then
			on_done(res)
		end
	end)
end

local function run_periodic_scan_tick()
	local p = get_ports()
	local now_ms = p.now_ms()
	for _, proj in pairs(state.projects_by_pid) do
		local refreshed = sync_host.register_or_refresh_project(proj.cfg.root)
		if refreshed ~= nil then
			local targets = config.effective_scan_targets(refreshed.cfg)
			if config.can_scan(refreshed.cfg) and #targets > 0 and not state.is_scanning(refreshed) then
				local interval = math.max(const.MIN_SCAN_INTERVAL_MS, refreshed.cfg.scan_interval_ms or const.DEFAULT_SCAN_INTERVAL_MS)
				if refreshed.last_scan_ms == 0 or (now_ms - refreshed.last_scan_ms) >= interval then
					run_project_scan_internal(refreshed, nil)
					-- 单 tick 最多启动 1 个项目扫描，保持 Host Worker 平滑响应 RPC 与 Block 渲染
					return
				end
			end
		end
	end
end

function sync_host.start_background_loops()
	local p = get_ports()
	if loops_started then
		return
	end
	loops_started = true
	loop_gen += 1
	local my_gen = loop_gen

	local function periodic_loop()
		if my_gen ~= loop_gen or not loops_started then
			return
		end
		p.timer(const.PERIODIC_TICK_MS, periodic_loop)
		pcall(run_periodic_scan_tick)
	end

	-- 冷启动后快速启动首轮扫描，避免等待完整 5s periodic tick
	p.timer(10, function()
		if my_gen == loop_gen and loops_started then
			pcall(run_periodic_scan_tick)
		end
	end)
	p.timer(const.PERIODIC_TICK_MS, periodic_loop)
end

function sync_host.stop_background_loops()
	loops_started = false
	loop_gen += 1
end

function sync_host.reset()
	sync_host.stop_background_loops()
	global_rev = 0
	table.clear(project_revs)
	table.clear(project_config_faults)
	table.clear(task_listeners)
	ports = nil
end

function sync_host.set_ports(new_ports: SyncHostPorts?)
	ports = new_ports
	if new_ports ~= nil then
		install_host_runtimes(new_ports)
		source_sync.set_on_tasks_changed(function(proj: state.ProjectState, _cx: any?)
			publish_project_change(proj)
		end)
	end
end

function sync_host.start()
	if ports == nil then
		return
	end
	local t: any = tern
	if t ~= nil and t.kv ~= nil and type(t.kv.get) == "function" then
		local ok_kv, snap = pcall(t.kv.get, const.KV_SYNC_STATE)
		if ok_kv and type(snap) == "table" and type(snap.rev) == "number" and snap.rev > global_rev then
			global_rev = math.floor(snap.rev)
		end
	end
	load_persisted_projects()
	sync_host.publish_kv_snapshot()
	sync_host.start_background_loops()
end

-- ============================================================================
-- 同 Host VM 看板 Block 直连 API（零磁盘 task_index.json、零 Window 绕环）
-- ============================================================================

function sync_host.get_project_tasks_snapshot(pid: string, root: string?): InVmTasksSnapshot
	local proj, err = resolve_project(pid, root)
	if proj == nil then
		local norm_root = if type(root) == "string" and root ~= "" then path_util.normalize(root) else ""
		local fault = project_config_faults[pid]
		local is_missing = if fault ~= nil
			then fault.missing
			elseif norm_root ~= "" and ports ~= nil then not ports.file_exists(path_util.config_in_cwd(norm_root))
			else true
		local eff_err = err
			or (if fault ~= nil then fault.err else nil)
			or "未找到 .tern/mdboard.json：请配置 sync.inbox_path（可选 sync.scan_paths）"
		return {
			pid = pid,
			root = norm_root,
			name = if norm_root ~= "" then path_util.basename(norm_root) else pid,
			rev = project_revs[pid] or global_rev,
			epoch = 0,
			missing_config = is_missing,
			config_error = eff_err,
			scan_paths_error = if is_missing then "Missing .tern/mdboard.json" else eff_err,
			inbox_path_error = if is_missing then "Missing .tern/mdboard.json" else eff_err,
			default_tag_conflict_warning = nil,
			has_scanned = false,
			is_syncing = false,
			scan_incomplete = false,
			has_sync_conflicts = false,
			src_map = {},
			duplicate_keys = {},
			available_tags = {},
		}
	end

	-- 首次从看板访问未扫描项目时自动触发一次全量扫描（冷启动加载态 FM-6）
	if not proj.has_scanned and not state.is_scanning(proj) and config.can_scan(proj.cfg) then
		run_project_scan_internal(proj, nil)
	end

	return {
		pid = proj.cfg.pid,
		root = proj.cfg.root,
		name = proj.cfg.name,
		rev = project_revs[proj.cfg.pid] or global_rev,
		epoch = proj.epoch,
		missing_config = false,
		config_error = proj.cfg.config_error,
		scan_paths_error = proj.cfg.scan_paths_error,
		inbox_path_error = proj.cfg.inbox_path_error,
		default_tag_conflict_warning = proj.cfg.default_tag_conflict_warning,
		has_scanned = proj.has_scanned == true,
		is_syncing = state.is_scanning(proj),
		scan_incomplete = proj.scan_incomplete == true,
		has_sync_conflicts = proj.has_sync_conflicts == true,
		src_map = proj.src_map,
		duplicate_keys = proj.duplicate_keys,
		available_tags = collect_available_tags(proj),
	}
end

function sync_host.mutate_card_direct(
	pid: string,
	root: string?,
	id_key: string,
	patch: source_sync.CardMutationPatch
): { ok: boolean, err: string?, conflict: boolean?, card: task_writeback.SourceTask? }
	local proj, proj_err = resolve_project(pid, root)
	if not proj then
		return { ok = false, err = proj_err or "project not found" }
	end
	local ok_m, err_m, conflict = source_sync.mutate_card(proj, id_key, patch, nil)
	local nk = id_key:lower()
	return {
		ok = ok_m,
		err = err_m,
		conflict = conflict == true,
		card = proj.src_map[nk],
	}
end

function sync_host.batch_mutate_cards_direct(
	pid: string,
	root: string?,
	updates: { source_sync.BatchCardMutation }
): { ok: boolean, err: string?, applied_ids: { string }, conflict_ids: { string } }
	local proj, proj_err = resolve_project(pid, root)
	if not proj then
		return { ok = false, err = proj_err or "project not found", applied_ids = {}, conflict_ids = {} }
	end
	local ok_b, err_b, applied_ids, conflict_ids = source_sync.batch_mutate_cards(proj, updates, nil)
	return {
		ok = ok_b,
		err = err_b,
		applied_ids = applied_ids,
		conflict_ids = conflict_ids,
	}
end

function sync_host.delete_card_direct(pid: string, root: string?, id_key: string): source_sync.DeleteCardResult
	local proj, proj_err = resolve_project(pid, root)
	if not proj then
		return { ok = false, err = proj_err or "project not found" }
	end
	return source_sync.delete_card(proj, id_key, nil)
end

function sync_host.merge_cards_direct(
	pid: string,
	root: string?,
	source_id_key: string,
	target_id_key: string
): source_sync.MergeCardsResult
	local proj, proj_err = resolve_project(pid, root)
	if not proj then
		return { ok = false, err = proj_err or "project not found" }
	end
	return source_sync.merge_cards(proj, source_id_key, target_id_key, nil)
end


function sync_host.trigger_scan_direct(
	pid: string,
	root: string?,
	on_done: ((res: source_sync.ScanCommitResult) -> ())?
): (boolean, string?)
	local proj, proj_err = resolve_project(pid, root)
	if not proj then
		return false, proj_err or "project not found"
	end
	if not config.can_scan(proj.cfg) then
		return false, proj.cfg.scan_paths_error or "未配置合法扫描源（sync.inbox_path 或 sync.scan_paths）"
	end
	run_project_scan_internal(proj, on_done)
	return true, nil
end

function sync_host.plan_clean_done_direct(
	pid: string,
	root: string?,
	is_session_live: ((string) -> boolean)?
): (source_sync.CleanDonePlan?, string?)
	local proj, proj_err = resolve_project(pid, root)
	if not proj then
		return nil, proj_err or "project not found"
	end
	if not config.can_scan(proj.cfg) then
		return nil, proj.cfg.scan_paths_error or proj.cfg.config_error or "未配置合法扫描源（sync.inbox_path 或 sync.scan_paths）"
	end
	return source_sync.plan_clean_done_tasks(proj, is_session_live)
end

function sync_host.execute_clean_done_direct(
	pid: string,
	root: string?,
	plan: source_sync.CleanDonePlan,
	on_done: (res: source_sync.CleanDoneResult) -> (),
	live_checker_factory: ((any?) -> (string) -> boolean)?
)
	local proj, proj_err = resolve_project(pid, root)
	if not proj then
		on_done({
			ok = false,
			deleted_count = 0,
			deleted_id_keys = {},
			failed_count = #plan.candidates,
			errors = { proj_err or "project not found" },
		})
		return
	end
	source_sync.execute_clean_done_tasks_async(
		proj,
		plan,
		nil,
		function(res, _done_cx)
			on_done(res)
		end,
		nil,
		live_checker_factory
	)
end

-- ============================================================================
-- Window -> Host RPC 分发（`tern.on("message")`）
-- ============================================================================

local function count_source_tasks(src_map: { [string]: task_writeback.SourceTask }?): number
	if src_map == nil then
		return 0
	end
	local n = 0
	for _ in pairs(src_map) do
		n += 1
	end
	return n
end

local function extract_event_data(ev: any): any
	if ev == nil then
		return nil
	end
	local ok, data = pcall(function()
		return ev.data
	end)
	return if ok then data else nil
end

local function can_async_reply(ev: any): boolean
	if ev == nil then
		return false
	end
	local ok, fn = pcall(function()
		return ev.reply
	end)
	return ok and type(fn) == "function"
end

function sync_host.handle_message(ev: any, _cx: any): any
	local data = extract_event_data(ev)
	if type(data) ~= "table" or data.kind ~= const.SYNC_ENGINE_KIND then
		return nil
	end
	if ports == nil then
		return { ok = false, err = "sync_host_not_configured" }
	end

	local op = tostring(data.op or "")

	if op == "ping" then
		return { ok = true, version = 2, rev = global_rev }
	end

	if op == "get_snapshot" then
		local pid = if type(data.pid) == "string" and data.pid ~= "" then data.pid else nil
		if pid ~= nil then
			local proj = state.projects_by_pid[pid]
			if proj == nil then
				return { ok = true, rev = global_rev, projects = {} }
			end
			return {
				ok = true,
				rev = global_rev,
				projects = { [pid] = sync_host.build_project_summary(proj) },
			}
		end
		local projects_map: { [string]: SyncProjectSummary } = {}
		for k, proj in pairs(state.projects_by_pid) do
			projects_map[k] = sync_host.build_project_summary(proj)
		end
		return { ok = true, rev = global_rev, projects = projects_map }
	end

	if op == "register_project" then
		local root = tostring(data.root or "")
		if root == "" then
			return { ok = false, err = "missing root" }
		end
		local proj, err = sync_host.register_or_refresh_project(root)
		if not proj then
			return { ok = false, err = err or "register failed" }
		end
		return {
			ok = true,
			pid = proj.cfg.pid,
			cfg = proj.cfg,
			summary = sync_host.build_project_summary(proj),
		}
	end

	local proj, proj_err = resolve_project(
		if type(data.pid) == "string" then data.pid else nil,
		if type(data.root) == "string" then data.root else nil
	)
	if not proj then
		local existing = if type(data.pid) == "string" and data.pid ~= "" then state.projects_by_pid[data.pid] else nil
		return {
			ok = false,
			err = proj_err or "project not found",
			summary = if existing ~= nil then sync_host.build_project_summary(existing) else nil,
		}
	end

	if op == "sync_now" then
		if not config.can_scan(proj.cfg) then
			return {
				ok = false,
				err = proj.cfg.scan_paths_error or "未配置合法扫描源（sync.inbox_path 或 sync.scan_paths）",
				summary = sync_host.build_project_summary(proj),
			}
		end
		local replied = false
		local sync_result: any = nil
		run_project_scan_internal(proj, function(res: source_sync.ScanCommitResult)
			local payload = {
				ok = true,
				summary = sync_host.build_project_summary(proj),
				conflicts = res.conflicts,
				scan_incomplete = res.scan_incomplete,
				source_count = count_source_tasks(res.src_map),
				source_files_updated = res.source_files_updated,
				errors = res.errors,
			}
			sync_result = payload
			if can_async_reply(ev) and not replied then
				replied = true
				ev:reply(payload)
			end
		end)
		if not replied and sync_result ~= nil then
			replied = true
			return sync_result
		end
		return nil
	end

	if op == "mutate_card" then
		local id_key = tostring(data.id_key or "")
		local patch = data.patch
		if id_key == "" or type(patch) ~= "table" then
			return { ok = false, err = "invalid mutate_card args" }
		end
		local ok_m, err_m, conflict = source_sync.mutate_card(proj, id_key, patch :: source_sync.CardMutationPatch, nil)
		local nk = id_key:lower()
		return {
			ok = ok_m,
			err = err_m,
			conflict = conflict == true,
			src_task = proj.src_map[nk],
			summary = sync_host.build_project_summary(proj),
		}
	end

	if op == "batch_mutate_cards" then
		local updates = data.updates
		if type(updates) ~= "table" then
			return { ok = false, err = "invalid batch_mutate_cards args" }
		end
		local ok_b, err_b, applied_ids, conflict_ids =
			source_sync.batch_mutate_cards(proj, updates :: { source_sync.BatchCardMutation }, nil)
		local updated_tasks: { [string]: task_writeback.SourceTask } = {}
		for _, aid in ipairs(applied_ids) do
			local lk = aid:lower()
			if proj.src_map[lk] ~= nil then
				updated_tasks[lk] = proj.src_map[lk]
			end
		end
		return {
			ok = ok_b,
			err = err_b,
			applied_ids = applied_ids,
			conflict_ids = conflict_ids,
			tasks = updated_tasks,
			summary = sync_host.build_project_summary(proj),
		}
	end

	if op == "create_card" then
		local spec = data.spec
		if type(spec) ~= "table" then
			return { ok = false, err = "invalid create_card args" }
		end
		local ok_c, err_c, new_task, evicted =
			source_sync.create_card(proj, spec :: source_sync.CreateCardSpec, nil)
		return {
			ok = ok_c,
			err = err_c,
			src_task = new_task,
			evicted = evicted,
			summary = sync_host.build_project_summary(proj),
		}
	end

	if op == "list_linkable_tasks" then
		local base_cwd = if type(data.base_cwd) == "string" and data.base_cwd ~= "" then data.base_cwd else nil
		local can_scan = config.can_scan(proj.cfg)
		local tasks = if can_scan then source_sync.list_linkable_tasks(proj, base_cwd) else {}
		return {
			ok = true,
			tasks = tasks,
			has_scanned = proj.has_scanned == true,
			can_scan = can_scan,
			scan_paths_error = proj.cfg.scan_paths_error,
			config_error = proj.cfg.config_error,
		}
	end

	if op == "get_card_detail" then
		local id_key = tostring(data.id_key or ""):lower()
		local cur_rev = project_revs[proj.cfg.pid] or global_rev
		local known_rev = tonumber(data.known_rev)
		-- 仅当客户端镜像版本落后或尚未缓存标签集时才构造全量摘要与标签，稳态下保持 O(1) 响应。
		local need_summary = (known_rev == nil or known_rev ~= cur_rev)
		local need_tags = need_summary or (data.need_tags == true)
		return {
			ok = true,
			src_task = if id_key ~= "" then proj.src_map[id_key] else nil,
			available_tags = if need_tags then collect_available_tags(proj) else nil,
			summary = if need_summary then sync_host.build_project_summary(proj) else nil,
		}
	end

	if op == "delete_card" then
		local id_key = tostring(data.id_key or ""):lower()
		local del_res = source_sync.delete_card(proj, id_key, nil)
		return {
			ok = del_res.ok,
			not_found = del_res.not_found,
			duplicate_blocked = del_res.duplicate_blocked,
			task_label = del_res.task_label,
			card_title = del_res.card_title,
			err = del_res.err,
			summary = sync_host.build_project_summary(proj),
		}
	end

	if op == "merge_cards" then
		local source_id_key = tostring(data.source_id_key or ""):lower()
		local target_id_key = tostring(data.target_id_key or ""):lower()
		local m_res = source_sync.merge_cards(proj, source_id_key, target_id_key, nil)
		return {
			ok = m_res.ok,
			partial_delete_failed = m_res.partial_delete_failed,
			callout_blocked = m_res.callout_blocked,
			duplicate_blocked = m_res.duplicate_blocked,
			source_label = m_res.source_label,
			target_label = m_res.target_label,
			target_card = m_res.target_card,
			err = m_res.err,
			summary = sync_host.build_project_summary(proj),
		}
	end


	if op == "complete_card" then
		local id_key = tostring(data.id_key or ""):lower()
		local opts = if type(data.opts) == "table" then (data.opts :: source_sync.CompleteCardOptions) else nil
		local comp_res = source_sync.complete_card(proj, id_key, opts, nil)
		return {
			ok = comp_res.ok,
			deleted = comp_res.deleted,
			not_found = comp_res.not_found,
			duplicate_blocked = comp_res.duplicate_blocked,
			task_label = comp_res.task_label,
			card_title = comp_res.card_title,
			completed_card = comp_res.completed_card,
			next_card = comp_res.next_card,
			recurrence_warning = comp_res.recurrence_warning,
			err = comp_res.err,
			summary = sync_host.build_project_summary(proj),
		}
	end

	if op == "resolve_conflicts" then
		local conflicts = data.conflicts
		if type(conflicts) ~= "table" then
			return { ok = false, err = "missing conflicts" }
		end
		local replied = false
		local sync_result: any = nil
		source_sync.resolve_duplicate_conflicts_async(
			proj,
			conflicts :: { source_sync.DuplicateConflict },
			nil,
			function(fix_res, _done_cx)
				local payload = {
					ok = true,
					fix_res = fix_res,
					summary = sync_host.build_project_summary(proj),
				}
				sync_result = payload
				if can_async_reply(ev) and not replied then
					replied = true
					ev:reply(payload)
				end
			end
		)
		if not replied and sync_result ~= nil then
			replied = true
			return sync_result
		end
		return nil
	end

	return { ok = false, err = "unknown sync_engine op: " .. op }
end

return sync_host
