--!strict
-- Layer 2: 13 项标准 Emoji 内联属性解析器（遵循 Obsidian Tasks 规范）、Span 查找原语、标签提取与 clean_title 剥离器。

local const = require("./const")
local text = require("./text")

local task_properties = {}

export type TaskProperties = {
	status: string?,
	priority: string?,
	created: string?,
	start_date: string?,
	scheduled: string?,
	due: string?,
	tags: { string },
	depends_on: string?,
	recurrence: string?,
	on_completion: string?,
	completion: string?,
	cancelled_date: string?,
	id: string?,
	id_key: string?,
	id_status: "valid" | "missing" | "invalid",
	invalid_id: string?,
	auto_start: boolean,
	auto_start_time: string?,
	model: string?,
	clean_title: string,
}

export type SpanFinder = (string) -> (number?, number?, ...any)

local TAG_BODY_PAT = "[^ !@#$%%^&*(),.%?\":{}|<>]+"

-- 优先级 Emoji 映射
local PRIORITY_MAP: { [string]: string } = {
	[const.PRIORITY_HIGHEST_EMOJI] = "1",
	[const.PRIORITY_HIGH_EMOJI] = "2",
	[const.PRIORITY_MEDIUM_EMOJI] = "3",
	[const.PRIORITY_LOW_EMOJI] = "4",
	[const.PRIORITY_LOWEST_EMOJI] = "5",
}

local CREATED_EMOJIS: { string } = { const.CREATED_EMOJI }
local START_EMOJIS: { string } = { const.START_EMOJI }
local SCHEDULED_EMOJIS: { string } = { const.SCHEDULED_EMOJI, const.SCHEDULED_ALT_EMOJI }
local DUE_EMOJIS: { string } = { const.DUE_EMOJI, const.DUE_ALT1_EMOJI, const.DUE_ALT2_EMOJI }
local DONE_EMOJIS: { string } = { const.DONE_EMOJI }
local CANCELLED_EMOJIS: { string } = { const.CANCELLED_EMOJI }

local BOUNDARY_EMOJIS: { string } = {
	const.PRIORITY_HIGHEST_EMOJI,
	const.PRIORITY_HIGH_EMOJI,
	const.PRIORITY_MEDIUM_EMOJI,
	const.PRIORITY_LOW_EMOJI,
	const.PRIORITY_LOWEST_EMOJI,
	const.CREATED_EMOJI,
	const.START_EMOJI,
	const.SCHEDULED_EMOJI,
	const.SCHEDULED_ALT_EMOJI,
	const.DUE_EMOJI,
	const.DUE_ALT1_EMOJI,
	const.DUE_ALT2_EMOJI,
	const.DONE_EMOJI,
	const.CANCELLED_EMOJI,
	const.DEPENDS_EMOJI,
	const.RECURRENCE_EMOJI,
	const.ON_COMPLETION_EMOJI,
	const.ID_EMOJI,
	const.AUTO_START_EMOJI,
	const.MODEL_EMOJI,
}

-- ============================================================================
-- Emoji 与字符串 Span 原语
-- ============================================================================

-- 跳过紧随 Emoji 后的可选变体选择符 U+FE0E / U+FE0F
function task_properties.after_emoji_index(s: string, emoji_start: number, emoji_len: number): number
	local after = emoji_start + emoji_len
	if s:byte(after) == 239 then
		local next_seq = s:sub(after, after + 2)
		if next_seq == const.VAR_SEL_16 or next_seq == const.VAR_SEL_15 then
			return after + 3
		end
	end
	return after
end

