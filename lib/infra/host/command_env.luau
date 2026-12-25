--!strict
-- Layer 4: 命令层公共运行时端口、CardSnapshot 投影、看板/窗格辅助与 Tern Session 编排。

local config = require("../../domain/config")
local const = require("../../domain/const")
local pane_registry = require("./pane_registry")
local path_util = require("../../domain/path_util")
local state = require("../../domain/state")
local status = require("../../domain/status")
local task_format = require("../../domain/task_format")
local text = require("../../domain/text")
local worktree_index = require("../../domain/worktree_index")

local command_env = {}

export type PaneRegistry = pane_registry.PaneRegistry

export type ProcessResult = {
	status: number,
	stdout: string,
	stderr: string,
	timed_out: boolean,
}

export type ProcessRunner<C> = (
	argv: { string },
	opts: { cwd: string?, env: { [string]: string }?, timeout_ms: number? },
	cb: (res: ProcessResult, cx: C?) -> ()
) -> ()

export type SpawnExit = {
	pid: number,
	status: number,
	stderr: string,
}

export type SpawnOptions<C> = {
	cwd: string?,
	env: { [string]: string }?,
	split: ("lines" | "chunks")?,
	stdout: ((data: string, cx: C?) -> ())?,
	stderr: ((data: string, cx: C?) -> ())?,
	exit: ((result: SpawnExit, cx: C?) -> ())?,
}

export type SpawnHandle = {
	pid: number,
	kill: (self: any, signal: ("terminate" | "interrupt" | "kill")?) -> (),
}

export type ProcessSpawner<C> = (argv: { string }, opts: SpawnOptions<C>) -> SpawnHandle
export type TimerFn<C> = (ms: number, fn: (cx: C?) -> ()) -> ()

local function detect_initial_home(): string
	if tern and tern.getenv then
		local is_win = tern.runtime ~= nil and tern.runtime.os == "windows"
		local order = if is_win then { "USERPROFILE", "HOME" } else { "HOME", "USERPROFILE" }
		for _, key in ipairs(order) do
			local ok, val = pcall(tern.getenv, key)
			if ok and type(val) == "string" and val ~= "" then
				return path_util.normalize(val)
			end
		end
		if is_win then
			local ok_d, d = pcall(tern.getenv, "HOMEDRIVE")
			local ok_p, p = pcall(tern.getenv, "HOMEPATH")
			if ok_d and ok_p and type(d) == "string" and d ~= "" and type(p) == "string" and p ~= "" then
				return path_util.normalize(d .. p)
			end
		end
	end
	return ""
end

command_env.panes = pane_registry.new()
command_env.cached_home = detect_initial_home()
command_env.cached_shell_path = ""

export type DraftManagerPort = {
	snapshot_candidate_dirs: (self: DraftManagerPort, candidate_dirs: { string }) -> { [string]: { [string]: boolean } },
	register_draft: (self: DraftManagerPort, spec: any, cx: WindowCx?) -> (),
	observe_pane_session_file: ((self: DraftManagerPort, pane: number, session_file: string) -> ())?,
	on_pane_session_file: (self: DraftManagerPort, pane: number, session_file: string, cx: WindowCx?) -> boolean,
}

export type OrchestratorHooks = {
	register_or_refresh_project: (root: string) -> (state.ProjectState?, string?),
	resolve_active_project: (cx: WindowCx) -> state.ProjectState?,
	run_project_scan: (proj: state.ProjectState, cx: WindowCx?, on_done: ((res: any, done_cx: WindowCx?) -> ())?) -> (),
	publish_agent_states: ((cx: WindowCx?) -> ())?,
	draft_manager: DraftManagerPort,
	process_run: ProcessRunner<WindowCx>?,
	process_spawn: ProcessSpawner<WindowCx>?,
	timer: TimerFn<WindowCx>?,
	now_ms: (() -> number)?,
	kv_get: ((string) -> any)?,
	kv_set: ((string, any) -> ())?,
	fs_exists: ((string) -> boolean)?,
	fs_list: ((string) -> { string })?,
	fs_read: ((string, number?) -> string)?,
	fs_mkdir: ((string) -> ())?,
	fs_remove: ((string) -> ())?,
}

export type CardSnapshot = {
	id_key: string,
	card_id: string,
	task_id: string,
	lane: string,
	raw_text: string,
	clean_title: string?,
	body: string,
	tags: { string },
	created: string?,
	due: string?,
	source_path: string?,
	source_line: number,
}

export type PreparedCardSession = {
	proj: state.ProjectState,
	id_key: string,
	task_id: string,
	visible_lane: string,
	mapped_target: config.TagTernSessionTarget?,
	tern_session_plan: config.TernSessionPlan?,
	agent_cwd: string,
	prompt: string,
	model: string?,
	omp_command: string,
	source_agent_pane: number?,
	source_agent_cwd: string?,
	source_session_id: string?,
}

export type PrepareCardOptions = {
	check_worktree_busy: boolean?,
	allow_linked_agent_pane: boolean?,
}

export type AppPorts = {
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
	get_card_detail_async: ((
		proj: state.ProjectState,
		id_key: string,
		cx: WindowCx?,
		on_done: (card: task_format.SourceTask?, next_cx: WindowCx?, ok: boolean?) -> ()
	) -> ())?,
	build_omp_start_command: ((model: string?) -> (string?, string?))?,
	kv_get: (key: string) -> any,
}

local hooks: OrchestratorHooks? = nil
local app_ports: AppPorts? = nil

function command_env.set_hooks(h: OrchestratorHooks)
	hooks = h
end

function command_env.get_hooks(): OrchestratorHooks?
	return hooks
end

function command_env.set_app_ports(ports: AppPorts?)
	app_ports = ports
