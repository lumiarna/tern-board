--!strict
-- Layer 4: Host 侧看板 Block 的运行时端口、同 VM 内存直连、弹窗/AI 状态机、状态投影与多 Pane 同步模块。

local config_form = require("../domain/config_form")
local const = require("../domain/const")
local board_ai = require("../domain/board_ai")
local board_model = require("../domain/board_model")
local path_util = require("../domain/path_util")
local source_sync = require("../app/source_sync")
local task_format = require("../domain/task_format")
local text = require("../domain/text")

local M = {}

export type FsOps = {
	exists: ((path: string) -> boolean)?,
	read: ((path: string, max_bytes: number?) -> string)?,
	write: ((path: string, content: string) -> ())?,
	mkdir: ((path: string) -> ())?,
	json_encode: ((val: any, pretty: boolean?) -> string)?,
	json_decode: ((text: string) -> any)?,
	warn: ((msg: string) -> ())?,
}

export type InVmTasksSnapshot = {
	pid: string,
	root: string,
	name: string,
	rev: number,
	epoch: number,
	missing_config: boolean,
	config_error: string?,
	scan_paths_error: string?,
	inbox_path_error: string?,
	has_scanned: boolean,
	is_syncing: boolean,
	scan_incomplete: boolean,
	has_sync_conflicts: boolean,
	src_map: { [string]: task_format.SourceTask },
	duplicate_keys: { [string]: boolean },
	available_tags: { string },
}

export type DirectMutateResult = {
	ok: boolean,
	err: string?,
	conflict: boolean?,
	card: task_format.SourceTask?,
	available_tags: { string }?,
}

export type DirectBatchMutateResult = {
	ok: boolean,
	err: string?,
	applied_ids: { string },
	conflict_ids: { string },
}

export type HostInfraPorts = {
	store_format: number,
	home: () -> string,
	data_dir: () -> string,
	kv_get: (key: string) -> any,
	kv_set: (key: string, val: any) -> (),
	kv_upsert_bounded: (key: string, entry_key: string, entry_val: any, max_entries: number) -> (),
	read_text: (path: string, max_bytes: number?) -> (string?, string?),
	write_text: ((path: string, content: string) -> (boolean, string?))?,
	file_exists: ((path: string) -> boolean)?,
	is_existing_dir: ((path: string) -> boolean)?,
	json_decode: ((raw: string) -> any)?,
	decode_json_raw: (path: string, raw: string, custom_ops: FsOps?) -> (any?, string?),
	read_json: (path: string, max_bytes: number?, custom_ops: FsOps?) -> (any?, string?),
	write_json: (path: string, val: any, custom_ops: FsOps?) -> (boolean, string?),
	reload_project_config: ((root: string) -> (boolean, string?))?,
	resolve_omp_executable: (home: string, path_env: string?, fs_exists: (string) -> boolean) -> string,
	build_exec_env: (home: string, path_env: string?) -> { [string]: string },
	-- 同 Host VM 内存直连端口（由 `host.luau` 注入 `sync_host` 实现，零磁盘索引缓存、零 Window 数据写绕环）
	get_project_tasks_snapshot: ((pid: string, root: string?) -> InVmTasksSnapshot)?,
	subscribe_tasks: ((listener: (pid: string) -> ()) -> ())?,
	unsubscribe_tasks: ((listener: (pid: string) -> ()) -> ())?,
	mutate_card_direct: ((
		pid: string,
		root: string?,
		id_key: string,
		patch: source_sync.CardMutationPatch
	) -> DirectMutateResult)?,
	batch_mutate_cards_direct: ((
		pid: string,
		root: string?,
		updates: { source_sync.BatchCardMutation }
	) -> DirectBatchMutateResult)?,
	delete_card_direct: ((pid: string, root: string?, id_key: string) -> source_sync.DeleteCardResult)?,
	merge_cards_direct: ((
		pid: string,
		root: string?,
		source_id_key: string,
		target_id_key: string
	) -> source_sync.MergeCardsResult)?,

	trigger_scan_direct: ((pid: string, root: string?, on_done: ((res: any) -> ())?) -> (boolean, string?))?,
	plan_clean_done_direct: ((
		pid: string,
		root: string?,
		is_session_live: ((string) -> boolean)?
	) -> (source_sync.CleanDonePlan?, string?))?,
	execute_clean_done_direct: ((
		pid: string,
		root: string?,
		plan: source_sync.CleanDonePlan,
		on_done: (res: source_sync.CleanDoneResult) -> (),
		live_checker_factory: ((any?) -> (string) -> boolean)?
	) -> ())?,
}

local infra_ports: HostInfraPorts? = nil
local subscribed_tasks_listener: ((pid: string) -> ())? = nil

function M.set_ports(ports: HostInfraPorts?)
	if infra_ports ~= nil and infra_ports.unsubscribe_tasks ~= nil and subscribed_tasks_listener ~= nil then
		pcall(infra_ports.unsubscribe_tasks, subscribed_tasks_listener)
		subscribed_tasks_listener = nil
	end
	infra_ports = ports
	if ports ~= nil and ports.subscribe_tasks ~= nil then
		local listener = function(pid: string)
			M.notify_peers_from_sync_host(pid)
		end
		subscribed_tasks_listener = listener
		pcall(ports.subscribe_tasks, listener)
	end
end

function M.get_ports(): HostInfraPorts
	if infra_ports == nil then
		error("board_host_sync: host infra ports not configured; call board_host.set_ports()")
	end
	return infra_ports
end

export type SavedAiState =
	{
		phase: "running",
		candidate_count: number,
		candidate_ids: { string }?,
		started_at_ms: number?,
		process_pid: number?,
	}
	| { phase: "preview", plan: board_ai.AiPrioritizePlan }
	| { phase: "error", error: string, plan: board_ai.AiPrioritizePlan? }

export type ViewPrefs = {
	view: board_model.BoardView,
	priority_slice: board_model.SliceFilter,
	hide_future_start: boolean,
	show_done: boolean,
}

export type AiUndoEntry = {
	id: string,
	prev_priority: string,
	applied_priority: string,
	md_reverted: boolean?,
}

