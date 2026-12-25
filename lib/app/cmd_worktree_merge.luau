--!strict
-- Layer 3: `Board: Complete task`、多分支串行 `wt merge` 检查点落盘与跨 Reload 续跑（遵循 SM06）。

local cmd_ports = require("./cmd_ports")
local cmd_session = require("./cmd_session")
local config = require("../domain/config")
local source_sync = require("./source_sync")
local state = require("../domain/state")
local status = require("../domain/status")
local task_format = require("../domain/task_format")
local text = require("../domain/text")
local worktree_index = require("../domain/worktree_index")

local cmd_worktree_merge = {}

export type WtMergeSequenceSpec = {
	proj: state.ProjectState,
	id_key: string,
	task_id: string,
	branches: { string },
	repo_cwd: string,
	visible_lane: string,
	card_tags: { string },
	initial_body: string,
	clean_title_hint: string?,
	wt_bin: string?,
	trigger_pane_id: number?,
	trigger_session_id: string?,
	branch_wt_paths: { [string]: string }?,
	kv_get: ((string) -> any)?,
	kv_set: ((string, any) -> ())?,
}

-- 跨 Reload 恢复路径：仅当目标窗格当前承载的会话 UUID 精确匹配触发会话时才关闭该窗格。
local function close_reload_trigger_pane_if_matched(
	cx: WindowCx?,
	trigger_pane_id: number?,
	trigger_session_id: string?
)
	local expected_sid = text.normalize_session_id(trigger_session_id)
	if cx == nil or trigger_pane_id == nil or not expected_sid then
		return
	end
	local pane = cmd_ports.host().find_pane_info(cx, trigger_pane_id)
	if not pane or pane.kind ~= "agent" or status.is_remote_pane(pane :: any) then
		return
	end
	local cur_sid = text.normalize_session_id(cmd_ports.host().panes.pane_session_ids[trigger_pane_id])
	if cur_sid ~= nil then
		if cur_sid == expected_sid then
			cmd_ports.host().close_pane_and_untrack(cx, trigger_pane_id)
		end
		return
	end

	-- 冷缓存路径：通过 `tern inspect --json` 核对 UUID 一致性后再关闭
	cmd_ports.host().run_tern_inspect(cx, function(panes: { any }?, _err: string?, cur_cx: WindowCx?)
		if not panes or not cur_cx then
			return
		end
		local pane_entry = cmd_ports.host().find_inspected_pane_entry(panes, trigger_pane_id)
		if not pane_entry then
			return
		end
		local raw_session_file = pane_entry.omp_session_file
		local session_file = if type(raw_session_file) == "string" then text.trim(raw_session_file) else ""
		if session_file == "" then
			return
		end
		local sid = text.normalize_session_id(cmd_ports.agent().extract_session_id_from_file(session_file))
		if sid ~= nil and sid == expected_sid then
			cmd_ports.host().close_pane_and_untrack(cur_cx, trigger_pane_id)
		end
	end)
end

local function resolve_current_card_body(spec: WtMergeSequenceSpec): string
	local cur_src = spec.proj.src_map[spec.id_key]
	if cur_src and cur_src.body ~= "" then
		return cur_src.body
	end
	return spec.initial_body
end

local function format_completion_toast(
	res: cmd_ports.CompleteCardResult,
	fallback_title: string,
	merged_worktree: boolean
): (string, string)
	local title = if res.card_title ~= nil and res.card_title ~= "" then res.card_title else fallback_title
	local next_card = res.next_card
	local prefix = if merged_worktree then "已合并 Worktree 并" else "任务已"
	if res.deleted == true and next_card ~= nil then
		local next_id = next_card.id or (if next_card.id_key then next_card.id_key:upper() else "")
		return prefix .. "完成（已替换下期）", if next_id ~= "" then (title .. " → " .. next_id) else title
	elseif res.deleted == true then
		return prefix .. "完成并删除", title
	elseif next_card ~= nil then
		local next_id = next_card.id or (if next_card.id_key then next_card.id_key:upper() else "")
		return prefix .. "完成并生成下期", if next_id ~= "" then (title .. " → " .. next_id) else title
	end
	return if merged_worktree then "已合并 Worktree 并完成任务" else "任务已完成", title
