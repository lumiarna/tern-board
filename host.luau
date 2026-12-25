--!strict
-- Layer 0: Host 侧原生 `[[blocks]]`（`board.main` 看板）与直写同步引擎单写者组合根（≤ 120 行）。

local board_host = require("./lib/adapter/board_host")
local const = require("./lib/domain/const")
local git_worktree = require("./lib/infra/worktree/git_worktree")
local omp = require("./lib/infra/agent/omp")
local paths = require("./lib/infra/fs/paths")
local store = require("./lib/infra/fs/store")
local sync_host = require("./lib/adapter/sync_host")
local system = require("./lib/infra/platform/system")

local sys = system.from_host()
paths.set_home(sys.home_dir())
omp.set_platform_gateway(sys)

sync_host.set_ports({
	home = sys.home_dir,
	data_dir = paths.data_dir,
	projects_registry_path = paths.projects_registry_path,
	create_id_allocator_storage = store.create_id_allocator_storage,
	read_text = store.read_text,
	write_text = store.write_text,
	write_markdown = store.write_markdown,
	file_exists = store.file_exists,
	is_existing_dir = paths.is_existing_dir,
	fs_list = tern.fs.list,
	fs_read = tern.fs.read,
	write_json = store.write_json,
	kv_set = store.kv_set,
	case_insensitive_fs = sys.case_insensitive_fs,
	process_run = tern.process.run :: any,
	json_decode = tern.json.decode,
	json_encode_array = function(arr: { string }): string
		return tern.json.encode(tern.json.array(arr), true)
	end,
	timer = function(ms: number, fn: () -> ()) tern.timer(ms, fn) end,
	now_ms = tern.now,
	warn = store.warn,
	resolve_jsonl_paths_batch = omp.resolve_jsonl_paths_batch,
	list_repo_worktrees = git_worktree.list_repo_worktrees,
	read_first_line_titles_batch = omp.read_first_line_titles_batch,
})

board_host.set_ports({
	store_format = store.FORMAT,
	home = sys.home_dir,
	data_dir = paths.data_dir,
	kv_get = store.kv_get,
	kv_set = store.kv_set,
	kv_upsert_bounded = store.kv_upsert_bounded,
	read_text = store.read_text,
	write_text = store.write_text,
	file_exists = store.file_exists,
	is_existing_dir = paths.is_existing_dir,
	json_decode = tern.json.decode,
	decode_json_raw = store.decode_json_raw,
	read_json = store.read_json,
	write_json = store.write_json,
	reload_project_config = function(root: string): (boolean, string?)
		local proj, err = sync_host.register_or_refresh_project(root)
		return proj ~= nil, err
	end,
	system = sys,
	get_project_tasks_snapshot = sync_host.get_project_tasks_snapshot,
	subscribe_tasks = sync_host.subscribe_tasks,
	unsubscribe_tasks = sync_host.unsubscribe_tasks,
	mutate_card_direct = sync_host.mutate_card_direct,
	batch_mutate_cards_direct = sync_host.batch_mutate_cards_direct,
	delete_card_direct = sync_host.delete_card_direct,
	merge_cards_direct = sync_host.merge_cards_direct,

	trigger_scan_direct = sync_host.trigger_scan_direct,
	plan_clean_done_direct = sync_host.plan_clean_done_direct,
	execute_clean_done_direct = sync_host.execute_clean_done_direct,
})

tern.block.define(const.BOARD_BLOCK_ID, board_host.create_block())

if tern.on then
	tern.on("process_exit", function(ev: any)
		board_host.handle_process_exit(ev)
	end)
	tern.on("message", function(ev: any, cx: any)
		local ok_d, data = pcall(function()
			return if ev ~= nil then ev.data else nil
		end)
		if ok_d and type(data) == "table" and data.kind == const.SYNC_ENGINE_KIND then
			return sync_host.handle_message(ev, cx)
		end
		return board_host.handle_message(ev, cx)
	end)
	tern.on("unload", function()
		sync_host.stop_background_loops()
	end)
end

-- 仅在非 iOS 桌面 Host 启动同步引擎（2000ms Worker 线程，全局单实例）
if tern.runtime == nil or tern.runtime.os ~= "ios" then
	sync_host.start()
end
