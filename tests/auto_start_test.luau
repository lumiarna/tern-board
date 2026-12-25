--!strict
-- `⚡`（`auto_start`）自动启动会话与提交提示词端到端单元测试套件（基于外部源笔记 `proj.src_map` 与 `source_sync`）。

local cmd_auto_start = require("../lib/app/cmd_auto_start")
local cmd_session = require("../lib/app/cmd_session")
local command_env = require("../lib/infra/host/command_env")
local config = require("../lib/domain/config")
local const = require("../lib/domain/const")
local draft = require("../lib/app/draft")
local omp = require("../lib/infra/agent/omp")
local orchestrator = require("../lib/adapter/orchestrator")
local source_sync = require("../lib/app/source_sync")
local state = require("../lib/domain/state")
local status = require("../lib/domain/status")
local sync_client = require("../lib/adapter/sync_client")
local task_format = require("../lib/domain/task_format")

local cases = 0
local function equal(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(label .. ": expected '" .. tostring(expected) .. "', got '" .. tostring(actual) .. "'", 2)
	end
end

local function test(label: string, run: () -> ())
	cmd_auto_start.reset_runtime_state()
	source_sync.set_on_tasks_changed(nil)
	sync_client.reset()
	local ok, err = pcall(run)
	source_sync.set_on_tasks_changed(nil)
	sync_client.reset()
	cmd_auto_start.reset_runtime_state()
	if not ok then
		error(label .. " FAILED: " .. tostring(err), 2)
	end
	cases += 1
end

local function make_source_task(
	checkbox: string,
	raw_text: string,
	body: string?,
	line_no: number?
): task_format.SourceTask
	local lines: { string } = { "- [" .. checkbox .. "] " .. raw_text }
	if body and body ~= "" then
		for _, bl in ipairs(string.split(body, "\n")) do
			table.insert(lines, "    " .. bl)
		end
	end
	local parsed = task_format.parse_source_tasks(table.concat(lines, "\n") .. "\n", "/tmp/test/tasks.md", nil, nil)
	assert(#parsed == 1, "expected 1 parsed SourceTask, got " .. tostring(#parsed))
	local st = parsed[1]
	if line_no ~= nil then
		st.line = line_no
	end
	return st
end

local tmp_seq = 0
local function make_temp_project(
	suffix: string,
	source_content: string,
	source_rel: string?,
	extra_cfg: { [string]: any }?
): (string, state.ProjectState, string)
	tmp_seq += 1
	local root = "/tmp/tern-board-autostart-" .. suffix .. "-" .. tostring(tmp_seq)
	pcall(tern.fs.remove, root)
	tern.fs.mkdir(root)
	tern.fs.mkdir(root .. "/.tern")
	tern.fs.mkdir(root .. "/Task")

	local rel = source_rel or "Task/Scheduled.md"
	local cfg_tbl: { [string]: any } = {
		sync = {
			scan_paths = { "Task/" },
			inbox_path = "Task/Inbox.md",
			scan_interval = "1m",
		},
	}
	if extra_cfg then
		for k, v in pairs(extra_cfg) do
			cfg_tbl[k] = v
		end
	end
	tern.fs.write(root .. "/.tern/board.json", tern.json.encode(cfg_tbl, true))

	local src_path = root .. "/" .. rel
	tern.fs.write(src_path, source_content)

	local cfg, cfg_err = config.load_config(root, command_env.cached_home, tern.fs.read, tern.json.decode)
	assert(cfg ~= nil, "load_config failed: " .. tostring(cfg_err))
	local proj = state.new_project_state(cfg :: config.BoardConfig, root .. "/data")
	proj.has_scanned = true
	proj.scan_incomplete = false

	local src_tasks = task_format.parse_source_tasks(source_content, src_path, nil, nil)
	for _, st in ipairs(src_tasks) do
		if st.id_status == "valid" and st.id_key then
			proj.src_map[st.id_key] = st
		end
	end
	return root, proj, src_path
end

test("is_card_eligible enforces lane, session link, scheduled/start date, and non-empty prompt gates", function()
	local today = "2026-12-19"

	local c_backlog = make_source_task(
		" ",
		"/skill:daily-report 生成每日构建日报 ⚡ ⏳ 2026-12-19 ➕ 2026-12-19 🆔 S20261219",
		"",
		1
	)
	equal(cmd_auto_start.is_card_eligible(c_backlog, today), true, "Backlog + ⚡ + today scheduled is eligible")

	local c_ready = make_source_task("<", "巡检任务 ⚡ 🆔 R1", "", 2)
	equal(cmd_auto_start.is_card_eligible(c_ready, today), true, "Ready + ⚡ without date is eligible")

	local c_doing = make_source_task("/", "进行中 ⚡ 🆔 D1", "", 3)
	equal(cmd_auto_start.is_card_eligible(c_doing, today), false, "Doing card excluded")

	local c_review = make_source_task("?", "待验收 ⚡ 🆔 V1", "", 4)
	equal(cmd_auto_start.is_card_eligible(c_review, today), false, "Review card excluded")

	local c_done = make_source_task("x", "已完成 ⚡ ✅ 2026-12-19 🆔 X1", "", 5)
	equal(cmd_auto_start.is_card_eligible(c_done, today), false, "Done card excluded")

	local c_linked = make_source_task(
		" ",
		"已有会话 ⚡ 🆔 L1",
		"💬 01a282e5-39d1-710e-9801-ac75c126f1f8 已有会话",
		6
	)
	equal(cmd_auto_start.is_card_eligible(c_linked, today), false, "card with existing 💬 link excluded")

	local c_future_sched = make_source_task(" ", "未来计划 ⚡ ⏳ 2026-12-20 🆔 F1", "", 7)
	equal(cmd_auto_start.is_card_eligible(c_future_sched, today), false, "future ⏳ excluded on 2026-12-19")
	equal(cmd_auto_start.is_card_eligible(c_future_sched, "2026-12-20"), true, "future ⏳ eligible on 2026-12-20")

	local c_future_start = make_source_task("<", "未来开始 ⚡ 🛫 2026-12-20 🆔 F2", "", 8)
	equal(cmd_auto_start.is_card_eligible(c_future_start, today), false, "future YYYY-MM-DD 🛫 excluded")
	equal(cmd_auto_start.is_card_eligible(c_future_start, "2026-12-20"), true, "future YYYY-MM-DD 🛫 eligible on date")
	equal(cmd_auto_start.normalize_iso_date("20-12-2026"), nil, "DD-MM-YYYY rejected by normalize_iso_date")
	equal(cmd_auto_start.normalize_iso_date("2026-12-20T09:00:00"), nil, "ISO timestamp rejected by normalize_iso_date")

	local c_past_sched = make_source_task(" ", "逾期计划 ⚡ ⏳ 2026-12-18 🆔 P1", "", 9)
	equal(cmd_auto_start.is_card_eligible(c_past_sched, today), true, "past ⏳ eligible")

	local c_empty_prompt = make_source_task(" ", "⚡ ⏳ 2026-12-19 🆔 E1", "", 10)
	equal(cmd_auto_start.is_card_eligible(c_empty_prompt, today), false, "empty clean_title and empty body skipped")

	local c_empty_title_with_body = make_source_task(" ", "⚡ ⏳ 2026-12-19 🆔 E2", "仅正文提示词\n- 步骤1", 12)
	equal(
		cmd_auto_start.is_card_eligible(c_empty_title_with_body, today),
		true,
		"empty clean_title with non-empty body is eligible"
	)

	local c_empty_title_meta_only = make_source_task(
		" ",
		"⚡ ⏳ 2026-12-19 🆔 E3",
		"🌿 feat/only-meta\n⚠️ Agent Session ID not detected",
		13
	)
	equal(
		cmd_auto_start.is_card_eligible(c_empty_title_meta_only, today),
		false,
		"empty clean_title with metadata-only body skipped"
	)

	local c_no_lightning = make_source_task(" ", "普通任务 🆔 N1", "", 11)
	equal(cmd_auto_start.is_card_eligible(c_no_lightning, today), false, "card without ⚡ excluded")
end)

test("end-to-end auto-start submits prompt via cx.agents:start, preserves ⚡, advances to Doing, and links SM05 session", function()
	local task_line = "- [ ] /skill:daily-report 生成每日构建日报 ⚡ ⏳ 2026-12-19 ➕ 2026-12-19 🆔 S20261219"
	local src_md = "# Scheduled Tasks\n\n" .. task_line .. "\n"
	local root, proj, src_path = make_temp_project("e2e", src_md, "Task/Scheduled.md")

	local events: { string } = {}
	local started_opts: { any } = {}
	local paste_calls = 0
	local toasts: { { level: string, title: string, detail: string? } } = {}
	local timers: { () -> () } = {}
	local dir_files: { [string]: { string } } = {}
	local file_contents: { [string]: string } = {}

	local dm = draft.new_manager({
		host = {
			fs_list = function(dir: string): { string }
				table.insert(events, "snapshot:" .. dir)
				return dir_files[dir] or {}
			end,
			fs_read = function(path: string, _max: number?): string
				return file_contents[path] or ""
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function(_ms: number, fn: (cx: any?) -> ())
				table.insert(timers, function()
					fn(nil)
				end)
			end,
			paste_to_pane = function(_pane: number, _txt: string, _cx: any?, cb: (boolean, any?) -> ())
				paste_calls += 1
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, false
			end,
		},
		on_agent_session_linked = function(card, sid, title, _pane, link_cx, wt_branch)
			table.insert(events, "linked:" .. sid .. ":" .. tostring(title))
			source_sync.mutate_card(card.proj, card.id_key, {
				session_link_upsert = {
					session_id = sid,
					title = title,
					worktree_branch = wt_branch,
				},
			}, link_cx)
		end,
		on_title_updated = function() end,
	})

	local function drain_timers()
		local guard = 0
		while #timers > 0 and guard < 20 do
			guard += 1
			local fn = table.remove(timers, 1) :: () -> ()
			fn()
		end
	end

	local fake_cx = {
		agents = {
			start = function(_s: any, opts: any): number
				table.insert(events, "agents:start:" .. tostring(opts.prompt))
				table.insert(started_opts, opts)
				return 77
			end,
			list = function()
				return {}
			end,
		},
		session = {
			panes = function()
				return {}
			end,
		},
		toast = function(_s: any, level: string, title: string, detail: string?)
			table.insert(toasts, { level = level, title = title, detail = detail })
		end,
	} :: any

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = dm,
		timer = function(_ms: number, fn: (cx: any?) -> ())
			table.insert(timers, function()
				fn(fake_cx)
			end)
		end,
	})

	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	drain_timers()

	equal(#started_opts, 1, "agents:start invoked once")
	equal(started_opts[1].prompt, "/skill:daily-report 生成每日构建日报", "prompt strips ⚡ and dates")
	equal(paste_calls, 0, "auto-submit never invokes bracketed paste_to_pane")

	-- SM05 核心不变量 10：snapshot_candidate_dirs 必须在 cx.agents:start 之前执行
	local first_snap_idx: number? = nil
	local start_idx: number? = nil
	for idx, ev in ipairs(events) do
		if first_snap_idx == nil and ev:sub(1, 9) == "snapshot:" then
			first_snap_idx = idx
		end
		if start_idx == nil and ev:sub(1, 13) == "agents:start:" then
			start_idx = idx
		end
	end
	assert(
		first_snap_idx ~= nil and start_idx ~= nil and first_snap_idx < start_idx,
		"before_by_dir frozen before agents:start"
	)

	-- 外部源笔记推进为 Doing [/] 并保留 ⚡
	equal(proj.src_map["s20261219"].lane, "Doing", "source task advanced to Doing")
	local updated_src = tern.fs.read(src_path)
	assert(
		updated_src:find("- [/] /skill:daily-report 生成每日构建日报 ⚡", 1, true) ~= nil,
		"Scheduled.md updated to Doing [/] and preserves ⚡"
	)

	-- 模拟 omp 进入 working 并生成新 .jsonl 会话文件
	local candidate_dirs = omp.candidate_session_dirs_for_cwd(proj.cfg.agent_cwd, command_env.cached_home)
	local sdir = candidate_dirs[1]
	local sid = "01a29000-1111-7000-8000-123456789abc"
	local fname = "2026-12-19T21-00-00_" .. sid .. ".jsonl"
	dir_files[sdir] = { fname }
	file_contents[sdir .. "/" .. fname] = tern.json.encode({
		type = "session",
		id = sid,
	}) .. "\n" .. tern.json.encode({
		type = "title",
		title = "生成每日构建日报",
	}) .. "\n"

	dm:on_agent_state({ pane = 77, old = "idle", new = "working" }, fake_cx)
	drain_timers()

	local src_after_link = tern.fs.read(src_path)
	assert(
		src_after_link:find("💬 " .. sid .. " 生成每日构建日报", 1, true) ~= nil,
		"SM05 wrote back session link + title to external source note"
	)

	-- 再次扫描不重复触发
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	drain_timers()
	equal(#started_opts, 1, "subsequent scan does not re-trigger Doing/linked card")

	pcall(tern.fs.remove, root)
end)

test("scan_incomplete, duplicate conflicts, and nil WindowCx block or defer auto-start safely", function()
	local src_md = "- [ ] 守护测试 ⚡ 🆔 G1\n"
	local root, proj = make_temp_project("guards", src_md)

	local launch_count = 0
	local fake_cx = {
		agents = {
			start = function()
				launch_count += 1
				return 88
			end,
			list = function()
				return {}
			end,
		},
		session = {
			panes = function()
				return {}
			end,
		},
		toast = function() end,
	} :: any

	local dm = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function()
				return ""
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function() end,
			paste_to_pane = function(_p, _t, _c, cb)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, false
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = dm,
		timer = function(_ms, fn)
			fn(fake_cx)
		end,
	})

	-- 1. nil WindowCx 延迟且不抑制
	cmd_auto_start.scan_and_enqueue(proj, nil, nil, "2026-12-19")
	equal(launch_count, 0, "nil WindowCx does not launch")

	-- 2. proj.scan_incomplete 拦截
	proj.scan_incomplete = true
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	equal(launch_count, 0, "proj.scan_incomplete blocks auto-start")
	proj.scan_incomplete = false

	-- 3. proj.has_sync_conflicts / proj.duplicate_keys 拦截
	proj.has_sync_conflicts = true
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	equal(launch_count, 0, "proj.has_sync_conflicts blocks auto-start")
	proj.has_sync_conflicts = false

	proj.duplicate_keys["g1"] = true
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	equal(launch_count, 0, "proj.duplicate_keys blocks auto-start")
	proj.duplicate_keys["g1"] = nil

	-- 4. ScanCommitResult.conflicts / scan_incomplete / invalidated 拦截
	cmd_auto_start.scan_and_enqueue(proj, {
		src_map = proj.src_map,
		source_files_updated = 0,
		conflicts = { {} :: any },
		errors = {},
	}, fake_cx, "2026-12-19")
	equal(launch_count, 0, "res.conflicts blocks auto-start")

	cmd_auto_start.scan_and_enqueue(proj, {
		src_map = proj.src_map,
		source_files_updated = 0,
		scan_incomplete = true,
		errors = {},
	}, fake_cx, "2026-12-19")
	equal(launch_count, 0, "res.scan_incomplete blocks auto-start")

	cmd_auto_start.scan_and_enqueue(proj, {
		src_map = proj.src_map,
		source_files_updated = 0,
		invalidated = true,
		errors = {},
	}, fake_cx, "2026-12-19")
	equal(launch_count, 0, "res.invalidated blocks auto-start")

	-- 5. 所有守卫解除后正常派发
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	equal(launch_count, 1, "deferred card launches once guards clear")

	pcall(tern.fs.remove, root)
end)

