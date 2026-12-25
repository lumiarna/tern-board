--!strict
-- Layer 3: `Board: New worktree` 流程与 omp 会话 pack/unpack 迁移编排（遵循 SM06）。

local cmd_ports = require("./cmd_ports")
local cmd_session = require("./cmd_session")
local const = require("../domain/const")
local source_sync = require("./source_sync")
local state = require("../domain/state")
local worktree_index = require("../domain/worktree_index")

local cmd_worktree_create = {}

type MigrationContext = {
	prep: cmd_ports.PreparedCardSession,
	branch: string,
	wt_path: string,
	orig_cwd: string,
	sid: string,
	src_jsonl: string,
	archive_path: string,
	omp_bin: string,
	env: { [string]: string }?,
	owner_id: string,
}

local session_transfer_seq = 0

local function next_archive_path(sid: string): string
	session_transfer_seq += 1
	local safe_sid = sid:gsub("[^A-Za-z0-9_%-]", "_")
	if safe_sid == "" then
		safe_sid = "session"
	end
	local tmp_dir = cmd_ports.fs().data_dir() .. "/tmp"
	pcall(cmd_ports.host().fs_mkdir(), tmp_dir)
	return tmp_dir
		.. "/tern-board-session-"
		.. safe_sid
		.. "-"
		.. tostring(os.time())
		.. "-"
		.. tostring(session_transfer_seq)
		.. ".tar"
end

local function is_lease_busy_err(res: any): boolean
	if not res then
		return false
	end
	local msg = (tostring(res.stderr or "") .. "\n" .. tostring(res.stdout or "")):lower()
	return msg:find("another live omp process", 1, true) ~= nil
		or msg:find("exit it first", 1, true) ~= nil
end

local function stop_source_agent_pane(done_cx: WindowCx, source_pane: number)
	-- `omp session pack` 要求原 omp 进程释放会话租约后再打包，因此优先停止/关闭原 Agent Pane。
	local closed_via_agent_stop = false
	if done_cx.agents and done_cx.agents.stop then
		local ok_stop = pcall(function()
			done_cx.agents:stop(source_pane)
		end)
		if ok_stop then
			closed_via_agent_stop = true
			cmd_ports.host().panes:unbind_agent_pane_by_pane(source_pane)
		end
	end
	if not closed_via_agent_stop then
		cmd_ports.host().close_pane_and_untrack(done_cx, source_pane)
	end
end

local function fallback_launch_new_worktree(
	prep: cmd_ports.PreparedCardSession,
	branch: string,
	wt_path: string,
	sid: string?,
	active_cx: WindowCx?,
	reason_title: string,
	reason_detail: string
)
	cmd_ports.host().mutate_card_async(prep.proj, prep.id_key, {
		worktree_branch_add = branch,
	}, active_cx, nil)
	if not active_cx then
		return
	end
	local fallback_prompt = prep.prompt
	if sid and sid ~= "" then
		if fallback_prompt ~= "" then
			fallback_prompt = fallback_prompt .. "\n\nPrevious Agent Session ID: " .. sid
		else
			fallback_prompt = "Previous Agent Session ID: " .. sid
		end
	end
	local fallback_prep: cmd_ports.PreparedCardSession = {
		proj = prep.proj,
		id_key = prep.id_key,
		task_id = prep.task_id,
		visible_lane = prep.visible_lane,
		mapped_target = prep.mapped_target,
		tern_session_plan = prep.tern_session_plan,
		agent_cwd = prep.agent_cwd,
		prompt = fallback_prompt,
		model = prep.model,
		omp_command = prep.omp_command,
	}
	cmd_session.launch_omp_for_prepared_card(active_cx, fallback_prep, wt_path, branch, wt_path)
	active_cx:toast("info", reason_title, reason_detail)
end

local function reopen_original_pane(mctx: MigrationContext, target_cx: WindowCx?, orig_jsonl_path: string)
	if not target_cx then
		return
	end
	local ok_reopen, reopened_pane = pcall(function()
		return target_cx.hosts:terminal("local", {
			cwd = mctx.orig_cwd,
			command = cmd_ports.agent().build_omp_resume_command(orig_jsonl_path),
		})
	end)
	if ok_reopen and type(reopened_pane) == "number" then
		cmd_ports.host().bind_agent_pane_and_sync(target_cx, mctx.sid, reopened_pane, mctx.owner_id)
	end