end

local function finalize_task_done(
	spec: WtMergeSequenceSpec,
	branch_i: string,
	cur_body: string,
	active_cx: WindowCx?,
	from_reload_exit: boolean
)
	local proj = spec.proj
	local id_key = spec.id_key
	local cur_src = proj.src_map[id_key]
	local closed_now = cmd_ports.host().close_card_session_panes(
		active_cx,
		cur_body,
		nil,
		nil,
		if from_reload_exit then nil else spec.trigger_pane_id
	)
	if from_reload_exit and spec.trigger_pane_id ~= nil and not closed_now[spec.trigger_pane_id] then
		close_reload_trigger_pane_if_matched(active_cx, spec.trigger_pane_id, spec.trigger_session_id)
	end

	cmd_ports.host().complete_card_async(proj, id_key, {
		worktree_branch_remove = branch_i,
	}, active_cx, function(res, done_cx)
		local eff_cx = done_cx or active_cx
		state.set_wt_state(proj, "Wt_None", nil)
		cmd_ports.host().refresh_chrome()
		if not res.ok then
			if eff_cx then
				eff_cx:toast("error", "Worktree 已合并，但更新任务失败", tostring(res.err))
			end
			return
		end
		if eff_cx then
			cmd_ports.host().publish_agent_states(eff_cx)
			if res.recurrence_warning ~= nil and res.recurrence_warning ~= "" then
				eff_cx:toast("warning", "未生成下期周期任务", res.recurrence_warning)
			end
			local done_src = res.completed_card or proj.src_map[id_key] or cur_src
			local fallback_title = if done_src and done_src.clean_title ~= ""
				then done_src.clean_title
				elseif spec.clean_title_hint and spec.clean_title_hint ~= "" then spec.clean_title_hint
				else id_key:upper()
			local toast_title, toast_detail = format_completion_toast(res, fallback_title, true)
			eff_cx:toast("success", toast_title, toast_detail)
		end
	end)
end

local function settle_merge_failure(
	spec: WtMergeSequenceSpec,
	branch_i: string,
	err_msg: string?,
	active_cx: WindowCx?,
	from_reload_exit: boolean
)
	local proj = spec.proj
	local diag = err_msg or ("wt merge failed for branch " .. branch_i)
	state.set_wt_state(proj, "Wt_Conflict", diag)
	cmd_ports.host().refresh_chrome()

	if from_reload_exit or active_cx == nil then
		if active_cx then
			active_cx:toast("error", "Worktree 合并失败 (" .. branch_i .. ")", diag)
		end
		return
	end

	-- 保留卡片当前泳道及未合入的 `🌿 <branch_i>`，在 worktree 或主仓目录启动新 omp 会话并投递冲突解决草稿。
	local tag_res = config.resolve_card_tag_session(proj.cfg, spec.card_tags)
	local mapped_target = if tag_res.status == "match" then tag_res.target else nil
	local tern_plan: config.TernSessionPlan? = nil
	if mapped_target ~= nil then
		local p, _ = cmd_ports.host().query_tern_session_plan(active_cx, mapped_target)
		tern_plan = p
	end

	local resolved_wt_path, has_wt_dir = cmd_ports.worktree().resolve_dir_for_branch(
		spec.repo_cwd,
		branch_i,
		cmd_ports.host().fs_list(),
		cmd_ports.host().fs_read(),
		cmd_ports.host().fs_exists()
	)
	local wt_path: string? = if has_wt_dir and resolved_wt_path ~= nil then resolved_wt_path else nil
	if wt_path == nil and spec.branch_wt_paths ~= nil then
		local cached_wt = spec.branch_wt_paths[branch_i]
		if cached_wt ~= nil and cmd_ports.fs().is_existing_dir(cached_wt) then
			wt_path = cached_wt
			has_wt_dir = true
		end
	end
	local target_omp_cwd = if wt_path ~= nil then wt_path else spec.repo_cwd
	local conflict_prompt = string.format(
		"wt merge --branch %s failed (%s). Please resolve the rebase conflicts or pre-merge issues.",
		branch_i,
		diag
	)

	local src_task = proj.src_map[spec.id_key]
	local card_model = if src_task ~= nil then src_task.model else nil
	local build_start = cmd_ports.agent().build_omp_start_command
	local conflict_omp_cmd = (if build_start ~= nil then build_start(card_model) else nil) or "omp"

	local conflict_prep: cmd_ports.PreparedCardSession = {
		proj = proj,
		id_key = spec.id_key,
		task_id = spec.task_id,
		visible_lane = spec.visible_lane,
		mapped_target = mapped_target,
		tern_session_plan = tern_plan,
		agent_cwd = spec.repo_cwd,
		prompt = conflict_prompt,
		model = card_model,
		omp_command = conflict_omp_cmd,
	}
	cmd_session.launch_omp_for_prepared_card(
		active_cx,
		conflict_prep,
		target_omp_cwd,
		branch_i,
		if has_wt_dir then wt_path else nil
	)
