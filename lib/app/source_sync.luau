--!strict
-- Layer 3 (COLA app): Markdown 源任务直写同步引擎（兼容 Obsidian 任务语法，`lib/app/source_sync.luau`）。
-- 职责：
-- 1. 全量扫描落内存权威快照（SM04 纪元栅栏、无 ID 回填、重复冲突检测）；
-- 2. 单卡/批量直写源笔记（重读磁盘重定位、同文件+跨文件重复 ID 双检、离散字段无损合并、标题/备注字段级 CAS 防并发覆盖）；
-- 3. 建卡直写 `sync.inbox_path`（强制配置门禁 + FM-4 父目录校验）、原子完成收口（`🔁` + `🏁`）与直接删卡；
-- 4. 聚合导出 `source_clean_done` 与 `source_conflicts` 门面。

local config = require("../domain/config")
local const = require("../domain/const")
local id_allocator = require("../domain/id_allocator")
local path_util = require("../domain/path_util")
local reconcile_duplicates = require("../domain/reconcile_duplicates")
local source_clean_done = require("./source_clean_done")
local source_conflicts = require("./source_conflicts")
local state = require("../domain/state")
local task_body = require("../domain/task_body")
local task_properties = require("../domain/task_properties")
local task_recurrence = require("../domain/task_recurrence")
local task_sanitize = require("../domain/task_sanitize")
local task_writeback = require("../domain/task_writeback")
local text = require("../domain/text")

local source_sync = {}

-- ============================================================================
-- 公共导出类型
-- ============================================================================

export type DuplicateConflictAction = reconcile_duplicates.DuplicateConflictAction
export type DuplicateConflictKind = reconcile_duplicates.DuplicateConflictKind
export type DuplicateConflictEntry = reconcile_duplicates.DuplicateConflictEntry
export type DuplicateConflict = reconcile_duplicates.DuplicateConflict
export type ConflictResolutionResult = source_conflicts.ConflictResolutionResult
export type CleanDoneCardTarget = source_clean_done.CleanDoneCardTarget
export type CleanDonePlan = source_clean_done.CleanDonePlan
export type CleanDoneResult = source_clean_done.CleanDoneResult

export type ScanCompleteness = {
	truncated: boolean?,
	failed_files: { [string]: boolean }?,
	failed_dirs: { [string]: boolean }?,
	scanned_files: { [string]: boolean }?,
}

export type HealUntitledLinksOpts = {
	home: string,
	fs_list: (string) -> { string },
	fs_read: ((string, number?) -> string)?,
	process_run: any?,
	json_decode: (string) -> any,
	now_ms: () -> number,
	resolve_jsonl_paths_batch: (
		cwd: string,
		home: string,
		requests: { { session_id: string, worktree_branch: string? } },
		fs_list: (string) -> { string },
		known_worktrees: { any }?
	) -> { { path: string?, cwd: string?, worktree_branch: string? } },
	known_worktrees: { any }?,
	read_first_line_titles_batch: (
		paths: { string },
		process_run: any?,
		fs_read: ((string, number?) -> string)?,
		json_decode: (string) -> any,
		cx: any?,
		on_done: (titles: { [string]: string }, done_cx: any?) -> ()
	) -> (),
	apply_updates: (
		updates: { { id_key: string, session_id: string, title: string, worktree_branch: string? } },
		done_cx: any?
	) -> (),
	cx: any?,
	use_miss_cooldown: boolean?,
}

export type SourceSyncRuntime = {
	now_ms: () -> number,
	timer: (ms: number, fn: (cx: WindowCx?) -> ()) -> (),
	warn: (msg: string) -> (),
	file_exists: (path: string) -> boolean,
	is_existing_dir: ((path: string) -> boolean)?,
	read_file: (path: string, max_bytes: number?) -> (string?, string?),
	write_markdown: (path: string, content: string) -> (boolean, string?),
	toast: ((level: ToastLevel, title: string, detail: string, cx: WindowCx?) -> ())?,
}

export type SourceSyncCallbacks = {
	read_file: (path: string) -> (string?, string?),
	write_file: (path: string, content: string) -> (boolean, string?),
	read_next_id: () -> number,
	write_next_id: (next_num: number) -> ...any,
	warn: (msg: string) -> (),
	today: () -> string,
	inbox_path: string?,
	default_tag: string?,
	default_tag_key: string?,
	exclude_tag_keys: { string }?,
	file_exists: ((path: string) -> boolean)?,
	is_existing_dir: ((path: string) -> boolean)?,
	scan_completeness: ScanCompleteness?,
	timer: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?,
	now_ms: (() -> number)?,
	toast: ((level: ToastLevel, title: string, detail: string) -> ())?,
	warned_once: { [string]: boolean }?,
}

export type ScanCommitResult = {
	src_map: { [string]: task_writeback.SourceTask },
	source_files_updated: number,
	invalidated: boolean?,
	scan_incomplete: boolean?,
	conflicts: { DuplicateConflict }?,
	errors: { string },
}

export type LinkableTaskSummary = {
	id_key: string,
	id: string,
	lane: string,
	clean_title: string,
	priority: string?,
	due: string?,
	scheduled: string?,
	start_date: string?,
	created: string?,
	tags: { string },
	session_count: number,
}

export type CardMutationPatch = {
	clean_title: string?,
	expected_clean_title: string?,
	raw_text: string?,
	lane: string?,
	advance_to_doing: boolean?,
	priority: (string | false)?,
	expected_priority: (string | false)?,
	created: (string | false)?,
	start_date: (string | false)?,
	scheduled: (string | false)?,
	due: (string | false)?,
	recurrence: (string | false)?,
	on_completion: (string | false)?,
	auto_start: boolean?,
	auto_start_time: (string | false)?,
	tags: { string }?,
	tags_add: { string }?,
	tags_remove: { string }?,
	auto_tag_if_compatible: string?,
	body: string?,
	notes: string?,
	expected_notes: string?,
	enforce_unique_session_id: boolean?,
	session_link_upsert: {
		session_id: string,
		title: string?,
		worktree_branch: string?,
		only_if_existing_untitled: boolean?,
	}?,
	session_link_replace: {
		old_session_id: string,
		new_session_id: string,
		title: string?,
		overwrite_title: boolean?,
	}?,
	session_link_remove: string?,
	worktree_branch_add: string?,
	worktree_branch_remove: string?,
	append_missing_note: boolean?,
}

export type BatchCardMutation = {
	id_key: string,
	patch: CardMutationPatch,
}

export type CreateCardSpec = {
	lane: string?,
	clean_title: string?,
	raw_text: string?,
	priority: string?,
	scheduled: string?,
	due: string?,
	tags: { string }?,
	notes: string?,
	body: string?,
	session_link_upsert: {
		session_id: string,
		title: string?,
		worktree_branch: string?,
	}?,
	worktree_branch_add: string?,
}

export type DeleteCardResult = {
	ok: boolean,
	not_found: boolean?,
	duplicate_blocked: boolean?,
	task_label: string?,
	card_title: string?,
	err: string?,
}

export type MergeCardsResult = {
	ok: boolean,
	partial_delete_failed: boolean?,
	callout_blocked: boolean?,
	duplicate_blocked: boolean?,
	source_label: string?,
	target_label: string?,
	target_card: task_writeback.SourceTask?,
	err: string?,
}


export type CompleteCardOptions = {
	worktree_branch_remove: string?,
}

export type CompleteCardResult = {
	ok: boolean,
	deleted: boolean?,
	not_found: boolean?,
	duplicate_blocked: boolean?,
	task_label: string?,
	card_title: string?,
	completed_card: task_writeback.SourceTask?,
	next_card: task_writeback.SourceTask?,
	recurrence_warning: string?,
	err: string?,
}

-- ============================================================================
-- 运行时注入与回调通知
-- ============================================================================

local runtime: SourceSyncRuntime? = nil
local on_tasks_changed_hook: ((proj: state.ProjectState, cx: WindowCx?) -> ())? = nil

function source_sync.set_runtime(rt: SourceSyncRuntime?)
	runtime = rt
end

function source_sync.get_runtime(): SourceSyncRuntime?
	return runtime
end

function source_sync.set_on_tasks_changed(fn: ((proj: state.ProjectState, cx: WindowCx?) -> ())?)
	on_tasks_changed_hook = fn
end

local function notify_tasks_changed(proj: state.ProjectState, cx: WindowCx?)
	if on_tasks_changed_hook ~= nil then
		pcall(on_tasks_changed_hook, proj, cx)
	end
end

function source_sync.make_default_callbacks(proj: state.ProjectState, cx: WindowCx?): SourceSyncCallbacks
	local rt = runtime
	local data_root = path_util.parent_dir(proj.next_id_path)
	return {
		read_file = function(path: string): (string?, string?)
			if rt ~= nil then
				return rt.read_file(path, const.MAX_FILE_BYTES)
			end
			return nil, "source_sync runtime not configured"
		end,
		write_file = function(path: string, content: string): (boolean, string?)
			if rt ~= nil then
				return rt.write_markdown(path, content)
			end
			return false, "source_sync runtime not configured"
		end,
		read_next_id = function(): number
			return id_allocator.read_global_next_id(data_root)
		end,
		write_next_id = function(n: number): (boolean, string?)
			return id_allocator.write_global_next_id(n, data_root)
		end,
		warn = function(msg: string)
			if rt ~= nil then
				rt.warn(msg)
			end
		end,
		today = function(): string
			return os.date("%Y-%m-%d")
		end,
		inbox_path = proj.cfg.inbox_path,
		default_tag = proj.cfg.default_tag_label,
		default_tag_key = proj.cfg.default_tag_key,
		exclude_tag_keys = proj.cfg.exclude_tag_keys,
		file_exists = if rt ~= nil then rt.file_exists else nil,
		is_existing_dir = if rt ~= nil then rt.is_existing_dir else nil,
		timer = if rt ~= nil then rt.timer else nil,
		now_ms = if rt ~= nil then rt.now_ms else nil,
		toast = if rt ~= nil and rt.toast ~= nil
			then function(level: ToastLevel, title: string, detail: string)
				(rt.toast :: any)(level, title, detail, cx)
			end
			else nil,
		warned_once = proj.warned_once,
	}
