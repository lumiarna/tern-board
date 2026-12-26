--!strict
-- Layer 3 (COLA app): 命令用例的四大正交 Gateway 端口契约（FsPort / AgentPort / WorktreePort / HostPort）与共享 DTO。
-- 仅依赖 Domain 层类型，零全局 `tern` 与零 Infra/Adapter 实现耦合；由组合根装配具体实现，单测可注入纯内存 Fake。

local config = require("../domain/config")
local state = require("../domain/state")
local system_gateway = require("../domain/system_gateway")
local task_writeback = require("../domain/task_writeback")
local worktree_index = require("../domain/worktree_index")

local cmd_ports = {}

-- ============================================================================
-- 共享 DTO 与纯协议类型
-- ============================================================================

export type CardSnapshot = {
	id_key: string,
	card_id: string,
	task_id: string,
	lane: string,
	raw_text: string,
	clean_title: string?,
	body: string,
	tags: { string },
	created: string?,
	due: string?,
	source_path: string?,
	source_line: number,
}

export type PreparedCardSession = {
	proj: state.ProjectState,
	id_key: string,
	task_id: string,
	visible_lane: string,
	mapped_target: config.TagTernSessionTarget?,
	tern_session_plan: config.TernSessionPlan?,
	agent_cwd: string,
	prompt: string,
	model: string?,
	omp_command: string,
	source_agent_pane: number?,
	source_agent_cwd: string?,
	source_session_id: string?,
}

export type PrepareCardOptions = {
	check_worktree_busy: boolean?,
	allow_linked_agent_pane: boolean?,
}

export type CompleteCardOptions = {
	worktree_branch_remove: string?,
}

export type CompleteCardResult = {
	ok: boolean,
	deleted: boolean?,
	not_found: boolean?,
	duplicate_blocked: boolean?,
	task_label: string?,
	card_title: string?,
	completed_card: task_writeback.SourceTask?,
	next_card: task_writeback.SourceTask?,
	recurrence_warning: string?,
	err: string?,
}

export type OmpSessionInfo = {
	session_id: string,
	title: string?,
	path: string,
	filename: string,
	worktree_branch: string?,
}

export type LinkableTaskSummary = {
	id_key: string,
	id: string,
	lane: string,
	clean_title: string,
	priority: string?,
	due: string?,
	scheduled: string?,
	start_date: string?,
	created: string?,
	tags: { string },
	session_count: number,
}

export type ListLinkableTasksResult = {
	ok: boolean,
	tasks: { LinkableTaskSummary },
	has_scanned: boolean,
	can_scan: boolean,
	scan_paths_error: string?,
	config_error: string?,
	err: string?,
}

export type ProcessRunFn = (
	argv: { string },
	opts: { cwd: string?, env: { [string]: string }?, timeout_ms: number? }?,
	cb: (res: { status: number, stdout: string, stderr: string, timed_out: boolean }, cx: any) -> ()
) -> ()

export type WtProcessResult = {
	status: number,
	stdout: string,
	stderr: string,
	timed_out: boolean,
}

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

export type WtProcessRunner<C> = (
	argv: { string },
	opts: { cwd: string?, env: { [string]: string }?, timeout_ms: number? },
	cb: (res: WtProcessResult, cx: C?) -> ()
) -> ()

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
	body_snapshot: string?,
	branch_wt_paths: { [string]: string }?,
}

export type SystemGateway = system_gateway.SystemGateway

export type WtStreamExecOptions<C> = {
	cwd: string,
	env: { [string]: string }?,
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
	env: { [string]: string }?,
	wrap_exec_argv: ((argv: { string }) -> { string })?,
	process_run: WtProcessRunner<C>?,
	process_spawn: WtProcessSpawner<C>?,
	timer: WtTimerFn<C>?,
	on_started: ((pid: number) -> ())?,
	on_progress: ((progress: string, cx: C?) -> ())?,
	json_decode: (string) -> any,
}

