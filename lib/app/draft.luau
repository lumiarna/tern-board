--!strict
-- Layer 3 (COLA app): SM05 Agent Session 捕获与跨周期标题自愈应用用例编排器。
-- 编排两个正交端口：`DraftHostPort`（宿主窗格/IO/时钟，零 Agent 协议）与 `AgentSessionPort`（会话文件协议，零 Pane/UI）。
-- 核心不变量 10：在 `Spawning` 阶段冻结 `before_by_dir` 快照，在 `Composing` 阶段绝不重拍。

local const = require("../domain/const")
local text = require("../domain/text")

local draft = {}

export type ProcessRunFn = (
	argv: { string },
	opts: { cwd: string?, env: { [string]: string }?, timeout_ms: number? }?,
	cb: (res: { status: number, stdout: string, stderr: string, timed_out: boolean }, cx: any) -> ()
) -> ()

export type AgentSessionInfo = {
	session_id: string,
	title: string?,
	path: string,
	filename: string,
	worktree_branch: string?,
	matched_by_marker: boolean?,
}

export type AgentSessionPort<C> = {
	parse_session_id_from_filename: (filename: string) -> string?,
	snapshot_session_files: (session_dir: string, fs_list: (string) -> { string }) -> { [string]: boolean },
	find_new_session_file: (
		session_dir: string,
		before_files: { [string]: boolean },
		task_id: string?,
		fs_list: (string) -> { string },
		fs_read: (string, number?) -> string,
		json_decode: (string) -> any,
		allow_fallback: boolean
	) -> AgentSessionInfo?,
	read_session_header: (
		path: string,
		fs_read: (string, number?) -> string,
		json_decode: (string) -> any
	) -> (string?, string?),
	read_first_line_title: (
		path: string,
		process_run: ProcessRunFn?,
		fs_read: (string, number?) -> string,
		json_decode: (string) -> any,
		on_done: (title: string?, cb_cx: C?) -> ()
	) -> (),
}

local default_agent_sessions: AgentSessionPort<any>? = nil

function draft.set_default_agent_sessions(port: AgentSessionPort<any>?)
	default_agent_sessions = port
end

local function resolve_agent_sessions<C>(custom: AgentSessionPort<C>?): AgentSessionPort<C>
	if custom ~= nil then
		return custom
	end
	if default_agent_sessions ~= nil then
		return default_agent_sessions :: AgentSessionPort<C>
	end
	error("tern-mdboard: draft agent_sessions port is not installed; pass deps.agent_sessions or call draft.set_default_agent_sessions(...)", 3)
end

-- 固定宽度的 omp UTC 毫秒时间戳文件名前缀（字典序与时间序严格一致）
local ISO_SESSION_FILENAME_PATTERN = "^%d%d%d%d%-%d%d%-%d%dT%d%d%-%d%d%-%d%d%-%d%d%dZ_"

export type DraftState =
	"Spawning_WaitingComposer"
	| "Spawning_Pasting"
	| "Composing_Ready"
	| "Discovering"
	| "Linked_Untitled"
	| "Linked_Titled"
	| "Failed_Timeout"
	| "Aborted"

export type CardTarget<P> = {
	proj: P,
	id_key: string,
	task_id: string,
	worktree_branch: string?,
}

export type DraftSpec<P> = {
	pane: number,
	card: CardTarget<P>,
	agent_cwd: string,
	candidate_dirs: { string },
	prompt: string,
	worktree_branch: string?,
	before_by_dir: { [string]: { [string]: boolean } }?,
	defer_paste: boolean?,
}

export type PersistedDraftRecord = {
	pane: number,
	state: DraftState,
	project_pid: string,
	project_root: string,
	id_key: string,
	task_id: string,
	agent_cwd: string,
	candidate_dirs: { string },
	before_max_iso_by_dir: { [string]: string },
	before_extra_by_dir: { [string]: { string } }?,
	prompt: string,
	worktree_branch: string?,
	created_at_ms: number,
	agent_session_id: string?,
	agent_session_path: string?,
	linked_by_pane_inspect: boolean?,
}

export type RestoreDraftOpts = {
	pane_alive: boolean,
	agent_state: string?,
	already_linked_sids: { [string]: boolean }?,
}

type DraftEntry<P> = {
	pane: number,
	state: DraftState,
	card: CardTarget<P>,
	agent_cwd: string,
	candidate_dirs: { string },
	before_by_dir: { [string]: { [string]: boolean } },
	before_max_iso_by_dir: { [string]: string },
	before_extra_by_dir: { [string]: { string } }?,
	excluded_session_ids: { [string]: boolean }?,
	prompt: string,
	worktree_branch: string?,
	created_at_ms: number,
	paste_attempts: number,
	agent_session_id: string?,
	agent_session_path: string?,
	linked_by_pane_inspect: boolean?,
	title_probe_inflight: boolean?,
	expire_after_title_probe: boolean?,
}

-- 宿主窗格与运行时原语端口（AdeHostGateway 切片：零 Agent 会话协议耦合）
export type DraftHostPort<C> = {
	fs_list: (string) -> { string },
	fs_read: (string, number?) -> string,
	process_run: ProcessRunFn?,
	json_decode: (string) -> any,
	now_ms: () -> number,
	timer: (ms: number, fn: (cx: C?) -> ()) -> (),
	paste_to_pane: (pane: number, text: string, cx: C?, cb: (ok: boolean, next_cx: C?) -> ()) -> (),
	is_pane_ready: (pane: number, cx: C?) -> (boolean, boolean?),
	probe_pane_session: ((pane: number, cx: C?) -> ())?,
}