export type AiUndoSnapshot = {
	items: { AiUndoEntry },
	applied_count: number,
	partial: boolean?,
}

export type SavedState = {
	project_root: string?,
	view: string?,
	slice: string?,
	priority_slice: string?,
	selected_id: string?,
	hide_future_start: boolean?,
	show_done: boolean?,
	ai_modal_open: boolean?,
	ai_scope: string?,
	ai_guidance: string?,
	ai_saved: SavedAiState?,
	ai_last_undo: AiUndoSnapshot?,
}

export type TextUndoEntry = {
	text: string,
	cursor: number,
}

export type ViewSearchState = {
	text: string,
	cursor: number,
	undo: { TextUndoEntry },
}

export type CustomDateModalState = {
	kind: "custom_date",
	field: "due" | "sched",
	card_id: string,
	text: string,
	cursor: number?,
	undo_stack: { TextUndoEntry }?,
	error: string?,
	focused: boolean,
}

export type AiPrioritizeModalState = {
	kind: "ai_prioritize",
	guidance_focused: boolean,
}

export type EditorSaveStatus = "idle" | "saving" | "saved" | "error"

export type TaskEditorModalState = {
	kind: "task_editor",
	id_key: string,
	title_text: string,
	title_baseline: string,
	title_cursor: number,
	title_undo: { TextUndoEntry },
	title_dirty: boolean,
	title_saving: boolean,
	title_save_token: number,
	title_autosave_gen: number,
	title_error: string?,
	title_save_error: string?,
	notes_text: string,
	notes_baseline: string,
	notes_cursor: number,
	notes_undo: { TextUndoEntry },
	notes_dirty: boolean,
	notes_saving: boolean,
	notes_save_token: number,
	notes_autosave_gen: number,
	notes_save_error: string?,
	tag_text: string,
	tag_cursor: number,
	tag_undo: { TextUndoEntry },
	tag_error: string?,
	due_open: boolean,
	due_month: string?,
	scheduled_open: boolean,
	scheduled_month: string?,
	start_open: boolean,
	start_month: string?,
	recurrence_open: boolean,
	auto_start_time_text: string,
	auto_start_time_baseline: string,
	auto_start_time_cursor: number,
	auto_start_time_undo: { TextUndoEntry },
	auto_start_time_dirty: boolean,
	auto_start_time_error: string?,
	available_tags: { string },
	delete_confirm: boolean,
	deleting: boolean,
	save_status: EditorSaveStatus,
	save_error: string?,
}

export type ConfigEditorModalState = {
	kind: "config_editor",
	locked: boolean,
	config_path: string,
	status: config_form.LoadStatus,
	parse_error: string?,
	raw_root: { [string]: any }?,
	empty_array_paths: { [string]: boolean },
	draft: config_form.ConfigFormDraft,
	baseline: config_form.ConfigFormDraft,
	cursors: { [string]: number },
	undos: { [string]: { TextUndoEntry } },
	exclude_tag_input: string,
	exclude_tag_cursor: number,
	exclude_tag_undo: { TextUndoEntry },
	exclude_tag_input_error: string?,
	validation: config_form.ValidationResult,
	dirty: boolean,
	saving: boolean,
	save_error: string?,
	close_confirm: boolean,
	overwrite_confirm: boolean,
	clean_done_plan: source_sync.CleanDonePlan?,
	clean_done_cleaning: boolean,
	clean_done_message: string?,
	clean_done_level: ("info" | "success" | "warning" | "error")?,
}

export type FocusedField = string

export type DropMoveOption = {
	id: string,
	label: string,
	detail: string,
	priority_gid: string,
}

export type MergeConfirmModalState = {
	kind: "merge_confirm",
	source_id_key: string,
	target_id_key: string,
	move_options: { DropMoveOption }?,
}

export type ActiveModalState =
	CustomDateModalState
	| AiPrioritizeModalState
	| TaskEditorModalState
	| ConfigEditorModalState
	| MergeConfirmModalState

export type AiSessionState =
	{ phase: "config" }
	| {
		phase: "running",
		token: number,
		candidate_count: number,
		candidate_ids: { string }?,
		started_at_ms: number?,
		process_pid: number?,
		recovered: boolean?,
	}
	| { phase: "preview", plan: board_ai.AiPrioritizePlan }
	| { phase: "error", error: string, plan: board_ai.AiPrioritizePlan? }

export type BlockState = {
	pane_id: number,
	project_root: string,
	project_name: string,
	pid: string,
	layout_path: string,
	layout_sha: string,
	agent_sig: string,
	runtime_sig: string,
	tasks_rev_seen: number,
	is_syncing: boolean,
	has_scanned: boolean,
	missing_config: boolean,
	config_error: string?,
	scan_paths_error: string?,
	inbox_path_error: string?,
	wt_state: string?,
	wt_progress: string?,
	src_map: { [string]: task_format.SourceTask },
	layout: board_model.LayoutData,
	layout_corrupt: boolean,
	agent_by_session: { [string]: board_model.AgentSessionRuntime },
	starting_sessions: { [string]: number },
	last_cmd_seq: number,
	seen_cmd_ids: { [string]: boolean },
	seen_cmd_id_order: { string },
	view: board_model.BoardView,
	priority_slice: board_model.SliceFilter,
	search_by_view: { [board_model.BoardView]: ViewSearchState },
	search_focused: boolean,
	focused_field: FocusedField?,
	hide_future_start: boolean,
	show_done: boolean,
	selected_id: string?,
	selection_cleared: boolean?,
	last_synced_selection: string?,
	active_modal: ActiveModalState?,
	on_board_reloaded: ((st: BlockState) -> ())?,
	ai: AiSessionState,
	ai_scope: board_ai.AiScope,
	ai_guidance: string,
	ai_guidance_cursor: number,
	ai_guidance_undo: { TextUndoEntry },
	ai_run_token: number,
	ai_last_undo: AiUndoSnapshot?,
	ai_undoing: boolean,
	projection: board_model.BoardProjection?,
	stopped: boolean,
}

type PeerEntry = {
	st: BlockState,
	cx: BlockCx,
}

-- 同 Host VM 内按项目 pid 追踪所有活跃整理 Pane，变更 `layout.json` 后立即广播同步。
local peers_by_pid: { [string]: { [number]: PeerEntry } } = {}