end

local function is_scan_incomplete(comp: ScanCompleteness?): boolean
	if comp == nil then
		return false
	end
	if comp.truncated == true then
		return true
	end
	if comp.failed_files ~= nil and next(comp.failed_files) ~= nil then
		return true
	end
	if comp.failed_dirs ~= nil and next(comp.failed_dirs) ~= nil then
		return true
	end
	return false
end

local function copy_source_task_fields(dst: task_writeback.SourceTask, src: task_writeback.SourceTask)
	dst.path = src.path
	dst.line = src.line
	dst.end_line = src.end_line
	dst.task_indent = src.task_indent
	dst.lead_prefix = src.lead_prefix
	dst.prefix_before_checkbox = src.prefix_before_checkbox
	dst.checkbox = src.checkbox
	dst.raw_text = src.raw_text
	dst.clean_title = src.clean_title
	dst.original_task_line = src.original_task_line
	dst.body = src.body
	dst.body_prefix = src.body_prefix
	dst.has_callout = src.has_callout
	dst.lane = src.lane
	dst.importable = src.importable
	dst.id_status = src.id_status
	dst.id = src.id
	dst.id_key = src.id_key
	dst.invalid_id = src.invalid_id
	dst.created = src.created
	dst.due = src.due
	dst.completed = src.completed
	dst.priority = src.priority
	dst.start_date = src.start_date
	dst.scheduled = src.scheduled
	dst.depends_on = src.depends_on
	dst.recurrence = src.recurrence
	dst.on_completion = src.on_completion
	dst.cancelled_date = src.cancelled_date
	dst.auto_start = src.auto_start
	dst.auto_start_time = src.auto_start_time
	dst.model = src.model
	dst.tags = src.tags
end

-- 将单篇源笔记最新磁盘内容同步到内存 `proj.src_map`（并发冲突或外部删除时立即刷盘面）
local function refresh_file_in_src_map(
	proj: state.ProjectState,
	source_path: string,
	content: string,
	cx: WindowCx?,
	tag_filter_override: string?,
	exclude_tags_override: { string }?
)
	local tag_filter = if tag_filter_override ~= nil then tag_filter_override else proj.cfg.default_tag_key
	local exclude_tags = if exclude_tags_override ~= nil then exclude_tags_override else proj.cfg.exclude_tag_keys
	for k, st in pairs(proj.src_map) do
		if st.path == source_path then
			proj.src_map[k] = nil
		end
	end
	local parsed = task_writeback.parse_source_tasks(content, source_path, tag_filter, exclude_tags)
	local seen_in_file: { [string]: number } = {}
	for _, st in ipairs(parsed) do
		if st.id_status == "valid" and st.id_key ~= nil and st.importable and st.lane ~= nil then
			seen_in_file[st.id_key] = (seen_in_file[st.id_key] or 0) + 1
			if seen_in_file[st.id_key] == 1 then
				proj.src_map[st.id_key] = st
			else
				proj.duplicate_keys[st.id_key] = true
				proj.has_sync_conflicts = true
			end
		end
	end
	notify_tasks_changed(proj, cx)
end

-- ============================================================================
-- 正文补丁应用（严格基于磁盘最新正文）
-- ============================================================================

local function apply_card_body_patch(base_body: string, patch: CardMutationPatch): (string, boolean)
	if patch.notes ~= nil then
		local model = task_body.parse_body_metadata(base_body)
		model.notes = patch.notes:gsub("\r\n", "\n")
		base_body = task_body.render_body_metadata(model)
	end

	if patch.session_link_upsert then
		local u = patch.session_link_upsert
		if u.only_if_existing_untitled then
			local target_key = u.session_id:lower()
			local matched_link: task_body.SessionLink? = nil
			for _, existing_link in ipairs(task_body.extract_session_links(base_body)) do
				if existing_link.session_id:lower() == target_key then
					matched_link = existing_link
					break
				end
			end
			if matched_link == nil or matched_link.title ~= "" then
				return base_body, true
			end
			base_body = task_body.append_or_update_session_link(
				base_body,
				u.session_id,
				u.title,
				matched_link.worktree_branch or u.worktree_branch
			)
		else
			base_body = task_body.append_or_update_session_link(
				base_body,
				u.session_id,
				u.title,
				u.worktree_branch
			)
		end
	end

	if patch.session_link_replace then
		local r = patch.session_link_replace
		local replaced_body, did_replace = task_body.replace_session_link_id(
			base_body,
			r.old_session_id,
			r.new_session_id,
			r.title,
			r.overwrite_title
		)
		if not did_replace then
			return base_body, true
		end
		base_body = replaced_body
	end

	if patch.session_link_remove then
		base_body, _ = task_body.remove_session_link_from_body(base_body, patch.session_link_remove)
	end
	if patch.worktree_branch_add then
		base_body = task_body.append_worktree_branch_to_body(base_body, patch.worktree_branch_add)
	end
	if patch.worktree_branch_remove then
		base_body, _ = task_body.remove_worktree_branch_from_body(base_body, patch.worktree_branch_remove)
	end
	if patch.append_missing_note then
		base_body = task_body.append_session_missing_note(base_body)
	end

	return base_body, false
end

-- ============================================================================
-- Channel 2: 全量扫描落内存权威快照（SM04 纪元栅栏 + 无 ID 回填 + 重复检测 + 定时入队）
-- ============================================================================

local function assign_missing_source_ids(
	raw_source_tasks: { task_writeback.SourceTask },
	used_keys: { [string]: boolean },
	allocate_id: () -> (string?, string?, string?),
	errors: { string },
	cb: SourceSyncCallbacks
): ({ [string]: { [string]: task_writeback.SourceTask } }, number)
	local tasks_needing_id_by_file: { [string]: { task_writeback.SourceTask } } = {}
	local file_order: { string } = {}
	for _, st in ipairs(raw_source_tasks) do
		if st.importable and st.lane ~= nil then
			if st.id_status == "invalid" then
				cb.warn(
					"Skipped task with invalid ID '"
						.. tostring(st.invalid_id)
						.. "' in "
						.. st.path
						.. ":"
						.. tostring(st.line)
				)
			elseif st.id_status == "missing" then
				if not tasks_needing_id_by_file[st.path] then
					tasks_needing_id_by_file[st.path] = {}
					table.insert(file_order, st.path)
				end
				table.insert(tasks_needing_id_by_file[st.path], st)
			end
		end
	end

	local newly_assigned_by_file: { [string]: { [string]: task_writeback.SourceTask } } = {}
	local source_files_updated = 0
	local tag_filter = cb.default_tag_key or cb.default_tag

	for _, fpath in ipairs(file_order) do
		local file_tasks = tasks_needing_id_by_file[fpath]
		local content, r_err = cb.read_file(fpath)
		if not content then
			table.insert(errors, "read failed for " .. fpath .. ": " .. tostring(r_err))
		else
			local sf = task_writeback.split_file(content)
			local disk_tasks = task_writeback.parse_source_tasks(content, fpath, tag_filter, cb.exclude_tag_keys)
			local disk_by_line: { [number]: task_writeback.SourceTask } = {}
			local by_key: { [string]: task_writeback.SourceTask } = {}
			for _, dt in ipairs(disk_tasks) do
				disk_by_line[dt.line] = dt
				if dt.id_status == "valid" and dt.id_key then
					used_keys[dt.id_key:lower()] = true
					by_key[dt.id_key] = dt
				end
			end

			local assignments: { task_writeback.IdAssignment } = {}
			local pending_tasks: { task_writeback.SourceTask } = {}
			local candidate_ids: { { id: string, key: string } } = {}
			for _, st in ipairs(file_tasks) do
				if st.line < 1 or st.line > #sf.lines then
					cb.warn("Skipped ID assignment in " .. fpath .. ":" .. tostring(st.line) .. " (line out of range)")
				elseif sf.lines[st.line] == st.original_task_line then
					local new_id, new_key, alloc_err = allocate_id()
					if new_id == nil or new_key == nil then
						table.insert(errors, tostring(alloc_err or "failed to allocate Task ID"))
					else
						table.insert(pending_tasks, st)
						table.insert(candidate_ids, { id = new_id, key = new_key })
						table.insert(assignments, {
							line = st.line,
							expected_line = st.original_task_line,
							new_id = new_id,
							created = st.created or cb.today(),
						})
					end
				else
					local dt = disk_by_line[st.line]
					if dt and dt.id_status == "valid" and dt.id_key and dt.clean_title == st.clean_title then
						copy_source_task_fields(st, dt)
						newly_assigned_by_file[fpath] = by_key
					else
						cb.warn(
							"Skipped ID assignment in "
								.. fpath
								.. ":"
								.. tostring(st.line)
								.. " (source line modified concurrently)"
						)
					end
				end
			end

			if #assignments > 0 then
				local new_content, applied, a_errs = task_writeback.append_ids_to_source_content(content, assignments)
				for idx, err_msg in pairs(a_errs) do
					if err_msg then
						cb.warn(
							"Skipped ID assignment in "
								.. fpath
								.. ":"
								.. tostring(pending_tasks[idx].line)
								.. " ("
								.. err_msg
								.. ")"
						)
					end
				end
				if new_content then
					local ok_w, w_err = cb.write_file(fpath, new_content)
					if ok_w then
						source_files_updated += 1
						local refreshed =
							task_writeback.parse_source_tasks(new_content, fpath, tag_filter, cb.exclude_tag_keys)
						for _, rt in ipairs(refreshed) do
							if rt.id_status == "valid" and rt.id_key then
								by_key[rt.id_key] = rt
							end
						end
						newly_assigned_by_file[fpath] = by_key
						for idx, st in ipairs(pending_tasks) do
							if applied[idx] then
								local rt = by_key[candidate_ids[idx].key]
								if rt then
									copy_source_task_fields(st, rt)
								end
							end
						end
					else
						table.insert(errors, "write failed for " .. fpath .. ": " .. tostring(w_err))
					end
				end
			end
		end
	end

	return newly_assigned_by_file, source_files_updated
