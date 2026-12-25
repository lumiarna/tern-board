--!strict
-- Layer 4: 存活 Agent Pane 探测、`tern inspect` 调用、Continuation 会话自动迁移与关联复验。

local const = require("../../domain/const")
local omp = require("./omp")
local path_util = require("../../domain/path_util")
local state = require("../../domain/state")
local status = require("../../domain/status")
local system_gateway = require("../../domain/system_gateway")
local text = require("../../domain/text")

local agent_probe = {}

export type LinkedSessionsCache = {
	[string]: {
		excluded: { [string]: boolean },
		owners: { [string]: string },
	},
}

export type ProcessResult = {
	status: number,
	stdout: string,
	stderr: string,
	timed_out: boolean,
}

export type AgentProbeRuntime = {
	cached_home: () -> string,
	cached_shell_path: () -> string,
	panes: {
		live_panes: { [string]: number },
		pane_session_ids: { [number]: string },
		linked_task_by_pane: { [number]: string },
		omp_agent_panes: { [number]: boolean },
		managed_tab_colors: { [number]: string },
		pending_bind_until_ms: { [number]: number },
		bind_agent_pane: (self: any, session_id: string, pane_id: number) -> (),
		unbind_agent_pane_by_pane: (self: any, pane_id: number) -> (),
		set_pane_session_id: (self: any, pane_id: number, session_id: string?) -> (),
		set_pane_linked_task: (self: any, pane_id: number, task_id: string?) -> (),
		mark_pending_session_bind: (self: any, pane_id: number, until_ms: number) -> (),
		clear_pending_session_bind: (self: any, pane_id: number) -> (),
		has_pending_session_bind: (self: any, pane_id: number, now_ms: number) -> boolean,
		resolve_live_agent_pane: (self: any, session_id: string, is_pane_alive: (number) -> boolean) -> number?,
		clear_omp_agent_pane: (self: any, pane_id: number) -> (),
		reset: (self: any) -> (),
	},
	get_hooks: () -> any?,
	get_app_ports: () -> {
		collect_linked_session_ids: (
			proj: state.ProjectState,
			extra_links: { { session_id: string } }?,
			exclude_id_key: string?
		) -> ({ [string]: boolean }, { [string]: string }),
		mutate_card: (proj: state.ProjectState, id_key: string, patch: any, cx: WindowCx?) -> (boolean, string?),
		mutate_card_async: ((
			proj: state.ProjectState,
			id_key: string,
			patch: any,
			cx: WindowCx?,
			on_done: ((ok: boolean, err: string?, next_cx: WindowCx?) -> ())?
		) -> ())?,
	},
	find_pane_info: (cx: WindowCx, pane_id: number?) -> PaneInfo?,
	get_panes: (cx: WindowCx?) -> { PaneInfo }?,
	fs_exists: () -> (string) -> boolean,
	fs_read: () -> (string, number?) -> string,
	json_decode: () -> (string) -> any,
	now_ms: () -> number,
	process_run: () -> any,
	refresh_chrome: () -> (),
	sync_agent_tab_colors: (cx: WindowCx?) -> (),
	ensure_worktree_for_cwd: ((cwd: string?) -> boolean)?,
	system: system_gateway.SystemGateway,
}

local runtime_port: AgentProbeRuntime? = nil

function agent_probe.set_runtime(rt: AgentProbeRuntime?)
	runtime_port = rt
end

local function get_runtime(): AgentProbeRuntime
	if runtime_port == nil then
		error("agent_probe: runtime not configured; call agent_probe.set_runtime()")
	end
	return runtime_port
end

type ProbeSlot = {
	status: "idle" | "inflight",
	last_ms: number,
	throttle_ms: number?,
}

type ContinuationCacheState =
	{ status: "inflight" }
	| { status: "resolved", continuation_of: string?, title: string? }

local pane_probes: { [number]: ProbeSlot } = {}
local bulk_probe: ProbeSlot = { status = "idle", last_ms = 0 }
local continuation_cache: { [string]: ContinuationCacheState } = {}

local function can_start_probe(slot: ProbeSlot?, now: number, force: boolean?): boolean
	if slot == nil then
		return true
	end
	if slot.status == "inflight" then
		return false
	end
	local throttle = if slot.throttle_ms ~= nil then slot.throttle_ms else const.PROBE_THROTTLE_MS
	return force == true or (now - slot.last_ms) >= throttle