-- 动态读取全局 `tern` 运行时端口，规避 Luau `GETIMPORT` 对测试替身的静态缓存。
function M.schedule_timer(ms: number, fn: () -> ())
	local t: any = tern
	t.timer(ms, fn)
end

function M.now_ms(): number
	local t: any = tern
	if t and type(t.now) == "function" then
		local ok, val = pcall(t.now)
		if ok and type(val) == "number" then
			return val
		end
	end
	return os.time() * 1000
end

function M.run_process(argv: { string }, opts: any, cb: (res: any) -> ())
	local t: any = tern
	t.process.run(argv, opts, cb)
end

local function compute_sha256(raw: string): string
	local t: any = tern
	return t.sha256(raw)
end

function M.kv_get(key: string): any
	return M.get_ports().kv_get(key)
end

function M.kv_set(key: string, val: any)
	M.get_ports().kv_set(key, val)
end

function M.get_env(name: string): string?
	local t: any = tern
	if t and t.getenv then
		local ok, v = pcall(t.getenv, name)
		if ok and type(v) == "string" and v ~= "" then
			return v
		end
	end
	return nil
end

function M.fs_exists(path: string): boolean
	local p = infra_ports
	if p ~= nil and p.file_exists ~= nil then
		return p.file_exists(path)
	end
	local t: any = tern
	if not (t and t.fs and t.fs.exists) then
		return false
	end
	local ok, res = pcall(t.fs.exists, path)
	return ok and res == true
end

function M.fs_read(path: string, limit: number?): (boolean, any)
	local p = infra_ports
	if p ~= nil and p.read_text ~= nil then
		local content, err = p.read_text(path, limit)
		if content ~= nil then
			return true, content
		end
		return false, err
	end
	local t: any = tern
	if not (t and t.fs and t.fs.read) then
		return false, nil
	end
	return pcall(t.fs.read, path, limit)
end

function M.json_decode(raw: string): any
	local p = infra_ports
	if p ~= nil and p.json_decode ~= nil then
		return p.json_decode(raw)
	end
	local t: any = tern
	return t.json.decode(raw)
end

function M.json_null(): any
	local t: any = tern
	return t.json.null
end

function M.ui(): any
	local t: any = tern
	return t.ui
end

function M.today_iso(): string
	local ok, d = pcall(os.date, "%Y-%m-%d")
	if ok and type(d) == "string" and d:match("^%d%d%d%d%-%d%d%-%d%d$") then
		return d
	end
	return "2026-01-01"
end

function M.wall_now_ms(): number
	return os.time() * 1000
end

local function read_alive_pane_set(): { [number]: boolean }
	local alive: { [number]: boolean } = {}
	local t: any = tern
	if not (t and t.pane and t.pane.list) then
		return alive
	end
	local ok, list = pcall(t.pane.list)
	if not ok or type(list) ~= "table" then
		return alive
	end
	for _, p in ipairs(list) do
		if type(p) == "table" and type(p.pane) == "number" then
			alive[p.pane] = true
		end
	end
	return alive
end

function M.is_pane_alive(pane_id: number): boolean
	return read_alive_pane_set()[pane_id] == true
end

-- 统一清洗并更新以 `tostring(pane_id)` 为键的 KV 存活表，单次拉取存活 Pane 集合避免循环内 O(N) IPC。
local function update_live_pane_kv_map(
	kv_key: string,
	pane_id: number,
	next_val: any?,
	value_guard: ((any) -> boolean)?
)
	local raw = M.kv_get(kv_key)
	local next_map: { [string]: any } = {}
	if type(raw) == "table" and next(raw) ~= nil then
		local alive = read_alive_pane_set()
		for k, v in pairs(raw) do
			local pnum = tonumber(k)
			local val_ok = (value_guard == nil) or value_guard(v)
			if pnum ~= nil and val_ok and pnum ~= pane_id and alive[pnum] then
				next_map[k] = v
			end
		end
	end
	if next_val ~= nil then
		next_map[tostring(pane_id)] = next_val
	end
	M.kv_set(kv_key, next_map)
end

function M.register_pane_pid_kv(pane_id: number, pid: string?)
	local next_val: any = if pid ~= nil and pid ~= "" then pid else nil
	update_live_pane_kv_map(const.KV_BOARD_PANES, pane_id, next_val, function(v: any): boolean
		return type(v) == "string"
	end)
end

function M.sync_pane_selection_kv(st: BlockState, force: boolean?)
	local sig = st.selected_id or "__none__"
	if not force and st.last_synced_selection == sig then
		return
	end
	st.last_synced_selection = sig
	update_live_pane_kv_map(const.KV_BOARD_SELECTIONS, st.pane_id, {
		pid = st.pid,
		root = st.project_root,
		id_key = st.selected_id,
	}, nil)
end

function M.clear_pane_selection_kv(pane_id: number)
	update_live_pane_kv_map(const.KV_BOARD_SELECTIONS, pane_id, nil, nil)
end

local MAX_VIEW_PREFS_PIDS = 64

local function view_prefs_file_path(): string
	return path_util.board_view_prefs_path(M.get_ports().data_dir())
end

-- 读取 Host 独占的视图偏好文件；首次升级尚未落盘时透明回退读取旧 `tern.kv` 数据。
local function read_view_prefs_store(): any
	local val, err = M.get_ports().read_json(view_prefs_file_path(), nil)
	if err == nil and type(val) == "table" then
		return val
	end
	return M.kv_get(const.KV_BOARD_VIEW_PREFS)
end

