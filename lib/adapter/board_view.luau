--!strict
-- Layer 4: 原生 `[[blocks]]` 看板顶层渲染门面（零宿主 `tern.` 耦合，100% 可在 Lune 中离线单测）。
-- 负责：瀑布流容器、工具栏、优先级视图、日期视图与 AI/自定义日期/任务编辑层装配；卡片行委托给 `board_cards`。

local config_form = require("../domain/config_form")
local const = require("../domain/const")
local board_ai = require("../domain/board_ai")
local board_cards = require("./board_cards")
local board_config_view = require("./board_config_view")
local board_model = require("../domain/board_model")
local task_body = require("../domain/task_body")
local task_recurrence = require("../domain/task_recurrence")
local text = require("../domain/text")

local board_view = {}

export type ModalKind = "ai_prioritize" | "custom_date" | "task_editor" | "config_editor" | "merge_confirm"
export type ConfigEditorUiState = board_config_view.ConfigEditorUiState

export type TaskEditorUiState = {
	id_key: string,
	card_id: string,
	lane: string,
	is_done: boolean,
	priority: string?,
	due: string?,
	due_open: boolean?,
	due_month: string?,
	scheduled: string?,
	scheduled_open: boolean?,
	scheduled_month: string?,
	start_date: string?,
	start_open: boolean?,
	start_month: string?,
	on_completion: string?,
	recurrence: string?,
	recurrence_open: boolean?,
	auto_start: boolean?,
	auto_start_time: string?,
	auto_start_time_input: string?,
	auto_start_time_cursor: number?,
	auto_start_time_error: string?,
	title: string,
	title_cursor: number?,
	title_dirty: boolean?,
	title_error: string?,
	notes: string,
	notes_cursor: number?,
	notes_dirty: boolean?,
	tags: { string },
	available_tags: { string },
	tag_input: string?,
	tag_input_cursor: number?,
	tag_error: string?,
	session_links: { task_body.SessionLink },
	session_states: { [string]: string }?,
	starting_session: boolean?,
	delete_confirm: boolean?,
	deleting: boolean?,
	save_status: string?,
	save_error: string?,
}
export type AiPhase = "config" | "running" | "preview" | "error"

export type CustomDateUiState = {
	kind: "due" | "sched",
	card_id: string,
	card_id_label: string,
	card_title: string,
	current_value: string?,
	input_text: string,
	input_cursor: number?,
	error: string?,
}

export type DropMoveOptionUi = {
	id: string,
	label: string,
	detail: string,
}

export type MergeConfirmUiState = {
	source_id_key: string,
	source_id: string,
	source_title: string,
	target_id_key: string,
	target_id: string,
	target_title: string,
	summary_items: { string },
	callout_blocked: boolean?,
	move_options: { DropMoveOptionUi }?,
}


export type AiUiState = {
	phase: AiPhase,
	scope: board_ai.AiScope,
	guidance: string,
	guidance_cursor: number?,
	candidate_count: number,
	unassigned_count: number,
	current_count: number,
	truncated_count: number,
	plan: board_ai.AiPrioritizePlan?,
	error: string?,
}

export type AiUndoUiState = {
	count: number,
	undoing: boolean,
}

export type BoardUiState = {
	project_name: string,
	project_root: string?,
	view: board_model.BoardView,
	slice: board_model.SliceFilter,
	search: string,
	search_cursor: number?,
	hide_future_start: boolean,
	show_done: boolean?,
	selected_id: string?,
	modal: ModalKind?,
	ai_state: AiUiState?,
	ai_undo_state: AiUndoUiState?,
	custom_date_state: CustomDateUiState?,
	merge_confirm_state: MergeConfirmUiState?,
	task_editor_state: TaskEditorUiState?,
	config_editor_state: ConfigEditorUiState?,
	layout_corrupt: boolean,
	is_syncing: boolean?,
	has_scanned: boolean?,
	missing_config: boolean?,
	config_error: string?,
	scan_paths_error: string?,
	inbox_path_error: string?,
	default_tag_conflict_warning: string?,
	wt_state: string?,
	wt_progress: string?,
	starting_session_ids: { [string]: boolean }?,
	cols: number,
}

local MASONRY_COL_WIDTH_CELLS = 40
local MASONRY_MAX_COLS = 5
local MASONRY_GAP_PX = 10

local with_props = board_cards.with_props

-- 分组标题去除前置装饰 Emoji，保留「1 - 最高」等纯文字层级，避免多个蓝色方块 Emoji 难以区分。
local function strip_leading_emoji_label(label: string): string
	local sp = label:find(" ", 1, true)
	return if sp ~= nil then label:sub(sp + 1) else label
end

-- 将卡片节点克隆为纯展示用原位拖拽幽灵副本：
-- 剥离交互与布局追踪属性（key/motionKey/actions/drop/drag/hovercard/title），避免重复 motionKey 冲突或误接管 drop/点击。
local function clone_card_as_drag_ghost(node: any, ghost_root_key: string?): any
	local cloned: { [string]: any } = {}
	for field, val in pairs(node) do
		if field == "p" and type(val) == "table" then
			local new_props: { [string]: any } = {}
			for pk, pv in pairs(val) do
				if
					pk ~= "key"
					and pk ~= "motionKey"
					and pk ~= "actions"
					and pk ~= "drop"
					and pk ~= "drag"
					and pk ~= "hovercard"
					and pk ~= "title"
				then
					new_props[pk] = pv
				end
			end
			cloned.p = new_props
		elseif field == "c" and type(val) == "table" then
			local new_children: { any } = {}
			for i, child in ipairs(val) do
				if type(child) == "table" and (child.k ~= nil or child.p ~= nil or child.c ~= nil) then
					new_children[i] = clone_card_as_drag_ghost(child, nil)
				else
					new_children[i] = child
				end
			end
			cloned.c = new_children
		else
			cloned[field] = val
		end
	end
	if ghost_root_key ~= nil then
		local props = cloned.p or {}
		local base_role = if type(props.role) == "string" and props.role ~= "" then props.role else "board.card"
		props.role = base_role .. " board.drag-ghost"
		props.key = ghost_root_key
		cloned.p = props
	end
	return cloned
end

-- 每张卡片外包 `board.drag-wrap`（单子元素 `drag` 容器 + 默认隐藏的原位幽灵副本）：
-- 1. 看板按确定性规则排序，彻底禁用同组内无意义的交换位置动画；
-- 2. 使同组任意两张卡片归属不同 `drag` 容器，拖放到同组卡片 B 时直接命中其 `drop` 事件弹出合并确认；
-- 3. Tern 拖拽时 `.sf-lifted` 留在文档流内仅做 transform 平移（`board.drag-slot` 保持原高），CSS 隐藏 `.sf-drag-slot` 并将 `board.drag-ghost` 绝对定位（`inset: 0`）叠回原位，防止原位撑高或布局抖动。
local function wrap_draggable_card(ui: any, card_id_key: string, drag_action: string, card_node: any): any
	local drag_slot = ui.node("col", {
		key = "dw-" .. card_id_key,
		role = "board.drag-slot",
		drag = drag_action,
	}, { card_node })
	local drag_ghost = clone_card_as_drag_ghost(card_node, "dg-" .. card_id_key)
	return ui.node("col", {
		key = "dwrap-" .. card_id_key,
		role = "board.drag-wrap",
	}, { drag_slot, drag_ghost })
end


type MasonryItem = {
	node: any,
	weight: number,
}

-- ============================================================================
-- 1. 最短列优先（Shortest-Column-First）瀑布流容器
-- ============================================================================

local function compute_masonry_col_count(cols: number, item_count: number): number
	if item_count <= 1 then
		return 1
	end
	local eff_cols = if type(cols) == "number" and cols > 0 then cols else 120
	local by_width = math.max(1, math.min(MASONRY_MAX_COLS, math.floor(eff_cols / MASONRY_COL_WIDTH_CELLS)))
	return math.max(1, math.min(by_width, item_count))
end

local function estimate_priority_group_weight(pg: board_model.ProjectedPriorityGroup, selected_id: string?): number
	if pg.collapsed then
		return 42
	end
	if #pg.cards == 0 then
		return 82
	end
	local h = 52
	local has_done = false
	for i, card in ipairs(pg.cards) do
		if card.is_done then
			has_done = true
		end
		h += board_cards.estimate_card_weight(card, selected_id ~= nil and card.id_key == selected_id)
		if i > 1 then
			h += 6
		end
	end
	if has_done and #pg.cards > 1 then
		h += 8
	end
	return h
end

local function estimate_empty_targets_height(empty_count: number): number
	if empty_count <= 0 then
		return 0
	end
	local rows = math.ceil(empty_count / 4)
	return rows * 24 + 4
end

local function estimate_tag_group_weight(tg: board_model.ProjectedTagGroup, selected_id: string?): number
	if tg.collapsed then
		return 42
	end
	local h = 52
	local empty_count = 0
	for _, sg in ipairs(tg.subgroups) do
		if #sg.cards == 0 then
			empty_count += 1
		else
			h += 28
			for i, card in ipairs(sg.cards) do
				h += board_cards.estimate_card_weight(card, selected_id ~= nil and card.id_key == selected_id)
				if i > 1 then
					h += 6
				end
			end
		end
	end
	return h + estimate_empty_targets_height(empty_count)
end

local function estimate_date_bucket_weight(b: board_model.DateBucket, selected_id: string?): number
	if b.collapsed then
		return 42
	end
	if #b.subgroups == 0 then
		return 82
	end
	local h = 52
	local empty_count = 0
	for _, sg in ipairs(b.subgroups) do
		if #sg.cards == 0 then
			empty_count += 1
		else
			h += 28
			for i, c in ipairs(sg.cards) do
				h += board_cards.estimate_card_weight(c, selected_id ~= nil and c.id_key == selected_id)
				if i > 1 then
					h += 6
				end
			end
		end
	end
	return h + estimate_empty_targets_height(empty_count)
end

