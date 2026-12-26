--!strict
-- Layer 4 (COLA adapter): 窗口生命周期编排器（`lib/adapter/orchestrator.luau`）。
-- 负责项目注册、定时 `scanner`（SM04）、标题自愈（SM05）、
-- Worktree 合入重载恢复（SM06）及窗口事件分发（SM07）；运行期 Infra 端口装配位于 `lib/bootstrap.luau`。

local cmd_auto_start = require("../app/cmd_auto_start")
local cmd_ports = require("../app/cmd_ports")
local cmd_worktree_merge = require("../app/cmd_worktree_merge")
local config = require("../domain/config")
local const = require("../domain/const")
local draft = require("../app/draft")
local board_bridge = require("./board_bridge")
local path_util = require("../domain/path_util")
local scanner = require("../app/scanner")
local source_sync = require("../app/source_sync")
local state = require("../domain/state")
local status = require("../domain/status")
local sync_client = require("./sync_client")
local text = require("../domain/text")
local worktree_index = require("../domain/worktree_index")

local orchestrator = {}

export type HealUntitledLinksDeps = {
	fs_list: ((string) -> { string })?,
	fs_read: ((string, number?) -> string)?,
	process_run: cmd_ports.ProcessRunFn?,
	json_decode: ((string) -> any)?,
	now_ms: (() -> number)?,
	timer: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?,
	mutate_card: ((
		proj: state.ProjectState,
		id_key: string,
		patch: source_sync.CardMutationPatch,
		cx: WindowCx?
	) -> (boolean, string?))?,
}

export type PendingMergeSweepDeps = {
	kv_get: ((string) -> any)?,
	kv_set: ((string, any) -> ())?,
	process_run: cmd_ports.WtProcessRunner<WindowCx>?,
	timer: cmd_ports.WtTimerFn<WindowCx>?,
	now_ms: (() -> number)?,
	fs_exists: ((string) -> boolean)?,
}

export type PendingDraftSweepDeps = {
	kv_get: ((string) -> any)?,
	kv_set: ((string, any) -> ())?,
	fs_exists: ((string) -> boolean)?,
	draft_manager: draft.DraftManager<state.ProjectState, WindowCx>?,
}

local function refresh_chrome()
	cmd_ports.host().refresh_chrome()
end

local function default_timer(ms: number, fn: (cx: WindowCx?) -> ())
	local t: any = tern
	t.timer(ms, fn)
end

local function toast_safe(cx: WindowCx?, level: ToastLevel, title: string, body: string)
	if cx ~= nil then
		pcall(function()
			cx:toast(level, title, body)
		end)
	end
end

-- ============================================================================
-- Draft Manager（SM05）适配与构造
-- ============================================================================

local function find_sendable_editor(node: any): any?
	if type(node) ~= "table" then
		return nil
	end
	if node.k == "editor" and type(node.p) == "table" and node.p.sendable == true then
		return node
	end
	local children = node.c
	if type(children) == "table" then
		for _, child in ipairs(children) do
			local found = find_sendable_editor(child)
			if found ~= nil then
				return found
			end
		end
	end
	return nil
end

function orchestrator.inspect_omp_composer_surface(tree: any): (boolean, boolean)
	if type(tree) ~= "table" then
		return false, false
	end
	local surf = tree.surface
	if type(surf) ~= "table" or surf.role ~= "omp.session" then
		return false, false
	end
	local ed = find_sendable_editor(tree.dock) or find_sendable_editor(tree.main)
	if not ed or type(ed.p) ~= "table" then
		return false, false
	end
	return true, (type(ed.p.text) == "string" and ed.p.text ~= "")
end

-- 优先以 `root = "dock"` 读取 omp 输入区，避免 `main` 节点超预算导致 `dock` 被裁剪。
function orchestrator.is_omp_pane_ready(pane_id: number, cx: WindowCx?): (boolean, boolean?)
	if not cx then
		return false, false
	end
	local ok_d, dock_tree = pcall(function()
		return cx.session:surface(pane_id, { root = "dock", nodes = 250, depth = 16, max_chars = 64 })
	end)
	if ok_d and type(dock_tree) == "table" and ((dock_tree :: any).main ~= nil or (dock_tree :: any).dock ~= nil) then
		return orchestrator.inspect_omp_composer_surface(dock_tree)
	end
	local ok_s, tree = pcall(function()
		return cx.session:surface(pane_id, { nodes = 500, depth = 16, max_chars = 64 })
	end)
	if not ok_s then
		return false, false
	end
	return orchestrator.inspect_omp_composer_surface(tree)
end

-- 构造 `tern send paste` 参数列表，显式插入 `--` 选项终止符以安全传递 `-`/`--` 开头正文。
function orchestrator.build_paste_argv(tern_bin: string, pane_id: number, prompt_text: string): { string }
	local pane_str = text.format_integer_id(pane_id)
	local payload = draft.format_paste_payload(prompt_text)
	return { tern_bin, "send", pane_str, "paste", "--", payload }
end

local function paste_prompt_to_pane(
	pane_id: number,
	prompt_text: string,
	_cx: WindowCx?,
	cb: (ok: boolean, next_cx: WindowCx?) -> ()
)
	local host = cmd_ports.host()
	local sys = cmd_ports.system()
	local tern_bin = sys.resolve_executable("tern", host.cached_shell_path(), tern.fs.exists, host.cached_home()) or "tern"
	local env = sys.build_exec_env(host.cached_shell_path(), host.cached_home())
	local argv = sys.wrap_exec_argv(orchestrator.build_paste_argv(tern_bin, pane_id, prompt_text))
	local ok_spawn = pcall(
		tern.process.run,
		argv,
		{ env = env, timeout_ms = 5000 },
		function(res: ProcessResult, next_cx: WindowCx?)
			cb(res.status == 0, next_cx)
		end
	)
	if not ok_spawn then
		cb(false, _cx)
	end
end

local function wall_clock_ms(): number
	return os.time() * 1000
end

local function create_draft_manager(): draft.DraftManager<state.ProjectState, WindowCx>
	return draft.new_manager({
		host = {
			fs_list = tern.fs.list,
			fs_read = tern.fs.read,
			process_run = tern.process.run :: any,
			json_decode = tern.json.decode,
			now_ms = wall_clock_ms,
			timer = default_timer,
			paste_to_pane = paste_prompt_to_pane,
			is_pane_ready = orchestrator.is_omp_pane_ready,
			probe_pane_session = function(pane_id: number, probe_cx: WindowCx?)
				if probe_cx ~= nil then
					cmd_ports.agent().probe_draft_pane_session(probe_cx, pane_id)
				end
			end,
		},
		on_agent_session_linked = function(
			card: draft.CardTarget<state.ProjectState>,
			agent_session_id: string,
			title: string?,
			pane: number,
			link_cx: WindowCx?,
			worktree_branch: string?
		)
			local card_entry = card.proj.src_map[card.id_key]
			local owner_id = if card_entry and card_entry.id then card_entry.id else card.id_key:upper()
			cmd_ports.host().bind_agent_pane_and_sync(link_cx, agent_session_id, pane, owner_id)
			sync_client.mutate_card(card.proj, card.id_key, {
				session_link_upsert = {
					session_id = agent_session_id,
					title = title,
					worktree_branch = worktree_branch or card.worktree_branch,
				},
			}, link_cx, function(ok_m, m_err, done_cx)
				if not ok_m and m_err then
					toast_safe(done_cx or link_cx, "error", "看板同步出错", m_err)
				end
			end)
		end,
		on_agent_session_corrected = function(
			card: draft.CardTarget<state.ProjectState>,
			old_session_id: string,
			new_session_id: string,
			title: string?,
			pane: number,
			corr_cx: WindowCx?,
			_worktree_branch: string?
		)
			local host = cmd_ports.host()
			local old_key = text.normalize_session_id(old_session_id)
			if old_key and host.panes.live_panes[old_key] == pane then
				host.panes.live_panes[old_key] = nil
			end
			local card_entry = card.proj.src_map[card.id_key]
			local owner_id = if card_entry and card_entry.id then card_entry.id else card.id_key:upper()
			host.bind_agent_pane_and_sync(corr_cx, new_session_id, pane, owner_id)
			sync_client.mutate_card(card.proj, card.id_key, {
				session_link_replace = {
					old_session_id = old_session_id,
					new_session_id = new_session_id,
					title = title,
					overwrite_title = true,
				},
			}, corr_cx, function(ok_m, m_err, done_cx)
				if not ok_m and m_err then
					toast_safe(done_cx or corr_cx, "error", "看板同步出错", m_err)
				end
			end)
		end,
		on_title_updated = function(
			card: draft.CardTarget<state.ProjectState>,
			agent_session_id: string,
			title: string,
			title_cx: WindowCx?,
			worktree_branch: string?
		)
			sync_client.mutate_card(card.proj, card.id_key, {
				session_link_upsert = {
					session_id = agent_session_id,
					title = title,
					worktree_branch = worktree_branch or card.worktree_branch,
				},
			}, title_cx, nil)
		end,
		on_poll_timeout = function(
			card: draft.CardTarget<state.ProjectState>,
			_pane: number,
			candidate_dir: string?,
			timeout_cx: WindowCx?
		)
			tern.log.warn("tern-mdboard: timed out waiting for omp Agent Session file in " .. tostring(candidate_dir or ""))
			sync_client.mutate_card(card.proj, card.id_key, { append_missing_note = true }, timeout_cx, nil)
		end,
		serialize_card_project = function(proj: state.ProjectState): (string, string)
			return proj.cfg.pid, proj.cfg.root
		end,
		on_persisted_drafts_changed = function(records: { [string]: draft.PersistedDraftRecord }?)
			cmd_ports.fs().kv_set(const.KV_PENDING_DRAFTS, records)
		end,
	})