-- 将用户手动切换的视图、范围及「隐藏未开始」偏好持久化到 Host 独占 JSON 文件（按 pane_id 与 pid 两级索引）。
-- 避免与 Window VM 高频并发写入的共享 `kv.json` 发生 last-rename-wins 覆盖；重载或重建时覆盖陈旧/空 `saved`。
function M.save_view_prefs(st: BlockState)
	local raw = read_view_prefs_store()
	local next_by_pane: { [string]: any } = {}
	local next_by_pid: { [string]: any } = {}
	local seq = 0

	if type(raw) == "table" then
		if type(raw.seq) == "number" then
			seq = raw.seq
		end
		if type(raw.by_pane) == "table" and next(raw.by_pane) ~= nil then
			local alive = read_alive_pane_set()
			local has_alive = next(alive) ~= nil
			for k, v in pairs(raw.by_pane) do
				local pnum = tonumber(k)
				if
					pnum ~= nil
					and pnum ~= st.pane_id
					and type(v) == "table"
					and type(v.pid) == "string"
					and (not has_alive or alive[pnum] == true)
				then
					next_by_pane[k] = v
				end
			end
		end
		if type(raw.by_pid) == "table" then
			for k, v in pairs(raw.by_pid) do
				if type(k) == "string" and k ~= "" and k ~= st.pid and type(v) == "table" then
					next_by_pid[k] = v
				end
			end
		end
	end

	seq += 1
	next_by_pane[tostring(st.pane_id)] = {
		pid = st.pid,
		view = st.view,
		priority_slice = st.priority_slice,
		hide_future_start = st.hide_future_start,
		show_done = st.show_done,
		seq = seq,
	}
	next_by_pid[st.pid] = {
		view = st.view,
		priority_slice = st.priority_slice,
		hide_future_start = st.hide_future_start,
		show_done = st.show_done,
		seq = seq,
	}

	local pid_entries: { { pid: string, seq: number } } = {}
	for k, v in pairs(next_by_pid) do
		table.insert(pid_entries, { pid = k, seq = if type(v.seq) == "number" then v.seq else 0 })
	end
	if #pid_entries > MAX_VIEW_PREFS_PIDS then
		table.sort(pid_entries, function(a, b)
			return a.seq < b.seq
		end)
		for i = 1, #pid_entries - MAX_VIEW_PREFS_PIDS do
			next_by_pid[pid_entries[i].pid] = nil
		end
	end

	M.get_ports().write_json(view_prefs_file_path(), {
		seq = seq,
		by_pane = next_by_pane,
		by_pid = next_by_pid,
	})
end

function M.resolve_initial_view_prefs(pane_id: number, pid: string, sv: SavedState): ViewPrefs
	local raw = read_view_prefs_store()
	local by_pane = if type(raw) == "table" and type(raw.by_pane) == "table" then raw.by_pane else nil
	local by_pid = if type(raw) == "table" and type(raw.by_pid) == "table" then raw.by_pid else nil

	-- 1. 优先命中同 pane_id + 同 pid 的手动缓存（重载时覆盖宿主传入的 nil 或陈旧 saved）
	local pane_entry = if by_pane ~= nil then by_pane[tostring(pane_id)] else nil
	if type(pane_entry) == "table" and pane_entry.pid == pid then
		return {
			view = board_model.normalize_view(pane_entry.view),
			priority_slice = board_model.normalize_slice_filter(pane_entry.priority_slice),
			hide_future_start = pane_entry.hide_future_start ~= false,
			show_done = pane_entry.show_done == true,
		}
	end

	-- 2. 该 Pane 尚未有手动缓存但宿主 saved 显式记录了视图偏好（老版本升级或同项目多开独立 Pane）
	if
		sv.view ~= nil
		or sv.priority_slice ~= nil
		or sv.slice ~= nil
		or sv.hide_future_start ~= nil
		or sv.show_done ~= nil
	then
		return {
			view = board_model.normalize_view(sv.view),
			priority_slice = board_model.normalize_slice_filter(sv.priority_slice or sv.slice),
			hide_future_start = sv.hide_future_start ~= false,
			show_done = sv.show_done == true,
		}
	end

	-- 3. 关闭看板后重新打开新 Pane（saved 为空）时，继承该项目上次手动选择
	local pid_entry = if by_pid ~= nil then by_pid[pid] else nil
	if type(pid_entry) == "table" then
		return {
			view = board_model.normalize_view(pid_entry.view),
			priority_slice = board_model.normalize_slice_filter(pid_entry.priority_slice),
			hide_future_start = pid_entry.hide_future_start ~= false,
			show_done = pid_entry.show_done == true,
		}
	end

	return {
		view = "priority",
		priority_slice = "all",
		hide_future_start = true,
		show_done = false,
	}
end

local function normalize_arg_dir(raw: string?): string?
	if type(raw) ~= "string" or text.trim(raw) == "" then
		return nil
	end
	local norm = path_util.normalize(raw)
	local lower = norm:lower()
	if lower:sub(-9) == "/tasks.md" or lower == "tasks.md" then
		return path_util.dirname(norm)
	end
	return norm
end

function M.resolve_project_root(args: { string }, saved: any, cwd: string?): string
	local from_arg = normalize_arg_dir(args[1])
	if from_arg then
		return from_arg
	end
	if type(saved) == "table" and type(saved.project_root) == "string" and saved.project_root ~= "" then
		return path_util.normalize(saved.project_root)
	end
	if type(cwd) == "string" and cwd ~= "" then
		local norm_cwd = path_util.normalize(cwd)
		local has_cfg = norm_cwd ~= "" and norm_cwd ~= "." and norm_cwd ~= "/" and M.fs_exists(path_util.config_in_cwd(norm_cwd))
		if has_cfg then
			return norm_cwd
		end
	end

	local ok_r, raw = M.fs_read(path_util.projects_registry_path(M.get_ports().data_dir()), 65536)
	if ok_r and type(raw) == "string" and raw ~= "" then
		local ok_j, roots = pcall(M.json_decode, raw)
		if ok_j and type(roots) == "table" then
			for _, r in ipairs(roots) do
				if type(r) == "string" and r ~= "" then
					return path_util.normalize(r)
				end
			end
		end
	end

	return if type(cwd) == "string" and cwd ~= "" then path_util.normalize(cwd) else "."
end

