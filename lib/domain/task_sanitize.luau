--!strict
-- Layer 2: Obsidian Tasks Emoji 内联属性就地改写与保序追加（Sanitizer），纯计算无宿主依赖。

local const = require("./const")
local task_properties = require("./task_properties")
local text = require("./text")

local task_sanitize = {}

type SpanFinder = task_properties.SpanFinder

export type SanitizePatch = {
	clean_title: string?,
	lane: string?,
	priority: (string | false)?,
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
	completed: (string | false)?,
	id: string?,
	today: string?,
}

local TAG_BODY_PAT = "[^ !@#$%%^&*(),.%?\":{}|<>]+"

local function insert_token_at(s: string, token: string, split_idx: number?): string
	if token == "" then
		return s
	end
	if split_idx ~= nil then
		local before = text.trim_end(s:sub(1, split_idx - 1))
		local after = text.trim_start(s:sub(split_idx))
		if before == "" then
			return token .. " " .. after
		end
		return before .. " " .. token .. " " .. after
	end
	local trimmed = text.trim_end(s)
	if trimmed == "" then
		return token
	end
	return trimmed .. " " .. token
end

-- 将 `token` 插入到末尾 `✅` / `❌` / `🆔` 之前，若无则追加到行尾
local function insert_before_completion_and_id(s: string, token: string): string
	local comp_s = task_properties.find_completion_span(s)
	local canc_s = task_properties.find_cancelled_span(s)
	local id_s = task_properties.find_id_span(s)

	local function min_index(a: number?, b: number?): number?
		if a == nil then
			return b
		end
		if b == nil or a < b then
			return a
		end
		return b
	end
	local split_idx = min_index(min_index(comp_s, canc_s), id_s)
	return insert_token_at(s, token, split_idx)
end

-- 将 `token` 插入到 `🆔` 之前，若无则追加到行尾
local function insert_before_id(s: string, token: string): string
	local id_s = task_properties.find_id_span(s)
	return insert_token_at(s, token, id_s)
end

local function strip_all_property_spans(raw_text: string, finder: SpanFinder): string
	local work = raw_text
	while true do
		local st, en = finder(work)
		if not st or not en then
			break
		end
		work = task_properties.remove_span(work, st, en)
	end
	return text.collapse(work)
end

local function ensure_done_date_in_raw_text(raw_text: string, date_str: string): string
	local st, _, existing = task_properties.find_completion_span(raw_text)
	if st ~= nil and existing ~= nil and existing ~= "" then
		return raw_text
	end
	return insert_before_id(raw_text, const.DONE_EMOJI .. " " .. date_str)
end

function task_sanitize.ensure_id_in_raw_text(raw_text: string, new_id: string): string
	local st, en, status, existing_id = task_properties.find_id_span(raw_text)
	local formatted = const.ID_EMOJI .. " " .. new_id
	if st ~= nil and en ~= nil then
		if status == "valid" and existing_id == new_id then
			return raw_text
		end
		return text.collapse(task_properties.replace_span(raw_text, st, en, formatted))
	end
	local trimmed = text.trim_end(raw_text)
	if trimmed == "" then
		return formatted
	end
	return trimmed .. " " .. formatted
end

function task_sanitize.strip_id_from_raw_text(raw_text: string): string
	local work = raw_text
	while work:find(const.ID_EMOJI, 1, true) ~= nil do
		local st, en = task_properties.find_id_span(work)
		if not st or not en then
			break
		end
		work = task_properties.remove_span(work, st, en)
	end
	return text.collapse(work)
end

local function sanitize_date_property(
	raw_text: string,
	value: (string | false)?,
	emoji: string,
	finder: SpanFinder
): string
	if value == nil then
		return raw_text
	end
	if value == false or value == "" then
		return strip_all_property_spans(raw_text, finder)
	end
	local formatted = emoji .. " " .. (value :: string)
	local st, en = finder(raw_text)
	if st and en then
		return text.collapse(task_properties.replace_span(raw_text, st, en, formatted))
	end
	return insert_before_completion_and_id(raw_text, formatted)
end

local function sanitize_value_property(
	raw_text: string,
	value: (string | false)?,
	emoji: string,
	finder: SpanFinder
): string
	if value == nil then
		return raw_text
	end
	if value == false or value == "" then
		return strip_all_property_spans(raw_text, finder)
	end
	local trimmed = text.trim(value :: string)
	if trimmed == "" then
		return strip_all_property_spans(raw_text, finder)
	end
	local formatted = emoji .. " " .. trimmed
	local st, en = finder(raw_text)
	if st and en then
		local replaced = task_properties.replace_span(raw_text, st, en, formatted)
		-- 若同行残留重复同类属性，剥离首次之后的重复项保持规范
		local tail_pos = st + #formatted
		local head = replaced:sub(1, tail_pos - 1)
		local tail = replaced:sub(tail_pos)
		if finder(tail) ~= nil then
			tail = strip_all_property_spans(tail, finder)
			return text.collapse(head .. " " .. tail)
		end
		return text.collapse(replaced)
	end
	return insert_before_completion_and_id(raw_text, formatted)