export type PaneRegistryPort = {
	live_panes: { [string]: number },
	pane_session_ids: { [number]: string },
	linked_task_by_pane: { [number]: string },
	omp_agent_panes: { [number]: boolean },
	managed_tab_colors: { [number]: string },
	pending_bind_until_ms: { [number]: number },
	bind_agent_pane: (self: any, session_id: string, pane_id: number) -> (),
	unbind_agent_pane_by_pane: (self: any, pane_id: number) -> (),
	set_pane_session_id: (self: any, pane_id: number, session_id: string?) -> (),
	set_pane_linked_task: (self: any, pane_id: number, task_id: string?) -> (),
	mark_pending_session_bind: (self: any, pane_id: number, until_ms: number) -> (),
	clear_pending_session_bind: (self: any, pane_id: number) -> (),
	has_pending_session_bind: (self: any, pane_id: number, now_ms: number) -> boolean,
	resolve_live_agent_pane: (self: any, session_id: string, is_pane_alive: (number) -> boolean) -> number?,
	clear_omp_agent_pane: (self: any, pane_id: number) -> (),
	reset: (self: any) -> (),
}

export type DraftManagerPort = {
	snapshot_candidate_dirs: (self: any, candidate_dirs: { string }) -> { [string]: { [string]: boolean } },
	register_draft: (self: any, spec: any, cx: WindowCx?) -> (),
	observe_pane_session_file: ((self: any, pane: number, session_file: string) -> ())?,
	on_pane_session_file: (self: any, pane: number, session_file: string, cx: WindowCx?) -> boolean,
}

export type OrchestratorHooksPort = {
	register_or_refresh_project: (root: string) -> (state.ProjectState?, string?),
	resolve_active_project: (cx: WindowCx) -> state.ProjectState?,
	run_project_scan: (proj: state.ProjectState, cx: WindowCx?, on_done: ((res: any, done_cx: WindowCx?) -> ())?) -> (),
	publish_agent_states: ((cx: WindowCx?) -> ())?,
	draft_manager: DraftManagerPort,
	process_run: WtProcessRunner<WindowCx>?,
	process_spawn: WtProcessSpawner<WindowCx>?,
	timer: WtTimerFn<WindowCx>?,
	now_ms: (() -> number)?,
	kv_get: ((string) -> any)?,
	kv_set: ((string, any) -> ())?,
	fs_exists: ((string) -> boolean)?,
	fs_list: ((string) -> { string })?,
	fs_read: ((string, number?) -> string)?,
	fs_mkdir: ((string) -> ())?,
	fs_remove: ((string) -> ())?,
}

-- ============================================================================
-- 四大正交 Gateway 端口
-- ============================================================================

export type ResolveJsonlRequest = {
	session_id: string,
	worktree_branch: string?,
}

export type ResolvedJsonlResult = {
	path: string?,
	cwd: string,
	worktree_branch: string?,
}

export type FsPort = {
	read_text: (path: string, max_bytes: number?) -> (string?, string?),
	write_text: (path: string, content: string) -> (boolean, string?),
	kv_get: (key: string) -> any,
	kv_set: (key: string, val: any) -> (),
	kv_upsert_bounded: (key: string, entry_key: string, entry_val: any, max_entries: number) -> (),
	data_dir: () -> string,
	projects_registry_path: () -> string,
	has_config_in_cwd: (cwd: string, fs_exists: ((string) -> boolean)?) -> boolean,
	find_project_in_cwd: (cwd: string, fs_exists: ((string) -> boolean)?) -> string?,
	is_existing_dir: (path: string) -> boolean,
}