end

local function index_source_tasks(
	raw_source_tasks: { task_writeback.SourceTask },
	newly_assigned_by_file: { [string]: { [string]: task_writeback.SourceTask } },
	cb: SourceSyncCallbacks
): (
	{ [string]: task_writeback.SourceTask },
	{ [string]: boolean },
	{ [string]: { task_writeback.SourceTask } }
)
	local src_map: { [string]: task_writeback.SourceTask } = {}
	local src_duplicates: { [string]: boolean } = {}
	local src_tasks_by_key_all: { [string]: { task_writeback.SourceTask } } = {}

	for _, st in ipairs(raw_source_tasks) do
		local file_refreshed = newly_assigned_by_file[st.path]
		if file_refreshed and st.id_key and file_refreshed[st.id_key] then
			st = file_refreshed[st.id_key]
		end
		if st.id_status == "valid" and st.id_key and st.importable and st.lane ~= nil then
			local key = st.id_key
			local list = src_tasks_by_key_all[key]
			if not list then
				list = {}
				src_tasks_by_key_all[key] = list
			end
			table.insert(list, st)
			if src_map[key] ~= nil then
				src_duplicates[key] = true
				cb.warn(
					"Duplicate task ID '"
						.. tostring(st.id)
						.. "' in "
						.. st.path
						.. ":"
						.. tostring(st.line)
						.. " and "
						.. src_map[key].path
						.. ":"
						.. tostring(src_map[key].line)
				)
			else
				src_map[key] = st
			end
		end
	end

	return src_map, src_duplicates, src_tasks_by_key_all
end

local function check_parent_dir_exists(target_path: string, cb: SourceSyncCallbacks): (boolean, string?)
	local parent = path_util.parent_dir(target_path)
	if not parent or parent == "" or parent == "." or path_util.is_root(parent) then
		return true, nil
	end
	if cb.is_existing_dir ~= nil then
		if not cb.is_existing_dir(parent) then
			return false, "父目录不存在：" .. parent
		end
		return true, nil
	end
	if cb.file_exists ~= nil then
		if not cb.file_exists(parent) then
			return false, "父目录不存在：" .. parent
		end
	end
	return true, nil
end

