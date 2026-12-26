--!strict
-- Layer 2: 活跃项目定位（严格匹配当前 `<cwd>`，绝不回溯父目录）、Tab 泳道着色规划与状态栏格式化（< 4ms 纯内存）。

local config = require("./config")
local const = require("./const")
local path_util = require("./path_util")
local worktree_index = require("./worktree_index")

local CMD_PREFIX = const.CMD_PREFIX

local status = {}

export type StatusSegment = {
	text: string,
	icon: string?,
	tone: string?,
	command: string?,
}

export type PaneLike = {
	pane: number?,
	tab: number?,
	host: string?,
	kind: string?,
	block: string?,
	path: string?,
	cwd: string?,
	program: string?,
	running: { line: string, ms: number }?,
}

export type TabLike = {
	id: number,
	pane: number?,
	color: string?,
	cwd: string?,
}

export type TabColorAction = {
	tab: number,
	color: string?,
}

export type TaskLaneLike = {
	id: string?,
	lane: string?,
}

export type ProjectLike = {
	cfg: config.BoardConfig,
	data_dir: string?,
	scanner_state: string?,
	wt_state: string?,
	wt_progress: string?,
	src_map: { [string]: TaskLaneLike }?,
	card_lanes: { [string]: TaskLaneLike }?,
}

export type MatchedAgentProject<P> = {
	proj: P,
	match: config.AgentBoardMatch,
}

function status.is_omp_command_string(cmd: string?): boolean
	if type(cmd) ~= "string" or cmd == "" then
		return false
	end
	local lower = cmd:lower()
	for token in lower:gmatch("%S+") do
		local base = token:match("([^/\\]+)$") or token
		base = base:gsub("^[\"']+", ""):gsub("[\"']+$", "")
		if base == "omp" or base == "omp.exe" or base == "omp.cmd" or base == "omp.bat" then
			return true
		end
	end
	return false
end

function status.is_omp_agent_pane(pane: PaneLike, omp_agent_panes: { [number]: boolean }?): boolean
	if status.is_remote_pane(pane) or pane.kind ~= "agent" then
		return false
	end
	if pane.pane ~= nil and omp_agent_panes ~= nil then
		local cached = omp_agent_panes[pane.pane]
		if cached ~= nil then
			return cached == true
		end
	end
	if status.is_omp_command_string(pane.program) then
		return true
	end
	return type(pane.running) == "table" and status.is_omp_command_string(pane.running.line)
end

function status.match_projects_for_agent_cwd<P>(
	raw_cwd: string?,
	projects_by_pid: { [string]: P },
	wt_index: worktree_index.WorktreeIndex?
): { MatchedAgentProject<P> }
	local out: { MatchedAgentProject<P> } = {}
	if type(raw_cwd) ~= "string" or raw_cwd == "" then
		return out
	end
	local prepared = worktree_index.prepare_cwd(wt_index, raw_cwd)
	if prepared == nil then
		return out
	end
	-- 按命中优先级排序：本目录 cfg.root(1) > agent_cwd(2) > tag_sessions(3)，同级按 pid 字典序
	for _, proj in pairs(projects_by_pid) do
		local p = (proj :: any) :: ProjectLike
		if p and p.cfg then
			local m = config.match_agent_cwd_to_board_prepared(p.cfg, prepared)
			if m.matched then
				table.insert(out, { proj = proj, match = m })
			end
		end
	end
	if #out > 1 then
		table.sort(out, function(a: MatchedAgentProject<P>, b: MatchedAgentProject<P>): boolean
			local ra = a.match.match_rank or 99
			local rb = b.match.match_rank or 99
			if ra ~= rb then
				return ra < rb
			end
			return ((a.proj :: any) :: ProjectLike).cfg.pid < ((b.proj :: any) :: ProjectLike).cfg.pid
		end)
	end
	return out
end

function status.is_remote_pane(pane: PaneLike): boolean
	local h = pane.host
	return h ~= nil and h ~= "" and h ~= "local"
end

function status.is_board_pane(pane: PaneLike?): boolean
	if not pane or status.is_remote_pane(pane) then
		return false
	end
	local qualified = "plugin." .. const.BOARD_BLOCK_KIND
	local b = pane.block
	if b == const.BOARD_BLOCK_KIND or b == qualified then
		return true
	end
	local prog = pane.program
	return prog == const.BOARD_BLOCK_KIND or prog == qualified
