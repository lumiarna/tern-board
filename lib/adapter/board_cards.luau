--!strict
-- Layer 4: 看板任务卡片纯渲染模块（零宿主 `tern.` 耦合）。
-- 负责：卡片权重估算、元数据条、Agent 状态与会话快捷操作条、日期快捷按钮组与单卡装配。

local const = require("../domain/const")
local board_model = require("../domain/board_model")
local task_body = require("../domain/task_body")
local task_properties = require("../domain/task_properties")
local task_recurrence = require("../domain/task_recurrence")
local text = require("../domain/text")

local board_cards = {}

export type DateTargets = {
	today: string,
	tomorrow: string,
	plus7: string,
}

type SessionRowStyleSpec = {
	state_label: string,
	variant: string,
	hint: string,
}

local SESSION_ROW_SPECS: { [string]: SessionRowStyleSpec } = {
	waiting_input = {
		state_label = "等待输入",
		variant = "danger",
		hint = "点击跳转到对应会话窗格",
	},
	working = {
		state_label = "进行中",
		variant = "default",
		hint = "点击跳转到对应会话窗格",
	},
	idle = {
		state_label = "已完成",
		variant = "default",
		hint = "点击跳转查看结果",
	},
	exited = {
		state_label = "已退出",
		variant = "quiet",
		hint = "点击重新打开 Agent 会话",
	},
}

local DEFAULT_SESSION_ROW_SPEC: SessionRowStyleSpec = {
	state_label = "未运行",
	variant = "quiet",
	hint = "点击打开或恢复该 Agent 会话",
}

local AGENT_STATE_CARD_ROLE: { [string]: string } = {
	waiting_input = " board.agent-waiting",
	working = " board.agent-working",
	idle = " board.agent-idle",
	review = " board.agent-review",
}

function board_cards.with_props(node: any, extra: { [string]: any }): any
	node.p = node.p or {}
	for k, v in pairs(extra) do
		node.p[k] = v
	end
	return node
end

function board_cards.compute_date_targets(today: string): DateTargets
	return {
		today = today,
		tomorrow = board_model.offset_iso_date(today, 1),
		plus7 = board_model.offset_iso_date(today, 7),
	}
end

-- 估算字符串在 Geist 13px 下的显示宽度单位（1 单位 ≈ 1 个全角汉字宽）：ASCII 约半宽，Emoji 约 1.5 倍宽。
local function title_display_units(s: string): number
	local units = 0.0
	local i = 1
	local n = #s
	while i <= n do
		local b = string.byte(s, i) or 0
		if b < 0x80 then
			units += 0.52
			i += 1
		elseif b >= 0xF0 then
			units += 1.5
			i += 4
		else
			units += 1.0
			i += (if b >= 0xE0 then 3 else 2)
		end
	end
	return units
end

function board_cards.estimate_card_weight(card: board_model.CardProjection, is_selected: boolean?): number
	-- 与卡片 CSS（标题最多 3 行 line-clamp、6px 9px 内边距、25px 会话按钮）实测对齐的经验高度（px）。
	-- 选中态额外展开快捷操作条、泳道行与日期按钮组，纳入权重可减少选中时瀑布流错列。
	local title_units = title_display_units(card.id .. " " .. card.clean_title)
	local title_lines = math.max(1, math.min(3, math.ceil(title_units / 26)))
	local has_meta = card.due ~= nil
		or card.scheduled ~= nil
		or card.is_done
		or card.delay_days >= 2
		or card.recurrence ~= nil
		or card.auto_start == true
		or #card.tags > 0
		or card.start_after_due
	local h = if has_meta then 64 else 44
	h += (title_lines - 1) * 18
	if not card.is_done and #card.session_links > 0 then
		h += #card.session_links * 31
	end
	if is_selected == true then
		h += if card.is_done then 36 else 108
	end
	return h
end

type DateTier = "error" | "warning" | "accent" | "success" | "muted"

local DATE_TIER_SPAN_STYLE: { [DateTier]: string } = {
	error = "strong error",
	warning = "strong warning",
	accent = "accent",
	success = "success",
	muted = "muted",
}

