--!strict
-- Layer 2: 看板确定性投影引擎与布局门面（零宿主 `tern.` 耦合）。
-- 不变量：
-- 1. 今日及逾期硬截止（`due <= today`，是否纳入 `Done` 由 `show_done` 开关决定）100% 强制曝光于 `hard_deadlines` 与日期视图首个时间桶，永不受切片/搜索/未来 Start 隐藏。
-- 2. 优先级归属严格以 Markdown 真实优先级（1-Highest / 2-High / 3-Medium / 0-None / 4-Low / 5-Lowest）为事实源；
--    `layout.json` 仅存分组折叠态。
-- 3. 各优先级组内排序严格服从看板统一确定性顺序（未完成优先，已完成置于组尾）。

local const = require("./const")
local task_body = require("./task_body")
local task_writeback = require("./task_writeback")
local text = require("./text")

local board_model = {}

export type PriorityGroupDef = {
	id: string,
	priority: string?,
	title: string,
	short_label: string,
	tone: string,
	writeback: string, -- "1" | "2" | "3" | "4" | "5" | "clear"
}

export type LayoutData = {
	format: number,
	collapsed_groups: { [string]: boolean },
}

export type SliceFilter = "all" | "today" | "tomorrow" | "week"
export type SliceCounts = {
	all: number,
	today: number,
	tomorrow: number,
	week: number,
}
export type BoardView = "priority" | "tag" | "date"
export type ViewDef = {
	id: BoardView,
	label: string,
	supports_slice: boolean,
}

export type AgentSessionRuntime = {
	pane: number,
	session_id: string,
	state: string, -- "working" | "waiting_input" | "idle" | "exited"
	title: string?,
}

export type CardProjection = {
	id_key: string,
	id: string,
	lane: string,
	clean_title: string,
	raw_text: string,
	body: string,
	priority: string?,
	created: string?,
	start_date: string?,
	scheduled: string?,
	due: string?,
	completed: string?,
	recurrence: string?,
	on_completion: string?,
	auto_start: boolean,
	auto_start_time: string?,
	tags: { string },
	session_links: { task_body.SessionLink },
	worktree_branches: { string },
	is_done: boolean,
	is_hard_due: boolean,
	overdue_days: number,
	sched_overdue_days: number,
	start_after_due: boolean,
	delay_days: number,
	priority_group_id: string,
	agent_state: string?, -- "waiting_input" | "working" | "idle" | "exited" | "review" | nil
	agent_pane: number?,
	agent_session_id: string?,
	live_agent_count: number,
	session_states: { [string]: string },
}

export type ProjectedPriorityGroup = {
	id: string,
	priority: string?,
	title: string,
	tone: string,
	collapsed: boolean,
	total_count: number,
	cards: { CardProjection },
}

export type TagSubGroup = {
	key: string,
	group_key: string,
	node_token: string,
	priority_group_id: string,
	label: string,
	cards: { CardProjection },
}

export type ProjectedTagGroup = {
	key: string,
	node_token: string,
	tag: string?,
	tag_lower: string?,
	title: string,
	is_untagged: boolean,
	collapsed: boolean,
	total_count: number,
	cards: { CardProjection },
	subgroups: { TagSubGroup },
}

export type DateSubGroup = {
	key: string,
	bucket_key: string,
	priority_group_id: string,
	label: string,
	cards: { CardProjection },
}

export type DateBucket = {
	key: string,
	label: string,
	tone: string?,
	collapsed: boolean,
	total: number,
	subgroups: { DateSubGroup },
}

export type ProjectOptions = {
	today: string,
	view: string?,
	slice: string?,
	search: string?,
	hide_future_start: boolean?,
	show_done: boolean?,
	agent_by_session: { [string]: AgentSessionRuntime }?,
}

export type BoardProjection = {
	today: string,
	total_open: number,
	total_done: number,
	matched_count: number,
	slice_counts: SliceCounts,
	future_start_count: number,
	future_hidden_count: number,
	unassigned_id_count: number,
	hard_deadlines: { CardProjection },
	priority_groups: { ProjectedPriorityGroup },
	priority_groups_by_id: { [string]: ProjectedPriorityGroup },
	tag_groups: { ProjectedTagGroup },
	tag_groups_by_key: { [string]: ProjectedTagGroup },
	date_buckets: { DateBucket },
	cards_by_key: { [string]: CardProjection },
}

-- ============================================================================
-- 优先级/日期视图常量、日历算术与 LayoutData 变更原语
-- ============================================================================