end

function agent_probe.forget_agent_pane_probe(pane_id: number)
	pane_probes[pane_id] = nil
end

function agent_probe.extract_session_id_from_file(session_file: string): string?
	local fname = path_util.basename(session_file)
	local sid = omp.parse_session_id_from_filename(fname)
	if not sid or sid == "" then
		local rt = get_runtime()
		local _, header_sid = omp.read_session_header(session_file, rt.fs_read(), rt.json_decode())
		sid = header_sid
	end
	if sid and sid ~= "" then
		return sid
	end
	return nil
end

local function match_projects_for_pane_cwd(raw_cwd: string?): { status.MatchedAgentProject<state.ProjectState> }
	local matches = status.match_projects_for_agent_cwd(raw_cwd, state.projects_by_pid, state.worktree_index)
	if #matches == 0 then
		local ensure = get_runtime().ensure_worktree_for_cwd
		if ensure ~= nil and ensure(raw_cwd) then
			matches = status.match_projects_for_agent_cwd(raw_cwd, state.projects_by_pid, state.worktree_index)
		end
	end
	return matches
end

function agent_probe.find_linked_owner_project_for_pane(
	pane: PaneInfo,
	session_id: string,
	cache: LinkedSessionsCache?
): (state.ProjectState?, string?)
	local sid_key = text.normalize_session_id(session_id)
	if not sid_key then
		return nil, nil
	end
	local matches = match_projects_for_pane_cwd(pane.cwd)
	for _, m in ipairs(matches) do
		local excluded: { [string]: boolean }
		local owners: { [string]: string }
		if cache ~= nil then
			local pid = m.proj.cfg.pid
			local hit = cache[pid]
			if hit ~= nil then
				excluded = hit.excluded
				owners = hit.owners
			else
				excluded, owners = get_runtime().get_app_ports().collect_linked_session_ids(m.proj, nil, nil)
				cache[pid] = { excluded = excluded, owners = owners }
			end
		else
			excluded, owners = get_runtime().get_app_ports().collect_linked_session_ids(m.proj, nil, nil)
		end
		if excluded[sid_key] then
			local owner = owners[sid_key]
			if owner and owner ~= "" then
				return m.proj, owner
			end
			return nil, nil
		end
	end
	return nil, nil
end

function agent_probe.find_linked_owner_for_pane(
	pane: PaneInfo,
	session_id: string,
	cache: LinkedSessionsCache?
): string?
	local _, owner = agent_probe.find_linked_owner_project_for_pane(pane, session_id, cache)
	return owner
end

-- 统一执行 `tern inspect --json` 并解码 panes 数组，供探测、新增任务与跨重载关闭窗格复用。
function agent_probe.run_tern_inspect(
	active_cx: WindowCx,
	on_result: (panes: { any }?, err_msg: string?, cur_cx: WindowCx?) -> ()
): (boolean, any)
	local rt = get_runtime()
	local fs_exists_fn = rt.fs_exists()
	local tern_bin = rt.system.resolve_executable("tern", rt.cached_shell_path(), fs_exists_fn, rt.cached_home()) or "tern"
	local env = rt.system.build_exec_env(rt.cached_shell_path(), rt.cached_home())
	local proc_run = rt.process_run()
	local json_decode = rt.json_decode()

	return pcall(
		proc_run,
		rt.system.wrap_exec_argv({ tern_bin, "inspect", "--json" }),
		{ env = env, timeout_ms = 5000 },
		function(res: ProcessResult, inspect_cx: WindowCx?)
			local cur_cx = inspect_cx or active_cx
			if res.timed_out or res.status ~= 0 or type(res.stdout) ~= "string" or res.stdout == "" then
				local detail = if res.stderr ~= "" then res.stderr else "tern inspect --json failed."
				on_result(nil, detail, cur_cx)
				return
			end
			local ok_j, decoded = pcall(json_decode, res.stdout)
			if not ok_j or type(decoded) ~= "table" or type((decoded :: any).panes) ~= "table" then
				on_result(nil, "Invalid JSON output from tern inspect.", cur_cx)
				return
			end
			on_result((decoded :: any).panes, nil, cur_cx)
		end
	)
end

function agent_probe.find_inspected_pane_entry(panes: { any }, pane_id: number): any
	for _, p in ipairs(panes) do
		if type(p) == "table" and p.pane == pane_id then
			return p
		end
	end
	return nil
