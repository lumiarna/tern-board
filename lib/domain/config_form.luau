--!strict
-- Layer 2 (COLA domain): `.tern/mdboard.json` 配置表单草稿模型、同源校验、无损合并与确定性 JSON 编码（零 `tern.*` 耦合）。

local config = require("./config")
local path_util = require("./path_util")
local text = require("./text")

local config_form = {}

export type ScanPathRow = {
	id: number,
	value: string,
}

export type TagSessionRow = {
	id: number,
	orig_key: string?,
	tag: string,
	session: string,
	cwd: string,
}

export type ConfigFormDraft = {
	scan_paths: { ScanPathRow },
	inbox_path: string,
	scan_interval: string,
	default_tag: string,
	exclude_tags: { string },
	agent_cwd: string,
	tag_sessions: { TagSessionRow },
	next_row_id: number,
}

export type LoadStatus = "missing" | "ok" | "corrupt"

export type LoadResult = {
	status: LoadStatus,
	draft: ConfigFormDraft,
	raw_root: { [string]: any }?,
	empty_array_paths: { [string]: boolean },
	parse_error: string?,
}

export type TagSessionRowError = {
	tag: string?,
	session: string?,
	cwd: string?,
}

export type ValidationOptions = {
	root: string,
	home: string,
	file_exists: ((string) -> boolean)?,
	is_existing_dir: ((string) -> boolean)?,
}

export type ValidationResult = {
	has_errors: boolean,
	scan_paths_error: string?,
	scan_path_errors: { [number]: string },
	scan_path_warnings: { [number]: string },
	inbox_path_error: string?,
	inbox_path_warning: string?,
	scan_interval_error: string?,
	default_tag_error: string?,
	exclude_tags_error: string?,
	exclude_tags_warning: string?,
	agent_cwd_warning: string?,
	tag_session_errors: { [number]: TagSessionRowError },
	tag_session_warnings: { [number]: string },
	tag_sessions_conflict_error: string?,
}

local function deep_copy(val: any): any
	if type(val) ~= "table" then
		return val
	end
	local out: { [any]: any } = {}
	for k, v in pairs(val) do
		out[k] = deep_copy(v)
	end
	return out
end

function config_form.empty_draft(): ConfigFormDraft
	return {
		scan_paths = { { id = 1, value = "" } },
		inbox_path = "TASKS.md",
		scan_interval = "",
		default_tag = "",
		exclude_tags = {},
		agent_cwd = "",
		tag_sessions = {},
		next_row_id = 2,
	}
end

function config_form.clone_draft(src: ConfigFormDraft): ConfigFormDraft
	local sp: { ScanPathRow } = {}
	for _, r in ipairs(src.scan_paths) do
		table.insert(sp, { id = r.id, value = r.value })
	end
	local ex: { string } = {}
	for _, t in ipairs(src.exclude_tags) do
		table.insert(ex, t)
	end
	local ts: { TagSessionRow } = {}
	for _, r in ipairs(src.tag_sessions) do
		table.insert(ts, { id = r.id, orig_key = r.orig_key, tag = r.tag, session = r.session, cwd = r.cwd })
	end
	return {
		scan_paths = sp,
		inbox_path = src.inbox_path,
		scan_interval = src.scan_interval,
		default_tag = src.default_tag,
		exclude_tags = ex,
		agent_cwd = src.agent_cwd,
		tag_sessions = ts,
		next_row_id = src.next_row_id,
	}
end

