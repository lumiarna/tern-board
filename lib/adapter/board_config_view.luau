--!strict
-- Layer 4 (Host-only): 项目配置浮层（`.tern/mdboard.json` 可视化编辑）纯视图渲染器（零 `tern.*` 耦合，可离线单测）。

local config_form = require("../domain/config_form")
local board_cards = require("./board_cards")
local source_sync = require("../app/source_sync")
local text = require("../domain/text")

local M = {}

local with_props = board_cards.with_props

local function resolve_cursor(s: string, raw_cursor: number?): number
	local max_c = text.utf16_len(s)
	if type(raw_cursor) ~= "number" then
		return max_c
	end
	return math.max(0, math.min(max_c, raw_cursor))
end

export type ConfigEditorUiState = {
	locked: boolean?,
	focused_field: string?,
	config_path: string,
	status: config_form.LoadStatus,
	parse_error: string?,
	draft: config_form.ConfigFormDraft,
	cursors: { [string]: number },
	exclude_tag_input: string,
	exclude_tag_cursor: number?,
	exclude_tag_input_error: string?,
	validation: config_form.ValidationResult,
	dirty: boolean,
	saving: boolean,
	save_error: string?,
	close_confirm: boolean,
	overwrite_confirm: boolean,
	clean_done_plan: source_sync.CleanDonePlan?,
	clean_done_cleaning: boolean?,
	clean_done_message: string?,
	clean_done_level: ("info" | "success" | "warning" | "error")?,
}

local function cursor_if_focused(
	state: ConfigEditorUiState,
	field_key: string,
	s: string,
	raw_cursor: number?
): number?
	if state.focused_field ~= field_key then
		return nil
	end
	return resolve_cursor(s, raw_cursor)
end

local function section_group(ui: any, key: string, title: string, nodes: { any }, extra_role: string?): any
	local children: { any } = {
		with_props(ui.text({ ui.span(title, "strong") }), { role = "board.cfg-section-head" }),
	}
	for _, n in ipairs(nodes) do
		table.insert(children, n)
	end
	local role = if extra_role ~= nil
		then ("board.ed-group board.cfg-section " .. extra_role)
		else "board.ed-group board.cfg-section"
	return ui.node("col", { key = key, role = role }, children)
end

local function field_group(
	ui: any,
	key: string,
	label: string,
	nodes: { any },
	code_key: string?,
	required: boolean?
): any
	local head_items: { any } = {
		with_props(ui.text({ ui.span(label, nil) }), { role = "board.cfg-field-title" }),
	}
	if code_key ~= nil and code_key ~= "" then
		table.insert(
			head_items,
			with_props(ui.text({ ui.span(code_key, "muted") }), { role = "board.cfg-field-key" })
		)
	end
	if required == true then
		table.insert(
			head_items,
			with_props(ui.text({ ui.span("必填", "accent") }), { role = "board.cfg-field-req" })
		)
	end
	local children: { any } = {
		with_props(ui.row(head_items), { role = "board.cfg-field-label" }),
	}
	for _, n in ipairs(nodes) do
		table.insert(children, n)
	end
	return ui.node("col", { key = key, role = "board.cfg-field" }, children)
end