end

function command_env.get_app_ports(): AppPorts
	if app_ports == nil then
		error("command_env: app ports not configured; call command_env.set_app_ports()")
	end
	return app_ports
end

function command_env.process_run(): any
	return if hooks and hooks.process_run then hooks.process_run else (tern.process.run :: any)
end

function command_env.wt_exec_backends(): (ProcessSpawner<WindowCx>?, ProcessRunner<WindowCx>?)
	if hooks and hooks.process_spawn ~= nil then
		return hooks.process_spawn, nil
	end
	if hooks and hooks.process_run ~= nil then
		return nil, hooks.process_run
	end
	if tern and tern.process and tern.process.spawn then
		return (tern.process.spawn :: any), nil
	end
	return nil, (tern.process.run :: any)
end

function command_env.timer(): TimerFn<WindowCx>?
	if hooks and hooks.timer ~= nil then
		return hooks.timer
	end
	local t: any = tern
	if t and t.timer then
		return function(ms: number, fn: (cx: WindowCx?) -> ())
			local rt: any = tern
			rt.timer(ms, fn)
		end
	end
	return nil
end

function command_env.now_ms(): number
	if hooks and hooks.now_ms ~= nil then
		return hooks.now_ms()
	end
	if tern and tern.now then
		return tern.now()
	end
	return os.time() * 1000
end

-- 跨进程/跨重启持久化到 `tern.kv` 的时间戳必须使用墙钟毫秒，不能使用进程内重置的单调时钟 `tern.now()`。
function command_env.wall_now_ms(): number
	if hooks and hooks.now_ms ~= nil then
		return hooks.now_ms()
	end
	return os.time() * 1000
end

function command_env.kv_ops(): (((string) -> any)?, ((string, any) -> ())?)
	local kv_get = if hooks then hooks.kv_get else nil
	local kv_set = if hooks then hooks.kv_set else nil
	return kv_get, kv_set
end

local function is_existing_dir(path: string): boolean
	local norm = path_util.normalize(path)
	if norm == "" then
		return false
	end
	local ok, entries = pcall(command_env.fs_list(), norm)
	return ok and type(entries) == "table"
end

function command_env.kv_get(key: string): any
	local kv_get = if hooks then hooks.kv_get else nil
	if kv_get ~= nil then
		local ok, val = pcall(kv_get, key)
		return if ok then val else nil
	end
	return command_env.get_app_ports().kv_get(key)
end

function command_env.get_panes(cx: WindowCx?): { PaneInfo }?
	if not cx or not cx.session or not cx.session.panes then
		return nil
	end
	local ok, panes = pcall(function()
		return cx.session:panes()
	end)
	return if ok and type(panes) == "table" then panes else nil
end

function command_env.get_tabs(cx: WindowCx?): { TabInfo }?
	if not cx or not cx.session or not cx.session.tabs then
		return nil
	end
	local ok, tabs = pcall(function()
		return cx.session:tabs()
	end)
	return if ok and type(tabs) == "table" then tabs else nil
end

function command_env.fs_exists(): (string) -> boolean
	return if hooks and hooks.fs_exists then hooks.fs_exists else tern.fs.exists
end

function command_env.fs_list(): (string) -> { string }
	return if hooks and hooks.fs_list then hooks.fs_list else tern.fs.list
end

function command_env.fs_read(): (string, number?) -> string
	return if hooks and hooks.fs_read then hooks.fs_read else tern.fs.read
end

function command_env.fs_mkdir(): (string) -> ()
	if hooks and hooks.fs_mkdir then
		return hooks.fs_mkdir
	end
	if tern and tern.fs and tern.fs.mkdir then
		return tern.fs.mkdir
	end
	return function(_path: string) end
end

function command_env.fs_remove(): (string) -> ()
	return if hooks and hooks.fs_remove then hooks.fs_remove else tern.fs.remove
end

function command_env.json_decode(): (string) -> any
	return tern.json.decode
end

local last_published_project_status_sig: string? = nil

function command_env.publish_board_project_status(kv_set: ((string, any) -> ())?)
	local set_fn = kv_set or (if tern and tern.kv then tern.kv.set else nil)
	if not set_fn then
		return
	end
	local payload: { [string]: { wt_state: string, wt_progress: string? } } = {}
	local sig_parts: { string } = {}
	for pid, proj in pairs(state.projects_by_pid) do
		if proj.wt_state == "Wt_Creating" or proj.wt_state == "Wt_Merging" then
			local prog = if type(proj.wt_progress) == "string" and proj.wt_progress ~= ""
				then proj.wt_progress
				else nil
			payload[pid] = {
				wt_state = proj.wt_state,
				wt_progress = prog,
			}
			table.insert(sig_parts, pid .. "=" .. proj.wt_state .. ":" .. (prog or ""))
		end
	end
	table.sort(sig_parts)
	local sig = table.concat(sig_parts, "|")
	if kv_set == nil and sig == last_published_project_status_sig then
		return
	end
	if kv_set == nil then
		last_published_project_status_sig = sig
	end
	pcall(set_fn, const.KV_BOARD_PROJECT_STATUS, payload)
end

function command_env.refresh_chrome()
	command_env.publish_board_project_status()
	if tern and tern.chrome and tern.chrome.refresh then
		pcall(tern.chrome.refresh)
	end
end

-- 将回调延后到下一个时间片，避免同步操作超限 Tern 50ms 窗口预算；无 timer 能力时直接同步执行。
function command_env.schedule_yield(ms: number, fallback_cx: WindowCx?, fn: (WindowCx?) -> ())
	local timer_fn = command_env.timer()
	if timer_fn then
		timer_fn(ms, function(next_cx: WindowCx?)
			fn(next_cx or fallback_cx)
		end)
	else
		fn(fallback_cx)
	end
