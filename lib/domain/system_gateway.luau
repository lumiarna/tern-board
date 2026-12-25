--!strict
-- Layer 1 (COLA domain): 操作系统平台抽象 Gateway 契约（零 `tern.*`、零 I/O）。
-- 由 `lib/infra/platform/` 分别提供 POSIX（macOS / Linux）与 Windows 实现，经组合根装配注入。

local system_gateway = {}

export type SystemProcessResult = {
	status: number,
	stdout: string,
	stderr: string,
	timed_out: boolean,
}

export type SystemProcessRunner = (
	argv: { string },
	opts: { cwd: string?, env: { [string]: string }?, stdin: string?, timeout_ms: number? }?,
	cb: (res: SystemProcessResult, cx: any?) -> ()
) -> ()

export type SystemGateway = {
	case_insensitive_fs: boolean,
	home_dir: () -> string,
	temp_dir: () -> string,
	path_env: () -> string,
	resolve_executable: (
		name: string,
		path_env: string?,
		fs_exists: (string) -> boolean,
		home_override: string?
	) -> string?,
	wrap_exec_argv: (argv: { string }) -> { string },
	build_exec_env: (path_env: string?, home_override: string?) -> { [string]: string }?,
	quote_shell_arg: (arg: string) -> string,
	refresh_login_path: (process_run: SystemProcessRunner?, on_path: (path_env: string) -> ()) -> (),
	check_process_alive: (
		pid: number,
		expected_tokens: { string },
		process_run: SystemProcessRunner,
		cb: (alive: boolean, cx: any?) -> ()
	) -> boolean,
	read_file_heads: (
		paths: { string },
		line_count: number,
		process_run: SystemProcessRunner,
		cb: (heads_by_path: { [string]: string }, cx: any?) -> ()
	) -> boolean,
}

return system_gateway