end

-- SM06 分支检查点落盘：逐个剥离已合入的 `🌿 <branch_i>` 并推进 `idx + 1`，仅在最后一个分支合入后移入 `Done`。
local function settle_merge_success(
	spec: WtMergeSequenceSpec,
	idx: number,
	active_cx: WindowCx?,
	from_reload_exit: boolean,
	merge_step: (next_idx: number, next_cx: WindowCx?) -> ()
)
	local proj = spec.proj
	local branches = spec.branches
	local branch_i = branches[idx]
	local cur_body = resolve_current_card_body(spec)

	local merged_wt_path = if spec.branch_wt_paths ~= nil then spec.branch_wt_paths[branch_i] else nil
	local closed_branch = cmd_ports.host().close_card_session_panes(
		active_cx,
		cur_body,
		branch_i,
		spec.repo_cwd,
		nil,
		merged_wt_path
	)
	if merged_wt_path ~= nil then
		worktree_index.remove_path(state.worktree_index, merged_wt_path)
	end
	worktree_index.remove_by_branch(state.worktree_index, spec.repo_cwd, branch_i)
	if spec.trigger_pane_id ~= nil and closed_branch[spec.trigger_pane_id] then
		spec.trigger_pane_id = nil
	end
	if idx < #branches then
		cmd_ports.host().mutate_card_async(proj, spec.id_key, {
			worktree_branch_remove = branch_i,
		}, active_cx, function(ok_chk, chk_err, done_cx)
			local eff_cx = done_cx or active_cx
			if not ok_chk then
				state.set_wt_state(proj, "Wt_None", nil)
				cmd_ports.host().refresh_chrome()
				if eff_cx then
					eff_cx:toast("error", "Worktree 已合并，但更新看板失败", tostring(chk_err))
				end
				return
			end
			state.set_wt_progress(proj, nil)
			merge_step(idx + 1, eff_cx)
		end)
	else
		finalize_task_done(spec, branch_i, cur_body, active_cx, from_reload_exit)
	end
end