end

function command_env.find_pane_info(cx: WindowCx, pane_id: number?): PaneInfo?
	if pane_id == nil then
		return nil
	end
	local ok, p = pcall(function()
		return cx.session:pane(pane_id)
	end)
	return if ok and type(p) == "table" then p else nil
end

function command_env.refresh_omp_agent_panes(cx: WindowCx?, target_pane: number?): boolean
	if not cx then
		return false
	end
	local omp_agent_panes = command_env.panes.omp_agent_panes
	local changed = false
	local positive_by_cmd: { [number]: boolean } = {}
	local now: number? = nil

	-- 启动/恢复 omp 宽限期内，`ab.command`（如 `/bin/zsh`）或尚未切换到 `omp.session` 的 `surface.role`
	-- 均不得把预标记的 `omp_agent_panes[pane_id]` 覆写为 false。
	local function apply_omp_flag(pane_id: number, is_omp: boolean)
		if not is_omp and omp_agent_panes[pane_id] == true then
			if now == nil then
				now = command_env.now_ms()
			end
			if command_env.panes:has_pending_session_bind(pane_id, now :: number) then
				return
			end
		end
		if omp_agent_panes[pane_id] ~= is_omp then
			omp_agent_panes[pane_id] = is_omp
			changed = true
		end
	end

	if cx.agents and cx.agents.list then
		local ok_a, list = pcall(function()
			return cx.agents:list()
		end)
		if ok_a and type(list) == "table" then
			for _, ab in ipairs(list) do
				if
					type(ab) == "table"
					and type(ab.pane) == "number"
					and type(ab.command) == "string"
					and ab.command ~= ""
				then
					local is_omp = status.is_omp_command_string(ab.command)
					if is_omp then
						positive_by_cmd[ab.pane] = true
					end
					apply_omp_flag(ab.pane, is_omp)
				end
			end
		end
	end

	if target_pane ~= nil and not positive_by_cmd[target_pane] and cx.session and cx.session.surface then
		local ok_s, tree = pcall(function()
			return cx.session:surface(target_pane, { nodes = 16, depth = 2, max_chars = 32 })
		end)
		if ok_s and type(tree) == "table" and type((tree :: any).surface) == "table" then
			local role = (tree :: any).surface.role
			if type(role) == "string" and role ~= "" then
				apply_omp_flag(target_pane, role == "omp.session")
			end
		end
	end
	return changed
end

function command_env.sync_agent_tab_colors_for<P>(
	cx: WindowCx?,
	projects_by_pid: { [string]: P },
	omp_agent_panes: { [number]: boolean }?,
	linked_task_by_pane: { [number]: string }?,
	managed_tab_colors: { [number]: string }
)
	if not cx or not cx.session or not cx.layout then
		return
	end
	local ok_t, tabs = pcall(function()
		return cx.session:tabs()
	end)
	local ok_p, panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok_t or type(tabs) ~= "table" or not ok_p or type(panes) ~= "table" then
		return
	end

	local actions, active_tabs = status.plan_agent_tab_colors(
		tabs :: { status.TabLike },
		panes :: { status.PaneLike },
		projects_by_pid,
		omp_agent_panes,
		linked_task_by_pane,
		managed_tab_colors,
		state.worktree_index
	)
	for tab_id, _ in pairs(managed_tab_colors) do
		if not active_tabs[tab_id] then
			managed_tab_colors[tab_id] = nil
		end
	end
	for _, act in ipairs(actions) do
		local ok_c = pcall(function()
			cx.layout:color_tab(act.tab, act.color :: TabColor?)
		end)
		if ok_c then
			managed_tab_colors[act.tab] = act.color :: any
		end
	end
end

function command_env.sync_agent_tab_colors(cx: WindowCx?)
	if cx == nil then
		return
	end
	command_env.sync_agent_tab_colors_for(
		cx,
		state.projects_by_pid,
		command_env.panes.omp_agent_panes,
		command_env.panes.linked_task_by_pane,
		command_env.panes.managed_tab_colors
	)
	if hooks and hooks.publish_agent_states then
		hooks.publish_agent_states(cx)
	end
end

function command_env.bind_agent_pane_and_sync(
	cx: WindowCx?,
	session_id: string,
	pane_id: number,
	owner_id: string?
)
	command_env.panes:bind_agent_pane(session_id, pane_id)
	command_env.panes:set_pane_linked_task(pane_id, owner_id)
	command_env.panes.omp_agent_panes[pane_id] = true
	command_env.panes:mark_pending_session_bind(pane_id, command_env.now_ms() + const.PENDING_SESSION_BIND_GRACE_MS)
	command_env.refresh_chrome()
	command_env.sync_agent_tab_colors(cx)
end

function command_env.update_wt_live_progress(proj: state.ProjectState, progress: string)
	if not state.set_wt_progress(proj, progress) then
		return
	end
	local now = command_env.now_ms()
	if now - proj.wt_last_progress_ms >= const.WT_PROGRESS_REFRESH_MS then
		proj.wt_last_progress_ms = now
		command_env.refresh_chrome()
	end
end

function command_env.toast_worktree_busy(cx: WindowCx, busy_op: string?, default_kind: string?)
	local effective = busy_op or default_kind or "creating"
	if effective == "merging" then
		cx:toast("info", "已有 Worktree 合并正在进行", "请等待当前 Worktree 合并完成。")
	else
		cx:toast("info", "已有 Worktree 创建正在进行", "请等待当前 Worktree 创建完成。")
	end
end