end

local function handle_unpack_failure(mctx: MigrationContext, u_cx: WindowCx?)
	local fs_exists_fn = cmd_ports.host().fs_exists()
	local fs_remove_fn = cmd_ports.host().fs_remove()
	local ok_ex, src_still_exists = pcall(fs_exists_fn, mctx.src_jsonl)
	if ok_ex and src_still_exists then
		pcall(fs_remove_fn, mctx.archive_path)
		reopen_original_pane(mctx, u_cx, mctx.src_jsonl)
		fallback_launch_new_worktree(
			mctx.prep,
			mctx.branch,
			mctx.wt_path,
			mctx.sid,
			u_cx,
			"Agent 会话迁移失败",
			"已恢复原 Agent 会话，并在 Worktree 中启动了新的 Agent 会话。"
		)
		return
	end

	local function handle_restore_failed(fail_cx: WindowCx?)
		-- 保留 `archive_path` 作为唯一备份以便用户手动恢复
		fallback_launch_new_worktree(
			mctx.prep,
			mctx.branch,
			mctx.wt_path,
			mctx.sid,
			fail_cx,
			"Agent 会话迁移失败",
			"备份归档保留在 "
				.. mctx.archive_path
				.. "。可运行 `omp session unpack "
				.. mctx.archive_path
				.. " --cwd "
				.. mctx.orig_cwd
				.. "` 手动恢复。"
		)
	end

	local ok_restore = pcall(
		cmd_ports.host().process_run(),
		cmd_ports.system().wrap_exec_argv({ mctx.omp_bin, "session", "unpack", mctx.archive_path, "--cwd", mctx.orig_cwd }),
		{ cwd = mctx.orig_cwd, env = mctx.env, timeout_ms = 30000 },
		function(restore_res: any, restore_cx: WindowCx?)
			local r_cx = restore_cx or u_cx
			local restored_path = if restore_res and not restore_res.timed_out and restore_res.status == 0
				then cmd_ports.agent().parse_unpacked_session_path(restore_res.stdout or "")
				else nil
			if not restored_path then
				handle_restore_failed(r_cx)
				return
			end
			pcall(fs_remove_fn, mctx.archive_path)
			reopen_original_pane(mctx, r_cx, restored_path)
			fallback_launch_new_worktree(
				mctx.prep,
				mctx.branch,
				mctx.wt_path,
				mctx.sid,
				r_cx,
				"Agent 会话迁移失败",
				"已恢复原 Agent 会话，并在 Worktree 中启动了新的 Agent 会话。"
			)
		end
	)
	if not ok_restore then
		handle_restore_failed(u_cx)
	end
end

local function open_migrated_session_pane(mctx: MigrationContext, unpacked_path: string, u_cx: WindowCx)
	local prep = mctx.prep
	local plan_to_apply = prep.tern_session_plan
	if prep.mapped_target ~= nil then
		local live_plan, live_err = cmd_ports.host().query_tern_session_plan(u_cx, prep.mapped_target)
		if live_err ~= nil or live_plan == nil then
			cmd_ports.host().refresh_chrome()
			u_cx:toast(
				"error",
				"Agent 会话已迁移，但打开失败",
				string.format(
					"%s（会话已移至 %s；请在看板卡片点击会话条目恢复。）",
					tostring(live_err),
					mctx.wt_path
				)
			)
			return
		end
		plan_to_apply = live_plan
	end

	cmd_ports.host().run_after_tern_session_plan(
		u_cx,
		prep.mapped_target,
		plan_to_apply,
		function(spawn_cx: WindowCx): boolean
			local ok_term, pane_or_err = pcall(function()
				return spawn_cx.hosts:terminal("local", {
					cwd = mctx.wt_path,
					command = cmd_ports.agent().build_omp_resume_command(unpacked_path),
				})
			end)
			if not ok_term or type(pane_or_err) ~= "number" then
				cmd_ports.host().refresh_chrome()
				spawn_cx:toast(
					"error",
					"Agent 会话已迁移，但打开失败",
					"会话已移至 " .. mctx.wt_path .. "。请在看板卡片点击会话条目恢复。"
				)
				return false
			end
			cmd_ports.host().bind_agent_pane_and_sync(spawn_cx, mctx.sid, pane_or_err, mctx.owner_id)
			return true
		end,
		function(_err_title: string, err_detail: string, active_cx: WindowCx)
			cmd_ports.host().refresh_chrome()
			active_cx:toast(
				"error",
				"Agent 会话已迁移，但打开失败",
				string.format("%s（会话已移至 %s；请在看板卡片点击会话条目恢复。）", err_detail, mctx.wt_path)
			)
		end,
		true
	)
