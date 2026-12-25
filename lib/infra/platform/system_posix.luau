--!strict
-- Layer 2 (COLA infra/platform): POSIX（macOS / Linux）SystemGateway 实现（零全局 `tern` 耦合，可离线单测）。

local path_util = require("../../domain/path_util")
local system_gateway = require("../../domain/system_gateway")
local text = require("../../domain/text")

export type SystemGateway = system_gateway.SystemGateway
export type SystemProcessResult = system_gateway.SystemProcessResult
export type SystemProcessRunner = system_gateway.SystemProcessRunner

export type PosixOptions = {
	os_name: string?,
	getenv: ((string) -> string?)?,
}

local system_posix = {}

local function safe_getenv(getenv_fn: ((string) -> string?)?, key: string): string
	if getenv_fn == nil then
		return ""
	end
	local ok, val = pcall(getenv_fn, key)
	if ok and type(val) == "string" then
		return val
	end
	return ""
end

local function known_bin_dirs(home: string): { string }
	local norm_home = path_util.normalize(home)
	local dirs: { string } = {
		"/opt/homebrew/bin",
		"/opt/homebrew/sbin",
		"/usr/local/bin",
		"/usr/local/sbin",
	}
	if norm_home ~= "" and not path_util.is_root(norm_home) then
		for _, rel in ipairs({
			".local/share/fnm/aliases/default/bin",
			"Library/pnpm",
			"Library/pnpm/bin",
			".bun/bin",
			".volta/bin",
			".asdf/shims",
			".local/share/mise/shims",
			".cargo/bin",
			".local/bin",
			"bin",
		}) do
			table.insert(dirs, path_util.join(norm_home, rel))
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

local function find_first_existing(candidates: { string }, fs_exists: (string) -> boolean): string?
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

function system_posix.quote_shell_arg(arg: string): string
	return "'" .. (arg:gsub("'", "'\\''")) .. "'"
end

-- 解析 `head -n <lines> -- <file1> ...` 输出为 `{ [path] = head_text }`（支持单/多文件与多行头部）。
function system_posix.parse_head_output(stdout: string, paths_list: { string }): { [string]: string }
	local heads_by_path: { [string]: string } = {}
	if type(stdout) ~= "string" or stdout == "" or #paths_list == 0 then
		return heads_by_path
	end
	if #paths_list == 1 and not text.starts_with(stdout, "==> ") then
		heads_by_path[paths_list[1]] = stdout
		return heads_by_path
	end

	local valid_paths: { [string]: boolean } = {}
	for _, p in ipairs(paths_list) do
		valid_paths[p] = true
	end

	local current_path: string? = nil
	local buf: { string } = {}
	local function flush()
		if current_path ~= nil and #buf > 0 then
			while #buf > 0 and buf[#buf] == "" do
				table.remove(buf)
			end
			if #buf > 0 then
				heads_by_path[current_path] = table.concat(buf, "\n")
			end
		end
		buf = {}
	end

	for _, line in ipairs(text.split_lines(stdout)) do
		local header_path = line:match("^==> (.*) <==$")
		if header_path ~= nil and valid_paths[header_path] then
			flush()
			current_path = header_path
		elseif current_path ~= nil then
			table.insert(buf, line)
		end
	end
	flush()
	return heads_by_path
end

-- 校验 `ps -p <pid> -o args=` 输出是否匹配期望进程命令与参数标记。
function system_posix.matches_command_line(ps_stdout: string, expected_tokens: { string }): boolean
	if type(ps_stdout) ~= "string" or ps_stdout == "" then
		return false
	end
	local trimmed = text.trim(ps_stdout)
	if trimmed == "" then
		return false
	end
	if #expected_tokens == 0 then
		return true
	end

	-- 首个期望 token 视为命令名（要求精确命中命令边界，防止子串误匹配）
	local prog = expected_tokens[1]
	if type(prog) == "string" and prog ~= "" then
		local matched_prog = false
		for tok in trimmed:gmatch("%S+") do
			local clean = tok:gsub("^[\"']+", ""):gsub("[\"']+$", "")
			local base = clean:match("([^/]+)$") or clean
			if base == prog then
				matched_prog = true
				break
			end
		end
		if not matched_prog then
			return false
		end
	end

	for i = 2, #expected_tokens do
		local tok = expected_tokens[i]
		if type(tok) == "string" and tok ~= "" and trimmed:find(tok, 1, true) == nil then
			return false
		end
	end
	return true
end