-- Task-Board 6 档标准优先级分组定义（严格按 1-Highest / 2-High / 3-Medium / 0-None / 4-Low / 5-Lowest 排序）
board_model.PRIORITY_GROUPS = {
	{
		id = "p1",
		priority = "1",
		title = const.PRIORITY_HIGHEST_EMOJI .. " 1 - 最高",
		short_label = const.PRIORITY_HIGHEST_EMOJI .. " 1-最高",
		tone = "error",
		writeback = "1",
	},
	{
		id = "p2",
		priority = "2",
		title = const.PRIORITY_HIGH_EMOJI .. " 2 - 高",
		short_label = const.PRIORITY_HIGH_EMOJI .. " 2-高",
		tone = "warning",
		writeback = "2",
	},
	{
		id = "p3",
		priority = "3",
		title = const.PRIORITY_MEDIUM_EMOJI .. " 3 - 中",
		short_label = const.PRIORITY_MEDIUM_EMOJI .. " 3-中",
		tone = "accent",
		writeback = "3",
	},
	{
		id = "p0",
		priority = nil,
		title = "⚪ 0 - 无",
		short_label = "⚪ 0-无",
		tone = "muted",
		writeback = "clear",
	},
	{
		id = "p4",
		priority = "4",
		title = const.PRIORITY_LOW_EMOJI .. " 4 - 低",
		short_label = const.PRIORITY_LOW_EMOJI .. " 4-低",
		tone = "c4",
		writeback = "4",
	},
	{
		id = "p5",
		priority = "5",
		title = const.PRIORITY_LOWEST_EMOJI .. " 5 - 最低",
		short_label = const.PRIORITY_LOWEST_EMOJI .. " 5-最低",
		tone = "c5",
		writeback = "5",
	},
} :: { PriorityGroupDef }

local PRIORITY_GROUP_BY_ID: { [string]: PriorityGroupDef } = {}
for _, def in ipairs(board_model.PRIORITY_GROUPS) do
	PRIORITY_GROUP_BY_ID[def.id] = def
end

local PRIORITY_TO_GROUP: { [string]: string } = {
	["1"] = "p1",
	["2"] = "p2",
	["3"] = "p3",
	["4"] = "p4",
	["5"] = "p5",
}

board_model.DATE_BUCKET_KEYS = {
	["1_hard_due"] = true,
	["2_today"] = true,
	["3_tomorrow"] = true,
	["4_week"] = true,
	["5_later"] = true,
	["6_unplanned"] = true,
}

board_model.TAG_GROUP_KEY_PREFIX = "tag:"
board_model.UNTAGGED_NODE_TOKEN = "__untagged__"
board_model.UNTAGGED_GROUP_KEY = "tag:__untagged__"

board_model.VIEW_DEFS = {
	{ id = "priority", label = "优先级", supports_slice = true },
	{ id = "tag", label = "标签", supports_slice = true },
	{ id = "date", label = "日期", supports_slice = false },
} :: { ViewDef }

local VIEW_DEF_BY_ID: { [BoardView]: ViewDef } = {}
for _, def in ipairs(board_model.VIEW_DEFS) do
	VIEW_DEF_BY_ID[def.id] = def
end

function board_model.is_valid_priority_group_id(gid: string?): boolean
	return type(gid) == "string" and PRIORITY_GROUP_BY_ID[gid] ~= nil
end

function board_model.priority_group_def(gid: string?): PriorityGroupDef?
	if type(gid) ~= "string" then
		return nil
	end
	return PRIORITY_GROUP_BY_ID[gid]
end

