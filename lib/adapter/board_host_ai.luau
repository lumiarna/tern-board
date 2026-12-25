--!strict
-- Layer 4: Host 侧看板的 AI 自动排优先级流程编排（显式状态机、子进程调用、批量写回确认与局部回滚保护）。

local const = require("../domain/const")
local host_sync = require("./board_host_sync")
local board_ai = require("../domain/board_ai")
local board_model = require("../domain/board_model")
local board_view = require("./board_view")
local text = require("../domain/text")

type BlockState = host_sync.BlockState

local M = {}

local function get_active_plan(st: BlockState): board_ai.AiPrioritizePlan?
	if st.ai.phase == "preview" or st.ai.phase == "error" then
		return st.ai.plan
	end
	return nil
end

local function is_ai_modal_open(st: BlockState): boolean
	return st.active_modal ~= nil and st.active_modal.kind == "ai_prioritize"
end

function M.build_ai_ui_state(st: BlockState, proj: board_model.BoardProjection): board_view.AiUiState
	local ai = st.ai
	local plan = get_active_plan(st)
	local err_msg: string? = if ai.phase == "error" then ai.error else nil

	local max_guidance_c = text.utf16_len(st.ai_guidance)
	local guidance_cursor = if type(st.ai_guidance_cursor) == "number"
		then math.max(0, math.min(max_guidance_c, st.ai_guidance_cursor))
		else max_guidance_c

	-- 仅在弹窗处于 `config` 阶段时扫描候选列表；弹窗关闭或处于 running/preview/error 阶段均零扫描。
	if not is_ai_modal_open(st) or ai.phase ~= "config" then
		return {
			phase = ai.phase,
			scope = st.ai_scope,
			guidance = st.ai_guidance,
			guidance_cursor = guidance_cursor,
			candidate_count = if ai.phase == "running" then ai.candidate_count else 0,
			unassigned_count = 0,
			current_count = 0,
			truncated_count = 0,
			plan = plan,
			error = err_msg,
		}
	end

	local unassigned_sel = board_ai.select_candidates(proj, "unassigned")
	local current_sel = board_ai.select_candidates(proj, "current")
	local active_sel = if st.ai_scope == "unassigned" then unassigned_sel else current_sel
	return {
		phase = ai.phase,
		scope = st.ai_scope,
		guidance = st.ai_guidance,
		guidance_cursor = guidance_cursor,
		candidate_count = if ai.phase == "running" then ai.candidate_count else #active_sel.cards,
		unassigned_count = unassigned_sel.total_eligible,
		current_count = current_sel.total_eligible,
		truncated_count = active_sel.truncated_count,
		plan = plan,
		error = err_msg,
	}
end

function M.open_modal(st: BlockState)
	local proj = st.projection or host_sync.compute_projection(st)
	st.active_modal = {
		kind = "ai_prioritize",
		guidance_focused = false,
	}
	local keep_state = st.ai.phase == "running"
		or st.ai.phase == "preview"
		or st.ai.phase == "error"
	if not keep_state then
		st.ai = { phase = "config" }
		local unassigned = board_ai.select_candidates(proj, "unassigned")
		st.ai_scope = if unassigned.total_eligible > 0 then "unassigned" else "current"
	end
end

function M.set_scope(st: BlockState, val: string)
	if val == "unassigned" or val == "current" then
		st.ai_scope = val :: board_ai.AiScope
	end
end

function M.cancel(st: BlockState)
	st.ai_run_token += 1
	st.ai = { phase = "config" }
end

function M.back_to_config(st: BlockState)
	st.ai_run_token += 1
	st.ai = { phase = "config" }
end

function M.back_to_preview(st: BlockState)
	local plan = get_active_plan(st)
	if plan ~= nil then
		st.ai_run_token += 1
		st.ai = { phase = "preview", plan = plan }
	else
		M.back_to_config(st)
	end
end

function M.toggle_item(st: BlockState, val: string)
	local plan = get_active_plan(st)
	if not plan or val == "" then
		return
	end
	local target = val:lower()
	for _, it in ipairs(plan.items) do
		if it.id_key == target then
			it.selected = not it.selected
			break
		end
	end
end

function M.set_selection_mode(st: BlockState, mode: "changed" | "all" | "none")
	local plan = get_active_plan(st)
	if not plan then
		return
	end
	for _, it in ipairs(plan.items) do
		if mode == "changed" then
			it.selected = it.changed
		elseif mode == "all" then
			it.selected = true
		else
			it.selected = false
		end
	end
