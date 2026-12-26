--!strict
-- Layer 3: Agent Session 选择、任务创建（含从 omp 窗格导入）、启动会话与恢复存活会话命令。

local cmd_ports = require("./cmd_ports")
local config = require("../domain/config")
local const = require("../domain/const")
local path_util = require("../domain/path_util")
local source_sync = require("./source_sync")
local state = require("../domain/state")
local status = require("../domain/status")
local task_body = require("../domain/task_body")
local text = require("../domain/text")
local worktree_index = require("../domain/worktree_index")

local cmd_session = {}

-- 纯函数：构造 Agent Session 选择器列表（首项为手动粘贴 UUID）。
function cmd_session.build_session_pick_items(recent: { cmd_ports.OmpSessionInfo }): { PickItem }
	local items: { PickItem } = {
		{
			label = "粘贴 Agent 会话 ID (/session)\226\128\166",
			detail = "手动粘贴 omp /session 复制的 UUID",
			mode = "paste",
		},
	}
	for _, s in ipairs(recent) do
		table.insert(items, {
			label = if s.title and s.title ~= "" then s.title else s.session_id,
			detail = cmd_ports.agent().format_session_pick_detail(s.session_id, s.worktree_branch),
			mode = "pick",
			session_id = s.session_id,
			session_title = s.title,
			worktree_branch = s.worktree_branch,
		})
	end
	return items
end

-- 纯函数：校验用户手动粘贴的 session ID 及其是否已被现有任务关联。
function cmd_session.parse_and_validate_pasted_session_id(
	input: string,
	excluded: { [string]: boolean }?,
	owners: { [string]: string }
): (string?, string?, string?)
	local sid = input:match("^%s*([0-9a-fA-F%-]+)%s*$")
	if not sid or #sid < 6 then
		return nil, "Agent 会话 ID 无效", "请输入有效的 UUID / 十六进制会话 ID。"
	end
	local sid_key = sid:lower()
	if excluded and excluded[sid_key] then
		local owner = owners[sid_key]
		local msg = if owner and owner ~= ""
			then "该 Agent 会话已关联到任务 " .. owner
			else "该 Agent 会话已关联"
		return nil, msg, sid
	end
	return sid, nil, nil
end

-- `Add task` 与 `Edit Task` 面板的 `Link Agent Session…` 共享选择器。
function cmd_session.prompt_and_pick_omp_session(
	cx: WindowCx,
	proj: state.ProjectState,
	tags: { string },
	exclude_ids: { [string]: boolean }?,
	on_picked: (sid: string, stitle: string?, done_cx: WindowCx, wt_branch: string?) -> ()
)
	local agent_cwd = cmd_ports.host().resolve_card_agent_cwd(cx, proj.cfg, tags)
	if not agent_cwd then
		return
	end

	local board_excluded, board_owners = cmd_ports.host().collect_linked_session_ids(proj, nil, nil)
	local effective_excluded = exclude_ids or board_excluded
	local proc_run = cmd_ports.host().process_run()
	local fs_list_fn = cmd_ports.host().fs_list()
	local fs_read_fn = cmd_ports.host().fs_read()
	local fs_exists_fn = cmd_ports.host().fs_exists()
	local json_decode = cmd_ports.host().json_decode()

	local known_worktrees = cmd_ports.worktree().list_repo_worktrees(agent_cwd, fs_list_fn, fs_read_fn, fs_exists_fn)
	if #known_worktrees > 0 then
		worktree_index.replace_for_main(state.worktree_index, known_worktrees[1].main_root, known_worktrees)
	else
		known_worktrees = worktree_index.list_for_base(state.worktree_index, agent_cwd)
	end

	cmd_ports.agent().list_sessions(
		agent_cwd,
		cmd_ports.host().cached_home(),
		effective_excluded,
		const.TOP_SESSIONS_LIMIT,
		fs_list_fn,
		proc_run,
		fs_read_fn,
		json_decode,
		cx,
		function(recent: { cmd_ports.OmpSessionInfo }, list_cx: WindowCx?)
			local active_cx = list_cx or cx
			local items = cmd_session.build_session_pick_items(recent)

			active_cx:pick({
				placeholder = "关联 Agent 会话",
				icon = "chat",
				items = items,
			}):next(function(choice: PickItem?, _err: string?, pick_cx: WindowCx?)
				if not choice or not pick_cx then
					return
				end
				if (choice :: any).mode == "paste" then
					pick_cx:prompt({
						placeholder = "粘贴 omp Agent 会话 ID (UUID)",
					}):next(function(input: string?, _perr: string?, prompt_cx: WindowCx?)
						if not input or not prompt_cx then
							return
						end
						local sid, err_title, err_detail = cmd_session.parse_and_validate_pasted_session_id(
							input,
							effective_excluded,
							board_owners
						)
						if not sid then
							prompt_cx:toast("error", err_title or "Agent 会话 ID 无效", err_detail)
							return
						end
						local jsonl_path, _, wt_br = cmd_ports.agent().resolve_jsonl_path(
							agent_cwd,
							cmd_ports.host().cached_home(),
							sid,
							nil,
							fs_list_fn,
							known_worktrees
						)
						if jsonl_path then
							cmd_ports.agent().read_first_line_title(
								jsonl_path,
								proc_run,
								fs_read_fn,
								json_decode,
								function(found_title: string?, title_cx: WindowCx?)
									on_picked(sid, found_title, title_cx or prompt_cx, wt_br)
								end
							)
						else
							on_picked(sid, nil, prompt_cx, nil)
						end
					end)
				else
					local sid = tostring((choice :: any).session_id or "")
					local stitle = if type((choice :: any).session_title) == "string"
						then (choice :: any).session_title
						else nil
					local wt_br = if type((choice :: any).worktree_branch) == "string"
						then (choice :: any).worktree_branch
						else nil
					if sid ~= "" then
						on_picked(sid, stitle, pick_cx, wt_br)
					end
				end
			end)
		end,
		cmd_ports.host().timer(),
		known_worktrees
	)
