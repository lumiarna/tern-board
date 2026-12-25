--!strict
-- Layer 4 (Host-only): 项目配置浮层（`layer.modal-config-editor`）状态机、文本输入绑定、校验、无损落盘与同 VM 热重载。

local config_form = require("../domain/config_form")
local host_edit = require("./board_host_edit")
local host_sync = require("./board_host_sync")
local board_config_view = require("./board_config_view")
local path_util = require("../domain/path_util")
local source_sync = require("../app/source_sync")
local text = require("../domain/text")

type BlockState = host_sync.BlockState
type ConfigEditorModalState = host_sync.ConfigEditorModalState
type TextUndoEntry = host_sync.TextUndoEntry

local M = {}

local function get_modal(st: BlockState): ConfigEditorModalState?
	if st.active_modal ~= nil and st.active_modal.kind == "config_editor" then
		return st.active_modal :: ConfigEditorModalState
	end
	return nil
end

local function compute_validation(
	st: BlockState,
	draft: config_form.ConfigFormDraft,
	check_disk_paths: boolean
): config_form.ValidationResult
	local p = host_sync.get_ports()
	return config_form.validate(draft, {
		root = st.project_root,
		home = p.home(),
		file_exists = if check_disk_paths then p.file_exists else nil,
		is_existing_dir = if check_disk_paths then p.is_existing_dir else nil,
	})
end

local function merge_preserved_path_warnings(
	prev: config_form.ValidationResult?,
	next_v: config_form.ValidationResult,
	editing_field: string?
)
	if prev == nil then
		return
	end
	local edit_sp_id = if editing_field then tonumber(editing_field:match("^cfg%-scan%-path%-(%d+)$")) else nil
	for id, msg in pairs(prev.scan_path_warnings) do
		if id ~= edit_sp_id and next_v.scan_path_warnings[id] == nil then
			next_v.scan_path_warnings[id] = msg
		end
	end
	if editing_field ~= "cfg-inbox-path" and next_v.inbox_path_warning == nil then
		next_v.inbox_path_warning = prev.inbox_path_warning
	end
	if editing_field ~= "cfg-agent-cwd" and next_v.agent_cwd_warning == nil then
		next_v.agent_cwd_warning = prev.agent_cwd_warning
	end
	local edit_ts_id = if editing_field then tonumber(editing_field:match("^cfg%-ts%-cwd%-(%d+)$")) else nil
	for id, msg in pairs(prev.tag_session_warnings) do
		if id ~= edit_ts_id and next_v.tag_session_warnings[id] == nil then
			next_v.tag_session_warnings[id] = msg
		end
	end
end

local function refresh_validation(
	st: BlockState,
	modal: ConfigEditorModalState,
	check_disk_paths: boolean,
	editing_field: string?
)
	local prev = modal.validation
	local next_v = compute_validation(st, modal.draft, check_disk_paths)
	if not check_disk_paths then
		merge_preserved_path_warnings(prev, next_v, editing_field)
	end
	modal.validation = next_v
	modal.dirty = config_form.is_dirty(modal.draft, modal.baseline) or modal.exclude_tag_input ~= ""
end

local function resolve_config_node_id(_modal: ConfigEditorModalState?, field_key: string): string?
	local root_prefix = "layer.modal-config-editor."

	local sp_id = field_key:match("^cfg%-scan%-path%-(%d+)$")
	if sp_id then
		return root_prefix .. "cfg-sec-sync.cfg-field-scan-paths.cfg-scan-row-" .. sp_id .. "." .. field_key
	end
	if field_key == "cfg-inbox-path" then
		return root_prefix .. "cfg-sec-sync.cfg-field-inbox.cfg-inbox-path"
	elseif field_key == "cfg-scan-interval" then
		return root_prefix .. "cfg-sec-sync.cfg-field-interval.cfg-scan-interval"
	elseif field_key == "cfg-default-tag" then
		return root_prefix .. "cfg-sec-sync.cfg-field-default-tag.cfg-default-tag"
	elseif field_key == "cfg-exclude-tag-input" then
		return root_prefix .. "cfg-sec-sync.cfg-field-exclude-tags.cfg-ex-tag-add-row.cfg-exclude-tag-input"
	elseif field_key == "cfg-agent-cwd" then
		return root_prefix .. "cfg-sec-agent.cfg-field-agent-cwd.cfg-agent-cwd"
	end
	local _, ts_id = field_key:match("^cfg%-ts%-(%a+)%-(%d+)$")
	if ts_id then
		return root_prefix .. "cfg-sec-agent.cfg-field-tag-sessions.cfg-ts-row-" .. ts_id .. "." .. field_key
	end
	return nil
