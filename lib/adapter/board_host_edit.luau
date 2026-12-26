--!strict
-- Layer 4 (Host-only): 看板共享文本输入引擎（单行/多行 UTF-16 光标、垂直移动、撤销栈）
-- 与同 Block 任务编辑层（`layer.modal-task-editor`）状态、防抖自动保存与动作编排模块。

local const = require("../domain/const")
local host_drag = require("./board_host_drag")
local host_sync = require("./board_host_sync")
local board_model = require("../domain/board_model")
local board_view = require("./board_view")
local task_body = require("../domain/task_body")
local task_properties = require("../domain/task_properties")
local task_recurrence = require("../domain/task_recurrence")
local text = require("../domain/text")

type BlockState = host_sync.BlockState
type TaskEditorModalState = host_sync.TaskEditorModalState
type TextUndoEntry = host_sync.TextUndoEntry

local M = {}

local MAX_UNDO_DEPTH = 100

export type InputBinding = {
	multiline: boolean?,
	get_text: () -> string,
	get_cursor: () -> number,
	get_undo: () -> { TextUndoEntry },
	set_state: (next_text: string, next_cursor: number, mutated: boolean) -> (),
}

-- ============================================================================
-- 1. 共享 TextField 文本编辑引擎（搜索框 / 弹窗单行输入 / 编辑层标题、标签、多行备注共用）
-- ============================================================================

function M.clamp_cursor(s: string, raw_cursor: number?): number
	local max_c = text.utf16_len(s)
	if type(raw_cursor) ~= "number" then
		return max_c
	end
	return math.max(0, math.min(max_c, raw_cursor))
end

function M.push_undo_entry(stack: { TextUndoEntry }, cur_text: string, cur_cursor: number)
	table.insert(stack, {
		text = cur_text,
		cursor = M.clamp_cursor(cur_text, cur_cursor),
	})
	if #stack > MAX_UNDO_DEPTH then
		table.remove(stack, 1)
	end
end

function M.pop_undo_entry(stack: { TextUndoEntry }): (string?, number?)
	local n = #stack
	if n == 0 then
		return nil, nil
	end
	local prev = table.remove(stack, n)
	if prev == nil then
		return nil, nil
	end
	return prev.text, M.clamp_cursor(prev.text, prev.cursor)
end