-- SM04 全量扫描提交入口（保留 `if scan_epoch ~= proj.epoch then` 纪元栅栏）
function source_sync.commit_full_scan(
	proj: state.ProjectState,
	raw_source_tasks: { task_writeback.SourceTask },
	scan_epoch: number,
	cx: WindowCx?,
	custom_cb: SourceSyncCallbacks?,
	scan_completeness: ScanCompleteness?
): ScanCommitResult
	if scan_epoch ~= proj.epoch then
		return {
			src_map = proj.src_map,
			source_files_updated = 0,
			invalidated = true,
			scan_incomplete = false,
			conflicts = {},
			errors = {},
		}
	end

	local was_idle = (proj.scanner_state == "Idle")
	state.set_scanner_state(proj, "FullReconcile")
	local cb = custom_cb or source_sync.make_default_callbacks(proj, cx)
	if scan_completeness ~= nil and cb.scan_completeness == nil then
		cb.scan_completeness = scan_completeness
	end

	local errors: { string } = {}
	local used_keys: { [string]: boolean } = {}
	for k, _ in pairs(proj.src_map) do
		used_keys[k:lower()] = true
	end
	for _, st in ipairs(raw_source_tasks) do
		if st.id_status == "valid" and st.id_key ~= nil then
			used_keys[st.id_key:lower()] = true
		end
	end
	local allocate_id = id_allocator.make_allocator(used_keys, cb.read_next_id, cb.write_next_id)

	local newly_assigned_by_file, source_files_updated =
		assign_missing_source_ids(raw_source_tasks, used_keys, allocate_id, errors, cb)

	if scan_epoch ~= proj.epoch then
		return {
			src_map = proj.src_map,
			source_files_updated = source_files_updated,
			invalidated = true,
			scan_incomplete = is_scan_incomplete(cb.scan_completeness),
			conflicts = {},
			errors = errors,
		}
	end

	local src_map, src_duplicates, src_tasks_by_key_all =
		index_source_tasks(raw_source_tasks, newly_assigned_by_file, cb)

	local incomplete = is_scan_incomplete(cb.scan_completeness)
	-- R-13: 扫描不完整（读失败、列目录失败或触顶截断）时，保留原 `proj.src_map` 中未成功扫描文件的旧卡片，
	-- 仅替换本轮成功扫描到的文件中的条目，防止瞬时读盘失败或截断导致整批任务从看板消失。
	if incomplete and cb.scan_completeness ~= nil then
		local comp = cb.scan_completeness
		local scanned_set = comp.scanned_files
		local function should_preserve_old(old_path: string): boolean
			if old_path == "" then
				return true
			end
			if comp.failed_files ~= nil and comp.failed_files[old_path] == true then
				return true
			end
			if comp.failed_dirs ~= nil then
				for fdir, _ in pairs(comp.failed_dirs) do
					if path_util.is_path_inside_dir(old_path, fdir) then
						return true
					end
				end
			end
			if scanned_set ~= nil then
				return scanned_set[old_path] ~= true
			end
			return comp.truncated == true
		end
		for old_key, old_st in pairs(proj.src_map) do
			if src_map[old_key] == nil and should_preserve_old(old_st.path) then
				src_map[old_key] = old_st
			end
		end
	end

	local conflicts = reconcile_duplicates.detect_duplicate_conflicts(
		src_map,
		src_duplicates,
		src_tasks_by_key_all,
		cb.inbox_path
	)

	if scan_epoch ~= proj.epoch then
		return {
			src_map = proj.src_map,
			source_files_updated = source_files_updated,
			invalidated = true,
			scan_incomplete = incomplete,
			conflicts = conflicts,
			errors = errors,
		}
	end

	local duplicate_keys: { [string]: boolean } = {}
	for k, _ in pairs(src_duplicates) do
		duplicate_keys[k] = true
	end

	proj.src_map = src_map
	proj.duplicate_keys = duplicate_keys
	proj.has_sync_conflicts = (#conflicts > 0)
	proj.scan_incomplete = incomplete
	proj.has_scanned = true
	if was_idle then
		state.set_scanner_state(proj, "Idle")
	end
	notify_tasks_changed(proj, cx)

	return {
		src_map = src_map,
		source_files_updated = source_files_updated,
		invalidated = false,
		scan_incomplete = incomplete,
		conflicts = conflicts,
		errors = errors,
	}
end

-- ============================================================================
-- Channel 1: 直写外部源笔记（重读合并 + 字段级 CAS + 同/跨文件重复 ID 双检）
-- ============================================================================

local function resolve_effective_tags_add(
	cfg: config.BoardConfig,
	disk_tags: { string },
	tags_add: { string }?,
	auto_tag_if_compatible: string?
): { string }?
	local clean_auto = if type(auto_tag_if_compatible) == "string"
		then text.clean_tag_name(auto_tag_if_compatible)
		else nil
	if clean_auto == nil then
		return tags_add
	end
	local auto_lower = clean_auto:lower()
	for _, t in ipairs(disk_tags) do
		local ct = text.clean_tag_name(t)
		if ct ~= nil and ct:lower() == auto_lower then
			return tags_add
		end
	end
	if cfg.tag_sessions ~= nil and next(cfg.tag_sessions) ~= nil then
		local probe_tags: { string } = {}
		for _, t in ipairs(disk_tags) do
			table.insert(probe_tags, t)
		end
		table.insert(probe_tags, clean_auto)
		local ts_res = config.resolve_card_tag_session(cfg, probe_tags)
		if ts_res.status == "conflict" or ts_res.status == "invalid" then
			return tags_add
		end
	end
	local merged: { string } = {}
	if tags_add ~= nil then
		for _, t in ipairs(tags_add) do
			table.insert(merged, t)
		end
	end
	table.insert(merged, clean_auto)
	return merged
end

local function apply_single_file_mutations(
	proj: state.ProjectState,
	cb: SourceSyncCallbacks,
	source_path: string,
	items: { { norm_key: string, raw_id_key: string, patch: CardMutationPatch } },
	cx: WindowCx?,
	errors: { string },
	applied_ids: { string },
	conflict_ids: { string }
)
	local content, r_err = cb.read_file(source_path)
	if not content then
		table.insert(errors, "无法读取源笔记 " .. source_path .. ": " .. tostring(r_err))
		return
	end

	local replacements: { [string]: task_writeback.SourceTaskReplacement } = {}
	local refresh_keys: { [string]: boolean } = {}
	local noop_ids: { string } = {}
	local need_file_refresh = false
	local has_replacement = false
	local tag_filter = cb.default_tag_key or cb.default_tag

	for _, item in ipairs(items) do
		local nk = item.norm_key
		local patch = item.patch
		local disk_task, find_err = task_writeback.find_task_in_content_by_id(content, nk, source_path)
		if find_err == "duplicate_in_file" then
			proj.duplicate_keys[nk] = true
			proj.has_sync_conflicts = true
			table.insert(errors, "文件 " .. source_path .. " 中存在重复 Task ID '" .. item.raw_id_key .. "'，请先在看板点击「同步」修复冲突")
		elseif disk_task == nil then
			need_file_refresh = true
			table.insert(errors, "源笔记 " .. source_path .. " 中未找到任务 '" .. item.raw_id_key .. "'（可能已被外部删除或移动）")
		elseif disk_task.lane == nil then
			-- R-12: 禁止复活已取消（`[-]`/`[>]`）或已归档（`[archived:: true]`）任务
			need_file_refresh = true
			table.insert(conflict_ids, nk)
			table.insert(
				errors,
				"并发冲突：任务 '" .. item.raw_id_key .. "' 已归档或非活跃看板状态，已刷新最新内容"
			)
		else
			-- CAS 1: 可选优先级条件守卫（AI 批量回滚用）
			local skip_noop = false
			if patch.expected_priority ~= nil then
				local expected_val: string? = if patch.expected_priority == false then nil else patch.expected_priority
				if disk_task.priority ~= expected_val then
					skip_noop = true
				end
			end

			-- CAS 2: 标题并发冲突检测
			local text_conflict: string? = nil
			if not skip_noop and patch.clean_title ~= nil and patch.expected_clean_title ~= nil then
				if disk_task.clean_title ~= patch.expected_clean_title then
					text_conflict = "并发冲突：任务标题已被外部修改，已刷新最新内容"
				end
			end

			-- CAS 3: 备注正文并发冲突检测（仅对比剥离元数据后的 notes 区，外部改日期/优先级/标签不误报）
			if not skip_noop and text_conflict == nil and patch.notes ~= nil and patch.expected_notes ~= nil then
				local disk_meta = task_body.parse_body_metadata(disk_task.body)
				local expected_norm = task_body.normalize_notes(patch.expected_notes)
				if disk_meta.notes ~= expected_norm then
					text_conflict = "并发冲突：任务备注已被外部修改，已刷新最新内容"
				end
			end

			if
				not skip_noop
				and text_conflict == nil
				and patch.session_link_upsert ~= nil
				and patch.session_link_upsert.only_if_existing_untitled ~= true
				and disk_task.has_callout == true
			then
				need_file_refresh = true
				table.insert(errors, "引用/Callout 任务不支持缩进正文，无法关联会话")
			elseif text_conflict ~= nil then
				need_file_refresh = true
				table.insert(conflict_ids, nk)
				table.insert(errors, text_conflict)
			elseif skip_noop then
				table.insert(noop_ids, nk)
			else
				local orig_id = disk_task.id or item.raw_id_key
				local prev_lane = disk_task.lane :: string
				local new_lane = if patch.lane and const.is_valid_lane(patch.lane)
					then patch.lane
					elseif patch.advance_to_doing == true and (prev_lane == "Backlog" or prev_lane == "Ready")
						then "Doing"
					else prev_lane
				local base_raw = if patch.raw_text ~= nil then patch.raw_text else disk_task.raw_text
				local created_patch: (string | false)? = patch.created
				if created_patch == nil then
					created_patch = task_properties.parse_created_from_text(base_raw) or disk_task.created
				end
				local effective_tags_add = resolve_effective_tags_add(
					proj.cfg,
					disk_task.tags,
					patch.tags_add,
					patch.auto_tag_if_compatible
				)
				local new_raw = task_sanitize.sanitize_task_line(base_raw, {
					clean_title = patch.clean_title,
					priority = patch.priority,
					created = created_patch,
					start_date = patch.start_date,
					scheduled = patch.scheduled,
					due = patch.due,
					recurrence = patch.recurrence,
					on_completion = patch.on_completion,
					auto_start = patch.auto_start,
					auto_start_time = patch.auto_start_time,
					tags = patch.tags,
					tags_add = effective_tags_add,
					tags_remove = patch.tags_remove,
					lane = new_lane,
					today = cb.today(),
					id = orig_id,
				})
				local initial_body = if patch.body ~= nil then patch.body else disk_task.body
				local new_body, body_noop = apply_card_body_patch(initial_body, patch)
				if body_noop or (new_lane == prev_lane and new_raw == disk_task.raw_text and new_body == disk_task.body) then
					-- 盘面已与目标一致或条件补丁跳过，刷新内存快照但不改写磁盘
					if text.matches_sync_tag_filter(tag_filter, cb.exclude_tag_keys, disk_task.tags) then
						proj.src_map[nk] = disk_task
					end
					table.insert(noop_ids, nk)
				else
					replacements[nk] = {
						lane = new_lane,
						raw_text = new_raw,
						body = new_body,
					}
					refresh_keys[nk] = true
					has_replacement = true
				end
			end
		end
	end

	local latest_content = content
	if has_replacement then
		local updated_content, applied_map, refreshed_tasks, dup_keys =
			task_writeback.replace_tasks_by_ids(content, replacements, source_path, refresh_keys)
		for dk, _ in pairs(dup_keys) do
			proj.duplicate_keys[dk] = true
			proj.has_sync_conflicts = true
			table.insert(errors, "文件 " .. source_path .. " 中存在重复 Task ID '" .. dk .. "'，已拦截写回")
		end
		if updated_content ~= nil then
			state.bump_epoch(proj)
			local ok_w, w_err = cb.write_file(source_path, updated_content)
			if not ok_w then
				table.insert(errors, "写入源笔记失败 " .. source_path .. ": " .. tostring(w_err))
			else
				latest_content = updated_content
				for nk, _ in pairs(applied_map) do
					local rt = refreshed_tasks[nk]
					if rt ~= nil then
						local still_matches =
							text.matches_sync_tag_filter(tag_filter, cb.exclude_tag_keys, rt.tags)
						if still_matches and rt.lane ~= nil then
							rt.importable = true
							proj.src_map[nk] = rt
						else
							proj.src_map[nk] = nil
						end
					end
					table.insert(applied_ids, nk)
				end
				if not need_file_refresh then
					notify_tasks_changed(proj, cx)
				end
			end
		end
	end

	-- R-14: 同文件批量写回部分成功+部分冲突时，必须用写盘成功后的 `latest_content` 刷新内存，绝不回退写前旧内容
	if need_file_refresh then
		refresh_file_in_src_map(proj, source_path, latest_content, cx, tag_filter, cb.exclude_tag_keys)
	end
end

function source_sync.batch_mutate_cards(
	proj: state.ProjectState,
	updates: { BatchCardMutation },
	cx: WindowCx?,
	custom_cb: SourceSyncCallbacks?
): (boolean, string?, { string }, { string })
	if #updates == 0 then
		return true, nil, {}, {}
	end

	local cb = custom_cb or source_sync.make_default_callbacks(proj, cx)
	local dedup_order: { string } = {}
	local dedup_raw: { [string]: string } = {}
	local dedup_patch: { [string]: CardMutationPatch } = {}
	for _, u in ipairs(updates) do
		if u.id_key ~= "" then
			local nk = u.id_key:lower()
			if dedup_patch[nk] == nil then
				table.insert(dedup_order, nk)
			end
			dedup_raw[nk] = u.id_key
			dedup_patch[nk] = u.patch
		end
	end

	local errors: { string } = {}
	local applied_ids: { string } = {}
	local conflict_ids: { string } = {}
	local by_file: { [string]: { { norm_key: string, raw_id_key: string, patch: CardMutationPatch } } } = {}
	local file_order: { string } = {}

	for _, nk in ipairs(dedup_order) do
		local patch = dedup_patch[nk]
		if proj.duplicate_keys[nk] == true then
			table.insert(errors, "存在重复 Task ID '" .. dedup_raw[nk] .. "'，请先在看板点击「同步」修复冲突")
		else
			local st = proj.src_map[nk]
			if st == nil or st.path == "" then
				table.insert(errors, "未找到任务 '" .. dedup_raw[nk] .. "'")
			else
				local duplicate_session_err: string? = nil
				if patch.enforce_unique_session_id == true and patch.session_link_upsert ~= nil then
					local sid_key = text.normalize_session_id(patch.session_link_upsert.session_id)
					if sid_key ~= nil then
						local excl, owners = source_sync.collect_linked_session_ids(proj, nil, nk)
						if excl[sid_key] then
							local owner = owners[sid_key]
							duplicate_session_err = if owner and owner ~= ""
								then ("该 Agent 会话已关联到任务 " .. owner)
								else "该 Agent 会话已关联"
						end
					end
				end
				if duplicate_session_err ~= nil then
					table.insert(errors, duplicate_session_err)
				else
					local list = by_file[st.path]
					if not list then
						list = {}
						by_file[st.path] = list
						table.insert(file_order, st.path)
					end
					table.insert(list, {
						norm_key = nk,
						raw_id_key = dedup_raw[nk],
						patch = patch,
					})
				end
			end
		end
	end

	for _, fpath in ipairs(file_order) do
		apply_single_file_mutations(proj, cb, fpath, by_file[fpath], cx, errors, applied_ids, conflict_ids)
	end

	if #errors > 0 then
		return false, table.concat(errors, "; "), applied_ids, conflict_ids
	end
	return true, nil, applied_ids, conflict_ids
end

function source_sync.mutate_card(
	proj: state.ProjectState,
	raw_id_key: string,
	patch: CardMutationPatch,
	cx: WindowCx?,
	custom_cb: SourceSyncCallbacks?
): (boolean, string?, boolean?)
	local ok, err, _applied, conflicts = source_sync.batch_mutate_cards(
		proj,
		{ { id_key = raw_id_key, patch = patch } },
		cx,
		custom_cb
	)
	return ok, err, #conflicts > 0
end

-- 建卡直写 `sync.inbox_path`（强制配置门禁 + FM-4 父目录校验）
function source_sync.create_card(
	proj: state.ProjectState,
	spec: CreateCardSpec,
	cx: WindowCx?,
	custom_cb: SourceSyncCallbacks?
): (boolean, string?, task_writeback.SourceTask?, boolean?)
	local cb = custom_cb or source_sync.make_default_callbacks(proj, cx)
	local inbox_path = cb.inbox_path
	if inbox_path == nil or inbox_path == "" or proj.cfg.inbox_path_error ~= nil then
		return false,
			proj.cfg.inbox_path_error or "未配置合法 sync.inbox_path：请在 .tern/mdboard.json 中设置 sync.inbox_path",
			nil,
			false
	end

	local clean_title = text.trim(spec.clean_title or "")
	if clean_title == "" and text.trim(spec.raw_text or "") == "" then
		return false, "任务标题不能为空", nil, false
	end

	local ok_parent, parent_err = check_parent_dir_exists(inbox_path, cb)
	if not ok_parent then
		return false, tostring(parent_err), nil, false
	end

	local existing_inbox, read_err = cb.read_file(inbox_path)
	local inbox_exists = if cb.file_exists ~= nil then cb.file_exists(inbox_path) else false
	if existing_inbox == nil and inbox_exists then
		return false, "无法读取收件箱 " .. inbox_path .. ": " .. tostring(read_err), nil, false
	end

	local base_inbox = existing_inbox or ""
	local used_keys: { [string]: boolean } = {}
	for k, _ in pairs(proj.src_map) do
		used_keys[k:lower()] = true
	end
	if base_inbox ~= "" then
		for _, et in ipairs(task_writeback.parse_source_tasks(base_inbox, inbox_path, nil, nil)) do
			if et.id_status == "valid" and et.id_key ~= nil then
				used_keys[et.id_key:lower()] = true
			end
		end
	end

	local allocate_id = id_allocator.make_allocator(used_keys, cb.read_next_id, cb.write_next_id)
	local new_id, new_key, alloc_err = allocate_id()
	if new_id == nil or new_key == nil then
		return false, tostring(alloc_err or "分配 Task ID 失败"), nil, false
	end

	local default_lane = if spec.session_link_upsert ~= nil then "Doing" else "Backlog"
	local target_lane = if spec.lane and const.is_valid_lane(spec.lane) then spec.lane else default_lane
	local base_raw = if spec.raw_text ~= nil and text.trim(spec.raw_text) ~= "" then spec.raw_text else clean_title

	-- 自动附加 default_tag（不覆盖用户显式提供的 tags，仅在缺失匹配时补入）
	local effective_tags: { string }? = spec.tags
	local tag_filter = cb.default_tag_key or cb.default_tag
	local tag_label = cb.default_tag or cb.default_tag_key
	if tag_filter ~= nil and tag_filter ~= "" and tag_label ~= nil and tag_label ~= "" then
		local existing_tags = if effective_tags ~= nil then effective_tags else task_properties.extract_tags(base_raw)
		if not text.match_tag_filter(tag_filter, existing_tags) then
			local merged_tags = table.clone(existing_tags)
			table.insert(merged_tags, (tag_label:gsub("^#", "")))
			effective_tags = merged_tags
		end
	end

	local final_raw = task_sanitize.sanitize_task_line(base_raw, {
		clean_title = if spec.raw_text ~= nil then nil else clean_title,
		priority = spec.priority,
		created = cb.today(),
		scheduled = spec.scheduled,
		due = spec.due,
		tags = effective_tags,
		lane = target_lane,
		today = cb.today(),
		id = new_id,
	})

	local body = spec.body or ""
	body = apply_card_body_patch(body, {
		notes = spec.notes,
		session_link_upsert = spec.session_link_upsert,
		worktree_branch_add = spec.worktree_branch_add,
	})

	local updated_inbox, prefix_text = task_writeback.prepend_tasks_to_file(base_inbox, {
		{
			lane = target_lane,
			raw_text = final_raw,
			body = body,
		},
	})

	state.bump_epoch(proj)
	local ok_w, w_err = cb.write_file(inbox_path, updated_inbox)
	if not ok_w then
		return false, "写入收件箱失败 " .. inbox_path .. ": " .. tostring(w_err), nil, false
	end

	local parsed = task_writeback.parse_source_tasks(
		prefix_text or updated_inbox,
		inbox_path,
		tag_filter,
		cb.exclude_tag_keys
	)
	local created_task: task_writeback.SourceTask? = nil
	for _, st in ipairs(parsed) do
		if st.id_status == "valid" and st.id_key == new_key then
			created_task = st
			break
		end
	end

	local evicted = false
	if created_task ~= nil then
		if created_task.importable and created_task.lane ~= nil then
			proj.src_map[new_key] = created_task
			notify_tasks_changed(proj, cx)
		else
			evicted = true
		end
	end

	return true, nil, created_task, evicted
end

-- 直接从外部源笔记删除单张任务卡（双重复 ID 拦截 + 立即更新内存）
function source_sync.delete_card(
	proj: state.ProjectState,
	raw_id_key: string,
	cx: WindowCx?,
	custom_cb: SourceSyncCallbacks?
): DeleteCardResult
	local nk = raw_id_key:lower()
	if nk == "" then
		return { ok = false, err = "缺少 Task ID。" }
	end
	local cur = proj.src_map[nk]
	local task_label = if cur and cur.id then cur.id else nk:upper()
	local card_title = if cur then cur.clean_title else ""

	if proj.duplicate_keys[nk] == true then
		return {
			ok = false,
			duplicate_blocked = true,
			task_label = task_label,
			err = string.format("请先在看板点击「同步」解决 %s 的重复冲突。", task_label),
		}
	end
	if cur == nil or cur.path == "" then
		return {
			ok = true,
			not_found = true,
			task_label = task_label,
			card_title = card_title,
		}
	end

	local cb = custom_cb or source_sync.make_default_callbacks(proj, cx)
	local content, r_err = cb.read_file(cur.path)
	if not content then
		return { ok = false, task_label = task_label, err = "无法读取源笔记 " .. cur.path .. ": " .. tostring(r_err) }
	end

	local updated, rem_err = task_writeback.remove_task_by_id(content, nk)
	if updated == nil then
		if type(rem_err) == "string" and rem_err:find("duplicate task ID", 1, true) ~= nil then
			proj.duplicate_keys[nk] = true
			proj.has_sync_conflicts = true
			return {
				ok = false,
				duplicate_blocked = true,
				task_label = task_label,
				err = string.format("源文件存在重复 %s，请先在看板点击「同步」解决冲突。", task_label),
			}
		end
		-- 外部文件已删掉该任务，顺便清理内存残留
		proj.src_map[nk] = nil
		notify_tasks_changed(proj, cx)
		return {
			ok = true,
			not_found = true,
			task_label = task_label,
			card_title = card_title,
		}
	end

	state.bump_epoch(proj)
	local ok_w, w_err = cb.write_file(cur.path, updated)
	if not ok_w then
		return { ok = false, task_label = task_label, err = "写入源笔记失败 " .. cur.path .. ": " .. tostring(w_err) }
	end

	proj.src_map[nk] = nil
	notify_tasks_changed(proj, cx)
	return {
		ok = true,
		not_found = false,
		task_label = task_label,
		card_title = card_title,
	}
end

-- 组装「源任务 A 并入目标任务 B」后的目标任务行与正文（D-03 / D-05 / SM01）
local function build_merged_target_payload(
	disk_source: task_writeback.SourceTask,
	disk_target: task_writeback.SourceTask,
	today: string
): (string, string, string)
	local target_lane = (disk_target.lane :: string?) or const.LANE_BACKLOG
	local created_val = task_properties.parse_created_from_text(disk_target.raw_text) or disk_target.created
	local new_raw = task_sanitize.sanitize_task_line(disk_target.raw_text, {
		priority = if disk_target.priority == nil and disk_source.priority ~= nil then disk_source.priority else nil,
		created = created_val,
		start_date = if disk_target.start_date == nil and disk_source.start_date ~= nil
			then disk_source.start_date
			else nil,
		scheduled = if disk_target.scheduled == nil and disk_source.scheduled ~= nil then disk_source.scheduled else nil,
		due = if disk_target.due == nil and disk_source.due ~= nil then disk_source.due else nil,
		tags_add = if #disk_source.tags > 0 then disk_source.tags else nil,
		lane = target_lane,
		today = today,
		id = disk_target.id,
	})

	local target_meta = task_body.parse_body_metadata(disk_target.body)
	local source_meta = task_body.parse_body_metadata(disk_source.body)
	local append_chunks: { string } = {}
	local src_title = text.trim(disk_source.clean_title)
	if src_title ~= "" then
		table.insert(append_chunks, "- " .. src_title)
	end
	if text.trim(source_meta.notes) ~= "" then
		table.insert(append_chunks, source_meta.notes)
	end
	if #append_chunks > 0 then
		local appended = table.concat(append_chunks, "\n")
		if target_meta.notes ~= "" then
			target_meta.notes = target_meta.notes .. "\n" .. appended
		else
			target_meta.notes = appended
		end
	end

	local merged_body = task_body.render_body_metadata(target_meta)
	merged_body = task_body.merge_missing_session_links(merged_body, disk_source.body)
	merged_body = task_body.merge_missing_worktree_branches(merged_body, disk_source.body)
	return target_lane, new_raw, merged_body
end

-- 将源任务 A 合并进目标任务 B 并删除 A（同文件单次原子写回；跨文件双端预检后先改 B 再删 A）
function source_sync.merge_cards(
	proj: state.ProjectState,
	raw_source_id_key: string,
	raw_target_id_key: string,
	cx: WindowCx?,
	custom_cb: SourceSyncCallbacks?
): MergeCardsResult
	local sk = raw_source_id_key:lower()
	local tk = raw_target_id_key:lower()
	if sk == "" or tk == "" then
		return { ok = false, err = "缺少任务 ID。" }
	end
	if sk == tk then
		return { ok = false, err = "不能将任务合并到自身。" }
	end

	local cur_source = proj.src_map[sk]
	local cur_target = proj.src_map[tk]
	local source_label = if cur_source and cur_source.id then cur_source.id else sk:upper()
	local target_label = if cur_target and cur_target.id then cur_target.id else tk:upper()

	if proj.duplicate_keys[sk] == true or proj.duplicate_keys[tk] == true then
		local dup_lbl = if proj.duplicate_keys[sk] == true then source_label else target_label
		return {
			ok = false,
			duplicate_blocked = true,
			source_label = source_label,
			target_label = target_label,
			err = string.format("请先在看板点击「同步」解决 %s 的重复冲突。", dup_lbl),
		}
	end

	if cur_source == nil or cur_source.path == "" then
		return {
			ok = false,
			source_label = source_label,
			target_label = target_label,
			err = string.format("源任务 %s 不存在或尚未同步。", source_label),
		}
	end
	if cur_target == nil or cur_target.path == "" then
		return {
			ok = false,
			source_label = source_label,
			target_label = target_label,
			err = string.format("目标任务 %s 不存在或尚未同步。", target_label),
		}
	end

	if cur_target.has_callout == true then
		return {
			ok = false,
			callout_blocked = true,
			source_label = source_label,
			target_label = target_label,
			err = "引用/Callout 任务不支持缩进正文，无法作为合并目标。",
		}
	end

	local cb = custom_cb or source_sync.make_default_callbacks(proj, cx)
	local tag_filter = cb.default_tag_key or proj.cfg.default_tag_key
	local source_path = cur_source.path
	local target_path = cur_target.path

	-- 情况 1：同文件单次原子写回（改 B + 删 A 同时落盘）
	if source_path == target_path then
		local content, r_err = cb.read_file(target_path)
		if not content then
			return {
				ok = false,
				source_label = source_label,
				target_label = target_label,
				err = "无法读取源笔记 " .. target_path .. ": " .. tostring(r_err),
			}
		end

		local disk_source, src_find_err = task_writeback.find_task_in_content_by_id(content, sk, target_path)
		local disk_target, tgt_find_err = task_writeback.find_task_in_content_by_id(content, tk, target_path)
		local src_dup = (src_find_err == "duplicate_in_file")
		local tgt_dup = (tgt_find_err == "duplicate_in_file")
		if src_dup or tgt_dup then
			if src_dup then
				proj.duplicate_keys[sk] = true
			end
			if tgt_dup then
				proj.duplicate_keys[tk] = true
			end
			proj.has_sync_conflicts = true
			local dup_lbl = if src_dup then source_label else target_label
			return {
				ok = false,
				duplicate_blocked = true,
				source_label = source_label,
				target_label = target_label,
				err = string.format("源文件存在重复 %s，请先在看板点击「同步」解决冲突。", dup_lbl),
			}
		end
		if disk_source == nil or disk_target == nil then
			refresh_file_in_src_map(proj, target_path, content, cx, tag_filter, cb.exclude_tag_keys)
			local missing_lbl = if disk_source == nil then source_label else target_label
			return {
				ok = false,
				source_label = source_label,
				target_label = target_label,
				err = string.format("源笔记中已找不到 %s，已刷新最新内容。", missing_lbl),
			}
		end
		if disk_target.has_callout == true then
			return {
				ok = false,
				callout_blocked = true,
				source_label = source_label,
				target_label = target_label,
				err = "引用/Callout 任务不支持缩进正文，无法作为合并目标。",
			}
		end

		local target_lane, new_raw, merged_body = build_merged_target_payload(disk_source, disk_target, cb.today())
		local updated_content, _refreshed_target, dup_keys, rep_err = task_writeback.replace_and_remove_task_by_ids(
			content,
			tk,
			{ lane = target_lane, raw_text = new_raw, body = merged_body },
			sk,
			target_path
		)
		if next(dup_keys) ~= nil then
			for dk, _ in pairs(dup_keys) do
				proj.duplicate_keys[dk] = true
			end
			proj.has_sync_conflicts = true
			return {
				ok = false,
				duplicate_blocked = true,
				source_label = source_label,
				target_label = target_label,
				err = "源文件存在重复 Task ID，已拦截合并。",
			}
		end
		if updated_content == nil then
			return {
				ok = false,
				source_label = source_label,
				target_label = target_label,
				err = "合并写回失败：" .. tostring(rep_err),
			}
		end

		state.bump_epoch(proj)
		local ok_w, w_err = cb.write_file(target_path, updated_content)
		if not ok_w then
			return {
				ok = false,
				source_label = source_label,
				target_label = target_label,
				err = "写入源笔记失败 " .. target_path .. ": " .. tostring(w_err),
			}
		end

		refresh_file_in_src_map(proj, target_path, updated_content, cx, tag_filter, cb.exclude_tag_keys)
		return {
			ok = true,
			source_label = source_label,
			target_label = target_label,
			target_card = proj.src_map[tk],
		}
	end

	-- 情况 2：跨文件合并（双端只读预检 → 先改目标文件 B → 再删源文件 A）
	local target_content, tr_err = cb.read_file(target_path)
	if not target_content then
		return {
			ok = false,
			source_label = source_label,
			target_label = target_label,
			err = "无法读取目标源笔记 " .. target_path .. ": " .. tostring(tr_err),
		}
	end
	local source_content, sr_err = cb.read_file(source_path)
	if not source_content then
		return {
			ok = false,
			source_label = source_label,
			target_label = target_label,
			err = "无法读取源笔记 " .. source_path .. ": " .. tostring(sr_err),
		}
	end

	local disk_target, tgt_find_err = task_writeback.find_task_in_content_by_id(target_content, tk, target_path)
	local disk_source, src_find_err = task_writeback.find_task_in_content_by_id(source_content, sk, source_path)
	local tgt_dup = (tgt_find_err == "duplicate_in_file")
	local src_dup = (src_find_err == "duplicate_in_file")
	if src_dup or tgt_dup then
		if src_dup then
			proj.duplicate_keys[sk] = true
		end
		if tgt_dup then
			proj.duplicate_keys[tk] = true
		end
		proj.has_sync_conflicts = true
		local dup_lbl = if src_dup then source_label else target_label
		return {
			ok = false,
			duplicate_blocked = true,
			source_label = source_label,
			target_label = target_label,
			err = string.format("源文件存在重复 %s，请先在看板点击「同步」解决冲突。", dup_lbl),
		}
	end
	if disk_target == nil then
		refresh_file_in_src_map(proj, target_path, target_content, cx, tag_filter, cb.exclude_tag_keys)
		return {
			ok = false,
			source_label = source_label,
			target_label = target_label,
			err = string.format("目标源笔记中已找不到 %s，已刷新最新内容。", target_label),
		}
	end
	if disk_source == nil then
		refresh_file_in_src_map(proj, source_path, source_content, cx, tag_filter, cb.exclude_tag_keys)
		return {
			ok = false,
			source_label = source_label,
			target_label = target_label,
			err = string.format("源笔记中已找不到 %s，已刷新最新内容。", source_label),
		}
	end
	if disk_target.has_callout == true then
		return {
			ok = false,
			callout_blocked = true,
			source_label = source_label,
			target_label = target_label,
			err = "引用/Callout 任务不支持缩进正文，无法作为合并目标。",
		}
	end

	-- 第一步：写回目标文件 B
	local target_lane, new_raw, merged_body = build_merged_target_payload(disk_source, disk_target, cb.today())
	local updated_target, _applied_map, _refreshed_tasks, dup_keys = task_writeback.replace_tasks_by_ids(
		target_content,
		{ [tk] = { lane = target_lane, raw_text = new_raw, body = merged_body } },
		target_path,
		{ [tk] = true }
	)
	if next(dup_keys) ~= nil then
		for dk, _ in pairs(dup_keys) do
			proj.duplicate_keys[dk] = true
		end
		proj.has_sync_conflicts = true
		return {
			ok = false,
			duplicate_blocked = true,
			source_label = source_label,
			target_label = target_label,
			err = string.format("目标源文件存在重复 %s，已拦截合并。", target_label),
		}
	end
	if updated_target == nil then
		return {
			ok = false,
			source_label = source_label,
			target_label = target_label,
			err = "更新目标任务失败。",
		}
	end

	state.bump_epoch(proj)
	local ok_tw, tw_err = cb.write_file(target_path, updated_target)
	if not ok_tw then
		return {
			ok = false,
			source_label = source_label,
			target_label = target_label,
			err = "写入目标源笔记失败 " .. target_path .. ": " .. tostring(tw_err),
		}
	end
	refresh_file_in_src_map(proj, target_path, updated_target, nil, tag_filter, cb.exclude_tag_keys)

	-- 第二步：删除源文件 A（失败时保留 B 已合入内容并明确告警）
	local latest_source, lsr_err = cb.read_file(source_path)
	if not latest_source then
		notify_tasks_changed(proj, cx)
		return {
			ok = false,
			partial_delete_failed = true,
			source_label = source_label,
			target_label = target_label,
			target_card = proj.src_map[tk],
			err = string.format(
				"内容已并入 %s，但删除原任务 %s 失败（%s），请手动删除。",
				target_label,
				source_label,
				tostring(lsr_err)
			),
		}
	end

	local updated_source, rem_err = task_writeback.remove_task_by_id(latest_source, sk)
	if updated_source == nil then
		if type(rem_err) == "string" and rem_err:find("duplicate task ID", 1, true) ~= nil then
			proj.duplicate_keys[sk] = true
			proj.has_sync_conflicts = true
			notify_tasks_changed(proj, cx)
			return {
				ok = false,
				partial_delete_failed = true,
				duplicate_blocked = true,
				source_label = source_label,
				target_label = target_label,
				target_card = proj.src_map[tk],
				err = string.format(
					"内容已并入 %s，但删除原任务 %s 失败（源文件存在重复 ID），请手动删除。",
					target_label,
					source_label
				),
			}
		end
		-- 源文件里 A 已被外部移除，清理内存残留视为成功
		refresh_file_in_src_map(proj, source_path, latest_source, cx, tag_filter, cb.exclude_tag_keys)
		return {
			ok = true,
			source_label = source_label,
			target_label = target_label,
			target_card = proj.src_map[tk],
		}
	end

	state.bump_epoch(proj)
	local ok_sw, sw_err = cb.write_file(source_path, updated_source)
	if not ok_sw then
		notify_tasks_changed(proj, cx)
		return {
			ok = false,
			partial_delete_failed = true,
			source_label = source_label,
			target_label = target_label,
			target_card = proj.src_map[tk],
			err = string.format(
				"内容已并入 %s，但删除原任务 %s 失败（%s），请手动删除。",
				target_label,
				source_label,
				tostring(sw_err)
			),
		}
	end

	refresh_file_in_src_map(proj, source_path, updated_source, cx, tag_filter, cb.exclude_tag_keys)
	return {
		ok = true,
		source_label = source_label,
		target_label = target_label,
		target_card = proj.src_map[tk],
	}
end


-- 收集当前项目可被指定目录 Agent Pane 关联的未完成非 Callout 候选任务（纯内存遍历 `proj.src_map` 并按 `task_properties.compare_cards` 排序）
function source_sync.list_linkable_tasks(
	proj: state.ProjectState,
	base_cwd: string?
): { LinkableTaskSummary }
	local out: { LinkableTaskSummary } = {}
	local has_tag_sessions = proj.cfg.tag_sessions ~= nil and next(proj.cfg.tag_sessions) ~= nil
	local norm_base: string? = nil
	if type(base_cwd) == "string" and text.trim(base_cwd) ~= "" then
		norm_base = path_util.strip_macos_private_prefix(path_util.normalize(base_cwd))
	end

	for id_key, st in pairs(proj.src_map) do
		if st.lane ~= nil and st.lane ~= "Done" and st.has_callout ~= true then
			local allowed = true
			if has_tag_sessions then
				local ts_res = config.resolve_card_tag_session(proj.cfg, st.tags)
				if ts_res.status == "conflict" or ts_res.status == "invalid" then
					allowed = false
				elseif ts_res.status == "match" then
					local target_cwd = if ts_res.target ~= nil and type(ts_res.target.cwd) == "string"
						then path_util.strip_macos_private_prefix(path_util.normalize(ts_res.target.cwd))
						else nil
					if norm_base == nil or target_cwd == nil or not path_util.paths_equal(target_cwd, norm_base) then
						allowed = false
					end
				end
			end
			if allowed then
				local session_count = if st.body ~= "" then #task_body.extract_session_links(st.body) else 0
				local tags_copy: { string } = {}
				for _, t in ipairs(st.tags or {}) do
					table.insert(tags_copy, t)
				end
				table.insert(out, {
					id_key = id_key,
					id = st.id or id_key:upper(),
					lane = st.lane,
					clean_title = st.clean_title,
					priority = st.priority,
					due = st.due,
					scheduled = st.scheduled,
					start_date = st.start_date,
					created = st.created,
					tags = tags_copy,
					session_count = session_count,
				})
			end
		end
	end

	table.sort(out, task_properties.compare_cards)
	return out
end

-- 收集当前项目全部已绑定的 Agent Session ID（纯内存遍历 `proj.src_map`，零读盘）
function source_sync.collect_linked_session_ids(
	proj: state.ProjectState,
	extra_links: { { session_id: string } }?,
	exclude_id_key: string?
): ({ [string]: boolean }, { [string]: string })
	local linked: { [string]: boolean } = {}
	local owners: { [string]: string } = {}
	local exclude_lower = if type(exclude_id_key) == "string" and exclude_id_key ~= ""
		then exclude_id_key:lower()
		else nil

	local keys: { string } = {}
	for k, _ in pairs(proj.src_map) do
		table.insert(keys, k)
	end
	table.sort(keys)

	for _, id_key in ipairs(keys) do
		if exclude_lower == nil or id_key ~= exclude_lower then
			local st = proj.src_map[id_key]
			if st.body ~= "" then
				local owner = st.id or id_key:upper()
				for _, link in ipairs(task_body.extract_session_links(st.body)) do
					local sid_k = link.session_id:lower()
					linked[sid_k] = true
					if owners[sid_k] == nil then
						owners[sid_k] = owner
					end
				end
			end
		end
	end

	if extra_links ~= nil then
		for _, item in ipairs(extra_links) do
			if type(item.session_id) == "string" and item.session_id ~= "" then
				linked[item.session_id:lower()] = true
			end
		end
	end

	return linked, owners
end

-- ============================================================================
-- 显式完成任务单次原子收口（统一编排 `🔁` 受控续建 + `🏁 keep/delete` + 末分支 `🌿` 剥离）
-- ============================================================================

function source_sync.complete_card(
	proj: state.ProjectState,
	raw_id_key: string,
	opts: CompleteCardOptions?,
	cx: WindowCx?,
	custom_cb: SourceSyncCallbacks?
): CompleteCardResult
	local nk = raw_id_key:lower()
	if nk == "" then
		return { ok = false, err = "缺少 Task ID。" }
	end
	local cur = proj.src_map[nk]
	local task_label = if cur and cur.id then cur.id else nk:upper()
	local card_title = if cur then cur.clean_title else ""

	if proj.duplicate_keys[nk] == true then
		return {
			ok = false,
			duplicate_blocked = true,
			task_label = task_label,
			err = string.format("请先在看板点击「同步」解决 %s 的重复冲突。", task_label),
		}
	end
	if cur == nil or cur.path == "" then
		return {
			ok = false,
			not_found = true,
			task_label = task_label,
			card_title = card_title,
			err = string.format("未找到任务 '%s'。", task_label),
		}
	end

	local cb = custom_cb or source_sync.make_default_callbacks(proj, cx)
	local content, r_err = cb.read_file(cur.path)
	if not content then
		return {
			ok = false,
			task_label = task_label,
			err = "无法读取源笔记 " .. cur.path .. ": " .. tostring(r_err),
		}
	end

	local disk_task, find_err = task_writeback.find_task_in_content_by_id(content, nk, cur.path)
	if find_err == "duplicate_in_file" then
		proj.duplicate_keys[nk] = true
		proj.has_sync_conflicts = true
		return {
			ok = false,
			duplicate_blocked = true,
			task_label = task_label,
			err = string.format("源文件存在重复 %s，请先在看板点击「同步」解决冲突。", task_label),
		}
	end
	if disk_task == nil then
		proj.src_map[nk] = nil
		notify_tasks_changed(proj, cx)
		return {
			ok = false,
			not_found = true,
			task_label = task_label,
			card_title = card_title,
			err = string.format("源笔记中未找到任务 '%s'。", task_label),
		}
	end

	local resolved_label = disk_task.id or task_label
	local resolved_title = if disk_task.clean_title ~= "" then disk_task.clean_title else card_title

	-- R-12: 禁止复活非泳道或归档任务（`[-]` / `[>]` / `[archived:: true]`）
	if disk_task.lane == nil then
		refresh_file_in_src_map(
			proj,
			cur.path,
			content,
			cx,
			cb.default_tag_key or cb.default_tag,
			cb.exclude_tag_keys
		)
		return {
			ok = false,
			not_found = false,
			task_label = resolved_label,
			card_title = resolved_title,
			err = string.format("任务 '%s' 已归档或非活跃看板状态，无法完成。", resolved_label),
		}
	end

	local remove_branch = if opts ~= nil and type(opts.worktree_branch_remove) == "string" and opts.worktree_branch_remove ~= ""
		then opts.worktree_branch_remove
		else nil

	-- R-15: 已处于 Done 时幂等收口，跳过 `🔁` 续建与 `🏁 delete`；若仍含待剥离 `🌿` 分支则仅剥离该分支。
	if disk_task.lane == "Done" then
		if remove_branch == nil then
			return {
				ok = true,
				deleted = false,
				not_found = false,
				task_label = resolved_label,
				card_title = resolved_title,
				completed_card = disk_task,
			}
		end
		local stripped_body, branch_changed = task_body.remove_worktree_branch_from_body(disk_task.body, remove_branch)
		if not branch_changed then
			return {
				ok = true,
				deleted = false,
				not_found = false,
				task_label = resolved_label,
				card_title = resolved_title,
				completed_card = disk_task,
			}
		end
		local updated_done, rep_done_err =
			task_writeback.replace_task_by_id(content, nk, "Done", disk_task.raw_text, stripped_body)
		if updated_done == nil then
			if type(rep_done_err) == "string" and rep_done_err:find("duplicate task ID", 1, true) ~= nil then
				proj.duplicate_keys[nk] = true
				proj.has_sync_conflicts = true
				return {
					ok = false,
					duplicate_blocked = true,
					task_label = resolved_label,
					err = string.format("源文件存在重复 %s，请先在看板点击「同步」解决冲突。", resolved_label),
				}
			end
			return {
				ok = false,
				task_label = resolved_label,
				err = tostring(rep_done_err or "更新源笔记失败"),
			}
		end
		state.bump_epoch(proj)
		local ok_dw, dw_err = cb.write_file(cur.path, updated_done)
		if not ok_dw then
			return {
				ok = false,
				task_label = resolved_label,
				err = "写入源笔记失败 " .. cur.path .. ": " .. tostring(dw_err),
			}
		end
		refresh_file_in_src_map(
			proj,
			cur.path,
			updated_done,
			cx,
			cb.default_tag_key or cb.default_tag,
			cb.exclude_tag_keys
		)
		return {
			ok = true,
			deleted = false,
			not_found = false,
			task_label = resolved_label,
			card_title = resolved_title,
			completed_card = proj.src_map[nk],
		}
	end

	local today = cb.today()
	local on_comp = task_properties.normalize_on_completion(disk_task.on_completion)
	local rec_plan = task_recurrence.plan_next_occurrence(disk_task, today)
	local rec_warning = rec_plan.warning

	local next_entry: task_writeback.SourceTaskReplacement? = nil
	local next_id_key: string? = nil
	if rec_plan.status == "ready" then
		local used_keys: { [string]: boolean } = { [nk] = true }
		for k, _ in pairs(proj.src_map) do
			used_keys[k:lower()] = true
		end
		for _, et in ipairs(task_writeback.parse_source_tasks(content, cur.path, nil, nil)) do
			if et.id_status == "valid" and et.id_key ~= nil then
				used_keys[et.id_key:lower()] = true
			end
		end
		local allocate_id = id_allocator.make_allocator(used_keys, cb.read_next_id, cb.write_next_id)
		local new_id, new_key, alloc_err = allocate_id()
		if new_id == nil or new_key == nil then
			return {
				ok = false,
				task_label = resolved_label,
				err = tostring(alloc_err or "分配下期 Task ID 失败"),
			}
		end
		next_id_key = new_key
		next_entry = task_recurrence.build_next_occurrence(disk_task, rec_plan, today, new_id)
	end

	local entries: { task_writeback.SourceTaskReplacement } = {}
	if next_entry ~= nil then
		table.insert(entries, next_entry)
	end
	if on_comp == "keep" then
		local created_val = task_properties.parse_created_from_text(disk_task.raw_text) or disk_task.created
		local done_raw = task_sanitize.sanitize_task_line(disk_task.raw_text, {
			lane = "Done",
			created = created_val,
			today = today,
			id = resolved_label,
		})
		local done_body = disk_task.body
		if remove_branch ~= nil then
			done_body = task_body.remove_worktree_branch_from_body(done_body, remove_branch)
		end
		table.insert(entries, {
			lane = "Done",
			raw_text = done_raw,
			body = done_body,
		})
	end

	local updated_content, rep_err = task_writeback.replace_task_by_id_with_entries(content, nk, entries)
	if updated_content == nil then
		if type(rep_err) == "string" and rep_err:find("duplicate task ID", 1, true) ~= nil then
			proj.duplicate_keys[nk] = true
			proj.has_sync_conflicts = true
			return {
				ok = false,
				duplicate_blocked = true,
				task_label = resolved_label,
				err = string.format("源文件存在重复 %s，请先在看板点击「同步」解决冲突。", resolved_label),
			}
		end
		return {
			ok = false,
			task_label = resolved_label,
			err = tostring(rep_err or "更新源笔记失败"),
		}
	end

	state.bump_epoch(proj)
	local ok_w, w_err = cb.write_file(cur.path, updated_content)
	if not ok_w then
		return {
			ok = false,
			task_label = resolved_label,
			err = "写入源笔记失败 " .. cur.path .. ": " .. tostring(w_err),
		}
	end

	refresh_file_in_src_map(
		proj,
		cur.path,
		updated_content,
		cx,
		cb.default_tag_key or cb.default_tag,
		cb.exclude_tag_keys
	)

	return {
		ok = true,
		deleted = (on_comp == "delete"),
		not_found = false,
		task_label = resolved_label,
		card_title = resolved_title,
		completed_card = if on_comp == "keep" then proj.src_map[nk] else nil,
		next_card = if next_id_key ~= nil then proj.src_map[next_id_key] else nil,
		recurrence_warning = rec_warning,
	}
end

-- ============================================================================
-- R-05: 共享 SM05 无标题 Agent Session 链接标题自愈（供 `orchestrator` 与 `sync_host` 共用）
-- ============================================================================

local heal_miss_until_ms: { [string]: number } = {}

local function heal_miss_key(pid: string, session_id: string, worktree_branch: string?): string
	return pid .. "\0" .. session_id:lower() .. "\0" .. (worktree_branch or "")
end

function source_sync.clear_heal_miss_cooldown(pid: string?, session_id: string?, worktree_branch: string?)
	if pid == nil then
		table.clear(heal_miss_until_ms)
		return
	end
	if session_id ~= nil then
		heal_miss_until_ms[heal_miss_key(pid, session_id, worktree_branch)] = nil
		return
	end
	local prefix = pid .. "\0"
	for k, _ in pairs(heal_miss_until_ms) do
		if text.starts_with(k, prefix) then
			heal_miss_until_ms[k] = nil
		end
	end
end

function source_sync.heal_untitled_links_for_project(proj: state.ProjectState, opts: HealUntitledLinksOpts)
	local use_miss_cooldown = (opts.use_miss_cooldown ~= false)
	local now_ms = if use_miss_cooldown then opts.now_ms() else 0

	local keys: { string } = {}
	for k, st in pairs(proj.src_map) do
		if st.body ~= "" then
			table.insert(keys, k)
		end
	end
	table.sort(keys)

	type PendingHealItem = {
		id_key: string,
		session_id: string,
		worktree_branch: string?,
	}
	local pending: { PendingHealItem } = {}
	local requests: { { session_id: string, worktree_branch: string? } } = {}
	for _, id_key in ipairs(keys) do
		local st = proj.src_map[id_key]
		for _, link in ipairs(task_body.extract_session_links(st.body)) do
			if link.title == "" then
				local key = heal_miss_key(proj.cfg.pid, link.session_id, link.worktree_branch)
				local until_ms = if use_miss_cooldown then heal_miss_until_ms[key] else nil
				if until_ms == nil or now_ms >= until_ms then
					table.insert(pending, {
						id_key = id_key,
						session_id = link.session_id,
						worktree_branch = link.worktree_branch,
					})
					table.insert(requests, {
						session_id = link.session_id,
						worktree_branch = link.worktree_branch,
					})
				end
			end
		end
	end
	if #pending == 0 then
		return
	end

	local resolved = opts.resolve_jsonl_paths_batch(
		proj.cfg.agent_cwd,
		opts.home,
		requests,
		opts.fs_list,
		opts.known_worktrees
	)

	type ResolvedHealTarget = {
		id_key: string,
		session_id: string,
		orig_worktree_branch: string?,
		worktree_branch: string?,
		jsonl_path: string,
	}
	local targets: { ResolvedHealTarget } = {}
	local jsonl_paths: { string } = {}
	local path_seen: { [string]: boolean } = {}

	for idx, item in ipairs(pending) do
		local r = resolved[idx]
		if r ~= nil and type(r.path) == "string" and r.path ~= "" then
			local resolved_path = r.path
			table.insert(targets, {
				id_key = item.id_key,
				session_id = item.session_id,
				orig_worktree_branch = item.worktree_branch,
				worktree_branch = item.worktree_branch or r.worktree_branch,
				jsonl_path = resolved_path,
			})
			if not path_seen[resolved_path] then
				path_seen[resolved_path] = true
				table.insert(jsonl_paths, resolved_path)
			end
		elseif use_miss_cooldown then
			heal_miss_until_ms[heal_miss_key(proj.cfg.pid, item.session_id, item.worktree_branch)] =
				now_ms + const.HEAL_RETRY_COOLDOWN_MS
		end
	end
	if #targets == 0 then
		return
	end

	opts.read_first_line_titles_batch(
		jsonl_paths,
		opts.process_run,
		opts.fs_read,
		opts.json_decode,
		opts.cx,
		function(titles_by_path: { [string]: string }, done_cx: any?)
			local done_now = if use_miss_cooldown then opts.now_ms() else 0
			local updates: { { id_key: string, session_id: string, title: string, worktree_branch: string? } } = {}
			for _, target in ipairs(targets) do
				local raw_title = titles_by_path[target.jsonl_path]
				local trimmed_title = if type(raw_title) == "string" then text.trim(raw_title) else ""
				if trimmed_title ~= "" then
					if use_miss_cooldown then
						heal_miss_until_ms[heal_miss_key(proj.cfg.pid, target.session_id, target.orig_worktree_branch)] = nil
						heal_miss_until_ms[heal_miss_key(proj.cfg.pid, target.session_id, target.worktree_branch)] = nil
					end
					table.insert(updates, {
						id_key = target.id_key,
						session_id = target.session_id,
						title = trimmed_title,
						worktree_branch = target.worktree_branch,
					})
				elseif use_miss_cooldown then
					heal_miss_until_ms[heal_miss_key(proj.cfg.pid, target.session_id, target.orig_worktree_branch)] =
						done_now + const.HEAL_RETRY_COOLDOWN_MS
				end
			end
			if #updates > 0 then
				opts.apply_updates(updates, done_cx)
			end
		end
	)
end

-- ============================================================================
-- 子模块委托门面（`clean_done` 与 `conflicts`）
-- ============================================================================

function source_sync.plan_clean_done_tasks(
	proj: state.ProjectState,
	is_session_live: ((string) -> boolean)?,
	cutoff_date_override: string?,
	custom_cb: SourceSyncCallbacks?
): (CleanDonePlan?, string?)
	local cb = custom_cb or source_sync.make_default_callbacks(proj, nil)
	return source_clean_done.plan_clean_done_tasks(proj, is_session_live, cutoff_date_override, {
		read_file = cb.read_file,
		write_file = cb.write_file,
		today = cb.today,
		timer = cb.timer,
		now_ms = cb.now_ms,
		on_tasks_changed = notify_tasks_changed,
	})
end

function source_sync.execute_clean_done_tasks_async(
	proj: state.ProjectState,
	plan: CleanDonePlan,
	initial_cx: WindowCx?,
	on_done: (res: CleanDoneResult, cx: WindowCx?) -> (),
	custom_cb: SourceSyncCallbacks?,
	live_checker_factory: ((cx: WindowCx?) -> (string) -> boolean)?,
	timer_override: ((ms: number, fn: (WindowCx?) -> ()) -> ())?,
	now_override: (() -> number)?
)
	local cb = custom_cb or source_sync.make_default_callbacks(proj, initial_cx)
	source_clean_done.execute_clean_done_tasks_async(proj, plan, initial_cx, on_done, {
		read_file = cb.read_file,
		write_file = cb.write_file,
		today = cb.today,
		timer = cb.timer,
		now_ms = cb.now_ms,
		on_tasks_changed = notify_tasks_changed,
	}, live_checker_factory, timer_override, now_override)
end

function source_sync.resolve_duplicate_conflicts_async(
	proj: state.ProjectState,
	conflicts: { DuplicateConflict },
	initial_cx: WindowCx?,
	on_done: (res: ConflictResolutionResult, cx: WindowCx?) -> (),
	custom_cb: SourceSyncCallbacks?,
	timer_override: ((ms: number, fn: (WindowCx?) -> ()) -> ())?,
	now_override: (() -> number)?
)
	local cb = custom_cb or source_sync.make_default_callbacks(proj, initial_cx)
	source_conflicts.resolve_duplicate_conflicts_async(proj, conflicts, initial_cx, on_done, {
		read_file = cb.read_file,
		write_file = cb.write_file,
		read_next_id = cb.read_next_id,
		write_next_id = cb.write_next_id,
		timer = cb.timer,
		now_ms = cb.now_ms,
		on_tasks_changed = notify_tasks_changed,
	}, timer_override, now_override)
end

return source_sync