end

local function sanitize_auto_start_in_raw_text(
	raw_text: string,
	auto_start: boolean?,
	auto_start_time: (string | false)?
): string
	if auto_start == nil and auto_start_time == nil then
		return raw_text
	end
	if auto_start == false then
		return strip_all_property_spans(raw_text, task_properties.find_auto_start_span)
	end

	local st, en, existing_time = task_properties.find_auto_start_span(raw_text)
	local target_time: string? = nil
	if auto_start_time == false or auto_start_time == "" then
		target_time = nil
	elseif type(auto_start_time) == "string" then
		local norm = task_properties.normalize_auto_start_time(auto_start_time)
		if norm ~= nil then
			target_time = norm
		else
			-- 非法时刻文本绝不落盘脏数据：保留既有合法时刻
			target_time = if type(existing_time) == "string" and existing_time ~= "" then existing_time else nil
		end
	elseif type(existing_time) == "string" and existing_time ~= "" then
		target_time = existing_time
	end

	if auto_start == nil and st == nil then
		if target_time == nil then
			return raw_text
		end
	end

	local formatted = if target_time ~= nil
		then (const.AUTO_START_EMOJI .. " " .. target_time)
		else const.AUTO_START_EMOJI
	if st and en then
		local replaced = task_properties.replace_span(raw_text, st, en, formatted)
		local tail_pos = st + #formatted
		local head = replaced:sub(1, tail_pos - 1)
		local tail = replaced:sub(tail_pos)
		if tail:find(const.AUTO_START_EMOJI, 1, true) ~= nil then
			tail = strip_all_property_spans(tail, task_properties.find_auto_start_span)
			return text.collapse(head .. " " .. tail)
		end
		return text.collapse(replaced)
	end
	return insert_before_completion_and_id(raw_text, formatted)
end

local function sanitize_priority_in_raw_text(raw_text: string, priority: (string | false)?): string
	if priority == nil then
		return raw_text
	end
	if priority == false or priority == "" then
		return strip_all_property_spans(raw_text, task_properties.find_priority_span)
	end
	local emoji = const.PRIORITY_TO_EMOJI[priority :: string]
	if not emoji then
		return raw_text
	end
	local st, en = task_properties.find_priority_span(raw_text)
	if st and en then
		return text.collapse(task_properties.replace_span(raw_text, st, en, emoji))
	end
	return insert_before_completion_and_id(raw_text, emoji)
end

-- 查找下一个标签区间：兼容普通 `#tag` 与独立高亮包装 `<mark>#tag</mark>` / `<font...>#tag</font>`，
-- 绝不对整行剥离 HTML 高亮包装，无损保留标题中的 `<mark>` / `<font>`。
local function find_next_tag_span_preserving_html(s: string, init: number): (number?, number?, string?)
	local best_s, best_e, best_tag = task_properties.find_next_tag_span(s, init)

	local function try_wrapped(tag_html: string)
		local pat_start = "^(<" .. tag_html .. "[^>]*>#(" .. TAG_BODY_PAT .. ")</" .. tag_html .. ">)"
		local pat_ws = "[%s](<" .. tag_html .. "[^>]*>#(" .. TAG_BODY_PAT .. ")</" .. tag_html .. ">)"
		local ws: number?, we: number?, wtag: string? = nil, nil, nil
		if init == 1 then
			local st, en, _full, tname = s:find(pat_start)
			if st and en and tname then
				ws, we, wtag = st, en, tname
			end
		end
		if ws == nil then
			local st, en, _full, tname = s:find(pat_ws, init)
			if st and en and tname then
				ws, we, wtag = st + 1, en, tname
			end
		end
		if ws ~= nil and we ~= nil and wtag ~= nil then
			if best_s == nil or ws < best_s then
				best_s, best_e, best_tag = ws, we, wtag
			end
		end
	end

	if s:find("<", init, true) ~= nil then
		try_wrapped("mark")
		try_wrapped("font")
	end

	return best_s, best_e, best_tag
end

local function merge_incremental_tags(
	existing_tags: { string },
	tags_add: { string }?,
	tags_remove: { string }?
): { string }
	local remove_set: { [string]: boolean } = {}
	if tags_remove ~= nil then
		for _, rt in ipairs(tags_remove) do
			local key = text.normalize_tag_key(rt)
			if key ~= nil then
				remove_set[key] = true
			end
		end
	end

	local merged: { string } = {}
	local seen: { [string]: boolean } = {}
	for _, et in ipairs(existing_tags) do
		local clean = text.clean_tag_name(et)
		if clean ~= nil then
			local l = clean:lower()
			if not remove_set[l] and not seen[l] then
				seen[l] = true
				table.insert(merged, clean)
			end
		end
	end
	if tags_add ~= nil then
		for _, at in ipairs(tags_add) do
			local clean = text.clean_tag_name(at)
			if clean ~= nil then
				local l = clean:lower()
				if not seen[l] then
					seen[l] = true
					table.insert(merged, clean)
				end
			end
		end
	end
	return merged
end

