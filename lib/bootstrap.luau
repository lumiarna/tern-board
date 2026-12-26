--!strict
-- Layer 5 (COLA bootstrap): Window VM 组合根（Main Component，`lib/bootstrap.luau`）。
-- 唯一允许同时引用 Domain / App / Infrastructure / Adapter 具体实现并完成运行期端口装配的模块；
-- 任何内层模块严禁依赖本模块。

local agent_probe = require("./infra/agent/agent_probe")
local cmd_ports = require("./app/cmd_ports")
local command_env = require("./infra/host/command_env")
local draft = require("./app/draft")
local git_worktree = require("./infra/worktree/git_worktree")
local id_allocator = require("./domain/id_allocator")
local omp = require("./infra/agent/omp")
local board_bridge = require("./adapter/board_bridge")
local path_util = require("./domain/path_util")
local paths = require("./infra/fs/paths")
local scanner = require("./app/scanner")
local source_sync = require("./app/source_sync")
local state = require("./domain/state")
local store = require("./infra/fs/store")
local sync_client = require("./adapter/sync_client")
local system = require("./infra/platform/system")
local text = require("./domain/text")
local worktree = require("./infra/worktree/worktree")
local worktree_index = require("./domain/worktree_index")

local bootstrap = {}

local function refresh_chrome()
	if tern and tern.chrome and tern.chrome.refresh then
		pcall(tern.chrome.refresh)
	end
end

local function default_timer(ms: number, fn: (cx: WindowCx?) -> ())
	tern.timer(ms, fn)
end

local function make_source_sync_runtime(): source_sync.SourceSyncRuntime
	return {
		now_ms = function(): number
			return tern.now()
		end,
		timer = default_timer,
		warn = function(msg: string)
			if tern and tern.log and tern.log.warn then
				tern.log.warn(msg)
			end
		end,
		file_exists = function(path: string): boolean
			local ok, ex = pcall(tern.fs.exists, path)
			return ok and ex == true
		end,
		is_existing_dir = paths.is_existing_dir,
		read_file = store.read_text,
		write_markdown = store.write_text_existing_parent,
		kv_get = store.kv_get,
		kv_set = store.kv_set,
		toast = function(level: ToastLevel, title: string, detail: string, cx: WindowCx?)
			if cx ~= nil then
				pcall(function()
					cx:toast(level, title, detail)
				end)
			end
		end,
	}
end

local function make_scanner_runtime(sys: system.SystemGateway): scanner.ScannerRuntime
	return {
		now_ms = function(): number
			return tern.now()
		end,
		timer = default_timer,
		fs_exists = function(path: string): boolean
			return tern.fs.exists(path)
		end,
		fs_list = function(path: string): { string }
			return tern.fs.list(path)
		end,
		read_file = store.read_text,
		warn = function(msg: string)
			if tern and tern.log and tern.log.warn then
				tern.log.warn(msg)
			end
		end,
		case_insensitive_fs = sys.case_insensitive_fs,
		on_state_changed = function(_proj: any?)
			refresh_chrome()
		end,
	}
end

