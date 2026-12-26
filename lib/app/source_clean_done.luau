--!strict
-- Layer 3 (COLA app): 手动清理 30 天前完成的外部 Done 源任务（`plan_clean_done_tasks` / `execute_clean_done_tasks_async`）。

local const = require("../domain/const")
local state = require("../domain/state")
local task_body = require("../domain/task_body")
local task_properties = require("../domain/task_properties")
local task_writeback = require("../domain/task_writeback")
local text = require("../domain/text")

local source_clean_done = {}

local CLEAN_DONE_RETENTION_DAYS = 30
local INCOMPLETE_SCAN_BLOCKED_ERR = "本轮扫描未完成或存在读盘失败，暂禁止清理；请先在看板点击「同步」"
local STALE_PLAN_ERR = "待清理任务在确认期间已变化，请重新点击「清理已完成任务」"

export type CleanDoneCallbacks = {
	read_file: (path: string) -> (string?, string?),
	write_file: (path: string, content: string) -> (boolean, string?),
	today: () -> string,
	timer: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?,
	now_ms: (() -> number)?,
	on_tasks_changed: ((proj: state.ProjectState, cx: WindowCx?) -> ())?,
}

export type CleanDoneCardTarget = {
	id_key: string,
	line: number,
	raw_text: string,
	source_path: string,
}

export type CleanDonePlan = {
	cutoff_date: string,
	candidates: { CleanDoneCardTarget },
	skipped_live_pane: number,
	skipped_unknown_source: number,
	skipped_duplicate_id: number,
	skipped_missing_date: number,
	skipped_recent: number,
	total_skipped_protected: number,
	blocked_incomplete_scan: boolean,
}

export type CleanDoneResult = {
	ok: boolean,
	stale: boolean?,
	deleted_count: number,
	deleted_id_keys: { string },
	failed_count: number,
	errors: { string },
}

type CleanDoneExecItem = {
	target: CleanDoneCardTarget,
	ok: boolean,
}

type CleanDoneBatch = {
	source_path: string,
	targets: { CleanDoneCardTarget },
}

type CleanDoneAsyncPhase = "init" | "processing" | "done"

local function make_clean_done_result(
	ok: boolean,
	deleted_count: number,
	deleted_id_keys: { string },
	failed_count: number,
	errors: { string },
	stale: boolean?
): CleanDoneResult
	return {
		ok = ok,
		stale = stale,
		deleted_count = deleted_count,
		deleted_id_keys = deleted_id_keys,
		failed_count = failed_count,
		errors = errors,
	}
end

local function default_clean_done_cutoff_date(today_override: string?): string
	if today_override and today_override ~= "" then
		local y_s, m_s, d_s = today_override:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
		local y = if y_s then tonumber(y_s) else nil
		local m = if m_s then tonumber(m_s) else nil
		local d = if d_s then tonumber(d_s) else nil
		if y and m and d then
			local base_ts = os.time({ year = y, month = m, day = d, hour = 12, min = 0, sec = 0 })
			return os.date("%Y-%m-%d", base_ts - CLEAN_DONE_RETENTION_DAYS * 86400)
		end
	end
	return os.date("%Y-%m-%d", os.time() - CLEAN_DONE_RETENTION_DAYS * 86400)
end

local function card_has_live_agent_pane(
	meta: task_body.BodyMetadataModel,
	is_session_live: ((string) -> boolean)?
): boolean
	if not is_session_live then
		return false
	end
	for _, link in ipairs(meta.session_links) do
		if is_session_live(link.session_id) then
			return true
		end
	end
	return false
end