end

local function unpack_in_worktree(mctx: MigrationContext, p_cx: WindowCx?)
	local fs_remove_fn = cmd_ports.host().fs_remove()
	local ok_unpack = pcall(
		cmd_ports.host().process_run(),
		cmd_ports.system().wrap_exec_argv({ mctx.omp_bin, "session", "unpack", mctx.archive_path, "--cwd", mctx.wt_path }),
		{ cwd = mctx.wt_path, env = mctx.env, timeout_ms = 30000 },
		function(unpack_res: any, unpack_cx: WindowCx?)
			local u_cx = unpack_cx or p_cx
			local unpacked_path = if unpack_res and not unpack_res.timed_out and unpack_res.status == 0
				then cmd_ports.agent().parse_unpacked_session_path(unpack_res.stdout or "")
				else nil
			if not unpacked_path then
				handle_unpack_failure(mctx, u_cx)
				return
			end

			pcall(fs_remove_fn, mctx.archive_path)
			cmd_ports.host().mutate_card_async(mctx.prep.proj, mctx.prep.id_key, {
				session_link_upsert = {
					session_id = mctx.sid,
					worktree_branch = mctx.branch,
				},
			}, u_cx, nil)

			if u_cx then
				open_migrated_session_pane(mctx, unpacked_path, u_cx)
			end
		end
	)
	if not ok_unpack then
		handle_unpack_failure(mctx, p_cx)
	end
end

local function attempt_pack(mctx: MigrationContext, attempt: number, cur_cx: WindowCx?, fallback_cx: WindowCx)
	local fs_remove_fn = cmd_ports.host().fs_remove()
	local timer_fn = cmd_ports.host().timer()

	local function fail_pack(target_cx: WindowCx?)
		pcall(fs_remove_fn, mctx.archive_path)
		reopen_original_pane(mctx, target_cx, mctx.src_jsonl)
		fallback_launch_new_worktree(
			mctx.prep,
			mctx.branch,
			mctx.wt_path,
			mctx.sid,
			target_cx,
			"Agent 会话迁移失败",
			"无法打包原会话；已恢复原窗格，并在 Worktree 中启动了新的 Agent 会话。"
		)
	end

	local ok_pack = pcall(
		cmd_ports.host().process_run(),
		cmd_ports.system().wrap_exec_argv({ mctx.omp_bin, "session", "pack", mctx.src_jsonl, mctx.archive_path }),
		{ cwd = mctx.orig_cwd, env = mctx.env, timeout_ms = 30000 },
		function(pack_res: any, pack_cx: WindowCx?)
			local p_cx = pack_cx or cur_cx or fallback_cx
			if pack_res and not pack_res.timed_out and pack_res.status == 0 then
				unpack_in_worktree(mctx, p_cx)
				return
			end
			if attempt < const.WT_PACK_MAX_ATTEMPTS and is_lease_busy_err(pack_res) and timer_fn then
				timer_fn(const.WT_PACK_RETRY_MS, function(t_cx: WindowCx?)
					attempt_pack(mctx, attempt + 1, t_cx or p_cx, fallback_cx)
				end)
				return
			end
			fail_pack(p_cx)
		end
	)
	if not ok_pack then
		fail_pack(cur_cx or fallback_cx)
	end
end

