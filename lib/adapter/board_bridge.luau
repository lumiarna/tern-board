--!strict
-- Layer 4: Window 侧看板桥接器（`lib/adapter/board_bridge.luau`）。
-- 职责收窄为仅处理依赖 Window 终端上下文的操作：
-- 1. `Board: 打开看板` 标签页聚焦/创建与定向命令推送（`select_card` / `open_editor`）；
-- 2. 实时 Agent 窗格状态发布到 `tern.kv`；
-- 3. `tern-board://board?...` 动作路由（`toast`、`sync`、`add-task`、`pick-session-link`、`open-session`、`start-session`、`start-worktree`、`complete-task`）。
-- 纯卡片数据写回（标题/泳道/优先级/日期/标签/备注/AI 批量/删卡）已在同 Host VM 内由看板 Block 直调 `sync_host`，不经 Window 绕环。

local cmd_ports = require("../app/cmd_ports")
local cmd_session = require("../app/cmd_session")
local cmd_worktree_create = require("../app/cmd_worktree_create")
local cmd_worktree_merge = require("../app/cmd_worktree_merge")
local const = require("../domain/const")
local path_util = require("../domain/path_util")
local state = require("../domain/state")
local status = require("../domain/status")
local sync_client = require("./sync_client")
local text = require("../domain/text")

local board_bridge = {}

local last_published_agent_sig: string? = nil
local board_cmd_instance_id = string.format("%x-%x", os.time(), math.random(0, 0xFFFFFF))
local board_cmd_seq = 0
local project_sync_handler: ((WindowCx, state.ProjectState) -> ())? = nil

function board_bridge.set_project_sync_handler(handler: ((WindowCx, state.ProjectState) -> ())?)
	project_sync_handler = handler
end

-- ============================================================================
-- 1. 定向命令下发（`select_card` / `open_editor`）与 URL 解析
-- ============================================================================

function board_bridge.push_board_cmd(
	cx: WindowCx?,
	pid: string,
	cmd: { op: string, id_key: string }
): boolean
	if pid == "" or cmd.op == "" or cmd.id_key == "" then
		return false
	end
	board_cmd_seq += 1
	local host = cmd_ports.host()
	local wall_ms = if type(host.wall_now_ms) == "function" then host.wall_now_ms() else (os.time() * 1000)
	local msg: { [string]: any } = {
		kind = const.BOARD_CMD_KIND,
		pid = pid,
		op = cmd.op,
		id_key = cmd.id_key:lower(),
		cmd_id = board_cmd_instance_id .. ":" .. tostring(board_cmd_seq),
		issued_wall_ms = wall_ms,
	}
	cmd_ports.fs().kv_upsert_bounded(const.KV_BOARD_CMD, pid, msg, 24)
	if cx ~= nil and (cx :: any).hosts ~= nil then
		local send_fn = ((cx :: any).hosts :: any).send
		if type(send_fn) == "function" then
			local ok_s = pcall(function()
				send_fn((cx :: any).hosts, nil, msg)
			end)
			if ok_s then
				return true
			end
		end
	end
	return false
end