local function build_clean_done_plan_from_src_map(
	proj: state.ProjectState,
	cutoff_date: string,
	is_session_live: ((string) -> boolean)?
): CleanDonePlan
	local plan: CleanDonePlan = {
		cutoff_date = cutoff_date,
		candidates = {},
		skipped_live_pane = 0,
		skipped_unknown_source = 0,
		skipped_duplicate_id = 0,
		skipped_missing_date = 0,
		skipped_recent = 0,
		total_skipped_protected = 0,
		blocked_incomplete_scan = false,
	}

	local keys: { string } = {}
	for id_key, st in pairs(proj.src_map) do
		if st.lane == "Done" then
			table.insert(keys, id_key)
		end
	end
	table.sort(keys)

	for _, id_key in ipairs(keys) do
		local st = proj.src_map[id_key]
		local completed = st.completed or task_properties.parse_done_date_from_text(st.raw_text)
		if not completed or completed == "" then
			plan.skipped_missing_date += 1
		elseif completed > cutoff_date then
			plan.skipped_recent += 1
		elseif proj.duplicate_keys[id_key] == true then
			plan.skipped_duplicate_id += 1
		else
			local meta = task_body.parse_body_metadata(st.body)
			if card_has_live_agent_pane(meta, is_session_live) then
				plan.skipped_live_pane += 1
			elseif st.path == "" then
				plan.skipped_unknown_source += 1
			else
				table.insert(plan.candidates, {
					id_key = id_key,
					line = st.line,
					raw_text = st.raw_text,
					source_path = st.path,
				})
			end
		end
	end

	plan.total_skipped_protected = plan.skipped_live_pane
		+ plan.skipped_unknown_source
		+ plan.skipped_duplicate_id
	return plan
end

local function clean_done_target_signature(target: CleanDoneCardTarget): string
	return target.id_key:lower() .. "\0" .. target.source_path
end

local function clean_done_candidates_match(
	expected: { CleanDoneCardTarget },
	fresh: { CleanDoneCardTarget }
): boolean
	if #expected ~= #fresh then
		return false
	end
	local counts: { [string]: number } = {}
	for _, item in ipairs(expected) do
		local sig = clean_done_target_signature(item)
		counts[sig] = (counts[sig] or 0) + 1
	end
	for _, item in ipairs(fresh) do
		local sig = clean_done_target_signature(item)
		local remaining = counts[sig]
		if not remaining or remaining <= 0 then
			return false
		end
		counts[sig] = remaining - 1
	end
	return true
end

-- 基于 Host 内存权威 `proj.src_map` 生成 30 天前 Done 源任务清理计划（零磁盘副作用）。
function source_clean_done.plan_clean_done_tasks(
	proj: state.ProjectState,
	is_session_live: ((string) -> boolean)?,
	cutoff_date_override: string?,
	cb: CleanDoneCallbacks?
): (CleanDonePlan?, string?)
	local cutoff_date = if cutoff_date_override and cutoff_date_override ~= ""
		then cutoff_date_override
		else default_clean_done_cutoff_date(if cb then cb.today() else nil)

	if proj.scan_incomplete == true or proj.has_scanned ~= true then
		return {
			cutoff_date = cutoff_date,
			candidates = {},
			skipped_live_pane = 0,
			skipped_unknown_source = 0,
			skipped_duplicate_id = 0,
			skipped_missing_date = 0,
			skipped_recent = 0,
			total_skipped_protected = 0,
			blocked_incomplete_scan = true,
		},
			nil
	end

	return build_clean_done_plan_from_src_map(proj, cutoff_date, is_session_live), nil
end

local function is_disk_task_still_cleanable(
	disk_task: task_writeback.SourceTask,
	target: CleanDoneCardTarget,
	cutoff_date: string,
	is_session_live: ((string) -> boolean)?
): boolean
	if disk_task.lane ~= "Done" then
		return false
	end
	local completed = disk_task.completed or task_properties.parse_done_date_from_text(disk_task.raw_text)
	if not completed or not text.is_valid_date_yyyy_mm_dd(completed) or completed > cutoff_date then
		return false
	end
	local meta = task_body.parse_body_metadata(disk_task.body)
	if card_has_live_agent_pane(meta, is_session_live) then
		return false
	end
	if target.raw_text ~= "" and disk_task.raw_text ~= target.raw_text then
		return false
	end
	return true