local function start_branch_merge(
	spec: WtMergeSequenceSpec,
	idx: number,
	step_cx: WindowCx?,
	kv_get: ((string) -> any)?,
	kv_set: ((string, any) -> ())?,
	on_settled: (idx: number, merge_res: cmd_ports.WtMergeResult?, err_msg: string?, active_cx: WindowCx?, from_reload: boolean) -> ()
)
	local worktree = cmd_ports.worktree()
	local proj = spec.proj
	local branch_i = spec.branches[idx]
	local sys = cmd_ports.system()
	local wt_bin = spec.wt_bin
		or sys.resolve_executable(
			"wt",
			cmd_ports.host().cached_shell_path(),
			cmd_ports.host().fs_exists(),
			cmd_ports.host().cached_home()
		)
	if not wt_bin then
		state.set_wt_state(proj, "Wt_Conflict", "Worktrunk (wt) not found")
		cmd_ports.host().refresh_chrome()
		if step_cx then
			step_cx:toast("error", "未找到 Worktrunk (wt)", "请安装 Worktrunk (wt) 或将其加入 PATH。")
		end
		return
	end
	spec.wt_bin = wt_bin

	if proj.wt_state ~= "Wt_Merging" then
		state.set_wt_state(proj, "Wt_Merging", nil)
	end
	cmd_ports.host().refresh_chrome()

	local proc_spawn, proc_run = cmd_ports.host().wt_exec_backends()
	local cur_body_for_ckpt = resolve_current_card_body(spec)
	local ckpt_sids: { string } = {}
	local ckpt_link_lines: { string } = {}
	for _, link in ipairs(task_format.extract_session_links(cur_body_for_ckpt)) do
		table.insert(ckpt_sids, link.session_id)
		local line = "💬 " .. link.session_id
		if link.worktree_branch and link.worktree_branch ~= "" then
			line = line .. " 🌿 " .. link.worktree_branch
		end
		table.insert(ckpt_link_lines, line)
	end
	local persisted_sids: { string }? = if #ckpt_sids > 0 then ckpt_sids else nil
	local persisted_body_snapshot: string? = if #ckpt_link_lines > 0
		then table.concat(ckpt_link_lines, "\n")
		else nil

	-- 在 `wt merge` 删除 worktree 元数据之前，先快照目标分支的真实目录路径供合入后关闭残留窗格（含跨 Reload 续跑）。
	local pre_wt_path, pre_has_wt = worktree.resolve_dir_for_branch(
		spec.repo_cwd,
		branch_i,
		cmd_ports.host().fs_list(),
		cmd_ports.host().fs_read(),
		cmd_ports.host().fs_exists()
	)
	if not pre_has_wt or pre_wt_path == nil then
		local idx_entry = worktree_index.find_by_branch(state.worktree_index, spec.repo_cwd, branch_i)
		if idx_entry ~= nil then
			pre_wt_path = idx_entry.path
		end
	end
	if pre_wt_path ~= nil then
		local path_map = spec.branch_wt_paths or {}
		path_map[branch_i] = pre_wt_path
		spec.branch_wt_paths = path_map
	end

	local spawned_pid: number? = nil
	worktree.merge_worktree_for_card(
		branch_i,
		{
			wt_bin = wt_bin,
			repo_cwd = spec.repo_cwd,
			env = sys.build_exec_env(cmd_ports.host().cached_shell_path(), cmd_ports.host().cached_home()),
			wrap_exec_argv = sys.wrap_exec_argv,
			process_spawn = proc_spawn,
			process_run = proc_run or (if cmd_ports.host().process_run then cmd_ports.host().process_run() else nil),
			timer = cmd_ports.host().timer(),
			on_started = function(pid: number)
				spawned_pid = pid
				proj.wt_active_pid = pid
				worktree.save_pending_merge({
					pid = pid,
					project_pid = proj.cfg.pid,
					project_root = proj.cfg.root,
					id_key = spec.id_key,
					task_id = spec.task_id,
					branches = spec.branches,
					idx = idx,
					repo_cwd = spec.repo_cwd,
					visible_lane = spec.visible_lane,
					card_tags = spec.card_tags,
					started_ms = cmd_ports.host().wall_now_ms(),
					trigger_pane_id = spec.trigger_pane_id,
					trigger_session_id = spec.trigger_session_id,
					session_ids = persisted_sids,
					body_snapshot = persisted_body_snapshot,
					branch_wt_paths = spec.branch_wt_paths,
				}, kv_get, kv_set)
			end,
			on_progress = function(prog: string, _prog_cx: WindowCx?)
				cmd_ports.host().update_wt_live_progress(proj, prog)
			end,
			json_decode = cmd_ports.host().json_decode(),
		},
		step_cx,
		function(merge_res: cmd_ports.WtMergeResult?, err_msg: string?, done_cx: WindowCx?)
			if spawned_pid ~= nil then
				worktree.remove_pending_merge(spawned_pid, kv_get, kv_set)
			end
			on_settled(idx, merge_res, err_msg, done_cx, false)
		end
	)