end

local function focus_input(st: BlockState, cx: BlockCx?, field_key: string?, node_id: string?)
	st.search_focused = false
	st.focused_field = field_key
	if cx ~= nil and cx.frame then
		local resolved_id = node_id or (if field_key ~= nil then resolve_config_node_id(get_modal(st), field_key) else nil)
		if resolved_id ~= nil then
			pcall(function()
				cx:frame({ { "focus", resolved_id } })
			end)
		elseif field_key == nil then
			pcall(function()
				cx:frame({ { "focus", host_sync.json_null() } })
			end)
		end
	end
end

local function open_with_mode(st: BlockState, cx: BlockCx, is_locked: boolean, auto_focus: boolean)
	host_edit.flush_dirty_text(st, cx)
	local p = host_sync.get_ports()
	local norm_root = path_util.normalize(st.project_root)
	local cfg_path = path_util.config_in_cwd(norm_root)

	local raw_text: string? = nil
	local exists = if p.file_exists ~= nil then p.file_exists(cfg_path) else false
	if exists then
		local content, _ = p.read_text(cfg_path, 256 * 1024)
		raw_text = content
	end

	local decode_fn = p.json_decode or function(_s: string): any
		error("json_decode port not configured")
	end
	local loaded = config_form.from_raw_json(raw_text, decode_fn)
	local baseline = config_form.clone_draft(loaded.draft)
	local validation = compute_validation(st, loaded.draft, true)

	local modal: ConfigEditorModalState = {
		kind = "config_editor",
		locked = is_locked,
		config_path = cfg_path,
		status = loaded.status,
		parse_error = loaded.parse_error,
		raw_root = loaded.raw_root,
		empty_array_paths = loaded.empty_array_paths,
		draft = loaded.draft,
		baseline = baseline,
		cursors = {},
		undos = {},
		exclude_tag_input = "",
		exclude_tag_cursor = 0,
		exclude_tag_undo = {},
		exclude_tag_input_error = nil,
		validation = validation,
		dirty = false,
		saving = false,
		save_error = nil,
		close_confirm = false,
		overwrite_confirm = false,
		clean_done_plan = nil,
		clean_done_cleaning = false,
		clean_done_message = nil,
		clean_done_level = nil,
	}
	st.active_modal = modal

	if auto_focus then
		focus_input(st, cx, "cfg-inbox-path")
	end
end

function M.open(st: BlockState, cx: BlockCx)
	local is_locked = (st.missing_config == true or st.scan_paths_error ~= nil)
	local existing = get_modal(st)
	if existing ~= nil then
		if is_locked then
			focus_input(st, cx, "cfg-inbox-path")
		else
			M.request_close(st, cx, false)
		end
		return
	end
	open_with_mode(st, cx, is_locked, true)
end

function M.sync_inline_state(st: BlockState, cx: BlockCx)
	local is_locked = (st.missing_config == true or st.scan_paths_error ~= nil)
	local existing = get_modal(st)
	if is_locked then
		if existing == nil then
			open_with_mode(st, cx, true, false)
		else
			existing.locked = true
		end
	elseif existing ~= nil and existing.locked then
		st.active_modal = nil
		focus_input(st, cx, nil)
	end
end

function M.request_close(st: BlockState, cx: BlockCx, force: boolean?)
	local modal = get_modal(st)
	if modal == nil then
		return
	end
	if modal.saving or modal.clean_done_cleaning then
		return
	end
	if modal.locked and not force then
		modal.overwrite_confirm = false
		return
	end
	if not force and modal.dirty then
		modal.close_confirm = true
		modal.overwrite_confirm = false
		return
	end
	st.active_modal = nil
	focus_input(st, cx, nil)
end