local function read_agent_snapshot(): ({ [string]: board_model.AgentSessionRuntime }, string)
	local out: { [string]: board_model.AgentSessionRuntime } = {}
	local val = M.kv_get(const.KV_BOARD_AGENT_STATE)
	if type(val) ~= "table" then
		return out, ""
	end
	local parts: { string } = {}
	for sid_k, entry in pairs(val) do
		if type(sid_k) == "string" and type(entry) == "table" and type(entry.state) == "string" then
			local lkey = sid_k:lower()
			out[lkey] = {
				pane = tonumber(entry.pane) or 0,
				session_id = if type(entry.session_id) == "string" then entry.session_id else lkey,
				state = entry.state,
				title = if type(entry.title) == "string" then entry.title else nil,
			}
			table.insert(parts, lkey .. "=" .. entry.state .. ":" .. tostring(entry.pane or 0))
		end
	end
	table.sort(parts)
	return out, table.concat(parts, "|")
end

-- 实时读取 `KV_BOARD_AGENT_STATE` 构造活跃会话检测函数（供配置界面清理计划与 TOCTOU 复检使用）。
function M.make_live_session_checker(): (string) -> boolean
	local snap, _ = read_agent_snapshot()
	return function(session_id: string): boolean
		if type(session_id) ~= "string" or session_id == "" then
			return false
		end
		return snap[session_id:lower()] ~= nil
	end
end

local function is_scanner_state_syncing(scanner_state: any): boolean
	return scanner_state == "Walking"
		or scanner_state == "FullReconcile"
		or scanner_state == "Invalidated"
end

local function read_project_runtime_snapshot(pid: string): (boolean, string?, string?, string)
	local is_syncing = false
	local sync_raw = M.kv_get(const.KV_SYNC_STATE)
	if type(sync_raw) == "table" then
		local projects = sync_raw.projects
		if type(projects) == "table" then
			local summary = projects[pid]
			if type(summary) == "table" then
				is_syncing = is_scanner_state_syncing(summary.scanner_state)
			end
		end
	end

	local wt_state: string? = nil
	local wt_progress: string? = nil
	local status_raw = M.kv_get(const.KV_BOARD_PROJECT_STATUS)
	if type(status_raw) == "table" then
		local entry = status_raw[pid]
		if type(entry) == "table" and (entry.wt_state == "Wt_Creating" or entry.wt_state == "Wt_Merging") then
			wt_state = entry.wt_state
			if type(entry.wt_progress) == "string" and entry.wt_progress ~= "" then
				wt_progress = entry.wt_progress
			end
		end
	end

	local sig = (if is_syncing then "1" else "0") .. "|" .. (wt_state or "") .. "|" .. (wt_progress or "")
	return is_syncing, wt_state, wt_progress, sig
end

function M.read_board_cmd_for_pid(pid: string): { [string]: any }?
	local raw = M.kv_get(const.KV_BOARD_CMD)
	if type(raw) ~= "table" then
		return nil
	end
	local entry = raw[pid]
	return if type(entry) == "table" then entry else nil
end

function M.clear_board_cmd_for_pid(pid: string, expected_cmd_id: string?, expected_seq: number?)
	local raw = M.kv_get(const.KV_BOARD_CMD)
	if type(raw) ~= "table" or raw[pid] == nil then
		return
	end
	local cur = raw[pid]
	if type(cur) == "table" then
		if
			expected_cmd_id ~= nil
			and type(cur.cmd_id) == "string"
			and cur.cmd_id ~= ""
			and cur.cmd_id ~= expected_cmd_id
		then
			return
		end
		if
			expected_cmd_id == nil
			and expected_seq ~= nil
			and expected_seq > 0
			and tonumber(cur.seq) ~= expected_seq
		then
			return
		end
	end
	local next_map: { [string]: any } = {}
	for k, v in pairs(raw) do
		if k ~= pid then
			next_map[k] = v
		end
	end
	M.kv_set(const.KV_BOARD_CMD, next_map)
end

-- 同 VM 直接调用 `sync_host` 单卡直写外部源笔记
function M.mutate_card_direct(
	st: BlockState,
	id_key: string,
	patch: source_sync.CardMutationPatch
): DirectMutateResult
	local fn = M.get_ports().mutate_card_direct
	if fn == nil then
		return { ok = false, err = "sync_host direct mutate port not configured" }
	end
	return fn(st.pid, st.project_root, id_key, patch)
end

-- 同 VM 直接调用 `sync_host` 批量直写外部源笔记
function M.batch_mutate_cards_direct(
	st: BlockState,
	updates: { source_sync.BatchCardMutation }
): DirectBatchMutateResult
	local fn = M.get_ports().batch_mutate_cards_direct
	if fn == nil then
		return { ok = false, err = "sync_host direct batch mutate port not configured", applied_ids = {}, conflict_ids = {} }
	end
	return fn(st.pid, st.project_root, updates)
end

-- 同 VM 直接调用 `sync_host` 删除外部源任务
function M.delete_card_direct(st: BlockState, id_key: string): source_sync.DeleteCardResult
	local fn = M.get_ports().delete_card_direct
	if fn == nil then
		return { ok = false, err = "sync_host direct delete port not configured" }
	end
	return fn(st.pid, st.project_root, id_key)
end

-- 同 VM 直接调用 `sync_host` 合并外部源任务（A 并入 B，A 删除）
function M.merge_cards_direct(
	st: BlockState,
	source_id_key: string,
	target_id_key: string
): source_sync.MergeCardsResult
	local fn = M.get_ports().merge_cards_direct
	if fn == nil then
		return { ok = false, err = "sync_host direct merge port not configured" }
	end
	return fn(st.pid, st.project_root, source_id_key, target_id_key)
end

-- 按需收集当前项目全部候选标签（`.tern/board.json` 配置标签 ∪ 当前内存任务标签）。
function M.collect_available_tags(st: BlockState): { string }
	local out: { string } = {}
	local cfg_path = path_util.config_in_cwd(st.project_root)
	local cfg_tbl, _ = M.get_ports().read_json(cfg_path, nil)
	if type(cfg_tbl) == "table" then
		if type(cfg_tbl.sync) == "table" and type(cfg_tbl.sync.default_tag) == "string" then
			text.add_unique_tag(out, cfg_tbl.sync.default_tag)
		end
		if type(cfg_tbl.agent) == "table" and type(cfg_tbl.agent.tag_sessions) == "table" then
			local keys: { string } = {}
			for k, _ in pairs(cfg_tbl.agent.tag_sessions) do
				if type(k) == "string" then
					table.insert(keys, k)
				end
			end
			table.sort(keys)
			for _, k in ipairs(keys) do
				text.add_unique_tag(out, k)
			end
		end
	end
	local board_tags: { string } = {}
	for _, src in pairs(st.src_map) do
		for _, tg in ipairs(src.tags or {}) do
			text.add_unique_tag(board_tags, tg)
		end
	end
	table.sort(board_tags, function(a: string, b: string): boolean
		return a:lower() < b:lower()
	end)
	for _, tg in ipairs(board_tags) do
		text.add_unique_tag(out, tg)
	end
	return out