end

function cmd_session.prompt_title_and_create_card(
	active_cx: WindowCx,
	proj: state.ProjectState,
	sid: string,
	stitle: string?,
	wt_branch: string?,
	extra_tags: { string }?,
	live_pane_id: number?
)
	local clean_stitle = if stitle then text.trim((stitle:gsub("[\r\n]+", " "))) else ""
	local default_title = if clean_stitle ~= "" then clean_stitle else ("Session " .. sid:sub(1, 8))

	active_cx:prompt({
		value = default_title,
		placeholder = "输入任务标题",
		icon = "plus",
		action = "创建任务",
	}):next(function(input: string?, _perr: string?, prompt_cx: WindowCx?)
		if input == nil or not prompt_cx then
			return
		end
		local final_title = text.trim((input:gsub("[\r\n]+", " ")))
		if final_title == "" then
			prompt_cx:toast("error", "任务标题不能为空", "请输入非空的任务标题。")
			return
		end

		local function create_card_step(work_cx: WindowCx)
			if not config.can_create_task(proj.cfg) then
				work_cx:toast(
					"error",
					"未配置 sync.inbox_path",
					proj.cfg.inbox_path_error or "请在 .tern/mdboard.json 中设置合法的 sync.inbox_path（.md 文件路径）。"
				)
				return
			end
			cmd_ports.host().create_card_async(proj, {
				lane = "Doing",
				clean_title = final_title,
				tags = extra_tags,
				session_link_upsert = {
					session_id = sid,
					title = if clean_stitle ~= "" then clean_stitle else nil,
					worktree_branch = wt_branch,
				},
			}, work_cx, function(ok_c, c_err, new_card, _evicted, done_cx)
				local eff_cx = done_cx or work_cx
				if not ok_c or not new_card then
					eff_cx:toast("error", "创建任务失败", tostring(c_err))
					return
				end
				if live_pane_id ~= nil then
					cmd_ports.host().panes:bind_agent_pane(sid, live_pane_id)
					cmd_ports.host().panes:set_pane_linked_task(live_pane_id, new_card.id)
					cmd_ports.host().schedule_yield(1, eff_cx, function(sync_cx: WindowCx?)
						cmd_ports.host().refresh_chrome()
						cmd_ports.host().sync_agent_tab_colors(sync_cx)
					end)
				end
				eff_cx:toast("success", "已创建任务: " .. tostring(new_card.id or "task"), final_title)
			end)
		end

		-- 通过 1ms 定时器离开 `await` hook，避免卡片写入与 UI 刷新超出 50ms 预算
		cmd_ports.host().schedule_yield(1, prompt_cx, function(next_cx: WindowCx?)
			if next_cx then
				create_card_step(next_cx)
			end
		end)
	end)
end

local TASK_PRIORITY_LABELS: { [string]: string } = {
	["1"] = const.PRIORITY_HIGHEST_EMOJI .. " 最高",
	["2"] = const.PRIORITY_HIGH_EMOJI .. " 高",
	["3"] = const.PRIORITY_MEDIUM_EMOJI .. " 中",
	["4"] = const.PRIORITY_LOW_EMOJI .. " 低",
	["5"] = const.PRIORITY_LOWEST_EMOJI .. " 最低",
}

-- 纯函数：格式化候选任务的次要信息行（泳道 · 优先级 · 截止日 · 标签 · 已有会话数）。
function cmd_session.format_task_pick_detail(task: cmd_ports.LinkableTaskSummary): string
	local parts: { string } = { task.lane }
	if task.priority ~= nil and TASK_PRIORITY_LABELS[task.priority] ~= nil then
		table.insert(parts, TASK_PRIORITY_LABELS[task.priority])
	end
	if task.due ~= nil and task.due ~= "" then
		table.insert(parts, const.DUE_EMOJI .. " " .. task.due)
	end
	if type(task.tags) == "table" and #task.tags > 0 then
		local tag_tokens: { string } = {}
		for _, t in ipairs(task.tags) do
			local clean = text.clean_tag_name(t)
			if clean ~= nil then
				table.insert(tag_tokens, "#" .. clean)
			end
		end
		if #tag_tokens > 0 then
			table.insert(parts, table.concat(tag_tokens, " "))
		end
	end
	if task.session_count > 0 then
		table.insert(parts, const.CHAT_EMOJI .. " " .. tostring(task.session_count))
	end
	return table.concat(parts, " · ")