function M.resolve_input_binding(st: BlockState, field_key: string?): host_edit.InputBinding?
	local modal = get_modal(st)
	if modal == nil or field_key == nil then
		return nil
	end

	local function ensure_undo(key: string): { TextUndoEntry }
		local u = modal.undos[key]
		if u == nil then
			u = {}
			modal.undos[key] = u
		end
		return u
	end

	local function make_binding(
		key: string,
		getter: () -> string,
		setter: (string) -> ()
	): host_edit.InputBinding
		return {
			multiline = false,
			get_text = getter,
			get_cursor = function(): number
				return host_edit.clamp_cursor(getter(), modal.cursors[key])
			end,
			get_undo = function(): { TextUndoEntry }
				return ensure_undo(key)
			end,
			set_state = function(next_text: string, next_cursor: number, mutated: boolean)
				setter(next_text)
				modal.cursors[key] = host_edit.clamp_cursor(next_text, next_cursor)
				if mutated then
					modal.save_error = nil
					modal.close_confirm = false
					modal.overwrite_confirm = false
					refresh_validation(st, modal, false, key)
				end
			end,
		}
	end

	if field_key == "cfg-inbox-path" then
		return make_binding(field_key, function() return modal.draft.inbox_path end, function(v) modal.draft.inbox_path = v end)
	elseif field_key == "cfg-scan-interval" then
		return make_binding(field_key, function() return modal.draft.scan_interval end, function(v) modal.draft.scan_interval = v end)
	elseif field_key == "cfg-default-tag" then
		return make_binding(field_key, function() return modal.draft.default_tag end, function(v) modal.draft.default_tag = v end)
	elseif field_key == "cfg-agent-cwd" then
		return make_binding(field_key, function() return modal.draft.agent_cwd end, function(v) modal.draft.agent_cwd = v end)
	elseif field_key == "cfg-exclude-tag-input" then
		return {
			multiline = false,
			get_text = function(): string
				return modal.exclude_tag_input
			end,
			get_cursor = function(): number
				return host_edit.clamp_cursor(modal.exclude_tag_input, modal.exclude_tag_cursor)
			end,
			get_undo = function(): { TextUndoEntry }
				return modal.exclude_tag_undo
			end,
			set_state = function(next_text: string, next_cursor: number, mutated: boolean)
				modal.exclude_tag_input = next_text
				modal.exclude_tag_cursor = host_edit.clamp_cursor(next_text, next_cursor)
				if mutated then
					modal.exclude_tag_input_error = nil
					modal.save_error = nil
					modal.close_confirm = false
					modal.dirty = config_form.is_dirty(modal.draft, modal.baseline) or modal.exclude_tag_input ~= ""
				end
			end,
		}
	end

	local sp_id_str = field_key:match("^cfg%-scan%-path%-(%d+)$")
	if sp_id_str then
		local sp_id = tonumber(sp_id_str)
		for _, row in ipairs(modal.draft.scan_paths) do
			if row.id == sp_id then
				return make_binding(field_key, function() return row.value end, function(v) row.value = v end)
			end
		end
	end

	local ts_col, ts_id_str = field_key:match("^cfg%-ts%-(%a+)%-(%d+)$")
	if ts_col and ts_id_str then
		local ts_id = tonumber(ts_id_str)
		for _, row in ipairs(modal.draft.tag_sessions) do
			if row.id == ts_id then
				if ts_col == "tag" then
					return make_binding(field_key, function() return row.tag end, function(v) row.tag = v end)
				elseif ts_col == "session" then
					return make_binding(field_key, function() return row.session end, function(v) row.session = v end)
				elseif ts_col == "cwd" then
					return make_binding(field_key, function() return row.cwd end, function(v) row.cwd = v end)
				end
			end
		end
	end

	return nil
end

function M.is_config_field_key(leaf: string?): boolean
	if type(leaf) ~= "string" then
		return false
	end
	return leaf:sub(1, 4) == "cfg-"
end

function M.on_blur_field(st: BlockState, prev_field: string?, next_field: string?)
	local modal = get_modal(st)
	if modal == nil or prev_field == nil or prev_field == next_field then
		return
	end
	if M.is_config_field_key(prev_field) then
		refresh_validation(st, modal, true)
	end
end