export type ManagerDeps<P, C> = {
	host: DraftHostPort<C>,
	agent_sessions: AgentSessionPort<C>?,
	on_agent_session_linked: (
		card: CardTarget<P>,
		agent_session_id: string,
		title: string?,
		pane: number,
		cx: C?,
		worktree_branch: string?
	) -> (),
	on_agent_session_corrected: ((
		card: CardTarget<P>,
		old_session_id: string,
		new_session_id: string,
		title: string?,
		pane: number,
		cx: C?,
		worktree_branch: string?
	) -> ())?,
	on_title_updated: (
		card: CardTarget<P>,
		agent_session_id: string,
		title: string,
		cx: C?,
		worktree_branch: string?
	) -> (),
	on_poll_timeout: ((card: CardTarget<P>, pane: number, candidate_dir: string?, cx: C?) -> ())?,
	serialize_card_project: ((proj: P) -> (string, string))?,
	on_persisted_drafts_changed: ((records: { [string]: PersistedDraftRecord }?) -> ())?,
}

export type DraftManager<P, C> = {
	snapshot_candidate_dirs: (self: DraftManager<P, C>, candidate_dirs: { string }) -> { [string]: { [string]: boolean } },
	register_draft: (self: DraftManager<P, C>, spec: DraftSpec<P>, cx: C?) -> (),
	restore_draft: (
		self: DraftManager<P, C>,
		rec: PersistedDraftRecord,
		proj: P,
		opts: RestoreDraftOpts,
		cx: C?
	) -> boolean,
	flush_persisted_drafts: (self: DraftManager<P, C>) -> (),
	observe_pane_session_file: (self: DraftManager<P, C>, pane: number, session_file: string) -> (),
	on_pane_session_file: (self: DraftManager<P, C>, pane: number, session_file: string, cx: C?) -> boolean,
	on_agent_state: (self: DraftManager<P, C>, ev: { pane: number, old: string?, new: string }, cx: C?) -> (),
	on_title: (self: DraftManager<P, C>, ev: { pane: number, title: string }, cx: C?) -> (),
	on_agent_finished: (self: DraftManager<P, C>, ev: { pane: number, result: string }, cx: C?) -> (),
	on_pane_closed: (self: DraftManager<P, C>, pane: number) -> (),
}

-- 当提示词以非空白字符（如 `#backend`）结尾时补单空格，防止粘贴触发 omp 的 `#` 快捷补全菜单。
function draft.format_paste_payload(prompt_text: string): string
	if prompt_text == "" or prompt_text:match("%s$") ~= nil then
		return prompt_text
	end
	return prompt_text .. " "
end

local ACTIVE_PERSISTABLE_STATES: { [string]: boolean } = {
	Spawning_WaitingComposer = true,
	Spawning_Pasting = true,
	Composing_Ready = true,
	Discovering = true,
	Linked_Untitled = true,
}

-- 将目录基线快照压缩为 O(1) 最大标准 ISO 文件名 + 极少数非标准文件名列表，避免 kv.json 膨胀。
function draft.summarize_before_files(before_set: { [string]: boolean }): (string, { string }?)
	local max_iso = ""
	local extra: { string } = {}
	for name, present in pairs(before_set) do
		if present and type(name) == "string" and name ~= "" then
			if name:match(ISO_SESSION_FILENAME_PATTERN) ~= nil then
				if name > max_iso then
					max_iso = name
				end
			else
				table.insert(extra, name)
			end
		end
	end
	if #extra == 0 then
		return max_iso, nil
	end
	table.sort(extra)
	return max_iso, extra
end

local function summarize_before_by_dir(
	candidate_dirs: { string },
	before_by_dir: { [string]: { [string]: boolean } }
): ({ [string]: string }, { [string]: { string } }?)
	local max_by_dir: { [string]: string } = {}
	local extra_by_dir: { [string]: { string } } = {}
	local has_extra = false
	for _, sdir in ipairs(candidate_dirs) do
		local max_iso, extra = draft.summarize_before_files(before_by_dir[sdir] or {})
		max_by_dir[sdir] = max_iso
		if extra ~= nil then
			extra_by_dir[sdir] = extra
			has_extra = true
		end
	end
	return max_by_dir, if has_extra then extra_by_dir else nil
end

-- 从压缩基线重建重载前的目录排除集合，并叠加已关联会话 ID 避免误认领并发任务会话。
function draft.reconstruct_before_files(
	session_dir: string,
	max_iso: string?,
	extra_files: { string }?,
	already_linked_sids: { [string]: boolean }?,
	fs_list: (string) -> { string },
	parse_session_id_fn: ((string) -> string?)?
): { [string]: boolean }
	local parse_sid = parse_session_id_fn or resolve_agent_sessions(nil).parse_session_id_from_filename
	local set: { [string]: boolean } = {}
	if type(extra_files) == "table" then
		for _, name in ipairs(extra_files) do
			if type(name) == "string" and name ~= "" then
				set[name] = true
			end
		end
	end
	local has_max = type(max_iso) == "string" and max_iso ~= ""
	local ok, entries = pcall(fs_list, session_dir)
	if ok and type(entries) == "table" then
		for _, name in ipairs(entries) do
			local sid = parse_sid(name)
			if sid ~= nil then
				if has_max and name:match(ISO_SESSION_FILENAME_PATTERN) ~= nil and name <= (max_iso :: string) then
					set[name] = true
				elseif already_linked_sids ~= nil and already_linked_sids[sid:lower()] == true then
					set[name] = true
				end
			end
		end
	end
	return set