local function scan_empty_array_paths(raw: string): { [string]: boolean }
	local out: { [string]: boolean } = {}
	local len = #raw
	local pos = 1

	local function skip_ws()
		while pos <= len do
			local b = string.byte(raw, pos)
			if b == 32 or b == 9 or b == 10 or b == 13 then
				pos += 1
			else
				break
			end
		end
	end

	local function read_string(): string?
		if string.byte(raw, pos) ~= 34 then
			return nil
		end
		pos += 1
		local buf: { string } = {}
		while pos <= len do
			local b = string.byte(raw, pos)
			if b == 34 then
				pos += 1
				return table.concat(buf)
			elseif b == 92 then
				pos += 1
				if pos > len then
					return nil
				end
				local esc = string.byte(raw, pos)
				if esc == 34 then
					table.insert(buf, '"')
				elseif esc == 92 then
					table.insert(buf, "\\")
				elseif esc == 47 then
					table.insert(buf, "/")
				elseif esc == 98 then
					table.insert(buf, "\b")
				elseif esc == 102 then
					table.insert(buf, "\f")
				elseif esc == 110 then
					table.insert(buf, "\n")
				elseif esc == 114 then
					table.insert(buf, "\r")
				elseif esc == 116 then
					table.insert(buf, "\t")
				elseif esc == 117 then
					local hex = raw:sub(pos + 1, pos + 4)
					local cp = tonumber(hex, 16)
					if cp then
						table.insert(buf, utf8.char(cp))
						pos += 4
					end
				end
				pos += 1
			else
				table.insert(buf, string.char(b))
				pos += 1
			end
		end
		return nil
	end

	local parse_value: (path: string) -> ()

	local function parse_object(path: string)
		pos += 1 -- '{'
		skip_ws()
		if pos <= len and string.byte(raw, pos) == 125 then
			pos += 1
			return
		end
		while pos <= len do
			skip_ws()
			local key = read_string()
			if key == nil then
				return
			end
			skip_ws()
			if pos > len or string.byte(raw, pos) ~= 58 then
				return
			end
			pos += 1
			local child_path = if path == "" then key else (path .. "\0" .. key)
			parse_value(child_path)
			skip_ws()
			if pos <= len and string.byte(raw, pos) == 44 then
				pos += 1
			elseif pos <= len and string.byte(raw, pos) == 125 then
				pos += 1
				return
			else
				return
			end
		end
	end

	local function parse_array(path: string)
		pos += 1 -- '['
		skip_ws()
		if pos <= len and string.byte(raw, pos) == 93 then
			pos += 1
			out[path] = true
			return
		end
		local idx = 1
		while pos <= len do
			parse_value(path .. "\0[" .. tostring(idx) .. "]")
			idx += 1
			skip_ws()
			if pos <= len and string.byte(raw, pos) == 44 then
				pos += 1
			elseif pos <= len and string.byte(raw, pos) == 93 then
				pos += 1
				return
			else
				return
			end
		end
	end

	parse_value = function(path: string)
		skip_ws()
		if pos > len then
			return
		end
		local b = string.byte(raw, pos)
		if b == 123 then
			parse_object(path)
		elseif b == 91 then
			parse_array(path)
		elseif b == 34 then
			read_string()
		else
			while pos <= len do
				local c = string.byte(raw, pos)
				if c == 44 or c == 93 or c == 125 or c == 32 or c == 9 or c == 10 or c == 13 then
					break
				end
				pos += 1
			end
		end
	end

	parse_value("")
	return out
end

