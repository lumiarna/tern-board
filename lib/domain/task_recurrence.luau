--!strict
-- Layer 2 (COLA domain): `🔁`（Obsidian Tasks 受控 `when done` 周期子集）规则解析、
-- 纯 Luau 格里高利历推进、多日期相对偏移平移与下期任务克隆构造。
-- 严禁依赖 `tern.*`、`os.date` 或 `os.time`，确保在 Tern 与 Lune 下 100% 确定性运行。

local task_body = require("./task_body")
local task_sanitize = require("./task_sanitize")
local task_writeback = require("./task_writeback")
local text = require("./text")

local task_recurrence = {}

export type RecurrenceKind = "daily" | "workday" | "weekday"

export type ParsedRecurrenceRule = {
	kind: RecurrenceKind,
	target_dow: number?, -- 0 = Sunday .. 6 = Saturday
	canonical: string,
	label_zh: string,
}

export type RecurrencePresetOption = {
	value: string,
	label: string,
	detail: string?,
}

export type RecurrencePlanStatus = "ready" | "none" | "unsupported_rule" | "missing_anchor_date" | "invalid_date"

export type RecurrencePlan = {
	status: RecurrencePlanStatus,
	rule: ParsedRecurrenceRule?,
	next_due: string?,
	next_scheduled: string?,
	next_start_date: string?,
	warning: string?,
}

type WeekdaySpec = {
	lower: string,
	canonical_name: string,
	dow: number,
	label_zh: string,
}

local WEEKDAY_SPECS: { WeekdaySpec } = {
	{ lower = "monday", canonical_name = "Monday", dow = 1, label_zh = "每周一" },
	{ lower = "tuesday", canonical_name = "Tuesday", dow = 2, label_zh = "每周二" },
	{ lower = "wednesday", canonical_name = "Wednesday", dow = 3, label_zh = "每周三" },
	{ lower = "thursday", canonical_name = "Thursday", dow = 4, label_zh = "每周四" },
	{ lower = "friday", canonical_name = "Friday", dow = 5, label_zh = "每周五" },
	{ lower = "saturday", canonical_name = "Saturday", dow = 6, label_zh = "每周六" },
	{ lower = "sunday", canonical_name = "Sunday", dow = 0, label_zh = "每周日" },
}

local WEEKDAY_BY_LOWER: { [string]: WeekdaySpec } = {}
for _, spec in ipairs(WEEKDAY_SPECS) do
	WEEKDAY_BY_LOWER[spec.lower] = spec
end

task_recurrence.PRESET_OPTIONS = {
	{ value = "", label = "无" },
	{ value = "every day when done", label = "每天", detail = "when done" },
	{ value = "every weekday when done", label = "工作日", detail = "when done" },
	{ value = "every Monday when done", label = "每周一", detail = "when done" },
	{ value = "every Tuesday when done", label = "每周二", detail = "when done" },
	{ value = "every Wednesday when done", label = "每周三", detail = "when done" },
	{ value = "every Thursday when done", label = "每周四", detail = "when done" },
	{ value = "every Friday when done", label = "每周五", detail = "when done" },
	{ value = "every Saturday when done", label = "每周六", detail = "when done" },
	{ value = "every Sunday when done", label = "每周日", detail = "when done" },
} :: { RecurrencePresetOption }

-- ============================================================================
-- 纯 Luau 格里高利历换算（Howard Hinnant 算法，零 `os.date`/`os.time` 依赖）
-- ============================================================================

local function days_from_civil(y: number, m: number, d: number): number
	local yr = if m <= 2 then y - 1 else y
	local era = math.floor(yr / 400)
	local yoe = yr - era * 400
	local mp = if m > 2 then m - 3 else m + 9
	local doy = math.floor((153 * mp + 2) / 5) + d - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return era * 146097 + doe - 719468
end