local function add_exclude_tag_from_input(st: BlockState, modal: ConfigEditorModalState): boolean
	local raw = text.trim(modal.exclude_tag_input)
	if raw == "" then
		return false
	end
	local key = text.normalize_tag_key(raw)
	if not key then
		modal.exclude_tag_input_error = "标签不能包含空格"
		return false
	end
	for _, existing in ipairs(modal.draft.exclude_tags) do
		local ek = text.normalize_tag_key(existing)
		if ek == key then
			modal.exclude_tag_input = ""
			modal.exclude_tag_cursor = 0
			modal.exclude_tag_input_error = nil
			refresh_validation(st, modal, false)
			return true
		end
	end
	local formatted = if raw:sub(1, 1) == "#" then raw else "#" .. raw
	table.insert(modal.draft.exclude_tags, formatted)
	modal.exclude_tag_input = ""
	modal.exclude_tag_cursor = 0
	modal.exclude_tag_input_error = nil
	modal.save_error = nil
	modal.close_confirm = false
	refresh_validation(st, modal, false)
	return true
end

local function request_clean_done(st: BlockState, modal: ConfigEditorModalState)
	if modal.locked or modal.status == "corrupt" or modal.saving or modal.clean_done_cleaning then
		return
	end
	local p = host_sync.get_ports()
	if p.plan_clean_done_direct == nil or p.execute_clean_done_direct == nil then
		modal.clean_done_plan = nil
		modal.clean_done_level = "error"
		modal.clean_done_message = "清理端口未配置"
		return
	end

	modal.clean_done_plan = nil
	modal.clean_done_message = nil
	modal.clean_done_level = nil

	local plan, plan_err = p.plan_clean_done_direct(st.pid, st.project_root, host_sync.make_live_session_checker())
	if not plan then
		modal.clean_done_level = "error"
		modal.clean_done_message = tostring(plan_err or "计算清理计划失败")
		return
	end

	if plan.blocked_incomplete_scan then
		modal.clean_done_level = "warning"
		modal.clean_done_message = "当前尚未完成完整扫描，暂禁止清理；请先在看板点击「同步」。"
		return
	end

	local skip_summary = board_config_view.format_clean_done_skip_summary(plan)
	if #plan.candidates == 0 then
		modal.clean_done_level = "info"
		if plan.skipped_unknown_source > 0 or plan.skipped_duplicate_id > 0 then
			modal.clean_done_message = "暂无可清理的已完成任务（" .. skip_summary .. "），请先在看板点击「同步」。"
		elseif skip_summary ~= "" then
			modal.clean_done_message = "暂无可清理的已完成任务（" .. skip_summary .. "）。"
		else
			modal.clean_done_message = string.format(
				"无需清理：「已完成」泳道中没有 30 天前完成的任务（截止 %s）。",
				plan.cutoff_date
			)
		end
		return
	end

	modal.clean_done_plan = plan
end

local function confirm_clean_done(st: BlockState, cx: BlockCx, modal: ConfigEditorModalState)
	if modal.locked or modal.status == "corrupt" or modal.saving or modal.clean_done_cleaning then
		return
	end
	local plan = modal.clean_done_plan
	if plan == nil then
		return
	end
	local p = host_sync.get_ports()
	if p.execute_clean_done_direct == nil then
		modal.clean_done_plan = nil
		modal.clean_done_level = "error"
		modal.clean_done_message = "清理端口未配置"
		return
	end

	local skip_summary = board_config_view.format_clean_done_skip_summary(plan)
	modal.clean_done_cleaning = true
	modal.clean_done_message = nil
	modal.clean_done_level = nil

	p.execute_clean_done_direct(st.pid, st.project_root, plan, function(res)
		modal.clean_done_cleaning = false
		modal.clean_done_plan = nil

		if res.stale then
			local detail = "确认期间看板或关联会话状态发生变更，请重新点击「清理已完成任务」。"
			modal.clean_done_level = "warning"
			modal.clean_done_message = "待清理任务已变化，已中止清理：" .. detail
			host_sync.send_toast(st, cx, "warning", "待清理任务已变化，已中止清理", detail)
		elseif res.deleted_count > 0 and res.failed_count == 0 then
			local detail = if skip_summary ~= "" then skip_summary else "已直接删除 Markdown 源文档中的对应任务"
			modal.clean_done_level = "success"
			modal.clean_done_message = string.format("已清理 %d 条已完成任务（%s）", res.deleted_count, detail)
			host_sync.send_toast(st, cx, "success", string.format("已清理 %d 条已完成任务", res.deleted_count), detail)
		elseif res.deleted_count > 0 and res.failed_count > 0 then
			local err_detail = res.errors[1] or "部分源任务删除失败"
			if skip_summary ~= "" then
				err_detail = skip_summary .. "；" .. err_detail
			end
			modal.clean_done_level = "warning"
			modal.clean_done_message = string.format(
				"已清理 %d 条，%d 条失败：%s",
				res.deleted_count,
				res.failed_count,
				err_detail
			)
			host_sync.send_toast(
				st,
				cx,
				"warning",
				string.format("已清理 %d 条，%d 条失败", res.deleted_count, res.failed_count),
				err_detail
			)
		else
			local err_detail = res.errors[1] or "未知错误"
			modal.clean_done_level = "error"
			modal.clean_done_message = "清理已完成任务失败：" .. err_detail
			host_sync.send_toast(st, cx, "error", "清理已完成任务失败", err_detail)
		end

		host_sync.reload_from_memory(st, true)
		host_sync.notify_peers_from_sync_host(st.pid)
		pcall(function()
			cx:render()
		end)
	end, function(_target_cx)
		return host_sync.make_live_session_checker()
	end)
