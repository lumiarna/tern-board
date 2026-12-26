--!strict
-- Layer 3 `source_sync`、`scanner`（SM04 纪元栅栏）与 `reconcile_duplicates` / `source_conflicts` 核心测试：
-- 1. 全量扫描落内存快照（`commit_full_scan`）：无 ID 回填 `➕`/`🆔`、双项目共享文件不浪费 ID、纪元栅栏拒收过期扫描
-- 2. 外部行号漂移时按 `Task ID` 精准重定位写回
-- 3. 外部修改日期/优先级/标签并发时离散字段无损合并，且备注保存不误报冲突
-- 4. 外部修改同一标题或备注时，`expected_clean_title` / `expected_notes` CAS 冲突拦截并立即用最新磁盘内容刷新 `proj.src_map`
-- 5. 同文件重复 ID 与跨文件重复 ID 写前双重拦截（写回与删除均拦截）
-- 6. `create_card` 强制 `inbox_path` 校验 + 父目录不存在报错且不跨级建目录 + 父目录存在但文件不存在时自动新建
-- 7. `batch_mutate_cards` 批量直写、`expected_priority` 守卫、移除 `default_tag` 退场与 `collect_linked_session_ids`
-- 8. `resolve_duplicate_conflicts_async` 重复冲突两阶段修复（Phase 1 主项合并 -> Phase 2 副本删除/重分配 ID/剥离会话链接）
-- 9. `scanner.run` SM04 纪元栅栏：扫描中途直写递增 `epoch` 自动作废旧轮次并重启扫描

local config = require("../lib/domain/config")
local id_allocator = require("../lib/domain/id_allocator")
local reconcile_duplicates = require("../lib/domain/reconcile_duplicates")
local scanner = require("../lib/app/scanner")
local source_sync = require("../lib/app/source_sync")
local state = require("../lib/domain/state")
local task_body = require("../lib/domain/task_body")
local task_writeback = require("../lib/domain/task_writeback")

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

local function make_test_project(
	files: { [string]: string },
	dirs: { [string]: boolean }?,
	next_id_box: { n: number }?
): (state.ProjectState, source_sync.SourceSyncCallbacks, { string })
	local id_box = next_id_box or { n = 1 }
	local dir_set = dirs or {
		["/vault"] = true,
		["/vault/Tasks"] = true,
	}
	local warnings: { string } = {}
	local cfg: config.BoardConfig = {
		root = "/workspace/proj",
		pid = "proj-11111111",
		name = "proj",
		scan_paths = { "/vault/Tasks" },
		scan_interval_ms = 60000,
		inbox_path = "/vault/Tasks/Inbox.md",
		default_tag_key = "tern-board",
		default_tag_label = "tern-board",
		agent_cwd = "/workspace/proj",
	}
	local proj = state.new_project_state(cfg, "/data")

	local cb: source_sync.SourceSyncCallbacks = {
		read_file = function(path: string): (string?, string?)
			if files[path] == nil then
				return nil, "file not found"
			end
			return files[path], nil
		end,
		write_file = function(path: string, content: string): (boolean, string?)
			files[path] = content
			return true, nil
		end,
		read_next_id = function(): number
			return id_box.n
		end,
		write_next_id = function(n: number)
			id_box.n = n
		end,
		warn = function(msg: string)
			table.insert(warnings, msg)
		end,
		today = function(): string
			return "2026-12-22"
		end,
		inbox_path = cfg.inbox_path,
		default_tag = cfg.default_tag_label,
		default_tag_key = cfg.default_tag_key,
		file_exists = function(path: string): boolean
			return files[path] ~= nil or dir_set[path] == true
		end,
		is_existing_dir = function(path: string): boolean
			return dir_set[path] == true
		end,
		now_ms = function(): number
			return 0
		end,
	}

	return proj, cb, warnings
end

local function resolve_conflicts_sync(
	proj: state.ProjectState,
	conflicts: { source_sync.DuplicateConflict },
	cb: source_sync.SourceSyncCallbacks
): source_sync.ConflictResolutionResult
	local out: source_sync.ConflictResolutionResult? = nil
	local timers: { (WindowCx?) -> () } = {}
	local cb_copy = table.clone(cb)
	cb_copy.timer = function(_ms: number, fn: (WindowCx?) -> ())
		table.insert(timers, fn)
	end
	source_sync.resolve_duplicate_conflicts_async(proj, conflicts, nil, function(res)
		out = res
	end, cb_copy)
	local idx = 1
	while idx <= #timers do
		timers[idx](nil)
		idx += 1
	end
	assert(out ~= nil, "resolve_duplicate_conflicts_async did not invoke on_done")
	return out :: source_sync.ConflictResolutionResult
end

-- 1. 全量扫描落内存快照：无 ID 回填、双项目共享文件不重复分配 ID、纪元栅栏拒收过期扫描
test("commit_full_scan 回填缺失 ID、共享文件双项目不浪费 ID 且按 epoch 拦截过期扫描", function()
	local files: { [string]: string } = {
		["/vault/Tasks/Shared.md"] = "- [ ] Shared Vault Task #tern-board\n",
	}
	local next_id_box = { n = 1 }
	local proj_a, cb_a = make_test_project(files, nil, next_id_box)
	local proj_b, cb_b = make_test_project(files, nil, next_id_box)
	proj_b.cfg.root = "/workspace/proj2"
	proj_b.cfg.pid = "proj2-22222222"
	proj_b.cfg.name = "proj2"

	-- 两个项目在重叠时间片里读到同一份无 ID 的 Shared.md
	local scanned_a = task_writeback.parse_source_tasks(files["/vault/Tasks/Shared.md"], "/vault/Tasks/Shared.md", "tern-board")
	local scanned_b = task_writeback.parse_source_tasks(files["/vault/Tasks/Shared.md"], "/vault/Tasks/Shared.md", "tern-board")

	-- 项目 A 先提交：分配 1 + ➕ 2026-12-22
	local res_a = source_sync.commit_full_scan(proj_a, scanned_a, proj_a.epoch, nil, cb_a)
	equal(res_a.invalidated, false, "proj_a scan committed")
	equal(res_a.source_files_updated, 1, "proj_a wrote 1 to Shared.md")
	equal(next_id_box.n, 2, "next_id advanced to 2")
	assert(proj_a.src_map["1"] ~= nil, "proj_a.src_map populated with 1")
	equal(proj_a.has_scanned, true, "proj_a.has_scanned set true")

	-- 项目 B 后提交：磁盘已有 1，直接采纳且不浪费 next-id
	local res_b = source_sync.commit_full_scan(proj_b, scanned_b, proj_b.epoch, nil, cb_b)
	equal(res_b.invalidated, false, "proj_b scan committed")
	equal(res_b.source_files_updated, 0, "proj_b did not rewrite Shared.md")
	equal(next_id_box.n, 2, "proj_b did not waste an ID")
	assert(proj_b.src_map["1"] ~= nil, "proj_b adopted 1 into src_map")
	equal(proj_b.src_map["1"].created, "2026-12-22", "proj_b adopted created date")

	-- 纪元栅栏：scan_epoch < proj.epoch 时直接作废，不覆盖最新内存快照
	local stale_epoch = proj_a.epoch
	state.bump_epoch(proj_a)
	local stale_res = source_sync.commit_full_scan(proj_a, {}, stale_epoch, nil, cb_a)
	equal(stale_res.invalidated, true, "stale scan_epoch invalidated")
	assert(proj_a.src_map["1"] ~= nil, "stale scan did not wipe proj_a.src_map")
end)