end

local draft_manager: draft.DraftManager<state.ProjectState, WindowCx>? = nil
local pending_drafts_reconciled = false

local function get_draft_manager(): draft.DraftManager<state.ProjectState, WindowCx>
	if draft_manager == nil then
		draft_manager = create_draft_manager()
	end
	return draft_manager :: draft.DraftManager<state.ProjectState, WindowCx>
end

-- ============================================================================
-- 项目注册表与活跃项目解析
-- ============================================================================

local last_saved_roots_sig: string? = nil

-- 仅当已注册项目根集合发生变化时才落盘 `projects.json`，避免在每次聚焦事件中做冗余同步写盘。
local function save_known_project_roots()
	local roots: { string } = {}
	for root, _ in pairs(state.projects_by_root) do
		table.insert(roots, root)
	end
	table.sort(roots)
	local sig = table.concat(roots, "\0")
	if sig == last_saved_roots_sig then
		return
	end
	last_saved_roots_sig = sig
	local fs_port = cmd_ports.fs()
	local encoded = tern.json.encode(tern.json.array(roots), true)
	local ok_w, err_w = fs_port.write_text(fs_port.projects_registry_path(), encoded)
	if not ok_w and tern and tern.log and tern.log.warn then
		tern.log.warn("tern-mdboard: failed to save projects.json: " .. tostring(err_w))
	end
end

local WT_INSPECT_MISS_TTL_MS = 5000
local wt_inspect_miss_until_ms: { [string]: number } = {}

local function safe_now_ms(): number
	local ok_h, host = pcall(cmd_ports.host)
	if ok_h and host ~= nil and host.now_ms ~= nil then
		local ok_n, now = pcall(host.now_ms)
		if ok_n and type(now) == "number" then
			return now
		end
	end
	if tern and tern.now then
		local ok_n, now = pcall(tern.now)
		if ok_n and type(now) == "number" then
			return now
		end
	end
	return 0
end

local function refresh_project_worktrees(cfg: config.BoardConfig)
	local ok_w, wt_port = pcall(cmd_ports.worktree)
	if not ok_w or wt_port == nil or wt_port.list_repo_worktrees == nil then
		return
	end
	local fs_list_fn = if tern and tern.fs then tern.fs.list else nil
	local fs_read_fn = if tern and tern.fs then tern.fs.read else nil
	local fs_exists_fn = if tern and tern.fs then tern.fs.exists else nil
	if fs_list_fn == nil or fs_read_fn == nil then
		return
	end
	local bases: { string } = {}
	local seen_base: { [string]: boolean } = {}
	local function add_base(raw: string?)
		if type(raw) ~= "string" or raw == "" then
			return
		end
		local norm = path_util.normalize(raw)
		if norm == "" or norm == "." or path_util.is_root(norm) then
			return
		end
		local key = path_util.canonical_compare_key(path_util.strip_macos_private_prefix(norm))
		if not seen_base[key] then
			seen_base[key] = true
			table.insert(bases, norm)
		end
	end
	add_base(cfg.root)
	add_base(cfg.agent_cwd)
	for _, target in pairs(cfg.tag_sessions or {}) do
		if type(target) == "table" then
			add_base(target.cwd)
		end
	end
	local refreshed_main: { [string]: boolean } = {}
	for _, base in ipairs(bases) do
		local ok_l, entries = pcall(wt_port.list_repo_worktrees, base, fs_list_fn, fs_read_fn, fs_exists_fn)
		if ok_l and type(entries) == "table" then
			local main_root = if #entries > 0 then entries[1].main_root else base
			local main_key = path_util.canonical_compare_key(path_util.strip_macos_private_prefix(main_root))
			if not refreshed_main[main_key] then
				refreshed_main[main_key] = true
				worktree_index.replace_for_main(state.worktree_index, main_root, entries)
			end
		end
	end
end

-- 按需懒探测未知本地 `cwd` 是否为某个已注册项目的 linked worktree（带 5s 负缓存，避免在聚焦/状态事件中反复读盘）。
local function ensure_worktree_for_cwd(raw_cwd: string?): boolean
	if type(raw_cwd) ~= "string" or raw_cwd == "" then
		return false
	end
	if #status.match_projects_for_agent_cwd(raw_cwd, state.projects_by_pid, state.worktree_index) > 0 then
		return false
	end
	local norm = path_util.normalize(text.trim(raw_cwd))
	if norm == "" or norm == "." or path_util.is_root(norm) then
		return false
	end
	local key = path_util.canonical_compare_key(path_util.strip_macos_private_prefix(norm))
	local now = safe_now_ms()
	local miss_until = wt_inspect_miss_until_ms[key]
	if miss_until ~= nil and now < miss_until then
		return false
	end
	local ok_w, wt_port = pcall(cmd_ports.worktree)
	if not ok_w or wt_port == nil or wt_port.inspect_cwd == nil then
		return false
	end
	local fs_exists_fn = if tern and tern.fs then tern.fs.exists else nil
	local fs_read_fn = if tern and tern.fs then tern.fs.read else nil
	if fs_exists_fn == nil or fs_read_fn == nil then
		return false
	end
	local ok_i, entry = pcall(wt_port.inspect_cwd, norm, fs_exists_fn, fs_read_fn)
	if ok_i and entry ~= nil then
		wt_inspect_miss_until_ms[key] = nil
		worktree_index.upsert(state.worktree_index, entry)
		return true
	end
	wt_inspect_miss_until_ms[key] = now + WT_INSPECT_MISS_TTL_MS
	return false
end

-- 核心不变量 1：仅当 `<root>/.tern/mdboard.json` 直接存在时才注册或刷新项目。
function orchestrator.register_or_refresh_project(
	root: string,
	skip_save_roots: boolean?,
	opt_cx: WindowCx?
): (state.ProjectState?, string?)
	local fs_port = cmd_ports.fs()
	local norm_root = path_util.normalize(root)
	if not fs_port.has_config_in_cwd(norm_root, tern.fs.exists) then
		return nil, "No .tern/mdboard.json in " .. norm_root
	end
	local cfg, err = config.load_config(norm_root, cmd_ports.host().cached_home(), tern.fs.read, tern.json.decode)
	if not cfg then
		return nil, err
	end

	local host_active = sync_client.is_host_engine_active(opt_cx)
	local existing = state.projects_by_pid[cfg.pid]
	if existing then
		local changed = not config.configs_equal(existing.cfg, cfg)
		existing.cfg = cfg
		if changed then
			state.bump_epoch(existing)
			if host_active and opt_cx ~= nil then
				sync_client.register_project(norm_root, opt_cx, nil)
			end
		end
		state.register_project(existing)
		refresh_project_worktrees(cfg)
		if not skip_save_roots then
			save_known_project_roots()
		end
		return existing, nil
	end

	local proj = state.new_project_state(cfg, nil)
	state.register_project(proj)
	refresh_project_worktrees(cfg)
	if not skip_save_roots then
		save_known_project_roots()
	end
	if host_active and not skip_save_roots and opt_cx ~= nil then
		sync_client.register_project(norm_root, opt_cx, nil)
	end
	return proj, nil
end

local function lookup_board_pane_project(pane: status.PaneLike): state.ProjectState?
	local pane_pids = cmd_ports.host().read_board_pane_pids()
	local board_proj = status.resolve_board_pane_project(pane, state.projects_by_pid, pane_pids)
	if board_proj then
		local refreshed, _ = orchestrator.register_or_refresh_project(board_proj.cfg.root)
		return refreshed or board_proj
	end
	local sel = cmd_ports.host().read_board_selection_for_pane(pane.pane)
	local fallback_root = if sel then sel.root else nil
	if fallback_root and cmd_ports.fs().has_config_in_cwd(fallback_root, tern.fs.exists) then
		local reg, _ = orchestrator.register_or_refresh_project(fallback_root)
		if reg then
			return reg
		end
	end
	return nil
end

