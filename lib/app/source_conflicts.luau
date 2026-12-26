--!strict
-- Layer 3 (COLA app): 外部源笔记重复冲突两阶段修复器（Phase 1 跨文件主项更新 -> Phase 2 副本文件去重/重分配/剥离会话链接）。

local const = require("../domain/const")
local id_allocator = require("../domain/id_allocator")
local reconcile_duplicates = require("../domain/reconcile_duplicates")
local state = require("../domain/state")
local task_body = require("../domain/task_body")
local task_properties = require("../domain/task_properties")
local task_writeback = require("../domain/task_writeback")

local source_conflicts = {}

export type DuplicateConflict = reconcile_duplicates.DuplicateConflict
export type DuplicateConflictEntry = reconcile_duplicates.DuplicateConflictEntry

export type ConflictCallbacks = {
	read_file: (path: string) -> (string?, string?),
	write_file: (path: string, content: string) -> (boolean, string?),
	read_next_id: () -> number,
	write_next_id: (next_num: number) -> ...any,
	timer: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?,
	now_ms: (() -> number)?,
	on_tasks_changed: ((proj: state.ProjectState, cx: WindowCx?) -> ())?,
}

export type ConflictResolutionResult = {
	merged_deleted: number,
	source_reassigned: number,
	session_links_stripped: number,
	skipped: number,
	errors: { string },
}

type PlannedSourceOp = {
	conflict: DuplicateConflict,
	entry: DuplicateConflictEntry?,
	is_primary_update: boolean,
	line: number,
	expected_line: string?,
	expected_body: string?,
	kind: "delete" | "replace_id" | "replace_task",
	new_lane: string?,
	new_raw_text: string?,
	new_body: string?,
}

type ConflictResolutionPlan = {
	used_keys: { [string]: boolean },
	primary_files: { string },
	primary_ops_by_file: { [string]: { PlannedSourceOp } },
	replica_files: { string },
	replica_ops_by_file: { [string]: { PlannedSourceOp } },
	aborted_conflicts: { [DuplicateConflict]: boolean },
	entry_source_ok: { [DuplicateConflictEntry]: boolean },
	touched_files: { [string]: boolean },
}

local function new_empty_resolution_result(): ConflictResolutionResult
	return {
		merged_deleted = 0,
		source_reassigned = 0,
		session_links_stripped = 0,
		skipped = 0,
		errors = {},
	}
end

local function collect_used_ids_from_lines(lines: { string }, used_keys: { [string]: boolean })
	for _, line in ipairs(lines) do
		if line:find(const.ID_EMOJI, 1, true) ~= nil then
			local id_st, _, id_key = task_properties.parse_id_from_text(line)
			if id_st == "valid" and id_key then
				used_keys[id_key:lower()] = true
			end
		end
	end
end

local function add_planned_op(
	map: { [string]: { PlannedSourceOp } },
	order: { string },
	fpath: string,
	op: PlannedSourceOp
)
	local list = map[fpath]
	if not list then
		list = {}
		map[fpath] = list
		table.insert(order, fpath)
	end
	table.insert(list, op)
end

