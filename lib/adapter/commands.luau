--!strict
-- Layer 4: 5 条 Palette 命令注册入口与对外兼容门面（严禁注册独立 sync / link-session / unlink-session / start-session / open-session）。

local cmd_ports = require("../app/cmd_ports")
local cmd_session = require("../app/cmd_session")
local cmd_worktree_create = require("../app/cmd_worktree_create")
local cmd_worktree_merge = require("../app/cmd_worktree_merge")
local config = require("../domain/config")
local const = require("../domain/const")
local board_bridge = require("./board_bridge")
local path_util = require("../domain/path_util")
local source_sync = require("../app/source_sync")
local state = require("../domain/state")
local status = require("../domain/status")
local sync_client = require("./sync_client")

local commands = {}

export type OrchestratorHooks = cmd_ports.OrchestratorHooksPort

function commands.set_hooks(hooks: OrchestratorHooks?)
	cmd_ports.host().set_hooks(hooks)
end

function commands.sync_agent_tab_colors(cx: WindowCx?)
	cmd_ports.host().sync_agent_tab_colors(cx)
end

commands.prompt_and_pick_omp_session = cmd_session.prompt_and_pick_omp_session

function commands.forget_agent_pane_probe(pane_id: number)
	cmd_ports.agent().forget_agent_pane_probe(pane_id)
end

function commands.revalidate_linked_agent_panes(cx: WindowCx?)
	cmd_ports.agent().revalidate_linked_agent_panes(cx)
end

function commands.probe_all_agent_pane_links(cx: WindowCx?, force: boolean?)
	cmd_ports.agent().probe_all_agent_pane_links(cx, force)
end

function commands.probe_agent_pane_link(cx: WindowCx, pane_id: number, force: boolean?)
	cmd_ports.agent().probe_agent_pane_link(cx, pane_id, force)
end

function commands.probe_draft_pane_session(cx: WindowCx?, pane_id: number)
	cmd_ports.agent().probe_draft_pane_session(cx, pane_id)
end

commands.resume_wt_merge_from_exit = cmd_worktree_merge.resume_wt_merge_from_exit

local function with_resolved_task(
	cx: WindowCx,
	proj: state.ProjectState,
	id_key: string,
	action: (active_cx: WindowCx, norm_key: string, snap: cmd_ports.CardSnapshot) -> ()
)
	cmd_ports.host().resolve_card_snapshot_by_id_async(proj, id_key, cx, function(norm_key, snap, _src, next_cx)
		local active_cx = next_cx or cx
		if not norm_key or not snap then
			active_cx:toast("error", "未找到任务", id_key:upper())
			return
		end
		action(active_cx, norm_key, snap)
	end)
end

function commands.start_session_for_task(cx: WindowCx, proj: state.ProjectState, id_key: string)
	with_resolved_task(cx, proj, id_key, function(active_cx, norm_key, snap)
		cmd_session.start_session_for_card(active_cx, proj, norm_key, snap)
		board_bridge.publish_agent_states(active_cx)
	end)
end

function commands.start_worktree_for_task(cx: WindowCx, proj: state.ProjectState, id_key: string)
	with_resolved_task(cx, proj, id_key, function(active_cx, norm_key, snap)
		cmd_worktree_create.start_worktree_for_card(active_cx, proj, norm_key, snap)
		board_bridge.publish_agent_states(active_cx)
	end)
end

function commands.open_session_for_task(cx: WindowCx, proj: state.ProjectState, id_key: string, target_sid: string?)
	with_resolved_task(cx, proj, id_key, function(active_cx, norm_key, snap)
		cmd_session.open_session_for_card(active_cx, proj, norm_key, snap, target_sid)
		board_bridge.publish_agent_states(active_cx)
	end)
end