end

local function set_ai_analysis_error(st: BlockState, cx: BlockCx, err_msg: string)
	st.ai = { phase = "error", error = err_msg }
	if not is_ai_modal_open(st) then
		host_sync.send_toast(st, cx, "error", "AI 排优先级失败", err_msg)
	end
end

local function handle_ai_process_result(
	st: BlockState,
	cx: BlockCx,
	res: any,
	candidates: { board_model.CardProjection }
)
	if res == nil then
		set_ai_analysis_error(st, cx, "AI 子进程未返回结果")
		return
	end
	if res.timed_out then
		set_ai_analysis_error(
			st,
			cx,
			"AI 分析超时（超过 "
				.. tostring(math.floor(const.BOARD_AI_TIMEOUT_MS / 1000))
				.. " 秒），请缩小范围或重试。"
		)
		return
	end
	if res.status ~= 0 then
		local detail = text.truncate_utf8(text.trim(tostring(res.stderr or res.stdout or "")), 240)
		set_ai_analysis_error(
			st,
			cx,
			"omp 执行失败 (exit "
				.. tostring(res.status)
				.. ")"
				.. (if detail ~= "" then (": " .. detail) else "")
		)
		return
	end
	local plan, parse_err = board_ai.parse_response(
		tostring(res.stdout or ""),
		candidates,
		host_sync.json_decode
	)
	if not plan then
		set_ai_analysis_error(st, cx, parse_err or "解析 AI 结果失败")
		return
	end
	st.ai = { phase = "preview", plan = plan }
end

local function reconstruct_candidates_by_ids(
	st: BlockState,
	candidate_ids: { string }?
): { board_model.CardProjection }
	local proj = st.projection or host_sync.compute_projection(st)
	if type(candidate_ids) == "table" and #candidate_ids > 0 then
		local out: { board_model.CardProjection } = {}
		local seen: { [string]: boolean } = {}
		for _, raw_id in ipairs(candidate_ids) do
			if type(raw_id) == "string" and raw_id ~= "" then
				local k = raw_id:lower()
				local card = proj.cards_by_key[k]
				if card ~= nil and not seen[k] then
					seen[k] = true
					table.insert(out, card)
				end
			end
		end
		if #out > 0 then
			return out
		end
	end
	return board_ai.select_candidates(proj, st.ai_scope).cards
end

local function priority_spec_to_value(spec: string): string?
	return if spec == "__clear__" or spec == "" then nil else spec
end

local function clone_undo_snapshot(raw: any): host_sync.AiUndoSnapshot?
	if type(raw) ~= "table" or type(raw.items) ~= "table" then
		return nil
	end
	local items: { host_sync.AiUndoEntry } = {}
	for _, it in ipairs(raw.items) do
		if
			type(it) == "table"
			and type(it.id) == "string"
			and it.id ~= ""
			and type(it.prev_priority) == "string"
			and type(it.applied_priority) == "string"
		then
			table.insert(items, {
				id = it.id:lower(),
				prev_priority = it.prev_priority,
				applied_priority = it.applied_priority,
				md_reverted = if it.md_reverted == true then true else nil,
			})
		end
	end
	local applied_count = if type(raw.applied_count) == "number" and raw.applied_count > 0
		then math.floor(raw.applied_count)
		else #items
	if applied_count <= 0 or #items == 0 then
		return nil
	end
	return {
		items = items,
		applied_count = applied_count,
		partial = if raw.partial == true then true else nil,
	}
end

function M.build_ai_undo_ui_state(st: BlockState): board_view.AiUndoUiState?
	local snap = st.ai_last_undo
	if snap == nil or snap.applied_count <= 0 then
		return nil
	end
	return {
		count = snap.applied_count,
		undoing = st.ai_undoing == true,
	}
end

local function is_valid_saved_plan(raw: any): boolean
	return type(raw) == "table"
		and type(raw.items) == "table"
		and type(raw.total_count) == "number"
		and type(raw.changed_count) == "number"
end