local function plan_single_source_conflict(
	conflict: DuplicateConflict,
	primary_ops_by_file: { [string]: { PlannedSourceOp } },
	primary_files: { string },
	replica_ops_by_file: { [string]: { PlannedSourceOp } },
	replica_files: { string }
)
	local merged_body = conflict.primary_body
	local has_colocated_replica = false
	local has_cross_file_replica = false
	for _, entry in ipairs(conflict.entries) do
		if entry.action == "merge_delete" or entry.action == "merge_append_delete" then
			merged_body = reconcile_duplicates.merge_duplicate_body_into_primary(
				merged_body,
				entry.body,
				entry.action == "merge_append_delete"
			)
		end
		if entry.source_path == conflict.primary_source_path then
			has_colocated_replica = true
		else
			has_cross_file_replica = true
		end
	end

	local has_primary_update = (merged_body ~= conflict.primary_body and conflict.primary_expected_line ~= nil)
	-- 当主项需更新且主项文件内存在同文件副本时，将主项与同文件副本统一放入 Phase 1 同趟原子倒序修改以防行号漂移，
	-- 同时保证跨文件副本留在 Phase 2 执行（FM-3：主项成功落盘后才删跨文件副本）。
	local colocated_in_primary_phase = has_primary_update and has_colocated_replica
	if has_primary_update then
		local primary_op: PlannedSourceOp = {
			conflict = conflict,
			entry = nil,
			is_primary_update = true,
			line = conflict.primary_line,
			expected_line = conflict.primary_expected_line,
			expected_body = conflict.primary_body,
			kind = "replace_task",
			new_lane = conflict.primary_lane,
			new_raw_text = conflict.primary_raw_text,
			new_body = merged_body,
		}
		if colocated_in_primary_phase or has_cross_file_replica then
			add_planned_op(primary_ops_by_file, primary_files, conflict.primary_source_path, primary_op)
		else
			add_planned_op(replica_ops_by_file, replica_files, conflict.primary_source_path, primary_op)
		end
	end

	for _, entry in ipairs(conflict.entries) do
		local is_colocated = (entry.source_path == conflict.primary_source_path)
		local target_map = if colocated_in_primary_phase and is_colocated
			then primary_ops_by_file
			else replica_ops_by_file
		local target_order = if colocated_in_primary_phase and is_colocated then primary_files else replica_files
		if entry.action == "merge_delete" or entry.action == "merge_append_delete" then
			add_planned_op(target_map, target_order, entry.source_path, {
				conflict = conflict,
				entry = entry,
				is_primary_update = false,
				line = entry.line,
				expected_line = entry.expected_line,
				expected_body = entry.body,
				kind = "delete",
			})
		elseif entry.action == "reassign_id" then
			add_planned_op(target_map, target_order, entry.source_path, {
				conflict = conflict,
				entry = entry,
				is_primary_update = false,
				line = entry.line,
				expected_line = entry.expected_line,
				expected_body = nil,
				kind = "replace_id",
			})
		elseif entry.action == "strip_session_link" and entry.session_id then
			local stripped_body, _ = task_body.remove_session_link_from_body(entry.body, entry.session_id)
			add_planned_op(target_map, target_order, entry.source_path, {
				conflict = conflict,
				entry = entry,
				is_primary_update = false,
				line = entry.line,
				expected_line = entry.expected_line,
				expected_body = entry.body,
				kind = "replace_task",
				new_lane = entry.lane,
				new_raw_text = entry.raw_text,
				new_body = stripped_body,
			})
		end
	end
end

local function build_plan(
	proj: state.ProjectState,
	conflicts: { DuplicateConflict }
): ConflictResolutionPlan
	local used_keys: { [string]: boolean } = {}
	for k, _ in pairs(proj.src_map) do
		used_keys[k:lower()] = true
	end
	for _, conflict in ipairs(conflicts) do
		used_keys[conflict.id_key:lower()] = true
		for _, e in ipairs(conflict.entries) do
			used_keys[e.id_key:lower()] = true
		end
	end

	local primary_ops_by_file: { [string]: { PlannedSourceOp } } = {}
	local primary_files: { string } = {}
	local replica_ops_by_file: { [string]: { PlannedSourceOp } } = {}
	local replica_files: { string } = {}

	for _, conflict in ipairs(conflicts) do
		plan_single_source_conflict(conflict, primary_ops_by_file, primary_files, replica_ops_by_file, replica_files)
	end

	table.sort(primary_files)
	table.sort(replica_files)

	return {
		used_keys = used_keys,
		primary_files = primary_files,
		primary_ops_by_file = primary_ops_by_file,
		replica_files = replica_files,
		replica_ops_by_file = replica_ops_by_file,
		aborted_conflicts = {},
		entry_source_ok = {},
		touched_files = {},
	}
end

local function matches_expected_task_block(lines: { string }, op: PlannedSourceOp): boolean
	if op.expected_line == nil or op.line < 1 or op.line > #lines or lines[op.line] ~= op.expected_line then
		return false
	end
	if op.expected_body ~= nil then
		local ok, _, _, _, _, task_indent, has_callout = task_writeback.parse_task_line(lines[op.line], false)
		if not ok then
			return false
		end
		local current_body = task_writeback.extract_body(lines, op.line, task_indent, has_callout)
		if current_body ~= op.expected_body then
			return false
		end
	end
	return true
end

local function count_task_id_in_content(content: string, id_key: string): number
	local target = id_key:lower()
	local count = 0
	for _, st in ipairs(task_writeback.parse_source_tasks(content, "", nil, nil)) do
		if st.id_status == "valid" and st.id_key ~= nil and st.id_key:lower() == target then
			count += 1
		end
	end
	return count