test("multi-task queue serializes across distinct agent.tag_sessions without clobbering Tern Session switches", function()
	local dir_a = "/tmp/tern-board-autostart-repo-a-" .. tostring(tmp_seq + 100)
	local dir_b = "/tmp/tern-board-autostart-repo-b-" .. tostring(tmp_seq + 100)
	pcall(tern.fs.remove, dir_a)
	pcall(tern.fs.remove, dir_b)
	tern.fs.mkdir(dir_a)
	tern.fs.mkdir(dir_b)

	local src_md = table.concat({
		"- [ ] 任务 A ⚡ #repo-a 🆔 M1",
		"- [ ] 任务 B ⚡ #repo-b 🆔 M2",
		"",
	}, "\n")
	local root, proj = make_temp_project("multi", src_md, nil, {
		agent = {
			tag_sessions = {
				["repo-a"] = { session = "sess-a", cwd = dir_a },
				["repo-b"] = { session = "sess-b", cwd = dir_b },
			},
		},
	})

	local trace: { string } = {}
	local current_sess = { id = 1, name = "main", host = 1, current = true }
	local all_sess = {
		{ id = 1, name = "main", host = 1, current = true },
		{ id = 2, name = "sess-a", host = 1, current = false },
		{ id = 3, name = "sess-b", host = 1, current = false },
	}
	local timers: { () -> () } = {}
	local pane_seq = 100

	local fake_cx = {
		sessions = {
			current = function()
				return current_sess
			end,
			list = function()
				return all_sess
			end,
			switch = function(_s: any, target: any)
				for _, s in ipairs(all_sess) do
					s.current = (s.id == target or s.name == target)
					if s.current then
						current_sess = s
					end
				end
				table.insert(trace, "switch:" .. current_sess.name)
			end,
		},
		hosts = {
			list = function()
				return { { id = 1, kind = "local" } }
			end,
		},
		agents = {
			start = function(_s: any, opts: any): number
				pane_seq += 1
				table.insert(trace, "start:" .. current_sess.name .. ":" .. tostring(opts.prompt))
				return pane_seq
			end,
			list = function()
				return {}
			end,
		},
		session = {
			panes = function()
				return {}
			end,
		},
		toast = function() end,
	} :: any

	local dm = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function()
				return ""
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function() end,
			paste_to_pane = function(_p, _t, _c, cb)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, false
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = dm,
		timer = function(_ms, fn)
			table.insert(timers, function()
				fn(fake_cx)
			end)
		end,
	})

	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	-- 队列尚未排空时重复扫描不得重复入队
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")

	local steps = 0
	while #timers > 0 and steps < 20 do
		steps += 1
		local fn = table.remove(timers, 1) :: () -> ()
		fn()
	end

	equal(#trace, 4, "exactly 2 switches and 2 starts in strict serial order")
	equal(trace[1], "switch:sess-a", "step 1 switches to sess-a")
	equal(trace[2], "start:sess-a:任务 A", "step 2 starts 任务 A in sess-a before switching to sess-b")
	equal(trace[3], "switch:sess-b", "step 3 switches to sess-b")
	equal(trace[4], "start:sess-b:任务 B", "step 4 starts 任务 B in sess-b")
	equal(proj.src_map["m1"].lane, "Doing", "M1 advanced to Doing")
	equal(proj.src_map["m2"].lane, "Doing", "M2 advanced to Doing")

	pcall(tern.fs.remove, root)
	pcall(tern.fs.remove, dir_a)
	pcall(tern.fs.remove, dir_b)
end)

