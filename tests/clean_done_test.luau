--!strict
-- 清理已完成任务（配置界面「维护操作」分区 + `source_clean_done`）单元测试：
-- 1. 30 天阈值筛选（completed <= cutoff 命中；近 30 天、无 ✅ 日期、非 Done 泳道保留）
-- 2. 跳过守卫（活跃 Agent Pane、未知 source_path、重复 ID 跳过并汇总；带 🌿 <branch> 标记的 Done 任务正常清理）
-- 3. 扫描不完整（`scan_incomplete = true` 或 `has_scanned = false`）整批拦截，计划与执行均零副作用
-- 4. 直删外部 Source Task（含缩进正文），更新 `proj.src_map`、递增 SM04 `epoch`、触发 `on_tasks_changed`，后续 `commit_full_scan` 不重导
-- 5. 单源文件写回失败按文件保留、其余源文件正常删除
-- 6. TOCTOU 二次校验中止（确认期间移回 Doing / 出现活跃 Agent Pane）
-- 7. 写前同文件重复 ID 拦截（重复 ID 保留并标记 `duplicate_keys` / `has_sync_conflicts`，同文件其余非重复任务正常删除）
-- 8. 时间切片异步执行与配置浮层清理交互闭环（0 命中提示、扫描不完整拦截、Esc/取消零副作用、确认删除保持浮层打开、dirty 草稿独立、KV 活跃会话保护、TOCTOU 中止）

local board_host = require("../lib/adapter/board_host")
local command_env = require("../lib/infra/host/command_env")
local config = require("../lib/domain/config")
local const = require("../lib/domain/const")
local source_sync = require("../lib/app/source_sync")
local state = require("../lib/domain/state")
local sync_client = require("../lib/adapter/sync_client")
local task_format = require("../lib/domain/task_format")