local function lookup_pane_project(pane: status.PaneLike): state.ProjectState?
	if status.is_board_pane(pane) then
		local board_proj = lookup_board_pane_project(pane)
		if board_proj then
			return board_proj
		end
	end
	local pane_pids = cmd_ports.host().read_board_pane_pids()
	local existing = status.resolve_project_for_pane(pane, state.projects_by_pid, pane_pids)
	if existing then
		local refreshed, _ = orchestrator.register_or_refresh_project(existing.cfg.root)
		return refreshed or existing
	end
	-- 核心不变量 1：仅检查 `<pane.cwd>/.tern/mdboard.json`
	local fs_port = cmd_ports.fs()
	if pane.cwd and pane.cwd ~= "" and fs_port.has_config_in_cwd(pane.cwd, tern.fs.exists) then
		local reg, _ = orchestrator.register_or_refresh_project(pane.cwd)
		return reg
	end
	return nil
end

local function lookup_tab_cwd_project(cwd: string): state.ProjectState?
	local norm = path_util.normalize(cwd)
	if cmd_ports.fs().has_config_in_cwd(norm, tern.fs.exists) then
		local reg, _ = orchestrator.register_or_refresh_project(norm)
		return reg
	end
	return state.projects_by_root[norm]
end

function orchestrator.resolve_active_project(cx: WindowCx): state.ProjectState?
	local focused_pane, panes, tabs = cmd_ports.host().get_focused_context(cx)
	return status.resolve_active_project_context(
		focused_pane :: any,
		panes :: any,
		tabs :: any,
		lookup_pane_project,
		lookup_tab_cwd_project
	)
end

local HEAL_MUTATIONS_PER_SLICE = 5

type TitleHealUpdate = {
	id_key: string,
	session_id: string,
	title: string,
	worktree_branch: string?,
}

local function heal_default_timer(ms: number, fn: (cx: WindowCx?) -> ())
	tern.timer(ms, fn)
end

local function apply_title_heal_updates_sliced(
	proj: state.ProjectState,
	updates: { TitleHealUpdate },
	initial_cx: WindowCx?,
	mutate_fn: (state.ProjectState, string, source_sync.CardMutationPatch, WindowCx?) -> (boolean, string?),
	now_fn: () -> number,
	timer_fn: (ms: number, fn: (cx: WindowCx?) -> ()) -> ()
)
	local next_idx = 1
	local function apply_slice(slice_cx: WindowCx?)
		local slice_start = now_fn()
		local applied = 0
		while next_idx <= #updates do
			local u = updates[next_idx]
			next_idx += 1
			mutate_fn(proj, u.id_key, {
				session_link_upsert = {
					session_id = u.session_id,
					title = u.title,
					worktree_branch = u.worktree_branch,
					only_if_existing_untitled = true,
				},
			}, slice_cx)
			applied += 1
			if
				next_idx <= #updates
				and (applied >= HEAL_MUTATIONS_PER_SLICE or (now_fn() - slice_start) >= const.SLICE_MS)
			then
				timer_fn(const.YIELD_MS, apply_slice)
				return
			end
		end
	end
	apply_slice(initial_cx)
end

function orchestrator.heal_untitled_links_for_project(
	proj: state.ProjectState,
	cx: WindowCx?,
	custom_deps: HealUntitledLinksDeps?
)
	local fs_list_fn = if custom_deps and custom_deps.fs_list then custom_deps.fs_list else tern.fs.list
	local fs_read_fn = if custom_deps and custom_deps.fs_read then custom_deps.fs_read else tern.fs.read
	local proc_run: cmd_ports.ProcessRunFn? = if custom_deps and custom_deps.process_run ~= nil
		then custom_deps.process_run
		else (tern.process.run :: any)
	local json_decode_fn = if custom_deps and custom_deps.json_decode then custom_deps.json_decode else tern.json.decode
	local now_fn = if custom_deps and custom_deps.now_ms then custom_deps.now_ms else tern.now
	local timer_fn = if custom_deps and custom_deps.timer then custom_deps.timer else heal_default_timer
	local mutate_fn = if custom_deps and custom_deps.mutate_card then custom_deps.mutate_card else source_sync.mutate_card
	local agent_port = cmd_ports.agent()
	local known_wts: { worktree_index.WorktreeEntry } = worktree_index.list_for_base(state.worktree_index, proj.cfg.agent_cwd)
	if custom_deps == nil then
		local ok_w, wt_port = pcall(cmd_ports.worktree)
		if ok_w and wt_port ~= nil and wt_port.list_repo_worktrees ~= nil then
			local fs_exists_fn = if tern and tern.fs then tern.fs.exists else nil
			local ok_l, fresh_wts =
				pcall(wt_port.list_repo_worktrees, proj.cfg.agent_cwd, fs_list_fn, fs_read_fn, fs_exists_fn)
			if ok_l and type(fresh_wts) == "table" and #fresh_wts > 0 then
				worktree_index.replace_for_main(state.worktree_index, fresh_wts[1].main_root, fresh_wts)
				known_wts = fresh_wts
			end
		end
	end

	source_sync.heal_untitled_links_for_project(proj, {
		home = cmd_ports.host().cached_home(),
		fs_list = fs_list_fn,
		fs_read = fs_read_fn,
		process_run = proc_run,
		json_decode = json_decode_fn,
		now_ms = now_fn,
		resolve_jsonl_paths_batch = agent_port.resolve_jsonl_paths_batch :: any,
		known_worktrees = known_wts,
		read_first_line_titles_batch = function(paths_list: { string }, pr: any, fr: any, jd: any, init_cx: any, on_done: any)
			agent_port.read_first_line_titles_batch(
				paths_list,
				pr,
				fr,
				jd,
				init_cx,
				on_done,
				if custom_deps == nil then timer_fn else nil
			)
		end,
		apply_updates = function(updates, heal_cx)
			apply_title_heal_updates_sliced(proj, updates, heal_cx :: WindowCx?, mutate_fn, now_fn, timer_fn)
		end,
		cx = cx,
		use_miss_cooldown = (custom_deps == nil),
	})
end

-- ============================================================================
-- SM04 定时扫描调度与 Host KV 轻轮询
-- ============================================================================

export type BackgroundLoopOpts = {
	timer: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?,
	now_ms: (() -> number)?,
	run_scan: ((proj: state.ProjectState, cx: WindowCx?) -> ())?,
}

local loops_started = false
local periodic_scan_gen = 0
local kv_poll_gen = 0
local periodic_scan_last_ms = 0
local kv_poll_last_ms = 0
local active_loop_opts: BackgroundLoopOpts? = nil
local timer_hook_paused = false
local timer_paused_until_ms = 0
local budget_recovery_scheduled = false
local last_budget_blame_summary: string? = nil
local last_budget_toast_ms = -100000
local phased_load_gen = 0
local pending_phased_load_resume: (((ms: number, fn: (cx: WindowCx?) -> ()) -> ()) -> ())? = nil
local revalidate_gen = 0
local revalidate_scheduled = false
local revalidate_pending = false
local revalidate_pending_cx: WindowCx? = nil
local revalidate_trigger_proj: string? = nil

type WorkingSessionRetryState = {
	attempts: number,
	final_attempt: boolean,
}
local working_session_retries: { [number]: WorkingSessionRetryState } = {}

local function clear_working_session_retry(pane_id: number)
	working_session_retries[pane_id] = nil
end

local function mark_working_session_retry_final(pane_id: number)
	local entry = working_session_retries[pane_id]
	if entry ~= nil then
		entry.final_attempt = true
	end
end

-- 仅作废在途 1ms 定时器（如 `on_budget` paused 冷却），保留 `revalidate_pending` 与上下文待恢复后自动补跑。
local function cancel_inflight_revalidate_timer()
	revalidate_gen += 1
	revalidate_scheduled = false
end

local function reset_revalidate_schedule()
	revalidate_gen += 1
	revalidate_scheduled = false
	revalidate_pending = false
	revalidate_pending_cx = nil
	revalidate_trigger_proj = nil
	table.clear(working_session_retries)
end

local function current_loop_now_ms(): number
	if active_loop_opts and active_loop_opts.now_ms then
		return active_loop_opts.now_ms()
	end
	return tern.now()
end

local function log_warn_safe(msg: string)
	if tern and tern.log and tern.log.warn then
		tern.log.warn(msg)
	end
end

local function format_blame_user_summary(blame: state.ActiveTimerOp?): string?
	if blame == nil then
		return nil
	end
	local proj_part = if blame.project_name and blame.project_name ~= "" then blame.project_name else "全局"
	if blame.detail and blame.detail ~= "" then
		return string.format("%s · %s (%s)", proj_part, blame.op, blame.detail)
	end
	return string.format("%s · %s", proj_part, blame.op)
end

local function run_timed_op<T...>(
	op: string,
	project_name: string?,
	project_pid: string?,
	detail: string?,
	fn: () -> T...
): T...
	local prev = state.begin_timer_op(op, project_name, project_pid, detail, current_loop_now_ms())
	local results = table.pack(fn())
	local elapsed_ms, done_op = state.end_timer_op(prev, current_loop_now_ms())
	if elapsed_ms >= const.SLOW_TIMER_WARN_MS then
		log_warn_safe(string.format(
			"tern-mdboard: slow timer slice (%.1fms): %s",
			elapsed_ms,
			state.format_timer_op(done_op, nil)
		))
	end
	return table.unpack(results, 1, results.n)
end