end

function agent_probe.apply_continuation_migration(
	active_cx: WindowCx,
	pane: PaneInfo,
	p_id: number,
	sid: string,
	continuation_of: string?,
	header_title: string?
)
	local sid_key = text.normalize_session_id(sid)
	local cont_key = text.normalize_session_id(continuation_of)
	if not sid_key or not cont_key or cont_key == sid_key or not continuation_of then
		return
	end

	local existing_owner = agent_probe.find_linked_owner_for_pane(pane, sid)
	if existing_owner ~= nil then
		if get_runtime().panes.pane_session_ids[p_id] == sid_key and get_runtime().panes.linked_task_by_pane[p_id] ~= existing_owner then
			get_runtime().panes:set_pane_linked_task(p_id, existing_owner)
			get_runtime().refresh_chrome()
			get_runtime().sync_agent_tab_colors(active_cx)
		end
		return
	end

	local owner_proj, owner_task_id = agent_probe.find_linked_owner_project_for_pane(pane, continuation_of)
	if not owner_proj or not owner_task_id then
		return
	end

	local function finalize_migration(ok_m: boolean, done_cx: WindowCx?)
		if not ok_m then
			return
		end
		local eff_cx = done_cx or active_cx
		local persisted_owner = agent_probe.find_linked_owner_for_pane(pane, sid)
		if persisted_owner == nil then
			return
		end
		if get_runtime().panes.live_panes[cont_key] == p_id then
			get_runtime().panes.live_panes[cont_key] = nil
		end
		if get_runtime().panes.pane_session_ids[p_id] == sid_key then
			get_runtime().panes:bind_agent_pane(sid, p_id)
			get_runtime().panes:set_pane_linked_task(p_id, persisted_owner)
		end
		get_runtime().refresh_chrome()
		get_runtime().sync_agent_tab_colors(eff_cx)
	end

	local patch = {
		session_link_replace = {
			old_session_id = continuation_of,
			new_session_id = sid,
			title = header_title,
		},
	}
	local ports = get_runtime().get_app_ports()
	if ports.mutate_card_async ~= nil then
		ports.mutate_card_async(owner_proj, owner_task_id, patch, active_cx, function(ok_m, _err, done_cx)
			finalize_migration(ok_m, done_cx)
		end)
	else
		local ok_m = ports.mutate_card(owner_proj, owner_task_id, patch, active_cx)
		finalize_migration(ok_m, active_cx)
	end
end

-- 当活跃 omp 会话因 continuation 切换到新 .jsonl 文件时，仅首次读一次文件头缓存
-- `continuationOf`，并在其指向看板已有卡片时原地将该卡片的旧会话指针迁移到新 UUID。
function agent_probe.try_migrate_continuation_session(
	cur_cx: WindowCx,
	pane: PaneInfo,
	p_id: number,
	session_file: string,
	sid: string
)
	local sid_key = text.normalize_session_id(sid)
	if not sid_key then
		return
	end
	local entry = continuation_cache[sid_key]
	if entry ~= nil then
		if entry.status == "resolved" and entry.continuation_of ~= nil then
			agent_probe.apply_continuation_migration(cur_cx, pane, p_id, sid, entry.continuation_of, entry.title)
		end
		return
	end
	continuation_cache[sid_key] = { status = "inflight" }

	omp.read_session_continuation(
		session_file,
		get_runtime().process_run(),
		get_runtime().fs_read(),
		get_runtime().json_decode(),
		function(read_ok: boolean, continuation_of: string?, header_title: string?, cb_cx: WindowCx?)
			if not read_ok then
				continuation_cache[sid_key] = nil
				return
			end

			local cont_key = text.normalize_session_id(continuation_of)
			local valid_cont = if cont_key and cont_key ~= sid_key then continuation_of else nil
			continuation_cache[sid_key] = {
				status = "resolved",
				continuation_of = valid_cont,
				title = header_title,
			}
			if not valid_cont then
				return
			end

			local active_cx = cb_cx or cur_cx
			if not active_cx then
				return
			end
			agent_probe.apply_continuation_migration(active_cx, pane, p_id, sid, valid_cont, header_title)
		end
	)
end