end

function M.read_task_priority(src_map: { [string]: task_format.SourceTask }, id_key: string): (string?, boolean)
	local st_task = src_map[id_key:lower()]
	if not st_task then
		return nil, false
	end
	return st_task.priority, true
end

function M.read_task_date(
	src_map: { [string]: task_format.SourceTask },
	id_key: string,
	kind: "due" | "sched"
): (string?, boolean)
	local st_task = src_map[id_key:lower()]
	if not st_task then
		return nil, false
	end
	return if kind == "due" then st_task.due else st_task.scheduled, true
end

function M.default_search_by_view(): { [board_model.BoardView]: ViewSearchState }
	local out: { [board_model.BoardView]: ViewSearchState } = {}
	for _, def in ipairs(board_model.VIEW_DEFS) do
		out[def.id] = { text = "", cursor = 0, undo = {} }
	end
	return out
end

function M.active_slice_for_view(st: BlockState): board_model.SliceFilter
	return if board_model.get_view_def(st.view).supports_slice then st.priority_slice else "all"
end

function M.active_search_for_view(st: BlockState): string
	return st.search_by_view[st.view].text
end

function M.active_search_cursor_for_view(st: BlockState): number
	local entry = st.search_by_view[st.view]
	return math.max(0, math.min(text.utf16_len(entry.text), entry.cursor))
end

function M.active_search_undo_for_view(st: BlockState): { TextUndoEntry }
	return st.search_by_view[st.view].undo
end

function M.set_active_search_for_view(st: BlockState, value: string, cursor: number?)
	local entry = st.search_by_view[st.view]
	local max_c = text.utf16_len(value)
	entry.text = value
	entry.cursor = if type(cursor) == "number" then math.max(0, math.min(max_c, cursor)) else max_c
end


local VISIBLE_CARD_COLLECTORS: { [board_model.BoardView]: (board_model.BoardProjection) -> { string } } = {
	priority = function(proj)
		local out: { string } = {}
		for _, pg in ipairs(proj.priority_groups) do
			if not pg.collapsed then
				for _, card in ipairs(pg.cards) do
					table.insert(out, card.id_key)
				end
			end
		end
		return out
	end,
	tag = function(proj)
		local out: { string } = {}
		local seen: { [string]: boolean } = {}
		for _, tg in ipairs(proj.tag_groups) do
			if not tg.collapsed then
				for _, sg in ipairs(tg.subgroups) do
					for _, card in ipairs(sg.cards) do
						if not seen[card.id_key] then
							seen[card.id_key] = true
							table.insert(out, card.id_key)
						end
					end
				end
			end
		end
		return out
	end,
	date = function(proj)
		local out: { string } = {}
		for _, db in ipairs(proj.date_buckets) do
			if not db.collapsed then
				for _, sg in ipairs(db.subgroups) do
					for _, card in ipairs(sg.cards) do
						table.insert(out, card.id_key)
					end
				end
			end
		end
		return out
	end,
}

function M.collect_visible_card_ids(view: board_model.BoardView, proj: board_model.BoardProjection): { string }
	return VISIBLE_CARD_COLLECTORS[board_model.normalize_view(view)](proj)
end

local function first_visible_card_id(view: board_model.BoardView, proj: board_model.BoardProjection): string?
	local ids = M.collect_visible_card_ids(view, proj)
	return ids[1]
end

function M.compute_projection(st: BlockState): board_model.BoardProjection
	local proj = board_model.project(st.src_map, st.layout, {
		today = M.today_iso(),
		view = st.view,
		slice = M.active_slice_for_view(st),
		search = M.active_search_for_view(st),
		hide_future_start = st.hide_future_start,
		show_done = st.show_done,
		agent_by_session = st.agent_by_session,
	})
	st.projection = proj
	local sel_card = if st.selected_id ~= nil then proj.cards_by_key[st.selected_id] else nil
	local sel_hidden_by_future = st.hide_future_start
		and sel_card ~= nil
		and board_model.is_future_start(sel_card, proj.today)
	if st.selected_id == nil then
		if st.selection_cleared ~= true then
			st.selected_id = first_visible_card_id(st.view, proj)
		end
	elseif sel_card == nil or (not st.show_done and sel_card.is_done) or sel_hidden_by_future then
		st.selected_id = if st.selection_cleared == true then nil else first_visible_card_id(st.view, proj)
	end
	M.sync_pane_selection_kv(st, false)
	return proj
end

function M.register_peer(st: BlockState, cx: BlockCx)
	local bucket = peers_by_pid[st.pid]
	if not bucket then
		bucket = {}
		peers_by_pid[st.pid] = bucket
	end
	bucket[cx.pane] = { st = st, cx = cx }
end

function M.unregister_peer(pid: string, pane_id: number)
	local bucket = peers_by_pid[pid]
	if not bucket then
		return
	end
	bucket[pane_id] = nil
	if next(bucket) == nil then
		peers_by_pid[pid] = nil
	end
end

-- 遍历当前 Host VM 内全部已注册看板实例（供跨重载 `process_exit` 回执匹配）。
function M.for_each_peer(visitor: (st: BlockState, cx: BlockCx) -> ())
	for pid, bucket in pairs(peers_by_pid) do
		for pane_id, entry in pairs(bucket) do
			if entry.st.stopped or not M.is_pane_alive(pane_id) then
				bucket[pane_id] = nil
			else
				visitor(entry.st, entry.cx)
			end
		end
		if next(bucket) == nil then
			peers_by_pid[pid] = nil
		end
	end
end

