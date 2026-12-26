--!strict
-- Layer 2 (COLA domain): 外部源笔记重复冲突检测（source_duplicate / session_duplicate / content_duplicate）
-- 与确定性主项排序，纯计算逻辑无文件 I/O。

local const = require("./const")
local path_util = require("./path_util")
local task_body = require("./task_body")
local task_sanitize = require("./task_sanitize")
local task_writeback = require("./task_writeback")
local text = require("./text")

local reconcile_duplicates = {}

export type DuplicateConflictAction =
	"reassign_id"
	| "merge_delete"
	| "merge_append_delete"
	| "strip_session_link"

export type DuplicateConflictKind =
	"source_duplicate"
	| "session_duplicate"
	| "content_duplicate"

export type DuplicateConflictEntry = {
	id_key: string,
	id: string,
	path: string,
	source_path: string,
	winner_path: string?,
	line: number,
	expected_line: string?,
	lane: string?,
	clean_title: string,
	raw_text: string,
	body: string,
	action: DuplicateConflictAction,
	session_id: string?,
}

export type DuplicateConflict = {
	id_key: string,
	id: string,
	kind: DuplicateConflictKind,
	session_id: string?,
	primary_path: string,
	primary_source_path: string,
	primary_line: number,
	primary_expected_line: string?,
	primary_title: string,
	primary_lane: string?,
	primary_raw_text: string,
	primary_body: string,
	entries: { DuplicateConflictEntry },
}

export type PrimaryCandidate = {
	id_key: string,
	id: string?,
	path: string,
	source_path: string?,
	line: number,
	lane: string?,
	raw_text: string,
	clean_title: string,
}

type ActiveTaskItem = {
	id_key: string,
	id: string,
	src: task_writeback.SourceTask,
	path: string,
	source_path: string,
	line: number,
	expected_line: string?,
	lane: string,
	clean_title: string,
	raw_text: string,
	body: string,
}

local LANE_PRIORITY: { [string]: number } = {
	Done = 5,
	Review = 4,
	Doing = 3,
	Ready = 2,
	Backlog = 1,
}

-- ============================================================================
-- 正文与主项排名纯函数
-- ============================================================================

-- 仅剥离可由 `merge_duplicate_body_into_primary` 合并的 `💬` / 独立 `🌿` 行，保留 `⚠️` 缺失会话警告。
function reconcile_duplicates.strip_body_meta_lines(body: string): string
	if body == "" then
		return ""
	end
	local has_chat = string.find(body, const.CHAT_EMOJI, 1, true) ~= nil
	local has_branch = string.find(body, const.BRANCH_EMOJI, 1, true) ~= nil
	if
		not has_chat
		and not has_branch
		and string.find(body, "\n", 1, true) == nil
		and string.find(body, "\r", 1, true) == nil
	then
		return text.trim(body)
	end
	local out: { string } = {}
	for _, line in ipairs(text.split_lines(body)) do
		local trimmed = text.trim(line)
		if trimmed ~= "" then
			local is_meta = false
			if has_chat and string.find(trimmed, const.CHAT_EMOJI, 1, true) ~= nil then
				if task_body.parse_session_link_line(trimmed) ~= nil then
					is_meta = true
				end
			end
			if not is_meta and has_branch and string.find(trimmed, const.BRANCH_EMOJI, 1, true) ~= nil then
				if task_body.is_standalone_branch_line(trimmed) then
					is_meta = true
				end
			end
			if not is_meta then
				table.insert(out, trimmed)
			end
		end
	end
	return table.concat(out, "\n")
end

function reconcile_duplicates.parse_numeric_id(id: string?): number
	if not id or id == "" then
		return math.huge
	end
	local digits = id:match("(%d+)$")
	if digits then
		local n = tonumber(digits)
		if n then
			return n
		end
	end
	return math.huge
end

function reconcile_duplicates.is_same_normalized_path(a: string?, b: string?): boolean
	if not a or a == "" or not b or b == "" then
		return false
	end
	return path_util.normalize(a) == path_util.normalize(b)
end

local function is_same_file_and_line(path_a: string?, line_a: number, path_b: string?, line_b: number): boolean
	return line_a == line_b and reconcile_duplicates.is_same_normalized_path(path_a, path_b)
end

