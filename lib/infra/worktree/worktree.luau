--!strict
-- Layer 3: Worktrunk (`wt`) CLI 封装、流式执行与 SM06 Worktree 生命周期辅助
-- (`Wt_None` | `Wt_Creating` | `Wt_Active` | `Wt_Merging` | `Wt_Conflict`)。

local const = require("../../domain/const")
local path_util = require("../../domain/path_util")
local text = require("../../domain/text")

local worktree = {}

export type WtProcessResult = {
	status: number,
	stdout: string,
	stderr: string,
	timed_out: boolean,
}

export type WtProcessRunner<C> = (
	argv: { string },
	opts: { cwd: string?, env: { [string]: string }?, timeout_ms: number? },
	cb: (res: WtProcessResult, cx: C?) -> ()
) -> ()

export type WtSpawnExit = {
	pid: number,
	status: number,
	stderr: string,
}

export type WtSpawnOptions<C> = {
	cwd: string?,
	env: { [string]: string }?,
	split: ("lines" | "chunks")?,
	stdout: ((data: string, cx: C?) -> ())?,
	stderr: ((data: string, cx: C?) -> ())?,
	exit: ((result: WtSpawnExit, cx: C?) -> ())?,
}

export type WtSpawnHandle = {
	pid: number,
	kill: (self: any, signal: ("terminate" | "interrupt" | "kill")?) -> (),
}

export type WtProcessSpawner<C> = (argv: { string }, opts: WtSpawnOptions<C>) -> WtSpawnHandle
export type WtTimerFn<C> = (ms: number, fn: (cx: C?) -> ()) -> ()
export type WtMergeOutcome = "merged" | "already_absent"

export type WtMergeResult = {
	outcome: WtMergeOutcome,
	branch: string?,
	committed: boolean?,
	squashed: boolean?,
	rebased: boolean?,
	removed: boolean?,
}

export type PendingWtMergeRecord = {
	pid: number,
	project_pid: string,
	project_root: string,
	id_key: string,
	task_id: string,
	branches: { string },
	idx: number,
	repo_cwd: string,
	visible_lane: string,
	card_tags: { string },
	started_ms: number,
	trigger_pane_id: number?,
	trigger_session_id: string?,
	session_ids: { string }?,
	body_snapshot: string?,
}

export type WtStreamExecOptions<C> = {
	cwd: string,
	env: { [string]: string },
	timeout_ms: number,
	process_spawn: WtProcessSpawner<C>?,
	process_run: WtProcessRunner<C>?,
	timer: WtTimerFn<C>?,
	on_started: ((pid: number) -> ())?,
	on_progress: ((progress: string, cx: C?) -> ())?,
}

export type MergeCardWorktreeDeps<C> = {
	wt_bin: string,
	repo_cwd: string,
	home: string,
	path_env: string?,
	process_run: WtProcessRunner<C>?,
	process_spawn: WtProcessSpawner<C>?,
	timer: WtTimerFn<C>?,
	on_started: ((pid: number) -> ())?,
	on_progress: ((progress: string, cx: C?) -> ())?,
	json_decode: (string) -> any,
}

local UTF8_CHECK = "\226\156\147" -- ✓
local UTF8_BULLSEYE = "\226\151\142" -- ◎
local UTF8_CIRCLE = "\226\151\139" -- ○
local UTF8_CROSS = "\226\156\151" -- ✗
local PROGRESS_PREFIXES = { UTF8_CHECK, UTF8_BULLSEYE, UTF8_CIRCLE, UTF8_CROSS }

function worktree.validate_branch_input(raw: string): (string?, string?)
	local trimmed = text.trim(raw)
	if trimmed == "" then
		return nil, "Branch name cannot be empty."
	end
	if trimmed:sub(1, 1) == "-" then
		return nil, "Branch name cannot start with '-'."
	end
	return trimmed, nil
end

local function known_bin_dirs(home: string): { string }
	local norm_home = path_util.normalize(home)
	local dirs: { string } = {
		"/opt/homebrew/bin",
		"/opt/homebrew/sbin",
		"/usr/local/bin",
		"/usr/local/sbin",
	}
	if norm_home ~= "" and norm_home ~= "/" then
		for _, rel in ipairs({
			"/.local/share/fnm/aliases/default/bin",
			"/Library/pnpm",
			"/Library/pnpm/bin",
			"/.bun/bin",
			"/.volta/bin",
			"/.asdf/shims",
			"/.local/share/mise/shims",
			"/.cargo/bin",
			"/.local/bin",
			"/bin",
		}) do
			table.insert(dirs, norm_home .. rel)
		end
	end
	return dirs