test("launch failure keeps original lane, suppresses repeat toasts, and retries after card or config change", function()
	local src_md = "- [ ] 失败重试测试 ⚡ 🆔 E1\n"
	local root, proj, src_path = make_temp_project("fail", src_md)

	local should_fail = true
	local start_calls = 0
	local toasts: { { level: string, title: string } } = {}
	local fake_cx = {
		agents = {
			start = function()
				start_calls += 1
				if should_fail then
					error("omp not ready")
				end
				return 99
			end,
			list = function()
				return {}
			end,
		},
		session = {
			panes = function()
				return {}
			end,
		},
		toast = function(_s: any, level: string, title: string)
			table.insert(toasts, { level = level, title = title })
		end,
	} :: any

	local dm = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function()
				return ""
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function() end,
			paste_to_pane = function(_p, _t, _c, cb)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, false
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = dm,
		timer = function(_ms, fn)
			fn(fake_cx)
		end,
	})

	-- Case 1: agent_cwd 不存在 -> 保持 Backlog 并抑制后续重复告警
	local orig_cwd = proj.cfg.agent_cwd
	proj.cfg.agent_cwd = "/tmp/tern-board-does-not-exist-999999"
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	equal(proj.src_map["e1"].lane, "Backlog", "missing cwd keeps card in Backlog")
	equal(#toasts, 1, "missing cwd emits 1 error toast")
	equal(toasts[1].level, "error", "toast is error")

	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	equal(#toasts, 1, "repeat scan with unchanged config/card suppresses duplicate error toast")

	-- Case 2: 修复 agent_cwd 解除抑制；此时 agents:start 抛错 -> 保持 Backlog 且抑制
	proj.cfg.agent_cwd = orig_cwd
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	equal(start_calls, 1, "fixing cwd cleared suppression and attempted start")
	equal(proj.src_map["e1"].lane, "Backlog", "failed start keeps card in Backlog")
	equal(#toasts, 2, "failed start emits 1 error toast")

	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	equal(start_calls, 1, "unchanged failed card suppressed on next scan")
	equal(#toasts, 2, "no duplicate toast on suppressed start failure")

	-- Case 3: 修改卡片内容解除抑制并重试成功
	should_fail = false
	local updated_md = "- [ ] 失败重试测试 v2 ⚡ 🆔 E1\n"
	tern.fs.write(src_path, updated_md)
	local parsed = task_format.parse_source_tasks(updated_md, src_path, nil, nil)
	proj.src_map["e1"] = parsed[1]

	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	equal(start_calls, 2, "card edit cleared suppression and retried")
	equal(proj.src_map["e1"].lane, "Doing", "successful retry advances card to Doing")

	pcall(tern.fs.remove, root)
end)

test("manual start_session_for_card on ⚡ card keeps paste-only flow and strips ⚡ from pasted prompt", function()
	local src_md = "- [ ] 手动运行闪电任务 ⚡ 🆔 K1\n"
	local root, proj = make_temp_project("manual", src_md)

	local terminal_calls = 0
	local agents_start_calls = 0
	local pasted_prompts: { string } = {}
	local timers: { () -> () } = {}

	local dm = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function()
				return ""
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function(_ms, fn)
				table.insert(timers, function()
					fn(nil)
				end)
			end,
			paste_to_pane = function(_pane, prompt_text, _cx, cb)
				table.insert(pasted_prompts, prompt_text)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, nil
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	local fake_cx = {
		hosts = {
			terminal = function()
				terminal_calls += 1
				return 55
			end,
		},
		agents = {
			start = function()
				agents_start_calls += 1
				return 56
			end,
			list = function()
				return {}
			end,
		},
		session = {
			panes = function()
				return {}
			end,
		},
		toast = function() end,
	} :: any

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = dm,
		timer = function(_ms, fn)
			table.insert(timers, function()
				fn(fake_cx)
			end)
		end,
	})

	local snap = command_env.project_card(proj, "k1", proj.src_map["k1"], nil)
	cmd_session.start_session_for_card(fake_cx, proj, "k1", snap)

	local guard = 0
	while #timers > 0 and guard < 20 do
		guard += 1
		local fn = table.remove(timers, 1) :: () -> ()
		fn()
	end

	equal(terminal_calls, 1, "manual start_session still uses hosts:terminal")
	equal(agents_start_calls, 0, "manual start_session does not auto-submit via agents:start")
	equal(#pasted_prompts, 1, "manual start_session pasted prompt")
	equal(pasted_prompts[1], "手动运行闪电任务 ", "pasted prompt strips ⚡ and appends trailing space")

	pcall(tern.fs.remove, root)
end)

test("fallback auto-start uses hosts:terminal + agents:ask when agents:start is unavailable", function()
	local src_md = "- [ ] 回退提交测试 ⚡ 🆔 FB1\n"
	local root, proj = make_temp_project("fallback", src_md)

	local asked: { { pane: number, text: string } } = {}
	local fake_cx = {
		hosts = {
			terminal = function()
				return 123
			end,
		},
		agents = {
			ask = function(_s: any, pane: number, prompt_text: string)
				table.insert(asked, { pane = pane, text = prompt_text })
			end,
			list = function()
				return {}
			end,
		},
		session = {
			panes = function()
				return {}
			end,
		},
		toast = function() end,
	} :: any

	local dm = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function()
				return ""
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function() end,
			paste_to_pane = function(_p, _t, _c, cb)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, false
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = dm,
		timer = function(_ms, fn)
			fn(fake_cx)
		end,
	})

	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, "2026-12-19")
	equal(#asked, 1, "agents:ask called once")
	equal(asked[1].pane, 123, "agents:ask targeted terminal pane 123")
	equal(asked[1].text, "回退提交测试", "agents:ask received clean prompt without ⚡")
	equal(proj.src_map["fb1"].lane, "Doing", "card advanced to Doing on fallback path")

	pcall(tern.fs.remove, root)
end)