local function build_live_pane_index(cx: WindowCx, target_pane_id: number?): { [number]: PaneInfo }
	local live_panes_list = get_runtime().get_panes(cx)
	local pane_by_id: { [number]: PaneInfo } = {}
	if live_panes_list then
		for _, p in ipairs(live_panes_list) do
			if type(p) == "table" and type(p.pane) == "number" then
				pane_by_id[p.pane] = p
			end
		end
	end
	if target_pane_id ~= nil and pane_by_id[target_pane_id] == nil then
		local fallback = get_runtime().find_pane_info(cx, target_pane_id)
		if fallback then
			pane_by_id[target_pane_id] = fallback
		end
	end
	return pane_by_id
end

function agent_probe.apply_inspect_panes_snapshot(
	cur_cx: WindowCx,
	decoded_panes: { any },
	fs_exists_fn: (string) -> boolean,
	target_pane_id: number?
)
	local pane_by_id = build_live_pane_index(cur_cx, target_pane_id)
	local now = get_runtime().now_ms()
	local changed = false
	local linked_cache: LinkedSessionsCache = {}

	-- 第一遍：跨所有 Tern Session 记录各窗格实际占用的 `omp_session_file`，并为不在当前 Session 的后台草稿转发落盘事件。
	local pre_hooks = get_runtime().get_hooks()
	local pre_dm = if pre_hooks then pre_hooks.draft_manager else nil
	if pre_dm ~= nil then
		for _, entry in ipairs(decoded_panes) do
			if type(entry) == "table" and type(entry.pane) == "number" then
				local p_id = entry.pane :: number
				local raw_sf = entry.omp_session_file
				local sf = if type(raw_sf) == "string" then text.trim(raw_sf) else ""
				if sf ~= "" then
					if pre_dm.observe_pane_session_file ~= nil then
						pre_dm:observe_pane_session_file(p_id, sf)
					end
					if pane_by_id[p_id] == nil and pre_dm.on_pane_session_file ~= nil then
						local ok_f, exists = pcall(fs_exists_fn, sf)
						if ok_f and exists == true then
							if pre_dm:on_pane_session_file(p_id, sf, cur_cx) then
								table.clear(linked_cache)
							end
							local slot = pane_probes[p_id]
							if slot then
								slot.last_ms = now
								slot.throttle_ms = const.PROBE_THROTTLE_MS
							end
						end
					end
				end
			end
		end
	end

	for _, entry in ipairs(decoded_panes) do
		if type(entry) == "table" and type(entry.pane) == "number" then
			local p_id = entry.pane :: number
			local pane = pane_by_id[p_id]
			if
				pane ~= nil
				and pane.kind == "agent"
				and not status.is_remote_pane(pane :: any)
				and (p_id == target_pane_id or status.is_omp_agent_pane(pane :: any, get_runtime().panes.omp_agent_panes))
			then
				local raw_session_file = entry.omp_session_file
				local session_file = if type(raw_session_file) == "string"
					then text.trim(raw_session_file)
					else ""
				local session_file_exists = false
				if session_file ~= "" then
					local ok_f, exists = pcall(fs_exists_fn, session_file)
					session_file_exists = ok_f and exists == true
				end
				-- 未观测到有效 `omp_session_file` 时仅施加短重试节流，避免启动途中扑空后锁死 10s。
				local next_throttle = if session_file_exists
					then const.PROBE_THROTTLE_MS
					else const.PROBE_RETRY_THROTTLE_MS
				local slot = pane_probes[p_id]
				if slot then
					slot.last_ms = now
					slot.throttle_ms = next_throttle
				else
					pane_probes[p_id] = { status = "idle", last_ms = now, throttle_ms = next_throttle }
				end
				local panes_reg = get_runtime().panes
				local just_bound = false
				if session_file_exists then
					local hooks = get_runtime().get_hooks()
					if hooks and hooks.draft_manager and hooks.draft_manager.on_pane_session_file then
						if hooks.draft_manager:on_pane_session_file(p_id, session_file, cur_cx) then
							just_bound = true
							table.clear(linked_cache)
						end
					end
				end
				if #match_projects_for_pane_cwd(pane.cwd) == 0 then
					panes_reg:clear_pending_session_bind(p_id)
					if panes_reg.pane_session_ids[p_id] ~= nil or panes_reg.linked_task_by_pane[p_id] ~= nil then
						panes_reg:set_pane_session_id(p_id, nil)
						panes_reg:set_pane_linked_task(p_id, nil)
						changed = true
					end
				elseif
					not session_file_exists
					and panes_reg.pane_session_ids[p_id] ~= nil
					and panes_reg:has_pending_session_bind(p_id, now)
				then
					-- `omp --resume` 启动恢复宽限期内尚未上报 `omp_session_file`，保留预绑定关系不覆写清零。
				else
					local sid: string? = if session_file_exists
						then agent_probe.extract_session_id_from_file(session_file)
						else nil

					local owner = if sid then agent_probe.find_linked_owner_for_pane(pane, sid, linked_cache) else nil
					local prev_sid = panes_reg.pane_session_ids[p_id]
					local prev_owner = panes_reg.linked_task_by_pane[p_id]
					local next_sid = text.normalize_session_id(sid)
					local hold_pending_bind = just_bound
						or (
							owner == nil
							and next_sid ~= nil
							and prev_sid == next_sid
							and panes_reg:has_pending_session_bind(p_id, now)
						)
					if hold_pending_bind and owner == nil then
						if next_sid ~= nil and prev_sid ~= next_sid then
							panes_reg:set_pane_session_id(p_id, sid)
							changed = true
						end
					else
						if session_file_exists then
							panes_reg:clear_pending_session_bind(p_id)
						end
						if prev_sid ~= next_sid or prev_owner ~= owner then
							panes_reg:set_pane_session_id(p_id, sid)
							panes_reg:set_pane_linked_task(p_id, owner)
							changed = true
						end
						if not just_bound and sid ~= nil and owner == nil and session_file ~= "" then
							agent_probe.try_migrate_continuation_session(cur_cx, pane, p_id, session_file, sid)
						end
					end
				end
			end
		end
	end

	if changed then
		get_runtime().refresh_chrome()
	end
	get_runtime().sync_agent_tab_colors(cur_cx)
