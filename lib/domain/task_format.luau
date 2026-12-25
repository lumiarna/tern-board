--!strict
-- Layer 2 门面模块：聚合导出 task_body / task_properties / task_sanitize / task_writeback，保持全部历史接口与类型 100% 兼容。

local const = require("./const")
local task_body = require("./task_body")
local task_properties = require("./task_properties")
local task_recurrence = require("./task_recurrence")
local task_sanitize = require("./task_sanitize")
local task_writeback = require("./task_writeback")

local task_format = {}

-- 类型再导出
export type SplitFile = task_writeback.SplitFile
export type TaskProperties = task_properties.TaskProperties
export type SourceTask = task_writeback.SourceTask
export type SessionLink = task_body.SessionLink
export type BodyMetadataModel = task_body.BodyMetadataModel
export type BodyEvent = task_body.BodyEvent
export type NewSourceTaskEntry = task_writeback.NewSourceTaskEntry
export type SourceTaskReplacement = task_writeback.SourceTaskReplacement
export type IdAssignment = task_writeback.IdAssignment
export type SanitizePatch = task_sanitize.SanitizePatch
export type SourceTaskLineEdit = task_writeback.SourceTaskLineEdit
export type ParsedRecurrenceRule = task_recurrence.ParsedRecurrenceRule
export type RecurrencePresetOption = task_recurrence.RecurrencePresetOption
export type RecurrencePlan = task_recurrence.RecurrencePlan

-- 泳道基础校验
function task_format.is_valid_lane(name: string): boolean
	return const.VALID_LANES[name] == true
end

export type SortableCard = {
	completed: string?,
	due: string?,
	priority: string?,
	scheduled: string?,
	start_date: string?,
	created: string?,
	id_key: string?,
}

local PRIORITY_RANK: { [string]: number } = {
	["1"] = 1,
	["2"] = 2,
	["3"] = 3,
	["4"] = 4,
	["5"] = 5,
}

local function priority_rank(p: string?): number
	if p ~= nil then
		return PRIORITY_RANK[p] or 3.5
	end
	return 3.5
end

local function compare_optional_string(a: string?, b: string?, ascending: boolean, nil_first: boolean): boolean?
	if a ~= nil and b ~= nil then
		if a ~= b then
			return if ascending then a < b else a > b
		end
		return nil
	end
	if a == nil and b == nil then
		return nil
	end
	if a == nil then
		return nil_first
	end
	return not nil_first
end

local function compare_id_key_desc(a: string?, b: string?): boolean?
	if a == nil or b == nil then
		return compare_optional_string(a, b, false, false)
	end
	if a == b then
		return nil
	end
	local a_num = if a:match("^%d+$") then tonumber(a) else nil
	local b_num = if b:match("^%d+$") then tonumber(b) else nil
	if a_num ~= nil and b_num ~= nil then
		if a_num ~= b_num then
			return a_num > b_num
		end
		return a > b
	end
	if a_num ~= nil then
		return true
	end
	if b_num ~= nil then
		return false
	end
	return a > b
end

-- 看板卡片统一的确定性排序规则：
-- 1. completed（✅）降序  2. due（📅）升序  3. priority 升序（无优先级按 3.5 计）
-- 4. scheduled（⏳）升序（无值优先）  5. start_date（🛫）升序（无值优先）
-- 6. created（➕）降序  7. id_key 降序（纯数字按数值降序且优先于非纯数字，非纯数字按字符串降序）
function task_format.compare_cards<T>(a: T, b: T): boolean
	local ca = (a :: any) :: SortableCard
	local cb = (b :: any) :: SortableCard

	local completed_cmp = compare_optional_string(ca.completed, cb.completed, false, false)
	if completed_cmp ~= nil then
		return completed_cmp
	end
	local due_cmp = compare_optional_string(ca.due, cb.due, true, false)
	if due_cmp ~= nil then
		return due_cmp
	end
	local pa = priority_rank(ca.priority)
	local pb = priority_rank(cb.priority)
	if pa ~= pb then
		return pa < pb
	end
	local scheduled_cmp = compare_optional_string(ca.scheduled, cb.scheduled, true, true)
	if scheduled_cmp ~= nil then
		return scheduled_cmp
	end
	local start_cmp = compare_optional_string(ca.start_date, cb.start_date, true, true)
	if start_cmp ~= nil then
		return start_cmp
	end
	local created_cmp = compare_optional_string(ca.created, cb.created, false, false)
	if created_cmp ~= nil then
		return created_cmp
	end
	local id_cmp = compare_id_key_desc(ca.id_key, cb.id_key)
	if id_cmp ~= nil then
		return id_cmp
	end
	return false