end

type CrossFileWinnerGuard = {
	op: PlannedSourceOp,
	winner_path: string,
	winner_before: string,
	before_count: number,
}

local function execute_planned_file_ops(
	proj: state.ProjectState,
	fpath: string,
	ops: { PlannedSourceOp },
	plan: ConflictResolutionPlan,
	allocate_id: () -> (string?, string?, string?),
	cb: ConflictCallbacks,
	res: ConflictResolutionResult
)
	local content, r_err = cb.read_file(fpath)
	if not content then
		for _, op in ipairs(ops) do
			if op.is_primary_update then
				plan.aborted_conflicts[op.conflict] = true
			else
				res.skipped += 1
			end
		end
		table.insert(res.errors, "read failed for " .. fpath .. ": " .. tostring(r_err))
		return
	end

	local sf = task_writeback.split_file(content)
	collect_used_ids_from_lines(sf.lines, plan.used_keys)

	local valid_ops: { PlannedSourceOp } = {}
	local line_edits: { task_writeback.SourceTaskLineEdit } = {}
	local winner_guards: { CrossFileWinnerGuard } = {}
	local winner_before_cache: { [string]: string } = {}
	local winner_read_failed: { [string]: string } = {}

	-- 先校验所有同文件主项更新，任一并发变更则中止整个冲突以防删除副本丢正文
	for _, op in ipairs(ops) do
		if op.is_primary_update and not plan.aborted_conflicts[op.conflict] then
			if not matches_expected_task_block(sf.lines, op) then
				plan.aborted_conflicts[op.conflict] = true
				table.insert(
					res.errors,
					"aborted merge for " .. op.conflict.id .. ": primary task modified concurrently in " .. fpath
				)
			end
		end
	end

	for _, op in ipairs(ops) do
		if plan.aborted_conflicts[op.conflict] then
			if not op.is_primary_update then
				res.skipped += 1
			end
		elseif not matches_expected_task_block(sf.lines, op) then
			if op.is_primary_update then
				plan.aborted_conflicts[op.conflict] = true
			else
				res.skipped += 1
			end
			table.insert(res.errors, "skipped " .. fpath .. ":" .. tostring(op.line) .. " (modified concurrently)")
		else
			-- R-02 跨文件删除前双检：验证 `winner_path` 仍在并保存删除前快照，防范软链/硬链/大小写别名双扫误删唯一副本
			local cross_winner_path: string? = nil
			if op.kind == "delete" and op.entry ~= nil then
				local wp = op.entry.winner_path or op.conflict.primary_source_path
				if wp ~= nil and wp ~= "" and wp ~= fpath then
					cross_winner_path = wp
				end
			end

			local guard_ok = true
			if cross_winner_path ~= nil then
				local wb = winner_before_cache[cross_winner_path]
				if wb == nil and winner_read_failed[cross_winner_path] == nil then
					local w_raw, w_rerr = cb.read_file(cross_winner_path)
					if w_raw ~= nil then
						winner_before_cache[cross_winner_path] = w_raw
						wb = w_raw
					else
						winner_read_failed[cross_winner_path] = tostring(w_rerr)
					end
				end
				if wb == nil then
					guard_ok = false
					plan.aborted_conflicts[op.conflict] = true
					res.skipped += 1
					table.insert(
						res.errors,
						"skipped cross-file delete in "
							.. fpath
							.. ": cannot verify primary in "
							.. cross_winner_path
							.. " ("
							.. tostring(winner_read_failed[cross_winner_path])
							.. ")"
					)
				else
					local before_cnt = count_task_id_in_content(wb, op.conflict.id_key)
					if before_cnt <= 0 then
						guard_ok = false
						plan.aborted_conflicts[op.conflict] = true
						res.skipped += 1
						table.insert(
							res.errors,
							"skipped cross-file delete in "
								.. fpath
								.. ": primary "
								.. op.conflict.id
								.. " missing in "
								.. cross_winner_path
						)
					else
						table.insert(winner_guards, {
							op = op,
							winner_path = cross_winner_path,
							winner_before = wb,
							before_count = before_cnt,
						})
					end
				end
			end

			if guard_ok then
				local new_id_opt: string? = nil
				local alloc_ok = true
				if op.kind == "replace_id" then
					local nid, _, alloc_err = allocate_id()
					if nid == nil then
						alloc_ok = false
						plan.aborted_conflicts[op.conflict] = true
						res.skipped += 1
						table.insert(res.errors, tostring(alloc_err or "failed to allocate Task ID"))
					else
						new_id_opt = nid
					end
				end
				if alloc_ok then
					table.insert(valid_ops, op)
					table.insert(line_edits, {
						line = op.line,
						expected_line = op.expected_line :: string,
						expected_body = op.expected_body,
						kind = op.kind,
						new_id = new_id_opt,
						new_lane = op.new_lane,
						new_raw_text = op.new_raw_text,
						new_body = op.new_body,
					})
				end
			end
		end
	end

	if #line_edits == 0 then
		return
	end

	local updated_content, applied, edit_errs = task_writeback.apply_source_task_line_edits(content, line_edits)
	if not updated_content then
		for idx, op in ipairs(valid_ops) do
			if op.is_primary_update then
				plan.aborted_conflicts[op.conflict] = true
			else
				res.skipped += 1
			end
			if edit_errs[idx] then
				table.insert(res.errors, fpath .. ":" .. tostring(op.line) .. ": " .. tostring(edit_errs[idx]))
			end
		end
		return
	end

	state.bump_epoch(proj)
	local ok_w, w_err = cb.write_file(fpath, updated_content)
	if not ok_w then
		for _, op in ipairs(valid_ops) do
			if op.is_primary_update then
				plan.aborted_conflicts[op.conflict] = true
			else
				res.skipped += 1
			end
		end
		table.insert(res.errors, "write failed for " .. fpath .. ": " .. tostring(w_err))
		return
	end

	-- R-02 删后立刻复核 `winner_path`：若主项随之消失，说明两路径指向同一物理文件，立即回写 `winner_before` 恢复唯一副本。
	if #winner_guards > 0 then
		local restored_winner: CrossFileWinnerGuard? = nil
		for _, guard in ipairs(winner_guards) do
			local winner_after, _ = cb.read_file(guard.winner_path)
			local after_cnt = if winner_after ~= nil
				then count_task_id_in_content(winner_after, guard.op.conflict.id_key)
				else 0
			if winner_after == nil or after_cnt < guard.before_count then
				restored_winner = guard
				break
			end
		end
		if restored_winner ~= nil then
			state.bump_epoch(proj)
			local ok_restore, restore_err = cb.write_file(restored_winner.winner_path, restored_winner.winner_before)
			for _, op in ipairs(valid_ops) do
				plan.aborted_conflicts[op.conflict] = true
				if not op.is_primary_update then
					res.skipped += 1
				end
			end
			if ok_restore then
				table.insert(
					res.errors,
					"skipped alias duplicate "
						.. fpath
						.. " -> "
						.. restored_winner.winner_path
						.. " (same physical file detected; unique copy restored)"
				)
			else
				table.insert(
					res.errors,
					"alias duplicate detected ("
						.. fpath
						.. " -> "
						.. restored_winner.winner_path
						.. ") and restore failed: "
						.. tostring(restore_err)
				)
			end
			return
		end
	end

	plan.touched_files[fpath] = true
	for idx, op in ipairs(valid_ops) do
		if applied[idx] then
			if op.entry ~= nil then
				plan.entry_source_ok[op.entry] = true
				if op.entry.action == "merge_delete" or op.entry.action == "merge_append_delete" then
					res.merged_deleted += 1
				elseif op.entry.action == "reassign_id" then
					res.source_reassigned += 1
				elseif op.entry.action == "strip_session_link" then
					res.session_links_stripped += 1
				end
			end
		else
			if op.is_primary_update then
				plan.aborted_conflicts[op.conflict] = true
			else
				res.skipped += 1
			end
			if edit_errs[idx] then
				table.insert(res.errors, fpath .. ":" .. tostring(op.line) .. ": " .. tostring(edit_errs[idx]))
			end
		end
	end