end

-- 核心不变量 1：仅精确路径/目录匹配，绝不匹配父目录或前缀子串。
local function resolve_exact_path<P>(raw_target: string?, projects_by_pid: { [string]: P }): P?
	if not raw_target or raw_target == "" then
		return nil
	end
	local target = path_util.normalize(raw_target)
	if target == "" or target == "." or path_util.is_root(target) then
		return nil
	end

	for _, proj in pairs(projects_by_pid) do
		local p = (proj :: any) :: ProjectLike
		if p.cfg and p.cfg.root then
			local norm_root = path_util.normalize(p.cfg.root)
			if path_util.paths_equal(target, norm_root) or path_util.paths_equal(target, path_util.config_in_cwd(norm_root)) then
				return proj
			end
		end
	end
	return nil
end

function status.resolve_project_for_pane<P>(
	pane: PaneLike,
	projects_by_pid: { [string]: P },
	board_pane_pids: { [string]: string }?
): P?
	if status.is_remote_pane(pane) then
		return nil
	end
	if status.is_board_pane(pane) then
		local by_board = status.resolve_board_pane_project(pane, projects_by_pid, board_pane_pids)
		if by_board ~= nil then
			return by_board
		end
	end
	if pane.path and pane.path ~= "" then
		local by_path = resolve_exact_path(pane.path, projects_by_pid)
		if by_path ~= nil then
			return by_path
		end
	end
	return resolve_exact_path(pane.cwd, projects_by_pid)
end

function status.resolve_board_pane_project<P>(
	pane: PaneLike,
	projects_by_pid: { [string]: P },
	board_pane_pids: { [string]: string }?
): P?
	if not status.is_board_pane(pane) then
		return nil
	end
	if pane.pane ~= nil and board_pane_pids ~= nil then
		local pid = board_pane_pids[tostring(pane.pane)]
		if type(pid) == "string" and pid ~= "" and projects_by_pid[pid] ~= nil then
			return projects_by_pid[pid]
		end
	end
	if pane.cwd and pane.cwd ~= "" then
		return resolve_exact_path(pane.cwd, projects_by_pid)
	end
	return nil
end

function status.is_project_board_pane(
	pane: PaneLike?,
	project_pid: string,
	project_root: string,
	board_pane_pids: { [string]: string }?
): boolean
	if not pane or not status.is_board_pane(pane) then
		return false
	end
	if pane.pane ~= nil and board_pane_pids ~= nil then
		local pid = board_pane_pids[tostring(pane.pane)]
		if type(pid) == "string" and pid ~= "" then
			return pid == project_pid
		end
	end
	if type(pane.cwd) == "string" and pane.cwd ~= "" then
		return path_util.normalize(pane.cwd) == path_util.normalize(project_root)
	end
	return false
end

function status.has_explicit_location(pane: PaneLike): boolean
	return (pane.path ~= nil and pane.path ~= "") or (pane.cwd ~= nil and pane.cwd ~= "")
end

function status.resolve_active_project_context<P>(
	focused_pane: PaneLike?,
	panes: { PaneLike }?,
	tabs: { TabLike }?,
	lookup_pane_project: (pane: PaneLike) -> P?,
	lookup_tab_cwd_project: (cwd: string) -> P?
): P?
	if not focused_pane or status.is_remote_pane(focused_pane) then
		return nil
	end
	if status.has_explicit_location(focused_pane) or status.is_board_pane(focused_pane) then
		local by_focus = lookup_pane_project(focused_pane)
		if by_focus ~= nil or status.has_explicit_location(focused_pane) then
			return by_focus
		end
	end
	if focused_pane.tab == nil then
		return nil
	end
	if type(panes) == "table" then
		for _, p in ipairs(panes) do
			if p.tab == focused_pane.tab and p.pane ~= focused_pane.pane and not status.is_remote_pane(p) then
				local proj = lookup_pane_project(p)
				if proj ~= nil then
					return proj
				end
			end
		end
	end
	if type(tabs) == "table" then
		for _, t in ipairs(tabs) do
			if t.id == focused_pane.tab and t.cwd and t.cwd ~= "" then
				local proj = lookup_tab_cwd_project(t.cwd)
				if proj ~= nil then
					return proj
				end
			end
		end
	end
	return nil
end

