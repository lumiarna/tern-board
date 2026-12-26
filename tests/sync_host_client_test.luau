--!strict
-- Host 内存权威直写同步引擎（`sync_host`）<-> Window RPC 客户端（`sync_client`）端到端测试：
-- 1. 同 Host VM 内存直连端口（快照、订阅通知、单卡/批量直写、CAS 冲突、删卡、手动触发扫描）；
-- 2. 双 VM 隔离 JSON-RPC（`register_project` / `sync_now` / `get_card_detail` / `create_card` / `mutate_card` / `batch_mutate_cards` / `delete_card`）与 `KV_SYNC_STATE` 紧凑摘要；

local bootstrap = require("../lib/bootstrap")
local cmd_ports = require("../lib/app/cmd_ports")
local command_env = require("../lib/infra/host/command_env")
local commands = require("../lib/adapter/commands")
local config = require("../lib/domain/config")
local const = require("../lib/domain/const")
local id_allocator = require("../lib/domain/id_allocator")
local omp = require("../lib/infra/agent/omp")
local orchestrator = require("../lib/adapter/orchestrator")
local path_util = require("../lib/domain/path_util")
local state = require("../lib/domain/state")
local status = require("../lib/domain/status")
local store = require("../lib/infra/fs/store")
local sync_client = require("../lib/adapter/sync_client")
local sync_host = require("../lib/adapter/sync_host")

local cases = 0
local function assert_eq(actual: any, expected: any, label: string)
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

-- ============================================================================
-- 内存文件系统 + 隔离双 VM Harness（Host VM 状态与 Window VM 状态完全分离）
-- ============================================================================

type MemEnv = {
	files: { [string]: string },
	kv: { [string]: any },
	warnings: { string },
	now: number,
	timers: { { due: number, fn: () -> () } },
	host_pid: { [string]: state.ProjectState },
	host_root: { [string]: state.ProjectState },
	win_pid: { [string]: state.ProjectState },
	win_root: { [string]: state.ProjectState },
	data_dir: string,
	home: string,
	root: string,
	run_in_host: <T>(fn: () -> T) -> T,
	run_in_window: <T>(fn: () -> T) -> T,
	drain_timers: (max_steps: number?) -> (),
	advance_ms: (delta: number) -> (),
	cleanup: () -> (),
}