end

local function execute_save(st: BlockState, cx: BlockCx, modal: ConfigEditorModalState, allow_overwrite_corrupt: boolean)
	if modal.saving or modal.clean_done_cleaning then
		return
	end
	if modal.exclude_tag_input ~= "" then
		if not add_exclude_tag_from_input(st, modal) then
			return
		end
	end
	refresh_validation(st, modal, true)
	if modal.validation.has_errors then
		modal.overwrite_confirm = false
		return
	end
	if modal.status == "corrupt" and not allow_overwrite_corrupt then
		modal.overwrite_confirm = true
		return
	end

	local p = host_sync.get_ports()
	if p.write_text == nil then
		modal.save_error = "写入端口未配置"
		return
	end

	modal.saving = true
	modal.save_error = nil
	modal.overwrite_confirm = false

	local norm_root = path_util.normalize(st.project_root)
	local base_raw = if modal.status == "ok" then modal.raw_root else nil
	local merged = config_form.build_merged_table(modal.draft, base_raw, norm_root, p.home())
	local empty_arrs = if modal.status == "ok" then modal.empty_array_paths else nil
	local encoded = config_form.encode_json(merged, empty_arrs)

	local ok_w, err_w = p.write_text(modal.config_path, encoded)
	if not ok_w then
		modal.saving = false
		modal.save_error = tostring(err_w or "写入配置文件失败")
		return
	end

	if p.reload_project_config ~= nil then
		local ok_r, err_r = p.reload_project_config(norm_root)
		if not ok_r then
			modal.saving = false
			modal.save_error = tostring(err_r or "配置热重载失败")
			return
		end
	end

	modal.saving = false
	st.active_modal = nil
	focus_input(st, cx, nil)

	host_sync.reload_from_memory(st, true)
	if not st.missing_config and st.scan_paths_error == nil and p.trigger_scan_direct ~= nil then
		p.trigger_scan_direct(st.pid, st.project_root, function()
			host_sync.reload_from_memory(st, true)
			cx:render()
		end)
	end
	host_sync.notify_peers_from_sync_host(st.pid)
end

function M.handle_key(st: BlockState, k: Key, cx: BlockCx): boolean
	local modal = get_modal(st)
	if modal == nil then
		return false
	end
	if k.name == "escape" then
		if modal.close_confirm then
			modal.close_confirm = false
			return true
		end
		if modal.overwrite_confirm then
			modal.overwrite_confirm = false
			return true
		end
		if modal.clean_done_plan ~= nil then
			if not modal.clean_done_cleaning then
				modal.clean_done_plan = nil
			end
			return true
		end
		M.request_close(st, cx, false)
		return true
	end
	if k.name == "enter" and not k.shift and not k.ctrl and not k.meta and not k.alt then
		if st.focused_field == "cfg-exclude-tag-input" then
			add_exclude_tag_from_input(st, modal)
			return true
		end
	end
	local binding = M.resolve_input_binding(st, st.focused_field)
	if binding ~= nil then
		return host_edit.apply_key_to_binding(binding, k)
	end
	return false
end

