--!strict
-- Layer 3: omp 会话目录编码、Worktree 会话自动发现、无 stat 时间戳排序与批量 `head` JSONL 首行标题提取。

local const = require("../../domain/const")
local path_util = require("../../domain/path_util")
local task_format = require("../../domain/task_format")
local text = require("../../domain/text")

local omp = {}

export type OmpSessionInfo = {
	session_id: string,
	title: string?,
	path: string,
	filename: string,
	worktree_branch: string?,
	matched_by_marker: boolean?,
}

export type OmpSessionSource = {
	cwd: string,
	worktree_branch: string?,
}

export type ProcessRunFn = (
	argv: { string },
	opts: { cwd: string?, env: { [string]: string }?, timeout_ms: number? }?,
	cb: (res: { status: number, stdout: string, stderr: string, timed_out: boolean }, cx: any) -> ()
) -> ()

export type DiscoveredSessionDir = {
	dir_path: string,
	worktree_branch: string?,
	source_order: number,
}

export type CandidateSessionFile = {
	dir: string,
	path: string,
	name: string,
	timestamp: string,
	session_id: string,
	worktree_branch: string?,
	source_order: number,
}

export type ResolveJsonlRequest = {
	session_id: string,
	worktree_branch: string?,
}

export type ResolvedJsonlResult = {
	path: string?,
	cwd: string,
	worktree_branch: string?,
}

local default_home = ""

function omp.set_default_home(home: string?)
	default_home = if home and home ~= "" then path_util.normalize(home) else ""
end

local function effective_home(home: string?): string
	return path_util.normalize(if home and home ~= "" then home else default_home)
end

