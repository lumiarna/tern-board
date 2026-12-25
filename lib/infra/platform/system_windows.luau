--!strict
-- Layer 2 (COLA infra/platform): Windows SystemGateway 实现（零全局 `tern` 耦合，可离线单测）。

local path_util = require("../../domain/path_util")
local system_gateway = require("../../domain/system_gateway")
local text = require("../../domain/text")

export type SystemGateway = system_gateway.SystemGateway
export type SystemProcessResult = system_gateway.SystemProcessResult
export type SystemProcessRunner = system_gateway.SystemProcessRunner

export type WindowsOptions = {
	getenv: ((string) -> string?)?,
}

local system_windows = {}

local WINDOWS_EXE_EXTS = { ".exe", ".cmd", ".bat" }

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

local function has_windows_exe_ext(name: string): boolean
	local lower = name:lower()
	return lower:sub(-4) == ".exe"
		or lower:sub(-4) == ".cmd"
		or lower:sub(-4) == ".bat"
		or lower:sub(-4) == ".com"
end

local function is_batch_script(bin_path: string): boolean
	local lower = text.trim(bin_path):lower()
	return lower:sub(-4) == ".cmd" or lower:sub(-4) == ".bat"
end

local function split_windows_path_env(path_env: string?): { string }
	local out: { string } = {}
	if type(path_env) ~= "string" or path_env == "" then
		return out
	end
	for entry in path_env:gmatch("[^;]+") do
		local trimmed = text.trim(entry)
		-- Windows PATH 条目有时会被双引号包裹（如 `"C:\Program Files\Git\cmd"`）
		if #trimmed >= 2 and trimmed:sub(1, 1) == '"' and trimmed:sub(-1) == '"' then
			trimmed = text.trim(trimmed:sub(2, -2))
		end
		if trimmed ~= "" then
			table.insert(out, path_util.normalize(trimmed))
		end
	end
	return out
end

local function known_windows_bin_dirs(
	home: string,
	local_app_data: string,
	app_data: string,
	program_files: string,
	bin_name: string?
): { string }
	local dirs: { string } = {}
	local function add_if_nonempty(p: string)
		if p ~= "" then
			table.insert(dirs, path_util.normalize(p))
		end
	end

	if bin_name == "tern" then
		if local_app_data ~= "" then
			add_if_nonempty(path_util.join(local_app_data, "Programs/Tern"))
			add_if_nonempty(path_util.join(local_app_data, "Tern"))
		end
		if program_files ~= "" then
			add_if_nonempty(path_util.join(program_files, "Tern"))
		end
	end

	if local_app_data ~= "" then
		add_if_nonempty(path_util.join(local_app_data, "Tern/omp/bin"))
		add_if_nonempty(path_util.join(local_app_data, "pnpm"))
		add_if_nonempty(path_util.join(local_app_data, "Programs"))
	end
	if app_data ~= "" then
		add_if_nonempty(path_util.join(app_data, "npm"))
	end

	local norm_home = path_util.normalize(home)
	if norm_home ~= "" and not path_util.is_root(norm_home) then
		for _, rel in ipairs({
			"scoop/shims",
			".cargo/bin",
			".bun/bin",
			".volta/bin",
			".local/bin",
			"bin",
		}) do
			add_if_nonempty(path_util.join(norm_home, rel))
		end
	end

	return dirs
end