function M.handle_action(st: BlockState, act: string, val: string, cx: BlockCx): boolean
	if act == "open-config-editor" then
		M.open(st, cx)
		return true
	end

	local modal = get_modal(st)
	if modal == nil then
		return false
	end

	if act == "config-close" then
		M.request_close(st, cx, false)
		return true
	elseif act == "config-cancel-close" then
		modal.close_confirm = false
		return true
	elseif act == "config-discard-close" then
		M.request_close(st, cx, true)
		return true
	elseif act == "config-focus" then
		if val ~= "" then
			focus_input(st, cx, val)
		end
		return true
	elseif act == "config-add-scan-path" then
		local id = modal.draft.next_row_id
		modal.draft.next_row_id += 1
		table.insert(modal.draft.scan_paths, { id = id, value = "" })
		modal.close_confirm = false
		refresh_validation(st, modal, true)
		focus_input(st, cx, "cfg-scan-path-" .. tostring(id))
		return true
	elseif act == "config-remove-scan-path" then
		local id = tonumber(val)
		if id ~= nil and #modal.draft.scan_paths > 1 then
			for i, row in ipairs(modal.draft.scan_paths) do
				if row.id == id then
					table.remove(modal.draft.scan_paths, i)
					break
				end
			end
			modal.close_confirm = false
			refresh_validation(st, modal, true)
		end
		return true
	elseif act == "config-add-exclude-tag" then
		add_exclude_tag_from_input(st, modal)
		return true
	elseif act == "config-remove-exclude-tag" then
		local idx = tonumber(val)
		if idx ~= nil and idx >= 1 and idx <= #modal.draft.exclude_tags then
			table.remove(modal.draft.exclude_tags, idx)
			modal.close_confirm = false
			refresh_validation(st, modal, false)
		end
		return true
	elseif act == "config-add-tag-session" then
		local id = modal.draft.next_row_id
		modal.draft.next_row_id += 1
		table.insert(modal.draft.tag_sessions, { id = id, tag = "", session = "", cwd = "" })
		modal.close_confirm = false
		refresh_validation(st, modal, true)
		focus_input(st, cx, "cfg-ts-tag-" .. tostring(id))
		return true
	elseif act == "config-remove-tag-session" then
		local id = tonumber(val)
		if id ~= nil then
			for i, row in ipairs(modal.draft.tag_sessions) do
				if row.id == id then
					table.remove(modal.draft.tag_sessions, i)
					break
				end
			end
			modal.close_confirm = false
			refresh_validation(st, modal, true)
		end
		return true
	elseif act == "config-save" then
		execute_save(st, cx, modal, false)
		return true
	elseif act == "config-request-overwrite" then
		refresh_validation(st, modal, true)
		if not modal.validation.has_errors then
			modal.overwrite_confirm = true
		end
		return true
	elseif act == "config-cancel-overwrite" then
		modal.overwrite_confirm = false
		return true
	elseif act == "config-confirm-overwrite" then
		execute_save(st, cx, modal, true)
		return true
	elseif act == "config-clean-done-request" then
		request_clean_done(st, modal)
		return true
	elseif act == "config-clean-done-cancel" then
		if not modal.clean_done_cleaning then
			modal.clean_done_plan = nil
		end
		return true
	elseif act == "config-clean-done-confirm" then
		confirm_clean_done(st, cx, modal)
		return true
	end

	return false
end

function M.build_ui_state(st: BlockState): board_config_view.ConfigEditorUiState?
	local modal = get_modal(st)
	if modal == nil then
		return nil
	end
	return {
		locked = modal.locked,
		focused_field = st.focused_field,
		config_path = modal.config_path,
		status = modal.status,
		parse_error = modal.parse_error,
		draft = modal.draft,
		cursors = modal.cursors,
		exclude_tag_input = modal.exclude_tag_input,
		exclude_tag_cursor = host_edit.clamp_cursor(modal.exclude_tag_input, modal.exclude_tag_cursor),
		exclude_tag_input_error = modal.exclude_tag_input_error,
		validation = modal.validation,
		dirty = modal.dirty,
		saving = modal.saving,
		save_error = modal.save_error,
		close_confirm = modal.close_confirm,
		overwrite_confirm = modal.overwrite_confirm,
		clean_done_plan = modal.clean_done_plan,
		clean_done_cleaning = modal.clean_done_cleaning,
		clean_done_message = modal.clean_done_message,
		clean_done_level = modal.clean_done_level,
	}
end

return M