local function broadcast_to_peers(source_st: BlockState, apply_peer: (peer_st: BlockState, peer_cx: BlockCx) -> boolean)
	local bucket = peers_by_pid[source_st.pid]
	if not bucket then
		return
	end
	for peer_pane, entry in pairs(bucket) do
		if peer_pane ~= source_st.pane_id then
			if entry.st.stopped or not M.is_pane_alive(peer_pane) then
				bucket[peer_pane] = nil
			elseif apply_peer(entry.st, entry.cx) then
				entry.cx:render()
			end
		end
	end
end

-- 复用 `M.get_ports().decode_json_raw` 对已读出的 `layout.json` 原文直接解码，避免二次读盘。
local function decode_layout_raw(
	raw: string?,
	lpath: string,
	custom_ops: FsOps?
): (board_model.LayoutData, boolean, string?)
	if raw == nil then
		return board_model.default_layout(), false, nil
	end
	local val, err = M.get_ports().decode_json_raw(lpath, raw, custom_ops)
	if err ~= nil then
		return board_model.default_layout(), true, err
	end
	if type(val) ~= "table" then
		return board_model.default_layout(), false, nil
	end
	return board_model.normalize_layout(val), false, nil
end

function M.load_layout_by_path(
	lpath: string,
	custom_ops: FsOps?
): (board_model.LayoutData, boolean, string?)
	local val, err = M.get_ports().read_json(lpath, nil, custom_ops)
	if err ~= nil then
		return board_model.default_layout(), true, err
	end
	if type(val) ~= "table" then
		return board_model.default_layout(), false, nil
	end
	return board_model.normalize_layout(val), false, nil
end

local function save_layout_by_path(
	lpath: string,
	layout: board_model.LayoutData,
	custom_ops: FsOps?
): (boolean, string?, string?)
	local normalized = board_model.normalize_layout(layout)
	return M.get_ports().write_json(lpath, {
		format = M.get_ports().store_format,
		collapsed_groups = normalized.collapsed_groups,
	}, custom_ops)
end

-- 读改写原语：先从磁盘加载最新 `layout.json`，在其上执行 `mutator` 并在发生变更时写回，
-- 防止同一项目的多个整理 Pane 在轮询间隔内使用旧内存缓存互相静默覆盖。
function M.mutate_layout_by_path(
	lpath: string,
	mutator: (layout: board_model.LayoutData) -> boolean,
	custom_ops: FsOps?
): (board_model.LayoutData, boolean, boolean, string?, string?)
	local latest, _corrupt = M.load_layout_by_path(lpath, custom_ops)
	local changed = mutator(latest) == true
	if not changed then
		return latest, false, true, nil, nil
	end
	local ok, err, encoded = save_layout_by_path(lpath, latest, custom_ops)
	return latest, true, ok, err, encoded
end

-- 所有 `layout.json` 写操作统一走先读最新盘面再改写，并直接把已写内容广播给同项目其他整理 Pane（零二次读盘）。
function M.mutate_layout(
	st: BlockState,
	cx: BlockCx?,
	mutator: (layout: board_model.LayoutData) -> boolean
): (boolean, string?)
	local updated, changed, ok, err, encoded = M.mutate_layout_by_path(st.layout_path, mutator)
	st.layout = updated
	if not changed then
		return false, nil
	end
	if not ok then
		local err_msg = tostring(err)
		M.send_toast(st, cx, "error", "看板布局保存失败", err_msg)
		return false, err_msg
	end
	st.layout_sha = if encoded then compute_sha256(encoded) else ""
	st.layout_corrupt = false
	M.compute_projection(st)
	broadcast_to_peers(st, function(peer_st: BlockState): boolean
		peer_st.layout = board_model.normalize_layout(updated)
		peer_st.layout_sha = st.layout_sha
		peer_st.layout_corrupt = false
		M.compute_projection(peer_st)
		return true
	end)
	return true, nil
end

-- 仅轮询内存态 `tern.kv` 中的实时 Agent 会话状态与项目运行态快照（零磁盘 I/O，用于高频实时刷新）。
function M.poll_agent_snapshot(st: BlockState): boolean
	local changed = false
	local agent_map, agent_sig = read_agent_snapshot()
	if agent_sig ~= st.agent_sig then
		st.agent_by_session = agent_map
		st.agent_sig = agent_sig
		M.compute_projection(st)
		changed = true
	end
	local is_syncing, wt_state, wt_progress, runtime_sig = read_project_runtime_snapshot(st.pid)
	if runtime_sig ~= st.runtime_sig then
		st.is_syncing = is_syncing
		st.wt_state = wt_state
		st.wt_progress = wt_progress
		st.runtime_sig = runtime_sig
		changed = true
	end
	return changed
end

-- 从同 VM `sync_host` 内存快照与 `layout.json` 同步当前看板投影（零 TASKS.md / 零 task_index.json 读盘）。
function M.reload_from_memory(st: BlockState, force: boolean): boolean
	local changed = false
	local snap_fn = M.get_ports().get_project_tasks_snapshot
	if snap_fn ~= nil then
		local snap = snap_fn(st.pid, st.project_root)
		local meta_changed = (snap.rev ~= st.tasks_rev_seen)
			or (snap.has_scanned ~= st.has_scanned)
			or (snap.is_syncing ~= st.is_syncing)
			or (snap.missing_config ~= st.missing_config)
			or (snap.config_error ~= st.config_error)
			or (snap.scan_paths_error ~= st.scan_paths_error)
			or (snap.inbox_path_error ~= st.inbox_path_error)
		if force or meta_changed then
			st.tasks_rev_seen = snap.rev
			st.src_map = snap.src_map
			st.has_scanned = snap.has_scanned
			st.is_syncing = snap.is_syncing
			st.missing_config = snap.missing_config
			st.config_error = snap.config_error
			st.scan_paths_error = snap.scan_paths_error
			st.inbox_path_error = snap.inbox_path_error
			changed = true
		end
	end

	local layout_raw, _ = M.get_ports().read_text(st.layout_path, const.MAX_JSON_BYTES)
	local next_layout_sha = if layout_raw then compute_sha256(layout_raw) else ""
	if force or next_layout_sha ~= st.layout_sha then
		local loaded: board_model.LayoutData
		local corrupt: boolean
		if layout_raw == nil then
			loaded, corrupt = board_model.default_layout(), M.fs_exists(st.layout_path)
		else
			loaded, corrupt = decode_layout_raw(layout_raw, st.layout_path)
		end
		st.layout = loaded
		st.layout_corrupt = corrupt
		st.layout_sha = next_layout_sha
		changed = true
	end

	local agent_map, agent_sig = read_agent_snapshot()
	if force or agent_sig ~= st.agent_sig then
		st.agent_by_session = agent_map
		st.agent_sig = agent_sig
		changed = true
	end

	local runtime_changed = false
	local kv_syncing, wt_state, wt_progress, runtime_sig = read_project_runtime_snapshot(st.pid)
	if force or runtime_sig ~= st.runtime_sig then
		if snap_fn == nil then
			st.is_syncing = kv_syncing
		end
		st.wt_state = wt_state
		st.wt_progress = wt_progress
		st.runtime_sig = runtime_sig
		runtime_changed = true
	end

	if changed then
		M.compute_projection(st)
		if st.on_board_reloaded ~= nil then
			st.on_board_reloaded(st)
		end
	end

	return changed or runtime_changed