local function make_cmd_ports(sys: system.SystemGateway): cmd_ports.CmdPorts
	return {
		fs = {
			read_text = store.read_text,
			write_text = store.write_text,
			kv_get = store.kv_get,
			kv_set = store.kv_set,
			kv_upsert_bounded = store.kv_upsert_bounded,
			data_dir = paths.data_dir,
			projects_registry_path = paths.projects_registry_path,
			has_config_in_cwd = paths.has_config_in_cwd,
			find_project_in_cwd = paths.find_project_in_cwd,
			is_existing_dir = paths.is_existing_dir,
		},
		agent = {
			format_session_pick_detail = omp.format_session_pick_detail,
			list_sessions = omp.list_sessions,
			resolve_jsonl_path = omp.resolve_jsonl_path,
			find_jsonl_in_cwd = omp.find_jsonl_in_cwd,
			read_first_line_title = omp.read_first_line_title,
			resolve_jsonl_paths_batch = omp.resolve_jsonl_paths_batch,
			read_first_line_titles_batch = omp.read_first_line_titles_batch,
			candidate_session_dirs_for_cwd = omp.candidate_session_dirs_for_cwd,
			parse_unpacked_session_path = omp.parse_unpacked_session_path,
			extract_session_id_from_file = agent_probe.extract_session_id_from_file,
			forget_agent_pane_probe = agent_probe.forget_agent_pane_probe,
			revalidate_linked_agent_panes = agent_probe.revalidate_linked_agent_panes,
			probe_all_agent_pane_links = agent_probe.probe_all_agent_pane_links,
			probe_agent_pane_link = agent_probe.probe_agent_pane_link,
			probe_draft_pane_session = agent_probe.probe_draft_pane_session,
			build_omp_resume_command = omp.build_omp_resume_command,
			build_omp_start_command = omp.build_omp_start_command,
		},
		worktree = {
			validate_branch_input = worktree.validate_branch_input,
			build_wt_create_argv = worktree.build_wt_create_argv,
			build_wt_switch_argv = worktree.build_wt_switch_argv,
			exec_wt_streaming = worktree.exec_wt_streaming,
			parse_wt_create_result = worktree.parse_wt_create_result,
			is_branch_already_exists = worktree.is_branch_already_exists,
			is_path_inside_worktree = path_util.is_path_inside_dir,
			is_main_worktree = worktree.is_main_worktree,
			list_repo_worktrees = git_worktree.list_repo_worktrees,
			inspect_cwd = git_worktree.inspect_cwd,
			resolve_dir_for_branch = git_worktree.resolve_dir_for_branch,
			merge_worktree_for_card = worktree.merge_worktree_for_card,
			parse_wt_merge_result = worktree.parse_wt_merge_result,
			load_pending_merges = worktree.load_pending_merges,
			save_pending_merge = worktree.save_pending_merge,
			remove_pending_merge = worktree.remove_pending_merge,
		},
		system = sys,
		host = {
			cached_home = function(): string
				return command_env.cached_home
			end,
			cached_shell_path = function(): string
				return command_env.cached_shell_path
			end,
			set_cached_shell_path = function(path_env: string)
				command_env.cached_shell_path = path_env
			end,
			panes = command_env.panes,
			get_hooks = command_env.get_hooks,
			set_hooks = command_env.set_hooks,
			publish_agent_states = function(pub_cx: WindowCx?)
				local h = command_env.get_hooks()
				if h and h.publish_agent_states then
					h.publish_agent_states(pub_cx)
				else
					board_bridge.publish_agent_states(pub_cx)
				end
			end,
			notify_board_card_created = function(n_cx: WindowCx?, pid: string, id_key: string)
				board_bridge.push_board_cmd(n_cx, pid, { op = "select_card", id_key = id_key })
			end,
			run_tern_inspect = agent_probe.run_tern_inspect,
			find_inspected_pane_entry = agent_probe.find_inspected_pane_entry,
			process_run = command_env.process_run,
			wt_exec_backends = command_env.wt_exec_backends,
			timer = command_env.timer,
			now_ms = command_env.now_ms,
			wall_now_ms = command_env.wall_now_ms,
			kv_ops = command_env.kv_ops,
			fs_exists = command_env.fs_exists,
			fs_list = command_env.fs_list,
			fs_read = command_env.fs_read,
			fs_mkdir = command_env.fs_mkdir,
			fs_remove = command_env.fs_remove,
			json_decode = command_env.json_decode,
			refresh_chrome = command_env.refresh_chrome,
			schedule_yield = command_env.schedule_yield,
			find_pane_info = command_env.find_pane_info,
			refresh_omp_agent_panes = command_env.refresh_omp_agent_panes,
			sync_agent_tab_colors = command_env.sync_agent_tab_colors,
			bind_agent_pane_and_sync = command_env.bind_agent_pane_and_sync,
			update_wt_live_progress = command_env.update_wt_live_progress,
			toast_worktree_busy = command_env.toast_worktree_busy,
			project_card = command_env.project_card,
			resolve_card_snapshot_by_id_async = command_env.resolve_card_snapshot_by_id_async,
			collect_linked_session_ids = sync_client.collect_linked_session_ids,
			list_linkable_tasks_async = sync_client.list_linkable_tasks,
			mutate_card_async = sync_client.mutate_card,
			complete_card_async = sync_client.complete_card,
			create_card_async = sync_client.create_card,
			get_focused_context = command_env.get_focused_context,
			read_board_pane_pids = command_env.read_board_pane_pids,
			read_board_selection_for_pane = command_env.read_board_selection_for_pane,
			focus_existing_pane_across_sessions = command_env.focus_existing_pane_across_sessions,
			close_pane_and_untrack = command_env.close_pane_and_untrack,
			close_card_session_panes = command_env.close_card_session_panes,
			prepare_card_snapshot_for_agent_silent = command_env.prepare_card_snapshot_for_agent_silent,
			prepare_card_snapshot_for_agent = command_env.prepare_card_snapshot_for_agent,
			resolve_focused_or_selected_card_async = command_env.resolve_focused_or_selected_card_async,
			is_agent_pane_working = command_env.is_agent_pane_working,
			resolve_card_agent_cwd = command_env.resolve_card_agent_cwd,
			query_tern_session_plan = command_env.query_tern_session_plan,
			run_after_tern_session_plan = command_env.run_after_tern_session_plan,
			resolve_and_validate_card_tern_session = command_env.resolve_and_validate_card_tern_session,
			prepare_selected_card_for_agent_async = command_env.prepare_selected_card_for_agent_async,
			advance_card_to_doing_if_needed = command_env.advance_card_to_doing_if_needed,
		},
	}
