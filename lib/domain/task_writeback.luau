--!strict
-- Layer 2: 源文件 BOM/EOL 拆分与拼接、任务行/缩进正文解析与 ID/行号寻址写回。

local const = require("./const")
local task_properties = require("./task_properties")
local task_sanitize = require("./task_sanitize")
local text = require("./text")

local task_writeback = {}

export type SplitFile = {
	bom: string,
	lines: { string },
	eols: { string },
	default_eol: string,
}

export type SourceTask = {
	path: string,
	line: number,
	end_line: number,
	task_indent: number,
	lead_prefix: string,
	prefix_before_checkbox: string,
	checkbox: string,
	raw_text: string,
	clean_title: string,
	original_task_line: string,
	body: string,
	body_prefix: string?,
	has_callout: boolean,
	lane: string?,
	importable: boolean,
	id_status: "valid" | "missing" | "invalid",
	id: string?,
	id_key: string?,
	invalid_id: string?,
	created: string?,
	due: string?,
	completed: string?,
	priority: string?,
	start_date: string?,
	scheduled: string?,
	depends_on: string?,
	recurrence: string?,
	on_completion: string?,
	cancelled_date: string?,
	auto_start: boolean?,
	auto_start_time: string?,
	model: string?,
	tags: { string },
}

export type NewSourceTaskEntry = {
	lane: string,
	raw_text: string,
	body: string,
}

export type SourceTaskReplacement = {
	lane: string,
	raw_text: string,
	body: string,
}

export type IdAssignment = {
	line: number,
	expected_line: string,
	new_id: string,
	created: string?,
}

export type SourceTaskFormatContext = {
	lead_prefix: string,
	prefix_before_checkbox: string,
	task_indent: number,
	has_callout: boolean,
	body_prefix: string?,
}

export type SourceTaskLineEdit = {
	line: number,
	expected_line: string,
	expected_body: string?,
	kind: "delete" | "replace_id" | "replace_task",
	new_id: string?,
	new_lane: string?,
	new_raw_text: string?,
	new_body: string?,
}

-- ============================================================================
-- BOM / EOL 文件拆分、拼接与通用行切片替换
-- ============================================================================

function task_writeback.split_file(content: string): SplitFile
	local bom = ""
	local rest = content
	if rest:sub(1, 3) == "\239\187\191" then
		bom = "\239\187\191"
		rest = rest:sub(4)
	end

	local lines: { string } = {}
	local eols: { string } = {}
	local crlf_count = 0
	local lf_count = 0

	local pos = 1
	local len = #rest
	while pos <= len do
		local nl = rest:find("\n", pos, true)
		if not nl then
			table.insert(lines, rest:sub(pos))
			table.insert(eols, "")
			break
		end
		if nl > pos and rest:byte(nl - 1) == 13 then
			table.insert(lines, rest:sub(pos, nl - 2))
			table.insert(eols, "\r\n")
			crlf_count += 1
		else
			table.insert(lines, rest:sub(pos, nl - 1))
			table.insert(eols, "\n")
			lf_count += 1
		end
		pos = nl + 1
	end

	if #lines == 0 then
		table.insert(lines, "")
		table.insert(eols, "")
	end

	return {
		bom = bom,
		lines = lines,
		eols = eols,
		default_eol = if crlf_count > lf_count then "\r\n" else "\n",
	}
end

function task_writeback.join_file(sf: SplitFile): string
	local parts: { string } = {}
	if sf.bom ~= "" then
		table.insert(parts, sf.bom)
	end
	for i = 1, #sf.lines do
		table.insert(parts, sf.lines[i])
		local eol = sf.eols[i]
		if i < #sf.lines then
			if not eol or eol == "" then
				eol = sf.default_eol
			end
			table.insert(parts, eol)
		elseif eol and eol ~= "" then
			table.insert(parts, eol)
		end
	end
	return table.concat(parts, "")
end

-- 将 `sf` 的闭区间 [start_line, end_line] 替换为 `replacement_lines`；
-- 当 `start_line > end_line` 时表示在 `start_line` 之前纯插入。
function task_writeback.splice_lines_and_eols(
	sf: SplitFile,
	start_line: number,
	end_line: number,
	replacement_lines: { string }
)
	local new_lines: { string } = {}
	local new_eols: { string } = {}
	local is_insert_only = start_line > end_line

	for i = 1, start_line - 1 do
		table.insert(new_lines, sf.lines[i])
		local eol = sf.eols[i]
		if is_insert_only and (not eol or eol == "") then
			eol = sf.default_eol
		end
		table.insert(new_eols, eol)
	end

	if #replacement_lines > 0 then
		local tail_eol = if is_insert_only then sf.default_eol else sf.eols[end_line]
		for idx, rline in ipairs(replacement_lines) do
			table.insert(new_lines, rline)
			if idx < #replacement_lines then
				table.insert(new_eols, sf.default_eol)
			else
				table.insert(new_eols, tail_eol)
			end
		end
	end

	local resume_from = if is_insert_only then start_line else end_line + 1
	for i = resume_from, #sf.lines do
		table.insert(new_lines, sf.lines[i])
		table.insert(new_eols, sf.eols[i])
	end

	sf.lines = new_lines
	sf.eols = new_eols