local function extract_pane_start_dir(pane: PaneLike): string?
	if pane.cwd and pane.cwd:match("%S") ~= nil then
		return path_util.normalize(pane.cwd)
	end
	if pane.path and pane.path:match("%S") ~= nil then
		local norm_path = path_util.normalize(pane.path)
		return path_util.parent_dir(norm_path) or norm_path
	end
	return nil
end

local function normalize_nonempty_cwd(cwd: string): string?
	return if cwd:match("%S") ~= nil then path_util.normalize(cwd) else nil
end

function status.resolve_auto_init_start_dir(
	focused_pane: PaneLike?,
	panes: { PaneLike }?,
	tabs: { TabLike }?
): string?
	return status.resolve_active_project_context(
		focused_pane,
		panes,
		tabs,
		extract_pane_start_dir,
		normalize_nonempty_cwd
	)
end

function status.find_task_lane_in_project(p: ProjectLike, task_id: string): (boolean, string?)
	local key = task_id:lower()
	local cl = if type(p.card_lanes) == "table" then p.card_lanes[key] else nil
	if cl ~= nil and type(cl.lane) == "string" and cl.lane ~= "" then
		return true, cl.lane
	end
	local src = if type(p.src_map) == "table" then p.src_map[key] else nil
	if src == nil then
		return false, nil
	end
	local lane = if type(src.lane) == "string" and src.lane ~= "" then src.lane else nil
	return true, lane
end

function status.tab_color_for_lane(lane: string?): string?
	if type(lane) ~= "string" or lane == "" then
		return nil
	end
	return (const.LANE_TO_TAB_COLOR :: { [string]: string })[lane]
end

function status.resolve_task_lane_for_pane<P>(
	pane: PaneLike,
	projects_by_pid: { [string]: P },
	linked_task_by_pane: { [number]: string }?,
	wt_index: worktree_index.WorktreeIndex?
): (boolean, string?, P?)
	local pane_id = pane.pane
	if pane_id == nil or linked_task_by_pane == nil then
		return false, nil, nil
	end
	local linked_task = linked_task_by_pane[pane_id]
	if type(linked_task) ~= "string" or linked_task == "" then
		return false, nil, nil
	end
	local matches = status.match_projects_for_agent_cwd(pane.cwd, projects_by_pid, wt_index)
	for _, m in ipairs(matches) do
		local found, lane = status.find_task_lane_in_project((m.proj :: any) :: ProjectLike, linked_task)
		if found then
			return true, lane, m.proj
		end
	end
	return false, nil, nil
end

local function resolve_desired_tab_color<P>(
	tab: TabLike,
	tab_panes: { PaneLike }?,
	projects_by_pid: { [string]: P },
	omp_agent_panes: { [number]: boolean }?,
	linked_task_by_pane: { [number]: string }?,
	wt_index: worktree_index.WorktreeIndex?
): string?
	if tab_panes == nil or #tab_panes == 0 then
		return nil
	end

	local function resolve_pane_color(pane: PaneLike): string?
		if not status.is_omp_agent_pane(pane, omp_agent_panes) then
			return nil
		end
		local found, lane = status.resolve_task_lane_for_pane(pane, projects_by_pid, linked_task_by_pane, wt_index)
		if not found then
			return nil
		end
		return status.tab_color_for_lane(lane)
	end

	if tab.pane ~= nil then
		for _, p in ipairs(tab_panes) do
			if p.pane == tab.pane then
				local active_color = resolve_pane_color(p)
				if active_color ~= nil then
					return active_color
				end
				break
			end
		end
	end

	local best_pane_id = math.huge
	local best_color: string? = nil
	for _, p in ipairs(tab_panes) do
		local pid = p.pane
		if pid ~= nil then
			local c = resolve_pane_color(p)
			if c ~= nil and pid < best_pane_id then
				best_pane_id = pid
				best_color = c
			end
		end
	end
	return best_color
end