local function make_dual_vm_env(cfg_json: string, extra_files: { [string]: string }?): MemEnv
	local files: { [string]: string } = {}
	local kv: { [string]: any } = {}
	local warnings: { string } = {}
	local now_ms = 10000
	local timers: { { due: number, fn: () -> () } } = {}
	local home = "/mock/home"
	local data_dir = "/mock/data"
	local root = "/mock/proj"

	files[path_util.config_in_cwd(root)] = cfg_json
	if extra_files ~= nil then
		for k, v in pairs(extra_files) do
			files[path_util.normalize(k)] = v
		end
	end

	local host_pid: { [string]: state.ProjectState } = {}
	local host_root: { [string]: state.ProjectState } = {}
	local win_pid: { [string]: state.ProjectState } = {}
	local win_root: { [string]: state.ProjectState } = {}

	local saved_pid = state.projects_by_pid
	local saved_root = state.projects_by_root
	local saved_kv_get = tern.kv.get
	local saved_kv_set = tern.kv.set

	local function activate_host()
		state.projects_by_pid = host_pid
		state.projects_by_root = host_root
	end

	local function activate_window()
		state.projects_by_pid = win_pid
		state.projects_by_root = win_root
	end

	local function run_in_host<T>(fn: () -> T): T
		local p, r = state.projects_by_pid, state.projects_by_root
		activate_host()
		local ok, res = pcall(fn)
		state.projects_by_pid, state.projects_by_root = p, r
		if not ok then
			error(res, 0)
		end
		return res
	end

	local function run_in_window<T>(fn: () -> T): T
		local p, r = state.projects_by_pid, state.projects_by_root
		activate_window()
		local ok, res = pcall(fn)
		state.projects_by_pid, state.projects_by_root = p, r
		if not ok then
			error(res, 0)
		end
		return res
	end

	local function mem_exists(p: string): boolean
		local norm = path_util.normalize(p)
		if files[norm] ~= nil then
			return true
		end
		local prefix = norm .. "/"
		for k in pairs(files) do
			if k:sub(1, #prefix) == prefix then
				return true
			end
		end
		return false
	end

	local function mem_is_dir(p: string): boolean
		local norm = path_util.normalize(p)
		if files[norm] ~= nil then
			return false
		end
		local prefix = norm .. "/"
		for k in pairs(files) do
			if k:sub(1, #prefix) == prefix then
				return true
			end
		end
		return false
	end

	local function mem_read(p: string, _max_bytes: number?): string
		local norm = path_util.normalize(p)
		local content = files[norm]
		if content == nil then
			error("ENOENT: " .. norm)
		end
		return content
	end

	local function mem_write(p: string, content: string)
		files[path_util.normalize(p)] = content
	end

	local function mem_list(dir: string): { string }
		local norm = path_util.normalize(dir)
		local prefix = norm .. "/"
		local seen: { [string]: boolean } = {}
		local out: { string } = {}
		for k in pairs(files) do
			if k:sub(1, #prefix) == prefix then
				local rest = k:sub(#prefix + 1)
				local first = rest:match("^([^/]+)")
				if first and not seen[first] then
					seen[first] = true
					table.insert(out, first)
				end
			end
		end
		table.sort(out)
		return out
	end

	local mem_ops: store.FsOps = {
		exists = mem_exists,
		read = mem_read,
		write = mem_write,
		mkdir = function(_p: string) end,
		json_encode = tern.json.encode,
		json_decode = tern.json.decode,
		warn = function(msg: string)
			table.insert(warnings, msg)
		end,
	}

	local function mem_kv_get(key: string): any
		local raw = kv[key]
		if raw == nil then
			return nil
		end
		return tern.json.decode(tern.json.encode(raw))
	end

	local function mem_kv_set(key: string, val: any)
		if val == nil then
			kv[key] = nil
		else
			kv[key] = tern.json.decode(tern.json.encode(val))
		end
	end

	tern.kv.get = mem_kv_get
	tern.kv.set = mem_kv_set

	sync_host.reset()
	sync_client.reset()

	local function schedule_host_timer(ms: number, fn: () -> ())
		table.insert(timers, {
			due = now_ms + math.max(0, ms),
			fn = function()
				run_in_host(fn)
			end,
		})
	end

	run_in_host(function()
		sync_host.set_ports({
			home = function(): string
				return home
			end,
			data_dir = function(): string
				return data_dir
			end,
			projects_registry_path = function(): string
				return path_util.projects_registry_path(data_dir)
			end,
			create_id_allocator_storage = function(): id_allocator.IdAllocatorStoragePort
				local base = store.create_id_allocator_storage()
				return {
					read_global_next_id = function(dr: string?, _co: any?): number
						return base.read_global_next_id(dr or data_dir, mem_ops)
					end,
					write_global_next_id = function(n: number, dr: string?, _co: any?): (boolean, string?)
						return base.write_global_next_id(n, dr or data_dir, mem_ops)
					end,
					resolve_data_root = function(dr: string?): string
						return dr or data_dir
					end,
				}
			end,
			read_text = function(path: string, max_bytes: number?): (string?, string?)
				return store.read_text(path, max_bytes, mem_ops)
			end,
			write_text = function(path: string, content: string): (boolean, string?)
				return store.write_text(path, content, mem_ops)
			end,
			write_markdown = function(path: string, content: string): (boolean, string?)
				return store.write_text(path, content, mem_ops)
			end,
			file_exists = mem_exists,
			is_existing_dir = mem_is_dir,
			fs_list = mem_list,
			fs_read = mem_read,
			kv_set = mem_kv_set,
			process_run = function(_argv: any, _opts: any, cb: any)
				cb({ status = 1, stdout = "", stderr = "", timed_out = false }, nil)
			end,
			json_decode = tern.json.decode,
			json_encode_array = function(arr: { string }): string
				return tern.json.encode(tern.json.array(arr), true)
			end,
			timer = schedule_host_timer,
			now_ms = function(): number
				return now_ms
			end,
			today = function(): string
				return "2026-12-21"
			end,
			warn = function(msg: string)
				table.insert(warnings, msg)
			end,
			resolve_jsonl_paths_batch = omp.resolve_jsonl_paths_batch,
			read_first_line_titles_batch = omp.read_first_line_titles_batch,
		})
	end)

	-- 真实 JSON-RPC 传输桥：所有载荷经 encode -> decode 跨 VM 边界，且 Host 与 Window 各自持有独立 `state.projects_by_*`
	sync_client.set_transport(function(cx, payload, on_reply)
		local wire_req = tern.json.decode(tern.json.encode(payload))
		local replied = false
		local ev = {
			data = wire_req,
			reply = function(_self: any, ans: any)
				if replied then
					return
				end
				replied = true
				local wire_ans = if ans ~= nil then tern.json.decode(tern.json.encode(ans)) else nil
				run_in_window(function()
					on_reply(wire_ans, nil, cx)
				end)
			end,
		}
		local sync_ans = run_in_host(function()
			return sync_host.handle_message(ev, nil)
		end)
		if not replied and sync_ans ~= nil then
			replied = true
			local wire_ans = tern.json.decode(tern.json.encode(sync_ans))
			run_in_window(function()
				on_reply(wire_ans, nil, cx)
			end)
		end
		return true
	end)

	local function drain_timers(max_steps: number?)
		local limit = max_steps or 50
		local step = 0
		while step < limit do
			local best_idx: number? = nil
			for i, t in ipairs(timers) do
				if t.due <= now_ms then
					if best_idx == nil or t.due < timers[best_idx].due then
						best_idx = i
					end
				end
			end
			if best_idx == nil then
				break
			end
			local item = table.remove(timers, best_idx) :: { due: number, fn: () -> () }
			step += 1
			item.fn()
		end
	end

	local function advance_ms(delta: number)
		now_ms += delta
		drain_timers(100)
	end

	local function cleanup()
		sync_host.reset()
		sync_client.reset()
		state.projects_by_pid = saved_pid
		state.projects_by_root = saved_root
		tern.kv.get = saved_kv_get
		tern.kv.set = saved_kv_set
		bootstrap.install_runtime_ports()
	end

	return {
		files = files,
		kv = kv,
		warnings = warnings,
		now = now_ms,
		timers = timers,
		host_pid = host_pid,
		host_root = host_root,
		win_pid = win_pid,
		win_root = win_root,
		data_dir = data_dir,
		home = home,
		root = root,
		run_in_host = run_in_host,
		run_in_window = run_in_window,
		drain_timers = drain_timers,
		advance_ms = advance_ms,
		cleanup = cleanup,
	}
end

local function make_window_mirror(env: MemEnv): state.ProjectState
	local cfg_raw = env.files[path_util.config_in_cwd(env.root)]
	local cfg = assert(config.load_config(env.root, env.home, function()
		return cfg_raw
	end, tern.json.decode))
	return env.run_in_window(function(): state.ProjectState
		local proj = state.new_project_state(cfg, env.data_dir)
		state.register_project(proj)
		return proj
	end)
end

-- ============================================================================
-- 用例 1：同 Host VM 内存直连端口（快照、订阅、单卡/批量直写、CAS 冲突、删卡、手动扫描）
-- ============================================================================

test("In-VM direct ports: snapshot, subscribe_tasks, mutate/batch/delete_card_direct, trigger_scan_direct", function()
	local env = make_dual_vm_env(
		'{"name":"Demo","sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md"}}',
		{
			["/mock/proj/notes/Tasks.md"] = table.concat({
				"- [ ] Direct write task A 🆔 A1 #backend",
				"- [ ] Direct write task B 🆔 A2 #frontend",
			}, "\n") .. "\n",
		}
	)
	local ok_run, run_err = pcall(function()
		local pid = path_util.compute_pid(env.root)
		local notified_pids: { string } = {}
		local listener = function(changed_pid: string)
			table.insert(notified_pids, changed_pid)
		end

		env.run_in_host(function()
			sync_host.subscribe_tasks(listener)
			-- 首次获取快照自动触发冷启动扫描
			local cold_snap = sync_host.get_project_tasks_snapshot(pid, env.root)
			assert_eq(cold_snap.missing_config, false, "valid config not missing")
			assert_eq(cold_snap.config_error, nil, "no config error")
		end)
		env.advance_ms(200)

		env.run_in_host(function()
			local snap = sync_host.get_project_tasks_snapshot(pid, env.root)
			assert_eq(snap.has_scanned, true, "cold snapshot triggered initial scan")
			assert(snap.src_map["a1"] ~= nil, "A1 loaded in src_map")
			assert(snap.src_map["a2"] ~= nil, "A2 loaded in src_map")
			assert_eq(#snap.available_tags, 2, "available_tags collected")
			assert(#notified_pids >= 1, "subscribe_tasks fired on scan commit")

			-- 单卡直写：改标题、优先级与备注
			local count_before_mut = #notified_pids
			local mut = sync_host.mutate_card_direct(pid, env.root, "a1", {
				clean_title = "Direct write task A (edited)",
				expected_clean_title = "Direct write task A",
				priority = "2",
				notes = "Direct note line",
			})
			assert_eq(mut.ok, true, "mutate_card_direct ok: " .. tostring(mut.err))
			assert_eq(mut.conflict, false, "no CAS conflict")
			assert(mut.card ~= nil and mut.card.clean_title == "Direct write task A (edited)", "card updated in memory")
			assert(#notified_pids > count_before_mut, "subscribe_tasks fired on mutate_card_direct")

			local disk_after_mut = env.files["/mock/proj/notes/Tasks.md"] or ""
			assert(disk_after_mut:find("Direct write task A (edited)", 1, true) ~= nil, "title written to source note")
			assert(disk_after_mut:find("⏫", 1, true) ~= nil, "priority emoji written to source note")
			assert(disk_after_mut:find("Direct note line", 1, true) ~= nil, "notes written to source note")

			-- CAS 冲突拦截：传入过期的 expected_clean_title
			local conflict_res = sync_host.mutate_card_direct(pid, env.root, "a1", {
				clean_title = "Stale overwrite",
				expected_clean_title = "Direct write task A",
			})
			assert_eq(conflict_res.ok, false, "CAS mismatch rejected")
			assert_eq(conflict_res.conflict, true, "CAS conflict flag set")
			assert(
				(env.files["/mock/proj/notes/Tasks.md"] or ""):find("Stale overwrite", 1, true) == nil,
				"stale overwrite not written"
			)

			-- 批量直写：同时修改 A1 与 A2 优先级
			local batch = sync_host.batch_mutate_cards_direct(pid, env.root, {
				{ id_key = "a1", patch = { priority = "1" } },
				{ id_key = "a2", patch = { priority = "4" } },
			})
			assert_eq(batch.ok, true, "batch_mutate_cards_direct ok: " .. tostring(batch.err))
			assert_eq(#batch.applied_ids, 2, "batch applied 2 cards")
			assert_eq(#batch.conflict_ids, 0, "batch 0 conflicts")
			local snap_after_batch = sync_host.get_project_tasks_snapshot(pid, env.root)
			assert_eq(snap_after_batch.src_map["a1"].priority, "1", "A1 priority updated")
			assert_eq(snap_after_batch.src_map["a2"].priority, "4", "A2 priority updated")

			-- 直调删除 A2
			local del = sync_host.delete_card_direct(pid, env.root, "a2")
			assert_eq(del.ok, true, "delete_card_direct ok: " .. tostring(del.err))
			local snap_after_del = sync_host.get_project_tasks_snapshot(pid, env.root)
			assert_eq(snap_after_del.src_map["a2"], nil, "A2 removed from memory snapshot")
			assert(
				(env.files["/mock/proj/notes/Tasks.md"] or ""):find("🆔 A2", 1, true) == nil,
				"A2 removed from source note"
			)

			-- 外部写入新任务后通过 trigger_scan_direct 触发扫描刷新
			env.files["/mock/proj/notes/Tasks.md"] = (env.files["/mock/proj/notes/Tasks.md"] or "")
				.. "- [ ] External new task 🆔 A3 #ops\n"
			local scan_done = false
			local ok_t, err_t = sync_host.trigger_scan_direct(pid, env.root, function(_res)
				scan_done = true
			end)
			assert_eq(ok_t, true, "trigger_scan_direct accepted: " .. tostring(err_t))
			env.advance_ms(200)
			assert_eq(scan_done, true, "trigger_scan_direct callback fired")
			local snap_after_scan = sync_host.get_project_tasks_snapshot(pid, env.root)
			assert(snap_after_scan.src_map["a3"] ~= nil, "A3 discovered by trigger_scan_direct")

			-- 退订后不再接收回调
			sync_host.unsubscribe_tasks(listener)
			local count_after_unsub = #notified_pids
			sync_host.mutate_card_direct(pid, env.root, "a3", { lane = "Doing" })
			assert_eq(#notified_pids, count_after_unsub, "unsubscribed listener not called")
		end)
	end)
	env.cleanup()
	if not ok_run then
		error(run_err, 0)
	end
end)

-- ============================================================================
-- 用例 2：Window RPC register_project + sync_now + get_card_detail + KV_SYNC_STATE 紧凑摘要
-- ============================================================================

test("E2E JSON-RPC: register_project + sync_now + get_card_detail updates KV_SYNC_STATE & Window mirror", function()
	local sid1 = "11111111-1111-4111-8111-111111111111"
	local env = make_dual_vm_env(
		'{"name":"Demo","sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md"}}',
		{
			["/mock/proj/notes/Tasks.md"] = table.concat({
				"- [ ] Ship host sync engine 🆔 tb-001 #core",
				"  💬 " .. sid1 .. " Host sync session",
				"- [/] Auto task ⚡ 🛫 2026-12-20 🆔 tb-002 #backend",
			}, "\n") .. "\n",
		}
	)
	local ok_run, run_err = pcall(function()
		local win_proj = make_window_mirror(env)
		assert_eq(next(win_proj.src_map), nil, "Window mirror starts with empty src_map")

		local reg_ok = false
		env.run_in_window(function()
			sync_client.register_project(env.root, nil, function(ok, _summary, err)
				assert_eq(err, nil, "register_project err")
				reg_ok = ok
			end)
		end)
		assert_eq(reg_ok, true, "register_project succeeded")

		local scan_done = false
		env.run_in_window(function()
			sync_client.sync_now(win_proj, nil, function(res)
				scan_done = true
				assert_eq(res.scan_incomplete, false, "sync_now completed cleanly")
			end)
		end)
		env.advance_ms(200)
		assert_eq(scan_done, true, "sync_now completed via async reply")

		env.run_in_host(function()
			local host_snap = sync_host.get_project_tasks_snapshot(win_proj.cfg.pid, env.root)
			local host_count = 0
			for _ in pairs(host_snap.src_map) do
				host_count += 1
			end
			assert_eq(host_count, 2, "Host authoritative src_map contains 2 source tasks")
		end)

		-- 验证 KV_SYNC_STATE 已发布紧凑摘要
		local kv_state = env.kv[const.KV_SYNC_STATE]
		assert(type(kv_state) == "table" and type(kv_state.projects) == "table", "KV_SYNC_STATE published")
		local kv_summary = kv_state.projects[win_proj.cfg.pid]
		assert(type(kv_summary) == "table", "KV_SYNC_STATE contains project summary")
		assert_eq(kv_summary.has_scanned, true, "KV summary has_scanned")
		assert_eq(kv_summary.linked_sessions[sid1], "tb-001", "KV summary linked_sessions")

		-- 验证 Window 镜像无需解析文件即可查询会话关联、泳道与自动启动候选
		local excluded, owners = sync_client.collect_linked_session_ids(win_proj, nil, nil)
		local found_lane, lane_val = status.find_task_lane_in_project(win_proj :: any, "tb-001")
		assert_eq(excluded[sid1], true, "linked session reflected in Window mirror")
		assert_eq(owners[sid1], "tb-001", "linked session owner reflected in Window mirror")
		assert_eq(found_lane, true, "status.find_task_lane_in_project resolves from card_lanes")
		assert_eq(lane_val, "Backlog", "tb-001 lane is Backlog")

		local auto_cards = sync_client.get_auto_start_cards(win_proj)
		assert(auto_cards ~= nil and #auto_cards == 1, "auto_start candidate projected to Window mirror")
		assert_eq(auto_cards[1].id_key, "tb-002", "auto_start card id_key")

		-- 验证 get_card_detail 拉取完整 SourceTask 与 available_tags
		local detail_task: any = nil
		env.run_in_window(function()
			sync_client.get_card_detail(win_proj, "tb-001", nil, function(src_task)
				detail_task = src_task
			end)
		end)
		assert(detail_task ~= nil, "get_card_detail returned SourceTask")
		assert_eq(detail_task.clean_title, "Ship host sync engine", "detail clean_title")
		assert_eq(detail_task.path, "/mock/proj/notes/Tasks.md", "detail source path")
		local cached_tags = sync_client.get_cached_available_tags(win_proj)
		assert(cached_tags ~= nil and #cached_tags == 2, "get_card_detail cached available_tags")

		-- 稳态下再次请求 get_card_detail（known_rev 命中且已缓存标签）应跳过全量 summary 与 available_tags 构造
		local fast_reply: any = nil
		env.run_in_host(function()
			fast_reply = sync_host.handle_message({
				data = {
					kind = const.SYNC_ENGINE_KIND,
					op = "get_card_detail",
					pid = win_proj.cfg.pid,
					root = win_proj.cfg.root,
					id_key = "tb-001",
					known_rev = kv_summary.rev,
					need_tags = false,
				},
			}, nil)
		end)
		assert(type(fast_reply) == "table" and fast_reply.ok == true, "fast get_card_detail succeeded")
		assert(fast_reply.src_task ~= nil and fast_reply.src_task.id_key == "tb-001", "fast get_card_detail returned src_task")
		assert_eq(fast_reply.summary, nil, "fast get_card_detail skipped redundant summary build")
		assert_eq(fast_reply.available_tags, nil, "fast get_card_detail skipped redundant tag scan")
	end)
	env.cleanup()
	if not ok_run then
		error(run_err, 0)
	end
end)

-- ============================================================================
-- 用例 3：Window RPC 单写者直写（create / mutate / batch_mutate / delete）+ 脏缓冲保护 + inbox_path 门禁
-- ============================================================================

test("E2E JSON-RPC: create, mutate, batch_mutate, delete write source note directly & update KV_SYNC_STATE", function()
	local inbox_path = "/mock/proj/notes/Inbox.md"
	local env = make_dual_vm_env(
		'{"name":"Demo","sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md"}}',
		{
			[inbox_path] = "# Inbox\n",
		}
	)
	local ok_run, run_err = pcall(function()
		local win_proj = make_window_mirror(env)
		local docs_writes: { string } = {}
		local docs_saves: { string } = {}
		local dirty_buffer_text = "# Inbox\n- [ ] User unsaved local draft in open file editor\n"

		local fake_cx_dirty: any = {
			session = {
				panes = function()
					return { { pane = 10, kind = "file", path = inbox_path, dirty = true } }
				end,
			},
			docs = {
				write = function(_self: any, p: string, content: string)
					table.insert(docs_writes, p)
					dirty_buffer_text = content
					return {
						next = function(_s: any, cb: any)
							cb(nil, nil, nil)
						end,
					}
				end,
				save = function(_self: any, p: string)
					table.insert(docs_saves, p)
					env.files[path_util.normalize(p)] = dirty_buffer_text
				end,
			},
		}

		local created_id_key: string? = nil
		env.run_in_window(function()
			sync_client.create_card(win_proj, {
				clean_title = "Implement host writer",
				lane = "Ready",
				priority = "2",
			}, fake_cx_dirty, function(ok_c, err_c, new_card)
				assert_eq(ok_c, true, "create_card ok: " .. tostring(err_c))
				assert(new_card ~= nil and new_card.id_key ~= nil, "new_card returned")
				created_id_key = new_card.id_key
			end)
		end)
		assert(created_id_key ~= nil, "created_id_key assigned")
		assert(
			(env.files[inbox_path] or ""):find("Implement host writer", 1, true) ~= nil,
			"create_card wrote directly into sync.inbox_path"
		)
		assert_eq(#docs_writes, 0, "Host write never triggers cx.docs:write")
		assert_eq(#docs_saves, 0, "Host write never triggers cx.docs:save")
		assert(
			dirty_buffer_text:find("User unsaved local draft", 1, true) ~= nil,
			"unsaved dirty buffer preserved"
		)

		-- 改泳道为 Doing + 绑定会话
		local sid2 = "22222222-2222-4222-8222-222222222222"
		local mut_ok = false
		env.run_in_window(function()
			sync_client.mutate_card(win_proj, created_id_key :: string, {
				lane = "Doing",
				session_link_upsert = { session_id = sid2, title = "Worker session" },
			}, fake_cx_dirty, function(ok_m)
				mut_ok = ok_m
			end)
		end)
		assert_eq(mut_ok, true, "mutate_card succeeded")
		assert_eq(sync_client.lookup_card_lane(win_proj, created_id_key :: string), "Doing", "mirror lane updated to Doing")
		assert_eq(
			env.kv[const.KV_SYNC_STATE].projects[win_proj.cfg.pid].card_lanes[created_id_key :: string].lane,
			"Doing",
			"KV_SYNC_STATE lane updated to Doing"
		)

		-- 批量改优先级
		local batch_applied = 0
		env.run_in_window(function()
			sync_client.batch_mutate_cards(win_proj, {
				{ id_key = created_id_key :: string, patch = { priority = "1" } },
			}, fake_cx_dirty, function(ok_b, _err, applied_ids)
				assert_eq(ok_b, true, "batch_mutate_cards ok")
				batch_applied = #applied_ids
			end)
		end)
		assert_eq(batch_applied, 1, "batch_mutate_cards applied 1 card")
		assert((env.files[inbox_path] or ""):find("🔺", 1, true) ~= nil, "highest priority written to Inbox.md")

		-- 删除卡片
		local del_ok = false
		env.run_in_window(function()
			sync_client.delete_card(win_proj, created_id_key :: string, fake_cx_dirty, function(res)
				del_ok = res.ok and res.not_found ~= true
			end)
		end)
		assert_eq(del_ok, true, "delete_card succeeded")
		assert(
			(env.files[inbox_path] or ""):find("Implement host writer", 1, true) == nil,
			"deleted card removed from Inbox.md"
		)
		assert_eq(#docs_writes, 0, "all Host mutations kept docs_writes == 0")
		assert_eq(#docs_saves, 0, "all Host mutations kept docs_saves == 0")
	end)
	env.cleanup()
	if not ok_run then
		error(run_err, 0)
	end
end)

-- ============================================================================
-- 用例 4：R-01 双 VM 缓存失效（apply_summary 清空旧 src_map/tags + get_card_detail 权威空响应）
-- ============================================================================

test("R-01: apply_summary clears stale cache on rev advance and get_card_detail handles authoritative nil", function()
	local note_path = "/mock/proj/notes/Tasks.md"
	local env = make_dual_vm_env(
		'{"name":"Demo","sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md"}}',
		{
			[note_path] = "- [ ] Cached card 🆔 C1 #alpha\n- [/] Auto card ⚡ 🛫 2026-12-20 🆔 C2 #beta\n",
		}
	)
	local ok_run, run_err = pcall(function()
		local win_proj = make_window_mirror(env)
		env.run_in_window(function()
			sync_client.sync_now(win_proj, nil, function() end)
		end)
		env.advance_ms(200)

		-- 拉取 C1 写入本地缓存，同时缓存 available_tags
		local got_ok: boolean? = nil
		env.run_in_window(function()
			sync_client.get_card_detail(win_proj, "c1", nil, function(st, _cx, ok)
				got_ok = ok
				assert(st ~= nil and st.id_key == "c1", "c1 cached in win_proj")
			end)
		end)
		assert_eq(got_ok, true, "get_card_detail ok=true for existing card")
		assert(win_proj.src_map["c1"] ~= nil, "c1 present in Window src_map")
		assert(sync_client.get_cached_available_tags(win_proj) ~= nil, "available_tags cached")

		-- Host 侧删除 C1 并推进 rev -> Window poll_kv_updates 收到更高 rev 后必须清空旧 src_map 与 available_tags，并重建 auto_start
		env.run_in_host(function()
			local del = sync_host.delete_card_direct(win_proj.cfg.pid, env.root, "c1")
			assert_eq(del.ok, true, "host deleted c1")
		end)
		env.run_in_window(function()
			local updated = sync_client.poll_kv_updates(nil)
			assert_eq(updated, true, "poll_kv_updates applied newer rev")
		end)
		assert_eq(win_proj.src_map["c1"], nil, "stale c1 cleared from Window src_map on rev advance")
		assert(win_proj.src_map["c2"] ~= nil, "auto_start card c2 rebuilt on rev advance")
		assert_eq(sync_client.get_cached_available_tags(win_proj), nil, "stale available_tags invalidated on rev advance")

		-- 人为塞入旧缓存 c1，再调用 get_card_detail -> Host 返回权威 ok=true, src_task=nil，必须清理旧缓存并回传 (nil, cx, true)
		win_proj.src_map["c1"] = win_proj.src_map["c2"]
		local nil_task: any = "unset"
		local nil_ok: boolean? = nil
		env.run_in_window(function()
			sync_client.get_card_detail(win_proj, "c1", nil, function(st, _cx, ok)
				nil_task = st
				nil_ok = ok
			end)
		end)
		assert_eq(nil_task, nil, "authoritative empty response returns nil task")
		assert_eq(nil_ok, true, "authoritative empty response passes ok=true")
		assert_eq(win_proj.src_map["c1"], nil, "authoritative empty response purges stale local cache")
	end)
	env.cleanup()
	if not ok_run then
		error(run_err, 0)
	end
end)

-- ============================================================================
-- 用例 5：R-18 Fail-Closed（Host 模式下未派发 RPC 绝不回退 Window 本地写盘）
-- ============================================================================

test("R-18: fail-closed rejects undispatched mutations when host_mode_enabled without falling back to local source_sync", function()
	local note_path = "/mock/proj/notes/Tasks.md"
	local initial_md = "- [ ] Guarded card 🆔 G1 #core\n"
	local env = make_dual_vm_env(
		'{"name":"Demo","sync":{"scan_paths":["notes"],"inbox_path":"notes/Tasks.md"}}',
		{
			[note_path] = initial_md,
		}
	)
	local ok_run, run_err = pcall(function()
		local win_proj = make_window_mirror(env)
		-- 注入总是返回 false（未派发）的 transport，模拟 host_mode_enabled 且 cx.hosts:send 不可用
		sync_client.set_transport(function(_cx, _payload, _on_reply)
			return false
		end)

		local mut_ok: boolean? = nil
		local mut_err: string? = nil
		env.run_in_window(function()
			sync_client.mutate_card(win_proj, "g1", { lane = "Doing" }, nil, function(ok, err)
				mut_ok = ok
				mut_err = err
			end)
		end)
		assert_eq(mut_ok, false, "mutate_card fails closed")
		assert(mut_err ~= nil and mut_err ~= "", "mutate_card reports error")

		local batch_ok: boolean? = nil
		env.run_in_window(function()
			sync_client.batch_mutate_cards(win_proj, { { id_key = "g1", patch = { priority = "1" } } }, nil, function(ok)
				batch_ok = ok
			end)
		end)
		assert_eq(batch_ok, false, "batch_mutate_cards fails closed")

		local create_ok: boolean? = nil
		env.run_in_window(function()
			sync_client.create_card(win_proj, { clean_title = "Should not write" }, nil, function(ok)
				create_ok = ok
			end)
		end)
		assert_eq(create_ok, false, "create_card fails closed")

		local comp_ok: boolean? = nil
		env.run_in_window(function()
			sync_client.complete_card(win_proj, "g1", nil, nil, function(res)
				comp_ok = res.ok
			end)
		end)
		assert_eq(comp_ok, false, "complete_card fails closed")

		local del_ok: boolean? = nil
		env.run_in_window(function()
			sync_client.delete_card(win_proj, "g1", nil, function(res)
				del_ok = res.ok
			end)
		end)
		assert_eq(del_ok, false, "delete_card fails closed")

		local res_errs = 0
		env.run_in_window(function()
			sync_client.resolve_conflicts(win_proj, {}, nil, function(res)
				res_errs = #res.errors
			end)
		end)
		assert(res_errs > 0, "resolve_conflicts fails closed with error")

		local detail_ok: boolean? = nil
		env.run_in_window(function()
			sync_client.get_card_detail(win_proj, "g1", nil, function(st, _cx, ok)
				assert_eq(st, nil, "get_card_detail returns nil when undispatched in host mode")
				detail_ok = ok
			end)
		end)
		assert_eq(detail_ok, false, "get_card_detail passes ok=false when undispatched in host mode")

		-- 验证源文件纹丝未动
		assert_eq(env.files[note_path], initial_md, "source file untouched under fail-closed")
	end)
	env.cleanup()
	if not ok_run then
		error(run_err, 0)
	end
end)

-- ============================================================================
-- 用例 6：R-05 SM05 标题自愈走共享 source_sync，读取 r.path 并保留 worktree_branch
-- ============================================================================

test("R-05: sync_host.heal_untitled_links_for_project reads r.path and writes healed title via shared source_sync", function()
	local sid = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
	local note_path = "/mock/proj/notes/Tasks.md"
	local cwd_slug = omp.encode_cwd("/mock/proj", "/mock/home")
	local session_file = "/mock/home/.omp/agent/sessions/" .. cwd_slug .. "/2026-12-21T10-00-00_" .. sid .. ".jsonl"
	local env = make_dual_vm_env(
		'{"name":"Demo","sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md"}}',
		{
			[note_path] = "- [ ] Heal title test 🆔 H1\n  💬 " .. sid .. "\n",
			[session_file] = '{"type":"title","title":"  Healed Title From JSONL  "}\n',
		}
	)
	local ok_run, run_err = pcall(function()
		local pid = path_util.compute_pid(env.root)
		env.run_in_host(function()
			sync_host.get_project_tasks_snapshot(pid, env.root)
		end)
		env.advance_ms(200)

		local disk_after = env.files[note_path] or ""
		assert(
			disk_after:find("💬 " .. sid .. " Healed Title From JSONL", 1, true) ~= nil,
			"sync_host healed untitled session link via r.path: " .. disk_after
		)
	end)
	env.cleanup()
	if not ok_run then
		error(run_err, 0)
	end
end)

-- ============================================================================
-- 用例 7：R-08 坏配置/删配置不静默吞错、拦住扫描与清理，并驱动 Window 配置热同步
-- ============================================================================

test("R-08: deleted or corrupt board.json marks fault, blocks scan/clean, and notifies Window config sync", function()
	local cfg_path = path_util.config_in_cwd("/mock/proj")
	local note_path = "/mock/proj/notes/Tasks.md"
	local env = make_dual_vm_env(
		'{"name":"Demo","sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md"}}',
		{
			[note_path] = "- [ ] Task 1 🆔 T1\n",
		}
	)
	local ok_run, run_err = pcall(function()
		local win_proj = make_window_mirror(env)
		local config_change_events = 0
		sync_client.set_hooks({
			on_config_changed = function(_proj, _summary)
				config_change_events += 1
			end,
		})

		env.run_in_window(function()
			sync_client.sync_now(win_proj, nil, function() end)
		end)
		env.advance_ms(200)
		local initial_cfg_events = config_change_events

		-- 外部写坏 .tern/mdboard.json -> 不静默返回旧 existing，快照暴露 config_error，扫描与清理均被拦截
		env.files[cfg_path] = "{ broken json"
		env.run_in_host(function()
			local snap = sync_host.get_project_tasks_snapshot(win_proj.cfg.pid, env.root)
			assert_eq(snap.missing_config, false, "corrupt file is not missing_config")
			assert(snap.config_error ~= nil and snap.scan_paths_error ~= nil, "corrupt config exposes error")
			local ok_scan, scan_err = sync_host.trigger_scan_direct(win_proj.cfg.pid, env.root)
			assert_eq(ok_scan, false, "trigger_scan_direct blocked on corrupt config")
			assert(scan_err ~= nil, "trigger_scan_direct returns error")
			local plan, plan_err = sync_host.plan_clean_done_direct(win_proj.cfg.pid, env.root)
			assert_eq(plan, nil, "plan_clean_done_direct blocked on corrupt config")
			assert(plan_err ~= nil, "plan_clean_done_direct returns error")
		end)

		-- Window 轮询 KV 收到新 config_sig/config_error 触发配置刷新回调
		env.run_in_window(function()
			sync_client.poll_kv_updates(nil)
		end)
		assert(config_change_events > initial_cfg_events, "Window notified of config change on corruption")

		-- 外部删除 .tern/mdboard.json -> 快照暴露 missing_config = true
		env.files[cfg_path] = nil
		env.run_in_host(function()
			local snap = sync_host.get_project_tasks_snapshot(win_proj.cfg.pid, env.root)
			assert_eq(snap.missing_config, true, "deleted config marks missing_config=true")
		end)

		-- 恢复合法 .tern/mdboard.json（修改 scan_interval）-> 自动清除故障并推进 config_sig
		local events_before_fix = config_change_events
		env.files[cfg_path] = '{"name":"Demo","sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md","scan_interval":"10m"}}'
		env.run_in_host(function()
			local snap = sync_host.get_project_tasks_snapshot(win_proj.cfg.pid, env.root)
			assert_eq(snap.missing_config, false, "restored config clears missing_config")
			assert_eq(snap.config_error, nil, "restored config clears config_error")
		end)
		env.run_in_window(function()
			sync_client.poll_kv_updates(nil)
		end)
		assert(config_change_events > events_before_fix, "Window notified again when config restored")
	end)
	env.cleanup()
	if not ok_run then
		error(run_err, 0)
	end
end)

-- ============================================================================
-- 用例 8：R-19 扫描态推进 rev、跨重载单调 rev、sync_now 失败复位 Idle 并展示真实错误 Toast
-- ============================================================================

test("R-19: scanner on_state_changed bumps rev for target pid, reload keeps rev monotonic, and sync_now failure resets Idle with error toast", function()
	local env = make_dual_vm_env(
		'{"name":"Demo","sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md"}}',
		{
			["/mock/proj/notes/Tasks.md"] = "- [ ] Scan task 🆔 S1\n",
		}
	)
	local ok_run, run_err = pcall(function()
		-- 预置历史 KV_SYNC_STATE.rev = 50 -> sync_host.start() 后 global_rev 必须 >= 50
		env.kv[const.KV_SYNC_STATE] = { rev = 50, updated_ms = 1, projects = {} }
		env.run_in_host(function()
			sync_host.start()
		end)
		assert(env.kv[const.KV_SYNC_STATE].rev >= 50, "sync_host.start preserves monotonic rev from KV")

		local win_proj = make_window_mirror(env)
		local other_root = "/mock/other"
		env.files[path_util.config_in_cwd(other_root)] =
			'{"name":"Other","sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md"}}'
		env.files["/mock/other/notes/Tasks.md"] = "- [ ] Other task 🆔 O1\n"

		local notified: { string } = {}
		env.run_in_host(function()
			local host_proj = assert(sync_host.register_or_refresh_project(env.root))
			local other_proj = assert(sync_host.register_or_refresh_project(other_root))
			sync_host.subscribe_tasks(function(pid: string)
				table.insert(notified, pid)
			end)
			local rev_before = env.kv[const.KV_SYNC_STATE].rev
			-- 触发主项目扫描 -> 进入 Walking 时 scanner.on_state_changed(proj) 立即推进 rev 且仅通知目标 pid
			local ok_t, err_t = sync_host.trigger_scan_direct(host_proj.cfg.pid, env.root)
			assert_eq(ok_t, true, "trigger_scan_direct accepted: " .. tostring(err_t))
			assert(env.kv[const.KV_SYNC_STATE].rev > rev_before, "Walking state transition bumps KV rev")
			assert(#notified >= 1, "target project listener notified on state change")
			for _, npid in ipairs(notified) do
				assert(npid ~= other_proj.cfg.pid, "unrelated project listener not notified")
			end
		end)
		env.advance_ms(200)

		-- 模拟 sync_now RPC 失败 -> 复位 scanner_state = Idle，commands.run_scan_for_project 弹 error Toast
		sync_client.set_transport(function(cx, _payload, on_reply)
			on_reply({ ok = false, err = "disk read timeout" }, nil, cx)
			return true
		end)
		local toasts: { { level: string, title: string, detail: string } } = {}
		local fake_cx: any = {
			toast = function(_self: any, level: string, title: string, detail: string)
				table.insert(toasts, { level = level, title = title, detail = detail })
			end,
		}
		state.set_scanner_state(win_proj, "Walking")
		command_env.set_hooks({
			register_or_refresh_project = function() return win_proj, nil end,
			resolve_active_project = function() return win_proj end,
			run_project_scan = function(proj, cx, on_done)
				sync_client.sync_now(proj, cx, on_done :: any)
			end,
			draft_manager = {
				snapshot_candidate_dirs = function() return {} end,
				register_draft = function() end,
				on_pane_session_file = function() return false end,
			},
		})
		env.run_in_window(function()
			commands.run_scan_for_project(fake_cx, win_proj)
		end)
		assert_eq(win_proj.scanner_state, "Idle", "sync_now failure resets scanner_state to Idle")
		assert_eq(#toasts, 1, "one toast emitted on sync_now failure")
		assert_eq(toasts[1].level, "error", "real error toast emitted instead of fake incomplete warning")
		assert_eq(toasts[1].detail, "disk read timeout", "real error message surfaced")
	end)
	env.cleanup()
	if not ok_run then
		error(run_err, 0)
	end
end)

-- ============================================================================
-- 用例 9：R-20 orchestrator.start 防御性拷贝 early_exits，外部清空不影响回放
-- ============================================================================

test("R-20: orchestrator.start clones early_exits so clearing caller table does not drop events", function()
	local orig_on_process_exit = orchestrator.on_process_exit
	local orig_timer = (tern :: any).timer
	local orig_proc_run = (tern :: any).process and (tern :: any).process.run
	local orig_route = (tern :: any).route
	local orig_chrome = (tern :: any).chrome
	local fs_port = cmd_ports.fs()
	local orig_reg_path_fn = fs_port.projects_registry_path
	local orig_write_text_fn = fs_port.write_text
	local tmp_reg = "/tmp/tern-board-r20-projects.json"
	tern.fs.write(tmp_reg, '["/tmp/tern-board-r20-nonexistent"]\n')

	local replayed: { number } = {}
	local deferred_timers: { () -> () } = {}
	local t_any: any = tern
	local ok_run, run_err = pcall(function()
		orchestrator.on_process_exit = function(ev: any, _cx: any)
			table.insert(replayed, ev.pid)
		end
		t_any.timer = function(_ms: number, fn: () -> ())
			table.insert(deferred_timers, fn)
		end
		if t_any.process then
			t_any.process.run = function() end
		end
		t_any.route = nil
		t_any.chrome = nil
		fs_port.projects_registry_path = function(): string
			return tmp_reg
		end
		fs_port.write_text = function(): (boolean, string?)
			return true, nil
		end

		local early: { any } = { { pid = 4242, status = 0 } }
		orchestrator.start(nil, early)
		-- 在异步 load_persisted_projects 完成前模拟调用方立即清空传入表
		table.clear(early)
		assert(#deferred_timers >= 1, "phased load deferred finalize onto timer")

		-- 驱动异步启动分片完成并回放 early_exits
		local steps = 0
		while #deferred_timers > 0 and steps < 10 and #replayed == 0 do
			steps += 1
			local fn = table.remove(deferred_timers, 1) :: () -> ()
			fn()
		end
		assert_eq(#replayed, 1, "early_exits replayed even after caller cleared table")
		assert_eq(replayed[1], 4242, "replayed expected pid")
	end)

	orchestrator.on_process_exit = orig_on_process_exit
	t_any.timer = orig_timer
	if t_any.process and orig_proc_run then
		t_any.process.run = orig_proc_run
	end
	t_any.route = orig_route
	t_any.chrome = orig_chrome
	fs_port.projects_registry_path = orig_reg_path_fn
	fs_port.write_text = orig_write_text_fn
	pcall(tern.fs.remove, tmp_reg)
	sync_client.reset()
	bootstrap.install_runtime_ports()
	if not ok_run then
		error(run_err, 0)
	end
end)

test("dual-VM RPC list_linkable_tasks filters Done/Callout/other-repo tag_sessions, sorts via compare_cards, and mutate_card enforces advance_to_doing/Callout/unique-session/auto-tag", function()
	local cfg_json = tern.json.encode({
		sync = {
			inbox_path = "TASKS.md",
			scan_interval = "5m",
		},
		agent = {
			cwd = ".",
			tag_sessions = {
				["#frontend"] = { session = "web", cwd = "/mock/web" },
				["#backend"] = { session = "api", cwd = "/mock/api" },
			},
		},
	})
	local tasks_md = table.concat({
		"- [ ] Backlog untagged high 📅 2026-12-28 ⏫ 🆔 1",
		"- [<] Ready frontend urgent 📅 2026-12-25 #frontend 🆔 2",
		"- [/] Doing backend task #backend 🆔 3",
		"- [?] Review frontend multi-session #frontend 🆔 4",
		"    💬 aaaaaaaa-1111-4111-8111-111111111111 Existing chat",
		"- [x] Done frontend task ✅ 2026-12-20 #frontend 🆔 5",
		"> - [ ] Callout frontend task #frontend 🆔 6",
		"- [ ] Conflicting repo task #frontend #backend 🆔 7",
	}, "\n") .. "\n"

	local env = make_dual_vm_env(cfg_json, {
		["/mock/proj/TASKS.md"] = tasks_md,
	})

	local ok_run, run_err = pcall(function()
		local win_proj = make_window_mirror(env)

		-- Host 扫描落内存快照
		local scanned = false
		env.run_in_window(function()
			sync_client.sync_now(win_proj :: state.ProjectState, nil, function()
				scanned = true
			end)
		end)
		env.drain_timers(20)
		assert(scanned, "initial dual-VM scan completed")

		-- 1. 从 /mock/web 目录拉取候选任务：仅返回 2 (due 12-25)、1 (due 12-28)、4 (无 due)；排除 3(#backend)、5(Done)、6(Callout)、7(conflict)
		local list_res: cmd_ports.ListLinkableTasksResult? = nil
		env.run_in_window(function()
			sync_client.list_linkable_tasks(win_proj :: state.ProjectState, "/mock/web", nil, function(res)
				list_res = res
			end)
		end)
		assert(list_res ~= nil and (list_res :: any).ok == true, "list_linkable_tasks RPC succeeded")
		local tasks = (list_res :: cmd_ports.ListLinkableTasksResult).tasks
		assert_eq((list_res :: cmd_ports.ListLinkableTasksResult).has_scanned, true, "has_scanned reported true")
		assert_eq(#tasks, 3, "exact 3 eligible tasks for /mock/web")
		assert_eq(tasks[1].id, "2", "1st sorted by compare_cards is earliest due (ID 2)")
		assert_eq(tasks[2].id, "1", "2nd sorted by compare_cards is next due (ID 1)")
		assert_eq(tasks[3].id, "4", "3rd sorted by compare_cards is no-due Review (ID 4)")
		assert_eq(tasks[3].session_count, 1, "existing session_count reported")

		-- 2. mutate_card 写入 ID 1（Backlog + 无仓标签）：推进至 Doing，自动补上 #frontend，写入 💬
		local ok_m1, err_m1 = false, nil
		local sid_new = "bbbbbbbb-2222-4222-8222-222222222222"
		env.run_in_window(function()
			sync_client.mutate_card(win_proj :: state.ProjectState, "1", {
				advance_to_doing = true,
				enforce_unique_session_id = true,
				auto_tag_if_compatible = "frontend",
				session_link_upsert = {
					session_id = sid_new,
					title = "Web feature chat",
					worktree_branch = "feat/ui",
				},
			}, nil, function(ok, err)
				ok_m1 = ok
				err_m1 = err
			end)
		end)
		assert(ok_m1, "mutate_card on Backlog task succeeded: " .. tostring(err_m1))
		local disk_after_1 = env.files["/mock/proj/TASKS.md"]
		assert(disk_after_1:find("- [/] Backlog untagged high", 1, true) ~= nil, "Backlog advanced to Doing")
		assert(disk_after_1:find("#frontend", 1, true) ~= nil, "auto_tag #frontend added to ID 1")
		assert(
			disk_after_1:find("💬 " .. sid_new .. " 🌿 feat/ui Web feature chat", 1, true) ~= nil,
			"session link with worktree branch written"
		)

		-- 3. 重复会话唯一绑定守卫：同一 sid_new 再次写入 ID 2 被 Host 拦截
		local ok_dup, err_dup: string? = true, nil
		env.run_in_window(function()
			sync_client.mutate_card(win_proj :: state.ProjectState, "2", {
				advance_to_doing = true,
				enforce_unique_session_id = true,
				session_link_upsert = { session_id = sid_new, title = "Dup" },
			}, nil, function(ok, err)
				ok_dup = ok
				err_dup = err
			end)
		end)
		assert_eq(ok_dup, false, "duplicate session_id blocked by enforce_unique_session_id")
		assert(err_dup ~= nil and err_dup:find("1", 1, true) ~= nil, "error identifies owning task 1")

		-- 4. Callout 写回守卫：尝试给 ID 6 写入 💬 被明确拦截，不静默丢弃
		local ok_callout, err_callout: string? = true, nil
		env.run_in_window(function()
			sync_client.mutate_card(win_proj :: state.ProjectState, "6", {
				advance_to_doing = true,
				enforce_unique_session_id = true,
				session_link_upsert = {
					session_id = "cccccccc-3333-4333-8333-333333333333",
					title = "Callout attempt",
				},
			}, nil, function(ok, err)
				ok_callout = ok
				err_callout = err
			end)
		end)
		assert_eq(ok_callout, false, "Callout task rejects session_link_upsert")
		assert(err_callout ~= nil and err_callout:find("Callout", 1, true) ~= nil, "Callout error message explicit")

		-- 5. Done / Review 泳道不回退为 Doing；并发冲突标签跳过 auto_tag
		local ok_done, err_done = false, nil
		env.run_in_window(function()
			sync_client.mutate_card(win_proj :: state.ProjectState, "5", {
				advance_to_doing = true,
				enforce_unique_session_id = true,
				session_link_upsert = {
					session_id = "dddddddd-4444-4444-8444-444444444444",
					title = "Postmortem chat",
				},
			}, nil, function(ok, err)
				ok_done = ok
				err_done = err
			end)
		end)
		assert(ok_done, "Done task accepts board-side session link without error: " .. tostring(err_done))
		assert(
			env.files["/mock/proj/TASKS.md"]:find("- [x] Done frontend task", 1, true) ~= nil,
			"Done task stays Done under advance_to_doing"
		)

		local ok_conflict_tag = false
		env.run_in_window(function()
			sync_client.mutate_card(win_proj :: state.ProjectState, "3", {
				advance_to_doing = true,
				auto_tag_if_compatible = "frontend",
				session_link_upsert = {
					session_id = "eeeeeeee-5555-4555-8555-555555555555",
					title = "Concurrent tag guard",
				},
			}, nil, function(ok)
				ok_conflict_tag = ok
			end)
		end)
		assert(ok_conflict_tag, "concurrent tag conflict still writes session link")
		local line3 = env.files["/mock/proj/TASKS.md"]:match("- %[/] Doing backend task[^\n]*")
		assert(line3 ~= nil and line3:find("#frontend", 1, true) == nil, "auto_tag_if_compatible skipped conflicting #frontend")
	end)

	env.cleanup()
	if not ok_run then
		error(run_err, 0)
	end
end)

return cases