function system_posix.new(opts: PosixOptions?): SystemGateway
	local os_name = if opts and type(opts.os_name) == "string" and opts.os_name ~= "" then opts.os_name else "macos"
	local getenv_fn = if opts then opts.getenv else nil

	local function home_dir(): string
		local raw = safe_getenv(getenv_fn, "HOME")
		return if raw ~= "" then path_util.normalize(raw) else ""
	end

	local function temp_dir(): string
		local raw = safe_getenv(getenv_fn, "TMPDIR")
		if raw ~= "" then
			return path_util.normalize(raw)
		end
		return "/tmp"
	end

	local function path_env_fn(): string
		return safe_getenv(getenv_fn, "PATH")
	end

	local function effective_home(home_override: string?): string
		if type(home_override) == "string" and home_override ~= "" then
			return path_util.normalize(home_override)
		end
		return home_dir()
	end

	local function resolve_executable(
		name: string,
		path_env: string?,
		fs_exists: (string) -> boolean,
		home_override: string?
	): string?
		local clean_name = text.trim(name)
		if clean_name == "" then
			return nil
		end
		local home = effective_home(home_override)
		local eff_path = if type(path_env) == "string" and path_env ~= "" then path_env else path_env_fn()
		local candidates: { string } = {}

		if clean_name == "tern" then
			if os_name == "macos" then
				table.insert(candidates, "/Applications/Tern.app/Contents/MacOS/tern")
			end
			if home ~= "" and not path_util.is_root(home) then
				table.insert(candidates, path_util.join(home, ".local/bin/tern"))
				table.insert(candidates, path_util.join(home, "bin/tern"))
			end
			for _, dir in ipairs(split_path_env(eff_path)) do
				table.insert(candidates, path_util.join(dir, clean_name))
			end
		else
			for _, dir in ipairs(split_path_env(eff_path)) do
				table.insert(candidates, path_util.join(dir, clean_name))
			end
			for _, dir in ipairs(known_bin_dirs(home)) do
				table.insert(candidates, path_util.join(dir, clean_name))
			end
		end

		return find_first_existing(candidates, fs_exists)
	end

	local function wrap_exec_argv(argv: { string }): { string }
		return argv
	end

	local function build_exec_env(path_env: string?, home_override: string?): { [string]: string }?
		local home = effective_home(home_override)
		local eff_path = if type(path_env) == "string" and path_env ~= "" then path_env else path_env_fn()
		local seen: { [string]: boolean } = {}
		local dirs: { string } = {}
		local function add_dir(d: string)
			if d ~= "" and not seen[d] then
				seen[d] = true
				table.insert(dirs, d)
			end
		end
		for _, d in ipairs(split_path_env(eff_path)) do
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

	local function refresh_login_path(process_run: SystemProcessRunner?, on_path: (path_env: string) -> ())
		if process_run == nil then
			return
		end
		local env_shell = text.trim(safe_getenv(getenv_fn, "SHELL"))
		local shell_bin = if env_shell ~= "" and env_shell:sub(1, 1) == "/" then env_shell else "/bin/zsh"
		pcall(
			process_run,
			{ shell_bin, "-lc", 'printf "%s" "$PATH"' },
			{ timeout_ms = 5000 },
			function(res: SystemProcessResult, _cx: any?)
				if res.status == 0 and type(res.stdout) == "string" then
					local trimmed = text.trim(res.stdout)
					if trimmed ~= "" then
						on_path(trimmed)
					end
				end
			end
		)
	end

	local function check_process_alive(
		pid: number,
		expected_tokens: { string },
		process_run: SystemProcessRunner,
		cb: (alive: boolean, cx: any?) -> ()
	): boolean
		local pid_str = text.format_integer_id(pid)
		local ok = pcall(
			process_run,
			{ "/bin/ps", "-p", pid_str, "-o", "args=" },
			{ timeout_ms = 3000 },
			function(res: SystemProcessResult, cx: any?)
				local alive = res.status == 0 and system_posix.matches_command_line(res.stdout or "", expected_tokens)
				cb(alive, cx)
			end
		)
		return ok
	end

	local function read_file_heads(
		paths_list: { string },
		line_count: number,
		process_run: SystemProcessRunner,
		cb: (heads_by_path: { [string]: string }, cx: any?) -> ()
	): boolean
		if #paths_list == 0 then
			cb({}, nil)
			return true
		end
		local lines = math.max(1, math.floor(line_count))
		local argv: { string } = { "head", "-n", tostring(lines), "--" }
		for _, p in ipairs(paths_list) do
			table.insert(argv, p)
		end
		local timeout_ms = if #paths_list > 1 then 5000 else 3000
		local ok = pcall(process_run, argv, { timeout_ms = timeout_ms }, function(res: SystemProcessResult, cx: any?)
			if not res.timed_out and res.status == 0 and type(res.stdout) == "string" and res.stdout ~= "" then
				cb(system_posix.parse_head_output(res.stdout, paths_list), cx)
			else
				cb({}, cx)
			end
		end)
		return ok
	end

	return {
		case_insensitive_fs = (os_name == "macos"),
		home_dir = home_dir,
		temp_dir = temp_dir,
		path_env = path_env_fn,
		resolve_executable = resolve_executable,
		wrap_exec_argv = wrap_exec_argv,
		build_exec_env = build_exec_env,
		quote_shell_arg = system_posix.quote_shell_arg,
		refresh_login_path = refresh_login_path,
		check_process_alive = check_process_alive,
		read_file_heads = read_file_heads,
	}
end

return system_posix
