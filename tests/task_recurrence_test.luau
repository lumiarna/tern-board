--!strict
-- 综合回归测试：`🏁`（On Completion）、`🔁`（受控周期续建，含固定锚点与 `when done`）、`⚡ [HH:MM]` 触发时刻门控、
-- 单向 `Done` 门禁、卡片/编辑层同构泳道行与 Frontmatter `cron` 彻底移除验证。

local cmd_auto_start = require("../lib/app/cmd_auto_start")
local cmd_ports = require("../lib/app/cmd_ports")
local cmd_worktree_merge = require("../lib/app/cmd_worktree_merge")
local config = require("../lib/domain/config")
local const = require("../lib/domain/const")
local board_bridge = require("../lib/adapter/board_bridge")
local board_host = require("../lib/adapter/board_host")
local board_host_sync = require("../lib/adapter/board_host_sync")
local board_model = require("../lib/domain/board_model")
local board_view = require("../lib/adapter/board_view")
local source_sync = require("../lib/app/source_sync")
local state = require("../lib/domain/state")
local sync_client = require("../lib/adapter/sync_client")
local sync_host = require("../lib/adapter/sync_host")
local task_properties = require("../lib/domain/task_properties")
local task_recurrence = require("../lib/domain/task_recurrence")
local task_sanitize = require("../lib/domain/task_sanitize")
local task_writeback = require("../lib/domain/task_writeback")
local text = require("../lib/domain/text")

local cases = 0