end

-- ============================================================================
-- 任务行头部与缩进正文解析原语
-- ============================================================================

function task_writeback.visual_width(prefix: string): number
	local w = 0
	for i = 1, #prefix do
		local b = prefix:byte(i)
		if b == 9 then -- \t
			w += 4
		elseif b == 32 or b == 62 then -- ' ' 或 '>'
			w += 1
		else
			break
		end
	end
	return w
end

-- 对齐 TaskRegularExpressions.taskRegex: ^([\s\t>]*)([-*+]|[0-9]+[.)]) +\[(.)\] *(.*)$
function task_writeback.parse_task_line(
	line: string,
	allow_empty_rest: boolean?
): (boolean, string, string, string, string, number, boolean)
	if line:find("[", 1, true) == nil then
		return false, "", "", "", "", 0, false
	end
	local lead, marker_and_space, checkbox, rest =
		line:match("^([ \t>]*)([-%*%+] +)%[(.)%][ \t]*(.*)$")
	if not lead then
		lead, marker_and_space, checkbox, rest =
			line:match("^([ \t>]*)(%d+[%.%)] +)%[(.)%][ \t]*(.*)$")
	end
	if not lead or not marker_and_space or not checkbox or not rest then
		return false, "", "", "", "", 0, false
	end
	if not allow_empty_rest and text.trim(rest) == "" then
		return false, "", "", "", "", 0, false
	end
	local indent = task_writeback.visual_width(lead)
	local has_callout = lead:find(">", 1, true) ~= nil
	return true, lead, lead .. marker_and_space, checkbox, rest, indent, has_callout
end

local function extract_leading_prefix(line: string, allow_callout: boolean): string
	if allow_callout then
		return line:match("^[ \t>]*") or ""
	end
	return line:match("^[ \t]*") or ""
end

local function is_blank_line(line: string, allow_callout: boolean): boolean
	if allow_callout then
		return line:match("^[ \t>]*$") ~= nil
	end
	return line:match("^[ \t]*$") ~= nil
end

local function strip_visual_indent(line: string, target_width: number, allow_callout: boolean): string
	local w = 0
	local idx = 1
	local len = #line
	while idx <= len and w < target_width do
		local b = line:byte(idx)
		if b == 9 then
			w += 4
			idx += 1
		elseif b == 32 or (allow_callout and b == 62) then
			w += 1
			idx += 1
		else
			break
		end
	end
	return line:sub(idx)
end