end

M.reload_from_disk = M.reload_from_memory

-- 同 VM `sync_host` 内存变更推送入口：0ms 推刷同项目所有存活看板 Pane。
function M.notify_peers_from_sync_host(pid: string)
	local bucket = peers_by_pid[pid]
	if not bucket then
		return
	end
	for pane_id, entry in pairs(bucket) do
		if entry.st.stopped or not M.is_pane_alive(pane_id) then
			bucket[pane_id] = nil
		elseif M.reload_from_memory(entry.st, false) then
			entry.cx:render()
		end
	end
	if next(bucket) == nil then
		peers_by_pid[pid] = nil
	end
end

function M.send_window_action(st: BlockState, cx: BlockCx, params: { [string]: string })
	local parts: { string } = {
		"pid=" .. text.url_encode(st.pid),
		"root=" .. text.url_encode(st.project_root),
	}
	for k, v in pairs(params) do
		table.insert(parts, text.url_encode(k) .. "=" .. text.url_encode(v))
	end
	cx:open(const.BOARD_LINK_PREFIX .. table.concat(parts, "&"))
end

function M.send_toast(
	st: BlockState,
	cx: BlockCx?,
	level: "info" | "success" | "warning" | "error",
	title: string,
	body: string?
)
	if cx == nil or title == "" then
		return
	end
	M.send_window_action(st, cx, {
		op = "toast",
		level = level,
		title = title,
		body = body or "",
	})
end

function M.sync_peers_after_board_change(source_st: BlockState)
	broadcast_to_peers(source_st, function(peer_st: BlockState): boolean
		return M.reload_from_memory(peer_st, true)
	end)
end

-- 通用退避轮询器：`on_tick(is_final)` 返回 `true` 时停止继续调度；可选 `is_active()` 支持令牌失效提前终止。
function M.poll_with_backoff(
	st: BlockState,
	cx: BlockCx,
	delays: { number },
	on_tick: (is_final: boolean) -> boolean,
	is_active: (() -> boolean)?
)
	local function step(idx: number)
		if st.stopped or idx > #delays or not M.is_pane_alive(cx.pane) then
			return
		end
		if is_active ~= nil and not is_active() then
			return
		end
		M.schedule_timer(delays[idx], function()
			if st.stopped or not M.is_pane_alive(cx.pane) then
				return
			end
			if is_active ~= nil and not is_active() then
				return
			end
			local is_final = (idx >= #delays)
			if on_tick(is_final) then
				return
			end
			step(idx + 1)
		end)
	end
	step(1)
end

function M.prune_expired_starting_sessions(st: BlockState): boolean
	if next(st.starting_sessions) == nil then
		return false
	end
	local now = M.now_ms()
	local changed = false
	for k, started_ms in pairs(st.starting_sessions) do
		if (now - started_ms) >= const.START_SESSION_BUSY_TIMEOUT_MS or now < started_ms then
			st.starting_sessions[k] = nil
			changed = true
		end
	end
	return changed
end

function M.is_starting_session(st: BlockState, id_key: string): boolean
	local k = id_key:lower()
	local started_ms = st.starting_sessions[k]
	if started_ms == nil then
		return false
	end
	local now = M.now_ms()
	if (now - started_ms) >= const.START_SESSION_BUSY_TIMEOUT_MS or now < started_ms then
		st.starting_sessions[k] = nil
		return false
	end
	return true
end

function M.mark_starting_session(st: BlockState, cx: BlockCx, id_key: string): boolean
	local k = id_key:lower()
	if M.is_starting_session(st, k) then
		return false
	end
	local started_ms = M.now_ms()
	st.starting_sessions[k] = started_ms
	-- 兜底超时：防止 Window VM 重载或异常丢消息导致按钮永久停留在加载态。
	M.schedule_timer(const.START_SESSION_BUSY_TIMEOUT_MS, function()
		if st.stopped or not M.is_pane_alive(cx.pane) then
			return
		end
		if st.starting_sessions[k] == started_ms then
			st.starting_sessions[k] = nil
			cx:render()
		end
	end)
	return true
end

function M.clear_starting_session(st: BlockState, id_key: string): boolean
	local k = id_key:lower()
	local existed = st.starting_sessions[k] ~= nil
	st.starting_sessions[k] = nil
	return existed
end

function M.build_starting_session_ids(st: BlockState): { [string]: boolean }?
	M.prune_expired_starting_sessions(st)
	if next(st.starting_sessions) == nil then
		return nil
	end
	local out: { [string]: boolean } = {}
	for k, _ in pairs(st.starting_sessions) do
		out[k] = true
	end
	return out
end

-- 跨 Window 动作（如新建会话/Worktree/关联会话）完成后短延迟刷新状态。
function M.schedule_fast_refresh(st: BlockState, cx: BlockCx)
	M.poll_with_backoff(st, cx, { 50, 150, 350 }, function(_is_final: boolean): boolean
		if M.reload_from_memory(st, false) then
			cx:render()
			M.sync_peers_after_board_change(st)
			return true
		end
		return false
	end)
end

return M