local function equal(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(label .. ": expected '" .. tostring(expected) .. "', got '" .. tostring(actual) .. "'", 2)
	end
end

local function assert_true(cond: any, label: string)
	if not cond then
		error(label .. ": expected truthy", 2)
	end
end

local function assert_false(cond: any, label: string)
	if cond then
		error(label .. ": expected falsy", 2)
	end
end

local function test(label: string, run: () -> ())
	local ok, err = pcall(run)
	if not ok then
		error(label .. " FAILED: " .. tostring(err), 2)
	end
	cases += 1
end

local function make_ui(): any
	return (tern :: any).ui
end

local function find_node(root: any, target_key: string): any?
	if type(root) ~= "table" then
		return nil
	end
	if type(root.p) == "table" and root.p.key == target_key then
		return root
	end
	if type(root.c) == "table" then
		for _, ch in ipairs(root.c) do
			local found = find_node(ch, target_key)
			if found ~= nil then
				return found
			end
		end
	end
	return nil
end

local function tree_text(node: any): string
	if type(node) == "string" then
		return node
	end
	if type(node) ~= "table" then
		return ""
	end
	local parts: { string } = {}
	if type(node.t) == "string" then
		table.insert(parts, node.t)
	end
	if type(node.label) == "string" then
		table.insert(parts, node.label)
	end
	if type(node.p) == "table" and type(node.p.label) == "string" then
		table.insert(parts, node.p.label)
	end
	if type(node.c) == "table" then
		for _, ch in ipairs(node.c) do
			local sub = tree_text(ch)
			if sub ~= "" then
				table.insert(parts, sub)
			end
		end
	end
	for _, ch in ipairs(node) do
		local sub = tree_text(ch)
		if sub ~= "" then
			table.insert(parts, sub)
		end
	end
	return table.concat(parts, " ")
end

local function make_mem_proj(note_path: string, initial_content: string, today_str: string?)
	local files: { [string]: string } = { [note_path] = initial_content }
	local next_id_num = 100
	local write_count = 0
	local cfg: config.BoardConfig = {
		root = "/mock/proj",
		pid = "rec-test-1234",
		name = "rec-test",
		scan_paths = { "/mock/proj/notes" },
		inbox_path = note_path,
		scan_interval_ms = 60000,
		agent_cwd = "/mock/proj",
		tag_sessions = {},
		invalid_tags = {},
	}
	local proj = state.new_project_state(cfg, "/mock/proj/.data")
	local cb: source_sync.SourceSyncCallbacks = {
		read_file = function(path: string): (string?, string?)
			local c = files[path]
			if c == nil then
				return nil, "not found"
			end
			return c, nil
		end,
		write_file = function(path: string, content: string): (boolean, string?)
			write_count += 1
			files[path] = content
			return true, nil
		end,
		read_next_id = function(): number
			return next_id_num
		end,
		write_next_id = function(n: number)
			next_id_num = n
		end,
		warn = function(_msg: string) end,
		today = function(): string
			return today_str or "2026-12-25"
		end,
		inbox_path = note_path,
		file_exists = function(path: string): boolean
			return files[path] ~= nil
		end,
		is_existing_dir = function(_dir: string): boolean
			return true
		end,
	}
	local parsed = task_writeback.parse_source_tasks(initial_content, note_path, nil, nil)
	source_sync.commit_full_scan(proj, parsed, proj.epoch, nil, cb)
	return {
		proj = proj,
		cb = cb,
		files = files,
		get_next_id = function(): number
			return next_id_num
		end,
		get_write_count = function(): number
			return write_count
		end,
		reset_write_count = function()
			write_count = 0
		end,
	}
end

-- ============================================================================
-- 1. 属性解析与写回：`⚡ [HH:MM]`、`🏁` 归一化、`🔁` 与 `🛫`
-- ============================================================================

test("task_properties parses ⚡ [HH:MM], normalizes 🏁 keep/delete, and leaves invalid tokens untouched", function()
	local p1 = task_properties.parse_properties("早报巡检 ⚡ 8:40 ⏳ 2026-12-24 🏁 DELETE 🆔 A1", " ")
	equal(p1.auto_start, true, "⚡ 8:40 auto_start")
	equal(p1.auto_start_time, "08:40", "⚡ 8:40 normalized to 08:40")
	equal(p1.clean_title, "早报巡检", "clean_title strips ⚡ 8:40 and 🏁 DELETE")
	equal(task_properties.normalize_on_completion(p1.on_completion), "delete", "DELETE normalized to delete")

	local p2 = task_properties.parse_properties("裸闪电 ⚡ ⏳ 2026-12-24 🏁 archive 🆔 A2", " ")
	equal(p2.auto_start, true, "bare ⚡ auto_start")
	equal(p2.auto_start_time, nil, "bare ⚡ has nil time")
	equal(p2.on_completion, "archive", "unknown 🏁 preserved in parsed value")
	equal(task_properties.normalize_on_completion(p2.on_completion), "keep", "unknown 🏁 normalizes to keep")

	local p3 = task_properties.parse_properties("非法时刻 ⚡ 25:99 标题继续 🆔 A3", " ")
	equal(p3.auto_start, true, "invalid time still keeps ⚡")
	equal(p3.auto_start_time, nil, "25:99 rejected as time")
	equal(p3.clean_title, "非法时刻 25:99 标题继续", "25:99 not swallowed from title")

	local p4 = task_properties.parse_properties("三段时钟 ⚡ 08:40:00 🆔 A4", " ")
	equal(p4.auto_start, true, "08:40:00 keeps ⚡")
	equal(p4.auto_start_time, nil, "HH:MM:SS rejected")
	equal(p4.clean_title, "三段时钟 08:40:00", "08:40:00 not swallowed")

	local p5 = task_properties.parse_properties("⚡ 巡检任务 🆔 A5", " ")
	equal(p5.auto_start, true, "leading ⚡ parsed")
	equal(p5.auto_start_time, nil, "text after ⚡ not swallowed")
	equal(p5.clean_title, "巡检任务", "title preserved after ⚡")

	equal(task_properties.normalize_auto_start_time("0:05"), "00:05", "0:05 -> 00:05")
	equal(task_properties.normalize_auto_start_time("23:59"), "23:59", "23:59 valid")
	equal(task_properties.normalize_auto_start_time("24:00"), nil, "24:00 invalid")
	equal(task_properties.normalize_auto_start_time("12:60"), nil, "12:60 invalid")

	-- 回归：完整值令牌匹配，严禁将 `🏁 delete-later` / `🏁 delete中文` 截断误判为 `delete`
	local p6 = task_properties.parse_properties("延后清理任务 🏁 delete-later 🆔 A6", " ")
	equal(p6.on_completion, "delete-later", "full value token delete-later captured intact")
	equal(task_properties.normalize_on_completion(p6.on_completion), "keep", "delete-later normalizes to keep")
	equal(p6.clean_title, "延后清理任务", "clean_title does not leak -later")

	local p7 = task_properties.parse_properties("紧邻中文 🏁 delete中文 🆔 A7", " ")
	equal(p7.on_completion, nil, "non-boundary delete中文 is not truncated to delete")
	equal(task_properties.normalize_on_completion(p7.on_completion), "keep", "non-boundary 🏁 stays keep")

	-- 回归：`🔁 every day when done-ish` 不得截断成 `every day when done`
	local p8 = task_properties.parse_properties("后缀规则 🔁 every day when done-ish ⏳ 2026-12-25 🆔 A8", " ")
	equal(p8.recurrence, nil, "recurrence with non-boundary suffix -ish is not truncated into valid rule")
end)

test("task_sanitize writes/updates/clears 🏁, 🔁, ⚡ [HH:MM], and 🛫 while preserving unknown tokens when untouched", function()
	local line1 = task_sanitize.sanitize_task_line("周报任务 ⏳ 2026-12-24 🆔 A1", {
		recurrence = "every Thursday when done",
		on_completion = "delete",
		auto_start = true,
		auto_start_time = "8:40",
	})
	assert_true(line1:find("🔁 every Thursday when done", 1, true) ~= nil, "inserted 🔁")
	assert_true(line1:find("🏁 delete", 1, true) ~= nil, "inserted 🏁 delete")
	assert_true(line1:find("⚡ 08:40", 1, true) ~= nil, "inserted normalized ⚡ 08:40")
	local id_suffix = "🆔 A1"
	assert_true(line1:sub(-#id_suffix) == id_suffix, "🆔 stays at end")

	-- 清空时刻保留裸 ⚡
	local line2 = task_sanitize.sanitize_task_line(line1, {
		auto_start = true,
		auto_start_time = false,
	})
	assert_true(line2:find("⚡ 08:40", 1, true) == nil, "cleared 08:40")
	assert_true(line2:find("⚡", 1, true) ~= nil, "kept bare ⚡")

	-- 关闭 ⚡ 连同时间一并剥离
	local line3 = task_sanitize.sanitize_task_line(line1, {
		auto_start = false,
		recurrence = false,
		on_completion = false,
	})
	assert_true(line3:find("⚡", 1, true) == nil, "stripped ⚡")
	assert_true(line3:find("08:40", 1, true) == nil, "stripped 08:40")
	assert_true(line3:find("🔁", 1, true) == nil, "stripped 🔁")
	assert_true(line3:find("🏁", 1, true) == nil, "stripped 🏁")

	-- 未触碰非受控 🔁 与未知 🏁 时原样保留
	local raw_custom = "兼容任务 🔁 every month 🏁 archive 🛫 2026-12-20 🆔 A9"
	local untouched = task_sanitize.sanitize_task_line(raw_custom, {
		priority = "2",
		start_date = "2026-12-27",
	})
	assert_true(untouched:find("🔁 every month", 1, true) ~= nil, "untouched custom 🔁 preserved")
	assert_true(untouched:find("🏁 archive", 1, true) ~= nil, "untouched unknown 🏁 preserved")
	assert_true(untouched:find("🛫 2026-12-27", 1, true) ~= nil, "🛫 updated in place")
end)

-- ============================================================================
-- 2. `task_recurrence` 规则解析、日历推进、多日期偏移平移与克隆边界
-- ============================================================================

test("task_recurrence parses controlled rules (fixed anchor + when done + intervals) and rejects unsupported rules", function()
	local r_day = task_recurrence.parse_rule("  EVERY   day  When Done ")
	assert_true(r_day ~= nil and r_day.kind == "daily" and r_day.interval == 1 and r_day.based_on_completion == true, "daily when done parsed")
	equal(r_day and r_day.canonical, "every day when done", "canonical daily when done")
	equal(r_day and r_day.label_zh, "每天", "daily zh label")

	local r_day_fixed = task_recurrence.parse_rule("every day")
	assert_true(r_day_fixed ~= nil and r_day_fixed.kind == "daily" and r_day_fixed.based_on_completion == false, "fixed daily parsed")
	equal(r_day_fixed and r_day_fixed.canonical, "every day", "canonical fixed daily")

	local r_3days = task_recurrence.parse_rule("every 3 days")
	assert_true(r_3days ~= nil and r_3days.kind == "daily" and r_3days.interval == 3 and r_3days.based_on_completion == false, "every 3 days parsed")
	equal(r_3days and r_3days.canonical, "every 3 days", "canonical every 3 days")
	equal(r_3days and r_3days.label_zh, "每3天", "every 3 days zh label")

	local r_thu = task_recurrence.parse_rule("every thursday when done")
	assert_true(r_thu ~= nil and r_thu.kind == "weekday" and r_thu.interval == 1 and r_thu.target_dow == 4, "Thursday rule parsed")
	equal(r_thu and r_thu.canonical, "every Thursday when done", "canonical Thursday")
	equal(r_thu and r_thu.label_zh, "每周四", "Thursday zh label")

	local r_sun = task_recurrence.parse_rule("every Sunday")
	assert_true(r_sun ~= nil and r_sun.target_dow == 0 and r_sun.based_on_completion == false, "Sunday fixed dow == 0")

	local r_wd = task_recurrence.parse_rule("  Every  Weekday  when DONE ")
	assert_true(r_wd ~= nil and r_wd.kind == "workday" and r_wd.based_on_completion == true, "workday rule parsed")
	equal(r_wd and r_wd.canonical, "every weekday when done", "canonical weekday")
	equal(r_wd and r_wd.label_zh, "工作日", "workday zh label")

	local r_2w = task_recurrence.parse_rule("every 2 weeks when done")
	assert_true(r_2w ~= nil and r_2w.kind == "weekly" and r_2w.interval == 2 and r_2w.based_on_completion == true, "every 2 weeks parsed")
	equal(r_2w and r_2w.canonical, "every 2 weeks when done", "canonical every 2 weeks")
	equal(r_2w and r_2w.label_zh, "每2周", "every 2 weeks zh label")

	local r_2w_fri = task_recurrence.parse_rule("  Every  2  Weeks  on  friday ")
	assert_true(r_2w_fri ~= nil and r_2w_fri.kind == "weekday" and r_2w_fri.interval == 2 and r_2w_fri.target_dow == 5 and r_2w_fri.based_on_completion == false, "every 2 weeks on Friday parsed")
	equal(r_2w_fri and r_2w_fri.canonical, "every 2 weeks on Friday", "canonical every 2 weeks on Friday")
	equal(r_2w_fri and r_2w_fri.label_zh, "每2周五", "every 2 weeks on Friday zh label")

	-- interval == 1 归一化为简写（含 Obsidian rrule.toText() 生成的 `every week on <Weekday>`）
	equal(task_recurrence.canonicalize_rule("every 1 day"), "every day", "1 day normalizes to every day")
	equal(task_recurrence.canonicalize_rule("every 1 week"), "every week", "1 week normalizes to every week")
	equal(task_recurrence.canonicalize_rule("every week on Friday"), "every Friday", "every week on Friday normalizes to every Friday")
	equal(task_recurrence.canonicalize_rule("every week on Friday when done"), "every Friday when done", "every week on Friday when done normalizes")
	equal(task_recurrence.canonicalize_rule("every 1 week on Friday when done"), "every Friday when done", "1 week on Friday normalizes to every Friday")

	-- build_rule 往返校验
	equal(task_recurrence.build_rule("weekday", 2, 5, false), "every 2 weeks on Friday", "build_rule biweekly Friday")
	equal(task_recurrence.build_rule("weekday", 2, 5, true), "every 2 weeks on Friday when done", "build_rule biweekly Friday when done")

	-- 非受控或非法规则一律拒绝
	equal(task_recurrence.parse_rule("every month"), nil, "monthly unsupported")
	equal(task_recurrence.parse_rule("every 0 days"), nil, "zero interval rejected")
	equal(task_recurrence.parse_rule("every 100 weeks"), nil, "interval > MAX_INTERVAL rejected")
	equal(task_recurrence.parse_rule("every Mon when done"), nil, "abbreviated weekday rejected")
	equal(task_recurrence.parse_rule("every 2 weeks on Monday, Friday"), nil, "multi-weekday unsupported")
end)

test("task_recurrence computes exact next dates across intervals, biweekly Friday, leap day, and fixed vs when-done anchors", function()
	local r_day = assert(task_recurrence.parse_rule("every day when done"))
	equal(task_recurrence.compute_next_date(r_day, "2026-12-31"), "2027-01-01", "daily year rollover")
	equal(task_recurrence.compute_next_date(r_day, "2028-02-28"), "2028-02-29", "daily leap year")
	equal(task_recurrence.compute_next_date(r_day, "2028-02-29"), "2028-03-01", "daily after leap day")

	local r_3d = assert(task_recurrence.parse_rule("every 3 days"))
	equal(task_recurrence.compute_next_date(r_3d, "2026-12-30"), "2027-01-02", "every 3 days year rollover")

	-- 2026-12-24 是周四，2026-12-25 是周五，2026-12-26 是周六，2026-12-27 是周日，2026-12-28 是周一
	local r_wd = assert(task_recurrence.parse_rule("every weekday when done"))
	equal(task_recurrence.compute_next_date(r_wd, "2026-12-24"), "2026-12-25", "workday Thu -> Fri (+1d)")
	equal(task_recurrence.compute_next_date(r_wd, "2026-12-25"), "2026-12-28", "workday Fri -> Mon (+3d)")
	equal(task_recurrence.compute_next_date(r_wd, "2026-12-26"), "2026-12-28", "workday Sat -> Mon (+2d)")
	equal(task_recurrence.compute_next_date(r_wd, "2026-12-27"), "2026-12-28", "workday Sun -> Mon (+1d)")
	equal(task_recurrence.compute_next_date(r_wd, "2026-12-28"), "2026-12-29", "workday Mon -> Tue (+1d)")

	local r_fri = assert(task_recurrence.parse_rule("every Friday when done"))
	equal(task_recurrence.compute_next_date(r_fri, "2026-12-25"), "2027-01-01", "same weekday -> +7d")
	equal(task_recurrence.compute_next_date(r_fri, "2026-12-27"), "2027-01-01", "overdue 2d -> strictly next Friday (+5d)")
	equal(task_recurrence.compute_next_date(r_fri, "2026-12-24"), "2026-12-25", "early 1d -> tomorrow (+1d)")

	local r_2w = assert(task_recurrence.parse_rule("every 2 weeks"))
	equal(task_recurrence.compute_next_date(r_2w, "2026-12-18"), "2027-01-01", "every 2 weeks +14d")

	-- 每两周的周五（对齐 rrule.js WKST=MO）
	local r_2w_fri = assert(task_recurrence.parse_rule("every 2 weeks on Friday"))
	equal(task_recurrence.compute_next_date(r_2w_fri, "2026-12-18"), "2027-01-01", "biweekly Fri on Fri -> +14d")
	equal(task_recurrence.compute_next_date(r_2w_fri, "2026-12-25"), "2027-01-08", "biweekly Fri year rollover -> +14d")
	equal(task_recurrence.compute_next_date(r_2w_fri, "2026-12-26"), "2027-01-08", "biweekly Fri from Sat -> +13d")
	equal(task_recurrence.compute_next_date(r_2w_fri, "2026-12-27"), "2027-01-08", "biweekly Fri from Sun -> +12d")
	equal(task_recurrence.compute_next_date(r_2w_fri, "2026-12-23"), "2026-12-25", "biweekly Fri from Wed -> this Fri (+2d)")
	equal(task_recurrence.compute_next_date(r_2w_fri, "2028-02-25"), "2028-03-10", "biweekly Fri across leap day (+14d)")

	-- 固定锚点 vs when done 对比：原计划周五 2026-12-18，拖到周一 2026-12-21 完成
	local fixed_task = task_writeback.parse_source_tasks(
		"- [/] 双周周报 🔁 every 2 weeks on Friday 🛫 2026-12-16 ⏳ 2026-12-17 📅 2026-12-18 🆔 BF1\n",
		"/mock/Biweekly.md",
		nil,
		nil
	)[1]
	local plan_fixed = task_recurrence.plan_next_occurrence(fixed_task, "2026-12-21")
	equal(plan_fixed.status, "ready", "fixed biweekly plan ready")
	equal(plan_fixed.next_due, "2027-01-01", "fixed biweekly stays on 2027-01-01 despite late completion on Mon")
	equal(plan_fixed.next_scheduled, "2026-12-31", "fixed biweekly shifts scheduled by +14d")
	equal(plan_fixed.next_start_date, "2026-12-30", "fixed biweekly shifts start_date by +14d")

	local wd_task = task_writeback.parse_source_tasks(
		"- [/] 双周顺延 🔁 every 2 weeks on Friday when done 📅 2026-12-18 🆔 BF2\n",
		"/mock/Biweekly.md",
		nil,
		nil
	)[1]
	local plan_wd = task_recurrence.plan_next_occurrence(wd_task, "2026-12-26")
	equal(plan_wd.status, "ready", "when-done biweekly plan ready")
	equal(plan_wd.next_due, "2027-01-08", "when-done biweekly advances from completion Sat 12-26 -> 2027-01-08")
end)

test("task_recurrence shifts multi-date tasks by 📅 > ⏳ > 🛫 anchor and strips SM01 body metadata", function()
	local md = table.concat({
		"- [/] 周度进度 ⏫ #work ⚡ 08:40 🤖 neon:medium 🔁 every Friday when done 🛫 2026-12-22 ⏳ 2026-12-24 📅 2026-12-25 ➕ 2026-12-18 🏁 keep 🆔 A10",
		"    保留正文说明",
		"    - [ ] 保留子任务项",
		"    💬 11111111-1111-1111-1111-111111111111 🌿 feat/weekly 旧会话",
		"    🌿 feat/unbound",
		"    ⚠️ Agent Session ID not detected",
	}, "\n") .. "\n"
	local tasks = task_writeback.parse_source_tasks(md, "/tmp/n.md", nil, nil)
	equal(#tasks, 1, "parsed 1 task")

	local plan = task_recurrence.plan_next_occurrence(tasks[1], "2026-12-25")
	equal(plan.status, "ready", "plan ready")
	equal(plan.next_due, "2027-01-01", "anchor 📅 shifted to next Friday")
	equal(plan.next_scheduled, "2026-12-31", "⏳ preserves -1d offset")
	equal(plan.next_start_date, "2026-12-29", "🛫 preserves -3d offset")

	local next_entry = task_recurrence.build_next_occurrence(tasks[1], plan, "2026-12-25", "A11")
	equal(next_entry.lane, "Backlog", "next occurrence resets to Backlog")
	assert_true(next_entry.raw_text:find("📅 2027-01-01", 1, true) ~= nil, "next raw has 📅 2027-01-01")
	assert_true(next_entry.raw_text:find("⏳ 2026-12-31", 1, true) ~= nil, "next raw has ⏳ 2026-12-31")
	assert_true(next_entry.raw_text:find("🛫 2026-12-29", 1, true) ~= nil, "next raw has 🛫 2026-12-29")
	assert_true(next_entry.raw_text:find("➕ 2026-12-25", 1, true) ~= nil, "next raw sets ➕ to completion today")
	assert_true(next_entry.raw_text:find("⚡ 08:40", 1, true) ~= nil, "preserves ⚡ 08:40")
	assert_true(next_entry.raw_text:find("🤖 neon:medium", 1, true) ~= nil, "preserves 🤖 model")
	assert_true(next_entry.raw_text:find("🆔 A11", 1, true) ~= nil, "uses newly allocated ID")
	assert_true(next_entry.raw_text:find("✅", 1, true) == nil, "no ✅ on next occurrence")
	equal(next_entry.body, "保留正文说明\n- [ ] 保留子任务项", "SM01 metadata stripped, plain notes and subtask kept")
end)

-- ============================================================================
-- 3. `source_sync.complete_card` 四种原子写回组合、守卫与 Frontmatter cron 已移除
-- ============================================================================

test("source_sync.complete_card executes all 4 atomic combinations (keep/delete x recurrence/none)", function()
	local note = "/mock/proj/notes/Tasks.md"
	local initial = table.concat({
		"# Tasks",
		"- [/] 普通保留任务 ➕ 2026-12-20 🆔 A1",
		"- [/] 完成即删任务 🏁 delete ➕ 2026-12-20 🆔 A2",
		"    附带正文备注",
		"    - [ ] 附带子任务",
		"    💬 22222222-2222-2222-2222-222222222222 旧会话",
		"- [/] 周期保留任务 🔁 every day when done ⏳ 2026-12-25 ➕ 2026-12-20 🆔 A3",
		"    每日检查清单",
		"    💬 33333333-3333-3333-3333-333333333333 🌿 feat/daily 日常会话",
		"- [/] 周期即删任务 ⚡ 08:40 🔁 every Friday when done ⏳ 2026-12-24 📅 2026-12-25 🏁 delete ➕ 2026-12-18 🆔 A4",
		"    每周汇总 Prompt",
		"    💬 44444444-4444-4444-4444-444444444444 上周会话",
	}, "\n") .. "\n"

	local env = make_mem_proj(note, initial, "2026-12-25")

	-- 3a. 普通 keep
	env.reset_write_count()
	local r1 = source_sync.complete_card(env.proj, "a1", nil, nil, env.cb)
	assert_true(r1.ok and r1.deleted == false and r1.next_card == nil, "A1 completed keep")
	equal(env.get_write_count(), 1, "A1 single write")
	equal(env.proj.src_map["a1"].lane, "Done", "A1 lane Done")
	equal(env.proj.src_map["a1"].completed, "2026-12-25", "A1 completed date written")

	-- 3b. 无 🔁 + 🏁 delete -> 整块删除含缩进正文
	env.reset_write_count()
	local r2 = source_sync.complete_card(env.proj, "a2", nil, nil, env.cb)
	assert_true(r2.ok and r2.deleted == true and r2.next_card == nil, "A2 completed & deleted")
	equal(env.get_write_count(), 1, "A2 single write")
	equal(env.proj.src_map["a2"], nil, "A2 removed from src_map")
	assert_true(env.files[note]:find("完成即删任务", 1, true) == nil, "A2 line removed")
	assert_true(env.files[note]:find("附带正文备注", 1, true) == nil, "A2 indented body removed")
	assert_true(env.files[note]:find("22222222-2222", 1, true) == nil, "A2 session link removed")

	-- 3c. 🔁 + keep + 末分支剥离 -> 单次写回，新期紧贴本期上方
	env.reset_write_count()
	local r3 = source_sync.complete_card(env.proj, "a3", { worktree_branch_remove = "feat/daily" }, nil, env.cb)
	assert_true(r3.ok and r3.deleted == false and r3.next_card ~= nil, "A3 kept & spawned next")
	equal(env.get_write_count(), 1, "A3 single atomic write")
	local next_a3 = r3.next_card :: task_writeback.SourceTask
	equal(next_a3.lane, "Backlog", "next A3 is Backlog")
	equal(next_a3.scheduled, "2026-12-26", "next A3 scheduled tomorrow")
	equal(next_a3.body, "每日检查清单", "next A3 stripped 💬/🌿 and kept plain body")
	local done_a3 = env.proj.src_map["a3"]
	assert_true(done_a3 ~= nil and done_a3.lane == "Done", "old A3 marked Done")
	assert_true(done_a3.body:find("🌿", 1, true) == nil, "old A3 stripped merged 🌿")
	assert_true(done_a3.body:find("33333333-3333", 1, true) ~= nil, "old A3 kept 💬")
	assert_true(next_a3.line < done_a3.line, "next occurrence inserted directly ABOVE completed A3")

	-- 3d. 🔁 + 🏁 delete -> 单次写回原地替换
	env.reset_write_count()
	local r4 = source_sync.complete_card(env.proj, "a4", nil, nil, env.cb)
	assert_true(r4.ok and r4.deleted == true and r4.next_card ~= nil, "A4 atomically replaced by next")
	equal(env.get_write_count(), 1, "A4 single atomic write (no delete+write split)")
	equal(env.proj.src_map["a4"], nil, "old A4 removed from src_map")
	assert_true(env.files[note]:find("🆔 A4", 1, true) == nil, "old A4 gone from disk")
	local next_a4 = r4.next_card :: task_writeback.SourceTask
	equal(next_a4.lane, "Backlog", "next A4 is Backlog")
	equal(next_a4.due, "2027-01-01", "next A4 due shifted to next Friday")
	equal(next_a4.scheduled, "2026-12-31", "next A4 scheduled preserves -1d")
	equal(next_a4.auto_start_time, "08:40", "next A4 keeps ⚡ 08:40")
	equal(next_a4.body, "每周汇总 Prompt", "next A4 keeps clean prompt body and strips old 💬")
	assert_true(env.files[note]:find("44444444-4444", 1, true) == nil, "old A4 session link gone")

	-- 3e. 已完成卡再次 complete_card 幂等不重复生成下期
	local id_before_noop = env.get_next_id()
	local r3_again = source_sync.complete_card(env.proj, "a3", nil, nil, env.cb)
	assert_true(r3_again.ok and r3_again.next_card == nil, "completing already-Done A3 is idempotent no-op")
	equal(env.get_next_id(), id_before_noop, "no ID wasted on already-Done no-op")
end)

test("source_sync.complete_card warns and skips recurrence on unsupported rule / missing anchor, blocks duplicate IDs", function()
	local note = "/mock/proj/notes/Edge.md"
	local initial = table.concat({
		"- [/] 非受控按月规则 🔁 every month ⏳ 2026-12-25 🆔 E1",
		"- [/] 无任何日期 🔁 every day when done 🆔 E2",
		"- [/] 未知完成动作 🏁 delete-later ➕ 2026-12-20 🆔 E3",
		"    保留此正文",
		"- [/] 后缀伪周期 🔁 every day when done-ish ⏳ 2026-12-25 🆔 E4",
		"- [/] 重复 ID 任务 🔁 every day when done ⏳ 2026-12-25 🏁 delete 🆔 DUP1",
		"- [ ] 同文件重复行 🆔 DUP1",
	}, "\n") .. "\n"

	local env = make_mem_proj(note, initial, "2026-12-25")
	local id_before = env.get_next_id()

	local r_unsup = source_sync.complete_card(env.proj, "e1", nil, nil, env.cb)
	assert_true(r_unsup.ok and r_unsup.next_card == nil, "unsupported rule completes without spawning")
	assert_true(type(r_unsup.recurrence_warning) == "string" and #r_unsup.recurrence_warning > 0, "warning returned for unsupported rule")
	assert_true(env.files[note]:find("🔁 every month ⏳ 2026-12-25", 1, true) ~= nil, "unsupported rule text preserved verbatim")
	equal(env.get_next_id(), id_before, "unsupported rule does not consume next-id")

	local r_nodate = source_sync.complete_card(env.proj, "e2", nil, nil, env.cb)
	assert_true(r_nodate.ok and r_nodate.next_card == nil, "missing anchor date completes without spawning")
	assert_true(type(r_nodate.recurrence_warning) == "string" and r_nodate.recurrence_warning:find("缺少参考日期", 1, true) ~= nil, "warning returned for missing anchor date")
	equal(env.get_next_id(), id_before, "missing anchor date does not consume next-id")

	-- 回归：🏁 delete-later 完成时必须按 keep 保留任务块与原文本，严禁永久删块
	local r_del_later = source_sync.complete_card(env.proj, "e3", nil, nil, env.cb)
	assert_true(r_del_later.ok and r_del_later.deleted == false, "🏁 delete-later treated as keep, not deleted")
	assert_true(env.proj.src_map["e3"] ~= nil and env.proj.src_map["e3"].lane == "Done", "E3 stays in src_map as Done")
	assert_true(env.files[note]:find("🏁 delete-later", 1, true) ~= nil, "🏁 delete-later preserved verbatim on disk")
	assert_true(env.files[note]:find("保留此正文", 1, true) ~= nil, "E3 indented body preserved")

	-- 回归：🔁 every day when done-ish 不被截断续建
	local r_rec_ish = source_sync.complete_card(env.proj, "e4", nil, nil, env.cb)
	assert_true(r_rec_ish.ok and r_rec_ish.next_card == nil, "when done-ish does not spawn recurrence")
	assert_true(env.files[note]:find("🔁 every day when done-ish", 1, true) ~= nil, "when done-ish preserved verbatim")
	equal(env.get_next_id(), id_before, "when done-ish does not consume next-id")

	-- 重复 ID 拦截（零写盘）
	local disk_before_dup = env.files[note]
	local r_dup = source_sync.complete_card(env.proj, "dup1", nil, nil, env.cb)
	assert_false(r_dup.ok, "duplicate ID blocked")
	assert_true(r_dup.duplicate_blocked == true, "duplicate_blocked flag set")
	equal(env.files[note], disk_before_dup, "file untouched on duplicate ID block")
end)

test("Frontmatter cron notes are no longer treated specially by scanner or source_sync", function()
	local note = "/mock/proj/notes/LegacyCron.md"
	local md = table.concat({
		"---",
		'cron: "0 9 * * *"',
		'id: "daily-%Y%m%d"',
		'title: "旧定时任务"',
		"---",
		"- [ ] 普通清单项 🆔 L1",
	}, "\n") .. "\n"
	local env = make_mem_proj(note, md, "2026-12-25")
	assert_true(env.proj.src_map["l1"] ~= nil, "regular task inside former cron note is parsed normally")
	equal(env.proj.src_map["daily-20261225"], nil, "no cron task enqueued")
end)

-- ============================================================================
-- 4. `cmd_auto_start` `⚡ [HH:MM]` 时刻门控
-- ============================================================================

test("cmd_auto_start enforces gate_date = max(⏳, 🛫) and ⚡ HH:MM time-of-day gate", function()
	local function parse_one(line: string): task_writeback.SourceTask
		local list = task_writeback.parse_source_tasks(line .. "\n", "/tmp/a.md", nil, nil)
		return list[1]
	end

	local c_sched = parse_one("- [ ] 早报任务 ⚡ 08:40 ⏳ 2026-12-24 🆔 T1")
	equal(cmd_auto_start.is_card_eligible(c_sched, "2026-12-23", "15:00"), false, "blocked day before")
	equal(cmd_auto_start.is_card_eligible(c_sched, "2026-12-24", "08:39"), false, "blocked 1 minute before")
	equal(cmd_auto_start.is_card_eligible(c_sched, "2026-12-24", "08:40"), true, "eligible at exact HH:MM")
	equal(cmd_auto_start.is_card_eligible(c_sched, "2026-12-24", "09:15"), true, "eligible after HH:MM")
	equal(cmd_auto_start.is_card_eligible(c_sched, "2026-12-25", "07:00"), true, "overdue gate_date < today allowed before HH:MM")

	local c_both = parse_one("- [ ] 双日期任务 ⚡ 08:40 ⏳ 2026-12-24 🛫 2026-12-26 🆔 T2")
	equal(cmd_auto_start.is_card_eligible(c_both, "2026-12-25", "10:00"), false, "max(⏳, 🛫) = 12-26 blocks on 12-25")
	equal(cmd_auto_start.is_card_eligible(c_both, "2026-12-26", "08:39"), false, "blocked before 08:40 on 12-26")
	equal(cmd_auto_start.is_card_eligible(c_both, "2026-12-26", "08:40"), true, "eligible at 08:40 on 12-26")

	local c_nodate = parse_one("- [ ] 无日期时刻 ⚡ 8:40 🆔 T3")
	equal(cmd_auto_start.is_card_eligible(c_nodate, "2026-12-24", "08:39"), false, "no-date ⚡ 08:40 blocked before 08:40")
	equal(cmd_auto_start.is_card_eligible(c_nodate, "2026-12-24", "08:40"), true, "no-date ⚡ 08:40 eligible at 08:40")

	local c_bare = parse_one("- [ ] 裸闪电 ⚡ ⏳ 2026-12-24 🆔 T4")
	equal(cmd_auto_start.is_card_eligible(c_bare, "2026-12-24", "00:00"), true, "bare ⚡ eligible at 00:00")
end)

-- ============================================================================
-- 5. `cmd_worktree_merge` 串联 `complete_card_async` 与 `wt merge` 冲突保护
-- ============================================================================

test("cmd_worktree_merge defers 🏁 delete / 🔁 until wt merge succeeds and emits recurrence warning toast", function()
	local note = "/mock/proj/notes/Merge.md"
	local initial = table.concat({
		"- [?] 合并周期任务 🔁 every day when done ⏳ 2026-12-25 🏁 delete 🆔 M1",
		"    说明正文",
		"    💬 55555555-5555-5555-5555-555555555555 🌿 feat/m1 分支会话",
		"- [/] 警告任务 🔁 every month ⏳ 2026-12-25 🆔 M2",
	}, "\n") .. "\n"
	local env = make_mem_proj(note, initial, "2026-12-25")

	local prev_ports = pcall(cmd_ports.get) and cmd_ports.get() or nil
	local toasts: { { level: string, title: string, detail: string } } = {}
	local merge_should_succeed = false

	local fake_cx: any = {
		toast = function(_self: any, level: string, title: string, detail: string)
			table.insert(toasts, { level = level, title = title, detail = detail })
		end,
	}

	cmd_ports.set({
		fs = {
			is_existing_dir = function()
				return true
			end,
		} :: any,
		agent = {
			build_omp_start_command = function()
				return "omp"
			end,
		} :: any,
		worktree = {
			resolve_dir_for_branch = function()
				return nil, false
			end,
			merge_worktree_for_card = function(branch: string, _deps: any, cx: any, on_done: any)
				if merge_should_succeed then
					on_done({ outcome = "merged", branch = branch }, nil, cx)
				else
					on_done(nil, "merge conflict on " .. branch, nil)
				end
			end,
			save_pending_merge = function() end,
			remove_pending_merge = function()
				return nil
			end,
		} :: any,
		system = {
			case_insensitive_fs = true,
			home_dir = function() return "/tmp" end,
			temp_dir = function() return "/tmp" end,
			path_env = function() return "/usr/bin" end,
			resolve_executable = function(name: string)
				if name == "wt" then return "/usr/local/bin/wt" end
				return name
			end,
			wrap_exec_argv = function(argv: { string }) return argv end,
			build_exec_env = function() return {} end,
			quote_shell_arg = function(a: string) return "'" .. a .. "'" end,
			refresh_login_path = function() end,
			check_process_alive = function() return true end,
			read_file_heads = function() return false end,
		} :: any,
		host = {
			cached_home = function()
				return "/tmp"
			end,
			cached_shell_path = function()
				return "/usr/bin"
			end,
			panes = { pane_session_ids = {} },
			wt_exec_backends = function()
				return nil, nil
			end,
			process_run = function()
				return nil
			end,
			fs_list = function()
				return function() return {} end
			end,
			fs_read = function()
				return function() return "" end
			end,
			fs_exists = function()
				return function() return false end
			end,
			timer = function()
				return nil
			end,
			wall_now_ms = function()
				return 1000
			end,
			kv_ops = function()
				return nil, nil
			end,
			fs_exists = function()
				return true
			end,
			json_decode = function()
				return function()
					return {}
				end
			end,
			refresh_chrome = function() end,
			publish_agent_states = function() end,
			update_wt_live_progress = function() end,
			toast_worktree_busy = function() end,
			resolve_card_agent_cwd = function()
				return "/mock/proj"
			end,
			query_tern_session_plan = function()
				return nil, nil
			end,
			close_card_session_panes = function()
				return {}
			end,
			mutate_card_async = function(proj: any, id_key: string, patch: any, cx: any, cb: any)
				local ok, err = source_sync.mutate_card(proj, id_key, patch, cx, env.cb)
				if cb then
					cb(ok, err, cx)
				end
			end,
			complete_card_async = function(proj: any, id_key: string, opts: any, cx: any, cb: any)
				local res = source_sync.complete_card(proj, id_key, opts, cx, env.cb)
				if cb then
					cb(res, cx)
				end
			end,
		} :: any,
	})

	local ok_run, run_err = pcall(function()
		-- 5a. 无 🌿 且非受控 🔁 -> 完成并弹出警告 toast + 成功 toast
		local m2 = env.proj.src_map["m2"]
		cmd_worktree_merge.complete_task_for_card(fake_cx, env.proj, "m2", {
			id_key = "m2",
			card_id = "M2",
			task_id = "M2",
			lane = "Doing",
			raw_text = m2.raw_text,
			clean_title = m2.clean_title,
			body = m2.body,
			tags = m2.tags,
			source_path = note,
			source_line = m2.line,
		})
		equal(env.proj.src_map["m2"].lane, "Done", "M2 completed")
		equal(#toasts, 2, "M2 emits warning + success toast")
		equal(toasts[1].level, "warning", "first toast warns unsupported recurrence")
		equal(toasts[2].level, "success", "second toast confirms completion")

		-- 5b. 含 🌿 的 🏁 delete + 🔁 在 wt merge 冲突时绝不删除、绝不续建
		toasts = {}
		merge_should_succeed = false
		local m1 = env.proj.src_map["m1"]
		local snap_m1: cmd_ports.CardSnapshot = {
			id_key = "m1",
			card_id = "M1",
			task_id = "M1",
			lane = "Review",
			raw_text = m1.raw_text,
			clean_title = m1.clean_title,
			body = m1.body,
			tags = m1.tags,
			source_path = note,
			source_line = m1.line,
		}
		-- 传 nil cx 避免冲突分支启动 omp 终端，但依然验证不删不续建
		cmd_worktree_merge.complete_task_for_card(fake_cx, env.proj, "m1", snap_m1)
		-- 冲突分支若缺 draft_manager 会在启动冲突会话时停下；确认状态机与源文件未受损
		assert_true(env.proj.src_map["m1"] ~= nil, "M1 preserved on wt merge conflict")
		assert_true(env.files[note]:find("🆔 M1", 1, true) ~= nil, "M1 still on disk after merge conflict")
		equal(env.proj.wt_state, "Wt_Conflict", "wt_state set to Wt_Conflict")

		-- 5c. 冲突解决后重试 wt merge 成功 -> 触发 🔁 + 🏁 delete 原子替换
		state.set_wt_state(env.proj, "Wt_None", nil)
		toasts = {}
		merge_should_succeed = true
		cmd_worktree_merge.complete_task_for_card(fake_cx, env.proj, "m1", snap_m1)
		equal(env.proj.src_map["m1"], nil, "M1 replaced after successful wt merge")
		assert_true(env.files[note]:find("🆔 M1", 1, true) == nil, "old M1 gone from disk")
		assert_true(env.files[note]:find("⏳ 2026-12-26", 1, true) ~= nil, "next M1 occurrence written on disk")
		equal(toasts[1].level, "success", "merge + replace toast emitted")
		assert_true(toasts[1].title:find("替换下期", 1, true) ~= nil, "toast mentions replacement")
	end)

	cmd_ports.set(prev_ports)
	if not ok_run then
		error(run_err, 0)
	end
end)

-- ============================================================================
-- 6. 看板 UI：卡片元数据、卡片/编辑层同构泳道行、单向 Done 门禁与 3 组新控件
-- ============================================================================

test("board_cards and board_view render metadata badges, isomorphic lane rows, and new editor controls", function()
	local ui = make_ui()
	local md = table.concat({
		"- [/] 周期任务 ⚡ 08:40 🔁 every Thursday when done ⏳ 2026-12-24 🏁 delete 🆔 A1",
		"- [x] 已完成任务 ✅ 2026-12-20 🆔 A2",
		"- [ ] 非受控周期 🔁 every month 🏁 archive 🆔 A3",
		"- [ ] 双周周五 🔁 every 2 weeks on Friday 🆔 A4",
	}, "\n") .. "\n"
	local tasks = task_writeback.parse_source_tasks(md, "/tmp/ui.md", nil, nil)
	local src_map: { [string]: task_writeback.SourceTask } = {}
	for _, t in ipairs(tasks) do
		src_map[t.id_key :: string] = t
	end
	local layout = board_model.default_layout()
	local proj = board_model.project(src_map, layout, {
		today = "2026-12-24",
		view = "priority",
		slice = "all",
		show_done = true,
	})

	-- 6a. 未选中态不渲染泳道行、快捷条与日期行；元数据以原生图标配中文短词展示 每周四 / 08:40 / 完成后删除
	local view_unsel = board_view.build(ui, proj, layout, {
		project_name = "demo",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = true,
		show_done = true,
		selected_id = nil,
		layout_corrupt = false,
		cols = 140,
	})
	local card_a1_u = assert(find_node(view_unsel.main, "card-a1"))
	equal(find_node(card_a1_u, "card-lane"), nil, "unselected card hides lane strip")
	equal(find_node(card_a1_u, "card-agent"), nil, "unselected card hides agent strip")
	local meta_a1 = tree_text(assert(find_node(card_a1_u, "card-meta-text")))
	assert_true(meta_a1:find("每周四", 1, true) ~= nil, "card meta shows 每周四")
	assert_true(meta_a1:find("08:40", 1, true) ~= nil, "card meta shows 08:40")
	assert_true(meta_a1:find("完成后删除", 1, true) ~= nil, "card meta shows 完成后删除")

	-- 非受控 🔁 弱化展示原文，未知 🏁 不显示删除提示
	local card_a3_u = assert(find_node(view_unsel.main, "card-a3"))
	local meta_a3 = tree_text(assert(find_node(card_a3_u, "card-meta-text")))
	assert_true(meta_a3:find("every month", 1, true) ~= nil, "unsupported recurrence displays raw text")
	assert_true(meta_a3:find("完成后删除", 1, true) == nil, "unknown 🏁 does not display 完成后删除")

	-- 每两周的周五展示中文短标签「每2周五」
	local card_a4_u = assert(find_node(view_unsel.main, "card-a4"))
	local meta_a4 = tree_text(assert(find_node(card_a4_u, "card-meta-text")))
	assert_true(meta_a4:find("每2周五", 1, true) ~= nil, "card meta shows 每2周五")

	-- 6b. 选中未完成卡 A1：card-agent 无「完成任务」，card-lane 在 card-dates 上方
	local view_sel_open = board_view.build(ui, proj, layout, {
		project_name = "demo",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = true,
		show_done = true,
		selected_id = "a1",
		layout_corrupt = false,
		cols = 140,
	})
	local card_a1 = assert(find_node(view_sel_open.main, "card-a1"))
	equal(find_node(card_a1, "card-complete-task"), nil, "card-complete-task removed from card-agent")
	assert_true(find_node(card_a1, "card-start-session") ~= nil, "card-agent keeps start-session")
	assert_true(find_node(card_a1, "card-start-worktree") ~= nil, "card-agent keeps start-worktree")
	local card_pick_btn = assert(find_node(card_a1, "card-pick-session"))
	equal(card_pick_btn.p.icon, "link", "card-pick-session uses link icon")
	equal(card_pick_btn.p.actions.click, "pick-session-link=a1", "card-pick-session routes to pick-session-link")
	local lane_idx, dates_idx = nil, nil
	for idx, ch in ipairs(card_a1.c) do
		if type(ch.p) == "table" and ch.p.key == "card-lane" then
			lane_idx = idx
		elseif type(ch.p) == "table" and ch.p.key == "card-dates" then
			dates_idx = idx
		end
	end
	assert_true(lane_idx ~= nil and dates_idx ~= nil and lane_idx < dates_idx, "card-lane appears ABOVE card-dates")
	local card_done_btn = assert(find_node(card_a1, "card-lane-Done"))
	equal(card_done_btn.p.actions.click, "complete-task=a1", "card-lane-Done routes to complete-task")
	local card_backlog_btn = assert(find_node(card_a1, "card-lane-Backlog"))
	equal(card_backlog_btn.p.actions.click, "set-lane=a1:Backlog", "active lane routes to set-lane")
	local card_dates = assert(find_node(card_a1, "card-dates"))
	equal(card_dates.c[1].p.key, "sched-grp", "card-dates places ⏳ 计划 above 📅 截止")
	equal(card_dates.c[2].p.key, "due-grp", "card-dates places 📅 截止 second")

	-- 6c. 选中已完成卡 A2：仅展开 card-lane 支持一键 Reopen，不展示 card-agent 与 card-dates
	local view_sel_done = board_view.build(ui, proj, layout, {
		project_name = "demo",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = true,
		show_done = true,
		selected_id = "a2",
		layout_corrupt = false,
		cols = 140,
	})
	local card_a2 = assert(find_node(view_sel_done.main, "card-a2"))
	equal(find_node(card_a2, "card-agent"), nil, "done card hides card-agent")
	equal(find_node(card_a2, "card-dates"), nil, "done card hides card-dates")
	local a2_lane = assert(find_node(card_a2, "card-lane"))
	local a2_done = assert(find_node(a2_lane, "card-lane-Done"))
	equal(a2_done.p.on, true, "done card highlights Done")
	equal(a2_done.p.actions, nil, "done card Done button is inert")
	local a2_ready = assert(find_node(a2_lane, "card-lane-Ready"))
	equal(a2_ready.p.actions.click, "set-lane=a2:Ready", "done card active lanes enable 1-click Reopen")

	-- 6d. 编辑层同构泳道行 + 新控件（🔁 select / 🏁 分段 / ⚡ 开关与时间输入框）
	local view_editor = board_view.build(ui, proj, layout, {
		project_name = "demo",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = true,
		show_done = true,
		selected_id = "a1",
		modal = "task_editor",
		task_editor_state = {
			id_key = "a1",
			card_id = "A1",
			lane = "Doing",
			is_done = false,
			start_date = "2026-12-24",
			scheduled = "2026-12-24",
			recurrence = "every Thursday when done",
			recurrence_open = false,
			on_completion = "delete",
			auto_start = true,
			auto_start_time = "08:40",
			auto_start_time_input = "08:40",
			title = "周期任务",
			notes = "",
			tags = {},
			available_tags = {},
			session_links = {},
		},
		layout_corrupt = false,
		cols = 140,
	})
	local ed_layer = view_editor.layer
	assert_true(ed_layer ~= nil, "editor layer rendered")
	equal(find_node(ed_layer, "editor-complete-task"), nil, "redundant workflow complete-task button removed")
	local ed_lane_done = assert(find_node(ed_layer, "editor-lane-Done"))
	equal(ed_lane_done.p.actions.click, "editor-complete-task", "editor-lane-Done triggers editor-complete-task")
	local rec_mode_wk = assert(find_node(ed_layer, "editor-recurrence-mode-weekly"))
	equal(rec_mode_wk.p.on, true, "weekly mode highlighted for every Thursday when done")
	local rec_interval = assert(find_node(ed_layer, "editor-recurrence-interval-val"))
	equal(tree_text(rec_interval), "1", "interval displays 1")
	local rec_wd_sel = assert(find_node(ed_layer, "editor-recurrence-weekday-select"))
	equal(rec_wd_sel.k, "select", "weekday uses native select node")
	equal(rec_wd_sel.p.value, "Thursday", "weekday select reflects Thursday")
	equal(#rec_wd_sel.p.options, 8, "weekday select has 8 options (不限星期 + 周一..周日)")
	local rec_when_done = assert(find_node(ed_layer, "editor-recurrence-when-done"))
	equal(rec_when_done.p.on, true, "when done toggle highlighted")
	local rec_preview = assert(find_node(ed_layer, "editor-recurrence-preview"))
	assert_true(tree_text(rec_preview):find("every Thursday when done", 1, true) ~= nil, "preview shows canonical rule")
	local oc_del = assert(find_node(ed_layer, "editor-on-completion-delete"))
	equal(oc_del.p.on, true, "delete button highlighted")
	local time_inp = assert(find_node(ed_layer, "editor-auto-start-time-input"))
	equal(time_inp.p.text, "08:40", "auto-start time input displays 08:40")
	local start_date_node = assert(find_node(ed_layer, "editor-start-date"))
	equal(start_date_node.p.value, "2026-12-24", "editor displays 🛫 start_date picker")
end)

test("board_host enforces one-way Done gate, card Reopen, editor dirty-flush before complete-task, and new controls writeback", function()
	local note_path = "/mock/ui-host/notes/Tasks.md"
	local env = make_mem_proj(
		note_path,
		table.concat({
			"- [/] 周期任务 ⏳ 2026-12-24 🆔 A1",
			"    旧备注",
			"- [x] 已完成任务 ✅ 2026-12-20 🆔 A2",
		}, "\n") .. "\n",
		"2026-12-24"
	)

	local opened_urls: { string } = {}
	local kv_store: { [string]: any } = {}
	local prev_tern: any = tern
	tern = {
		ui = prev_tern.ui,
		timer = function(_ms: number, _fn: () -> ()) end,
		sha256 = function(s: string)
			return tostring(#s)
		end,
		json = {
			null = "__NULL__",
			decode = function()
				return {}
			end,
		},
		fs = {
			exists = function()
				return false
			end,
			read = function()
				return ""
			end,
		},
		pane = {
			list = function()
				return { { pane = 51 } }
			end,
		},
		getenv = function()
			return nil
		end,
	}

	board_host.set_ports({
		store_format = 1,
		home = function()
			return "/tmp"
		end,
		data_dir = function()
			return "/mock/ui-host/.data"
		end,
		kv_get = function(k: string)
			return kv_store[k]
		end,
		kv_set = function(k: string, v: any)
			kv_store[k] = v
		end,
		read_text = function()
			return nil, "missing"
		end,
		decode_json_raw = function()
			return nil, nil
		end,
		read_json = function()
			return nil, nil
		end,
		write_json = function()
			return true, nil
		end,
		system = require("../lib/infra/platform/system").create({ os_name = "macos" }),
		get_project_tasks_snapshot = function()
			return {
				pid = env.proj.cfg.pid,
				root = env.proj.cfg.root,
				name = env.proj.cfg.name,
				rev = 1,
				epoch = env.proj.epoch,
				missing_config = false,
				has_scanned = true,
				is_syncing = false,
				scan_incomplete = false,
				has_sync_conflicts = false,
				src_map = env.proj.src_map,
				duplicate_keys = env.proj.duplicate_keys,
				available_tags = {},
			}
		end,
		mutate_card_direct = function(_pid, _root, id_key, patch)
			local ok_m, err_m, conflict = source_sync.mutate_card(env.proj, id_key, patch, nil, env.cb)
			return { ok = ok_m, err = err_m, conflict = conflict, card = env.proj.src_map[id_key:lower()], available_tags = {} }
		end,
		delete_card_direct = function(_pid, _root, id_key)
			return source_sync.delete_card(env.proj, id_key, nil, env.cb)
		end,
	})

	local ok_run, run_err = pcall(function()
		local def = board_host.create_block()
		local cx: any = {
			pane = 51,
			cwd = env.proj.cfg.root,
			render = function() end,
			save = function() end,
			frame = function() end,
			open_url = function(_self: any, url: string)
				table.insert(opened_urls, url)
			end,
			open = function(_self: any, url: string)
				table.insert(opened_urls, url)
			end,
		}
		local st = def.init(cx, { env.proj.cfg.root }, nil)

		-- 6e. 卡片 set-lane=a1:Done 被单向门禁拦截（绝不直写 Done）
		def.event(st, { ev = "action", act = "set-lane", value = "a1:Done" }, cx)
		equal(env.proj.src_map["a1"].lane, "Doing", "set-lane=a1:Done blocked")

		-- 6f. 卡片 set-lane=a2:Ready 直接 Reopen 并剥离 ✅
		def.event(st, { ev = "action", act = "set-lane", value = "a2:Ready" }, cx)
		equal(env.proj.src_map["a2"].lane, "Ready", "done card reopened via card lane strip")
		equal(env.proj.src_map["a2"].completed, nil, "✅ stripped on Reopen")

		-- 6g. 打开 A1 编辑层：测试 editor-set-lane=Done 拦截、新控件写入与非法 HH:MM 拦截
		def.event(st, { ev = "action", act = "edit-task", value = "a1" }, cx)
		def.event(st, { ev = "action", act = "editor-set-lane", value = "Done" }, cx)
		equal(env.proj.src_map["a1"].lane, "Doing", "editor-set-lane=Done blocked")

		-- 🔁 组合控件：按周 -> +1（每2周）-> 周五 -> 切换按完成日 -> 清空
		local ed = st.active_modal :: board_host_sync.TaskEditorModalState
		def.event(st, { ev = "action", act = "editor-set-recurrence-mode", value = "weekly" }, cx)
		equal(env.proj.src_map["a1"].recurrence, "every week", "weekly mode writes every week")
		def.event(st, { ev = "action", act = "editor-recurrence-interval", value = "+1" }, cx)
		equal(env.proj.src_map["a1"].recurrence, "every 2 weeks", "interval +1 writes every 2 weeks")
		def.event(st, { ev = "toggle", key = "editor-recurrence-weekday-select", open = true }, cx)
		equal(ed.recurrence_open, true, "weekday select toggle opens dropdown")
		def.event(st, { ev = "change", key = "editor-recurrence-weekday-select", value = "Friday" }, cx)
		equal(ed.recurrence_open, false, "weekday select change closes dropdown")
		equal(env.proj.src_map["a1"].recurrence, "every 2 weeks on Friday", "🔁 biweekly Friday written to source note")
		def.event(st, { ev = "action", act = "editor-toggle-recurrence-when-done", value = "" }, cx)
		equal(env.proj.src_map["a1"].recurrence, "every 2 weeks on Friday when done", "toggle when done appends suffix")
		def.event(st, { ev = "action", act = "editor-set-recurrence-mode", value = "none" }, cx)
		equal(env.proj.src_map["a1"].recurrence, nil, "none mode clears 🔁")

		-- 🛫 开始日期选择与清空
		def.event(st, { ev = "toggle", key = "editor-start-date", open = true }, cx)
		equal(ed.start_open, true, "start_date picker opens")
		def.event(st, { ev = "change", key = "editor-start-date", value = "2026-12-26" }, cx)
		equal(ed.start_open, false, "start_date picker closes on pick")
		equal(env.proj.src_map["a1"].start_date, "2026-12-26", "🛫 written to source note")
		def.event(st, { ev = "action", act = "editor-start-clear", value = "" }, cx)
		equal(env.proj.src_map["a1"].start_date, nil, "🛫 cleared from source note")

		-- 🏁 delete 分段按钮
		def.event(st, { ev = "action", act = "editor-set-on-completion", value = "delete" }, cx)
		equal(env.proj.src_map["a1"].on_completion, "delete", "🏁 delete written to source note")

		-- ⚡ 开启 + 合法 HH:MM + 非法 HH:MM 行内标红不落盘
		def.event(st, { ev = "action", act = "editor-toggle-auto-start", value = "" }, cx)
		equal(env.proj.src_map["a1"].auto_start, true, "⚡ enabled")
		def.event(st, { ev = "focus", key = "editor-auto-start-time-input" }, cx)
		def.event(st, { ev = "edit", key = "editor-auto-start-time-input", from = 0, to = 0, text = "25:99" }, cx)
		def.key(st, { name = "enter" }, cx)
		assert_true(type(ed.auto_start_time_error) == "string" and #ed.auto_start_time_error > 0, "invalid HH:MM sets inline error")
		equal(env.proj.src_map["a1"].auto_start_time, nil, "invalid HH:MM not written to disk")

		def.event(st, { ev = "edit", key = "editor-auto-start-time-input", from = 0, to = 5, text = "8:40" }, cx)
		def.key(st, { name = "enter" }, cx)
		equal(ed.auto_start_time_error, nil, "valid HH:MM clears error")
		equal(env.proj.src_map["a1"].auto_start_time, "08:40", "8:40 normalized and written as ⚡ 08:40")

		-- 6h. 编辑层修改备注（未防抖落盘）后立即点击 Done（editor-complete-task）：
		-- 必须先同步落盘最新备注，再发 complete-task 窗口命令，且绝不乐观置 Done！
		def.event(st, { ev = "focus", key = "editor-notes-editor" }, cx)
		def.event(st, { ev = "edit", key = "editor-notes-editor", from = 0, to = text.utf16_len("旧备注"), text = "刚改好的新备注" }, cx)
		equal(ed.notes_dirty, true, "notes dirty before clicking Done")
		local urls_before = #opened_urls
		def.event(st, { ev = "action", act = "editor-complete-task", value = "" }, cx)
		equal(ed.notes_dirty, false, "dirty notes flushed synchronously before complete-task")
		assert_true(env.files[note_path]:find("刚改好的新备注", 1, true) ~= nil, "flushed notes persisted on disk before complete-task")
		equal(env.proj.src_map["a1"].lane, "Doing", "no optimistic Done mutation before window command settles")
		assert_true(#opened_urls > urls_before, "complete-task window action URL sent")
		local parsed_url = board_bridge.parse_link_url(opened_urls[#opened_urls])
		assert_true(parsed_url ~= nil and parsed_url.op == "complete-task" and parsed_url.id == "a1", "dispatched complete-task for a1")
	end)

	board_host.set_ports(nil)
	tern = prev_tern
	if not ok_run then
		error(run_err, 0)
	end
end)

-- ============================================================================
-- 7. Sync Host / Client RPC：`complete_card` 与 `auto_start_time` 跨 VM 透传
-- ============================================================================

test("sync_host and sync_client propagate complete_card RPC and auto_start_time hints", function()
	local note_path = "/mock/rpc/notes/Inbox.md"
	local files: { [string]: string } = {
		["/mock/rpc/.tern/mdboard.json"] = '{"name":"RpcDemo","sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md"}}',
		[note_path] = "- [ ] 定时核对 ⚡ 09:30 🔁 every day when done ⏳ 2026-12-25 🏁 delete 🆔 R1\n    检查项\n",
	}
	local kv: { [string]: any } = {}
	local next_num = 50
	sync_host.reset()
	sync_client.reset()
	table.clear(state.projects_by_pid)
	table.clear(state.projects_by_root)

	local ok_run, run_err = pcall(function()
		sync_host.set_ports({
			home = function()
				return "/tmp"
			end,
			data_dir = function()
				return "/mock/rpc/.data"
			end,
			projects_registry_path = function()
				return "/mock/rpc/.data/projects.json"
			end,
			create_id_allocator_storage = function()
				return {
					read_global_next_id = function()
						return next_num
					end,
					write_global_next_id = function(n: number)
						next_num = n
						return true, nil
					end,
				}
			end,
			read_text = function(path: string)
				local c = files[path]
				return c, if c == nil then "not found" else nil
			end,
			write_text = function(path: string, content: string)
				files[path] = content
				return true, nil
			end,
			write_markdown = function(path: string, content: string)
				files[path] = content
				return true, nil
			end,
			file_exists = function(path: string)
				return files[path] ~= nil or path == "/mock/rpc/notes"
			end,
			is_existing_dir = function(path: string)
				return path == "/mock/rpc/notes" or path == "/mock/rpc"
			end,
			fs_list = function(path: string)
				if path == "/mock/rpc/notes" then
					return { "Inbox.md" }
				end
				return {}
			end,
			fs_read = function(path: string)
				return files[path] or ""
			end,
			kv_set = function(k: string, v: any)
				kv[k] = v
			end,
			process_run = function() end,
			json_decode = function(_raw: string)
				return {
					name = "RpcDemo",
					sync = { scan_paths = { "notes" }, inbox_path = "notes/Inbox.md" },
				}
			end,
			json_encode_array = function(arr: { string }): string
				return tern.json.encode(tern.json.array(arr), true)
			end,
			timer = function(_ms: number, fn: () -> ())
				fn()
			end,
			now_ms = function()
				return 1000
			end,
			today = function()
				return "2026-12-25"
			end,
			warn = function() end,
			resolve_jsonl_paths_batch = function()
				return {}
			end,
			read_first_line_titles_batch = function(_paths, _pr, _fr, _jd, _cx, cb)
				cb({}, nil)
			end,
		})

		local host_proj = assert(sync_host.register_or_refresh_project("/mock/rpc"))
		-- 手动触发一次扫描构建摘要
		local scan_reply = sync_host.handle_message({
			data = { kind = const.SYNC_ENGINE_KIND, op = "sync_now", pid = host_proj.cfg.pid, root = "/mock/rpc" },
		}, nil)
		assert_true(scan_reply ~= nil and scan_reply.ok == true, "sync_now ok")
		local summary = scan_reply.summary
		equal(#summary.auto_start_cards, 1, "1 auto_start hint built")
		equal(summary.auto_start_cards[1].auto_start_time, "09:30", "auto_start_time propagated in summary hint")

		-- Window 侧经 sync_client.complete_card 走 RPC 完成并原子替换下期
		sync_client.set_transport(function(cx, payload, on_reply)
			local ans = sync_host.handle_message({ data = payload }, nil)
			on_reply(ans, nil, cx)
			return true
		end)
		local win_proj = state.new_project_state(host_proj.cfg, "/mock/rpc/.data")
		win_proj.src_map["r1"] = host_proj.src_map["r1"]

		local rpc_res: sync_client.CompleteCardResult? = nil
		sync_client.complete_card(win_proj, "r1", nil, nil, function(res)
			rpc_res = res
		end)
		assert_true(rpc_res ~= nil and rpc_res.ok == true, "complete_card RPC succeeded")
		assert_true(rpc_res ~= nil and rpc_res.deleted == true and rpc_res.next_card ~= nil, "RPC returned atomic replacement")
		equal(win_proj.src_map["r1"], nil, "old R1 evicted from window mirror")
		local next_key = (rpc_res :: any).next_card.id_key
		assert_true(win_proj.src_map[next_key] ~= nil, "next occurrence added to window mirror")
		equal(win_proj.src_map[next_key].auto_start_time, "09:30", "next occurrence keeps ⚡ 09:30")
	end)

	sync_host.reset()
	sync_client.reset()
	table.clear(state.projects_by_pid)
	table.clear(state.projects_by_root)
	if not ok_run then
		error(run_err, 0)
	end
end)

test("R-12 & R-15: complete_card 拒绝复活非泳道/归档任务，且 Done+worktree_branch_remove 仅剥离 🌿 不续建 🔁", function()
	local note_path = "/mock/proj/notes/Guard.md"
	local sid = "77777777-7777-7777-7777-777777777777"
	local env = make_mem_proj(
		note_path,
		table.concat({
			"- [/] Active card 🆔 G1",
			"- [x] Done recurring 🔁 every day when done 📅 2026-12-25 🏁 delete ✅ 2026-12-25 🆔 G2",
			"    💬 " .. sid .. " 🌿 feat/g2 会话",
		}, "\n") .. "\n",
		"2026-12-25"
	)

	-- R-12: 外部把 G1 改为已取消 `[-]`，complete_card 必须拒绝写入并从 src_map 移除
	env.files[note_path] = env.files[note_path]:gsub("%- %[/] Active card", "- [-] Active card")
	env.reset_write_count()
	local res_g1 = source_sync.complete_card(env.proj, "g1", nil, nil, env.cb)
	equal(res_g1.ok, false, "complete_card rejects cancelled task")
	equal(env.get_write_count(), 0, "no disk write for cancelled task")
	equal(env.proj.src_map["g1"], nil, "cancelled G1 removed from src_map")

	-- R-15: G2 已为 Done 且携带 🔁 + 🏁 delete + 🌿 feat/g2，带 worktree_branch_remove 完成时仅剥离 🌿
	local next_id_before = env.get_next_id()
	local res_g2 = source_sync.complete_card(env.proj, "g2", { worktree_branch_remove = "feat/g2" }, nil, env.cb)
	equal(res_g2.ok, true, "Done card branch strip succeeded")
	equal(res_g2.deleted, false, "🏁 delete skipped on already-Done card")
	equal(res_g2.next_card, nil, "🔁 recurrence skipped on already-Done card")
	equal(env.get_next_id(), next_id_before, "next_id not consumed on already-Done card")
	assert_true(env.files[note_path]:find("🆔 G2", 1, true) ~= nil, "G2 preserved on disk")
	assert_true(env.files[note_path]:find("🌿 feat/g2", 1, true) == nil, "🌿 feat/g2 stripped")
	assert_true(env.files[note_path]:find(sid, 1, true) ~= nil, "💬 session link preserved")
end)

print("task_recurrence_test: " .. tostring(cases) .. " passed")
return cases