function config_form.from_raw_json(
	raw_text: string?,
	json_decode: (string) -> any
): LoadResult
	if raw_text == nil then
		return {
			status = "missing",
			draft = config_form.empty_draft(),
			raw_root = nil,
			empty_array_paths = {},
			parse_error = nil,
		}
	end

	local ok, decoded = pcall(json_decode, raw_text)
	if not ok or type(decoded) ~= "table" then
		return {
			status = "corrupt",
			draft = config_form.empty_draft(),
			raw_root = nil,
			empty_array_paths = {},
			parse_error = if ok then "顶层 JSON 必须为对象" else tostring(decoded),
		}
	end

	local next_id = 1
	local function alloc_id(): number
		local id = next_id
		next_id += 1
		return id
	end

	local scan_paths: { ScanPathRow } = {}
	local inbox_path = ""
	local scan_interval = ""
	local default_tag = ""
	local exclude_tags: { string } = {}
	local agent_cwd = ""
	local tag_sessions: { TagSessionRow } = {}

	local sync_tbl = decoded.sync
	if type(sync_tbl) == "table" then
		if type(sync_tbl.scan_paths) == "table" then
			for _, entry in ipairs(sync_tbl.scan_paths) do
				if type(entry) == "string" then
					table.insert(scan_paths, { id = alloc_id(), value = entry })
				end
			end
		end
		if type(sync_tbl.inbox_path) == "string" then
			inbox_path = sync_tbl.inbox_path
		end
		if type(sync_tbl.scan_interval) == "string" or type(sync_tbl.scan_interval) == "number" then
			local raw_ms, below_min = config.parse_interval_raw(sync_tbl.scan_interval)
			if raw_ms ~= nil and below_min then
				-- 与 `config.load_config` 的 60s 下限钳制保持一致，避免历史低值卡死表单其他字段保存
				scan_interval = "60s"
			else
				scan_interval = tostring(sync_tbl.scan_interval)
			end
		end
		if type(sync_tbl.default_tag) == "string" then
			default_tag = sync_tbl.default_tag
		end
		local seen_ex: { [string]: boolean } = {}
		local function push_ex(v: any)
			if type(v) ~= "string" then
				return
			end
			local trimmed = text.trim(v)
			if trimmed == "" then
				return
			end
			local key = text.normalize_tag_key(trimmed) or trimmed:lower()
			if not seen_ex[key] then
				seen_ex[key] = true
				table.insert(exclude_tags, trimmed)
			end
		end
		if type(sync_tbl.exclude_tags) == "string" then
			push_ex(sync_tbl.exclude_tags)
		elseif type(sync_tbl.exclude_tags) == "table" then
			for i = 1, #sync_tbl.exclude_tags do
				push_ex(sync_tbl.exclude_tags[i])
			end
		end
	end

	if #scan_paths == 0 then
		table.insert(scan_paths, { id = alloc_id(), value = "" })
	end

	local agent_tbl = decoded.agent
	if type(agent_tbl) == "table" then
		if type(agent_tbl.cwd) == "string" then
			agent_cwd = agent_tbl.cwd
		end
		if type(agent_tbl.tag_sessions) == "table" then
			local keys: { string } = {}
			for k, _ in pairs(agent_tbl.tag_sessions) do
				if type(k) == "string" then
					table.insert(keys, k)
				end
			end
			table.sort(keys)
			for _, k in ipairs(keys) do
				local entry = agent_tbl.tag_sessions[k]
				local sess = if type(entry) == "table" and type(entry.session) == "string" then entry.session else ""
				local cwd = if type(entry) == "table" and type(entry.cwd) == "string" then entry.cwd else ""
				table.insert(tag_sessions, {
					id = alloc_id(),
					orig_key = k,
					tag = k,
					session = sess,
					cwd = cwd,
				})
			end
		end
	end

	return {
		status = "ok",
		draft = {
			scan_paths = scan_paths,
			inbox_path = inbox_path,
			scan_interval = scan_interval,
			default_tag = default_tag,
			exclude_tags = exclude_tags,
			agent_cwd = agent_cwd,
			tag_sessions = tag_sessions,
			next_row_id = next_id,
		},
		raw_root = decoded,
		empty_array_paths = scan_empty_array_paths(raw_text),
		parse_error = nil,
	}
end

local function path_exists_any(
	expanded: string,
	file_exists: ((string) -> boolean)?,
	is_existing_dir: ((string) -> boolean)?
): boolean?
	if file_exists == nil and is_existing_dir == nil then
		return nil
	end
	if is_existing_dir ~= nil then
		local ok_d, is_d = pcall(is_existing_dir, expanded)
		if ok_d and is_d == true then
			return true
		end
	end
	if file_exists ~= nil then
		local ok_f, is_f = pcall(file_exists, expanded)
		if ok_f and is_f == true then
			return true
		end
	end
	return false
end

local function dir_exists_only(expanded: string, is_existing_dir: ((string) -> boolean)?): boolean?
	if is_existing_dir == nil then
		return nil
	end
	local ok_d, is_d = pcall(is_existing_dir, expanded)
	return ok_d and is_d == true
end

function config_form.validate_interval_input(raw: string): (number?, string?)
	local trimmed = text.trim(raw)
	if trimmed == "" then
		return nil, nil
	end
	local ms, below_min = config.parse_interval_raw(trimmed)
	if ms == nil then
		return nil, "格式无效：请填写如 5m、120s、1h、1d 或纯秒数"
	end
	if below_min then
		return nil, "扫描间隔不能小于 1m（60s）"
	end
	return ms, nil