test("source_sync mutation hook triggers auto-start immediately and respects duplicate conflict guard", function()
	local today = os.date("%Y-%m-%d")
	local tomorrow = os.date("%Y-%m-%d", os.time() + 86400)
	local src_md = table.concat({
		"- [ ] 看板拖拽任务 ⚡ ⏳ " .. tomorrow .. " 🆔 C1",
		"- [ ] 面板加闪电任务 ⏳ " .. tomorrow .. " 🆔 C2",
		"- [ ] 重复阻塞任务 ⚡ ⏳ " .. tomorrow .. " 🆔 C3",
		"",
	}, "\n")
	local root, proj = make_temp_project("ch1", src_md)

	local started_prompts: { string } = {}
	local timers: { () -> () } = {}
	local fake_cx = {
		agents = {
			start = function(_s: any, opts: any): number
				table.insert(started_prompts, tostring(opts.prompt))
				return 300 + #started_prompts
			end,
			list = function()
				return {}
			end,
		},
		session = {
			focused = function()
				return nil
			end,
			panes = function()
				return {}
			end,
		},
		toast = function() end,
	} :: any

	local dm = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function()
				return ""
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function() end,
			paste_to_pane = function(_p, _t, _c, cb)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, false
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = dm,
		timer = function(_ms, fn)
			table.insert(timers, function()
				fn(fake_cx)
			end)
		end,
	})

	local function drain_timers()
		local guard = 0
		while #timers > 0 and guard < 20 do
			guard += 1
			local fn = table.remove(timers, 1) :: () -> ()
			fn()
		end
	end

	orchestrator.wire_board_changed_hooks()

	-- 1. 通过 batch_mutate_cards 将 C1 拖到 Today -> 立刻触发自动启动
	local ok_drag, drag_err = source_sync.batch_mutate_cards(proj, {
		{ id_key = "c1", patch = { scheduled = today } },
	}, fake_cx)
	assert(ok_drag, "drag mutate failed: " .. tostring(drag_err))
	drain_timers()
	equal(#started_prompts, 1, "drag to today triggered C1 immediately")
	equal(started_prompts[1], "看板拖拽任务", "C1 prompt stripped ⚡")
	equal(proj.src_map["c1"].lane, "Doing", "C1 advanced to Doing")

	-- 2. 通过 mutate_card 给 C2 标题加上 ⚡ 并设为今天 -> 立刻触发自动启动
	local ok_edit, edit_err = source_sync.mutate_card(proj, "c2", {
		clean_title = "编辑层加闪电任务 ⚡",
		scheduled = today,
	}, fake_cx)
	assert(ok_edit, "edit mutate failed: " .. tostring(edit_err))
	drain_timers()
	equal(#started_prompts, 2, "edit save triggered C2 immediately")
	equal(started_prompts[2], "编辑层加闪电任务", "C2 prompt stripped ⚡")
	equal(proj.src_map["c2"].lane, "Doing", "C2 advanced to Doing")

	-- 3. 项目存在重复冲突时拦截自动启动
	proj.has_sync_conflicts = true
	local ok_dup, dup_err = source_sync.batch_mutate_cards(proj, {
		{ id_key = "c3", patch = { scheduled = today } },
	}, fake_cx)
	assert(ok_dup, "mutate C3 failed: " .. tostring(dup_err))
	drain_timers()
	equal(#started_prompts, 2, "has_sync_conflicts blocked auto-start for C3")
	equal(proj.src_map["c3"].lane, "Backlog", "C3 remained in Backlog while conflicts exist")

	pcall(tern.fs.remove, root)
end)

test("omp.build_omp_start_command and build_omp_resume_command map roles, slugs, :thinking splits, and shell-quote args", function()
	equal((command_env :: any).build_omp_start_command, nil, "build_omp_start_command moved off command_env")
	equal((command_env :: any).build_omp_resume_command, nil, "build_omp_resume_command moved off command_env")
	equal(
		omp.build_omp_resume_command("/tmp/a'b/session.jsonl"),
		"omp --resume '/tmp/a'\\''b/session.jsonl'",
		"build_omp_resume_command single-quote escapes paths"
	)

	local cmd_nil, err_nil = omp.build_omp_start_command(nil)
	equal(cmd_nil, "omp", "nil model returns bare omp")
	equal(err_nil, nil, "nil model has no error")

	local cmd_role, err_role = omp.build_omp_start_command("neon")
	equal(cmd_role, "omp --model 'neon'", "logical role uses --model")
	equal(err_role, nil, "role has no error")
	equal(status.is_omp_command_string(cmd_role), true, "status recognizes omp --model 'neon'")

	local cmd_role_effort, err_re = omp.build_omp_start_command("opus:high")
	equal(cmd_role_effort, "omp --model 'opus' --thinking 'high'", "role:effort splits into --model and --thinking")
	equal(err_re, nil, "role:effort has no error")

	local cmd_slug, err_slug = omp.build_omp_start_command("magpie/group/gpt-astra")
	equal(cmd_slug, "omp --model 'magpie/group/gpt-astra'", "bare full slug uses --model")
	equal(err_slug, nil, "bare slug has no error")

	local cmd_slug_effort, err_se =
		omp.build_omp_start_command("antigravity-acp-provider/gemini-4-neon:xhigh")
	equal(
		cmd_slug_effort,
		"omp --model 'antigravity-acp-provider/gemini-4-neon' --thinking 'xhigh'",
		"full slug + :xhigh splits into --model and --thinking"
	)
	equal(err_se, nil, "full slug + :xhigh has no error")
	equal(status.is_omp_command_string(cmd_slug_effort), true, "status recognizes full omp command")

	local cmd_colon_ver, err_cv = omp.build_omp_start_command("ollama/qwen3:32b")
	equal(cmd_colon_ver, "omp --model 'ollama/qwen3:32b'", "non-thinking colon suffix kept intact")
	equal(err_cv, nil, "version tag has no error")

	for _, bad in ipairs({ "", "   ", "-evil", "neon:", "bad$char", "neon;rm" }) do
		local c, e = omp.build_omp_start_command(bad)
		equal(c, nil, "invalid model rejected: " .. bad)
		assert(type(e) == "string" and e ~= "", "invalid model returns error message: " .. bad)
	end
end)

test("auto-start and manual start pass 🤖 model command to omp and block invalid model without falling back to default", function()
	local today = "2026-12-19"
	local src_md = table.concat({
		"- [ ] /skill:daily-report 日报 ⚡ 🤖 neon ⏳ " .. today .. " 🆔 M1",
		"- [ ] 深度分析 ⚡ 🤖 antigravity-acp-provider/gemini-4-neon:xhigh ⏳ " .. today .. " 🆔 M2",
		"- [ ] 非法模型任务 ⚡ 🤖 bad$model ⏳ " .. today .. " 🆔 M3",
		"- [ ] 手动启动任务 🤖 opus:high 🆔 M4",
		"",
	}, "\n")
	local root, proj = make_temp_project("model", src_md)

	local agent_starts: { { prompt: string, command: string? } } = {}
	local terminal_starts: { { command: string? } } = {}
	local toasts: { { level: string, title: string, detail: string? } } = {}
	local timers: { () -> () } = {}
	local next_pane = 800

	local fake_cx = {
		session = {
			name = function()
				return "main"
			end,
			panes = function()
				return {}
			end,
			focused = function()
				return 1
			end,
		},
		agents = {
			start = function(_self: any, opts: any)
				next_pane += 1
				table.insert(agent_starts, { prompt = opts.prompt, command = opts.command })
				return next_pane
			end,
			list = function()
				return {}
			end,
		},
		hosts = {
			terminal = function(_self: any, _host: any, opts: any)
				next_pane += 1
				table.insert(terminal_starts, { command = opts.command })
				return next_pane
			end,
		},
		toast = function(_self: any, level: string, title: string, detail: string?)
			table.insert(toasts, { level = level, title = title, detail = detail })
		end,
	} :: any

	local dm = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function()
				return ""
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function() end,
			paste_to_pane = function(_p, _t, _c, cb)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, false
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = dm,
		timer = function(_ms, fn)
			table.insert(timers, function()
				fn(fake_cx)
			end)
		end,
	})

	local function drain_timers()
		local guard = 0
		while #timers > 0 and guard < 30 do
			guard += 1
			local fn = table.remove(timers, 1) :: () -> ()
			fn()
		end
	end

	-- 自动启动扫描 M1（角色）、M2（slug:effort）、M3（非法模型 -> 拦截并抑制）
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, today)
	drain_timers()

	equal(#agent_starts, 2, "only valid M1 and M2 launched via agents:start")
	equal(agent_starts[1].command, "omp --model 'neon'", "M1 passed role command")
	equal(agent_starts[1].prompt, "/skill:daily-report 日报", "M1 prompt stripped 🤖 neon")
	equal(
		agent_starts[2].command,
		"omp --model 'antigravity-acp-provider/gemini-4-neon' --thinking 'xhigh'",
		"M2 split slug and thinking level"
	)
	equal(agent_starts[2].prompt, "深度分析", "M2 prompt stripped full slug")
	equal(proj.src_map["m3"].lane, "Backlog", "invalid M3 stayed in Backlog")

	local saw_model_err = false
	for _, t in ipairs(toasts) do
		if t.level == "error" and t.title == "模型配置无效" then
			saw_model_err = true
		end
	end
	equal(saw_model_err, true, "invalid M3 emitted error toast")

	-- 未修复 M3 时重复扫描保持抑制
	local toast_count_before = #toasts
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, today)
	drain_timers()
	equal(#toasts, toast_count_before, "invalid M3 failure suppressed on rescan")

	-- 手动 start_session_for_card 在 M4 上传递 --model 'opus' --thinking 'high'
	local snap_m4 = command_env.project_card(proj, "m4", proj.src_map["m4"], nil)
	cmd_session.start_session_for_card(fake_cx, proj, "m4", snap_m4)
	drain_timers()
	equal(#terminal_starts, 1, "manual M4 launched via hosts:terminal")
	equal(terminal_starts[1].command, "omp --model 'opus' --thinking 'high'", "manual M4 passed model+thinking command")

	pcall(tern.fs.remove, root)
end)

test("auto-start includes stripped body notes, condenses toast to single line, and resets suppression on body edit", function()
	local today = "2026-12-21"
	local src_md = table.concat({
		"- [ ] 汇总每周进度 ⚡ ⏳ 2026-12-21 🆔 AB1",
		"    汇总本周已合入 PR",
		"      - 标注阻塞项",
		"    🌿 feat/ignored",
		"    ⚠️ Agent Session ID not detected",
		"- [ ] ⚡ ⏳ 2026-12-21 🆔 AB2",
		"    --check 仅正文自动启动",
		"    第二行补充说明",
		"",
	}, "\n")
	local root, proj, src_path = make_temp_project("body-auto", src_md)

	local started: { { prompt: string } } = {}
	local toasts: { { level: string, title: string, detail: string? } } = {}
	local should_fail_ab1 = false

	local fake_cx = {
		agents = {
			start = function(_self: any, opts: any)
				if should_fail_ab1 then
					error("temporary failure")
				end
				table.insert(started, { prompt = opts.prompt })
				return 900 + #started
			end,
			list = function()
				return {}
			end,
		},
		session = {
			panes = function()
				return {}
			end,
		},
		toast = function(_self: any, level: string, title: string, detail: string?)
			table.insert(toasts, { level = level, title = title, detail = detail })
		end,
	} :: any

	local dm = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function()
				return ""
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function() end,
			paste_to_pane = function(_p, _t, _c, cb)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, false
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = dm,
		timer = function(_ms, fn)
			fn(fake_cx)
		end,
	})

	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, today)
	equal(#started, 2, "both AB1 and AB2 auto-started")
	equal(
		started[1].prompt,
		"汇总每周进度\n\n汇总本周已合入 PR\n  - 标注阻塞项",
		"AB1 prompt includes user body notes and strips metadata lines"
	)
	equal(
		started[2].prompt,
		"--check 仅正文自动启动\n第二行补充说明",
		"AB2 prompt uses body when clean_title is empty"
	)
	equal(toasts[1].detail, "汇总每周进度", "AB1 success toast condenses to single-line title")
	equal(toasts[2].detail, "--check 仅正文自动启动", "AB2 success toast falls back to first non-empty body line")

	-- 验证修改正文解除失败抑制
	local fail_md = "- [ ] 正文失败抑制 ⚡ ⏳ 2026-12-21 🆔 AB3\n    初始正文\n"
	tern.fs.write(src_path, fail_md)
	proj.src_map = {}
	local parsed = task_format.parse_source_tasks(fail_md, src_path, nil, nil)
	proj.src_map["ab3"] = parsed[1]

	should_fail_ab1 = true
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, today)
	local toasts_after_fail = #toasts
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, today)
	equal(#toasts, toasts_after_fail, "unchanged body stays suppressed")

	should_fail_ab1 = false
	proj.src_map["ab3"].body = "更新后的正文"
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, today)
	equal(#started, 3, "body edit cleared suppression and launched AB3")
	equal(started[3].prompt, "正文失败抑制\n\n更新后的正文", "AB3 launched with updated body")

	pcall(tern.fs.remove, root)
end)