-- 统一卡片字段投影（基于外部源任务 SourceTask 与轻量泳道镜像），供各命令共享。
function command_env.project_card(
	proj: state.ProjectState,
	id_key: string,
	src_task: task_format.SourceTask?,
	fallback_tags: { string }?,
	default_lane: string?
): CardSnapshot
	local lane_meta = if type(proj.card_lanes) == "table" then proj.card_lanes[id_key] else nil
	local card_id = if src_task and src_task.id
		then src_task.id
		elseif lane_meta and lane_meta.id then lane_meta.id
		else id_key:upper()
	local lane = if src_task and src_task.lane ~= ""
		then src_task.lane
		elseif lane_meta and lane_meta.lane ~= "" then lane_meta.lane
		else (default_lane or "Backlog")
	local raw_text = if src_task then src_task.raw_text else ""
	local body = if src_task and src_task.body ~= "" then src_task.body else ""
	local tags = if fallback_tags ~= nil
		then fallback_tags
		elseif src_task then src_task.tags
		else {}
	local clean_title = if src_task then src_task.clean_title else nil
	local source_path = if src_task and src_task.path ~= "" then src_task.path else nil

	return {
		id_key = id_key,
		card_id = card_id,
		task_id = text.default_branch_for_card(card_id, id_key),
		lane = lane,
		raw_text = raw_text,
		clean_title = clean_title,
		body = body,
		tags = tags,
		created = if src_task then src_task.created else nil,
		due = if src_task then src_task.due else nil,
		source_path = source_path,
		source_line = if src_task then src_task.line else 1,
	}
end

local function find_card_by_task_id(
	proj: state.ProjectState,
	task_id: string
): (string?, task_format.SourceTask?)
	local key = task_id:lower()
	for id_key, src in pairs(proj.src_map) do
		if id_key == key or (src.id and src.id:lower() == key) then
			return id_key, src
		end
	end
	if type(proj.card_lanes) == "table" then
		for id_key, meta in pairs(proj.card_lanes) do
			if id_key == key or (meta.id and meta.id:lower() == key) then
				return id_key, proj.src_map[id_key]
			end
		end
	end
	return nil, nil
end

function command_env.resolve_card_snapshot_by_id_async(
	proj: state.ProjectState,
	id_key: string,
	cx: WindowCx?,
	on_done: (
		norm_key: string?,
		snap: CardSnapshot?,
		src_task: task_format.SourceTask?,
		next_cx: WindowCx?
	) -> ()
)
	local norm_key = id_key:lower()
	local ports = command_env.get_app_ports()
	if ports.get_card_detail_async ~= nil then
		ports.get_card_detail_async(
			proj,
			norm_key,
			cx,
			function(fetched: task_format.SourceTask?, next_cx: WindowCx?, ok: boolean?)
				if fetched ~= nil then
					proj.src_map[norm_key] = fetched
				elseif ok == true then
					proj.src_map[norm_key] = nil
					on_done(nil, nil, nil, next_cx)
					return
				end
				local src_task = fetched or proj.src_map[norm_key]
				if not src_task then
					on_done(nil, nil, nil, next_cx)
					return
				end
				local snap = command_env.project_card(proj, norm_key, src_task, nil)
				proj.last_selected_id_key = norm_key
				proj.last_selected_tags = snap.tags
				on_done(norm_key, snap, src_task, next_cx)
			end
		)
		return
	end
	local rk, snap, src_task = command_env.resolve_card_snapshot_by_id(proj, norm_key)
	on_done(rk, snap, src_task, cx)
end

function command_env.resolve_card_snapshot_by_id(
	proj: state.ProjectState,
	id_key: string
): (string?, CardSnapshot?, task_format.SourceTask?)
	local norm_key = id_key:lower()
	local src_task = proj.src_map[norm_key]
	if not src_task then
		return nil, nil, nil
	end
	local snap = command_env.project_card(proj, norm_key, src_task, nil)
	proj.last_selected_id_key = norm_key
	proj.last_selected_tags = snap.tags
	return norm_key, snap, src_task
end

function command_env.focused_linked_agent_pane(cx: WindowCx): number?
	local pane = command_env.find_pane_info(cx, cx.session:focused())
	if not pane or pane.kind ~= "agent" or status.is_remote_pane(pane :: any) then
		return nil
	end
	local task_id = command_env.panes.linked_task_by_pane[pane.pane]
	if not task_id or task_id == "" then
		return nil
	end
	return pane.pane
end

function command_env.resolve_linked_task_for_agent_pane(
	cx: WindowCx
): (state.ProjectState?, string?, task_format.SourceTask?, { string }?)
	local pane = command_env.find_pane_info(cx, cx.session:focused())
	if not pane or pane.kind ~= "agent" or status.is_remote_pane(pane :: any) then
		return nil, nil, nil, nil
	end
	local task_id = command_env.panes.linked_task_by_pane[pane.pane]
	if not task_id or task_id == "" then
		return nil, nil, nil, nil
	end
	local matches = status.match_projects_for_agent_cwd(pane.cwd, state.projects_by_pid, state.worktree_index)
	for _, m in ipairs(matches) do
		local id_key, src_task = find_card_by_task_id(m.proj, task_id)
		if id_key then
			local tags = if src_task then src_task.tags else {}
			return m.proj, id_key, src_task, tags
		end
	end
	return nil, nil, nil, nil
end

function command_env.get_focused_context(cx: WindowCx): (PaneInfo?, { PaneInfo }?, { TabInfo }?)
	local focused_id = cx.session:focused()
	local focused_info = command_env.find_pane_info(cx, focused_id)
	return focused_info, command_env.get_panes(cx), command_env.get_tabs(cx)
end