local function move_cursor_vertical(s: string, cursor_u16: number, delta: number): number
	local byte_pos = text.utf16_offset_to_byte(s, cursor_u16)
	local lines = text.split_lines(s)
	if #lines == 0 then
		return 0
	end
	local cur_line = 1
	local cur_col = 0
	local line_u16_starts: { number } = {}
	local acc_b = 1
	local acc_u16 = 0
	for i, ln in ipairs(lines) do
		line_u16_starts[i] = acc_u16
		local ln_end_b = acc_b + #ln
		if byte_pos >= acc_b and byte_pos <= ln_end_b then
			cur_line = i
			cur_col = text.byte_to_utf16_offset(ln, byte_pos - acc_b + 1)
		end
		acc_b = ln_end_b + 1
		acc_u16 += text.utf16_len(ln) + 1
	end
	local target_line = math.max(1, math.min(#lines, cur_line + delta))
	local target_col = math.min(cur_col, text.utf16_len(lines[target_line]))
	return line_u16_starts[target_line] + target_col
end

local function normalize_inserted_text(raw: string, multiline: boolean): string
	local norm = raw:gsub("\r\n", "\n")
	if not multiline then
		norm = norm:gsub("[\r\n]+", " ")
	end
	return norm
end

function M.apply_key_to_binding(binding: InputBinding, k: Key): boolean
	local multiline = (binding.multiline == true)
	local cur = binding.get_text()
	local cursor = binding.get_cursor()
	local undo_stack = binding.get_undo()

	if (k.meta or k.ctrl) and not k.alt and (k.name == "z" or k.name == "Z") then
		local prev_text, prev_cursor = M.pop_undo_entry(undo_stack)
		if prev_text ~= nil and prev_cursor ~= nil then
			binding.set_state(prev_text, prev_cursor, true)
			return true
		end
		return false
	end
	if k.name == "left" and not k.meta and not k.ctrl and not k.alt then
		binding.set_state(cur, text.step_utf16_left(cur, cursor), false)
		return true
	end
	if k.name == "right" and not k.meta and not k.ctrl and not k.alt then
		binding.set_state(cur, text.step_utf16_right(cur, cursor), false)
		return true
	end
	if k.name == "home" then
		binding.set_state(cur, 0, false)
		return true
	end
	if k.name == "end" then
		binding.set_state(cur, text.utf16_len(cur), false)
		return true
	end
	if multiline and (k.name == "up" or k.name == "down") and not k.meta and not k.ctrl and not k.alt then
		local next_c = move_cursor_vertical(cur, cursor, if k.name == "up" then -1 else 1)
		binding.set_state(cur, next_c, false)
		return true
	end
	if k.name == "backspace" then
		if cursor <= 0 or #cur == 0 then
			return false
		end
		M.push_undo_entry(undo_stack, cur, cursor)
		local next_s, next_c, changed = text.delete_backward_utf16(cur, cursor)
		if changed then
			binding.set_state(next_s, next_c, true)
		end
		return changed
	end
	if k.name == "delete" then
		local total = text.utf16_len(cur)
		if cursor >= total or #cur == 0 then
			return false
		end
		M.push_undo_entry(undo_stack, cur, cursor)
		local next_s, next_c, changed = text.delete_forward_utf16(cur, cursor)
		if changed then
			binding.set_state(next_s, next_c, true)
		end
		return changed
	end
	if k.name == "paste" and type(k.text) == "string" and k.text ~= "" then
		local ins = normalize_inserted_text(k.text, multiline)
		M.push_undo_entry(undo_stack, cur, cursor)
		local next_s, next_c = text.splice_utf16(cur, cursor, cursor, ins)
		binding.set_state(next_s, next_c, true)
		return true
	end
	if not k.ctrl and not k.meta and not k.alt and type(k.text) == "string" and k.text ~= "" then
		local ins = normalize_inserted_text(k.text, multiline)
		M.push_undo_entry(undo_stack, cur, cursor)
		local next_s, next_c = text.splice_utf16(cur, cursor, cursor, ins)
		binding.set_state(next_s, next_c, true)
		return true
	end
	return false
end

function M.apply_native_edit_to_binding(binding: InputBinding, ev: UiEvent)
	local multiline = (binding.multiline == true)
	local cur = binding.get_text()
	local cursor = binding.get_cursor()
	local from_u16 = if type(ev.from) == "number" then ev.from else cursor
	local to_u16 = if type(ev.to) == "number" then ev.to else from_u16
	local ins_raw = if type(ev.text) == "string" then ev.text else ""
	if from_u16 == to_u16 and ins_raw == "" then
		local next_c = if type(ev.cursor) == "number"
			then M.clamp_cursor(cur, ev.cursor)
			else M.clamp_cursor(cur, from_u16)
		binding.set_state(cur, next_c, false)
		return
	end
	local ins = normalize_inserted_text(ins_raw, multiline)
	M.push_undo_entry(binding.get_undo(), cur, cursor)
	local next_text, computed_cursor = text.splice_utf16(cur, from_u16, to_u16, ins)
	local next_c = if type(ev.cursor) == "number" then M.clamp_cursor(next_text, ev.cursor) else computed_cursor
	binding.set_state(next_text, next_c, true)
end

function M.apply_native_undo_to_binding(binding: InputBinding)
	local prev_text, prev_cursor = M.pop_undo_entry(binding.get_undo())
	if prev_text ~= nil and prev_cursor ~= nil then
		binding.set_state(prev_text, prev_cursor, true)
	end
end

-- ============================================================================
-- 2. 编辑层状态构造与盘面同步（SM01 元数据按需解析，dirty 文本不被盘面覆盖）
-- ============================================================================

local function get_editor_modal(st: BlockState): TaskEditorModalState?
	local m = st.active_modal
	if m ~= nil and m.kind == "task_editor" then
		return m
	end
	return nil
end

local function extract_card_notes(card: board_model.CardProjection): string
	if card.body == "" then
		return ""
	end
	return task_body.parse_body_metadata(card.body).notes
end

local function set_focus(st: BlockState, cx: BlockCx?, field: host_sync.FocusedField?, node_id: string?)
	st.focused_field = field
	st.search_focused = (field == "search-input")
	if cx ~= nil then
		if node_id ~= nil then
			cx:frame({ { "focus", node_id } })
		else
			cx:frame({ { "focus", host_sync.json_null() } })
		end
	end
end

local function dispatch_editor_mutation(
	st: BlockState,
	cx: BlockCx,
	id_key: string,
	_op_key: string,
	payload: { [string]: any },
	opts: {
		on_ack: ((ok: boolean, err: string?, conflict: boolean?) -> ())?,
	}?
)
	local res = host_sync.mutate_card_direct(st, id_key, payload :: any)
	host_sync.reload_from_memory(st, true)
	if res.ok then
		host_sync.sync_peers_after_board_change(st)
	end

	local cur_modal = get_editor_modal(st)
	if cur_modal ~= nil and cur_modal.id_key == id_key then
		if res.ok then
			cur_modal.save_status = "saved"
			cur_modal.save_error = nil
		else
			cur_modal.save_status = "error"
			cur_modal.save_error = res.err or "保存失败"
		end
	end
	if opts ~= nil and opts.on_ack ~= nil then
		opts.on_ack(res.ok, res.err, res.conflict == true)
	end
	cx:render()
end

local function submit_title_save(st: BlockState, cx: BlockCx, rollback_on_empty: boolean): boolean
	local modal = get_editor_modal(st)
	if modal == nil or not modal.title_dirty then
		return false
	end
	local clean = text.trim((modal.title_text:gsub("[\r\n]+", " ")))
	if clean == "" then
		if rollback_on_empty then
			local proj = st.projection or host_sync.compute_projection(st)
			local card = proj.cards_by_key[modal.id_key]
			local fallback = if card ~= nil then card.clean_title else ""
			modal.title_text = fallback
			modal.title_baseline = fallback
			modal.title_cursor = text.utf16_len(fallback)
			modal.title_dirty = false
			modal.title_error = nil
			host_sync.send_toast(st, cx, "warning", "标题不能为空", "已恢复原标题")
		else
			modal.title_error = "标题不能为空"
		end
		return false
	end

	modal.title_error = nil
	modal.title_autosave_gen += 1
	modal.title_save_token += 1
	local my_save_token = modal.title_save_token
	modal.title_saving = true
	local target_id = modal.id_key
	local expected_title = modal.title_baseline
	local had_conflict = false

	dispatch_editor_mutation(st, cx, target_id, "title", {
		clean_title = clean,
		expected_clean_title = expected_title,
	}, {
		on_ack = function(ok: boolean, err: string?, conflict: boolean?)
			local cur = get_editor_modal(st)
			if cur ~= nil and cur.id_key == target_id and cur.title_save_token == my_save_token then
				cur.title_saving = false
				if ok then
					cur.title_baseline = clean
					cur.title_dirty = false
					cur.title_save_error = nil
				elseif conflict then
					had_conflict = true
					local proj = st.projection
					local fresh = if proj ~= nil then proj.cards_by_key[target_id] else nil
					if fresh ~= nil then
						cur.title_text = fresh.clean_title
						cur.title_baseline = fresh.clean_title
						cur.title_cursor = text.utf16_len(fresh.clean_title)
					end
					cur.title_dirty = false
					cur.title_save_error = nil
					if cur.notes_save_error == nil then
						cur.save_status = "idle"
						cur.save_error = nil
					else
						cur.save_status = "error"
						cur.save_error = cur.notes_save_error
					end
					host_sync.send_toast(st, cx, "warning", "标题存在外部并发修改", err or "已刷新最新内容")
				else
					cur.title_save_error = err or "保存失败"
				end
			end
		end,
	})
	return not had_conflict
end

local function submit_notes_save(st: BlockState, cx: BlockCx): boolean
	local modal = get_editor_modal(st)
	if modal == nil or not modal.notes_dirty then
		return false
	end
	modal.notes_autosave_gen += 1
	modal.notes_save_token += 1
	local my_save_token = modal.notes_save_token
	modal.notes_saving = true
	local target_id = modal.id_key
	local next_notes = modal.notes_text
	local expected_notes = modal.notes_baseline
	local had_conflict = false

	dispatch_editor_mutation(st, cx, target_id, "notes", {
		notes = next_notes,
		expected_notes = expected_notes,
	}, {
		on_ack = function(ok: boolean, err: string?, conflict: boolean?)
			local cur = get_editor_modal(st)
			if cur ~= nil and cur.id_key == target_id and cur.notes_save_token == my_save_token then
				cur.notes_saving = false
				if ok then
					cur.notes_baseline = task_body.normalize_notes(next_notes)
					cur.notes_dirty = false
					cur.notes_save_error = nil
				elseif conflict then
					had_conflict = true
					local proj = st.projection
					local fresh = if proj ~= nil then proj.cards_by_key[target_id] else nil
					if fresh ~= nil then
						local disk_notes = extract_card_notes(fresh)
						cur.notes_text = disk_notes
						cur.notes_baseline = disk_notes
						cur.notes_cursor = text.utf16_len(disk_notes)
					end
					cur.notes_dirty = false
					cur.notes_save_error = nil
					if cur.title_save_error == nil and cur.title_error == nil then
						cur.save_status = "idle"
						cur.save_error = nil
					else
						cur.save_status = "error"
						cur.save_error = cur.title_save_error or cur.title_error
					end
					host_sync.send_toast(st, cx, "warning", "备注存在外部并发修改", err or "已刷新最新内容")
				else
					cur.notes_save_error = err or "保存失败"
				end
			end
		end,
	})
	return not had_conflict
end

local function schedule_title_autosave(st: BlockState, cx: BlockCx)
	local modal = get_editor_modal(st)
	if modal == nil then
		return
	end
	modal.title_autosave_gen += 1
	local gen = modal.title_autosave_gen
	local target_id = modal.id_key
	host_sync.schedule_timer(const.BOARD_AUTOSAVE_MS, function()
		if st.stopped then
			return
		end
		local cur = get_editor_modal(st)
		if cur == nil or cur.id_key ~= target_id or cur.title_autosave_gen ~= gen or not cur.title_dirty then
			return
		end
		if text.trim(cur.title_text) == "" then
			return
		end
		submit_title_save(st, cx, false)
		cx:render()
	end)
end

local function schedule_notes_autosave(st: BlockState, cx: BlockCx)
	local modal = get_editor_modal(st)
	if modal == nil then
		return
	end
	modal.notes_autosave_gen += 1
	local gen = modal.notes_autosave_gen
	local target_id = modal.id_key
	host_sync.schedule_timer(const.BOARD_AUTOSAVE_MS, function()
		if st.stopped then
			return
		end
		local cur = get_editor_modal(st)
		if cur == nil or cur.id_key ~= target_id or cur.notes_autosave_gen ~= gen or not cur.notes_dirty then
			return
		end
		submit_notes_save(st, cx)
		cx:render()
	end)
end

local function submit_auto_start_time_save(st: BlockState, cx: BlockCx, rollback_on_invalid: boolean): boolean
	local modal = get_editor_modal(st)
	if modal == nil or not modal.auto_start_time_dirty then
		return false
	end
	local raw = text.trim(modal.auto_start_time_text)
	if raw == "" then
		modal.auto_start_time_text = ""
		modal.auto_start_time_baseline = ""
		modal.auto_start_time_cursor = 0
		modal.auto_start_time_dirty = false
		modal.auto_start_time_error = nil
		dispatch_editor_mutation(st, cx, modal.id_key, "auto-start-time", {
			auto_start = true,
			auto_start_time = false,
		})
		return true
	end
	local norm = task_properties.normalize_auto_start_time(raw)
	if norm == nil then
		if rollback_on_invalid then
			modal.auto_start_time_text = modal.auto_start_time_baseline
			modal.auto_start_time_cursor = text.utf16_len(modal.auto_start_time_baseline)
			modal.auto_start_time_dirty = false
			modal.auto_start_time_error = nil
			host_sync.send_toast(st, cx, "warning", "自动启动时间格式无效", "须为 HH:MM（00:00–23:59），已恢复原值")
		else
			modal.auto_start_time_error = "时间格式须为 HH:MM（00:00–23:59）"
		end
		return false
	end
	modal.auto_start_time_text = norm
	modal.auto_start_time_baseline = norm
	modal.auto_start_time_cursor = text.utf16_len(norm)
	modal.auto_start_time_dirty = false
	modal.auto_start_time_error = nil
	dispatch_editor_mutation(st, cx, modal.id_key, "auto-start-time", {
		auto_start = true,
		auto_start_time = norm,
	})
	return true
end

function M.flush_dirty_text(st: BlockState, cx: BlockCx): boolean
	local modal = get_editor_modal(st)
	if modal == nil then
		return true
	end
	local all_clean = true
	if modal.title_dirty then
		if not submit_title_save(st, cx, true) then
			all_clean = false
		end
	end
	if modal.notes_dirty then
		if not submit_notes_save(st, cx) then
			all_clean = false
		end
	end
	if modal.auto_start_time_dirty then
		if not submit_auto_start_time_save(st, cx, true) then
			all_clean = false
		end
	end
	return all_clean
end

function M.open_editor(st: BlockState, cx: BlockCx, id_key: string, focus_title: boolean?): boolean
	local norm_id = id_key:lower()
	local proj = st.projection or host_sync.compute_projection(st)
	local card = proj.cards_by_key[norm_id]
	if card == nil then
		host_sync.reload_from_memory(st, true)
		proj = st.projection or host_sync.compute_projection(st)
		card = proj.cards_by_key[norm_id]
	end
	if card == nil then
		return false
	end

	local cur = get_editor_modal(st)
	if cur ~= nil then
		if cur.id_key == norm_id then
			if focus_title then
				set_focus(st, cx, "editor-title-input", "layer.modal-task-editor.editor-title-input")
			end
			return true
		end
		M.flush_dirty_text(st, cx)
	end

	st.selected_id = norm_id
	st.selection_cleared = false
	host_sync.sync_pane_selection_kv(st, false)

	local notes = extract_card_notes(card)
	local auto_time = card.auto_start_time or ""
	st.active_modal = {
		kind = "task_editor",
		id_key = norm_id,
		title_text = card.clean_title,
		title_baseline = card.clean_title,
		title_cursor = text.utf16_len(card.clean_title),
		title_undo = {},
		title_dirty = false,
		title_saving = false,
		title_save_token = 0,
		title_autosave_gen = 0,
		title_error = nil,
		title_save_error = nil,
		notes_text = notes,
		notes_baseline = notes,
		notes_cursor = text.utf16_len(notes),
		notes_undo = {},
		notes_dirty = false,
		notes_saving = false,
		notes_save_token = 0,
		notes_autosave_gen = 0,
		notes_save_error = nil,
		tag_text = "",
		tag_cursor = 0,
		tag_undo = {},
		tag_error = nil,
		due_open = false,
		due_month = nil,
		scheduled_open = false,
		scheduled_month = nil,
		start_open = false,
		start_month = nil,
		recurrence_open = false,
		auto_start_time_text = auto_time,
		auto_start_time_baseline = auto_time,
		auto_start_time_cursor = text.utf16_len(auto_time),
		auto_start_time_undo = {},
		auto_start_time_dirty = false,
		auto_start_time_error = nil,
		available_tags = host_sync.collect_available_tags(st),
		delete_confirm = false,
		deleting = false,
		save_status = "idle",
		save_error = nil,
	}

	if focus_title then
		set_focus(st, cx, "editor-title-input", "layer.modal-task-editor.editor-title-input")
	else
		set_focus(st, cx, nil, nil)
	end
	return true
end

function M.close_editor(st: BlockState, cx: BlockCx?)
	local modal = get_editor_modal(st)
	if modal == nil then
		return
	end
	if cx ~= nil then
		M.flush_dirty_text(st, cx)
	end
	modal.title_autosave_gen += 1
	modal.notes_autosave_gen += 1
	st.active_modal = nil
	if
		st.focused_field == "editor-title-input"
		or st.focused_field == "editor-notes-editor"
		or st.focused_field == "editor-tag-input"
		or st.focused_field == "editor-auto-start-time-input"
	then
		set_focus(st, cx, nil, nil)
	elseif cx ~= nil then
		cx:frame({ { "focus", host_sync.json_null() } })
	end
end

-- 磁盘刷新后无损对齐编辑层：仅当对应文本字段未处于 dirty/saving 时才同步最新盘面；卡片消失则自动关闭。
function M.sync_from_board(st: BlockState)
	local modal = get_editor_modal(st)
	if modal == nil then
		return
	end
	local proj = st.projection
	local card = if proj ~= nil then proj.cards_by_key[modal.id_key] else nil
	if card == nil then
		modal.title_autosave_gen += 1
		modal.notes_autosave_gen += 1
		st.active_modal = nil
		if
			st.focused_field == "editor-title-input"
			or st.focused_field == "editor-notes-editor"
			or st.focused_field == "editor-tag-input"
			or st.focused_field == "editor-auto-start-time-input"
		then
			st.focused_field = nil
			st.search_focused = false
		end
		return
	end
	if not modal.title_dirty and not modal.title_saving and modal.title_text ~= card.clean_title then
		modal.title_text = card.clean_title
		modal.title_baseline = card.clean_title
		modal.title_cursor = text.utf16_len(card.clean_title)
		modal.title_error = nil
	end
	if not modal.notes_dirty and not modal.notes_saving then
		local disk_notes = extract_card_notes(card)
		if modal.notes_text ~= disk_notes then
			modal.notes_text = disk_notes
			modal.notes_baseline = disk_notes
			modal.notes_cursor = text.utf16_len(disk_notes)
		end
	end
	if not modal.auto_start_time_dirty then
		local disk_time = card.auto_start_time or ""
		if modal.auto_start_time_text ~= disk_time then
			modal.auto_start_time_text = disk_time
			modal.auto_start_time_baseline = disk_time
			modal.auto_start_time_cursor = text.utf16_len(disk_time)
			modal.auto_start_time_error = nil
		end
	end
	modal.available_tags = host_sync.collect_available_tags(st)
end

-- ============================================================================
-- 3. 编辑层输入绑定、焦点切换与键盘处理
-- ============================================================================

function M.resolve_input_binding(st: BlockState, cx: BlockCx?, leaf: string): InputBinding?
	local modal = get_editor_modal(st)
	if modal == nil then
		return nil
	end
	if leaf == "editor-title-input" then
		return {
			multiline = false,
			get_text = function(): string
				return modal.title_text
			end,
			get_cursor = function(): number
				return M.clamp_cursor(modal.title_text, modal.title_cursor)
			end,
			get_undo = function(): { TextUndoEntry }
				return modal.title_undo
			end,
			set_state = function(next_text: string, next_cursor: number, mutated: boolean)
				modal.title_text = next_text
				modal.title_cursor = M.clamp_cursor(next_text, next_cursor)
				if mutated then
					modal.title_dirty = true
					modal.title_save_token += 1
					if text.trim(next_text) ~= "" then
						modal.title_error = nil
					end
					if cx ~= nil then
						schedule_title_autosave(st, cx)
					end
				end
			end,
		}
	elseif leaf == "editor-notes-editor" then
		return {
			multiline = true,
			get_text = function(): string
				return modal.notes_text
			end,
			get_cursor = function(): number
				return M.clamp_cursor(modal.notes_text, modal.notes_cursor)
			end,
			get_undo = function(): { TextUndoEntry }
				return modal.notes_undo
			end,
			set_state = function(next_text: string, next_cursor: number, mutated: boolean)
				modal.notes_text = next_text
				modal.notes_cursor = M.clamp_cursor(next_text, next_cursor)
				if mutated then
					modal.notes_dirty = true
					modal.notes_save_token += 1
					if cx ~= nil then
						schedule_notes_autosave(st, cx)
					end
				end
			end,
		}
	elseif leaf == "editor-tag-input" then
		return {
			multiline = false,
			get_text = function(): string
				return modal.tag_text
			end,
			get_cursor = function(): number
				return M.clamp_cursor(modal.tag_text, modal.tag_cursor)
			end,
			get_undo = function(): { TextUndoEntry }
				return modal.tag_undo
			end,
			set_state = function(next_text: string, next_cursor: number, mutated: boolean)
				modal.tag_text = next_text
				modal.tag_cursor = M.clamp_cursor(next_text, next_cursor)
				if mutated then
					modal.tag_error = nil
				end
			end,
		}
	elseif leaf == "editor-auto-start-time-input" then
		return {
			multiline = false,
			get_text = function(): string
				return modal.auto_start_time_text
			end,
			get_cursor = function(): number
				return M.clamp_cursor(modal.auto_start_time_text, modal.auto_start_time_cursor)
			end,
			get_undo = function(): { TextUndoEntry }
				return modal.auto_start_time_undo
			end,
			set_state = function(next_text: string, next_cursor: number, mutated: boolean)
				modal.auto_start_time_text = next_text
				modal.auto_start_time_cursor = M.clamp_cursor(next_text, next_cursor)
				if mutated then
					modal.auto_start_time_dirty = true
					modal.auto_start_time_error = nil
				end
			end,
		}
	end
	return nil
end

function M.on_blur_editor_field(
	st: BlockState,
	cx: BlockCx,
	prev_field: host_sync.FocusedField?,
	next_field: host_sync.FocusedField?
)
	if prev_field == next_field then
		return
	end
	if prev_field == "editor-title-input" then
		submit_title_save(st, cx, true)
	elseif prev_field == "editor-notes-editor" then
		submit_notes_save(st, cx)
	elseif prev_field == "editor-auto-start-time-input" then
		submit_auto_start_time_save(st, cx, false)
	end
end

local function submit_add_tag(st: BlockState, cx: BlockCx)
	local modal = get_editor_modal(st)
	if modal == nil then
		return
	end
	local clean = text.clean_tag_name(modal.tag_text)
	if not clean then
		modal.tag_error = "标签不能为空或包含空格"
		return
	end
	modal.tag_error = nil
	text.add_unique_tag(modal.available_tags, clean)

	modal.tag_text = ""
	modal.tag_cursor = 0
	modal.tag_undo = {}

	dispatch_editor_mutation(st, cx, modal.id_key, "tags", {
		tags_add = { clean },
	})
end

function M.handle_key(st: BlockState, k: Key, cx: BlockCx): boolean?
	local modal = get_editor_modal(st)
	if modal == nil then
		return nil
	end

	local focused = st.focused_field
	if focused == "editor-title-input" then
		if k.name == "escape" then
			submit_title_save(st, cx, true)
			set_focus(st, cx, nil, nil)
			return true
		end
		if k.name == "enter" then
			if submit_title_save(st, cx, false) or not modal.title_dirty then
				set_focus(st, cx, nil, nil)
			end
			return true
		end
		local b = M.resolve_input_binding(st, cx, "editor-title-input")
		return if b ~= nil then M.apply_key_to_binding(b, k) else false
	end

	if focused == "editor-notes-editor" then
		if k.name == "escape" then
			submit_notes_save(st, cx)
			set_focus(st, cx, nil, nil)
			return true
		end
		if k.name == "enter" then
			if k.meta or k.ctrl then
				submit_notes_save(st, cx)
				set_focus(st, cx, nil, nil)
				return true
			end
			M.push_undo_entry(modal.notes_undo, modal.notes_text, modal.notes_cursor)
			modal.notes_text, modal.notes_cursor =
				text.splice_utf16(modal.notes_text, modal.notes_cursor, modal.notes_cursor, "\n")
			modal.notes_dirty = true
			modal.notes_save_token += 1
			schedule_notes_autosave(st, cx)
			return true
		end
		local b = M.resolve_input_binding(st, cx, "editor-notes-editor")
		return if b ~= nil then M.apply_key_to_binding(b, k) else false
	end

	if focused == "editor-tag-input" then
		if k.name == "escape" then
			modal.tag_error = nil
			set_focus(st, cx, nil, nil)
			return true
		end
		if k.name == "enter" then
			submit_add_tag(st, cx)
			return true
		end
		local b = M.resolve_input_binding(st, cx, "editor-tag-input")
		return if b ~= nil then M.apply_key_to_binding(b, k) else false
	end

	if focused == "editor-auto-start-time-input" then
		if k.name == "escape" then
			submit_auto_start_time_save(st, cx, true)
			set_focus(st, cx, nil, nil)
			return true
		end
		if k.name == "enter" then
			if submit_auto_start_time_save(st, cx, false) or not modal.auto_start_time_dirty then
				set_focus(st, cx, nil, nil)
			end
			return true
		end
		local b = M.resolve_input_binding(st, cx, "editor-auto-start-time-input")
		return if b ~= nil then M.apply_key_to_binding(b, k) else false
	end

	-- 编辑层非输入态按键处理
	if k.name == "escape" then
		if modal.due_open or modal.scheduled_open or modal.start_open or modal.recurrence_open then
			modal.due_open = false
			modal.scheduled_open = false
			modal.start_open = false
			modal.recurrence_open = false
			return true
		end
		if modal.delete_confirm then
			modal.delete_confirm = false
			return true
		end
		M.close_editor(st, cx)
		return true
	end

	-- 日历/下拉展开或删除确认中消费上下方向键，防止误切卡；其余情况下交还 board_host 做非模态切卡
	if (modal.due_open or modal.scheduled_open or modal.start_open or modal.recurrence_open or modal.delete_confirm) and (k.name == "up" or k.name == "down" or k.name == "enter") then
		return true
	end
	return nil
end

-- ============================================================================
-- 4. 编辑层动作与日期事件分发
-- ============================================================================

function M.handle_date_toggle(st: BlockState, leaf: string, ev: UiEvent): boolean
	local modal = get_editor_modal(st)
	if modal == nil then
		return false
	end
	local is_open = if type(ev.collapsed) == "boolean" then (not ev.collapsed) else (ev.open == true)
	if leaf == "editor-due-date" then
		modal.due_open = is_open
		if modal.due_open then
			modal.scheduled_open = false
			modal.start_open = false
			modal.recurrence_open = false
		end
		return true
	elseif leaf == "editor-scheduled-date" then
		modal.scheduled_open = is_open
		if modal.scheduled_open then
			modal.due_open = false
			modal.start_open = false
			modal.recurrence_open = false
		end
		return true
	elseif leaf == "editor-start-date" then
		modal.start_open = is_open
		if modal.start_open then
			modal.due_open = false
			modal.scheduled_open = false
			modal.recurrence_open = false
		end
		return true
	end
	return false
end

function M.handle_date_month(st: BlockState, leaf: string, ev: UiEvent): boolean
	local modal = get_editor_modal(st)
	if modal == nil then
		return false
	end
	local month_val = if type(ev.value) == "string" and ev.value ~= "" then ev.value else nil
	if month_val == nil then
		return false
	end
	if leaf == "editor-due-date" then
		modal.due_month = month_val
		return true
	elseif leaf == "editor-scheduled-date" then
		modal.scheduled_month = month_val
		return true
	elseif leaf == "editor-start-date" then
		modal.start_month = month_val
		return true
	end
	return false
end

function M.handle_select_toggle(st: BlockState, leaf: string, ev: UiEvent): boolean
	local modal = get_editor_modal(st)
	if modal == nil then
		return false
	end
	if leaf == "editor-recurrence-weekday-select" then
		modal.recurrence_open = (ev.open == true)
		if modal.recurrence_open then
			modal.due_open = false
			modal.scheduled_open = false
			modal.start_open = false
		end
		return true
	end
	return false
end

function M.handle_select_change(st: BlockState, leaf: string, ev: UiEvent, cx: BlockCx): boolean
	local modal = get_editor_modal(st)
	if modal == nil then
		return false
	end
	if leaf ~= "editor-recurrence-weekday-select" then
		return false
	end
	modal.recurrence_open = false
	local picked = if type(ev.value) == "string" then text.trim(ev.value) else ""
	M.flush_dirty_text(st, cx)
	local proj = st.projection or host_sync.compute_projection(st)
	local card = proj.cards_by_key[modal.id_key]
	local cur = if card ~= nil then task_recurrence.parse_rule(card.recurrence) else nil
	local interval = if cur ~= nil and (cur.kind == "weekly" or cur.kind == "weekday") then cur.interval else 1
	local when_done = if cur ~= nil then cur.based_on_completion else false
	local next_rule: string? = nil
	if picked == "" then
		next_rule = task_recurrence.build_rule("weekly", interval, nil, when_done)
	else
		local dow = task_recurrence.dow_from_weekday_name(picked)
		if dow ~= nil then
			next_rule = task_recurrence.build_rule("weekday", interval, dow, when_done)
		end
	end
	if next_rule ~= nil then
		dispatch_editor_mutation(st, cx, modal.id_key, "recurrence", {
			recurrence = next_rule,
		})
	end
	return true
end

function M.handle_date_change(st: BlockState, leaf: string, ev: UiEvent, cx: BlockCx): boolean
	local modal = get_editor_modal(st)
	if modal == nil then
		return false
	end
	if leaf ~= "editor-due-date" and leaf ~= "editor-scheduled-date" and leaf ~= "editor-start-date" then
		return false
	end
	local kind: "due" | "sched" | "start" = if leaf == "editor-due-date"
		then "due"
		elseif leaf == "editor-scheduled-date" then "sched"
		else "start"
	if type(ev.month) == "string" and ev.month ~= "" and ev.value == nil then
		if kind == "due" then
			modal.due_month = ev.month
		elseif kind == "sched" then
			modal.scheduled_month = ev.month
		else
			modal.start_month = ev.month
		end
		return true
	end
	local picked = if type(ev.value) == "string" then text.trim(ev.value) else ""
	if kind == "due" then
		modal.due_open = false
	elseif kind == "sched" then
		modal.scheduled_open = false
	else
		modal.start_open = false
	end
	if picked == "" then
		if kind == "due" then
			host_drag.apply_due_action(st, cx, modal.id_key, "clear")
		elseif kind == "sched" then
			host_drag.apply_scheduled_action(st, cx, modal.id_key, "clear")
		else
			host_drag.apply_start_action(st, cx, modal.id_key, "clear")
		end
	elseif text.is_valid_date_yyyy_mm_dd(picked) then
		host_drag.apply_iso_date_action(st, cx, modal.id_key, kind, picked)
	end
	return true
end

function M.handle_action(st: BlockState, act: string, val: string, cx: BlockCx): boolean
	local modal = get_editor_modal(st)
	if modal == nil then
		return false
	end
	local id_key = modal.id_key

	if act == "editor-set-lane" then
		-- 单向 Done 门禁：普通泳道切换仅允许 4 个活跃泳道（含从 Done Reopen），绝不绕过 complete-task 直接切入 Done。
		if const.ACTIVE_LANES_SET[val] ~= true then
			return true
		end
		M.flush_dirty_text(st, cx)
		dispatch_editor_mutation(st, cx, id_key, "lane", { lane = val })
		return true
	elseif act == "editor-complete-task" then
		local proj = st.projection or host_sync.compute_projection(st)
		local card = proj.cards_by_key[id_key]
		if card == nil or card.is_done then
			return true
		end
		-- 先同步落盘脏标题/备注/时间，防止 `🔁` 续建读到旧正文；若保存报错或遇 CAS 冲突则暂缓完成，不作乐观 Done 覆写。
		if modal.title_dirty or modal.notes_dirty or modal.auto_start_time_dirty then
			modal.save_status = "idle"
			modal.save_error = nil
			local flushed_ok = M.flush_dirty_text(st, cx)
			local after_modal = get_editor_modal(st)
			if not flushed_ok then
				return true
			end
			if after_modal ~= nil and after_modal.id_key == id_key then
				if
					after_modal.title_dirty
					or after_modal.notes_dirty
					or after_modal.auto_start_time_dirty
					or after_modal.save_status == "error"
				then
					return true
				end
			end
		end
		st.selected_id = id_key
		host_sync.sync_pane_selection_kv(st, false)
		host_sync.send_window_action(st, cx, {
			op = "complete-task",
			id = id_key,
		})
		host_sync.schedule_fast_refresh(st, cx)
		return true
	elseif act == "editor-set-recurrence-mode" then
		modal.recurrence_open = false
		M.flush_dirty_text(st, cx)
		if val == "none" or val == "" then
			dispatch_editor_mutation(st, cx, id_key, "recurrence", {
				recurrence = false,
			})
			return true
		end
		local proj = st.projection or host_sync.compute_projection(st)
		local card = proj.cards_by_key[id_key]
		local cur = if card ~= nil then task_recurrence.parse_rule(card.recurrence) else nil
		local when_done = if cur ~= nil then cur.based_on_completion else false
		local next_rule: string? = nil
		if val == "daily" then
			if cur == nil or cur.kind ~= "daily" then
				next_rule = task_recurrence.build_rule("daily", 1, nil, when_done)
			end
		elseif val == "workday" then
			if cur == nil or cur.kind ~= "workday" then
				next_rule = task_recurrence.build_rule("workday", 1, nil, when_done)
			end
		elseif val == "weekly" then
			if cur == nil or (cur.kind ~= "weekly" and cur.kind ~= "weekday") then
				next_rule = task_recurrence.build_rule("weekly", 1, nil, when_done)
			end
		end
		if next_rule ~= nil then
			dispatch_editor_mutation(st, cx, id_key, "recurrence", {
				recurrence = next_rule,
			})
		end
		return true
	elseif act == "editor-recurrence-interval" then
		modal.recurrence_open = false
		M.flush_dirty_text(st, cx)
		local delta = tonumber(val)
		if delta == nil or delta == 0 then
			return true
		end
		local proj = st.projection or host_sync.compute_projection(st)
		local card = proj.cards_by_key[id_key]
		local cur = if card ~= nil then task_recurrence.parse_rule(card.recurrence) else nil
		if cur == nil or cur.kind == "workday" then
			return true
		end
		local next_n = math.max(1, math.min(task_recurrence.MAX_INTERVAL, cur.interval + math.floor(delta)))
		if next_n == cur.interval then
			return true
		end
		local next_rule = task_recurrence.build_rule(cur.kind, next_n, cur.target_dow, cur.based_on_completion)
		if next_rule ~= nil then
			dispatch_editor_mutation(st, cx, id_key, "recurrence", {
				recurrence = next_rule,
			})
		end
		return true
	elseif act == "editor-toggle-recurrence-when-done" then
		modal.recurrence_open = false
		M.flush_dirty_text(st, cx)
		local proj = st.projection or host_sync.compute_projection(st)
		local card = proj.cards_by_key[id_key]
		local cur = if card ~= nil then task_recurrence.parse_rule(card.recurrence) else nil
		if cur == nil then
			return true
		end
		local next_rule = task_recurrence.build_rule(cur.kind, cur.interval, cur.target_dow, not cur.based_on_completion)
		if next_rule ~= nil then
			dispatch_editor_mutation(st, cx, id_key, "recurrence", {
				recurrence = next_rule,
			})
		end
		return true
	elseif act == "editor-set-on-completion" then
		M.flush_dirty_text(st, cx)
		local next_val: (string | false)? = nil
		if val == "none" or val == "" then
			next_val = false
		elseif val == "keep" or val == "delete" then
			next_val = val
		end
		if next_val ~= nil then
			dispatch_editor_mutation(st, cx, id_key, "on-completion", {
				on_completion = next_val,
			})
		end
		return true
	elseif act == "editor-toggle-auto-start" then
		M.flush_dirty_text(st, cx)
		local proj = st.projection or host_sync.compute_projection(st)
		local card = proj.cards_by_key[id_key]
		local cur_on = (card ~= nil and card.auto_start == true)
		if cur_on then
			modal.auto_start_time_text = ""
			modal.auto_start_time_baseline = ""
			modal.auto_start_time_cursor = 0
			modal.auto_start_time_dirty = false
			modal.auto_start_time_error = nil
			if st.focused_field == "editor-auto-start-time-input" then
				set_focus(st, cx, nil, nil)
			end
			dispatch_editor_mutation(st, cx, id_key, "auto-start", {
				auto_start = false,
			})
		else
			dispatch_editor_mutation(st, cx, id_key, "auto-start", {
				auto_start = true,
			})
		end
		return true
	elseif act == "editor-clear-auto-start-time" then
		modal.auto_start_time_text = ""
		modal.auto_start_time_baseline = ""
		modal.auto_start_time_cursor = 0
		modal.auto_start_time_dirty = false
		modal.auto_start_time_error = nil
		dispatch_editor_mutation(st, cx, id_key, "auto-start-time", {
			auto_start = true,
			auto_start_time = false,
		})
		return true
	elseif act == "editor-set-priority" then
		local is_clear = (val == "clear")
		if not is_clear and const.PRIORITY_TO_EMOJI[val] == nil then
			return true
		end
		M.flush_dirty_text(st, cx)
		dispatch_editor_mutation(st, cx, id_key, "priority", {
			priority = if is_clear then false else val,
		})
		return true
	elseif act == "editor-due-offset" then
		modal.due_open = false
		host_drag.apply_due_action(st, cx, id_key, val)
		return true
	elseif act == "editor-due-clear" then
		modal.due_open = false
		host_drag.apply_due_action(st, cx, id_key, "clear")
		return true
	elseif act == "editor-sched-offset" then
		modal.scheduled_open = false
		host_drag.apply_scheduled_action(st, cx, id_key, val)
		return true
	elseif act == "editor-sched-clear" then
		modal.scheduled_open = false
		host_drag.apply_scheduled_action(st, cx, id_key, "clear")
		return true
	elseif act == "editor-start-offset" then
		modal.start_open = false
		host_drag.apply_start_action(st, cx, id_key, val)
		return true
	elseif act == "editor-start-clear" then
		modal.start_open = false
		host_drag.apply_start_action(st, cx, id_key, "clear")
		return true
	elseif act == "editor-toggle-tag" then
		local clean = text.clean_tag_name(val)
		if not clean then
			return true
		end
		local lower = clean:lower()
		local proj = st.projection or host_sync.compute_projection(st)
		local card = proj.cards_by_key[id_key]
		local existed = false
		if card ~= nil then
			for _, tg in ipairs(card.tags) do
				local c = text.clean_tag_name(tg)
				if c and c:lower() == lower then
					existed = true
					break
				end
			end
		end
		local tag_patch: { [string]: any } = if existed
			then { tags_remove = { clean } }
			else { tags_add = { clean } }
		dispatch_editor_mutation(st, cx, id_key, "tags", tag_patch)
		return true
	elseif act == "editor-add-tag" then
		submit_add_tag(st, cx)
		return true
	elseif act == "editor-clear-notes" then
		M.push_undo_entry(modal.notes_undo, modal.notes_text, modal.notes_cursor)
		modal.notes_text = ""
		modal.notes_cursor = 0
		modal.notes_dirty = true
		submit_notes_save(st, cx)
		return true
	elseif act == "editor-remove-session" then
		local sid = text.trim(val)
		if sid == "" then
			return true
		end
		dispatch_editor_mutation(st, cx, id_key, "rm-session-" .. sid, {
			session_link_remove = sid,
		})
		return true
	elseif act == "editor-pick-session" then
		host_sync.send_window_action(st, cx, {
			op = "pick-session-link",
			id = id_key,
		})
		host_sync.schedule_fast_refresh(st, cx)
		return true
	elseif act == "editor-retry-save" then
		M.flush_dirty_text(st, cx)
		return true
	elseif act == "editor-delete-request" then
		modal.delete_confirm = true
		return true
	elseif act == "editor-delete-cancel" then
		modal.delete_confirm = false
		return true
	elseif act == "editor-delete-confirm" then
		if modal.deleting then
			return true
		end
		modal.deleting = true
		modal.save_status = "saving"
		modal.save_error = nil
		local del_res = host_sync.delete_card_direct(st, id_key)
		local cur = get_editor_modal(st)
		if del_res.ok then
			if cur ~= nil and cur.id_key == id_key then
				cur.title_dirty = false
				cur.notes_dirty = false
				M.close_editor(st, cx)
			end
			host_sync.reload_from_memory(st, true)
			host_sync.sync_peers_after_board_change(st)
			if not del_res.not_found then
				host_sync.send_toast(
					st,
					cx,
					"success",
					"已删除任务: " .. tostring(del_res.task_label or id_key:upper()),
					del_res.card_title or ""
				)
			end
		elseif cur ~= nil and cur.id_key == id_key then
			cur.deleting = false
			cur.delete_confirm = false
			cur.save_status = "error"
			cur.save_error = del_res.err or "删除失败"
		end
		cx:render()
		return true
	end

	return false
end

function M.build_ui_state(
	st: BlockState,
	proj: board_model.BoardProjection
): board_view.TaskEditorUiState?
	local modal = get_editor_modal(st)
	if modal == nil then
		return nil
	end
	local card = proj.cards_by_key[modal.id_key]
	if card == nil then
		return nil
	end
	return {
		id_key = modal.id_key,
		card_id = card.id,
		lane = card.lane,
		is_done = card.is_done,
		priority = card.priority,
		due = card.due,
		due_open = modal.due_open,
		due_month = modal.due_month,
		scheduled = card.scheduled,
		scheduled_open = modal.scheduled_open,
		scheduled_month = modal.scheduled_month,
		start_date = card.start_date,
		start_open = modal.start_open,
		start_month = modal.start_month,
		on_completion = card.on_completion,
		recurrence = card.recurrence,
		recurrence_open = modal.recurrence_open,
		auto_start = card.auto_start,
		auto_start_time = card.auto_start_time,
		auto_start_time_input = modal.auto_start_time_text,
		auto_start_time_cursor = M.clamp_cursor(modal.auto_start_time_text, modal.auto_start_time_cursor),
		auto_start_time_error = modal.auto_start_time_error,
		title = modal.title_text,
		title_cursor = M.clamp_cursor(modal.title_text, modal.title_cursor),
		title_dirty = modal.title_dirty,
		title_error = modal.title_error,
		notes = modal.notes_text,
		notes_cursor = M.clamp_cursor(modal.notes_text, modal.notes_cursor),
		notes_dirty = modal.notes_dirty,
		tags = card.tags,
		available_tags = modal.available_tags,
		tag_input = modal.tag_text,
		tag_input_cursor = M.clamp_cursor(modal.tag_text, modal.tag_cursor),
		tag_error = modal.tag_error,
		session_links = card.session_links,
		session_states = card.session_states,
		starting_session = host_sync.is_starting_session(st, modal.id_key),
		delete_confirm = modal.delete_confirm,
		deleting = modal.deleting,
		save_status = modal.save_status,
		save_error = modal.save_error,
	}
end

return M