-- 按 `~/.omp/agent/sessions/<encoded_cwd>/` 约定编码目录路径
function omp.encode_cwd(cwd: string, home: string?): string
	local norm_cwd = path_util.normalize(cwd)
	local norm_home = effective_home(home)

	if norm_home ~= "" and norm_home ~= "/" then
		if norm_cwd == norm_home then
			return "-"
		end
		local prefix = norm_home .. "/"
		if text.starts_with(norm_cwd, prefix) then
			local rel = norm_cwd:sub(#norm_home + 1)
			return (rel:gsub("/", "-"))
		end
	end

	local body = norm_cwd:gsub("^/+", ""):gsub("/+$", ""):gsub("/", "-")
	return "--" .. body .. "--"
end

function omp.sessions_root_dir(home: string?): string
	return effective_home(home) .. "/.omp/agent/sessions"
end

function omp.session_dir_for_cwd(cwd: string, home: string?): string
	local norm_home = effective_home(home)
	return norm_home .. "/.omp/agent/sessions/" .. omp.encode_cwd(cwd, norm_home)
end

function omp.candidate_session_dirs_for_cwd(cwd: string, home: string?): { string }
	local norm_cwd = path_util.normalize(cwd)
	local dirs: { string } = { omp.session_dir_for_cwd(norm_cwd, home) }
	if text.starts_with(norm_cwd, "/var/") or text.starts_with(norm_cwd, "/tmp/") then
		table.insert(dirs, omp.session_dir_for_cwd("/private" .. norm_cwd, home))
	elseif text.starts_with(norm_cwd, "/private/var/") or text.starts_with(norm_cwd, "/private/tmp/") then
		table.insert(dirs, omp.session_dir_for_cwd(norm_cwd:sub(9), home))
	end
	return dirs
end

-- 解析 `<ISO-timestamp>_<uuid>.jsonl` 文件名
function omp.parse_session_filename(name: string): (string?, string?)
	if name:sub(-6) ~= ".jsonl" then
		return nil, nil
	end
	local ts, uuid = name:match("^(.+)_([0-9a-fA-F%-]+)%.jsonl$")
	if not ts or not uuid then
		return nil, nil
	end
	return ts, uuid
end

function omp.parse_session_id_from_filename(name: string): string?
	local _, uuid = omp.parse_session_filename(name)
	return uuid
end

local function is_outside_home_encoded(name: string): boolean
	return name:match("^%-%-.+%-%-$") ~= nil
end

-- 统一构造主仓编码对应的 Worktree 会话目录前缀（`$HOME` 外编码须先剥离尾部 `"--"` 并要求目录同样以 `"--"` 收尾）。
local function build_worktree_encoded_prefix(enc: string): (string, boolean)
	if is_outside_home_encoded(enc) then
		return enc:sub(1, -3) .. const.WORKTREE_ENCODED_INFIX, true
	end
	if enc == "-" then
		return const.WORKTREE_ENCODED_INFIX, false
	end
	return enc .. const.WORKTREE_ENCODED_INFIX, false
end

local function extract_worktree_branch_from_encoded_dir(entry: string, enc: string): string?
	local wt_prefix, require_double_dash_tail = build_worktree_encoded_prefix(enc)
	if not text.starts_with(entry, wt_prefix) then
		return nil
	end
	local rest = entry:sub(#wt_prefix + 1)
	if require_double_dash_tail then
		if #rest <= 2 or rest:sub(-2) ~= "--" then
			return nil
		end
		rest = rest:sub(1, -3)
	end
	return if rest ~= "" then rest else nil
end

function omp.infer_worktree_branch_from_path(jsonl_path: string, _home: string?): string?
	local dir_path = path_util.parent_dir(jsonl_path)
	if not dir_path then
		return nil
	end
	local dir_name = path_util.basename(dir_path)
	if is_outside_home_encoded(dir_name) then
		dir_name = dir_name:sub(1, -3)
	end
	local infix = const.WORKTREE_ENCODED_INFIX
	local idx = dir_name:find(infix, 1, true)
	if idx and #dir_name >= idx + #infix then
		local branch = dir_name:sub(idx + #infix)
		if branch ~= "" then
			return branch
		end
	end
	return nil
end

-- 解析 `.jsonl` 前若干行中的 `title` 与 `session` 元数据
function omp.parse_session_header_text(
	raw: string,
	json_decode: (string) -> any
): (string?, string?, string, string?, string?)
	local head = raw:sub(1, math.min(#raw, const.HEADER_READ_MAX_BYTES))
	local title: string? = nil
	local sid: string? = nil
	local session_cwd: string? = nil
	local continuation_of: string? = nil
	local pos = 1
	local line_count = 0

	while pos <= #head and line_count < const.HEADER_READ_MAX_LINES do
		line_count += 1
		local nl = head:find("\n", pos, true)
		local line = (if nl then head:sub(pos, nl - 1) else head:sub(pos)):gsub("\r$", "")
		if line ~= "" then
			local ok_j, obj = pcall(json_decode, line)
			if ok_j and type(obj) == "table" then
				if obj.type == "title" and type(obj.title) == "string" then
					local cleaned = text.trim((obj.title:gsub("[\r\n]+", " ")))
					if cleaned ~= "" then
						title = cleaned
					end
				elseif obj.type == "session" then
					if type(obj.id) == "string" and obj.id ~= "" then
						sid = obj.id
					end
					if type(obj.cwd) == "string" and text.trim(obj.cwd) ~= "" then
						session_cwd = path_util.normalize(text.trim(obj.cwd))
					end
					if type(obj.continuationOf) == "string" then
						local cont = text.trim(obj.continuationOf)
						if cont ~= "" then
							continuation_of = cont
						end
					end
				end
			end
		end
		if not nl then
			break
		end
		pos = nl + 1
	end

	return title, sid, head, session_cwd, continuation_of
end

-- 安全同步读文件头：严禁传入较小 `max_bytes`（`tern.fs.read` 对超长文件直接报错而非截断）。
function omp.read_session_header(
	path: string,
	fs_read: (string, number?) -> string,
	json_decode: (string) -> any
): (string?, string?, string?, string?, string?)
	local ok, raw = pcall(fs_read, path)
	if not ok or type(raw) ~= "string" or raw == "" then
		return nil, nil, nil, nil, nil
	end
	return omp.parse_session_header_text(raw, json_decode)
end

-- 统一的 `head -n <lines>` 异步读取辅助函数（支持单/多文件与失败回退）
local function spawn_head_process(
	line_count: number,
	target_paths: { string },
	timeout_ms: number,
	process_run: ProcessRunFn?,
	on_result: (ok_stdout: string?, cx: any) -> ()
): boolean
	if process_run == nil then
		return false
	end
	local argv: { string } = { "head", "-n", tostring(line_count) }
	for _, p in ipairs(target_paths) do
		table.insert(argv, p)
	end
	local ok_spawn = pcall(process_run, argv, { timeout_ms = timeout_ms }, function(res, cx)
		if not res.timed_out and res.status == 0 and type(res.stdout) == "string" and res.stdout ~= "" then
			on_result(res.stdout, cx)
		else
			on_result(nil, cx)
		end
	end)
	return ok_spawn
end

function omp.read_first_line_title(
	path: string,
	process_run: ProcessRunFn?,
	fs_read: ((string, number?) -> string)?,
	json_decode: (string) -> any,
	cb: (title: string?, cx: any) -> ()
)
	local started = spawn_head_process(1, { path }, 3000, process_run, function(stdout, cx)
		if stdout ~= nil then
			local title = omp.parse_session_header_text(stdout, json_decode)
			cb(title, cx)
			return
		end
		local fallback_title = if fs_read then omp.read_session_header(path, fs_read, json_decode) else nil
		cb(fallback_title, cx)
	end)
	if started then
		return
	end
	local title = if fs_read then omp.read_session_header(path, fs_read, json_decode) else nil
	cb(title, nil)
end

function omp.read_session_continuation(
	path: string,
	process_run: ProcessRunFn?,
	fs_read: ((string, number?) -> string)?,
	json_decode: (string) -> any,
	cb: (read_ok: boolean, continuation_of: string?, title: string?, cx: any) -> ()
)
	local started = spawn_head_process(const.HEADER_READ_MAX_LINES, { path }, 3000, process_run, function(stdout, cx)
		if stdout ~= nil then
			local title, _, _, _, continuation_of = omp.parse_session_header_text(stdout, json_decode)
			cb(true, continuation_of, title, cx)
			return
		end
		cb(false, nil, nil, cx)
	end)
	if started then
		return
	end
	if fs_read then
		local title, _, head, _, continuation_of = omp.read_session_header(path, fs_read, json_decode)
		cb(head ~= nil and head ~= "", continuation_of, title, nil)
	else
		cb(false, nil, nil, nil)
	end
end

function omp.snapshot_session_files(
	session_dir: string,
	fs_list: (string) -> { string }
): { [string]: boolean }
	local set: { [string]: boolean } = {}
	local ok, entries = pcall(fs_list, session_dir)
	if not ok or type(entries) ~= "table" then
		return set
	end
	for _, name in ipairs(entries) do
		if omp.parse_session_id_from_filename(name) ~= nil then
			set[name] = true
		end
	end
	return set
end

function omp.find_new_session_file(
	session_dir: string,
	before_files: { [string]: boolean },
	task_id: string?,
	fs_list: (string) -> { string },
	fs_read: (string, number?) -> string,
	json_decode: (string) -> any,
	allow_fallback: boolean?
): OmpSessionInfo?
	local ok, entries = pcall(fs_list, session_dir)
	if not ok or type(entries) ~= "table" then
		return nil
	end

	local candidates: { string } = {}
	for _, name in ipairs(entries) do
		if not before_files[name] and omp.parse_session_id_from_filename(name) ~= nil then
			table.insert(candidates, name)
		end
	end
	if #candidates == 0 then
		return nil
	end

	table.sort(candidates)
	local fallback: OmpSessionInfo? = nil
	local marker = if task_id and task_id ~= "" then const.ID_EMOJI .. " " .. task_id else nil

	for i = #candidates, 1, -1 do
		local name = candidates[i]
		local sid = omp.parse_session_id_from_filename(name)
		if sid then
			local full_path = session_dir .. "/" .. name
			local title, _, head = omp.read_session_header(full_path, fs_read, json_decode)
			local info: OmpSessionInfo = {
				session_id = sid,
				title = title,
				path = full_path,
				filename = name,
				matched_by_marker = false,
			}
			if fallback == nil then
				fallback = info
			end
			if marker and head and head:find(marker, 1, true) ~= nil then
				info.matched_by_marker = true
				return info
			end
		end
	end
	if allow_fallback == false then
		return nil
	end
	return fallback
end

-- 单次 `fs_list` 自动发现主仓与全部 Worktree 会话目录（免调用 `wt list`）
function omp.discover_session_dirs_for_cwd(
	cwd: string,
	home: string,
	fs_list: (string) -> { string }
): { DiscoveredSessionDir }
	local norm_home = effective_home(home)
	local root_dir = omp.sessions_root_dir(norm_home)
	local out: { DiscoveredSessionDir } = {}
	local seen_dirs: { [string]: boolean } = {}

	local function add_dir(dir_path: string, branch: string?, order: number)
		if not seen_dirs[dir_path] then
			seen_dirs[dir_path] = true
			table.insert(out, { dir_path = dir_path, worktree_branch = branch, source_order = order })
		end
	end

	local candidate_dirs = omp.candidate_session_dirs_for_cwd(cwd, norm_home)
	local encoded_variants: { string } = {}
	for _, cdir in ipairs(candidate_dirs) do
		table.insert(encoded_variants, path_util.basename(cdir))
	end

	local ok, entries = pcall(fs_list, root_dir)
	if ok and type(entries) == "table" then
		-- 1. 主仓会话目录优先
		for _, entry in ipairs(entries) do
			for _, enc in ipairs(encoded_variants) do
				if entry == enc then
					add_dir(root_dir .. "/" .. entry, nil, 1)
				end
			end
		end
		-- 2. Worktree 会话目录（`<encoded_cwd>-.worktrunk-worktrees-<branch>[--]`）
		for _, entry in ipairs(entries) do
			for _, enc in ipairs(encoded_variants) do
				local branch = extract_worktree_branch_from_encoded_dir(entry, enc)
				if branch ~= nil then
					add_dir(root_dir .. "/" .. entry, branch, 2)
				end
			end
		end
	end

	if #out == 0 then
		for idx, cdir in ipairs(candidate_dirs) do
			add_dir(cdir, nil, idx)
		end
	end
	return out
end

-- 解析 `head -n 1 <file1> <file2> ...` 标准输出
function omp.parse_batch_head_output(
	stdout: string,
	paths_list: { string },
	json_decode: (string) -> any
): { [string]: string }
	local titles_by_path: { [string]: string } = {}
	if stdout == "" or #paths_list == 0 then
		return titles_by_path
	end

	if #paths_list == 1 and not text.starts_with(stdout, "==> ") then
		local t = omp.parse_session_header_text(stdout, json_decode)
		if t and t ~= "" then
			titles_by_path[paths_list[1]] = t
		end
		return titles_by_path
	end

	local current_path: string? = nil
	for _, line in ipairs(text.split_lines(stdout)) do
		local header_path = line:match("^==> (.*) <==$")
		if header_path then
			current_path = header_path
		elseif current_path ~= nil and text.trim(line) ~= "" then
			local t = omp.parse_session_header_text(line, json_decode)
			if t and t ~= "" then
				titles_by_path[current_path] = t
			end
			current_path = nil
		end
	end
	return titles_by_path
end

function omp.format_session_pick_detail(session_id: string, worktree_branch: string?): string
	if worktree_branch and worktree_branch ~= "" then
		return worktree_branch .. " \194\183 " .. session_id
	end
	return session_id
end

local function collect_top_candidates(
	dirs: { DiscoveredSessionDir },
	exclude_ids: { [string]: boolean }?,
	max_count: number,
	fs_list: (string) -> { string }
): { CandidateSessionFile }
	local limit = if max_count > 0 then max_count else const.TOP_SESSIONS_LIMIT
	local excluded: { [string]: boolean } = {}
	if exclude_ids then
		for k, v in pairs(exclude_ids) do
			if v then
				excluded[k:lower()] = true
			end
		end
	end

	local all_files: { CandidateSessionFile } = {}
	for _, d in ipairs(dirs) do
		local ok_l, entries = pcall(fs_list, d.dir_path)
		if ok_l and type(entries) == "table" then
			for _, name in ipairs(entries) do
				local ts, sid = omp.parse_session_filename(name)
				if ts and sid and not excluded[sid:lower()] then
					table.insert(all_files, {
						dir = d.dir_path,
						path = d.dir_path .. "/" .. name,
						name = name,
						timestamp = ts,
						session_id = sid,
						worktree_branch = d.worktree_branch,
						source_order = d.source_order,
					})
				end
			end
		end
	end

	table.sort(all_files, function(a: CandidateSessionFile, b: CandidateSessionFile): boolean
		if a.timestamp ~= b.timestamp then
			return a.timestamp > b.timestamp
		end
		if a.name ~= b.name then
			return a.name > b.name
		end
		return a.source_order < b.source_order
	end)

	local selected: { CandidateSessionFile } = {}
	local seen_sids: { [string]: boolean } = {}
	for _, entry in ipairs(all_files) do
		if #selected >= limit then
			break
		end
		local sid_key = entry.session_id:lower()
		if not seen_sids[sid_key] then
			seen_sids[sid_key] = true
			table.insert(selected, entry)
		end
	end
	return selected
end

local function read_titles_via_fs(
	unique_paths: { string },
	fs_read: ((string, number?) -> string)?,
	json_decode: (string) -> any
): { [string]: string }
	local titles_by_path: { [string]: string } = {}
	if fs_read == nil then
		return titles_by_path
	end
	for _, p in ipairs(unique_paths) do
		local t = omp.read_session_header(p, fs_read, json_decode)
		if t and t ~= "" then
			titles_by_path[p] = t
		end
	end
	return titles_by_path
end

function omp.read_first_line_titles_batch(
	paths_list: { string },
	process_run: ProcessRunFn?,
	fs_read: ((string, number?) -> string)?,
	json_decode: (string) -> any,
	initial_cx: any,
	on_done: (titles_by_path: { [string]: string }, cx: any) -> ()
)
	local unique_paths: { string } = {}
	local seen: { [string]: boolean } = {}
	for _, p in ipairs(paths_list) do
		if p ~= "" and not seen[p] then
			seen[p] = true
			table.insert(unique_paths, p)
		end
	end
	if #unique_paths == 0 then
		on_done({}, initial_cx)
		return
	end

	local started = spawn_head_process(1, unique_paths, 5000, process_run, function(stdout, done_cx)
		local titles_by_path = if stdout ~= nil
			then omp.parse_batch_head_output(stdout, unique_paths, json_decode)
			else read_titles_via_fs(unique_paths, fs_read, json_decode)
		on_done(titles_by_path, done_cx or initial_cx)
	end)
	if started then
		return
	end
	on_done(read_titles_via_fs(unique_paths, fs_read, json_decode), initial_cx)
end

function omp.list_sessions(
	cwd: string,
	home: string,
	exclude_session_ids: { [string]: boolean }?,
	max_count: number?,
	fs_list: (string) -> { string },
	process_run: ProcessRunFn?,
	fs_read: ((string, number?) -> string)?,
	json_decode: (string) -> any,
	initial_cx: any,
	on_done: (sessions: { OmpSessionInfo }, cx: any) -> ()
)
	local dirs = omp.discover_session_dirs_for_cwd(cwd, home, fs_list)
	local selected = collect_top_candidates(
		dirs,
		exclude_session_ids,
		max_count or const.TOP_SESSIONS_LIMIT,
		fs_list
	)
	if #selected == 0 then
		on_done({}, initial_cx)
		return
	end

	local paths_list: { string } = {}
	for _, item in ipairs(selected) do
		table.insert(paths_list, item.path)
	end

	omp.read_first_line_titles_batch(
		paths_list,
		process_run,
		fs_read,
		json_decode,
		initial_cx,
		function(titles_by_path: { [string]: string }, done_cx: any)
			local out: { OmpSessionInfo } = {}
			for _, item in ipairs(selected) do
				table.insert(out, {
					session_id = item.session_id,
					title = titles_by_path[item.path],
					path = item.path,
					filename = item.name,
					worktree_branch = item.worktree_branch,
				})
			end
			on_done(out, done_cx)
		end
	)
end

-- 快速提取 `<ts>_<uuid>.jsonl` 文件名末尾的 UUID（零正则回溯），专供海量会话目录单趟索引使用。
local function fast_extract_session_id_lower(name: string): string?
	local len = #name
	if len <= 8 then
		return nil
	end
	-- 检查 `.jsonl` 后缀（字节: . j s o n l）
	if
		name:byte(len) ~= 108
		or name:byte(len - 1) ~= 110
		or name:byte(len - 2) ~= 111
		or name:byte(len - 3) ~= 115
		or name:byte(len - 4) ~= 106
		or name:byte(len - 5) ~= 46
	then
		return nil
	end
	local uuid_end = len - 6
	local sep = 0
	for k = uuid_end, 2, -1 do
		local b = name:byte(k)
		if b == 95 then -- '_'
			sep = k
			break
		end
		if
			not (
				(b >= 48 and b <= 57) -- 0-9
				or (b >= 97 and b <= 102) -- a-f
				or (b >= 65 and b <= 70) -- A-F
				or b == 45 -- '-'
			)
		then
			return nil
		end
	end
	if sep < 2 or sep >= uuid_end then
		return nil
	end
	return name:sub(sep + 1, uuid_end):lower()
end

function omp.resolve_jsonl_paths_batch(
	cwd: string,
	home: string,
	requests: { ResolveJsonlRequest },
	fs_list: (string) -> { string }
): { ResolvedJsonlResult }
	local out: { ResolvedJsonlResult } = {}
	if #requests == 0 then
		return out
	end

	local target_keys: { [string]: boolean } = {}
	for _, req in ipairs(requests) do
		local k = text.normalize_session_id(req.session_id)
		if k ~= nil and k ~= "" then
			target_keys[k] = true
		end
	end

	local norm_cwd = path_util.normalize(cwd)
	local norm_home = effective_home(home)
	local dir_entries_cache: { [string]: { string } | false } = {}
	local dir_matches_cache: { [string]: { [string]: string } } = {}
	local discovered_dirs: { DiscoveredSessionDir }? = nil

	local function list_cached(dir_path: string): { string }?
		local cached = dir_entries_cache[dir_path]
		if cached ~= nil then
			return if cached == false then nil else cached
		end
		local ok_l, entries = pcall(fs_list, dir_path)
		if ok_l and type(entries) == "table" then
			dir_entries_cache[dir_path] = entries
			return entries
		end
		dir_entries_cache[dir_path] = false
		return nil
	end

	-- 单目录仅线性扫描一遍，倒序收集命中 `target_keys` 的最新文件，将 O(requests × files) 降为 O(files + requests)。
	local function find_session_in_dir(dir_path: string, target_key: string): string?
		if target_key == "" then
			return nil
		end
		local matches = dir_matches_cache[dir_path]
		if matches == nil then
			matches = {}
			local entries = list_cached(dir_path)
			if entries ~= nil then
				for i = #entries, 1, -1 do
					local name = entries[i]
					local sid_l = fast_extract_session_id_lower(name)
					if sid_l ~= nil and target_keys[sid_l] and matches[sid_l] == nil then
						matches[sid_l] = dir_path .. "/" .. name
					end
				end
			end
			dir_matches_cache[dir_path] = matches
		end
		return matches[target_key]
	end

	local function get_discovered_dirs(): { DiscoveredSessionDir }
		if discovered_dirs == nil then
			discovered_dirs = omp.discover_session_dirs_for_cwd(norm_cwd, norm_home, fs_list)
		end
		return discovered_dirs :: { DiscoveredSessionDir }
	end

	local function resolve_one(req: ResolveJsonlRequest): ResolvedJsonlResult
		local target_key = text.normalize_session_id(req.session_id) or ""
		local br = if req.worktree_branch then text.trim(req.worktree_branch) else ""

		if br ~= "" then
			local wt_candidates = path_util.candidate_worktree_dirs_for_branch(norm_cwd, br)
			local resolved_wt_cwd = wt_candidates[1] or path_util.worktree_dir_for_branch(norm_cwd, br)
			for _, candidate in ipairs(wt_candidates) do
				if list_cached(candidate) ~= nil then
					resolved_wt_cwd = candidate
					break
				end
			end
			for _, wt_cwd in ipairs(wt_candidates) do
				for _, sdir in ipairs(omp.candidate_session_dirs_for_cwd(wt_cwd, norm_home)) do
					local hit = find_session_in_dir(sdir, target_key)
					if hit ~= nil then
						return { path = hit, cwd = resolved_wt_cwd, worktree_branch = br }
					end
				end
			end
		end

		for _, d in ipairs(get_discovered_dirs()) do
			local hit = find_session_in_dir(d.dir_path, target_key)
			if hit ~= nil then
				local effective_cwd = if d.worktree_branch and d.worktree_branch ~= ""
					then path_util.worktree_dir_for_branch(norm_cwd, d.worktree_branch)
					else norm_cwd
				return { path = hit, cwd = effective_cwd, worktree_branch = d.worktree_branch }
			end
		end

		return { path = nil, cwd = norm_cwd, worktree_branch = req.worktree_branch }
	end

	for idx, req in ipairs(requests) do
		out[idx] = resolve_one(req)
	end
	return out
end

-- 单会话 `.jsonl` 路径解析直接复用批量实现，保证语义与目录缓存行为一致。
function omp.resolve_jsonl_path(
	cwd: string,
	home: string,
	session_id: string,
	worktree_branch: string?,
	fs_list: (string) -> { string }
): (string?, string, string?)
	local res = omp.resolve_jsonl_paths_batch(
		cwd,
		home,
		{ { session_id = session_id, worktree_branch = worktree_branch } },
		fs_list
	)[1]
	return res.path, res.cwd, res.worktree_branch
end

-- 直接在 `cwd` 对应会话目录中查找 `<ts>_<session_id>.jsonl`
function omp.find_jsonl_in_cwd(
	cwd: string,
	home: string,
	session_id: string,
	fs_list: (string) -> { string }
): string?
	local target_key = text.normalize_session_id(session_id)
	if not target_key or text.trim(cwd) == "" then
		return nil
	end
	local norm_home = effective_home(home)
	for _, sdir in ipairs(omp.candidate_session_dirs_for_cwd(cwd, norm_home)) do
		local ok_l, entries = pcall(fs_list, sdir)
		if ok_l and type(entries) == "table" then
			for i = #entries, 1, -1 do
				local name = entries[i]
				if fast_extract_session_id_lower(name) == target_key then
					return sdir .. "/" .. name
				end
			end
		end
	end
	return nil
end

-- 从 `omp session unpack` 标准输出尾部提取解包后的 `.jsonl` 路径
function omp.parse_unpacked_session_path(stdout: string): string?
	if type(stdout) ~= "string" or stdout == "" then
		return nil
	end
	local lines = text.split_lines(stdout)
	for i = #lines, 1, -1 do
		local trimmed = text.trim(lines[i])
		if trimmed:sub(-6) == ".jsonl" then
			return trimmed
		end
	end
	return nil
end

local function shell_quote_arg(arg: string): string
	return "'" .. (arg:gsub("'", "'\\''")) .. "'"
end

function omp.build_omp_resume_command(resume_arg: string): string
	return "omp --resume " .. shell_quote_arg(resume_arg)
end

-- 构造新建 omp 会话启动命令：未指定返回 `"omp"`；支持逻辑角色、裸 slug 与 `<base>:<thinking>` 自动拆分；非法值报错不静默回落。
function omp.build_omp_start_command(model: string?): (string?, string?)
	if model == nil then
		return "omp", nil
	end
	local ok_model, model_err = task_format.validate_model_spec(model)
	if not ok_model then
		return nil, model_err
	end
	local trimmed = text.trim(model)
	local base, suffix = trimmed:match("^(.+):([A-Za-z]+)$")
	if base ~= nil and suffix ~= nil then
		local lower_level = suffix:lower()
		if const.OMP_THINKING_LEVELS[lower_level] == true then
			return "omp --model "
				.. shell_quote_arg(base)
				.. " --thinking "
				.. shell_quote_arg(lower_level),
				nil
		end
	end
	return "omp --model " .. shell_quote_arg(trimmed), nil
end

return omp