local function build_scan_paths_field(ui: any, state: ConfigEditorUiState): any
	local rows: { any } = {}
	local can_remove = #state.draft.scan_paths > 1
	for _, row in ipairs(state.draft.scan_paths) do
		local input_key = "cfg-scan-path-" .. tostring(row.id)
		local row_items: { any } = {
			ui.node("input", {
				key = input_key,
				role = "board.cfg-input-grow",
				text = row.value,
				cursor = cursor_if_focused(state, input_key, row.value, state.cursors[input_key]),
				placeholder = "留空仅扫描收件箱；可填 ~/Notes/projects 或 ./docs/tasks.md",
			}),
		}
		if can_remove then
			table.insert(
				row_items,
				ui.button("", {
					key = "cfg-rm-scan-path-" .. tostring(row.id),
					icon = "x",
					size = "sm",
					variant = "quiet",
					title = "删除该扫描路径",
					actions = { click = "config-remove-scan-path=" .. tostring(row.id) },
				})
			)
		end
		local row_nodes: { any } = {
			with_props(ui.row(row_items), {
				key = "cfg-scan-row-" .. tostring(row.id),
				role = "board.cfg-list-row",
			}),
		}
		local r_err = state.validation.scan_path_errors[row.id]
		local r_warn = state.validation.scan_path_warnings[row.id]
		if r_err ~= nil then
			table.insert(row_nodes, ui.text({ ui.span(r_err, "error") }))
		elseif r_warn ~= nil then
			table.insert(row_nodes, ui.text({ ui.span("⚠ " .. r_warn, "warning") }))
		end
		table.insert(rows, ui.col(row_nodes))
	end

	table.insert(
		rows,
		with_props(
			ui.row({
				ui.button("添加路径", {
					key = "cfg-add-scan-path",
					icon = "plus",
					size = "sm",
					variant = "default",
					actions = { click = "config-add-scan-path" },
				}),
			}),
			{ key = "cfg-scan-paths-actions", role = "board.cfg-inline-actions" }
		)
	)
	if state.validation.scan_paths_error ~= nil then
		table.insert(rows, ui.text({ ui.span(state.validation.scan_paths_error, "error") }))
	end
	return field_group(ui, "cfg-field-scan-paths", "扫描路径", rows, "sync.scan_paths")
end

local function build_exclude_tags_field(ui: any, state: ConfigEditorUiState): any
	local nodes: { any } = {}
	if #state.draft.exclude_tags > 0 then
		local chips: { any } = {}
		for i, tag in ipairs(state.draft.exclude_tags) do
			table.insert(
				chips,
				ui.button(tag .. " ×", {
					key = "cfg-ex-tag-" .. tostring(i),
					size = "sm",
					variant = "default",
					title = "移除排除标签 " .. tag,
					actions = { click = "config-remove-exclude-tag=" .. tostring(i) },
				})
			)
		end
		table.insert(
			nodes,
			with_props(ui.row(chips), { key = "cfg-ex-tags-chips", role = "board.ed-wrap-row" })
		)
	end

	table.insert(
		nodes,
		with_props(
			ui.row({
				ui.node("input", {
					key = "cfg-exclude-tag-input",
					role = "board.cfg-input-grow",
					text = state.exclude_tag_input,
					cursor = cursor_if_focused(state, "cfg-exclude-tag-input", state.exclude_tag_input, state.exclude_tag_cursor),
					placeholder = "输入标签后回车添加（如 #archive 或 #client/*）",
				}),
				ui.button("添加", {
					key = "cfg-exclude-tag-add",
					size = "sm",
					variant = "default",
					actions = { click = "config-add-exclude-tag" },
				}),
			}),
			{ key = "cfg-ex-tag-add-row", role = "board.cfg-list-row" }
		)
	)

	if state.exclude_tag_input_error ~= nil then
		table.insert(nodes, ui.text({ ui.span(state.exclude_tag_input_error, "error") }))
	elseif state.validation.exclude_tags_error ~= nil then
		table.insert(nodes, ui.text({ ui.span(state.validation.exclude_tags_error, "error") }))
	elseif state.validation.exclude_tags_warning ~= nil then
		table.insert(nodes, ui.text({ ui.span("⚠ " .. state.validation.exclude_tags_warning, "warning") }))
	end
	return field_group(ui, "cfg-field-exclude-tags", "排除标签", nodes, "sync.exclude_tags")
end