function board_model.encode_tag_node_token(group_key: string): string
	if group_key == board_model.UNTAGGED_GROUP_KEY then
		return board_model.UNTAGGED_NODE_TOKEN
	end
	local raw = if group_key:sub(1, #board_model.TAG_GROUP_KEY_PREFIX) == board_model.TAG_GROUP_KEY_PREFIX
		then group_key:sub(#board_model.TAG_GROUP_KEY_PREFIX + 1)
		else group_key
	local escaped = raw:gsub("%%", "%%25"):gsub("%.", "%%2E")
	return escaped
end

function board_model.decode_tag_node_token(token: string?): string?
	if type(token) ~= "string" or token == "" then
		return nil
	end
	if token == board_model.UNTAGGED_NODE_TOKEN then
		return board_model.UNTAGGED_GROUP_KEY
	end
	local decoded = token:gsub("%%2[Ee]", "."):gsub("%%25", "%%")
	if decoded == "" or decoded:find("%s") ~= nil then
		return nil
	end
	return board_model.TAG_GROUP_KEY_PREFIX .. decoded:lower()
end

function board_model.is_valid_collapsible_group_key(key: string?): boolean
	if type(key) ~= "string" then
		return false
	end
	if PRIORITY_GROUP_BY_ID[key] ~= nil or board_model.DATE_BUCKET_KEYS[key] == true then
		return true
	end
	if key == board_model.UNTAGGED_GROUP_KEY then
		return true
	end
	if key:sub(1, #board_model.TAG_GROUP_KEY_PREFIX) == board_model.TAG_GROUP_KEY_PREFIX then
		local suffix = key:sub(#board_model.TAG_GROUP_KEY_PREFIX + 1)
		return suffix ~= "" and suffix:find("%s") == nil
	end
	return false
end

function board_model.priority_to_group_id(priority: string?): string
	if priority ~= nil then
		return PRIORITY_TO_GROUP[priority] or "p0"
	end
	return "p0"
end

export type SortableCard = {
	completed: string?,
	due: string?,
	priority: string?,
	scheduled: string?,
	start_date: string?,
	created: string?,
	id_key: string?,
}

local PRIORITY_RANK: { [string]: number } = {
	["1"] = 1,
	["2"] = 2,
	["3"] = 3,
	["4"] = 4,
	["5"] = 5,
}

local function priority_rank(p: string?): number
	if p ~= nil then
		return PRIORITY_RANK[p] or 3.5
	end
	return 3.5
end

local function compare_optional_string(a: string?, b: string?, ascending: boolean, nil_first: boolean): boolean?
	if a ~= nil and b ~= nil then
		if a ~= b then
			return if ascending then a < b else a > b
		end
		return nil
	end
	if a == nil and b == nil then
		return nil
	end
	if a == nil then
		return nil_first
	end
	return not nil_first
end

local function compare_id_key_desc(a: string?, b: string?): boolean?
	if a == nil or b == nil then
		return compare_optional_string(a, b, false, false)
	end
	if a == b then
		return nil
	end
	local a_num = if a:match("^%d+$") then tonumber(a) else nil
	local b_num = if b:match("^%d+$") then tonumber(b) else nil
	if a_num ~= nil and b_num ~= nil then
		if a_num ~= b_num then
			return a_num > b_num
		end
		return a > b
	end
	if a_num ~= nil then
		return true
	end
	if b_num ~= nil then
		return false
	end
	return a > b
end

-- 看板卡片统一的确定性排序规则：
-- 1. completed（✅）降序  2. due（📅）升序  3. priority 升序（无优先级按 3.5 计）
-- 4. scheduled（⏳）升序（无值优先）  5. start_date（🛫）升序（无值优先）
-- 6. created（➕）降序  7. id_key 降序（纯数字按数值降序且优先于非纯数字，非纯数字按字符串降序）
function board_model.compare_cards<T>(a: T, b: T): boolean
	local ca = (a :: any) :: SortableCard
	local cb = (b :: any) :: SortableCard

	local completed_cmp = compare_optional_string(ca.completed, cb.completed, false, false)
	if completed_cmp ~= nil then
		return completed_cmp
	end
	local due_cmp = compare_optional_string(ca.due, cb.due, true, false)
	if due_cmp ~= nil then
		return due_cmp
	end
	local pa = priority_rank(ca.priority)
	local pb = priority_rank(cb.priority)
	if pa ~= pb then
		return pa < pb
	end
	local scheduled_cmp = compare_optional_string(ca.scheduled, cb.scheduled, true, true)
	if scheduled_cmp ~= nil then
		return scheduled_cmp
	end
	local start_cmp = compare_optional_string(ca.start_date, cb.start_date, true, true)
	if start_cmp ~= nil then
		return start_cmp
	end
	local created_cmp = compare_optional_string(ca.created, cb.created, false, false)
	if created_cmp ~= nil then
		return created_cmp
	end
	local id_cmp = compare_id_key_desc(ca.id_key, cb.id_key)
	if id_cmp ~= nil then
		return id_cmp
	end
	return false
end

function board_model.group_id_to_priority_spec(gid: string): string?
	local def = PRIORITY_GROUP_BY_ID[gid]
	return if def then def.writeback else nil
end

function board_model.normalize_view(raw: any): BoardView
	if raw == "tag" then
		return "tag"
	end
	if raw == "date" then
		return "date"
	end
	return "priority"
end

function board_model.get_view_def(raw: any): ViewDef
	return VIEW_DEF_BY_ID[board_model.normalize_view(raw)]
end

function board_model.normalize_slice_filter(raw: any): SliceFilter
	if raw == "today" then
		return "today"
	end
	if raw == "tomorrow" then
		return "tomorrow"
	end
	if raw == "week" then
		return "week"
	end
	return "all"
end

-- 纯日期算术（Howard Hinnant Civil Calendar 算法，零宿主时钟/时区耦合）
local function parse_iso_ymd(iso: string?): (number?, number?, number?)
	if type(iso) ~= "string" or not text.is_valid_date_yyyy_mm_dd(iso) then
		return nil, nil, nil
	end
	local y_s, m_s, d_s = iso:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
	if not y_s or not m_s or not d_s then
		return nil, nil, nil
	end
	return tonumber(y_s), tonumber(m_s), tonumber(d_s)
end

function board_model.iso_to_days(iso: string?): number?
	local y, m, d = parse_iso_ymd(iso)
	if not y or not m or not d then
		return nil
	end
	local yr = y
	if m <= 2 then
		yr -= 1
	end
	local era = math.floor(yr / 400)
	local yoe = yr - era * 400
	local mp = m + (if m > 2 then -3 else 9)
	local doy = math.floor((153 * mp + 2) / 5) + d - 1
	local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
	return era * 146097 + doe - 719468
end

function board_model.days_to_iso(z: number): string
	local z2 = z + 719468
	local era = math.floor(z2 / 146097)
	local doe = z2 - era * 146097
	local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
	local y = yoe + era * 400
	local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
	local mp = math.floor((5 * doy + 2) / 153)
	local d = doy - math.floor((153 * mp + 2) / 5) + 1
	local m = mp + (if mp < 10 then 3 else -9)
	if m <= 2 then
		y += 1
	end
	return string.format("%04d-%02d-%02d", y, m, d)
end

function board_model.offset_iso_date(base_iso: string, delta_days: number): string
	local days = board_model.iso_to_days(base_iso)
	if not days then
		return base_iso
	end
	return board_model.days_to_iso(days + delta_days)
end

function board_model.diff_iso_days(from_iso: string?, to_iso: string?): number
	local a = board_model.iso_to_days(from_iso)
	local b = board_model.iso_to_days(to_iso)
	if not a or not b then
		return 0
	end
	return b - a
end

function board_model.default_layout(): LayoutData
	return {
		format = 1,
		collapsed_groups = {},
	}
end

function board_model.normalize_layout(raw: any): LayoutData
	local out = board_model.default_layout()
	if type(raw) ~= "table" then
		return out
	end

	if type(raw.collapsed_groups) == "table" then
		for gid, val in pairs(raw.collapsed_groups) do
			if board_model.is_valid_collapsible_group_key(gid) and val == true then
				out.collapsed_groups[gid] = true
			end
		end
	end

	return out
end

function board_model.set_group_collapsed(layout: LayoutData, group_key: string, collapsed: boolean): boolean
	if not board_model.is_valid_collapsible_group_key(group_key) then
		return false
	end
	local cur = layout.collapsed_groups[group_key] == true
	local target = collapsed == true
	if cur == target then
		return false
	end
	layout.collapsed_groups[group_key] = if target then true else nil
	return true
end

-- ============================================================================
-- 排序与过滤原语
-- ============================================================================

-- 复用看板统一确定性顺序排序；已完成卡片始终严格排在所有未完成卡片之后。
local function order_cards_deterministically(cards: { CardProjection }): { CardProjection }
	local open_cards: { CardProjection } = {}
	local done_cards: { CardProjection } = {}
	for _, c in ipairs(cards) do
		if c.is_done then
			table.insert(done_cards, c)
		else
			table.insert(open_cards, c)
		end
	end

	table.sort(open_cards, board_model.compare_cards)
	if #done_cards > 0 then
		table.sort(done_cards, board_model.compare_cards)
		for _, c in ipairs(done_cards) do
			table.insert(open_cards, c)
		end
	end
	return open_cards
end

local function matches_search(card: CardProjection, search_lower: string?): boolean
	if not search_lower or search_lower == "" then
		return true
	end
	local hay = (card.id .. " " .. card.clean_title .. " " .. card.raw_text .. " " .. card.lane):lower()
	return hay:find(search_lower, 1, true) ~= nil
end

-- 优先级视图日期切片规则（`today` 阈值取 today，`tomorrow` 阈值取 tomorrow，`week` 阈值取 today + 7）：
-- 包含「截止日期 <= cutoff」或「计划日期 <= cutoff」或「截止与计划均为空」的任务。
local function matches_date_or_unplanned(card: CardProjection, cutoff: string): boolean
	if card.due ~= nil and card.due <= cutoff then
		return true
	end
	if card.scheduled ~= nil and card.scheduled <= cutoff then
		return true
	end
	return card.due == nil and card.scheduled == nil
end

local function matches_slice(
	card: CardProjection,
	slice: SliceFilter,
	today: string,
	tomorrow: string,
	week_end: string
): boolean
	if slice == "all" then
		return true
	end
	local cutoff = if slice == "week" then week_end elseif slice == "tomorrow" then tomorrow else today
	return matches_date_or_unplanned(card, cutoff)
end

local function date_bucket_label(bkey: string, tomorrow: string): string
	if bkey == "1_hard_due" then
		return "🔥 今天/逾期硬截止"
	elseif bkey == "2_today" then
		return "⏳ 今天/逾期软计划"
	elseif bkey == "3_tomorrow" then
		return "📅 明天 (" .. tomorrow .. ")"
	elseif bkey == "4_week" then
		return "📆 7 天内"
	elseif bkey == "5_later" then
		return "🗓 更晚计划"
	end
	return "📥 未排期"
end

local function plan_bucket_for(
	card: CardProjection,
	today: string,
	tomorrow: string,
	week_end: string
): (string, string?)
	local effective = card.scheduled or card.due
	if card.is_hard_due then
		return "1_hard_due", "error"
	elseif effective ~= nil and effective <= today then
		return "2_today", nil
	elseif effective == tomorrow then
		return "3_tomorrow", nil
	elseif effective ~= nil and effective <= week_end then
		return "4_week", nil
	elseif effective ~= nil then
		return "5_later", nil
	end
	return "6_unplanned", nil
end

-- ============================================================================
-- 投影装配子阶段（遵循 Stepdown Rule：每阶段单一职责）
-- ============================================================================

local function resolve_card_agent_state(
	session_links: { task_body.SessionLink },
	lane_name: string,
	agent_by_session: { [string]: AgentSessionRuntime }
): (string?, number?, string?, number, { [string]: string })
	local best_state: string? = nil
	local best_pane: number? = nil
	local best_sid: string? = nil
	local best_rank = -1
	local live_count = 0
	local session_states: { [string]: string } = {}

	for _, link in ipairs(session_links) do
		local sid_lower = link.session_id:lower()
		local rt = agent_by_session[sid_lower]
		if rt then
			session_states[sid_lower] = rt.state
			if rt.state ~= "exited" then
				live_count += 1
			end
			local rank = const.agent_state_urgency(rt.state)
			if rank > best_rank then
				best_rank = rank
				best_state = rt.state
				best_pane = rt.pane
				best_sid = link.session_id
			end
		end
	end
	if best_state == nil and lane_name == "Review" then
		best_state = "review"
	end
	return best_state, best_pane, best_sid, live_count, session_states
end

local function build_card_projection(
	bc: task_writeback.SourceTask,
	lane_name: string,
	today: string,
	agent_by_session: { [string]: AgentSessionRuntime }
): CardProjection
	local eff_lane = lane_name
	local eff_title = if bc.clean_title ~= "" then bc.clean_title else bc.raw_text
	local eff_tags = bc.tags
	local due = bc.due
	local sched = bc.scheduled
	local start_d = bc.start_date
	local created = bc.created
	local priority = bc.priority
	local recurrence = bc.recurrence
	local on_completion = bc.on_completion
	local auto_start = (bc.auto_start == true)
	local auto_start_time = bc.auto_start_time
	local is_done = (eff_lane == "Done")

	local session_links: { task_body.SessionLink }
	local branches: { string }
	if bc.body == "" then
		session_links = {}
		branches = {}
	else
		session_links, branches = task_body.extract_links_and_branches(bc.body)
	end
	local is_hard_due = due ~= nil and due <= today
	local overdue_days = if (not is_done) and is_hard_due and due ~= nil
		then math.max(0, board_model.diff_iso_days(due, today))
		else 0
	local sched_overdue_days = if (not is_done) and sched ~= nil and sched < today
		then math.max(0, board_model.diff_iso_days(sched, today))
		else 0
	local delay_days = if (not is_done) and created ~= nil
		then math.max(0, board_model.diff_iso_days(created, today))
		else 0
	local agent_state, agent_pane, agent_sid, live_count, session_states =
		resolve_card_agent_state(session_links, eff_lane, agent_by_session)

	return {
		id_key = bc.id_key :: string,
		id = bc.id :: string,
		lane = eff_lane,
		clean_title = eff_title,
		raw_text = bc.raw_text,
		body = bc.body,
		priority = priority,
		created = created,
		start_date = start_d,
		scheduled = sched,
		due = due,
		completed = bc.completed,
		recurrence = recurrence,
		on_completion = on_completion,
		auto_start = auto_start,
		auto_start_time = auto_start_time,
		tags = eff_tags,
		session_links = session_links,
		worktree_branches = branches,
		is_done = is_done,
		is_hard_due = is_hard_due,
		overdue_days = overdue_days,
		sched_overdue_days = sched_overdue_days,
		start_after_due = (start_d ~= nil and due ~= nil and start_d > due),
		delay_days = delay_days,
		priority_group_id = board_model.priority_to_group_id(priority),
		agent_state = agent_state,
		agent_pane = agent_pane,
		agent_session_id = agent_sid,
		live_agent_count = live_count,
		session_states = session_states,
	}
end

local function collect_source_cards(
	src_map: { [string]: task_writeback.SourceTask },
	today: string,
	agent_by_session: { [string]: AgentSessionRuntime }
): ({ [string]: CardProjection }, { CardProjection }, number, number, number)
	local cards_by_key: { [string]: CardProjection } = {}
	local all_cards: { CardProjection } = {}
	local total_open = 0
	local total_done = 0
	local unassigned_id_count = 0

	local ordered_keys: { string } = {}
	for k, _ in pairs(src_map) do
		table.insert(ordered_keys, k)
	end
	table.sort(ordered_keys)

	for _, k in ipairs(ordered_keys) do
		local st = src_map[k]
		local lane_name = st.lane
		if lane_name ~= nil and const.VALID_LANES[lane_name] == true then
			local is_done = (lane_name == "Done")
			if is_done then
				total_done += 1
			else
				total_open += 1
			end
			if st.id_status == "valid" and st.id_key ~= nil and st.id ~= nil then
				if cards_by_key[st.id_key] == nil then
					local cp = build_card_projection(st, lane_name, today, agent_by_session)
					cards_by_key[st.id_key] = cp
					table.insert(all_cards, cp)
				end
			elseif not is_done then
				unassigned_id_count += 1
			end
		end
	end

	return cards_by_key, all_cards, total_open, total_done, unassigned_id_count
end

local function collect_hard_deadlines(all_cards: { CardProjection }, show_done: boolean): { CardProjection }
	local out: { CardProjection } = {}
	for _, c in ipairs(all_cards) do
		if c.is_hard_due and (show_done or not c.is_done) then
			table.insert(out, c)
		end
	end
	table.sort(out, board_model.compare_cards)
	return out
end

function board_model.is_future_start(card: CardProjection, start_cutoff: string): boolean
	return not card.is_hard_due and card.start_date ~= nil and card.start_date > start_cutoff
end

local function filter_cards_for_view(
	all_cards: { CardProjection },
	slice: SliceFilter,
	search_lower: string?,
	hide_future_start: boolean,
	show_done: boolean,
	today: string,
	tomorrow: string,
	week_end: string
): ({ CardProjection }, number, number, SliceCounts)
	local matched: { CardProjection } = {}
	local future_start_count = 0
	local future_hidden_count = 0
	local slice_counts: SliceCounts = {
		all = 0,
		today = 0,
		tomorrow = 0,
		week = 0,
	}

	for _, c in ipairs(all_cards) do
		if (show_done or not c.is_done) and matches_search(c, search_lower) then
			local is_future = board_model.is_future_start(c, today)
			local deferred_by_start = hide_future_start and is_future
			if not deferred_by_start then
				slice_counts.all += 1
				if matches_slice(c, "today", today, tomorrow, week_end) then
					slice_counts.today += 1
				end
				if matches_slice(c, "tomorrow", today, tomorrow, week_end) then
					slice_counts.tomorrow += 1
				end
				if matches_slice(c, "week", today, tomorrow, week_end) then
					slice_counts.week += 1
				end
			end

			if matches_slice(c, slice, today, tomorrow, week_end) then
				if is_future then
					future_start_count += 1
				end
				if not deferred_by_start then
					table.insert(matched, c)
				end
			elseif slice ~= "all" and not deferred_by_start then
				future_hidden_count += 1
			end
		end
	end
	return matched, future_start_count, future_hidden_count, slice_counts
end

local function build_priority_groups(
	matched_cards: { CardProjection },
	layout: LayoutData
): ({ ProjectedPriorityGroup }, { [string]: ProjectedPriorityGroup })
	local by_gid: { [string]: { CardProjection } } = {}
	for _, def in ipairs(board_model.PRIORITY_GROUPS) do
		by_gid[def.id] = {}
	end
	for _, c in ipairs(matched_cards) do
		local bucket = by_gid[c.priority_group_id]
		if bucket then
			table.insert(bucket, c)
		end
	end

	local groups: { ProjectedPriorityGroup } = {}
	local groups_by_id: { [string]: ProjectedPriorityGroup } = {}
	for _, def in ipairs(board_model.PRIORITY_GROUPS) do
		local ordered = order_cards_deterministically(by_gid[def.id] or {})
		local pg: ProjectedPriorityGroup = {
			id = def.id,
			priority = def.priority,
			title = def.title,
			tone = def.tone,
			collapsed = layout.collapsed_groups[def.id] == true,
			total_count = #ordered,
			cards = ordered,
		}
		table.insert(groups, pg)
		groups_by_id[def.id] = pg
	end
	return groups, groups_by_id
end

local function build_tag_groups(
	matched_cards: { CardProjection },
	layout: LayoutData
): ({ ProjectedTagGroup }, { [string]: ProjectedTagGroup })
	type TagAcc = {
		display: string,
		cards: { CardProjection },
	}
	local untagged_cards: { CardProjection } = {}
	local by_lower: { [string]: TagAcc } = {}

	for _, c in ipairs(matched_cards) do
		local seen: { [string]: boolean } = {}
		local has_tag = false
		for _, raw_tg in ipairs(c.tags) do
			local clean = text.clean_tag_name(raw_tg)
			if clean then
				local low = clean:lower()
				if not seen[low] then
					seen[low] = true
					has_tag = true
					local acc = by_lower[low]
					if acc == nil then
						acc = { display = clean, cards = {} }
						by_lower[low] = acc
					end
					table.insert(acc.cards, c)
				end
			end
		end
		if not has_tag then
			table.insert(untagged_cards, c)
		end
	end

	local function build_tag_subgroups(
		gkey: string,
		node_token: string,
		raw_cards: { CardProjection }
	): ({ TagSubGroup }, { CardProjection })
		local by_gid: { [string]: { CardProjection } } = {}
		for _, c in ipairs(raw_cards) do
			local list = by_gid[c.priority_group_id]
			if not list then
				list = {}
				by_gid[c.priority_group_id] = list
			end
			table.insert(list, c)
		end
		local subs: { TagSubGroup } = {}
		local flat_cards: { CardProjection } = {}
		for _, def in ipairs(board_model.PRIORITY_GROUPS) do
			local raw_list = by_gid[def.id]
			local ordered = if raw_list and #raw_list > 0 then order_cards_deterministically(raw_list) else {}
			table.insert(subs, {
				key = gkey .. ":" .. def.id,
				group_key = gkey,
				node_token = node_token,
				priority_group_id = def.id,
				label = def.title,
				cards = ordered,
			})
			for _, card in ipairs(ordered) do
				table.insert(flat_cards, card)
			end
		end
		return subs, flat_cards
	end

	local groups: { ProjectedTagGroup } = {}
	local groups_by_key: { [string]: ProjectedTagGroup } = {}

	local untagged_subs, ordered_untagged = build_tag_subgroups(
		board_model.UNTAGGED_GROUP_KEY,
		board_model.UNTAGGED_NODE_TOKEN,
		untagged_cards
	)
	local untagged_group: ProjectedTagGroup = {
		key = board_model.UNTAGGED_GROUP_KEY,
		node_token = board_model.UNTAGGED_NODE_TOKEN,
		tag = nil,
		tag_lower = nil,
		title = "无标签",
		is_untagged = true,
		collapsed = layout.collapsed_groups[board_model.UNTAGGED_GROUP_KEY] == true,
		total_count = #ordered_untagged,
		cards = ordered_untagged,
		subgroups = untagged_subs,
	}
	table.insert(groups, untagged_group)
	groups_by_key[untagged_group.key] = untagged_group

	local tag_lowers: { string } = {}
	for low, _ in pairs(by_lower) do
		table.insert(tag_lowers, low)
	end
	table.sort(tag_lowers)

	for _, low in ipairs(tag_lowers) do
		local acc = by_lower[low]
		local gkey = board_model.TAG_GROUP_KEY_PREFIX .. low
		local token = board_model.encode_tag_node_token(gkey)
		local subs, ordered = build_tag_subgroups(gkey, token, acc.cards)
		local tg: ProjectedTagGroup = {
			key = gkey,
			node_token = token,
			tag = acc.display,
			tag_lower = low,
			title = "#" .. acc.display,
			is_untagged = false,
			collapsed = layout.collapsed_groups[gkey] == true,
			total_count = #ordered,
			cards = ordered,
			subgroups = subs,
		}
		table.insert(groups, tg)
		groups_by_key[gkey] = tg
	end

	return groups, groups_by_key
end

-- 日期视图始终预置 4 个核心日期栏（今天/逾期硬截止 / 今天/逾期软计划 / 明天 / 7 天内）；

-- `1_hard_due` 独立由全量 `hard_deadlines` 填充（永不受切片/搜索/未来 Start 隐藏）。
local function build_date_buckets(
	hard_deadlines: { CardProjection },
	matched_cards: { CardProjection },
	layout: LayoutData,
	today: string,
	tomorrow: string,
	week_end: string
): { DateBucket }
	type BucketAcc = {
		label: string,
		tone: string?,
		by_gid: { [string]: { CardProjection } },
		total: number,
	}
	local bucket_map: { [string]: BucketAcc } = {
		["1_hard_due"] = { label = date_bucket_label("1_hard_due", tomorrow), tone = nil, by_gid = {}, total = 0 },
		["2_today"] = { label = date_bucket_label("2_today", tomorrow), tone = nil, by_gid = {}, total = 0 },
		["3_tomorrow"] = { label = date_bucket_label("3_tomorrow", tomorrow), tone = nil, by_gid = {}, total = 0 },
		["4_week"] = { label = date_bucket_label("4_week", tomorrow), tone = nil, by_gid = {}, total = 0 },
	}

	local function insert_card(b: BucketAcc, c: CardProjection)
		b.total += 1
		local list = b.by_gid[c.priority_group_id]
		if not list then
			list = {}
			b.by_gid[c.priority_group_id] = list
		end
		table.insert(list, c)
	end

	local hd_bucket = bucket_map["1_hard_due"]
	for _, c in ipairs(hard_deadlines) do
		insert_card(hd_bucket, c)
	end
	hd_bucket.tone = if hd_bucket.total > 3 then "error" elseif hd_bucket.total > 0 then "warning" else nil

	for _, c in ipairs(matched_cards) do
		if not c.is_hard_due then
			local bkey, btone = plan_bucket_for(c, today, tomorrow, week_end)
			local b = bucket_map[bkey]
			if not b then
				b = { label = date_bucket_label(bkey, tomorrow), tone = btone, by_gid = {}, total = 0 }
				bucket_map[bkey] = b
			elseif b.tone == nil and btone ~= nil then
				b.tone = btone
			end
			insert_card(b, c)
		end
	end

	local bucket_keys: { string } = {}
	for k, _ in pairs(bucket_map) do
		table.insert(bucket_keys, k)
	end
	table.sort(bucket_keys)

	local date_buckets: { DateBucket } = {}
	for _, bk in ipairs(bucket_keys) do
		local b = bucket_map[bk]
		local subs: { DateSubGroup } = {}
		if b.total > 0 then
			for _, def in ipairs(board_model.PRIORITY_GROUPS) do
				local raw_cards = b.by_gid[def.id]
				local ordered = if raw_cards and #raw_cards > 0 then order_cards_deterministically(raw_cards) else {}
				table.insert(subs, {
					key = bk .. ":" .. def.id,
					bucket_key = bk,
					priority_group_id = def.id,
					label = def.title,
					cards = ordered,
				})
			end
		end
		table.insert(date_buckets, {
			key = bk,
			label = b.label,
			tone = b.tone,
			collapsed = layout.collapsed_groups[bk] == true,
			total = b.total,
			subgroups = subs,
		})
	end
	return date_buckets
end

function board_model.project(
	src_map: { [string]: task_writeback.SourceTask },
	layout: LayoutData,
	opts: ProjectOptions
): BoardProjection
	local today = opts.today
	local tomorrow = board_model.offset_iso_date(today, 1)
	local week_end = board_model.offset_iso_date(today, 7)
	local view_def = board_model.get_view_def(opts.view)
	-- 依据 ViewDef.supports_slice 决定是否应用范围切片，避免视图间硬编码分支
	local slice: SliceFilter = if view_def.supports_slice
		then board_model.normalize_slice_filter(opts.slice)
		else "all"
	local search_lower = if opts.search and text.trim(opts.search) ~= "" then text.trim(opts.search):lower() else nil
	local hide_future_start = opts.hide_future_start ~= false
	local show_done = opts.show_done == true

	local cards_by_key, all_cards, total_open, total_done, unassigned_id_count =
		collect_source_cards(src_map, today, opts.agent_by_session or {})
	local hard_deadlines = collect_hard_deadlines(all_cards, show_done)
	local matched_cards, future_start_count, future_hidden_count, slice_counts =
		filter_cards_for_view(all_cards, slice, search_lower, hide_future_start, show_done, today, tomorrow, week_end)
	local priority_groups, priority_groups_by_id = build_priority_groups(matched_cards, layout)
	local tag_groups, tag_groups_by_key = build_tag_groups(matched_cards, layout)
	local date_buckets = build_date_buckets(hard_deadlines, matched_cards, layout, today, tomorrow, week_end)

	return {
		today = today,
		total_open = total_open,
		total_done = total_done,
		matched_count = #matched_cards,
		slice_counts = slice_counts,
		future_start_count = future_start_count,
		future_hidden_count = future_hidden_count,
		unassigned_id_count = unassigned_id_count,
		hard_deadlines = hard_deadlines,
		priority_groups = priority_groups,
		priority_groups_by_id = priority_groups_by_id,
		tag_groups = tag_groups,
		tag_groups_by_key = tag_groups_by_key,
		date_buckets = date_buckets,
		cards_by_key = cards_by_key,
	}
end

return board_model
