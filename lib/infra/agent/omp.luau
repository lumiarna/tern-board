--!strict
-- Layer 3: omp 会话目录编码（跨 POSIX/Windows）、Worktree 会话自动发现、无 stat 时间戳排序与两级有界/流式 JSONL 文件头读取。

local const = require("../../domain/const")
local path_util = require("../../domain/path_util")
local system_gateway = require("../../domain/system_gateway")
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

local platform_gateway: system_gateway.SystemGateway? = nil
local default_home = ""
local default_temp = ""
local default_case_insensitive = false

local BATCH_FS_SLICE_SIZE = 8

function omp.set_platform_gateway(gw: system_gateway.SystemGateway?)
	platform_gateway = gw
	if gw ~= nil then
		default_home = path_util.normalize(gw.home_dir())
		default_temp = path_util.normalize(gw.temp_dir())
		default_case_insensitive = gw.case_insensitive_fs
	else
		default_temp = ""
		default_case_insensitive = false
	end
end

function omp.set_default_home(home: string?)
	default_home = if home and home ~= "" then path_util.normalize(home) else ""
end

function omp.set_default_temp(temp: string?)
	default_temp = if temp and temp ~= "" then path_util.normalize(temp) else ""
end

local function effective_home(home: string?): string
	return path_util.normalize(if home and home ~= "" then home else default_home)
end

local function effective_temp(temp_root: string?): string
	if temp_root ~= nil then
		return if temp_root ~= "" then path_util.normalize(temp_root) else ""
	end
	return default_temp
end

local function is_ci_for_paths(a: string, b: string, explicit_ci: boolean?): boolean
	if explicit_ci ~= nil then
		return explicit_ci
	end
	return default_case_insensitive or path_util.is_windows_path(a) or path_util.is_windows_path(b)
end