end

function bootstrap.install_runtime_ports()
	local sys = system.from_host()
	local detected_home = sys.home_dir()
	if detected_home ~= "" then
		paths.set_home(detected_home)
	end
	if command_env.cached_home == "" then
		command_env.cached_home = paths.HOME
	end
	if command_env.cached_shell_path == "" then
		command_env.cached_shell_path = sys.path_env()
	end
	id_allocator.set_storage(store.create_id_allocator_storage())
	omp.set_platform_gateway(sys)
	draft.set_default_agent_sessions(omp)
	source_sync.set_runtime(make_source_sync_runtime())
	scanner.set_runtime(make_scanner_runtime(sys))
	command_env.set_app_ports({
		collect_linked_session_ids = sync_client.collect_linked_session_ids,
		mutate_card_async = sync_client.mutate_card,
		get_card_detail_async = sync_client.get_card_detail,
		build_omp_start_command = omp.build_omp_start_command,
		kv_get = store.kv_get,
	})
	local probe_wt_miss_until: { [string]: number } = {}
	agent_probe.set_runtime({
		cached_home = function(): string
			return command_env.cached_home
		end,
		cached_shell_path = function(): string
			return command_env.cached_shell_path
		end,
		panes = command_env.panes,
		get_hooks = command_env.get_hooks,
		get_app_ports = command_env.get_app_ports,
		find_pane_info = command_env.find_pane_info,
		get_panes = command_env.get_panes,
		fs_exists = command_env.fs_exists,
		fs_read = command_env.fs_read,
		json_decode = command_env.json_decode,
		now_ms = command_env.now_ms,
		process_run = command_env.process_run,
		refresh_chrome = command_env.refresh_chrome,
		sync_agent_tab_colors = command_env.sync_agent_tab_colors,
		ensure_worktree_for_cwd = function(raw_cwd: string?): boolean
			if type(raw_cwd) ~= "string" or raw_cwd == "" then
				return false
			end
			local norm = path_util.normalize(text.trim(raw_cwd))
			if norm == "" or norm == "." or path_util.is_root(norm) then
				return false
			end
			local key = path_util.canonical_compare_key(path_util.strip_macos_private_prefix(norm))
			local now = command_env.now_ms()
			local miss_until = probe_wt_miss_until[key]
			if miss_until ~= nil and now < miss_until then
				return false
			end
			local entry = git_worktree.inspect_cwd(norm, command_env.fs_exists(), command_env.fs_read())
			if entry ~= nil then
				probe_wt_miss_until[key] = nil
				worktree_index.upsert(state.worktree_index, entry)
				return true
			end
			probe_wt_miss_until[key] = now + 5000
			return false
		end,
		system = sys,
	})
	cmd_ports.set(make_cmd_ports(sys))
end

return bootstrap