end

function config_form.validate(draft: ConfigFormDraft, opts: ValidationOptions): ValidationResult
	local norm_root = path_util.normalize(opts.root)
	local home = opts.home or ""

	local res: ValidationResult = {
		has_errors = false,
		scan_paths_error = nil,
		scan_path_errors = {},
		scan_path_warnings = {},
		inbox_path_error = nil,
		inbox_path_warning = nil,
		scan_interval_error = nil,
		default_tag_error = nil,
		exclude_tags_error = nil,
		exclude_tags_warning = nil,
		agent_cwd_warning = nil,
		tag_session_errors = {},
		tag_session_warnings = {},
		tag_sessions_conflict_error = nil,
	}

	-- 1. sync.scan_paths（可选；留空时运行时仅扫描 sync.inbox_path）
	local seen_expanded: { [string]: boolean } = {}
	for _, row in ipairs(draft.scan_paths) do
		local trimmed = text.trim(row.value)
		if trimmed ~= "" then
			local expanded = path_util.expand(trimmed, norm_root, home)
			if seen_expanded[expanded] then
				res.scan_path_warnings[row.id] = "与上方路径重复（保存时将自动去重）"
			else
				seen_expanded[expanded] = true
				local exists = path_exists_any(expanded, opts.file_exists, opts.is_existing_dir)
				if exists == false then
					res.scan_path_warnings[row.id] = "路径当前不存在"
				end
			end
		end
	end

	-- 2. sync.inbox_path（复用 `config.validate_inbox_path_value`）
	local expanded_inbox, inbox_code = config.validate_inbox_path_value(draft.inbox_path, norm_root, home)
	if inbox_code == "missing" or inbox_code == "empty" or inbox_code == "type" then
		res.inbox_path_error = "请填写新建任务的默认写入 .md 文件路径"
		res.has_errors = true
	elseif inbox_code == "directory" then
		res.inbox_path_error = "必须为 .md 文件路径，不能是目录"
		res.has_errors = true
	elseif inbox_code == "extension" then
		res.inbox_path_error = "目标文件必须以 .md 结尾"
		res.has_errors = true
	elseif expanded_inbox ~= nil then
		local parent = path_util.parent_dir(expanded_inbox)
		if parent ~= "" and parent ~= "." and parent ~= "/" then
			local parent_ok = dir_exists_only(parent, opts.is_existing_dir)
			if parent_ok == false then
				res.inbox_path_warning = "父目录当前不存在（新建任务前需先创建该目录）"
			end
		end
	end

	-- 3. sync.scan_interval
	local _, interval_err = config_form.validate_interval_input(draft.scan_interval)
	if interval_err ~= nil then
		res.scan_interval_error = interval_err
		res.has_errors = true
	end

	-- 4. sync.default_tag（复用 `config.validate_single_tag`）
	local default_tag_key: string? = nil
	local default_tag_label: string? = nil
	local raw_default_tag = text.trim(draft.default_tag)
	if raw_default_tag ~= "" then
		local clean_key, clean_label = config.validate_single_tag(raw_default_tag)
		if not clean_label or not clean_key then
			res.default_tag_error = "默认标签必须为单个不含空格的标签"
			res.has_errors = true
		else
			default_tag_key = clean_key
			default_tag_label = clean_label
		end
	end

	-- 5. sync.exclude_tags
	local exclude_keys: { string } = {}
	for _, entry in ipairs(draft.exclude_tags) do
		local clean_key = text.normalize_tag_key(entry)
		if not clean_key then
			res.exclude_tags_error = "排除标签包含非法项：" .. tostring(entry)
			res.has_errors = true
		else
			table.insert(exclude_keys, clean_key)
		end
	end
	if
		default_tag_key ~= nil
		and #exclude_keys > 0
		and text.matches_any_tag(exclude_keys, { default_tag_key })
	then
		res.exclude_tags_warning = "排除标签覆盖了默认标签 #"
			.. (default_tag_label or default_tag_key)
			.. "（排除规则优先）"
	end

	-- 6. agent.cwd
	local raw_cwd = text.trim(draft.agent_cwd)
	if raw_cwd ~= "" then
		local expanded_cwd = path_util.expand(raw_cwd, norm_root, home)
		local cwd_ok = dir_exists_only(expanded_cwd, opts.is_existing_dir)
		if cwd_ok == false then
			res.agent_cwd_warning = "目录当前不存在"
		end
	end

	-- 7. agent.tag_sessions
	local seen_ts_tags: { [string]: boolean } = {}
	local has_non_empty_tag_session = false
	for _, row in ipairs(draft.tag_sessions) do
		local t_str = text.trim(row.tag)
		local s_str = text.trim(row.session)
		local c_str = text.trim(row.cwd)
		if t_str ~= "" or s_str ~= "" or c_str ~= "" then
			has_non_empty_tag_session = true
			local row_err: TagSessionRowError = {}
			local has_row_err = false
			if t_str == "" then
				row_err.tag = "请填写标签"
				has_row_err = true
			else
				local tkey = text.normalize_tag_key(t_str)
				if not tkey then
					row_err.tag = "标签不能包含空格"
					has_row_err = true
				elseif seen_ts_tags[tkey] then
					row_err.tag = "重复的标签路由"
					has_row_err = true
				else
					seen_ts_tags[tkey] = true
				end
			end
			if s_str == "" then
				row_err.session = "请填写 Session 名称"
				has_row_err = true
			end
			if c_str == "" then
				row_err.cwd = "请填写工作目录"
				has_row_err = true
			else
				local expanded_ts_cwd = path_util.expand(c_str, norm_root, home)
				local ts_cwd_ok = dir_exists_only(expanded_ts_cwd, opts.is_existing_dir)
				if ts_cwd_ok == false then
					res.tag_session_warnings[row.id] = "工作目录当前不存在"
				end
			end
			if has_row_err then
				res.tag_session_errors[row.id] = row_err
				res.has_errors = true
			end
		end
	end

	-- 8. 跨字段互斥：sync.default_tag 与 agent.tag_sessions 不得同时配置
	if raw_default_tag ~= "" and has_non_empty_tag_session then
		local conflict_msg = "配置了标签路由（agent.tag_sessions）时不可同时设置默认标签，请清空默认标签或移除标签路由"
		if res.default_tag_error == nil then
			res.default_tag_error = conflict_msg
		else
			res.default_tag_error = res.default_tag_error .. "；" .. conflict_msg
		end
		res.tag_sessions_conflict_error = "与「默认标签（sync.default_tag）」互斥，请先清空上方默认标签"
		res.has_errors = true
	end

	return res