-- 合并打开「看板」（board.main Block）：
-- - 已配置项目：打开看板并按需触发外部 Markdown 扫描；
-- - 尚未创建 `.tern/board.json` 或配置缺失（FM-1）：依然打开看板 Block，呈现结构化配置指引空态，绝不静默创建空 `{}` 或 `TASKS.md`。
local function run_open_board(cx: WindowCx)
	local host = cmd_ports.host()
	local hooks = host.get_hooks()
	if not hooks then
		return
	end
	local proj = hooks.resolve_active_project(cx)
	if proj ~= nil then
		local refreshed, ref_err = hooks.register_or_refresh_project(proj.cfg.root)
		local target = refreshed or proj
		if not refreshed and ref_err then
			cx:toast("warning", "看板配置存在错误", tostring(ref_err))
		end
		board_bridge.open_board_in_tab(cx, target)
		if config.can_scan(target.cfg) then
			hooks.run_project_scan(target, cx, nil)
		end
		return
	end

	local focused_info, panes, tabs = host.get_focused_context(cx)
	local start_dir = status.resolve_auto_init_start_dir(focused_info :: any, panes :: any, tabs :: any)
	if not start_dir or start_dir == "" then
		cx:toast("error", "无法打开看板", "未找到有效的本地工作目录。")
		return
	end

	local fs_port = cmd_ports.fs()
	if fs_port.has_config_in_cwd(start_dir, host.fs_exists()) then
		local registered, reg_err = hooks.register_or_refresh_project(start_dir)
		if registered ~= nil then
			board_bridge.open_board_in_tab(cx, registered)
			if config.can_scan(registered.cfg) then
				hooks.run_project_scan(registered, cx, nil)
			end
			return
		end
		if reg_err then
			cx:toast("warning", "看板配置存在错误", tostring(reg_err))
		end
	end

	board_bridge.open_board_for_root(cx, start_dir)
end

local function run_edit_task(cx: WindowCx)
	local host = cmd_ports.host()
	host.resolve_focused_or_selected_card_async(
		cx,
		function(aborted, _, proj, id_key, src_task, _card_tags, next_cx)
			if aborted then
				return
			end
			local active_cx = next_cx or cx
			if not proj or not id_key or not src_task then
				active_cx:toast(
					"info",
					"未选中卡片",
					"请先聚焦看板并选中一张卡片，或聚焦已关联任务的 omp 窗格。"
				)
				return
			end

			board_bridge.open_board_in_tab(active_cx, proj, {
				op = "open_editor",
				id_key = id_key,
			})
		end
	)
end

type ConflictStats = {
	merged_deleted: number,
	source_reassigned: number,
	session_links_stripped: number,
	total_entries: number,
}

-- 将重复与冲突统计格式化为简洁中文摘要。
function commands.summarize_conflicts(
	stats: {
		merged_deleted: number,
		source_reassigned: number,
		session_links_stripped: number,
	},
	skipped: number?
): string
	local parts: { string } = {}
	if stats.merged_deleted > 0 then
		table.insert(parts, string.format("合并删除 %d", stats.merged_deleted))
	end
	if stats.source_reassigned > 0 then
		table.insert(parts, string.format("重分配 ID %d", stats.source_reassigned))
	end
	if stats.session_links_stripped > 0 then
		table.insert(parts, string.format("移除重复 💬 %d", stats.session_links_stripped))
	end
	if skipped ~= nil and skipped > 0 then
		table.insert(parts, string.format("跳过 %d", skipped))
	end
	return table.concat(parts, " · ")
end