local function migrate_omp_session_to_worktree(
	prep: cmd_ports.PreparedCardSession,
	branch: string,
	wt_path: string,
	orig_cwd: string,
	source_pane: number,
	sid: string,
	src_jsonl: string,
	env: { [string]: string }?,
	done_cx: WindowCx
)
	local mctx: MigrationContext = {
		prep = prep,
		branch = branch,
		wt_path = wt_path,
		orig_cwd = orig_cwd,
		sid = sid,
		src_jsonl = src_jsonl,
		archive_path = next_archive_path(sid),
		omp_bin = cmd_ports.system().resolve_executable(
			"omp",
			cmd_ports.host().cached_shell_path(),
			cmd_ports.host().fs_exists(),
			cmd_ports.host().cached_home()
		) or "omp",
		env = env,
		owner_id = prep.task_id,
	}
	stop_source_agent_pane(done_cx, source_pane)
	attempt_pack(mctx, 1, done_cx, done_cx)
end

local function apply_worktree_for_board_trigger(
	prep: cmd_ports.PreparedCardSession,
	branch: string,
	wt_path: string,
	done_cx: WindowCx?
)
	-- 看板触发：先落盘 `🌿 <branch>`，待 `draft_manager` 捕获会话后合并进 `💬 <uuid> 🌿 <branch> [<title>]`。
	cmd_ports.host().mutate_card_async(prep.proj, prep.id_key, {
		worktree_branch_add = branch,
	}, done_cx, nil)
	if done_cx then
		cmd_session.launch_omp_for_prepared_card(done_cx, prep, wt_path, branch, wt_path)
	end
end

local function apply_worktree_for_agent_pane_trigger(
	prep: cmd_ports.PreparedCardSession,
	branch: string,
	wt_path: string,
	env: { [string]: string }?,
	done_cx: WindowCx?
)
	if not done_cx then
		cmd_ports.host().mutate_card_async(prep.proj, prep.id_key, {
			worktree_branch_add = branch,
		}, nil, nil)
		return
	end

	local source_pane = prep.source_agent_pane :: number
	local sid = prep.source_session_id
	local orig_cwd = if prep.source_agent_cwd and prep.source_agent_cwd ~= ""
		then prep.source_agent_cwd
		else prep.agent_cwd

	-- Guard 2: 原 Agent Pane 已经处于目标 worktree 内，跳过关闭与会话迁移。
	if cmd_ports.worktree().is_path_inside_worktree(orig_cwd, wt_path) then
		if sid and sid ~= "" then
			cmd_ports.host().mutate_card_async(prep.proj, prep.id_key, {
				session_link_upsert = {
					session_id = sid,
					worktree_branch = branch,
				},
			}, done_cx, nil)
		else
			cmd_ports.host().mutate_card_async(prep.proj, prep.id_key, {
				worktree_branch_add = branch,
			}, done_cx, nil)
		end
		done_cx:toast(
			"info",
			"已在目标 Worktree 中",
			"当前 Agent 窗格已处于 Worktree「" .. branch .. "」中。"
		)
		return
	end

	-- 阶段 1（关闭原 Agent Pane 前）：复检工作态并定位原 `.jsonl` 会话文件。
	if cmd_ports.host().is_agent_pane_working(done_cx, source_pane) then
		fallback_launch_new_worktree(
			prep,
			branch,
			wt_path,
			sid,
			done_cx,
			"原 Agent 会话仍在运行",
			"已在 Worktree 中启动新会话；原窗格保持打开。"
		)
		return
	end

	local fs_list_fn = cmd_ports.host().fs_list()
	local src_jsonl: string? = nil
	if sid and sid ~= "" then
		src_jsonl = cmd_ports.agent().find_jsonl_in_cwd(orig_cwd, cmd_ports.host().cached_home(), sid, fs_list_fn)
		if not src_jsonl then
			local known_wts = worktree_index.list_for_base(state.worktree_index, prep.agent_cwd)
			local resolved_p = cmd_ports.agent().resolve_jsonl_path(
				prep.agent_cwd,
				cmd_ports.host().cached_home(),
				sid,
				nil,
				fs_list_fn,
				known_wts
			)
			src_jsonl = resolved_p
		end
	end

	if not sid or sid == "" or not src_jsonl then
		fallback_launch_new_worktree(
			prep,
			branch,
			wt_path,
			sid,
			done_cx,
			"未找到原 Agent 会话文件",
			"已在 Worktree 中启动新会话；原窗格保持打开。"
		)
		return
	end

	migrate_omp_session_to_worktree(prep, branch, wt_path, orig_cwd, source_pane, sid, src_jsonl, env, done_cx)