end

local function make_wt_merge_runner(spec: WtMergeSequenceSpec)
	local default_get, default_set = cmd_ports.host().kv_ops()
	local kv_get = spec.kv_get or default_get
	local kv_set = spec.kv_set or default_set
	local merge_step: (idx: number, step_cx: WindowCx?) -> ()

	local function settle_step(
		idx: number,
		merge_res: cmd_ports.WtMergeResult?,
		err_msg: string?,
		active_cx: WindowCx?,
		from_reload_exit: boolean
	)
		if merge_res ~= nil then
			settle_merge_success(spec, idx, active_cx, from_reload_exit, merge_step)
		else
			settle_merge_failure(spec, spec.branches[idx], err_msg, active_cx, from_reload_exit)
		end
	end

	merge_step = function(idx: number, step_cx: WindowCx?)
		start_branch_merge(spec, idx, step_cx, kv_get, kv_set, settle_step)
	end

	return {
		start = merge_step,
		settle = settle_step,
	}
end

local function restore_initial_body_from_pending(rec: cmd_ports.PendingWtMergeRecord): string
	if type(rec.body_snapshot) == "string" and rec.body_snapshot ~= "" then
		return rec.body_snapshot
	end
	if type(rec.session_ids) == "table" and #rec.session_ids > 0 then
		local lines: { string } = {}
		for _, sid in ipairs(rec.session_ids) do
			if type(sid) == "string" and sid ~= "" then
				table.insert(lines, "💬 " .. sid)
			end
		end
		return table.concat(lines, "\n")
	end
	return ""
end

local function build_merge_spec_from_pending(
	proj: state.ProjectState,
	rec: cmd_ports.PendingWtMergeRecord,
	kv_get: ((string) -> any)?,
	kv_set: ((string, any) -> ())?
): WtMergeSequenceSpec
	return {
		proj = proj,
		id_key = rec.id_key,
		task_id = rec.task_id,
		branches = rec.branches,
		repo_cwd = rec.repo_cwd,
		visible_lane = rec.visible_lane,
		card_tags = rec.card_tags or {},
		initial_body = restore_initial_body_from_pending(rec),
		clean_title_hint = nil,
		wt_bin = nil,
		trigger_pane_id = rec.trigger_pane_id,
		trigger_session_id = rec.trigger_session_id,
		branch_wt_paths = rec.branch_wt_paths,
		kv_get = kv_get,
		kv_set = kv_set,
	}
end

function cmd_worktree_merge.resume_wt_merge_from_exit(
	proj: state.ProjectState,
	rec: cmd_ports.PendingWtMergeRecord,
	exit_res: cmd_ports.WtProcessResult,
	cx: WindowCx?,
	kv_get: ((string) -> any)?,
	kv_set: ((string, any) -> ())?
)
	local runner = make_wt_merge_runner(build_merge_spec_from_pending(proj, rec, kv_get, kv_set))
	local parsed, merge_err = cmd_ports.worktree().parse_wt_merge_result(exit_res, cmd_ports.host().json_decode())
	if parsed ~= nil and parsed.branch == nil then
		parsed.branch = rec.branches[rec.idx]
	end
	runner.settle(rec.idx, parsed, merge_err, cx, true)