-- 确定性主项排名：
-- 1. 非 inbox 源文件 > inbox 源文件
-- 2. 更靠后的泳道进度（Done > Review > Doing > Ready > Backlog）
-- 3. 更早的数字 ID（例如 210 < 272 或 A210 < A272）
-- 4. 按 (path, line) 升序
function reconcile_duplicates.is_better_primary_candidate(
	a: PrimaryCandidate,
	b: PrimaryCandidate,
	inbox_path: string?
): boolean
	local function source_rank(c: PrimaryCandidate): number
		if not c.source_path or c.source_path == "" then
			return 0
		end
		if reconcile_duplicates.is_same_normalized_path(c.source_path, inbox_path) then
			return 1
		end
		return 2
	end
	local sr_a, sr_b = source_rank(a), source_rank(b)
	if sr_a ~= sr_b then
		return sr_a > sr_b
	end

	local lr_a = if a.lane then (LANE_PRIORITY[a.lane] or 0) else 0
	local lr_b = if b.lane then (LANE_PRIORITY[b.lane] or 0) else 0
	if lr_a ~= lr_b then
		return lr_a > lr_b
	end

	local id_a = reconcile_duplicates.parse_numeric_id(a.id)
	local id_b = reconcile_duplicates.parse_numeric_id(b.id)
	if id_a ~= id_b then
		return id_a < id_b
	end

	if a.path ~= b.path then
		return a.path < b.path
	end
	return a.line < b.line
end

function reconcile_duplicates.is_plain_body_compatible_for_merge_delete(
	primary_body: string,
	candidate_body: string
): boolean
	if primary_body == candidate_body then
		return true
	end
	local cand_plain = reconcile_duplicates.strip_body_meta_lines(candidate_body)
	if cand_plain == "" then
		return true
	end
	return cand_plain == reconcile_duplicates.strip_body_meta_lines(primary_body)
end

local function append_distinct_plain_body_lines(base_body: string, from_body: string): string
	local existing_plain = reconcile_duplicates.strip_body_meta_lines(base_body)
	local existing_set: { [string]: boolean } = {}
	for _, line in ipairs(task_body.split_body(existing_plain)) do
		if line ~= "" then
			existing_set[line] = true
		end
	end
	local extra_lines: { string } = {}
	for _, line in ipairs(task_body.split_body(reconcile_duplicates.strip_body_meta_lines(from_body))) do
		if line ~= "" and not existing_set[line] then
			existing_set[line] = true
			table.insert(extra_lines, line)
		end
	end
	if #extra_lines == 0 then
		return base_body
	end
	if base_body == "" then
		return table.concat(extra_lines, "\n")
	end
	return base_body .. "\n" .. table.concat(extra_lines, "\n")
end

function reconcile_duplicates.merge_duplicate_body_into_primary(
	primary_body: string,
	dup_body: string,
	append_plain: boolean
): string
	local merged = task_body.merge_missing_session_links(primary_body, dup_body)
	merged = task_body.merge_missing_worktree_branches(merged, dup_body)
	if append_plain then
		merged = append_distinct_plain_body_lines(merged, dup_body)
	end
	return merged
end

function reconcile_duplicates.is_source_task_exact_duplicate(
	primary: task_writeback.SourceTask,
	candidate: task_writeback.SourceTask
): boolean
	if
		task_sanitize.strip_id_from_raw_text(primary.raw_text)
		~= task_sanitize.strip_id_from_raw_text(candidate.raw_text)
	then
		return false
	end
	return reconcile_duplicates.is_plain_body_compatible_for_merge_delete(primary.body, candidate.body)
end

local function source_task_to_candidate(id_key: string, st: task_writeback.SourceTask): PrimaryCandidate
	return {
		id_key = id_key,
		id = st.id,
		path = st.path,
		source_path = st.path,
		line = st.line,
		lane = st.lane,
		raw_text = st.raw_text,
		clean_title = st.clean_title,
	}
end