end

local function remove_source_group_tasks(
	proj: state.ProjectState,
	cb: CleanDoneCallbacks,
	source_path: string,
	group: { CleanDoneExecItem },
	cutoff_date: string,
	is_session_live: ((string) -> boolean)?,
	errors: { string }
): boolean
	local content, r_err = cb.read_file(source_path)
	if not content then
		table.insert(errors, "read failed for " .. source_path .. ": " .. tostring(r_err))
		return false
	end

	local id_keys: { string } = {}
	local item_by_key: { [string]: CleanDoneExecItem } = {}
	for _, item in ipairs(group) do
		local nk = item.target.id_key:lower()
		table.insert(id_keys, nk)
		item_by_key[nk] = item
	end
	if #id_keys == 0 then
		return false
	end

	-- 磁盘级 TOCTOU 复核：重读磁盘后逐卡确认仍满足 Done + 合法 completed <= cutoff + 无活跃会话 + 未被并发改写
	local updated, removed_count, _removed_keys, dup_keys, rejected_keys = task_writeback.remove_tasks_by_ids(
		content,
		id_keys,
		function(disk_task: task_writeback.SourceTask): boolean
			local nk = if disk_task.id_key then disk_task.id_key:lower() else ""
			local item = item_by_key[nk]
			if item == nil then
				return false
			end
			return is_disk_task_still_cleanable(disk_task, item.target, cutoff_date, is_session_live)
		end
	)
	for dup_k, _ in pairs(dup_keys) do
		proj.duplicate_keys[dup_k] = true
		proj.has_sync_conflicts = true
		table.insert(errors, "skipped duplicate task ID '" .. dup_k .. "' in " .. source_path)
	end

	local has_stale = false
	for rej_k, _ in pairs(rejected_keys) do
		has_stale = true
		table.insert(errors, "skipped stale task '" .. rej_k .. "' in " .. source_path .. " (modified on disk)")
	end

	if updated ~= nil and removed_count > 0 then
		state.bump_epoch(proj)
		local ok_w, w_err = cb.write_file(source_path, updated)
		if not ok_w then
			table.insert(errors, "write failed for " .. source_path .. ": " .. tostring(w_err))
			return has_stale
		end
	end

	for nk, item in pairs(item_by_key) do
		if not dup_keys[nk] and not rejected_keys[nk] then
			-- 命中删除或磁盘已不存在均按幂等移除
			item.ok = true
			proj.src_map[nk] = nil
		end
	end

	return has_stale
end