end

-- 纯函数：构造「关联已有任务」平铺选择器列表（按传入排序结果保持一致）。
function cmd_session.build_task_pick_items(tasks: { cmd_ports.LinkableTaskSummary }): { PickItem }
	local items: { PickItem } = {}
	for _, task in ipairs(tasks) do
		local title_preview = if task.clean_title ~= "" then task.clean_title else "(无标题)"
		table.insert(items, {
			label = string.format("[%s] %s", task.id, title_preview),
			detail = cmd_session.format_task_pick_detail(task),
			task = task,
		})
	end
	return items
end

-- 公共前置管线：检查当前 omp 窗格的会话文件、校验唯一绑定并提取首行标题，就绪后交由回调执行建卡或关联已有任务。
local function inspect_omp_pane_unlinked_session(
	active_cx: WindowCx,
	pane_id: number,
	target_proj: state.ProjectState,
	on_ready: (
		next_cx: WindowCx,
		refreshed_proj: state.ProjectState,
		sid: string,
		found_title: string?
	) -> ()
)
	local hooks = cmd_ports.host().get_hooks()
	if hooks and hooks.register_or_refresh_project then
		local refreshed, _ = hooks.register_or_refresh_project(target_proj.cfg.root)
		if refreshed then
			target_proj = refreshed
		end
	end

	local proc_run = cmd_ports.host().process_run()
	local fs_exists_fn = cmd_ports.host().fs_exists()
	local json_decode = cmd_ports.host().json_decode()

	local ok_spawn, spawn_err = cmd_ports.host().run_tern_inspect(
		active_cx,
		function(panes: { any }?, inspect_err: string?, cur_cx: WindowCx?)
			if not cur_cx then
				return
			end
			if not panes then
				cur_cx:toast("error", "检查 Agent 会话失败", inspect_err or "tern inspect --json 执行失败。")
				return
			end

			local pane_entry = cmd_ports.host().find_inspected_pane_entry(panes, pane_id)
			if not pane_entry then
				cur_cx:toast("error", "检查 Agent 会话失败", "在 tern inspect 结果中未找到当前聚焦窗格。")
				return
			end

			local raw_session_file = pane_entry.omp_session_file
			local session_file = if type(raw_session_file) == "string" then text.trim(raw_session_file) else ""
			if session_file == "" then
				cur_cx:toast(
					"info",
					"尚无活跃的 omp 会话文件",
					"请先在 omp 中发送一条消息以生成会话文件。"
				)
				return
			end
			local ok_f, file_exists = pcall(fs_exists_fn, session_file)
			if not (ok_f and file_exists) then
				cur_cx:toast("info", "尚无活跃的 omp 会话文件", "会话文件尚未写入磁盘。")
				return
			end

			local fname = path_util.basename(session_file)
			local sid = cmd_ports.agent().extract_session_id_from_file(session_file)
			if not sid then
				cur_cx:toast(
					"error",
					"检查 Agent 会话失败",
					"无法从 " .. fname .. " 提取会话 UUID"
				)
				return
			end

			local cur_excl, cur_owners = cmd_ports.host().collect_linked_session_ids(target_proj, nil, nil)
			local sid_key = text.normalize_session_id(sid)
			if sid_key and cur_excl[sid_key] then
				local owner = cur_owners[sid_key]
				cmd_ports.host().panes:set_pane_session_id(pane_id, sid)
				cmd_ports.host().panes:set_pane_linked_task(pane_id, if owner and owner ~= "" then owner else nil)
				cmd_ports.host().refresh_chrome()
				cmd_ports.host().sync_agent_tab_colors(cur_cx)
				local msg = if owner and owner ~= ""
					then "该 Agent 会话已关联到任务 " .. owner
					else "该 Agent 会话已关联"
				cur_cx:toast("error", msg, sid)
				return
			end

			cmd_ports.agent().read_first_line_title(
				session_file,
				proc_run,
				cmd_ports.host().fs_read(),
				json_decode,
				function(found_title: string?, title_cx: WindowCx?)
					local next_cx = title_cx or cur_cx
					if not next_cx then
						return
					end
					on_ready(next_cx, target_proj, sid :: string, found_title)
				end
			)
		end
	)
	if not ok_spawn then
		active_cx:toast("error", "检查 Agent 会话失败", tostring(spawn_err))
	end
end