function command_env.focus_existing_pane_across_sessions(cx: WindowCx, pane_id: number)
	pcall(function()
		if cx.session and cx.session.tab_of and cx.session.tabs and cx.sessions and cx.sessions.switch then
			local tab_id = cx.session:tab_of(pane_id)
			if tab_id ~= nil then
				for _, t in ipairs(cx.session:tabs()) do
					if t.id == tab_id and t.session ~= nil then
						cx.sessions:switch(t.session)
						break
					end
				end
			end
		end
	end)
	cx.layout:focus(pane_id)
end

function command_env.close_pane_and_untrack(cx: WindowCx?, pane_id: number)
	if cx and cx.layout and cx.layout.close then
		pcall(function()
			cx.layout:close(pane_id)
		end)
	end
	command_env.panes:unbind_agent_pane_by_pane(pane_id)
end

function command_env.close_card_session_panes(
	cx: WindowCx?,
	body: string,
	branch_filter: string?,
	repo_cwd: string?,
	extra_pane_id: number?,
	worktree_path: string?
): { [number]: boolean }
	local closed: { [number]: boolean } = {}
	local card_session_keys: { [string]: boolean } = {}
	for _, link in ipairs(task_format.extract_session_links(body)) do
		local key = text.normalize_session_id(link.session_id)
		if key ~= nil then
			card_session_keys[key] = true
		end
		if branch_filter == nil or link.worktree_branch == branch_filter then
			if key ~= nil then
				local pane_id = command_env.panes.live_panes[key]
				if pane_id ~= nil then
					command_env.panes.live_panes[key] = nil
					if not closed[pane_id] then
						closed[pane_id] = true
						command_env.close_pane_and_untrack(cx, pane_id)
					end
				end
				-- 重载后仅经 `agent_probe` 写入 `pane_session_ids` 的存活窗格也必须一并关闭与解绑。
				local probed_panes: { number } = {}
				for pid_pane, sid in pairs(command_env.panes.pane_session_ids) do
					if sid == key and not closed[pid_pane] then
						table.insert(probed_panes, pid_pane)
					end
				end
				for _, pid_pane in ipairs(probed_panes) do
					closed[pid_pane] = true
					command_env.close_pane_and_untrack(cx, pid_pane)
				end
			end
		end
	end
	local target_wt_path: string? = if type(worktree_path) == "string" and text.trim(worktree_path) ~= ""
		then path_util.normalize(text.trim(worktree_path))
		else nil
	if target_wt_path == nil and branch_filter ~= nil and repo_cwd ~= nil then
		local wt_entry = worktree_index.find_by_branch(state.worktree_index, repo_cwd, branch_filter)
		if wt_entry ~= nil then
			target_wt_path = wt_entry.path
		end
	end
	if target_wt_path ~= nil then
		local panes = command_env.get_panes(cx)
		if panes then
			for _, p in ipairs(panes) do
				if
					type(p) == "table"
					and type(p.pane) == "number"
					and not closed[p.pane]
					and not status.is_remote_pane(p :: any)
					and (p.kind == "agent" or p.kind == "terminal")
				then
					local bound_to_other_task = false
					if p.kind == "agent" and command_env.panes.linked_task_by_pane[p.pane] ~= nil then
						local p_sid = text.normalize_session_id(command_env.panes.pane_session_ids[p.pane])
						if p_sid == nil or not card_session_keys[p_sid] then
							bound_to_other_task = true
						end
					end
					if not bound_to_other_task and path_util.is_path_inside_dir(p.cwd, target_wt_path) then
						closed[p.pane] = true
						command_env.close_pane_and_untrack(cx, p.pane)
					end
				end
			end
		end
	end
	if extra_pane_id ~= nil and not closed[extra_pane_id] then
		closed[extra_pane_id] = true
		command_env.close_pane_and_untrack(cx, extra_pane_id)
	end
	return closed
end

function command_env.read_board_pane_pids(): { [string]: string }?
	local raw = command_env.kv_get(const.KV_BOARD_PANES)
	return if type(raw) == "table" then (raw :: { [string]: string }) else nil
end

function command_env.read_board_selection_for_pane(
	pane_id: number?
): { pid: string?, root: string?, id_key: string? }?
	if pane_id == nil then
		return nil
	end
	local raw = command_env.kv_get(const.KV_BOARD_SELECTIONS)
	if type(raw) ~= "table" then
		return nil
	end
	local entry = raw[tostring(pane_id)]
	if type(entry) == "string" and entry ~= "" then
		return { id_key = entry:lower() }
	end
	if type(entry) == "table" then
		local id_k = if type(entry.id_key) == "string" and entry.id_key ~= "" then entry.id_key:lower() else nil
		local pid = if type(entry.pid) == "string" and entry.pid ~= "" then entry.pid else nil
		local root = if type(entry.root) == "string" and entry.root ~= "" then entry.root else nil
		return { pid = pid, root = root, id_key = id_k }
	end
	return nil
end

function command_env.prepare_card_snapshot_for_agent_silent(
	cx: WindowCx,
	proj: state.ProjectState,
	id_key: string,
	snap: CardSnapshot
): (PreparedCardSession?, string?, string?)
	local ok_target, mapped_target, tern_session_plan, agent_cwd, err_title, err_detail =
		command_env.resolve_and_validate_card_tern_session_with_error(cx, proj.cfg, snap.tags)
	if not ok_target then
		return nil, err_title, err_detail
	end
	local props = task_format.parse_properties(snap.raw_text, nil)
	local build_start_fn = command_env.get_app_ports().build_omp_start_command
	local omp_cmd: string? = "omp"
	local model_err: string? = nil
	if build_start_fn ~= nil then
		omp_cmd, model_err = build_start_fn(props.model)
	elseif props.model ~= nil then
		local ok_model, err_m = task_format.validate_model_spec(props.model)
		if not ok_model then
			omp_cmd, model_err = nil, err_m
		end
	end
	if not omp_cmd then
		return nil, "模型配置无效", model_err
	end
	return {
		proj = proj,
		id_key = id_key,
		task_id = snap.task_id,
		visible_lane = snap.lane,
		mapped_target = mapped_target,
		tern_session_plan = tern_session_plan,
		agent_cwd = agent_cwd,
		prompt = task_format.compose_agent_prompt(props.clean_title, snap.body),
		model = props.model,
		omp_command = omp_cmd,
		source_agent_pane = nil,
		source_agent_cwd = nil,
		source_session_id = nil,
	},
		nil,
		nil
