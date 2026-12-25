--!strict
-- Layer 4: Host 侧原生 `[[blocks]]` 看板（`board.main`）块控制器与表驱动事件分发。
-- 仅在 `host.luau`（Layer 0）调用 `tern.block.define(...)`；本模块顶层不触发宿主注册，确保 Window VM 安全加载。

local const = require("../domain/const")
local host_ai = require("./board_host_ai")
local host_config = require("./board_host_config")
local host_drag = require("./board_host_drag")
local host_edit = require("./board_host_edit")
local host_sync = require("./board_host_sync")
local board_model = require("../domain/board_model")
local board_view = require("./board_view")
local path_util = require("../domain/path_util")
local text = require("../domain/text")

type BlockState = host_sync.BlockState
type SavedState = host_sync.SavedState
type ActionHandler = (st: BlockState, ev: UiEvent, val: string, cx: BlockCx) -> ()

local M = {}

M.set_ports = host_sync.set_ports

local function set_focus_state(
	st: BlockState,
	cx: BlockCx,
	next_field: host_sync.FocusedField?,
	node_id: string?
)
	local prev_field = st.focused_field
	host_edit.on_blur_editor_field(st, cx, prev_field, next_field)
	host_config.on_blur_field(st, prev_field, next_field)
	st.focused_field = next_field
	st.search_focused = (next_field == "search-input")
	if node_id ~= nil then
		cx:frame({ { "focus", node_id } })
	else
		cx:frame({ { "focus", host_sync.json_null() } })
	end
end

local function node_leaf_key(ev: UiEvent): string
	if type(ev.key) == "string" and ev.key ~= "" then
		return ev.key
	end
	if type(ev.id) == "string" and ev.id ~= "" then
		return ev.id:match("([^%.]+)$") or ev.id
	end
	return ""
end

local function build_custom_date_ui_state(
	st: BlockState,
	proj: board_model.BoardProjection
): board_view.CustomDateUiState?
	local modal = st.active_modal
	if modal == nil or modal.kind ~= "custom_date" then
		return nil
	end
	local card = proj.cards_by_key[modal.card_id]
	local cur_val = if card
		then (if modal.field == "due" then card.due else card.scheduled)
		else nil
	return {
		kind = modal.field,
		card_id = modal.card_id,
		card_id_label = if card then card.id else modal.card_id:upper(),
		card_title = if card then card.clean_title else modal.card_id:upper(),
		current_value = cur_val,
		input_text = modal.text,
		input_cursor = host_edit.clamp_cursor(modal.text, modal.cursor),
		error = modal.error,
	}
end

local function is_ai_modal_locked(st: BlockState): boolean
	return st.active_modal ~= nil
		and st.active_modal.kind == "ai_prioritize"
		and st.ai.phase == "running"
end

local function close_active_modal(st: BlockState, cx: BlockCx, force_hide: boolean?)
	if st.active_modal ~= nil and st.active_modal.kind == "task_editor" then
		host_edit.close_editor(st, cx)
		return
	end
	if st.active_modal ~= nil and st.active_modal.kind == "config_editor" then
		host_config.request_close(st, cx, force_hide)
		return
	end
	if not force_hide and is_ai_modal_locked(st) then
		return
	end
	-- 用户显式关闭“无方案的报错弹窗”后复位为 config，避免下次重新打开仍停留在旧错误上
	if
		st.active_modal ~= nil
		and st.active_modal.kind == "ai_prioritize"
		and st.ai.phase == "error"
		and st.ai.plan == nil
	then
		st.ai = { phase = "config" }
	end
	st.active_modal = nil
	set_focus_state(st, cx, nil, nil)
end

local function open_custom_date(st: BlockState, cx: BlockCx, val: string)
	local kind, id_k = val:match("^([^:]+):(.+)$")
	if (kind ~= "due" and kind ~= "sched") or not id_k or id_k == "" then
		return
	end
	host_edit.flush_dirty_text(st, cx)
	local norm_id = id_k:lower()
	st.selected_id = norm_id
	st.selection_cleared = false
	host_sync.sync_pane_selection_kv(st, false)
	local proj = st.projection or host_sync.compute_projection(st)
	local card = proj.cards_by_key[norm_id]
	local cur_val = if card
		then (if kind == "due" then card.due else card.scheduled)
		else nil
	local initial_text = cur_val or host_sync.today_iso()
	st.active_modal = {
		kind = "custom_date",
		field = kind :: ("due" | "sched"),
		card_id = norm_id,
		text = initial_text,
		cursor = text.utf16_len(initial_text),
		undo_stack = {},
		error = nil,
		focused = true,
	}
	set_focus_state(st, cx, "custom-date-input", "layer.modal-custom-date.custom-date-input")
end