end

local function handle_resolved_worktree(
	prep: cmd_ports.PreparedCardSession,
	branch: string,
	wt_path: string,
	wt_branch: string?,
	env: { [string]: string }?,
	done_cx: WindowCx?
)
	-- Guard 1: 拒绝目标解析到主仓库 Worktree（含 `agent_cwd` 为子目录或软链接的情况）。
	if cmd_ports.worktree().is_main_worktree(wt_path, prep.agent_cwd, cmd_ports.host().fs_exists()) then
		state.set_wt_state(prep.proj, "Wt_None", "Target branch resolves to main repository")
		cmd_ports.host().refresh_chrome()
		if done_cx then
			done_cx:toast(
				"error",
				"不能将主仓库作为 Worktree",
				"分支「" .. branch .. "」指向主仓库根目录。"
			)
		end
		return
	end

	-- 立即将新建/切换的 Worktree 写入内存拓扑索引（优先读取 Git 元数据获得权威 main_root 与分支名）。
	local inspected = cmd_ports.worktree().inspect_cwd(
		wt_path,
		cmd_ports.host().fs_exists(),
		cmd_ports.host().fs_read()
	)
	worktree_index.upsert(
		state.worktree_index,
		inspected or {
			path = wt_path,
			main_root = prep.agent_cwd,
			branch = wt_branch or branch,
		}
	)

	state.set_wt_state(prep.proj, "Wt_Active", nil)
	cmd_ports.host().refresh_chrome()
	if prep.source_agent_pane == nil then
		apply_worktree_for_board_trigger(prep, branch, wt_path, done_cx)
	else
		apply_worktree_for_agent_pane_trigger(prep, branch, wt_path, env, done_cx)
	end
end

local function exec_wt_create_or_switch(
	prep: cmd_ports.PreparedCardSession,
	wt_bin: string,
	branch: string,
	env: { [string]: string }?,
	argv: { string },
	allow_reuse_fallback: boolean,
	active_cx: WindowCx?
)
	local proc_spawn, proc_run = cmd_ports.host().wt_exec_backends()
	local exec_opts: cmd_ports.WtStreamExecOptions<WindowCx> = {
		cwd = prep.agent_cwd,
		env = env,
		timeout_ms = const.WT_CREATE_TIMEOUT_MS,
		process_spawn = proc_spawn,
		process_run = proc_run,
		timer = cmd_ports.host().timer(),
		on_started = function(pid: number)
			prep.proj.wt_active_pid = pid
		end,
		on_progress = function(prog: string, _prog_cx: WindowCx?)
			cmd_ports.host().update_wt_live_progress(prep.proj, prog)
		end,
	}

	cmd_ports.worktree().exec_wt_streaming(
		cmd_ports.system().wrap_exec_argv(argv),
		exec_opts,
		active_cx,
		function(res: cmd_ports.WtProcessResult?, spawn_err: string?, done_cx: WindowCx?)
			if res == nil then
				state.set_wt_state(prep.proj, "Wt_None", tostring(spawn_err))
				cmd_ports.host().refresh_chrome()
				if done_cx then
					done_cx:toast("error", "启动 wt 失败", tostring(spawn_err))
				end
				return
			end
			local wt_path, wt_branch, parse_err = cmd_ports.worktree().parse_wt_create_result(res, cmd_ports.host().json_decode())
			if not wt_path then
				if allow_reuse_fallback and cmd_ports.worktree().is_branch_already_exists(res) then
					-- 回退执行 `wt switch <branch>` 复用已有分支，期间持续保持 `Wt_Creating` 锁
					exec_wt_create_or_switch(
						prep,
						wt_bin,
						branch,
						env,
						cmd_ports.worktree().build_wt_switch_argv(wt_bin, branch),
						false,
						done_cx or active_cx
					)
					return
				end
				state.set_wt_state(prep.proj, "Wt_None", parse_err)
				cmd_ports.host().refresh_chrome()
				if done_cx then
					done_cx:toast("error", "创建 Worktree 失败", tostring(parse_err))
				end
				return
			end
			handle_resolved_worktree(prep, branch, wt_path, wt_branch, env, done_cx)
		end
	)
