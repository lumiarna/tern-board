--!strict
-- Layer 2 (COLA domain): `🔁`（Obsidian Tasks 受控周期子集，支持固定锚点与 `when done`）
-- 规则解析、纯 Luau 格里高利历推进、多日期相对偏移平移与下期任务克隆构造。
-- 严禁依赖 `tern.*`、`os.date` 或 `os.time`，确保在 Tern 与 Lune 下 100% 确定性运行。

local task_body = require("./task_body")
local task_sanitize = require("./task_sanitize")
local task_writeback = require("./task_writeback")
local text = require("./text")

local task_recurrence = {}

export type RecurrenceKind = "daily" | "workday" | "weekly" | "weekday"

export type ParsedRecurrenceRule = {
	kind: RecurrenceKind,
	interval: number, -- 正整数步长（>= 1）；workday 恒为 1
	target_dow: number?, -- 0 = Sunday .. 6 = Saturday（仅 weekday 有效）
	based_on_completion: boolean, -- true = 带 `when done`（按完成日推进）；false = 按原参考日期固定节奏推进
	canonical: string,
	label_zh: string,
}

export type RecurrenceWeekdayOption = {
	value: string,
	label: string,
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
	short_zh: string,
}

local WEEKDAY_SPECS: { WeekdaySpec } = {
	{ lower = "monday", canonical_name = "Monday", dow = 1, short_zh = "周一" },
	{ lower = "tuesday", canonical_name = "Tuesday", dow = 2, short_zh = "周二" },
	{ lower = "wednesday", canonical_name = "Wednesday", dow = 3, short_zh = "周三" },
	{ lower = "thursday", canonical_name = "Thursday", dow = 4, short_zh = "周四" },
	{ lower = "friday", canonical_name = "Friday", dow = 5, short_zh = "周五" },
	{ lower = "saturday", canonical_name = "Saturday", dow = 6, short_zh = "周六" },
	{ lower = "sunday", canonical_name = "Sunday", dow = 0, short_zh = "周日" },
}

local WEEKDAY_BY_LOWER: { [string]: WeekdaySpec } = {}
local WEEKDAY_BY_DOW: { [number]: WeekdaySpec } = {}
for _, spec in ipairs(WEEKDAY_SPECS) do
	WEEKDAY_BY_LOWER[spec.lower] = spec
	WEEKDAY_BY_DOW[spec.dow] = spec
end

task_recurrence.MAX_INTERVAL = 99

task_recurrence.WEEKDAY_OPTIONS = {
	{ value = "", label = "不限星期" },
	{ value = "Monday", label = "周一" },
	{ value = "Tuesday", label = "周二" },
	{ value = "Wednesday", label = "周三" },
	{ value = "Thursday", label = "周四" },
	{ value = "Friday", label = "周五" },
	{ value = "Saturday", label = "周六" },
	{ value = "Sunday", label = "周日" },
} :: { RecurrenceWeekdayOption }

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
-- 受控周期规则解析、构造与展示文案
-- ============================================================================

local function make_parsed_rule(
	kind: RecurrenceKind,
	interval: number,
	spec: WeekdaySpec?,
	based_on_completion: boolean
): ParsedRecurrenceRule
	local suffix = if based_on_completion then " when done" else ""
	if kind == "daily" then
		local base = if interval == 1 then "every day" else ("every " .. tostring(interval) .. " days")
		local label = if interval == 1 then "每天" else ("每" .. tostring(interval) .. "天")
		return {
			kind = "daily",
			interval = interval,
			target_dow = nil,
			based_on_completion = based_on_completion,
			canonical = base .. suffix,
			label_zh = label,
		}
	elseif kind == "workday" then
		return {
			kind = "workday",
			interval = 1,
			target_dow = nil,
			based_on_completion = based_on_completion,
			canonical = "every weekday" .. suffix,
			label_zh = "工作日",
		}
	elseif kind == "weekly" then
		local base = if interval == 1 then "every week" else ("every " .. tostring(interval) .. " weeks")
		local label = if interval == 1 then "每周" else ("每" .. tostring(interval) .. "周")
		return {
			kind = "weekly",
			interval = interval,
			target_dow = nil,
			based_on_completion = based_on_completion,
			canonical = base .. suffix,
			label_zh = label,
		}
	else
		local wd_spec = spec :: WeekdaySpec
		local base = if interval == 1
			then ("every " .. wd_spec.canonical_name)
			else ("every " .. tostring(interval) .. " weeks on " .. wd_spec.canonical_name)
		local label = if interval == 1
			then ("每" .. wd_spec.short_zh)
			else ("每" .. tostring(interval) .. wd_spec.short_zh)
		return {
			kind = "weekday",
			interval = interval,
			target_dow = wd_spec.dow,
			based_on_completion = based_on_completion,
			canonical = base .. suffix,
			label_zh = label,
		}
	end
end

local function parse_positive_interval(raw_num: string): number?
	local n = tonumber(raw_num)
	if n == nil or n < 1 or n ~= math.floor(n) or n > task_recurrence.MAX_INTERVAL then
		return nil
	end
	return n
end