-- 公共看板匹配管线：校验本地 omp Agent Pane，并按 `pane.cwd`（含 Worktree）匹配单/多看板。
local function resolve_agent_pane_board_and_run(
	cx: WindowCx,
	focused_info: PaneInfo,
	action_label: string,
	on_matched: (active_cx: WindowCx, pane_id: number, proj: state.ProjectState, match_info: config.AgentBoardMatch) -> ()
)
	if status.is_remote_pane(focused_info :: any) then
		cx:toast("info", "不支持的 Agent 窗格", "远程 SSH Agent 窗格暂不支持" .. action_label .. "。")
		return
	end
	cmd_ports.host().refresh_omp_agent_panes(cx, focused_info.pane)
	if not status.is_omp_agent_pane(focused_info :: any, cmd_ports.host().panes.omp_agent_panes) then
		cx:toast("info", "不支持的 Agent 窗格", "当前仅支持在 omp Agent 窗格中" .. action_label .. "。")
		return
	end
	local hooks = cmd_ports.host().get_hooks()
	if focused_info.cwd and focused_info.cwd ~= "" and hooks and hooks.register_or_refresh_project then
		if cmd_ports.fs().has_config_in_cwd(focused_info.cwd, cmd_ports.host().fs_exists()) then
			hooks.register_or_refresh_project(focused_info.cwd)
		end
	end

	local matches = status.match_projects_for_agent_cwd(focused_info.cwd, state.projects_by_pid, state.worktree_index)
	if #matches == 0 and focused_info.cwd and focused_info.cwd ~= "" then
		local wt_entry = cmd_ports.worktree().inspect_cwd(
			focused_info.cwd,
			cmd_ports.host().fs_exists(),
			cmd_ports.host().fs_read()
		)
		if wt_entry ~= nil then
			worktree_index.upsert(state.worktree_index, wt_entry)
			matches = status.match_projects_for_agent_cwd(focused_info.cwd, state.projects_by_pid, state.worktree_index)
		end
	end
	if #matches == 0 then
		cx:toast(
			"info",
			"未匹配到看板",
			"当前 omp 工作目录未关联任何已注册的看板。"
		)
		return
	end
	if #matches == 1 then
		on_matched(cx, focused_info.pane, matches[1].proj, matches[1].match)
		return
	end

	local items: { PickItem } = {}
	for _, m in ipairs(matches) do
		table.insert(items, {
			label = m.proj.cfg.name,
			detail = m.proj.cfg.root,
			matched_entry = m,
		})
	end
	cx:pick({
		placeholder = "选择目标看板",
		icon = "columns",
		items = items,
	}):next(function(choice: PickItem?, _err: string?, pick_cx: WindowCx?)
		if not choice or not pick_cx then
			return
		end
		local chosen = (choice :: any).matched_entry :: status.MatchedAgentProject<state.ProjectState>?
		if chosen then
			cmd_ports.host().schedule_yield(1, pick_cx, function(next_cx: WindowCx?)
				if next_cx then
					on_matched(next_cx, focused_info.pane, chosen.proj, chosen.match)
				end
			end)
		end
	end)
end

function cmd_session.inspect_omp_pane_and_add_task(
	active_cx: WindowCx,
	pane_id: number,
	target_proj: state.ProjectState,
	match_info: config.AgentBoardMatch
)
	inspect_omp_pane_unlinked_session(
		active_cx,
		pane_id,
		target_proj,
		function(next_cx, refreshed_proj, sid, found_title)
			local wt_branch = match_info.worktree_branch
			local extra_tags: { string }? = if match_info.auto_tag and match_info.auto_tag ~= ""
				then { match_info.auto_tag }
				else nil
			cmd_session.prompt_title_and_create_card(
				next_cx,
				refreshed_proj,
				sid,
				found_title,
				wt_branch,
				extra_tags,
				pane_id
			)
		end
	)
end

function cmd_session.inspect_omp_pane_and_link_task(
	active_cx: WindowCx,
	pane_id: number,
	target_proj: state.ProjectState,
	match_info: config.AgentBoardMatch
)
	inspect_omp_pane_unlinked_session(
		active_cx,
		pane_id,
		target_proj,
		function(next_cx, refreshed_proj, sid, found_title)
			cmd_ports.host().list_linkable_tasks_async(
				refreshed_proj,
				match_info.base_cwd,
				next_cx,
				function(res: cmd_ports.ListLinkableTasksResult, list_cx: WindowCx?)
					local cur_cx = list_cx or next_cx
					if not res.ok then
						cur_cx:toast("error", "获取任务列表失败", tostring(res.err or "无法读取目标看板任务。"))
						return
					end
					if res.can_scan == false then
						cur_cx:toast(
							"error",
							"未配置有效的扫描源",
							res.scan_paths_error or res.config_error or "请在 .tern/mdboard.json 中配置 sync.inbox_path（或 sync.scan_paths）。"
						)
						return
					end
					if #res.tasks == 0 then
						if res.has_scanned == false then
							cur_cx:toast("info", "看板尚未完成扫描", "请等待同步完成后重试，或在看板中点击「同步」。")
						else
							cur_cx:toast("info", "无可关联的未完成任务", "当前看板中没有符合条件的未完成任务。")
						end
						return
					end

					local items = cmd_session.build_task_pick_items(res.tasks)
					cur_cx:pick({
						placeholder = "选择要关联的已有任务",
						icon = "link",
						action = "关联任务",
						items = items,
					}):next(function(choice: PickItem?, _perr: string?, pick_cx: WindowCx?)
						if not choice or not pick_cx then
							return
						end
						local chosen_task = (choice :: any).task :: cmd_ports.LinkableTaskSummary?
						if not chosen_task then
							return
						end

						local clean_stitle = if found_title then text.trim((found_title:gsub("[\r\n]+", " "))) else ""
						local patch: source_sync.CardMutationPatch = {
							advance_to_doing = true,
							enforce_unique_session_id = true,
							auto_tag_if_compatible = match_info.auto_tag,
							session_link_upsert = {
								session_id = sid,
								title = if clean_stitle ~= "" then clean_stitle else nil,
								worktree_branch = match_info.worktree_branch,
							},
						}

						cmd_ports.host().schedule_yield(1, pick_cx, function(work_cx: WindowCx?)
							if not work_cx then
								return
							end
							cmd_ports.host().mutate_card_async(
								refreshed_proj,
								chosen_task.id_key,
								patch,
								work_cx,
								function(ok_m: boolean, err_m: string?, done_cx: WindowCx?)
									local eff_cx = done_cx or work_cx
									if not ok_m then
										eff_cx:toast("error", "关联任务失败", tostring(err_m or "写入源笔记失败。"))
										return
									end
									cmd_ports.host().bind_agent_pane_and_sync(eff_cx, sid, pane_id, chosen_task.id)
									cmd_ports.host().publish_agent_states(eff_cx)
									cmd_ports.host().schedule_yield(1, eff_cx, function(sync_cx: WindowCx?)
										cmd_ports.host().refresh_chrome()
										cmd_ports.host().sync_agent_tab_colors(sync_cx)
										cmd_ports.host().publish_agent_states(sync_cx)
									end)
									eff_cx:toast("success", "已关联任务: " .. chosen_task.id, chosen_task.clean_title)
								end
							)
						end)
					end)
				end
			)
		end
	)