end

-- 修复结束后立即从已写文件刷新内存 `proj.src_map` 并清理已解决的 `duplicate_keys`
local function refresh_memory_after_resolution(
	proj: state.ProjectState,
	conflicts: { DuplicateConflict },
	plan: ConflictResolutionPlan,
	cb: ConflictCallbacks
)
	local tag_filter = proj.cfg.default_tag_key
	local exclude_tags = proj.cfg.exclude_tag_keys
	for fpath, _ in pairs(plan.touched_files) do
		-- 先清空旧内存中归属该文件的条目
		for k, st in pairs(proj.src_map) do
			if st.path == fpath then
				proj.src_map[k] = nil
			end
		end
		local raw, _ = cb.read_file(fpath)
		if raw ~= nil then
			local parsed = task_writeback.parse_source_tasks(raw, fpath, tag_filter, exclude_tags)
			for _, st in ipairs(parsed) do
				if st.id_status == "valid" and st.id_key ~= nil and st.importable and st.lane ~= nil then
					proj.src_map[st.id_key] = st
				end
			end
		end
	end

	local has_unresolved_conflict = false
	for _, conflict in ipairs(conflicts) do
		local resolved = not plan.aborted_conflicts[conflict]
		if resolved then
			for _, entry in ipairs(conflict.entries) do
				if not plan.entry_source_ok[entry] then
					resolved = false
					break
				end
			end
		end
		if resolved then
			if conflict.kind == "source_duplicate" then
				proj.duplicate_keys[conflict.id_key] = nil
			end
		else
			has_unresolved_conflict = true
		end
	end
	proj.has_sync_conflicts = has_unresolved_conflict or (next(proj.duplicate_keys) ~= nil)