end

function config_form.is_dirty(current: ConfigFormDraft, baseline: ConfigFormDraft): boolean
	if current.inbox_path ~= baseline.inbox_path then
		return true
	end
	if current.scan_interval ~= baseline.scan_interval then
		return true
	end
	if current.default_tag ~= baseline.default_tag then
		return true
	end
	if current.agent_cwd ~= baseline.agent_cwd then
		return true
	end
	if #current.scan_paths ~= #baseline.scan_paths then
		return true
	end
	for i = 1, #current.scan_paths do
		if current.scan_paths[i].value ~= baseline.scan_paths[i].value then
			return true
		end
	end
	if #current.exclude_tags ~= #baseline.exclude_tags then
		return true
	end
	for i = 1, #current.exclude_tags do
		if current.exclude_tags[i] ~= baseline.exclude_tags[i] then
			return true
		end
	end
	if #current.tag_sessions ~= #baseline.tag_sessions then
		return true
	end
	for i = 1, #current.tag_sessions do
		local a = current.tag_sessions[i]
		local b = baseline.tag_sessions[i]
		if a.tag ~= b.tag or a.session ~= b.session or a.cwd ~= b.cwd then
			return true
		end
	end
	return false
end

function config_form.build_merged_table(
	draft: ConfigFormDraft,
	raw_root: { [string]: any }?,
	norm_root: string,
	home: string
): { [string]: any }
	local out: { [string]: any } = if type(raw_root) == "table" then deep_copy(raw_root) else {}

	local sync_tbl: { [string]: any } = if type(out.sync) == "table" then out.sync else {}
	local clean_scan_paths: { string } = {}
	local seen_exp: { [string]: boolean } = {}
	for _, row in ipairs(draft.scan_paths) do
		local trimmed = text.trim(row.value)
		if trimmed ~= "" then
			local exp = path_util.expand(trimmed, norm_root, home)
			if not seen_exp[exp] then
				seen_exp[exp] = true
				table.insert(clean_scan_paths, trimmed)
			end
		end
	end
	sync_tbl.inbox_path = text.trim(draft.inbox_path)
	if #clean_scan_paths > 0 then
		sync_tbl.scan_paths = clean_scan_paths
	else
		sync_tbl.scan_paths = nil
	end

	local trimmed_interval = text.trim(draft.scan_interval)
	if trimmed_interval ~= "" then
		local pure_num = trimmed_interval:match("^(%d+)$")
		if pure_num then
			sync_tbl.scan_interval = tonumber(pure_num)
		else
			sync_tbl.scan_interval = trimmed_interval
		end
	else
		sync_tbl.scan_interval = nil
	end

	local trimmed_default_tag = text.trim(draft.default_tag)
	if trimmed_default_tag ~= "" then
		sync_tbl.default_tag = trimmed_default_tag
	else
		sync_tbl.default_tag = nil
	end

	local clean_exclude: { string } = {}
	local seen_ex: { [string]: boolean } = {}
	for _, entry in ipairs(draft.exclude_tags) do
		local trimmed = text.trim(entry)
		local key = text.normalize_tag_key(trimmed)
		if key and not seen_ex[key] then
			seen_ex[key] = true
			table.insert(clean_exclude, trimmed)
		end
	end
	if #clean_exclude > 0 then
		sync_tbl.exclude_tags = clean_exclude
	else
		sync_tbl.exclude_tags = nil
	end
	out.sync = sync_tbl

	local agent_tbl: { [string]: any } = if type(out.agent) == "table" then out.agent else {}
	local trimmed_cwd = text.trim(draft.agent_cwd)
	if trimmed_cwd ~= "" then
		agent_tbl.cwd = trimmed_cwd
	else
		agent_tbl.cwd = nil
	end

	local orig_ts_map = if type(agent_tbl.tag_sessions) == "table" then agent_tbl.tag_sessions else nil
	local ts_map: { [string]: { [string]: any } } = {}
	local ts_count = 0
	for _, row in ipairs(draft.tag_sessions) do
		local t_str = text.trim(row.tag)
		local s_str = text.trim(row.session)
		local c_str = text.trim(row.cwd)
		if t_str ~= "" and s_str ~= "" and c_str ~= "" then
			local prev_entry: any = nil
			if orig_ts_map ~= nil then
				if row.orig_key ~= nil and type(orig_ts_map[row.orig_key]) == "table" then
					prev_entry = orig_ts_map[row.orig_key]
				elseif type(orig_ts_map[t_str]) == "table" then
					prev_entry = orig_ts_map[t_str]
				end
			end
			local entry: { [string]: any } = if type(prev_entry) == "table" then deep_copy(prev_entry) else {}
			entry.session = s_str
			entry.cwd = c_str
			ts_map[t_str] = entry
			ts_count += 1
		end
	end
	if ts_count > 0 then
		agent_tbl.tag_sessions = ts_map
	else
		agent_tbl.tag_sessions = nil
	end

	if next(agent_tbl) ~= nil then
		out.agent = agent_tbl
	else
		out.agent = nil
	end

	return out