local cases = 0
local function equal(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(label .. ": expected '" .. tostring(expected) .. "', got '" .. tostring(actual) .. "'", 2)
	end
end

local function test(label: string, run: () -> ())
	source_sync.set_runtime(nil)
	source_sync.set_on_tasks_changed(nil)
	sync_client.reset()
	command_env.panes:reset()
	local ok, err = pcall(run)
	source_sync.set_runtime(nil)
	source_sync.set_on_tasks_changed(nil)
	sync_client.reset()
	command_env.panes:reset()
	if not ok then
		error(label .. " FAILED: " .. tostring(err), 2)
	end
	cases += 1
end

local function run_clean_done_sync(
	proj: state.ProjectState,
	plan: source_sync.CleanDonePlan,
	cx: WindowCx?,
	custom_cb: source_sync.SourceSyncCallbacks?,
	is_session_live: ((string) -> boolean)?
): source_sync.CleanDoneResult
	local out: source_sync.CleanDoneResult? = nil
	local timers: { (WindowCx?) -> () } = {}
	local make_alive = if is_session_live
		then function(_cx: WindowCx?)
			return is_session_live
		end
		else nil
	source_sync.execute_clean_done_tasks_async(proj, plan, cx, function(res)
		out = res
	end, custom_cb, make_alive, function(_ms: number, fn: (WindowCx?) -> ())
		table.insert(timers, fn)
	end)
	local idx = 1
	while idx <= #timers do
		timers[idx](cx)
		idx += 1
	end
	assert(out ~= nil, "execute_clean_done_tasks_async did not invoke on_done")
	return out :: source_sync.CleanDoneResult
end

local TMP_ROOT = "/tmp/tern-board-clean-done-test"
local seq = 0

local function make_test_project(with_scan_paths: boolean): (state.ProjectState, string)
	seq += 1
	local root = TMP_ROOT .. "/case-" .. tostring(seq)
	local data_dir = root .. "/data"
	pcall(tern.fs.mkdir, TMP_ROOT)
	pcall(tern.fs.mkdir, root)
	pcall(tern.fs.mkdir, root .. "/.tern")
	pcall(tern.fs.mkdir, root .. "/notes")
	pcall(tern.fs.mkdir, data_dir)

	local cfg: config.BoardConfig = {
		root = root,
		pid = "cleandone-" .. tostring(seq),
		name = "cleandone",
		scan_paths = if with_scan_paths then { root .. "/notes" } else {},
		inbox_path = root .. "/notes/Inbox.md",
		scan_interval_ms = 60000,
		default_tag_key = "work",
		default_tag_label = "work",
		exclude_tag_keys = {},
		agent_cwd = root,
		tag_sessions = {},
		tag_labels = {},
		invalid_tags = {},
		scan_paths_error = if with_scan_paths then nil else "未配置 sync.scan_paths",
	}
	local proj = state.new_project_state(cfg, data_dir)
	proj.has_scanned = true
	proj.scan_incomplete = false
	return proj, root
end

local function seed_src_map_from_files(proj: state.ProjectState, files: { [string]: string })
	proj.src_map = {}
	for path, content in pairs(files) do
		local tasks = task_format.parse_source_tasks(content, path, nil, nil)
		for _, st in ipairs(tasks) do
			if st.id_status == "valid" and st.id_key then
				proj.src_map[st.id_key] = st
			end
		end
	end
end

local function make_mem_cb(
	files: { [string]: string },
	today_str: string,
	fail_write_paths: { [string]: boolean }?
): source_sync.SourceSyncCallbacks
	local next_id = 100
	return {
		today = function()
			return today_str
		end,
		read_file = function(path: string)
			local content = files[path]
			if content == nil then
				return nil, "ENOENT: " .. path
			end
			return content, nil
		end,
		write_file = function(path: string, content: string)
			if fail_write_paths and fail_write_paths[path] then
				return false, "EACCES: simulated write failure for " .. path
			end
			files[path] = content
			return true, nil
		end,
		read_next_id = function()
			return next_id
		end,
		write_next_id = function(n: number)
			next_id = n
		end,
		warn = function() end,
		default_tag = "work",
		default_tag_key = "work",
		exclude_tag_keys = {},
		now_ms = function()
			return 0
		end,
	}
end

test("plan_clean_done_tasks filters strictly by Done lane + 30-day cutoff + protected boundaries", function()
	local proj, root = make_test_project(true)
	local src_file = root .. "/notes/tasks.md"

	local live_sid = "11111111-1111-1111-1111-111111111111"
	command_env.panes:bind_agent_pane(live_sid, 42)

	local src_md = table.concat({
		"# Tasks",
		"- [ ] Old backlog task #work ➕ 2026-01-01 ✅ 2026-01-02 🆔 A1",
		"- [/] Old doing task #work ➕ 2026-01-01 ✅ 2026-01-02 🆔 A1B",
		"- [x] Exact 30d external task #work ➕ 2026-10-01 ✅ 2026-11-19 🆔 A2",
		"- [x] Older external task #work ➕ 2026-09-01 ✅ 2026-10-01 🆔 A3",
		"- [x] Recent 29d task #work ➕ 2026-11-01 ✅ 2026-11-20 🆔 A4",
		"- [x] Missing done date #work ➕ 2026-09-01 🆔 A5",
		"- [x] Active agent task #work ➕ 2026-09-01 ✅ 2026-10-01 🆔 A6",
		"    💬 " .. live_sid .. " Active session",
		"- [x] Unmerged worktree task #work ➕ 2026-09-01 ✅ 2026-10-01 🆔 A7",
		"    🌿 feat/old-branch",
		"- [x] Unmerged inline session worktree task #work ➕ 2026-09-01 ✅ 2026-10-01 🆔 A7B",
		"    💬 deadbeef-0000-4000-8000-000000000002 🌿 feat/session-branch Old session",
		"- [x] Unknown source path task #work ➕ 2026-09-01 ✅ 2026-10-01 🆔 A8",
		"- [x] Duplicate ID task #work ➕ 2026-09-01 ✅ 2026-10-01 🆔 A9",
		"",
	}, "\n")

	local files = { [src_file] = src_md }
	seed_src_map_from_files(proj, files)
	proj.src_map["a8"].path = ""
	proj.duplicate_keys["a9"] = true

	local cb = make_mem_cb(files, "2026-12-19")
	local plan, err = source_sync.plan_clean_done_tasks(proj, function(session_id: string)
		return command_env.panes:resolve_live_agent_pane(session_id, function(pane_id: number)
			return pane_id == 42
		end) ~= nil
	end, nil, cb)
	assert(err == nil and plan ~= nil, "plan succeeds: " .. tostring(err))
	equal(plan.cutoff_date, "2026-11-19", "cutoff_date is today - 30 days")
	equal(plan.blocked_incomplete_scan, false, "not blocked when scan is complete")
	equal(#plan.candidates, 4, "A2, A3, A7 and A7B are eligible candidates (worktree markers do not block cleanup)")
	equal(plan.candidates[1].id_key, "a2", "candidate 1 is a2")
	equal(plan.candidates[2].id_key, "a3", "candidate 2 is a3")
	equal(plan.candidates[3].id_key, "a7", "candidate 3 is a7 (standalone 🌿 branch)")
	equal(plan.candidates[4].id_key, "a7b", "candidate 4 is a7b (inline session 🌿 branch)")
	equal(plan.skipped_recent, 1, "1 recent Done task skipped (A4)")
	equal(plan.skipped_missing_date, 1, "1 missing completed skipped (A5)")
	equal(plan.skipped_live_pane, 1, "1 live agent pane skipped (A6)")
	equal(plan.skipped_unknown_source, 1, "1 unknown source_path skipped (A8)")
	equal(plan.skipped_duplicate_id, 1, "1 duplicate ID skipped (A9)")
	equal(plan.total_skipped_protected, 3, "total protected skips = 3")
end)

test("incomplete scan or unscanned project blocks both planning and execution with zero writes", function()
	local proj, root = make_test_project(true)
	local src_file = root .. "/notes/work.md"
	local initial_src = "- [x] Old task #work ➕ 2026-09-01 ✅ 2026-10-01 🆔 A1\n"
	local files = { [src_file] = initial_src }
	seed_src_map_from_files(proj, files)
	local cb = make_mem_cb(files, "2026-12-19")

	-- Case 1: scan_incomplete = true
	proj.scan_incomplete = true
	local plan_inc, err_inc = source_sync.plan_clean_done_tasks(proj, nil, nil, cb)
	assert(err_inc == nil and plan_inc ~= nil, "plan returns blocked struct")
	equal(plan_inc.blocked_incomplete_scan, true, "blocked_incomplete_scan = true")
	equal(#plan_inc.candidates, 0, "no candidates when scan_incomplete")

	local res_inc = run_clean_done_sync(proj, plan_inc, nil, cb)
	equal(res_inc.ok, false, "execute rejects blocked_incomplete_scan")
	equal(res_inc.deleted_count, 0, "0 deleted")
	equal(files[src_file], initial_src, "source file untouched")

	-- Case 2: has_scanned = false (even if someone passes a pre-built non-blocked plan)
	proj.scan_incomplete = false
	local valid_plan = source_sync.plan_clean_done_tasks(proj, nil, nil, cb)
	assert(valid_plan ~= nil and #valid_plan.candidates == 1, "valid plan built while scanned")

	proj.has_scanned = false
	local res_unscanned = run_clean_done_sync(proj, valid_plan, nil, cb)
	equal(res_unscanned.ok, false, "execute rejects when has_scanned becomes false")
	equal(files[src_file], initial_src, "source file untouched when unscanned")
	assert(proj.src_map["a1"] ~= nil, "src_map untouched")
end)

test("execute_clean_done_tasks_async deletes external source tasks, bumps epoch, and commit_full_scan does not re-import", function()
	local proj, root = make_test_project(true)
	local src_file = root .. "/notes/work.md"

	local src_md = table.concat({
		"# Work Notes",
		"- [x] Old external 1 #work ➕ 2026-10-01 ✅ 2026-11-01 🆔 A10",
		"    detail note for A10",
		"    second line of A10",
		"- [x] Recent external #work ➕ 2026-11-25 ✅ 2026-12-01 🆔 A11",
		"",
	}, "\n")

	local files = { [src_file] = src_md }
	seed_src_map_from_files(proj, files)
	local cb = make_mem_cb(files, "2026-12-19")

	local changed_count = 0
	source_sync.set_on_tasks_changed(function()
		changed_count += 1
	end)

	local plan = source_sync.plan_clean_done_tasks(proj, nil, nil, cb)
	assert(plan ~= nil and #plan.candidates == 1, "1 eligible candidate (A10)")

	local epoch_before = proj.epoch
	local res = run_clean_done_sync(proj, plan, nil, cb)
	equal(res.ok, true, "clean-done succeeds")
	equal(res.deleted_count, 1, "deleted 1 source task")
	equal(res.deleted_id_keys[1], "a10", "deleted id_key is a10")
	equal(res.failed_count, 0, "0 failures")
	equal(proj.epoch, epoch_before + 1, "SM04 epoch incremented")
	equal(changed_count, 1, "on_tasks_changed notified")

	assert(files[src_file]:find("A10", 1, true) == nil, "A10 removed from external source file")
	assert(files[src_file]:find("detail note for A10", 1, true) == nil, "A10 indented body removed")
	assert(files[src_file]:find("A11", 1, true) ~= nil, "recent A11 preserved in source file")
	equal(proj.src_map["a10"], nil, "A10 removed from proj.src_map")
	assert(proj.src_map["a11"] ~= nil, "A11 kept in proj.src_map")

	-- 后续全量扫描不再重导已删除的 A10
	local rescanned_tasks = task_format.parse_source_tasks(files[src_file], src_file, "work", {})
	local scan_res = source_sync.commit_full_scan(proj, rescanned_tasks, proj.epoch, nil, cb)
	equal(scan_res.invalidated, false, "commit_full_scan succeeds")
	equal(proj.src_map["a10"], nil, "A10 stays absent after rescan")
	assert(proj.src_map["a11"] ~= nil, "A11 stays present after rescan")
end)

test("single external source write failure retains failed file cards while deleting other files cleanly", function()
	local proj, root = make_test_project(true)
	local src_ok = root .. "/notes/ok.md"
	local src_fail = root .. "/notes/fail.md"

	local files = {
		[src_ok] = "- [x] Deletable task #work ✅ 2026-10-01 🆔 A20\n",
		[src_fail] = "- [x] Unwritable task #work ✅ 2026-10-01 🆔 A21\n",
	}
	seed_src_map_from_files(proj, files)
	local cb = make_mem_cb(files, "2026-12-19", { [src_fail] = true })

	local plan = source_sync.plan_clean_done_tasks(proj, nil, nil, cb)
	assert(plan ~= nil and #plan.candidates == 2, "2 candidates planned")

	local res = run_clean_done_sync(proj, plan, nil, cb)
	equal(res.ok, false, "overall ok is false due to partial failure")
	equal(res.deleted_count, 1, "1 task deleted from writable file")
	equal(res.failed_count, 1, "1 task failed in unwritable file")
	assert(#res.errors >= 1, "write failure recorded in errors")
	assert(files[src_ok]:find("A20", 1, true) == nil, "A20 deleted from ok.md")
	equal(proj.src_map["a20"], nil, "A20 removed from src_map")
	assert(files[src_fail]:find("A21", 1, true) ~= nil, "A21 preserved in fail.md")
	assert(proj.src_map["a21"] ~= nil, "A21 retained in src_map")
end)

test("TOCTOU re-validation aborts with zero writes when card moves back to Doing or opens live Agent", function()
	local proj, root = make_test_project(true)
	local src_file = root .. "/notes/work.md"
	local sid = "22222222-2222-2222-2222-222222222222"

	local initial_src = "- [x] Old task #work ➕ 2026-10-01 ✅ 2026-11-01 🆔 A60\n    💬 " .. sid .. " Old chat\n"
	local files = { [src_file] = initial_src }
	seed_src_map_from_files(proj, files)
	local cb = make_mem_cb(files, "2026-12-19")

	local plan = source_sync.plan_clean_done_tasks(proj, function()
		return false
	end, nil, cb)
	assert(plan ~= nil and #plan.candidates == 1, "initial plan targets A60")

	-- Case A: 确认期间 A60 被移回 Doing
	proj.src_map["a60"].lane = "Doing"
	local res_a = run_clean_done_sync(proj, plan, nil, cb, function()
		return false
	end)
	equal(res_a.ok, false, "Case A aborted")
	equal(res_a.stale, true, "Case A marked stale")
	equal(res_a.deleted_count, 0, "Case A deleted 0")
	equal(files[src_file], initial_src, "Case A zero disk writes")
	proj.src_map["a60"].lane = "Done"

	-- Case B: 确认期间 A60 关联会话变为活跃 Agent Pane
	local res_b = run_clean_done_sync(proj, plan, nil, cb, function(check_sid: string)
		return check_sid == sid
	end)
	equal(res_b.ok, false, "Case B aborted")
	equal(res_b.stale, true, "Case B marked stale")
	equal(files[src_file], initial_src, "Case B zero disk writes")
	assert(proj.src_map["a60"] ~= nil, "A60 still in src_map")
end)

test("pre-write same-file duplicate ID guard preserves duplicate lines, marks conflict, and deletes non-duplicate siblings", function()
	local proj, root = make_test_project(true)
	local src_file = root .. "/notes/dup.md"

	-- 计划生成时文件正常（A30、A31 均唯一）
	local clean_src = table.concat({
		"- [x] Clean task #work ✅ 2026-10-01 🆔 A30",
		"- [x] Soon-to-dup task #work ✅ 2026-10-01 🆔 A31",
		"",
	}, "\n")
	local files = { [src_file] = clean_src }
	seed_src_map_from_files(proj, files)
	local cb = make_mem_cb(files, "2026-12-19")

	local plan = source_sync.plan_clean_done_tasks(proj, nil, nil, cb)
	assert(plan ~= nil and #plan.candidates == 2, "2 candidates planned")

	-- 写回前外部文件被人工粘贴出重复 A31
	files[src_file] = table.concat({
		"- [x] Clean task #work ✅ 2026-10-01 🆔 A30",
		"- [x] Soon-to-dup task #work ✅ 2026-10-01 🆔 A31",
		"- [x] Pasted duplicate #work ✅ 2026-10-01 🆔 A31",
		"",
	}, "\n")

	local res = run_clean_done_sync(proj, plan, nil, cb)
	equal(res.ok, false, "overall ok false when duplicate ID intercepted")
	equal(res.deleted_count, 1, "only unique A30 deleted")
	equal(res.failed_count, 1, "duplicate A31 not deleted")
	assert(files[src_file]:find("A30", 1, true) == nil, "A30 deleted from disk")
	assert(files[src_file]:find("Soon-to-dup task", 1, true) ~= nil, "first A31 preserved on disk")
	assert(files[src_file]:find("Pasted duplicate", 1, true) ~= nil, "second A31 preserved on disk")
	equal(proj.src_map["a30"], nil, "A30 removed from src_map")
	assert(proj.src_map["a31"] ~= nil, "A31 retained in src_map")
	equal(proj.duplicate_keys["a31"], true, "a31 marked in proj.duplicate_keys")
	equal(proj.has_sync_conflicts, true, "proj.has_sync_conflicts flagged true")
end)

test("execute_clean_done_tasks_async yields via 0ms timer and slices multi-file batches under budget", function()
	local proj, root = make_test_project(true)
	local src1 = root .. "/notes/s1.md"
	local src2 = root .. "/notes/s2.md"
	local src3 = root .. "/notes/s3.md"

	local files = {
		[src1] = "- [x] Slice 1 task #work ✅ 2026-10-01 🆔 A71\n",
		[src2] = "- [x] Slice 2 task #work ✅ 2026-10-02 🆔 A72\n",
		[src3] = "- [x] Slice 3 task #work ✅ 2026-10-03 🆔 A73\n",
	}
	seed_src_map_from_files(proj, files)
	local cb = make_mem_cb(files, "2026-12-19")

	local fake_now = 0
	local timer_delays: { number } = {}
	local timer_queue: { (WindowCx?) -> () } = {}
	cb.now_ms = function()
		fake_now += const.CONFLICT_SLICE_BUDGET_MS + 1
		return fake_now
	end
	cb.timer = function(ms: number, fn: (WindowCx?) -> ())
		table.insert(timer_delays, ms)
		table.insert(timer_queue, fn)
	end

	local plan = source_sync.plan_clean_done_tasks(proj, nil, nil, cb)
	assert(plan ~= nil and #plan.candidates == 3, "3 candidates planned")

	local final_res: source_sync.CleanDoneResult? = nil
	source_sync.execute_clean_done_tasks_async(proj, plan, nil, function(res)
		final_res = res
	end, cb)

	equal(final_res, nil, "did not finish synchronously in caller tick")
	equal(timer_delays[1], 0, "immediately yields via 0ms timer")

	while #timer_queue > 0 do
		local fn = table.remove(timer_queue, 1)
		if fn then
			fn(nil)
		end
	end

	assert(#timer_delays >= 3, "sliced work across multiple timer ticks, got " .. tostring(#timer_delays))
	assert(final_res ~= nil and final_res.ok == true, "async clean-done succeeded")
	equal(final_res.deleted_count, 3, "all 3 tasks deleted across slices")
	assert(files[src1]:find("A71", 1, true) == nil, "A71 deleted from src1")
	assert(files[src2]:find("A72", 1, true) == nil, "A72 deleted from src2")
	assert(files[src3]:find("A73", 1, true) == nil, "A73 deleted from src3")
	equal(proj.src_map["a71"], nil, "A71 deleted from src_map")
	equal(proj.src_map["a72"], nil, "A72 deleted from src_map")
	equal(proj.src_map["a73"], nil, "A73 deleted from src_map")
end)

test("config modal clean-done flow: 0 candidates, incomplete scan, cancel/Esc, live session, dirty draft, TOCTOU & confirm", function()
	local proj, root = make_test_project(true)
	local src_file = root .. "/notes/done.md"
	local cfg_file = root .. "/.tern/board.json"
	local cfg_json = '{"sync":{"scan_paths":["notes"],"inbox_path":"notes/inbox.md"}}'
	local live_sid = "66666666-6666-4666-8666-666666666666"

	local kv_store: { [string]: any } = {
		[const.KV_BOARD_AGENT_STATE] = {
			[live_sid] = { pane = 7, session_id = live_sid, state = "idle" },
		},
	}
	local queued_timers: { { ms: number, fn: (any) -> () } } = {}
	local opened_links: { string } = {}
	local cfg_writes = 0

	source_sync.set_runtime({
		now_ms = function()
			return 0
		end,
		timer = function(ms: number, fn: (WindowCx?) -> ())
			table.insert(queued_timers, { ms = ms, fn = fn })
		end,
		warn = function() end,
		file_exists = function(p: string)
			return tern.fs.exists(p)
		end,
		read_file = function(p: string)
			local ok_r, content = pcall(tern.fs.read, p)
			if not ok_r then
				return nil, tostring(content)
			end
			return content, nil
		end,
		write_markdown = function(p: string, content: string)
			local ok_w, err_w = pcall(tern.fs.write, p, content)
			if not ok_w then
				return false, tostring(err_w)
			end
			return true, nil
		end,
	})

	board_host.set_ports({
		store_format = 1,
		home = function() return "/Users/dev" end,
		data_dir = function() return root .. "/.data" end,
		kv_get = function(k: string) return kv_store[k] end,
		kv_set = function(k: string, v: any) kv_store[k] = v end,
		kv_upsert_bounded = function() end,
		read_text = function(p: string)
			if p == cfg_file then
				return cfg_json, nil
			end
			local ok_r, content = pcall(tern.fs.read, p)
			return if ok_r then content else nil, if ok_r then nil else tostring(content)
		end,
		write_text = function(p: string, _content: string)
			if p == cfg_file then
				cfg_writes += 1
			end
			return true, nil
		end,
		file_exists = function(p: string)
			if p == cfg_file then
				return true
			end
			return tern.fs.exists(p)
		end,
		is_existing_dir = function() return true end,
		json_decode = tern.json.decode,
		decode_json_raw = function(_p: string, raw: string)
			return tern.json.decode(raw), nil
		end,
		read_json = function() return nil, nil end,
		write_json = function() return true, nil end,
		resolve_omp_executable = function() return "omp" end,
		build_exec_env = function() return {} end,
		get_project_tasks_snapshot = function(pid: string, r: string?)
			return {
				pid = pid,
				root = r or root,
				name = "demo",
				rev = 1,
				epoch = proj.epoch,
				missing_config = false,
				config_error = nil,
				scan_paths_error = nil,
				inbox_path_error = nil,
				has_scanned = proj.has_scanned,
				is_syncing = false,
				scan_incomplete = proj.scan_incomplete,
				has_sync_conflicts = false,
				src_map = proj.src_map,
				duplicate_keys = proj.duplicate_keys,
				available_tags = {},
			}
		end,
		plan_clean_done_direct = function(_pid: string, _r: string?, is_session_live: ((string) -> boolean)?)
			return source_sync.plan_clean_done_tasks(proj, is_session_live)
		end,
		execute_clean_done_direct = function(
			_pid: string,
			_r: string?,
			plan: source_sync.CleanDonePlan,
			on_done: (res: source_sync.CleanDoneResult) -> (),
			live_checker_factory: ((any?) -> (string) -> boolean)?
		)
			source_sync.execute_clean_done_tasks_async(proj, plan, nil, function(res)
				on_done(res)
			end, nil, live_checker_factory)
		end,
	})

	local blk = board_host.create_block()
	local cx: any = {
		pane = 88,
		cwd = root,
		cols = 120,
		render = function() end,
		save = function() end,
		frame = function() end,
		open = function(_self: any, url: string)
			table.insert(opened_links, url)
		end,
	}
	local st = blk.init(cx, { root }, {})
	blk.event(st, { ev = "action", act = "open-config-editor" } :: any, cx)
	local modal = st.active_modal :: any
	assert(modal ~= nil and modal.kind == "config_editor", "config modal opened")

	-- 模拟未保存表单草稿（dirty = true），验证清理不会落盘配置或丢失草稿
	modal.draft.default_tag = "#dirty-draft"
	modal.dirty = true

	-- Case 1: 0 命中 -> 原地 info 提示，无确认计划
	proj.src_map = {}
	blk.event(st, { ev = "action", act = "config-clean-done-request" } :: any, cx)
	equal(modal.clean_done_plan, nil, "no confirm plan when 0 candidates")
	equal(modal.clean_done_level, "info", "info level when 0 candidates")

	-- Case 2: 扫描不完整 -> 原地 warning 提示，无确认计划
	local md_content = table.concat({
		"- [x] Very old done task #work ✅ 2020-01-01 🆔 A50",
		"- [x] Live session task #work ✅ 2020-01-01 🆔 A51",
		"  💬 " .. live_sid .. " Active session",
	}, "\n") .. "\n"
	tern.fs.write(src_file, md_content)
	seed_src_map_from_files(proj, { [src_file] = md_content })
	proj.scan_incomplete = true
	blk.event(st, { ev = "action", act = "config-clean-done-request" } :: any, cx)
	equal(modal.clean_done_plan, nil, "no confirm plan when scan_incomplete")
	equal(modal.clean_done_level, "warning", "warning level when scan_incomplete")
	proj.scan_incomplete = false

	-- Case 3: 命中 1 条（保护 1 条活跃会话），按 Esc 取消 -> 零写盘且浮层保持打开
	blk.event(st, { ev = "action", act = "config-clean-done-request" } :: any, cx)
	assert(modal.clean_done_plan ~= nil, "confirm plan prepared")
	equal(#modal.clean_done_plan.candidates, 1, "only A50 eligible, A51 protected by KV live session")
	equal(modal.clean_done_plan.skipped_live_pane, 1, "live session skipped via KV_BOARD_AGENT_STATE")
	local handled_esc = blk.key(st, { name = "escape" } :: any, cx)
	equal(handled_esc, true, "Esc handled to cancel clean-done confirm")
	equal(modal.clean_done_plan, nil, "confirm plan cleared on Esc")
	assert(st.active_modal ~= nil, "config modal remains open after cancelling clean-done confirm")
	assert(tern.fs.read(src_file):find("A50", 1, true) ~= nil, "A50 untouched after Esc cancel")

	-- Case 4: 确认清理 -> 异步执行期间禁止关闭，完成后删除 A50、保留 A51、保持浮层与 dirty 草稿并发送 toast
	table.clear(queued_timers)
	table.clear(opened_links)
	blk.event(st, { ev = "action", act = "config-clean-done-request" } :: any, cx)
	blk.event(st, { ev = "action", act = "config-clean-done-confirm" } :: any, cx)
	equal(modal.clean_done_cleaning, true, "cleaning flag set while async execution in flight")
	-- 执行期间尝试关闭浮层应被拦截
	blk.event(st, { ev = "action", act = "config-close" } :: any, cx)
	assert(st.active_modal ~= nil, "close blocked while cleaning")
	assert(#queued_timers >= 1, "clean-done yields via timer")
	while #queued_timers > 0 do
		local entry = table.remove(queued_timers, 1)
		if entry then
			entry.fn(nil)
		end
	end

	equal(modal.clean_done_cleaning, false, "cleaning flag cleared after completion")
	equal(modal.clean_done_plan, nil, "confirm plan cleared after completion")
	equal(modal.clean_done_level, "success", "success message shown in maintenance section")
	assert(st.active_modal ~= nil, "config modal stays open after clean-done")
	equal(modal.draft.default_tag, "#dirty-draft", "dirty draft preserved untouched")
	equal(modal.dirty, true, "dirty flag preserved")
	equal(cfg_writes, 0, "board.json not written by clean-done")
	assert(tern.fs.read(src_file):find("A50", 1, true) == nil, "A50 deleted from external source")
	assert(tern.fs.read(src_file):find("A51", 1, true) ~= nil, "live-session A51 preserved")
	equal(proj.src_map["a50"], nil, "A50 removed from src_map")
	assert(proj.src_map["a51"] ~= nil, "A51 kept in src_map")
	assert(#opened_links >= 1 and opened_links[#opened_links]:find("op=toast", 1, true) ~= nil, "toast sent via board link")

	-- Case 5: TOCTOU 中止（确认期间 A51 变为非活跃后又重新变为活跃）
	kv_store[const.KV_BOARD_AGENT_STATE] = {}
	blk.event(st, { ev = "action", act = "config-clean-done-request" } :: any, cx)
	assert(modal.clean_done_plan ~= nil and #modal.clean_done_plan.candidates == 1, "A51 eligible once session ended")
	-- 确认前会话重新上线
	kv_store[const.KV_BOARD_AGENT_STATE] = {
		[live_sid] = { pane = 9, session_id = live_sid, state = "working" },
	}
	table.clear(queued_timers)
	blk.event(st, { ev = "action", act = "config-clean-done-confirm" } :: any, cx)
	while #queued_timers > 0 do
		local entry = table.remove(queued_timers, 1)
		if entry then
			entry.fn(nil)
		end
	end
	equal(modal.clean_done_level, "warning", "TOCTOU stale aborts with warning")
	assert(tern.fs.read(src_file):find("A51", 1, true) ~= nil, "A51 preserved on TOCTOU abort")

	blk.unmount(st, cx)
	board_host.set_ports(nil)
	pcall(tern.fs.remove, root)
end)

test("R-03 & R-16: 磁盘级 TOCTOU 保护 Obsidian 重开/改期的任务、允许带 🌿 分支任务清理并每次写盘前递增 epoch", function()
	local proj, root = make_test_project(true)
	local src1 = root .. "/notes/c1.md"
	local src2 = root .. "/notes/c2.md"

	local files = {
		[src1] = table.concat({
			"- [x] Reopened on disk #work ✅ 2026-10-01 🆔 T1",
			"- [x] Rescheduled on disk #work ✅ 2026-10-02 🆔 T2",
			"- [x] Still cleanable #work ✅ 2026-10-03 🆔 T3",
			"    🌿 feat/leftover-branch",
			"",
		}, "\n"),
		[src2] = "- [x] Second file cleanable #work ✅ 2026-10-04 🆔 T4\n",
	}
	seed_src_map_from_files(proj, files)
	local cb = make_mem_cb(files, "2026-12-19")

	local plan = source_sync.plan_clean_done_tasks(proj, nil, nil, cb)
	assert(plan ~= nil and #plan.candidates == 4, "4 candidates planned")

	-- 确认期间外部在 Obsidian 重开 T1 并将 T2 完成日期改期至近 30 天内（内存 proj.src_map 尚未同步）
	files[src1] = table.concat({
		"- [ ] Reopened on disk #work 🆔 T1",
		"- [x] Rescheduled on disk #work ✅ 2026-12-01 🆔 T2",
		"- [x] Still cleanable #work ✅ 2026-10-03 🆔 T3",
		"    🌿 feat/leftover-branch",
		"",
	}, "\n")

	local epochs_at_write: { number } = {}
	local orig_write = cb.write_file
	cb.write_file = function(path: string, content: string)
		table.insert(epochs_at_write, proj.epoch)
		return orig_write(path, content)
	end

	local epoch_start = proj.epoch
	local res = run_clean_done_sync(proj, plan, nil, cb)
	equal(res.ok, false, "overall ok false when stale cards skipped")
	equal(res.stale, true, "stale flag set when disk TOCTOU triggers")
	equal(res.deleted_count, 2, "only untouched T3 (with 🌿) and T4 deleted")
	equal(res.failed_count, 2, "T1 and T2 skipped")
	assert(files[src1]:find("Reopened on disk", 1, true) ~= nil, "reopened T1 preserved on disk")
	assert(files[src1]:find("Rescheduled on disk", 1, true) ~= nil, "rescheduled T2 preserved on disk")
	assert(files[src1]:find("Still cleanable", 1, true) == nil, "T3 with 🌿 deleted from disk")
	assert(files[src1]:find("feat/leftover-branch", 1, true) == nil, "T3 🌿 body line deleted from disk")
	assert(files[src2]:find("T4", 1, true) == nil, "T4 deleted from disk")
	equal(#epochs_at_write, 2, "2 disk writes performed")
	equal(epochs_at_write[1], epoch_start + 1, "epoch bumped before 1st write")
	equal(epochs_at_write[2], epoch_start + 2, "epoch bumped before 2nd write")
end)

return cases