-- 时间切片异步执行清理计划：TOCTOU 二次校验 -> 逐源文件单趟删除 -> 更新内存 `src_map` 并递增 `epoch`。
function source_clean_done.execute_clean_done_tasks_async(
	proj: state.ProjectState,
	plan: CleanDonePlan,
	initial_cx: WindowCx?,
	on_done: (res: CleanDoneResult, cx: WindowCx?) -> (),
	cb: CleanDoneCallbacks,
	live_checker_factory: ((cx: WindowCx?) -> (string) -> boolean)?,
	timer_override: ((ms: number, fn: (WindowCx?) -> ()) -> ())?,
	now_override: (() -> number)?
)
	if plan.blocked_incomplete_scan or proj.scan_incomplete == true or proj.has_scanned ~= true then
		on_done(make_clean_done_result(false, 0, {}, 0, { INCOMPLETE_SCAN_BLOCKED_ERR }, false), initial_cx)
		return
	end
	if #plan.candidates == 0 then
		on_done(make_clean_done_result(true, 0, {}, 0, {}, false), initial_cx)
		return
	end

	local schedule_timer = timer_override or cb.timer or function(_ms: number, fn: (WindowCx?) -> ())
		fn(initial_cx)
	end
	local now_fn = now_override or cb.now_ms or function(): number
		return os.clock() * 1000
	end
	local budget_ms = const.CONFLICT_SLICE_BUDGET_MS

	local phase: CleanDoneAsyncPhase = "init"
	local batches: { CleanDoneBatch } = {}
	local batch_idx = 1
	local exec_items: { CleanDoneExecItem } = {}
	local errors: { string } = {}
	local has_disk_stale = false

	local function finish(active_cx: WindowCx?, res: CleanDoneResult)
		phase = "done"
		on_done(res, active_cx)
	end

	local step: (step_cx: WindowCx?) -> ()
	local function step_inner(step_cx: WindowCx?)
		if phase == "done" then
			return
		end
		local active_cx = step_cx or initial_cx
		local slice_start = now_fn()

		if phase == "init" then
			if proj.scan_incomplete == true or proj.has_scanned ~= true then
				finish(active_cx, make_clean_done_result(false, 0, {}, 0, { INCOMPLETE_SCAN_BLOCKED_ERR }, false))
				return
			end
			local live_checker = if live_checker_factory ~= nil then live_checker_factory(active_cx) else nil
			local fresh_plan = build_clean_done_plan_from_src_map(proj, plan.cutoff_date, live_checker)
			if not clean_done_candidates_match(plan.candidates, fresh_plan.candidates) then
				finish(active_cx, make_clean_done_result(false, 0, {}, 0, { STALE_PLAN_ERR }, true))
				return
			end

			local by_path: { [string]: { CleanDoneCardTarget } } = {}
			local path_order: { string } = {}
			for _, target in ipairs(plan.candidates) do
				local list = by_path[target.source_path]
				if not list then
					list = {}
					by_path[target.source_path] = list
					table.insert(path_order, target.source_path)
				end
				table.insert(list, target)
			end
			table.sort(path_order)
			for _, sp in ipairs(path_order) do
				table.insert(batches, { source_path = sp, targets = by_path[sp] })
			end

			phase = "processing"
			if (now_fn() - slice_start) >= budget_ms then
				schedule_timer(const.YIELD_MS, step)
				return
			end
		end

		if phase == "processing" then
			local live_checker = if live_checker_factory ~= nil then live_checker_factory(active_cx) else nil
			while batch_idx <= #batches do
				local batch = batches[batch_idx]
				batch_idx += 1
				local group: { CleanDoneExecItem } = {}
				for _, t in ipairs(batch.targets) do
					local item: CleanDoneExecItem = { target = t, ok = false }
					table.insert(group, item)
					table.insert(exec_items, item)
				end
				local batch_stale =
					remove_source_group_tasks(proj, cb, batch.source_path, group, plan.cutoff_date, live_checker, errors)
				if batch_stale then
					has_disk_stale = true
				end
				if batch_idx <= #batches and (now_fn() - slice_start) >= budget_ms then
					schedule_timer(const.YIELD_MS, step)
					return
				end
			end

			local deleted_ids: { string } = {}
			local failed_count = 0
			for _, item in ipairs(exec_items) do
				if item.ok then
					table.insert(deleted_ids, item.target.id_key:lower())
				else
					failed_count += 1
				end
			end
			if #deleted_ids > 0 and cb.on_tasks_changed ~= nil then
				cb.on_tasks_changed(proj, active_cx)
			end
			finish(
				active_cx,
				make_clean_done_result(
					failed_count == 0 and #errors == 0,
					#deleted_ids,
					deleted_ids,
					failed_count,
					errors,
					has_disk_stale
				)
			)
		end
	end

	step = function(step_cx: WindowCx?)
		local ok_s, err_s = pcall(step_inner, step_cx)
		if not ok_s then
			finish(step_cx or initial_cx, make_clean_done_result(false, 0, {}, #plan.candidates, { tostring(err_s) }, false))
		end
	end

	schedule_timer(0, step)
end

return source_clean_done