function M.export_saved_state(
	st: BlockState
): (boolean?, string?, string?, host_sync.SavedAiState?, host_sync.AiUndoSnapshot?)
	local modal_open = is_ai_modal_open(st)
	local ai = st.ai
	local undo_saved = clone_undo_snapshot(st.ai_last_undo)
	if not modal_open and ai.phase == "config" then
		return nil, nil, nil, nil, undo_saved
	end

	local scope: string? = st.ai_scope
	local guidance: string? = if st.ai_guidance ~= "" then st.ai_guidance else nil
	local ai_saved: host_sync.SavedAiState? = nil

	if ai.phase == "running" then
		ai_saved = {
			phase = "running",
			candidate_count = ai.candidate_count,
			candidate_ids = ai.candidate_ids,
			started_at_ms = ai.started_at_ms,
			process_pid = ai.process_pid,
		}
	elseif ai.phase == "preview" then
		ai_saved = { phase = "preview", plan = ai.plan }
	elseif ai.phase == "error" then
		ai_saved = { phase = "error", error = ai.error, plan = ai.plan }
	end

	return if modal_open then true else nil, scope, guidance, ai_saved, undo_saved
end

function M.restore_from_saved(st: BlockState, cx: BlockCx, sv: host_sync.SavedState)
	st.ai_last_undo = clone_undo_snapshot(sv.ai_last_undo)
	st.ai_undoing = false
	if sv.ai_scope == "unassigned" or sv.ai_scope == "current" then
		st.ai_scope = sv.ai_scope :: board_ai.AiScope
	end
	if type(sv.ai_guidance) == "string" then
		st.ai_guidance = sv.ai_guidance
		st.ai_guidance_cursor = text.utf16_len(sv.ai_guidance)
		table.clear(st.ai_guidance_undo)
	end
	if sv.ai_modal_open == true then
		st.active_modal = {
			kind = "ai_prioritize",
			guidance_focused = false,
		}
	end

	local saved_ai = sv.ai_saved
	if type(saved_ai) ~= "table" then
		return
	end

	if saved_ai.phase == "preview" and is_valid_saved_plan(saved_ai.plan) then
		st.ai = { phase = "preview", plan = saved_ai.plan }
		return
	end

	if saved_ai.phase == "error" and type(saved_ai.error) == "string" then
		local plan = if is_valid_saved_plan(saved_ai.plan) then saved_ai.plan else nil
		st.ai = { phase = "error", error = saved_ai.error, plan = plan }
		return
	end

	if saved_ai.phase == "running" then
		local now_ms = host_sync.wall_now_ms()
		local started_ms = if type(saved_ai.started_at_ms) == "number" then saved_ai.started_at_ms else now_ms
		local elapsed = math.max(0, now_ms - started_ms)
		local max_wait = const.BOARD_AI_TIMEOUT_MS + 5000
		if elapsed >= max_wait then
			set_ai_analysis_error(st, cx, "AI 分析因会话重启中断，请点击重试。")
			return
		end

		st.ai_run_token += 1
		local token = st.ai_run_token
		local candidate_ids: { string }? = if type(saved_ai.candidate_ids) == "table"
			then saved_ai.candidate_ids
			else nil
		local count = if type(saved_ai.candidate_count) == "number" and saved_ai.candidate_count > 0
			then saved_ai.candidate_count
			elseif candidate_ids ~= nil then #candidate_ids
			else 0
		st.ai = {
			phase = "running",
			token = token,
			candidate_count = count,
			candidate_ids = candidate_ids,
			started_at_ms = started_ms,
			process_pid = if type(saved_ai.process_pid) == "number" then saved_ai.process_pid else nil,
			recovered = true,
		}

		-- 兜底超时保护：若进程在重载前已丢失或冷启动未投递 process_exit，不让界面无限转圈
		local remaining_ms = math.max(1000, max_wait - elapsed)
		host_sync.schedule_timer(remaining_ms, function()
			if st.stopped or st.ai_run_token ~= token or not host_sync.is_pane_alive(cx.pane) then
				return
			end
			if st.ai.phase == "running" and st.ai.recovered == true then
				set_ai_analysis_error(st, cx, "AI 分析超时或插件重载后未收到子进程回执，请点击重试。")
				cx:render()
			end
		end)
	end
end