end

local function escape_json_string(s: string): string
	local out = s:gsub("\\", "\\\\")
		:gsub('"', '\\"')
		:gsub("\b", "\\b")
		:gsub("\f", "\\f")
		:gsub("\n", "\\n")
		:gsub("\r", "\\r")
		:gsub("\t", "\\t")
		:gsub("[%z\1-\31]", function(ch: string): string
			return string.format("\\u%04x", string.byte(ch))
		end)
	return '"' .. out .. '"'
end

local function is_json_array(t: { [any]: any }, force_array: boolean): boolean
	if force_array then
		return true
	end
	local count = 0
	local max_idx = 0
	for k, _ in pairs(t) do
		if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
			return false
		end
		count += 1
		if k > max_idx then
			max_idx = k
		end
	end
	return count > 0 and max_idx == count
end

local PREFERRED_KEY_ORDER: { [string]: { string } } = {
	root = { "sync", "agent" },
	sync = { "inbox_path", "scan_paths", "scan_interval", "default_tag", "exclude_tags" },
	agent = { "cwd", "tag_sessions" },
	tag_session_entry = { "session", "cwd" },
}

local function sorted_object_keys(t: { [any]: any }, scope: string?): { string }
	local preferred = if scope then PREFERRED_KEY_ORDER[scope] else nil
	local preferred_rank: { [string]: number } = {}
	if preferred then
		for i, k in ipairs(preferred) do
			preferred_rank[k] = i
		end
	end
	local keys: { string } = {}
	for k, _ in pairs(t) do
		if type(k) == "string" then
			table.insert(keys, k)
		end
	end
	table.sort(keys, function(a: string, b: string): boolean
		local ra = preferred_rank[a]
		local rb = preferred_rank[b]
		if ra ~= nil and rb ~= nil then
			return ra < rb
		elseif ra ~= nil then
			return true
		elseif rb ~= nil then
			return false
		end
		return a < b
	end)
	return keys