end

local function parse_single_persisted_draft(raw: any): PersistedDraftRecord?
	if type(raw) ~= "table" then
		return nil
	end
	if
		type(raw.pane) ~= "number"
		or type(raw.state) ~= "string"
		or not ACTIVE_PERSISTABLE_STATES[raw.state]
		or type(raw.project_pid) ~= "string"
		or raw.project_pid == ""
		or type(raw.project_root) ~= "string"
		or raw.project_root == ""
		or type(raw.id_key) ~= "string"
		or raw.id_key == ""
		or type(raw.task_id) ~= "string"
		or raw.task_id == ""
		or type(raw.agent_cwd) ~= "string"
		or raw.agent_cwd == ""
		or type(raw.candidate_dirs) ~= "table"
		or #raw.candidate_dirs == 0
		or type(raw.created_at_ms) ~= "number"
	then
		return nil
	end

	local cdirs: { string } = {}
	for _, d in ipairs(raw.candidate_dirs) do
		if type(d) == "string" and d ~= "" then
			table.insert(cdirs, d)
		end
	end
	if #cdirs == 0 then
		return nil
	end

	local state_val = raw.state :: DraftState
	local sid: string? = if type(raw.agent_session_id) == "string" and raw.agent_session_id ~= ""
		then raw.agent_session_id
		else nil
	local spath: string? = if type(raw.agent_session_path) == "string" and raw.agent_session_path ~= ""
		then raw.agent_session_path
		else nil
	if state_val == "Linked_Untitled" and (sid == nil or spath == nil) then
		return nil
	end

	local max_by_dir: { [string]: string } = {}
	if type(raw.before_max_iso_by_dir) == "table" then
		for k, v in pairs(raw.before_max_iso_by_dir) do
			if type(k) == "string" and type(v) == "string" then
				max_by_dir[k] = v
			end
		end
	end

	local extra_by_dir: { [string]: { string } }? = nil
	if type(raw.before_extra_by_dir) == "table" then
		local cleaned_extra: { [string]: { string } } = {}
		local any_extra = false
		for k, v in pairs(raw.before_extra_by_dir) do
			if type(k) == "string" and type(v) == "table" then
				local list: { string } = {}
				for _, fname in ipairs(v) do
					if type(fname) == "string" and fname ~= "" then
						table.insert(list, fname)
					end
				end
				if #list > 0 then
					cleaned_extra[k] = list
					any_extra = true
				end
			end
		end
		if any_extra then
			extra_by_dir = cleaned_extra
		end
	end

	return {
		pane = raw.pane,
		state = state_val,
		project_pid = raw.project_pid,
		project_root = raw.project_root,
		id_key = raw.id_key,
		task_id = raw.task_id,
		agent_cwd = raw.agent_cwd,
		candidate_dirs = cdirs,
		before_max_iso_by_dir = max_by_dir,
		before_extra_by_dir = extra_by_dir,
		prompt = if type(raw.prompt) == "string" then raw.prompt else "",
		worktree_branch = if type(raw.worktree_branch) == "string" and raw.worktree_branch ~= ""
			then raw.worktree_branch
			else nil,
		created_at_ms = raw.created_at_ms,
		agent_session_id = sid,
		agent_session_path = spath,
		linked_by_pane_inspect = if raw.linked_by_pane_inspect == true then true else nil,
	}
end

function draft.parse_persisted_drafts(raw: any): { [string]: PersistedDraftRecord }
	local out: { [string]: PersistedDraftRecord } = {}
	if type(raw) ~= "table" then
		return out
	end
	for k, v in pairs(raw) do
		if type(k) == "string" then
			local rec = parse_single_persisted_draft(v)
			if rec ~= nil then
				out[text.format_integer_id(rec.pane)] = rec
			end
		end
	end
	return out
end