local function is_timer_hook_paused(): boolean
	if not timer_hook_paused then
		return false
	end
	if timer_paused_until_ms > 0 and current_loop_now_ms() >= timer_paused_until_ms then
		timer_hook_paused = false
		timer_paused_until_ms = 0
		return false
	end
	return true
end

local function schedule_revalidate_panes(timer_override: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?)
	if not revalidate_pending then
		return
	end
	local timer_fn = timer_override
		or (if active_loop_opts and active_loop_opts.timer
			then active_loop_opts.timer
			elseif tern and tern.timer then tern.timer
			else nil)
	if timer_fn ~= nil then
		-- 宿主 timer hook 暂停冷却期间仅保留 `revalidate_pending`，待恢复后由 `on_budget(resumed)` / recovery 自动补排
		if is_timer_hook_paused() or revalidate_scheduled then
			return
		end
		revalidate_scheduled = true
		revalidate_gen += 1
		local my_gen = revalidate_gen
		timer_fn(1, function(next_cx: WindowCx?)
			if my_gen ~= revalidate_gen then
				return
			end
			revalidate_scheduled = false
			local target_cx = next_cx or revalidate_pending_cx
			local trigger_detail = revalidate_trigger_proj
			-- 保持 `revalidate_pending = true` 直到复验正常返回；若中途被宿主 50ms 强杀，现场保留供恢复后自动补跑。
			revalidate_pending_cx = target_cx
			revalidate_trigger_proj = trigger_detail
			run_timed_op("revalidate_panes", nil, nil, trigger_detail, function()
				cmd_ports.agent().revalidate_linked_agent_panes(target_cx)
			end)
			if my_gen == revalidate_gen then
				revalidate_pending = false
				revalidate_pending_cx = nil
				revalidate_trigger_proj = nil
			end
		end)
		return
	end
	local target_cx = revalidate_pending_cx
	cmd_ports.agent().revalidate_linked_agent_panes(target_cx)
	revalidate_pending = false
	revalidate_pending_cx = nil
	revalidate_trigger_proj = nil
end

function orchestrator.run_project_scan(
	proj: state.ProjectState,
	cx: WindowCx?,
	on_done: scanner.ScanDoneCallback?
)
	if sync_client.is_host_engine_active(cx) then
		state.set_scanner_state(proj, "Walking")
		refresh_chrome()
		sync_client.sync_now(proj, cx, function(res: source_sync.ScanCommitResult, done_cx: WindowCx?)
			refresh_chrome()
			if on_done then
				on_done(res, done_cx)
			end
		end)
		return
	end
	-- 若 `timer` hook 正被宿主暂停冷却，不要启动会依赖 `tern.timer` 续片的扫描（否则状态栏会卡死在“同步中…”），
	-- 改为登记待补扫请求与回调，待冷却恢复后由后台恢复队列自动执行。
	if is_timer_hook_paused() then
		proj.rescan_requested = true
		proj.rescan_callbacks = proj.rescan_callbacks or {}
		if on_done ~= nil then
			table.insert(proj.rescan_callbacks, on_done)
		end
		if cx ~= nil and on_done ~= nil then
			local remain_ms = math.max(0, timer_paused_until_ms - current_loop_now_ms())
			local remain_sec = math.max(1, math.ceil(remain_ms / 1000))
			local detail = string.format("约 %d 秒后自动完成同步 (%s)", remain_sec, proj.cfg.name)
			if last_budget_blame_summary ~= nil then
				detail ..= "；上次超时: " .. last_budget_blame_summary
			end
			toast_safe(cx, "info", "后台定时器冷却中", detail)
		end
		refresh_chrome()
		return
	end
	run_timed_op("scan:refresh_config", proj.cfg.name, proj.cfg.pid, proj.cfg.root, function()
		orchestrator.register_or_refresh_project(proj.cfg.root)
	end)
	if not config.can_scan(proj.cfg) then
		if on_done then
			on_done({
				src_map = proj.src_map,
				duplicate_keys = proj.duplicate_keys,
				conflicts = {},
				scan_incomplete = false,
				assigned_ids = 0,
				errors = { proj.cfg.scan_paths_error or proj.cfg.config_error or "Missing scan targets" },
			}, cx)
		end
		return
	end
	scanner.run(proj, cx, on_done, function(p, res, done_cx)
		cmd_auto_start.scan_and_enqueue(p, res, done_cx)
		-- 将无标题会话链接自愈推迟到独立时间片，避免紧随全量扫描同帧执行 fs.list + 进程派生触碰 50ms 预算
		default_timer(const.YIELD_MS, function(heal_cx: WindowCx?)
			run_timed_op("heal_untitled_links", p.cfg.name, p.cfg.pid, "source_notes", function()
				orchestrator.heal_untitled_links_for_project(p, heal_cx)
			end)
		end)
	end)
end

local function resolve_loop_timer(timer_override: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?): (ms: number, fn: (cx: WindowCx?) -> ()) -> ()
	if timer_override ~= nil then
		return timer_override
	end
	if active_loop_opts and active_loop_opts.timer then
		return active_loop_opts.timer
	end
	return default_timer
end

local function resolve_loop_now(): () -> number
	if active_loop_opts and active_loop_opts.now_ms then
		return active_loop_opts.now_ms
	end
	return tern.now
end

function orchestrator.pick_next_due_project(
	projects_by_pid: { [string]: state.ProjectState },
	now_ms: number
): state.ProjectState?
	local best_proj: state.ProjectState? = nil
	local best_urgent = false
	local best_last_scan = math.huge
	local best_pid = ""
	for pid, proj in pairs(projects_by_pid) do
		local interval = proj.cfg.scan_interval_ms
		local urgent = proj.rescan_requested == true or #(proj.rescan_callbacks or {}) > 0
		local periodic_due = config.can_scan(proj.cfg)
			and #config.effective_scan_targets(proj.cfg) > 0
			and (now_ms - proj.last_scan_ms) >= interval
		if not state.is_scanning(proj) and (urgent or periodic_due) then
			local better = false
			if best_proj == nil then
				better = true
			elseif urgent ~= best_urgent then
				better = urgent
			elseif proj.last_scan_ms < best_last_scan then
				better = true
			elseif proj.last_scan_ms == best_last_scan and pid < best_pid then
				better = true
			end
			if better then
				best_proj = proj
				best_urgent = urgent
				best_last_scan = proj.last_scan_ms
				best_pid = pid
			end
		end
	end
	return best_proj
end

local function start_periodic_scan_loop(timer_override: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?)
	local schedule = resolve_loop_timer(timer_override)
	local now_fn = resolve_loop_now()
	local run_fn = if active_loop_opts and active_loop_opts.run_scan
		then active_loop_opts.run_scan
		else function(p: state.ProjectState, run_cx: WindowCx?)
			orchestrator.run_project_scan(p, run_cx, nil)
		end
	periodic_scan_gen += 1
	local my_gen = periodic_scan_gen
	periodic_scan_last_ms = now_fn()
	local function tick(cx: WindowCx?)
		if not loops_started or my_gen ~= periodic_scan_gen then
			return
		end
		periodic_scan_last_ms = now_fn()
		-- 先续约下一次周期扫描，防止本次扫描超 50ms 预算被宿主中止时永久杀死定时同步循环
		schedule(const.PERIODIC_TICK_MS, tick)
		local due_proj = orchestrator.pick_next_due_project(state.projects_by_pid, now_fn())
		if due_proj then
			run_timed_op("periodic_scan", due_proj.cfg.name, due_proj.cfg.pid, nil, function()
				run_fn(due_proj, cx)
			end)
		end
	end
	schedule(const.PERIODIC_TICK_MS, tick)
end

local function start_window_kv_poll_loop(timer_override: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?)
	local schedule = resolve_loop_timer(timer_override)
	local now_fn = resolve_loop_now()
	kv_poll_gen += 1
	local my_gen = kv_poll_gen
	kv_poll_last_ms = now_fn()
	local function tick(cx: WindowCx?)
		if not loops_started or my_gen ~= kv_poll_gen then
			return
		end
		kv_poll_last_ms = now_fn()
		schedule(const.WINDOW_SYNC_POLL_MS, tick)
		sync_client.poll_kv_updates(cx)
	end
	schedule(const.WINDOW_SYNC_POLL_MS, tick)
end

local function use_host_kv_poll_only(): boolean
	return active_loop_opts == nil and sync_client.is_host_engine_active(nil)
end

local function revive_background_loops(timer_override: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?)
	if not loops_started then
		return
	end
	if use_host_kv_poll_only() then
		start_window_kv_poll_loop(timer_override)
		return
	end
	start_periodic_scan_loop(timer_override)
end

local function ensure_background_loops_alive(timer_override: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?)
	if not loops_started then
		return
	end
	local now_ms = resolve_loop_now()()
	if use_host_kv_poll_only() then
		if kv_poll_gen == 0 or (now_ms - kv_poll_last_ms) > const.WINDOW_SYNC_POLL_MS * 4 then
			start_window_kv_poll_loop(timer_override)
		end
		return
	end
	if periodic_scan_gen == 0 or (now_ms - periodic_scan_last_ms) > const.PERIODIC_TICK_MS * 3 then
		start_periodic_scan_loop(timer_override)
	end