end

local function begin_worktree_creation(prompt_cx: WindowCx, prep: cmd_ports.PreparedCardSession, input: string)
	-- SM06 互斥锁：提交前再次确认当前项目未并发进行创建或合入
	local busy, busy_op = state.check_worktree_busy(prep.proj)
	if busy then
		cmd_ports.host().toast_worktree_busy(prompt_cx, busy_op, "creating")
		return
	end

	local branch, branch_err = cmd_ports.worktree().validate_branch_input(input)
	if not branch then
		prompt_cx:toast("error", "分支名无效", tostring(branch_err))
		return
	end

	local wt_bin = cmd_ports.system().resolve_executable(
		"wt",
		cmd_ports.host().cached_shell_path(),
		cmd_ports.host().fs_exists(),
		cmd_ports.host().cached_home()
	)
	if not wt_bin then
		prompt_cx:toast("error", "未找到 Worktrunk (wt)", "请安装 Worktrunk (wt) 或将其加入 PATH。")
		return
	end

	local build_start = cmd_ports.agent().build_omp_start_command
	if build_start ~= nil then
		local omp_cmd, model_err = build_start(prep.model)
		if not omp_cmd then
			prompt_cx:toast("error", "模型配置无效", model_err or "")
			return
		end
		prep.omp_command = omp_cmd
	end

	cmd_ports.host().advance_card_to_doing_if_needed(prep, prompt_cx)
	state.set_wt_state(prep.proj, "Wt_Creating", nil)
	cmd_ports.host().refresh_chrome()

	local env = cmd_ports.system().build_exec_env(cmd_ports.host().cached_shell_path(), cmd_ports.host().cached_home())
	exec_wt_create_or_switch(
		prep,
		wt_bin,
		branch,
		env,
		cmd_ports.worktree().build_wt_create_argv(wt_bin, branch),
		true,
		prompt_cx
	)
end

local function prompt_worktree_branch(
	cx: WindowCx,
	default_branch: string,
	on_submit: (input: string, prompt_cx: WindowCx) -> ()
)
	cx:prompt({
		value = default_branch,
		placeholder = "输入 Worktree 分支名",
		icon = "git-branch",
		action = "创建 Worktree",
	}):next(function(input: string?, _perr: string?, prompt_cx: WindowCx?)
		if input == nil or not prompt_cx then
			return
		end
		on_submit(input, prompt_cx)
	end)
end

function cmd_worktree_create.start_worktree_for_card(
	cx: WindowCx,
	proj: state.ProjectState,
	id_key: string,
	snap: cmd_ports.CardSnapshot
)
	local busy, busy_op = state.check_worktree_busy(proj)
	if busy then
		cmd_ports.host().toast_worktree_busy(cx, busy_op, "creating")
		return
	end

	local prep = cmd_ports.host().prepare_card_snapshot_for_agent(cx, proj, id_key, snap)
	if not prep then
		return
	end

	prompt_worktree_branch(cx, prep.task_id, function(input: string, prompt_cx: WindowCx)
		begin_worktree_creation(prompt_cx, prep, input)
	end)
end

function cmd_worktree_create.run_start_worktree(cx: WindowCx)
	cmd_ports.host().prepare_selected_card_for_agent_async(cx, {
		check_worktree_busy = true,
		allow_linked_agent_pane = true,
	}, function(prep, next_cx)
		local active_cx = next_cx or cx
		if not prep then
			return
		end

		prompt_worktree_branch(active_cx, prep.task_id, function(input: string, prompt_cx: WindowCx)
			-- SM06 互斥锁：提交前再次确认当前项目未并发进行创建或合入
			local busy, busy_op = state.check_worktree_busy(prep.proj)
			if busy then
				cmd_ports.host().toast_worktree_busy(prompt_cx, busy_op, "creating")
				return
			end
			begin_worktree_creation(prompt_cx, prep, input)
		end)
	end)
end

return cmd_worktree_create