function draft.new_manager<P, C>(deps: ManagerDeps<P, C>): DraftManager<P, C>
	local host = deps.host
	assert(host ~= nil, "tern-mdboard: draft.new_manager requires deps.host (DraftHostPort)")
	local session_port = resolve_agent_sessions(deps.agent_sessions)
	local entries_by_pane: { [number]: DraftEntry<P> } = {}
	local claimed_files: { [string]: boolean } = {}
	local pane_owner_by_filename: { [string]: number } = {}
	local last_persisted_sig: string? = nil
	local has_persisted = false

	local function build_persisted_snapshot(): ({ [string]: PersistedDraftRecord }?, string)
		local serializer = deps.serialize_card_project
		if serializer == nil then
			return nil, ""
		end
		local records: { [string]: PersistedDraftRecord } = {}
		local sig_parts: { string } = {}
		local count = 0

		for pane, entry in pairs(entries_by_pane) do
			if ACTIVE_PERSISTABLE_STATES[entry.state] then
				local ok_s, project_pid, project_root = pcall(serializer, entry.card.proj)
				if ok_s and type(project_pid) == "string" and project_pid ~= "" and type(project_root) == "string" and project_root ~= "" then
					-- `Spawning_Pasting` 的异步粘贴回调不会跨重载存活，落盘为 `Spawning_WaitingComposer` 以便重载后重新检查编辑框。
					local persisted_state: DraftState = if entry.state == "Spawning_Pasting"
						then "Spawning_WaitingComposer"
						else entry.state
					local keep_prompt = persisted_state == "Spawning_WaitingComposer"
					local persisted_prompt = if keep_prompt then entry.prompt else ""
					local pane_key = text.format_integer_id(pane)
					records[pane_key] = {
						pane = pane,
						state = persisted_state,
						project_pid = project_pid,
						project_root = project_root,
						id_key = entry.card.id_key,
						task_id = entry.card.task_id,
						agent_cwd = entry.agent_cwd,
						candidate_dirs = entry.candidate_dirs,
						before_max_iso_by_dir = entry.before_max_iso_by_dir,
						before_extra_by_dir = entry.before_extra_by_dir,
						prompt = persisted_prompt,
						worktree_branch = entry.worktree_branch,
						created_at_ms = entry.created_at_ms,
						agent_session_id = entry.agent_session_id,
						agent_session_path = entry.agent_session_path,
						linked_by_pane_inspect = entry.linked_by_pane_inspect,
					}
					count += 1
					table.insert(
						sig_parts,
						table.concat({
							pane_key,
							persisted_state,
							project_pid,
							entry.card.id_key,
							tostring(entry.created_at_ms),
							tostring(entry.worktree_branch or ""),
							tostring(entry.agent_session_id or ""),
							tostring(entry.agent_session_path or ""),
							tostring(#persisted_prompt),
						}, "\31")
					)
				end
			end
		end

		if count == 0 then
			return nil, ""
		end
		table.sort(sig_parts)
		return records, table.concat(sig_parts, "\30")
	end

	local function sync_persisted_drafts(force: boolean?)
		local on_changed = deps.on_persisted_drafts_changed
		if on_changed == nil or deps.serialize_card_project == nil then
			return
		end
		if next(entries_by_pane) == nil then
			if has_persisted or force == true then
				has_persisted = false
				last_persisted_sig = nil
				on_changed(nil)
			end
			return
		end
		local records, sig = build_persisted_snapshot()
		if records == nil then
			if has_persisted or force == true then
				has_persisted = false
				last_persisted_sig = nil
				on_changed(nil)
			end
			return
		end
		if force ~= true and has_persisted and sig == last_persisted_sig then
			return
		end
		has_persisted = true
		last_persisted_sig = sig
		on_changed(records)
	end

	local function take_frozen_snapshots(candidate_dirs: { string }): { [string]: { [string]: boolean } }
		local snap: { [string]: { [string]: boolean } } = {}
		for _, sdir in ipairs(candidate_dirs) do
			local dir_snap = session_port.snapshot_session_files(sdir, host.fs_list)
			for claimed_name, _ in pairs(claimed_files) do
				dir_snap[claimed_name] = true
			end
			snap[sdir] = dir_snap
		end
		return snap
	end

	local function extract_basename(path: string): string
		return path:match("([^/\\]+)$") or path
	end

	local function record_pane_file_owner(pane: number, session_file: string)
		if type(session_file) ~= "string" or session_file == "" then
			return
		end
		local fname = extract_basename(session_file)
		if fname ~= "" then
			pane_owner_by_filename[fname] = pane
		end
	end

	local function mark_file_claimed_across_drafts(filename: string)
		claimed_files[filename] = true
	end

	local function build_effective_before_set(entry: DraftEntry<P>, sdir: string): { [string]: boolean }
		local base = entry.before_by_dir[sdir] or {}
		local has_extra = next(claimed_files) ~= nil
		if not has_extra then
			for _, owner_pane in pairs(pane_owner_by_filename) do
				if owner_pane ~= entry.pane then
					has_extra = true
					break
				end
			end
		end
		if not has_extra then
			return base
		end
		local merged: { [string]: boolean } = {}
		for k, v in pairs(base) do
			if v then
				merged[k] = true
			end
		end
		for fname, v in pairs(claimed_files) do
			if v then
				merged[fname] = true
			end
		end
		for fname, owner_pane in pairs(pane_owner_by_filename) do
			if owner_pane ~= entry.pane then
				merged[fname] = true
			end
		end
		return merged
	end

	local function is_timestamp_expired(created_at_ms: number): boolean
		local age = host.now_ms() - created_at_ms
		-- 兼容 60s 内轻微时钟回拨，同时拦截跨进程重启或时钟异常倒退导致 TTL 永不过期。
		return age > const.DRAFT_TTL_MS or age < -60000
	end

	local function is_expired(entry: DraftEntry<P>): boolean
		return is_timestamp_expired(entry.created_at_ms)
	end

	local function is_pre_discovery_state(s: DraftState): boolean
		return s == "Spawning_WaitingComposer" or s == "Spawning_Pasting" or s == "Composing_Ready"
	end

	local function evict_expired()
		local changed = false
		for pane, entry in pairs(entries_by_pane) do
			if is_pre_discovery_state(entry.state) and is_expired(entry) then
				entry.state = "Aborted"
				entries_by_pane[pane] = nil
				changed = true
			end
		end
		if changed then
			sync_persisted_drafts()
		end
	end

	local schedule_paste_poll: (pane: number, expected: DraftEntry<P>) -> ()

	-- 核心不变量 10：`try_paste_draft` 推进粘贴状态且绝不重拍 `entry.before_by_dir`。
	local function try_paste_draft(pane: number, cx: C?): boolean
		local entry = entries_by_pane[pane]
		if not entry or entry.state ~= "Spawning_WaitingComposer" then
			return true
		end
		if is_expired(entry) then
			entry.state = "Aborted"
			entries_by_pane[pane] = nil
			sync_persisted_drafts()
			return true
		end
		if entry.prompt == "" then
			entry.state = "Composing_Ready"
			sync_persisted_drafts()
			return true
		end
		local ready, draft_present = host.is_pane_ready(pane, cx)
		if draft_present == true then
			entry.state = "Composing_Ready"
			sync_persisted_drafts()
			return true
		end
		if not ready then
			return false
		end
		entry.state = "Spawning_Pasting"
		host.paste_to_pane(pane, entry.prompt, cx, function(ok: boolean, _next_cx: C?)
			local cur = entries_by_pane[pane]
			if cur ~= entry or cur.state ~= "Spawning_Pasting" then
				return
			end
			if ok and draft_present == nil then
				cur.state = "Composing_Ready"
				sync_persisted_drafts()
				return
			end
			cur.paste_attempts += 1
			if cur.paste_attempts < const.PASTE_MAX_ATTEMPTS then
				cur.state = "Spawning_WaitingComposer"
				schedule_paste_poll(pane, cur)
			else
				cur.state = "Composing_Ready"
				sync_persisted_drafts()
			end
		end)
		return true
	end

	function schedule_paste_poll(pane: number, expected: DraftEntry<P>)
		local function poll(poll_cx: C?)
			local entry = entries_by_pane[pane]
			if entry ~= expected or entry.state ~= "Spawning_WaitingComposer" then
				return
			end
			if try_paste_draft(pane, poll_cx) then
				return
			end
			entry.paste_attempts += 1
			if entry.paste_attempts < const.PASTE_MAX_ATTEMPTS then
				host.timer(const.PASTE_POLL_MS, poll)
			else
				entry.state = "Composing_Ready"
				sync_persisted_drafts()
			end
		end
		host.timer(const.PASTE_POLL_MS, poll)
	end

	local function complete_pending_title(pane: number, expected: DraftEntry<P>, title: string?, cx: C?): boolean
		local cur = entries_by_pane[pane]
		if cur ~= expected or cur.state ~= "Linked_Untitled" or not cur.agent_session_id or not title or title == "" then
			return false
		end
		cur.state = "Linked_Titled"
		entries_by_pane[pane] = nil
		sync_persisted_drafts()
		deps.on_title_updated(cur.card, cur.agent_session_id, title, cx, cur.worktree_branch)
		return true
	end

	-- 窗格退出/关闭时脱离 `entries_by_pane` 常驻态，独立发起一次性首行标题探测补全。
	local function probe_detached_final_title(
		card: CardTarget<P>,
		sid: string?,
		spath: string?,
		worktree_branch: string?,
		cx: C?
	)
		if not sid or sid == "" or not spath or spath == "" then
			return
		end
		if host.process_run ~= nil then
			session_port.read_first_line_title(
				spath,
				host.process_run,
				host.fs_read,
				host.json_decode,
				function(later_title: string?, cb_cx: C?)
					if later_title and later_title ~= "" then
						deps.on_title_updated(card, sid, later_title, cb_cx or cx, worktree_branch)
					end
				end
			)
		else
			local later_title = session_port.read_session_header(spath, host.fs_read, host.json_decode)
			if later_title and later_title ~= "" then
				deps.on_title_updated(card, sid, later_title, cx, worktree_branch)
			end
		end
	end

	-- 读取 `.jsonl` 首行完成 `Linked_Untitled -> Linked_Titled` 自愈
	local function try_resolve_pending_title(pane: number, cx: C?, expire_on_miss: boolean?): boolean
		local t_entry = entries_by_pane[pane]
		if
			not t_entry
			or t_entry.state ~= "Linked_Untitled"
			or not t_entry.agent_session_path
			or not t_entry.agent_session_id
		then
			return false
		end
		local sess_path = t_entry.agent_session_path :: string
		if host.process_run ~= nil then
			if expire_on_miss == true then
				t_entry.expire_after_title_probe = true
			end
			if t_entry.title_probe_inflight then
				return false
			end
			t_entry.title_probe_inflight = true
			session_port.read_first_line_title(
				sess_path,
				host.process_run,
				host.fs_read,
				host.json_decode,
				function(later_title: string?, cb_cx: C?)
					t_entry.title_probe_inflight = false
					local healed = complete_pending_title(pane, t_entry, later_title, cb_cx or cx)
					if not healed and (expire_on_miss == true or t_entry.expire_after_title_probe == true) then
						if entries_by_pane[pane] == t_entry and t_entry.state == "Linked_Untitled" then
							entries_by_pane[pane] = nil
							sync_persisted_drafts()
						end
					end
				end
			)
			return false
		end
		local later_title = session_port.read_session_header(sess_path, host.fs_read, host.json_decode)
		local healed = complete_pending_title(pane, t_entry, later_title, cx)
		if not healed and expire_on_miss == true then
			if entries_by_pane[pane] == t_entry and t_entry.state == "Linked_Untitled" then
				entries_by_pane[pane] = nil
				sync_persisted_drafts()
			end
		end
		return healed
	end

	local function find_new_session_across_dirs(entry: DraftEntry<P>): AgentSessionInfo?
		-- 当宿主支持按 pane 精确探测（`tern inspect --json`）时，目录轮询仅接受带 `🆔 <task_id>` 标记的文件，
		-- 防止慢首写盘窗口内被同 cwd 并发窗格先落盘的无关会话截胡。
		local allow_fallback = host.probe_pane_session == nil
		for _, sdir in ipairs(entry.candidate_dirs) do
			local found = session_port.find_new_session_file(
				sdir,
				build_effective_before_set(entry, sdir),
				entry.card.task_id,
				host.fs_list,
				host.fs_read,
				host.json_decode,
				allow_fallback
			)
			if found ~= nil then
				return found
			end
		end
		return nil
	end

	local function schedule_untitled_fallback_timer(entry: DraftEntry<P>)
		host.timer(60000, function(fb_cx: C?)
			local latest = entries_by_pane[entry.pane]
			if latest ~= entry or latest.state ~= "Linked_Untitled" then
				return
			end
			try_resolve_pending_title(entry.pane, fb_cx, true)
		end)
	end

	local function handle_discovered_session(
		entry: DraftEntry<P>,
		found: AgentSessionInfo,
		poll_cx: C?,
		by_pane_inspect: boolean?
	)
		local branch = entry.worktree_branch or entry.card.worktree_branch
		mark_file_claimed_across_drafts(found.filename)
		entry.linked_by_pane_inspect = by_pane_inspect == true
		if found.title and found.title ~= "" then
			entry.state = "Linked_Titled"
			entries_by_pane[entry.pane] = nil
		else
			entry.state = "Linked_Untitled"
			entry.agent_session_id = found.session_id
			entry.agent_session_path = found.path
			entry.worktree_branch = branch
		end
		sync_persisted_drafts()
		deps.on_agent_session_linked(entry.card, found.session_id, found.title, entry.pane, poll_cx, branch)

		if entry.state == "Linked_Untitled" then
			schedule_untitled_fallback_timer(entry)
		end
	end

	local function handle_corrected_session(entry: DraftEntry<P>, found: AgentSessionInfo, corr_cx: C?)
		local old_sid = entry.agent_session_id
		local old_path = entry.agent_session_path
		if not old_sid or old_sid == "" then
			handle_discovered_session(entry, found, corr_cx, true)
			return
		end
		local branch = entry.worktree_branch or entry.card.worktree_branch
		if old_path and old_path ~= "" then
			local old_fname = extract_basename(old_path)
			if old_fname ~= "" and old_fname ~= found.filename then
				claimed_files[old_fname] = nil
			end
		end
		mark_file_claimed_across_drafts(found.filename)
		entry.linked_by_pane_inspect = true
		entry.title_probe_inflight = false
		entry.expire_after_title_probe = false
		if found.title and found.title ~= "" then
			entry.state = "Linked_Titled"
			entry.agent_session_id = found.session_id
			entry.agent_session_path = found.path
			entries_by_pane[entry.pane] = nil
		else
			entry.state = "Linked_Untitled"
			entry.agent_session_id = found.session_id
			entry.agent_session_path = found.path
			entry.worktree_branch = branch
		end
		sync_persisted_drafts()
		if deps.on_agent_session_corrected ~= nil then
			deps.on_agent_session_corrected(entry.card, old_sid, found.session_id, found.title, entry.pane, corr_cx, branch)
		else
			deps.on_agent_session_linked(entry.card, found.session_id, found.title, entry.pane, corr_cx, branch)
		end
		if entry.state == "Linked_Untitled" then
			schedule_untitled_fallback_timer(entry)
		end
	end

	local function start_agent_session_discovery(entry: DraftEntry<P>)
		if entry.state == "Discovering" or entry.state == "Linked_Untitled" or entry.state == "Linked_Titled" then
			return
		end
		entry.state = "Discovering"
		sync_persisted_drafts()

		local attempts = 0
		local function poll(poll_cx: C?)
			if entries_by_pane[entry.pane] ~= entry or entry.state ~= "Discovering" then
				return
			end
			attempts += 1

			if host.probe_pane_session ~= nil then
				host.probe_pane_session(entry.pane, poll_cx)
				if entries_by_pane[entry.pane] ~= entry or entry.state ~= "Discovering" then
					return
				end
			end

			local found = find_new_session_across_dirs(entry)
			if found ~= nil then
				handle_discovered_session(entry, found, poll_cx, false)
				return
			end

			if attempts < const.SESSION_POLL_MAX_ATTEMPTS then
				host.timer(const.SESSION_POLL_MS, poll)
				return
			end
			entry.state = "Failed_Timeout"
			entries_by_pane[entry.pane] = nil
			sync_persisted_drafts()
			if deps.on_poll_timeout then
				deps.on_poll_timeout(entry.card, entry.pane, entry.candidate_dirs[1], poll_cx)
			end
		end
		host.timer(const.SESSION_POLL_MS, poll)
	end

	local function is_file_in_before_snapshot(entry: DraftEntry<P>, filename: string): boolean
		for _, dir_snap in pairs(entry.before_by_dir) do
			if dir_snap[filename] == true then
				return true
			end
		end
		return false
	end

	local manager: DraftManager<P, C> = {} :: any

	function manager:snapshot_candidate_dirs(candidate_dirs: { string }): { [string]: { [string]: boolean } }
		return take_frozen_snapshots(candidate_dirs)
	end

	function manager:register_draft(spec: DraftSpec<P>, cx: C?)
		evict_expired()
		local frozen_before = spec.before_by_dir or take_frozen_snapshots(spec.candidate_dirs)
		for _, dir_snap in pairs(frozen_before) do
			for claimed_name, _ in pairs(claimed_files) do
				dir_snap[claimed_name] = true
			end
		end

		local max_by_dir, extra_by_dir = summarize_before_by_dir(spec.candidate_dirs, frozen_before)
		local entry: DraftEntry<P> = {
			pane = spec.pane,
			state = "Spawning_WaitingComposer",
			card = spec.card,
			agent_cwd = spec.agent_cwd,
			candidate_dirs = spec.candidate_dirs,
			before_by_dir = frozen_before,
			before_max_iso_by_dir = max_by_dir,
			before_extra_by_dir = extra_by_dir,
			excluded_session_ids = nil,
			prompt = draft.format_paste_payload(spec.prompt),
			worktree_branch = spec.worktree_branch or spec.card.worktree_branch,
			created_at_ms = host.now_ms(),
			paste_attempts = 0,
			agent_session_id = nil,
			agent_session_path = nil,
			title_probe_inflight = false,
		}
		entries_by_pane[spec.pane] = entry
		if spec.defer_paste == true then
			if entry.prompt == "" then
				entry.state = "Composing_Ready"
			else
				schedule_paste_poll(spec.pane, entry)
			end
		elseif not try_paste_draft(spec.pane, cx) then
			schedule_paste_poll(spec.pane, entry)
		end
		sync_persisted_drafts()
	end

	function manager:restore_draft(
		rec: PersistedDraftRecord,
		proj: P,
		opts: RestoreDraftOpts,
		cx: C?
	): boolean
		if entries_by_pane[rec.pane] ~= nil then
			return true
		end
		if is_timestamp_expired(rec.created_at_ms) then
			return false
		end

		local card: CardTarget<P> = {
			proj = proj,
			id_key = rec.id_key,
			task_id = rec.task_id,
			worktree_branch = rec.worktree_branch,
		}

		if rec.state == "Linked_Untitled" then
			local sid = rec.agent_session_id
			local spath = rec.agent_session_path
			if not sid or sid == "" or not spath or spath == "" then
				return false
			end
			if not opts.pane_alive or opts.agent_state == "exited" then
				-- 窗格已关闭/退出时仍尝试一次性补全首行标题，不再常驻内存或 KV。
				probe_detached_final_title(card, sid, spath, rec.worktree_branch, cx)
				return false
			end

			local entry: DraftEntry<P> = {
				pane = rec.pane,
				state = "Linked_Untitled",
				card = card,
				agent_cwd = rec.agent_cwd,
				candidate_dirs = rec.candidate_dirs,
				before_by_dir = {},
				before_max_iso_by_dir = rec.before_max_iso_by_dir,
				before_extra_by_dir = rec.before_extra_by_dir,
				excluded_session_ids = nil,
				prompt = "",
				worktree_branch = rec.worktree_branch,
				created_at_ms = rec.created_at_ms,
				paste_attempts = 0,
				agent_session_id = sid,
				agent_session_path = spath,
				linked_by_pane_inspect = rec.linked_by_pane_inspect,
				title_probe_inflight = false,
			}
			entries_by_pane[rec.pane] = entry
			if not try_resolve_pending_title(rec.pane, cx) and entries_by_pane[rec.pane] == entry then
				schedule_untitled_fallback_timer(entry)
			end
			sync_persisted_drafts()
			return true
		end

		-- SM05 不变量：窗格已关闭或进程已退出时零副作用中止，严禁恢复孤儿轮询。
		if not opts.pane_alive or opts.agent_state == "exited" then
			return false
		end

		local reconstructed_before: { [string]: { [string]: boolean } } = {}
		for _, sdir in ipairs(rec.candidate_dirs) do
			local dir_snap = draft.reconstruct_before_files(
				sdir,
				rec.before_max_iso_by_dir[sdir],
				if rec.before_extra_by_dir then rec.before_extra_by_dir[sdir] else nil,
				opts.already_linked_sids,
				host.fs_list,
				session_port.parse_session_id_from_filename
			)
			for claimed_name, _ in pairs(claimed_files) do
				dir_snap[claimed_name] = true
			end
			reconstructed_before[sdir] = dir_snap
		end

		local entry: DraftEntry<P> = {
			pane = rec.pane,
			state = "Composing_Ready",
			card = card,
			agent_cwd = rec.agent_cwd,
			candidate_dirs = rec.candidate_dirs,
			before_by_dir = reconstructed_before,
			before_max_iso_by_dir = rec.before_max_iso_by_dir,
			before_extra_by_dir = rec.before_extra_by_dir,
			excluded_session_ids = opts.already_linked_sids,
			prompt = rec.prompt,
			worktree_branch = rec.worktree_branch,
			created_at_ms = rec.created_at_ms,
			paste_attempts = 0,
			agent_session_id = nil,
			agent_session_path = nil,
			title_probe_inflight = false,
		}
		entries_by_pane[rec.pane] = entry

		if rec.state == "Discovering" or opts.agent_state == "working" then
			local found = find_new_session_across_dirs(entry)
			if found ~= nil then
				handle_discovered_session(entry, found, cx, false)
			else
				start_agent_session_discovery(entry)
				if host.probe_pane_session ~= nil and cx ~= nil and entries_by_pane[entry.pane] == entry and entry.state == "Discovering" then
					host.probe_pane_session(entry.pane, cx)
				end
			end
		elseif rec.state == "Spawning_WaitingComposer" or rec.state == "Spawning_Pasting" then
			if entry.prompt ~= "" then
				entry.state = "Spawning_WaitingComposer"
				schedule_paste_poll(rec.pane, entry)
			end
		end
		sync_persisted_drafts()
		return true
	end

	function manager:flush_persisted_drafts()
		sync_persisted_drafts(true)
	end

	function manager:observe_pane_session_file(pane: number, session_file: string)
		record_pane_file_owner(pane, session_file)
	end

	function manager:on_pane_session_file(pane: number, session_file: string, cx: C?): boolean
		if type(session_file) ~= "string" or session_file == "" then
			return false
		end
		record_pane_file_owner(pane, session_file)
		local entry = entries_by_pane[pane]
		if not entry then
			return false
		end
		if entry.state == "Linked_Untitled" then
			if entry.agent_session_path == session_file then
				try_resolve_pending_title(pane, cx)
				return false
			end
			-- 若先前是目录盲扫猜中的未定稿链接，而宿主此刻精确上报了该 pane 的真实会话文件，则原地受控纠偏迁移。
			if entry.linked_by_pane_inspect == true then
				return false
			end
			local corr_filename = extract_basename(session_file)
			if claimed_files[corr_filename] == true or is_file_in_before_snapshot(entry, corr_filename) then
				return false
			end
			local corr_sid = session_port.parse_session_id_from_filename(corr_filename)
			local corr_title, corr_header_sid =
				session_port.read_session_header(session_file, host.fs_read, host.json_decode)
			local resolved_corr_sid = if corr_sid and corr_sid ~= "" then corr_sid else corr_header_sid
			if not resolved_corr_sid or resolved_corr_sid == "" then
				return false
			end
			if entry.agent_session_id and resolved_corr_sid:lower() == entry.agent_session_id:lower() then
				return false
			end
			if entry.excluded_session_ids and entry.excluded_session_ids[resolved_corr_sid:lower()] == true then
				return false
			end
			handle_corrected_session(entry, {
				session_id = resolved_corr_sid,
				title = corr_title,
				path = session_file,
				filename = corr_filename,
			}, cx)
			return true
		end
		if entry.state ~= "Discovering" then
			return false
		end
		local filename = extract_basename(session_file)
		if claimed_files[filename] == true or is_file_in_before_snapshot(entry, filename) then
			return false
		end
		local sid = session_port.parse_session_id_from_filename(filename)
		local title, header_sid = session_port.read_session_header(session_file, host.fs_read, host.json_decode)
		local resolved_sid = if sid and sid ~= "" then sid else header_sid
		if not resolved_sid or resolved_sid == "" then
			return false
		end
		if entry.excluded_session_ids and entry.excluded_session_ids[resolved_sid:lower()] == true then
			return false
		end
		handle_discovered_session(entry, {
			session_id = resolved_sid,
			title = title,
			path = session_file,
			filename = filename,
		}, cx, true)
		return true
	end

	function manager:on_agent_state(ev: { pane: number, old: string?, new: string }, cx: C?)
		local function apply_agent_state()
			local entry = entries_by_pane[ev.pane]
			if not entry then
				return
			end
			if entry.state == "Linked_Untitled" then
				if ev.new == "idle" or ev.new == "waiting_input" then
					try_resolve_pending_title(ev.pane, cx)
				elseif ev.new == "exited" then
					local card = entry.card
					local sid = entry.agent_session_id
					local spath = entry.agent_session_path
					local branch = entry.worktree_branch
					entries_by_pane[ev.pane] = nil
					sync_persisted_drafts()
					probe_detached_final_title(card, sid, spath, branch, cx)
				end
				return
			end
			if is_expired(entry) then
				entry.state = "Aborted"
				entries_by_pane[ev.pane] = nil
				return
			end
			if ev.new == "exited" then
				entry.state = "Aborted"
				entries_by_pane[ev.pane] = nil
				return
			end
			if ev.new == "idle" or ev.new == "waiting_input" then
				-- 核心不变量 10：此处严禁重拍 `before_by_dir`！
				if entry.state == "Spawning_WaitingComposer" then
					try_paste_draft(ev.pane, cx)
				end
				return
			end
			if ev.new == "working" then
				start_agent_session_discovery(entry)
				if host.probe_pane_session ~= nil and cx ~= nil and entries_by_pane[entry.pane] == entry and entry.state == "Discovering" then
					host.probe_pane_session(entry.pane, cx)
				end
			end
		end
		apply_agent_state()
		sync_persisted_drafts()
	end

	function manager:on_title(ev: { pane: number, title: string }, cx: C?)
		try_resolve_pending_title(ev.pane, cx)
	end

	function manager:on_agent_finished(ev: { pane: number, result: string }, cx: C?)
		local entry = entries_by_pane[ev.pane]
		if not entry then
			return
		end
		if ev.result == "exited" or ev.result == "closed" then
			if entry.state == "Linked_Untitled" then
				local card = entry.card
				local sid = entry.agent_session_id
				local spath = entry.agent_session_path
				local branch = entry.worktree_branch
				entries_by_pane[ev.pane] = nil
				sync_persisted_drafts()
				probe_detached_final_title(card, sid, spath, branch, cx)
				return
			end
			entry.state = "Aborted"
			entries_by_pane[ev.pane] = nil
			sync_persisted_drafts()
			return
		end
		try_resolve_pending_title(ev.pane, cx)
	end

	function manager:on_pane_closed(pane: number)
		local entry = entries_by_pane[pane]
		if entry then
			entry.state = "Aborted"
		end
		entries_by_pane[pane] = nil
		sync_persisted_drafts()
	end

	return manager
end

return draft