function board_bridge.parse_link_url(url: string): { [string]: string }?
	if type(url) ~= "string" then
		return nil
	end
	if url:sub(1, #const.BOARD_LINK_PREFIX) ~= const.BOARD_LINK_PREFIX then
		return nil
	end
	local query = url:sub(#const.BOARD_LINK_PREFIX + 1)
	local params: { [string]: string } = {}
	for pair in query:gmatch("[^&]+") do
		local k, v = pair:match("^([^=]+)=(.*)$")
		if k then
			params[text.url_decode(k)] = text.url_decode(v or "")
		end
	end
	return params
end

-- ============================================================================
-- 2. 实时 Agent 状态发布到 KV
-- ============================================================================

local function read_live_agent_pane_states(
	cx: WindowCx?,
	override_pane: number?,
	override_state: string?
): { [number]: string }
	local pane_state: { [number]: string } = {}
	if cx ~= nil and (cx :: any).agents ~= nil and (cx :: any).agents.list ~= nil then
		local ok, agent_list = pcall(function()
			return cx.agents:list()
		end)
		if ok and type(agent_list) == "table" then
			for _, ag in ipairs(agent_list) do
				if type(ag) == "table" and type(ag.pane) == "number" and type(ag.state) == "string" then
					pane_state[ag.pane] = ag.state
				end
			end
		end
	end
	if type(override_pane) == "number" and type(override_state) == "string" and override_state ~= "" then
		pane_state[override_pane] = override_state
	end
	return pane_state
end

local function read_alive_pane_set(cx: WindowCx?): { [number]: boolean }?
	if not (cx ~= nil and (cx :: any).session ~= nil and (cx :: any).session.panes ~= nil) then
		return nil
	end
	local ok_p, plist = pcall(function()
		return cx.session:panes()
	end)
	if not (ok_p and type(plist) == "table") then
		return nil
	end
	local set: { [number]: boolean } = {}
	for _, p in ipairs(plist) do
		if type(p) == "table" and type(p.pane) == "number" then
			set[p.pane] = true
		end
	end
	return set
end

local function collect_session_bindings(
	alive_panes: { [number]: boolean }?,
	pane_state: { [number]: string }
): { { pane: number, sid: string } }
	local bindings: { { pane: number, sid: string } } = {}
	local seen_pair: { [string]: boolean } = {}
	local function add_binding(pane_id: number, sid_raw: string?)
		if type(pane_id) ~= "number" or type(sid_raw) ~= "string" or sid_raw == "" then
			return
		end
		if alive_panes ~= nil and not alive_panes[pane_id] and pane_state[pane_id] == nil then
			return
		end
		local sid_l = sid_raw:lower()
		local pk = tostring(pane_id) .. ":" .. sid_l
		if not seen_pair[pk] then
			seen_pair[pk] = true
			table.insert(bindings, { pane = pane_id, sid = sid_l })
		end
	end

	local panes = cmd_ports.host().panes
	for pane_id, sid_lower in pairs(panes.pane_session_ids) do
		add_binding(pane_id, sid_lower)
	end
	for sid_lower, pane_id in pairs(panes.live_panes) do
		add_binding(pane_id, sid_lower)
	end
	return bindings
end

function board_bridge.publish_agent_states(
	cx: WindowCx?,
	kv_set: ((string, any) -> ())?,
	override_pane: number?,
	override_state: string?
)
	local set_fn = kv_set or cmd_ports.fs().kv_set
	if not set_fn then
		return
	end

	local pane_state = read_live_agent_pane_states(cx, override_pane, override_state)
	local alive_panes = read_alive_pane_set(cx)
	local bindings = collect_session_bindings(alive_panes, pane_state)

	local payload: { [string]: any } = {}
	for _, b in ipairs(bindings) do
		local st_str = pane_state[b.pane] or "idle"
		local prev = payload[b.sid]
		if prev == nil or const.agent_state_urgency(st_str) > const.agent_state_urgency(prev.state) then
			payload[b.sid] = {
				pane = b.pane,
				session_id = b.sid,
				state = st_str,
			}
		end
	end

	local sig_parts: { string } = {}
	for sid_lower, entry in pairs(payload) do
		table.insert(sig_parts, sid_lower .. "=" .. tostring(entry.state) .. ":" .. tostring(entry.pane))
	end
	table.sort(sig_parts)
	local sig = table.concat(sig_parts, "|")
	if kv_set == nil and sig == last_published_agent_sig then
		return
	end
	if kv_set == nil then
		last_published_agent_sig = sig
	end
	pcall(set_fn, const.KV_BOARD_AGENT_STATE, payload)
end

-- ============================================================================
-- 3. 看板标签页聚焦或打开
-- ============================================================================

local function collect_current_session_tabs(cx: WindowCx): { [number]: boolean }?
	local ok_f, focused_before = pcall(function()
		return cx.session:focused()
	end)
	local tab_before: number? = nil
	if ok_f and focused_before ~= nil then
		local ok_t, tid = pcall(function()
			return cx.session:tab_of(focused_before)
		end)
		if ok_t and type(tid) == "number" then
			tab_before = tid
		end
	end
	local ok_s, sessions = pcall(function()
		return cx.session:sessions()
	end)
	if not (ok_s and type(sessions) == "table") then
		return nil
	end

	for _, s in ipairs(sessions) do
		if type(s) == "table" and type(s.tabs) == "table" then
			local matched = (tab_before == nil and s.current == true)
			if tab_before ~= nil then
				for _, tid in ipairs(s.tabs) do
					if tid == tab_before then
						matched = true
						break
					end
				end
			end
			if matched then
				local tab_set: { [number]: boolean } = {}
				for _, tid in ipairs(s.tabs) do
					tab_set[tid] = true
				end
				return tab_set
			end
		end
	end
	return nil
end

local function find_existing_board_pane(cx: WindowCx, project_pid: string, project_root: string, project_name: string): number?
	local ok_panes, panes = pcall(function()
		return cx.session:panes()
	end)
	if not (ok_panes and type(panes) == "table") then
		return nil
	end

	local session_tabs = collect_current_session_tabs(cx)
	local pane_pids = cmd_ports.host().read_board_pane_pids()
	for _, p in ipairs(panes) do
		if
			type(p) == "table"
			and status.is_board_pane(p :: any)
			and (session_tabs == nil or (p.tab ~= nil and session_tabs[p.tab] == true))
		then
			local has_kv_or_cwd = (pane_pids ~= nil and pane_pids[tostring(p.pane)] ~= nil)
				or (type(p.cwd) == "string" and text.trim(p.cwd) ~= "")
			local matched = if has_kv_or_cwd
				then status.is_project_board_pane(p :: any, project_pid, project_root, pane_pids)
				elseif type(p.title) == "string" then (p.title == "看板")
				else true
			if matched then
				return p.pane
			end
		end
	end
	return nil
end

function board_bridge.open_board_for_root(
	cx: WindowCx,
	root: string,
	initial_cmd: { op: string, id_key: string }?,
	pid_override: string?,
	name_override: string?
)
	local norm_root = path_util.normalize(root)
	local existing_proj = state.projects_by_root[norm_root]
	local pid = if type(pid_override) == "string" and pid_override ~= ""
		then pid_override
		elseif existing_proj ~= nil then existing_proj.cfg.pid
		else path_util.compute_pid(norm_root)
	local name = if type(name_override) == "string" and name_override ~= ""
		then name_override
		elseif existing_proj ~= nil then existing_proj.cfg.name
		else path_util.basename(norm_root)
	board_bridge.publish_agent_states(cx)
	local existing = find_existing_board_pane(cx, pid, norm_root, name)
	if existing ~= nil then
		cx.layout:focus(existing)
		if initial_cmd ~= nil then
			board_bridge.push_board_cmd(cx, pid, initial_cmd)
		end
		return
	end

	if initial_cmd ~= nil then
		board_bridge.push_board_cmd(cx, pid, initial_cmd)
	end
	local opened = cx:new_block(const.BOARD_BLOCK_KIND, { norm_root }, "tab")
	if opened == nil then
		cx:toast("error", "打开看板失败", "请运行 Reload plugins 并检查 tern plugin list。")
	end
end

function board_bridge.open_board_in_tab(
	cx: WindowCx,
	proj: state.ProjectState,
	initial_cmd: { op: string, id_key: string }?
)
	board_bridge.open_board_for_root(cx, proj.cfg.root, initial_cmd, proj.cfg.pid, proj.cfg.name)
end

-- ============================================================================
-- 4. `tern-board://board?...` 动作路由分发（仅 Window 侧终端交互动作）
-- ============================================================================

local function resolve_project_for_params(params: { [string]: string }): state.ProjectState?
	local hooks = cmd_ports.host().get_hooks()
	local function refresh_or_keep(existing: state.ProjectState): state.ProjectState
		if hooks then
			local refreshed, _ = hooks.register_or_refresh_project(existing.cfg.root)
			if refreshed then
				return refreshed
			end
		end
		return existing
	end

	local pid = params.pid
	if pid and pid ~= "" and state.projects_by_pid[pid] then
		return refresh_or_keep(state.projects_by_pid[pid])
	end
	local root = params.root
	if root and root ~= "" then
		local norm = path_util.normalize(root)
		if state.projects_by_root[norm] then
			return refresh_or_keep(state.projects_by_root[norm])
		end
		if hooks then
			local reg, _ = hooks.register_or_refresh_project(norm)
			if reg then
				return reg
			end
		end
	end
	return nil
end

type CardOpHandler = (
	cx: WindowCx,
	proj: state.ProjectState,
	id_key: string,
	snap: cmd_ports.CardSnapshot,
	params: { [string]: string }
) -> ()

local CARD_OP_HANDLERS: { [string]: CardOpHandler } = {
	["open-session"] = function(cx, proj, id_key, snap, params)
		local target_sid = if type(params.sid) == "string" and params.sid ~= "" then params.sid else nil
		cmd_session.open_session_for_card(cx, proj, id_key, snap, target_sid)
		board_bridge.publish_agent_states(cx)
	end,
	["start-session"] = function(cx, proj, id_key, snap)
		cmd_session.start_session_for_card(cx, proj, id_key, snap, function(ok: boolean, done_cx: WindowCx?)
			local eff_cx = done_cx or cx
			if ok then
				board_bridge.publish_agent_states(eff_cx)
			end
			board_bridge.push_board_cmd(eff_cx, proj.cfg.pid, {
				op = "start_session_done",
				id_key = id_key,
			})
		end)
	end,
	["start-worktree"] = function(cx, proj, id_key, snap)
		cmd_worktree_create.start_worktree_for_card(cx, proj, id_key, snap)
		board_bridge.publish_agent_states(cx)
	end,
	["complete-task"] = function(cx, proj, id_key, snap)
		cmd_worktree_merge.complete_task_for_card(cx, proj, id_key, snap)
	end,
	["pick-session-link"] = function(cx, proj, id_key, snap)
		cmd_session.prompt_and_pick_omp_session(
			cx,
			proj,
			snap.tags,
			nil,
			function(sid: string, stitle: string?, pick_cx: WindowCx, wt_branch: string?)
				local work_cx = pick_cx or cx
				sync_client.mutate_card(proj, id_key, {
					advance_to_doing = true,
					enforce_unique_session_id = true,
					session_link_upsert = {
						session_id = sid,
						title = stitle,
						worktree_branch = wt_branch,
					},
				}, work_cx, function(ok_m, err_m, done_cx)
					local eff_cx = done_cx or work_cx
					if not ok_m then
						eff_cx:toast("error", "关联会话失败", tostring(err_m))
					else
						board_bridge.publish_agent_states(eff_cx)
						eff_cx:toast("success", "已关联会话", stitle or sid:sub(1, 8))
					end
				end)
			end
		)
	end,
}

function board_bridge.handle_link(link: LinkRequest, cx: WindowCx): RouteDecision?
	local params = board_bridge.parse_link_url(link.url)
	if not params then
		return nil
	end

	local op = params.op or ""
	if op == "toast" then
		local level = params.level
		if level ~= "info" and level ~= "success" and level ~= "warning" and level ~= "error" then
			level = "info"
		end
		local title = params.title or ""
		local body = params.body or ""
		if title ~= "" then
			cx:toast(level :: any, title, body)
		end
		return { handled = true }
	end

	local proj = resolve_project_for_params(params)
	if not proj then
		if op == "start-session" and type(params.pid) == "string" and params.pid ~= "" and type(params.id) == "string" and params.id ~= "" then
			board_bridge.push_board_cmd(cx, params.pid, {
				op = "start_session_done",
				id_key = params.id,
			})
		end
		if op == "sync" and type(params.root) == "string" and params.root ~= "" then
			cx:toast(
				"error",
				"未找到 .tern/board.json",
				"请在 " .. path_util.config_in_cwd(params.root) .. " 中配置 sync.inbox_path（可选 sync.scan_paths）。"
			)
		else
			cx:toast("error", "未找到看板项目", params.root or params.pid or "")
		end
		return { handled = true }
	end

	if op == "sync" then
		if project_sync_handler ~= nil then
			project_sync_handler(cx, proj)
		else
			local hooks = cmd_ports.host().get_hooks()
			if hooks then
				hooks.run_project_scan(proj, cx, nil)
			end
		end
		return { handled = true }
	end

	if op == "add-task" then
		cmd_session.run_add_task_for_project(cx, proj)
		return { handled = true }
	end

	local id_key = if type(params.id) == "string" and params.id ~= "" then params.id:lower() else nil
	if not id_key then
		return { handled = true }
	end

	local handler = CARD_OP_HANDLERS[op]
	if handler ~= nil then
		cmd_ports.host().resolve_card_snapshot_by_id_async(proj, id_key, cx, function(norm_key, snap, _src, next_cx)
			local active_cx = next_cx or cx
			if not norm_key or not snap then
				if op == "start-session" then
					board_bridge.push_board_cmd(active_cx, proj.cfg.pid, {
						op = "start_session_done",
						id_key = id_key,
					})
				end
				active_cx:toast("error", "未找到任务", id_key:upper())
				return
			end
			handler(active_cx, proj, norm_key, snap, params)
		end)
	end

	return { handled = true }
end

return board_bridge