local function build_conflict_pick_items(
	conflicts: { source_sync.DuplicateConflict }
): ({ PickItem }, ConflictStats)
	local stats: ConflictStats = {
		merged_deleted = 0,
		source_reassigned = 0,
		session_links_stripped = 0,
		total_entries = 0,
	}
	local detail_items: { PickItem } = {}

	for _, conflict in ipairs(conflicts) do
		local keep_file = path_util.basename(conflict.primary_path)
		local keep_loc = keep_file .. ":" .. tostring(conflict.primary_line)
		for _, entry in ipairs(conflict.entries) do
			stats.total_entries += 1
			local op_label: string
			local file_label = path_util.basename(entry.path) .. ":" .. tostring(entry.line)
			local detail_text = file_label

			if entry.action == "merge_delete" or entry.action == "merge_append_delete" then
				stats.merged_deleted += 1
				op_label = if entry.action == "merge_append_delete"
					then string.format("追加正文并删副本（留 %s）", conflict.id)
					else string.format("合并删除（留 %s）", conflict.id)
				if entry.path == conflict.primary_path then
					detail_text = string.format("删 %s · 留 L%d", file_label, conflict.primary_line)
				else
					detail_text = string.format("删 %s · 留 %s", file_label, keep_loc)
				end
			elseif entry.action == "strip_session_link" then
				stats.session_links_stripped += 1
				op_label = string.format("移除重复 💬（留给 %s）", conflict.id)
			else
				stats.source_reassigned += 1
				op_label = "源文件重分配 ID"
			end

			local title_preview = if entry.clean_title ~= "" then entry.clean_title else "(无标题)"
			table.insert(detail_items, {
				label = string.format("[%s] %s · %s", entry.id, op_label, title_preview),
				detail = detail_text,
				group = "将执行的变更明细（选中打开文件查看）",
				icon = "file-text",
				action_kind = "open_file",
				target_path = entry.path,
				target_line = entry.line,
			})
		end
	end

	local summary_detail = commands.summarize_conflicts(stats)
	local items: { PickItem } = {
		{
			label = "确认自动处理全部重复与冲突（直接修改 Markdown 源文件）",
			detail = summary_detail,
			group = "确认操作",
			icon = "check",
			action_kind = "resolve_all",
		},
		{
			label = "暂不修改，保持跳过",
			detail = "保留现状，不修改源文件",
			group = "确认操作",
			icon = "x",
			action_kind = "skip",
		},
	}
	for _, item in ipairs(detail_items) do
		table.insert(items, item)
	end
	return items, stats
end

local function count_source_tasks(src_map: { [string]: any }): number
	local count = 0
	for _, _ in pairs(src_map) do
		count += 1
	end
	return count
end