-- Windows 登录 Shell 可能为 PowerShell / pwsh / cmd.exe：
-- 对纯安全 token（如 UUID、已校验 model slug）不加引号；其余（含空格路径等）使用双引号包裹，确保 PowerShell 与 cmd.exe 均可正确解析。
-- 解析 Windows PowerShell 索引帧输出（`==> <idx> <==` ... `<<END:<idx>>>`）为 `{ [path] = head_text }`。
function system_windows.parse_framed_heads_output(stdout: string, paths_list: { string }): { [string]: string }
	local heads_by_path: { [string]: string } = {}
	if type(stdout) ~= "string" or stdout == "" or #paths_list == 0 then
		return heads_by_path
	end
	local current_idx: number? = nil
	local buf: { string } = {}
	for _, raw_line in ipairs(text.split_lines(stdout)) do
		local line = (raw_line:gsub("\r$", ""))
		if current_idx == nil then
			local idx_str = line:match("^==> (%d+) <==$")
			local idx = if idx_str then tonumber(idx_str) else nil
			if idx ~= nil and paths_list[idx] ~= nil then
				current_idx = idx
				buf = {}
			end
		else
			local end_str = line:match("^<<END:(%d+)>>$")
			local end_idx = if end_str then tonumber(end_str) else nil
			if end_idx ~= nil and end_idx == current_idx then
				if #buf > 0 then
					heads_by_path[paths_list[current_idx]] = table.concat(buf, "\n")
				end
				current_idx = nil
				buf = {}
			else
				table.insert(buf, line)
			end
		end
	end
	return heads_by_path
end

function system_windows.quote_shell_arg(arg: string): string
	if arg == "" then
		return '""'
	end
	if arg:match("^[A-Za-z0-9._/@:%+\\%-]+$") ~= nil then
		return arg
	end
	local escaped = arg:gsub('"', '\\"')
	return '"' .. escaped .. '"'
end

-- 校验 Windows `Win32_Process.CommandLine` 输出是否匹配期望进程命令与参数标记（大小写不敏感，兼容 `.exe`/`.cmd`/反斜杠路径）。
function system_windows.matches_command_line(cmdline: string, expected_tokens: { string }): boolean
	if type(cmdline) ~= "string" or cmdline == "" then
		return false
	end
	local trimmed = text.trim(cmdline)
	if trimmed == "" then
		return false
	end
	if #expected_tokens == 0 then
		return true
	end

	local lower_cmd = trimmed:lower()
	local prog = expected_tokens[1]
	if type(prog) == "string" and prog ~= "" then
		local prog_lower = prog:lower()
		local prog_exe = prog_lower .. ".exe"
		local prog_cmd = prog_lower .. ".cmd"
		local matched_prog = false
		-- 兼容带双引号且含空格的可执行文件路径（如 `"C:\Program Files\Worktrunk\wt.exe" merge ...`）
		for quoted in trimmed:gmatch('"([^"]+)"') do
			local base = (quoted:match("([^/\\]+)$") or quoted):lower()
			if base == prog_lower or base == prog_exe or base == prog_cmd then
				matched_prog = true
				break
			end
		end
		if not matched_prog then
			for tok in trimmed:gmatch("%S+") do
				local clean = tok:gsub('^"+', ""):gsub('"+$', "")
				local base = (clean:match("([^/\\]+)$") or clean):lower()
				if base == prog_lower or base == prog_exe or base == prog_cmd then
					matched_prog = true
					break
				end
			end
		end
		if not matched_prog then
			return false
		end
	end

	for i = 2, #expected_tokens do
		local tok = expected_tokens[i]
		if type(tok) == "string" and tok ~= "" and lower_cmd:find(tok:lower(), 1, true) == nil then
			return false
		end
	end
	return true
end