local function build_masonry_container(ui: any, grid_key: string, items: { MasonryItem }, cols: number): any
	local col_count = compute_masonry_col_count(cols, #items)
	local columns: { { any } } = {}
	local heights: { number } = {}
	for c = 1, col_count do
		columns[c] = {}
		heights[c] = 0
	end

	for _, item in ipairs(items) do
		local best_c = 1
		local best_h = heights[1]
		for c = 2, col_count do
			if heights[c] < best_h then
				best_h = heights[c]
				best_c = c
			end
		end
		table.insert(columns[best_c], item.node)
		heights[best_c] += item.weight + MASONRY_GAP_PX
	end

	local col_nodes: { any } = {}
	for c = 1, col_count do
		table.insert(
			col_nodes,
			ui.node("col", {
				key = "__mcol_" .. tostring(c) .. "__",
				role = "board.masonry-col",
			}, columns[c])
		)
	end

	return ui.node("row", {
		key = grid_key,
		role = "board.grid",
		transition = "layout",
	}, col_nodes)
end

-- ============================================================================
-- 2. 顶部工具栏
-- ============================================================================

local function build_toolbar(ui: any, proj: board_model.BoardProjection, ui_state: BoardUiState): any
	local view_def = board_model.get_view_def(ui_state.view)
	local view_btns: { any } = {}
	for _, def in ipairs(board_model.VIEW_DEFS) do
		table.insert(
			view_btns,
			ui.button(def.label, {
				key = "view-" .. def.id,
				size = "md",
				on = view_def.id == def.id,
				actions = { click = "set-view=" .. def.id },
			})
		)
	end
	local view_group = with_props(
		ui.row({
			ui.node("buttons", {
				key = "view-btns",
				variant = "joined",
				size = "md",
				label = "视图",
			}, view_btns),
		}),
		{ key = "view-group", role = "board.tb-group" }
	)

	local show_done_checked = (ui_state.show_done == true)
	local slice_group: any = nil
	if view_def.supports_slice then
		local eff_slice = board_model.normalize_slice_filter(ui_state.slice)
		slice_group = with_props(
			ui.row({
				ui.node("buttons", {
					key = "slice-btns",
					variant = "joined",
					size = "md",
					label = "范围",
				}, {
					ui.button("全部", {
						key = "slice-all",
						size = "md",
						on = eff_slice == "all",
						title = if show_done_checked then "显示全部任务（含已完成）" else "显示全部未完成任务",
						actions = { click = "set-slice=all" },
					}),
					ui.button("今天 (" .. tostring(proj.slice_counts.today) .. ")", {
						key = "slice-today",
						size = "md",
						on = eff_slice == "today",
						title = "显示今天/逾期及未排期任务",
						actions = { click = "set-slice=today" },
					}),
					ui.button("明天 (" .. tostring(proj.slice_counts.tomorrow) .. ")", {
						key = "slice-tomorrow",
						size = "md",
						on = eff_slice == "tomorrow",
						title = "显示截至明天（含今天/逾期）及未排期任务",
						actions = { click = "set-slice=tomorrow" },
					}),
					ui.button("7 天内 (" .. tostring(proj.slice_counts.week) .. ")", {
						key = "slice-week",
						size = "md",
						on = eff_slice == "week",
						title = "显示截至 7 天内（含今天/逾期）及未排期任务",
						actions = { click = "set-slice=week" },
					}),
				}),
			}),
			{ key = "slice-group", role = "board.tb-group" }
		)
	end

	local show_future_checked = (ui_state.hide_future_start == false)
	local show_future_toggle = ui.node("el", {
		key = "show-future-group",
		tag = "label",
		role = "board.tb-group board.tb-checkbox",
		title = "勾选后在当前视图与范围中显示未开始任务",
	}, {
		ui.node("el", {
			key = "toggle-future-start",
			tag = "input",
			type = "checkbox",
			name = "show_future_start",
			checked = show_future_checked,
		}),
		ui.text({
			ui.span(
				"未开始 (" .. tostring(proj.future_start_count) .. ")",
				if show_future_checked then nil else "muted"
			),
		}),
	})

	local show_done_toggle = ui.node("el", {
		key = "show-done-group",
		tag = "label",
		role = "board.tb-group board.tb-checkbox",
		title = "勾选后在当前视图与范围中显示已完成任务",
	}, {
		ui.node("el", {
			key = "toggle-show-done",
			tag = "input",
			type = "checkbox",
			name = "show_done",
			checked = show_done_checked,
		}),
		ui.text({ ui.span("已完成 (" .. tostring(proj.total_done) .. ")", if show_done_checked then nil else "muted") }),
	})

	local search_cursor = if type(ui_state.search_cursor) == "number"
		then math.max(0, math.min(text.utf16_len(ui_state.search), ui_state.search_cursor))
		else text.utf16_len(ui_state.search)
	local search_box = ui.node("input", {
		key = "search-input",
		text = ui_state.search,
		cursor = search_cursor,
		placeholder = "筛选",
		icon = "search",
		clear = true,
		role = "board.search",
		actions = { click = "focus-search" },
	})

	local ai_running = ui_state.ai_state ~= nil and ui_state.ai_state.phase == "running"
	local ai_ready = ui_state.ai_state ~= nil
		and (ui_state.ai_state.phase == "preview" or ui_state.ai_state.phase == "error")
		and ui_state.ai_state.plan ~= nil
		and ui_state.modal ~= "ai_prioritize"
	local ai_failed = ui_state.ai_state ~= nil
		and ui_state.ai_state.phase == "error"
		and ui_state.ai_state.plan == nil
		and ui_state.modal ~= "ai_prioritize"
	local ai_btn_label = if ai_running
		then "AI 分析中…"
		elseif ai_ready then "查看 AI 建议"
		elseif ai_failed then "查看 AI 失败"
		else "AI 排优先级"
	local ai_btn_icon = if ai_failed and not ai_running and not ai_ready then "warn" else "sparkle"

	local is_syncing = (ui_state.is_syncing == true)
	local right_actions: { any } = {
		search_box,
		ui.button("", {
			key = "btn-sync",
			icon = "refresh",
			busy = is_syncing,
			size = "md",
			variant = "quiet",
			title = "同步",
			actions = { click = "sync-project" },
		}),
		ui.button("", {
			key = "btn-config",
			icon = "settings",
			size = "md",
			variant = "quiet",
			title = "配置",
			actions = { click = "open-config-editor" },
		}),
		ui.button(ai_btn_label, {
			key = "btn-ai-prio",
			icon = ai_btn_icon,
			size = "md",
			variant = "quiet",
			title = "调用 AI 分析当前任务并生成优先级建议（预览确认后写回）",
			actions = { click = "open-ai-prioritize" },
		}),
		ui.button("新建任务", {
			key = "btn-add-task",
			icon = "plus",
			size = "md",
			variant = "primary",
			title = "在当前项目新建任务",
			actions = { click = "add-task" },
		}),
	}

	local top_row_items: { any } = {
		with_props(ui.text({ ui.span(ui_state.project_name, "title") }), { role = "board.tb-title" }),
		view_group,
	}
	if slice_group ~= nil then
		table.insert(top_row_items, slice_group)
	end
	table.insert(top_row_items, show_future_toggle)
	table.insert(top_row_items, show_done_toggle)
	table.insert(
		top_row_items,
		with_props(ui.row(right_actions), { key = "toolbar-right", role = "board.toolbar-right" })
	)
	local top_row = with_props(ui.row(top_row_items), { key = "toolbar-top", role = "board.toolbar-top" })

	local sub_items: { any } = {}
	if ui_state.wt_state == "Wt_Creating" or ui_state.wt_state == "Wt_Merging" then
		local wt_prog = if type(ui_state.wt_progress) == "string" and ui_state.wt_progress ~= ""
			then ui_state.wt_progress
			else nil
		local wt_label = if ui_state.wt_state == "Wt_Merging"
			then (if wt_prog then ("合并中: " .. wt_prog) else "合并 Worktree 中…")
			else (if wt_prog then ("创建中: " .. wt_prog) else "创建 Worktree 中…")
		table.insert(
			sub_items,
			with_props(ui.badge(wt_label, "info"), { key = "sub-wt-progress", role = "board.wt-progress" })
		)
	end
	if proj.unassigned_id_count > 0 then
		table.insert(
			sub_items,
			ui.button(
				if is_syncing
					then ("待分配 ID: " .. tostring(proj.unassigned_id_count) .. "（同步中…）")
					else ("待分配 ID: " .. tostring(proj.unassigned_id_count) .. "（点击同步）"),
				{
					key = "sub-sync-unassigned",
					icon = "refresh",
					size = "sm",
					variant = "quiet",
					tone = "warning",
					disabled = is_syncing,
					title = "立即同步并为未分配 ID 的任务生成 Task ID",
					actions = { click = "sync-project" },
				}
			)
		)
	end
	if ui_state.layout_corrupt then
		table.insert(sub_items, ui.badge("看板布局已重置并备份", "error"))
	end
	if
		not ui_state.missing_config
		and ui_state.scan_paths_error == nil
		and type(ui_state.inbox_path_error) == "string"
		and ui_state.inbox_path_error ~= ""
	then
		table.insert(sub_items, ui.badge("⚠ 缺少合法 sync.inbox_path（新建/定时任务已拦截）", "warning"))
	end
	if
		not ui_state.missing_config
		and ui_state.scan_paths_error == nil
		and type(ui_state.default_tag_conflict_warning) == "string"
		and ui_state.default_tag_conflict_warning ~= ""
	then
		table.insert(sub_items, ui.badge("⚠ sync.default_tag 与 agent.tag_sessions 冲突，请打开配置调整", "warning"))
	end
	if ui_state.ai_undo_state ~= nil and ui_state.ai_undo_state.count > 0 then
		local undo_st = ui_state.ai_undo_state
		table.insert(
			sub_items,
			ui.button(
				if undo_st.undoing
					then "⏳ 正在撤销 AI 调整…"
					else ("↩ 撤销上次 AI 调整 (" .. tostring(undo_st.count) .. ")"),
				{
					key = "btn-ai-undo",
					size = "sm",
					variant = "quiet",
					disabled = undo_st.undoing == true,
					title = "恢复上次 AI 批量应用前的优先级",
					actions = { click = "ai-undo-last" },
				}
			)
		)
	end
	local trimmed_search = text.trim(ui_state.search)
	if view_def.id == "date" and trimmed_search ~= "" and proj.matched_count == 0 and #proj.hard_deadlines > 0 then
		table.insert(
			sub_items,
			ui.text({
				ui.span("当前筛选「" .. trimmed_search .. "」无匹配任务（仅保留今天/逾期硬截止保护）", "muted"),
			})
		)
		table.insert(
			sub_items,
			ui.button("清空筛选", {
				key = "sub-clear-search",
				size = "sm",
				variant = "quiet",
				actions = { click = "clear-search" },
			})
		)
	end

	local toolbar_rows: { any } = { top_row }
	if #sub_items > 0 then
		table.insert(toolbar_rows, with_props(ui.row(sub_items), { key = "toolbar-sub", role = "board.toolbar-sub" }))
	end
	return with_props(ui.col(toolbar_rows), { key = "toolbar", role = "board.toolbar" })
end

-- ============================================================================
-- 3. 主区：优先级视图与日期视图
-- ============================================================================

local function build_priority_group_card(
	ui: any,
	pg: board_model.ProjectedPriorityGroup,
	selected_id: string?,
	targets: board_cards.DateTargets,
	starting_session_ids: { [string]: boolean }?
): any
	local is_none = (pg.id == "p0")
	local open_rows: { any } = {}
	local done_rows: { any } = {}
	for _, card in ipairs(pg.cards) do
		local is_starting = starting_session_ids ~= nil and starting_session_ids[card.id_key] == true
		if card.is_done then
			table.insert(
				done_rows,
				wrap_draggable_card(
					ui,
					card.id_key,
					"drag-priority",
					board_cards.build_card_row(ui, card, selected_id, targets, "grid", true)
				)
			)
		else
			table.insert(
				open_rows,
				wrap_draggable_card(
					ui,
					card.id_key,
					"drag-priority",
					board_cards.build_card_row(ui, card, selected_id, targets, "grid", true, nil, is_starting)
				)
			)
		end
	end
	if #open_rows == 0 and #done_rows == 0 then
		table.insert(
			open_rows,
			with_props(ui.text({ ui.span("暂无任务", "muted") }), { role = "board.cluster-empty" })
		)
	end

	local list_props: { [string]: any } = {
		key = "pl-" .. pg.id,
		role = "board.drop-list",
		drop = "drop-priority",
	}

	local card_body: { any } = {}
	if #open_rows > 0 or #done_rows == 0 then
		table.insert(card_body, ui.node("col", list_props, open_rows))
	end
	if #done_rows > 0 then
		table.insert(
			card_body,
			ui.node("col", {
				key = "pl-done-" .. pg.id,
				role = if #open_rows > 0 then "board.done-list" else "board.done-list board.done-list-only",
				drop = "drop-priority",
			}, done_rows)
		)
	end

	local plain_title = strip_leading_emoji_label(pg.title)
	local head_spans = { ui.span(plain_title, "strong") }
	local cluster_role = "board.cluster-card board.prio-" .. pg.id
	if is_none then
		cluster_role ..= " board.bucket-unassigned"
	end
	if pg.total_count == 0 then
		cluster_role ..= " board.cluster-empty-card"
	end
	return ui.card(head_spans, card_body, {
		key = "pg-" .. pg.id,
		motionKey = "pg-" .. pg.id,
		role = cluster_role,
		tone = nil,
		meta = tostring(pg.total_count),
		collapsible = true,
		collapsed = pg.collapsed,
		drop = "drop-priority",
	})
end

local function build_empty_search_panel(
	ui: any,
	panel_key: string,
	empty_key: string,
	title: string,
	detail: string,
	action_buttons: { any },
	icon: string?
): any
	-- 原生 empty 组件的说明行属性名为 text，操作按钮直接作为子节点进入 .sf-empty-acts。
	local btns: { any } = {}
	for _, btn in ipairs(action_buttons) do
		table.insert(btns, with_props(btn, { size = "md" }))
	end
	return with_props(
		ui.col({
			ui.node("empty", {
				key = empty_key,
				icon = icon or "search",
				title = title,
				text = detail,
			}, btns),
		}),
		{ key = panel_key, role = "board.empty-wrap" }
	)
end

local function build_priority_grid(
	ui: any,
	proj: board_model.BoardProjection,
	ui_state: BoardUiState,
	targets: board_cards.DateTargets
): any
	local trimmed_search = text.trim(ui_state.search)
	if trimmed_search ~= "" and proj.matched_count == 0 then
		local eff_slice = board_model.normalize_slice_filter(ui_state.slice)
		local detail = if eff_slice ~= "all" and proj.slice_counts.all > 0
			then "当前日期范围无匹配任务，可清空筛选或切换「全部」。"
			else "没有符合筛选条件的未完成任务，可清空筛选查看。"
		local actions: { any } = {
			ui.button("清空筛选", {
				key = "empty-clear-search",
				size = "sm",
				variant = "primary",
				actions = { click = "clear-search" },
			}),
		}
		if eff_slice ~= "all" and proj.slice_counts.all > 0 then
			table.insert(
				actions,
				ui.button("查看全部 (" .. tostring(proj.slice_counts.all) .. ")", {
					key = "empty-slice-all",
					size = "sm",
					actions = { click = "set-slice=all" },
				})
			)
		end
		return build_empty_search_panel(
			ui,
			"priority-search-empty-wrap",
			"priority-search-empty",
			"没有匹配「" .. trimmed_search .. "」的任务",
			detail,
			actions
		)
	end

	-- 严格遵循领域排序 1 < 2 < 3 < 无(3.5) < 4 < 5：无优先级位于 3 与 4 之间。
	local items: { MasonryItem } = {}
	for _, def in ipairs(board_model.PRIORITY_GROUPS) do
		local pg = proj.priority_groups_by_id[def.id]
		if pg then
			table.insert(items, {
				node = build_priority_group_card(ui, pg, ui_state.selected_id, targets, ui_state.starting_session_ids),
				weight = estimate_priority_group_weight(pg, ui_state.selected_id),
			})
		end
	end
	return build_masonry_container(ui, "grid", items, ui_state.cols)
end

local function build_tag_group_card(
	ui: any,
	tg: board_model.ProjectedTagGroup,
	selected_id: string?,
	targets: board_cards.DateTargets,
	starting_session_ids: { [string]: boolean }?
): any
	local sub_nodes: { any } = {}
	local empty_nodes: { any } = {}
	local motion_scope = "tg-" .. tg.node_token
	for _, sg in ipairs(tg.subgroups) do
		local open_rows: { any } = {}
		local done_rows: { any } = {}
		for _, card in ipairs(sg.cards) do
			local is_starting = starting_session_ids ~= nil and starting_session_ids[card.id_key] == true
			if card.is_done then
				table.insert(
					done_rows,
					wrap_draggable_card(
						ui,
						card.id_key,
						"drag-tag",
						board_cards.build_card_row(
							ui,
							card,
							selected_id,
							targets,
							motion_scope,
							true,
							"drop-tag-card",
							nil,
							tg.tag
						)
					)
				)
			else
				table.insert(
					open_rows,
					wrap_draggable_card(
						ui,
						card.id_key,
						"drag-tag",
						board_cards.build_card_row(
							ui,
							card,
							selected_id,
							targets,
							motion_scope,
							true,
							"drop-tag-card",
							is_starting,
							tg.tag
						)
					)
				)
			end
		end
		local is_empty_sg = (#open_rows == 0 and #done_rows == 0)
		local plain_sg = strip_leading_emoji_label(sg.label)
		local head_spans = if is_empty_sg
			then { ui.span(plain_sg, "muted") }
			else { ui.span(plain_sg, nil), ui.span("  " .. tostring(#sg.cards), "muted") }
		local head_node = with_props(ui.text(head_spans), {
			key = "tsgh-" .. tg.node_token .. "-" .. sg.priority_group_id,
			role = "board.date-section-head board.sg-" .. sg.priority_group_id,
		})
		local sg_children: { any } = { head_node }
		if #open_rows > 0 then
			table.insert(
				sg_children,
				ui.node("col", {
					key = "tl-" .. tg.node_token .. "-" .. sg.priority_group_id,
					role = "board.drop-list",
					drop = "drop-tag",
				}, open_rows)
			)
		end
		if #done_rows > 0 then
			table.insert(
				sg_children,
				ui.node("col", {
					key = "tl-done-" .. tg.node_token .. "-" .. sg.priority_group_id,
					role = if #open_rows > 0 then "board.done-list" else "board.done-list board.done-list-only",
					drop = "drop-tag",
				}, done_rows)
			)
		end
		local sg_node = ui.node("col", {
			key = "tsg-" .. tg.node_token .. "-" .. sg.priority_group_id,
			role = if is_empty_sg then "board.date-section board.date-section-empty" else "board.date-section",
			drop = "drop-tag",
		}, sg_children)
		if is_empty_sg then
			table.insert(empty_nodes, sg_node)
		else
			table.insert(sub_nodes, sg_node)
		end
	end
	if #empty_nodes > 0 then
		table.insert(
			sub_nodes,
			ui.node("row", {
				key = "empty-targets-" .. tg.node_token,
				role = "board.empty-targets",
				wrap = true,
			}, empty_nodes)
		)
	end

	local tag_role = if tg.is_untagged
		then "board.cluster-card board.tag-cluster board.bucket-unassigned"
		else "board.cluster-card board.tag-cluster"
	return ui.card(tg.title, sub_nodes, {
		key = "tg-" .. tg.node_token,
		motionKey = "tg-" .. tg.node_token,
		icon = if tg.is_untagged then "inbox" else "tag",
		role = tag_role,
		tone = nil,
		meta = tostring(tg.total_count),
		collapsible = true,
		collapsed = tg.collapsed,
		drop = "drop-tag",
	})
end

local function build_tag_grid(
	ui: any,
	proj: board_model.BoardProjection,
	ui_state: BoardUiState,
	targets: board_cards.DateTargets
): any
	local trimmed_search = text.trim(ui_state.search)
	if trimmed_search ~= "" and proj.matched_count == 0 then
		local eff_slice = board_model.normalize_slice_filter(ui_state.slice)
		local detail = if eff_slice ~= "all" and proj.slice_counts.all > 0
			then "当前日期范围无匹配任务，可清空筛选或切换「全部」。"
			else "没有符合筛选条件的未完成任务，可清空筛选查看。"
		local actions: { any } = {
			ui.button("清空筛选", {
				key = "empty-clear-search",
				size = "sm",
				variant = "primary",
				actions = { click = "clear-search" },
			}),
		}
		if eff_slice ~= "all" and proj.slice_counts.all > 0 then
			table.insert(
				actions,
				ui.button("查看全部 (" .. tostring(proj.slice_counts.all) .. ")", {
					key = "empty-slice-all",
					size = "sm",
					actions = { click = "set-slice=all" },
				})
			)
		end
		return build_empty_search_panel(
			ui,
			"tag-search-empty-wrap",
			"tag-search-empty",
			"没有匹配「" .. trimmed_search .. "」的任务",
			detail,
			actions
		)
	end

	local items: { MasonryItem } = {}
	for _, tg in ipairs(proj.tag_groups) do
		table.insert(items, {
			node = build_tag_group_card(ui, tg, ui_state.selected_id, targets, ui_state.starting_session_ids),
			weight = estimate_tag_group_weight(tg, ui_state.selected_id),
		})
	end
	return build_masonry_container(ui, "tag-grid", items, ui_state.cols)
end

local function build_date_view(
	ui: any,
	proj: board_model.BoardProjection,
	ui_state: BoardUiState,
	targets: board_cards.DateTargets
): any
	local trimmed_search = text.trim(ui_state.search)
	local has_any_bucket_cards = false
	for _, b in ipairs(proj.date_buckets) do
		if b.total > 0 then
			has_any_bucket_cards = true
			break
		end
	end

	if #proj.date_buckets == 0 or (proj.matched_count == 0 and not has_any_bucket_cards) then
		if trimmed_search ~= "" then
			return build_empty_search_panel(
				ui,
				"date-empty-wrap",
				"date-empty",
				"没有匹配「" .. trimmed_search .. "」的任务",
				"日期视图下无匹配任务，可清空筛选查看全部。",
				{
					ui.button("清空筛选", {
						key = "empty-clear-search",
						size = "sm",
						variant = "primary",
						actions = { click = "clear-search" },
					}),
				}
			)
		end
		local is_syncing = (ui_state.is_syncing == true)
		return build_empty_search_panel(
			ui,
			"date-empty-wrap",
			"date-empty",
			"当前没有未完成任务",
			"点击下方或右上角「新建任务」创建任务，或点击「同步任务」从 Markdown 源文档同步。",
			{
				ui.button("新建任务", {
					key = "empty-add-task",
					icon = "plus",
					size = "sm",
					variant = "primary",
					actions = { click = "add-task" },
				}),
				ui.button(if is_syncing then "同步中…" else "同步任务", {
					key = "empty-sync-project",
					icon = "refresh",
					size = "sm",
					disabled = is_syncing,
					actions = { click = "sync-project" },
				}),
			},
			"check"
		)
	end

	local bucket_items: { MasonryItem } = {}
	for _, b in ipairs(proj.date_buckets) do
		local sub_nodes: { any } = {}
		local empty_nodes: { any } = {}
		if #b.subgroups == 0 then
			local empty_label = if b.key == "1_hard_due" then "今天无硬截止" else "暂无任务"
			table.insert(
				sub_nodes,
				with_props(
					ui.text({ ui.span(empty_label, "muted") }),
					{ key = "bucket-empty-" .. b.key, role = "board.date-bucket-empty" }
				)
			)
		else
			for _, sg in ipairs(b.subgroups) do
				local open_rows: { any } = {}
				local done_rows: { any } = {}
				for _, c in ipairs(sg.cards) do
					if c.is_done then
						table.insert(
							done_rows,
							wrap_draggable_card(
								ui,
								c.id_key,
								"drag-date-priority",
								board_cards.build_card_row(
									ui,
									c,
									ui_state.selected_id,
									targets,
									"mx-" .. b.key,
									true,
									"drop-date-card"
								)
							)
						)
					else
						local is_starting = ui_state.starting_session_ids ~= nil
							and ui_state.starting_session_ids[c.id_key] == true
						table.insert(
							open_rows,
							wrap_draggable_card(
								ui,
								c.id_key,
								"drag-date-priority",
								board_cards.build_card_row(
									ui,
									c,
									ui_state.selected_id,
									targets,
									"mx-" .. b.key,
									true,
									"drop-date-card",
									is_starting
								)
							)
						)
					end
				end
				local is_empty_sg = (#open_rows == 0 and #done_rows == 0)
				local plain_sg = strip_leading_emoji_label(sg.label)
				local head_spans = if is_empty_sg
					then { ui.span(plain_sg, "muted") }
					else { ui.span(plain_sg, nil), ui.span("  " .. tostring(#sg.cards), "muted") }
				local head_node = with_props(ui.text(head_spans), {
					key = "sgh-" .. b.key .. "-" .. sg.priority_group_id,
					role = "board.date-section-head board.sg-" .. sg.priority_group_id,
				})
				local sg_children: { any } = { head_node }
				if #open_rows > 0 then
					local list_props: { [string]: any } = {
						key = "dl-" .. b.key .. "-" .. sg.priority_group_id,
						role = "board.drop-list",
						drop = "drop-date-priority",
					}
					table.insert(sg_children, ui.node("col", list_props, open_rows))
				end
				if #done_rows > 0 then
					table.insert(
						sg_children,
						ui.node("col", {
							key = "dl-done-" .. b.key .. "-" .. sg.priority_group_id,
							role = if #open_rows > 0 then "board.done-list" else "board.done-list board.done-list-only",
							drop = "drop-date-priority",
						}, done_rows)
					)
				end
				-- 使用 col 而非 section，避免 Tern section 默认左侧缩进与竖线挤压卡片宽度导致操作按钮换行。
				local sg_node = ui.node("col", {
					key = "sg-" .. b.key .. "-" .. sg.priority_group_id,
					role = if is_empty_sg then "board.date-section board.date-section-empty" else "board.date-section",
					drop = "drop-date-priority",
				}, sg_children)
				if is_empty_sg then
					table.insert(empty_nodes, sg_node)
				else
					table.insert(sub_nodes, sg_node)
				end
			end
		end
		if #empty_nodes > 0 then
			table.insert(
				sub_nodes,
				ui.node("row", {
					key = "empty-targets-" .. b.key,
					role = "board.empty-targets",
					wrap = true,
				}, empty_nodes)
			)
		end
		local bucket_meta = if b.key == "1_hard_due" and b.total > 3
			then (tostring(b.total) .. " · 超健康线 3 条")
			else tostring(b.total)
		local is_unplanned = (b.key == "6_unplanned")
		local date_role = "board.cluster-card board.date-" .. b.key
		if is_unplanned then
			date_role ..= " board.bucket-unassigned"
		end
		if b.total == 0 then
			date_role ..= " board.cluster-empty-card"
		end
		table.insert(bucket_items, {
			node = ui.card(strip_leading_emoji_label(b.label), sub_nodes, {
				key = "bucket-" .. b.key,
				motionKey = "bucket-" .. b.key,
				role = date_role,
				tone = b.tone,
				meta = bucket_meta,
				collapsible = true,
				collapsed = b.collapsed,
			}),
			weight = estimate_date_bucket_weight(b, ui_state.selected_id),
		})
	end

	return build_masonry_container(ui, "date-grid", bucket_items, ui_state.cols)
end

-- ============================================================================
-- 4. AI 排优先级与自定义日期弹窗
-- ============================================================================

local function build_ai_config_phase(ui: any, ai_state: AiUiState): (string, { any }, { any })
	local body_nodes: { any } = {
		with_props(
			ui.row({
				with_props(ui.text({ ui.span("评估范围", "muted") }), { role = "board.tb-label" }),
				ui.node("buttons", {
					key = "ai-scope-btns",
					variant = "joined",
					size = "md",
					label = "评估范围",
				}, {
					ui.button("仅 0 - 无 (" .. tostring(ai_state.unassigned_count) .. ")", {
						key = "ai-scope-unassigned",
						size = "md",
						on = ai_state.scope == "unassigned",
						actions = { click = "ai-set-scope=unassigned" },
					}),
					ui.button("当前范围全部 (" .. tostring(ai_state.current_count) .. ")", {
						key = "ai-scope-current",
						size = "md",
						on = ai_state.scope == "current",
						actions = { click = "ai-set-scope=current" },
					}),
				}),
			}),
			{ key = "ai-scope-row", role = "board.tb-group" }
		),
		ui.node("input", {
			key = "ai-guidance-input",
			text = ai_state.guidance,
			cursor = if type(ai_state.guidance_cursor) == "number"
				then math.max(0, math.min(text.utf16_len(ai_state.guidance), ai_state.guidance_cursor))
				else text.utf16_len(ai_state.guidance),
			placeholder = "可选：补充优先级侧重，如「优先提高阻断发布的 Bug，其次客户需求」…",
			actions = { click = "ai-focus-guidance" },
		}),
	}

	if ai_state.truncated_count > 0 then
		table.insert(
			body_nodes,
			ui.badge(
				"任务数超过单次上限 " .. tostring(board_ai.MAX_CANDIDATES) .. "，本次将优先分析前 "
					.. tostring(ai_state.candidate_count) .. " 条",
				"warning"
			)
		)
	end
	table.insert(
		body_nodes,
		ui.node("row", { key = "ai-config-hint", role = "board.ai-hint" }, {
			ui.node("icon", { name = "info", tone = "muted", role = "board.ai-hint-icon" }),
			ui.text({
				ui.span("AI 会先给出优先级建议，确认勾选后才写回 Markdown。", "muted"),
			}),
		})
	)
	if ai_state.candidate_count == 0 then
		table.insert(
			body_nodes,
			ui.badge("当前所选范围内没有待评估的未完成任务，请切换范围。", "warning")
		)
	end

	local foot_btns: { any } = {
		ui.button("取消", {
			key = "ai-close",
			size = "md",
			variant = "default",
			actions = { click = "close-modal" },
		}),
		ui.button("开始分析 (" .. tostring(ai_state.candidate_count) .. " 条)", {
			key = "ai-start",
			icon = "sparkle",
			size = "md",
			variant = "primary",
			disabled = ai_state.candidate_count == 0,
			actions = { click = "ai-start" },
		}),
	}
	return "AI 排优先级", body_nodes, foot_btns
end

local function build_ai_running_phase(ui: any, ai_state: AiUiState): (string, { any }, { any })
	local body_nodes: { any } = {
		ui.text({
			ui.span("正在调用 omp 分析 " .. tostring(ai_state.candidate_count) .. " 条任务，通常需要 10~30 秒…", "strong"),
		}),
		ui.text({
			ui.span("可按 Esc 或点「后台等待」先操作看板，完成后工具栏按钮会提示查看结果。", "muted"),
		}),
	}
	local foot_btns: { any } = {
		ui.button("取消分析", {
			key = "ai-cancel",
			size = "md",
			variant = "default",
			actions = { click = "ai-cancel" },
		}),
		ui.button("后台等待", {
			key = "ai-hide",
			size = "md",
			variant = "primary",
			actions = { click = "ai-hide" },
		}),
	}
	return "AI 正在排优先级", body_nodes, foot_btns
end

local function build_ai_error_phase(ui: any, ai_state: AiUiState): (string, { any }, { any })
	local body_nodes: { any } = {
		ui.badge("执行出错", "error"),
		ui.text({ ui.span(ai_state.error or "未知错误") }),
	}
	if ai_state.plan ~= nil then
		local foot_btns: { any } = {
			ui.button("关闭", {
				key = "ai-close",
				size = "sm",
				variant = "quiet",
				actions = { click = "close-modal" },
			}),
			ui.button("返回预览", {
				key = "ai-back-preview",
				size = "sm",
				actions = { click = "ai-back-preview" },
			}),
			ui.button("重试应用", {
				key = "ai-retry",
				size = "sm",
				variant = "primary",
				actions = { click = "ai-apply" },
			}),
		}
		return "AI 优先级应用失败", body_nodes, foot_btns
	end

	local foot_btns: { any } = {
		ui.button("关闭", {
			key = "ai-close",
			size = "sm",
			variant = "quiet",
			actions = { click = "close-modal" },
		}),
		ui.button("修改设置", {
			key = "ai-back",
			size = "sm",
			actions = { click = "ai-back-config" },
		}),
		ui.button("重试", {
			key = "ai-retry",
			size = "sm",
			variant = "primary",
			actions = { click = "ai-start" },
		}),
	}
	return "AI 排优先级失败", body_nodes, foot_btns
end

local function build_ai_proposal_row(ui: any, it: board_ai.AiProposalItem): any
	local cur_lbl, cur_tone = board_ai.priority_short_badge(it.current_priority)
	local next_lbl, next_tone = board_ai.priority_short_badge(it.proposed_priority)
	local top_children: { any } = {
		ui.button(if it.selected then "✓" else " ", {
			key = "ai-chk-" .. it.id_key,
			size = "sm",
			on = it.selected,
			variant = "default",
			actions = { click = "ai-toggle-item=" .. it.id_key },
		}),
		ui.text({
			ui.span("#" .. tostring(it.rank) .. " ", "mono muted"),
			ui.span(it.id .. " ", "mono strong"),
			ui.span(it.clean_title, if it.selected then "strong" else "muted"),
		}),
	}

	local badge_row_items: { any } = {}
	if it.changed then
		table.insert(badge_row_items, ui.badge(cur_lbl, cur_tone))
		table.insert(badge_row_items, ui.text({ ui.span("→", "muted") }))
		table.insert(badge_row_items, ui.badge(next_lbl, next_tone))
	else
		table.insert(badge_row_items, ui.badge("保持 " .. next_lbl, "muted"))
	end
	if it.reason ~= "" then
		table.insert(badge_row_items, ui.text({ ui.span(it.reason, "muted") }))
	end

	return with_props(
		ui.col({
			with_props(ui.row(top_children), { role = "board.ai-row-top" }),
			with_props(ui.row(badge_row_items), { role = "board.ai-row-meta" }),
		}),
		{
			key = "ai-item-" .. it.id_key,
			role = if it.selected then "board.ai-row" else "board.ai-row board.ai-row-dim",
		}
	)
end

local function build_ai_preview_phase(ui: any, plan: board_ai.AiPrioritizePlan): (string, { any }, { any })
	local selected_total = 0
	local selected_md_changes = 0
	for _, it in ipairs(plan.items) do
		if it.selected then
			selected_total += 1
			if it.changed then
				selected_md_changes += 1
			end
		end
	end

	local body_nodes: { any } = {}
	if plan.summary and plan.summary ~= "" then
		table.insert(
			body_nodes,
			with_props(
				ui.col({ ui.text({ ui.span("排期思路：", "strong accent"), ui.span(plan.summary) }) }),
				{ key = "ai-summary", role = "board.ai-summary" }
			)
		)
	end

	table.insert(
		body_nodes,
		with_props(
			ui.row({
				ui.text({
					ui.span(
						string.format("共 %d 条 · 变更 %d 条 · 已选 %d 条", plan.total_count, plan.changed_count, selected_total),
						"muted"
					),
				}),
				ui.button("仅选变更", {
					key = "ai-sel-changed",
					size = "sm",
					variant = "quiet",
					actions = { click = "ai-select-changed" },
				}),
				ui.button("全选", {
					key = "ai-sel-all",
					size = "sm",
					variant = "quiet",
					actions = { click = "ai-select-all" },
				}),
				ui.button("全不选", {
					key = "ai-sel-none",
					size = "sm",
					variant = "quiet",
					actions = { click = "ai-select-none" },
				}),
				ui.button("重新分析", {
					key = "ai-reconfig",
					size = "sm",
					variant = "quiet",
					actions = { click = "ai-back-config" },
				}),
			}),
			{ key = "ai-preview-bar", role = "board.ai-preview-bar" }
		)
	)

	local item_rows: { any } = {}
	for _, it in ipairs(plan.items) do
		table.insert(item_rows, build_ai_proposal_row(ui, it))
	end
	table.insert(body_nodes, with_props(ui.col(item_rows), { key = "ai-list", role = "board.ai-list" }))

	local apply_label = if selected_md_changes > 0
		then ("应用所选 (" .. tostring(selected_md_changes) .. " 条改优先级)")
		else "应用所选 (0)"

	local foot_btns: { any } = {
		ui.button("取消", {
			key = "ai-close",
			size = "md",
			variant = "default",
			actions = { click = "close-modal" },
		}),
		ui.button(apply_label, {
			key = "ai-apply",
			size = "md",
			variant = "primary",
			disabled = selected_md_changes == 0,
			actions = { click = "ai-apply" },
		}),
	}
	return "AI 排优先级", body_nodes, foot_btns
end

local function build_ai_prioritize_modal(ui: any, ai_state: AiUiState): any
	local head_title = "AI 排优先级"
	local body_nodes: { any } = {}
	local foot_btns: { any } = {}

	if ai_state.phase == "config" then
		head_title, body_nodes, foot_btns = build_ai_config_phase(ui, ai_state)
	elseif ai_state.phase == "running" then
		head_title, body_nodes, foot_btns = build_ai_running_phase(ui, ai_state)
	elseif ai_state.phase == "error" then
		head_title, body_nodes, foot_btns = build_ai_error_phase(ui, ai_state)
	elseif ai_state.phase == "preview" and ai_state.plan ~= nil then
		head_title, body_nodes, foot_btns = build_ai_preview_phase(ui, ai_state.plan)
	end

	local foot = with_props(ui.row(foot_btns), { key = "modal-ai-foot", role = "board.ai-foot board.modal-foot" })
	table.insert(body_nodes, 1, foot)

	local overlay_props: { [string]: any } = {
		key = "modal-ai-prioritize",
		role = "board.modal-ai-prioritize",
		anchor = "center",
		size = "md",
		modal = true,
		head = head_title,
		foot = "layer.modal-ai-prioritize.modal-ai-foot",
	}
	-- 仅在初始配置阶段允许点击遮罩关闭；分析中/写回中/预览/报错阶段禁止误触遮罩导致弹窗突然消失
	if ai_state.phase == "config" then
		overlay_props.actions = { outside = "close-modal" }
	end

	return ui.node("overlay", overlay_props, body_nodes)
end

local function build_custom_date_modal(ui: any, today: string, cd_state: CustomDateUiState): any
	local is_due = (cd_state.kind == "due")
	local head_title = (if is_due then "自定义截止日期" else "自定义计划日期") .. " · " .. cd_state.card_id_label

	local trimmed_input = text.trim(cd_state.input_text)
	local cal_val: string? = if text.is_valid_date_yyyy_mm_dd(trimmed_input)
		then trimmed_input
		elseif cd_state.current_value and text.is_valid_date_yyyy_mm_dd(cd_state.current_value) then cd_state.current_value
		else nil

	local foot = with_props(
		ui.row({
			ui.button("取消", {
				key = "custom-date-cancel",
				size = "md",
				variant = "default",
				actions = { click = "close-modal" },
			}),
			ui.button("确定", {
				key = "custom-date-confirm",
				size = "md",
				variant = "primary",
				actions = { click = "custom-date-confirm" },
			}),
		}),
		{ key = "modal-custom-date-foot", role = "board.modal-foot" }
	)

	local body_nodes: { any } = {
		foot,
		ui.text({ ui.span(cd_state.card_title, "muted") }),
		ui.node("calendar", {
			key = "custom-date-cal",
			value = cal_val,
			today = today,
			weekStart = "mon",
		}),
		ui.node("input", {
			key = "custom-date-input",
			text = cd_state.input_text,
			cursor = if type(cd_state.input_cursor) == "number"
				then math.max(0, math.min(text.utf16_len(cd_state.input_text), cd_state.input_cursor))
				else text.utf16_len(cd_state.input_text),
			placeholder = "YYYY-MM-DD（点日历或回车确认）",
			actions = { click = "custom-date-focus-input" },
		}),
	}
	if cd_state.error and cd_state.error ~= "" then
		table.insert(body_nodes, ui.badge(cd_state.error, "error"))
	end

	return ui.node("overlay", {
		key = "modal-custom-date",
		anchor = "center",
		size = "sm",
		modal = true,
		head = head_title,
		foot = "layer.modal-custom-date.modal-custom-date-foot",
		actions = { outside = "close-modal" },
	}, body_nodes)
end

local function build_merge_confirm_modal(ui: any, mc: MergeConfirmUiState): any
	local is_blocked = (mc.callout_blocked == true)
	local move_options = mc.move_options or {}
	local has_move = (#move_options > 0)
	local foot_btns: { any } = {
		ui.button("取消", {
			key = "merge-cancel",
			size = "sm",
			variant = "quiet",
			actions = { click = "close-modal" },
		}),
	}

	for idx, opt in ipairs(move_options) do
		table.insert(
			foot_btns,
			ui.button(opt.label, {
				key = "drop-move-" .. opt.id,
				size = "sm",
				variant = if idx == 1 then "primary" else nil,
				actions = { click = "drop-choice-move=" .. opt.id },
			})
		)
	end

	table.insert(
		foot_btns,
		ui.button("合并到 " .. mc.target_id, {
			key = "merge-confirm",
			size = "sm",
			variant = if has_move then nil else "primary",
			disabled = is_blocked,
			actions = if is_blocked then nil else { click = "merge-confirm" },
		})
	)

	local foot = with_props(ui.row(foot_btns), { key = "modal-merge-foot" })
	local body_nodes: { any } = {
		foot,
		ui.text({
			ui.span("源任务：", "muted"),
			ui.span(mc.source_id .. " ", "mono strong"),
			ui.span(mc.source_title),
		}),
		ui.text({
			ui.span("目标任务：", "muted"),
			ui.span(mc.target_id .. " ", "mono strong accent"),
			ui.span(mc.target_title),
		}),
	}
	if has_move then
		for idx, opt in ipairs(move_options) do
			table.insert(
				body_nodes,
				with_props(
					ui.text({ ui.span("· " .. opt.detail, "muted") }),
					{ key = "drop-move-detail-" .. tostring(idx) }
				)
			)
		end
	end
	if is_blocked then
		table.insert(
			body_nodes,
			with_props(
				ui.text({ ui.span("⚠ 引用/Callout 任务不支持缩进正文，无法作为合并目标。", "strong error") }),
				{ key = "merge-callout-error", tone = "error" }
			)
		)
	else
		for idx, item in ipairs(mc.summary_items) do
			table.insert(
				body_nodes,
				with_props(
					ui.text({ ui.span("· " .. item, "muted") }),
					{ key = "merge-summary-" .. tostring(idx) }
				)
			)
		end
		table.insert(
			body_nodes,
			with_props(
				ui.text({ ui.span("合并后将删除原任务 " .. mc.source_id .. "。", "muted") }),
				{ key = "merge-delete-hint" }
			)
		)
	end

	local head_title = if has_move
		then ("选择拖放操作 · " .. mc.source_id .. " → " .. mc.target_id)
		else ("合并任务 · " .. mc.source_id .. " → " .. mc.target_id)

	return ui.node("overlay", {
		key = "modal-merge-confirm",
		anchor = "center",
		size = "sm",
		modal = true,
		head = head_title,
		foot = "layer.modal-merge-confirm.modal-merge-foot",
		actions = { outside = "close-modal" },
	}, body_nodes)
end


local EDITOR_PRIORITY_SPECS = {
	{ key = "1", label = "最高" },
	{ key = "2", label = "高" },
	{ key = "3", label = "中" },
	{ key = "clear", label = "无" },
	{ key = "4", label = "低" },
	{ key = "5", label = "最低" },
}

local function build_editor_field_group(ui: any, key: string, label: string, children: { any }, extra_role: string?): any
	local nodes: { any } = {
		with_props(ui.text({ ui.span(label, "muted") }), { key = key .. "-label", role = "board.ed-label" }),
	}
	for _, n in ipairs(children) do
		table.insert(nodes, n)
	end
	local role = if extra_role ~= nil then ("board.ed-group " .. extra_role) else "board.ed-group"
	return ui.node("col", { key = key, role = role }, nodes)
end

local function build_editor_date_field(
	ui: any,
	kind: "due" | "sched" | "start",
	today: string,
	val: string?,
	is_open: boolean,
	month: string?
): any
	local key_prefix = if kind == "due"
		then "editor-due"
		elseif kind == "sched" then "editor-scheduled"
		else "editor-start"
	local act_prefix = if kind == "due"
		then "editor-due-"
		elseif kind == "sched" then "editor-sched-"
		else "editor-start-"
	local placeholder = if kind == "due"
		then "选择截止日期"
		elseif kind == "sched" then "选择计划日期"
		else "选择开始日期"
	local field_label = if kind == "due"
		then "截止日期"
		elseif kind == "sched" then "计划日期"
		else "开始日期"
	local has_val = type(val) == "string" and val ~= ""
	local date_props: { [string]: any } = {
		key = key_prefix .. "-date",
		open = is_open,
		today = today,
		weekStart = "mon",
		placeholder = placeholder,
		role = "board.ed-date",
	}
	if has_val and text.is_valid_date_yyyy_mm_dd(val :: string) then
		date_props.value = val
	end
	if type(month) == "string" and month ~= "" then
		date_props.month = month
	end

	local row_items: { any } = {
		ui.node("date", date_props),
		ui.node("buttons", { key = key_prefix .. "-presets", variant = "joined", size = "sm" }, {
			ui.button("今天", { key = key_prefix .. "-0", size = "sm", actions = { click = act_prefix .. "offset=0" } }),
			ui.button("明天", { key = key_prefix .. "-1", size = "sm", actions = { click = act_prefix .. "offset=1" } }),
			ui.button("+7d", { key = key_prefix .. "-7", size = "sm", actions = { click = act_prefix .. "offset=7" } }),
		}),
	}
	if has_val then
		table.insert(
			row_items,
			ui.button("清空", {
				key = key_prefix .. "-clear",
				size = "sm",
				variant = "quiet",
				actions = { click = act_prefix .. "clear" },
			})
		)
	end

	local extra_role = if kind == "start"
		then "board.ed-inline-group board.ed-section-start"
		else "board.ed-inline-group"
	return build_editor_field_group(
		ui,
		key_prefix .. "-field",
		field_label,
		{ with_props(ui.row(row_items), { key = key_prefix .. "-row", role = "board.ed-date-row" }) },
		extra_role
	)
end

local function build_task_editor_overlay(
	ui: any,
	today: string,
	ed: TaskEditorUiState,
	cols: number
): any
	local is_narrow = (type(cols) == "number" and cols > 0 and cols < 80)

	local close_x = ui.button("", {
		key = "editor-close-x",
		icon = "x",
		size = "sm",
		variant = "quiet",
		title = "关闭编辑层 (Esc)",
		actions = { click = "close-modal" },
	})

	-- 底栏：正常态为「删除任务 + 保存状态 + 关闭」，点击删除后原地切换为行内确认条（不叠第二层 overlay）
	local foot_rows: { any } = {}
	if ed.delete_confirm == true then
		table.insert(
			foot_rows,
			with_props(
				ui.row({
					ui.button(if ed.deleting then "删除中…" else "永久删除", {
						key = "editor-delete-confirm",
						icon = "trash",
						size = "sm",
						variant = "danger",
						disabled = ed.deleting == true,
						actions = { click = "editor-delete-confirm" },
					}),
					with_props(
						ui.text({ ui.span("永久删除 " .. ed.card_id .. "？", "strong error") }),
						{ key = "editor-delete-prompt", role = "board.ed-foot-grow" }
					),
					ui.button("取消", {
						key = "editor-delete-cancel",
						size = "sm",
						variant = "quiet",
						disabled = ed.deleting == true,
						actions = { click = "editor-delete-cancel" },
					}),
				}),
				{ key = "editor-foot-row", role = "board.ed-foot" }
			)
		)
	else
		local status_text: string? = nil
		local status_style = "muted"
		if ed.save_status == "saving" then
			status_text = "保存中…"
		elseif ed.save_status == "error" then
			status_text = "保存失败"
			status_style = "strong error"
		elseif ed.title_dirty or ed.notes_dirty then
			status_text = "待保存…"
		elseif ed.save_status == "saved" then
			status_text = "已保存"
		end
		local foot_items: { any } = {
			ui.button("删除任务", {
				key = "editor-delete-btn",
				icon = "trash",
				size = "sm",
				variant = "danger",
				role = "board.ed-foot-danger",
				actions = { click = "editor-delete-request" },
			}),
		}
		if status_text ~= nil then
			table.insert(
				foot_items,
				with_props(ui.text({ ui.span(status_text, status_style) }), {
					key = "editor-save-status",
					role = "board.ed-save-status",
				})
			)
		end
		table.insert(
			foot_items,
			ui.button("关闭", {
				key = "editor-close-btn",
				size = "sm",
				variant = "quiet",
				keys = { "esc" },
				actions = { click = "close-modal" },
			})
		)
		table.insert(foot_rows, with_props(ui.row(foot_items), { key = "editor-foot-row", role = "board.ed-foot" }))
	end
	if ed.save_status == "error" and type(ed.save_error) == "string" and text.trim(ed.save_error) ~= "" then
		local err_row: { any } = {
			with_props(
				ui.text({ ui.span("⚠ " .. ed.save_error, "strong error") }),
				{ key = "editor-save-error", role = "board.ed-save-error", tone = "error" }
			),
		}
		if ed.title_dirty or ed.notes_dirty then
			table.insert(
				err_row,
				ui.button("重试", {
					key = "editor-retry-save",
					size = "sm",
					actions = { click = "editor-retry-save" },
				})
			)
		end
		table.insert(foot_rows, with_props(ui.row(err_row), { key = "editor-save-error-row", role = "board.ed-error-row" }))
	end
	local foot = with_props(ui.col(foot_rows), { key = "modal-editor-foot" })

	-- 1. 标题
	local title_cursor = if type(ed.title_cursor) == "number"
		then math.max(0, math.min(text.utf16_len(ed.title), ed.title_cursor))
		else text.utf16_len(ed.title)
	local title_nodes: { any } = {
		ui.node("editor", {
			key = "editor-title-input",
			text = ed.title,
			cursor = title_cursor,
			maxLines = 5,
			placeholder = "任务标题",
			aria = "任务标题",
			role = "board.ed-input",
		}),
	}
	if ed.title_error and ed.title_error ~= "" then
		table.insert(
			title_nodes,
			with_props(ui.text({ ui.span("⚠ " .. ed.title_error, "strong error") }), { key = "editor-title-error", tone = "error" })
		)
	end

	-- 2. 泳道（前 4 颗活跃泳道紧贴切换，右侧空开一格放独立 `✓ Done` 走完整完成收口管线，与卡片展开泳道行同构）
	local active_lane_btns: { any } = {}
	for _, lane_name in ipairs({ "Backlog", "Ready", "Doing", "Review" }) do
		table.insert(
			active_lane_btns,
			ui.button(lane_name, {
				key = "editor-lane-" .. lane_name,
				size = "sm",
				on = (ed.lane == lane_name),
				title = if ed.is_done then ("重开任务并移至 " .. lane_name) else ("切换泳道至 " .. lane_name),
				actions = { click = "editor-set-lane=" .. lane_name },
			})
		)
	end
	local done_btn_props: { [string]: any } = {
		key = "editor-lane-Done",
		icon = "check",
		size = "sm",
		role = "board.ed-done-btn",
		on = ed.is_done,
		title = if ed.is_done
			then "当前已完成（点击左侧活跃泳道可重开）"
			else "完成任务（自动合并 Worktree / 关窗格 / 执行 🔁 与 🏁）",
	}
	if not ed.is_done then
		done_btn_props.actions = { click = "editor-complete-task" }
	end
	local lane_nodes: { any } = {
		with_props(
			ui.row({
				ui.node("buttons", { key = "editor-lane-group", variant = "joined", size = "sm" }, active_lane_btns),
				ui.button("Done", done_btn_props),
			}),
			{ key = "editor-lane-row", role = "board.ed-lane-row" }
		),
	}

	-- 3. 优先级
	local prio_btns: { any } = {}
	for _, ps in ipairs(EDITOR_PRIORITY_SPECS) do
		local is_on = if ps.key == "clear"
			then (ed.priority == nil or ed.priority == "")
			else (ed.priority == ps.key)
		table.insert(
			prio_btns,
			ui.button(ps.label, {
				key = "editor-priority-" .. ps.key,
				size = "sm",
				on = is_on,
				actions = { click = "editor-set-priority=" .. ps.key },
			})
		)
	end

	-- 4. 标签
	local selected_tags: { [string]: boolean } = {}
	for _, tg in ipairs(ed.tags) do
		local clean = text.clean_tag_name(tg)
		if clean then
			selected_tags[clean:lower()] = true
		end
	end
	local tag_nodes: { any } = {}
	if #ed.available_tags > 0 then
		local chip_btns: { any } = {}
		for _, tg in ipairs(ed.available_tags) do
			local clean = text.clean_tag_name(tg)
			local is_on = if clean then selected_tags[clean:lower()] == true else false
			table.insert(
				chip_btns,
				ui.button("#" .. tg, {
					key = "editor-tag-" .. tg,
					size = "sm",
					on = is_on,
					actions = { click = "editor-toggle-tag=" .. tg },
				})
			)
		end
		table.insert(tag_nodes, with_props(ui.row(chip_btns), { key = "editor-tag-chips", role = "board.ed-wrap-row board.ed-tag-chips" }))
	end
	local tag_text = ed.tag_input or ""
	local tag_cursor = if type(ed.tag_input_cursor) == "number"
		then math.max(0, math.min(text.utf16_len(tag_text), ed.tag_input_cursor))
		else text.utf16_len(tag_text)
	table.insert(
		tag_nodes,
		with_props(
			ui.row({
				ui.node("input", {
					key = "editor-tag-input",
					text = tag_text,
					cursor = tag_cursor,
					placeholder = "添加标签并回车…",
					role = "board.ed-input-flex",
				}),
				ui.button("添加", {
					key = "editor-add-tag-btn",
					size = "sm",
					actions = { click = "editor-add-tag" },
				}),
			}),
			{ key = "editor-tag-add-row", role = "board.ed-input-row" }
		)
	)
	if ed.tag_error and ed.tag_error ~= "" then
		table.insert(
			tag_nodes,
			with_props(ui.text({ ui.span("⚠ " .. ed.tag_error, "strong error") }), { key = "editor-tag-error", tone = "error" })
		)
	end

	-- 5. 备注多行 editor
	local notes_text = ed.notes or ""
	local notes_cursor = if type(ed.notes_cursor) == "number"
		then math.max(0, math.min(text.utf16_len(notes_text), ed.notes_cursor))
		else text.utf16_len(notes_text)
	local notes_nodes: { any } = {
		ui.node("editor", {
			key = "editor-notes-editor",
			text = notes_text,
			cursor = notes_cursor,
			maxLines = 8,
			placeholder = "补充备注…（自动保留关联会话与分支信息）",
			role = "board.ed-editor",
		}),
	}
	if text.trim(notes_text) ~= "" then
		table.insert(
			notes_nodes,
			with_props(
				ui.row({
					ui.button("清空备注", {
						key = "editor-clear-notes-btn",
						variant = "quiet",
						size = "sm",
						actions = { click = "editor-clear-notes" },
					}),
				}),
				{ key = "editor-notes-footer", role = "board.ed-notes-footer" }
			)
		)
	end

	-- 6. 会话管理与快捷工作流
	local session_nodes: { any } = {}
	if #ed.session_links > 0 then
		local s_rows: { any } = {}
		local states = ed.session_states
		for idx, link in ipairs(ed.session_links) do
			local rt_state = if states ~= nil then states[link.session_id:lower()] else nil
			local jump_btn = board_cards.build_session_row_button(ui, ed.id_key, idx, link, rt_state, {
				key = "editor-session-jump-" .. tostring(idx),
			})
			local rm_btn = ui.button("", {
				key = "editor-session-rm-" .. tostring(idx),
				icon = "trash",
				variant = "quiet",
				size = "sm",
				role = "board.ed-session-rm",
				title = "解绑此会话链接（带分支时自动保留独立 🌿 行）",
				actions = { click = "editor-remove-session=" .. link.session_id },
			})
			table.insert(
				s_rows,
				with_props(ui.row({ jump_btn, rm_btn }), {
					key = "editor-session-row-" .. tostring(idx),
					role = "board.ed-session-row",
				})
			)
		end
		table.insert(session_nodes, ui.node("col", { key = "editor-sessions-list", role = "board.ed-session-list" }, s_rows))
	end
	if not ed.is_done then
		local is_starting = (ed.starting_session == true)
		local wf_btns: { any } = {
			ui.button(if is_starting then "启动中…" else "新建会话", {
				key = "editor-start-session",
				icon = "sparkle",
				busy = is_starting,
				size = "sm",
				variant = if #ed.session_links > 0 then "quiet" else "primary",
				title = if is_starting then "正在启动 Agent 会话…" else "为该任务新建 Agent 会话",
				actions = { click = "start-session=" .. ed.id_key },
			}),
			ui.button("新建 Worktree", {
				key = "editor-start-worktree",
				icon = "git-branch",
				size = "sm",
				variant = "quiet",
				actions = { click = "start-worktree=" .. ed.id_key },
			}),
			ui.button("关联会话", {
				key = "editor-pick-session",
				icon = "link",
				size = "sm",
				variant = "quiet",
				actions = { click = "editor-pick-session" },
			}),
		}
		table.insert(session_nodes, with_props(ui.row(wf_btns), { key = "editor-workflow-row", role = "board.ed-wrap-row board.ed-workflow-row" }))
	end

	-- 5. 周期重复（`🔁`，组合控件：周期模式分段 + 间隔步进 + 星期下拉 + `when done` 开关；非受控规则原样提示不静默覆盖）
	local rec_raw = if type(ed.recurrence) == "string" then text.trim(ed.recurrence) else ""
	local rec_parsed = if rec_raw ~= "" then task_recurrence.parse_rule(rec_raw) else nil
	local rec_mode: "none" | "daily" | "workday" | "weekly" | "unknown" = if rec_raw == ""
		then "none"
		elseif rec_parsed == nil then "unknown"
		elseif rec_parsed.kind == "daily" then "daily"
		elseif rec_parsed.kind == "workday" then "workday"
		else "weekly"

	local rec_mode_btns: { any } = {
		ui.button("无", {
			key = "editor-recurrence-mode-none",
			size = "sm",
			on = (rec_mode == "none"),
			actions = { click = "editor-set-recurrence-mode=none" },
		}),
		ui.button("按天", {
			key = "editor-recurrence-mode-daily",
			size = "sm",
			on = (rec_mode == "daily"),
			actions = { click = "editor-set-recurrence-mode=daily" },
		}),
		ui.button("工作日", {
			key = "editor-recurrence-mode-workday",
			size = "sm",
			on = (rec_mode == "workday"),
			actions = { click = "editor-set-recurrence-mode=workday" },
		}),
		ui.button("按周", {
			key = "editor-recurrence-mode-weekly",
			size = "sm",
			on = (rec_mode == "weekly"),
			actions = { click = "editor-set-recurrence-mode=weekly" },
		}),
	}

	local rec_stack_items: { any } = {
		ui.node("buttons", { key = "editor-recurrence-mode-group", variant = "joined", size = "sm" }, rec_mode_btns),
	}

	if rec_parsed ~= nil then
		local detail_items: { any } = {}
		if rec_parsed.kind == "daily" or rec_parsed.kind == "weekly" or rec_parsed.kind == "weekday" then
			local unit_zh = if rec_parsed.kind == "daily" then "天" else "周"
			table.insert(detail_items, with_props(ui.text({ ui.span("每", "muted") }), { key = "editor-recurrence-interval-prefix" }))
			table.insert(
				detail_items,
				ui.button("-", {
					key = "editor-recurrence-interval-dec",
					size = "sm",
					variant = "quiet",
					disabled = (rec_parsed.interval <= 1),
					title = "减少周期步长",
					actions = { click = "editor-recurrence-interval=-1" },
				})
			)
			table.insert(
				detail_items,
				with_props(
					ui.text({ ui.span(tostring(rec_parsed.interval), "strong") }),
					{ key = "editor-recurrence-interval-val", role = "board.ed-rec-num" }
				)
			)
			table.insert(
				detail_items,
				ui.button("+", {
					key = "editor-recurrence-interval-inc",
					size = "sm",
					variant = "quiet",
					disabled = (rec_parsed.interval >= task_recurrence.MAX_INTERVAL),
					title = "增加周期步长",
					actions = { click = "editor-recurrence-interval=+1" },
				})
			)
			table.insert(detail_items, with_props(ui.text({ ui.span(unit_zh, "muted") }), { key = "editor-recurrence-interval-unit" }))
		end

		if rec_parsed.kind == "weekly" or rec_parsed.kind == "weekday" then
			local wd_value = task_recurrence.weekday_name_from_dow(rec_parsed.target_dow) or ""
			local wd_options: { any } = {}
			for _, opt in ipairs(task_recurrence.WEEKDAY_OPTIONS) do
				table.insert(wd_options, { value = opt.value, label = opt.label })
			end
			table.insert(
				detail_items,
				ui.node("select", {
					key = "editor-recurrence-weekday-select",
					value = wd_value,
					options = wd_options,
					open = (ed.recurrence_open == true),
					size = "sm",
					variant = "field",
					role = "board.ed-rec-weekday",
					placeholder = "不限星期",
				})
			)
		end

		local wd_on = (rec_parsed.based_on_completion == true)
		table.insert(
			detail_items,
			ui.button("按完成日", {
				key = "editor-recurrence-when-done",
				size = "sm",
				on = wd_on,
				title = if wd_on
					then "已开启 when done：按完成日期顺延下期"
					else "按原参考日期固定节奏推进（点击切换为 when done）",
				actions = { click = "editor-toggle-recurrence-when-done" },
			})
		)

		table.insert(
			rec_stack_items,
			with_props(ui.row(detail_items), { key = "editor-recurrence-detail-row", role = "board.ed-wrap-row board.ed-rec-detail-row" })
		)
		table.insert(
			rec_stack_items,
			with_props(
				ui.text({ ui.span(const.RECURRENCE_EMOJI .. " " .. rec_parsed.canonical, "muted") }),
				{ key = "editor-recurrence-preview", role = "board.ed-rec-preview" }
			)
		)
	elseif rec_raw ~= "" then
		table.insert(
			rec_stack_items,
			with_props(
				ui.text({ ui.span("⚠ 非受控规则（" .. rec_raw .. "），完成时将原样保留且不自动续建", "muted") }),
				{ key = "editor-recurrence-unsupported-hint" }
			)
		)
	end

	local recurrence_nodes: { any } = {
		with_props(ui.col(rec_stack_items), { key = "editor-recurrence-stack", role = "board.ed-recurrence-stack" }),
	}

	-- 6. 完成动作（`🏁`；仅展示 `无`（含默认 keep）与 `完成时删除`；未知值原样保留并提示）
	local oc_raw = if type(ed.on_completion) == "string" then text.trim(ed.on_completion) else ""
	local oc_lower = oc_raw:lower()
	local oc_mode = if oc_raw == ""
		then "none"
		elseif oc_lower == "keep" then "keep"
		elseif oc_lower == "delete" then "delete"
		else "unknown"
	local on_completion_btns: { any } = {
		ui.button("无", {
			key = "editor-on-completion-none",
			size = "sm",
			on = (oc_mode == "none" or oc_mode == "keep"),
			actions = { click = "editor-set-on-completion=none" },
		}),
		ui.button("完成时删除", {
			key = "editor-on-completion-delete",
			size = "sm",
			on = (oc_mode == "delete"),
			actions = { click = "editor-set-on-completion=delete" },
		}),
	}
	local on_completion_nodes: { any } = {
		ui.node("buttons", { key = "editor-on-completion-group", variant = "joined", size = "sm" }, on_completion_btns),
	}
	if oc_mode == "unknown" then
		table.insert(
			on_completion_nodes,
			with_props(
				ui.text({ ui.span("当前原值：" .. const.ON_COMPLETION_EMOJI .. " " .. oc_raw .. "（按 keep 保留）", "muted") }),
				{ key = "editor-on-completion-unknown-hint" }
			)
		)
	end

	-- 7. 自动启动（`⚡ [HH:MM]`，开关 + 开启态可选 24 小时制触发时刻输入框）
	local auto_on = (ed.auto_start == true)
	local auto_row_items: { any } = {
		ui.button(if auto_on then "已开启" else "未开启", {
			key = "editor-toggle-auto-start",
			icon = "bolt",
			size = "sm",
			on = auto_on,
			title = if auto_on then "点击关闭自动派发" else "点击开启自动派发",
			actions = { click = "editor-toggle-auto-start" },
		}),
	}
	if auto_on then
		local time_text = ed.auto_start_time_input or ed.auto_start_time or ""
		local time_cursor = if type(ed.auto_start_time_cursor) == "number"
			then math.max(0, math.min(text.utf16_len(time_text), ed.auto_start_time_cursor))
			else text.utf16_len(time_text)
		table.insert(
			auto_row_items,
			ui.node("input", {
				key = "editor-auto-start-time-input",
				text = time_text,
				cursor = time_cursor,
				placeholder = "HH:MM（可选）",
				role = "board.ed-time-input",
			})
		)
		if time_text ~= "" or (ed.auto_start_time ~= nil and ed.auto_start_time ~= "") then
			table.insert(
				auto_row_items,
				ui.button("清空", {
					key = "editor-clear-auto-start-time",
					size = "sm",
					variant = "quiet",
					actions = { click = "editor-clear-auto-start-time" },
				})
			)
		end
	end
	local auto_start_nodes: { any } = {
		with_props(ui.row(auto_row_items), { key = "editor-auto-start-row", role = "board.ed-wrap-row board.ed-auto-start-row" }),
	}
	if ed.auto_start_time_error and ed.auto_start_time_error ~= "" then
		table.insert(
			auto_start_nodes,
			with_props(
				ui.text({ ui.span("⚠ " .. ed.auto_start_time_error, "strong error") }),
				{ key = "editor-auto-start-time-error", tone = "error" }
			)
		)
	end

	local body_nodes: { any } = {
		close_x,
		foot,
		build_editor_field_group(ui, "editor-title-field", "标题", title_nodes),
		build_editor_field_group(ui, "editor-lane-field", "泳道", lane_nodes, "board.ed-inline-group board.ed-section-start"),
		build_editor_field_group(ui, "editor-priority-field", "优先级", {
			ui.node("buttons", { key = "editor-priority-group", variant = "joined", size = "sm" }, prio_btns),
		}, "board.ed-inline-group"),
		build_editor_date_field(ui, "start", today, ed.start_date, ed.start_open == true, ed.start_month),
		build_editor_date_field(ui, "sched", today, ed.scheduled, ed.scheduled_open == true, ed.scheduled_month),
		build_editor_date_field(ui, "due", today, ed.due, ed.due_open == true, ed.due_month),
		build_editor_field_group(ui, "editor-recurrence-field", "周期重复", recurrence_nodes, "board.ed-inline-group board.ed-recurrence-group"),
		build_editor_field_group(ui, "editor-on-completion-field", "完成动作", on_completion_nodes, "board.ed-inline-group"),
		build_editor_field_group(ui, "editor-auto-start-field", "自动启动", auto_start_nodes, "board.ed-inline-group"),
		build_editor_field_group(ui, "editor-tags-field", "标签", tag_nodes, "board.ed-section-start"),
		build_editor_field_group(ui, "editor-notes-field", "备注", notes_nodes),
	}
	if #session_nodes > 0 then
		table.insert(body_nodes, build_editor_field_group(ui, "editor-sessions-field", "会话与操作", session_nodes, "board.ed-section-start"))
	end

	local overlay_props: { [string]: any } = {
		key = "modal-task-editor",
		role = "board.modal-task-editor",
		side = if is_narrow then "bottom" else "right",
		variant = "inset",
		size = if is_narrow then 0.75 else "md",
		modal = is_narrow,
		head = ed.card_id,
		meta = ed.lane,
		["end"] = "layer.modal-task-editor.editor-close-x",
		foot = "layer.modal-task-editor.modal-editor-foot",
	}
	if is_narrow then
		overlay_props.actions = { outside = "close-modal" }
	end

	return ui.node("overlay", overlay_props, body_nodes)
end

-- ============================================================================
-- 5. 顶层 BlockView 组装入口
-- ============================================================================

local function build_fallback_inline_config_state(ui_state: BoardUiState): ConfigEditorUiState
	local root = if type(ui_state.project_root) == "string" and ui_state.project_root ~= ""
		then ui_state.project_root
		else "."
	local cfg_path = if root == "." then ".tern/mdboard.json" else (root .. "/.tern/mdboard.json")
	local draft = config_form.empty_draft()
	return {
		locked = true,
		config_path = cfg_path,
		status = "missing",
		parse_error = nil,
		draft = draft,
		cursors = {},
		exclude_tag_input = "",
		exclude_tag_cursor = 0,
		exclude_tag_input_error = nil,
		validation = config_form.validate(draft, { root = root, home = "" }),
		dirty = false,
		saving = false,
		save_error = nil,
		close_confirm = false,
		overwrite_confirm = false,
	}
end

local function build_initial_scanning_state(ui: any): any
	return with_props(
		ui.col({
			ui.text({ ui.span("正在扫描 Markdown 源文档…", "strong") }),
			ui.text({ ui.span("扫描完成后将自动展示任务卡片。", "muted") }),
		}),
		{ key = "empty-initial-scan", role = "board.empty-state" }
	)
end

local VIEW_BODY_BUILDERS: { [board_model.BoardView]: (any, board_model.BoardProjection, BoardUiState, board_cards.DateTargets) -> any } = {
	priority = build_priority_grid,
	tag = build_tag_grid,
	date = build_date_view,
}

function board_view.build(
	ui: any,
	proj: board_model.BoardProjection,
	_layout: board_model.LayoutData,
	ui_state: BoardUiState
): { main: any, dock: any?, layer: any? }
	local targets = board_cards.compute_date_targets(proj.today)
	local toolbar = build_toolbar(ui, proj, ui_state)
	local body: any
	local force_config_overlay = (ui_state.missing_config == true or ui_state.scan_paths_error ~= nil)
	if force_config_overlay then
		body = ui.col({})
	elseif ui_state.has_scanned == false and proj.total_open == 0 and proj.total_done == 0 then
		body = build_initial_scanning_state(ui)
	else
		body = VIEW_BODY_BUILDERS[board_model.get_view_def(ui_state.view).id](ui, proj, ui_state, targets)
	end

	local layer_nodes: { any } = {}
	if force_config_overlay or ui_state.modal == "config_editor" then
		local overlay_state = ui_state.config_editor_state or build_fallback_inline_config_state(ui_state)
		table.insert(layer_nodes, board_config_view.build_overlay(ui, overlay_state, ui_state.cols))
	elseif ui_state.modal == "ai_prioritize" and ui_state.ai_state ~= nil then
		table.insert(layer_nodes, build_ai_prioritize_modal(ui, ui_state.ai_state))
	elseif ui_state.modal == "custom_date" and ui_state.custom_date_state ~= nil then
		table.insert(layer_nodes, build_custom_date_modal(ui, proj.today, ui_state.custom_date_state))
	elseif ui_state.modal == "merge_confirm" and ui_state.merge_confirm_state ~= nil then
		table.insert(layer_nodes, build_merge_confirm_modal(ui, ui_state.merge_confirm_state))
	elseif ui_state.modal == "task_editor" and ui_state.task_editor_state ~= nil then
		table.insert(layer_nodes, build_task_editor_overlay(ui, proj.today, ui_state.task_editor_state, ui_state.cols))
	end

	return {
		main = ui.col({ toolbar, body }),
		dock = nil,
		layer = if #layer_nodes > 0 then ui.col(layer_nodes) else nil,
	}
end

return board_view