local function relative_within_root(norm_target: string, norm_root: string, ci: boolean): string?
	if norm_root == "" or path_util.is_root(norm_root) then
		return nil
	end
	local cmp_t = if ci then norm_target:lower() else norm_target
	local cmp_r = if ci then norm_root:lower() else norm_root
	if cmp_t == cmp_r then
		return ""
	end
	local prefix = cmp_r .. "/"
	if text.starts_with(cmp_t, prefix) then
		return norm_target:sub(#prefix + 1)
	end
	return nil
end

local function encode_path_segments(seg: string): string
	return (seg:gsub("[/\\:]", "-"))
end

-- 按 `oh-my-pi` `session-paths.ts` 规范编码 `~/.omp/agent/sessions/<encoded_cwd>/`：
-- 1. 剥离 Windows 扩展长度前缀（`\\?\` / `\\?\UNC\`）；
-- 2. 显式给定 `temp_root` 且命中时优先编码为 `-tmp` / `-tmp-<rel>`（匹配 Windows `%TEMP%` 嵌套在 `$HOME` 内场景）；
-- 3. 命中 `home` 时编码为 `-` / `-<rel>`；
-- 4. 其余绝对路径编码为 `--<去除前导斜杠并将 / \ : 替换为 ->--`（如 `D:\repo` -> `--D--repo--`）。
function omp.encode_cwd(
	cwd: string,
	home: string?,
	temp_root: string?,
	case_insensitive: boolean?
): string
	local norm_cwd = path_util.normalize(cwd)
	local norm_temp = if type(temp_root) == "string" and temp_root ~= "" then path_util.normalize(temp_root) else ""
	if norm_temp ~= "" then
		local temp_rel = relative_within_root(norm_cwd, norm_temp, is_ci_for_paths(norm_cwd, norm_temp, case_insensitive))
		if temp_rel ~= nil then
			if temp_rel == "" then
				return "-tmp"
			end
			return "-tmp-" .. encode_path_segments(temp_rel)
		end
	end

	local norm_home = effective_home(home)
	if norm_home ~= "" and not path_util.is_root(norm_home) then
		local home_rel = relative_within_root(norm_cwd, norm_home, is_ci_for_paths(norm_cwd, norm_home, case_insensitive))
		if home_rel ~= nil then
			if home_rel == "" then
				return "-"
			end
			return "-" .. encode_path_segments(home_rel)
		end
	end

	local body = norm_cwd:gsub("^/+", ""):gsub("/+$", "")
	return "--" .. encode_path_segments(body) .. "--"
end

function omp.sessions_root_dir(home: string?): string
	return path_util.join(effective_home(home), ".omp/agent/sessions")
end

function omp.session_dir_for_cwd(
	cwd: string,
	home: string?,
	temp_root: string?,
	case_insensitive: boolean?
): string
	local norm_home = effective_home(home)
	return path_util.join(omp.sessions_root_dir(norm_home), omp.encode_cwd(cwd, norm_home, temp_root, case_insensitive))
end

function omp.candidate_session_dirs_for_cwd(
	cwd: string,
	home: string?,
	temp_root: string?
): { string }
	local norm_cwd = path_util.normalize(cwd)
	local dirs: { string } = {}
	local seen: { [string]: boolean } = {}
	local ci = default_case_insensitive or path_util.is_windows_path(norm_cwd)

	local function add_dir(d: string)
		local key = if ci then d:lower() else d
		if not seen[key] then
			seen[key] = true
			table.insert(dirs, d)
		end
	end

	local eff_temp = effective_temp(temp_root)
	if eff_temp ~= "" then
		local temp_rel = relative_within_root(norm_cwd, eff_temp, is_ci_for_paths(norm_cwd, eff_temp, nil))
		if temp_rel ~= nil then
			-- 优先命中 `oh-my-pi` 的 `-tmp-...` 桶，同时保留非 temp 兜底桶兼容旧版或手工目录
			add_dir(omp.session_dir_for_cwd(norm_cwd, home, eff_temp))
		end
	end

	add_dir(omp.session_dir_for_cwd(norm_cwd, home, ""))
	if text.starts_with(norm_cwd, "/var/") or text.starts_with(norm_cwd, "/tmp/") then
		add_dir(omp.session_dir_for_cwd("/private" .. norm_cwd, home, ""))
	elseif text.starts_with(norm_cwd, "/private/var/") or text.starts_with(norm_cwd, "/private/tmp/") then
		add_dir(omp.session_dir_for_cwd(norm_cwd:sub(9), home, ""))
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

local function extract_worktree_branch_from_encoded_dir(entry: string, enc: string, ci: boolean?): string?
	local wt_prefix, require_double_dash_tail = build_worktree_encoded_prefix(enc)
	local matched = if ci == true
		then text.starts_with(entry:lower(), wt_prefix:lower())
		else text.starts_with(entry, wt_prefix)
	if not matched then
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

local function is_not_found_fs_error(err: any): boolean
	local msg = tostring(err or ""):lower()
	return msg:find("no such file", 1, true) ~= nil
		or msg:find("enoent", 1, true) ~= nil
		or msg:find("cannot find the file", 1, true) ~= nil
		or msg:find("cannot find the path", 1, true) ~= nil
		or msg:find("not found", 1, true) ~= nil
end

-- L1 有界同步快路径：向 `fs_read` 传入 `HEADER_FAST_READ_MAX_BYTES`（64 KiB），
-- 对超大 `.jsonl` 零分配快速拒绝并交由 L2 跨平台异步流式读头，绝不在 UI 线程无界加载数十 MB 会话文件。
local function try_fast_read_header(
	path: string,
	fs_read: ((string, number?) -> string)?,
	json_decode: (string) -> any
): (boolean, boolean, string?, string?, string?, string?, string?)
	if fs_read == nil then
		return false, false, nil, nil, nil, nil, nil
	end
	local ok, raw = pcall(fs_read, path, const.HEADER_FAST_READ_MAX_BYTES)
	if ok and type(raw) == "string" then
		if raw == "" then
			return true, false, nil, nil, "", nil, nil
		end
		local title, sid, head, session_cwd, continuation_of = omp.parse_session_header_text(raw, json_decode)
		return true, false, title, sid, head, session_cwd, continuation_of
	end
	return false, is_not_found_fs_error(raw), nil, nil, nil, nil, nil
end

-- 同步有界读取 `.jsonl` 文件头（严格传入 `HEADER_FAST_READ_MAX_BYTES`，避免同步无界读取大文件）。
function omp.read_session_header(
	path: string,
	fs_read: (string, number?) -> string,
	json_decode: (string) -> any
): (string?, string?, string?, string?, string?)
	local ok_read, _, title, sid, head, session_cwd, continuation_of = try_fast_read_header(path, fs_read, json_decode)
	if not ok_read then
		return nil, nil, nil, nil, nil
	end
	return title, sid, head, session_cwd, continuation_of
end

-- 两级读取首行标题：先走 L1 有界 `fs_read(path, 64 KiB)` 零进程快路径；超大文件回退 L2 `SystemGateway.read_file_heads` 跨平台异步流式读头。
function omp.read_first_line_title(
	path: string,
	process_run: ProcessRunFn?,
	fs_read: ((string, number?) -> string)?,
	json_decode: (string) -> any,
	cb: (title: string?, cx: any) -> ()
)
	local ok_fast, missing, title = try_fast_read_header(path, fs_read, json_decode)
	if ok_fast or missing then
		cb(title, nil)
		return
	end
	if process_run ~= nil and platform_gateway ~= nil then
		local started = platform_gateway.read_file_heads({ path }, 1, process_run :: any, function(heads, cx)
			local raw_head = heads[path]
			local parsed_title = if type(raw_head) == "string" and raw_head ~= ""
				then omp.parse_session_header_text(raw_head, json_decode)
				else nil
			cb(parsed_title, cx)
		end)
		if started then
			return
		end
	end
	cb(nil, nil)
end

function omp.read_session_continuation(
	path: string,
	process_run: ProcessRunFn?,
	fs_read: ((string, number?) -> string)?,
	json_decode: (string) -> any,
	cb: (read_ok: boolean, continuation_of: string?, title: string?, cx: any) -> ()
)
	local ok_fast, missing, title, _, head, _, continuation_of = try_fast_read_header(path, fs_read, json_decode)
	if ok_fast then
		cb(head ~= nil and head ~= "", continuation_of, title, nil)
		return
	end
	if missing then
		cb(false, nil, nil, nil)
		return
	end
	if process_run ~= nil and platform_gateway ~= nil then
		local started = platform_gateway.read_file_heads(
			{ path },
			const.HEADER_READ_MAX_LINES,
			process_run :: any,
			function(heads, cx)
				local raw_head = heads[path]
				if type(raw_head) == "string" and raw_head ~= "" then
					local h_title, _, parsed_head, _, h_cont = omp.parse_session_header_text(raw_head, json_decode)
					cb(parsed_head ~= "", h_cont, h_title, cx)
				else
					cb(false, nil, nil, cx)
				end
			end
		)
		if started then
			return
		end
	end
	cb(false, nil, nil, nil)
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

	local ci = default_case_insensitive or path_util.is_windows_path(cwd) or path_util.is_windows_path(norm_home)
	local ok, entries = pcall(fs_list, root_dir)
	if ok and type(entries) == "table" then
		-- 1. 主仓会话目录优先
		for _, entry in ipairs(entries) do
			local entry_cmp = if ci then entry:lower() else entry
			for _, enc in ipairs(encoded_variants) do
				local enc_cmp = if ci then enc:lower() else enc
				if entry_cmp == enc_cmp then
					add_dir(path_util.join(root_dir, entry), nil, 1)
				end
			end
		end
		-- 2. Worktree 会话目录（`<encoded_cwd>-.worktrunk-worktrees-<branch>[--]`）
		for _, entry in ipairs(entries) do
			for _, enc in ipairs(encoded_variants) do
				local branch = extract_worktree_branch_from_encoded_dir(entry, enc, ci)
				if branch ~= nil then
					add_dir(path_util.join(root_dir, entry), branch, 2)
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

local function finish_batch_with_overflow(
	titles_by_path: { [string]: string },
	overflow_paths: { string },
	process_run: ProcessRunFn?,
	json_decode: (string) -> any,
	done_cx: any,
	on_done: (titles_by_path: { [string]: string }, cx: any) -> ()
)
	if #overflow_paths > 0 and process_run ~= nil and platform_gateway ~= nil then
		local started = platform_gateway.read_file_heads(overflow_paths, 1, process_run :: any, function(heads, cx)
			for _, p in ipairs(overflow_paths) do
				local raw_head = heads[p]
				if type(raw_head) == "string" and raw_head ~= "" then
					local t = omp.parse_session_header_text(raw_head, json_decode)
					if t and t ~= "" then
						titles_by_path[p] = t
					end
				end
			end
			on_done(titles_by_path, cx or done_cx)
		end)
		if started then
			return
		end
	end
	on_done(titles_by_path, done_cx)
end

-- 两级批量读取首行标题：
-- L1 先对每个文件走有界 `fs_read(path, 64 KiB)` 零进程快路径（大批次经 `yield_timer` 按片让步保护 50ms UI 预算）；
-- L2 仅对超 64 KiB 被有界拒绝的超大 `.jsonl` 发起单次跨平台异步 `SystemGateway.read_file_heads` 流式读头。
function omp.read_first_line_titles_batch(
	paths_list: { string },
	process_run: ProcessRunFn?,
	fs_read: ((string, number?) -> string)?,
	json_decode: (string) -> any,
	initial_cx: any,
	on_done: (titles_by_path: { [string]: string }, cx: any) -> (),
	yield_timer: ((ms: number, fn: (cx: any?) -> ()) -> ())?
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

	local titles_by_path: { [string]: string } = {}
	local overflow_paths: { string } = {}

	local function probe_one(p: string)
		local ok_fast, missing, t = try_fast_read_header(p, fs_read, json_decode)
		if ok_fast then
			if t and t ~= "" then
				titles_by_path[p] = t
			end
		elseif not missing then
			table.insert(overflow_paths, p)
		end
	end

	if fs_read ~= nil and yield_timer ~= nil and #unique_paths > BATCH_FS_SLICE_SIZE then
		local idx = 1
		local function step(cur_cx: any?)
			local last = math.min(#unique_paths, idx + BATCH_FS_SLICE_SIZE - 1)
			for i = idx, last do
				probe_one(unique_paths[i])
			end
			idx = last + 1
			if idx > #unique_paths then
				finish_batch_with_overflow(titles_by_path, overflow_paths, process_run, json_decode, cur_cx or initial_cx, on_done)
			else
				yield_timer(1, step)
			end
		end
		step(initial_cx)
		return
	end

	for _, p in ipairs(unique_paths) do
		probe_one(p)
	end
	finish_batch_with_overflow(titles_by_path, overflow_paths, process_run, json_decode, initial_cx, on_done)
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
	on_done: (sessions: { OmpSessionInfo }, cx: any) -> (),
	yield_timer: ((ms: number, fn: (cx: any?) -> ()) -> ())?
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
		end,
		yield_timer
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

local function shell_quote_arg(arg: string, custom_quote: ((string) -> string)?): string
	if custom_quote ~= nil then
		return custom_quote(arg)
	end
	if platform_gateway ~= nil then
		return platform_gateway.quote_shell_arg(arg)
	end
	return "'" .. (arg:gsub("'", "'\\''")) .. "'"
end

function omp.build_omp_resume_command(resume_arg: string, custom_quote: ((string) -> string)?): string
	return "omp --resume " .. shell_quote_arg(resume_arg, custom_quote)
end

-- 构造新建 omp 会话启动命令：未指定返回 `"omp"`；支持逻辑角色、裸 slug 与 `<base>:<thinking>` 自动拆分；非法值报错不静默回落。
function omp.build_omp_start_command(model: string?, custom_quote: ((string) -> string)?): (string?, string?)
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
				.. shell_quote_arg(base, custom_quote)
				.. " --thinking "
				.. shell_quote_arg(lower_level, custom_quote),
				nil
		end
	end
	return "omp --model " .. shell_quote_arg(trimmed, custom_quote), nil
end

return omp