local function build_tag_sessions_field(ui: any, state: ConfigEditorUiState): any
	local rows: { any } = {}
	for _, row in ipairs(state.draft.tag_sessions) do
		local tag_key = "cfg-ts-tag-" .. tostring(row.id)
		local sess_key = "cfg-ts-session-" .. tostring(row.id)
		local cwd_key = "cfg-ts-cwd-" .. tostring(row.id)
		local row_items: { any } = {
			ui.node("input", {
				key = tag_key,
				role = "board.cfg-ts-tag",
				text = row.tag,
				cursor = cursor_if_focused(state, tag_key, row.tag, state.cursors[tag_key]),
				placeholder = "#标签",
			}),
			ui.node("input", {
				key = sess_key,
				role = "board.cfg-ts-session",
				text = row.session,
				cursor = cursor_if_focused(state, sess_key, row.session, state.cursors[sess_key]),
				placeholder = "Session 名称",
			}),
			ui.node("input", {
				key = cwd_key,
				role = "board.cfg-ts-cwd",
				text = row.cwd,
				cursor = cursor_if_focused(state, cwd_key, row.cwd, state.cursors[cwd_key]),
				placeholder = "工作目录（如 ~/repo）",
			}),
			ui.button("", {
				key = "cfg-rm-ts-" .. tostring(row.id),
				icon = "x",
				size = "sm",
				variant = "quiet",
				title = "删除该标签路由",
				actions = { click = "config-remove-tag-session=" .. tostring(row.id) },
			}),
		}

		local row_nodes: { any } = {
			with_props(ui.row(row_items), {
				key = "cfg-ts-row-" .. tostring(row.id),
				role = "board.cfg-ts-row",
			}),
		}
		local r_err = state.validation.tag_session_errors[row.id]
		if r_err ~= nil then
			local err_parts: { string } = {}
			if r_err.tag then
				table.insert(err_parts, "标签：" .. r_err.tag)
			end
			if r_err.session then
				table.insert(err_parts, "Session：" .. r_err.session)
			end
			if r_err.cwd then
				table.insert(err_parts, "工作目录：" .. r_err.cwd)
			end
			if #err_parts > 0 then
				table.insert(row_nodes, ui.text({ ui.span(table.concat(err_parts, "；"), "error") }))
			end
		elseif state.validation.tag_session_warnings[row.id] ~= nil then
			table.insert(
				row_nodes,
				ui.text({ ui.span("⚠ " .. state.validation.tag_session_warnings[row.id], "warning") })
			)
		end
		table.insert(rows, ui.col(row_nodes))
	end

	table.insert(
		rows,
		with_props(
			ui.row({
				ui.button("添加路由", {
					key = "cfg-add-tag-session",
					icon = "plus",
					size = "sm",
					variant = "default",
					actions = { click = "config-add-tag-session" },
				}),
			}),
			{ key = "cfg-ts-actions", role = "board.cfg-inline-actions" }
		)
	)
	if state.validation.tag_sessions_conflict_error ~= nil then
		table.insert(rows, ui.text({ ui.span(state.validation.tag_sessions_conflict_error, "error") }))
	end
	return field_group(ui, "cfg-field-tag-sessions", "标签路由", rows, "agent.tag_sessions")
end

function M.format_clean_done_skip_summary(plan: source_sync.CleanDonePlan): string
	if plan.total_skipped_protected <= 0 then
		return ""
	end
	local parts: { string } = {}
	if plan.skipped_live_pane > 0 then
		table.insert(parts, string.format("活跃会话 %d", plan.skipped_live_pane))
	end
	if plan.skipped_unknown_source > 0 then
		table.insert(parts, string.format("路径未知 %d", plan.skipped_unknown_source))
	end
	if plan.skipped_duplicate_id > 0 then
		table.insert(parts, string.format("重复 ID %d", plan.skipped_duplicate_id))
	end
	return string.format("跳过 %d 条（%s）", plan.total_skipped_protected, table.concat(parts, " / "))
end