-- 2. 外部行号漂移时按 `Task ID` 精准重定位写回
test("mutate_card 在外部文件插入多行导致行号漂移时按 Task ID 精准重定位写回", function()
	local fpath = "/vault/Tasks/Sprint.md"
	local files: { [string]: string } = {
		[fpath] = table.concat({
			"# Sprint",
			"- [ ] Target task ➕ 2026-12-01 #tern-board 🆔 A10",
			"    original body",
		}, "\n") .. "\n",
	}
	local proj, cb = make_test_project(files)
	local init_tasks = task_writeback.parse_source_tasks(files[fpath], fpath, "tern-board")
	source_sync.commit_full_scan(proj, init_tasks, proj.epoch, nil, cb)
	equal(proj.src_map["a10"].line, 2, "initial cached line is 2")

	-- 模拟 Obsidian 外部在文件顶部插入 4 行，使 A10 实际漂移到第 6 行
	files[fpath] = table.concat({
		"# Sprint",
		"## Context",
		"Added paragraph 1",
		"Added paragraph 2",
		"- [ ] Another external task #tern-board 🆔 A99",
		"- [ ] Target task ➕ 2026-12-01 #tern-board 🆔 A10",
		"    original body",
	}, "\n") .. "\n"

	local ok, err, conflict = source_sync.mutate_card(proj, "a10", {
		lane = "Done",
		priority = "1",
	}, nil, cb)
	equal(ok, true, "mutate_card succeeded despite line drift: " .. tostring(err))
	equal(conflict, false, "no conflict on line drift")

	-- 验证磁盘内容：外部新增行全部保留，第 6 行 A10 精准更新为 Done + 🔺 + ✅
	assert(files[fpath]:find("Added paragraph 1", 1, true) ~= nil, "external lines preserved")
	assert(files[fpath]:find("Another external task", 1, true) ~= nil, "external task A99 preserved")
	local after_a10, find_err = task_writeback.find_task_in_content_by_id(files[fpath], "a10", fpath)
	equal(find_err, nil, "A10 still uniquely addressable")
	assert(after_a10 ~= nil, "A10 found")
	if after_a10 then
		equal(after_a10.line, 6, "A10 relocated to line 6")
		equal(after_a10.lane, "Done", "A10 moved to Done")
		equal(after_a10.priority, "1", "A10 priority updated to 1")
		equal(after_a10.completed, "2026-12-22", "Done auto-stamped ✅ 2026-12-22")
	end
	equal(proj.src_map["a10"].line, 6, "proj.src_map updated to drifted line 6")
	equal(proj.src_map["a10"].lane, "Done", "proj.src_map lane updated to Done")
end)