end

function orchestrator.launch_background_loops(opts: BackgroundLoopOpts?)
	active_loop_opts = opts
	loops_started = true
	if use_host_kv_poll_only() then
		start_window_kv_poll_loop(if opts then opts.timer else nil)
		return
	end
	start_periodic_scan_loop(if opts then opts.timer else nil)
end


export type PhasedLoadOpts = {
	timer: ((ms: number, fn: (cx: WindowCx?) -> ()) -> ())?,
	load_project: ((root: string) -> ())?,
	on_complete: ((cx: WindowCx?) -> ())?,
}

-- 启动时按时间片逐项目加载 `projects.json`（每片至多 1 个项目），
-- 避免多项目配置解析在同一次 `timer` 回调内叠加撞爆 50ms 预算；
-- 若启动在途触发 `on_budget` 暂停丢弃 1ms 续片定时器，由 `pending_phased_load_resume` 接管恢复。
function orchestrator.load_persisted_projects_phased(roots: { string }, opts: PhasedLoadOpts?)
	local schedule = if opts and opts.timer then opts.timer else default_timer
	local load_one = if opts and opts.load_project
		then opts.load_project
		else function(root: string)
			local fs_port = cmd_ports.fs()
			if fs_port.has_config_in_cwd(root, tern.fs.exists) then
				orchestrator.register_or_refresh_project(root, true)
			end
		end
	local on_complete = if opts then opts.on_complete else nil
	local valid_roots: { string } = {}
	for _, r in ipairs(roots) do
		if type(r) == "string" and r ~= "" then
			table.insert(valid_roots, r)
		end
	end

	phased_load_gen += 1
	local my_load_gen = phased_load_gen
	pending_phased_load_resume = nil

	if #valid_roots == 0 then
		if on_complete then
			on_complete(nil)
		end
		return
	end

	local idx = 1
	local step_gen = 0
	local step: (step_cx: WindowCx?) -> ()
	local function schedule_step(sched_fn: (ms: number, fn: (cx: WindowCx?) -> ()) -> ())
		step_gen += 1
		local my_step_gen = step_gen
		sched_fn(1, function(step_cx: WindowCx?)
			if my_load_gen ~= phased_load_gen or my_step_gen ~= step_gen then
				return
			end
			step(step_cx)
		end)
	end

	pending_phased_load_resume = function(recovery_timer: (ms: number, fn: (cx: WindowCx?) -> ()) -> ())
		if my_load_gen ~= phased_load_gen then
			return
		end
		schedule_step(recovery_timer)
	end

	step = function(step_cx: WindowCx?)
		if my_load_gen ~= phased_load_gen then
			return
		end
		if idx <= #valid_roots then
			local root = valid_roots[idx]
			idx += 1
			-- 先续约下一片，确保即使单个大项目加载偶发超时也不中断其余项目加载与后台循环启动
			schedule_step(schedule)
			local proj_label = path_util.basename(root)
			run_timed_op("startup:load_project", proj_label, nil, root, function()
				load_one(root)
			end)
			return
		end
		if my_load_gen == phased_load_gen then
			pending_phased_load_resume = nil
		end
		if not (opts and opts.load_project) then
			save_known_project_roots()
			refresh_chrome()
		end
		if on_complete then
			on_complete(step_cx)
		end
	end
	schedule_step(schedule)
end

local function load_persisted_projects(initial_cx: WindowCx?, on_complete: ((cx: WindowCx?) -> ())?)
	local fs_port = cmd_ports.fs()
	local reg_path = fs_port.projects_registry_path()
	local ok_e, exists = pcall(tern.fs.exists, reg_path)
	if not (ok_e and exists) then
		if on_complete then
			on_complete(initial_cx)
		end
		return
	end
	local raw, _ = fs_port.read_text(reg_path, 65536)
	if not raw then
		if on_complete then
			on_complete(initial_cx)
		end
		return
	end
	local ok_j, roots = pcall(tern.json.decode, raw)
	if not ok_j or type(roots) ~= "table" or #roots == 0 then
		if on_complete then
			on_complete(initial_cx)
		end
		return
	end
	orchestrator.load_persisted_projects_phased(roots, {
		on_complete = on_complete,
	})
end

local function refresh_login_shell_path()
	cmd_ports.system().refresh_login_path(tern.process.run :: any, function(path_env: string)
		cmd_ports.host().set_cached_shell_path(path_env)
	end)
end

-- ============================================================================
-- 窗口生命周期事件处理器（SM04 / SM05 / SM07）
-- ============================================================================

local function refresh_omp_agent_panes_from_cx(cx: WindowCx?, target_pane: number?): boolean
	return cmd_ports.host().refresh_omp_agent_panes(cx, target_pane)
end

local function probe_if_focused_omp_pane(cx: WindowCx, pane_id: number)
	local ok_f, focused = pcall(function()
		return cx.session:focused()
	end)
	if ok_f and focused == pane_id and cmd_ports.host().panes.omp_agent_panes[pane_id] == true then
		cmd_ports.agent().probe_agent_pane_link(cx, pane_id)
	end
end

-- 当本地匹配 omp 窗格首次进入 `working` 且尚无 `pane_session_ids[pane_id]` 时，
-- 安排有界短延迟尾随重探（1s 间隔，最多 15 次），避免因 1s 节流或 `.jsonl` 尚未刷盘而错过整个首轮 working 期间的按钮刷新。
local function schedule_working_session_retry(cx: WindowCx, pane_id: number)
	local host = cmd_ports.host()
	local panes = host.panes
	if panes.omp_agent_panes[pane_id] ~= true or panes.pane_session_ids[pane_id] ~= nil then
		clear_working_session_retry(pane_id)
		return
	end
	local existing = working_session_retries[pane_id]
	if existing ~= nil then
		existing.final_attempt = false
		return
	end
	local info = host.find_pane_info(cx, pane_id)
	if
		info == nil
		or info.kind ~= "agent"
		or status.is_remote_pane(info :: any)
		or #status.match_projects_for_agent_cwd(info.cwd, state.projects_by_pid, state.worktree_index) == 0
	then
		return
	end
	local timer_fn = if active_loop_opts and active_loop_opts.timer
		then active_loop_opts.timer
		else host.timer()
	if timer_fn == nil or is_timer_hook_paused() then
		return
	end

	local entry: WorkingSessionRetryState = {
		attempts = 0,
		final_attempt = false,
	}
	working_session_retries[pane_id] = entry

	local function step(tick_cx: WindowCx?)
		if working_session_retries[pane_id] ~= entry then
			return
		end
		local cur_host = cmd_ports.host()
		local cur_panes = cur_host.panes
		if cur_panes.omp_agent_panes[pane_id] ~= true or cur_panes.pane_session_ids[pane_id] ~= nil then
			clear_working_session_retry(pane_id)
			return
		end
		local target_cx = tick_cx or cx
		local cur_info = cur_host.find_pane_info(target_cx, pane_id)
		if cur_info == nil or cur_info.kind ~= "agent" or status.is_remote_pane(cur_info :: any) then
			clear_working_session_retry(pane_id)
			return
		end

		entry.attempts += 1
		cmd_ports.agent().probe_agent_pane_link(target_cx, pane_id, true)
		if working_session_retries[pane_id] ~= entry then
			return
		end
		if cur_panes.pane_session_ids[pane_id] ~= nil or entry.final_attempt then
			clear_working_session_retry(pane_id)
			return
		end
		if entry.attempts < const.WORKING_SESSION_PROBE_MAX_ATTEMPTS and not is_timer_hook_paused() then
			timer_fn(const.WORKING_SESSION_PROBE_RETRY_MS, step)
		else
			clear_working_session_retry(pane_id)
		end
	end

	timer_fn(const.WORKING_SESSION_PROBE_RETRY_MS, step)
end

function orchestrator.on_focus(ev: FocusEvent, cx: WindowCx)
	ensure_background_loops_alive(nil)
	if not pending_drafts_reconciled then
		orchestrator.reconcile_pending_drafts(cx)
	end
	local ok_p, info = pcall(function()
		return cx.session:pane(ev.pane)
	end)
	if not ok_p or type(info) ~= "table" then
		return
	end
	if info.kind == "agent" then
		local wt_discovered = ensure_worktree_for_cwd(info.cwd)
		if refresh_omp_agent_panes_from_cx(cx, ev.pane) or wt_discovered then
			refresh_chrome()
		end
		if cmd_ports.host().panes.omp_agent_panes[ev.pane] == true then
			cmd_ports.agent().probe_agent_pane_link(cx, ev.pane, true)
		end
	end
	cmd_ports.host().sync_agent_tab_colors(cx)
	board_bridge.publish_agent_states(cx)

	local proj = lookup_pane_project(info :: any)
	if not proj then
		return
	end
	refresh_chrome()
	if
		proj.last_scan_ms == 0
		and not state.is_scanning(proj)
		and config.can_scan(proj.cfg)
		and #config.effective_scan_targets(proj.cfg) > 0
	then
		orchestrator.run_project_scan(proj, cx, nil)
	elseif sync_client.is_host_engine_active(cx) then
		sync_client.poll_kv_updates(cx)
	end