end

function cmd_worktree_merge.complete_task_for_card(
	cx: WindowCx,
	proj: state.ProjectState,
	id_key: string,
	snap: cmd_ports.CardSnapshot,
	linked_pane: number?
)
	local busy, busy_op = state.check_worktree_busy(proj)
	if busy then
		cmd_ports.host().toast_worktree_busy(cx, busy_op, "merging")
		return
	end
	local branches = task_format.extract_worktree_branches(snap.body)

	-- 分支 A：卡片未绑定任何 `🌿 <branch>`，直接关闭关联窗格并走原子完成收口（`🔁` + `🏁`）。
	if #branches == 0 then
		cmd_ports.host().close_card_session_panes(cx, snap.body, nil, nil, linked_pane)
		cmd_ports.host().complete_card_async(proj, id_key, nil, cx, function(res, done_cx)
			local eff_cx = done_cx or cx
			if not res.ok then
				eff_cx:toast("error", "完成任务失败", tostring(res.err))
				return
			end
			cmd_ports.host().publish_agent_states(eff_cx)
			if res.recurrence_warning ~= nil and res.recurrence_warning ~= "" then
				eff_cx:toast("warning", "未生成下期周期任务", res.recurrence_warning)
			end
			local fallback_title = if snap.clean_title and snap.clean_title ~= "" then snap.clean_title else id_key:upper()
			local toast_title, toast_detail = format_completion_toast(res, fallback_title, false)
			eff_cx:toast("success", toast_title, toast_detail)
		end)
		return
	end

	-- 分支 B：卡片绑定 1 条及以上 `🌿 <branch>`，串行执行 `wt merge` 并在每步检查点落盘。
	local repo_cwd = cmd_ports.host().resolve_card_agent_cwd(cx, proj.cfg, snap.tags, "未找到仓库工作目录")
	if not repo_cwd then
		return
	end

	local wt_bin = cmd_ports.system().resolve_executable(
		"wt",
		cmd_ports.host().cached_shell_path(),
		cmd_ports.host().fs_exists(),
		cmd_ports.host().cached_home()
	)
	if not wt_bin then
		cx:toast("error", "未找到 Worktrunk (wt)", "请安装 Worktrunk (wt) 或将其加入 PATH。")
		return
	end

	state.set_wt_state(proj, "Wt_Merging", nil)
	cmd_ports.host().refresh_chrome()

	local runner = make_wt_merge_runner({
		proj = proj,
		id_key = id_key,
		task_id = snap.task_id,
		branches = branches,
		repo_cwd = repo_cwd,
		visible_lane = snap.lane,
		card_tags = snap.tags,
		initial_body = snap.body,
		clean_title_hint = snap.clean_title,
		wt_bin = wt_bin,
		trigger_pane_id = linked_pane,
		trigger_session_id = if linked_pane ~= nil then cmd_ports.host().panes.pane_session_ids[linked_pane] else nil,
	})
	runner.start(1, cx)
end

function cmd_worktree_merge.run_complete_task(cx: WindowCx)
	cmd_ports.host().resolve_focused_or_selected_card_async(
		cx,
		function(aborted, linked_pane, proj, id_key, src_task, card_tags, next_cx)
			if aborted then
				return
			end
			local active_cx = next_cx or cx
			if not proj or not id_key or not src_task then
				active_cx:toast("info", "未选中卡片", "请先聚焦看板并选中一张卡片，或聚焦已关联任务的 omp 窗格。")
				return
			end

			local snap = cmd_ports.host().project_card(proj, id_key, src_task, card_tags, "Review")
			cmd_worktree_merge.complete_task_for_card(active_cx, proj, id_key, snap, linked_pane)
		end
	)
end

return cmd_worktree_merge