-- 接收 Host 插件重载后由 Tern 投递的孤儿子进程 `process_exit` 事件，按 PID 或唯一候选集归属续接结果。
-- 当同 Host 存在多个处于重载恢复态的看板且无法唯一归属（例如非零退出/超时或候选集并列命中）时，
-- 拒绝误投递，让各自等待自身精确回执或由独立恢复超时兜底。
function M.handle_process_exit(ev: any): boolean
	if type(ev) ~= "table" then
		return false
	end

	type CandidatePeer = {
		st: BlockState,
		cx: BlockCx,
		candidates: { board_model.CardProjection },
		process_pid: number?,
	}
	local recovered_peers: { CandidatePeer } = {}
	host_sync.for_each_peer(function(peer_st: BlockState, peer_cx: BlockCx)
		if peer_st.ai.phase == "running" and peer_st.ai.recovered == true then
			table.insert(recovered_peers, {
				st = peer_st,
				cx = peer_cx,
				candidates = reconstruct_candidates_by_ids(peer_st, peer_st.ai.candidate_ids),
				process_pid = peer_st.ai.process_pid,
			})
		end
	end)

	if #recovered_peers == 0 then
		return false
	end

	local chosen: CandidatePeer? = nil
	local ev_pid: number? = if type(ev.pid) == "number" then ev.pid else nil
	if ev_pid ~= nil then
		for _, peer in ipairs(recovered_peers) do
			if peer.process_pid ~= nil and peer.process_pid == ev_pid then
				chosen = peer
				break
			end
		end
	end

	-- 未携带可比对的 PID 时（tern.process.run 不返回 PID）：
	-- 若仅有一个未绑定 PID 的恢复块可直接投递；多个并发恢复块必须按 stdout 候选任务 ID 唯一命中，否则不消费。
	if chosen == nil then
		local unbound: { CandidatePeer } = {}
		for _, peer in ipairs(recovered_peers) do
			if peer.process_pid == nil then
				table.insert(unbound, peer)
			end
		end

		if #unbound == 1 then
			chosen = unbound[1]
		elseif #unbound > 1 and ev.status == 0 and type(ev.stdout) == "string" and ev.stdout ~= "" then
			local best_peer: CandidatePeer? = nil
			local best_count = 0
			local tie = false
			for _, peer in ipairs(unbound) do
				local plan = board_ai.parse_response(ev.stdout, peer.candidates, host_sync.json_decode)
				if plan ~= nil and plan.total_count > 0 then
					if plan.total_count > best_count then
						best_peer = peer
						best_count = plan.total_count
						tie = false
					elseif plan.total_count == best_count then
						tie = true
					end
				end
			end
			if best_peer ~= nil and not tie then
				chosen = best_peer
			end
		end
	end

	if chosen == nil then
		return false
	end

	chosen.st.ai_run_token += 1
	handle_ai_process_result(chosen.st, chosen.cx, ev, chosen.candidates)
	chosen.cx:render()
	return true
end

function M.start_ai_prioritize(st: BlockState, cx: BlockCx)
	local proj = st.projection or host_sync.compute_projection(st)
	local sel = board_ai.select_candidates(proj, st.ai_scope)
	if #sel.cards == 0 then
		st.ai = { phase = "error", error = "当前所选范围内没有待评估的未完成任务。" }
		return
	end

	local candidates = sel.cards
	local prompt = board_ai.build_prompt(candidates, host_sync.today_iso(), st.project_name, st.ai_guidance)
	local ports = host_sync.get_ports()
	local sys = ports.system
	local home = sys.home_dir()
	if home == "" then
		home = ports.home()
	end
	local path_env = sys.path_env()
	local omp_bin = sys.resolve_executable("omp", path_env, host_sync.fs_exists, home) or "omp"
	local env = sys.build_exec_env(path_env, home)
	local argv = sys.wrap_exec_argv(board_ai.build_omp_argv(omp_bin, prompt))

	local candidate_ids: { string } = {}
	for _, c in ipairs(candidates) do
		table.insert(candidate_ids, c.id_key)
	end

	st.ai_run_token += 1
	local token = st.ai_run_token
	st.ai = {
		phase = "running",
		token = token,
		candidate_count = #candidates,
		candidate_ids = candidate_ids,
		started_at_ms = host_sync.wall_now_ms(),
		recovered = false,
	}
	if st.active_modal ~= nil and st.active_modal.kind == "ai_prioritize" then
		st.active_modal.guidance_focused = false
	end
	cx:frame({ { "focus", host_sync.json_null() } })

	local ok_spawn, spawn_err = pcall(function()
		host_sync.run_process(argv, {
			cwd = st.project_root,
			env = env,
			timeout_ms = const.BOARD_AI_TIMEOUT_MS,
		}, function(res: any)
			if st.stopped or st.ai_run_token ~= token or not host_sync.is_pane_alive(cx.pane) then
				return
			end
			handle_ai_process_result(st, cx, res, candidates)
			cx:render()
		end)
	end)

	if not ok_spawn then
		st.ai = { phase = "error", error = "无法启动 omp：" .. tostring(spawn_err) }
	end