end

function orchestrator.on_cwd(ev: CwdEvent, cx: WindowCx)
	if not ev.path or ev.path == "" then
		return
	end
	local root = cmd_ports.fs().find_project_in_cwd(ev.path, tern.fs.exists)
	if not root then
		if ensure_worktree_for_cwd(ev.path) then
			refresh_chrome()
			cmd_ports.host().sync_agent_tab_colors(cx)
		end
		return
	end
	local proj, _ = orchestrator.register_or_refresh_project(root, false, cx)
	refresh_chrome()
	if
		proj
		and proj.last_scan_ms == 0
		and not state.is_scanning(proj)
		and config.can_scan(proj.cfg)
		and #config.effective_scan_targets(proj.cfg) > 0
	then
		orchestrator.run_project_scan(proj, cx, nil)
	end
end

function orchestrator.on_agent_state(ev: AgentStateEvent, cx: WindowCx)
	if not pending_drafts_reconciled then
		orchestrator.reconcile_pending_drafts(cx)
	end
	local omp_changed = refresh_omp_agent_panes_from_cx(cx, ev.pane)
	local panes = cmd_ports.host().panes
	local wt_discovered = false
	if panes.omp_agent_panes[ev.pane] == true then
		local info = cmd_ports.host().find_pane_info(cx, ev.pane)
		if info ~= nil and not status.is_remote_pane(info :: any) then
			wt_discovered = ensure_worktree_for_cwd(info.cwd)
		end
	end
	local has_pending_bind = panes:has_pending_session_bind(ev.pane, cmd_ports.host().now_ms())
	if omp_changed or wt_discovered or has_pending_bind then
		refresh_chrome()
		cmd_ports.host().sync_agent_tab_colors(cx)
	end
	if panes.omp_agent_panes[ev.pane] == true and panes.pane_session_ids[ev.pane] == nil then
		local leaving_working = ev.old == "working" and ev.new ~= "working" and ev.new ~= "exited"
		cmd_ports.agent().probe_agent_pane_link(cx, ev.pane, leaving_working)
		if ev.new == "working" and panes.pane_session_ids[ev.pane] == nil then
			schedule_working_session_retry(cx, ev.pane)
		elseif ev.new == "exited" or panes.pane_session_ids[ev.pane] ~= nil then
			clear_working_session_retry(ev.pane)
		elseif leaving_working then
			mark_working_session_retry_final(ev.pane)
		else
			clear_working_session_retry(ev.pane)
		end
	else
		clear_working_session_retry(ev.pane)
		probe_if_focused_omp_pane(cx, ev.pane)
	end
	get_draft_manager():on_agent_state(ev :: any, cx)
	board_bridge.publish_agent_states(cx, nil, ev.pane, ev.new)
end

function orchestrator.on_title(ev: TitleEvent, cx: WindowCx)
	if not pending_drafts_reconciled then
		orchestrator.reconcile_pending_drafts(cx)
	end
	local panes = cmd_ports.host().panes
	if panes:has_pending_session_bind(ev.pane, cmd_ports.host().now_ms()) then
		refresh_omp_agent_panes_from_cx(cx, ev.pane)
		refresh_chrome()
		cmd_ports.host().sync_agent_tab_colors(cx)
	end
	get_draft_manager():on_title(ev :: any, cx)
	probe_if_focused_omp_pane(cx, ev.pane)
end

function orchestrator.on_agent_finished(ev: AgentFinishedEvent, cx: WindowCx)
	if not pending_drafts_reconciled then
		orchestrator.reconcile_pending_drafts(cx)
	end
	local panes = cmd_ports.host().panes
	if panes.omp_agent_panes[ev.pane] == true and panes.pane_session_ids[ev.pane] == nil then
		cmd_ports.agent().probe_agent_pane_link(cx, ev.pane, true)
		if panes.pane_session_ids[ev.pane] ~= nil then
			clear_working_session_retry(ev.pane)
		else
			mark_working_session_retry_final(ev.pane)
		end
	else
		clear_working_session_retry(ev.pane)
	end
	get_draft_manager():on_agent_finished(ev :: any, cx)
	board_bridge.publish_agent_states(cx)
end

function orchestrator.on_pane_closed(ev: PaneEvent, cx: WindowCx?)
	clear_working_session_retry(ev.pane)
	get_draft_manager():on_pane_closed(ev.pane)
	cmd_ports.agent().forget_agent_pane_probe(ev.pane)
	local panes = cmd_ports.host().panes
	panes:unbind_agent_pane_by_pane(ev.pane)
	panes:clear_omp_agent_pane(ev.pane)
	cmd_ports.host().sync_agent_tab_colors(cx)
	board_bridge.publish_agent_states(cx)
end