local function dedent_body_lines(
	raw_lines: { string },
	task_indent: number,
	allow_callout: boolean
): ({ string }, string?)
	if #raw_lines == 0 then
		return {}, nil
	end

	local common_prefix: string? = nil
	local min_width: number? = nil

	for _, line in ipairs(raw_lines) do
		if not is_blank_line(line, allow_callout) then
			local pref = extract_leading_prefix(line, allow_callout)
			local w = task_writeback.visual_width(pref)
			if min_width == nil or w < min_width then
				min_width = w
			end
			if common_prefix == nil then
				common_prefix = pref
			else
				local max_k = math.min(#common_prefix, #pref)
				local k = 0
				while k < max_k and common_prefix:byte(k + 1) == pref:byte(k + 1) do
					k += 1
				end
				common_prefix = common_prefix:sub(1, k)
			end
		end
	end

	local out: { string } = {}
	if common_prefix ~= nil and task_writeback.visual_width(common_prefix) > task_indent then
		local plen = #common_prefix
		for _, line in ipairs(raw_lines) do
			table.insert(out, if is_blank_line(line, allow_callout) then "" else line:sub(plen + 1))
		end
		return out, common_prefix
	end

	local strip_w = if min_width ~= nil and min_width > task_indent then min_width else task_indent + 4
	for _, line in ipairs(raw_lines) do
		table.insert(
			out,
			if is_blank_line(line, allow_callout) then "" else strip_visual_indent(line, strip_w, allow_callout)
		)
	end
	return out, nil
end

-- 仅扫描非 Callout 任务缩进正文的结束行号（零分配），供非目标任务快速跳过正文
local function find_body_end_line(
	lines: { string },
	task_line_index: number,
	task_indent: number,
	has_callout: boolean
): number
	if has_callout then
		return task_line_index
	end
	local last_idx = task_line_index
	local j = task_line_index + 1
	local n = #lines
	while j <= n do
		local bline = lines[j]
		local sanitized = bline:gsub("^>%s?", "")
		if text.trim(sanitized) == "" then
			break
		end
		local bpref = extract_leading_prefix(bline, false)
		if task_writeback.visual_width(bpref) > task_indent then
			last_idx = j
			j += 1
		else
			break
		end
	end
	return last_idx
end

-- 对齐 VaultScanner.ts:extractBody：Callout 任务不挂载正文；非 Callout 任务连续提取更深缩进行，遇空行即止
function task_writeback.extract_body(
	lines: { string },
	task_line_index: number,
	task_indent: number,
	has_callout: boolean
): (string, string?, number)
	if has_callout then
		return "", nil, task_line_index
	end

	local raw_body: { string } = {}
	local last_idx = task_line_index
	local j = task_line_index + 1
	local n = #lines

	while j <= n do
		local bline = lines[j]
		local sanitized = bline:gsub("^>%s?", "")
		if text.trim(sanitized) == "" then
			break
		end
		local bpref = extract_leading_prefix(bline, false)
		if task_writeback.visual_width(bpref) > task_indent then
			table.insert(raw_body, bline)
			last_idx = j
			j += 1
		else
			break
		end
	end

	local body_lines, body_prefix = dedent_body_lines(raw_body, task_indent, false)
	return table.concat(body_lines, "\n"), body_prefix, last_idx
end

function task_writeback.has_archived_marker(s: string): boolean
	return s:lower():find("%[archived::%s*true%]") ~= nil
end

-- 统一的 SourceTask 构造器，供 parse_source_tasks 与 find_task_in_split_file_by_id 共用
local function build_source_task(
	path: string,
	line_idx: number,
	line: string,
	lead: string,
	prefix_before_checkbox: string,
	checkbox: string,
	raw_text: string,
	task_indent: number,
	has_callout: boolean,
	lines: { string },
	required_tag_key: string?,
	exclude_tag_keys: { string }?
): SourceTask
	local body, body_prefix, end_line =
		task_writeback.extract_body(lines, line_idx, task_indent, has_callout)
	local props = task_properties.parse_properties(raw_text, checkbox)
	local mapped_lane = const.CHECKBOX_TO_LANE[checkbox]
	local archived = task_writeback.has_archived_marker(raw_text) or task_writeback.has_archived_marker(body)
	local lane: string? = if not archived then mapped_lane else nil
	local importable = lane ~= nil
		and text.matches_sync_tag_filter(required_tag_key, exclude_tag_keys, props.tags)

	return {
		path = path,
		line = line_idx,
		end_line = end_line,
		task_indent = task_indent,
		lead_prefix = lead,
		prefix_before_checkbox = prefix_before_checkbox,
		checkbox = checkbox,
		raw_text = raw_text,
		clean_title = props.clean_title,
		original_task_line = line,
		body = body,
		body_prefix = body_prefix,
		has_callout = has_callout,
		lane = lane,
		importable = importable,
		id_status = props.id_status,
		id = props.id,
		id_key = props.id_key,
		invalid_id = props.invalid_id,
		created = props.created,
		due = props.due,
		completed = props.completion,
		priority = props.priority,
		start_date = props.start_date,
		scheduled = props.scheduled,
		depends_on = props.depends_on,
		recurrence = props.recurrence,
		on_completion = props.on_completion,
		cancelled_date = props.cancelled_date,
		auto_start = props.auto_start,
		auto_start_time = props.auto_start_time,
		model = props.model,
		tags = props.tags,
	}
end

-- 统一非 Callout 任务缩进正文输出：滤除纯空行/空白行，防止 `extract_body` 重读时截断后续备注及 `💬`/`🌿` 元数据。
local function append_indented_body_lines(out: { string }, body: string, indent_prefix: string)
	if body == "" then
		return
	end
	for _, bline in ipairs(text.split_lines(body)) do
		if text.trim(bline) ~= "" then
			table.insert(out, indent_prefix .. bline)
		end
	end
end

function task_writeback.format_source_task_replacement(
	task: SourceTaskFormatContext,
	new_lane: string,
	new_raw_text: string,
	new_body: string
): { string }
	local cb = const.LANE_TO_CHECKBOX[new_lane] or " "
	local out: { string } = { task.prefix_before_checkbox .. "[" .. cb .. "] " .. new_raw_text }

	if not task.has_callout and new_body ~= "" then
		local indent_prefix = task.lead_prefix .. "    "
		if task.body_prefix ~= nil and task_writeback.visual_width(task.body_prefix) > task.task_indent then
			indent_prefix = task.body_prefix
		end
		append_indented_body_lines(out, new_body, indent_prefix)
	end
	return out
end

-- ============================================================================
-- 源文件解析、并发守卫与写回（ID 分配 / 替换 / 删除 / 顶部 Prepend）
-- ============================================================================

local function validate_expected_line(sf: SplitFile, line_no: number, expected_line: string): string?
	if line_no < 1 or line_no > #sf.lines then
		return "line number out of range"
	end
	if sf.lines[line_no] ~= expected_line then
		return "source line modified concurrently"
	end
	return nil
end

type CachedSourceTasks = {
	content: string,
	tasks: { SourceTask },
}

local SOURCE_CACHE_LIMIT = 64
local source_tasks_cache: { [string]: CachedSourceTasks } = {}
local source_tasks_cache_count = 0

local function build_source_cache_key(
	path: string,
	required_tag_key: string?,
	exclude_tag_keys: { string }?
): string
	local excl_sig = if exclude_tag_keys ~= nil and #exclude_tag_keys > 0
		then table.concat(exclude_tag_keys, "\1")
		else ""
	return path .. "\0" .. (required_tag_key or "") .. "\0" .. excl_sig
end

local function clone_source_tasks(list: { SourceTask }): { SourceTask }
	local out = table.create(#list) :: { SourceTask }
	for idx = 1, #list do
		out[idx] = table.clone(list[idx])
	end
	return out
end

function task_writeback.parse_source_tasks(
	content: string,
	path: string,
	required_tag_key: string?,
	exclude_tag_keys: { string }?
): { SourceTask }
	local cache_key = build_source_cache_key(path, required_tag_key, exclude_tag_keys)
	local hit = source_tasks_cache[cache_key]
	if hit ~= nil and hit.content == content then
		return clone_source_tasks(hit.tasks)
	end

	local sf = task_writeback.split_file(content)
	local lines = sf.lines
	local n = #lines
	local tasks: { SourceTask } = {}
	local i = 1

	while i <= n do
		local line = lines[i]
		local ok, lead, prefix_before_checkbox, checkbox, raw_text, task_indent, has_callout =
			task_writeback.parse_task_line(line, false)
		if ok then
			local task = build_source_task(
				path,
				i,
				line,
				lead,
				prefix_before_checkbox,
				checkbox,
				raw_text,
				task_indent,
				has_callout,
				lines,
				required_tag_key,
				exclude_tag_keys
			)
			table.insert(tasks, task)
			i = task.end_line + 1
		else
			i += 1
		end
	end

	if source_tasks_cache[cache_key] == nil then
		if source_tasks_cache_count >= SOURCE_CACHE_LIMIT then
			table.clear(source_tasks_cache)
			source_tasks_cache_count = 0
		end
		source_tasks_cache_count += 1
	end
	source_tasks_cache[cache_key] = {
		content = content,
		tasks = clone_source_tasks(tasks),
	}

	return tasks
end

function task_writeback.append_ids_to_source_content(
	content: string,
	assignments: { IdAssignment }
): (string?, { boolean }, { string? })
	local sf = task_writeback.split_file(content)
	local applied: { boolean } = {}
	local errs: { string? } = {}
	local any_applied = false

	for idx, a in ipairs(assignments) do
		local guard_err = validate_expected_line(sf, a.line, a.expected_line)
		if guard_err ~= nil then
			applied[idx] = false
			errs[idx] = guard_err
		else
			local ok, _, prefix_before_checkbox, checkbox, raw_text =
				task_writeback.parse_task_line(sf.lines[a.line], false)
			if ok then
				local updated_raw = task_sanitize.sanitize_task_line(raw_text, {
					created = a.created,
					id = a.new_id,
				})
				sf.lines[a.line] = prefix_before_checkbox .. "[" .. checkbox .. "] " .. updated_raw
				applied[idx] = true
				errs[idx] = nil
				any_applied = true
			else
				applied[idx] = false
				errs[idx] = "target line is no longer a valid task line"
			end
		end
	end

	if not any_applied then
		return nil, applied, errs
	end
	return task_writeback.join_file(sf), applied, errs
end

-- 写回前按 `id_key` 全文件扫描定位任务并校验同文件无重复 ID（FM-5）：
-- 返回 `(task, nil)` 表示唯一命中；`(nil, "duplicate_in_file")` 表示同文件出现多条同 ID 任务；`(nil, "not_found")` 表示未找到。
local function find_task_in_split_file_by_id(sf: SplitFile, id_key: string, path_override: string?): (SourceTask?, string?)
	local target_key = id_key:lower()
	local lines = sf.lines
	local n = #lines
	local matched: SourceTask? = nil
	local i = 1
	while i <= n do
		local line = lines[i]
		if line:find("[", 1, true) ~= nil then
			local ok, lead, prefix_before_checkbox, checkbox, raw_text, task_indent, has_callout =
				task_writeback.parse_task_line(line, false)
			if ok then
				local id_st, _, parsed_key = task_properties.parse_id_from_text(raw_text)
				if id_st == "valid" and parsed_key == target_key then
					if matched ~= nil then
						return nil, "duplicate_in_file"
					end
					matched = build_source_task(
						path_override or "",
						i,
						line,
						lead,
						prefix_before_checkbox,
						checkbox,
						raw_text,
						task_indent,
						has_callout,
						lines,
						nil,
						nil
					)
					i = matched.end_line + 1
				else
					local end_line = find_body_end_line(lines, i, task_indent, has_callout)
					i = end_line + 1
				end
			else
				i += 1
			end
		else
			i += 1
		end
	end
	if matched == nil then
		return nil, "not_found"
	end
	return matched, nil
end

function task_writeback.find_task_in_content_by_id(
	content: string,
	id_key: string,
	path_override: string?
): (SourceTask?, string?)
	local sf = task_writeback.split_file(content)
	return find_task_in_split_file_by_id(sf, id_key, path_override)
end

local function mutate_task_by_id(
	content: string,
	id_key: string,
	build_replacement: (task: SourceTask) -> { string }
): (string?, string?)
	local sf = task_writeback.split_file(content)
	local task, find_err = find_task_in_split_file_by_id(sf, id_key)
	if find_err == "duplicate_in_file" then
		return nil, "duplicate task ID '" .. id_key .. "' in source file"
	end
	if not task then
		return nil, "task with id_key '" .. id_key .. "' not found in source file"
	end
	task_writeback.splice_lines_and_eols(sf, task.line, task.end_line, build_replacement(task))
	return task_writeback.join_file(sf), nil
end

function task_writeback.replace_task_by_id(
	content: string,
	id_key: string,
	new_lane: string,
	new_raw_text: string,
	new_body: string
): (string?, string?)
	return mutate_task_by_id(content, id_key, function(task: SourceTask): { string }
		return task_writeback.format_source_task_replacement(task, new_lane, new_raw_text, new_body)
	end)
end

-- 单次原子替换目标任务块为 0..N 条任务块（0 条即删除，1 条即替换，2 条即原地插新期 + 留本期）。
function task_writeback.replace_task_by_id_with_entries(
	content: string,
	id_key: string,
	entries: { SourceTaskReplacement }
): (string?, string?)
	return mutate_task_by_id(content, id_key, function(task: SourceTask): { string }
		local out: { string } = {}
		for _, entry in ipairs(entries) do
			local block = task_writeback.format_source_task_replacement(task, entry.lane, entry.raw_text, entry.body)
			for _, ln in ipairs(block) do
				table.insert(out, ln)
			end
		end
		return out
	end)
end

-- 预扫描同文件内各目标 `id_key` 出现次数，识别同文件重复 ID 以在批量替换/删除前精确排除（FM-5）。
local function count_target_ids_in_split_file(
	sf: SplitFile,
	target_keys: { [string]: boolean }
): { [string]: number }
	local counts: { [string]: number } = {}
	local lines = sf.lines
	local n = #lines
	local i = 1
	while i <= n do
		local line = lines[i]
		if line:find("[", 1, true) ~= nil then
			local ok, _, _, _, raw_text, task_indent, has_callout = task_writeback.parse_task_line(line, false)
			if ok then
				if raw_text:find(const.ID_EMOJI, 1, true) ~= nil then
					local id_st, _, parsed_key = task_properties.parse_id_from_text(raw_text)
					if id_st == "valid" and parsed_key ~= nil and target_keys[parsed_key] then
						counts[parsed_key] = (counts[parsed_key] or 0) + 1
					end
				end
				i = find_body_end_line(lines, i, task_indent, has_callout) + 1
			else
				i += 1
			end
		else
			i += 1
		end
	end
	return counts
end

-- 单趟 O(N) 批量替换同文件内多个 `id_key` 对应的源任务及其缩进正文，避免逐条调用 `replace_task_by_id` 退化为 O(K*N)。
-- 若某目标 `id_key` 在同文件中出现多次，自动跳过并记录到 `duplicate_keys`（绝不盲写首条）。
-- 返回 `(updated_content_or_nil, applied_map, refreshed_tasks, duplicate_keys)`。
function task_writeback.replace_tasks_by_ids(
	content: string,
	replacements: { [string]: SourceTaskReplacement },
	refresh_path: string?,
	refresh_keys: { [string]: boolean }?
): (string?, { [string]: boolean }, { [string]: SourceTask }, { [string]: boolean })
	local target_keys: { [string]: boolean } = {}
	local pending: { [string]: SourceTaskReplacement } = {}
	local remaining = 0
	for k, rep in pairs(replacements) do
		local nk = k:lower()
		if nk ~= "" and pending[nk] == nil then
			target_keys[nk] = true
			pending[nk] = rep
			remaining += 1
		end
	end
	if remaining == 0 then
		return nil, {}, {}, {}
	end

	local sf = task_writeback.split_file(content)
	local counts = count_target_ids_in_split_file(sf, target_keys)
	local dup_keys: { [string]: boolean } = {}
	for nk, cnt in pairs(counts) do
		if cnt > 1 then
			dup_keys[nk] = true
			if pending[nk] ~= nil then
				pending[nk] = nil
				remaining -= 1
			end
		end
	end
	if remaining == 0 then
		return nil, {}, {}, dup_keys
	end

	local lines = sf.lines
	local eols = sf.eols
	local n = #lines
	local new_lines: { string } = {}
	local new_eols: { string } = {}
	local applied: { [string]: boolean } = {}
	local refreshed_tasks: { [string]: SourceTask } = {}
	local applied_count = 0

	local i = 1
	while i <= n do
		local line = lines[i]
		if remaining > 0 and line:find("[", 1, true) ~= nil then
			local ok, lead, prefix_before_checkbox, _checkbox, raw_text, task_indent, has_callout =
				task_writeback.parse_task_line(line, false)
			if ok then
				local matched_key: string? = nil
				if raw_text:find(const.ID_EMOJI, 1, true) ~= nil then
					local id_st, _, parsed_key = task_properties.parse_id_from_text(raw_text)
					if id_st == "valid" and parsed_key ~= nil and pending[parsed_key] ~= nil then
						matched_key = parsed_key
					end
				end

				if matched_key ~= nil then
					local _, body_prefix, end_line = task_writeback.extract_body(lines, i, task_indent, has_callout)
					local rep = pending[matched_key]
					pending[matched_key] = nil
					remaining -= 1
					applied[matched_key] = true
					applied_count += 1

					local fmt_ctx: SourceTaskFormatContext = {
						lead_prefix = lead,
						prefix_before_checkbox = prefix_before_checkbox,
						task_indent = task_indent,
						has_callout = has_callout,
						body_prefix = body_prefix,
					}
					local repl_lines =
						task_writeback.format_source_task_replacement(fmt_ctx, rep.lane, rep.raw_text, rep.body)
					local new_start_line = #new_lines + 1
					local tail_eol = eols[end_line]
					for idx, rline in ipairs(repl_lines) do
						table.insert(new_lines, rline)
						if idx < #repl_lines then
							table.insert(new_eols, sf.default_eol)
						else
							table.insert(new_eols, tail_eol)
						end
					end

					if refresh_path ~= nil and refresh_keys ~= nil and refresh_keys[matched_key] then
						local new_cb = const.LANE_TO_CHECKBOX[rep.lane] or " "
						local rebuilt = build_source_task(
							refresh_path,
							new_start_line,
							repl_lines[1],
							lead,
							prefix_before_checkbox,
							new_cb,
							rep.raw_text,
							task_indent,
							has_callout,
							new_lines,
							nil,
							nil
						)
						refreshed_tasks[matched_key] = rebuilt
					end
					i = end_line + 1
				else
					local end_line = find_body_end_line(lines, i, task_indent, has_callout)
					for ln = i, end_line do
						table.insert(new_lines, lines[ln])
						table.insert(new_eols, eols[ln])
					end
					i = end_line + 1
				end
			else
				table.insert(new_lines, line)
				table.insert(new_eols, eols[i])
				i += 1
			end
		else
			table.insert(new_lines, line)
			table.insert(new_eols, eols[i])
			i += 1
		end
	end

	if applied_count == 0 then
		return nil, {}, {}, dup_keys
	end

	sf.lines = new_lines
	sf.eols = new_eols
	return task_writeback.join_file(sf), applied, refreshed_tasks, dup_keys
end


function task_writeback.remove_task_by_id(content: string, id_key: string): (string?, string?)
	return mutate_task_by_id(content, id_key, function(_task: SourceTask): { string }
		return {}
	end)
end

-- 单趟 O(N) 在同一文件内同时替换 `target_id_key` 并移除 `source_id_key`（SM02 重复 ID 双检；任一缺失或重复则不改动返回 nil）。
function task_writeback.replace_and_remove_task_by_ids(
	content: string,
	target_id_key: string,
	replacement: SourceTaskReplacement,
	source_id_key: string,
	refresh_path: string?
): (string?, SourceTask?, { [string]: boolean }, string?)
	local tk = target_id_key:lower()
	local sk = source_id_key:lower()
	if tk == "" or sk == "" or tk == sk then
		return nil, nil, {}, "invalid target/source task ID"
	end

	local sf = task_writeback.split_file(content)
	local counts = count_target_ids_in_split_file(sf, { [tk] = true, [sk] = true })
	local dup_keys: { [string]: boolean } = {}
	if (counts[tk] or 0) > 1 then
		dup_keys[tk] = true
	end
	if (counts[sk] or 0) > 1 then
		dup_keys[sk] = true
	end
	if next(dup_keys) ~= nil then
		return nil, nil, dup_keys, "duplicate task ID in source file"
	end
	if (counts[tk] or 0) ~= 1 then
		return nil, nil, dup_keys, "target task not found"
	end
	if (counts[sk] or 0) ~= 1 then
		return nil, nil, dup_keys, "source task not found"
	end

	local lines = sf.lines
	local eols = sf.eols
	local n = #lines
	local new_lines: { string } = {}
	local new_eols: { string } = {}
	local refreshed_target: SourceTask? = nil
	local target_applied = false
	local source_removed = false

	local i = 1
	while i <= n do
		local line = lines[i]
		if line:find("[", 1, true) ~= nil then
			local ok, lead, prefix_before_checkbox, _checkbox, raw_text, task_indent, has_callout =
				task_writeback.parse_task_line(line, false)
			if ok then
				local matched_key: string? = nil
				if raw_text:find(const.ID_EMOJI, 1, true) ~= nil then
					local id_st, _, parsed_key = task_properties.parse_id_from_text(raw_text)
					if id_st == "valid" and (parsed_key == tk or parsed_key == sk) then
						matched_key = parsed_key
					end
				end

				if matched_key == sk then
					local end_line = find_body_end_line(lines, i, task_indent, has_callout)
					source_removed = true
					i = end_line + 1
				elseif matched_key == tk then
					local _, body_prefix, end_line = task_writeback.extract_body(lines, i, task_indent, has_callout)
					local fmt_ctx: SourceTaskFormatContext = {
						lead_prefix = lead,
						prefix_before_checkbox = prefix_before_checkbox,
						task_indent = task_indent,
						has_callout = has_callout,
						body_prefix = body_prefix,
					}
					local repl_lines = task_writeback.format_source_task_replacement(
						fmt_ctx,
						replacement.lane,
						replacement.raw_text,
						replacement.body
					)
					local new_start_line = #new_lines + 1
					local tail_eol = eols[end_line]
					for idx, rline in ipairs(repl_lines) do
						table.insert(new_lines, rline)
						if idx < #repl_lines then
							table.insert(new_eols, sf.default_eol)
						else
							table.insert(new_eols, tail_eol)
						end
					end
					if refresh_path ~= nil then
						local new_cb = const.LANE_TO_CHECKBOX[replacement.lane] or " "
						refreshed_target = build_source_task(
							refresh_path,
							new_start_line,
							repl_lines[1],
							lead,
							prefix_before_checkbox,
							new_cb,
							replacement.raw_text,
							task_indent,
							has_callout,
							new_lines,
							nil,
							nil
						)
					end
					target_applied = true
					i = end_line + 1
				else
					local end_line = find_body_end_line(lines, i, task_indent, has_callout)
					for ln = i, end_line do
						table.insert(new_lines, lines[ln])
						table.insert(new_eols, eols[ln])
					end
					i = end_line + 1
				end
			else
				table.insert(new_lines, line)
				table.insert(new_eols, eols[i])
				i += 1
			end
		else
			table.insert(new_lines, line)
			table.insert(new_eols, eols[i])
			i += 1
		end
	end

	if not target_applied or not source_removed then
		return nil, nil, dup_keys, "failed to apply merge in source file"
	end

	sf.lines = new_lines
	sf.eols = new_eols
	return task_writeback.join_file(sf), refreshed_target, dup_keys, nil
end


-- 单趟 O(N) 批量移除同文件内多个 `id_key` 对应的源任务及其缩进正文；同文件重复 ID 自动跳过并经 `duplicate_keys` 返回（FM-5）。
-- 可选 `predicate` 用于磁盘级 TOCTOU 复核：返回 false 时跳过删除并记录于 `rejected_keys`。
-- 返回 `(updated_content_or_nil, removed_count, removed_keys, duplicate_keys, rejected_keys)`。
function task_writeback.remove_tasks_by_ids(
	content: string,
	id_keys: { string },
	predicate: ((task: SourceTask) -> boolean)?
): (string?, number, { [string]: boolean }, { [string]: boolean }, { [string]: boolean })
	local target_set: { [string]: boolean } = {}
	local remaining = 0
	for _, k in ipairs(id_keys) do
		local nk = k:lower()
		if nk ~= "" and not target_set[nk] then
			target_set[nk] = true
			remaining += 1
		end
	end
	if remaining == 0 then
		return nil, 0, {}, {}, {}
	end

	local sf = task_writeback.split_file(content)
	local counts = count_target_ids_in_split_file(sf, target_set)
	local dup_keys: { [string]: boolean } = {}
	for nk, cnt in pairs(counts) do
		if cnt > 1 then
			dup_keys[nk] = true
			if target_set[nk] then
				target_set[nk] = false
				remaining -= 1
			end
		end
	end
	if remaining == 0 then
		return nil, 0, {}, dup_keys, {}
	end

	local lines = sf.lines
	local n = #lines
	local drop_mask: { [number]: boolean } = {}
	local removed_keys: { [string]: boolean } = {}
	local rejected_keys: { [string]: boolean } = {}
	local removed_count = 0

	local i = 1
	while i <= n and remaining > 0 do
		local line = lines[i]
		if line:find("[", 1, true) ~= nil then
			local ok, lead, prefix_before_checkbox, checkbox, raw_text, task_indent, has_callout =
				task_writeback.parse_task_line(line, false)
			if ok then
				local end_line = find_body_end_line(lines, i, task_indent, has_callout)
				local id_st, _, parsed_key = task_properties.parse_id_from_text(raw_text)
				if id_st == "valid" and parsed_key ~= nil and target_set[parsed_key] then
					target_set[parsed_key] = false
					remaining -= 1
					local allow_delete = true
					if predicate ~= nil then
						local disk_task = build_source_task(
							"",
							i,
							line,
							lead,
							prefix_before_checkbox,
							checkbox,
							raw_text,
							task_indent,
							has_callout,
							lines,
							nil,
							nil
						)
						if not predicate(disk_task) then
							allow_delete = false
							rejected_keys[parsed_key] = true
						end
					end
					if allow_delete then
						removed_count += 1
						removed_keys[parsed_key] = true
						for ln = i, end_line do
							drop_mask[ln] = true
						end
					end
				end
				i = end_line + 1
			else
				i += 1
			end
		else
			i += 1
		end
	end

	if removed_count == 0 then
		return nil, 0, {}, dup_keys, rejected_keys
	end

	local new_lines: { string } = {}
	local new_eols: { string } = {}
	for ln = 1, n do
		if not drop_mask[ln] then
			table.insert(new_lines, lines[ln])
			table.insert(new_eols, sf.eols[ln] or "")
		end
	end
	sf.lines = new_lines
	sf.eols = new_eols

	return task_writeback.join_file(sf), removed_count, removed_keys, dup_keys, rejected_keys
end

local function apply_single_line_edit(sf: SplitFile, e: SourceTaskLineEdit): (boolean, string?)
	local guard_err = validate_expected_line(sf, e.line, e.expected_line)
	if guard_err ~= nil then
		return false, guard_err
	end

	local ok, lead, prefix_before_checkbox, checkbox, raw_text, task_indent, has_callout =
		task_writeback.parse_task_line(sf.lines[e.line], false)
	if not ok then
		return false, "target line is no longer a valid task line"
	end

	if e.kind == "replace_id" then
		local updated_raw = task_sanitize.sanitize_task_line(raw_text, {
			id = e.new_id,
		})
		sf.lines[e.line] = prefix_before_checkbox .. "[" .. checkbox .. "] " .. updated_raw
		return true, nil
	end

	local current_body, body_prefix, end_line =
		task_writeback.extract_body(sf.lines, e.line, task_indent, has_callout)
	if e.expected_body ~= nil and current_body ~= e.expected_body then
		return false, "source task body modified concurrently"
	end

	if e.kind == "delete" then
		task_writeback.splice_lines_and_eols(sf, e.line, end_line, {})
		return true, nil
	end

	local fmt_ctx: SourceTaskFormatContext = {
		lead_prefix = lead,
		prefix_before_checkbox = prefix_before_checkbox,
		task_indent = task_indent,
		has_callout = has_callout,
		body_prefix = body_prefix,
	}
	local replacement = task_writeback.format_source_task_replacement(
		fmt_ctx,
		e.new_lane or const.CHECKBOX_TO_LANE[checkbox] or "Backlog",
		e.new_raw_text or raw_text,
		e.new_body or ""
	)
	task_writeback.splice_lines_and_eols(sf, e.line, end_line, replacement)
	return true, nil
end

-- 按行号降序执行行寻址编辑（delete / replace_id / replace_task），避免多处编辑引起前行号偏移
function task_writeback.apply_source_task_line_edits(
	content: string,
	edits: { SourceTaskLineEdit }
): (string?, { boolean }, { string? })
	local sf = task_writeback.split_file(content)
	local applied: { boolean } = {}
	local errs: { string? } = {}
	local any_applied = false

	local indexed: { { orig_idx: number, edit: SourceTaskLineEdit } } = {}
	for idx, edit in ipairs(edits) do
		table.insert(indexed, { orig_idx = idx, edit = edit })
	end
	table.sort(indexed, function(a, b)
		if a.edit.line ~= b.edit.line then
			return a.edit.line > b.edit.line
		end
		return a.orig_idx > b.orig_idx
	end)

	for _, item in ipairs(indexed) do
		local ok, err = apply_single_line_edit(sf, item.edit)
		applied[item.orig_idx] = ok
		errs[item.orig_idx] = err
		if ok then
			any_applied = true
		end
	end

	if not any_applied then
		return nil, applied, errs
	end
	return task_writeback.join_file(sf), applied, errs
end

-- 定位文件顶部 Prepend 插入行（跳过 YAML Frontmatter 与首个 `# H1` 标题及其紧随空行）
local function find_prepend_insertion_line(lines: { string }): number
	local n = #lines
	if n == 0 then
		return 1
	end
	local idx = 1

	if lines[1]:match("^%-%-%-[ \t]*$") ~= nil then
		for k = 2, n do
			if lines[k]:match("^%-%-%-[ \t]*$") ~= nil or lines[k]:match("^%.%.%.[ \t]*$") ~= nil then
				idx = k + 1
				break
			end
		end
	end

	local probe = idx
	while probe <= n and text.trim(lines[probe]) == "" do
		probe += 1
	end
	if probe <= n and lines[probe]:match("^#[ \t]+.+$") ~= nil then
		idx = probe + 1
		if idx <= n and text.trim(lines[idx]) == "" then
			idx += 1
		end
	elseif idx > 1 and idx <= n and text.trim(lines[idx]) == "" then
		idx += 1
	end

	return idx
end

function task_writeback.prepend_tasks_to_file(
	content: string,
	entries: { NewSourceTaskEntry }
): (string, string?)
	if #entries == 0 then
		return content, nil
	end
	local sf = task_writeback.split_file(content)
	local prepended_lines: { string } = {}
	for _, entry in ipairs(entries) do
		local cb = const.LANE_TO_CHECKBOX[entry.lane] or " "
		table.insert(prepended_lines, "- [" .. cb .. "] " .. entry.raw_text)
		append_indented_body_lines(prepended_lines, entry.body, "    ")
	end

	-- 空文件直接写入
	if #sf.lines == 1 and sf.lines[1] == "" and (sf.eols[1] == nil or sf.eols[1] == "") then
		sf.lines = {}
		sf.eols = {}
		for _, line in ipairs(prepended_lines) do
			table.insert(sf.lines, line)
			table.insert(sf.eols, sf.default_eol)
		end
		local joined = task_writeback.join_file(sf)
		return joined, joined
	end

	local insert_at = find_prepend_insertion_line(sf.lines)
	local next_existing_line = sf.lines[insert_at]
	local can_slice_prefix = next_existing_line == nil or string.match(next_existing_line, "^[%s]") == nil

	task_writeback.splice_lines_and_eols(sf, insert_at, insert_at - 1, prepended_lines)

	local prefix_text: string? = nil
	if can_slice_prefix then
		local prefix_parts: { string } = { sf.bom }
		local prefix_end = insert_at - 1 + #prepended_lines
		for i = 1, prefix_end do
			table.insert(prefix_parts, sf.lines[i])
			table.insert(prefix_parts, sf.eols[i])
		end
		prefix_text = table.concat(prefix_parts)
	end

	return task_writeback.join_file(sf), prefix_text
end

return task_writeback