end

function command_env.prepare_card_snapshot_for_agent(
	cx: WindowCx,
	proj: state.ProjectState,
	id_key: string,
	snap: CardSnapshot
): PreparedCardSession?
	local prep, err_title, err_detail =
		command_env.prepare_card_snapshot_for_agent_silent(cx, proj, id_key, snap)
	if not prep then
		cx:toast("error", err_title or "目标 Tern 会话不可用", err_detail or "")
		return nil
	end
	return prep
end

-- 定位当前聚焦看板中选中的卡片（经 KV_BOARD_SELECTIONS 或 last_selected_id_key）；若配置了 Host Sync Engine `get_card_detail_async`，按需拉取权威 `SourceTask`。
function command_env.find_and_ensure_selected_card_async(
	cx: WindowCx,
	on_done: (
		proj: state.ProjectState?,
		id_key: string?,
		src_task: task_format.SourceTask?,
		tags: { string }?,
		next_cx: WindowCx?
	) -> ()
)
	if not hooks then
		on_done(nil, nil, nil, nil, cx)
		return
	end
	local proj = hooks.resolve_active_project(cx)
	if not proj then
		on_done(nil, nil, nil, nil, cx)
		return
	end

	local focused_info = command_env.find_pane_info(cx, cx.session:focused())
	local id_key: string? = nil
	if focused_info ~= nil and status.is_board_pane(focused_info :: any) then
		local sel = command_env.read_board_selection_for_pane(focused_info.pane)
		if sel and (sel.pid == nil or sel.pid == proj.cfg.pid) and sel.id_key and sel.id_key ~= "" then
			id_key = sel.id_key
		end
	elseif proj.last_selected_id_key and proj.last_selected_id_key ~= "" then
		id_key = proj.last_selected_id_key
	end

	if not id_key then
		on_done(proj, nil, nil, nil, cx)
		return
	end

	local detail_fn = command_env.get_app_ports().get_card_detail_async
	if detail_fn ~= nil then
		detail_fn(
			proj,
			id_key,
			cx,
			function(fetched_task: task_format.SourceTask?, next_cx: WindowCx?, ok: boolean?)
				if fetched_task ~= nil then
					proj.src_map[id_key] = fetched_task
				elseif ok == true then
					proj.src_map[id_key] = nil
					on_done(proj, id_key, nil, nil, next_cx or cx)
					return
				end
				local src_task = fetched_task or proj.src_map[id_key]
				local tags = if src_task then src_task.tags else (proj.last_selected_tags or {})
				proj.last_selected_id_key = id_key
				proj.last_selected_tags = tags
				on_done(proj, id_key, src_task, tags, next_cx or cx)
			end
		)
		return
	end

	local src_task = proj.src_map[id_key]
	local tags = if src_task then src_task.tags else (proj.last_selected_tags or {})
	proj.last_selected_id_key = id_key
	proj.last_selected_tags = tags
	on_done(proj, id_key, src_task, tags, cx)
end

-- 优先从已关联任务的聚焦 Agent Pane 解析目标卡片（若关联失效则清理并提示中止），否则回退到当前看板选中卡片。
function command_env.resolve_focused_or_selected_card_async(
	cx: WindowCx,
	on_done: (
		aborted: boolean,
		linked_pane: number?,
		proj: state.ProjectState?,
		id_key: string?,
		src_task: task_format.SourceTask?,
		tags: { string }?,
		next_cx: WindowCx?
	) -> ()
)
	local linked_pane = command_env.focused_linked_agent_pane(cx)
	if linked_pane ~= nil then
		local proj, id_key, src_task, card_tags = command_env.resolve_linked_task_for_agent_pane(cx)
		if not proj then
			command_env.panes:set_pane_linked_task(linked_pane, nil)
			command_env.refresh_chrome()
			command_env.sync_agent_tab_colors(cx)
			cx:toast("info", "未找到关联任务", "请在看板点击「同步」刷新看板。")
			on_done(true, linked_pane, nil, nil, nil, nil, cx)
			return
		end
		if id_key then
			local detail_fn = command_env.get_app_ports().get_card_detail_async
			if detail_fn ~= nil then
				detail_fn(
					proj,
					id_key,
					cx,
					function(fetched_task: task_format.SourceTask?, next_cx: WindowCx?, ok: boolean?)
						if fetched_task ~= nil then
							proj.src_map[id_key] = fetched_task
						elseif ok == true then
							proj.src_map[id_key] = nil
							on_done(false, linked_pane, proj, id_key, nil, nil, next_cx or cx)
							return
						end
						local eff_src = fetched_task or proj.src_map[id_key] or src_task
						local eff_tags = if eff_src then eff_src.tags else card_tags
						on_done(false, linked_pane, proj, id_key, eff_src, eff_tags, next_cx or cx)
					end
				)
				return
			end
			on_done(false, linked_pane, proj, id_key, src_task, card_tags, cx)
			return
		end
	end
	command_env.find_and_ensure_selected_card_async(cx, function(proj, id_key, src_task, card_tags, next_cx)
		on_done(false, linked_pane, proj, id_key, src_task, card_tags, next_cx or cx)
	end)