local function prompt_resolve_scan_conflicts(
	proj: state.ProjectState,
	conflicts: { source_sync.DuplicateConflict },
	active_cx: WindowCx
)
	local items, stats = build_conflict_pick_items(conflicts)
	active_cx:pick({
		placeholder = string.format(
			"发现 %d 组重复或冲突任务（%d 条待处理），是否自动处理并修改 Markdown 源文件？",
			#conflicts,
			stats.total_entries
		),
		icon = "refresh",
		action = "confirm",
		items = items,
	}):next(function(choice: PickItem?, _err: string?, pick_cx: WindowCx?)
		if not choice or not pick_cx then
			return
		end
		local kind = (choice :: any).action_kind
		if kind == "open_file" then
			local target_path = (choice :: any).target_path
			local target_line = (choice :: any).target_line or 1
			if type(target_path) == "string" and target_path ~= "" then
				pcall(function()
					pick_cx.docs:open(target_path, { how = "beside", line = target_line })
				end)
			end
			return
		end
		if kind ~= "resolve_all" then
			pick_cx:toast(
				"info",
				"已跳过重复 ID 修复",
				string.format("保留 %d 处重复 Task ID 未处理", #conflicts)
			)
			return
		end

		sync_client.resolve_conflicts(proj, conflicts, pick_cx, function(
			fix_res: source_sync.ConflictResolutionResult,
			resolved_cx: WindowCx?
		)
			local fixed_total = fix_res.merged_deleted
				+ fix_res.source_reassigned
				+ fix_res.session_links_stripped
			if fixed_total == 0 and #fix_res.errors > 0 then
				if resolved_cx then
					resolved_cx:toast("error", "重复与冲突自动处理失败", fix_res.errors[1])
				end
				return
			end

			local fix_summary = commands.summarize_conflicts(fix_res, fix_res.skipped)
			local host = cmd_ports.host()
			local hooks = host.get_hooks()
			if hooks then
				host.schedule_yield(const.YIELD_MS, resolved_cx, function(scan_cx: WindowCx?)
					hooks.run_project_scan(proj, scan_cx, function(
						next_res: source_sync.ScanCommitResult,
						done_cx: WindowCx?
					)
						if not done_cx then
							return
						end
						local count = count_source_tasks(next_res.src_map)
						local level: ToastLevel =
							if fix_res.skipped > 0 or #fix_res.errors > 0 then "info" else "success"
						done_cx:toast(
							level,
							"重复 ID 已修复并重新同步",
							string.format("%s · 已同步 %d 个任务 (%s)", fix_summary, count, proj.cfg.name)
						)
					end)
				end)
			elseif resolved_cx then
				resolved_cx:toast("success", "重复 ID 已修复", fix_summary)
			end
		end)
	end)
end

function commands.run_scan_for_project(cx: WindowCx, proj: state.ProjectState)
	local host = cmd_ports.host()
	local hooks = host.get_hooks()
	if not hooks then
		return
	end
	if not config.can_scan(proj.cfg) then
		cx:toast(
			"error",
			"未配置有效的扫描源",
			proj.cfg.scan_paths_error or proj.cfg.config_error or "请在 .tern/board.json 中配置 sync.inbox_path（或 sync.scan_paths）。"
		)
		return
	end
	hooks.run_project_scan(proj, cx, function(res: source_sync.ScanCommitResult, done_cx: WindowCx?)
		local toast_cx = done_cx
		if not toast_cx then
			return
		end
		local conflicts = res.conflicts
		if conflicts ~= nil and #conflicts > 0 then
			prompt_resolve_scan_conflicts(proj, conflicts, toast_cx)
			return
		end
		if res.errors ~= nil and #res.errors > 0 and res.scan_incomplete ~= true then
			toast_cx:toast("error", "看板同步失败", tostring(res.errors[1]))
		elseif res.scan_incomplete == true then
			local count = count_source_tasks(res.src_map)
			toast_cx:toast(
				"warning",
				"看板同步不完整",
				string.format("已同步 %d 个任务 (%s)；存在目录/文件读取失败或超出扫描上限，请检查日志。", count, proj.cfg.name)
			)
		else
			local count = count_source_tasks(res.src_map)
			local detail = string.format("已同步 %d 个任务 (%s)", count, proj.cfg.name)
			if proj.cfg.inbox_path_error ~= nil then
				detail ..= "；提示：sync.inbox_path 未配置，暂不可新建任务"
			end
			toast_cx:toast("success", "看板同步完成", detail)
		end
	end)
end

board_bridge.set_project_sync_handler(commands.run_scan_for_project)

local function make_agent_pane_task_available(require_undone: boolean): (cx: WindowCx) -> boolean
	return function(cx: WindowCx): boolean
		local ok, focused_id = pcall(function()
			return cx.session:focused()
		end)
		if not ok or focused_id == nil then
			return false
		end
		local host = cmd_ports.host()
		local focused_info = host.find_pane_info(cx, focused_id)
		return status.is_agent_pane_task_command_available(
			focused_info :: any,
			state.projects_by_pid,
			host.panes.omp_agent_panes,
			host.panes.linked_task_by_pane,
			require_undone,
			state.worktree_index
		)
	end
end

function commands.register(custom_cmd_fn: ((CommandDef) -> ())?)
	local register_cmd = custom_cmd_fn or tern.command
	local available_linked_agent_pane = make_agent_pane_task_available(false)
	local available_undone_agent_pane = make_agent_pane_task_available(true)

	-- 1. Board: 打开看板
	register_cmd({
		id = "open",
		title = "Board: 打开看板",
		icon = "columns",
		run = run_open_board,
	})

	-- 2. Board: 新建任务
	register_cmd({
		id = "add-task",
		title = "Board: 新建任务",
		icon = "plus",
		run = function(cx: WindowCx)
			cmd_session.run_add_task(cx)
		end,
	})

	-- 3. Board: 编辑任务（仅在已关联任务的 omp 窗格露出；状态栏同源依赖）
	register_cmd({
		id = "edit-task",
		title = "Board: 编辑任务",
		icon = "edit",
		available = available_linked_agent_pane,
		run = run_edit_task,
	})

	-- 4. Board: 新建 Worktree（仅在已关联未完成任务的 omp 窗格露出；状态栏同源依赖）
	register_cmd({
		id = "start-worktree",
		title = "Board: 新建 Worktree",
		icon = "git-branch",
		available = available_undone_agent_pane,
		run = cmd_worktree_create.run_start_worktree,
	})

	-- 5. Board: 完成任务（仅在已关联未完成任务的 omp 窗格露出；状态栏同源依赖）
	register_cmd({
		id = "complete-task",
		title = "Board: 完成任务",
		icon = "check",
		available = available_undone_agent_pane,
		run = cmd_worktree_merge.run_complete_task,
	})
end

return commands