function status.plan_agent_tab_colors<P>(
	tabs: { TabLike },
	panes: { PaneLike },
	projects_by_pid: { [string]: P },
	omp_agent_panes: { [number]: boolean }?,
	linked_task_by_pane: { [number]: string }?,
	managed_tab_colors: { [number]: string },
	wt_index: worktree_index.WorktreeIndex?
): ({ TabColorAction }, { [number]: boolean })
	local panes_by_tab: { [number]: { PaneLike } } = {}
	for _, p in ipairs(panes) do
		if p.tab ~= nil and p.pane ~= nil then
			local list = panes_by_tab[p.tab]
			if not list then
				list = {}
				panes_by_tab[p.tab] = list
			end
			table.insert(list, p)
		end
	end

	local actions: { TabColorAction } = {}
	local active_tabs: { [number]: boolean } = {}
	for _, tab in ipairs(tabs) do
		active_tabs[tab.id] = true
		local desired_color = resolve_desired_tab_color(
			tab,
			panes_by_tab[tab.id],
			projects_by_pid,
			omp_agent_panes,
			linked_task_by_pane,
			wt_index
		)
		local current_color = if type(tab.color) == "string" and tab.color ~= "" then tab.color else nil
		local managed_color = managed_tab_colors[tab.id]
		local can_manage = (current_color == nil) or (managed_color ~= nil and current_color == managed_color)
		if can_manage and desired_color ~= current_color then
			table.insert(actions, { tab = tab.id, color = desired_color })
		end
	end
	return actions, active_tabs
end

local function make_command_segment(label: string, icon: string, cmd_id: string): StatusSegment
	return { text = label, icon = icon, command = CMD_PREFIX .. cmd_id }
end

local function make_complete_segment(p: ProjectLike?): StatusSegment
	if p ~= nil and p.wt_state == "Wt_Merging" then
		local wt_prog = if type(p.wt_progress) == "string" and p.wt_progress ~= "" then p.wt_progress else nil
		return {
			text = if wt_prog then ("合并中: " .. wt_prog) else "合并 Worktree 中…",
			icon = "check",
			tone = "muted",
		}
	end
	return make_command_segment("完成任务", "check", "complete-task")
end

local function make_worktree_segment(p: ProjectLike?): StatusSegment
	if p ~= nil and p.wt_state == "Wt_Creating" then
		local wt_prog = if type(p.wt_progress) == "string" and p.wt_progress ~= "" then p.wt_progress else nil
		return {
			text = if wt_prog then ("创建中: " .. wt_prog) else "创建 Worktree 中…",
			icon = "git-branch",
			tone = "muted",
		}
	end
	return make_command_segment("新建 Worktree", "git-branch", "start-worktree")
end

-- 判断给定窗格是否处于匹配项目的已关联任务 omp Agent 窗格上下文中；
-- 与底部状态栏按钮共享同一纯内存判定（< 4ms），返回所属项目与任务泳道。
local function resolve_owner_and_lane_from_matches<P>(
	matches: { MatchedAgentProject<P> },
	linked_task: string
): (ProjectLike, string?)
	for _, m in ipairs(matches) do
		local proj = (m.proj :: any) :: ProjectLike
		local found, lane = status.find_task_lane_in_project(proj, linked_task)
		if found then
			return proj, lane
		end
	end
	return (matches[1].proj :: any) :: ProjectLike, nil
end

function status.resolve_linked_agent_pane_context<P>(
	pane: PaneLike?,
	projects_by_pid: { [string]: P },
	omp_agent_panes: { [number]: boolean }?,
	linked_task_by_pane: { [number]: string }?,
	wt_index: worktree_index.WorktreeIndex?
): (ProjectLike?, string?)
	if pane == nil or status.is_board_pane(pane) then
		return nil, nil
	end
	if not status.is_omp_agent_pane(pane, omp_agent_panes) then
		return nil, nil
	end
	local linked_task = if pane.pane ~= nil and linked_task_by_pane ~= nil then linked_task_by_pane[pane.pane] else nil
	if linked_task == nil or linked_task == "" then
		return nil, nil
	end
	local matches = status.match_projects_for_agent_cwd(pane.cwd, projects_by_pid, wt_index)
	if #matches == 0 then
		return nil, nil
	end
	return resolve_owner_and_lane_from_matches(matches, linked_task)
end

local function has_active_pane_session(
	pane: PaneLike,
	session_id_by_pane: { [number]: string }?
): boolean
	if pane.pane == nil or session_id_by_pane == nil then
		return false
	end
	local sid = session_id_by_pane[pane.pane]
	return type(sid) == "string" and sid ~= ""
end

