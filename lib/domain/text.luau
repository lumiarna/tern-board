--!strict
-- Layer 1: 纯文本工具、空白规范化、日期与标签校验、UTF-8 截断与 ANSI 清理。

local text = {}

local function is_ascii_space(b: number?): boolean
	return b == 32 or (b ~= nil and b >= 9 and b <= 13)
end

function text.trim(s: string): string
	local len = #s
	if len == 0 then
		return ""
	end
	if not is_ascii_space(s:byte(1)) and not is_ascii_space(s:byte(len)) then
		return s
	end
	return s:match("^%s*(.-)%s*$") or ""
end

function text.trim_start(s: string): string
	if #s == 0 then
		return ""
	end
	local b1 = s:byte(1)
	if b1 ~= 32 and b1 ~= 9 then
		return s
	end
	return (s:gsub("^[ \t]+", ""))
end

function text.trim_end(s: string): string
	local len = #s
	if len == 0 then
		return ""
	end
	local bn = s:byte(len)
	if bn ~= 32 and bn ~= 9 then
		return s
	end
	return (s:gsub("[ \t]+$", ""))
end

function text.collapse(s: string): string
	if #s == 0 then
		return ""
	end
	if s:find("  ", 1, true) == nil and s:find("\t", 1, true) == nil then
		return text.trim(s)
	end
	local collapsed = s:gsub("[ \t]+", " ")
	return text.trim(collapsed)
end