end

function cmd_session.run_add_task_from_agent_pane(cx: WindowCx, focused_info: PaneInfo)
	resolve_agent_pane_board_and_run(cx, focused_info, "新建任务", cmd_session.inspect_omp_pane_and_add_task)
end

function cmd_session.run_link_task_from_agent_pane(cx: WindowCx, focused_info: PaneInfo)
	resolve_agent_pane_board_and_run(cx, focused_info, "关联任务", cmd_session.inspect_omp_pane_and_link_task)
end

function cmd_session.run_add_task_for_project(cx: WindowCx, proj: state.ProjectState)
	if not config.can_create_task(proj.cfg) then
		cx:toast(
			"error",
			"未配置 sync.inbox_path",
			proj.cfg.inbox_path_error or "请在 .tern/mdboard.json 中设置合法的 sync.inbox_path（.md 文件路径）。"
		)
		return
	end
	cx:prompt({
		placeholder = "输入任务标题",
		icon = "plus",
		action = "创建任务",
	}):next(function(input: string?, _perr: string?, prompt_cx: WindowCx?)
		if input == nil or not prompt_cx then
			return
		end
		local final_title = text.trim((input:gsub("[\r\n]+", " ")))
		if final_title == "" then
			prompt_cx:toast("error", "任务标题不能为空", "请输入非空的任务标题。")
			return
		end
		cmd_ports.host().create_card_async(proj, {
			clean_title = final_title,
			lane = "Backlog",
		}, prompt_cx, function(ok_c, c_err, new_card, evicted, done_cx)
			local eff_cx = done_cx or prompt_cx
			if not ok_c or not new_card then
				eff_cx:toast("error", "创建任务失败", tostring(c_err))
				return
			end
			if evicted then
				eff_cx:toast("info", "任务已写入收件箱（因标签过滤未留在看板）", new_card.clean_title)
				return
			end
			local new_key = if type(new_card.id_key) == "string" and new_card.id_key ~= ""
				then new_card.id_key
				elseif type(new_card.id) == "string" and new_card.id ~= "" then new_card.id:lower()
				else nil
			if new_key ~= nil then
				local notify = cmd_ports.host().notify_board_card_created
				if notify ~= nil then
					notify(eff_cx, proj.cfg.pid, new_key)
				end
			end
			eff_cx:toast("success", "已创建任务: " .. tostring(new_card.id or (new_key or ""):upper()), new_card.clean_title)
		end)
	end)
end

function cmd_session.run_add_task(cx: WindowCx)
	local hooks = cmd_ports.host().get_hooks()
	if not hooks then
		return
	end
	local focused_id = cx.session:focused()
	local focused_info = cmd_ports.host().find_pane_info(cx, focused_id)
	if focused_info and focused_info.kind == "agent" then
		cmd_session.run_add_task_from_agent_pane(cx, focused_info)
		return
	end

	local proj = hooks.resolve_active_project(cx)
	if not proj then
		cx:toast("info", "无活跃看板", "请先打开一个看板或聚焦已注册的项目工作区。")
		return
	end
	cmd_session.run_add_task_for_project(cx, proj)
end

function cmd_session.run_link_task(cx: WindowCx)
	local hooks = cmd_ports.host().get_hooks()
	if not hooks then
		return
	end
	local focused_id = cx.session:focused()
	local focused_info = cmd_ports.host().find_pane_info(cx, focused_id)
	if not focused_info or focused_info.kind ~= "agent" then
		cx:toast("info", "不支持的 Agent 窗格", "请在未关联任务的 omp Agent 窗格中执行关联任务。")
		return
	end
	cmd_session.run_link_task_from_agent_pane(cx, focused_info)