end

-- 文件拆分、任务行解析、内联改写与源文件写回（task_writeback）
task_format.split_file = task_writeback.split_file
task_format.parse_task_line = task_writeback.parse_task_line
task_format.extract_body = task_writeback.extract_body
task_format.parse_source_tasks = task_writeback.parse_source_tasks
task_format.append_ids_to_source_content = task_writeback.append_ids_to_source_content
task_format.find_task_in_content_by_id = task_writeback.find_task_in_content_by_id
task_format.replace_task_by_id = task_writeback.replace_task_by_id
task_format.replace_task_by_id_with_entries = task_writeback.replace_task_by_id_with_entries
task_format.replace_tasks_by_ids = task_writeback.replace_tasks_by_ids
task_format.replace_and_remove_task_by_ids = task_writeback.replace_and_remove_task_by_ids
task_format.remove_task_by_id = task_writeback.remove_task_by_id
task_format.remove_tasks_by_ids = task_writeback.remove_tasks_by_ids
task_format.apply_source_task_line_edits = task_writeback.apply_source_task_line_edits
task_format.prepend_tasks_to_file = task_writeback.prepend_tasks_to_file

-- 内联属性改写与保序追加（task_sanitize）
task_format.strip_id_from_raw_text = task_sanitize.strip_id_from_raw_text
task_format.sanitize_task_line = task_sanitize.sanitize_task_line

-- 13 项标准 Emoji 属性与标签提取（task_properties）
task_format.extract_tags = task_properties.extract_tags
task_format.parse_id_from_text = task_properties.parse_id_from_text
task_format.parse_created_from_text = task_properties.parse_created_from_text
task_format.parse_done_date_from_text = task_properties.parse_done_date_from_text
task_format.parse_properties = task_properties.parse_properties
task_format.clean_title = task_properties.clean_title
task_format.validate_model_spec = task_properties.validate_model_spec
task_format.normalize_on_completion = task_properties.normalize_on_completion
task_format.normalize_auto_start_time = task_properties.normalize_auto_start_time

-- 受控 `when done` 周期重复规划与下期克隆（task_recurrence）
task_format.RECURRENCE_PRESET_OPTIONS = task_recurrence.PRESET_OPTIONS
task_format.canonicalize_recurrence_rule = task_recurrence.canonicalize_rule
task_format.format_recurrence_short = task_recurrence.format_short_label
task_format.plan_next_recurrence = task_recurrence.plan_next_occurrence
task_format.build_next_recurrence = task_recurrence.build_next_occurrence

-- SM01 正文内联元数据状态机与合并工具（task_body）
task_format.split_body = task_body.split_body
task_format.normalize_notes = task_body.normalize_notes
task_format.parse_session_link_line = task_body.parse_session_link_line
task_format.extract_session_links = task_body.extract_session_links
task_format.is_standalone_branch_line = task_body.is_standalone_branch_line
task_format.append_session_missing_note = task_body.append_session_missing_note
task_format.append_or_update_session_link = task_body.append_or_update_session_link
task_format.replace_session_link_id = task_body.replace_session_link_id
task_format.remove_session_link_from_body = task_body.remove_session_link_from_body
task_format.extract_worktree_branches = task_body.extract_worktree_branches
task_format.extract_links_and_branches = task_body.extract_links_and_branches
task_format.append_worktree_branch_to_body = task_body.append_worktree_branch_to_body
task_format.remove_worktree_branch_from_body = task_body.remove_worktree_branch_from_body
task_format.parse_body_metadata = task_body.parse_body_metadata
task_format.render_body_metadata = task_body.render_body_metadata
task_format.merge_missing_session_links = task_body.merge_missing_session_links
task_format.merge_missing_worktree_branches = task_body.merge_missing_worktree_branches
task_format.compose_agent_prompt = task_body.compose_agent_prompt

return task_format