-- 3. 外部修改日期/优先级/标签并发时离散字段无损合并，且备注保存不误报冲突
test("mutate_card 在外部并发修改日期/优先级/标签时无损合并且保存备注不误报冲突", function()
	local fpath = "/vault/Tasks/Feature.md"
	local files: { [string]: string } = {
		[fpath] = table.concat({
			"- [ ] Implement sync ➕ 2026-12-01 #tern-board 🆔 A20",
			"    initial note",
			"    💬 11111111-1111-1111-1111-111111111111 🌿 feat-sync Session title",
		}, "\n") .. "\n",
	}
	local proj, cb = make_test_project(files)
	source_sync.commit_full_scan(
		proj,
		task_writeback.parse_source_tasks(files[fpath], fpath, "tern-board"),
		proj.epoch,
		nil,
		cb
	)

	-- 模拟外部在 Obsidian 里同时修改了 due、priority 与新增标签 #urgent，但未改动正文 notes
	files[fpath] = table.concat({
		"- [ ] Implement sync ⏫ ➕ 2026-12-01 📅 2026-12-30 #tern-board #urgent 🆔 A20",
		"    initial note",
		"    💬 11111111-1111-1111-1111-111111111111 🌿 feat-sync Session title",
	}, "\n") .. "\n"

	-- 看板侧拖动到 Doing 并保存新备注（携带 expected_notes = "initial note"）
	local ok, err, conflict = source_sync.mutate_card(proj, "a20", {
		lane = "Doing",
		notes = "updated note from board",
		expected_notes = "initial note",
	}, nil, cb)
	equal(ok, true, "discrete merge + notes save succeeded without false conflict: " .. tostring(err))
	equal(conflict, false, "no false conflict when external only changed due/priority/tags")

	local after = proj.src_map["a20"]
	assert(after ~= nil, "a20 remains in src_map")
	if after then
		equal(after.lane, "Doing", "board lane Doing applied")
		equal(after.priority, "2", "external priority ⏫ preserved")
		equal(after.due, "2026-12-30", "external due 📅 2026-12-30 preserved")
		equal(#after.tags, 2, "external tag #urgent preserved alongside #tern-board")
		equal(after.tags[2], "urgent", "second tag is urgent")
		local meta = task_body.parse_body_metadata(after.body)
		equal(meta.notes, "updated note from board", "notes updated")
		equal(#meta.session_links, 1, "existing 💬 session link preserved")
		equal(meta.session_links[1].worktree_branch, "feat-sync", "inline 🌿 branch preserved")
	end
end)

-- 4. 外部修改同一标题或备注时，expected_clean_title / expected_notes CAS 冲突拦截并立即刷新 proj.src_map
test("mutate_card 在外部修改标题或备注时触发 CAS 冲突拦截并立即用最新磁盘内容刷新 src_map", function()
	local fpath = "/vault/Tasks/Conflict.md"
	local files: { [string]: string } = {
		[fpath] = table.concat({
			"- [ ] Old title ➕ 2026-12-01 #tern-board 🆔 A30",
			"    old notes",
		}, "\n") .. "\n",
	}
	local proj, cb = make_test_project(files)
	source_sync.commit_full_scan(
		proj,
		task_writeback.parse_source_tasks(files[fpath], fpath, "tern-board"),
		proj.epoch,
		nil,
		cb
	)

	-- 4a. 外部修改了标题 -> expected_clean_title 触发冲突
	files[fpath] = table.concat({
		"- [ ] External edited title ➕ 2026-12-01 #tern-board 🆔 A30",
		"    old notes",
	}, "\n") .. "\n"

	local ok_title, err_title, conflict_title = source_sync.mutate_card(proj, "a30", {
		clean_title = "Board edited title",
		expected_clean_title = "Old title",
	}, nil, cb)
	equal(ok_title, false, "title CAS conflict rejected write")
	equal(conflict_title, true, "conflict flag is true for title CAS")
	assert(err_title ~= nil and err_title:find("并发冲突", 1, true) ~= nil, "error explains concurrency conflict")
	-- 磁盘保留外部标题，且内存 src_map 已立即刷新为最新磁盘内容
	assert(files[fpath]:find("External edited title", 1, true) ~= nil, "disk keeps external title")
	equal(proj.src_map["a30"].clean_title, "External edited title", "src_map immediately refreshed with latest disk title")

	-- 4b. 外部修改了备注 -> expected_notes 触发冲突
	files[fpath] = table.concat({
		"- [ ] External edited title ➕ 2026-12-01 #tern-board 🆔 A30",
		"    external edited notes",
	}, "\n") .. "\n"

	local ok_notes, err_notes, conflict_notes = source_sync.mutate_card(proj, "a30", {
		notes = "board edited notes",
		expected_notes = "old notes",
	}, nil, cb)
	equal(ok_notes, false, "notes CAS conflict rejected write")
	equal(conflict_notes, true, "conflict flag is true for notes CAS")
	assert(err_notes ~= nil and err_notes:find("并发冲突", 1, true) ~= nil, "error explains notes conflict")
	assert(files[fpath]:find("external edited notes", 1, true) ~= nil, "disk keeps external notes")
	equal(proj.src_map["a30"].body, "external edited notes", "src_map immediately refreshed with latest disk notes")
end)

-- 5. 同文件重复 ID 与跨文件重复 ID 写前双重拦截（写回与删除均拦截）
test("同文件重复 ID 与跨文件重复 ID 在写回与删除前均被双重拦截", function()
	local file_a = "/vault/Tasks/A.md"
	local file_b = "/vault/Tasks/B.md"
	local files: { [string]: string } = {
		[file_a] = table.concat({
			"- [ ] Cross-file dup in A ➕ 2026-12-01 #tern-board 🆔 X1",
			"- [ ] Same-file task ➕ 2026-12-01 #tern-board 🆔 S1",
		}, "\n") .. "\n",
		[file_b] = "- [ ] Cross-file dup in B ➕ 2026-12-01 #tern-board 🆔 X1\n",
	}
	local proj, cb = make_test_project(files)
	local all_tasks = {}
	for _, t in ipairs(task_writeback.parse_source_tasks(files[file_a], file_a, "tern-board")) do
		table.insert(all_tasks, t)
	end
	for _, t in ipairs(task_writeback.parse_source_tasks(files[file_b], file_b, "tern-board")) do
		table.insert(all_tasks, t)
	end
	local scan_res = source_sync.commit_full_scan(proj, all_tasks, proj.epoch, nil, cb)
	equal(proj.duplicate_keys["x1"], true, "cross-file duplicate X1 recorded in proj.duplicate_keys")
	equal(proj.has_sync_conflicts, true, "has_sync_conflicts flagged")
	equal(#(scan_res.conflicts or {}), 1, "1 cross-file conflict detected")

	-- 5a. 跨文件重复 ID：mutate_card 与 delete_card 均被拦截
	local ok_mut_x, err_mut_x = source_sync.mutate_card(proj, "x1", { lane = "Done" }, nil, cb)
	equal(ok_mut_x, false, "mutate_card blocked for cross-file duplicate X1")
	assert(err_mut_x ~= nil and err_mut_x:find("重复", 1, true) ~= nil, "mutate error mentions duplicate")

	local del_x = source_sync.delete_card(proj, "x1", nil, cb)
	equal(del_x.ok, false, "delete_card blocked for cross-file duplicate X1")
	equal(del_x.duplicate_blocked, true, "delete_card sets duplicate_blocked = true")

	-- 5b. 同文件重复 ID（外部在扫描之后才复制到同文件，内存中尚未标记 duplicate_keys["s1"]）
	local before_same_file = table.concat({
		"- [ ] Cross-file dup in A ➕ 2026-12-01 #tern-board 🆔 X1",
		"- [ ] Same-file task ➕ 2026-12-01 #tern-board 🆔 S1",
		"- [ ] Pasted duplicate in same file ➕ 2026-12-02 #tern-board 🆔 S1",
	}, "\n") .. "\n"
	files[file_a] = before_same_file
	equal(proj.duplicate_keys["s1"], nil, "s1 not yet marked in memory before write attempt")

	local ok_mut_s, err_mut_s = source_sync.mutate_card(proj, "s1", { lane = "Doing" }, nil, cb)
	equal(ok_mut_s, false, "mutate_card detects duplicate_in_file and aborts write")
	assert(err_mut_s ~= nil and err_mut_s:find("重复", 1, true) ~= nil, "same-file mutate error mentions duplicate")
	equal(files[file_a], before_same_file, "file A untouched on same-file duplicate mutate")
	equal(proj.duplicate_keys["s1"], true, "duplicate_keys[s1] marked after same-file detection")

	-- 清除内存标记，单独验证 delete_card 的同文件重复检测同样拦截
	proj.duplicate_keys["s1"] = nil
	local del_s = source_sync.delete_card(proj, "s1", nil, cb)
	equal(del_s.ok, false, "delete_card detects duplicate_in_file and aborts delete")
	equal(del_s.duplicate_blocked, true, "delete_card sets duplicate_blocked on same-file duplicate")
	equal(files[file_a], before_same_file, "file A untouched on same-file duplicate delete")
	equal(proj.duplicate_keys["s1"], true, "duplicate_keys[s1] marked after same-file delete block")
end)

-- 6. `create_card` 强制 `inbox_path` 校验 + 父目录不存在报错不建目录 + 父目录存在但文件不存在自动新建
test("create_card 强制 inbox_path 门禁、父目录不存在报错且不建目录、父目录存在时自动新建收件箱", function()
	local files: { [string]: string } = {}
	local dirs: { [string]: boolean } = {
		["/vault"] = true,
		["/vault/Tasks"] = true,
	}
	local next_id_box = { n = 5 }
	local proj, cb = make_test_project(files, dirs, next_id_box)

	-- 6a. 未配置合法 inbox_path 时拒绝建卡
	local bad_cb = table.clone(cb)
	bad_cb.inbox_path = nil
	local ok_no_inbox, err_no_inbox = source_sync.create_card(proj, { clean_title = "Task without inbox" }, nil, bad_cb)
	equal(ok_no_inbox, false, "create_card rejected when inbox_path missing")
	assert(err_no_inbox ~= nil and err_no_inbox:find("inbox_path", 1, true) ~= nil, "error mentions inbox_path")

	-- 6b. inbox_path 父目录不存在时报错，且不跨级建目录、不写文件、不消耗 next_id
	local missing_parent_cb = table.clone(cb)
	missing_parent_cb.inbox_path = "/vault/NonExistent/Sub/Inbox.md"
	local ok_mp, err_mp = source_sync.create_card(proj, { clean_title = "Task missing parent" }, nil, missing_parent_cb)
	equal(ok_mp, false, "create_card rejected when parent dir missing")
	assert(err_mp ~= nil and err_mp:find("父目录不存在", 1, true) ~= nil, "error reports missing parent dir")
	equal(files["/vault/NonExistent/Sub/Inbox.md"], nil, "file not written")
	equal(dirs["/vault/NonExistent/Sub"], nil, "missing parent dir not created")
	equal(next_id_box.n, 5, "next_id not consumed on failed create_card")

	-- 6c. 父目录 `/vault/Tasks` 存在但 `Inbox.md` 文件尚不存在 -> 自动新建并写入任务
	local sid = "22222222-2222-2222-2222-222222222222"
	local epoch_before = proj.epoch
	local ok_new, err_new, created, evicted = source_sync.create_card(proj, {
		lane = "Doing",
		clean_title = "Brand new inbox task",
		notes = "kickoff notes",
		session_link_upsert = {
			session_id = sid,
			title = "Kickoff session",
			worktree_branch = "feat-inbox",
		},
	}, nil, cb)
	equal(ok_new, true, "create_card auto-created Inbox.md: " .. tostring(err_new))
	equal(evicted, false, "not evicted")
	equal(proj.epoch, epoch_before + 1, "proj.epoch bumped on create_card")
	assert(files["/vault/Tasks/Inbox.md"] ~= nil, "Inbox.md created on disk")
	assert(created ~= nil, "created SourceTask returned")
	if created then
		equal(created.id, "5", "allocated 5")
		equal(created.lane, "Doing", "lane is Doing")
		equal(created.created, "2026-12-22", "created date stamped")
		equal(#created.tags, 1, "auto-appended default_tag")
		equal(created.tags[1], "tern-board", "default_tag is tern-board")
		assert(created.body:find("kickoff notes", 1, true) ~= nil, "notes written")
		assert(created.body:find(sid, 1, true) ~= nil, "session link written")
	end
	assert(proj.src_map["5"] ~= nil, "5 immediately added to proj.src_map")
	equal(next_id_box.n, 6, "next_id incremented to 6")
end)

-- 7. `batch_mutate_cards` 批量直写、`expected_priority` 守卫、移除 `default_tag` 退场与 `collect_linked_session_ids`
test("batch_mutate_cards 批量改卡、expected_priority 守卫、标签移除退场与 collect_linked_session_ids", function()
	local fpath = "/vault/Tasks/Batch.md"
	local sid1 = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
	local files: { [string]: string } = {
		[fpath] = table.concat({
			"- [ ] Card 1 ⏫ ➕ 2026-12-01 #tern-board 🆔 B1",
			"    💬 " .. sid1 .. " Session one",
			"- [ ] Card 2 ➕ 2026-12-01 #tern-board 🆔 B2",
		}, "\n") .. "\n",
	}
	local proj, cb = make_test_project(files)
	source_sync.commit_full_scan(
		proj,
		task_writeback.parse_source_tasks(files[fpath], fpath, "tern-board"),
		proj.epoch,
		nil,
		cb
	)

	-- collect_linked_session_ids 纯内存收集已绑定会话 ID
	local linked, owners = source_sync.collect_linked_session_ids(proj)
	equal(linked[sid1], true, "sid1 collected from src_map")
	equal(owners[sid1], "B1", "owner of sid1 is B1")
	local linked_excl = source_sync.collect_linked_session_ids(proj, nil, "b1")
	equal(linked_excl[sid1], nil, "exclude_id_key skips b1")

	-- batch_mutate_cards：B1 expected_priority 不匹配跳过无操作，B2 移除 default_tag 从内存退场但保留源文件任务
	local ok, err, applied_ids, conflict_ids = source_sync.batch_mutate_cards(proj, {
		{
			id_key = "b1",
			patch = {
				priority = "5",
				expected_priority = "1", -- 磁盘实际为 2，应静默跳过
			},
		},
		{
			id_key = "b2",
			patch = {
				tags = { "other" },
			},
		},
	}, nil, cb)
	equal(ok, true, "batch_mutate_cards succeeded: " .. tostring(err))
	equal(#conflict_ids, 0, "no conflicts")
	equal(#applied_ids, 1, "only B2 written to disk")
	equal(applied_ids[1], "b2", "applied id is b2")
	equal(proj.src_map["b1"].priority, "2", "B1 untouched due to expected_priority mismatch")
	equal(proj.src_map["b2"], nil, "B2 evicted from src_map after removing #tern-board")
	assert(files[fpath]:find("Card 2", 1, true) ~= nil and files[fpath]:find("#other", 1, true) ~= nil, "B2 kept intact in source file with #other")
end)

-- 8. `resolve_duplicate_conflicts_async` 重复冲突两阶段修复（跨文件主项更新 + 副本删除/重分配 ID/剥离会话链接）
test("resolve_duplicate_conflicts_async 执行两阶段修复并立即刷新 src_map 与 duplicate_keys", function()
	local main_path = "/vault/Tasks/Main.md"
	local inbox_path = "/vault/Tasks/Inbox.md"
	local sid_shared = "33333333-3333-3333-3333-333333333333"
	local sid_extra = "44444444-4444-4444-4444-444444444444"
	local files: { [string]: string } = {
		[main_path] = table.concat({
			"- [/] Same task ➕ 2026-12-01 #tern-board 🆔 D1",
			"    main note",
			"- [ ] Different task A ➕ 2026-12-01 #tern-board 🆔 D2",
			"    💬 " .. sid_shared .. " Primary session owner",
		}, "\n") .. "\n",
		[inbox_path] = table.concat({
			"- [ ] Same task ➕ 2026-12-01 #tern-board 🆔 D1",
			"    💬 " .. sid_extra .. " Extra session on replica",
			"- [ ] Completely different task B ➕ 2026-12-02 #tern-board 🆔 D2",
			"    💬 " .. sid_shared .. " Copied session link",
		}, "\n") .. "\n",
	}
	local next_id_box = { n = 10 }
	local proj, cb = make_test_project(files, nil, next_id_box)

	local all_tasks = {}
	for _, t in ipairs(task_writeback.parse_source_tasks(files[main_path], main_path, "tern-board")) do
		table.insert(all_tasks, t)
	end
	for _, t in ipairs(task_writeback.parse_source_tasks(files[inbox_path], inbox_path, "tern-board")) do
		table.insert(all_tasks, t)
	end
	local scan_res = source_sync.commit_full_scan(proj, all_tasks, proj.epoch, nil, cb)
	local conflicts = scan_res.conflicts or {}
	equal(#conflicts, 2, "2 duplicate conflicts detected (D1 merge_delete + D2 reassign_id)")
	equal(proj.has_sync_conflicts, true, "has_sync_conflicts true before resolution")

	local res = resolve_conflicts_sync(proj, conflicts, cb)
	equal(#res.errors, 0, "zero errors during conflict resolution")
	equal(res.merged_deleted, 1, "D1 replica merged and deleted")
	equal(res.source_reassigned, 1, "D2 different-title replica reassigned new ID")
	equal(proj.duplicate_keys["d1"], nil, "d1 cleared from duplicate_keys")
	equal(proj.duplicate_keys["d2"], nil, "d2 cleared from duplicate_keys")
	equal(proj.has_sync_conflicts, false, "has_sync_conflicts cleared")

	-- D1 主项位于非 inbox 的 Main.md，合并了副本的 💬 sid_extra，且 Inbox.md 中的 D1 副本已删
	assert(proj.src_map["d1"] ~= nil, "d1 retained in src_map")
	equal(proj.src_map["d1"].path, main_path, "d1 primary is Main.md")
	assert(proj.src_map["d1"].body:find(sid_extra, 1, true) ~= nil, "extra session link merged into D1 primary")
	assert(files[inbox_path]:find("Same task", 1, true) == nil, "D1 replica removed from Inbox.md")

	-- D2 副本在 Inbox.md 获得了新 ID 10，且内存中已立即可见
	assert(proj.src_map["10"] ~= nil, "reassigned replica 10 refreshed in src_map")
	equal(proj.src_map["10"].clean_title, "Completely different task B", "10 preserves replica title")
end)

-- 9. `scanner.run` SM04 纪元栅栏端到端验证：扫描中途直写递增 `epoch` 自动作废旧轮次并重启扫描
test("scanner.run SM04 纪元栅栏在 Walking 中途收到直写时作废旧轮次并重启扫描", function()
	local f1 = "/vault/Tasks/One.md"
	local f2 = "/vault/Tasks/Two.md"
	local files: { [string]: string } = {
		[f1] = "- [ ] Task One ➕ 2026-12-01 #tern-board 🆔 E1\n",
		[f2] = "- [ ] Task Two ➕ 2026-12-01 #tern-board 🆔 E2\n",
	}
	local dirs: { [string]: boolean } = {
		["/vault"] = true,
		["/vault/Tasks"] = true,
	}
	local next_id_box = { n = 100 }
	local proj, cb = make_test_project(files, dirs, next_id_box)

	-- 预置 E1 到内存，以便扫描中途触发一次直写
	source_sync.commit_full_scan(
		proj,
		task_writeback.parse_source_tasks(files[f1], f1, "tern-board"),
		proj.epoch,
		nil,
		cb
	)

	-- 安装内存态 source_sync runtime 与 id_allocator storage，并在测试结束时还原
	local prev_sync_rt = source_sync.get_runtime()
	local prev_alloc_storage = id_allocator.get_storage()

	local now_clock = 0
	local pending_timers: { (WindowCx?) -> () } = {}
	local function schedule_timer(_ms: number, fn: (WindowCx?) -> ())
		table.insert(pending_timers, fn)
	end

	id_allocator.set_storage({
		read_global_next_id = function(): number
			return next_id_box.n
		end,
		write_global_next_id = function(n: number): (boolean, string?)
			next_id_box.n = n
			return true, nil
		end,
	})
	source_sync.set_runtime({
		now_ms = function(): number
			return now_clock
		end,
		timer = schedule_timer,
		warn = function(_msg: string) end,
		file_exists = function(p: string): boolean
			return files[p] ~= nil or dirs[p] == true
		end,
		is_existing_dir = function(p: string): boolean
			return dirs[p] == true
		end,
		read_file = function(p: string): (string?, string?)
			if files[p] == nil then
				return nil, "not found"
			end
			return files[p], nil
		end,
		write_markdown = function(p: string, c: string): (boolean, string?)
			files[p] = c
			return true, nil
		end,
	})

	local ok_run, run_err = pcall(function()
		local observed_states: { string } = {}
		local final_res: source_sync.ScanCommitResult? = nil
		local did_mid_scan_write = false

		-- 每次 read_file 推进时钟超过 SCAN_SLICE_MS，强迫分片让出，以便在中途插入直写
		scanner.run(proj, nil, function(res)
			final_res = res
		end, nil, {
			now_ms = function(): number
				return now_clock
			end,
			timer = schedule_timer,
			fs_exists = function(p: string): boolean
				return files[p] ~= nil or dirs[p] == true
			end,
			fs_list = function(p: string): { string }
				if p == "/vault/Tasks" then
					now_clock += 50
					return { "One.md", "Two.md" }
				end
				error("not a directory")
			end,
			read_file = function(p: string): (string?, string?)
				now_clock += 50
				return files[p], if files[p] then nil else "not found"
			end,
			on_state_changed = function()
				table.insert(observed_states, proj.scanner_state)
			end,
		})

		-- 第一个时间片已列出目录并让出，此时仍处于 Walking；执行一次直写递增 proj.epoch
		equal(proj.scanner_state, "Walking", "scanner is Walking after first slice")
		local ok_w, w_err = source_sync.mutate_card(proj, "e1", { lane = "Doing" }, nil, cb)
		equal(ok_w, true, "mid-scan mutate_card succeeded: " .. tostring(w_err))
		equal(proj.scanner_state, "Invalidated", "bump_epoch transitions Walking -> Invalidated")
		did_mid_scan_write = true

		-- 驱动剩余定时器，验证旧轮次自动重启并以最新磁盘内容完成扫描
		local idx = 1
		while idx <= #pending_timers do
			pending_timers[idx](nil)
			idx += 1
		end

		equal(did_mid_scan_write, true, "mid-scan write executed")
		assert(final_res ~= nil, "restarted scan invoked on_done")
		if final_res then
			equal(final_res.invalidated, false, "restarted scan committed cleanly")
		end
		equal(proj.scanner_state, "Idle", "scanner returned to Idle")
		equal(proj.src_map["e1"].lane, "Doing", "restarted scan reflects mid-scan Doing mutation on E1")
		assert(proj.src_map["e2"] ~= nil, "restarted scan also picked up E2")
	end)

	source_sync.set_runtime(prev_sync_rt)
	id_allocator.set_storage(prev_alloc_storage)
	if not ok_run then
		error(run_err)
	end
end)

test("R-02: scanner 按 realpath/大小写去重且 on_state_changed 传 proj；source_conflicts 别名删后自动恢复唯一副本", function()
	-- 1) scanner 去重软链与大小写别名
	local real_file = "/vault/Tasks/Note.md"
	local alias_dir = "/vault/AliasTasks"
	local alias_file = "/vault/AliasTasks/note.md"
	local raw_md = "- [ ] Alias guarded task #tern-board 🆔 AL1\n"
	local files: { [string]: string } = {
		[real_file] = raw_md,
		[alias_file] = raw_md,
	}
	local proj, cb = make_test_project(files)
	proj.cfg.scan_paths = { "/vault/Tasks", alias_dir }
	proj.cfg.inbox_path = "/vault/Tasks/note.md" -- 大小写别名

	local prev_sync_rt = source_sync.get_runtime()
	local prev_alloc_storage = id_allocator.get_storage()
	local id_box = { n = 200 }
	local timers: { (WindowCx?) -> () } = {}
	id_allocator.set_storage({
		read_global_next_id = function()
			return id_box.n
		end,
		write_global_next_id = function(n: number)
			id_box.n = n
			return true, nil
		end,
	})
	source_sync.set_runtime({
		now_ms = function()
			return 0
		end,
		timer = function(_ms, fn)
			table.insert(timers, fn)
		end,
		warn = function() end,
		file_exists = function(p)
			return p:lower() == real_file:lower()
		end,
		read_file = function(p)
			if p:lower() == real_file:lower() then
				return raw_md, nil
			end
			return nil, "not found"
		end,
		write_markdown = function(p, c)
			files[p] = c
			return true, nil
		end,
	})

	local ok_run, run_err = pcall(function()
		local read_count = 0
		local state_projs: { any } = {}
		local done_res: source_sync.ScanCommitResult? = nil
		scanner.run(proj, nil, function(res)
			done_res = res
		end, nil, {
			now_ms = function()
				return 0
			end,
			timer = function(_ms, fn)
				table.insert(timers, fn)
			end,
			fs_exists = function(p)
				return p:lower() == real_file:lower()
			end,
			fs_list = function(p)
				if p == "/vault/Tasks" or p == alias_dir then
					return { "Note.md" }
				end
				error("not a directory")
			end,
			read_file = function(p)
				read_count += 1
				if p:lower() == real_file:lower() then
					return raw_md, nil
				end
				return nil, "not found"
			end,
			realpath = function(p: string): string?
				if p == alias_dir then
					return "/vault/Tasks"
				end
				return p
			end,
			case_insensitive_fs = true,
			on_state_changed = function(p_arg)
				table.insert(state_projs, p_arg)
			end,
		})
		for _, fn in ipairs(timers) do
			fn(nil)
		end
		equal(read_count, 1, "alias dir + case-alias inbox read physical file only once")
		assert(done_res ~= nil and #(done_res.conflicts or {}) == 0, "no false duplicate conflict from alias")
		assert(#state_projs >= 2 and state_projs[1] == proj, "on_state_changed receives proj")
	end)
	source_sync.set_runtime(prev_sync_rt)
	id_allocator.set_storage(prev_alloc_storage)
	if not ok_run then
		error(run_err)
	end

	-- 2) source_conflicts: 若绕过 scanner 传入指向同一物理文件的双路径冲突，Phase 2 删后重读主项消失并立即恢复
	local physical_content = raw_md
	local alias_proj, alias_cb = make_test_project({})
	alias_cb.read_file = function(p: string)
		if p == "/vault/Real/Note.md" or p == "/vault/Link/Note.md" then
			return physical_content, nil
		end
		return nil, "not found"
	end
	alias_cb.write_file = function(p: string, c: string)
		if p == "/vault/Real/Note.md" or p == "/vault/Link/Note.md" then
			physical_content = c
			return true, nil
		end
		return false, "unknown path"
	end
	local t_a = task_writeback.parse_source_tasks(physical_content, "/vault/Link/Note.md", "tern-board")
	local t_b = task_writeback.parse_source_tasks(physical_content, "/vault/Real/Note.md", "tern-board")
	local scan_r = source_sync.commit_full_scan(alias_proj, { t_a[1], t_b[1] }, alias_proj.epoch, nil, alias_cb)
	equal(#(scan_r.conflicts or {}), 1, "alias pair produced source_duplicate conflict")

	local res_alias = resolve_conflicts_sync(alias_proj, scan_r.conflicts or {}, alias_cb)
	equal(res_alias.merged_deleted, 0, "did not count rolled-back alias delete as merged_deleted")
	equal(res_alias.skipped, 1, "alias delete skipped after rollback")
	equal(physical_content, raw_md, "unique physical copy restored intact")
end)

test("R-05: source_sync.heal_untitled_links_for_project 读取 r.path、去重路径、保留分支并处理未命中冷却", function()
	source_sync.clear_heal_miss_cooldown()
	local sid1 = "11111111-1111-4111-8111-111111111111"
	local sid2 = "22222222-2222-4222-8222-222222222222"
	local fpath = "/vault/Tasks/Heal.md"
	local files = {
		[fpath] = table.concat({
			"- [/] Card 1 #tern-board 🆔 H1",
			"    💬 " .. sid1,
			"- [/] Card 2 #tern-board 🆔 H2",
			"    💬 " .. sid1,
			"- [/] Card 3 #tern-board 🆔 H3",
			"    💬 " .. sid2,
		}, "\n") .. "\n",
	}
	local proj, cb = make_test_project(files)
	source_sync.commit_full_scan(proj, task_writeback.parse_source_tasks(files[fpath], fpath, "tern-board"), proj.epoch, nil, cb)

	local now = 1000
	local read_paths: { string } = {}
	local applied: { any } = {}
	local resolve_calls = 0

	source_sync.heal_untitled_links_for_project(proj, {
		home = "/home/dev",
		fs_list = function()
			return {}
		end,
		json_decode = function()
			return {}
		end,
		now_ms = function()
			return now
		end,
		resolve_jsonl_paths_batch = function(_cwd, _home, reqs)
			resolve_calls += 1
			local out = {}
			for _, r in ipairs(reqs) do
				if r.session_id == sid1 then
					table.insert(out, { path = "/sessions/s1.jsonl", worktree_branch = "feat-s1" })
				else
					table.insert(out, { path = nil })
				end
			end
			return out
		end,
		read_first_line_titles_batch = function(paths, _pr, _fr, _jd, _cx, on_done)
			read_paths = paths
			on_done({ ["/sessions/s1.jsonl"] = "  Healed Title  " }, nil)
		end,
		apply_updates = function(updates)
			applied = updates
		end,
	})

	equal(#read_paths, 1, "duplicate jsonl paths deduplicated before batch read")
	equal(#applied, 2, "both cards sharing sid1 received trimmed title")
	equal(applied[1].title, "Healed Title", "title trimmed")
	equal(applied[1].worktree_branch, "feat-s1", "r.worktree_branch preserved")

	-- sid2 未命中应进入冷却，冷却期内再次调用不会再为 sid2 发起解析
	proj.src_map["h1"].body = "💬 " .. sid1 .. " 🌿 feat-s1 Healed Title"
	proj.src_map["h2"].body = "💬 " .. sid1 .. " 🌿 feat-s1 Healed Title"
	source_sync.heal_untitled_links_for_project(proj, {
		home = "/home/dev",
		fs_list = function()
			return {}
		end,
		json_decode = function()
			return {}
		end,
		now_ms = function()
			return now + 1000
		end,
		resolve_jsonl_paths_batch = function()
			resolve_calls += 1
			return {}
		end,
		read_first_line_titles_batch = function() end,
		apply_updates = function() end,
	})
	equal(resolve_calls, 1, "missed sid2 skipped during cooldown")
	source_sync.clear_heal_miss_cooldown()
end)

test("R-11/R-12/R-14/D1-14: 增量标签保留并发外部标签、禁止复活非泳道任务、部分 CAS 冲突不回退已写成功卡、next-id 写失败中止建卡", function()
	local fpath = "/vault/Tasks/Mix.md"
	local files = {
		[fpath] = table.concat({
			"- [ ] Card A #tern-board #old 🆔 M1",
			"- [ ] Card B #tern-board 🆔 M2",
			"- [ ] Card C #tern-board 🆔 M3",
		}, "\n") .. "\n",
	}
	local proj, cb = make_test_project(files)
	source_sync.commit_full_scan(proj, task_writeback.parse_source_tasks(files[fpath], fpath, "tern-board"), proj.epoch, nil, cb)

	-- 外部在磁盘上：为 M1 新增 #ext 标签；改写 M2 标题（制造 CAS 冲突）；将 M3 改为已取消 `[-]`
	files[fpath] = table.concat({
		"- [ ] Card A #tern-board #old #ext 🆔 M1",
		"- [ ] Card B External #tern-board 🆔 M2",
		"- [-] Card C #tern-board 🆔 M3",
	}, "\n") .. "\n"

	-- 同文件批量修改：M1 增量加 #new 删 #old；M2 标题 CAS 冲突；M3 尝试改回 Doing（应被 R-12 拒绝）
	local ok, _err, applied_ids, conflict_ids = source_sync.batch_mutate_cards(proj, {
		{ id_key = "m1", patch = { tags_add = { "new" }, tags_remove = { "old" } } },
		{ id_key = "m2", patch = { clean_title = "Board B", expected_clean_title = "Card B" } },
		{ id_key = "m3", patch = { lane = "Doing" } },
	}, nil, cb)
	equal(ok, false, "batch returns false due to M2 CAS and M3 inactive")
	equal(#applied_ids, 1, "M1 applied")
	equal(#conflict_ids, 2, "M2 and M3 reported as conflicts")
	-- R-11 + R-14: M1 内存和磁盘均保留并发 #ext、新增 #new、移除 #old（未被 M2/M3 刷新覆盖回旧内容）
	assert(proj.src_map["m1"] ~= nil, "M1 still in src_map")
	assert(proj.src_map["m1"].raw_text:find("#ext", 1, true) ~= nil, "R-11 external #ext preserved")
	assert(proj.src_map["m1"].raw_text:find("#new", 1, true) ~= nil, "R-14 updated M1 kept in src_map after refresh")
	assert(proj.src_map["m1"].raw_text:find("#old", 1, true) == nil, "#old removed")
	-- R-12: M3 绝不复活为 Backlog/Doing，且已从 src_map 移除
	equal(proj.src_map["m3"], nil, "R-12 cancelled M3 evicted from src_map")
	assert(files[fpath]:find("- [-] Card C", 1, true) ~= nil, "R-12 M3 stayed cancelled on disk")

	-- D1-14: write_next_id 写失败时 create_card 中止且不写收件箱
	local fail_cb = table.clone(cb)
	fail_cb.write_next_id = function(_n: number)
		return false, "EIO"
	end
	local ok_c, err_c = source_sync.create_card(proj, { clean_title = "Should fail" }, nil, fail_cb)
	equal(ok_c, false, "create_card aborted when next-id write fails")
	assert(err_c ~= nil and err_c:find("EIO", 1, true) ~= nil, "error includes EIO")
	equal(files["/vault/Tasks/Inbox.md"], nil, "inbox untouched on next-id write failure")
end)

test("R-13: 扫描不完整时保留失败文件/失败目录/未扫描文件的旧卡片，同时移除已成功扫描文件中已删卡片", function()
	local ok_file = "/vault/Tasks/Ok.md"
	local fail_file = "/vault/Tasks/Fail.md"
	local dir_file = "/vault/Tasks/Sub/Sub.md"
	local files = {
		[ok_file] = "- [ ] Keep Ok #tern-board 🆔 K1\n- [ ] Delete Ok #tern-board 🆔 K2\n",
		[fail_file] = "- [ ] Keep Fail #tern-board 🆔 K3\n",
		[dir_file] = "- [ ] Keep Dir #tern-board 🆔 K4\n",
	}
	local proj, cb = make_test_project(files)
	local init_tasks = {}
	for _, p in ipairs({ ok_file, fail_file, dir_file }) do
		for _, t in ipairs(task_writeback.parse_source_tasks(files[p], p, "tern-board")) do
			table.insert(init_tasks, t)
		end
	end
	source_sync.commit_full_scan(proj, init_tasks, proj.epoch, nil, cb)
	assert(proj.src_map["k1"] and proj.src_map["k2"] and proj.src_map["k3"] and proj.src_map["k4"], "all 4 seeded")

	-- 第二轮扫描：ok_file 成功扫描且 K2 已被删；fail_file 读失败；/vault/Tasks/Sub 列目录失败
	local res = source_sync.commit_full_scan(
		proj,
		task_writeback.parse_source_tasks("- [ ] Keep Ok #tern-board 🆔 K1\n", ok_file, "tern-board"),
		proj.epoch,
		nil,
		cb,
		{
			failed_files = { [fail_file] = true },
			failed_dirs = { ["/vault/Tasks/Sub"] = true },
			scanned_files = { [ok_file] = true },
		}
	)
	equal(res.scan_incomplete, true, "marked scan_incomplete")
	assert(proj.src_map["k1"] ~= nil, "K1 kept")
	equal(proj.src_map["k2"], nil, "deleted K2 in cleanly scanned ok_file removed")
	assert(proj.src_map["k3"] ~= nil, "K3 in failed_file preserved")
	assert(proj.src_map["k4"] ~= nil, "K4 inside failed_dir preserved")

	-- R-13: scanner MAX_TASKS 仅计 `importable or id_key ~= nil`，超过 1000 条无关普通清单项不应触发截断
	local noise_lines: { string } = {}
	for i = 1, 1050 do
		table.insert(noise_lines, "- [ ] Unrelated checklist item " .. tostring(i))
	end
	table.insert(noise_lines, "- [ ] Real board card #tern-board 🆔 R99")
	local big_file = "/vault/Tasks/Big.md"
	local big_md = table.concat(noise_lines, "\n") .. "\n"
	local proj_cap, _ = make_test_project({ [big_file] = big_md })
	proj_cap.cfg.scan_paths = { big_file }
	proj_cap.cfg.inbox_path = big_file
	local prev_rt = source_sync.get_runtime()
	local prev_st = id_allocator.get_storage()
	local cap_timers: { (WindowCx?) -> () } = {}
	id_allocator.set_storage({
		read_global_next_id = function()
			return 1
		end,
		write_global_next_id = function()
			return true, nil
		end,
	})
	source_sync.set_runtime({
		now_ms = function()
			return 0
		end,
		timer = function(_ms, fn)
			table.insert(cap_timers, fn)
		end,
		warn = function() end,
		file_exists = function(p)
			return p == big_file
		end,
		read_file = function(p)
			return if p == big_file then big_md else nil, nil
		end,
		write_markdown = function()
			return true, nil
		end,
	})
	local ok_cap, err_cap = pcall(function()
		local cap_res: source_sync.ScanCommitResult? = nil
		scanner.run(proj_cap, nil, function(r)
			cap_res = r
		end, nil, {
			now_ms = function()
				return 0
			end,
			timer = function(_ms, fn)
				table.insert(cap_timers, fn)
			end,
			fs_exists = function(p)
				return p == big_file
			end,
			fs_list = function()
				return {}
			end,
			read_file = function(p)
				return if p == big_file then big_md else nil, nil
			end,
		})
		for _, fn in ipairs(cap_timers) do
			fn(nil)
		end
		assert(cap_res ~= nil and cap_res.scan_incomplete == false, "1050 unrelated checklist items did not trigger MAX_TASKS truncation")
		assert(proj_cap.src_map["r99"] ~= nil, "board task after 1050 unrelated items imported cleanly")
	end)
	source_sync.set_runtime(prev_rt)
	id_allocator.set_storage(prev_st)
	if not ok_cap then
		error(err_cap)
	end
end)

test("R-16 & R-17: 混合同文件+跨文件副本同趟无行号漂移、未解决非 ID 冲突保留 has_sync_conflicts、content_duplicate 区分泳道与文件", function()
	-- R-17: 不同泳道或不同文件同名任务不触发 content_duplicate；同文件同泳道同名触发
	local f1 = "/vault/Tasks/One.md"
	local f2 = "/vault/Tasks/Two.md"
	local doc1 = table.concat({
		"- [ ] Repeat item #tern-board 🆔 C1",
		"- [x] Repeat item #tern-board 🆔 C2",
		"- [ ] Same lane dup #tern-board 🆔 C3",
		"- [ ] Same lane dup #tern-board 🆔 C4",
	}, "\n") .. "\n"
	local doc2 = "- [ ] Repeat item #tern-board 🆔 C5\n"
	local proj_c, cb_c = make_test_project({ [f1] = doc1, [f2] = doc2 })
	local tasks_c = {}
	for _, t in ipairs(task_writeback.parse_source_tasks(doc1, f1, "tern-board")) do
		table.insert(tasks_c, t)
	end
	for _, t in ipairs(task_writeback.parse_source_tasks(doc2, f2, "tern-board")) do
		table.insert(tasks_c, t)
	end
	local scan_c = source_sync.commit_full_scan(proj_c, tasks_c, proj_c.epoch, nil, cb_c)
	equal(#(scan_c.conflicts or {}), 1, "only same-file same-lane C3/C4 flagged as content_duplicate")
	equal((scan_c.conflicts :: any)[1].kind, "content_duplicate", "conflict kind is content_duplicate")

	-- R-16: 混合同文件+跨文件副本（主项在 Main.md 行 1 需新增正文，同文件副本在 Main.md 行 2，跨文件副本在 Inbox.md 行 1）
	local main_p = "/vault/Tasks/Main.md"
	local inbox_p = "/vault/Tasks/Inbox.md"
	local sid_a = "55555555-5555-4555-8555-555555555555"
	local sid_b = "66666666-6666-4666-8666-666666666666"
	local mix_files = {
		[main_p] = table.concat({
			"- [/] Mixed dup #tern-board 🆔 X9",
			"- [ ] Mixed dup #tern-board 🆔 X9",
			"    💬 " .. sid_a .. " Colocated session",
		}, "\n") .. "\n",
		[inbox_p] = table.concat({
			"- [ ] Mixed dup #tern-board 🆔 X9",
			"    💬 " .. sid_b .. " Cross-file session",
		}, "\n") .. "\n",
	}
	local proj_m, cb_m = make_test_project(mix_files)
	local mix_tasks = {}
	for _, p in ipairs({ main_p, inbox_p }) do
		for _, t in ipairs(task_writeback.parse_source_tasks(mix_files[p], p, "tern-board")) do
			table.insert(mix_tasks, t)
		end
	end
	local scan_m = source_sync.commit_full_scan(proj_m, mix_tasks, proj_m.epoch, nil, cb_m)
	local res_m = resolve_conflicts_sync(proj_m, scan_m.conflicts or {}, cb_m)
	equal(#res_m.errors, 0, "mixed colocated + cross-file conflict resolved without line drift")
	equal(res_m.merged_deleted, 2, "both colocated and cross-file replicas deleted")
	assert(proj_m.src_map["x9"].body:find(sid_a, 1, true) ~= nil, "colocated session merged into primary")
	assert(proj_m.src_map["x9"].body:find(sid_b, 1, true) ~= nil, "cross-file session merged into primary")

	-- R-16: 未解决的 content_duplicate（写失败）必须保留 has_sync_conflicts = true
	local fail_cb_c = table.clone(cb_c)
	fail_cb_c.write_file = function()
		return false, "read-only"
	end
	resolve_conflicts_sync(proj_c, scan_c.conflicts or {}, fail_cb_c)
	equal(proj_c.has_sync_conflicts, true, "unresolved content_duplicate keeps has_sync_conflicts = true")
end)

return cases