function system_windows.new(opts: WindowsOptions?): SystemGateway
	local getenv_fn = if opts then opts.getenv else nil

	local function home_dir(): string
		local profile = safe_getenv(getenv_fn, "USERPROFILE")
		if profile ~= "" then
			return path_util.normalize(profile)
		end
		local home = safe_getenv(getenv_fn, "HOME")
		if home ~= "" then
			return path_util.normalize(home)
		end
		local drive = safe_getenv(getenv_fn, "HOMEDRIVE")
		local hpath = safe_getenv(getenv_fn, "HOMEPATH")
		if drive ~= "" and hpath ~= "" then
			return path_util.normalize(drive .. hpath)
		end
		return ""
	end

	local function temp_dir(): string
		local t1 = safe_getenv(getenv_fn, "TEMP")
		if t1 ~= "" then
			return path_util.normalize(t1)
		end
		local t2 = safe_getenv(getenv_fn, "TMP")
		if t2 ~= "" then
			return path_util.normalize(t2)
		end
		local home = home_dir()
		if home ~= "" and not path_util.is_root(home) then
			return path_util.join(home, "AppData/Local/Temp")
		end
		return ""
	end

	local function path_env_fn(): string
		local p = safe_getenv(getenv_fn, "PATH")
		if p ~= "" then
			return p
		end
		local p2 = safe_getenv(getenv_fn, "Path")
		if p2 ~= "" then
			return p2
		end
		return safe_getenv(getenv_fn, "path")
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
		local local_app_data = safe_getenv(getenv_fn, "LOCALAPPDATA")
		local app_data = safe_getenv(getenv_fn, "APPDATA")
		local program_files = safe_getenv(getenv_fn, "ProgramFiles")

		local dirs: { string } = {}
		local seen_dirs: { [string]: boolean } = {}
		local function add_dir(d: string)
			if d == "" then
				return
			end
			local key = d:lower()
			if not seen_dirs[key] then
				seen_dirs[key] = true
				table.insert(dirs, d)
			end
		end

		if clean_name:lower() == "tern" or clean_name:lower() == "tern.exe" then
			for _, d in ipairs(known_windows_bin_dirs(home, local_app_data, app_data, program_files, "tern")) do
				add_dir(d)
			end
			for _, d in ipairs(split_windows_path_env(eff_path)) do
				add_dir(d)
			end
		else
			for _, d in ipairs(split_windows_path_env(eff_path)) do
				add_dir(d)
			end
			for _, d in ipairs(known_windows_bin_dirs(home, local_app_data, app_data, program_files, clean_name:lower())) do
				add_dir(d)
			end
		end

		local exts = if has_windows_exe_ext(clean_name) then { "" } else WINDOWS_EXE_EXTS
		local checked: { [string]: boolean } = {}
		for _, dir in ipairs(dirs) do
			for _, ext in ipairs(exts) do
				local cand = path_util.join(dir, clean_name .. ext)
				local key = cand:lower()
				if not checked[key] then
					checked[key] = true
					local ok, exists = pcall(fs_exists, cand)
					if ok and exists then
						return cand
					end
				end
			end
		end
		return nil
	end

	local function wrap_exec_argv(argv: { string }): { string }
		if #argv == 0 or not is_batch_script(argv[1]) then
			return argv
		end
		local comspec = text.trim(safe_getenv(getenv_fn, "COMSPEC"))
		if comspec == "" then
			comspec = "cmd.exe"
		end
		local wrapped: { string } = { comspec, "/d", "/c" }
		for _, item in ipairs(argv) do
			table.insert(wrapped, item)
		end
		return wrapped
	end

	local function build_exec_env(path_env: string?, home_override: string?): { [string]: string }?
		local home = effective_home(home_override)
		local eff_path = if type(path_env) == "string" and path_env ~= "" then path_env else path_env_fn()
		local local_app_data = safe_getenv(getenv_fn, "LOCALAPPDATA")
		local app_data = safe_getenv(getenv_fn, "APPDATA")
		local program_files = safe_getenv(getenv_fn, "ProgramFiles")

		local seen: { [string]: boolean } = {}
		local dirs: { string } = {}
		local function add_dir(d: string)
			if d == "" then
				return
			end
			local key = d:lower()
			if not seen[key] then
				seen[key] = true
				table.insert(dirs, d)
			end
		end

		for _, d in ipairs(split_windows_path_env(eff_path)) do
			add_dir(d)
		end
		for _, d in ipairs(known_windows_bin_dirs(home, local_app_data, app_data, program_files, nil)) do
			add_dir(d)
		end

		if #dirs == 0 then
			return nil
		end
		-- 保留 Windows 原生反斜杠风格以兼容批处理脚本与系统工具
		local win_dirs: { string } = {}
		for _, d in ipairs(dirs) do
			table.insert(win_dirs, (d:gsub("/", "\\")))
		end
		return { PATH = table.concat(win_dirs, ";") }
	end

	-- Windows GUI 进程直接继承系统/用户注册表 PATH，无需额外拉起登录 Shell 探测。
	local function refresh_login_path(_process_run: SystemProcessRunner?, _on_path: (path_env: string) -> ())
	end

	local function check_process_alive(
		pid: number,
		expected_tokens: { string },
		process_run: SystemProcessRunner,
		cb: (alive: boolean, cx: any?) -> ()
	): boolean
		local pid_str = text.format_integer_id(pid)
		local ps_script = "[Console]::OutputEncoding=[System.Text.UTF8Encoding]::new($false);"
			.. "$p = Get-CimInstance Win32_Process -Filter 'ProcessId = "
			.. pid_str
			.. "' -ErrorAction SilentlyContinue; if ($p) { $p.CommandLine }"
		local ok = pcall(
			process_run,
			{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", ps_script },
			{ timeout_ms = 3000 },
			function(res: SystemProcessResult, cx: any?)
				local alive = res.status == 0 and system_windows.matches_command_line(res.stdout or "", expected_tokens)
				cb(alive, cx)
			end
		)
		return ok
	end

	-- 通过 PowerShell 流式读取每个文件前 N 行（不加载整文件）：
	-- - 用 `[Console]::OpenStandardInput()` 配合 UTF-8 解码 stdin，规避 PowerShell 5.1 `$input` 按 OEM 代码页破坏中文路径；
	-- - 用 `FileStream` 显式开启 `FileShare.ReadWrite | Delete`，避免读取活跃 `omp` 正在写入的 `.jsonl` 触发 `ERROR_SHARING_VIOLATION`；
	-- - 在 `finally` 中显式 `Dispose()` 释放文件与流句柄。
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
		local ps_script = "$u=[System.Text.UTF8Encoding]::new($false);"
			.. "[Console]::OutputEncoding=$u;"
			.. "$in=[System.IO.StreamReader]::new([Console]::OpenStandardInput(),$u);"
			.. "$n=" .. tostring(lines) .. ";$i=0;"
			.. "try{while($null -ne ($p=$in.ReadLine())){$i++;if(!$p){continue}"
			.. "try{$fs=[System.IO.FileStream]::new($p,[System.IO.FileMode]::Open,[System.IO.FileAccess]::Read,[System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete);"
			.. "$sr=$null;try{$sr=[System.IO.StreamReader]::new($fs,$u);"
			.. "[Console]::WriteLine('==> '+$i+' <==');"
			.. "for($k=0;$k -lt $n;$k++){$l=$sr.ReadLine();if($null -eq $l){break}[Console]::WriteLine($l)}"
			.. "[Console]::WriteLine('<<END:'+$i+'>>')}finally{if($null -ne $sr){$sr.Dispose()}else{$fs.Dispose()}}}catch{}}"
			.. "}finally{$in.Dispose()}"
		local stdin_payload = table.concat(paths_list, "\n") .. "\n"
		local timeout_ms = if #paths_list > 1 then 5000 else 3000
		local ok = pcall(
			process_run,
			{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", ps_script },
			{ stdin = stdin_payload, timeout_ms = timeout_ms },
			function(res: SystemProcessResult, cx: any?)
				if not res.timed_out and res.status == 0 and type(res.stdout) == "string" and res.stdout ~= "" then
					cb(system_windows.parse_framed_heads_output(res.stdout, paths_list), cx)
				else
					cb({}, cx)
				end
			end
		)
		return ok
	end

	return {
		case_insensitive_fs = true,
		home_dir = home_dir,
		temp_dir = temp_dir,
		path_env = path_env_fn,
		resolve_executable = resolve_executable,
		wrap_exec_argv = wrap_exec_argv,
		build_exec_env = build_exec_env,
		quote_shell_arg = system_windows.quote_shell_arg,
		refresh_login_path = refresh_login_path,
		check_process_alive = check_process_alive,
		read_file_heads = read_file_heads,
	}
end

return system_windows