local function pick_next_pending_recovery_project(): (state.ProjectState?, boolean)
	local picked: state.ProjectState? = nil
	local picked_pid = ""
	local remaining = false
	for pid, proj in pairs(state.projects_by_pid) do
		local pending = not state.is_scanning(proj)
			and (proj.rescan_requested == true or #(proj.rescan_callbacks or {}) > 0)
		if pending then
			if picked == nil then
				picked = proj
				picked_pid = pid
			else
				remaining = true
				if pid < picked_pid then
					picked = proj
					picked_pid = pid
				end
			end
		end
	end
	return picked, remaining
end

local function schedule_budget_recovery(
	delay_ms: number,
	timer_fn: (ms: number, fn: (WindowCx?) -> ()) -> ()
)
	if budget_recovery_scheduled then
		return
	end
	budget_recovery_scheduled = true
	timer_fn(delay_ms, function(tick_cx: WindowCx?)
		budget_recovery_scheduled = false
		timer_hook_paused = false
		timer_paused_until_ms = 0
		-- 若启动分片加载在暂停期间被宿主丢弃定时器，优先续跑未完成的项目加载与 startup:finalize
		if pending_phased_load_resume ~= nil then
			pending_phased_load_resume(timer_fn)
		end
		-- 若暂停期间宿主丢弃了到期的后台循环定时器，在此统一重启（代数守卫保证单活无重复）
		revive_background_loops(timer_fn)
		if tick_cx ~= nil and revalidate_pending_cx == nil then
			revalidate_pending_cx = tick_cx
		end
		schedule_revalidate_panes(timer_fn)
		-- 单次恢复切片最多只启动 1 个挂起项目，避免多项目同步叠撞 50ms 预算引发指数退避死循环
		local next_proj, has_more = pick_next_pending_recovery_project()
		if has_more then
			schedule_budget_recovery(const.YIELD_MS * 2, timer_fn)
		end
		if next_proj ~= nil then
			run_timed_op("budget_recovery", next_proj.cfg.name, next_proj.cfg.pid, nil, function()
				if active_loop_opts and active_loop_opts.run_scan then
					next_proj.rescan_requested = false
					active_loop_opts.run_scan(next_proj, tick_cx)
				else
					orchestrator.run_project_scan(next_proj, tick_cx, nil)
				end
			end)
		end
	end)
end

export type BudgetOpts = {
	timer: ((ms: number, fn: (WindowCx?) -> ()) -> ())?,
	warn: ((msg: string) -> ())?,
	now_ms: (() -> number)?,
}

function orchestrator.on_budget(
	ev: BudgetEvent,
	opts: BudgetOpts?,
	cx: WindowCx?
)
	local timer_fn = (opts and opts.timer) or tern.timer
	local warn_fn = (opts and opts.warn) or log_warn_safe
	local now_ms = if opts and opts.now_ms then opts.now_ms() else current_loop_now_ms()
	local affects_timer = ev.hook == nil or ev.hook == "timer"
	if ev.state == "resumed" then
		warn_fn("tern-mdboard: hook budget event: " .. tostring(ev.hook) .. " state=" .. tostring(ev.state))
		if affects_timer then
			timer_hook_paused = false
			timer_paused_until_ms = 0
			if cx ~= nil and revalidate_pending_cx == nil then
				revalidate_pending_cx = cx
			end
		end
		if pending_phased_load_resume ~= nil then
			pending_phased_load_resume(timer_fn)
		end
		revive_background_loops(timer_fn)
		if affects_timer then
			schedule_revalidate_panes(timer_fn)
		end
		local has_pending = false
		for _, proj in pairs(state.projects_by_pid) do
			-- 若暂停期间存在滞留的扫描状态，先复位为 Idle 并保留回调，防止永久卡在“同步中…”
			if affects_timer and state.is_scanning(proj) then
				scanner.cancel_active_scan(proj)
				state.set_scanner_state(proj, "Idle")
			end
			if not state.is_scanning(proj) and (proj.rescan_requested or #(proj.rescan_callbacks or {}) > 0) then
				has_pending = true
			end
		end
		if has_pending then
			schedule_budget_recovery(const.YIELD_MS, timer_fn)
		end
		refresh_chrome()
		return
	end

	local paused_ms = if type(ev.paused_ms) == "number" and ev.paused_ms > 0 then ev.paused_ms else 0
	local blame = state.take_active_timer_op()
	local blame_log = state.format_timer_op(blame, now_ms)
	warn_fn(string.format(
		"tern-mdboard: hook budget event: %s state=%s paused_ms=%d | blame: %s",
		tostring(ev.hook),
		tostring(ev.state),
		paused_ms,
		blame_log
	))
	local user_summary = format_blame_user_summary(blame)
	if user_summary ~= nil then
		last_budget_blame_summary = user_summary
	end
	if cx ~= nil and (now_ms - last_budget_toast_ms) >= 10000 then
		last_budget_toast_ms = now_ms
		local pause_sec = math.max(1, math.ceil((if paused_ms > 0 then paused_ms else 5000) / 1000))
		local toast_detail = if user_summary ~= nil
			then string.format("%s（暂停 %ds 后自动恢复）", user_summary, pause_sec)
			else string.format("hook=%s（暂停 %ds 后自动恢复，详见 tern.log）", tostring(ev.hook or "timer"), pause_sec)
		toast_safe(cx, "warning", "看板定时器超时暂停", toast_detail)
	end

	if affects_timer then
		timer_hook_paused = true
		timer_paused_until_ms = now_ms + (if paused_ms > 0 then paused_ms else 5000)
		cancel_inflight_revalidate_timer()
		if blame ~= nil and blame.op == "revalidate_panes" then
			revalidate_pending = true
			if cx ~= nil and revalidate_pending_cx == nil then
				revalidate_pending_cx = cx
			end
		end
	end

	local has_pending_recovery = false
	for _, proj in pairs(state.projects_by_pid) do
		local cancelled = scanner.cancel_active_scan(proj)
		state.set_scanner_state(proj, "Idle")
		if cancelled or proj.rescan_requested or #(proj.rescan_callbacks or {}) > 0 then
			has_pending_recovery = true
		end
	end
	if has_pending_recovery or loops_started or pending_phased_load_resume ~= nil or revalidate_pending then
		schedule_budget_recovery(math.max(const.YIELD_MS, paused_ms + const.YIELD_MS), timer_fn)
	end
	refresh_chrome()
end

-- ============================================================================
-- SM05 草稿捕获重载恢复与 SM06 Worktree 合入重载恢复
-- ============================================================================

local function resolve_project_by_pid_or_root(
	project_pid: string,
	project_root: string?,
	fs_exists_fn: (string) -> boolean
): state.ProjectState?
	local by_pid = state.projects_by_pid[project_pid]
	if by_pid ~= nil then
		return by_pid
	end
	if
		type(project_root) == "string"
		and project_root ~= ""
		and cmd_ports.fs().has_config_in_cwd(project_root, fs_exists_fn)
	then
		local reg, _ = orchestrator.register_or_refresh_project(project_root)
		return reg
	end
	return nil
end

local function collect_all_linked_session_ids(): { [string]: boolean }
	local linked: { [string]: boolean } = {}
	for _, proj in pairs(state.projects_by_pid) do
		local excluded = sync_client.collect_linked_session_ids(proj, nil, nil)
		for sid_key, present in pairs(excluded) do
			if present then
				linked[sid_key] = true
			end
		end
	end
	return linked
end

function orchestrator.reconcile_pending_drafts(cx: WindowCx?, custom_deps: PendingDraftSweepDeps?)
	if cx == nil then
		return
	end
	local fs_port = cmd_ports.fs()
	local kv_get = if custom_deps and custom_deps.kv_get then custom_deps.kv_get else fs_port.kv_get
	local kv_set = if custom_deps and custom_deps.kv_set then custom_deps.kv_set else fs_port.kv_set
	local fs_exists_fn = if custom_deps and custom_deps.fs_exists then custom_deps.fs_exists else tern.fs.exists
	local target_dm = if custom_deps and custom_deps.draft_manager then custom_deps.draft_manager else get_draft_manager()
	local is_default_sweep = custom_deps == nil

	local raw = kv_get(const.KV_PENDING_DRAFTS)
	if raw == nil then
		if is_default_sweep then
			pending_drafts_reconciled = true
		end
		return
	end

	local persisted = draft.parse_persisted_drafts(raw)
	if next(persisted) == nil then
		kv_set(const.KV_PENDING_DRAFTS, nil)
		if is_default_sweep then
			pending_drafts_reconciled = true
		end
		return
	end

	local ok_panes, panes_list = pcall(function()
		return cx.session:panes()
	end)
	if not ok_panes or type(panes_list) ~= "table" then
		-- 窗口窗格列表暂不可用时严禁误删 KV，留待后续带有效 WindowCx 事件再恢复。
		return
	end

	local alive_panes: { [number]: boolean } = {}
	for _, p in ipairs(panes_list) do
		if type(p) == "table" and type(p.pane) == "number" then
			alive_panes[p.pane] = true
		end
	end

	local agent_states: { [number]: string } = {}
	if (cx :: any).agents ~= nil and (cx :: any).agents.list ~= nil then
		local ok_a, agent_list = pcall(function()
			return cx.agents:list()
		end)
		if ok_a and type(agent_list) == "table" then
			for _, ag in ipairs(agent_list) do
				if type(ag) == "table" and type(ag.pane) == "number" and type(ag.state) == "string" then
					agent_states[ag.pane] = ag.state
				end
			end
		end
	end

	if is_default_sweep then
		pending_drafts_reconciled = true
	end

	local linked_sids = collect_all_linked_session_ids()
	local host_active = sync_client.is_host_engine_active(cx)
	local restored_any = false
	for _, rec in pairs(persisted) do
		local proj = resolve_project_by_pid_or_root(rec.project_pid, rec.project_root, fs_exists_fn)
		if proj ~= nil and (proj.src_map[rec.id_key] ~= nil or host_active) then
			local ok_r = target_dm:restore_draft(rec, proj, {
				pane_alive = alive_panes[rec.pane] == true,
				agent_state = agent_states[rec.pane],
				already_linked_sids = linked_sids,
			}, cx)
			if ok_r then
				restored_any = true
			end
		end
	end

	if target_dm.flush_persisted_drafts ~= nil then
		target_dm:flush_persisted_drafts()
	end
	if not restored_any and custom_deps ~= nil and custom_deps.kv_set ~= nil then
		kv_set(const.KV_PENDING_DRAFTS, nil)
	end
end

local function resolve_project_for_pending_merge(
	rec: cmd_ports.PendingWtMergeRecord,
	fs_exists_fn: (string) -> boolean
): state.ProjectState?
	return resolve_project_by_pid_or_root(rec.project_pid, rec.project_root, fs_exists_fn)
end

local function transition_pending_merge_to_conflict(proj: state.ProjectState, expected_pid: number, reason: string)
	if proj.wt_active_pid == expected_pid then
		state.set_wt_state(proj, "Wt_Conflict", reason)
		refresh_chrome()
	end
end

function orchestrator.on_process_exit(
	ev: ProcessExitEvent,
	cx: WindowCx?,
	custom_deps: PendingMergeSweepDeps?
)
	local kv_get = if custom_deps then custom_deps.kv_get else nil
	local kv_set = if custom_deps then custom_deps.kv_set else nil
	local fs_exists_fn = if custom_deps and custom_deps.fs_exists then custom_deps.fs_exists else tern.fs.exists
	local rec = cmd_ports.worktree().remove_pending_merge(ev.pid, kv_get, kv_set)
	if not rec then
		return
	end
	local proj = resolve_project_for_pending_merge(rec, fs_exists_fn)
	if not proj then
		return
	end
	cmd_worktree_merge.resume_wt_merge_from_exit(proj, rec, {
		status = ev.status,
		stdout = ev.stdout or "",
		stderr = ev.stderr or "",
		timed_out = ev.timed_out == true,
	}, cx, kv_get, kv_set)
end

local function reconcile_single_pending_merge(
	rec: cmd_ports.PendingWtMergeRecord,
	now_ms: number,
	cx: WindowCx?,
	kv_get: ((string) -> any)?,
	kv_set: ((string, any) -> ())?,
	proc_run: cmd_ports.WtProcessRunner<WindowCx>,
	timer_fn: cmd_ports.WtTimerFn<WindowCx>,
	fs_exists_fn: (string) -> boolean
)
	local wt_port = cmd_ports.worktree()
	local proj = resolve_project_for_pending_merge(rec, fs_exists_fn)
	if not proj then
		wt_port.remove_pending_merge(rec.pid, kv_get, kv_set)
		return
	end

	state.set_wt_state(proj, "Wt_Merging", nil)
	proj.wt_active_pid = rec.pid
	refresh_chrome()

	local pid_str = text.format_integer_id(rec.pid)
	local branch_i = rec.branches[rec.idx] or ""
	local raw_delta = now_ms - (rec.started_ms or now_ms)
	-- 若检测到时钟大幅回退（如跨进程遗留旧单调时间戳），直接按超时收口，避免重算整段 60s 等待窗口。
	local elapsed = if raw_delta < -60000 then const.WT_REMOVE_TIMEOUT_MS else math.max(0, raw_delta)
	local in_sync_call = true

	local expected_tokens = if branch_i ~= "" then { "wt", "merge", branch_i } else { "wt", "merge" }
	local ok_ps = cmd_ports.system().check_process_alive(
		rec.pid,
		expected_tokens,
		proc_run :: any,
		function(proc_alive: boolean, ps_cx: WindowCx?)
			if wt_port.load_pending_merges(kv_get)[pid_str] == nil then
				return
			end
			local is_alive = proc_alive and elapsed < const.WT_REMOVE_TIMEOUT_MS

			if is_alive then
				local remaining_ms = math.max(1000, const.WT_REMOVE_TIMEOUT_MS - elapsed)
				timer_fn(remaining_ms, function(timeout_cx: WindowCx?)
					if wt_port.remove_pending_merge(rec.pid, kv_get, kv_set) == nil then
						return
					end
					transition_pending_merge_to_conflict(proj, rec.pid, "wt merge timed out after plugin reload.")
					toast_safe(
						timeout_cx,
						"error",
						"Worktree 合并超时",
						"请再次运行「完成任务」以检查或重试。"
					)
				end)
				return
			end

			wt_port.remove_pending_merge(rec.pid, kv_get, kv_set)
			local reason = string.format(
				"Previous worktree merge (%s) ended while plugin was unloaded; run Complete task again.",
				if branch_i ~= "" then branch_i else "branch"
			)
			transition_pending_merge_to_conflict(proj, rec.pid, reason)
			toast_safe(
				ps_cx or (if in_sync_call then cx else nil),
				"info",
				"Worktree 合并已中断",
				"上一次合并在插件重载期间已结束，请再次运行「完成任务」确认状态。"
			)
		end
	)
	in_sync_call = false
	if not ok_ps then
		wt_port.remove_pending_merge(rec.pid, kv_get, kv_set)
		transition_pending_merge_to_conflict(proj, rec.pid, "Failed to inspect pending worktree merge process.")
	end
end

function orchestrator.reconcile_pending_wt_merges(cx: WindowCx?, custom_deps: PendingMergeSweepDeps?)
	local kv_get = if custom_deps then custom_deps.kv_get else nil
	local kv_set = if custom_deps then custom_deps.kv_set else nil
	local proc_run: cmd_ports.WtProcessRunner<WindowCx> = if custom_deps and custom_deps.process_run
		then custom_deps.process_run
		else (tern.process.run :: any)
	local timer_fn: cmd_ports.WtTimerFn<WindowCx> = if custom_deps and custom_deps.timer
		then custom_deps.timer
		else default_timer
	local now_fn = if custom_deps and custom_deps.now_ms then custom_deps.now_ms else wall_clock_ms
	local fs_exists_fn = if custom_deps and custom_deps.fs_exists then custom_deps.fs_exists else tern.fs.exists

	local now_ms = now_fn()
	for _, rec in pairs(cmd_ports.worktree().load_pending_merges(kv_get)) do
		reconcile_single_pending_merge(rec, now_ms, cx, kv_get, kv_set, proc_run, timer_fn, fs_exists_fn)
	end
end

-- ============================================================================
-- 启动入口 `start()`
-- ============================================================================

local function wire_board_changed_revalidation()
	reset_revalidate_schedule()
	source_sync.set_on_tasks_changed(function(proj: state.ProjectState, changed_cx: WindowCx?)
		-- 源任务发生变更后即时触发 `⚡` 自动启动检查，并异步复验已关联 Agent Pane。
		cmd_auto_start.scan_and_enqueue(proj, nil, changed_cx)
		revalidate_pending = true
		if changed_cx ~= nil then
			revalidate_pending_cx = changed_cx
		end
		local proj_name = if proj and proj.cfg then proj.cfg.name else nil
		if proj_name and proj_name ~= "" then
			if revalidate_trigger_proj == nil then
				revalidate_trigger_proj = proj_name
			elseif revalidate_trigger_proj ~= proj_name then
				revalidate_trigger_proj = "多项目"
			end
		end
		schedule_revalidate_panes(nil)
	end)
end

-- 供单元测试显式挂载与运行期一致的 `on_tasks_changed` 钩子。
function orchestrator.wire_board_changed_hooks()
	wire_board_changed_revalidation()
end

local function register_status_bar_formatter()
	if not (tern.chrome and tern.chrome.status) then
		return
	end
	tern.chrome.status(function(pane: StatusPaneInfo): { StatusSegment }?
		local ok, segs = pcall(function()
			local host = cmd_ports.host()
			-- 严禁在 4ms 预算的 `chrome.status` 回调内读取 `tern.kv`。
			return status.format_status_segments(
				pane :: any,
				state.projects_by_pid,
				host.panes.omp_agent_panes,
				host.panes.linked_task_by_pane,
				state.worktree_index,
				host.panes.pane_session_ids
			)
		end)
		return if ok then segs else nil
	end)
end

local function handle_sync_config_changed(
	proj: state.ProjectState,
	summary: sync_client.SyncProjectSummary,
	_sum_cx: WindowCx?
)
	local refreshed, err = orchestrator.register_or_refresh_project(proj.cfg.root, true)
	if
		refreshed == nil
		and (
			summary.missing_config == true
			or summary.config_error ~= nil
			or summary.scan_paths_error ~= nil
			or summary.inbox_path_error ~= nil
		)
	then
		local eff_err = summary.config_error or err or "Invalid or missing .tern/mdboard.json"
		proj.cfg.config_error = eff_err
		proj.cfg.scan_paths_error = summary.scan_paths_error or eff_err
		proj.cfg.inbox_path_error = summary.inbox_path_error or eff_err
		proj.cfg.scan_paths = {}
		proj.cfg.inbox_path = nil
	end
end

local function handle_sync_summary_applied(
	proj: state.ProjectState,
	_summary: sync_client.SyncProjectSummary,
	sum_cx: WindowCx?
)
	refresh_chrome()
	cmd_auto_start.scan_and_enqueue(proj, nil, sum_cx)
	if sum_cx ~= nil then
		cmd_ports.agent().revalidate_linked_agent_panes(sum_cx)
	end
end

local function ensure_project_mirror_for_root(root: string): state.ProjectState?
	local proj, _ = orchestrator.register_or_refresh_project(root, true)
	return proj
end

function orchestrator.start(cx: WindowCx?, early_exits: { ProcessExitEvent }?)
	refresh_login_shell_path()
	sync_client.set_hooks({
		on_summary_applied = handle_sync_summary_applied,
		on_config_changed = handle_sync_config_changed,
		on_ensure_project_mirror = ensure_project_mirror_for_root,
	})
	-- 启动时立即向本地 Host Worker 探测 `get_snapshot`；真实 Tern 宿主会同步返回 Awaitable 并激活 Host 轻量镜像模式
	sync_client.bootstrap_from_host(cx, function(ok_boot, boot_cx)
		local target_cx = boot_cx or cx
		if ok_boot then
			refresh_chrome()
			if target_cx ~= nil then
				cmd_ports.agent().revalidate_linked_agent_panes(target_cx)
			end
		end
	end)

	cmd_ports.host().set_hooks({
		register_or_refresh_project = orchestrator.register_or_refresh_project,
		resolve_active_project = orchestrator.resolve_active_project,
		run_project_scan = orchestrator.run_project_scan,
		publish_agent_states = board_bridge.publish_agent_states,
		draft_manager = get_draft_manager(),
	})
	wire_board_changed_revalidation()
	register_status_bar_formatter()
	if tern and tern.route and tern.route.link then
		tern.route.link(function(link: LinkRequest, link_cx: WindowCx): RouteDecision?
			return board_bridge.handle_link(link, link_cx)
		end)
	end

	pending_drafts_reconciled = false
	local captured_exits = if type(early_exits) == "table" then table.clone(early_exits) else nil
	load_persisted_projects(cx, function(fin_cx: WindowCx?)
		local eff_cx = fin_cx or cx
		run_timed_op("startup:finalize", nil, nil, nil, function()
			-- 优先拉起后台定时循环（O(1) 注册）：Host 模式下仅运行 1s 轻 KV 轮询，彻底告别 Window 50ms 扫描超时
			orchestrator.launch_background_loops(nil)
			if sync_client.is_host_engine_active(eff_cx) then
				sync_client.poll_kv_updates(eff_cx)
			end
			if eff_cx ~= nil then
				refresh_omp_agent_panes_from_cx(eff_cx, nil)
				orchestrator.reconcile_pending_drafts(eff_cx)
				cmd_ports.agent().probe_all_agent_pane_links(eff_cx, true)
				board_bridge.publish_agent_states(eff_cx)
			end
			if type(captured_exits) == "table" then
				for _, ev in ipairs(captured_exits) do
					orchestrator.on_process_exit(ev, eff_cx)
				end
			end
			orchestrator.reconcile_pending_wt_merges(eff_cx)
		end)
	end)
end

return orchestrator