-- 从 `init` 开始查找指定 Emoji，返回 (起始索引, 变体选择符后索引)
function task_properties.find_emoji(s: string, emoji: string, init: number?): (number?, number?)
	local idx = s:find(emoji, init or 1, true)
	if not idx then
		return nil, nil
	end
	return idx, task_properties.after_emoji_index(s, idx, #emoji)
end

-- 查找候选 Emoji 列表中最早出现的一项
function task_properties.find_any_emoji(
	s: string,
	emojis: { string },
	init: number?
): (number?, number?, string?)
	local best_s: number? = nil
	local best_e: number? = nil
	local best_em: string? = nil
	for _, em in ipairs(emojis) do
		local st, en = task_properties.find_emoji(s, em, init)
		if st and en and (best_s == nil or st < (best_s :: number)) then
			best_s = st
			best_e = en
			best_em = em
		end
	end
	return best_s, best_e, best_em
end

-- 移除区间 [span_start, span_end]，并避免两侧残留双空格
function task_properties.remove_span(s: string, span_start: number, span_end: number): string
	local before = s:sub(1, span_start - 1)
	local after_start = span_end + 1
	local blen = #before
	if blen > 0 then
		local b_last = before:byte(blen)
		if b_last == 32 or b_last == 9 then
			local slen = #s
			while after_start <= slen do
				local ab = s:byte(after_start)
				if ab == 32 or ab == 9 then
					after_start += 1
				else
					break
				end
			end
		end
	end
	return before .. s:sub(after_start)
end

function task_properties.replace_span(
	s: string,
	span_start: number,
	span_end: number,
	replacement: string
): string
	return s:sub(1, span_start - 1) .. replacement .. s:sub(span_end + 1)
end

-- ============================================================================
-- 13 项标准 Emoji 内联属性 Span 查找器（严格对齐 Obsidian Tasks 规范）
-- ============================================================================

local function is_date_end_boundary(s: string, after_idx: number): boolean
	local b = s:byte(after_idx)
	if b == nil or b == 32 or b == 9 or b == 10 or b == 13 then
		return true
	end
	if b >= 128 then
		for i = 1, #BOUNDARY_EMOJIS do
			local em = BOUNDARY_EMOJIS[i]
			if s:sub(after_idx, after_idx + #em - 1) == em then
				return true
			end
		end
	end
	return false
end

-- 通用日期类单 Token 属性查找器（用于 created / start / scheduled / due / completion / cancelled）
-- 对齐 Obsidian Tasks DefaultTaskSerializer.ts：Emoji 后允许可选空格 `' *'`，值为精确 `YYYY-MM-DD`，
-- 并在第 10 个日期字符后将空白、行尾或紧邻的受支持属性 Emoji 视为合法边界（继续拒绝 `T…` 等后缀）。
local function find_date_property_span(s: string, emojis: { string }): (number?, number?, string?)
	local pos = 1
	local slen = #s
	while pos <= slen do
		local em_s, em_after = task_properties.find_any_emoji(s, emojis, pos)
		if not em_s or not em_after then
			break
		end
		local tok_start = em_after
		while tok_start <= slen and s:byte(tok_start) == 32 do
			tok_start += 1
		end
		local date_end = tok_start + 9
		if date_end <= slen then
			local cand = s:sub(tok_start, date_end)
			if text.is_valid_date_yyyy_mm_dd(cand) and is_date_end_boundary(s, date_end + 1) then
				return em_s, date_end, cand
			end
		end
		pos = em_after
	end
	return nil, nil, nil
end

-- 2. Priority: (🔺|⏫|🔼|🔽|⏬)\uFE0F?
function task_properties.find_priority_span(s: string): (number?, number?, string?)
	local st, en, em = task_properties.find_any_emoji(s, const.PRIORITY_EMOJIS, 1)
	if st and en and em then
		return st, en - 1, PRIORITY_MAP[em] or em
	end
	return nil, nil, nil
end

-- 4. createdDate: ➕ *YYYY-MM-DD
function task_properties.find_created_span(s: string): (number?, number?, string?)
	return find_date_property_span(s, CREATED_EMOJIS)
end

-- 5. startDate: 🛫 *YYYY-MM-DD
function task_properties.find_start_span(s: string): (number?, number?, string?)
	return find_date_property_span(s, START_EMOJIS)
end

-- 6. scheduledDate: (⏳|⌛) *YYYY-MM-DD
function task_properties.find_scheduled_span(s: string): (number?, number?, string?)
	return find_date_property_span(s, SCHEDULED_EMOJIS)
end

-- 7. due: (📅|📆|🗓) *YYYY-MM-DD
function task_properties.find_due_span(s: string): (number?, number?, string?)
	return find_date_property_span(s, DUE_EMOJIS)
end

-- 8. completion (completed): ✅ *YYYY-MM-DD
function task_properties.find_completion_span(s: string): (number?, number?, string?)
	return find_date_property_span(s, DONE_EMOJIS)
end

-- 10. cancelledDate: ❌ *YYYY-MM-DD
function task_properties.find_cancelled_span(s: string): (number?, number?, string?)
	return find_date_property_span(s, CANCELLED_EMOJIS)
end

-- 11. dependsOn: ⛔ *<id1>[, <id2>...]
function task_properties.find_depends_on_span(s: string): (number?, number?, string?)
	local pos = 1
	local slen = #s
	while pos <= slen do
		local em_s, em_after = task_properties.find_emoji(s, const.DEPENDS_EMOJI, pos)
		if not em_s or not em_after then
			break
		end
		local tail = s:sub(em_after)
		local m_s, m_e, m_val = tail:find("^ *([A-Za-z0-9%-_]+)")
		if m_s and m_e and m_val then
			local cur_end = m_e
			while true do
				local c_s, c_e = tail:find("^ *, *[A-Za-z0-9%-_]+", cur_end + 1)
				if c_s and c_e then
					cur_end = c_e
				else
					break
				end
			end
			return em_s, em_after + cur_end - 1, text.trim(tail:sub(m_s, cur_end))
		end
		pos = em_after
	end
	return nil, nil, nil
end

local function starts_with_boundary_emoji(s: string, pos: number): boolean
	for _, em in ipairs(BOUNDARY_EMOJIS) do
		if s:sub(pos, pos + #em - 1) == em then
			return true
		end
	end
	return false
end

local function is_token_boundary(s: string, next_pos: number): boolean
	if next_pos > #s then
		return true
	end
	local b = s:byte(next_pos)
	if b == 32 or b == 9 or b == 13 or b == 10 then
		return true
	end
	return starts_with_boundary_emoji(s, next_pos)
end

-- 12. recurrence: 🔁 *<英文规则>（要求后接空白/行尾/属性 Emoji 边界，严禁截断 `when done-ish` 等后缀）
function task_properties.find_recurrence_span(s: string): (number?, number?, string?)
	local pos = 1
	local slen = #s
	while pos <= slen do
		local em_s, em_after = task_properties.find_emoji(s, const.RECURRENCE_EMOJI, pos)
		if not em_s or not em_after then
			break
		end
		local tail = s:sub(em_after)
		local m_s, m_e, m_val = tail:find("^ *([A-Za-z0-9, !]+)")
		if m_s and m_e and m_val then
			local trimmed_val = text.trim(m_val)
			local trailing_spaces = #(m_val:match("[ ]*$") or "")
			if trimmed_val ~= "" and (trailing_spaces > 0 or is_token_boundary(tail, m_e + 1)) then
				return em_s, em_after + m_e - 1 - trailing_spaces, trimmed_val
			end
		end
		pos = em_after
	end
	return nil, nil, nil
end

-- 13. onCompletion: 🏁 *<完整值令牌>（要求完整值令牌与空白/属性边界，严禁把 `🏁 delete-later` 截断误判为 `delete`）
function task_properties.find_on_completion_span(s: string): (number?, number?, string?)
	local pos = 1
	local slen = #s
	while pos <= slen do
		local em_s, em_after = task_properties.find_emoji(s, const.ON_COMPLETION_EMOJI, pos)
		if not em_s or not em_after then
			break
		end
		local tail = s:sub(em_after)
		local m_s, m_e, m_val = tail:find("^ *([A-Za-z][\33-\126]*)")
		if m_s and m_e and m_val and is_token_boundary(tail, m_e + 1) then
			return em_s, em_after + m_e - 1, m_val
		end
		pos = em_after
	end
	return nil, nil, nil
end

local function classify_id_token(raw_tok: string): ("valid" | "invalid", string?, string?, string?)
	local tok = text.trim(raw_tok)
	if #tok > 0 and #tok <= 32 and tok:match("^[A-Za-z0-9][A-Za-z0-9_%-]*$") ~= nil then
		return "valid", tok, tok:lower(), nil
	end
	return "invalid", nil, nil, tok
end

-- 校验并归一化 24 小时制时刻（容忍 `H:MM`，归一化为 `HH:MM`；不合法返回 nil）
function task_properties.normalize_auto_start_time(raw: string?): string?
	if type(raw) ~= "string" then
		return nil
	end
	local trimmed = text.trim(raw)
	local hs, ms = trimmed:match("^(%d%d?):(%d%d)$")
	if not hs or not ms then
		return nil
	end
	local h = tonumber(hs)
	local m = tonumber(ms)
	if h == nil or m == nil or h < 0 or h > 23 or m < 0 or m > 59 then
		return nil
	end
	return string.format("%02d:%02d", h, m)
end

-- 将 `🏁` 完成动作语义归一化为 Obsidian Tasks 标准 `keep` / `delete`（未知值一律按 `keep` 处理）
function task_properties.normalize_on_completion(raw: string?): "keep" | "delete"
	if type(raw) == "string" and text.trim(raw):lower() == "delete" then
		return "delete"
	end
	return "keep"
end

-- 16. auto_start: ⚡\uFE0F?( [H]H:MM)?（标题行自动启动会话标记及可选 24 小时制触发时刻）
-- 返回 `(start, end, normalized_hhmm_or_empty)`：空串表示裸 `⚡`（不吞并非法时间或后续标题）
function task_properties.find_auto_start_span(s: string): (number?, number?, string?)
	local em_s, em_after = task_properties.find_emoji(s, const.AUTO_START_EMOJI, 1)
	if not em_s or not em_after then
		return nil, nil, nil
	end
	local tail = s:sub(em_after)
	local m_s, m_e, hs, ms = tail:find("^[ \t]*(%d%d?):(%d%d)")
	if m_s and m_e and hs and ms then
		local next_b = tail:byte(m_e + 1)
		if next_b == nil or next_b == 32 or next_b == 9 or next_b == 13 or next_b == 10 then
			local norm = task_properties.normalize_auto_start_time(hs .. ":" .. ms)
			if norm ~= nil then
				return em_s, em_after + m_e - 1, norm
			end
		end
	end
	return em_s, em_after - 1, ""
end

-- 17. model: 🤖\uFE0F? <model>（标题行模型/角色覆盖标记，不吞并后续 #tag、Dataview/Native 属性或其他 emoji）
function task_properties.find_model_span(s: string): (number?, number?, string?)
	local em_s, em_after = task_properties.find_emoji(s, const.MODEL_EMOJI, 1)
	if not em_s or not em_after then
		return nil, nil, nil
	end
	local tail = s:sub(em_after)
	local tok_s, tok_e, tok = tail:find("^[ \t]*([\33-\126]+)")
	if tok_s and tok_e and tok and tok ~= "" then
		local first = tok:sub(1, 1)
		if first ~= "#" and first ~= "[" and first ~= "@" then
			return em_s, em_after + tok_e - 1, tok
		end
	end
	return em_s, em_after - 1, ""
end

-- 9. id: 🆔 *<id>（对齐 Obsidian Tasks DefaultTaskSerializer.ts，允许可选空格）
function task_properties.find_id_span(
	s: string
): (number?, number?, "valid" | "missing" | "invalid", string?, string?, string?)
	local em_s, em_after = task_properties.find_emoji(s, const.ID_EMOJI, 1)
	if em_s and em_after then
		local tok_start = em_after
		local slen = #s
		while tok_start <= slen do
			local b = s:byte(tok_start)
			if b == 32 or b == 9 then
				tok_start += 1
			else
				break
			end
		end
		local tok_s, tok_e = s:find("[^ \t\r\n]+", tok_start)
		if tok_s ~= tok_start or not tok_e then
			return em_s, em_after - 1, "invalid", nil, nil, ""
		end
		local tok = s:sub(tok_s, tok_e)
		local status, valid_id, id_key, invalid_id = classify_id_token(tok)
		return em_s, tok_e, status, valid_id, id_key, invalid_id
	end

	return nil, nil, "missing", nil, nil, nil
end

-- ============================================================================
-- 标签提取与 HTML 高亮包装清理
-- ============================================================================

function task_properties.strip_html_highlight_wrappers(s: string): string
	if s:find("<", 1, true) == nil then
		return s
	end
	return (s:gsub("</?mark[^>]*>", ""):gsub("</?font[^>]*>", ""))
end

-- 从 `init` 起查找下一个符合 `(^|\s)#tag` 的标签区间与标签名
function task_properties.find_next_tag_span(s: string, init: number): (number?, number?, string?)
	if init == 1 then
		local st, en, tag_name = s:find("^#(" .. TAG_BODY_PAT .. ")")
		if st and en and tag_name then
			return st, en, tag_name
		end
	end
	local wst, wen, wtag = s:find("[%s]#(" .. TAG_BODY_PAT .. ")", init)
	if wst and wen and wtag then
		return wst + 1, wen, wtag
	end
	return nil, nil, nil
end

function task_properties.extract_tags(raw_text: string): { string }
	if raw_text:find("#", 1, true) == nil then
		return {}
	end
	local cleaned = task_properties.strip_html_highlight_wrappers(raw_text)
	local tags: { string } = {}
	local seen: { [string]: boolean } = {}
	local padded = " " .. cleaned
	for tag in padded:gmatch("[%s]#(" .. TAG_BODY_PAT .. ")") do
		local lower = tag:lower()
		if not seen[lower] then
			seen[lower] = true
			table.insert(tags, tag)
		end
	end
	return tags
end

function task_properties.strip_all_tags(s: string): string
	local out = task_properties.strip_html_highlight_wrappers(s)
	if out:find("#", 1, true) == nil then
		return out
	end
	local search_pos = 1
	while search_pos <= #out do
		local st, en = task_properties.find_next_tag_span(out, search_pos)
		if not st or not en then
			break
		end
		out = task_properties.remove_span(out, st, en)
		if out:find("#", math.max(1, st - 1), true) == nil then
			break
		end
		search_pos = math.max(1, st - 1)
	end
	return out
end

function task_properties.raw_text_has_tag(raw_text: string, tag_key: string): boolean
	local clean = text.clean_tag_name(tag_key)
	if not clean then
		return false
	end
	return text.match_tag_filter(clean, task_properties.extract_tags(raw_text))
end

-- ============================================================================
-- 快捷单属性查询与全量 13 属性解析
-- ============================================================================

function task_properties.parse_id_from_text(
	raw_text: string
): ("valid" | "missing" | "invalid", string?, string?, string?)
	local _, _, status, id, id_key, invalid_id = task_properties.find_id_span(raw_text)
	return status, id, id_key, invalid_id
end

function task_properties.parse_created_from_text(raw_text: string): string?
	local _, _, val = task_properties.find_created_span(raw_text)
	return val
end

function task_properties.parse_done_date_from_text(raw_text: string): string?
	local _, _, val = task_properties.find_completion_span(raw_text)
	return val
end

-- 按出现顺序收集整行中的所有内联属性及 `#tag` 区间（用于替换标题时保序保留属性）
function task_properties.collect_inline_property_spans(
	raw: string
): { { s: number, e: number, tok: string } }
	local list: { { s: number, e: number, tok: string } } = {}
	local finders: { SpanFinder } = {
		task_properties.find_priority_span,
		task_properties.find_created_span,
		task_properties.find_start_span,
		task_properties.find_scheduled_span,
		task_properties.find_due_span,
		task_properties.find_depends_on_span,
		task_properties.find_recurrence_span,
		task_properties.find_on_completion_span,
		task_properties.find_completion_span,
		task_properties.find_cancelled_span,
		task_properties.find_auto_start_span,
		task_properties.find_model_span,
		task_properties.find_id_span,
	}

	for _, finder in ipairs(finders) do
		local temp = raw
		local offset = 0
		while true do
			local st, en = finder(temp)
			if not st or not en then
				break
			end
			local orig_s = st + offset
			local orig_e = en + offset
			table.insert(list, { s = orig_s, e = orig_e, tok = raw:sub(orig_s, orig_e) })
			offset = orig_e
			temp = raw:sub(offset + 1)
		end
	end

	local tpos = 1
	while tpos <= #raw do
		local st, en = task_properties.find_next_tag_span(raw, tpos)
		if not st or not en then
			break
		end
		table.insert(list, { s = st, e = en, tok = raw:sub(st, en) })
		tpos = en + 1
	end

	table.sort(list, function(a, b)
		return a.s < b.s
	end)
	return list
end

-- 若调用方传入完整任务行，先剥离前导 `- [.] ` 或 `1. [.] `
local function strip_leading_task_prefix(raw_text: string, status_char: string?): (string, string?)
	if raw_text:find("[", 1, true) == nil then
		return raw_text, status_char
	end
	local b1 = raw_text:byte(1)
	if
		b1 ~= 32
		and b1 ~= 9
		and b1 ~= 62
		and b1 ~= 45
		and b1 ~= 42
		and b1 ~= 43
		and not (b1 ~= nil and b1 >= 48 and b1 <= 57)
	then
		return raw_text, status_char
	end
	local _, _, cb_in_line, after_cb = raw_text:find("^[ \t>]*[-*+] +%[(.)%][ \t]*(.*)$")
	if not cb_in_line then
		_, _, cb_in_line, after_cb = raw_text:find("^[ \t>]*%d+[%.%)] +%[(.)%][ \t]*(.*)$")
	end
	if cb_in_line and after_cb then
		return after_cb, status_char or cb_in_line
	end
	return raw_text, status_char
end

local function contains_any_emoji(s: string, emojis: { string }): boolean
	for i = 1, #emojis do
		if s:find(emojis[i], 1, true) ~= nil then
			return true
		end
	end
	return false
end

local function extract_and_strip_id(
	work: string
): (string, "valid" | "missing" | "invalid", string?, string?, string?)
	local id_status: "valid" | "missing" | "invalid" = "missing"
	local id: string? = nil
	local id_key: string? = nil
	local invalid_id: string? = nil

	while work:find(const.ID_EMOJI, 1, true) ~= nil do
		local st, en, st_kind, tok, key, inv = task_properties.find_id_span(work)
		if not st or not en then
			break
		end
		if id_status == "missing" then
			id_status = st_kind
			id = tok
			id_key = key
			invalid_id = inv
		end
		work = task_properties.remove_span(work, st, en)
	end

	return work, id_status, id, id_key, invalid_id
end

local function extract_and_strip_property(
	work: string,
	finder: (string) -> (number?, number?, string?),
	emoji: string
): (string, string?)
	local first_val: string? = nil
	while true do
		local st, en, val = finder(work)
		if not st or not en then
			break
		end
		if first_val == nil then
			first_val = val
		end
		work = task_properties.remove_span(work, st, en)
		if work:find(emoji, 1, true) == nil then
			break
		end
	end
	return work, first_val
end

local function extract_and_strip_property_emojis(
	work: string,
	finder: (string) -> (number?, number?, string?),
	emojis: { string }
): (string, string?)
	local first_val: string? = nil
	while true do
		local st, en, val = finder(work)
		if not st or not en then
			break
		end
		if first_val == nil then
			first_val = val
		end
		work = task_properties.remove_span(work, st, en)
		if not contains_any_emoji(work, emojis) then
			break
		end
	end
	return work, first_val
end

-- 提取全部 13 项标准 Emoji 属性，并产出无元数据残留的 `clean_title`
function task_properties.parse_properties(raw_text: string, status_char: string?): TaskProperties
	local work, resolved_status = strip_leading_task_prefix(raw_text, status_char)

	local id_status: "valid" | "missing" | "invalid" = "missing"
	local id: string? = nil
	local id_key: string? = nil
	local invalid_id: string? = nil
	if work:find(const.ID_EMOJI, 1, true) ~= nil then
		work, id_status, id, id_key, invalid_id = extract_and_strip_id(work)
	end

	local completion: string? = nil
	local cancelled_date: string? = nil
	local on_completion: string? = nil
	local recurrence: string? = nil
	local depends_on: string? = nil
	local due: string? = nil
	local scheduled: string? = nil
	local start_date: string? = nil
	local created: string? = nil
	local priority: string? = nil
	local auto_start_tok: string? = nil
	local model_val: string? = nil

	if work:find(const.DONE_EMOJI, 1, true) ~= nil then
		work, completion = extract_and_strip_property(work, task_properties.find_completion_span, const.DONE_EMOJI)
	end
	if work:find(const.CANCELLED_EMOJI, 1, true) ~= nil then
		work, cancelled_date = extract_and_strip_property(work, task_properties.find_cancelled_span, const.CANCELLED_EMOJI)
	end
	if work:find(const.ON_COMPLETION_EMOJI, 1, true) ~= nil then
		work, on_completion = extract_and_strip_property(work, task_properties.find_on_completion_span, const.ON_COMPLETION_EMOJI)
	end
	if work:find(const.RECURRENCE_EMOJI, 1, true) ~= nil then
		work, recurrence = extract_and_strip_property(work, task_properties.find_recurrence_span, const.RECURRENCE_EMOJI)
	end
	if work:find(const.DEPENDS_EMOJI, 1, true) ~= nil then
		work, depends_on = extract_and_strip_property(work, task_properties.find_depends_on_span, const.DEPENDS_EMOJI)
	end
	if contains_any_emoji(work, DUE_EMOJIS) then
		work, due = extract_and_strip_property_emojis(work, task_properties.find_due_span, DUE_EMOJIS)
	end
	if contains_any_emoji(work, SCHEDULED_EMOJIS) then
		work, scheduled = extract_and_strip_property_emojis(work, task_properties.find_scheduled_span, SCHEDULED_EMOJIS)
	end
	if work:find(const.START_EMOJI, 1, true) ~= nil then
		work, start_date = extract_and_strip_property(work, task_properties.find_start_span, const.START_EMOJI)
	end
	if work:find(const.CREATED_EMOJI, 1, true) ~= nil then
		work, created = extract_and_strip_property(work, task_properties.find_created_span, const.CREATED_EMOJI)
	end
	if contains_any_emoji(work, const.PRIORITY_EMOJIS) then
		work, priority = extract_and_strip_property_emojis(work, task_properties.find_priority_span, const.PRIORITY_EMOJIS)
	end
	if work:find(const.AUTO_START_EMOJI, 1, true) ~= nil then
		work, auto_start_tok = extract_and_strip_property(work, task_properties.find_auto_start_span, const.AUTO_START_EMOJI)
	end
	if work:find(const.MODEL_EMOJI, 1, true) ~= nil then
		work, model_val = extract_and_strip_property(work, task_properties.find_model_span, const.MODEL_EMOJI)
	end

	local tags = task_properties.extract_tags(work)
	work = task_properties.strip_all_tags(work)

	return {
		status = resolved_status,
		priority = priority,
		created = created,
		start_date = start_date,
		scheduled = scheduled,
		due = due,
		tags = tags,
		depends_on = depends_on,
		recurrence = recurrence,
		on_completion = on_completion,
		completion = completion,
		cancelled_date = cancelled_date,
		id = id,
		id_key = id_key,
		id_status = id_status,
		invalid_id = invalid_id,
		auto_start = auto_start_tok ~= nil,
		auto_start_time = if auto_start_tok ~= nil and auto_start_tok ~= "" then auto_start_tok else nil,
		model = model_val,
		clean_title = text.collapse(work),
	}
end

function task_properties.clean_title(raw_text: string): string
	return task_properties.parse_properties(raw_text, nil).clean_title
end

-- 校验 `🤖 <model>` 标识语法（供任务属性解析与 `command_env.build_omp_start_command` 共享单一事实源）
function task_properties.validate_model_spec(model: string?): (boolean, string?)
	if model == nil then
		return true, nil
	end
	local trimmed = text.trim(model)
	if trimmed == "" then
		return false, "模型标记 " .. const.MODEL_EMOJI .. " 缺少模型名称或角色。"
	end
	if
		#trimmed > 128
		or trimmed:sub(-1) == ":"
		or trimmed:match("^[A-Za-z0-9][A-Za-z0-9._/@:%-]*$") == nil
	then
		return false, "模型标识非法：" .. trimmed
	end
	return true, nil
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

-- 看板与任务选择器共享的统一确定性排序规则：
-- 1. completed（✅）降序  2. due（📅）升序  3. priority 升序（无优先级按 3.5 计）
-- 4. scheduled（⏳）升序（无值优先）  5. start_date（🛫）升序（无值优先）
-- 6. created（➕）降序  7. id_key 降序（纯数字按数值降序且优先于非纯数字，非纯数字按字符串降序）
function task_properties.compare_cards<T>(a: T, b: T): boolean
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

return task_properties