-- 单一色阶来源：抬头日期文案与下方快捷按钮选中态共享同一套 5 档紧迫度配色。
local function resolve_date_tier(
	kind: "due" | "sched",
	date_iso: string?,
	today: string,
	is_done: boolean,
	overdue_days: number
): (DateTier, number?)
	if date_iso == nil or is_done then
		return "muted", nil
	end
	if overdue_days > 0 then
		return (if kind == "due" then "error" else "warning"), -overdue_days
	end
	local today_num = board_model.iso_to_days(today)
	local target_num = board_model.iso_to_days(date_iso)
	if today_num == nil or target_num == nil then
		return "muted", nil
	end
	local diff = target_num - today_num
	if diff <= 0 then
		return (if kind == "due" then "error" else "warning"), diff
	elseif diff == 1 then
		return "accent", diff
	elseif diff <= 7 then
		return "success", diff
	end
	return "muted", diff
end

-- 纯函数：将截止/计划日期格式化为「逾期 Xd / 今天 / 明天 / +Xd」相对表述并套用 5 档色阶。
function board_cards.format_relative_date_span(
	kind: "due" | "sched",
	date_iso: string,
	today: string,
	is_done: boolean,
	overdue_days: number
): (string, string?)
	local is_due = (kind == "due")
	local emoji = if is_due then const.DUE_EMOJI else const.SCHEDULED_EMOJI
	local tier, diff = resolve_date_tier(kind, date_iso, today, is_done, overdue_days)
	local style = DATE_TIER_SPAN_STYLE[tier]

	if is_done then
		return emoji .. " " .. date_iso, style
	end
	if overdue_days > 0 then
		local prefix = if is_due then "逾期 " else "过期 "
		return emoji .. " " .. prefix .. tostring(overdue_days) .. "d", style
	end
	if diff == nil then
		return emoji .. " " .. date_iso, style
	end
	if diff <= 0 then
		return emoji .. (if is_due then " 今天硬截止" else " 今天"), style
	elseif diff == 1 then
		return emoji .. " 明天", style
	end
	return emoji .. " +" .. tostring(diff) .. "d", style
end