export type AgentPort = {
	format_session_pick_detail: (session_id: string, worktree_branch: string?) -> string,
	list_sessions: (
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
		yield_timer: ((ms: number, fn: (cx: any?) -> ()) -> ())?,
		known_worktrees: { worktree_index.WorktreeEntry }?
	) -> (),
	resolve_jsonl_path: (
		cwd: string,
		home: string,
		session_id: string,
		worktree_branch: string?,
		fs_list: (string) -> { string },
		known_worktrees: { worktree_index.WorktreeEntry }?
	) -> (string?, string, string?),
	find_jsonl_in_cwd: (
		cwd: string,
		home: string,
		session_id: string,
		fs_list: (string) -> { string }
	) -> string?,
	read_first_line_title: (
		path: string,
		process_run: ProcessRunFn?,
		fs_read: ((string, number?) -> string)?,
		json_decode: (string) -> any,
		cb: (title: string?, cx: any) -> ()
	) -> (),
	resolve_jsonl_paths_batch: (
		cwd: string,
		home: string,
		requests: { ResolveJsonlRequest },
		fs_list: (string) -> { string },
		known_worktrees: { worktree_index.WorktreeEntry }?
	) -> { ResolvedJsonlResult },
	read_first_line_titles_batch: (
		paths_list: { string },
		process_run: ProcessRunFn?,
		fs_read: ((string, number?) -> string)?,
		json_decode: (string) -> any,
		initial_cx: any,
		on_done: (titles_by_path: { [string]: string }, cx: any) -> (),
		yield_timer: ((ms: number, fn: (cx: any?) -> ()) -> ())?
	) -> (),
	candidate_session_dirs_for_cwd: (cwd: string, home: string?) -> { string },
	parse_unpacked_session_path: (stdout: string) -> string?,
	extract_session_id_from_file: (session_file: string) -> string?,
	forget_agent_pane_probe: (pane_id: number) -> (),
	revalidate_linked_agent_panes: (cx: WindowCx?) -> (),
	probe_all_agent_pane_links: (cx: WindowCx?, force: boolean?) -> (),
	probe_agent_pane_link: (cx: WindowCx, pane_id: number, force: boolean?) -> (),
	probe_draft_pane_session: (cx: WindowCx?, pane_id: number) -> (),
	build_omp_resume_command: (resume_arg: string) -> string,
	build_omp_start_command: (model: string?) -> (string?, string?),
}

export type WorktreePort = {
	validate_branch_input: (raw: string) -> (string?, string?),
	build_wt_create_argv: (wt_bin: string, branch: string) -> { string },
	build_wt_switch_argv: (wt_bin: string, branch: string) -> { string },
	exec_wt_streaming: (
		argv: { string },
		opts: WtStreamExecOptions<WindowCx>,
		initial_cx: WindowCx?,
		on_done: (res: WtProcessResult?, spawn_err: string?, cx: WindowCx?) -> ()
	) -> (),
	parse_wt_create_result: (res: WtProcessResult, json_decode: (string) -> any) -> (string?, string?, string?),
	is_branch_already_exists: (res: WtProcessResult) -> boolean,
	is_path_inside_worktree: (target_path: string?, worktree_path: string?) -> boolean,
	is_main_worktree: (wt_path: string?, base_cwd: string?, fs_exists: ((string) -> boolean)?) -> boolean,
	list_repo_worktrees: (
		repo_root: string?,
		fs_list: (string) -> { string },
		fs_read: (string, number?) -> string,
		fs_exists: ((string) -> boolean)?
	) -> { worktree_index.WorktreeEntry },
	inspect_cwd: (
		cwd: string?,
		fs_exists: (string) -> boolean,
		fs_read: (string, number?) -> string
	) -> worktree_index.WorktreeEntry?,
	resolve_dir_for_branch: (
		repo_root: string?,
		branch: string?,
		fs_list: (string) -> { string },
		fs_read: (string, number?) -> string,
		fs_exists: ((string) -> boolean)?
	) -> (string?, boolean),
	merge_worktree_for_card: (
		branch: string,
		deps: MergeCardWorktreeDeps<WindowCx>,
		initial_cx: WindowCx?,
		on_done: (res: WtMergeResult?, err_msg: string?, cx: WindowCx?) -> ()
	) -> (),
	parse_wt_merge_result: (res: WtProcessResult, json_decode: (string) -> any) -> (WtMergeResult?, string?),
	load_pending_merges: (kv_get: ((string) -> any)?) -> { [string]: PendingWtMergeRecord },
	save_pending_merge: (
		rec: PendingWtMergeRecord,
		kv_get: ((string) -> any)?,
		kv_set: ((string, any) -> ())?
	) -> (),
	remove_pending_merge: (
		pid: number,
		kv_get: ((string) -> any)?,
		kv_set: ((string, any) -> ())?
	) -> PendingWtMergeRecord?,
}