end

-- 核心不变量 10：在调用 `cx.hosts:terminal` 启动 `omp` 之前必须先冻结 `before_by_dir` 静态快照！
function cmd_session.launch_omp_for_prepared_card(
	cx: WindowCx,
	prep: cmd_ports.PreparedCardSession,
	target_cwd: string,
	worktree_branch: string?,
	created_worktree_path: string?,
	on_done: ((ok: boolean, done_cx: WindowCx?) -> ())?
): boolean
	local finished = false
	local function finish(ok: boolean, done_cx: WindowCx?)
		if finished then
			return
		end
		finished = true
		if on_done ~= nil then
			on_done(ok, done_cx)
		end
	end

	local hooks = cmd_ports.host().get_hooks()
	if not hooks then
		finish(false, cx)
		return false
	end
	local plan_to_apply = prep.tern_session_plan
	if prep.mapped_target ~= nil then
		local live_plan, live_err = cmd_ports.host().query_tern_session_plan(cx, prep.mapped_target)
		if live_err ~= nil or live_plan == nil then
			local detail = if created_worktree_path ~= nil
				then string.format("%s（Worktree 已就绪：%s）", tostring(live_err), created_worktree_path)
				else tostring(live_err)
			cx:toast("error", "目标 Tern 会话不可用", detail)
			finish(false, cx)
			return false
		end
		plan_to_apply = live_plan
	end

	local function spawn_omp_in_session(spawn_cx: WindowCx): boolean
		local cur_hooks = cmd_ports.host().get_hooks()
		if not cur_hooks then
			finish(false, spawn_cx)
			return false
		end
		local candidate_dirs = cmd_ports.agent().candidate_session_dirs_for_cwd(target_cwd, cmd_ports.host().cached_home())
		-- 启动 omp 之前先冻结目录快照（SM05 Spawning）
		local frozen_before = cur_hooks.draft_manager:snapshot_candidate_dirs(candidate_dirs)

		local ok_start, pane_or_err = pcall(function()
			return spawn_cx.hosts:terminal("local", {
				cwd = target_cwd,
				command = prep.omp_command,
			})
		end)
		if not ok_start or type(pane_or_err) ~= "number" then
			spawn_cx:toast("error", "启动 Agent 失败", tostring(pane_or_err))
			finish(false, spawn_cx)
			return false
		end

		cur_hooks.draft_manager:register_draft({
			pane = pane_or_err,
			card = {
				proj = prep.proj,
				id_key = prep.id_key,
				task_id = prep.task_id,
				worktree_branch = worktree_branch,
			},
			agent_cwd = target_cwd,
			candidate_dirs = candidate_dirs,
			prompt = prep.prompt,
			worktree_branch = worktree_branch,
			before_by_dir = frozen_before,
			defer_paste = true,
		}, spawn_cx)
		finish(true, spawn_cx)
		return true
	end

	return cmd_ports.host().run_after_tern_session_plan(
		cx,
		prep.mapped_target,
		plan_to_apply,
		spawn_omp_in_session,
		function(err_title: string, err_detail: string, active_cx: WindowCx)
			local detail = if created_worktree_path ~= nil
				then string.format("%s（Worktree 已就绪：%s）", err_detail, created_worktree_path)
				else err_detail
			active_cx:toast("error", err_title, detail)
			finish(false, active_cx)
		end,
		true
	)
end

export type AutoStartLaunchCallback = (
	ok: boolean,
	err_title: string?,
	err_detail: string?,
	done_cx: WindowCx?
) -> ()