local function strip_leading_emoji(label: string, emoji: string): string
	if label:sub(1, #emoji) ~= emoji then
		return label
	end
	local rest = label:sub(#emoji + 1)
	return if rest:sub(1, 1) == " " then rest:sub(2) else rest
end

type MetaItemSpec = {
	icon: string?,
	tone: string?,
	label: string,
	span_style: string?,
	extra_role: string?,
	tooltip: string?,
}

local function make_meta_item(ui: any, spec: MetaItemSpec): any
	local children: { any } = {}
	if spec.icon ~= nil then
		table.insert(
			children,
			ui.node("icon", {
				name = spec.icon,
				tone = spec.tone,
				role = "board.card-meta-icon",
			})
		)
	end
	table.insert(children, ui.text({ ui.span(spec.label, spec.span_style) }))
	local props: { [string]: any } = {
		role = if spec.extra_role ~= nil
			then ("board.card-meta-item " .. spec.extra_role)
			else "board.card-meta-item",
	}
	if spec.tooltip ~= nil then
		props.title = spec.tooltip
	end
	return ui.node("row", props, children)
end

-- 卡片元数据项行：原生单色图标 + 统一字级短文案，去除彩色 Emoji 与连续中点分隔符。
local function build_card_meta_items(
	ui: any,
	card: board_model.CardProjection,
	today: string,
	omit_tag: string?
): ({ any }, string?)
	local items: { any } = {}
	local tips: { string } = {}

	local function push(spec: MetaItemSpec, tip: string)
		table.insert(items, make_meta_item(ui, spec))
		table.insert(tips, tip)
	end

	if card.due then
		local label, span_style = board_cards.format_relative_date_span(
			"due",
			card.due,
			today,
			card.is_done,
			card.overdue_days
		)
		local tier = select(1, resolve_date_tier("due", card.due, today, card.is_done, card.overdue_days))
		local extra_role = if tier == "error" then "board.card-meta-urgent-error" else nil
		push({
			icon = "clock",
			tone = tier,
			label = strip_leading_emoji(label, const.DUE_EMOJI),
			span_style = span_style,
			extra_role = extra_role,
		}, "截止：" .. label)
	end

	if card.scheduled then
		local label, span_style = board_cards.format_relative_date_span(
			"sched",
			card.scheduled,
			today,
			card.is_done,
			card.sched_overdue_days
		)
		local tier = select(1, resolve_date_tier("sched", card.scheduled, today, card.is_done, card.sched_overdue_days))
		push({
			icon = "timer",
			tone = tier,
			label = strip_leading_emoji(label, const.SCHEDULED_EMOJI),
			span_style = if tier == "warning" then "warning" else span_style,
		}, "计划：" .. label)
	end

	if card.is_done and card.completed ~= nil and card.completed ~= "" then
		push({
			icon = "check",
			tone = "muted",
			label = card.completed,
			span_style = "muted",
		}, "完成日期：" .. card.completed)
	end

	if card.start_after_due and not card.is_done then
		push({
			icon = "warn",
			tone = "error",
			label = "开始晚于截止",
			span_style = "strong error",
		}, "开始日期晚于截止日期，请检查排期")
	end

	if card.delay_days >= 2 and not card.is_done then
		push({
			icon = "history",
			tone = "muted",
			label = "停留 " .. tostring(card.delay_days) .. "d",
			span_style = "muted",
		}, "任务已在当前泳道停留 " .. tostring(card.delay_days) .. " 天")
	end

	if card.recurrence ~= nil and card.recurrence ~= "" then
		local short_rec, is_supported = task_recurrence.format_short_label(card.recurrence)
		if short_rec ~= nil then
			local tone = if is_supported and not card.is_done then "accent" else "muted"
			push({
				icon = "repeat",
				tone = tone,
				label = short_rec,
				span_style = tone,
			}, "周期规则：" .. card.recurrence)
		end
	end

	if card.auto_start == true then
		local has_time = card.auto_start_time ~= nil and card.auto_start_time ~= ""
		local auto_label = if has_time then (card.auto_start_time :: string) else "自动启动"
		local tone = if card.is_done then "muted" else "warning"
		push({
			icon = "bolt",
			tone = tone,
			label = auto_label,
			span_style = tone,
		}, "自动派发 ⚡" .. (if has_time then (" " .. auto_label) else ""))
	end

	if task_properties.normalize_on_completion(card.on_completion) == "delete" then
		local tone = if card.is_done then "muted" else "warning"
		push({
			icon = "trash",
			tone = tone,
			label = "完成后删除",
			span_style = tone,
			tooltip = "🏁 delete：完成收口后自动从 Markdown 源文档删除该任务",
		}, "完成动作：🏁 delete（完成后删除源任务）")
	end

	if #card.tags > 0 then
		local omit_key = ""
		if type(omit_tag) == "string" and omit_tag ~= "" then
			local clean_omit = text.clean_tag_name(omit_tag) or omit_tag
			omit_key = clean_omit:lower()
		end
		local tparts: { string } = {}
		local all_parts: { string } = {}
		for _, raw_tag in ipairs(card.tags) do
			local clean = text.clean_tag_name(raw_tag) or raw_tag
			if clean:lower() ~= omit_key then
				table.insert(all_parts, "#" .. clean)
				if #tparts < 2 then
					table.insert(tparts, "#" .. clean)
				end
			end
		end
		if #tparts > 0 then
			local all_text = table.concat(all_parts, " ")
			push({
				label = table.concat(tparts, " "),
				span_style = "muted",
				extra_role = "board.card-meta-tags",
				tooltip = all_text,
			}, all_text)
		end
	end

	return items, if #tips > 0 then table.concat(tips, " · ") else nil
end

export type SessionRowButtonOptions = {
	key: string?,
	click_action: string?,
	disabled: boolean?,
}

function board_cards.build_session_row_button(
	ui: any,
	card_id_key: string,
	idx: number,
	link: task_body.SessionLink,
	rt_state: string?,
	opts: SessionRowButtonOptions?
): any
	local spec = if rt_state ~= nil and SESSION_ROW_SPECS[rt_state] ~= nil
		then SESSION_ROW_SPECS[rt_state]
		else DEFAULT_SESSION_ROW_SPEC
	local trimmed_title = text.trim(link.title)
	local display_name = if trimmed_title ~= "" then trimmed_title else link.session_id:sub(1, 8)
	local has_branch = type(link.worktree_branch) == "string" and link.worktree_branch ~= ""
	local branch_suffix = if has_branch then (" · " .. (link.worktree_branch :: string)) else ""
	local is_disabled = opts ~= nil and opts.disabled == true
	local label = display_name .. branch_suffix

	local tooltip_parts: { string } = {
		spec.state_label,
		if trimmed_title ~= "" then trimmed_title else link.session_id,
	}
	if has_branch then
		table.insert(tooltip_parts, const.BRANCH_EMOJI .. " " .. (link.worktree_branch :: string))
	end
	local tooltip = table.concat(tooltip_parts, " · ")
		.. " ("
		.. link.session_id
		.. ")"
		.. (if is_disabled then "" else (" — " .. spec.hint))

	local btn_icon = if rt_state == "waiting_input"
		then "bell"
		elseif rt_state == "working" then "activity"
		elseif rt_state == "idle" then "check"
		else "terminal"
	local btn_props: { [string]: any } = {
		key = if opts ~= nil and opts.key ~= nil then opts.key else ("agent-jump-" .. tostring(idx)),
		icon = btn_icon,
		size = "sm",
		variant = spec.variant,
		title = tooltip,
	}
	if is_disabled then
		btn_props.disabled = true
	else
		local click_act = if opts ~= nil and opts.click_action ~= nil
			then opts.click_action
			else ("open-session=" .. card_id_key .. ":" .. link.session_id)
		btn_props.actions = { click = click_act }
	end

	return ui.button(label, btn_props)
end

-- 卡片级常驻会话列表（按正文 `💬` 顺序逐行展示，选中展开操作行时不发生位置偏移）。
local function build_card_session_status_strip(ui: any, card: board_model.CardProjection): any?
	if #card.session_links == 0 then
		return nil
	end
	local states = card.session_states
	local items: { any } = {}
	for idx, link in ipairs(card.session_links) do
		local rt_state = if states ~= nil then states[link.session_id:lower()] else nil
		table.insert(items, board_cards.build_session_row_button(ui, card.id_key, idx, link, rt_state))
	end
	return ui.node("col", { key = "card-session-status", role = "board.card-session-status" }, items)
end

-- 卡片级快捷操作条（仅选中态且未完成渲染，消除悬停触发布局跳动）：
-- 与编辑任务面板保持一致，提供「新建会话」「新建 Worktree」「关联会话」三项快捷动作；完成收口收敛至下方泳道行右侧独立 `✓ Done` 按钮。
local function build_card_agent_strip(
	ui: any,
	card: board_model.CardProjection,
	starting_session: boolean?
): any?
	if card.is_done then
		return nil
	end
	local is_starting = (starting_session == true)
	local items: { any } = {
		ui.button(if is_starting then "启动中…" else "新建会话", {
			key = "card-start-session",
			icon = "sparkle",
			busy = is_starting,
			size = "sm",
			variant = "quiet",
			title = if is_starting then "正在启动 Agent 会话…" else "为该任务新建 Agent 会话",
			actions = { click = "start-session=" .. card.id_key },
		}),
		ui.button("新建 Worktree", {
			key = "card-start-worktree",
			icon = "git-branch",
			size = "sm",
			variant = "quiet",
			title = "为该任务创建独立 Git Worktree 并启动 Agent 会话",
			actions = { click = "start-worktree=" .. card.id_key },
		}),
		ui.button("关联会话", {
			key = "card-pick-session",
			icon = "link",
			size = "sm",
			variant = "quiet",
			title = "为该任务关联已有 Agent 会话",
			actions = { click = "pick-session-link=" .. card.id_key },
		}),
	}
	return board_cards.with_props(
		ui.row(items),
		{ key = "card-agent", role = "board.card-agent" }
	)
end

local ACTIVE_CARD_LANES: { string } = { "Backlog", "Ready", "Doing", "Review" }

-- 卡片级泳道行（仅选中态渲染，位于日期行上方）：
-- 前 4 颗活跃泳道组合并紧贴切换，右侧空开一格放独立 `✓ Done`（未完成走 complete-task 收口；已完成点击前 4 颗可直接 Reopen）。
local function build_card_lane_strip(ui: any, card: board_model.CardProjection): any
	local active_btns: { any } = {}
	for _, lane_name in ipairs(ACTIVE_CARD_LANES) do
		table.insert(
			active_btns,
			ui.button(lane_name, {
				key = "card-lane-" .. lane_name,
				size = "sm",
				on = (card.lane == lane_name),
				title = if card.is_done
					then ("重开任务并移至 " .. lane_name)
					else ("切换泳道至 " .. lane_name),
				actions = { click = "set-lane=" .. card.id_key .. ":" .. lane_name },
			})
		)
	end
	local done_props: { [string]: any } = {
		key = "card-lane-Done",
		icon = "check",
		size = "sm",
		role = "board.card-done-btn",
		on = card.is_done,
		title = if card.is_done
			then "当前已完成（点击左侧活跃泳道可重开）"
			else "完成任务（自动合并 Worktree / 关窗格 / 执行 🔁 与 🏁）",
	}
	if not card.is_done then
		done_props.actions = { click = "complete-task=" .. card.id_key }
	end
	return board_cards.with_props(
		ui.row({
			ui.node("buttons", {
				key = "card-lane-active-group",
				variant = "joined",
				size = "sm",
				label = "泳道",
			}, active_btns),
			ui.button("Done", done_props),
		}),
		{ key = "card-lane", role = "board.card-lane" }
	)
end

local function build_date_button_group(
	ui: any,
	kind: "due" | "sched",
	card: board_model.CardProjection,
	targets: DateTargets,
	key_prefix: string
): any
	local is_due = (kind == "due")
	local current_val = if is_due then card.due else card.scheduled
	local act_prefix = if is_due then "set-due=" else "sched-only="
	local kind_name = if is_due then "截止日期" else "计划日期"
	local label_text = if is_due then "截止" else "计划"

	local overdue_days = if is_due then card.overdue_days else card.sched_overdue_days
	local is_overdue = overdue_days > 0

	-- 逾期状态已由卡片抬头日期文案高亮表达；此处按钮直写可执行动作「改为今天」且不误标为已选中今天
	local today_label = if is_overdue then "改为今天" else "今天"
	local today_title = if is_overdue
		then (kind_name
			.. (if is_due then "已逾期 " else "已过期 ")
			.. tostring(overdue_days)
			.. " 天 ("
			.. (current_val :: string)
			.. ")，点击改为今天 ("
			.. targets.today
			.. ")")
		else (kind_name .. "设为今天 (" .. targets.today .. ")")
	local today_on = (not is_overdue) and (current_val == targets.today)
	local today_props: { [string]: any } = {
		key = key_prefix .. kind .. "-0",
		size = "sm",
		on = today_on,
		title = today_title,
		actions = { click = act_prefix .. card.id_key .. ":0" },
	}

	local btn_children: { any } = { ui.button(today_label, today_props) }
	local future_presets = {
		{ suffix = "1", label = "明天", target = targets.tomorrow, desc = "设为明天" },
		{ suffix = "7", label = "+7d", target = targets.plus7, desc = "设为 +7d" },
	}
	for _, pr in ipairs(future_presets) do
		local is_on = (current_val == pr.target)
		table.insert(
			btn_children,
			ui.button(pr.label, {
				key = key_prefix .. kind .. "-" .. pr.suffix,
				size = "sm",
				on = is_on,
				title = kind_name .. pr.desc .. " (" .. pr.target .. ")",
				actions = { click = act_prefix .. card.id_key .. ":" .. pr.suffix },
			})
		)
	end
	local custom_on = current_val ~= nil
		and current_val > targets.today
		and current_val ~= targets.tomorrow
		and current_val ~= targets.plus7
	table.insert(
		btn_children,
		ui.button("自定义", {
			key = key_prefix .. kind .. "-custom",
			size = "sm",
			on = custom_on,
			title = "自定义" .. kind_name .. " (YYYY-MM-DD)",
			actions = { click = "open-custom-date=" .. kind .. ":" .. card.id_key },
		})
	)
	-- 无值时不渲染禁用死按钮；有值时追加在最右侧以保持前 4 项位置稳定不跳动
	if current_val ~= nil then
		table.insert(
			btn_children,
			ui.button("清空", {
				key = key_prefix .. kind .. "-clear",
				size = "sm",
				variant = "quiet",
				title = "清空" .. kind_name,
				actions = { click = act_prefix .. card.id_key .. ":clear" },
			})
		)
	end

	local btns = ui.node("buttons", {
		key = key_prefix .. kind .. "-btns",
		variant = "joined",
		size = "sm",
		label = kind_name,
	}, btn_children)

	return board_cards.with_props(
		ui.row({
			board_cards.with_props(ui.text({ ui.span(label_text, "muted") }), { role = "board.date-label" }),
			btns,
		}),
		{ key = key_prefix .. kind .. "-grp", role = "board.date-group" }
	)
end

function board_cards.build_card_row(
	ui: any,
	card: board_model.CardProjection,
	selected_id: string?,
	targets: DateTargets,
	motion_scope: string,
	allow_drop_card: boolean,
	drop_action_name: string?,
	starting_session: boolean?,
	omit_tag: string?
): any
	local is_sel = (selected_id == card.id_key)
	local title_spans: { any } = {}
	if card.is_done then
		table.insert(title_spans, ui.span(card.id, "mono muted"))
		table.insert(title_spans, ui.span(" " .. card.clean_title, "muted"))
	else
		table.insert(title_spans, ui.span(card.id, if is_sel then "mono strong accent" else "mono muted"))
		table.insert(title_spans, ui.span(" " .. card.clean_title, if is_sel then "strong" else nil))
	end

	local title_row_children: { any } = {}
	if card.is_done then
		table.insert(
			title_row_children,
			ui.node("icon", {
				key = "card-done-icon",
				name = "check",
				tone = "success",
				role = "board.card-done-icon",
			})
		)
	end
	table.insert(
		title_row_children,
		board_cards.with_props(ui.text(title_spans), {
			key = "card-title-text",
			role = if card.is_done then "board.card-title-text board.card-done-title" else "board.card-title-text",
			title = card.clean_title,
		})
	)
	table.insert(
		title_row_children,
		ui.button("", {
			key = "card-edit-task",
			icon = "edit",
			size = "sm",
			variant = "quiet",
			role = "board.card-edit-btn",
			title = "编辑任务",
			actions = { click = "edit-task=" .. card.id_key },
		})
	)

	local title_row = board_cards.with_props(
		ui.row(title_row_children),
		{ key = "card-title-row", role = "board.card-title-row" }
	)
	local lines: { any } = { title_row }
	local meta_items, meta_tooltip = build_card_meta_items(ui, card, targets.today, omit_tag)
	if #meta_items > 0 then
		table.insert(
			lines,
			ui.node("row", {
				key = "card-meta-text",
				role = "board.card-meta",
				title = meta_tooltip,
			}, meta_items)
		)
	end

	local head_node = ui.node("col", {
		key = "card-head",
		role = "board.card-head",
	}, lines)

	local card_children: { any } = { head_node }
	local status_strip = build_card_session_status_strip(ui, card)
	if status_strip ~= nil then
		table.insert(card_children, status_strip)
	end
	if is_sel then
		if not card.is_done then
			local agent_strip = build_card_agent_strip(ui, card, starting_session)
			if agent_strip ~= nil then
				table.insert(card_children, agent_strip)
			end
		end
		table.insert(card_children, build_card_lane_strip(ui, card))
		if not card.is_done then
			table.insert(
				card_children,
				board_cards.with_props(
				ui.row({
					build_date_button_group(ui, "sched", card, targets, ""),
					build_date_button_group(ui, "due", card, targets, ""),
				}),
					{ key = "card-dates", role = "board.card-dates" }
				)
			)
		end
	end

	local role = "board.card"
	if card.is_done then
		role ..= " board.card-done"
	end
	if is_sel then
		role ..= " board.selected"
	end
	if not card.is_done and card.agent_state ~= nil and AGENT_STATE_CARD_ROLE[card.agent_state] ~= nil then
		role ..= AGENT_STATE_CARD_ROLE[card.agent_state]
	end

	local props: { [string]: any } = {
		key = "card-" .. card.id_key,
		motionKey = motion_scope .. "-" .. card.id_key,
		role = role,
		tone = if is_sel then "accent" elseif (not card.is_done and card.agent_state == "waiting_input") then "error" else nil,
		actions = {
			click = "select=" .. card.id_key,
			dblclick = "edit-task=" .. card.id_key,
		},
	}
	if allow_drop_card then
		props.drop = drop_action_name or "drop-card"
	end

	return ui.node("col", props, card_children)
end

return board_cards