local function build_maintenance_section(ui: any, state: ConfigEditorUiState): any
	local is_cleaning = (state.clean_done_cleaning == true)
	local nodes: { any } = {
		ui.text({
			ui.span(
				"永久删除「已完成」泳道中 30 天前完成的源任务（自动跳过活跃会话与冲突任务，删除不可恢复）。",
				"muted"
			),
		}),
	}

	local plan = state.clean_done_plan
	if plan ~= nil then
		local skip_summary = M.format_clean_done_skip_summary(plan)
		local confirm_text = string.format(
			"确认永久删除 %d 条 30 天前完成的任务（截止 %s）？直接删除 Markdown 源文档中的对应任务行与正文，操作不可恢复。",
			#plan.candidates,
			plan.cutoff_date
		)
		local confirm_nodes: { any } = {
			ui.text({ ui.span(confirm_text, "error") }),
		}
		if skip_summary ~= "" then
			table.insert(confirm_nodes, ui.text({ ui.span("将自动保护并" .. skip_summary, "muted") }))
		end
		table.insert(
			confirm_nodes,
			with_props(
				ui.row({
					ui.button("取消", {
						key = "cfg-clean-done-cancel",
						size = "sm",
						variant = "default",
						disabled = is_cleaning,
						actions = { click = "config-clean-done-cancel" },
					}),
					ui.button(
						if is_cleaning
							then "清理中…"
							else string.format("确认永久删除 %d 条", #plan.candidates),
						{
							key = "cfg-clean-done-confirm",
							size = "sm",
							variant = "danger",
							disabled = is_cleaning,
							actions = { click = "config-clean-done-confirm" },
						}
					),
				}),
				{ key = "cfg-clean-done-confirm-actions", role = "board.cfg-inline-actions" }
			)
		)
		table.insert(
			nodes,
			ui.node("col", { key = "cfg-clean-done-confirm-box", role = "board.cfg-clean-confirm" }, confirm_nodes)
		)
	else
		table.insert(
			nodes,
			with_props(
				ui.row({
					ui.button(if is_cleaning then "清理中…" else "清理已完成任务", {
						key = "cfg-clean-done",
						icon = "trash",
						size = "sm",
						variant = "danger",
						disabled = is_cleaning or state.saving,
						actions = { click = "config-clean-done-request" },
					}),
				}),
				{ key = "cfg-clean-done-actions", role = "board.cfg-inline-actions" }
			)
		)
	end

	if state.clean_done_message ~= nil and state.clean_done_message ~= "" then
		local tone = if state.clean_done_level == "error"
			then "error"
			elseif state.clean_done_level == "warning" then "warning"
			elseif state.clean_done_level == "success" then "strong"
			else "muted"
		table.insert(nodes, ui.text({ ui.span(state.clean_done_message, tone) }))
	end

	return section_group(ui, "cfg-sec-maintenance", "维护操作", nodes, "board.cfg-section-danger")
end

function M.build_overlay(ui: any, state: ConfigEditorUiState, cols: number): any
	local is_locked = (state.locked == true)
	local is_cleaning = (state.clean_done_cleaning == true)
	local body_nodes: { any } = {}
	if not is_locked then
		table.insert(
			body_nodes,
			ui.button("", {
				key = "cfg-close-x",
				icon = "x",
				size = "sm",
				variant = "quiet",
				title = "关闭配置",
				actions = { click = "config-close" },
			})
		)
	end

	if state.status == "corrupt" then
		local corrupt_nodes: { any } = {
			ui.text({ ui.span("⚠ 现有 .tern/mdboard.json 存在 JSON 语法错误，已阻止自动覆盖", "error") }),
		}
		if state.parse_error ~= nil and state.parse_error ~= "" then
			table.insert(corrupt_nodes, ui.text({ ui.span("解析错误：" .. state.parse_error, "muted") }))
		end
		table.insert(
			corrupt_nodes,
			ui.text({ ui.span("你可以先手工修复原文件，或在下方填好新配置后点击「覆盖重建」确认写入。", "muted") })
		)
		table.insert(
			body_nodes,
			ui.node("col", { key = "cfg-corrupt-banner", role = "board.cfg-corrupt-banner" }, corrupt_nodes)
		)
	end

	-- 分区 1：任务源与同步（sync）
	local inbox_nodes: { any } = {
		ui.node("input", {
			key = "cfg-inbox-path",
			role = "board.cfg-input-full",
			text = state.draft.inbox_path,
			cursor = cursor_if_focused(state, "cfg-inbox-path", state.draft.inbox_path, state.cursors["cfg-inbox-path"]),
			placeholder = "TASKS.md",
		}),
	}
	if state.validation.inbox_path_error ~= nil then
		table.insert(inbox_nodes, ui.text({ ui.span(state.validation.inbox_path_error, "error") }))
	elseif state.validation.inbox_path_warning ~= nil then
		table.insert(inbox_nodes, ui.text({ ui.span("⚠ " .. state.validation.inbox_path_warning, "warning") }))
	end

	local interval_nodes: { any } = {
		ui.node("input", {
			key = "cfg-scan-interval",
			role = "board.cfg-input-full",
			text = state.draft.scan_interval,
			cursor = cursor_if_focused(state, "cfg-scan-interval", state.draft.scan_interval, state.cursors["cfg-scan-interval"]),
			placeholder = "默认 5m（最小 1m，支持 s/m/h/d 或秒数）",
		}),
	}
	if state.validation.scan_interval_error ~= nil then
		table.insert(interval_nodes, ui.text({ ui.span(state.validation.scan_interval_error, "error") }))
	end

	local default_tag_nodes: { any } = {
		ui.node("input", {
			key = "cfg-default-tag",
			role = "board.cfg-input-full",
			text = state.draft.default_tag,
			cursor = cursor_if_focused(state, "cfg-default-tag", state.draft.default_tag, state.cursors["cfg-default-tag"]),
			placeholder = "可选，单项目筛选用（仅同步含此标签任务并自动附加；与标签路由互斥）",
		}),
	}
	if state.validation.default_tag_error ~= nil then
		table.insert(default_tag_nodes, ui.text({ ui.span(state.validation.default_tag_error, "error") }))
	end

	table.insert(
		body_nodes,
		section_group(ui, "cfg-sec-sync", "任务源与同步", {
			field_group(ui, "cfg-field-inbox", "收件箱文件", inbox_nodes, "sync.inbox_path", true),
			build_scan_paths_field(ui, state),
			field_group(ui, "cfg-field-interval", "扫描间隔", interval_nodes, "sync.scan_interval"),
			field_group(ui, "cfg-field-default-tag", "默认标签", default_tag_nodes, "sync.default_tag"),
			build_exclude_tags_field(ui, state),
		})
	)

	-- 分区 2：Agent 与会话路由（agent）
	local agent_cwd_nodes: { any } = {
		ui.node("input", {
			key = "cfg-agent-cwd",
			role = "board.cfg-input-full",
			text = state.draft.agent_cwd,
			cursor = cursor_if_focused(state, "cfg-agent-cwd", state.draft.agent_cwd, state.cursors["cfg-agent-cwd"]),
			placeholder = "留空默认使用当前项目根目录",
		}),
	}
	if state.validation.agent_cwd_warning ~= nil then
		table.insert(agent_cwd_nodes, ui.text({ ui.span("⚠ " .. state.validation.agent_cwd_warning, "warning") }))
	end

	table.insert(
		body_nodes,
		section_group(ui, "cfg-sec-agent", "Agent 与会话路由", {
			field_group(ui, "cfg-field-agent-cwd", "默认工作目录", agent_cwd_nodes, "agent.cwd"),
			build_tag_sessions_field(ui, state),
		})
	)

	-- 分区 3：维护操作（配置就绪且未损坏时展示）
	if not is_locked and state.status ~= "corrupt" then
		table.insert(body_nodes, build_maintenance_section(ui, state))
	end

	if state.save_error ~= nil and state.save_error ~= "" then
		table.insert(body_nodes, ui.text({ ui.span("保存失败：" .. state.save_error, "error") }))
	end

	-- 底部确认栏或常规操作栏（通过 overlay.foot 引用固定在原生底栏，不随表单滚动）
	local foot_key = "cfg-footer-actions"
	if state.close_confirm then
		foot_key = "cfg-footer-close-confirm"
		table.insert(
			body_nodes,
			with_props(
				ui.row({
					ui.text({ ui.span("存在未保存修改，确定放弃并关闭吗？", "warning") }),
					ui.button("继续编辑", {
						key = "cfg-close-cancel",
						size = "md",
						variant = "default",
						actions = { click = "config-cancel-close" },
					}),
					ui.button("放弃并关闭", {
						key = "cfg-close-discard",
						size = "md",
						variant = "danger",
						actions = { click = "config-discard-close" },
					}),
				}),
				{ key = "cfg-footer-close-confirm", role = "board.cfg-footer" }
			)
		)
	elseif state.overwrite_confirm then
		foot_key = "cfg-footer-overwrite-confirm"
		table.insert(
			body_nodes,
			with_props(
				ui.row({
					ui.text({ ui.span("将覆盖损坏的原 .tern/mdboard.json 文件，确认重建？", "error") }),
					ui.button("取消", {
						key = "cfg-overwrite-cancel",
						size = "md",
						variant = "default",
						actions = { click = "config-cancel-overwrite" },
					}),
					ui.button("确认覆盖重建", {
						key = "cfg-overwrite-confirm",
						size = "md",
						variant = "danger",
						disabled = state.saving,
						actions = { click = "config-confirm-overwrite" },
					}),
				}),
				{ key = "cfg-footer-overwrite-confirm", role = "board.cfg-footer" }
			)
		)
	else
		local save_label: string
		local save_act: string
		local save_variant: string
		if state.saving then
			save_label = "保存中…"
			save_act = "config-save"
			save_variant = "primary"
		elseif state.status == "corrupt" then
			save_label = "覆盖重建"
			save_act = "config-request-overwrite"
			save_variant = "danger"
		else
			save_label = "保存并同步"
			save_act = "config-save"
			save_variant = "primary"
		end

		local footer_buttons: { any } = {}
		if is_locked then
			table.insert(
				footer_buttons,
				ui.button("重新检查配置", {
					key = "cfg-recheck",
					icon = "refresh",
					size = "md",
					variant = "default",
					disabled = state.saving or is_cleaning,
					actions = { click = "sync-project" },
				})
			)
		else
			table.insert(
				footer_buttons,
				ui.button("取消", {
					key = "cfg-cancel",
					size = "md",
					variant = "default",
					disabled = state.saving or is_cleaning,
					actions = { click = "config-close" },
				})
			)
		end
		table.insert(
			footer_buttons,
			ui.button(save_label, {
				key = "cfg-save",
				size = "md",
				variant = save_variant,
				disabled = state.saving or is_cleaning,
				actions = { click = save_act },
			})
		)
		table.insert(
			body_nodes,
			with_props(ui.row(footer_buttons), { key = "cfg-footer-actions", role = "board.cfg-footer" })
		)
	end

	local overlay_props: { [string]: any } = {
		key = "modal-config-editor",
		role = "board.modal-config-editor",
		anchor = "center",
		size = "lg",
		modal = true,
		head = "项目配置",
		meta = state.config_path,
		foot = "layer.modal-config-editor." .. foot_key,
		actions = { outside = "config-close" },
	}
	if not is_locked then
		overlay_props["end"] = "layer.modal-config-editor.cfg-close-x"
	end
	return ui.node("overlay", overlay_props, body_nodes)
end

return M