export type HostPort = {
	cached_home: () -> string,
	cached_shell_path: () -> string,
	set_cached_shell_path: (path_env: string) -> (),
	panes: PaneRegistryPort,
	get_hooks: () -> OrchestratorHooksPort?,
	set_hooks: (hooks: OrchestratorHooksPort?) -> (),
	publish_agent_states: (cx: WindowCx?) -> (),
	notify_board_card_created: ((cx: WindowCx?, pid: string, id_key: string) -> ())?,
	run_tern_inspect: (
		active_cx: WindowCx,
		on_result: (panes: { any }?, err_msg: string?, cur_cx: WindowCx?) -> ()
	) -> (boolean, string?),
	find_inspected_pane_entry: (panes: { any }, pane_id: number) -> any,
	process_run: () -> any,
	wt_exec_backends: () -> (WtProcessSpawner<WindowCx>?, WtProcessRunner<WindowCx>?),
	timer: () -> WtTimerFn<WindowCx>?,
	now_ms: () -> number,
	wall_now_ms: () -> number,
	kv_ops: () -> (((string) -> any)?, ((string, any) -> ())?),
	fs_exists: () -> (string) -> boolean,
	fs_list: () -> (string) -> { string },
	fs_read: () -> (string, number?) -> string,
	fs_mkdir: () -> (string) -> (),
	fs_remove: () -> (string) -> (),
	json_decode: () -> (string) -> any,
	refresh_chrome: () -> (),
	schedule_yield: (ms: number, fallback_cx: WindowCx?, fn: (WindowCx?) -> ()) -> (),
	find_pane_info: (cx: WindowCx, pane_id: number?) -> PaneInfo?,
	refresh_omp_agent_panes: (cx: WindowCx?, target_pane: number?) -> boolean,
	sync_agent_tab_colors: (cx: WindowCx?) -> (),
	bind_agent_pane_and_sync: (cx: WindowCx?, session_id: string, pane_id: number, owner_id: string?) -> (),
	update_wt_live_progress: (proj: state.ProjectState, progress: string) -> (),
	toast_worktree_busy: (cx: WindowCx, busy_op: string?, default_kind: string?) -> (),
	project_card: (
		proj: state.ProjectState,
		id_key: string,
		src_task: task_writeback.SourceTask?,
		fallback_tags: { string }?,
		default_lane: string?
	) -> CardSnapshot,
	resolve_card_snapshot_by_id_async: (
		proj: state.ProjectState,
		id_key: string,
		cx: WindowCx?,
		on_done: (
			norm_key: string?,
			snap: CardSnapshot?,
			src_task: task_writeback.SourceTask?,
			next_cx: WindowCx?
		) -> ()
	) -> (),
	collect_linked_session_ids: (
		proj: state.ProjectState,
		extra_links: { { session_id: string } }?,
		exclude_id_key: string?
	) -> ({ [string]: boolean }, { [string]: string }),
	list_linkable_tasks_async: (
		proj: state.ProjectState,
		base_cwd: string?,
		cx: WindowCx?,
		on_done: (res: ListLinkableTasksResult, next_cx: WindowCx?) -> ()
	) -> (),
	mutate_card_async: (
		proj: state.ProjectState,
		id_key: string,
		patch: any,
		cx: WindowCx?,
		on_done: ((ok: boolean, err: string?, next_cx: WindowCx?) -> ())?
	) -> (),
	complete_card_async: (
		proj: state.ProjectState,
		id_key: string,
		opts: CompleteCardOptions?,
		cx: WindowCx?,
		on_done: ((res: CompleteCardResult, next_cx: WindowCx?) -> ())?
	) -> (),
	create_card_async: (
		proj: state.ProjectState,
		spec: any,
		cx: WindowCx?,
		on_done: (
			ok: boolean,
			err: string?,
			new_card: task_writeback.SourceTask?,
			evicted: boolean?,
			next_cx: WindowCx?
		) -> ()
	) -> (),
	get_focused_context: (cx: WindowCx) -> (PaneInfo?, { PaneInfo }?, { TabInfo }?),
	read_board_pane_pids: () -> { [string]: string }?,
	read_board_selection_for_pane: (pane_id: number?) -> { pid: string?, root: string?, id_key: string? }?,
	focus_existing_pane_across_sessions: (cx: WindowCx, pane_id: number) -> (),
	close_pane_and_untrack: (cx: WindowCx?, pane_id: number) -> (),
	close_card_session_panes: (
		cx: WindowCx?,
		body: string,
		branch_filter: string?,
		repo_cwd: string?,
		extra_pane_id: number?,
		worktree_path: string?
	) -> { [number]: boolean },
	prepare_card_snapshot_for_agent_silent: (
		cx: WindowCx,
		proj: state.ProjectState,
		id_key: string,
		snap: CardSnapshot
	) -> (PreparedCardSession?, string?, string?),
	prepare_card_snapshot_for_agent: (
		cx: WindowCx,
		proj: state.ProjectState,
		id_key: string,
		snap: CardSnapshot
	) -> PreparedCardSession?,
	resolve_focused_or_selected_card_async: (
		cx: WindowCx,
		on_done: (
			aborted: boolean,
			linked_pane: number?,
			proj: state.ProjectState?,
			id_key: string?,
			src_task: task_writeback.SourceTask?,
			tags: { string }?,
			next_cx: WindowCx?
		) -> ()
	) -> (),
	is_agent_pane_working: (cx: WindowCx?, pane_id: number) -> boolean,
	resolve_card_agent_cwd: (
		cx: WindowCx,
		cfg: config.BoardConfig,
		card_tags: { string },
		missing_dir_title: string?
	) -> string?,
	query_tern_session_plan: (
		cx: WindowCx,
		target: config.TagTernSessionTarget
	) -> (config.TernSessionPlan?, string?),
	run_after_tern_session_plan: (
		cx: WindowCx,
		target: config.TagTernSessionTarget?,
		plan: config.TernSessionPlan?,
		on_ready: (active_cx: WindowCx) -> boolean?,
		on_abort: ((err_title: string, err_detail: string, active_cx: WindowCx) -> ())?,
		silent_apply: boolean?
	) -> boolean,
	resolve_and_validate_card_tern_session: (
		cx: WindowCx,
		cfg: config.BoardConfig,
		card_tags: { string }
	) -> (boolean, config.TagTernSessionTarget?, config.TernSessionPlan?, string),
	prepare_selected_card_for_agent_async: (
		cx: WindowCx,
		opts: PrepareCardOptions?,
		on_done: (prep: PreparedCardSession?, next_cx: WindowCx?) -> ()
	) -> (),
	advance_card_to_doing_if_needed: (
		prep: PreparedCardSession,
		cx: WindowCx?,
		on_done: ((ok: boolean, err: string?, next_cx: WindowCx?) -> ())?
	) -> (),
}

export type CmdPorts = {
	fs: FsPort,
	agent: AgentPort,
	worktree: WorktreePort,
	host: HostPort,
	system: SystemGateway,
}

local active_ports: CmdPorts? = nil

function cmd_ports.set(ports: CmdPorts?)
	active_ports = ports
end

function cmd_ports.get(): CmdPorts
	if active_ports == nil then
		error("cmd_ports: command gateway ports not configured; call cmd_ports.set()")
	end
	return active_ports
end

function cmd_ports.fs(): FsPort
	return cmd_ports.get().fs
end

function cmd_ports.agent(): AgentPort
	return cmd_ports.get().agent
end

function cmd_ports.worktree(): WorktreePort
	return cmd_ports.get().worktree
end

function cmd_ports.host(): HostPort
	return cmd_ports.get().host
end

function cmd_ports.system(): SystemGateway
	return cmd_ports.get().system
end

return cmd_ports