end

function source_conflicts.resolve_duplicate_conflicts_async(
	proj: state.ProjectState,
	conflicts: { DuplicateConflict },
	initial_cx: WindowCx?,
	on_done: (res: ConflictResolutionResult, cx: WindowCx?) -> (),
	cb: ConflictCallbacks,
	timer_override: ((ms: number, fn: (WindowCx?) -> ()) -> ())?,
	now_override: (() -> number)?
)
	if #conflicts == 0 then
		on_done(new_empty_resolution_result(), initial_cx)
		return
	end

	local schedule_timer = timer_override or cb.timer or function(_ms: number, fn: (WindowCx?) -> ())
		fn(initial_cx)
	end
	local now_fn = now_override or cb.now_ms or function(): number
		return os.clock() * 1000
	end
	local budget_ms = const.CONFLICT_SLICE_BUDGET_MS

	local res = new_empty_resolution_result()
	local plan = build_plan(proj, conflicts)
	local allocate_id = id_allocator.make_allocator(plan.used_keys, cb.read_next_id, cb.write_next_id)

	local phase: "primary" | "replica" | "done" = "primary"
	local p_idx = 1
	local r_idx = 1

	local function finish(active_cx: WindowCx?)
		phase = "done"
		refresh_memory_after_resolution(proj, conflicts, plan, cb)
		if next(plan.touched_files) ~= nil and cb.on_tasks_changed ~= nil then
			cb.on_tasks_changed(proj, active_cx)
		end
		on_done(res, active_cx)
	end

	local step: (step_cx: WindowCx?) -> ()
	local function step_inner(step_cx: WindowCx?)
		if phase == "done" then
			return
		end
		local active_cx = step_cx or initial_cx
		local slice_start = now_fn()

		if phase == "primary" then
			while p_idx <= #plan.primary_files do
				local fpath = plan.primary_files[p_idx]
				p_idx += 1
				execute_planned_file_ops(proj, fpath, plan.primary_ops_by_file[fpath], plan, allocate_id, cb, res)
				if p_idx <= #plan.primary_files and (now_fn() - slice_start) >= budget_ms then
					schedule_timer(const.YIELD_MS, step)
					return
				end
			end
			phase = "replica"
			if #plan.replica_files > 0 and (now_fn() - slice_start) >= budget_ms then
				schedule_timer(const.YIELD_MS, step)
				return
			end
		end

		if phase == "replica" then
			while r_idx <= #plan.replica_files do
				local fpath = plan.replica_files[r_idx]
				r_idx += 1
				execute_planned_file_ops(proj, fpath, plan.replica_ops_by_file[fpath], plan, allocate_id, cb, res)
				if r_idx <= #plan.replica_files and (now_fn() - slice_start) >= budget_ms then
					schedule_timer(const.YIELD_MS, step)
					return
				end
			end
			finish(active_cx)
		end
	end

	step = function(step_cx: WindowCx?)
		local ok_s, err_s = pcall(step_inner, step_cx)
		if not ok_s then
			table.insert(res.errors, tostring(err_s))
			finish(step_cx or initial_cx)
		end
	end

	schedule_timer(0, step)
end

return source_conflicts