end

function agent_probe.revalidate_linked_agent_panes(cx: WindowCx?)
	if cx == nil then
		return
	end
	local candidate_panes: { [number]: boolean } = {}
	for p_id, _ in pairs(get_runtime().panes.pane_session_ids) do
		candidate_panes[p_id] = true
	end
	for p_id, _ in pairs(get_runtime().panes.linked_task_by_pane) do
		candidate_panes[p_id] = true
	end
	if next(candidate_panes) == nil then
		get_runtime().sync_agent_tab_colors(cx)
		return
	end

	local pane_by_id = build_live_pane_index(cx, nil)
	local now = get_runtime().now_ms()
	local panes_reg = get_runtime().panes
	local changed = false
	local linked_cache: LinkedSessionsCache = {}
	for p_id, _ in pairs(candidate_panes) do
		local pane = pane_by_id[p_id]
		if pane ~= nil then
			local sid = panes_reg.pane_session_ids[p_id]
			if sid ~= nil and sid ~= "" then
				local next_owner = agent_probe.find_linked_owner_for_pane(pane, sid, linked_cache)
				if next_owner == nil and panes_reg:has_pending_session_bind(p_id, now) then
					-- 异步写回/恢复宽限期内保留刚绑定的任务关联，不提前清零。
				else
					if next_owner ~= nil then
						panes_reg:clear_pending_session_bind(p_id)
					end
					if panes_reg.linked_task_by_pane[p_id] ~= next_owner then
						panes_reg:set_pane_linked_task(p_id, next_owner)
						changed = true
					end
				end
			elseif panes_reg.linked_task_by_pane[p_id] ~= nil then
				if not panes_reg:has_pending_session_bind(p_id, now) then
					local found, _ = status.resolve_task_lane_for_pane(
						pane :: any,
						state.projects_by_pid,
						panes_reg.linked_task_by_pane,
						state.worktree_index
					)
					if not found then
						panes_reg:set_pane_linked_task(p_id, nil)
						changed = true
					end
				end
			end
		end
	end

	if changed then
		get_runtime().refresh_chrome()
	end
	get_runtime().sync_agent_tab_colors(cx)
end