local function confirm_custom_date_input(st: BlockState, cx: BlockCx): boolean
	local modal = st.active_modal
	if modal == nil or modal.kind ~= "custom_date" then
		return false
	end
	local candidate = text.trim(modal.text)
	if not text.is_valid_date_yyyy_mm_dd(candidate) then
		modal.error = "请输入有效日期，格式 YYYY-MM-DD（如 2026-12-25）"
		return false
	end
	local id_k = modal.card_id
	local kind = modal.field
	close_active_modal(st, cx)
	host_drag.apply_iso_date_action(st, cx, id_k, kind, candidate)
	return true
end

local function resolve_input_binding(st: BlockState, cx: BlockCx?, leaf: string): host_edit.InputBinding?
	local cfg_binding = host_config.resolve_input_binding(st, leaf)
	if cfg_binding ~= nil then
		return cfg_binding
	end
	local ed_binding = host_edit.resolve_input_binding(st, cx, leaf)
	if ed_binding ~= nil then
		return ed_binding
	end
	if leaf == "search-input" then
		return {
			multiline = false,
			get_text = function(): string
				return host_sync.active_search_for_view(st)
			end,
			get_cursor = function(): number
				return host_sync.active_search_cursor_for_view(st)
			end,
			get_undo = function(): { host_sync.TextUndoEntry }
				return host_sync.active_search_undo_for_view(st)
			end,
			set_state = function(next_text: string, next_cursor: number, mutated: boolean)
				host_sync.set_active_search_for_view(st, next_text, next_cursor)
				if mutated then
					host_sync.compute_projection(st)
				end
			end,
		}
	elseif leaf == "custom-date-input" then
		local modal = st.active_modal
		if modal == nil or modal.kind ~= "custom_date" then
			return nil
		end
		if modal.undo_stack == nil then
			modal.undo_stack = {}
		end
		return {
			multiline = false,
			get_text = function(): string
				return modal.text
			end,
			get_cursor = function(): number
				return host_edit.clamp_cursor(modal.text, modal.cursor)
			end,
			get_undo = function(): { host_sync.TextUndoEntry }
				return modal.undo_stack :: { host_sync.TextUndoEntry }
			end,
			set_state = function(next_text: string, next_cursor: number, mutated: boolean)
				modal.text = next_text
				modal.cursor = host_edit.clamp_cursor(next_text, next_cursor)
				if mutated then
					modal.error = nil
				end
			end,
		}
	elseif leaf == "ai-guidance-input" then
		local modal = st.active_modal
		if modal == nil or modal.kind ~= "ai_prioritize" or st.ai.phase ~= "config" then
			return nil
		end
		return {
			multiline = false,
			get_text = function(): string
				return st.ai_guidance
			end,
			get_cursor = function(): number
				return host_edit.clamp_cursor(st.ai_guidance, st.ai_guidance_cursor)
			end,
			get_undo = function(): { host_sync.TextUndoEntry }
				return st.ai_guidance_undo
			end,
			set_state = function(next_text: string, next_cursor: number, _mutated: boolean)
				st.ai_guidance = next_text
				st.ai_guidance_cursor = host_edit.clamp_cursor(next_text, next_cursor)
			end,
		}
	end
	return nil
end

local function handle_native_focus_event(st: BlockState, ev: UiEvent, cx: BlockCx)
	local leaf = node_leaf_key(ev)
	if leaf == "search-input" then
		set_focus_state(st, cx, "search-input", ev.id or "main.toolbar.toolbar-top.toolbar-right.search-input")
	elseif leaf == "custom-date-input" then
		if st.active_modal ~= nil and st.active_modal.kind == "custom_date" then
			st.active_modal.focused = true
			set_focus_state(st, cx, "custom-date-input", ev.id or "layer.modal-custom-date.custom-date-input")
		end
	elseif leaf == "ai-guidance-input" then
		if st.active_modal ~= nil and st.active_modal.kind == "ai_prioritize" then
			st.active_modal.guidance_focused = true
			set_focus_state(st, cx, "ai-guidance-input", ev.id or "layer.modal-ai-prioritize.ai-guidance-input")
		end
	elseif
		leaf == "editor-title-input"
		or leaf == "editor-notes-editor"
		or leaf == "editor-tag-input"
		or leaf == "editor-auto-start-time-input"
	then
		if st.active_modal ~= nil and st.active_modal.kind == "task_editor" then
			set_focus_state(st, cx, leaf :: host_sync.FocusedField, ev.id or ("layer.modal-task-editor." .. leaf))
		end
	elseif host_config.is_config_field_key(leaf) then
		if st.active_modal ~= nil and st.active_modal.kind == "config_editor" then
			set_focus_state(st, cx, leaf, ev.id or ("layer.modal-config-editor." .. leaf))
		end
	end
end