end

local function split_path_env(path_env: string?): { string }
	local out: { string } = {}
	if type(path_env) ~= "string" or path_env == "" then
		return out
	end
	for entry in path_env:gmatch("[^:]+") do
		local trimmed = text.trim(entry)
		if trimmed ~= "" then
			table.insert(out, path_util.normalize(trimmed))
		end
	end
	return out
end

local function join_bin_path(dir: string, bin_name: string): string
	return (if dir == "/" then "" else dir) .. "/" .. bin_name
end

-- 统一的可执行文件候选查找器（去重并按候选顺序探测 `fs_exists`）
local function find_first_existing_executable(
	candidates: { string },
	fs_exists: (string) -> boolean
): string?
	local checked: { [string]: boolean } = {}
	for _, cand in ipairs(candidates) do
		if cand ~= "" and not checked[cand] then
			checked[cand] = true
			local ok, exists = pcall(fs_exists, cand)
			if ok and exists then
				return cand
			end
		end
	end
	return nil
end

local function collect_standard_bin_candidates(bin_name: string, home: string, path_env: string?): { string }
	local candidates: { string } = {}
	for _, dir in ipairs(split_path_env(path_env)) do
		table.insert(candidates, join_bin_path(dir, bin_name))
	end
	for _, dir in ipairs(known_bin_dirs(home)) do
		table.insert(candidates, join_bin_path(dir, bin_name))
	end
	return candidates
end

function worktree.resolve_wt_executable(
	home: string,
	path_env: string?,
	fs_exists: (string) -> boolean
): string?
	return find_first_existing_executable(collect_standard_bin_candidates("wt", home, path_env), fs_exists)
end

function worktree.resolve_tern_executable(
	home: string,
	path_env: string?,
	fs_exists: (string) -> boolean
): string
	local candidates: { string } = { "/Applications/Tern.app/Contents/MacOS/tern" }
	if home ~= "" then
		local norm_home = path_util.normalize(home)
		table.insert(candidates, norm_home .. "/.local/bin/tern")
		table.insert(candidates, norm_home .. "/bin/tern")
	end
	for _, dir in ipairs(split_path_env(path_env)) do
		table.insert(candidates, join_bin_path(dir, "tern"))
	end
	return find_first_existing_executable(candidates, fs_exists) or "tern"
end

function worktree.resolve_omp_executable(
	home: string,
	path_env: string?,
	fs_exists: (string) -> boolean
): string
	return find_first_existing_executable(collect_standard_bin_candidates("omp", home, path_env), fs_exists) or "omp"
end

function worktree.build_wt_env(home: string, path_env: string?): { [string]: string }
	local seen: { [string]: boolean } = {}
	local dirs: { string } = {}
	local function add_dir(d: string)
		if d ~= "" and not seen[d] then
			seen[d] = true
			table.insert(dirs, d)
		end
	end
	for _, d in ipairs(split_path_env(path_env)) do
		add_dir(d)
	end
	for _, d in ipairs(known_bin_dirs(home)) do
		add_dir(d)
	end
	for _, sys_dir in ipairs({ "/usr/bin", "/bin", "/usr/sbin", "/sbin" }) do
		add_dir(sys_dir)
	end
	return { PATH = table.concat(dirs, ":") }
end

function worktree.build_wt_create_argv(wt_bin: string, branch: string): { string }
	return { wt_bin, "switch", "--create", branch, "--no-cd", "--format", "json", "-y" }
end

function worktree.build_wt_switch_argv(wt_bin: string, branch: string): { string }
	return { wt_bin, "switch", branch, "--no-cd", "--format", "json", "-y" }
end

function worktree.build_wt_merge_argv(wt_bin: string, branch: string, repo_cwd: string?): { string }
	if type(repo_cwd) == "string" and repo_cwd ~= "" then
		return { wt_bin, "-C", repo_cwd, "merge", "--branch", branch, "--format", "json", "-y" }
	end
	return { wt_bin, "merge", "--branch", branch, "--format", "json", "-y" }
end