function task_sanitize.sanitize_tags_in_raw_text(raw_text: string, new_tags: { string }): string
	local desired: { string } = {}
	local desired_by_lower: { [string]: string } = {}
	for _, rt in ipairs(new_tags) do
		local clean = text.clean_tag_name(rt)
		if clean then
			local l = clean:lower()
			if not desired_by_lower[l] then
				desired_by_lower[l] = clean
				table.insert(desired, clean)
			end
		end
	end

	-- 保留仍存在于目标列表中的原标签位置；仅移除命中的 `#tag` 区间，保留整行其他 HTML 高亮
	local kept_lower: { [string]: boolean } = {}
	local work = raw_text
	local spans_to_remove: { { s: number, e: number } } = {}
	local pos = 1
	while pos <= #work do
		local st, en, tag_name = find_next_tag_span_preserving_html(work, pos)
		if not st or not en or not tag_name then
			break
		end
		local l = tag_name:lower()
		if desired_by_lower[l] and not kept_lower[l] then
			kept_lower[l] = true
		else
			table.insert(spans_to_remove, { s = st, e = en })
		end
		pos = en + 1
	end

	for i = #spans_to_remove, 1, -1 do
		local sp = spans_to_remove[i]
		work = task_properties.remove_span(work, sp.s, sp.e)
	end

	for _, clean in ipairs(desired) do
		local l = clean:lower()
		if not kept_lower[l] then
			kept_lower[l] = true
			work = insert_before_completion_and_id(work, "#" .. clean)
		end
	end

	return text.collapse(work)
end

local function replace_title_preserving_attributes(raw: string, title_text: string): string
	local new_title = text.collapse(title_text)
	local preserved_tokens: { string } = {}
	for _, item in ipairs(task_properties.collect_inline_property_spans(raw)) do
		table.insert(preserved_tokens, item.tok)
	end
	if #preserved_tokens == 0 then
		return new_title
	end
	local attr_tail = table.concat(preserved_tokens, " ")
	return if new_title ~= "" then new_title .. " " .. attr_tail else attr_tail
end

local function apply_lane_and_completed(raw: string, patch: SanitizePatch): string
	if patch.lane ~= nil then
		if patch.lane == "Done" then
			local completed = if type(patch.completed) == "string" and patch.completed ~= ""
				then patch.completed
				else (patch.today or os.date("%Y-%m-%d"))
			return ensure_done_date_in_raw_text(raw, completed)
		end
		local stripped = strip_all_property_spans(raw, task_properties.find_completion_span)
		return strip_all_property_spans(stripped, task_properties.find_cancelled_span)
	end

	if patch.completed ~= nil then
		if patch.completed == false or patch.completed == "" then
			return strip_all_property_spans(raw, task_properties.find_completion_span)
		end
		return ensure_done_date_in_raw_text(raw, patch.completed :: string)
	end

	return raw
end

-- 全量 Emoji 内联属性改写器：就地更新标题、标签、日期、完成态与 ID，保留其余内联属性
function task_sanitize.sanitize_task_line(base_raw_text: string, patch: SanitizePatch): string
	local work = base_raw_text

	if patch.clean_title ~= nil then
		work = replace_title_preserving_attributes(work, patch.clean_title)
	end
	if patch.priority ~= nil then
		work = sanitize_priority_in_raw_text(work, patch.priority)
	end
	if patch.created ~= nil then
		work = sanitize_date_property(work, patch.created, const.CREATED_EMOJI, task_properties.find_created_span)
	end
	if patch.start_date ~= nil then
		work = sanitize_date_property(work, patch.start_date, const.START_EMOJI, task_properties.find_start_span)
	end
	if patch.scheduled ~= nil then
		work = sanitize_date_property(work, patch.scheduled, const.SCHEDULED_EMOJI, task_properties.find_scheduled_span)
	end
	if patch.due ~= nil then
		work = sanitize_date_property(work, patch.due, const.DUE_EMOJI, task_properties.find_due_span)
	end
	if patch.recurrence ~= nil then
		work = sanitize_value_property(work, patch.recurrence, const.RECURRENCE_EMOJI, task_properties.find_recurrence_span)
	end
	if patch.on_completion ~= nil then
		work = sanitize_value_property(work, patch.on_completion, const.ON_COMPLETION_EMOJI, task_properties.find_on_completion_span)
	end
	if patch.auto_start ~= nil or patch.auto_start_time ~= nil then
		work = sanitize_auto_start_in_raw_text(work, patch.auto_start, patch.auto_start_time)
	end
	if patch.tags ~= nil then
		work = task_sanitize.sanitize_tags_in_raw_text(work, patch.tags)
	elseif patch.tags_add ~= nil or patch.tags_remove ~= nil then
		local merged = merge_incremental_tags(task_properties.extract_tags(work), patch.tags_add, patch.tags_remove)
		work = task_sanitize.sanitize_tags_in_raw_text(work, merged)
	end

	work = apply_lane_and_completed(work, patch)

	if patch.id ~= nil and patch.id ~= "" then
		work = task_sanitize.ensure_id_in_raw_text(work, patch.id)
	end

	return text.collapse(work)
end

return task_sanitize
