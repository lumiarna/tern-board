--!strict
-- 跨平台（Windows / POSIX）路径代数、SystemGateway 双端实现与 omp Windows 适配契约测试套件。

local config = require("../lib/domain/config")
local const = require("../lib/domain/const")
local omp = require("../lib/infra/agent/omp")
local path_util = require("../lib/domain/path_util")
local status = require("../lib/domain/status")
local system = require("../lib/infra/platform/system")
local git_worktree = require("../lib/infra/worktree/git_worktree")
local system_posix = require("../lib/infra/platform/system_posix")
local system_windows = require("../lib/infra/platform/system_windows")
local worktree_index = require("../lib/domain/worktree_index")

local cases = 0
local function equal(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(label .. ": expected '" .. tostring(expected) .. "', got '" .. tostring(actual) .. "'", 2)
	end
end

local function test(label: string, run: () -> ())
	local ok, err = pcall(run)
	if not ok then
		error(label .. " FAILED: " .. tostring(err), 2)
	end
	cases += 1
end

test("path_util: Windows drive paths, UNC paths, extended prefixes, root guards, and case-insensitive matching", function()
	-- 1. 盘符归一化（盘符统一大写，不弹出盘符根）
	equal(path_util.normalize("c:\\Users\\Alice\\Workspace\\app\\"), "C:/Users/Alice/Workspace/app", "drive normalized and uppercased")
	equal(path_util.normalize("c:"), "C:/", "bare drive normalized to drive root")
	equal(path_util.normalize("c:\\"), "C:/", "drive root preserved")
	equal(path_util.normalize("C:\\Users\\Alice\\..\\..\\.."), "C:/", "parent traversal stops at drive root")
	equal(path_util.normalize("\\\\?\\C:\\Users\\Alice\\notes.md"), "C:/Users/Alice/notes.md", "strips \\\\?\\ prefix")

	-- 2. UNC 路径与扩展 UNC 前缀
	equal(path_util.normalize("\\\\server\\share\\vault\\inbox.md"), "//server/share/vault/inbox.md", "UNC normalized")
	equal(path_util.normalize("\\\\?\\UNC\\server\\share\\vault\\.."), "//server/share", "strips \\\\?\\UNC\\ and stops at share root")
	equal(path_util.is_root("C:/"), true, "drive root is_root")
	equal(path_util.is_root("//server/share"), true, "UNC share root is_root")
	equal(path_util.is_root("C:/Users"), false, "non-root drive path is_root false")
	equal(path_util.parent_dir("C:/Users/Alice"), "C:/Users", "parent of nested drive path")
	equal(path_util.parent_dir("C:/Users"), "C:/", "parent of top-level dir on drive is drive root")
	equal(path_util.parent_dir("C:/"), nil, "drive root has nil parent")
	equal(path_util.parent_dir("//server/share"), nil, "UNC share root has nil parent")
	equal(path_util.basename("C:/"), "project", "drive root basename falls back to project")

	-- 3. expand 正确识别 Windows 绝对路径、UNC 与 ~\
	equal(
		path_util.expand("D:\\Vault\\Inbox.md", "C:\\Workspace\\app", "C:\\Users\\Alice"),
		"D:/Vault/Inbox.md",
		"Windows absolute path not joined under root"
	)
	equal(
		path_util.expand("\\\\nas\\docs\\TASKS.md", "C:\\Workspace\\app", "C:\\Users\\Alice"),
		"//nas/docs/TASKS.md",
		"UNC absolute path not joined under root"
	)
	equal(
		path_util.expand("~\\Notes\\Inbox.md", "C:\\Workspace\\app", "C:\\Users\\Alice"),
		"C:/Users/Alice/Notes/Inbox.md",
		"tilde backslash expands against Windows home"
	)
	equal(
		path_util.expand("TASKS.md", "C:\\Workspace\\app", "C:\\Users\\Alice"),
		"C:/Workspace/app/TASKS.md",
		"relative path expands against Windows root"
	)

	-- 4. 同项目盘符大小写产生同一 pid
	equal(
		path_util.compute_pid("c:\\Workspace\\app"),
		path_util.compute_pid("C:/Workspace/app"),
		"drive letter case produces identical pid"
	)

	-- 5. 大小写不敏感匹配且保留 Worktree 真实分支原始大小写（任意兄弟目录，无固定路径约定）
	equal(path_util.paths_equal("c:\\Users\\Alice\\Proj", "C:/users/alice/proj"), true, "Windows paths_equal case-insensitive")
	local win_wt_idx = worktree_index.new()
	worktree_index.upsert(win_wt_idx, {
		path = "C:\\Workspace\\app.feat-auth",
		main_root = "C:\\Workspace\\App",
		branch = "Feat/Auth",
	})
	local ok_wt, branch = worktree_index.match_base_or_worktree(
		win_wt_idx,
		"c:\\workspace\\app.feat-auth\\src",
		"C:/Workspace/App"
	)
	equal(ok_wt, true, "Windows sibling worktree dir matched across case")
	equal(branch, "Feat/Auth", "worktree branch preserves original case and slash")

	-- 6. Git 原生元数据解析（Windows 盘符 + 相对路径 gitdir）
	local win_git_files: { [string]: string } = {
		["D:/Workspace/app/.git/worktrees/feat-win/gitdir"] = "../../../../../Worktrees/app-feat-win/.git\r\n",
		["D:/Workspace/app/.git/worktrees/feat-win/HEAD"] = "ref: refs/heads/Feat/Win\r\n",
	}
	local win_list = git_worktree.list_repo_worktrees(
		"D:\\Workspace\\app",
		function(dir: string): { string }
			if dir == "D:/Workspace/app/.git/worktrees" then
				return { "feat-win" }
			end
			error("not dir")
		end,
		function(p: string): string
			local v = win_git_files[p]
			if v == nil then
				error("missing: " .. p)
			end
			return v
		end
	)
	equal(#win_list, 1, "Windows git_worktree lists relative-gitdir worktree")
	equal(win_list[1].path, "D:/Worktrees/app-feat-win", "relative gitdir resolved on Windows drive")
	equal(win_list[1].branch, "Feat/Win", "HEAD real branch parsed on Windows")
end)

test("config and status: Windows roots, $USERPROFILE auto-init guard, and omp.exe/omp.cmd recognition", function()
	local ok_drive, err_drive = config.is_valid_auto_init_dir("C:\\", "C:\\Users\\Alice", function()
		return true
	end)
	equal(ok_drive, false, "drive root blocked from auto-init")
	assert(err_drive ~= nil and err_drive:find("C:/", 1, true) ~= nil, "error names drive root")

	local ok_home, _ = config.is_valid_auto_init_dir("c:/users/alice", "C:\\Users\\Alice", function()
		return true
	end)
	equal(ok_home, false, "home dir blocked across case differences")

	local cfg, err = config.load_config(
		"C:\\Workspace\\demo",
		"C:\\Users\\Alice",
		function() return "{}" end,
		function()
			return {
				sync = {
					inbox_path = "D:\\Vault\\Inbox.md",
					scan_paths = { "~\\Vault\\Tasks", "docs\\todo.md" },
				},
				agent = {
					cwd = ".",
					tag_sessions = {
						["#api"] = { session = "api", cwd = "D:\\Repos\\api" },
					},
				},
			}
		end
	)
	equal(err, nil, "Windows config loads without error")
	assert(cfg ~= nil, "cfg loaded")
	if cfg then
		equal(cfg.inbox_path, "D:/Vault/Inbox.md", "Windows absolute inbox_path preserved")
		equal(cfg.scan_paths[1], "C:/Users/Alice/Vault/Tasks", "Windows tilde scan_path expanded")
		equal(cfg.scan_paths[2], "C:/Workspace/demo/docs/todo.md", "Windows relative scan_path expanded")
		local ts = cfg.tag_sessions and cfg.tag_sessions["api"]
		assert(ts ~= nil and ts.cwd == "D:/Repos/api", "Windows tag_session cwd preserved")
	end

	-- Windows `omp.exe` / `omp.cmd` 命令识别与跨大小写窗格归属匹配
	equal(status.is_omp_command_string("C:\\Users\\Alice\\.local\\bin\\omp.exe --model neon"), true, "omp.exe recognized")
	equal(status.is_omp_command_string('"C:\\AppData\\npm\\omp.cmd" --resume abc'), true, "omp.cmd recognized")

	local proj = { cfg = cfg :: any }
	local resolved = status.resolve_project_for_pane(
		{ pane = 1, kind = "terminal", cwd = "c:/workspace/demo" },
		{ [(cfg :: any).pid] = proj }
	)
	equal(resolved, proj, "resolve_project_for_pane matches Windows cwd across case")
end)

test("SystemGateway (Windows): env resolution, semicolon PATH, .exe > .cmd precedence, cmd.exe wrapping, quoting, and process probe", function()
	local mock_env: { [string]: string } = {
		USERPROFILE = "C:\\Users\\Alice",
		TEMP = "C:\\Users\\Alice\\AppData\\Local\\Temp",
		LOCALAPPDATA = "C:\\Users\\Alice\\AppData\\Local",
		APPDATA = "C:\\Users\\Alice\\AppData\\Roaming",
		ProgramFiles = "C:\\Program Files",
		COMSPEC = "C:\\Windows\\System32\\cmd.exe",
		Path = '"C:\\Program Files\\Worktrunk";C:\\Tools\\bin;C:\\Users\\Alice\\AppData\\Roaming\\npm',
	}
	local gw = system.create({
		os_name = "windows",
		getenv = function(k: string): string?
			return mock_env[k]
		end,
	})

	equal(gw.case_insensitive_fs, true, "case_insensitive_fs true")
	equal(gw.home_dir(), "C:/Users/Alice", "home_dir reads USERPROFILE")
	equal(gw.temp_dir(), "C:/Users/Alice/AppData/Local/Temp", "temp_dir reads TEMP")
	equal(gw.path_env(), mock_env.Path, "path_env falls back to Path")

	-- 1. 可执行文件查找：支持引号目录、`;` 拆分与同目录 `.exe` 优先于 `.cmd`
	local existing: { [string]: boolean } = {
		["C:/Program Files/Worktrunk/wt.exe"] = true,
		["C:/Program Files/Worktrunk/wt.cmd"] = true,
		["C:/Users/Alice/AppData/Roaming/npm/omp.cmd"] = true,
		["C:/Users/Alice/AppData/Local/Programs/Tern/tern.exe"] = true,
	}
	local fs_exists = function(p: string): boolean
		return existing[p] == true
	end
	equal(gw.resolve_executable("wt", nil, fs_exists), "C:/Program Files/Worktrunk/wt.exe", "prefers wt.exe over wt.cmd")
	equal(gw.resolve_executable("omp", nil, fs_exists), "C:/Users/Alice/AppData/Roaming/npm/omp.cmd", "resolves omp.cmd")
	equal(gw.resolve_executable("tern", nil, fs_exists), "C:/Users/Alice/AppData/Local/Programs/Tern/tern.exe", "resolves tern.exe from LOCALAPPDATA")

	-- 2. `.cmd` 自动经 `cmd.exe /d /c` 包装；`.exe` 原样执行
	local wrapped_cmd = gw.wrap_exec_argv({ "C:/Users/Alice/AppData/Roaming/npm/omp.cmd", "-p", "hi" })
	equal(wrapped_cmd[1], "C:\\Windows\\System32\\cmd.exe", "wraps .cmd with COMSPEC")
	equal(wrapped_cmd[2], "/d", "passes /d")
	equal(wrapped_cmd[3], "/c", "passes /c")
	equal(wrapped_cmd[4], "C:/Users/Alice/AppData/Roaming/npm/omp.cmd", "preserves script path")
	equal(wrapped_cmd[6], "hi", "preserves trailing args")

	local wrapped_exe = gw.wrap_exec_argv({ "C:/Program Files/Worktrunk/wt.exe", "merge" })
	equal(#wrapped_exe, 2, "does not wrap native .exe")
	equal(wrapped_exe[1], "C:/Program Files/Worktrunk/wt.exe", "keeps .exe intact")

	-- 3. `build_exec_env` 使用 `;` 与反斜杠，不引入 `:` 破坏盘符
	local exec_env = gw.build_exec_env(nil)
	assert(exec_env ~= nil and type(exec_env.PATH) == "string", "Windows build_exec_env returns PATH")
	assert((exec_env :: any).PATH:find(";", 1, true) ~= nil, "Windows PATH joined with semicolon")
	assert((exec_env :: any).PATH:find("C:\\Program Files\\Worktrunk", 1, true) ~= nil, "preserves Windows drive path intact")

	-- 4. Shell 引用：安全 token 免引号，含空格路径双引号
	equal(gw.quote_shell_arg("antigravity-acp-provider/gemini-4-neon"), "antigravity-acp-provider/gemini-4-neon", "safe slug unquoted on Windows")
	equal(gw.quote_shell_arg("C:/Users/Alice Smith/.omp/s.jsonl"), '"C:/Users/Alice Smith/.omp/s.jsonl"', "spaced path double-quoted on Windows")

	-- 5. `refresh_login_path` 在 Windows 下为 No-op（不启动任何进程）
	local spawned_login = 0
	gw.refresh_login_path(function()
		spawned_login += 1
	end, function() end)
	equal(spawned_login, 0, "Windows refresh_login_path is a no-op")

	-- 6. `check_process_alive` 经 PowerShell 查询 Win32_Process 并兼容 `.exe` 与大小写
	equal(
		system_windows.matches_command_line(
			'"C:\\Program Files\\Worktrunk\\WT.EXE" -C C:\\repo merge --branch Feat-A --format json -y',
			{ "wt", "merge", "Feat-A" }
		),
		true,
		"matches quoted Windows wt.exe merge command line"
	)
	equal(
		system_windows.matches_command_line("notepad.exe merge Feat-A", { "wt", "merge", "Feat-A" }),
		false,
		"rejects unrelated executable"
	)
	local observed_ps_argv: { string }? = nil
	local observed_alive: boolean? = nil
	gw.check_process_alive(4321, { "wt", "merge", "feat-win" }, function(argv, _opts, cb)
		observed_ps_argv = argv
		cb({
			status = 0,
			stdout = '"C:\\Tools\\wt.exe" merge --branch feat-win --format json -y\r\n',
			stderr = "",
			timed_out = false,
		}, nil)
	end, function(alive)
		observed_alive = alive
	end)
	assert(observed_ps_argv ~= nil and (observed_ps_argv :: any)[1] == "powershell.exe", "invokes powershell.exe")
	equal(observed_alive, true, "reports Windows process alive")
end)

test("SystemGateway (POSIX): matches_command_line, quoting, and executable lookup", function()
	local gw = system.create({
		os_name = "linux",
		getenv = function(k: string): string?
			if k == "HOME" then return "/home/dev" end
			if k == "PATH" then return "/usr/local/bin:/usr/bin" end
			if k == "SHELL" then return "/bin/bash" end
			return nil
		end,
	})
	equal(gw.case_insensitive_fs, false, "Linux case_insensitive_fs false")
	equal(gw.temp_dir(), "/tmp", "Linux temp_dir defaults to /tmp")
	equal(gw.quote_shell_arg("a'b"), "'a'\\''b'", "POSIX single-quote escaping")
	equal(system_posix.matches_command_line("/opt/homebrew/bin/wt merge --branch feat-1", { "wt", "merge", "feat-1" }), true, "POSIX ps matches")
	equal(system_posix.matches_command_line("/usr/bin/awk wt merge feat-1", { "wt", "merge", "feat-1" }), true, "token match")
	equal(system_posix.matches_command_line("/usr/bin/mywt merge feat-1", { "wt", "merge", "feat-1" }), false, "rejects partial prog name")
end)

test("omp Windows adaptation: encode_cwd, temp_root precedence, worktree discovery, sliced batch fs_read, and Windows command quoting", function()
	local win_gw = system_windows.new({
		getenv = function(k: string): string?
			if k == "USERPROFILE" then return "C:\\Users\\Alice" end
			if k == "TEMP" then return "C:\\Users\\Alice\\AppData\\Local\\Temp" end
			return nil
		end,
	})

	-- 1. encode_cwd 对齐 oh-my-pi session-paths.ts
	equal(omp.encode_cwd("C:\\Users\\Alice\\Workspace\\app", "C:\\Users\\Alice"), "-Workspace-app", "Windows home-relative encoding")
	equal(omp.encode_cwd("c:/users/alice/Workspace/app", "C:\\Users\\Alice"), "-Workspace-app", "Windows home-relative case-insensitive")
	equal(omp.encode_cwd("D:\\Workspace\\app", "C:\\Users\\Alice"), "--D--Workspace-app--", "Windows outside-home drive encoding replaces colon")
	equal(omp.encode_cwd("\\\\?\\D:\\Workspace\\app", "C:\\Users\\Alice"), "--D--Workspace-app--", "Windows extended-length prefix stripped before encoding")
	equal(
		omp.encode_cwd("C:\\Users\\Alice\\AppData\\Local\\Temp\\sandbox", "C:\\Users\\Alice", "C:\\Users\\Alice\\AppData\\Local\\Temp"),
		"-tmp-sandbox",
		"Windows temp_root takes precedence over home"
	)

	-- 2. candidate_session_dirs_for_cwd 在 temp_root 命中时优先 `-tmp-...` 且保留 home 兜底
	omp.set_platform_gateway(win_gw)
	local cands = omp.candidate_session_dirs_for_cwd("C:\\Users\\Alice\\AppData\\Local\\Temp\\demo", "C:\\Users\\Alice")
	equal(#cands, 2, "temp dir inside Windows home yields primary -tmp and fallback home dir")
	equal(cands[1], "C:/Users/Alice/.omp/agent/sessions/-tmp-demo", "primary candidate is -tmp-demo")
	equal(cands[2], "C:/Users/Alice/.omp/agent/sessions/-AppData-Local-Temp-demo", "fallback candidate is home-relative")

	-- 3. Windows Worktree 目录发现（盘符外部任意兄弟路径 + 大小写不敏感匹配 + 保留真实分支大小写）
	local sessions_root = "C:/Users/Alice/.omp/agent/sessions"
	local mock_dirs: { [string]: { string } } = {
		[sessions_root] = {
			"--d--workspace-app--",
			"--d--worktrees-app-feat-win--",
		},
	}
	local discovered = omp.discover_session_dirs_for_cwd(
		"D:\\Workspace\\app",
		"C:\\Users\\Alice",
		function(d: string): { string }
			return mock_dirs[d] or {}
		end,
		{ { path = "D:\\Worktrees\\app-feat-win", main_root = "D:\\Workspace\\app", branch = "Feat/Win" } }
	)
	equal(#discovered, 2, "discovers main and sibling worktree session dirs on Windows D: drive")
	equal(discovered[1].worktree_branch, nil, "main repo dir first")
	equal(discovered[2].worktree_branch, "Feat/Win", "worktree branch preserves original case and slash")
	equal(discovered[2].worktree_path, "D:/Worktrees/app-feat-win", "worktree path preserved")

	-- 4. Windows Shell 命令引用（经 SystemGateway 注入）
	local start_cmd, start_err = omp.build_omp_start_command("antigravity-acp-provider/gemini-4-neon:xhigh")
	equal(start_err, nil, "Windows start command valid")
	equal(start_cmd, "omp --model antigravity-acp-provider/gemini-4-neon --thinking xhigh", "Windows start command avoids POSIX single quotes")
	equal(
		omp.build_omp_resume_command("C:/Users/Alice Smith/.omp/agent/sessions/s.jsonl"),
		'omp --resume "C:/Users/Alice Smith/.omp/agent/sessions/s.jsonl"',
		"Windows resume command double-quotes spaced path"
	)
	omp.set_platform_gateway(nil)

	-- 5. 大批次 `read_first_line_titles_batch` 在注入 `yield_timer` 时按片让步且零外部进程
	local paths_10: { string } = {}
	local contents_10: { [string]: string } = {}
	for i = 1, 10 do
		local p = "C:/Users/Alice/.omp/agent/sessions/-app/2026-12-25T10-00-" .. string.format("%02d", i) .. "_s" .. tostring(i) .. ".jsonl"
		table.insert(paths_10, p)
		contents_10[p] = '{"type":"title","title":"Title ' .. tostring(i) .. '"}\n'
	end
	local yield_count = 0
	local pending_timers: { () -> () } = {}
	local got_titles: { [string]: string }? = nil
	omp.read_first_line_titles_batch(
		paths_10,
		function() error("must not spawn external process") end,
		function(p: string, max_b: number?): string
			equal(max_b, const.HEADER_FAST_READ_MAX_BYTES, "sliced batch enforces bounded 64 KiB fs_read")
			return contents_10[p] or ""
		end,
		tern.json.decode,
		nil,
		function(titles)
			got_titles = titles
		end,
		function(_ms: number, fn: (any?) -> ())
			yield_count += 1
			table.insert(pending_timers, function()
				fn(nil)
			end)
		end
	)
	equal(yield_count, 1, "10 files sliced into 8 + 2 across 1 yield timer")
	equal(got_titles, nil, "callback waits for second slice")
	pending_timers[1]()
	assert(got_titles ~= nil, "callback fired after second slice")
	equal((got_titles :: any)[paths_10[1]], "Title 1", "slice 1 title read")
	equal((got_titles :: any)[paths_10[10]], "Title 10", "slice 2 title read")
end)

test("Two-tier JSONL header reading: 64 KiB bounded fs_read fast path + POSIX/Windows streaming read_file_heads overflow fallback", function()
	local small_p = "C:/Users/Alice/.omp/agent/sessions/-app/small.jsonl"
	local large_p = "C:/Users/Alice/.omp/agent/sessions/-app/large_50mb.jsonl"
	local missing_p = "C:/Users/Alice/.omp/agent/sessions/-app/missing.jsonl"

	local function mock_fs_read(path: string, max_bytes: number?): string
		equal(max_bytes, const.HEADER_FAST_READ_MAX_BYTES, "always enforces 64 KiB max_bytes bound on fs_read")
		if path == small_p then
			return '{"type":"title","title":"Small Fast Title"}\n'
		elseif path == large_p then
			error("tern.fs.read " .. path .. ": file exceeds max_bytes (65536)")
		else
			error("tern.fs.read " .. path .. ": No such file or directory (ENOENT)")
		end
	end

	-- 1. Windows L2 溢出：小文件走 L1 零进程，缺失文件短路跳过，>64 KiB 大文件经 PowerShell StreamReader 流式只读前 N 行
	local win_gw = system_windows.new({})
	omp.set_platform_gateway(win_gw)

	local win_proc_calls: { { argv: { string }, stdin: string? } } = {}
	local batch_titles: { [string]: string }? = nil
	omp.read_first_line_titles_batch(
		{ small_p, large_p, missing_p },
		function(argv, opts, cb)
			table.insert(win_proc_calls, { argv = argv, stdin = if opts then opts.stdin else nil })
			local stdout = table.concat({
				"==> 1 <==",
				'{"type":"title","title":"超大50MB会话标题 ==> 含特殊字符"}',
				"<<END:1>>",
			}, "\r\n")
			cb({ status = 0, stdout = stdout, stderr = "", timed_out = false }, nil)
		end,
		mock_fs_read,
		tern.json.decode,
		nil,
		function(titles)
			batch_titles = titles
		end
	)
	equal(#win_proc_calls, 1, "single Windows L2 streaming read invoked only for oversized file")
	equal(win_proc_calls[1].argv[1], "powershell.exe", "Windows L2 uses powershell.exe")
	local ps_cmd = win_proc_calls[1].argv[5] or ""
	assert(ps_cmd:find("OpenStandardInput()", 1, true) ~= nil, "Windows L2 decodes UTF-8 stdin via OpenStandardInput instead of OEM $input")
	assert(ps_cmd:find("FileShare]::ReadWrite", 1, true) ~= nil and ps_cmd:find("FileShare]::Delete", 1, true) ~= nil, "Windows L2 opens active jsonl with FileShare.ReadWrite|Delete")
	equal(win_proc_calls[1].stdin, large_p .. "\n", "Windows L2 passes only oversized path via stdin (skips small & missing)")
	assert(batch_titles ~= nil, "batch titles callback fired")
	equal((batch_titles :: any)[small_p], "Small Fast Title", "small file resolved via L1")
	equal((batch_titles :: any)[large_p], "超大50MB会话标题 ==> 含特殊字符", "oversized file resolved via Windows L2 streaming reader")
	equal((batch_titles :: any)[missing_p], nil, "missing file skipped cleanly")

	-- 2. Windows `read_session_continuation` 遇到 >64 KiB 大文件时，走 L2 流式读前 4 行提取 continuationOf 与 title
	local cont_ok: boolean? = nil
	local cont_of: string? = nil
	local cont_title: string? = nil
	omp.read_session_continuation(
		large_p,
		function(_argv, opts, cb)
			equal(opts and opts.stdin, large_p .. "\n", "continuation L2 passes large path via stdin")
			local stdout = table.concat({
				"==> 1 <==",
				'{"type":"title","title":"大文件续接标题"}',
				'{"type":"session","id":"new-id","continuationOf":"old-id"}',
				"<<END:1>>",
			}, "\r\n")
			cb({ status = 0, stdout = stdout, stderr = "", timed_out = false }, nil)
		end,
		mock_fs_read,
		tern.json.decode,
		function(ok_r, c_of, c_title)
			cont_ok = ok_r
			cont_of = c_of
			cont_title = c_title
		end
	)
	equal(cont_ok, true, "Windows L2 continuation read succeeded")
	equal(cont_of, "old-id", "continuationOf extracted from >64 KiB file")
	equal(cont_title, "大文件续接标题", "title extracted from >64 KiB file")

	-- 3. POSIX L2 溢出：使用 `head -n <lines> -- <path>` 解析多行头部
	local posix_gw = system_posix.new({ os_name = "macos" })
	omp.set_platform_gateway(posix_gw)

	local posix_argv: { string }? = nil
	local single_title: string? = nil
	omp.read_first_line_title(
		large_p,
		function(argv, _opts, cb)
			posix_argv = argv
			cb({
				status = 0,
				stdout = '{"type":"title","title":"POSIX Large Title"}\n',
				stderr = "",
				timed_out = false,
			}, nil)
		end,
		mock_fs_read,
		tern.json.decode,
		function(t)
			single_title = t
		end
	)
	assert(posix_argv ~= nil, "POSIX L2 invoked head")
	equal((posix_argv :: any)[1], "head", "POSIX L2 command is head")
	equal((posix_argv :: any)[4], "--", "POSIX L2 includes -- option terminator")
	equal((posix_argv :: any)[5], large_p, "POSIX L2 passes oversized path")
	equal(single_title, "POSIX Large Title", "POSIX L2 single title parsed")

	-- 4. 解析器单元测试：POSIX 多文件多行 & Windows 帧内含 `==> ` 抗干扰
	local parsed_posix = system_posix.parse_head_output(
		"==> /a.jsonl <==\nline1\nline2\n\n==> /b.jsonl <==\nonly1\n",
		{ "/a.jsonl", "/b.jsonl" }
	)
	equal(parsed_posix["/a.jsonl"], "line1\nline2", "POSIX parser keeps multi-line headers")
	equal(parsed_posix["/b.jsonl"], "only1", "POSIX parser separates files")

	local parsed_win = system_windows.parse_framed_heads_output(
		"==> 1 <==\r\n{\"title\":\"==> fake <==\"}\r\n<<END:1>>\r\n==> 2 <==\r\nlineA\r\nlineB\r\n<<END:2>>\r\n",
		{ "C:/a.jsonl", "C:/b.jsonl" }
	)
	equal(parsed_win["C:/a.jsonl"], '{"title":"==> fake <=="}', "Windows framed parser resists ==> inside payload")
	equal(parsed_win["C:/b.jsonl"], "lineA\nlineB", "Windows framed parser keeps multi-line headers")

	omp.set_platform_gateway(nil)
end)

print(string.format("PASS platform_windows_test (%d cases)", cases))
return cases