local function civil_from_days(z: number): (number, number, number)
	local zz = z + 719468
	local era = math.floor(zz / 146097)
	local doe = zz - era * 146097
	local yoe = math.floor(
		(doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365
	)
	local y = yoe + era * 400
	local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
	local mp = math.floor((5 * doy + 2) / 153)
	local d = doy - math.floor((153 * mp + 2) / 5) + 1
	local m = if mp < 10 then mp + 3 else mp - 9
	if m <= 2 then
		y += 1
	end
	return y, m, d
end

local function parse_iso_days(raw: string?): number?
	if type(raw) ~= "string" or not text.is_valid_date_yyyy_mm_dd(raw) then
		return nil
	end
	local ys, ms, ds = raw:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
	if not ys or not ms or not ds then
		return nil
	end
	return days_from_civil(tonumber(ys) :: number, tonumber(ms) :: number, tonumber(ds) :: number)
end

local function format_days_iso(days: number): string
	local y, m, d = civil_from_days(days)
	return string.format("%04d-%02d-%02d", y, m, d)
end

-- ============================================================================
-- 受控 `when done` 周期规则解析与展示文案
-- ============================================================================

function task_recurrence.parse_rule(raw: string?): ParsedRecurrenceRule?
	if type(raw) ~= "string" then
		return nil
	end
	local normalized = text.collapse(raw):lower()
	if normalized == "" then
		return nil
	end
	if normalized == "every day when done" then
		return {
			kind = "daily",
			target_dow = nil,
			canonical = "every day when done",
			label_zh = "每天",
		}
	end
	if normalized == "every weekday when done" then
		return {
			kind = "workday",
			target_dow = nil,
			canonical = "every weekday when done",
			label_zh = "工作日",
		}
	end
	local wd = normalized:match("^every ([a-z]+) when done$")
	if wd ~= nil then
		local spec = WEEKDAY_BY_LOWER[wd]
		if spec ~= nil then
			return {
				kind = "weekday",
				target_dow = spec.dow,
				canonical = "every " .. spec.canonical_name .. " when done",
				label_zh = spec.label_zh,
			}
		end
	end
	return nil
end

function task_recurrence.canonicalize_rule(raw: string?): string?
	local parsed = task_recurrence.parse_rule(raw)
	return if parsed ~= nil then parsed.canonical else nil
end

-- 返回 `(短标签, 是否受控白名单规则)`；非受控规则原样返回原文便于 UI 弱化提示。
function task_recurrence.format_short_label(raw: string?): (string?, boolean)
	if type(raw) ~= "string" then
		return nil, false
	end
	local trimmed = text.trim(raw)
	if trimmed == "" then
		return nil, false
	end
	local parsed = task_recurrence.parse_rule(trimmed)
	if parsed ~= nil then
		return parsed.label_zh, true
	end
	return trimmed, false
end

-- ============================================================================
-- 日历推进、主参考日期选择（📅 > ⏳ > 🛫）与下期任务克隆
-- ============================================================================

function task_recurrence.compute_next_date(rule: ParsedRecurrenceRule, today_iso: string): string?
	local today_days = parse_iso_days(today_iso)
	if today_days == nil then
		return nil
	end
	if rule.kind == "daily" then
		return format_days_iso(today_days + 1)
	end
	if rule.kind == "workday" then
		-- 周一至周四 -> +1d，周五 -> +3d（下周一），周六 -> +2d（下周一），周日 -> +1d（周一）
		local today_dow = (today_days + 4) % 7
		local delta = if today_dow == 5 then 3 elseif today_dow == 6 then 2 else 1
		return format_days_iso(today_days + delta)
	end
	local target_dow = rule.target_dow
	if target_dow == nil then
		return nil
	end
	-- 1970-01-01 为周四（dow = 4），Luau `%` 为向下取整模，结果恒在 0..6。
	local today_dow = (today_days + 4) % 7
	local delta = (target_dow - today_dow) % 7
	if delta == 0 then
		delta = 7
	end
	return format_days_iso(today_days + delta)
end

-- 仅做纯计算校验与日期规划（不消耗全局 `next-id` 计数器）。
function task_recurrence.plan_next_occurrence(
	task: task_writeback.SourceTask,
	today_iso: string
): RecurrencePlan
	if type(task.recurrence) ~= "string" or text.trim(task.recurrence) == "" then
		return { status = "none" }
	end

	local rule = task_recurrence.parse_rule(task.recurrence)
	if rule == nil then
		return {
			status = "unsupported_rule",
			warning = "暂不支持的周期规则（仅支持 every day / every weekday / every <Monday..Sunday> when done）："
				.. text.trim(task.recurrence),
		}
	end

	local due_days = parse_iso_days(task.due)
	local sched_days = parse_iso_days(task.scheduled)
	local start_days = parse_iso_days(task.start_date)
	-- 对齐 Obsidian Tasks 优先级：📅 Due > ⏳ Scheduled > 🛫 Start
	local anchor_days = due_days or sched_days or start_days
	if anchor_days == nil then
		return {
			status = "missing_anchor_date",
			rule = rule,
			warning = "周期任务缺少参考日期（📅 / ⏳ / 🛫），已跳过自动续建下期",
		}
	end

	local next_anchor_iso = task_recurrence.compute_next_date(rule, today_iso)
	local next_anchor_days = parse_iso_days(next_anchor_iso)
	if next_anchor_iso == nil or next_anchor_days == nil then
		return {
			status = "invalid_date",
			rule = rule,
			warning = "完成日期无效，无法计算下期周期日期",
		}
	end

	local shift = next_anchor_days - anchor_days
	return {
		status = "ready",
		rule = rule,
		next_due = if due_days ~= nil then format_days_iso(due_days + shift) else nil,
		next_scheduled = if sched_days ~= nil then format_days_iso(sched_days + shift) else nil,
		next_start_date = if start_days ~= nil then format_days_iso(start_days + shift) else nil,
	}
end

-- 基于已就绪的 `RecurrencePlan` 与新分配全局唯一 `new_id` 克隆下一期任务块：
-- 重置为 `Backlog`（`[ ]`）、清除 `✅`/`❌`、`➕` 设为完成当天、保留全部其余内联属性及剥离 `💬`/`🌿`/`⚠️` 后的纯净缩进正文。
function task_recurrence.build_next_occurrence(
	task: task_writeback.SourceTask,
	plan: RecurrencePlan,
	today_iso: string,
	new_id: string
): task_writeback.SourceTaskReplacement
	local next_raw = task_sanitize.sanitize_task_line(task.raw_text, {
		lane = "Backlog",
		created = today_iso,
		due = plan.next_due,
		scheduled = plan.next_scheduled,
		start_date = plan.next_start_date,
		id = new_id,
		today = today_iso,
	})
	local next_body = if task.has_callout then "" else task_body.parse_body_metadata(task.body).notes
	return {
		lane = "Backlog",
		raw_text = next_raw,
		body = next_body,
	}
end

return task_recurrence