-- Class 1: 源文件重复 ID（同文件或跨文件）
local function detect_source_duplicate_conflicts(
	src_duplicates: { [string]: boolean },
	src_tasks_by_key_all: { [string]: { task_writeback.SourceTask } },
	inbox_path: string?,
	claimed_keys: { [string]: boolean },
	conflicts: { DuplicateConflict }
)
	local dup_src_keys: { string } = {}
	for k, _ in pairs(src_duplicates) do
		claimed_keys[k] = true
		table.insert(dup_src_keys, k)
	end
	table.sort(dup_src_keys)

	for _, k in ipairs(dup_src_keys) do
		local tasks = src_tasks_by_key_all[k]
		if tasks and #tasks >= 2 then
			local sorted_tasks: { task_writeback.SourceTask } = {}
			for _, st in ipairs(tasks) do
				table.insert(sorted_tasks, st)
			end
			table.sort(sorted_tasks, function(a, b)
				if a.path ~= b.path then
					return a.path < b.path
				end
				return a.line < b.line
			end)

			local primary = sorted_tasks[1]
			local primary_cand = source_task_to_candidate(k, primary)
			for idx = 2, #sorted_tasks do
				local st = sorted_tasks[idx]
				local cand = source_task_to_candidate(k, st)
				if reconcile_duplicates.is_better_primary_candidate(cand, primary_cand, inbox_path) then
					primary = st
					primary_cand = cand
				end
			end

			local entries: { DuplicateConflictEntry } = {}
			for _, st in ipairs(sorted_tasks) do
				if st ~= primary and not is_same_file_and_line(st.path, st.line, primary.path, primary.line) then
					local action: DuplicateConflictAction = if reconcile_duplicates.is_source_task_exact_duplicate(
							primary,
							st
						)
						then "merge_delete"
						else "reassign_id"
					table.insert(entries, {
						id_key = k,
						id = st.id or k:upper(),
						path = st.path,
						source_path = st.path,
						winner_path = if action == "merge_delete" then primary.path else nil,
						line = st.line,
						expected_line = st.original_task_line,
						lane = st.lane,
						clean_title = st.clean_title,
						raw_text = st.raw_text,
						body = st.body,
						action = action,
						session_id = nil,
					})
				end
			end
			if #entries > 0 then
				table.insert(conflicts, {
					id_key = k,
					id = primary.id or k:upper(),
					kind = "source_duplicate",
					session_id = nil,
					primary_path = primary.path,
					primary_source_path = primary.path,
					primary_line = primary.line,
					primary_expected_line = primary.original_task_line,
					primary_title = primary.clean_title,
					primary_lane = primary.lane,
					primary_raw_text = primary.raw_text,
					primary_body = primary.body,
					entries = entries,
				})
			end
		end
	end
end

local function build_active_task_items(
	src_map: { [string]: task_writeback.SourceTask },
	claimed_keys: { [string]: boolean }
): { ActiveTaskItem }
	local active_keys: { string } = {}
	for k, st in pairs(src_map) do
		if not claimed_keys[k] and st.lane ~= nil then
			table.insert(active_keys, k)
		end
	end
	table.sort(active_keys)

	local active_items: { ActiveTaskItem } = {}
	for _, k in ipairs(active_keys) do
		local st = src_map[k]
		table.insert(active_items, {
			id_key = k,
			id = st.id or k:upper(),
			src = st,
			path = st.path,
			source_path = st.path,
			line = st.line,
			expected_line = st.original_task_line,
			lane = st.lane :: string,
			clean_title = st.clean_title,
			raw_text = st.raw_text,
			body = st.body,
		})
	end
	return active_items
end

local function active_item_to_candidate(item: ActiveTaskItem): PrimaryCandidate
	return {
		id_key = item.id_key,
		id = item.id,
		path = item.path,
		source_path = item.source_path,
		line = item.line,
		lane = item.lane,
		raw_text = item.raw_text,
		clean_title = item.clean_title,
	}
end

local function pick_primary_active_item(group: { ActiveTaskItem }, inbox_path: string?): ActiveTaskItem
	local best = group[1]
	local best_cand = active_item_to_candidate(best)
	for idx = 2, #group do
		local item = group[idx]
		local cand = active_item_to_candidate(item)
		if reconcile_duplicates.is_better_primary_candidate(cand, best_cand, inbox_path) then
			best = item
			best_cand = cand
		end
	end
	return best
end

-- Class 2: 跨不同 ID 共享同一 Agent Session Link
local function detect_session_duplicate_conflicts(
	active_items: { ActiveTaskItem },
	inbox_path: string?,
	claimed_keys: { [string]: boolean },
	conflicts: { DuplicateConflict }
)
	local by_session_id: { [string]: { ActiveTaskItem } } = {}
	local session_id_order: { string } = {}
	for _, item in ipairs(active_items) do
		local seen_in_item: { [string]: boolean } = {}
		for _, link in ipairs(task_body.extract_session_links(item.body)) do
			local sid_key = link.session_id:lower()
			if not seen_in_item[sid_key] then
				seen_in_item[sid_key] = true
				local list = by_session_id[sid_key]
				if not list then
					list = {}
					by_session_id[sid_key] = list
					table.insert(session_id_order, sid_key)
				end
				table.insert(list, item)
			end
		end
	end
	table.sort(session_id_order)

	for _, sid_key in ipairs(session_id_order) do
		local group: { ActiveTaskItem } = {}
		for _, item in ipairs(by_session_id[sid_key]) do
			if not claimed_keys[item.id_key] then
				table.insert(group, item)
			end
		end
		if #group >= 2 then
			local primary = pick_primary_active_item(group, inbox_path)
			local entries: { DuplicateConflictEntry } = {}
			for _, item in ipairs(group) do
				if item ~= primary and not is_same_file_and_line(item.path, item.line, primary.path, primary.line) then
					local action: DuplicateConflictAction
					if item.clean_title ~= primary.clean_title then
						action = "strip_session_link"
					elseif reconcile_duplicates.is_plain_body_compatible_for_merge_delete(primary.body, item.body) then
						action = "merge_delete"
					else
						action = "merge_append_delete"
					end
					table.insert(entries, {
						id_key = item.id_key,
						id = item.id,
						path = item.path,
						source_path = item.source_path,
						winner_path = if action == "merge_delete" or action == "merge_append_delete"
							then primary.source_path
							else nil,
						line = item.line,
						expected_line = item.expected_line,
						lane = item.lane,
						clean_title = item.clean_title,
						raw_text = item.raw_text,
						body = item.body,
						action = action,
						session_id = sid_key,
					})
					claimed_keys[item.id_key] = true
				end
			end
			if #entries > 0 then
				claimed_keys[primary.id_key] = true
				table.insert(conflicts, {
					id_key = primary.id_key,
					id = primary.id,
					kind = "session_duplicate",
					session_id = sid_key,
					primary_path = primary.path,
					primary_source_path = primary.source_path,
					primary_line = primary.line,
					primary_expected_line = primary.expected_line,
					primary_title = primary.clean_title,
					primary_lane = primary.lane,
					primary_raw_text = primary.raw_text,
					primary_body = primary.body,
					entries = entries,
				})
			end
		end
	end