end

function command_env.is_agent_pane_working(cx: WindowCx?, pane_id: number): boolean
	if not cx or not cx.agents or not cx.agents.list then
		return false
	end
	local ok_l, list = pcall(function()
		return cx.agents:list()
	end)
	if ok_l and type(list) == "table" then
		for _, item in ipairs(list) do
			if type(item) == "table" and item.pane == pane_id and item.state == "working" then
				return true
			end
		end
	end
	return false
end

-- 解析卡片对应工作目录并校验存在性（供会话选择、Worktree 合并等无需切换 Tern 会话的命令复用）。
function command_env.resolve_card_agent_cwd(
	cx: WindowCx,
	cfg: config.BoardConfig,
	card_tags: { string },
	missing_dir_title: string?
): string?
	local res = config.resolve_card_tag_session(cfg, card_tags)
	if res.status == "conflict" or res.status == "invalid" then
		cx:toast("error", "标签 Tern 会话映射错误", tostring(res.error))
		return nil
	end
	local cwd = if res.status == "match" and res.target and res.target.cwd ~= ""
		then res.target.cwd
		else cfg.agent_cwd
	if not is_existing_dir(cwd) then
		cx:toast("error", missing_dir_title or "未找到 Agent 工作目录", cwd)
		return nil
	end
	return cwd
end

-- 查询并规划 `agent.tag_sessions` 对应的 Tern Session 动作（`stay` | `switch` | `create`）。
function command_env.query_tern_session_plan(
	cx: WindowCx,
	target: config.TagTernSessionTarget
): (config.TernSessionPlan?, string?)
	if not is_existing_dir(target.cwd) then
		return nil, "工作目录不存在：" .. target.cwd
	end
	local ok_c, cur_sess = pcall(function()
		return cx.sessions:current()
	end)
	local ok_l, all_sess = pcall(function()
		return cx.sessions:list()
	end)
	local ok_h, all_hosts = pcall(function()
		return cx.hosts:list()
	end)
	local plan = config.plan_tern_session_for_target(
		target,
		if ok_c then cur_sess :: any else nil,
		if ok_l then all_sess :: any else nil,
		if ok_h then all_hosts :: any else nil
	)
	return plan, nil
end

function command_env.apply_tern_session_plan(
	cx: WindowCx,
	target: config.TagTernSessionTarget?,
	plan: config.TernSessionPlan?,
	silent: boolean?
): (boolean, string?, string?)
	if not target or not plan then
		return true, nil, nil
	end
	if plan.action == "stay" then
		return true, nil, nil
	elseif plan.action == "switch" then
		local ok_sw, sw_err = pcall(function()
			cx.sessions:switch(plan.session_id or plan.session_name)
		end)
		if not ok_sw then
			local detail = tostring(sw_err)
			if silent ~= true then
				cx:toast("error", "切换 Tern 会话失败", detail)
			end
			return false, "切换 Tern 会话失败", detail
		end
		return true, nil, nil
	elseif plan.action == "create" then
		local ok_cr, cr_err = pcall(function()
			cx.sessions:create({ name = plan.session_name, cwd = plan.cwd })
		end)
		if not ok_cr then
			local detail = tostring(cr_err)
			if silent ~= true then
				cx:toast("error", "创建 Tern 会话失败", detail)
			end
			return false, "创建 Tern 会话失败", detail
		end
		return true, nil, nil
	end
	return true, nil, nil
end

-- 统一执行 Tern Session 切换并在 `switch`/`create` 后让出 1ms 定时器复验 `stay`，
-- 防止 50ms hook 预算超支或切会异步生效前把终端起在错误 Session。
function command_env.run_after_tern_session_plan(
	cx: WindowCx,
	target: config.TagTernSessionTarget?,
	plan: config.TernSessionPlan?,
	on_ready: (active_cx: WindowCx) -> boolean?,
	on_abort: ((err_title: string, err_detail: string, active_cx: WindowCx) -> ())?,
	silent_apply: boolean?
): boolean
	local ok_apply, apply_err_title, apply_err_detail =
		command_env.apply_tern_session_plan(cx, target, plan, silent_apply)
	if not ok_apply then
		if on_abort then
			on_abort(apply_err_title or "切换 Tern 会话失败", apply_err_detail or "", cx)
		end
		return false
	end

	local switched_session = plan ~= nil and (plan.action == "switch" or plan.action == "create")
	local timer_fn = if switched_session then command_env.timer() else nil
	if timer_fn then
		timer_fn(1, function(next_cx: WindowCx?)
			local active_cx = next_cx or cx
			if target ~= nil then
				local verify_plan, verify_err = command_env.query_tern_session_plan(active_cx, target)
				if verify_err ~= nil or verify_plan == nil or verify_plan.action ~= "stay" then
					local detail = if verify_err ~= nil
						then tostring(verify_err)
						else string.format(
							"在启动「%s」的 Agent 前，当前活跃的 Tern 会话已发生切换。",
							target.session
						)
					if on_abort then
						on_abort("目标 Tern 会话已变更", detail, active_cx)
					else
						active_cx:toast("error", "目标 Tern 会话已变更", detail)
					end
					return
				end
			end
			on_ready(active_cx)
		end)
		return true
	end
	local res = on_ready(cx)
	return res ~= false
end