function text.starts_with(s: string, prefix: string): boolean
	return s:sub(1, #prefix) == prefix
end

function text.strip_ansi(s: string): string
	return (s:gsub("\27%[[0-9;]*[A-Za-z]", ""))
end

function text.truncate_utf8(s: string, max_bytes: number): string
	local limit = math.floor(max_bytes)
	if #s <= limit then
		return s
	end
	if limit <= 0 then
		return "…"
	end
	local cut = limit
	while cut > 0 do
		local b = string.byte(s, cut)
		-- UTF-8 续字节范围为 10xxxxxx (0x80..0xBF)
		if b < 0x80 or b >= 0xC0 then
			break
		end
		cut -= 1
	end
	-- cut 此时指向最后一个起始字节（或 ASCII）；完整序列落在 limit 内则推进到其末尾，否则回退该起始字节
	if cut > 0 then
		local lead = string.byte(s, cut)
		local seq_len: number? = if lead < 0x80
			then 1
			elseif lead >= 0xC2 and lead <= 0xDF then 2
			elseif lead >= 0xE0 and lead <= 0xEF then 3
			elseif lead >= 0xF0 and lead <= 0xF4 then 4
			else nil
		if seq_len ~= nil and cut + seq_len - 1 <= limit then
			cut = cut + seq_len - 1
		else
			cut -= 1
		end
	end
	local prefix = text.trim(s:sub(1, math.max(0, cut)))
	return prefix .. "…"
end

function text.utf16_len(s: string): number
	local units = 0
	for _, cp in utf8.codes(s) do
		units += if cp > 0xFFFF then 2 else 1
	end
	return units
end

-- 将 0-based UTF-16 code unit 偏移转换为 1-based UTF-8 字节索引（范围 1..#s+1）。
function text.utf16_offset_to_byte(s: string, utf16_offset: number): number
	if utf16_offset <= 0 or #s == 0 then
		return 1
	end
	local units = 0
	for byte_pos, cp in utf8.codes(s) do
		if units >= utf16_offset then
			return byte_pos
		end
		units += if cp > 0xFFFF then 2 else 1
	end
	return #s + 1
end

-- 将 1-based UTF-8 字节索引转换为 0-based UTF-16 code unit 偏移。
function text.byte_to_utf16_offset(s: string, byte_index: number): number
	if byte_index <= 1 or #s == 0 then
		return 0
	end
	local units = 0
	for byte_pos, cp in utf8.codes(s) do
		if byte_pos >= byte_index then
			return units
		end
		units += if cp > 0xFFFF then 2 else 1
	end
	return units
end

-- 按 UTF-16 范围 `[from_u16, to_u16)` 替换为 `insert`，返回新字符串与新 UTF-16 光标位置。
function text.splice_utf16(s: string, from_u16: number, to_u16: number, insert: string): (string, number)
	local a = math.max(0, math.min(from_u16, to_u16))
	local b = math.max(a, to_u16)
	local start_b = text.utf16_offset_to_byte(s, a)
	local end_b = text.utf16_offset_to_byte(s, b)
	local prefix = s:sub(1, start_b - 1)
	local suffix = s:sub(end_b)
	local next_s = prefix .. insert .. suffix
	local next_cursor = text.utf16_len(prefix) + text.utf16_len(insert)
	return next_s, next_cursor
end

function text.step_utf16_left(s: string, cursor_u16: number): number
	if cursor_u16 <= 0 or #s == 0 then
		return 0
	end
	local prev_u16 = 0
	local units = 0
	for _, cp in utf8.codes(s) do
		local w = if cp > 0xFFFF then 2 else 1
		if units >= cursor_u16 then
			return prev_u16
		end
		prev_u16 = units
		units += w
	end
	return prev_u16
end

function text.step_utf16_right(s: string, cursor_u16: number): number
	local total = text.utf16_len(s)
	if cursor_u16 >= total then
		return total
	end
	local units = 0
	for _, cp in utf8.codes(s) do
		local w = if cp > 0xFFFF then 2 else 1
		if units >= cursor_u16 then
			return units + w
		end
		units += w
	end
	return total
end

function text.delete_backward_utf16(s: string, cursor_u16: number): (string, number, boolean)
	if cursor_u16 <= 0 or #s == 0 then
		return s, 0, false
	end
	local prev = text.step_utf16_left(s, cursor_u16)
	local next_s, next_c = text.splice_utf16(s, prev, cursor_u16, "")
	return next_s, next_c, true
end

function text.delete_forward_utf16(s: string, cursor_u16: number): (string, number, boolean)
	local total = text.utf16_len(s)
	if cursor_u16 >= total or #s == 0 then
		return s, total, false
	end
	local nxt = text.step_utf16_right(s, cursor_u16)
	local next_s, next_c = text.splice_utf16(s, cursor_u16, nxt, "")
	return next_s, next_c, true
end

function text.url_encode(s: string): string
	return (s:gsub("([^%w%-%_%.%~])", function(c: string): string
		return string.format("%%%02X", string.byte(c))
	end))
end

function text.url_decode(s: string): string
	local plus_fixed = s:gsub("%+", " ")
	return (plus_fixed:gsub("%%(%x%x)", function(hex: string): string
		local n = tonumber(hex, 16)
		return if n then string.char(n) else ""
	end))
end

function text.format_integer_id(n: number): string
	return string.format("%.0f", n)
end

function text.normalize_session_id(raw: string?): string?
	if type(raw) ~= "string" then
		return nil
	end
	local trimmed = text.trim(raw)
	if trimmed == "" then
		return nil
	end
	return trimmed:lower()
end

-- 严格规范化标签名（去除可选单个前缀 `#`，要求非空且不含空白或重复 `#`）
function text.clean_tag_name(raw: string): string?
	local trimmed = text.trim(raw)
	if trimmed:sub(1, 1) == "#" then
		trimmed = text.trim(trimmed:sub(2))
	end
	if trimmed == "" or trimmed:sub(1, 1) == "#" or trimmed:match("%s") ~= nil then
		return nil
	end
	return trimmed
end

-- 规范化为小写标签键（不允许 `#` 与标签正文之间夹杂空白，兼容 schema 严格校验）
function text.normalize_tag_key(raw: string): string?
	local trimmed = text.trim(raw)
	if trimmed:sub(1, 1) == "#" then
		trimmed = trimmed:sub(2)
	end
	if trimmed == "" or trimmed:sub(1, 1) == "#" or trimmed:match("%s") ~= nil then
		return nil
	end
	return trimmed:lower()
end

function text.split_lines(s: string): { string }
	if s == "" then
		return {}
	end
	local out: { string } = {}
	local pos = 1
	local len = #s
	while pos <= len do
		local nl = s:find("\n", pos, true)
		if not nl then
			local last = s:sub(pos):gsub("\r$", "")
			table.insert(out, last)
			break
		end
		local line = s:sub(pos, nl - 1):gsub("\r$", "")
		table.insert(out, line)
		pos = nl + 1
	end
	return out
end

function text.is_valid_date_yyyy_mm_dd(d: string): boolean
	local y_s, m_s, d_s = d:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
	if not y_s or not m_s or not d_s then
		return false
	end
	local y = tonumber(y_s)
	local m = tonumber(m_s)
	local day = tonumber(d_s)
	if not y or not m or not day then
		return false
	end
	if m < 1 or m > 12 or day < 1 or day > 31 then
		return false
	end
	local max_days = 31
	if m == 4 or m == 6 or m == 9 or m == 11 then
		max_days = 30
	elseif m == 2 then
		local is_leap = (y % 4 == 0 and y % 100 ~= 0) or (y % 400 == 0)
		max_days = if is_leap then 29 else 28
	end
	return day <= max_days
end

local function strip_leading_hash_lower(raw: string): string
	local normalized = text.trim(raw):lower()
	if normalized:sub(1, 1) == "#" then
		return normalized:sub(2)
	end
	return normalized
end

-- Task-Board `ScanningFilterer.ts:matchTagsWithWildcards` 语义：
-- 1. 大小写不敏感，剥离前导 `#`。
-- 2. 无 `*` 时匹配精确 `<tag>` 或层级子标签 `<tag>/...`。
-- 3. 含 `*` 时将 `*` 翻译为 `.+`（至少匹配 1 个字符）。
local function compile_single_tag_matcher(filter_tag: string): ((user_tag: string) -> boolean)?
	local pat = strip_leading_hash_lower(filter_tag)
	if pat == "" then
		return nil
	end

	if pat:find("*", 1, true) == nil then
		local prefix = pat .. "/"
		local prefix_len = #prefix
		return function(raw_user_tag: string): boolean
			local ut = strip_leading_hash_lower(raw_user_tag)
			return ut == pat or ut:sub(1, prefix_len) == prefix
		end
	end

	local lua_pat = pat:gsub("([%^%$%(%)%%%.%[%]%+%-%?])", "%%%1"):gsub("%*", ".+")
	local anchored = "^" .. lua_pat .. "$"
	return function(raw_user_tag: string): boolean
		return strip_leading_hash_lower(raw_user_tag):match(anchored) ~= nil
	end
end

function text.match_tags_with_wildcards(
	settings_tags: string | { string } | nil,
	user_input_tags: string | { string } | nil
): { string }?
	if not settings_tags or not user_input_tags then
		return nil
	end
	local settings_arr: { string } = if type(settings_tags) == "table"
		then settings_tags
		else { settings_tags :: string }
	local user_arr: { string } = if type(user_input_tags) == "table"
		then user_input_tags
		else { user_input_tags :: string }

	local matchers: { (string) -> boolean } = {}
	for _, st in ipairs(settings_arr) do
		if type(st) == "string" then
			local m = compile_single_tag_matcher(st)
			if m then
				table.insert(matchers, m)
			end
		end
	end
	if #matchers == 0 then
		return nil
	end

	local matches: { string } = {}
	for _, ut in ipairs(user_arr) do
		if type(ut) == "string" then
			for _, m in ipairs(matchers) do
				if m(ut) then
					table.insert(matches, ut)
					break
				end
			end
		end
	end

	return if #matches > 0 then matches else nil
end

function text.match_tag_filter(filter_tag: string?, candidate_tags: { string }): boolean
	if not filter_tag or text.trim(filter_tag) == "" then
		return true
	end
	return text.match_tags_with_wildcards(filter_tag, candidate_tags) ~= nil
end

function text.matches_any_tag(patterns: { string }?, candidate_tags: { string }): boolean
	if not patterns or #patterns == 0 then
		return false
	end
	return text.match_tags_with_wildcards(patterns, candidate_tags) ~= nil
end

function text.matches_sync_tag_filter(
	include_tag: string?,
	exclude_tags: { string }?,
	candidate_tags: { string }
): boolean
	if not text.match_tag_filter(include_tag, candidate_tags) then
		return false
	end
	if text.matches_any_tag(exclude_tags, candidate_tags) then
		return false
	end
	return true
end

function text.add_unique_tag(list: { string }, raw_tag: string)
	local clean = text.clean_tag_name(raw_tag)
	if not clean then
		return
	end
	local lower = clean:lower()
	for _, existing in ipairs(list) do
		if existing:lower() == lower then
			return
		end
	end
	table.insert(list, clean)
end

function text.default_branch_for_card(task_id: string?, id_key: string): string
	if type(task_id) == "string" and task_id ~= "" then
		return task_id
	end
	return id_key:upper()
end

return text