-- `⚡` 自动启动模式：冻结 `before_by_dir`（SM05 核心不变量 10）后通过 Tern 原生 Agent API 原子提交提示词，
-- 且仅在启动与提交调用成功后才将卡片推进至 `Doing`（不消费任务行中的 `⚡`）。
function cmd_session.launch_auto_start_for_prepared_card(
	cx: WindowCx,
	prep: cmd_ports.PreparedCardSession,
	on_done: AutoStartLaunchCallback
)
	local hooks = cmd_ports.host().get_hooks()
	if not hooks then
		on_done(false, "自动启动会话失败", "插件尚未就绪。", cx)
		return
	end
	local target_cwd = prep.agent_cwd
	local plan_to_apply = prep.tern_session_plan
	if prep.mapped_target ~= nil then
		local live_plan, live_err = cmd_ports.host().query_tern_session_plan(cx, prep.mapped_target)
		if live_err ~= nil or live_plan == nil then
			on_done(false, "目标 Tern 会话不可用", tostring(live_err), cx)
			return
		end
		plan_to_apply = live_plan
	end

	local function spawn_and_submit_omp(spawn_cx: WindowCx): boolean
		local cur_hooks = cmd_ports.host().get_hooks()
		if not cur_hooks then
			on_done(false, "自动启动会话失败", "插件尚未就绪。", spawn_cx)
			return false
		end
		local candidate_dirs = cmd_ports.agent().candidate_session_dirs_for_cwd(target_cwd, cmd_ports.host().cached_home())
		-- SM05 核心不变量 10：在启动 `omp` 之前必须先冻结目录快照
		local frozen_before = cur_hooks.draft_manager:snapshot_candidate_dirs(candidate_dirs)

		local ok_start = false
		local pane_or_err: any = nil
		if spawn_cx.agents and spawn_cx.agents.start then
			ok_start, pane_or_err = pcall(function()
				return spawn_cx.agents:start({
					prompt = prep.prompt,
					cwd = target_cwd,
					command = prep.omp_command,
					how = "tab",
				})
			end)
		elseif spawn_cx.hosts and spawn_cx.hosts.terminal and spawn_cx.agents and spawn_cx.agents.ask then
			ok_start, pane_or_err = pcall(function()
				local pane_id = spawn_cx.hosts:terminal("local", {
					cwd = target_cwd,
					command = prep.omp_command,
				})
				spawn_cx.agents:ask(pane_id, prep.prompt)
				return pane_id
			end)
		else
			ok_start = false
			pane_or_err = "当前 Tern 版本不支持自动提交 Agent 提示词。"
		end

		if not ok_start or type(pane_or_err) ~= "number" then
			on_done(false, "自动启动 Agent 失败", tostring(pane_or_err), spawn_cx)
			return false
		end

		-- `prompt = ""` 令 SM05 直接进入 `Composing_Ready`，不重复走 `tern send paste`，
		-- 待 `agent_state` 切至 `working` 时自动发现 `.jsonl` 并回写 `💬 <uuid>` 与标题。
		cur_hooks.draft_manager:register_draft({
			pane = pane_or_err,
			card = {
				proj = prep.proj,
				id_key = prep.id_key,
				task_id = prep.task_id,
				worktree_branch = nil,
			},
			agent_cwd = target_cwd,
			candidate_dirs = candidate_dirs,
			prompt = "",
			worktree_branch = nil,
			before_by_dir = frozen_before,
			defer_paste = true,
		}, spawn_cx)

		cmd_ports.host().advance_card_to_doing_if_needed(
			prep,
			spawn_cx,
			function(adv_ok: boolean, adv_err: string?, adv_cx: WindowCx?)
				local eff_cx = adv_cx or spawn_cx
				if not adv_ok then
					on_done(false, "推进任务至进行中失败", tostring(adv_err or "写回源文档失败"), eff_cx)
					return
				end
				on_done(true, nil, nil, eff_cx)
			end
		)
		return true
	end

	cmd_ports.host().run_after_tern_session_plan(
		cx,
		prep.mapped_target,
		plan_to_apply,
		spawn_and_submit_omp,
		function(err_title: string, err_detail: string, active_cx: WindowCx)
			on_done(false, err_title, err_detail, active_cx)
		end,
		true
	)
end

local function start_prepared_session(
	cx: WindowCx,
	prep: cmd_ports.PreparedCardSession,
	on_done: ((ok: boolean, done_cx: WindowCx?) -> ())?
)
	local timer_fn = cmd_ports.host().timer()
	if not timer_fn then
		cmd_ports.host().advance_card_to_doing_if_needed(prep, cx)
		cmd_session.launch_omp_for_prepared_card(cx, prep, prep.agent_cwd, nil, nil, on_done)
		return
	end
	-- 按 1ms 定时器切片隔离同步预算，避免初始化、卡片落盘、Session 切换与拉起 omp 挤在同一 50ms 窗口内超限
	local needs_advance = prep.visible_lane == "Backlog" or prep.visible_lane == "Ready"
	if needs_advance then
		timer_fn(1, function(adv_cx: WindowCx?)
			local cur_cx = adv_cx or cx
			cmd_ports.host().advance_card_to_doing_if_needed(prep, cur_cx)
			timer_fn(1, function(launch_cx: WindowCx?)
				cmd_session.launch_omp_for_prepared_card(launch_cx or cur_cx, prep, prep.agent_cwd, nil, nil, on_done)
			end)
		end)
	else
		timer_fn(1, function(launch_cx: WindowCx?)
			cmd_session.launch_omp_for_prepared_card(launch_cx or cx, prep, prep.agent_cwd, nil, nil, on_done)
		end)
	end
end

function cmd_session.start_session_for_card(
	cx: WindowCx,
	proj: state.ProjectState,
	id_key: string,
	snap: cmd_ports.CardSnapshot,
	on_done: ((ok: boolean, done_cx: WindowCx?) -> ())?
)
	local prep = cmd_ports.host().prepare_card_snapshot_for_agent(cx, proj, id_key, snap)
	if not prep then
		if on_done ~= nil then
			on_done(false, cx)
		end
		return
	end
	local omp_cmd, model_err = cmd_ports.agent().build_omp_start_command(prep.model)
	if not omp_cmd then
		cx:toast("error", "模型配置无效", model_err or "")
		if on_done ~= nil then
			on_done(false, cx)
		end
		return
	end
	prep.omp_command = omp_cmd
	start_prepared_session(cx, prep, on_done)
end