end


function M.apply_ai_plan(st: BlockState, cx: BlockCx)
	if st.ai_undoing then
		return
	end
	local plan = get_active_plan(st)
	if not plan then
		return
	end

	local prev_partial_undo: host_sync.AiUndoSnapshot? = if st.ai.phase == "error"
			and st.ai_last_undo ~= nil
			and st.ai_last_undo.partial == true
		then st.ai_last_undo
		else nil

	-- 应用或重试前先同步最新盘面，跳过磁盘上已达目标优先级的条目（幂等支持部分成功/延迟落盘后重试）
	host_sync.reload_from_disk(st, true)

	local md_items: { { id: string, priority: string, expected_priority: string? } } = {}
	local undo_entries: { host_sync.AiUndoEntry } = {}
	local selected_changed = 0

	for _, it in ipairs(plan.items) do
		if it.selected and it.changed then
			selected_changed += 1
			local disk_p, found = host_sync.read_task_priority(st.src_map, it.id_key)
			local prev_spec = if disk_p ~= nil then disk_p else "__clear__"
			local applied_spec = if it.proposed_priority ~= nil then it.proposed_priority else "__clear__"
			if not (found and disk_p == it.proposed_priority) then
				table.insert(md_items, {
					id = it.id_key,
					priority = applied_spec,
				})
				if found then
					table.insert(undo_entries, {
						id = it.id_key,
						prev_priority = prev_spec,
						applied_priority = applied_spec,
					})
				end
			end
		end
	end

	if selected_changed == 0 then
		return
	end

	local function record_undo_snapshot(applied_filter: { [string]: boolean }?, is_partial: boolean)
		local kept_items: { host_sync.AiUndoEntry } = {}
		if applied_filter == nil then
			for _, e in ipairs(undo_entries) do
				table.insert(kept_items, e)
			end
		else
			for _, e in ipairs(undo_entries) do
				if applied_filter[e.id] then
					table.insert(kept_items, e)
				end
			end
		end
		-- 重试场景（部分落盘后再次应用）：合并前序已落盘记录进单步撤销快照以便一次彻底回退
		if prev_partial_undo ~= nil then
			local seen: { [string]: boolean } = {}
			for _, e in ipairs(kept_items) do
				seen[e.id] = true
			end
			for _, prev_e in ipairs(prev_partial_undo.items) do
				if not seen[prev_e.id] then
					table.insert(kept_items, prev_e)
					seen[prev_e.id] = true
				end
			end
		end
		if #kept_items == 0 then
			return
		end
		st.ai_last_undo = {
			items = kept_items,
			applied_count = #kept_items,
			partial = if is_partial then true else nil,
		}
	end

	-- 重试时若盘面已全部就绪，直接收口成功
	if #md_items == 0 then
		record_undo_snapshot(nil, false)
		host_sync.sync_peers_after_board_change(st)
		st.active_modal = nil
		st.ai = { phase = "config" }
		cx:save()
		host_sync.send_toast(
			st,
			cx,
			"success",
			"AI 排优先级已应用",
			"已更新 " .. tostring(selected_changed) .. " 条任务优先级"
		)
		cx:render()
		return
	end

	local updates: { any } = {}
	for _, item in ipairs(md_items) do
		table.insert(updates, {
			id_key = item.id,
			patch = {
				priority = if item.priority == "__clear__" then false else item.priority,
			},
		})
	end

	local res = host_sync.batch_mutate_cards_direct(st, updates)
	host_sync.reload_from_memory(st, true)

	if res.ok then
		record_undo_snapshot(nil, false)
		host_sync.sync_peers_after_board_change(st)
		st.active_modal = nil
		st.ai = { phase = "config" }
		cx:save()
		host_sync.send_toast(
			st,
			cx,
			"success",
			"AI 排优先级已应用",
			"已更新 " .. tostring(selected_changed) .. " 条任务优先级"
		)
		cx:render()
		return
	end

	if res.applied_ids and #res.applied_ids > 0 then
		local partial_set: { [string]: boolean } = {}
		for _, aid in ipairs(res.applied_ids) do
			partial_set[aid] = true
		end
		record_undo_snapshot(partial_set, true)
		host_sync.sync_peers_after_board_change(st)
	end
	local err_msg = if res.applied_ids and #res.applied_ids > 0
		then ("已写入 "
			.. tostring(#res.applied_ids)
			.. " 条任务，但发生错误："
			.. tostring(res.err or "未知错误"))
		else ("批量写回优先级失败：" .. tostring(res.err or "未知错误"))
	st.ai = { phase = "error", error = err_msg, plan = plan }
	cx:save()
	cx:render()
end

-- 单步撤销上次 AI 批量应用：采用每卡 CAS 守卫仅回退仍保持 AI 所写优先级的任务，
-- 绝不覆盖 AI 应用后的手动优先级修改。
function M.undo_last_ai_apply(st: BlockState, cx: BlockCx)
	if st.ai_undoing then
		return
	end
	local snap = st.ai_last_undo
	if snap == nil then
		return
	end

	host_sync.reload_from_disk(st, true)

	local revert_items: { { id: string, priority: string, expected_priority: string? } } = {}
	local pre_skipped_md = 0

	for _, entry in ipairs(snap.items) do
		if entry.md_reverted ~= true then
			local applied_p = priority_spec_to_value(entry.applied_priority)
			local prev_p = priority_spec_to_value(entry.prev_priority)
			local disk_p, found = host_sync.read_task_priority(st.src_map, entry.id)
			if found and disk_p == applied_p and disk_p ~= prev_p then
				table.insert(revert_items, {
					id = entry.id,
					priority = entry.prev_priority,
					expected_priority = entry.applied_priority,
				})
			else
				pre_skipped_md += 1
			end
		end
	end

	local function finish_undo(reverted_count: number, skipped_md: number)
		host_sync.sync_peers_after_board_change(st)
		st.ai_undoing = false
		st.ai_last_undo = nil
		cx:save()
		if reverted_count == 0 then
			host_sync.send_toast(
				st,
				cx,
				"info",
				"未执行撤销",
				"上次 AI 调整均已被后续手动修改覆盖，已保留当前状态"
			)
		elseif skipped_md > 0 then
			host_sync.send_toast(
				st,
				cx,
				"success",
				"已撤销上次 AI 调整",
				"已恢复 " .. tostring(reverted_count) .. " 条任务优先级（跳过 " .. tostring(skipped_md) .. " 条已手动修改）"
			)
		else
			host_sync.send_toast(
				st,
				cx,
				"success",
				"已撤销上次 AI 调整",
				"已恢复 " .. tostring(reverted_count) .. " 条任务优先级"
			)
		end
		cx:render()
	end

	if #revert_items == 0 then
		finish_undo(0, pre_skipped_md)
		return
	end

	st.ai_undoing = true
	local updates: { any } = {}
	for _, item in ipairs(revert_items) do
		local exp_p: (string | false)? = nil
		if item.expected_priority ~= nil then
			exp_p = if item.expected_priority == "__clear__" then false else item.expected_priority
		end
		table.insert(updates, {
			id_key = item.id,
			patch = {
				priority = if item.priority == "__clear__" then false else item.priority,
				expected_priority = exp_p,
			},
		})
	end

	local res = host_sync.batch_mutate_cards_direct(st, updates)
	host_sync.reload_from_memory(st, true)
	if res.ok then
		local applied_set: { [string]: boolean } = {}
		local applied_count = 0
		for _, aid in ipairs(res.applied_ids or {}) do
			if not applied_set[aid] then
				applied_set[aid] = true
				applied_count += 1
			end
		end
		local cas_skipped = math.max(0, #revert_items - applied_count)
		finish_undo(applied_count, pre_skipped_md + cas_skipped)
		return
	end

	if res.applied_ids and #res.applied_ids > 0 then
		local done_set: { [string]: boolean } = {}
		for _, aid in ipairs(res.applied_ids) do
			done_set[aid] = true
		end
		for _, e in ipairs(snap.items) do
			if done_set[e.id] then
				e.md_reverted = true
			end
		end
	end
	st.ai_undoing = false
	host_sync.send_toast(st, cx, "error", "撤销 AI 调整失败", tostring(res.err or "写回失败"))
	cx:save()
	cx:render()
end

return M