-- 命令面板 `available` 谓词：未关联任务命令（如 `MD Board: 关联任务`）仅在匹配已注册看板、
-- 已有落盘活跃会话且未关联任务的本地 omp Agent 窗格出现；与底部状态栏共享同一纯内存判定（< 4ms）。
function status.is_unlinked_agent_pane_command_available<P>(
	pane: PaneLike?,
	projects_by_pid: { [string]: P },
	omp_agent_panes: { [number]: boolean }?,
	linked_task_by_pane: { [number]: string }?,
	wt_index: worktree_index.WorktreeIndex?,
	session_id_by_pane: { [number]: string }?
): boolean
	if pane == nil or status.is_board_pane(pane) then
		return false
	end
	if not status.is_omp_agent_pane(pane, omp_agent_panes) then
		return false
	end
	local linked_task = if pane.pane ~= nil and linked_task_by_pane ~= nil then linked_task_by_pane[pane.pane] else nil
	if linked_task ~= nil and linked_task ~= "" then
		return false
	end
	if not has_active_pane_session(pane, session_id_by_pane) then
		return false
	end
	return #status.match_projects_for_agent_cwd(pane.cwd, projects_by_pid, wt_index) > 0
end

-- 命令面板 `available` 谓词：任务级命令仅在已关联任务的 omp Agent 窗格出现；
-- 当 `require_undone` 为 true 时，已完成（Done）任务隐藏该命令。
function status.is_agent_pane_task_command_available<P>(
	pane: PaneLike?,
	projects_by_pid: { [string]: P },
	omp_agent_panes: { [number]: boolean }?,
	linked_task_by_pane: { [number]: string }?,
	require_undone: boolean,
	wt_index: worktree_index.WorktreeIndex?
): boolean
	local owner_proj, task_lane =
		status.resolve_linked_agent_pane_context(pane, projects_by_pid, omp_agent_panes, linked_task_by_pane, wt_index)
	if owner_proj == nil then
		return false
	end
	if require_undone and task_lane == "Done" then
		return false
	end
	return true
end

local function format_agent_pane_segments<P>(
	pane: PaneLike,
	projects_by_pid: { [string]: P },
	omp_agent_panes: { [number]: boolean }?,
	linked_task_by_pane: { [number]: string }?,
	wt_index: worktree_index.WorktreeIndex?,
	session_id_by_pane: { [number]: string }?
): { StatusSegment }?
	if not status.is_omp_agent_pane(pane, omp_agent_panes) then
		return nil
	end
	local matches = status.match_projects_for_agent_cwd(pane.cwd, projects_by_pid, wt_index)
	if #matches == 0 then
		return nil
	end
	local linked_task = if pane.pane ~= nil and linked_task_by_pane ~= nil then linked_task_by_pane[pane.pane] else nil
	if linked_task == nil or linked_task == "" then
		if not has_active_pane_session(pane, session_id_by_pane) then
			return nil
		end
		return {
			make_command_segment("新建任务", "plus", "add-task"),
			make_command_segment("关联任务", "link", "link-task"),
		}
	end

	-- 单趟复用 `matches`，避免在 4ms 状态栏热路径里重复 3 遍项目与 Worktree 匹配。
	local owner_proj, task_lane = resolve_owner_and_lane_from_matches(matches, linked_task)
	local segs: { StatusSegment } = { make_command_segment("编辑任务", "edit", "edit-task") }
	if task_lane ~= "Done" then
		table.insert(segs, make_worktree_segment(owner_proj))
		table.insert(segs, make_complete_segment(owner_proj))
	end
	return segs
end

-- 纯内存状态栏格式化（< 4ms 预算）：
-- 聚焦看板 Block（`mdboard.main`）时不渲染底部状态栏段（操作按钮与进度提示均在看板内部）；
-- 聚焦匹配看板的本地 omp Agent Pane 时输出任务联动按钮。
function status.format_status_segments<P>(
	pane: PaneLike,
	projects_by_pid: { [string]: P },
	omp_agent_panes: { [number]: boolean }?,
	linked_task_by_pane: { [number]: string }?,
	wt_index: worktree_index.WorktreeIndex?,
	session_id_by_pane: { [number]: string }?
): { StatusSegment }?
	if status.is_board_pane(pane) then
		return nil
	end
	return format_agent_pane_segments(
		pane,
		projects_by_pid,
		omp_agent_panes,
		linked_task_by_pane,
		wt_index,
		session_id_by_pane
	)
end

return status