end

-- Class 3: 同文件、同泳道/复选框下跨不同 ID 的完全相同内容（避免误合并不同泳道或跨笔记同名清单项）
local function detect_content_duplicate_conflicts(
	active_items: { ActiveTaskItem },
	inbox_path: string?,
	claimed_keys: { [string]: boolean },
	conflicts: { DuplicateConflict }
)
	local by_content_sig: { [string]: { ActiveTaskItem } } = {}
	local content_sig_order: { string } = {}
	for _, item in ipairs(active_items) do
		if not claimed_keys[item.id_key] then
			local raw_no_id = task_sanitize.strip_id_from_raw_text(item.raw_text)
			local plain_body = reconcile_duplicates.strip_body_meta_lines(item.body)
			if raw_no_id ~= "" then
				local norm_path = path_util.normalize(item.path)
				local sig = norm_path
					.. "\0"
					.. item.lane
					.. "\0"
					.. item.src.checkbox
					.. "\0"
					.. raw_no_id
					.. "\0"
					.. plain_body
				local list = by_content_sig[sig]
				if not list then
					list = {}
					by_content_sig[sig] = list
					table.insert(content_sig_order, sig)
				end
				table.insert(list, item)
			end
		end
	end
	table.sort(content_sig_order)

	for _, sig in ipairs(content_sig_order) do
		local group = by_content_sig[sig]
		if #group >= 2 then
			local primary = pick_primary_active_item(group, inbox_path)
			local entries: { DuplicateConflictEntry } = {}
			for _, item in ipairs(group) do
				if item ~= primary and not is_same_file_and_line(item.path, item.line, primary.path, primary.line) then
					table.insert(entries, {
						id_key = item.id_key,
						id = item.id,
						path = item.path,
						source_path = item.source_path,
						winner_path = primary.source_path,
						line = item.line,
						expected_line = item.expected_line,
						lane = item.lane,
						clean_title = item.clean_title,
						raw_text = item.raw_text,
						body = item.body,
						action = "merge_delete",
						session_id = nil,
					})
					claimed_keys[item.id_key] = true
				end
			end
			if #entries > 0 then
				claimed_keys[primary.id_key] = true
				table.insert(conflicts, {
					id_key = primary.id_key,
					id = primary.id,
					kind = "content_duplicate",
					session_id = nil,
					primary_path = primary.path,
					primary_source_path = primary.source_path,
					primary_line = primary.line,
					primary_expected_line = primary.expected_line,
					primary_title = primary.clean_title,
					primary_lane = primary.lane,
					primary_raw_text = primary.raw_text,
					primary_body = primary.body,
					entries = entries,
				})
			end
		end
	end
end

-- 构建外部源任务的确定性重复冲突报告供用户确认后自动修复
function reconcile_duplicates.detect_duplicate_conflicts(
	src_map: { [string]: task_writeback.SourceTask },
	src_duplicates: { [string]: boolean },
	src_tasks_by_key_all: { [string]: { task_writeback.SourceTask } },
	inbox_path: string?
): { DuplicateConflict }
	local conflicts: { DuplicateConflict } = {}
	local claimed_keys: { [string]: boolean } = {}

	detect_source_duplicate_conflicts(src_duplicates, src_tasks_by_key_all, inbox_path, claimed_keys, conflicts)

	local active_items = build_active_task_items(src_map, claimed_keys)
	detect_session_duplicate_conflicts(active_items, inbox_path, claimed_keys, conflicts)
	detect_content_duplicate_conflicts(active_items, inbox_path, claimed_keys, conflicts)

	return conflicts
end

return reconcile_duplicates