local function is_progress_line(line: string): boolean
	return text.starts_with(line, UTF8_CHECK)
		or text.starts_with(line, UTF8_BULLSEYE)
		or text.starts_with(line, UTF8_CIRCLE)
end

function worktree.sanitize_wt_progress_line(raw_line: string): string?
	if type(raw_line) ~= "string" or raw_line == "" then
		return nil
	end
	local last_cr_seg = raw_line
	if raw_line:find("\r", 1, true) ~= nil then
		for seg in raw_line:gmatch("[^\r]+") do
			if text.trim(seg) ~= "" then
				last_cr_seg = seg
			end
		end
	end
	local clean = text.trim(text.strip_ansi(last_cr_seg))
	if clean == "" then
		return nil
	end
	local first_ch = clean:sub(1, 1)
	if first_ch == "{" or first_ch == "}" or first_ch == "[" or first_ch == "]" or first_ch == '"' then
		return nil
	end
	for _, prefix in ipairs(PROGRESS_PREFIXES) do
		if text.starts_with(clean, prefix) then
			clean = text.trim(clean:sub(#prefix + 1))
			break
		end
	end
	clean = text.trim((clean:gsub("%s+", " ")))
	if clean == "" then
		return nil
	end
	return text.truncate_utf8(clean, const.WT_PROGRESS_MAX_CHARS)
end

local function append_tail_line(buf: string, line: string, max_bytes: number): string
	local combined = if buf == "" then line else (buf .. "\n" .. line)
	if #combined <= max_bytes then
		return combined
	end
	local start_idx = #combined - max_bytes + 1
	while start_idx <= #combined do
		local b = string.byte(combined, start_idx)
		if b < 0x80 or b >= 0xC0 then
			break
		end
		start_idx += 1
	end
	return combined:sub(start_idx)
end

local function is_diagnostic_detail_line(line: string): boolean
	local lower = line:lower()
	return lower:find("error:", 1, true) ~= nil
		or lower:find("fatal:", 1, true) ~= nil
		or lower:find("command not found", 1, true) ~= nil
		or lower:find("permission denied", 1, true) ~= nil
		or lower:find("failed", 1, true) ~= nil
		or lower:find("cannot ", 1, true) ~= nil
end

function worktree.extract_wt_error(res: WtProcessResult): string
	if res.timed_out then
		return "wt switch timed out (a pre-start or post-create hook may be hanging)."
	end
	local combined = text.strip_ansi((res.stderr or "") .. "\n" .. (res.stdout or ""))
	local lines: { string } = {}
	for raw_line in combined:gmatch("[^\r\n]+") do
		local t = text.trim(raw_line)
		if t ~= "" then
			table.insert(lines, t)
		end
	end
	if #lines == 0 then
		return "wt exited with code " .. tostring(res.status)
	end

	local selected: { string } = {}
	local cross_idx: number? = nil
	for idx, l in ipairs(lines) do
		if text.starts_with(l, UTF8_CROSS) then
			cross_idx = idx
			table.insert(selected, l)
			break
		end
	end

	if cross_idx ~= nil then
		for idx = cross_idx + 1, #lines do
			if not is_progress_line(lines[idx]) then
				table.insert(selected, lines[idx])
				if #selected >= 3 then
					break
				end
			end
		end
	else
		for _, l in ipairs(lines) do
			if is_diagnostic_detail_line(l) and not is_progress_line(l) then
				table.insert(selected, l)
				if #selected >= 3 then
					break
				end
			end
		end
	end

	if #selected == 0 then
		for i = #lines, 1, -1 do
			if not is_progress_line(lines[i]) then
				table.insert(selected, 1, lines[i])
				break
			end
		end
	end

	local msg = if #selected > 0 then table.concat(selected, " — ") else lines[#lines]
	if #msg > 280 then
		msg = text.truncate_utf8(msg, 277)
	end
	return msg
end

local function extract_json_slice(raw: string, open_char: string, close_char: string): string?
	local first_idx = raw:find(open_char, 1, true)
	if not first_idx then
		return nil
	end
	local last_idx: number? = nil
	local pos = first_idx
	while true do
		local nxt = raw:find(close_char, pos, true)
		if not nxt then
			break
		end
		last_idx = nxt
		pos = nxt + 1
	end
	if not last_idx or last_idx < first_idx then
		return nil
	end
	return raw:sub(first_idx, last_idx)
end

local function decode_json_object_with_slice(raw_out: string, json_decode: (string) -> any): { [string]: any }?
	if raw_out == "" then
		return nil
	end
	local ok, decoded = pcall(json_decode, raw_out)
	if not ok or type(decoded) ~= "table" then
		local slice = extract_json_slice(raw_out, "{", "}")
		if slice then
			ok, decoded = pcall(json_decode, slice)
		end
	end
	return if ok and type(decoded) == "table" then decoded else nil
end

local function extract_wt_path_field(item: any): string?
	if type(item) ~= "table" then
		return nil
	end
	local raw_p = if type(item.path) == "string"
		then item.path
		elseif type(item.worktree_path) == "string" then item.worktree_path
		elseif type(item.worktree) == "string" then item.worktree
		else ""
	local trimmed = text.trim(raw_p)
	return if trimmed ~= "" then path_util.normalize(trimmed) else nil
end

function worktree.parse_wt_create_result(
	res: WtProcessResult,
	json_decode: (string) -> any
): (string?, string?, string?)
	if res.timed_out or res.status ~= 0 then
		return nil, nil, worktree.extract_wt_error(res)
	end
	local raw_out = text.trim(res.stdout or "")
	if raw_out == "" then
		return nil, nil, "wt switch returned empty output"
	end
	local decoded = decode_json_object_with_slice(raw_out, json_decode)
	if not decoded then
		return nil, nil, "Failed to parse wt JSON output"
	end
	local wt_path = extract_wt_path_field(decoded)
	if not wt_path then
		return nil, nil, "wt output did not include a worktree path"
	end
	local wt_branch = if type(decoded.branch) == "string" and text.trim(decoded.branch) ~= ""
		then text.trim(decoded.branch)
		else nil
	return path_util.normalize(wt_path), wt_branch, nil
end

function worktree.is_branch_already_exists(res: WtProcessResult): boolean
	if res.timed_out or res.status == 0 then
		return false
	end
	local lower = text.strip_ansi((res.stderr or "") .. "\n" .. (res.stdout or "")):lower()
	if lower:find("run without --create", 1, true) ~= nil then
		return true
	end
	return lower:find("branch ", 1, true) ~= nil and lower:find("already exists", 1, true) ~= nil
end

worktree.is_path_inside_worktree = path_util.is_path_inside_dir

function worktree.is_main_worktree(
	wt_path: string?,
	base_cwd: string?,
	fs_exists: ((string) -> boolean)?
): boolean
	if type(wt_path) ~= "string" then
		return false
	end
	local norm_wt = path_util.normalize(text.trim(wt_path))
	if norm_wt == "" or norm_wt == "/" or norm_wt == "." then
		return false
	end
	if worktree.is_path_inside_worktree(base_cwd, norm_wt) then
		return true
	end
	if fs_exists ~= nil then
		local ok, has_git_head = pcall(fs_exists, norm_wt .. "/.git/HEAD")
		if ok and has_git_head then
			return true
		end
	end
	return false
end

local ABSENT_PATTERNS = {
	"no branch or worktree named",
	"no worktree found",
	"worktree does not exist",
	"branch does not exist",
	"branch not found",
	"not a worktree",
	"cannot find worktree",
}

local function matches_absent_pattern(line: string): boolean
	local lower = line:lower()
	for _, pat in ipairs(ABSENT_PATTERNS) do
		if lower:find(pat, 1, true) ~= nil then
			return true
		end
	end
	return false
end

local function has_hook_failure_context(raw: string): boolean
	local lower = raw:lower()
	if
		lower:find("pre-merge", 1, true) ~= nil
		or lower:find("pre_merge", 1, true) ~= nil
		or lower:find("pre-remove", 1, true) ~= nil
		or lower:find("pre_remove", 1, true) ~= nil
		or lower:find("pre-commit", 1, true) ~= nil
		or lower:find("post-merge", 1, true) ~= nil
	then
		return true
	end
	local has_hook_word = (" " .. lower .. " "):match("[^%w]hooks?[^%w]") ~= nil
	if has_hook_word then
		if
			lower:find("fail", 1, true) ~= nil
			or lower:find("error", 1, true) ~= nil
			or lower:find("exit", 1, true) ~= nil
			or lower:find("abort", 1, true) ~= nil
			or lower:find("command", 1, true) ~= nil
		then
			return true
		end
	end
	return false
end

-- 仅对 `wt` 自身诊断行检查 `ABSENT_PATTERNS`：若已进入 `◎`/`✓` 步骤或含 hook 失败上下文，绝不判 `already_absent`。
local function is_wt_own_already_absent_diagnostic(res: WtProcessResult): boolean
	local stderr_clean = text.strip_ansi(res.stderr or "")
	local stdout_clean = text.strip_ansi(res.stdout or "")
	if has_hook_failure_context(stderr_clean .. "\n" .. stdout_clean) then
		return false
	end

	local cross_lines: { string } = {}
	local plain_diag_lines: { string } = {}
	for raw_line in stderr_clean:gmatch("[^\r\n]+") do
		local line = text.trim(raw_line)
		if line ~= "" then
			if is_progress_line(line) then
				return false
			end
			if text.starts_with(line, UTF8_CROSS) then
				table.insert(cross_lines, line)
			elseif
				text.starts_with(line:lower(), "error:")
				or text.starts_with(line:lower(), "wt:")
				or #plain_diag_lines == 0
			then
				table.insert(plain_diag_lines, line)
			end
		end
	end

	if #cross_lines == 0 and #plain_diag_lines == 0 then
		for raw_line in stdout_clean:gmatch("[^\r\n]+") do
			local line = text.trim(raw_line)
			if line ~= "" then
				if is_progress_line(line) then
					return false
				end
				if text.starts_with(line, UTF8_CROSS) or text.starts_with(line:lower(), "wt:") then
					table.insert(cross_lines, line)
				end
			end
		end
	end

	if #cross_lines > 0 then
		for _, cl in ipairs(cross_lines) do
			if matches_absent_pattern(cl) then
				return true
			end
		end
		return false
	end

	for _, dl in ipairs(plain_diag_lines) do
		if matches_absent_pattern(dl) then
			return true
		end
	end
	return false
end

function worktree.parse_wt_merge_result(
	res: WtProcessResult,
	json_decode: (string) -> any
): (WtMergeResult?, string?)
	if res.timed_out then
		return nil, "wt merge timed out (a pre-merge or pre-remove hook may be hanging)."
	end
	if res.status ~= 0 then
		if is_wt_own_already_absent_diagnostic(res) then
			return { outcome = "already_absent" }, nil
		end
		return nil, worktree.extract_wt_error(res)
	end

	local decoded = decode_json_object_with_slice(text.trim(res.stdout or ""), json_decode)
	local branch = if decoded and type(decoded.branch) == "string" and text.trim(decoded.branch) ~= ""
		then text.trim(decoded.branch)
		else nil

	if decoded == nil and is_wt_own_already_absent_diagnostic(res) then
		return { outcome = "already_absent", branch = branch }, nil
	end

	return {
		outcome = "merged",
		branch = branch,
		committed = if decoded and type(decoded.committed) == "boolean" then decoded.committed else nil,
		squashed = if decoded and type(decoded.squashed) == "boolean" then decoded.squashed else nil,
		rebased = if decoded and type(decoded.rebased) == "boolean" then decoded.rebased else nil,
		removed = if decoded and type(decoded.removed) == "boolean" then decoded.removed else nil,
	}, nil
end

local function exec_via_spawn<C>(
	spawner: WtProcessSpawner<C>,
	argv: { string },
	opts: WtStreamExecOptions<C>,
	initial_cx: C?,
	on_done: (res: WtProcessResult?, spawn_err: string?, cx: C?) -> ()
)
	local stdout_buf = ""
	local stderr_buf = ""
	local settled = false
	local timed_out = false
	local sync_call = true

	local ok_spawn, child_or_err = pcall(spawner, argv, {
		cwd = opts.cwd,
		env = opts.env,
		split = "lines",
		stdout = function(line: string, _line_cx: C?)
			if not settled then
				stdout_buf = append_tail_line(stdout_buf, line, const.WT_STREAM_CAPTURE_BYTES)
			end
		end,
		stderr = function(line: string, line_cx: C?)
			if settled then
				return
			end
			stderr_buf = append_tail_line(stderr_buf, line, const.WT_STREAM_CAPTURE_BYTES)
			if opts.on_progress ~= nil then
				local prog = worktree.sanitize_wt_progress_line(line)
				if prog ~= nil then
					opts.on_progress(prog, line_cx)
				end
			end
		end,
		exit = function(exit_res: WtSpawnExit, exit_cx: C?)
			if settled then
				return
			end
			settled = true
			local effective_stderr = if stderr_buf ~= "" then stderr_buf else (exit_res.stderr or "")
			on_done({
				status = exit_res.status,
				stdout = stdout_buf,
				stderr = effective_stderr,
				timed_out = timed_out,
			}, nil, exit_cx or (if sync_call then initial_cx else nil))
		end,
	})
	sync_call = false
	if not ok_spawn then
		settled = true
		on_done(nil, tostring(child_or_err), initial_cx)
		return
	end

	local child = child_or_err :: WtSpawnHandle
	if settled then
		return
	end
	if opts.on_started ~= nil and type(child) == "table" and type(child.pid) == "number" then
		opts.on_started(child.pid)
	end
	if opts.timer ~= nil and opts.timeout_ms > 0 then
		opts.timer(opts.timeout_ms, function(_timer_cx: C?)
			if not settled then
				timed_out = true
				pcall(function()
					child:kill("kill")
				end)
			end
		end)
	end
end

local function exec_via_run<C>(
	runner: WtProcessRunner<C>,
	argv: { string },
	opts: WtStreamExecOptions<C>,
	initial_cx: C?,
	on_done: (res: WtProcessResult?, spawn_err: string?, cx: C?) -> ()
)
	local sync_call = true
	local ok_run, run_err = pcall(
		runner,
		argv,
		{ cwd = opts.cwd, env = opts.env, timeout_ms = opts.timeout_ms },
		function(run_res: WtProcessResult, run_cx: C?)
			on_done(run_res, nil, run_cx or (if sync_call then initial_cx else nil))
		end
	)
	sync_call = false
	if not ok_run then
		on_done(nil, tostring(run_err), initial_cx)
	end
end

function worktree.exec_wt_streaming<C>(
	argv: { string },
	opts: WtStreamExecOptions<C>,
	initial_cx: C?,
	on_done: (res: WtProcessResult?, spawn_err: string?, cx: C?) -> ()
)
	if opts.process_spawn ~= nil then
		exec_via_spawn(opts.process_spawn, argv, opts, initial_cx, on_done)
	elseif opts.process_run ~= nil then
		exec_via_run(opts.process_run, argv, opts, initial_cx, on_done)
	else
		on_done(nil, "No process runner configured", initial_cx)
	end
end

function worktree.merge_worktree_for_card<C>(
	branch: string,
	deps: MergeCardWorktreeDeps<C>,
	initial_cx: C?,
	on_done: (res: WtMergeResult?, err_msg: string?, cx: C?) -> ()
)
	local clean_branch = text.trim(branch)
	if clean_branch == "" then
		on_done({ outcome = "already_absent", branch = "" }, nil, initial_cx)
		return
	end

	local env = worktree.build_wt_env(deps.home, deps.path_env)
	local merge_argv = worktree.build_wt_merge_argv(deps.wt_bin, clean_branch, deps.repo_cwd)
	local in_wt_call = true
	worktree.exec_wt_streaming(
		merge_argv,
		{
			cwd = deps.repo_cwd,
			env = env,
			timeout_ms = const.WT_REMOVE_TIMEOUT_MS,
			process_spawn = deps.process_spawn,
			process_run = deps.process_run,
			timer = deps.timer,
			on_started = deps.on_started,
			on_progress = deps.on_progress,
		},
		initial_cx,
		function(merge_res: WtProcessResult?, spawn_err: string?, merge_cx: C?)
			local wt_settled_sync = in_wt_call
			if merge_res == nil then
				on_done(nil, "Failed to invoke wt merge: " .. tostring(spawn_err), merge_cx)
				return
			end
			local parsed, merge_err = worktree.parse_wt_merge_result(merge_res, deps.json_decode)
			if parsed ~= nil then
				if parsed.branch == nil then
					parsed.branch = clean_branch
				end
				-- 二次确定性校验：疑似 `already_absent` 时若 `refs/heads/<branch>` 仍存在，绝不弃置未合入分支。
				if parsed.outcome == "already_absent" and deps.process_run ~= nil and deps.repo_cwd ~= "" then
					local git_settled = false
					local git_argv = {
						"git",
						"-C",
						deps.repo_cwd,
						"rev-parse",
						"--verify",
						"--quiet",
						"refs/heads/" .. clean_branch,
					}
					local ok_git = pcall(
						deps.process_run,
						git_argv,
						{ cwd = deps.repo_cwd, env = env, timeout_ms = 5000 },
						function(git_res: WtProcessResult?, git_cx: C?)
							if git_settled then
								return
							end
							git_settled = true
							local eff_cx = if git_cx ~= nil then git_cx else merge_cx
							if type(git_res) == "table" and not git_res.timed_out and git_res.status == 0 then
								local diag = if merge_res.status ~= 0
									then worktree.extract_wt_error(merge_res)
									else (
										"wt merge reported branch '"
										.. clean_branch
										.. "' absent, but refs/heads/"
										.. clean_branch
										.. " still exists"
									)
								on_done(nil, diag, eff_cx)
								return
							end
							on_done(parsed, nil, eff_cx)
						end
					)
					if not ok_git or (wt_settled_sync and deps.process_spawn == nil and not git_settled) then
						git_settled = true
						on_done(parsed, nil, merge_cx)
					end
					return
				end
				on_done(parsed, nil, merge_cx)
				return
			end
			on_done(nil, merge_err or ("Failed to merge worktree '" .. clean_branch .. "'"), merge_cx)
		end
	)
	in_wt_call = false
end

local function default_kv_get(key: string): any
	if tern and tern.kv and tern.kv.get then
		local ok, val = pcall(tern.kv.get, key)
		if ok then
			return val
		end
	end
	return nil
end

local function default_kv_set(key: string, value: any)
	if tern and tern.kv and tern.kv.set then
		pcall(tern.kv.set, key, value)
	end
end

local function is_valid_pending_record(rec: any): boolean
	return type(rec) == "table"
		and type(rec.pid) == "number"
		and type(rec.project_pid) == "string"
		and rec.project_pid ~= ""
		and type(rec.id_key) == "string"
		and rec.id_key ~= ""
		and type(rec.branches) == "table"
		and type(rec.idx) == "number"
		and rec.idx >= 1
		and rec.idx <= #rec.branches
end

function worktree.load_pending_merges(kv_get: ((string) -> any)?): { [string]: PendingWtMergeRecord }
	local getter = kv_get or default_kv_get
	local raw = getter(const.KV_WT_PENDING_MERGES)
	local out: { [string]: PendingWtMergeRecord } = {}
	if type(raw) ~= "table" then
		return out
	end
	for k, v in pairs(raw) do
		if type(k) == "string" and is_valid_pending_record(v) then
			out[k] = v :: PendingWtMergeRecord
		end
	end
	return out
end

function worktree.save_pending_merge(
	rec: PendingWtMergeRecord,
	kv_get: ((string) -> any)?,
	kv_set: ((string, any) -> ())?
)
	local setter = kv_set or default_kv_set
	local map = worktree.load_pending_merges(kv_get)
	map[text.format_integer_id(rec.pid)] = rec
	setter(const.KV_WT_PENDING_MERGES, map)
end

function worktree.remove_pending_merge(
	pid: number,
	kv_get: ((string) -> any)?,
	kv_set: ((string, any) -> ())?
): PendingWtMergeRecord?
	local setter = kv_set or default_kv_set
	local map = worktree.load_pending_merges(kv_get)
	local key = text.format_integer_id(pid)
	local existing = map[key]
	if existing == nil then
		return nil
	end
	map[key] = nil
	setter(const.KV_WT_PENDING_MERGES, if next(map) ~= nil then map else nil)
	return existing
end

function worktree.is_ps_wt_merge_process(ps_stdout: string, expected_branch: string?): boolean
	if type(ps_stdout) ~= "string" or ps_stdout == "" then
		return false
	end
	local trimmed = text.trim(ps_stdout)
	if trimmed == "" then
		return false
	end
	local has_wt = trimmed:match("^wt%s") ~= nil
		or trimmed:match("/wt%s") ~= nil
		or trimmed:match("%swt%s") ~= nil
	if not has_wt or trimmed:find("merge", 1, true) == nil then
		return false
	end
	if type(expected_branch) == "string" and expected_branch ~= "" then
		return trimmed:find(expected_branch, 1, true) ~= nil
	end
	return true
end

return worktree