end

local function encode_value(
	val: any,
	indent: number,
	scope: string?,
	force_array: boolean,
	path: string,
	empty_array_paths: { [string]: boolean }?
): string
	local tv = type(val)
	if val == nil then
		return "null"
	elseif tv == "boolean" then
		return if val then "true" else "false"
	elseif tv == "number" then
		if val ~= val or val == math.huge or val == -math.huge then
			return "null"
		end
		if math.floor(val) == val then
			return string.format("%.0f", val)
		end
		return tostring(val)
	elseif tv == "string" then
		return escape_json_string(val)
	elseif tv ~= "table" then
		return "null"
	end

	local pad = string.rep("  ", indent)
	local inner_pad = string.rep("  ", indent + 1)
	local preserve_empty_array = force_array
		or (empty_array_paths ~= nil and empty_array_paths[path] == true and next(val) == nil)
	if is_json_array(val, preserve_empty_array) then
		local n = #val
		if n == 0 then
			return "[]"
		end
		local items: { string } = {}
		for i = 1, n do
			local item_path = path .. "\0[" .. tostring(i) .. "]"
			table.insert(items, inner_pad .. encode_value(val[i], indent + 1, nil, false, item_path, empty_array_paths))
		end
		return "[\n" .. table.concat(items, ",\n") .. "\n" .. pad .. "]"
	end

	local keys = sorted_object_keys(val, scope)
	if #keys == 0 then
		return "{}"
	end
	local entries: { string } = {}
	for _, k in ipairs(keys) do
		local child_scope: string? = nil
		local child_force_array = false
		if scope == "root" and (k == "sync" or k == "agent") then
			child_scope = k
		elseif scope == "sync" and (k == "scan_paths" or k == "exclude_tags") then
			child_force_array = true
		elseif scope == "agent" and k == "tag_sessions" then
			child_scope = "tag_sessions_map"
		elseif scope == "tag_sessions_map" then
			child_scope = "tag_session_entry"
		end
		local child_path = if path == "" then k else (path .. "\0" .. k)
		local encoded_v = encode_value(val[k], indent + 1, child_scope, child_force_array, child_path, empty_array_paths)
		table.insert(entries, inner_pad .. escape_json_string(k) .. ": " .. encoded_v)
	end
	return "{\n" .. table.concat(entries, ",\n") .. "\n" .. pad .. "}"
end

function config_form.encode_json(merged: { [string]: any }, empty_array_paths: { [string]: boolean }?): string
	return encode_value(merged, 0, "root", false, "", empty_array_paths) .. "\n"
end

return config_form