test("R-01: normalize_iso_date validates leap years/month days and dead normalize_hhmm is removed", function()
	equal((cmd_auto_start :: any).normalize_hhmm, nil, "dead normalize_hhmm export deleted")
	equal(cmd_auto_start.normalize_iso_date("2026-02-30"), nil, "rejects 2026-02-30")
	equal(cmd_auto_start.normalize_iso_date("2026-02-29"), nil, "rejects non-leap 2026-02-29")
	equal(cmd_auto_start.normalize_iso_date("2024-02-29"), "2024-02-29", "accepts leap year 2024-02-29")
	equal(cmd_auto_start.normalize_iso_date("2026-04-31"), nil, "rejects 30-day month day 31")
	equal(cmd_auto_start.normalize_iso_date("2026-13-01"), nil, "rejects month 13")
	equal(cmd_auto_start.normalize_iso_date("2026-00-10"), nil, "rejects month 00")
end)

test("R-01: auto-start holds in_flight until async Doing writeback settles and suppresses writeback failures", function()
	local today = "2026-12-22"
	local src_md = table.concat({
		"- [ ] 异步推进竞态验证 ⚡ ⏳ 2026-12-22 🆔 AR1",
		"- [ ] 写回失败防刷屏验证 ⚡ ⏳ 2026-12-22 🆔 AR2",
		"",
	}, "\n")
	local root, proj = make_temp_project("r01-async-doing", src_md)

	local started_prompts: { string } = {}
	local toasts: { { level: string, title: string, detail: string? } } = {}
	local pending_rpc_replies: { { id_key: string, reply: (answer: any, err: string?, next_cx: any) -> () } } = {}

	sync_client.set_transport(function(cx, payload, on_reply)
		if payload.op == "mutate_card" then
			table.insert(pending_rpc_replies, {
				id_key = tostring(payload.id_key),
				reply = function(answer, err, next_cx)
					on_reply(answer, err, next_cx or cx)
				end,
			})
			return true
		end
		return false
	end)

	local fake_cx = {
		agents = {
			start = function(_self: any, opts: any)
				table.insert(started_prompts, tostring(opts.prompt))
				return 950 + #started_prompts
			end,
			list = function()
				return {}
			end,
		},
		session = {
			panes = function()
				return {}
			end,
		},
		toast = function(_self: any, level: string, title: string, detail: string?)
			table.insert(toasts, { level = level, title = title, detail = detail })
		end,
	} :: any

	local dm = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function()
				return ""
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function() end,
			paste_to_pane = function(_p, _t, _c, cb)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, false
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = dm,
		timer = function(_ms, fn)
			fn(fake_cx)
		end,
	})

	-- 首次入队：AR1 启动 omp，但其 Doing 写回 RPC 仍在途（proj.src_map["ar1"].lane 仍为 Backlog）
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, today)
	equal(#started_prompts, 1, "AR1 launched once while Doing writeback is in-flight")
	equal(#pending_rpc_replies, 1, "AR1 Doing mutation RPC is pending")
	equal(proj.src_map["ar1"].lane, "Backlog", "AR1 local mirror not yet updated to Doing")

	-- 在 Doing 写回完成前再次并发触发扫描：in_flight 必须阻止 AR1 被重复入队重拉，且队列尚未推进到 AR2
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, today)
	equal(#started_prompts, 1, "concurrent rescan while Doing RPC is in-flight never double-launches AR1")

	-- 完成 AR1 的 Doing 写回：释放 AR1 in_flight 并继续泵送队列启动 AR2
	local ar1_done = table.clone(proj.src_map["ar1"])
	ar1_done.lane = "Doing"
	local rpc1 = table.remove(pending_rpc_replies, 1) :: any
	rpc1.reply({ ok = true, src_task = ar1_done }, nil, fake_cx)
	equal(proj.src_map["ar1"].lane, "Doing", "AR1 updated to Doing after RPC reply")
	equal(#started_prompts, 2, "queue advanced to AR2 only after AR1 Doing writeback settled")
	equal(#pending_rpc_replies, 1, "AR2 Doing mutation RPC is now pending")

	-- 令 AR2 的 Doing 写回失败：必须记入 suppressed_failures，后续扫描禁止无限重拉
	local rpc2 = table.remove(pending_rpc_replies, 1) :: any
	rpc2.reply({ ok = false, err = "CAS conflict on disk" }, nil, fake_cx)
	equal(proj.src_map["ar2"].lane, "Backlog", "AR2 stayed in Backlog after writeback failure")
	local toast_cnt = #toasts
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, today)
	equal(#started_prompts, 2, "failed Doing writeback enters suppressed_failures and prevents infinite re-launch")
	equal(#toasts, toast_cnt, "suppressed AR2 emits no duplicate error toast")

	-- 当 AR2 内容变更后，抑制解除，允许重新自动启动
	proj.src_map["ar2"].body = "修复冲突后重试"
	cmd_auto_start.scan_and_enqueue(proj, nil, fake_cx, today)
	equal(#started_prompts, 3, "editing AR2 clears failure suppression and allows retry")

	pcall(tern.fs.remove, root)
end)

test("R-01: authoritative nil get_card_detail (ok == true) evicts stale src_map and never falls back", function()
	local src_md = "- [/] 已被外部删除的旧缓存卡 🆔 DEL1\n"
	local root, proj = make_temp_project("r01-auth-del", src_md)
	assert(proj.src_map["del1"] ~= nil, "seeded stale local src_map entry")

	local prev_by_pid = state.projects_by_pid
	local prev_linked = command_env.panes.linked_task_by_pane
	state.projects_by_pid = { [proj.cfg.pid] = proj }
	command_env.panes.linked_task_by_pane = { [601] = "DEL1" }

	local focused_pane = 600
	local fake_cx = {
		session = {
			focused = function()
				return focused_pane
			end,
			pane = function(_self: any, p: number)
				if p == 600 then
					return { pane = 600, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = root }
				elseif p == 601 then
					return { pane = 601, kind = "agent", cwd = root }
				end
				return nil
			end,
			panes = function()
				return {}
			end,
			tabs = function()
				return {}
			end,
		},
		toast = function() end,
	} :: any

	local prev_ports = command_env.get_app_ports()
	local simulate_rpc_mode: "authoritative_deleted" | "transport_err" = "transport_err"
	command_env.set_app_ports({
		collect_linked_session_ids = prev_ports.collect_linked_session_ids,
		mutate_card = prev_ports.mutate_card,
		mutate_card_async = prev_ports.mutate_card_async,
		build_omp_start_command = prev_ports.build_omp_start_command,
		kv_get = function(k: string)
			if k == const.KV_BOARD_SELECTIONS then
				return { ["600"] = { pid = proj.cfg.pid, root = root, id_key = "del1" } }
			end
			return nil
		end,
		get_card_detail_async = function(_p, _id_key, cx, cb)
			if simulate_rpc_mode == "authoritative_deleted" then
				cb(nil, cx, true)
			else
				cb(nil, cx, false)
			end
		end,
	})
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
			on_pane_session_file = function()
				return false
			end,
		},
	})

	-- 1. 非权威失败（ok == false）仍允许兜底读本地缓存
	local fallback_snap: any = nil
	command_env.resolve_card_snapshot_by_id_async(proj, "del1", fake_cx, function(_nk, snap)
		fallback_snap = snap
	end)
	assert(fallback_snap ~= nil, "non-authoritative RPC failure still falls back to local cache")

	-- 2. Host 权威确认卡片已删除（ok == true, fetched == nil）：清理本地旧缓存并直接返回 nil
	simulate_rpc_mode = "authoritative_deleted"
	local auth_nk: string? = "unchanged"
	local auth_snap: any = "unchanged"
	local auth_src: any = "unchanged"
	command_env.resolve_card_snapshot_by_id_async(proj, "del1", fake_cx, function(nk, snap, st)
		auth_nk, auth_snap, auth_src = nk, snap, st
	end)
	equal(auth_nk, nil, "resolve_card_snapshot_by_id_async returns nil key on authoritative deletion")
	equal(auth_snap, nil, "resolve_card_snapshot_by_id_async returns nil snap on authoritative deletion")
	equal(auth_src, nil, "resolve_card_snapshot_by_id_async returns nil src_task on authoritative deletion")
	equal(proj.src_map["del1"], nil, "stale proj.src_map entry evicted")

	-- 3. 看板选中路径与聚焦关联 Agent Pane 路径均不得回退读旧 src_map
	proj.src_map["del1"] = make_source_task("/", "再次注入的过期缓存 🆔 DEL1", "", 1)
	focused_pane = 600
	local board_resolved_src: any = "unchanged"
	command_env.resolve_focused_or_selected_card_async(fake_cx, function(_aborted, _lp, _p, _id, st)
		board_resolved_src = st
	end)
	equal(board_resolved_src, nil, "board selection path refuses stale src_map on authoritative nil")
	equal(proj.src_map["del1"], nil, "board selection path evicted stale src_map")

	proj.src_map["del1"] = make_source_task("/", "关联窗格路径过期缓存 🆔 DEL1", "", 1)
	focused_pane = 601
	local pane_resolved_src: any = "unchanged"
	command_env.resolve_focused_or_selected_card_async(fake_cx, function(_aborted, _lp, _p, _id, st)
		pane_resolved_src = st
	end)
	equal(pane_resolved_src, nil, "linked agent pane path refuses stale src_map on authoritative nil")
	equal(proj.src_map["del1"], nil, "linked agent pane path evicted stale src_map")

	command_env.set_app_ports(prev_ports)
	command_env.panes.linked_task_by_pane = prev_linked
	state.projects_by_pid = prev_by_pid
	pcall(tern.fs.remove, root)
end)

return cases