function task_recurrence.parse_rule(raw: string?): ParsedRecurrenceRule?
	if type(raw) ~= "string" then
		return nil
	end
	local normalized = text.collapse(raw):lower()
	if normalized == "" then
		return nil
	end

	local based_on_completion = false
	local body = normalized
	local stripped = normalized:match("^(.-) when done$")
	if stripped ~= nil then
		based_on_completion = true
		body = stripped
	end

	if body == "every day" then
		return make_parsed_rule("daily", 1, nil, based_on_completion)
	end
	if body == "every weekday" then
		return make_parsed_rule("workday", 1, nil, based_on_completion)
	end
	if body == "every week" then
		return make_parsed_rule("weekly", 1, nil, based_on_completion)
	end

	local day_n_str = body:match("^every (%d+) days?$")
	if day_n_str ~= nil then
		local n = parse_positive_interval(day_n_str)
		if n ~= nil then
			return make_parsed_rule("daily", n, nil, based_on_completion)
		end
		return nil
	end

	local week_n_str = body:match("^every (%d+) weeks?$")
	if week_n_str ~= nil then
		local n = parse_positive_interval(week_n_str)
		if n ~= nil then
			return make_parsed_rule("weekly", n, nil, based_on_completion)
		end
		return nil
	end

	local wn_str, wd_on = body:match("^every (%d+) weeks? on ([a-z]+)$")
	if wn_str ~= nil and wd_on ~= nil then
		local n = parse_positive_interval(wn_str)
		local spec = WEEKDAY_BY_LOWER[wd_on]
		if n ~= nil and spec ~= nil then
			return make_parsed_rule("weekday", n, spec, based_on_completion)
		end
		return nil
	end

	local wd_week_on = body:match("^every week on ([a-z]+)$")
	if wd_week_on ~= nil then
		local spec = WEEKDAY_BY_LOWER[wd_week_on]
		if spec ~= nil then
			return make_parsed_rule("weekday", 1, spec, based_on_completion)
		end
		return nil
	end

	local wd = body:match("^every ([a-z]+)$")
	if wd ~= nil then
		local spec = WEEKDAY_BY_LOWER[wd]
		if spec ~= nil then
			return make_parsed_rule("weekday", 1, spec, based_on_completion)
		end
	end

	return nil
end

function task_recurrence.build_rule(
	kind: RecurrenceKind,
	interval: number?,
	target_dow: number?,
	based_on_completion: boolean?
): string?
	local n = if type(interval) == "number" then math.floor(interval) else 1
	if n < 1 or n > task_recurrence.MAX_INTERVAL then
		return nil
	end
	local when_done = (based_on_completion == true)
	if kind == "daily" then
		return make_parsed_rule("daily", n, nil, when_done).canonical
	elseif kind == "workday" then
		return make_parsed_rule("workday", 1, nil, when_done).canonical
	elseif kind == "weekly" then
		return make_parsed_rule("weekly", n, nil, when_done).canonical
	elseif kind == "weekday" then
		local spec = if target_dow ~= nil then WEEKDAY_BY_DOW[target_dow] else nil
		if spec == nil then
			return nil
		end
		return make_parsed_rule("weekday", n, spec, when_done).canonical
	end
	return nil
end

function task_recurrence.weekday_name_from_dow(dow: number?): string?
	if dow == nil then
		return nil
	end
	local spec = WEEKDAY_BY_DOW[dow]
	return if spec ~= nil then spec.canonical_name else nil
end

function task_recurrence.dow_from_weekday_name(name: string?): number?
	if type(name) ~= "string" then
		return nil
	end
	local spec = WEEKDAY_BY_LOWER[text.trim(name):lower()]
	return if spec ~= nil then spec.dow else nil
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

function task_recurrence.compute_next_date(rule: ParsedRecurrenceRule, base_iso: string): string?
	local base_days = parse_iso_days(base_iso)
	if base_days == nil then
		return nil
	end
	local interval = math.max(1, math.floor(rule.interval))
	if rule.kind == "daily" then
		return format_days_iso(base_days + interval)
	end
	if rule.kind == "workday" then
		-- 周一至周四 -> +1d，周五 -> +3d（下周一），周六 -> +2d（下周一），周日 -> +1d（周一）
		local base_dow = (base_days + 4) % 7
		local delta = if base_dow == 5 then 3 elseif base_dow == 6 then 2 else 1
		return format_days_iso(base_days + delta)
	end
	if rule.kind == "weekly" then
		return format_days_iso(base_days + 7 * interval)
	end
	local target_dow = rule.target_dow
	if target_dow == nil then
		return nil
	end
	-- 1970-01-01 为周四（dow = 4），Luau `%` 为向下取整模，结果恒在 0..6。
	local base_dow = (base_days + 4) % 7
	if interval == 1 then
		local delta = (target_dow - base_dow) % 7
		if delta == 0 then
			delta = 7
		end
		return format_days_iso(base_days + delta)
	end
	-- 对齐 Obsidian Tasks / rrule.js（WKST=MO 周一为一周起点）：
	-- 若目标星期几尚在基准日所在周之后，落在本周目标日；否则跨 interval 周后的目标星期几。
	local base_off = (base_dow + 6) % 7
	local target_off = (target_dow + 6) % 7
	local week_start = base_days - base_off
	if target_off > base_off then
		return format_days_iso(week_start + target_off)
	end
	return format_days_iso(week_start + 7 * interval + target_off)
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
			warning = "暂不支持的周期规则（支持 every [N] day(s) / every weekday / every [N] week(s) [on <Weekday>] [when done]）："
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

	if parse_iso_days(today_iso) == nil then
		return {
			status = "invalid_date",
			rule = rule,
			warning = "完成日期无效，无法计算下期周期日期",
		}
	end

	-- 带 `when done` 以完成当天为基准推进；不带 `when done` 以原参考日期为基准固定节奏推进。
	local base_iso = if rule.based_on_completion then today_iso else format_days_iso(anchor_days)
	local next_anchor_iso = task_recurrence.compute_next_date(rule, base_iso)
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