-- 单次 `tern inspect --json` 批量探测所有本地 omp Agent Pane，确保启动或重载后立即同步标签泳道配色。
function agent_probe.probe_all_agent_pane_links(cx: WindowCx, force: boolean?)
	if not get_runtime().get_hooks() then
		return
	end
	local now = get_runtime().now_ms()
	if not can_start_probe(bulk_probe, now, force) then
		return
	end

	local panes_list = get_runtime().get_panes(cx)
	if not panes_list then
		return
	end

	local has_candidate = false
	for _, p in ipairs(panes_list) do
		if
			type(p) == "table"
			and p.kind == "agent"
			and not status.is_remote_pane(p :: any)
			and status.is_omp_agent_pane(p :: any, get_runtime().panes.omp_agent_panes)
			and #match_projects_for_pane_cwd(p.cwd) > 0
		then
			has_candidate = true
			break
		end
	end
	if not has_candidate then
		get_runtime().sync_agent_tab_colors(cx)
		return
	end

	bulk_probe.status = "inflight"
	bulk_probe.last_ms = now
	local fs_exists_fn = get_runtime().fs_exists()

	local ok_spawn = agent_probe.run_tern_inspect(cx, function(panes: { any }?, _err: string?, cur_cx: WindowCx?)
		bulk_probe.status = "idle"
		if panes and cur_cx then
			agent_probe.apply_inspect_panes_snapshot(cur_cx, panes, fs_exists_fn, nil)
		end
	end)
	if not ok_spawn then
		bulk_probe.status = "idle"
	end
end

-- 异步探测当前聚焦 omp 窗格对应的会话与关联任务，绝不在状态栏格式化回调内阻塞执行。
function agent_probe.probe_agent_pane_link(cx: WindowCx, pane_id: number, force: boolean?)
	if not get_runtime().get_hooks() then
		return
	end
	local now = get_runtime().now_ms()
	local panes_reg = get_runtime().panes
	local pane = get_runtime().find_pane_info(cx, pane_id)
	if not pane or pane.kind ~= "agent" or status.is_remote_pane(pane :: any) then
		if pane ~= nil and not status.is_remote_pane(pane :: any) and panes_reg:has_pending_session_bind(pane_id, now) then
			return
		end
		panes_reg:clear_pending_session_bind(pane_id)
		panes_reg:set_pane_session_id(pane_id, nil)
		panes_reg:set_pane_linked_task(pane_id, nil)
		get_runtime().sync_agent_tab_colors(cx)
		return
	end

	if not can_start_probe(pane_probes[pane_id], now, force) then
		return
	end
	if #match_projects_for_pane_cwd(pane.cwd) == 0 then
		panes_reg:clear_pending_session_bind(pane_id)
		panes_reg:set_pane_session_id(pane_id, nil)
		panes_reg:set_pane_linked_task(pane_id, nil)
		get_runtime().sync_agent_tab_colors(cx)
		return
	end

	local slot: ProbeSlot = { status = "inflight", last_ms = now, throttle_ms = const.PROBE_RETRY_THROTTLE_MS }
	pane_probes[pane_id] = slot
	local fs_exists_fn = get_runtime().fs_exists()

	local ok_spawn = agent_probe.run_tern_inspect(cx, function(panes: { any }?, _err: string?, cur_cx: WindowCx?)
		slot.status = "idle"
		if panes and cur_cx then
			agent_probe.apply_inspect_panes_snapshot(cur_cx, panes, fs_exists_fn, pane_id)
		end
	end)
	if not ok_spawn then
		slot.status = "idle"
	end
end

-- 供 SM05 `Discovering` 阶段按 pane 精确轮询 `omp_session_file`（支持跨 Tern Session 后台窗格，复用 1s 节流槽位）。
function agent_probe.probe_draft_pane_session(cx: WindowCx?, pane_id: number)
	if cx == nil or not get_runtime().get_hooks() then
		return
	end
	local now = get_runtime().now_ms()
	if not can_start_probe(pane_probes[pane_id], now, false) then
		return
	end

	local slot: ProbeSlot = { status = "inflight", last_ms = now, throttle_ms = const.PROBE_RETRY_THROTTLE_MS }
	pane_probes[pane_id] = slot
	local fs_exists_fn = get_runtime().fs_exists()

	local ok_spawn = agent_probe.run_tern_inspect(cx, function(panes: { any }?, _err: string?, cur_cx: WindowCx?)
		slot.status = "idle"
		if panes and cur_cx then
			agent_probe.apply_inspect_panes_snapshot(cur_cx, panes, fs_exists_fn, pane_id)
		end
	end)
	if not ok_spawn then
		slot.status = "idle"
	end
end

return agent_probe