-- SM07: 打开已关联会话前先校验存活窗格（存活则聚焦，幽灵则驱逐并拉起 `omp --resume` 后绑定新窗格）。
local function open_chosen_session_link(
	proj: state.ProjectState,
	id_key: string,
	owner_id: string,
	card_tags: { string },
	link: task_body.SessionLink,
	target_cx: WindowCx
)
	local existing_pane = cmd_ports.host().panes:resolve_live_agent_pane(link.session_id, function(p: number): boolean
		return cmd_ports.host().find_pane_info(target_cx, p) ~= nil
	end)
	if existing_pane ~= nil then
		cmd_ports.host().focus_existing_pane_across_sessions(target_cx, existing_pane)
		cmd_ports.host().panes:set_pane_linked_task(existing_pane, owner_id)
		cmd_ports.host().refresh_chrome()
		cmd_ports.host().sync_agent_tab_colors(target_cx)
		return
	end

	local ok_target, mapped_target, tern_plan, base_agent_cwd =
		cmd_ports.host().resolve_and_validate_card_tern_session(target_cx, proj.cfg, card_tags)
	if not ok_target then
		return
	end

	local fs_list_fn = cmd_ports.host().fs_list()
	local fs_read_fn = cmd_ports.host().fs_read()
	local fs_exists_fn = cmd_ports.host().fs_exists()
	local known_worktrees = cmd_ports.worktree().list_repo_worktrees(base_agent_cwd, fs_list_fn, fs_read_fn, fs_exists_fn)
	if #known_worktrees > 0 then
		worktree_index.replace_for_main(state.worktree_index, known_worktrees[1].main_root, known_worktrees)
	else
		known_worktrees = worktree_index.list_for_base(state.worktree_index, base_agent_cwd)
	end

	local jsonl_path, resolved_cwd, resolved_branch = cmd_ports.agent().resolve_jsonl_path(
		base_agent_cwd,
		cmd_ports.host().cached_home(),
		link.session_id,
		link.worktree_branch,
		fs_list_fn,
		known_worktrees
	)

	-- 跨周期标题自愈（SM05: `Linked_Untitled -> Linked_Titled`）
	if (link.title == "" or (link.worktree_branch == nil and resolved_branch ~= nil)) and jsonl_path then
		cmd_ports.agent().read_first_line_title(
			jsonl_path,
			cmd_ports.host().process_run(),
			cmd_ports.host().fs_read(),
			cmd_ports.host().json_decode(),
			function(healed_title: string?, heal_cx: WindowCx?)
				if (healed_title and healed_title ~= "") or resolved_branch then
					cmd_ports.host().mutate_card_async(proj, id_key, {
						session_link_upsert = {
							session_id = link.session_id,
							title = healed_title,
							worktree_branch = link.worktree_branch or resolved_branch,
						},
					}, heal_cx or target_cx, nil)
				end
			end
		)
	end

	local effective_cwd = if cmd_ports.fs().is_existing_dir(resolved_cwd) then resolved_cwd else base_agent_cwd
	local resume_arg = jsonl_path or link.session_id
	cmd_ports.host().run_after_tern_session_plan(target_cx, mapped_target, tern_plan, function(spawn_cx: WindowCx): boolean
		local ok_term, pane_or_err = pcall(function()
			return spawn_cx.hosts:terminal("local", {
				cwd = effective_cwd,
				command = cmd_ports.agent().build_omp_resume_command(resume_arg),
			})
		end)
		if not ok_term or type(pane_or_err) ~= "number" then
			spawn_cx:toast("error", "打开 Agent 会话失败", tostring(pane_or_err))
			return false
		end
		cmd_ports.host().bind_agent_pane_and_sync(spawn_cx, link.session_id, pane_or_err, owner_id)
		return true
	end)
end

function cmd_session.open_session_for_card(
	cx: WindowCx,
	proj: state.ProjectState,
	id_key: string,
	snap: cmd_ports.CardSnapshot,
	target_session_id: string?
)
	local links = task_body.extract_session_links(snap.body)
	if #links == 0 then
		cx:toast("info", "该卡片未关联 Agent 会话")
		return
	end

	if type(target_session_id) == "string" and target_session_id ~= "" then
		local wanted = target_session_id:lower()
		for _, l in ipairs(links) do
			if l.session_id:lower() == wanted then
				open_chosen_session_link(proj, id_key, snap.card_id, snap.tags, l, cx)
				return
			end
		end
		cx:toast("info", "该会话链接已不存在或已移除", target_session_id:sub(1, 8))
		return
	end

	if #links == 1 then
		open_chosen_session_link(proj, id_key, snap.card_id, snap.tags, links[1], cx)
		return
	end

	local items: { PickItem } = {}
	for _, l in ipairs(links) do
		table.insert(items, {
			label = if l.title ~= "" then l.title else l.session_id,
			detail = cmd_ports.agent().format_session_pick_detail(l.session_id, l.worktree_branch),
			link = l,
		})
	end
	cx:pick({
		placeholder = "选择要打开的已关联 Agent 会话",
		icon = "terminal",
		items = items,
	}):next(function(choice: PickItem?, _err: string?, pick_cx: WindowCx?)
		if not choice or not pick_cx then
			return
		end
		local chosen = (choice :: any).link :: task_body.SessionLink?
		if chosen then
			open_chosen_session_link(proj, id_key, snap.card_id, snap.tags, chosen, pick_cx)
		end
	end)
end

return cmd_session
