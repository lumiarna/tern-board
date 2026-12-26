--!strict
-- Layer 2 (COLA domain): ProjectState 实体、SM04/SM06 纯状态迁移与项目索引表（不含宿主 Pane 注册表）。

local config = require("./config")
local id_allocator = require("./id_allocator")
local path_util = require("./path_util")
local task_writeback = require("./task_writeback")
local worktree_index = require("./worktree_index")

local state = {}

export type ScannerState = "Idle" | "Walking" | "FullReconcile" | "Invalidated"

export type WtLifecycleState = "Wt_None" | "Wt_Creating" | "Wt_Active" | "Wt_Merging" | "Wt_Conflict"

export type ActiveTimerOp = {
	op: string,
	project_name: string?,
	project_pid: string?,
	detail: string?,
	started_ms: number,
}

export type ProjectState = {
	cfg: config.BoardConfig,
	data_dir: string,
	next_id_path: string,
	epoch: number,
	scan_token: number,
	scanner_state: ScannerState,
	wt_state: WtLifecycleState,
	wt_blocked_reason: string?,
	wt_progress: string?,
	wt_last_progress_ms: number,
	wt_active_pid: number?,
	src_map: { [string]: task_writeback.SourceTask },
	duplicate_keys: { [string]: boolean },
	card_lanes: { [string]: { id: string, lane: string, worktree_branch: string? } }?,
	has_sync_conflicts: boolean,
	scan_incomplete: boolean,
	has_scanned: boolean,
	warned_once: { [string]: boolean },
	error_throttle: { [string]: number },
	rescan_requested: boolean,
	rescan_callbacks: { (res: any, done_cx: any?) -> () },
	active_scan_callbacks: { (res: any, done_cx: any?) -> () }?,
	last_scan_ms: number,
	last_selected_id_key: string?,
	last_selected_tags: { string }?,
}

state.projects_by_pid = {} :: { [string]: ProjectState }
state.projects_by_root = {} :: { [string]: ProjectState }
state.worktree_index = worktree_index.new()

local active_timer_op: ActiveTimerOp? = nil

-- 记录当前正在执行的 timer 切片上下文（被宿主预算强杀后保持现场，供 `on_budget` 精确归因）。
function state.begin_timer_op(
	op: string,
	project_name: string?,
	project_pid: string?,
	detail: string?,
	now_ms: number
): ActiveTimerOp?
	local prev = active_timer_op
	active_timer_op = {
		op = op,
		project_name = project_name,
		project_pid = project_pid,
		detail = detail,
		started_ms = now_ms,
	}
	return prev
end

function state.update_timer_op_detail(detail: string?)
	if active_timer_op ~= nil then
		active_timer_op.detail = detail
	end
end

function state.end_timer_op(prev: ActiveTimerOp?, now_ms: number): (number, ActiveTimerOp?)
	local finished = active_timer_op
	active_timer_op = prev
	local elapsed = if finished ~= nil then math.max(0, now_ms - finished.started_ms) else 0
	return elapsed, finished
end

function state.take_active_timer_op(): ActiveTimerOp?
	local cur = active_timer_op
	active_timer_op = nil
	return cur
end

function state.format_timer_op(entry: ActiveTimerOp?, now_ms: number?): string
	if entry == nil then
		return "none"
	end
	local parts: { string } = { "op=" .. entry.op }
	if entry.project_name and entry.project_name ~= "" then
		if entry.project_pid and entry.project_pid ~= "" then
			table.insert(parts, string.format("project=%s(%s)", entry.project_name, entry.project_pid))
		else
			table.insert(parts, "project=" .. entry.project_name)
		end
	end
	if entry.detail and entry.detail ~= "" then
		table.insert(parts, "detail=" .. entry.detail)
	end
	if now_ms ~= nil then
		table.insert(parts, string.format("elapsed=%.1fms", math.max(0, now_ms - entry.started_ms)))
	end
	return table.concat(parts, " ")
end

function state.set_scanner_state(proj: ProjectState, new_state: ScannerState)
	proj.scanner_state = new_state
end

function state.is_scanning(proj: ProjectState): boolean
	return proj.scanner_state == "Walking"
		or proj.scanner_state == "FullReconcile"
		or proj.scanner_state == "Invalidated"
end

function state.set_wt_state(proj: ProjectState, new_state: WtLifecycleState, blocked_reason: string?)
	proj.wt_state = new_state
	proj.wt_blocked_reason = blocked_reason
	proj.wt_progress = nil
	if new_state ~= "Wt_Creating" and new_state ~= "Wt_Merging" then
		proj.wt_active_pid = nil
	end
end

function state.set_wt_progress(proj: ProjectState, progress: string?): boolean
	if proj.wt_state ~= "Wt_Creating" and proj.wt_state ~= "Wt_Merging" then
		return false
	end
	local next_val = if type(progress) == "string" and progress ~= "" then progress else nil
	if proj.wt_progress == next_val then
		return false
	end
	proj.wt_progress = next_val
	return true
end

function state.check_worktree_busy(proj: ProjectState): (boolean, string?)
	if proj.wt_state == "Wt_Creating" then
		return true, "creating"
	end
	if proj.wt_state == "Wt_Merging" then
		return true, "merging"
	end
	return false, nil
end

-- SM04 纪元栅栏：每次直写外部源笔记时单调递增 `proj.epoch`，令在途全量扫描自动作废并重启。
function state.bump_epoch(proj: ProjectState): number
	proj.epoch = (proj.epoch or 0) + 1
	if proj.scanner_state == "Walking" then
		state.set_scanner_state(proj, "Invalidated")
	end
	return proj.epoch
end

function state.new_project_state(cfg: config.BoardConfig, data_root: string?): ProjectState
	local pid = cfg.pid
	local effective_data_root = id_allocator.resolve_data_root(data_root)
	local proj_data_dir = path_util.project_data_dir(pid, effective_data_root)
	local next_id_path = path_util.global_next_id_path(effective_data_root)

	return {
		cfg = cfg,
		data_dir = proj_data_dir,
		next_id_path = next_id_path,
		epoch = 0,
		scan_token = 0,
		scanner_state = "Idle",
		wt_state = "Wt_None",
		wt_blocked_reason = nil,
		wt_progress = nil,
		wt_last_progress_ms = 0,
		wt_active_pid = nil,
		src_map = {},
		duplicate_keys = {},
		card_lanes = nil,
		has_sync_conflicts = false,
		scan_incomplete = false,
		has_scanned = false,
		warned_once = {},
		error_throttle = {},
		rescan_requested = false,
		rescan_callbacks = {},
		active_scan_callbacks = nil,
		last_scan_ms = 0,
		last_selected_id_key = nil,
		last_selected_tags = nil,
	}
end

function state.register_project(proj: ProjectState)
	local norm_root = path_util.normalize(proj.cfg.root)
	state.projects_by_pid[proj.cfg.pid] = proj
	state.projects_by_root[norm_root] = proj
end

return state
