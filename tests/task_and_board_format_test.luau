--!strict
-- Layer 2 `task_*` 与 `board_model` 核心解析、写回、正文元数据、排序与同文件重复 ID 防护测试：
-- 1. 13 项标准 Emoji 内联属性（Obsidian Tasks 规范）与零残留 `clean_title`、严格负向边界
-- 2. Callout 单行约束与缩进正文提取（遇空行即止）
-- 3. `sanitize_task_line` 原位更新 vs 保序追加与 Done ✅ 自动维护
-- 4. 按 ID 寻址写回/批量替换/删除（含同文件重复 ID 返回 `duplicate_in_file` 拦截）与顶部 Prepend
-- 5. `board_model.compare_cards` 确定性多级排序、自动派发 ⚡、模型 🤖 与解析缓存隔离

local board_model = require("../lib/domain/board_model")
local task_body = require("../lib/domain/task_body")
local task_properties = require("../lib/domain/task_properties")
local task_sanitize = require("../lib/domain/task_sanitize")
local task_writeback = require("../lib/domain/task_writeback")
local text = require("../lib/domain/text")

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

-- 1. All 13 standard Emoji inline properties (Obsidian Tasks) and strict negative cases
test("parse_properties extracts all 13 Obsidian Tasks Emoji properties and ignores Dataview/Native/non-intersection/non-strict forms", function()
	local raw_emoji =
		"Implement dual-channel sync 🔺 ➕ 2026-11-01 🛫 2026-11-02 ⏳ 2026-11-03 📅 2026-11-08 #tern-board #dev/luau <mark>#ui</mark> ⛔ A1, A2 🔁 every 2 weeks 🏁 keep ✅ 2026-11-08 ❌ 2026-11-07 🆔 A42"
	local p1 = task_properties.parse_properties(raw_emoji, "x")
	equal(p1.status, "x", "emoji status")
	equal(p1.priority, "1", "emoji priority 🔺 -> 1")
	equal(p1.created, "2026-11-01", "emoji created")
	equal(p1.start_date, "2026-11-02", "emoji startDate")
	equal(p1.scheduled, "2026-11-03", "emoji scheduled")
	equal(p1.due, "2026-11-08", "emoji due")
	equal(#p1.tags, 3, "emoji tag count")
	equal(p1.tags[1], "tern-board", "emoji tag 1")
	equal(p1.tags[2], "dev/luau", "emoji tag 2")
	equal(p1.tags[3], "ui", "tag stripped of <mark>")
	equal(p1.depends_on, "A1, A2", "emoji dependsOn")
	equal(p1.recurrence, "every 2 weeks", "emoji recurrence")
	equal(p1.on_completion, "keep", "emoji onCompletion")
	equal(p1.completion, "2026-11-08", "emoji completion")
	equal(p1.cancelled_date, "2026-11-07", "emoji cancelledDate")
	equal(p1.id, "A42", "emoji id")
	equal(p1.id_key, "a42", "emoji id_key")
	equal(p1.clean_title, "Implement dual-channel sync", "emoji clean_title zero residue")

	-- Dataview & Native syntax are NOT parsed and stay intact in clean_title
	local raw_dv = "Fix parser [priority:: 2] [due:: 2026-10-10] [id:: B99] #backend"
	local p2 = task_properties.parse_properties(raw_dv, "/")
	equal(p2.priority, nil, "dataview priority ignored")
	equal(p2.due, nil, "dataview due ignored")
	equal(p2.id, nil, "dataview id ignored")
	equal(p2.id_status, "missing", "dataview id_status is missing")
	equal(p2.tags[1], "backend", "tag still parsed")
	equal(p2.clean_title, "Fix parser [priority:: 2] [due:: 2026-10-10] [id:: B99]", "dataview preserved as text")

	local raw_native = "Native task @priority(3) @due(2026-11-05) @id(A7)"
	local p3 = task_properties.parse_properties(raw_native, "<")
	equal(p3.priority, nil, "native priority ignored")
	equal(p3.due, nil, "native due ignored")
	equal(p3.id, nil, "native id ignored")
	equal(p3.id_status, "missing", "native id_status is missing")
	equal(p3.clean_title, raw_native, "native preserved as text")

	-- Removed non-intersection properties (⏰ time, leading HH:MM - HH:MM, (@...) reminder) stay in clean_title
	local raw_removed = "09:00 - 10:30 Meeting ⏰ [09:00 - 10:30] (@2026-11-08 09:00) (@09:00) 🆔 R1"
	local p4 = task_properties.parse_properties(raw_removed, " ")
	equal(p4.id, "R1", "id still parsed beside removed properties")
	equal(p4.clean_title, "09:00 - 10:30 Meeting ⏰ [09:00 - 10:30] (@2026-11-08 09:00) (@09:00)", "time and reminder preserved as text")

	-- Obsidian Tasks DefaultTaskSerializer.ts rules: optional space (' *') and ⌛/📆/🗓 alt symbols are accepted
	local raw_no_space = "No space ➕2026-11-01 🛫2026-11-02 ⌛2026-11-03 📆2026-11-08 ✅2026-11-08 ❌2026-11-07 ⛔A1 🔁every day 🏁keep 🆔A9"
	local p5 = task_properties.parse_properties(raw_no_space, " ")
	equal(p5.created, "2026-11-01", "optional-space created parsed")
	equal(p5.start_date, "2026-11-02", "optional-space start parsed")
	equal(p5.scheduled, "2026-11-03", "optional-space ⌛ scheduled parsed")
	equal(p5.due, "2026-11-08", "optional-space 📆 due parsed")
	equal(p5.completion, "2026-11-08", "optional-space completion parsed")
	equal(p5.cancelled_date, "2026-11-07", "optional-space cancelled parsed")
	equal(p5.depends_on, "A1", "optional-space depends_on parsed")
	equal(p5.recurrence, "every day", "optional-space recurrence parsed")
	equal(p5.on_completion, "keep", "optional-space on_completion parsed")
	equal(p5.id, "A9", "optional-space id parsed")
	equal(p5.id_status, "valid", "optional-space id is valid")
	equal(p5.clean_title, "No space", "optional-space tokens stripped from clean_title")

	local p_alt_due2 = task_properties.parse_properties("Spiral calendar 🗓 2026-12-25", " ")
	equal(p_alt_due2.due, "2026-12-25", "🗓 due alt parsed")
	equal(p_alt_due2.clean_title, "Spiral calendar", "🗓 stripped from clean_title")

	-- Compact back-to-back emoji dates without space between them
	local p_compact_dates = task_properties.parse_properties("任务 📅2026-12-25⌛2026-12-24", " ")
	equal(p_compact_dates.due, "2026-12-25", "compact adjacent due parsed")
	equal(p_compact_dates.scheduled, "2026-12-24", "compact adjacent scheduled parsed")
	equal(p_compact_dates.clean_title, "任务", "compact adjacent dates stripped from clean_title")

	-- Strict YYYY-MM-DD date matching (rejects DD-MM-YYYY and ISO timestamp)
	local raw_bad_dates = "Bad dates 📅 25-12-2026 ✅ 2026-12-25T21:52:22 🛫 20-12-2026"
	local p6 = task_properties.parse_properties(raw_bad_dates, " ")
	equal(p6.due, nil, "DD-MM-YYYY due ignored")
	equal(p6.completion, nil, "ISO timestamp completion ignored")
	equal(p6.start_date, nil, "DD-MM-YYYY start ignored")
	equal(p6.clean_title, raw_bad_dates, "bad dates preserved as text")

	-- Invalid ID or bare trailing 🆔 still yields invalid
	local p_inv_zh = task_properties.parse_properties("非法ID 🆔 中文", " ")
	equal(p_inv_zh.id_status, "invalid", "non-ASCII id is invalid")
	local p_inv_bare = task_properties.parse_properties("裸ID 🆔", " ")
	equal(p_inv_bare.id_status, "invalid", "bare trailing 🆔 is invalid")
end)

-- 2. Callout single-line constraint & `extract_body` stopping at first blank line
test("parse_source_tasks enforces Callout single-line constraint and stops body at first blank line", function()
	local md = table.concat({
		"> - [ ] Callout task #tern-board ➕ 2026-11-08 🆔 A1",
		">     Indented line inside callout that must NOT attach to callout task",
		"",
		"- [/] Normal task with body and sub-tasks #tern-board ➕ 2026-11-08 🆔 A2",
		"    First note line",
		"    - [ ] Sub-task item 1",
		"    - [x] Sub-task item 2",
		"    💬 01a19ca9-c6d9-741f-a0a2-034019194ae0 🌿 feat-sync Refactor sync",
		"",
		"    Line after blank line must NOT be part of task body",
		"- [X] Uppercase X done task #tern-board 🆔 A3",
		"- [-] Cancelled task #tern-board 🆔 A4",
	}, "\n")

	local tasks = task_writeback.parse_source_tasks(md, "/vault/Tasks.md", "tern-board")
	equal(#tasks, 4, "4 top-level tasks parsed (sub-tasks stay inside A2 body)")

	-- Callout task A1: single-line constraint
	equal(tasks[1].id, "A1", "task 1 ID")
	equal(tasks[1].has_callout, true, "task 1 has_callout")
	equal(tasks[1].body, "", "callout task has empty body")
	equal(tasks[1].line, 1, "callout start line")
	equal(tasks[1].end_line, 1, "callout end line is single line")

	-- Normal task A2: body stops at first empty line and retains sub-tasks
	equal(tasks[2].id, "A2", "task 2 ID")
	equal(tasks[2].lane, "Doing", "task 2 lane")
	equal(tasks[2].line, 4, "task 2 start line")
	equal(tasks[2].end_line, 8, "task 2 end line stops before blank line 9")
	equal(
		tasks[2].body,
		table.concat({
			"First note line",
			"- [ ] Sub-task item 1",
			"- [x] Sub-task item 2",
			"💬 01a19ca9-c6d9-741f-a0a2-034019194ae0 🌿 feat-sync Refactor sync",
		}, "\n"),
		"task 2 body content"
	)

	-- Uppercase `[X]` maps to Done and is importable; `[-]` remains non-active
	equal(tasks[3].id, "A3", "task 3 ID")
	equal(tasks[3].lane, "Done", "[X] maps to Done lane")
	equal(tasks[3].importable, true, "[X] is importable")
	equal(tasks[4].id, "A4", "task 4 ID")
	equal(tasks[4].lane, nil, "[-] has nil lane")
	equal(tasks[4].importable, false, "[-] is not importable")
end)

-- 3. `sanitize_task_line` in-place replacement vs ordered append, Done ✅ auto-add/strip
test("sanitize_task_line updates properties in-place, preserves 15 attributes, and handles Done transition", function()
	local orig = "Write spec ⏫ ➕ 2026-11-01 🛫 2026-11-02 📅 2026-11-05 #tern-board 🆔 A10"
	-- Update due in-place and move to Done
	local done_line = task_sanitize.sanitize_task_line(orig, {
		due = "2026-11-09",
		lane = "Done",
		today = "2026-11-08",
		id = "A10",
	})
	equal(
		done_line,
		"Write spec ⏫ ➕ 2026-11-01 🛫 2026-11-02 📅 2026-11-09 #tern-board ✅ 2026-11-08 🆔 A10",
		"in-place due update + Done completion date inserted before ID"
	)

	-- Move out of Done and clear due
	local reopened_line = task_sanitize.sanitize_task_line(done_line, {
		due = false,
		lane = "Doing",
		today = "2026-11-08",
		id = "A10",
	})
	equal(
		reopened_line,
		"Write spec ⏫ ➕ 2026-11-01 🛫 2026-11-02 #tern-board 🆔 A10",
		"leaving Done strips ✅ and clearing due removes 📅 while keeping ⏫, ➕, 🛫"
	)

	-- Editing clean_title preserves all non-editable inline attributes
	local retitled = task_sanitize.sanitize_task_line(reopened_line, {
		clean_title = "Updated spec title",
		tags = { "tern-board", "urgent" },
		id = "A10",
	})
	equal(
		retitled,
		"Updated spec title ⏫ ➕ 2026-11-01 🛫 2026-11-02 #tern-board #urgent 🆔 A10",
		"clean_title update preserves priority/created/start in-place and appends new tag before ID"
	)
end)

-- 4. ID-addressed `replace_task_by_id` / `remove_task_by_id` & `prepend_tasks_to_file`
test("replace_task_by_id, remove_task_by_id, and prepend_tasks_to_file respect frontmatter, H1, BOM, and CRLF", function()
	local src = "\239\187\191---\r\ntitle: Tasks\r\n---\r\n\r\n# My Project Tasks\r\n\r\n- [ ] Existing task ➕ 2026-11-01 #tern-board 🆔 A1\r\n    Old note\r\n"
	local prepended = task_writeback.prepend_tasks_to_file(src, {
		{
			lane = "Ready",
			raw_text = "Prepended task ➕ 2026-11-08 #tern-board 🆔 A2",
			body = "New note line",
		},
	})
	-- Verify BOM and CRLF preserved, and A2 is inserted right after `# My Project Tasks\r\n\r\n` before A1
	equal(prepended:sub(1, 3), "\239\187\191", "BOM preserved on prepend")
	local tasks = task_writeback.parse_source_tasks(prepended, "/vault/Tasks.md", "tern-board")
	equal(#tasks, 2, "2 tasks after prepend")
	equal(tasks[1].id, "A2", "A2 is first task in file (prepended at top)")
	equal(tasks[1].lane, "Ready", "A2 lane is Ready ([<])")
	equal(tasks[2].id, "A1", "A1 is second task in file")

	-- Replace A1 by ID (even though its line number shifted down after prepend!)
	local replaced, rep_err = task_writeback.replace_task_by_id(
		prepended,
		"a1",
		"Done",
		"Existing task ➕ 2026-11-01 #tern-board ✅ 2026-11-08 🆔 A1",
		"Updated note"
	)
	equal(rep_err, nil, "replace_task_by_id succeeded without line number cache")
	local after_rep = task_writeback.parse_source_tasks(replaced :: string, "/vault/Tasks.md", "tern-board")
	equal(after_rep[2].lane, "Done", "A1 updated to Done")
	equal(after_rep[2].body, "Updated note", "A1 body updated")

	-- Remove A2 by ID
	local removed, rem_err = task_writeback.remove_task_by_id(replaced :: string, "a2")
	equal(rem_err, nil, "remove_task_by_id succeeded")
	local after_rem = task_writeback.parse_source_tasks(removed :: string, "/vault/Tasks.md", "tern-board")
	equal(#after_rem, 1, "only 1 task remains after removing A2")
	equal(after_rem[1].id, "A1", "remaining task is A1")
end)

-- 5. Body metadata: inline `💬 <uuid> [🌿 <branch>] [<title>]`, standalone `🌿 <branch>` consumption, and `⚠️` FIFO consumption
test("append_or_update_session_link consumes standalone worktree branch and warning note", function()
	local body = table.concat({
		"Design notes",
		"🌿 feat-wt",
		"⚠️ Agent Session ID not detected",
	}, "\n")

	-- Link session with worktree branch `feat-wt` (untitled initially)
	local b1 = task_body.append_or_update_session_link(
		body,
		"11111111-2222-3333-4444-555555555555",
		nil,
		"feat-wt"
	)
	equal(
		b1,
		"Design notes\n💬 11111111-2222-3333-4444-555555555555 🌿 feat-wt",
		"standalone 🌿 feat-wt and ⚠️ note consumed into inline 💬 link"
	)

	-- Later heal title in-place
	local b2 = task_body.append_or_update_session_link(
		b1,
		"11111111-2222-3333-4444-555555555555",
		"Implement worktree flow",
		nil
	)
	equal(
		b2,
		"Design notes\n💬 11111111-2222-3333-4444-555555555555 🌿 feat-wt Implement worktree flow",
		"title healed in-place while preserving 🌿 feat-wt"
	)

	-- Extract worktree branches includes inline branch
	local branches = task_body.extract_worktree_branches(b2)
	equal(#branches, 1, "1 branch extracted")
	equal(branches[1], "feat-wt", "extracted inline branch feat-wt")

	-- Done cleanup removes `🌿 feat-wt` from inline `💬` link while keeping `💬 <uuid> <title>`
	local b3, removed = task_body.remove_worktree_branch_from_body(b2, "feat-wt")
	equal(removed, true, "branch removed flag")
	equal(
		b3,
		"Design notes\n💬 11111111-2222-3333-4444-555555555555 Implement worktree flow",
		"inline 🌿 feat-wt stripped while keeping 💬 <uuid> <title>"
	)
end)

-- 6. `board_model.compare_cards` 统一确定性排序：completed desc -> due asc -> priority asc (nil=3.5) -> scheduled asc (nil first) -> start_date asc (nil first) -> created desc -> id_key lex desc
test("board_model.compare_cards 按 7 级确定性规则稳定排序卡片", function()
	local done_doc = table.concat({
		"- [x] Older done task ✅ 2026-11-01 ➕ 2026-10-15 🆔 A1",
		"- [x] Newer done later due ✅ 2026-11-09 📅 2026-11-15 ➕ 2026-10-25 🆔 A2",
		"- [x] Newer done earlier due ✅ 2026-11-09 📅 2026-11-10 ➕ 2026-10-01 🆔 A3",
		"- [x] Newer done no due newer created ✅ 2026-11-09 ➕ 2026-10-20 🆔 A6",
		"- [x] Newer done no due older created ✅ 2026-11-09 ➕ 2026-10-05 🆔 A7",
		"- [x] No done date task a4 ➕ 2026-10-30 🆔 A4",
		"- [x] No done date task a5 ➕ 2026-10-30 🆔 A5",
	}, "\n")
	local done_cards = task_writeback.parse_source_tasks(done_doc, "/vault/Done.md", nil, nil)
	table.sort(done_cards, board_model.compare_cards)

	equal(#done_cards, 7, "7 cards in Done")
	equal(done_cards[1].id, "A3", "1st done: ✅ 2026-11-09 📅 2026-11-10 (due val first)")
	equal(done_cards[2].id, "A2", "2nd done: ✅ 2026-11-09 📅 2026-11-15")
	equal(done_cards[3].id, "A6", "3rd done: ✅ 2026-11-09 no due ➕ 2026-10-20")
	equal(done_cards[4].id, "A7", "4th done: ✅ 2026-11-09 no due ➕ 2026-10-05")
	equal(done_cards[5].id, "A1", "5th done: ✅ 2026-11-01")
	equal(done_cards[6].id, "A5", "6th done: no completed, same created, id_key lex desc a5 > a4")
	equal(done_cards[7].id, "A4", "7th done: no completed, same created, a4")

	local backlog_doc = table.concat({
		"- [ ] Due earlier low prio 📅 2026-11-12 🔽 ➕ 2026-11-09 🆔 A11",
		"- [ ] Due earlier no prio 📅 2026-11-12 ➕ 2026-11-01 🆔 A12",
		"- [ ] Due earlier medium prio 📅 2026-11-12 🔼 ➕ 2026-11-01 🆔 A13",
		"- [ ] Due later highest prio 📅 2026-11-20 🔺 ➕ 2026-11-09 🆔 A10",
		"- [ ] No due prio 1 🔺 ➕ 2026-11-01 🆔 B1",
		"- [ ] No due prio 3 🔼 ➕ 2026-11-01 🆔 B3",
		"- [ ] No due no prio no sched created 11-08 A10 ➕ 2026-11-08 🆔 A100",
		"- [ ] No due no prio no sched created 11-08 A2 ➕ 2026-11-08 🆔 A2",
		"- [ ] No due no prio no sched created 11-08 A9 ➕ 2026-11-08 🆔 A9",
		"- [ ] No due no prio no sched no created 🆔 A999",
		"- [ ] No due no prio no sched start early 🛫 2026-11-05 ➕ 2026-11-09 🆔 ST1",
		"- [ ] No due no prio no sched start late 🛫 2026-11-20 ➕ 2026-11-10 🆔 ST2",
		"- [ ] No due no prio sched early ⏳ 2026-11-10 ➕ 2026-11-09 🆔 S1",
		"- [ ] No due no prio sched early with start ⏳ 2026-11-10 🛫 2026-11-08 ➕ 2026-11-10 🆔 S1S",
		"- [ ] No due no prio sched late ⏳ 2026-11-15 ➕ 2026-11-09 🆔 S2",
		"- [ ] No due prio 4 🔽 ➕ 2026-11-09 🆔 B4",
		"- [ ] No due prio 5 ⏬ ➕ 2026-11-09 🆔 B5",
	}, "\n")
	local backlog_cards = task_writeback.parse_source_tasks(backlog_doc, "/vault/Backlog.md", nil, nil)
	table.sort(backlog_cards, board_model.compare_cards)

	equal(#backlog_cards, 17, "17 cards in Backlog")
	equal(backlog_cards[1].id, "A13", "1st: 📅 2026-11-12 priority 3")
	equal(backlog_cards[2].id, "A12", "2nd: 📅 2026-11-12 priority nil (3.5)")
	equal(backlog_cards[3].id, "A11", "3rd: 📅 2026-11-12 priority 4")
	equal(backlog_cards[4].id, "A10", "4th: 📅 2026-11-20 (due val beats no due even with prio 1)")
	equal(backlog_cards[5].id, "B1", "5th: no due, prio 1")
	equal(backlog_cards[6].id, "B3", "6th: no due, prio 3")
	equal(backlog_cards[7].id, "A9", "7th: no due, prio nil(3.5), no sched, no start, created 11-08, id_key lex desc a9 > a2 > a100")
	equal(backlog_cards[8].id, "A2", "8th: id_key lex desc a2 > a100")
	equal(backlog_cards[9].id, "A100", "9th: id_key lex desc a100")
	equal(backlog_cards[10].id, "A999", "10th: no due, prio nil(3.5), no sched, no start, no created (created val first)")
	equal(backlog_cards[11].id, "ST1", "11th: no sched, start 11-05 (no start beats has start, earlier start first)")
	equal(backlog_cards[12].id, "ST2", "12th: no sched, start 11-20 (start asc beats newer created)")
	equal(backlog_cards[13].id, "S1", "13th: sched 11-10, no start (no start beats has start within same sched)")
	equal(backlog_cards[14].id, "S1S", "14th: sched 11-10, start 11-08")
	equal(backlog_cards[15].id, "S2", "15th: sched 11-15")
	equal(backlog_cards[16].id, "B4", "16th: no due, prio 4 (after nil=3.5)")
	equal(backlog_cards[17].id, "B5", "17th: no due, prio 5")

	-- 纯数字 id_key 按数值降序且排在非纯数字之前；非纯数字仍按字符串降序
	local mixed_cards = {
		{ id_key = "a5" },
		{ id_key = "99" },
		{ id_key = "100" },
		{ id_key = "2" },
		{ id_key = "a100" },
	}
	table.sort(mixed_cards, board_model.compare_cards)
	equal(mixed_cards[1].id_key, "100", "numeric id desc: 100 first")
	equal(mixed_cards[2].id_key, "99", "numeric id desc: 99 second")
	equal(mixed_cards[3].id_key, "2", "numeric id desc: 2 third")
	equal(mixed_cards[4].id_key, "a5", "numeric ids precede non-numeric; non-numeric lex desc")
	equal(mixed_cards[5].id_key, "a100", "non-numeric lex desc a5 > a100")

	-- 所有键完全相同时保持严格弱序返回 false
	equal(board_model.compare_cards({ id_key = "a1" }, { id_key = "a1" }), false, "equal keys return false")
end)

-- 6b. 同文件重复 Task ID 检测与写回/删除拦截（FM-5）
test("find_task_in_content_by_id、replace_tasks_by_ids 与 remove_task_by_id 拦截同文件重复 Task ID", function()
	local dup_doc = table.concat({
		"# Sprint",
		"",
		"- [ ] Unique task ➕ 2026-12-01 #work 🆔 U1",
		"    old body u1",
		"- [ ] First copy of D1 ➕ 2026-12-01 #work 🆔 D1",
		"    body copy 1",
		"- [ ] Second copy of D1 ➕ 2026-12-02 #work 🆔 D1",
		"    body copy 2",
	}, "\n") .. "\n"

	-- 唯一 ID 精准定位
	local u1, u1_err = task_writeback.find_task_in_content_by_id(dup_doc, "u1", "/vault/Sprint.md")
	equal(u1_err, nil, "unique U1 found without error")
	assert(u1 ~= nil, "U1 SourceTask returned")
	if u1 then
		equal(u1.id, "U1", "U1 id matched")
		equal(u1.line, 3, "U1 line is 3")
		equal(u1.body, "old body u1", "U1 body extracted")
	end

	-- 缺失 ID 返回 not_found
	local missing_task, missing_err = task_writeback.find_task_in_content_by_id(dup_doc, "z99", "/vault/Sprint.md")
	equal(missing_task, nil, "missing ID returns nil")
	equal(missing_err, "not_found", "missing ID returns not_found")

	-- 同文件重复 ID 返回 duplicate_in_file
	local dup_task, dup_err = task_writeback.find_task_in_content_by_id(dup_doc, "d1", "/vault/Sprint.md")
	equal(dup_task, nil, "duplicate D1 returns nil")
	equal(dup_err, "duplicate_in_file", "duplicate D1 returns duplicate_in_file")

	-- 单卡 replace_task_by_id 与 remove_task_by_id 拒绝改写同文件重复 ID
	local rep_dup, rep_dup_err = task_writeback.replace_task_by_id(dup_doc, "d1", "Done", "Should fail 🆔 D1", "")
	equal(rep_dup, nil, "replace_task_by_id blocks duplicate_in_file")
	assert(
		type(rep_dup_err) == "string" and rep_dup_err:find("duplicate task ID", 1, true) ~= nil,
		"replace_task_by_id error explains duplicate task ID"
	)

	local rem_dup, rem_dup_err = task_writeback.remove_task_by_id(dup_doc, "d1")
	equal(rem_dup, nil, "remove_task_by_id blocks duplicate_in_file")
	assert(
		type(rem_dup_err) == "string" and rem_dup_err:find("duplicate task ID", 1, true) ~= nil,
		"remove_task_by_id error explains duplicate task ID"
	)

	-- 批量 replace_tasks_by_ids 跳过重复 ID D1 并在 dup_keys 汇报，同时允许唯一 ID U1 正常写回并刷新快照
	local updated, applied, refreshed, dup_keys = task_writeback.replace_tasks_by_ids(
		dup_doc,
		{
			u1 = {
				lane = "Doing",
				raw_text = "Unique task updated ➕ 2026-12-01 #work 🆔 U1",
				body = "new body u1",
			},
			d1 = {
				lane = "Done",
				raw_text = "Blocked duplicate 🆔 D1",
				body = "",
			},
		},
		"/vault/Sprint.md",
		{ u1 = true, d1 = true }
	)
	assert(updated ~= nil, "batch replace writes valid unique U1")
	equal(applied["u1"], true, "U1 applied")
	equal(applied["d1"], nil, "D1 not applied")
	equal(dup_keys["d1"], true, "D1 reported in dup_keys")
	assert(refreshed["u1"] ~= nil, "U1 refreshed SourceTask returned")
	if refreshed["u1"] then
		equal(refreshed["u1"].lane, "Doing", "refreshed U1 lane is Doing")
		equal(refreshed["u1"].body, "new body u1", "refreshed U1 body updated")
	end
	-- 确认两条 D1 原文纹丝不动
	local after_tasks = task_writeback.parse_source_tasks(updated :: string, "/vault/Sprint.md", nil, nil)
	equal(#after_tasks, 3, "both D1 copies preserved intact alongside updated U1")
	equal(after_tasks[2].clean_title, "First copy of D1", "first D1 untouched")
	equal(after_tasks[3].clean_title, "Second copy of D1", "second D1 untouched")

	-- 批量 remove_tasks_by_ids 同样跳过 D1 并删除 U1
	local after_rem, rem_cnt, rem_keys, rem_dups = task_writeback.remove_tasks_by_ids(updated :: string, { "u1", "d1" })
	assert(after_rem ~= nil, "batch remove removes unique U1")
	equal(rem_cnt, 1, "only 1 unique task removed")
	equal(rem_keys["u1"], true, "U1 removed")
	equal(rem_dups["d1"], true, "D1 reported in remove dup_keys")
end)

test("parse_source_tasks respects multi-value exclude_tag_keys with exclusion precedence and header-only tag scope", function()
	local doc = table.concat({
		"- [ ] Normal work task #work",
		"- [ ] Excluded subtag task #work/icebox",
		"- [ ] Excluded by second tag #work #Blocked",
		"- [ ] Excluded by wildcard #work #tmp-1",
		"- [ ] Wildcard needs >=1 char #work #tmp",
		"- [ ] Body tag does not exclude #work",
		"  Note mentioning #blocked and #work/icebox in body",
	}, "\n")

	local tasks = task_writeback.parse_source_tasks(doc, "/vault/notes.md", "work", { "work/icebox", "blocked", "tmp*" })
	equal(#tasks, 6, "all 6 source tasks parsed")
	equal(tasks[1].importable, true, "normal #work task importable")
	equal(tasks[2].importable, false, "#work/icebox excluded despite #work include")
	equal(tasks[3].importable, false, "#work #Blocked excluded by case-insensitive OR rule")
	equal(tasks[4].importable, false, "#tmp-1 excluded by tmp* wildcard")
	equal(tasks[5].importable, true, "#tmp not excluded by tmp* (.+)")
	equal(tasks[6].importable, true, "body-only #blocked/#work/icebox does not trigger exclusion")

	-- Without default_tag, only exclude_tag_keys filter out tasks
	local tasks_no_default = task_writeback.parse_source_tasks(
		"- [ ] Plain task\n- [ ] Archived task #archive/2026\n",
		"/vault/plain.md",
		nil,
		{ "archive" }
	)
	equal(#tasks_no_default, 2, "2 plain tasks parsed")
	equal(tasks_no_default[1].importable, true, "untagged task importable when no default_tag")
	equal(tasks_no_default[2].importable, false, "hierarchical #archive/2026 excluded when no default_tag")
end)

test("auto_start (⚡/⚡️) parses as inline property, strips from clean_title, ignores body, and preserves on edit", function()
	local raw_tms = "/skill:daily-report 生成每日构建日报 ⚡ ⏳ 2026-12-19 ➕ 2026-12-19 🆔 S20261219"
	local p_tms = task_properties.parse_properties(raw_tms, " ")
	equal(p_tms.auto_start, true, "Scheduled S20261219 auto_start true")
	equal(p_tms.clean_title, "/skill:daily-report 生成每日构建日报", "clean_title strips ⚡")
	equal(p_tms.scheduled, "2026-12-19", "scheduled intact")
	equal(p_tms.created, "2026-12-19", "created intact")
	equal(p_tms.id, "S20261219", "id intact")

	local raw_vs16 = "⚡️ 前置闪电任务 🆔 A1"
	local p_vs16 = task_properties.parse_properties(raw_vs16, " ")
	equal(p_vs16.auto_start, true, "⚡️ with U+FE0F recognized")
	equal(p_vs16.clean_title, "前置闪电任务", "clean_title strips ⚡️")

	local raw_mid = "巡检 ⚡ 日报 🆔 A2"
	local p_mid = task_properties.parse_properties(raw_mid, " ")
	equal(p_mid.auto_start, true, "middle ⚡ recognized")
	equal(p_mid.clean_title, "巡检 日报", "middle ⚡ stripped without double space")

	local raw_plain = "普通任务 ➕ 2026-12-19 🆔 A3"
	local p_plain = task_properties.parse_properties(raw_plain, " ")
	equal(p_plain.auto_start, false, "plain task auto_start false")

	-- Editing title/due/tags via sanitize_task_line preserves ⚡ in-place
	local edited = task_sanitize.sanitize_task_line(raw_tms, {
		clean_title = "/skill:daily-report 生成新版日报",
		due = "2026-12-20",
		tags = { "daily" },
	})
	assert(edited:find("⚡", 1, true) ~= nil, "sanitize_task_line preserves ⚡")
	local p_edited = task_properties.parse_properties(edited, " ")
	equal(p_edited.auto_start, true, "edited task keeps auto_start = true")
	equal(p_edited.clean_title, "/skill:daily-report 生成新版日报", "edited clean_title updated")
	equal(p_edited.due, "2026-12-20", "edited due updated")

	-- Body-only ⚡ does not set auto_start on SourceTask or BoardCard
	local src_doc = table.concat({
		"- [ ] 正文带闪电的普通任务 🆔 A4",
		"    正文里提到 ⚡ 不应触发自动执行",
		"- [ ] 标题带闪电 ⚡ 🆔 A5",
	}, "\n")
	local src_tasks = task_writeback.parse_source_tasks(src_doc, "/vault/Scheduled.md", nil, nil)
	equal(#src_tasks, 2, "2 source tasks parsed")
	equal(src_tasks[1].auto_start, false, "body-only ⚡ keeps SourceTask.auto_start = false")
	equal(src_tasks[2].auto_start, true, "title ⚡ sets SourceTask.auto_start = true")
	equal(src_tasks[2].clean_title, "标题带闪电", "SourceTask clean_title strips ⚡")

end)

test("model (🤖 <model>) parses as inline property, strips from clean_title, preserves on edit, and guards adjacent tokens", function()
	local raw_role = "/skill:daily-report 生成每日构建日报 ⚡ 🤖 neon ⏳ 2026-12-19 ➕ 2026-12-19 🆔 S20261219"
	local p_role = task_properties.parse_properties(raw_role, " ")
	equal(p_role.auto_start, true, "auto_start true alongside 🤖")
	equal(p_role.model, "neon", "role model extracted")
	equal(p_role.clean_title, "/skill:daily-report 生成每日构建日报", "clean_title strips ⚡ and 🤖 neon")
	equal(p_role.scheduled, "2026-12-19", "scheduled intact")
	equal(p_role.created, "2026-12-19", "created intact")
	equal(p_role.id, "S20261219", "id intact")

	local raw_slug = "重构解析器 🤖 antigravity-acp-provider/gemini-4-neon:xhigh #core 🆔 M1"
	local p_slug = task_properties.parse_properties(raw_slug, " ")
	equal(p_slug.model, "antigravity-acp-provider/gemini-4-neon:xhigh", "full slug + effort extracted")
	equal(p_slug.clean_title, "重构解析器", "clean_title strips full slug")
	equal(#p_slug.tags, 1, "tag after 🤖 preserved")
	equal(p_slug.tags[1], "core", "tag name intact")

	local raw_compact = "🤖️opus:high 紧凑写法 🆔 M2"
	local p_compact = task_properties.parse_properties(raw_compact, " ")
	equal(p_compact.model, "opus:high", "🤖️ without space parsed")
	equal(p_compact.clean_title, "紧凑写法", "clean_title strips 🤖️opus:high")

	-- Bare 🤖 before another emoji or #tag yields empty string without eating the neighbor
	local p_bare_emoji = task_properties.parse_properties("缺模型 🤖 ⏳ 2026-12-19 🆔 M3", " ")
	equal(p_bare_emoji.model, "", "bare 🤖 before emoji yields empty model string")
	equal(p_bare_emoji.scheduled, "2026-12-19", "⏳ not eaten by bare 🤖")
	equal(p_bare_emoji.clean_title, "缺模型", "bare 🤖 stripped from clean_title")

	local p_bare_tag = task_properties.parse_properties("缺模型 🤖 #daily 🆔 M4", " ")
	equal(p_bare_tag.model, "", "bare 🤖 before #tag yields empty model string")
	equal(#p_bare_tag.tags, 1, "#daily not eaten by bare 🤖")
	equal(p_bare_tag.tags[1], "daily", "#daily tag intact")

	local raw_bare_bracket = "缺模型 🤖 [note] 🆔 M4a"
	local p_bare_bracket = task_properties.parse_properties(raw_bare_bracket, " ")
	equal(p_bare_bracket.model, "", "bare 🤖 before [note] yields empty model string")
	equal(p_bare_bracket.clean_title, "缺模型 [note]", "[note] not eaten by bare 🤖")
	local edited_bare_bracket = task_sanitize.sanitize_task_line(raw_bare_bracket, { clean_title = "改名" })
	equal(edited_bare_bracket, "改名 🤖 🆔 M4a", "sanitize_task_line preserves bare 🤖 and ID")

	local p_bare_at = task_properties.parse_properties("缺模型 🤖 @alice 🆔 M4b", " ")
	equal(p_bare_at.model, "", "bare 🤖 before @alice yields empty model string")
	equal(p_bare_at.clean_title, "缺模型 @alice", "@alice not eaten by bare 🤖")

	local p_plain = task_properties.parse_properties("普通任务 🆔 M5", " ")
	equal(p_plain.model, nil, "plain task has model = nil")

	-- Editing title/due/tags via sanitize_task_line preserves 🤖 <spec>
	local edited = task_sanitize.sanitize_task_line(raw_role, {
		clean_title = "/skill:daily-report 生成新版日报",
		due = "2026-12-20",
		tags = { "daily" },
	})
	assert(edited:find("🤖 neon", 1, true) ~= nil, "sanitize_task_line preserves 🤖 neon")
	local p_edited = task_properties.parse_properties(edited, " ")
	equal(p_edited.model, "neon", "edited task keeps model = neon")
	equal(p_edited.auto_start, true, "edited task keeps auto_start = true")
	equal(p_edited.clean_title, "/skill:daily-report 生成新版日报", "edited clean_title updated")

	-- Body-only 🤖 does not set model on SourceTask or BoardCard
	local src_doc = table.concat({
		"- [ ] 正文带模型标记的普通任务 🆔 M6",
		"    正文提到 🤖 neon 不应生效",
		"- [ ] 标题带模型 🤖 slow 🆔 M7",
	}, "\n")
	local src_tasks = task_writeback.parse_source_tasks(src_doc, "/vault/Scheduled.md", nil, nil)
	equal(#src_tasks, 2, "2 source tasks parsed")
	equal(src_tasks[1].model, nil, "body-only 🤖 keeps SourceTask.model = nil")
	equal(src_tasks[2].model, "slow", "title 🤖 sets SourceTask.model = slow")
	equal(src_tasks[2].clean_title, "标题带模型", "SourceTask clean_title strips 🤖 slow")

end)

test("text.truncate_utf8 preserves valid UTF-8 across every byte boundary for 1/2/3/4-byte chars", function()
	-- 3 字节汉字在 3*N 字节边界（如 6、120）恰好结束时必须保留完整汉字，不得留下孤立首字节
	local zh = "你好世界"
	equal(text.truncate_utf8(zh, 0), "…", "zh max 0")
	equal(text.truncate_utf8(zh, 1), "…", "zh max 1")
	equal(text.truncate_utf8(zh, 2), "…", "zh max 2")
	equal(text.truncate_utf8(zh, 3), "你…", "zh max 3")
	equal(text.truncate_utf8(zh, 4), "你…", "zh max 4")
	equal(text.truncate_utf8(zh, 5), "你…", "zh max 5")
	equal(text.truncate_utf8(zh, 6), "你好…", "zh max 6 exact multi-byte end")
	equal(text.truncate_utf8(zh, 12), zh, "zh exact fit")

	-- 2 字节与 4 字节 UTF-8 混合遍历所有截断长度，均产出合法 UTF-8
	local mixed = "é中文😀测试abc你好世界"
	for limit = 0, #mixed + 2 do
		local out = text.truncate_utf8(mixed, limit)
		assert(utf8.len(out) ~= nil, "truncate_utf8 must yield valid UTF-8 at limit=" .. tostring(limit))
	end
	equal(text.truncate_utf8("a😀b", 1), "a…", "4-byte emoji max 1")
	equal(text.truncate_utf8("a😀b", 4), "a…", "4-byte emoji mid-char")
	equal(text.truncate_utf8("a😀b", 5), "a😀…", "4-byte emoji exact end")
	equal(text.truncate_utf8("éé", 2), "é…", "2-byte exact end")
end)

test("parse_source_tasks 内容缓存隔离调用方对返回对象的修改", function()
	local src_lines: { string } = { "# Capture" }
	for i = 1, 35 do
		table.insert(src_lines, string.format("- [ ] Source item %02d ➕ 2026-12-01 #work 🆔 S%d", i, i))
		if i % 3 == 0 then
			table.insert(src_lines, "    detail note " .. tostring(i))
		end
	end
	local src_raw = table.concat(src_lines, "\n") .. "\n"

	local t1 = task_writeback.parse_source_tasks(src_raw, "/tmp/cache-src.md", nil, { "iteration" })
	equal(#t1, 35, "parses all 35 tasks")
	t1[1].raw_text = "MUTATED"
	t1[1].id = "BROKEN"

	local t2 = task_writeback.parse_source_tasks(src_raw, "/tmp/cache-src.md", nil, { "iteration" })
	equal(t2[1].id, "S1", "source cache isolates caller mutations via shallow clone")
	assert(t2[1].raw_text ~= "MUTATED", "cached raw_text stays intact")
end)

test("R-04 非 Callout 多行正文写回滤除空行，防止 extract_body 重读截断备注与元数据", function()
	local sid = "11111111-2222-3333-4444-555555555555"
	local body_with_blanks = "第一段备注\n\n   \n第二段备注\n💬 " .. sid .. " 🌿 feat/keep 会话"
	local prepended = task_writeback.prepend_tasks_to_file("", {
		{
			lane = "Doing",
			raw_text = "多行任务 #work 🆔 M1",
			body = body_with_blanks,
		},
	})
	local parsed1 = task_writeback.parse_source_tasks(prepended, "/vault/M.md", "work")
	equal(#parsed1, 1, "prepended task parsed cleanly")
	assert(parsed1[1].body:find("第二段备注", 1, true) ~= nil, "prepend preserved notes after blank line")
	assert(parsed1[1].body:find(sid, 1, true) ~= nil, "prepend preserved 💬 metadata after blank line")

	local replaced, rep_err = task_writeback.replace_task_by_id(
		prepended,
		"m1",
		"Doing",
		"多行任务 #work 🆔 M1",
		"段落A\n\n\t\n段落B\n💬 " .. sid .. " 🌿 feat/keep 会话"
	)
	equal(rep_err, nil, "replace_task_by_id succeeded")
	local parsed2 = task_writeback.parse_source_tasks(replaced :: string, "/vault/M.md", "work")
	equal(#parsed2, 1, "replaced task parsed cleanly")
	assert(parsed2[1].body:find("段落B", 1, true) ~= nil, "replace preserved notes after blank line")
	local links = task_body.extract_session_links(parsed2[1].body)
	equal(#links, 1, "session link preserved after blank lines folded")
	equal(links[1].worktree_branch, "feat/keep", "branch preserved")
end)

test("R-11 增量标签补丁无损保留标题内 <mark>/<font> 高亮并支持 tags_add/tags_remove", function()
	local raw = '<mark>重点任务</mark> <font color="#ff0000">紧急</font> #work <mark>#ui</mark> 📅 2026-12-30 🆔 H1'
	local updated = task_sanitize.sanitize_task_line(raw, {
		tags_add = { "api" },
		tags_remove = { "ui" },
	})
	assert(updated:find("<mark>重点任务</mark>", 1, true) ~= nil, "title <mark> preserved")
	assert(updated:find('<font color="#ff0000">紧急</font>', 1, true) ~= nil, "title <font> preserved")
	assert(updated:find("#work", 1, true) ~= nil, "existing #work preserved")
	assert(updated:find("#api", 1, true) ~= nil, "#api added")
	assert(updated:find("#ui", 1, true) == nil, "<mark>#ui</mark> removed")
end)

test("R-17 & D1-15: 💬 仅认合法 UUID/provider:id 且日期拒绝非法历法日 2026-02-30", function()
	local s_uuid, t_uuid, br_uuid =
		task_body.parse_session_link_line("💬 01a282e5-39d1-710e-9801-ac75c126f1f8 🌿 feat-1 标题")
	equal(s_uuid, "01a282e5-39d1-710e-9801-ac75c126f1f8", "UUID accepted")
	equal(br_uuid, "feat-1", "UUID inline branch parsed")
	equal(t_uuid, "标题", "UUID title parsed")

	local s_prov, t_prov = task_body.parse_session_link_line("💬 claude:sess_01.a 讨论")
	equal(s_prov, "claude:sess_01.a", "provider:id accepted")
	equal(t_prov, "讨论", "provider:id title parsed")

	local s_note = task_body.parse_session_link_line("💬 待和后端对齐接口字段")
	equal(s_note, nil, "plain Chinese 💬 note not misparsed as session link")
	local s_eng = task_body.parse_session_link_line("💬 Note: review PR")
	equal(s_eng, nil, "plain English 💬 note not misparsed as session link")

	local meta = task_body.parse_body_metadata("💬 待和后端对齐接口字段\n💬 01a282e5-39d1-710e-9801-ac75c126f1f8 标题")
	equal(meta.notes, "💬 待和后端对齐接口字段", "plain 💬 line retained in notes")
	equal(#meta.session_links, 1, "only real session link extracted")

	local props_bad = task_properties.parse_properties("测试 📅 2026-02-30 ➕ 2026-04-31 🆔 D1", " ")
	equal(props_bad.due, nil, "2026-02-30 rejected")
	equal(props_bad.created, nil, "2026-04-31 rejected")
	local props_leap = task_properties.parse_properties("闰年 📅 2028-02-29 🆔 D2", " ")
	equal(props_leap.due, "2028-02-29", "valid leap day accepted")
end)

return cases