function command_env.resolve_and_validate_card_tern_session_with_error(
	cx: WindowCx,
	cfg: config.BoardConfig,
	card_tags: { string }
): (boolean, config.TagTernSessionTarget?, config.TernSessionPlan?, string, string?, string?)
	local res = config.resolve_card_tag_session(cfg, card_tags)
	if res.status == "conflict" or res.status == "invalid" then
		return false, nil, nil, cfg.agent_cwd, "标签 Tern 会话映射错误", tostring(res.error)
	end
	if res.status == "match" and res.target then
		local plan, plan_err = command_env.query_tern_session_plan(cx, res.target)
		if not plan or plan_err then
			return false, nil, nil, res.target.cwd, "目标 Tern 会话不可用", tostring(plan_err)
		end
		return true, res.target, plan, res.target.cwd, nil, nil
	end
	if not is_existing_dir(cfg.agent_cwd) then
		return false, nil, nil, cfg.agent_cwd, "未找到 Agent 工作目录", cfg.agent_cwd
	end
	return true, nil, nil, cfg.agent_cwd, nil, nil
end

function command_env.resolve_and_validate_card_tern_session(
	cx: WindowCx,
	cfg: config.BoardConfig,
	card_tags: { string }
): (boolean, config.TagTernSessionTarget?, config.TernSessionPlan?, string)
	local ok, mapped_target, plan, agent_cwd, err_title, err_detail =
		command_env.resolve_and_validate_card_tern_session_with_error(cx, cfg, card_tags)
	if not ok then
		cx:toast("error", err_title or "目标 Tern 会话不可用", err_detail or "")
	end
	return ok, mapped_target, plan, agent_cwd
end

function command_env.prepare_selected_card_for_agent_async(
	cx: WindowCx,
	opts: PrepareCardOptions?,
	on_done: (prep: PreparedCardSession?, next_cx: WindowCx?) -> ()
)
	local check_worktree_busy = if opts and opts.check_worktree_busy == true then true else false
	local allow_linked_agent_pane = if opts and opts.allow_linked_agent_pane == true then true else false

	local function finish(
		aborted: boolean,
		linked_pane: number?,
		proj: state.ProjectState?,
		id_key: string?,
		src_task: task_format.SourceTask?,
		card_tags: { string }?,
		active_cx: WindowCx
	)
		if aborted then
			on_done(nil, active_cx)
			return
		end

		local source_agent_pane: number? = nil
		local source_agent_cwd: string? = nil
		local source_session_id: string? = nil
		if allow_linked_agent_pane and linked_pane ~= nil and proj ~= nil then
			if command_env.is_agent_pane_working(active_cx, linked_pane) then
				active_cx:toast(
					"info",
					"Agent 仍在运行",
					"请等待当前回复完成后再创建 Worktree。"
				)
				on_done(nil, active_cx)
				return
			end
			local pane_info = command_env.find_pane_info(active_cx, linked_pane)
			source_agent_pane = linked_pane
			source_agent_cwd = if pane_info and type(pane_info.cwd) == "string" and pane_info.cwd ~= ""
				then pane_info.cwd
				else nil
			source_session_id = command_env.panes.pane_session_ids[linked_pane]
		end

		if check_worktree_busy and proj then
			local busy, busy_op = state.check_worktree_busy(proj)
			if busy then
				command_env.toast_worktree_busy(active_cx, busy_op, "creating")
				on_done(nil, active_cx)
				return
			end
		end

		if not proj or not id_key or not src_task then
			local hint = if allow_linked_agent_pane
				then "请先聚焦看板并选中一张卡片，或聚焦已关联任务的 omp 窗格。"
				else "请先聚焦看板并选中一张卡片。"
			active_cx:toast("info", "未选中卡片", hint)
			on_done(nil, active_cx)
			return
		end

		local snap = command_env.project_card(proj, id_key, src_task, card_tags)
		local prep = command_env.prepare_card_snapshot_for_agent(active_cx, proj, id_key, snap)
		if not prep then
			on_done(nil, active_cx)
			return
		end
		prep.source_agent_pane = source_agent_pane
		prep.source_agent_cwd = source_agent_cwd
		prep.source_session_id = source_session_id
		on_done(prep, active_cx)
	end

	if allow_linked_agent_pane then
		command_env.resolve_focused_or_selected_card_async(
			cx,
			function(aborted, linked_pane, proj, id_key, src_task, card_tags, next_cx)
				finish(aborted, linked_pane, proj, id_key, src_task, card_tags, next_cx or cx)
			end
		)
	else
		command_env.find_and_ensure_selected_card_async(
			cx,
			function(proj, id_key, src_task, card_tags, next_cx)
				finish(false, nil, proj, id_key, src_task, card_tags, next_cx or cx)
			end
		)
	end
end

function command_env.advance_card_to_doing_if_needed(
	prep: PreparedCardSession,
	cx: WindowCx?,
	on_done: ((ok: boolean, err: string?, next_cx: WindowCx?) -> ())?
)
	if prep.visible_lane == "Backlog" or prep.visible_lane == "Ready" then
		local prev_lane = prep.visible_lane
		prep.visible_lane = "Doing"
		local ports = command_env.get_app_ports()
		if ports.mutate_card_async ~= nil then
			ports.mutate_card_async(
				prep.proj,
				prep.id_key,
				{ lane = "Doing" },
				cx,
				function(ok: boolean, err: string?, next_cx: WindowCx?)
					if not ok then
						prep.visible_lane = prev_lane
					end
					if on_done ~= nil then
						on_done(ok, err, next_cx or cx)
					end
				end
			)
			return
		end
		local ok, err = ports.mutate_card(prep.proj, prep.id_key, { lane = "Doing" }, cx)
		if not ok then
			prep.visible_lane = prev_lane
		end
		if on_done ~= nil then
			on_done(ok, err, cx)
		end
		return
	end
	if on_done ~= nil then
		on_done(true, nil, cx)
	end
end

return command_env