local function handle_native_edit_event(st: BlockState, ev: UiEvent, cx: BlockCx)
	local leaf = node_leaf_key(ev)
	local binding = resolve_input_binding(st, cx, leaf)
	if binding ~= nil then
		host_edit.apply_native_edit_to_binding(binding, ev)
	end
end

local function handle_native_undo_event(st: BlockState, ev: UiEvent, cx: BlockCx)
	local leaf = node_leaf_key(ev)
	local binding = resolve_input_binding(st, cx, leaf)
	if binding ~= nil then
		host_edit.apply_native_undo_to_binding(binding)
	end
end

local function clear_active_search(st: BlockState)
	local cur = host_sync.active_search_for_view(st)
	if cur ~= "" then
		host_edit.push_undo_entry(
			host_sync.active_search_undo_for_view(st),
			cur,
			host_sync.active_search_cursor_for_view(st)
		)
		host_sync.set_active_search_for_view(st, "", 0)
		host_sync.compute_projection(st)
	end
end

local function focus_search_input(st: BlockState, cx: BlockCx)
	set_focus_state(st, cx, "search-input", "main.toolbar.toolbar-top.toolbar-right.search-input")
end

local function move_selected_card(st: BlockState, cx: BlockCx, delta: number): boolean
	local proj = st.projection or host_sync.compute_projection(st)
	local ids = host_sync.collect_visible_card_ids(st.view, proj)
	if #ids == 0 then
		return false
	end
	local cur_idx: number? = if st.selected_id ~= nil then table.find(ids, st.selected_id) else nil
	local next_idx: number
	if cur_idx == nil then
		next_idx = if delta >= 0 then 1 else #ids
	else
		next_idx = math.max(1, math.min(#ids, cur_idx + delta))
	end
	local next_id = ids[next_idx]
	st.selected_id = next_id
	st.selection_cleared = false
	host_sync.sync_pane_selection_kv(st, false)
	if st.active_modal ~= nil and st.active_modal.kind == "task_editor" and next_id ~= nil then
		host_edit.open_editor(st, cx, next_id, false)
	end
	return true
end

local function handle_text_input_key(st: BlockState, k: Key, cx: BlockCx): boolean
	local modal = st.active_modal
	if k.name == "escape" then
		if modal ~= nil then
			-- AI 分析运行中按 Esc 收起到后台等待（保持分析运行）
			local minimize_running_ai = modal.kind == "ai_prioritize" and st.ai.phase == "running"
			close_active_modal(st, cx, minimize_running_ai)
			return true
		end
		set_focus_state(st, cx, nil, nil)
		return true
	end

	if modal == nil and (k.meta or k.ctrl) and not k.alt and (k.name == "f" or k.name == "F") then
		focus_search_input(st, cx)
		return true
	end

	if k.name == "enter" then
		if st.search_focused then
			set_focus_state(st, cx, nil, nil)
			return true
		elseif modal ~= nil and modal.kind == "custom_date" then
			confirm_custom_date_input(st, cx)
			return true
		elseif modal ~= nil and modal.kind == "ai_prioritize" and st.ai.phase == "config" then
			host_ai.start_ai_prioritize(st, cx)
			return true
		elseif modal ~= nil and modal.kind == "merge_confirm" then
			local has_move = modal.move_options ~= nil and #modal.move_options > 0
			if not has_move then
				local tgt_task = st.src_map[modal.target_id_key]
				if tgt_task == nil or tgt_task.has_callout ~= true then
					host_drag.confirm_merge_cards(st, cx)
				end
			end
			return true
		end
		return false
	end

	if modal ~= nil and modal.kind == "custom_date" and modal.focused then
		local binding = resolve_input_binding(st, cx, "custom-date-input")
		return if binding ~= nil then host_edit.apply_key_to_binding(binding, k) else false
	end

	if modal ~= nil and modal.kind == "ai_prioritize" and st.ai.phase == "config" and modal.guidance_focused then
		local binding = resolve_input_binding(st, cx, "ai-guidance-input")
		return if binding ~= nil then host_edit.apply_key_to_binding(binding, k) else false
	end

	if st.search_focused then
		local binding = resolve_input_binding(st, cx, "search-input")
		return if binding ~= nil then host_edit.apply_key_to_binding(binding, k) else false
	end

	return false
end

local function handle_change_event(st: BlockState, ev: UiEvent, cx: BlockCx)
	local leaf = node_leaf_key(ev)
	if leaf == "toggle-future-start" then
		local show_future = if type(ev.checked) == "boolean" then ev.checked else st.hide_future_start
		st.hide_future_start = not show_future
		host_sync.save_view_prefs(st)
		host_sync.compute_projection(st)
		cx:save()
		return
	end
	if leaf == "toggle-show-done" then
		st.show_done = if type(ev.checked) == "boolean" then ev.checked else not st.show_done
		host_sync.save_view_prefs(st)
		host_sync.compute_projection(st)
		cx:save()
		return
	end
	if host_edit.handle_date_change(st, leaf, ev, cx) then
		return
	end
	if host_edit.handle_select_change(st, leaf, ev, cx) then
		return
	end
	local modal = st.active_modal
	if modal == nil or modal.kind ~= "custom_date" then
		return
	end
	local picked = if type(ev.value) == "string" then text.trim(ev.value) else ""
	if text.is_valid_date_yyyy_mm_dd(picked) then
		local id_k = modal.card_id
		local kind = modal.field
		close_active_modal(st, cx)
		host_drag.apply_iso_date_action(st, cx, id_k, kind, picked)
	end
end

local function handle_toggle_event(st: BlockState, ev: UiEvent, cx: BlockCx)
	local raw_key = node_leaf_key(ev)
	if host_edit.handle_date_toggle(st, raw_key, ev) then
		return
	end
	if host_edit.handle_select_toggle(st, raw_key, ev) then
		return
	end
	local group_key: string? = raw_key:match("^pg%-(.+)$") or raw_key:match("^bucket%-(.+)$")
	if group_key == nil then
		local tag_tok = raw_key:match("^tg%-(.+)$")
		if tag_tok then
			group_key = board_model.decode_tag_node_token(tag_tok)
		end
	end
	if group_key and board_model.is_valid_collapsible_group_key(group_key) then
		host_sync.mutate_layout(st, cx, function(layout: board_model.LayoutData): boolean
			return board_model.set_group_collapsed(layout, group_key, ev.collapsed == true)
		end)
	end
end

local CARD_WINDOW_OPS: { [string]: boolean } = {
	["open-session"] = true,
	["start-session"] = true,
	["start-worktree"] = true,
	["pick-session-link"] = true,
	["complete-task"] = true,
}

-- 表驱动动作分发，替代 300+ 行巨型 `if/elseif` 链。
local ACTION_HANDLERS: { [string]: ActionHandler } = {
	["focus-search"] = function(st, _ev, _val, cx)
		focus_search_input(st, cx)
	end,
	["clear"] = function(st, ev, _val, _cx)
		if ev.id == nil or tostring(ev.id):match("search%-input$") ~= nil then
			clear_active_search(st)
		end
	end,
	["clear-search"] = function(st, _ev, _val, _cx)
		clear_active_search(st)
	end,
	["sync-project"] = function(st, _ev, _val, cx)
		if st.is_syncing then
			return
		end
		host_sync.send_window_action(st, cx, { op = "sync" })
		host_sync.schedule_fast_refresh(st, cx)
	end,
	["add-task"] = function(st, _ev, _val, cx)
		host_sync.send_window_action(st, cx, { op = "add-task" })
	end,
	["set-view"] = function(st, _ev, val, cx)
		st.view = board_model.normalize_view(val)
		st.search_focused = false
		host_sync.save_view_prefs(st)
		host_sync.compute_projection(st)
		cx:save()
	end,
	["set-slice"] = function(st, _ev, val, cx)
		if board_model.get_view_def(st.view).supports_slice then
			st.priority_slice = board_model.normalize_slice_filter(val)
			host_sync.save_view_prefs(st)
			host_sync.compute_projection(st)
			cx:save()
		end
	end,
	["edit-task"] = function(st, _ev, val, cx)
		if val ~= "" then
			host_edit.open_editor(st, cx, val, false)
		end
	end,
	["select"] = function(st, _ev, val, cx)
		if val ~= "" then
			local norm = val:lower()
			st.selected_id = norm
			st.selection_cleared = false
			host_sync.sync_pane_selection_kv(st, false)
			if st.active_modal ~= nil and st.active_modal.kind == "task_editor" then
				host_edit.open_editor(st, cx, norm, false)
			end
		end
	end,
	["open-custom-date"] = function(st, _ev, val, cx)
		open_custom_date(st, cx, val)
	end,
	["custom-date-focus-input"] = function(st, _ev, _val, cx)
		if st.active_modal ~= nil and st.active_modal.kind == "custom_date" then
			st.active_modal.focused = true
			set_focus_state(st, cx, "custom-date-input", "layer.modal-custom-date.custom-date-input")
		end
	end,
	["custom-date-confirm"] = function(st, _ev, _val, cx)
		confirm_custom_date_input(st, cx)
	end,
	["open-ai-prioritize"] = function(st, _ev, _val, cx)
		host_edit.flush_dirty_text(st, cx)
		set_focus_state(st, cx, nil, nil)
		host_ai.open_modal(st)
	end,
	["ai-set-scope"] = function(st, _ev, val, _cx)
		host_ai.set_scope(st, val)
	end,
	["ai-focus-guidance"] = function(st, _ev, _val, cx)
		if st.active_modal ~= nil and st.active_modal.kind == "ai_prioritize" then
			st.active_modal.guidance_focused = true
			set_focus_state(st, cx, "ai-guidance-input", "layer.modal-ai-prioritize.ai-guidance-input")
		end
	end,
	["ai-start"] = function(st, _ev, _val, cx)
		host_ai.start_ai_prioritize(st, cx)
	end,
	["ai-cancel"] = function(st, _ev, _val, _cx)
		host_ai.cancel(st)
	end,
	["ai-hide"] = function(st, _ev, _val, cx)
		if st.active_modal ~= nil and st.active_modal.kind == "ai_prioritize" and st.ai.phase == "running" then
			close_active_modal(st, cx, true)
		end
	end,
	["ai-back-config"] = function(st, _ev, _val, _cx)
		host_ai.back_to_config(st)
	end,
	["ai-back-preview"] = function(st, _ev, _val, _cx)
		host_ai.back_to_preview(st)
	end,

	["ai-toggle-item"] = function(st, _ev, val, _cx)
		host_ai.toggle_item(st, val)
	end,
	["ai-select-changed"] = function(st, _ev, _val, _cx)
		host_ai.set_selection_mode(st, "changed")
	end,
	["ai-select-all"] = function(st, _ev, _val, _cx)
		host_ai.set_selection_mode(st, "all")
	end,
	["ai-select-none"] = function(st, _ev, _val, _cx)
		host_ai.set_selection_mode(st, "none")
	end,
	["ai-apply"] = function(st, _ev, _val, cx)
		host_ai.apply_ai_plan(st, cx)
	end,
	["ai-undo-last"] = function(st, _ev, _val, cx)
		host_ai.undo_last_ai_apply(st, cx)
	end,
	["close-modal"] = function(st, _ev, _val, cx)
		close_active_modal(st, cx)
	end,
	["month"] = function(st, ev, _val, _cx)
		host_edit.handle_date_month(st, node_leaf_key(ev), ev)
	end,
	-- 跨优先级拖放
	["drop-priority"] = function(st, ev, _val, cx)
		host_drag.handle_drop_priority(st, ev, cx)
	end,
	["drop-card"] = function(st, ev, _val, cx)
		host_edit.flush_dirty_text(st, cx)
		host_drag.handle_drop_card(st, ev, cx)
		if st.active_modal ~= nil and st.active_modal.kind == "merge_confirm" then
			set_focus_state(st, cx, nil, nil)
		end
	end,
	["drop-date-priority"] = function(st, ev, _val, cx)
		host_drag.handle_drop_date_priority(st, ev, cx)
	end,
	["drop-date-card"] = function(st, ev, _val, cx)
		host_edit.flush_dirty_text(st, cx)
		host_drag.handle_drop_date_card(st, ev, cx)
		if st.active_modal ~= nil and st.active_modal.kind == "merge_confirm" then
			set_focus_state(st, cx, nil, nil)
		end
	end,
	["drop-tag"] = function(st, ev, _val, cx)
		host_drag.handle_drop_tag(st, ev, cx)
	end,
	["drop-tag-card"] = function(st, ev, _val, cx)
		host_edit.flush_dirty_text(st, cx)
		host_drag.handle_drop_tag_card(st, ev, cx)
		if st.active_modal ~= nil and st.active_modal.kind == "merge_confirm" then
			set_focus_state(st, cx, nil, nil)
		end
	end,
	["drop-choice-move"] = function(st, _ev, val, cx)
		host_drag.confirm_drop_move(st, cx, val)
	end,
	["merge-confirm"] = function(st, _ev, _val, cx)
		host_drag.confirm_merge_cards(st, cx)
	end,

	-- Markdown 字段写回
	["set-due"] = function(st, _ev, val, cx)
		local id_k, ospec = val:match("^([^:]+):(.+)$")
		if id_k and ospec then
			st.selected_id = id_k:lower()
			host_sync.sync_pane_selection_kv(st, false)
			host_drag.apply_due_action(st, cx, id_k, ospec)
		end
	end,
	["sched-only"] = function(st, _ev, val, cx)
		local id_k, ospec = val:match("^([^:]+):(.+)$")
		if id_k and ospec then
			st.selected_id = id_k:lower()
			host_sync.sync_pane_selection_kv(st, false)
			host_drag.apply_scheduled_action(st, cx, id_k, ospec)
		end
	end,
	["set-lane"] = function(st, _ev, val, cx)
		local id_k, target_lane = val:match("^([^:]+):(.+)$")
		if id_k and target_lane and const.ACTIVE_LANES_SET[target_lane] == true then
			st.selected_id = id_k:lower()
			host_sync.sync_pane_selection_kv(st, false)
			host_drag.apply_lane_action(st, cx, id_k, target_lane)
		end
	end,
}

local MAX_SEEN_CMD_IDS = 128
local BOARD_CMD_TTL_MS = 15000

local function remember_seen_cmd_id(st: BlockState, cmd_id: string)
	if st.seen_cmd_ids[cmd_id] then
		return
	end
	st.seen_cmd_ids[cmd_id] = true
	table.insert(st.seen_cmd_id_order, cmd_id)
	while #st.seen_cmd_id_order > MAX_SEEN_CMD_IDS do
		local oldest = table.remove(st.seen_cmd_id_order, 1)
		if oldest ~= nil then
			st.seen_cmd_ids[oldest] = nil
		end
	end
end

local function apply_board_cmd(st: BlockState, cx: BlockCx, msg: any, from_kv: boolean?): boolean
	if type(msg) ~= "table" or msg.kind ~= const.BOARD_CMD_KIND or msg.pid ~= st.pid then
		return false
	end
	local cmd_id = if type(msg.cmd_id) == "string" and msg.cmd_id ~= "" then msg.cmd_id else nil
	local seq = tonumber(msg.seq) or 0
	if from_kv == true and type(msg.issued_wall_ms) == "number" then
		if (host_sync.wall_now_ms() - msg.issued_wall_ms) > BOARD_CMD_TTL_MS then
			host_sync.clear_board_cmd_for_pid(st.pid, cmd_id, seq)
			return false
		end
	end
	if cmd_id ~= nil then
		if st.seen_cmd_ids[cmd_id] then
			if from_kv == true then
				host_sync.clear_board_cmd_for_pid(st.pid, cmd_id, seq)
			end
			return false
		end
	elseif seq > 0 and seq <= st.last_cmd_seq then
		if from_kv == true then
			host_sync.clear_board_cmd_for_pid(st.pid, nil, seq)
		end
		return false
	end

	local op = tostring(msg.op or "")
	local id_key = if type(msg.id_key) == "string" and msg.id_key ~= "" then msg.id_key:lower() else nil
	if id_key == nil then
		if from_kv == true then
			host_sync.clear_board_cmd_for_pid(st.pid, cmd_id, seq)
		end
		return false
	end

	if cmd_id ~= nil then
		remember_seen_cmd_id(st, cmd_id)
	elseif seq > st.last_cmd_seq then
		st.last_cmd_seq = seq
	end

	local applied = false
	if op == "start_session_done" then
		applied = host_sync.clear_starting_session(st, id_key)
	else
		host_sync.reload_from_disk(st, true)
		if op == "select_card" then
			st.selected_id = id_key
			st.selection_cleared = false
			host_sync.sync_pane_selection_kv(st, false)
			applied = true
		elseif op == "open_editor" then
			applied = host_edit.open_editor(st, cx, id_key, false)
		end
	end
	host_sync.clear_board_cmd_for_pid(st.pid, cmd_id, seq)
	return applied
end

local function poll_board_cmd_kv(st: BlockState, cx: BlockCx): boolean
	local msg = host_sync.read_board_cmd_for_pid(st.pid)
	if msg == nil then
		return false
	end
	return apply_board_cmd(st, cx, msg, true)
end

local function start_background_poll(st: BlockState, cx: BlockCx)
	-- 后台分层轮询：每 400ms 读内存 KV 实时刷新 Agent 状态与定向命令，每 1200ms 同步检查 layout.json 与同 VM 内存态。
	local layout_every_ticks = math.max(1, math.floor(const.BOARD_POLL_MS / const.BOARD_AGENT_POLL_MS))
	local poll_tick = 0
	local function poll()
		if st.stopped or not host_sync.is_pane_alive(cx.pane) then
			st.stopped = true
			host_sync.unregister_peer(st.pid, cx.pane)
			host_sync.register_pane_pid_kv(cx.pane, nil)
			host_sync.clear_pane_selection_kv(cx.pane)
			return
		end
		host_sync.schedule_timer(const.BOARD_AGENT_POLL_MS, poll)
		poll_tick += 1
		local cmd_applied = poll_board_cmd_kv(st, cx)
		local pruned = host_sync.prune_expired_starting_sessions(st)
		local changed = if (poll_tick % layout_every_ticks) == 0
			then host_sync.reload_from_memory(st, false)
			else host_sync.poll_agent_snapshot(st)
		if cmd_applied or changed or pruned then
			cx:render()
		end
	end
	host_sync.schedule_timer(const.BOARD_AGENT_POLL_MS, poll)
end

function M.create_block(): BlockDef<BlockState>
	return {
		font = "sans",
		features = { "edit", "undo" },

		init = function(cx: BlockCx, args: { string }, saved: any): BlockState
			local root = host_sync.resolve_project_root(args, saved, cx.cwd)
			local pid = path_util.compute_pid(root)
			local name = path_util.basename(root)
			local sv: SavedState = if type(saved) == "table" then saved else {}
			local view_prefs = host_sync.resolve_initial_view_prefs(cx.pane, pid, sv)

			local st: BlockState = {
				pane_id = cx.pane,
				project_root = root,
				project_name = name,
				pid = pid,
				layout_path = path_util.layout_path(pid, host_sync.get_ports().data_dir()),
				layout_sha = "",
				agent_sig = "",
				runtime_sig = "",
				tasks_rev_seen = -1,
				is_syncing = false,
				has_scanned = false,
				missing_config = false,
				config_error = nil,
				scan_paths_error = nil,
				inbox_path_error = nil,
				wt_state = nil,
				wt_progress = nil,
				src_map = {},
				layout = board_model.default_layout(),
				layout_corrupt = false,
				agent_by_session = {},
				starting_sessions = {},
				last_cmd_seq = 0,
				seen_cmd_ids = {},
				seen_cmd_id_order = {},
				view = view_prefs.view,
				priority_slice = view_prefs.priority_slice,
				search_by_view = host_sync.default_search_by_view(),
				search_focused = false,
				focused_field = nil,
				hide_future_start = view_prefs.hide_future_start,
				show_done = view_prefs.show_done,
				selected_id = if type(sv.selected_id) == "string" then sv.selected_id else nil,
				selection_cleared = false,
				last_synced_selection = nil,
				active_modal = nil,
				on_board_reloaded = function(s: BlockState)
					host_edit.sync_from_board(s, cx)
					host_config.sync_inline_state(s, cx)
				end,
				ai = { phase = "config" },
				ai_scope = "unassigned",
				ai_guidance = "",
				ai_guidance_cursor = 0,
				ai_guidance_undo = {},
				ai_run_token = 0,
				ai_last_undo = nil,
				ai_undoing = false,
				projection = nil,
				stopped = false,
			}

			host_sync.reload_from_memory(st, true)
			host_config.sync_inline_state(st, cx)
			poll_board_cmd_kv(st, cx)
			host_ai.restore_from_saved(st, cx, sv)
			host_sync.register_peer(st, cx)
			host_sync.register_pane_pid_kv(cx.pane, pid)
			start_background_poll(st, cx)
			return st
		end,

		unmount = function(st: BlockState, cx: BlockCx)
			st.stopped = true
			st.ai_run_token += 1
			host_sync.unregister_peer(st.pid, cx.pane)
			-- 插件重载也会触发旧 worker 的 unmount；窗格仍存活时跳过 KV 清理，避免与新 worker 竞态清空映射。
			if not host_sync.is_pane_alive(cx.pane) then
				host_sync.register_pane_pid_kv(cx.pane, nil)
				host_sync.clear_pane_selection_kv(cx.pane)
			end
		end,

		title = function(_st: BlockState): string?
			return "看板"
		end,



		save = function(st: BlockState): any
			local ai_modal_open, ai_scope, ai_guidance, ai_saved, ai_last_undo = host_ai.export_saved_state(st)
			return {
				project_root = st.project_root,
				view = st.view,
				priority_slice = st.priority_slice,
				selected_id = st.selected_id,
				hide_future_start = st.hide_future_start,
				show_done = st.show_done,
				ai_modal_open = ai_modal_open,
				ai_scope = ai_scope,
				ai_guidance = ai_guidance,
				ai_saved = ai_saved,
				ai_last_undo = ai_last_undo,
			}
		end,

		view = function(st: BlockState, cx: BlockCx): BlockView
			local proj = st.projection or host_sync.compute_projection(st)
			return board_view.build(host_sync.ui(), proj, st.layout, {
				project_name = st.project_name,
				project_root = st.project_root,
				view = st.view,
				slice = host_sync.active_slice_for_view(st),
				search = host_sync.active_search_for_view(st),
				search_cursor = host_sync.active_search_cursor_for_view(st),
				hide_future_start = st.hide_future_start,
				show_done = st.show_done,
				selected_id = st.selected_id,
				modal = if st.active_modal ~= nil then st.active_modal.kind else nil,
				ai_state = host_ai.build_ai_ui_state(st, proj),
				ai_undo_state = host_ai.build_ai_undo_ui_state(st),
				custom_date_state = build_custom_date_ui_state(st, proj),
				merge_confirm_state = host_drag.build_merge_confirm_ui_state(st, proj),
				task_editor_state = host_edit.build_ui_state(st, proj),
				config_editor_state = host_config.build_ui_state(st),
				layout_corrupt = st.layout_corrupt,
				is_syncing = st.is_syncing,
				has_scanned = st.has_scanned,
				missing_config = st.missing_config,
				config_error = st.config_error,
				scan_paths_error = st.scan_paths_error,
				inbox_path_error = st.inbox_path_error,
				wt_state = st.wt_state,
				wt_progress = st.wt_progress,
				starting_session_ids = host_sync.build_starting_session_ids(st),
				cols = cx.cols,
			}) :: BlockView
		end,

		key = function(st: BlockState, k: Key, cx: BlockCx): boolean?
			if st.active_modal ~= nil and st.active_modal.kind == "config_editor" then
				return host_config.handle_key(st, k, cx)
			end
			if st.active_modal ~= nil and st.active_modal.kind == "task_editor" then
				if st.search_focused then
					return handle_text_input_key(st, k, cx)
				end
				local ed_handled = host_edit.handle_key(st, k, cx)
				if ed_handled ~= nil then
					return ed_handled
				end
				if not k.ctrl and not k.meta and not k.alt then
					if k.name == "down" then
						return move_selected_card(st, cx, 1)
					elseif k.name == "up" then
						return move_selected_card(st, cx, -1)
					end
				end
				return false
			end
			if st.active_modal ~= nil or st.search_focused then
				return handle_text_input_key(st, k, cx)
			end
			if (k.meta or k.ctrl) and not k.alt and (k.name == "f" or k.name == "F") then
				focus_search_input(st, cx)
				return true
			end
			if k.ctrl or k.meta or k.alt then
				return false
			end
			if k.name == "escape" then
				if host_sync.active_search_for_view(st) ~= "" then
					clear_active_search(st)
					return true
				end
				if st.selected_id ~= nil then
					st.selected_id = nil
					st.selection_cleared = true
					host_sync.sync_pane_selection_kv(st, false)
					return true
				end
				return false
			end
			if k.name == "/" or k.text == "/" then
				focus_search_input(st, cx)
				return true
			end
			if k.name == "down" then
				return move_selected_card(st, cx, 1)
			end
			if k.name == "up" then
				return move_selected_card(st, cx, -1)
			end
			if k.name == "enter" then
				local proj = st.projection or host_sync.compute_projection(st)
				if st.selected_id ~= nil and proj.cards_by_key[st.selected_id] ~= nil then
					host_edit.open_editor(st, cx, st.selected_id, false)
					return true
				end
				return false
			end
			return false
		end,

		event = function(st: BlockState, ev: UiEvent, cx: BlockCx)
			if ev.ev == "focus" then
				handle_native_focus_event(st, ev, cx)
				return
			end
			if ev.ev == "edit" then
				handle_native_edit_event(st, ev, cx)
				return
			end
			if ev.ev == "undo" then
				handle_native_undo_event(st, ev, cx)
				return
			end
			if ev.ev == "change" then
				handle_change_event(st, ev, cx)
				return
			end
			if ev.ev == "toggle" then
				handle_toggle_event(st, ev, cx)
				return
			end
			if ev.ev ~= "action" then
				return
			end
			local act = tostring(ev.act or "")
			local val = if ev.value ~= nil then tostring(ev.value) else ""

			local handler = ACTION_HANDLERS[act]
			if handler then
				handler(st, ev, val, cx)
				return
			end
			if host_config.handle_action(st, act, val, cx) then
				return
			end
			if host_edit.handle_action(st, act, val, cx) then
				return
			end
			if CARD_WINDOW_OPS[act] and val ~= "" then
				local card_id = val
				local sid: string? = nil
				if act == "open-session" then
					local parsed_id, parsed_sid = val:match("^([^:]+):(.+)$")
					if parsed_id and parsed_sid and parsed_sid ~= "" then
						card_id = parsed_id
						sid = parsed_sid
					end
				end
				if act == "start-session" then
					-- 立即标记按钮加载态并防止重复点击；Window 侧拉起或失败后通过 `start_session_done` 回执清除。
					if not host_sync.mark_starting_session(st, cx, card_id) then
						return
					end
				end
				st.selected_id = card_id:lower()
				host_sync.sync_pane_selection_kv(st, false)
				local win_params: { [string]: string } = { op = act, id = card_id }
				if sid ~= nil then
					win_params.sid = sid
				end
				host_sync.send_window_action(st, cx, win_params)
				host_sync.schedule_fast_refresh(st, cx)
			end
		end,
	}
end

function M.handle_process_exit(ev: any): boolean
	return host_ai.handle_process_exit(ev)
end

function M.handle_message(ev: any, _cx: any): any
	local ok_d, data = pcall(function()
		return if ev ~= nil then ev.data else nil
	end)
	if not ok_d or type(data) ~= "table" or data.kind ~= const.BOARD_CMD_KIND then
		return nil
	end
	local delivered = false
	host_sync.for_each_peer(function(peer_st: BlockState, peer_cx: BlockCx)
		if apply_board_cmd(peer_st, peer_cx, data) then
			peer_cx:render()
			delivered = true
		end
	end)
	return delivered
end

return M
