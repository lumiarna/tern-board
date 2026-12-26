--!strict
-- Tests for Layer 3 & Layer 4 `omp`, `draft` (SM05), `worktree` (SM06), and board editor bridge:
-- 1. `omp`: CWD encoding, active Git worktree session dir discovery (layout-agnostic),
--    stat-free timestamp descending sort, and batch `head -n 1` output parsing
-- 2. `draft` (SM05 & Core Invariant 10): Static `before_by_dir` snapshot frozen at `Spawning` (never re-snapped in `Composing`),
--    capturing pre-created `omp 18.18+` `.jsonl` files and inline `🌿 <branch>` linking
-- 3. `worktree` (SM06): `wt merge` argv construction, JSON parsing, `already_absent` recognition, and conflict extraction
-- 4. `source_sync` & `commands`: Add task (1B prompt), Link Session exclusion, SM01/SM06 metadata roundtrip

local agent_probe = require("../lib/infra/agent/agent_probe")
local board_bridge = require("../lib/adapter/board_bridge")
local cmd_session = require("../lib/app/cmd_session")
local cmd_worktree_create = require("../lib/app/cmd_worktree_create")
local command_env = require("../lib/infra/host/command_env")
local commands = require("../lib/adapter/commands")
local config = require("../lib/domain/config")
local const = require("../lib/domain/const")
local draft = require("../lib/app/draft")
local git_worktree = require("../lib/infra/worktree/git_worktree")
local omp = require("../lib/infra/agent/omp")
local orchestrator = require("../lib/adapter/orchestrator")
local path_util = require("../lib/domain/path_util")
local paths = require("../lib/infra/fs/paths")
local scanner = require("../lib/app/scanner")
local source_sync = require("../lib/app/source_sync")
local state = require("../lib/domain/state")
local status = require("../lib/domain/status")
local task_body = require("../lib/domain/task_body")
local task_properties = require("../lib/domain/task_properties")
local task_writeback = require("../lib/domain/task_writeback")
local worktree = require("../lib/infra/worktree/worktree")
local worktree_index = require("../lib/domain/worktree_index")

local function run_start_session_for_task(cx: any, proj: state.ProjectState, id_key: string)
	command_env.resolve_card_snapshot_by_id_async(proj, id_key, cx, function(nk, snap, _src, ncx)
		local active_cx = ncx or cx
		if nk and snap then
			cmd_session.start_session_for_card(active_cx, proj, nk, snap)
			board_bridge.publish_agent_states(active_cx)
		end
	end)
end

local function run_start_worktree_for_task(cx: any, proj: state.ProjectState, id_key: string)
	command_env.resolve_card_snapshot_by_id_async(proj, id_key, cx, function(nk, snap, _src, ncx)
		local active_cx = ncx or cx
		if nk and snap then
			cmd_worktree_create.start_worktree_for_card(active_cx, proj, nk, snap)
			board_bridge.publish_agent_states(active_cx)
		end
	end)
end

local function run_open_session_for_task(cx: any, proj: state.ProjectState, id_key: string, target_sid: string?)
	command_env.resolve_card_snapshot_by_id_async(proj, id_key, cx, function(nk, snap, _src, ncx)
		local active_cx = ncx or cx
		if nk and snap then
			cmd_session.open_session_for_card(active_cx, proj, nk, snap, target_sid)
			board_bridge.publish_agent_states(active_cx)
		end
	end)
end

local function seed_git_worktree(main_root: string, wt_path: string, wt_id: string, branch: string?)
	local norm_main = path_util.normalize(main_root)
	local norm_wt = path_util.normalize(wt_path)
	local meta_dir = norm_main .. "/.git/worktrees/" .. wt_id
	pcall(tern.fs.mkdir, norm_main .. "/.git")
	pcall(tern.fs.mkdir, norm_main .. "/.git/worktrees")
	pcall(tern.fs.mkdir, meta_dir)
	pcall(tern.fs.mkdir, norm_wt)
	tern.fs.write(norm_main .. "/.git/HEAD", "ref: refs/heads/main\n")
	tern.fs.write(meta_dir .. "/gitdir", norm_wt .. "/.git\n")
	tern.fs.write(meta_dir .. "/commondir", "../..\n")
	tern.fs.write(
		meta_dir .. "/HEAD",
		if branch ~= nil and branch ~= "" then ("ref: refs/heads/" .. branch .. "\n") else "0123456789abcdef0123456789abcdef01234567\n"
	)
	tern.fs.write(norm_wt .. "/.git", "gitdir: " .. meta_dir .. "\n")
end

local function seed_source_note(proj: state.ProjectState, note_path: string, content: string)
	tern.fs.write(note_path, content)
	local parsed = task_writeback.parse_source_tasks(
		content,
		note_path,
		proj.cfg.default_tag_key,
		proj.cfg.exclude_tag_keys
	)
	source_sync.commit_full_scan(proj, parsed, proj.epoch)
end

local function parse_note_lanes(
	note_path: string,
	default_tag_key: string?,
	exclude_tag_keys: { string }?
): { [string]: { task_writeback.SourceTask } }
	local lanes: { [string]: { task_writeback.SourceTask } } = {
		Backlog = {},
		Ready = {},
		Doing = {},
		Review = {},
		Done = {},
	}
	if not tern.fs.exists(note_path) then
		return lanes
	end
	local parsed = task_writeback.parse_source_tasks(tern.fs.read(note_path), note_path, default_tag_key, exclude_tag_keys)
	for _, t in ipairs(parsed) do
		if t.importable and t.lane and lanes[t.lane] then
			table.insert(lanes[t.lane], t)
		end
	end
	return lanes
end

local cases = 0
local function equal(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(label .. ": expected '" .. tostring(expected) .. "', got '" .. tostring(actual) .. "'", 2)
	end
end

local function test(label: string, run: () -> ())
	local ok, err = pcall(run)
	if not ok then
		error(label .. " FAILED: " .. tostring(err), 2)
	end
	cases += 1
end

-- 1. `omp`: CWD encoding, automatic worktree dir discovery, and batch `head -n 1` parsing
test("omp discovers main and worktree session directories and batch-parses head -n 1 titles", function()
	equal(
		omp.encode_cwd("/Users/dev/Workspace/tern-board", "/Users/dev"),
		"-Workspace-tern-board",
		"home-relative cwd encoding"
	)
	equal(
		omp.encode_cwd("/tmp/repo", "/Users/dev"),
		"--tmp-repo--",
		"outside-home cwd encoding"
	)

	local sibling_wt = "/Users/test/Workspace/tern-board.A12"
	local active_wts: { worktree_index.WorktreeEntry } = {
		{ path = sibling_wt, main_root = "/Users/test/Workspace/tern-board", branch = "A12" },
	}
	local mock_dirs: { [string]: { string } } = {
		["/Users/test/.omp/agent/sessions"] = {
			"-Workspace-tern-board",
			"-Workspace-tern-board.A12",
			"-Workspace-tern-board.merged-gone",
			"-Workspace-other",
		},
		["/Users/test/.omp/agent/sessions/-Workspace-tern-board"] = {
			"2026-11-07T10-00-00Z_11111111-1111-1111-1111-111111111111.jsonl",
			"2026-11-08T09-00-00Z_22222222-2222-2222-2222-222222222222.jsonl",
		},
		["/Users/test/.omp/agent/sessions/-Workspace-tern-board.A12"] = {
			"2026-11-08T11-00-00Z_33333333-3333-3333-3333-333333333333.jsonl",
		},
		["/Users/test/.omp/agent/sessions/-Workspace-tern-board.merged-gone"] = {
			"2026-11-08T12-00-00Z_44444444-4444-4444-4444-444444444444.jsonl",
		},
	}

	local discovered = omp.discover_session_dirs_for_cwd(
		"/Users/test/Workspace/tern-board",
		"/Users/test",
		function(dir: string): { string }
			return mock_dirs[dir] or {}
		end,
		active_wts
	)
	equal(#discovered, 2, "discovered main repo dir + active sibling worktree A12 dir (excludes deleted worktrees)")
	equal(discovered[1].worktree_branch, nil, "1st dir is main repo")
	equal(discovered[2].worktree_branch, "A12", "2nd dir has worktree_branch A12")
	equal(discovered[2].worktree_path, sibling_wt, "2nd dir keeps actual sibling worktree path")

	-- Test `omp.list_sessions` with excluded UUID and single batch `head -n 1` call
	local mock_files: { [string]: string } = {
		["/Users/test/.omp/agent/sessions/-Workspace-tern-board.A12/2026-11-08T11-00-00Z_33333333-3333-3333-3333-333333333333.jsonl"] = '{"type":"title","v":1,"title":"Worktree A12 Session"}\n',
		["/Users/test/.omp/agent/sessions/-Workspace-tern-board/2026-11-08T09-00-00Z_22222222-2222-2222-2222-222222222222.jsonl"] = '{"type":"title","v":1,"title":"Main Repo Session"}\n',
	}
	local proc_calls = 0
	local fs_read_calls = 0
	local listed: { omp.OmpSessionInfo } = {}
	omp.list_sessions(
		"/Users/test/Workspace/tern-board",
		"/Users/test",
		{ ["11111111-1111-1111-1111-111111111111"] = true }, -- exclude oldest
		30,
		function(dir: string): { string }
			return mock_dirs[dir] or {}
		end,
		function(_argv: { string }, _opts: any, _cb: any)
			proc_calls += 1
		end,
		function(path: string, max_bytes: number?): string
			fs_read_calls += 1
			equal(max_bytes, const.HEADER_FAST_READ_MAX_BYTES, "L1 fast path enforces bounded 64 KiB fs_read")
			return mock_files[path] or ""
		end,
		tern.json.decode,
		nil,
		function(sessions: { omp.OmpSessionInfo })
			listed = sessions
		end,
		nil,
		active_wts
	)

	equal(proc_calls, 0, "zero external head process invocations")
	equal(fs_read_calls, 2, "reads bounded headers for 2 candidate sessions")
	equal(#listed, 2, "2 candidate sessions returned (excluded 1)")
	equal(listed[1].session_id, "33333333-3333-3333-3333-333333333333", "newest session first")
	equal(listed[1].worktree_branch, "A12", "worktree branch preserved")
	equal(listed[1].title, "Worktree A12 Session", "bounded fs_read title 1 parsed")
	equal(listed[2].session_id, "22222222-2222-2222-2222-222222222222", "second newest session")
	equal(listed[2].title, "Main Repo Session", "bounded fs_read title 2 parsed")
end)

-- 2. `draft` (SM05 & Core Invariant 10): Static snapshot frozen before omp spawn
test("draft manager freezes initial_files before omp spawn and never blacklists pre-created omp 18.18+ .jsonl files", function()
	local session_dir = "/Users/test/.omp/agent/sessions/-Workspace-tern-board"
	local files_in_dir: { string } = {
		"2026-11-01T00-00-00Z_aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa.jsonl",
	}
	local file_contents: { [string]: string } = {}
	local scheduled_timers: { { ms: number, fn: (any) -> () } } = {}
	local linked_sid: string? = nil
	local linked_title: string? = nil
	local linked_branch: string? = nil
	local healed_title: string? = nil

	local mgr = draft.new_manager({
		host = {
			fs_list = function(_d: string): { string }
				return files_in_dir
			end,
			fs_read = function(p: string): string
				return file_contents[p] or ""
			end,
			process_run = nil,
			json_decode = tern.json.decode,
			now_ms = function(): number
				return 1000
			end,
			timer = function(ms: number, fn: (any) -> ())
				table.insert(scheduled_timers, { ms = ms, fn = fn })
			end,
			paste_to_pane = function(_pane: number, _text: string, cx: any, cb: (boolean, any) -> ())
				cb(true, cx)
			end,
			is_pane_ready = function(_pane: number): (boolean, boolean?)
				return true, false
			end,
		},
		on_agent_session_linked = function(_card, sid, title, _pane, _cx, wt_branch)
			linked_sid = sid
			linked_title = title
			linked_branch = wt_branch
		end,
		on_title_updated = function(_card, _sid, title, _cx, _wt_branch)
			healed_title = title
		end,
	})

	-- Step 1: Freeze snapshot BEFORE spawning omp
	local frozen = mgr:snapshot_candidate_dirs({ session_dir })

	-- Step 2: Simulate omp 18.18+ immediately pre-creating its .jsonl file at startup BEFORE paste completes!
	local new_filename = "2026-11-08T12-00-00Z_bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb.jsonl"
	local new_filepath = session_dir .. "/" .. new_filename
	table.insert(files_in_dir, new_filename)
	file_contents[new_filepath] = '{"type":"title","v":1,"title":""}\n'

	-- Step 3: Register draft with the frozen snapshot (pasting happens now in Composing)
	mgr:register_draft({
		pane = 42,
		card = { proj = {}, id_key = "a1", task_id = "A1", worktree_branch = "feat-a1" },
		agent_cwd = "/Users/test/Workspace/tern-board",
		candidate_dirs = { session_dir },
		prompt = "Implement feature #API",
		worktree_branch = "feat-a1",
		before_by_dir = frozen,
	}, nil)

	-- Step 4: User presses Enter -> agent_state transitions to "working"
	mgr:on_agent_state({ pane = 42, old = "idle", new = "working" }, nil)
	assert(#scheduled_timers > 0, "discovery poll timer scheduled")
	local poll_timer = scheduled_timers[#scheduled_timers]
	poll_timer.fn(nil)

	-- Verify the pre-created .jsonl file WAS captured (not blacklisted by paste!)
	equal(linked_sid, "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb", "pre-created .jsonl captured")
	equal(linked_title, nil, "initially untitled (Linked_Untitled)")
	equal(linked_branch, "feat-a1", "worktree branch passed to link callback")

	-- Step 5: omp writes title to line 1 of .jsonl and emits `title` event -> heals to Linked_Titled
	file_contents[new_filepath] = '{"type":"title","v":1,"title":"Generated OMP Title"}\n'
	mgr:on_title({ pane = 42, title = "ignored terminal window title" }, nil)
	equal(healed_title, "Generated OMP Title", "title healed from .jsonl line 1, not terminal ev.title")
end)

-- 3. `worktree` (SM06): `wt merge` argv, JSON result parsing, `already_absent` handling, and conflict diagnostics
test("worktree.build_wt_merge_argv, parse_wt_merge_result, and merge_worktree_for_card handle merged, already_absent, and conflict", function()
	local argv = worktree.build_wt_merge_argv("/opt/homebrew/bin/wt", "A1", "/Users/test/Workspace/tern-board")
	equal(table.concat(argv, " "), "/opt/homebrew/bin/wt -C /Users/test/Workspace/tern-board merge --branch A1 --format json -y", "build_wt_merge_argv matches spec")

	-- Case 1: Normal merge JSON output (or Already up to date with main)
	local parsed_ok, err_ok = worktree.parse_wt_merge_result({
		status = 0,
		stdout = '{"committed":false,"squashed":false,"rebased":false,"removed":true}',
		stderr = "✓ Already up to date with main\n✓ Removed worktree & branch A1",
		timed_out = false,
	}, tern.json.decode)
	equal(err_ok, nil, "no error on status 0 merge")
	assert(parsed_ok ~= nil, "parsed_ok returned")
	if parsed_ok then
		equal(parsed_ok.outcome, "merged", "outcome is merged")
		equal(parsed_ok.removed, true, "removed is true")
	end

	-- Case 2: Branch/worktree already cleaned up manually (`✗ No branch or worktree named A1`)
	local parsed_absent, err_absent = worktree.parse_wt_merge_result({
		status = 1,
		stdout = "",
		stderr = "\226\156\151 No branch or worktree named A1",
		timed_out = false,
	}, tern.json.decode)
	equal(err_absent, nil, "no error when branch/worktree already absent")
	assert(parsed_absent ~= nil, "parsed_absent returned")
	if parsed_absent then
		equal(parsed_absent.outcome, "already_absent", "outcome is already_absent")
	end


	-- Case 2b: Pre-merge hook fails with generic "file does not exist" -> MUST NOT be misclassified as already_absent!
	local parsed_hook_err, err_hook = worktree.parse_wt_merge_result({
		status = 1,
		stdout = "",
		stderr = "\226\156\151 Pre-merge command failed\nError: config file does not exist",
		timed_out = false,
	}, tern.json.decode)
	equal(parsed_hook_err, nil, "generic 'does not exist' in hook failure is NOT treated as already_absent")
	assert(err_hook ~= nil and err_hook:find("Pre-merge command failed", 1, true) ~= nil, "hook failure error preserved")
	-- Case 3: Rebase conflict or pre-merge hook failure -> returns nil, err_msg
	local conflict_res: worktree.WtMergeResult? = nil
	local conflict_err: string? = nil
	local deps: worktree.MergeCardWorktreeDeps<any> = {
		wt_bin = "/opt/homebrew/bin/wt",
		repo_cwd = "/Users/test/Workspace/tern-board",
		home = "/Users/test",
		path_env = "/opt/homebrew/bin:/usr/bin",
		json_decode = tern.json.decode,
		process_run = function(run_argv: { string }, _opts: any, cb: any)
			equal(run_argv[4], "merge", "invokes wt merge")
			equal(run_argv[5], "--branch", "passes --branch")
			equal(run_argv[6], "feat-conflict", "passes branch name")
			cb({
				status = 1,
				stdout = "",
				stderr = "\226\156\151 Rebase onto main failed due to conflicts\nCONFLICT (content): Merge conflict in lib/commands.luau",
				timed_out = false,
			}, nil)
		end,
	}
	worktree.merge_worktree_for_card("feat-conflict", deps, nil, function(res, err)
		conflict_res = res
		conflict_err = err
	end)
	equal(conflict_res, nil, "conflict returns nil result")
	assert(conflict_err ~= nil and conflict_err:find("Rebase onto main failed", 1, true) ~= nil, "extracts conflict error message")
end)

test("Complete task command: branchless card closes live Agent Pane & marks Done; worktree card runs wt merge, checkpoints branches, or launches conflict omp session", function()
	local commands = require("../lib/adapter/commands")
	local state = require("../lib/domain/state")
	local registered: { [string]: any } = {}
	commands.register(function(def: any)
		registered[def.id] = def
	end)
	assert(registered["complete-task"] ~= nil, "complete-task command registered")

	local tmp_root = "/tmp/tern-board-complete-task-test"
	local tmp_wt_a2 = "/tmp/tern-board-complete-task-test.A2"
	local notes_dir = tmp_root .. "/notes"
	local note_path = notes_dir .. "/tasks.md"
	pcall(tern.fs.remove, tmp_root)
	pcall(tern.fs.remove, tmp_wt_a2)
	pcall(tern.fs.mkdir, tmp_root)
	pcall(tern.fs.mkdir, tmp_root .. "/.tern")
	pcall(tern.fs.mkdir, notes_dir)
	seed_git_worktree(tmp_root, tmp_wt_a2, "A2", "A2")
	tern.fs.write(
		tmp_root .. "/.tern/mdboard.json",
		tern.json.encode({ sync = { scan_paths = { notes_dir }, inbox_path = note_path } }, true)
	)

	local cfg: config.BoardConfig = {
		root = tmp_root,
		pid = "completetest-12345678",
		name = "completetest",
		scan_paths = { notes_dir },
		inbox_path = note_path,
		scan_interval_ms = 60000,
		agent_cwd = tmp_root,
	}
	local proj = state.new_project_state(cfg, tmp_root .. "/data")
	state.register_project(proj)

	-- 写入外部源笔记，包含 2 张卡片：A1（无分支，1 条会话链接）与 A2（带 🌿 A2，位于 Review）
	local sid1 = "11111111-1111-1111-1111-111111111111"
	local sid2 = "22222222-2222-2222-2222-222222222222"
	local initial_note = table.concat({
		"- [/] Branchless task ➕ 2026-11-08 🆔 A1",
		"    💬 " .. sid1 .. " Session one",
		"- [?] Worktree task ➕ 2026-11-08 🆔 A2",
		"    💬 " .. sid2 .. " 🌿 A2 Worktree session",
	}, "\n") .. "\n"
	seed_source_note(proj, note_path, initial_note)

	local closed_panes: { number } = {}
	local toasts: { { kind: string, title: string, detail: string? } } = {}
	local terminal_spawns: { { cwd: string?, command: string? } } = {}
	local registered_drafts: { any } = {}

	local fake_draft_mgr: any = {
		snapshot_candidate_dirs = function()
			return {}
		end,
		register_draft = function(_self: any, entry: any)
			table.insert(registered_drafts, entry)
		end,
	}

	local merge_exit_status = 1
	local merge_stdout = ""
	local merge_stderr = "\226\156\151 Rebase onto main failed due to conflicts"
	local make_cx: () -> any

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = fake_draft_mgr,
		fs_exists = function(p: string): boolean
			if p:sub(-3) == "/wt" then
				return true
			end
			return tern.fs.exists(p)
		end,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[2] == "-C" and argv[4] == "merge" then
				cb({
					status = merge_exit_status,
					stdout = merge_stdout,
					stderr = merge_stderr,
					timed_out = false,
				}, make_cx())
				return
			end
		end,
	})

	make_cx = function(): any
		return {
			session = {
				focused = function()
					return 10
				end,
				pane = function(_self: any, p: number)
					if p == 501 then
						return { pane = 501, kind = "terminal", cwd = tmp_root }
					elseif p == 502 then
						return { pane = 502, kind = "terminal", cwd = tmp_wt_a2 }
					end
					return nil
				end,
				panes = function()
					return {
						{ pane = 10, kind = "terminal", cwd = tmp_root, tab = 1 },
						{ pane = 502, kind = "terminal", cwd = tmp_wt_a2, tab = 1 },
					}
				end,
				tabs = function()
					return { { id = 1, cwd = tmp_root } }
				end,
				read = function()
					return nil
				end,
			},
			layout = {
				close = function(_self: any, p: number)
					table.insert(closed_panes, p)
				end,
				focus = function() end,
			},
			hosts = {
				list = function()
					return {}
				end,
				terminal = function(_self: any, _h: any, opts: any)
					table.insert(terminal_spawns, opts)
					return 601
				end,
			},
			sessions = {
				current = function()
					return { id = 1, name = "main", host = 1, current = true, locked = false, tabs = 1 }
				end,
				list = function()
					return {}
				end,
			},
			toast = function(_self: any, kind: string, title: string, detail: string?)
				table.insert(toasts, { kind = kind, title = title, detail = detail })
			end,
		}
	end

	-- Subcase A: Complete branchless card A1 -> closes live pane 501, moves A1 to Done, shows "Task completed"
	command_env.panes.live_panes[sid1] = 501
	proj.last_selected_id_key = "a1"
	registered["complete-task"].run(make_cx())
	equal(#closed_panes, 1, "closed live pane 501 for branchless card A1")
	equal(closed_panes[1], 501, "closed pane id is 501")
	equal(command_env.panes.live_panes[sid1], nil, "cleaned live_panes[sid1]")
	equal(proj.src_map["a1"].lane, "Done", "A1 moved to Done")
	assert(proj.src_map["a1"].completed ~= nil, "A1 has ✅ completed")
	equal(toasts[#toasts].title, "任务已完成", "toast is 任务已完成")

	-- Subcase B2: Complete worktree card A2 when wt merge fails with conflict -> stays in Review, keeps 🌿 A2, launches new omp session in worktree with conflict draft
	closed_panes = {}
	command_env.panes.live_panes[sid2] = 502
	proj.last_selected_id_key = "a2"
	registered["complete-task"].run(make_cx())

	equal(proj.wt_state, "Wt_Conflict", "wt_state is Wt_Conflict on merge failure")
	equal(#closed_panes, 0, "live pane 502 NOT closed on merge conflict")
	equal(proj.src_map["a2"].lane, "Review", "card A2 stays in Review lane on conflict")
	assert(proj.src_map["a2"].body:find("🌿 A2", 1, true) ~= nil, "card A2 retains 🌿 A2 on conflict")
	equal(#terminal_spawns, 1, "spawned 1 new omp session for conflict resolution")
	equal(terminal_spawns[1].cwd, tmp_wt_a2, "spawned omp in existing sibling worktree directory")
	equal(#registered_drafts, 1, "registered conflict draft in draft_manager")
	equal(registered_drafts[1].worktree_branch, "A2", "conflict draft bound to worktree_branch A2")
	assert(
		registered_drafts[1].prompt:find("wt merge --branch A2 failed", 1, true) ~= nil,
		"conflict draft prompt contains wt merge failure diagnostic"
	)

	-- Subcase B1: Conflict resolved, user runs Complete task on A2 again -> wt merge succeeds -> closes pane 502, strips 🌿 A2, moves A2 to Done
	merge_exit_status = 0
	merge_stdout = '{"committed":true,"squashed":true,"rebased":true,"removed":true}'
	merge_stderr = "✓ Merged A2 into main"
	registered["complete-task"].run(make_cx())

	equal(proj.wt_state, "Wt_None", "wt_state reset to Wt_None after successful merge")
	assert(#closed_panes >= 1 and closed_panes[1] == 502, "closed associated Agent Pane 502 after merge")
	equal(proj.src_map["a2"].lane, "Done", "card A2 moved to Done after merge")
	assert(proj.src_map["a2"].completed ~= nil, "card A2 has ✅ completed")
	equal(proj.src_map["a2"].body, "💬 " .. sid2 .. " Worktree session", "🌿 A2 stripped while preserving 💬 session link history")
	equal(toasts[#toasts].title, "已合并 Worktree 并完成任务", "toast is 已合并 Worktree 并完成任务")

	-- Subcase B3: Multi-branch card (🌿 B1 and 🌿 B2) where B1 merges cleanly and B2 conflicts:
	-- B1 is checkpointed (🌿 B1 stripped from body), card stays in Review with 🌿 B2, and omp launches in repo_cwd when B2 worktree dir does not exist
	local sid3 = "33333333-3333-3333-3333-333333333333"
	local sid4 = "44444444-4444-4444-4444-444444444444"
	local multi_note = table.concat({
		"- [?] Multi branch task ➕ 2026-11-08 🆔 A3",
		"    💬 " .. sid3 .. " 🌿 B1 First branch session",
		"    💬 " .. sid4 .. " 🌿 B2 Second branch session",
	}, "\n") .. "\n"
	seed_source_note(proj, note_path, multi_note)

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = fake_draft_mgr,
		fs_exists = function(p: string): boolean
			if p:sub(-3) == "/wt" then
				return true
			end
			return tern.fs.exists(p)
		end,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[2] == "-C" and argv[4] == "merge" then
				local br = argv[6]
				if br == "B1" then
					cb({
						status = 0,
						stdout = "",
						stderr = "\226\156\151 No branch or worktree named B1",
						timed_out = false,
					}, make_cx())
				else
					cb({
						status = 1,
						stdout = "",
						stderr = "\226\156\151 Pre-merge hook failed",
						timed_out = false,
					}, make_cx())
				end
				return
			end
		end,
	})

	terminal_spawns = {}
	registered_drafts = {}
	proj.last_selected_id_key = "a3"
	registered["complete-task"].run(make_cx())

	equal(proj.wt_state, "Wt_Conflict", "wt_state is Wt_Conflict after B2 fails")
	equal(proj.src_map["a3"].lane, "Review", "card A3 stays in Review")
	equal(
		proj.src_map["a3"].body,
		"💬 " .. sid3 .. " First branch session\n💬 " .. sid4 .. " 🌿 B2 Second branch session",
		"B1 was checkpointed (🌿 B1 stripped, 💬 sid3 kept) while 🌿 B2 remains intact"
	)
	equal(#terminal_spawns, 1, "spawned omp for B2 failure")
	equal(terminal_spawns[1].cwd, tmp_root, "fallback to repo_cwd when worktree for B2 does not exist")
	pcall(tern.fs.remove, tmp_wt_a2)
	equal(registered_drafts[1].worktree_branch, "B2", "draft bound to B2")

end)


-- 5. `Add task` command & `Edit Task -> Link Session`: board-wide session exclusion, untitled fallback, paste duplicate guard, and Doing creation
test("Add task command and Edit Task Link Session enforce board-wide session exclusion, untitled fallback, and Doing creation", function()
	local tmp_base = "/tmp/tern-board-add-task-test"
	local tmp_home = tmp_base .. "/home"
	local tmp_root = tmp_home .. "/workspace"
	local tmp_notes = tmp_root .. "/notes"
	local tmp_inbox = tmp_notes .. "/inbox.md"
	local tmp_data = tmp_base .. "/data"
	pcall(tern.fs.mkdir, tmp_base)
	pcall(tern.fs.mkdir, tmp_home)
	pcall(tern.fs.mkdir, tmp_root)
	pcall(tern.fs.mkdir, tmp_notes)
	pcall(tern.fs.mkdir, tmp_data)
	pcall(tern.fs.remove, tmp_data .. "/next-id")
	local sid_linked = "11111111-aaaa-bbbb-cccc-111111111111"
	local sid_titled = "22222222-aaaa-bbbb-cccc-222222222222"
	local sid_untitled = "33333333-aaaa-bbbb-cccc-333333333333"
	local sid_pasted = "99999999-8888-7777-6666-555555555555"

	local tmp_wt_auth = tmp_home .. "/workspace.feat-auth"
	seed_git_worktree(tmp_root, tmp_wt_auth, "feat-auth", "feat-auth")
	local enc_cwd = omp.encode_cwd(tmp_root, tmp_home)
	local main_sess_dir = tmp_home .. "/.omp/agent/sessions/" .. enc_cwd
	local wt_sess_dir = tmp_home .. "/.omp/agent/sessions/" .. omp.encode_cwd(tmp_wt_auth, tmp_home)
	pcall(tern.fs.mkdir, tmp_home .. "/.omp")
	pcall(tern.fs.mkdir, tmp_home .. "/.omp/agent")
	pcall(tern.fs.mkdir, tmp_home .. "/.omp/agent/sessions")
	pcall(tern.fs.mkdir, main_sess_dir)
	pcall(tern.fs.mkdir, wt_sess_dir)

	tern.fs.write(
		main_sess_dir .. "/2026-11-09T10-00-00-000Z_" .. sid_linked .. ".jsonl",
		'{"type":"title","v":1,"title":"Already linked session"}\n'
	)
	tern.fs.write(
		wt_sess_dir .. "/2026-11-09T11-00-00-000Z_" .. sid_titled .. ".jsonl",
		'{"type":"title","v":1,"title":"Refactor auth middleware"}\n'
	)
	tern.fs.write(
		main_sess_dir .. "/2026-11-09T12-00-00-000Z_" .. sid_untitled .. ".jsonl",
		'{"type":"session"}\n'
	)

	local prev_home = command_env.cached_home
	command_env.cached_home = tmp_home

	local cfg: config.BoardConfig = {
		root = tmp_root,
		pid = "addtasktest-12345678",
		name = "addtasktest",
		scan_paths = { tmp_notes },
		inbox_path = tmp_inbox,
		scan_interval_ms = 60000,
		default_tag_key = "tern-board",
		default_tag_label = "tern-board",
		agent_cwd = tmp_root,
	}
	local proj = state.new_project_state(cfg, tmp_data)
	local initial_note = table.concat({
		"- [/] Existing Doing task ➕ 2026-11-08 #tern-board 🆔 A1",
		"    💬 " .. sid_linked .. " Already linked session",
	}, "\n") .. "\n"
	seed_source_note(proj, tmp_inbox, initial_note)
	state.register_project(proj)

	local registered: { [string]: any } = {}
	commands.register(function(def: any)
		registered[def.id] = def
	end)
	assert(registered["add-task"] ~= nil, "add-task command registered")

	local toasts: { { kind: string, title: string, detail: string? } } = {}
	local last_pick_items: { any } = {}
	local next_pick_selector: ((items: { any }) -> any)? = nil
	local prompt_queue: { any } = {}
	local prompt_opts_seen: { any } = {}
	local focused_pane_info: any = { pane = 10, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = tmp_root }
	local active_proj: state.ProjectState? = proj

	local function make_cx(): any
		local cx_obj: any = {}
		cx_obj.toast = function(_self: any, kind: string, title: string, detail: string?)
			table.insert(toasts, { kind = kind, title = title, detail = detail })
		end
		cx_obj.session = {
			focused = function()
				return if focused_pane_info then focused_pane_info.pane else nil
			end,
			pane = function(_self: any, p: number)
				if focused_pane_info and focused_pane_info.pane == p then
					return focused_pane_info
				end
				return nil
			end,
			panes = function()
				return if focused_pane_info then { focused_pane_info } else {}
			end,
			tabs = function()
				return {}
			end,
		}
		cx_obj.pick = function(_self: any, opts: any)
			last_pick_items = opts.items or {}
			local chosen = if next_pick_selector then next_pick_selector(last_pick_items) else nil
			return {
				next = function(_p: any, cb: (choice: any, err: string?, pick_cx: any) -> ())
					cb(chosen, nil, cx_obj)
				end,
			}
		end
		cx_obj.prompt = function(_self: any, opts: any)
			table.insert(prompt_opts_seen, opts or {})
			local step = table.remove(prompt_queue, 1)
			local val: string? = nil
			if step == "__DEFAULT__" then
				val = if opts and type(opts.value) == "string" then opts.value else ""
			elseif type(step) == "string" then
				val = step
			else
				val = nil
			end
			return {
				next = function(_p: any, cb: (input: string?, err: string?, prompt_cx: any) -> ())
					cb(val, nil, cx_obj)
				end,
			}
		end
		cx_obj.docs = {
			find = function()
				return {}
			end,
		}
		return cx_obj
	end
	local fake_draft_mgr: any = {
		snapshot_candidate_dirs = function()
			return {}
		end,
		register_draft = function() end,
	}

	command_env.set_hooks({
		register_or_refresh_project = function()
			return active_proj, nil
		end,
		resolve_active_project = function()
			return active_proj
		end,
		run_project_scan = function() end,
		draft_manager = fake_draft_mgr,
		process_run = function(_argv: { string }, _opts: any, cb: any)
			-- Return non-zero so omp.list_sessions falls back to synchronous `tern.fs.read` in unit test
			cb({ status = 1, stdout = "", stderr = "", timed_out = false }, make_cx())
		end,
		timer = function(_ms: number, fn: (any) -> ())
			fn(nil)
		end,
	})

	-- Case 0 (FM-6): No active project -> toasts and does not open prompt
	active_proj = nil
	prompt_opts_seen = {}
	last_pick_items = {}
	registered["add-task"].run(make_cx())
	equal(#prompt_opts_seen, 0, "FM-6: prompt not opened when active_proj is nil")
	assert(#toasts >= 1, "FM-6: toast shown when active_proj is nil")

	-- Case 1: Board pane `MD Board: 新建任务` prompts single-line title (1B) and creates Backlog card + notifies board
	active_proj = proj
	toasts = {}
	prompt_opts_seen = {}
	prompt_queue = { "Prompted Backlog Task" }
	registered["add-task"].run(make_cx())
	equal(#prompt_opts_seen, 1, "Board pane add-task invokes cx:prompt")
	equal(#last_pick_items, 0, "Board pane add-task does NOT force session picker")
	local lanes_after_prompt = parse_note_lanes(tmp_inbox, cfg.default_tag_key, cfg.exclude_tag_keys)
	equal(#lanes_after_prompt["Backlog"], 1, "1B add-task writes new card into Backlog")
	equal(lanes_after_prompt["Backlog"][1].clean_title, "Prompted Backlog Task", "1B add-task saves title")
	local board_cmd = (tern.kv.get(const.KV_BOARD_CMD) or {})[cfg.pid]
	assert(type(board_cmd) == "table" and board_cmd.op == "select_card", "1B add-task publishes select_card command for board")
	prompt_opts_seen = {}
	prompt_queue = {}

	-- Case 2: `pick_session_for_tags` & `prompt_title_and_create_card` preserve board-wide exclusion, untitled fallback & paste duplicate guard
	local cmd_session = require("../lib/app/cmd_session")
	local function pick_and_create_from_session()
		local exclude_ids = source_sync.collect_linked_session_ids(proj, nil, nil)
		cmd_session.prompt_and_pick_omp_session(
			make_cx(),
			proj,
			{},
			exclude_ids,
			function(sid: string, stitle: string?, pick_cx: any, wt_branch: string?)
				cmd_session.prompt_title_and_create_card(pick_cx, proj, sid, stitle, wt_branch, nil, nil)
			end
		)
	end

	-- Case 2a (FM-01): Pick `sid_titled`, submit whitespace-only title -> rejected with Error Toast, no card written
	toasts = {}
	prompt_opts_seen = {}
	prompt_queue = { "   " }
	next_pick_selector = function(items: { any }): any
		for _, it in ipairs(items) do
			if it.session_id == sid_titled then
				return it
			end
		end
		return nil
	end
	pick_and_create_from_session()
	equal(prompt_opts_seen[1].value, "Refactor auth middleware", "title prompt prefilled with session title")
	equal(toasts[#toasts].kind, "error", "FM-01: whitespace title rejected with error toast")
	local lanes_after_blank = parse_note_lanes(tmp_inbox, cfg.default_tag_key, cfg.exclude_tag_keys)
	equal(#lanes_after_blank["Doing"], 1, "FM-01: blank title did not create card")

	-- Case 2b: Pick `sid_titled`, cancel title prompt (nil) -> silent abort, no card written
	toasts = {}
	prompt_queue = {}
	pick_and_create_from_session()
	equal(#toasts, 0, "FM-01: cancelled title prompt aborts silently")
	local lanes_after_cancel = parse_note_lanes(tmp_inbox, cfg.default_tag_key, cfg.exclude_tag_keys)
	equal(#lanes_after_cancel["Doing"], 1, "FM-01: cancelled title prompt did not create card")

	-- Case 2c: Pick titled worktree session (`sid_titled`) & customize title -> Clean Title uses custom text while 💬 link preserves original session title
	toasts = {}
	prompt_opts_seen = {}
	prompt_queue = { "Ship auth middleware v2" }
	pick_and_create_from_session()

	equal(#last_pick_items, 3, "picker has Paste + 2 unlinked sessions (sid_linked excluded)")
	equal(last_pick_items[1].mode, "paste", "first picker item is Paste session ID")
	for _, it in ipairs(last_pick_items) do
		assert(it.session_id ~= sid_linked, "sid_linked excluded from picker")
	end

	local lanes_after_1 = parse_note_lanes(tmp_inbox, cfg.default_tag_key, cfg.exclude_tag_keys)
	equal(#lanes_after_1["Doing"], 2, "new card prepended to Doing alongside existing A1")
	local created_1 = lanes_after_1["Doing"][1]
	equal(created_1.clean_title, "Ship auth middleware v2", "card clean_title uses customized prompt input")
	assert(created_1.created ~= nil, "card has ➕ created")
	equal(
		created_1.body,
		"💬 " .. sid_titled .. " 🌿 feat-auth Refactor auth middleware",
		"card body 💬 link preserves original session title and worktree branch"
	)
	equal(toasts[#toasts].kind, "success", "success toast shown")
	equal(toasts[#toasts].title, "已创建任务: " .. tostring(created_1.id), "toast title shows created task ID")

	-- Case 3 (FM-1): Pick `sid_untitled` & accept default `Session 33333333`
	prompt_opts_seen = {}
	prompt_queue = { "__DEFAULT__" }
	next_pick_selector = function(items: { any }): any
		for _, it in ipairs(items) do
			if it.session_id == sid_untitled then
				return it
			end
		end
		return nil
	end
	pick_and_create_from_session()
	equal(#last_pick_items, 2, "picker now has Paste + 1 remaining unlinked session (sid_titled excluded)")
	equal(prompt_opts_seen[1].value, "Session " .. sid_untitled:sub(1, 8), "untitled session pre-fills Session <short-id>")
	local lanes_after_2 = parse_note_lanes(tmp_inbox, cfg.default_tag_key, cfg.exclude_tag_keys)
	equal(#lanes_after_2["Doing"], 3, "3 cards in Doing")
	local created_2 = lanes_after_2["Doing"][1]
	equal(created_2.clean_title, "Session " .. sid_untitled:sub(1, 8), "FM-1: untitled session falls back to Session <short-id>")
	equal(created_2.body, "💬 " .. sid_untitled, "FM-1: untitled session body has 💬 <uuid>")

	-- Case 4a (FM-2): Paste already-linked `sid_linked` -> rejected with Error Toast
	toasts = {}
	next_pick_selector = function(items: { any }): any
		return items[1] -- mode == "paste"
	end
	prompt_queue = { sid_linked }
	pick_and_create_from_session()
	local lanes_after_3 = parse_note_lanes(tmp_inbox, cfg.default_tag_key, cfg.exclude_tag_keys)
	equal(#lanes_after_3["Doing"], 3, "FM-2: no card created when pasting already-linked session ID")
	equal(toasts[#toasts].kind, "error", "FM-2: error toast shown on duplicate paste")
	assert(
		(toasts[#toasts].title .. " " .. tostring(toasts[#toasts].detail or "")):find("A1", 1, true) ~= nil,
		"FM-2: error toast mentions owning task A1"
	)

	-- Case 4b (FM-3): Paste off-disk UUID `sid_pasted` -> prompts with `Session 99999999`, accepts default -> creates card in Doing
	toasts = {}
	prompt_opts_seen = {}
	prompt_queue = { sid_pasted, "__DEFAULT__" }
	pick_and_create_from_session()
	equal(#prompt_opts_seen, 2, "paste prompt followed by title prompt")
	equal(prompt_opts_seen[2].value, "Session 99999999", "off-disk pasted UUID pre-fills Session <short-id>")
	local lanes_after_4 = parse_note_lanes(tmp_inbox, cfg.default_tag_key, cfg.exclude_tag_keys)
	equal(#lanes_after_4["Doing"], 4, "FM-3: off-disk pasted UUID created card in Doing")
	equal(lanes_after_4["Doing"][1].clean_title, "Session 99999999", "FM-3: off-disk pasted UUID uses Session <short-id>")
	equal(lanes_after_4["Doing"][1].body, "💬 " .. sid_pasted, "FM-3: off-disk pasted UUID body has 💬 <uuid>")

	-- Case 5 (Q2): 看板全局会话排除集合覆盖所有已关联卡片的会话 UUID
	local board_excluded = source_sync.collect_linked_session_ids(proj, nil, nil)
	equal(board_excluded[sid_linked], true, "A1's own linked session excluded")
	equal(board_excluded[sid_titled], true, "card's sid_titled excluded board-wide")
	equal(board_excluded[sid_untitled], true, "card's sid_untitled excluded board-wide")
	equal(board_excluded[sid_pasted], true, "card's sid_pasted excluded board-wide")

	command_env.cached_home = prev_home
end)

test("omp Agent Pane Add task: single/multi board matching, tag_sessions auto-tag, live_panes registration, and FM-02..FM-06 guards", function()
	local tmp_base = "/tmp/tern-board-omp-agent-add-test"
	local tmp_home = tmp_base .. "/home"
	local tmp_notes = tmp_home .. "/Notes"
	local tmp_second = tmp_home .. "/SecondBoard"
	local tmp_api = tmp_home .. "/api-service"
	local tmp_data = tmp_base .. "/data"
	pcall(tern.fs.remove, tmp_base)
	pcall(tern.fs.mkdir, tmp_base)
	pcall(tern.fs.mkdir, tmp_home)
	pcall(tern.fs.mkdir, tmp_notes)
	pcall(tern.fs.mkdir, tmp_second)
	pcall(tern.fs.mkdir, tmp_api)
	pcall(tern.fs.mkdir, tmp_data)

	local sid_agent = "44444444-aaaa-bbbb-cccc-444444444444"
	local sid_multi = "55555555-aaaa-bbbb-cccc-555555555555"
	local tmp_api_wt = tmp_base .. "/api-service.feat-auth"
	seed_git_worktree(tmp_api, tmp_api_wt, "feat-auth", "feat-auth")
	local enc_api_wt = omp.encode_cwd(tmp_api_wt, tmp_home)
	local sess_dir = tmp_home .. "/.omp/agent/sessions/" .. enc_api_wt
	pcall(tern.fs.mkdir, tmp_home .. "/.omp")
	pcall(tern.fs.mkdir, tmp_home .. "/.omp/agent")
	pcall(tern.fs.mkdir, tmp_home .. "/.omp/agent/sessions")
	pcall(tern.fs.mkdir, sess_dir)

	local sess_file_1 = sess_dir .. "/2026-11-20T10-00-00-000Z_" .. sid_agent .. ".jsonl"
	local sess_file_2 = sess_dir .. "/2026-11-20T10-05-00-000Z_" .. sid_multi .. ".jsonl"
	tern.fs.write(sess_file_1, '{"type":"title","v":1,"title":"Design auth token refresh"}\n')
	tern.fs.write(sess_file_2, '{"type":"title","v":1,"title":"Multi board task"}\n')

	local prev_home = command_env.cached_home
	local prev_projects_pid = state.projects_by_pid
	local prev_projects_root = state.projects_by_root
	local prev_omp_panes = command_env.panes.omp_agent_panes
	local prev_live_panes = command_env.panes.live_panes
	local prev_pane_session_ids = command_env.panes.pane_session_ids
	local prev_linked_task_by_pane = command_env.panes.linked_task_by_pane

	command_env.cached_home = tmp_home
	state.projects_by_pid = {}
	state.projects_by_root = {}
	command_env.panes.omp_agent_panes = {}
	command_env.panes.live_panes = {}
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}

	local notes_inbox = tmp_notes .. "/inbox.md"
	local notes_cfg: config.BoardConfig = {
		root = tmp_notes,
		pid = "notes-agenttest1",
		name = "Notes",
		scan_paths = { tmp_notes },
		inbox_path = notes_inbox,
		scan_interval_ms = 60000,
		agent_cwd = tmp_notes,
		tag_sessions = {
			["api"] = { session = "api-service", cwd = tmp_api },
		},
		tag_labels = {
			["api"] = "#API",
		},
	}
	local notes_proj = state.new_project_state(notes_cfg, tmp_data)
	tern.fs.write(notes_inbox, "")
	state.register_project(notes_proj)

	local registered: { [string]: any } = {}
	commands.register(function(def: any)
		registered[def.id] = def
	end)

	local toasts: { { kind: string, title: string, detail: string? } } = {}
	local focused_pane: any = {
		pane = 8801,
		kind = "agent",
		cwd = tmp_api_wt,
		program = "/bin/zsh",
	}
	local agent_blocks: { any } = {
		{ pane = 8801, command = "omp", cwd = focused_pane.cwd, state = "idle" },
	}
	local inspect_stdout = ""
	local inspect_status = 0
	local prompt_reply: string? = nil
	local last_prompt_opts: any = nil
	local pick_selector: ((items: { any }) -> any)? = nil
	local focused_calls: { number } = {}
	local last_opened_block_kind: string? = nil

	local function make_cx(): any
		local cx_obj: any = {}
		cx_obj.toast = function(_self: any, kind: string, title: string, detail: string?)
			table.insert(toasts, { kind = kind, title = title, detail = detail })
		end
		cx_obj.agents = {
			list = function()
				return agent_blocks
			end,
		}
		cx_obj.session = {
			focused = function()
				return if focused_pane then focused_pane.pane else nil
			end,
			pane = function(_self: any, p: number)
				if focused_pane and focused_pane.pane == p then
					return focused_pane
				end
				if p == 8801 then
					return { pane = 8801, kind = "agent", cwd = tmp_tos }
				end
				return nil
			end,
			panes = function()
				return if focused_pane then { focused_pane } else {}
			end,
			tabs = function()
				return {}
			end,
			surface = function()
				return nil
			end,
		}
		cx_obj.layout = {
			focus = function(_self: any, p: number)
				table.insert(focused_calls, p)
			end,
		}
		cx_obj.pick = function(_self: any, opts: any)
			local chosen = if pick_selector then pick_selector(opts.items or {}) else nil
			return {
				next = function(_p: any, cb: any)
					cb(chosen, nil, cx_obj)
				end,
			}
		end
		cx_obj.prompt = function(_self: any, opts: any)
			last_prompt_opts = opts
			local val = prompt_reply
			return {
				next = function(_p: any, cb: any)
					cb(val, nil, cx_obj)
				end,
			}
		end
		cx_obj.docs = {
			find = function()
				return {}
			end,
		}
		cx_obj.new_block = function(_self: any, kind: string, _args: any, _placement: any, _opts: any)
			last_opened_block_kind = kind
			return 9901
		end
		return cx_obj
	end

	command_env.set_hooks({
		register_or_refresh_project = function(root: string)
			return state.projects_by_root[path_util.normalize(root)], nil
		end,
		resolve_active_project = function()
			return notes_proj
		end,
		run_project_scan = function() end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
		} :: any,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[2] == "inspect" then
				cb({ status = inspect_status, stdout = inspect_stdout, stderr = "", timed_out = false }, make_cx())
				return
			end
			-- `head -n 1` fallback to synchronous `tern.fs.read`
			cb({ status = 1, stdout = "", stderr = "", timed_out = false }, make_cx())
		end,
		timer = function(_ms: number, fn: (any) -> ())
			fn(nil)
		end,
	})

	-- 1. FM-02: omp pane has null `omp_session_file` (not yet written) -> Info Toast, no prompt
	inspect_status = 0
	inspect_stdout = tern.json.encode({
		panes = { { pane = 8801, omp_session_file = tern.json.null } },
	})
	last_prompt_opts = nil
	toasts = {}
	registered["add-task"].run(make_cx())
	equal(last_prompt_opts, nil, "FM-02: prompt not shown when omp_session_file is null")
	equal(toasts[#toasts].kind, "info", "FM-02: info toast shown for unwritten session file")

	-- 2. Single matching board via tag_sessions worktree cwd -> auto-attaches #API, preserves 🌿 feat-auth & original link title, registers live_panes
	inspect_stdout = tern.json.encode({
		panes = { { pane = 8801, omp_session_file = sess_file_1 } },
	})
	prompt_reply = "Custom API auth refresh task"
	toasts = {}
	focused_calls = {}
	registered["add-task"].run(make_cx())

	equal(last_prompt_opts.value, "Design auth token refresh", "prompt prefilled with omp session title")
	equal(#focused_calls, 0, "focus stays in current Agent Pane (no layout:focus switch)")
	equal(command_env.panes.live_panes[sid_agent:lower()], 8801, "live_panes bound to current Agent Pane 8801")
	equal(toasts[#toasts].kind, "success", "success toast shown after Agent Pane Add task")

	local lanes_notes = parse_note_lanes(notes_inbox, notes_cfg.default_tag_key, notes_cfg.exclude_tag_keys)
	equal(#lanes_notes["Doing"], 1, "card created in Notes Doing lane")
	local card_notes = lanes_notes["Doing"][1]
	equal(command_env.panes.linked_task_by_pane[8801], card_notes.id, "linked task cached for the Agent Pane")
	equal(card_notes.clean_title, "Custom API auth refresh task", "card Clean Title uses edited prompt text")
	equal(card_notes.tags[1], "API", "sole concrete tag_sessions match auto-attached #API")
	equal(
		card_notes.body,
		"💬 " .. sid_agent .. " 🌿 feat-auth Design auth token refresh",
		"card body preserves original session title and worktree branch"
	)

	-- Edit task from the linked Agent Pane opens Board and pushes open_editor for the owning card
	focused_pane = {
		pane = 8801,
		kind = "agent",
		cwd = tmp_api_wt,
		program = "/bin/zsh",
	}
	last_opened_block_kind = nil
	registered["edit-task"].run(make_cx())
	equal(last_opened_block_kind, const.BOARD_BLOCK_KIND, "edit-task opens board.main from an agent pane")
	local edit_cmd = (tern.kv.get(const.KV_BOARD_CMD) or {})[notes_proj.cfg.pid]
	assert(type(edit_cmd) == "table", "edit-task writes open_editor command to KV_BOARD_CMD")
	equal(edit_cmd.op, "open_editor", "edit-task command op is open_editor")
	equal(edit_cmd.id_key, card_notes.id_key, "edit-task command targets the linked card")

	-- 3. Subsequent `Open session` on this card focuses live pane 8801 directly instead of spawning duplicate
	notes_proj.last_selected_id_key = card_notes.id_key
	notes_proj.last_selected_tags = card_notes.tags
	focused_pane = { pane = 9900, kind = "terminal", cwd = tmp_notes }
	run_open_session_for_task(make_cx(), notes_proj, card_notes.id_key)
	equal(#focused_calls, 1, "Open session focused existing live pane")
	equal(focused_calls[1], 8801, "Open session focused pane 8801")

	-- 3b. Reload fallback: `live_panes` cleared while `pane_session_ids` still knows pane 8801 -> focuses 8801 without spawning terminal
	command_env.panes.live_panes[sid_agent:lower()] = nil
	toasts = {}
	run_open_session_for_task(make_cx(), notes_proj, card_notes.id_key)
	equal(#focused_calls, 2, "Open session focused pane 8801 via pane_session_ids fallback")
	equal(focused_calls[2], 8801, "Open session fallback focused pane 8801")
	equal(command_env.panes.live_panes[sid_agent:lower()], 8801, "Open session fallback backfilled live_panes")
	equal(#toasts, 0, "Open session fallback did not spawn terminal or error")

	-- 4. FM-03: Clicking Add task again in the same omp session -> Error Toast `Session already linked to task <id>`
	focused_pane = {
		pane = 8801,
		kind = "agent",
		cwd = tmp_api_wt,
		program = "/bin/zsh",
	}
	toasts = {}
	last_prompt_opts = nil
	registered["add-task"].run(make_cx())
	equal(last_prompt_opts, nil, "FM-03: duplicate session blocked before title prompt")
	equal(toasts[#toasts].kind, "error", "FM-03: error toast on already-linked session")
	assert(
		toasts[#toasts].title:find(tostring(card_notes.id), 1, true) ~= nil,
		"FM-03: error toast names owning task ID"
	)
	equal(command_env.panes.linked_task_by_pane[8801], card_notes.id, "FM-03: linked task cached for the Agent Pane")

	-- 5. Multi-board match (`Notes` + `SecondBoard` both mapping `tmp_api`): Esc cancel (FM-06) vs selecting SecondBoard
	local sec_inbox = tmp_second .. "/inbox.md"
	local sec_cfg: config.BoardConfig = {
		root = tmp_second,
		pid = "sec-agenttest2",
		name = "SecondBoard",
		scan_paths = { tmp_second },
		inbox_path = sec_inbox,
		scan_interval_ms = 60000,
		agent_cwd = tmp_api,
	}
	local sec_proj = state.new_project_state(sec_cfg, tmp_data)
	tern.fs.write(sec_inbox, "")
	state.register_project(sec_proj)

	inspect_stdout = tern.json.encode({
		panes = { { pane = 8801, omp_session_file = sess_file_2 } },
	})
	-- FM-06: Cancel board picker -> silent abort
	pick_selector = function()
		return nil
	end
	toasts = {}
	last_prompt_opts = nil
	registered["add-task"].run(make_cx())
	equal(last_prompt_opts, nil, "FM-06: cancelling board picker aborts before prompt")
	equal(#toasts, 0, "FM-06: cancelling board picker is silent")

	-- Pick SecondBoard -> creates card in SecondBoard
	pick_selector = function(items: { any })
		for _, it in ipairs(items) do
			if it.label == "SecondBoard" then
				return it
			end
		end
		return nil
	end
	prompt_reply = "Routed to SecondBoard"
	registered["add-task"].run(make_cx())
	local lanes_sec = parse_note_lanes(sec_inbox, sec_cfg.default_tag_key, sec_cfg.exclude_tag_keys)
	equal(#lanes_sec["Doing"], 1, "multi-board pick routed new card to SecondBoard")
	equal(lanes_sec["Doing"][1].clean_title, "Routed to SecondBoard", "SecondBoard card title")

	-- 6. FM-05: Non-omp Agent Pane (e.g. `claude`) -> Info Toast, no inspect/prompt
	agent_blocks = { { pane = 8801, command = "claude", cwd = focused_pane.cwd, state = "idle" } }
	command_env.panes.omp_agent_panes = {}
	toasts = {}
	last_prompt_opts = nil
	registered["add-task"].run(make_cx())
	equal(last_prompt_opts, nil, "FM-05: non-omp Agent Pane blocked")
	equal(toasts[#toasts].kind, "info", "FM-05: info toast for non-omp Agent Pane")

	command_env.cached_home = prev_home
	state.projects_by_pid = prev_projects_pid
	state.projects_by_root = prev_projects_root
	command_env.panes.omp_agent_panes = prev_omp_panes
	command_env.panes.live_panes = prev_live_panes
	command_env.panes.pane_session_ids = prev_pane_session_ids
	command_env.panes.linked_task_by_pane = prev_linked_task_by_pane
	pcall(tern.fs.remove, tmp_base)
end)

test("state machine fixes: body metadata roundtrip preserves ⚠️ warning & downgrades branch on unlink, draft exit stops polling, and worktree ops are mutually exclusive", function()
	-- 1. SM01 roundtrip preserves ⚠️ Agent Session ID not detected when updating notes; FIFO consumes on upsert; SM06 preserves 🌿 on unlink
	local body_with_warn = "Subtask note\n💬 11111111-1111-1111-1111-111111111111 🌿 feat-1 Existing Title\n⚠️ Agent Session ID not detected"
	local m = task_body.parse_body_metadata(body_with_warn)
	equal(m.missing_session_warnings, 1, "parsed 1 missing session warning")
	m.notes = "Updated note"
	local roundtrip = task_body.render_body_metadata(m)
	assert(roundtrip:find("Agent Session ID not detected", 1, true) ~= nil, "notes update preserves ⚠️ warning")
	assert(roundtrip:find("🌿 feat-1", 1, true) ~= nil, "notes update preserves inline 🌿 branch")

	local after_upsert = task_body.append_or_update_session_link(roundtrip, "22222222-2222-2222-2222-222222222222", "New Session", nil)
	assert(after_upsert:find("Agent Session ID not detected", 1, true) == nil, "⚠️ warning consumed after new session link (FIFO)")

	local after_unlink, removed = task_body.remove_session_link_from_body(after_upsert, "11111111-1111-1111-1111-111111111111")
	equal(removed, true, "branched session link removed")
	local remaining_branches = task_body.extract_worktree_branches(after_unlink)
	equal(#remaining_branches, 1, "SM06 guard downgrades orphaned inline branch to standalone 🌿 line")
	equal(remaining_branches[1], "feat-1", "standalone 🌿 feat-1 preserved for Complete task merge")

	-- 2. Draft manager: agent_state = "exited" during Discovering stops orphan polling
	local timers: { { ms: number, fn: (any) -> () } } = {}
	local timeout_called = false
	local mgr = draft.new_manager({
		host = {
			fs_list = function() return {} end,
			fs_read = function() return "" end,
			process_run = nil,
			json_decode = tern.json.decode,
			now_ms = function() return 1000 end,
			timer = function(ms: number, fn: (any) -> ())
				table.insert(timers, { ms = ms, fn = fn })
			end,
			paste_to_pane = function(_p, _t, cx, cb) cb(true, cx) end,
			is_pane_ready = function() return true, false end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
		on_poll_timeout = function()
			timeout_called = true
		end,
	})
	mgr:register_draft({
		pane = 99,
		card = { proj = {}, id_key = "a1", task_id = "A1", worktree_branch = nil },
		agent_cwd = "/tmp",
		candidate_dirs = { "/tmp" },
		prompt = "Hello",
	}, nil)
	mgr:on_agent_state({ pane = 99, old = "idle", new = "working" }, nil)
	local count_before = #timers
	mgr:on_agent_state({ pane = 99, old = "working", new = "exited" }, nil)
	-- Firing the pending discovery timer after exit must be a no-op and not schedule further polls
	timers[count_before].fn(nil)
	equal(#timers, count_before, "no orphan poll timer scheduled after agent exited during Discovering")
	equal(timeout_called, false, "timeout warning not triggered after clean exit")

	-- 3. Worktree busy check is mutually exclusive across creating and merging
	local cfg: config.BoardConfig = {
		root = "/tmp/wt-mutex",
		pid = "wtmutex-12345678",
		name = "wtmutex",
		scan_paths = {},
		scan_interval_ms = 60000,
		agent_cwd = "/tmp/wt-mutex",
	}
	local proj = state.new_project_state(cfg, "/tmp/wt-mutex/data")
	state.set_wt_state(proj, "Wt_Creating", nil)
	local busy1, op1 = state.check_worktree_busy(proj)
	equal(busy1, true, "busy when Wt_Creating")
	equal(op1, "creating", "op is creating")
	state.set_wt_state(proj, "Wt_Merging", nil)
	local busy2, op2 = state.check_worktree_busy(proj)
	equal(busy2, true, "busy when Wt_Merging")
	equal(op2, "merging", "op is merging")
	state.set_wt_state(proj, "Wt_None", nil)
	local busy3, _ = state.check_worktree_busy(proj)
	equal(busy3, false, "not busy when Wt_None")
end)

test("worktree.sanitize_wt_progress_line and exec_wt_streaming handle ANSI/CR/JSON filtering, UTF-8 truncation, empty SpawnExit.stderr, and kill timeout", function()
	equal(
		worktree.sanitize_wt_progress_line("\27[36m\226\151\142 Running pre-merge...\27[0m"),
		"Running pre-merge...",
		"strips ANSI and bullseye symbol"
	)
	equal(
		worktree.sanitize_wt_progress_line("spinner 1\rspinner 2\r\226\156\147 Squashed commits  "),
		"Squashed commits",
		"keeps final CR segment and strips checkmark"
	)
	equal(
		worktree.sanitize_wt_progress_line('{"committed":true,"removed":true}'),
		nil,
		"ignores JSON lines"
	)
	local utf8_prog = worktree.sanitize_wt_progress_line("正在执行漫长的构建与合并预检步骤一二三四五六七八九十")
	assert(utf8_prog ~= nil and utf8_prog:sub(-3) == "…", "UTF-8 multibyte string truncated cleanly with ellipsis")

	-- Verify `exec_wt_streaming` preserves buffered stdout/stderr when SpawnExit.stderr is empty ("")
	local seen_progress: { string } = {}
	local started_pid: number? = nil
	local final_res: worktree.WtMergeResult? = nil
	local final_err: string? = nil
	local pending_exit: ((res: worktree.WtSpawnExit, cx: any) -> ())? = nil
	local pending_stdout: ((line: string, cx: any) -> ())? = nil
	local pending_stderr: ((line: string, cx: any) -> ())? = nil

	worktree.merge_worktree_for_card(
		"feat-stream",
		{
			wt_bin = "/opt/homebrew/bin/wt",
			repo_cwd = "/Users/test/Workspace/tern-board",
			home = "/Users/test",
			path_env = "/opt/homebrew/bin:/usr/bin",
			json_decode = tern.json.decode,
			process_spawn = function(_argv, sopts)
				pending_stdout = sopts.stdout
				pending_stderr = sopts.stderr
				pending_exit = sopts.exit
				return {
					pid = 7701,
					kill = function() end,
				}
			end,
			on_started = function(pid)
				started_pid = pid
			end,
			on_progress = function(prog)
				table.insert(seen_progress, prog)
			end,
		},
		nil,
		function(res, err)
			final_res = res
			final_err = err
		end
	)
	equal(started_pid, 7701, "on_started received Child.pid synchronously after spawn")
	assert(pending_stderr ~= nil and pending_stdout ~= nil and pending_exit ~= nil, "spawn callbacks wired")
	if pending_stderr and pending_stdout and pending_exit then
		pending_stderr("\226\151\142 Running pre-merge checks", nil)
		pending_stderr("\226\151\139 Rebasing feat-stream onto main", nil)
		pending_stdout('{"committed":true,"squashed":true,"rebased":true,"removed":true}', nil)
		-- Real Tern sets SpawnExit.stderr = "" when opts.stderr was supplied
		pending_exit({ pid = 7701, status = 0, stderr = "" }, nil)
	end
	equal(#seen_progress, 2, "2 progress lines captured")
	equal(seen_progress[1], "Running pre-merge checks", "progress 1")
	equal(seen_progress[2], "Rebasing feat-stream onto main", "progress 2")
	equal(final_err, nil, "merge succeeded")
	assert(final_res ~= nil and final_res.outcome == "merged" and final_res.removed == true, "stdout JSON decoded via stream buffer")

	-- Verify `exec_wt_streaming` timeout kills hung child and reports timeout
	local killed_sig: string? = nil
	local timeout_cb: ((any) -> ())? = nil
	local exit_after_kill: ((worktree.WtSpawnExit, any) -> ())? = nil
	local timeout_err: string? = nil
	worktree.merge_worktree_for_card(
		"feat-hang",
		{
			wt_bin = "/opt/homebrew/bin/wt",
			repo_cwd = "/Users/test/Workspace/tern-board",
			home = "/Users/test",
			json_decode = tern.json.decode,
			timer = function(_ms, fn)
				timeout_cb = fn
			end,
			process_spawn = function(_argv, sopts)
				exit_after_kill = sopts.exit
				return {
					pid = 7702,
					kill = function(_self, sig)
						killed_sig = sig or "terminate"
						if exit_after_kill then
							exit_after_kill({ pid = 7702, status = -1, stderr = "" }, nil)
						end
					end,
				}
			end,
		},
		nil,
		function(_res, err)
			timeout_err = err
		end
	)
	assert(timeout_cb ~= nil, "timeout timer armed for spawn")
	if timeout_cb then
		timeout_cb(nil)
	end
	equal(killed_sig, "kill", "hung child killed with SIGKILL")
	assert(timeout_err ~= nil and timeout_err:find("timed out", 1, true) ~= nil, "surfaces timeout diagnostic")
end)

test("Cross-reload wt merge recovery: KV persistence, startup lock & PID-reuse guard, multi-branch process_exit checkpointing, and conflict safety", function()
	local tmp_root = "/tmp/tern-board-reload-merge-test"
	local notes_dir = tmp_root .. "/notes"
	local note_path = notes_dir .. "/tasks.md"
	pcall(tern.fs.remove, tmp_root)
	tern.fs.mkdir(tmp_root .. "/.tern")
	tern.fs.mkdir(notes_dir)
	tern.fs.write(
		tmp_root .. "/.tern/mdboard.json",
		tern.json.encode({
			name = "reloadtest",
			sync = { scan_paths = { notes_dir }, inbox_path = note_path },
		}, true)
	)

	local sid_r1 = "aaaaaaaa-1111-1111-1111-111111111111"
	local sid_r2 = "bbbbbbbb-2222-2222-2222-222222222222"
	local initial_note = table.concat({
		"- [?] Reload resilient task ➕ 2026-11-19 🆔 R1",
		"    💬 " .. sid_r1 .. " 🌿 br-one First worktree",
		"    💬 " .. sid_r2 .. " 🌿 br-two Second worktree",
	}, "\n") .. "\n"

	local cfg: config.BoardConfig = {
		root = tmp_root,
		pid = "reloadtest-12345678",
		name = "reloadtest",
		scan_paths = { notes_dir },
		inbox_path = note_path,
		scan_interval_ms = 60000,
		agent_cwd = tmp_root,
	}
	local data_root = tmp_root .. "/data"
	local proj1 = state.new_project_state(cfg, data_root)
	seed_source_note(proj1, note_path, initial_note)
	state.register_project(proj1)

	local kv_store: { [string]: any } = {}
	local kv_get = function(k: string): any
		return kv_store[k]
	end
	local kv_set = function(k: string, v: any)
		kv_store[k] = v
	end

	local spawned_procs: { { pid: number, argv: { string }, opts: worktree.WtSpawnOptions<any> } } = {}
	local next_pid = 8100
	local terminal_spawns = 0
	local toasts: { { level: string, title: string, body: string? } } = {}

	local function make_cx(): any
		return {
			session = {
				focused = function() return 1 end,
				pane = function(_self: any, id: number)
					if id == 1 then
						return { pane = 1, tab = 1, kind = "terminal", cwd = tmp_root, host = "local" }
					end
					return nil
				end,
				panes = function()
					return { { pane = 1, tab = 1, kind = "terminal", cwd = tmp_root, host = "local" } }
				end,
				tabs = function()
					return { { id = 1, cwd = tmp_root } }
				end,
				read = function() return nil end,
			},
			board = {
				read = function()
					return {
						lanes = {
							{
								name = "Review",
								cards = {
									{ text = "Reload resilient task ➕ 2026-11-19 🆔 R1", selected = true, tags = {} },
								},
							},
						},
					}
				end,
			},
			hosts = {
				terminal = function()
					terminal_spawns += 1
					return 999
				end,
			},
			layout = {
				close = function() end,
				focus = function() end,
			},
			toast = function(_self: any, level: string, title: string, body: string?)
				table.insert(toasts, { level = level, title = title, body = body })
			end,
		}
	end

	local registered: { [string]: CommandDef } = {}
	commands.register(function(def: CommandDef)
		registered[def.id] = def
	end)

	local active_proj = proj1
	local fake_draft_mgr: any = {
		snapshot_candidate_dirs = function() return {} end,
		register_draft = function() end,
	}
	command_env.set_hooks({
		register_or_refresh_project = function() return active_proj, nil end,
		resolve_active_project = function() return active_proj end,
		run_project_scan = function() end,
		draft_manager = fake_draft_mgr,
		kv_get = kv_get,
		kv_set = kv_set,
		now_ms = function() return 5000 end,
		timer = function() end,
		fs_exists = function(p: string): boolean
			if p:sub(-3) == "/wt" then
				return true
			end
			return tern.fs.exists(p)
		end,
		process_spawn = function(argv, sopts)
			next_pid += 1
			local pid = next_pid
			table.insert(spawned_procs, { pid = pid, argv = argv, opts = sopts })
			return {
				pid = pid,
				kill = function() end,
			}
		end,
	})

	-- Step 1: User triggers `Complete task` in VM #1 -> spawns pid 8101 for `br-one` and persists KV record
	proj1.last_selected_id_key = "r1"
	registered["complete-task"].run(make_cx())
	equal(#spawned_procs, 1, "spawned wt merge for branch 1 (br-one)")
	equal(spawned_procs[1].pid, 8101, "pid 8101 assigned")
	equal(proj1.wt_state, "Wt_Merging", "proj1 enters Wt_Merging")
	if spawned_procs[1].opts.stderr then
		spawned_procs[1].opts.stderr("\226\151\142 Rebasing br-one", make_cx())
	end
	equal(proj1.wt_progress, "Rebasing br-one", "live stderr updates proj.wt_progress")
	local saved_before_reload = worktree.load_pending_merges(kv_get)
	assert(saved_before_reload["8101"] ~= nil, "pid 8101 persisted in KV")
	equal(saved_before_reload["8101"].idx, 1, "persisted idx = 1")

	-- Step 2: Simulate plugin VM reload while pid 8101 is still running!
	local proj2 = state.new_project_state(cfg, data_root)
	seed_source_note(proj2, note_path, tern.fs.read(note_path))
	state.register_project(proj2)
	active_proj = proj2
	equal(proj2.wt_state, "Wt_None", "fresh VM starts at Wt_None before startup reconciliation")

	local sweep_timers: { { ms: number, fn: (any) -> () } } = {}
	orchestrator.reconcile_pending_wt_merges(make_cx(), {
		kv_get = kv_get,
		kv_set = kv_set,
		now_ms = function() return 6000 end,
		timer = function(ms, fn)
			table.insert(sweep_timers, { ms = ms, fn = fn })
		end,
		process_run = function(_argv, _opts, cb)
			cb({
				status = 0,
				stdout = "/opt/homebrew/bin/wt -C " .. tmp_root .. " merge --branch br-one --format json -y\n",
				stderr = "",
				timed_out = false,
			}, make_cx())
		end,
	})
	equal(proj2.wt_state, "Wt_Merging", "startup reconciliation restores Wt_Merging lock while child wt merge is alive")
	equal(#sweep_timers, 1, "armed remaining-time fallback timer for live post-reload merge")

	-- Step 3: pid 8101 (`br-one`) finishes via `process_exit` in VM #2!
	-- Must checkpoint ONLY `br-one` (NOT mark Done!) and spawn pid 8102 for `br-two`!
	orchestrator.on_process_exit({
		pid = 8101,
		status = 0,
		stdout = '{"committed":true,"removed":true}',
		stderr = "\226\156\147 Merged br-one",
		timed_out = false,
	}, make_cx(), { kv_get = kv_get, kv_set = kv_set })

	equal(worktree.load_pending_merges(kv_get)["8101"], nil, "pid 8101 removed from KV")
	equal(proj2.src_map["r1"].lane, "Review", "card stays in Review while br-two is still unmerged (DoneOnlyWhenAllBranchesMerged)")
	equal(
		proj2.src_map["r1"].body,
		"💬 " .. sid_r1 .. " First worktree\n💬 " .. sid_r2 .. " 🌿 br-two Second worktree",
		"br-one stripped & checkpointed on disk while br-two remains"
	)
	equal(#spawned_procs, 2, "automatically spawned wt merge for br-two (pid 8102)")
	equal(spawned_procs[2].argv[6], "br-two", "second spawn targets br-two")
	assert(worktree.load_pending_merges(kv_get)["8102"] ~= nil, "pid 8102 persisted in KV for idx = 2")
	equal(proj2.wt_state, "Wt_Merging", "proj2 remains Wt_Merging during br-two")

	-- Step 4: Simulate a SECOND reload during `br-two`, then `process_exit` returns status = 1 with `already_absent`!
	orchestrator.on_process_exit({
		pid = 8102,
		status = 1,
		stdout = "",
		stderr = "\226\156\151 No branch or worktree named br-two",
		timed_out = false,
	}, make_cx(), { kv_get = kv_get, kv_set = kv_set })

	equal(worktree.load_pending_merges(kv_get)["8102"], nil, "pid 8102 cleared from KV")
	equal(proj2.wt_state, "Wt_None", "proj2 resets to Wt_None after final branch completes")
	equal(proj2.src_map["r1"].lane, "Done", "card moved to Done only after final branch completed")
	equal(
		proj2.src_map["r1"].body,
		"💬 " .. sid_r1 .. " First worktree\n💬 " .. sid_r2 .. " Second worktree",
		"all 🌿 markers stripped while preserving 💬 session history"
	)

	-- Step 5: Conflict on `process_exit` sets Wt_Conflict + error toast WITHOUT hijacking Tern Session / spawning omp
	worktree.save_pending_merge({
		pid = 8199,
		project_pid = proj2.cfg.pid,
		project_root = tmp_root,
		id_key = "r1",
		task_id = "R1",
		branches = { "br-conflict" },
		idx = 1,
		repo_cwd = tmp_root,
		visible_lane = "Review",
		card_tags = {},
		started_ms = 7000,
	}, kv_get, kv_set)
	orchestrator.on_process_exit({
		pid = 8199,
		status = 1,
		stdout = "",
		stderr = "\226\156\151 Rebase onto main failed due to conflicts",
		timed_out = false,
	}, make_cx(), { kv_get = kv_get, kv_set = kv_set })
	equal(proj2.wt_state, "Wt_Conflict", "conflict process_exit transitions to Wt_Conflict")
	equal(terminal_spawns, 0, "background reload conflict does NOT unexpectedly spawn omp terminal")
	equal(toasts[#toasts].level, "error", "conflict process_exit emits error toast")

	-- Step 6: Startup sweep rejects PID reuse by non-wt process and unlocks project from Wt_Merging -> Wt_Conflict
	worktree.save_pending_merge({
		pid = 8200,
		project_pid = proj2.cfg.pid,
		project_root = tmp_root,
		id_key = "r1",
		task_id = "R1",
		branches = { "br-orphan" },
		idx = 1,
		repo_cwd = tmp_root,
		visible_lane = "Review",
		card_tags = {},
		started_ms = 7500,
	}, kv_get, kv_set)
	orchestrator.reconcile_pending_wt_merges(make_cx(), {
		kv_get = kv_get,
		kv_set = kv_set,
		now_ms = function() return 8000 end,
		timer = function() end,
		process_run = function(_argv, _opts, cb)
			-- Simulate OS reusing PID 8200 for an unrelated process!
			cb({
				status = 0,
				stdout = "/System/Applications/Notes.app/Contents/MacOS/Notes\n",
				stderr = "",
				timed_out = false,
			}, make_cx())
		end,
	})
	equal(worktree.load_pending_merges(kv_get)["8200"], nil, "PID-reused orphan record cleared from KV")
	equal(proj2.wt_state, "Wt_Conflict", "PID-reused orphan does NOT wedge Wt_Merging")

	-- Step 7: Cross-reload merge triggered from an unindexed linked Agent Pane persists trigger_pane_id + trigger_session_id
	-- and closes the pane on post-reload process_exit when identity matches, but refuses to close if session identity changed!
	local sid_r3 = "77777777-3333-3333-3333-333333333333"
	local sid_other = "99999999-9999-9999-9999-999999999999"
	local note_r3 = table.concat({
		"- [?] Agent reload merge task ➕ 2026-12-15 🆔 R3",
		"    💬 " .. sid_r3 .. " 🌿 br-agent Agent worktree",
	}, "\n") .. "\n"
	seed_source_note(proj2, note_path, note_r3)
	state.set_wt_state(proj2, "Wt_None", nil)
	local prev_live_r3 = command_env.panes.live_panes
	local prev_sid_r3 = command_env.panes.pane_session_ids
	local prev_link_r3 = command_env.panes.linked_task_by_pane
	command_env.panes.live_panes = {}
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}
	command_env.panes:set_pane_session_id(7201, sid_r3)
	command_env.panes:set_pane_linked_task(7201, "R3")

	local reload_closed_panes: { number } = {}
	local function make_agent_reload_cx(pane_id: number): any
		return {
			session = {
				focused = function() return pane_id end,
				pane = function(_self: any, pid: number)
					if pid == pane_id then
						return { pane = pid, kind = "agent", cwd = tmp_root, host = "local", program = "omp" }
					end
					return nil
				end,
				panes = function()
					return { { pane = pane_id, kind = "agent", cwd = tmp_root, host = "local", program = "omp" } }
				end,
			},
			layout = {
				close = function(_self: any, pid: number)
					table.insert(reload_closed_panes, pid)
				end,
				focus = function() end,
			},
			toast = function(_self: any, level: string, title: string, body: string?)
				table.insert(toasts, { level = level, title = title, body = body })
			end,
		}
	end

	registered["complete-task"].run(make_agent_reload_cx(7201))
	local pid_r3 = spawned_procs[#spawned_procs].pid
	local rec_r3 = worktree.load_pending_merges(kv_get)[tostring(pid_r3)]
	assert(rec_r3 ~= nil, "agent-triggered merge persisted in KV")
	equal(rec_r3.trigger_pane_id, 7201, "KV persists trigger_pane_id 7201")
	equal(rec_r3.trigger_session_id, sid_r3, "KV persists trigger_session_id")

	local inspect_stdout = ""
	local inspect_calls = 0
	command_env.set_hooks({
		register_or_refresh_project = function() return active_proj, nil end,
		resolve_active_project = function() return active_proj end,
		run_project_scan = function() end,
		draft_manager = fake_draft_mgr,
		kv_get = kv_get,
		kv_set = kv_set,
		now_ms = function() return 5000 end,
		timer = function() end,
		fs_exists = function(p: string): boolean
			if p:sub(-3) == "/wt" or p:sub(-5) == "/tern" then
				return true
			end
			return tern.fs.exists(p)
		end,
		process_spawn = function(argv, sopts)
			next_pid += 1
			local pid = next_pid
			table.insert(spawned_procs, { pid = pid, argv = argv, opts = sopts })
			return {
				pid = pid,
				kill = function() end,
			}
		end,
		process_run = function(argv, _opts, cb)
			if argv[2] == "inspect" then
				inspect_calls += 1
				cb({
					status = 0,
					stdout = inspect_stdout,
					stderr = "",
					timed_out = false,
				}, nil)
			end
		end,
	})

	-- Cold-cache VM reload (live_panes / pane_session_ids / linked_task_by_pane ALL empty):
	-- probes `tern inspect --json` and closes pane 7201 when omp_session_file UUID matches sid_r3
	command_env.panes.live_panes = {}
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}
	inspect_stdout = string.format(
		'{"panes":[{"pane":7201,"omp_session_file":"/tmp/2026-12-15T10-00-00-000Z_%s.jsonl"}]}',
		sid_r3
	)
	orchestrator.on_process_exit({
		pid = pid_r3,
		status = 0,
		stdout = '{"committed":true,"removed":true}',
		stderr = "✓ Merged br-agent",
		timed_out = false,
	}, make_agent_reload_cx(7201), { kv_get = kv_get, kv_set = kv_set })
	equal(inspect_calls, 1, "cold-cache post-reload probes tern inspect --json before closing")
	equal(#reload_closed_panes, 1, "cold-cache post-reload closes unindexed trigger Agent Pane 7201 on UUID match")
	equal(reload_closed_panes[1], 7201, "closed trigger pane is 7201")
	equal(proj2.src_map["r3"].lane, "Done", "R3 moved to Done after post-reload merge")

	-- Cold-cache identity mismatch guard: pane 7202 now hosts a DIFFERENT omp session UUID -> must NOT close
	reload_closed_panes = {}
	command_env.panes.live_panes = {}
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}
	inspect_stdout = string.format(
		'{"panes":[{"pane":7202,"omp_session_file":"/tmp/2026-12-15T10-05-00-000Z_%s.jsonl"}]}',
		sid_other
	)
	worktree.save_pending_merge({
		pid = 8299,
		project_pid = proj2.cfg.pid,
		project_root = tmp_root,
		id_key = "r3",
		task_id = "R3",
		branches = { "br-agent-2" },
		idx = 1,
		repo_cwd = tmp_root,
		visible_lane = "Review",
		card_tags = {},
		started_ms = 9000,
		trigger_pane_id = 7202,
		trigger_session_id = sid_r3,
	}, kv_get, kv_set)
	orchestrator.on_process_exit({
		pid = 8299,
		status = 0,
		stdout = '{"committed":true,"removed":true}',
		stderr = "✓ Merged br-agent-2",
		timed_out = false,
	}, make_agent_reload_cx(7202), { kv_get = kv_get, kv_set = kv_set })
	equal(inspect_calls, 2, "cold-cache mismatch path also probes tern inspect --json")
	equal(#reload_closed_panes, 0, "cold-cache post-reload refuses to close pane hosting a different Agent Session")

	command_env.panes.live_panes = prev_live_r3
	command_env.panes.pane_session_ids = prev_sid_r3
	command_env.panes.linked_task_by_pane = prev_link_r3

	pcall(tern.fs.remove, tmp_root)
end)

test("orchestrator.heal_untitled_links_for_project batches head -n 1 and caches directory listings across multiple untitled links", function()
	local home = "/Users/tester"
	local prev_home = command_env.cached_home
	command_env.cached_home = home

	local cwd = "/Users/tester/work/demo"
	local wt_cwd = "/Users/tester/work/demo.A2"
	worktree_index.replace_for_main(state.worktree_index, cwd, {
		{ path = wt_cwd, main_root = cwd, branch = "A2" },
	})
	local root_dir = omp.sessions_root_dir(home)
	local main_enc = omp.encode_cwd(cwd, home)
	local wt_enc = omp.encode_cwd(wt_cwd, home)
	local main_dir = root_dir .. "/" .. main_enc
	local wt_dir = root_dir .. "/" .. wt_enc

	local sid1 = "019d0000-0000-7000-8000-000000000001"
	local sid2 = "019d0000-0000-7000-8000-000000000002"
	local f1 = "2026-11-10T10-00-00-000Z_" .. sid1 .. ".jsonl"
	local f2 = "2026-11-10T10-05-00-000Z_" .. sid2 .. ".jsonl"
	local p1 = main_dir .. "/" .. f1
	local p2 = wt_dir .. "/" .. f2

	local list_counts: { [string]: number } = {}
	local mock_dirs: { [string]: { string } } = {
		[root_dir] = { main_enc, wt_enc },
		[main_dir] = { f1 },
		[wt_dir] = { f2 },
	}
	local function mock_fs_list(dir: string): { string }
		list_counts[dir] = (list_counts[dir] or 0) + 1
		local entries = mock_dirs[dir]
		if not entries then
			error("no such dir: " .. dir)
		end
		return entries
	end

	local proc_calls: { { string } } = {}
	local function mock_proc_run(argv: { string }, _opts: any, _cb: (any, any) -> ())
		table.insert(proc_calls, argv)
	end
	local mock_files_heal: { [string]: string } = {
		[p1] = '{"type":"title","v":1,"title":"Main Repo Title"}\n',
		[p2] = '{"type":"title","v":1,"title":"Worktree Title"}\n',
	}
	local fs_read_heal_calls = 0
	local function mock_fs_read(path: string, _max_bytes: number?): string
		fs_read_heal_calls += 1
		return mock_files_heal[path] or ""
	end

	local cfg: config.BoardConfig = {
		root = cwd,
		pid = "healbatch-12345678",
		name = "demo",
		scan_paths = {},
		scan_interval_ms = 60000,
		agent_cwd = cwd,
	}
	local proj = state.new_project_state(cfg, "/tmp/tern-board-healbatch-data")
	proj.src_map = {
		a1 = {
			path = cwd .. "/notes.md",
			lane = "Doing",
			raw_text = "Task 1 🆔 A1",
			clean_title = "Task 1",
			body = const.CHAT_EMOJI .. " " .. sid1,
			id_status = "valid",
			id = "A1",
			id_key = "a1",
			line = 1,
			tags = {},
		} :: any,
		a2 = {
			path = cwd .. "/notes.md",
			lane = "Doing",
			raw_text = "Task 2 🆔 A2",
			clean_title = "Task 2",
			body = const.CHAT_EMOJI .. " " .. sid2 .. " " .. const.BRANCH_EMOJI .. " A2",
			id_status = "valid",
			id = "A2",
			id_key = "a2",
			line = 2,
			tags = {},
		} :: any,
	}

	local mutations: { [string]: { title: string?, branch: string? } } = {}
	orchestrator.heal_untitled_links_for_project(proj, nil, {
		fs_list = mock_fs_list,
		fs_read = mock_fs_read,
		process_run = mock_proc_run,
		json_decode = tern.json.decode,
		mutate_card = function(_p, id_key, patch, _cx)
			if patch.session_link_upsert then
				mutations[id_key] = {
					title = patch.session_link_upsert.title,
					branch = patch.session_link_upsert.worktree_branch,
				}
			end
			return true, nil
		end,
	})

	command_env.cached_home = prev_home

	equal(#proc_calls, 0, "all untitled links healed without external head process")
	equal(fs_read_heal_calls, 2, "bounded fs_read invoked once per unique session file")
	equal(list_counts[root_dir], 1, "sessions root dir listed only once")
	equal(list_counts[main_dir], 1, "main session dir listed only once")
	equal(list_counts[wt_dir], 1, "worktree session dir listed only once")
	assert(mutations["a1"] ~= nil, "card a1 mutated")
	equal(mutations["a1"].title, "Main Repo Title", "card a1 title healed")
	assert(mutations["a2"] ~= nil, "card a2 mutated")
	equal(mutations["a2"].title, "Worktree Title", "card a2 title healed")
	equal(mutations["a2"].branch, "A2", "card a2 worktree branch preserved")
	worktree_index.remove_path(state.worktree_index, wt_cwd)
end)

test("orchestrator.heal_untitled_links_for_project yields across timer slices when healing many links within budget", function()
	local home = "/Users/tester"
	local prev_home = command_env.cached_home
	command_env.cached_home = home

	local cwd = "/Users/tester/work/large-board"
	local root_dir = omp.sessions_root_dir(home)
	local main_enc = omp.encode_cwd(cwd, home)
	local main_dir = root_dir .. "/" .. main_enc

	local total_links = 23
	local files: { string } = {}
	local src_map: { [string]: any } = {}
	local files_by_path: { [string]: string } = {}

	for i = 1, total_links do
		local sid = string.format("019d0000-0000-7000-8000-%012d", i)
		local fname = string.format("2026-11-10T10-%02d-00-000Z_%s.jsonl", i, sid)
		local fpath = main_dir .. "/" .. fname
		table.insert(files, fname)
		files_by_path[fpath] = string.format('{"type":"title","v":1,"title":"Healed %d"}\n', i)
		local id_key = "a" .. tostring(i)
		src_map[id_key] = {
			path = cwd .. "/notes.md",
			lane = "Doing",
			raw_text = "Task " .. tostring(i) .. " 🆔 A" .. tostring(i),
			clean_title = "Task " .. tostring(i),
			body = const.CHAT_EMOJI .. " " .. sid,
			id_status = "valid",
			id = "A" .. tostring(i),
			id_key = id_key,
			line = i,
			tags = {},
		}
	end

	local proc_calls = 0
	local pending_timers: { (any) -> () } = {}
	local clock_ms = 1000
	local slice_counts: { number } = {}
	local current_slice_count = 0
	local mutated_keys: { [string]: string } = {}

	local cfg: config.BoardConfig = {
		root = cwd,
		pid = "healslice-12345678",
		name = "large-board",
		scan_paths = {},
		scan_interval_ms = 60000,
		agent_cwd = cwd,
	}
	local proj = state.new_project_state(cfg, "/tmp/tern-board-healslice-data")
	proj.src_map = src_map

	orchestrator.heal_untitled_links_for_project(proj, nil, {
		fs_list = function(dir: string): { string }
			if dir == root_dir then
				return { main_enc }
			elseif dir == main_dir then
				return files
			end
			error("no such dir: " .. dir)
		end,
		fs_read = function(p: string): string
			return files_by_path[p] or ""
		end,
		process_run = function(_argv: { string }, _opts: any, _cb: (any, any) -> ())
			proc_calls += 1
		end,
		json_decode = tern.json.decode,
		now_ms = function()
			return clock_ms
		end,
		timer = function(_ms: number, fn: (any) -> ())
			table.insert(slice_counts, current_slice_count)
			current_slice_count = 0
			table.insert(pending_timers, fn)
		end,
		mutate_card = function(_p, id_key, patch, _cx)
			current_slice_count += 1
			-- Simulate 10ms per mutation on slice #2 to also exercise SLICE_MS (18ms) budget yielding
			if #slice_counts == 1 then
				clock_ms += 10
			else
				clock_ms += 1
			end
			if patch.session_link_upsert and patch.session_link_upsert.title then
				mutated_keys[id_key] = patch.session_link_upsert.title
			end
			return true, nil
		end,
	})

	local guard = 0
	while #pending_timers > 0 and guard < 20 do
		guard += 1
		local next_fn = table.remove(pending_timers, 1)
		if next_fn then
			next_fn(nil)
		end
	end
	if current_slice_count > 0 then
		table.insert(slice_counts, current_slice_count)
	end

	command_env.cached_home = prev_home

	equal(proc_calls, 0, "23 untitled links healed with zero external head processes")
	assert(#slice_counts >= 5, "mutations yielded across multiple timer slices")
	equal(slice_counts[1], 5, "first slice capped at 5 mutations")
	equal(slice_counts[2], 2, "second slice yielded early after hitting SLICE_MS (20ms >= 18ms)")

	local total_mutated = 0
	for i = 1, total_links do
		local k = "a" .. tostring(i)
		equal(mutated_keys[k], "Healed " .. tostring(i), "card " .. k .. " healed across slices")
		total_mutated += 1
	end
	equal(total_mutated, total_links, "all 23 cards healed without dropping any")
end)

test("heal_untitled_links_for_project does not re-insert a session unlinked during timer gap and preserves live worktree branch", function()
	local home = "/Users/tester"
	local prev_home = command_env.cached_home
	command_env.cached_home = home

	local tmp_root = "/tmp/tern-board-heal-unlink-gap-" .. tostring(os.time())
	local data_dir = tmp_root .. "/data"
	pcall(tern.fs.mkdir, tmp_root)
	pcall(tern.fs.mkdir, data_dir)

	local root_dir = omp.sessions_root_dir(home)
	local main_enc = omp.encode_cwd(tmp_root, home)
	local main_dir = root_dir .. "/" .. main_enc

	local total_links = 7
	local files: { string } = {}
	local files_by_path: { [string]: string } = {}
	local sids: { string } = {}
	local note_path = tmp_root .. "/notes.md"
	local note_lines: { string } = {}

	for i = 1, total_links do
		local sid = string.format("019d1111-0000-7000-8000-%012d", i)
		sids[i] = sid
		local fname = string.format("2026-11-10T12-%02d-00-000Z_%s.jsonl", i, sid)
		local fpath = main_dir .. "/" .. fname
		table.insert(files, fname)
		files_by_path[fpath] = string.format('{"type":"title","v":1,"title":"Healed %d"}\n', i)
		table.insert(note_lines, string.format("- [/] Task %d 🆔 A%d", i, i))
		table.insert(note_lines, "  " .. const.CHAT_EMOJI .. " " .. sid)
	end

	local cfg: config.BoardConfig = {
		root = tmp_root,
		pid = "healgap-12345678",
		name = "healgap",
		scan_paths = { tmp_root },
		inbox_path = note_path,
		scan_interval_ms = 60000,
		agent_cwd = tmp_root,
	}
	local proj = state.new_project_state(cfg, data_dir)
	seed_source_note(proj, note_path, table.concat(note_lines, "\n") .. "\n")

	local pending_timers: { (any) -> () } = {}
	orchestrator.heal_untitled_links_for_project(proj, nil, {
		fs_list = function(dir: string): { string }
			if dir == root_dir then
				return { main_enc }
			elseif dir == main_dir then
				return files
			end
			error("no such dir: " .. dir)
		end,
		fs_read = function(p: string): string
			return files_by_path[p] or ""
		end,
		process_run = function(_argv: { string }, _opts: any, _cb: (any, any) -> ()) end,
		json_decode = tern.json.decode,
		timer = function(_ms: number, fn: (any) -> ())
			table.insert(pending_timers, fn)
		end,
	})

	assert(#pending_timers == 1, "remaining cards deferred to next timer slice")

	-- Identify the 2 cards still pending in the second slice (not yet healed in slice 1)
	local parsed_after_slice1: { [string]: task_writeback.SourceTask } = {}
	for _, st in ipairs(task_writeback.parse_source_tasks(tern.fs.read(note_path), note_path, nil, nil)) do
		if st.id_key then
			parsed_after_slice1[st.id_key] = st
		end
	end
	local deferred_keys: { string } = {}
	for i = 1, total_links do
		local k = "a" .. tostring(i)
		local c = parsed_after_slice1[k]
		if c and c.body:find("Healed " .. tostring(i), 1, true) == nil then
			table.insert(deferred_keys, k)
		end
	end
	equal(#deferred_keys, 2, "exactly 2 cards deferred past slice 1")

	local unlinked_key = deferred_keys[1]
	local unlinked_idx = tonumber(unlinked_key:sub(2)) :: number
	local branched_key = deferred_keys[2]
	local branched_idx = tonumber(branched_key:sub(2)) :: number

	-- During the timer gap: user unlinks session on `unlinked_key` and attaches live worktree branch on `branched_key`
	local ok_rm, rm_err = source_sync.mutate_card(proj, unlinked_key, {
		session_link_remove = sids[unlinked_idx],
	}, nil)
	assert(ok_rm, "unlink mutation succeeded: " .. tostring(rm_err))

	local ok_br, br_err = source_sync.mutate_card(proj, branched_key, {
		session_link_upsert = {
			session_id = sids[branched_idx],
			title = nil,
			worktree_branch = "live-branch",
		},
	}, nil)
	assert(ok_br, "branch update succeeded: " .. tostring(br_err))

	-- Now run the deferred slice
	local next_slice = table.remove(pending_timers, 1)
	assert(next_slice ~= nil, "deferred slice callback exists")
	next_slice(nil)

	local final_parsed: { [string]: task_writeback.SourceTask } = {}
	for _, st in ipairs(task_writeback.parse_source_tasks(tern.fs.read(note_path), note_path, nil, nil)) do
		if st.id_key then
			final_parsed[st.id_key] = st
		end
	end

	local unlinked_card = final_parsed[unlinked_key]
	assert(unlinked_card ~= nil, "unlinked card still exists")
	assert(
		unlinked_card.body:find(sids[unlinked_idx], 1, true) == nil,
		"unlinked session must NOT be re-inserted by deferred heal slice"
	)

	local branched_card = final_parsed[branched_key]
	assert(branched_card ~= nil, "branched card still exists")
	assert(
		branched_card.body:find("Healed " .. tostring(branched_idx), 1, true) ~= nil,
		"deferred untitled card still receives healed title"
	)
	assert(
		branched_card.body:find(const.BRANCH_EMOJI .. " live-branch", 1, true) ~= nil,
		"live worktree branch on deferred card is preserved"
	)

	command_env.cached_home = prev_home
	pcall(tern.fs.remove, tmp_root)
end)

test("draft manager deduplicates concurrent in-flight title probes on rapid on_title/on_agent_state events", function()
	local sdir = "/tmp/mock-sessions-inflight"
	local sid = "019d0000-0000-7000-8000-000000000099"
	local fname = "2026-11-10T11-00-00-000Z_" .. sid .. ".jsonl"
	local dir_files: { string } = {}
	local pending_cbs: { (title: string?, cb_cx: any) -> () } = {}
	local title_updates: { string } = {}
	local timers: { () -> () } = {}

	local async_sessions = {
		snapshot_session_files = omp.snapshot_session_files,
		find_new_session_file = omp.find_new_session_file,
		read_session_header = omp.read_session_header,
		read_first_line_title = function(_path: string, _pr: any, _fr: any, _jd: any, on_done: (string?, any) -> ())
			table.insert(pending_cbs, on_done)
		end,
	}

	local mgr = draft.new_manager({
		agent_sessions = async_sessions :: any,
		host = {
			fs_list = function(_d: string): { string }
				return dir_files
			end,
			fs_read = function(_p: string): string
				return '{"type":"session","id":"' .. sid .. '"}'
			end,
			process_run = function(_argv: { string }, _opts: any, _cb: (any, any) -> ()) end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function(_ms: number, fn: (any) -> ())
				table.insert(timers, function()
					fn(nil)
				end)
			end,
			paste_to_pane = function(_pane, _txt, _cx, cb)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, nil
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function(_card, _sid, title)
			table.insert(title_updates, title)
		end,
	})

	mgr:register_draft({
		pane = 501,
		card = { proj = {}, id_key = "a9", task_id = "A9" },
		agent_cwd = "/tmp/repo",
		candidate_dirs = { sdir },
		prompt = "Do work",
	}, nil)

	-- Move into Discovering -> Linked_Untitled
	dir_files = { fname }
	mgr:on_agent_state({ pane = 501, new = "working" }, nil)
	assert(#timers >= 1, "discovery poll timer scheduled")
	timers[#timers]()

	-- Fire 3 rapid events while the first async title probe is still in flight
	mgr:on_title({ pane = 501, title = "t1" }, nil)
	mgr:on_agent_state({ pane = 501, new = "idle" }, nil)
	mgr:on_title({ pane = 501, title = "t2" }, nil)
	equal(#pending_cbs, 1, "only one in-flight async title probe spawned while pending")

	-- First probe returns no title yet -> clears inflight flag so next event can retry
	pending_cbs[1](nil, nil)
	equal(#title_updates, 0, "no title updated yet")

	-- Second probe succeeds and transitions to Linked_Titled
	mgr:on_title({ pane = 501, title = "t3" }, nil)
	equal(#pending_cbs, 2, "next event after inflight completion spawns a new probe")
	pending_cbs[2]("Healed Async Title", nil)
	equal(#title_updates, 1, "title updated once")
	equal(title_updates[1], "Healed Async Title", "healed title matches")
end)

test("orchestrator.is_omp_pane_ready queries root='dock' first so large main surfaces never hide composer editor", function()
	local calls: { any } = {}
	local mock_cx: any = {
		session = {
			surface = function(_self: any, pane_id: number, opts: any)
				table.insert(calls, { pane = pane_id, opts = opts })
				if opts and opts.root == "dock" then
					return {
						surface = { id = "s:1", mode = "inline", role = "omp.session", title = "omp" },
						main = {
							id = "dock",
							k = "col",
							c = {
								{
									id = "dock/composer",
									k = "col",
									c = {
										{
											id = "dock/composer/0/line/input",
											k = "editor",
											p = { sendable = true, text = "" },
										},
									},
								},
							},
						},
					}
				end
				-- Simulate full surface omitting `dock` when `main` exhausts node budget
				return {
					surface = { id = "s:1", mode = "inline", role = "omp.session", title = "omp" },
					main = { id = "main", k = "col", c = {} },
					more = 34,
				}
			end,
		},
	}

	local ready, present = orchestrator.is_omp_pane_ready(9001, mock_cx)
	equal(ready, true, "composer editor detected via root='dock' even when full surface omits dock")
	equal(present, false, "empty editor reports draft not yet present")
	equal(#calls, 1, "single dock-rooted surface call suffices when dock exists")
	equal(calls[1].opts.root, "dock", "first call targets dock root")

	-- Fallback to full surface when root='dock' fails
	local fb_calls: { any } = {}
	local fallback_cx: any = {
		session = {
			surface = function(_self: any, _pane_id: number, opts: any)
				table.insert(fb_calls, opts)
				if opts and opts.root == "dock" then
					error("unknown root")
				end
				return {
					surface = { id = "s:1", mode = "inline", role = "omp.session" },
					dock = {
						id = "dock",
						k = "col",
						c = {
							{ id = "ed", k = "editor", p = { sendable = true, text = "draft" } },
						},
					},
				}
			end,
		},
	}
	local fb_ready, fb_present = orchestrator.is_omp_pane_ready(9002, fallback_cx)
	equal(fb_ready, true, "fallback full surface still detects sendable editor")
	equal(fb_present, true, "non-empty editor reports draft present")
	equal(#fb_calls, 2, "fallback runs after dock-root error")

	-- Verify A49 title with 💬 / 🌿 / <placeholders> survives clean_title + format_paste_payload
	local a49_raw = "标记记录格式修改为 💬 <uuid> 🌿 <branch> <title> ➕ 2026-11-09 #tern-board 🆔 A49"
	local cleaned = task_properties.clean_title(a49_raw)
	equal(cleaned, "标记记录格式修改为 💬 <uuid> 🌿 <branch> <title>", "A49 clean_title preserves emoji and placeholders")
	equal(
		draft.format_paste_payload(cleaned),
		"标记记录格式修改为 💬 <uuid> 🌿 <branch> <title> ",
		"A49 paste payload appends trailing space"
	)
end)

test("Complete task from linked omp Agent Pane: branchless unindexed pane, worktree merge, and stale link guard", function()
	local tmp_root = "/tmp/tern-board-agent-complete-" .. tostring(os.time())
	pcall(tern.fs.mkdir, tmp_root)
	pcall(tern.fs.mkdir, tmp_root .. "/data")
	local note_path = tmp_root .. "/tasks.md"
	local sid1 = "aaaa1111-1111-1111-1111-111111111111"
	local sid2 = "bbbb2222-2222-2222-2222-222222222222"
	local note_text = table.concat({
		"- [/] Branchless agent card ➕ 2026-12-15 🆔 A1",
		"    💬 " .. sid1 .. " Resumed session",
		"- [?] Worktree agent card ➕ 2026-12-15 🆔 A2",
		"    💬 " .. sid2 .. " 🌿 A2 Worktree agent session",
	}, "\n") .. "\n"

	local cfg: any = {
		root = tmp_root,
		pid = "agentcomplete-12345678",
		name = "agentcomplete",
		scan_paths = { tmp_root },
		inbox_path = note_path,
		scan_interval_ms = 300000,
		agent_cwd = tmp_root,
		tag_sessions = {},
		tag_labels = {},
	}
	local proj = state.new_project_state(cfg, tmp_root .. "/data")
	seed_source_note(proj, note_path, note_text)

	local prev_projects_by_pid = state.projects_by_pid
	local prev_live_panes = command_env.panes.live_panes
	local prev_pane_session_ids = command_env.panes.pane_session_ids
	local prev_linked_task_by_pane = command_env.panes.linked_task_by_pane
	state.projects_by_pid = { [cfg.pid] = proj }
	command_env.panes.live_panes = {}
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}

	local closed_panes: { number } = {}
	local toasts: { any } = {}
	local focused_pane_id = 7101
	local focused_cwd = tmp_root
	local merge_exit_status = 0
	local merge_stdout = '{"committed":true,"squashed":true,"rebased":true,"removed":true}'
	local merge_stderr = "✓ Merged A2 into main"
	local fake_draft_mgr: any = {
		snapshot_candidate_dirs = function() return {} end,
		register_draft = function() end,
	}

	command_env.set_hooks({
		register_or_refresh_project = function() return proj, nil end,
		resolve_active_project = function() return proj end,
		run_project_scan = function() end,
		draft_manager = fake_draft_mgr,
		fs_exists = function(p: string): boolean
			if p:sub(-3) == "/wt" then
				return true
			end
			return tern.fs.exists(p)
		end,
		is_dir = function(p: string): boolean
			return p == tmp_root or p == tmp_root .. "/.worktrunk/worktrees/A2"
		end,
		process_run = function(_argv: { string }, _opts: any, cb: (any, any) -> ())
			cb({
				status = merge_exit_status,
				stdout = merge_stdout,
				stderr = merge_stderr,
				timed_out = false,
			}, nil)
		end,
	})

	local registered: { [string]: any } = {}
	commands.register(function(spec: any)
		registered[spec.id] = spec
	end)

	local function make_agent_cx(): any
		return {
			session = {
				focused = function() return focused_pane_id end,
				pane = function(_self: any, pid: number)
					if pid == focused_pane_id then
						return { pane = pid, kind = "agent", cwd = focused_cwd, host = "local", program = "omp" }
					end
					return nil
				end,
				panes = function()
					return {
						{ pane = focused_pane_id, kind = "agent", cwd = focused_cwd, host = "local", program = "omp" },
					}
				end,
			},
			layout = {
				close = function(_self: any, pid: number)
					table.insert(closed_panes, pid)
				end,
			},
			toast = function(_self: any, kind: string, title: string, detail: string?)
				table.insert(toasts, { kind = kind, title = title, detail = detail })
			end,
		}
	end

	-- 1. Branchless card from probed/resumed Agent Pane (NOT in live_panes) -> closes pane 7101 & moves A1 to Done
	command_env.panes:set_pane_session_id(7101, sid1)
	command_env.panes:set_pane_linked_task(7101, "A1")
	proj.last_selected_id_key = "a2" -- should NOT affect A2
	registered["complete-task"].run(make_agent_cx())
	equal(#closed_panes, 1, "closed unindexed linked Agent Pane 7101")
	equal(closed_panes[1], 7101, "closed pane id is 7101")
	equal(command_env.panes.linked_task_by_pane[7101], nil, "cleared linked_task_by_pane[7101]")
	equal(command_env.panes.pane_session_ids[7101], nil, "cleared pane_session_ids[7101]")
	equal(proj.src_map["a1"].lane, "Done", "A1 moved to Done from Agent Pane")
	equal(proj.src_map["a2"].lane, "Review", "board cursor card A2 untouched")
	equal(toasts[#toasts].title, "任务已完成", "toast is 任务已完成")

	-- 2. Worktree card from linked Agent Pane (NOT in live_panes, cwd at repo root) -> merges A2, closes pane 7102, moves A2 to Done
	closed_panes = {}
	focused_pane_id = 7102
	focused_cwd = tmp_root
	command_env.panes:set_pane_session_id(7102, sid2)
	command_env.panes:set_pane_linked_task(7102, "A2")
	registered["complete-task"].run(make_agent_cx())
	equal(proj.wt_state, "Wt_None", "wt_state reset to Wt_None after Agent Pane merge")
	equal(#closed_panes, 1, "closed linked Agent Pane 7102 after worktree merge")
	equal(closed_panes[1], 7102, "closed pane id is 7102")
	equal(command_env.panes.linked_task_by_pane[7102], nil, "cleared linked_task_by_pane[7102]")
	equal(proj.src_map["a2"].lane, "Done", "A2 moved to Done after worktree merge")
	equal(proj.src_map["a2"].body, "💬 " .. sid2 .. " Worktree agent session", "🌿 A2 stripped after Agent Pane merge")
	equal(toasts[#toasts].title, "已合并 Worktree 并完成任务", "toast is 已合并 Worktree 并完成任务")

	-- 3. Stale linked_task_by_pane -> clears link, toasts Linked task not found, never falls back to board card
	closed_panes = {}
	focused_pane_id = 7103
	command_env.panes:set_pane_linked_task(7103, "A999")
	proj.last_selected_id_key = "a1"
	registered["complete-task"].run(make_agent_cx())
	equal(#closed_panes, 0, "stale link does not close any pane")
	equal(command_env.panes.linked_task_by_pane[7103], nil, "cleared stale linked_task_by_pane[7103]")
	equal(toasts[#toasts].title, "未找到关联任务", "toast is 未找到关联任务")

	state.projects_by_pid = prev_projects_by_pid
	command_env.panes.live_panes = prev_live_panes
	command_env.panes.pane_session_ids = prev_pane_session_ids
	command_env.panes.linked_task_by_pane = prev_linked_task_by_pane
end)

test("commands: bulk probe_all_agent_pane_links and source_sync task change sync tab lane colors", function()
	local root = "/tmp/tern-board-bulk-tab-color-" .. tostring(os.time())
	pcall(tern.fs.mkdir, root)
	local repo = root .. "/repo"
	local notes_dir = repo .. "/notes"
	local note_path = notes_dir .. "/tasks.md"
	tern.fs.mkdir(repo)
	tern.fs.mkdir(repo .. "/.tern")
	tern.fs.mkdir(notes_dir)
	tern.fs.write(
		repo .. "/.tern/mdboard.json",
		tern.json.encode({
			name = "tab-color-proj",
			sync = { scan_paths = { notes_dir }, inbox_path = note_path },
		}, true)
	)

	local sid_doing = "11111111-2222-3333-4444-555555555551"
	local sid_review = "11111111-2222-3333-4444-555555555552"
	local sid_unlinked = "11111111-2222-3333-4444-555555555553"
	local f_doing = root .. "/2026-12-16_" .. sid_doing .. ".jsonl"
	local f_review = root .. "/2026-12-16_" .. sid_review .. ".jsonl"
	local f_unlinked = root .. "/2026-12-16_" .. sid_unlinked .. ".jsonl"
	tern.fs.write(f_doing, '{"type":"session","id":"' .. sid_doing .. '"}\n')
	tern.fs.write(f_review, '{"type":"session","id":"' .. sid_review .. '"}\n')
	tern.fs.write(f_unlinked, '{"type":"session","id":"' .. sid_unlinked .. '"}\n')

	local note_md = table.concat({
		"- [/] Task doing 🆔 T1",
		"    💬 " .. sid_doing .. " Doing session",
		"- [?] Task review 🆔 T2",
		"    💬 " .. sid_review .. " Review session",
	}, "\n") .. "\n"

	local prev_by_pid = state.projects_by_pid
	local prev_by_root = state.projects_by_root
	local prev_omp = command_env.panes.omp_agent_panes
	local prev_sids = command_env.panes.pane_session_ids
	local prev_linked = command_env.panes.linked_task_by_pane
	local prev_managed = command_env.panes.managed_tab_colors
	state.projects_by_pid = {}
	state.projects_by_root = {}
	command_env.panes.omp_agent_panes = { [9101] = true, [9102] = true, [9103] = true }
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}
	command_env.panes.managed_tab_colors = {}

	local cfg = config.load_config(repo, command_env.cached_home, tern.fs.read, tern.json.decode)
	assert(cfg ~= nil, "config loaded")
	local proj = state.new_project_state(cfg :: any, root .. "/data")
	seed_source_note(proj, note_path, note_md)
	state.register_project(proj)

	local tabs_list = {
		{ id = 51, pane = 9101, color = nil :: string? },
		{ id = 52, pane = 9102, color = nil :: string? },
		{ id = 53, pane = 9103, color = nil :: string? },
	}
	local panes_list = {
		{ pane = 9101, tab = 51, kind = "agent", cwd = repo, program = "/bin/zsh" },
		{ pane = 9102, tab = 52, kind = "agent", cwd = repo, program = "/bin/zsh" },
		{ pane = 9103, tab = 53, kind = "agent", cwd = repo, program = "/bin/zsh" },
	}
	local fake_cx: any = {
		session = {
			focused = function()
				return 9101
			end,
			tabs = function()
				return tabs_list
			end,
			panes = function()
				return panes_list
			end,
			pane = function(_self: any, pid: number)
				for _, p in ipairs(panes_list) do
					if p.pane == pid then
						return p
					end
				end
				return nil
			end,
		},
		layout = {
			color_tab = function(_self: any, tab_id: number, color: string?)
				for _, t in ipairs(tabs_list) do
					if t.id == tab_id then
						t.color = color
						break
					end
				end
			end,
		},
		toast = function() end,
	}

	local inspect_calls = 0
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = nil :: any,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[2] == "inspect" then
				inspect_calls += 1
				cb({
					status = 0,
					stdout = tern.json.encode({
						panes = {
							{ pane = 9101, omp_session_file = f_doing },
							{ pane = 9102, omp_session_file = f_review },
							{ pane = 9103, omp_session_file = f_unlinked },
						},
					}),
					stderr = "",
					timed_out = false,
				}, fake_cx)
			end
		end,
	})
	source_sync.set_on_tasks_changed(function(_p: state.ProjectState, changed_cx: WindowCx?)
		agent_probe.revalidate_linked_agent_panes(changed_cx)
	end)

	-- 1. Startup bulk probe colors all linked tabs in one `tern inspect --json` call
	agent_probe.probe_all_agent_pane_links(fake_cx, true)
	equal(inspect_calls, 1, "bulk probe spawns exactly one tern inspect --json call")
	equal(command_env.panes.linked_task_by_pane[9101], "T1", "pane 9101 linked to T1")
	equal(command_env.panes.linked_task_by_pane[9102], "T2", "pane 9102 linked to T2")
	equal(command_env.panes.linked_task_by_pane[9103], nil, "pane 9103 remains unlinked")
	equal(tabs_list[1].color, "blue", "tab 51 colored blue for Doing")
	equal(tabs_list[2].color, "orange", "tab 52 colored orange for Review")
	equal(tabs_list[3].color, nil, "tab 53 stays uncolored for unlinked pane")

	-- 2. Moving T1 from Doing -> Done updates tab 51 from blue -> green via on_tasks_changed
	local ok_m, m_err = source_sync.mutate_card(proj, "t1", {
		lane = "Done",
	}, fake_cx)
	equal(ok_m, true, "mutate_card lane -> Done succeeds: " .. tostring(m_err))
	equal(tabs_list[1].color, "green", "tab 51 updates to green when T1 moves to Done")

	-- 3. Removing session link from T2 clears linked_task_by_pane[9102] and resets tab 52 color to nil
	local ok_u, u_err = source_sync.mutate_card(proj, "t2", {
		body = "",
	}, fake_cx)
	equal(ok_u, true, "mutate_card clearing session link succeeds: " .. tostring(u_err))
	equal(command_env.panes.linked_task_by_pane[9102], nil, "pane 9102 unlinked after removing session link")
	equal(tabs_list[2].color, nil, "tab 52 cleared to nil after session link removed")

	source_sync.set_on_tasks_changed(nil)
	state.projects_by_pid = prev_by_pid
	state.projects_by_root = prev_by_root
	command_env.panes.omp_agent_panes = prev_omp
	command_env.panes.pane_session_ids = prev_sids
	command_env.panes.linked_task_by_pane = prev_linked
	command_env.panes.managed_tab_colors = prev_managed
	tern.fs.remove(root)
end)

test("start-session slices Backlog->Doing advance and omp launch across 1ms timers with defer_paste=true", function()
	local root = "/tmp/tern-board-start-session-slice-test"
	local note_path = root .. "/tasks.md"
	pcall(tern.fs.remove, root)
	pcall(tern.fs.mkdir, root)
	pcall(tern.fs.mkdir, root .. "/.tern")
	pcall(tern.fs.mkdir, root .. "/data")

	local cfg: config.BoardConfig = {
		root = root,
		pid = "slice-test-12345678",
		name = "slicetest",
		scan_paths = { root },
		inbox_path = note_path,
		scan_interval_ms = 60000,
		agent_cwd = root,
	}
	local proj = state.new_project_state(cfg, root .. "/data")
	local note_md = table.concat({
		"- [ ] Slice backlog task ➕ 2026-12-16 🆔 A1",
		"- [/] Slice doing task ➕ 2026-12-16 🆔 A2",
	}, "\n") .. "\n"
	seed_source_note(proj, note_path, note_md)

	local registered: { [string]: any } = {}
	commands.register(function(def: any)
		registered[def.id] = def
	end)
	equal(registered["start-session"], nil, "start-session not registered as palette command")

	local queued_timers: { { ms: number, fn: (any) -> () } } = {}
	local terminal_spawns: { any } = {}
	local registered_drafts: { any } = {}
	local selected_id_key = "a1"

	local make_cx: () -> any
	make_cx = function(): any
		return {
			session = {
				focused = function()
					return 10
				end,
				pane = function()
					return { pane = 10, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = root, tab = 1 }
				end,
				panes = function()
					return { { pane = 10, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = root, tab = 1 } }
				end,
				tabs = function()
					return { { id = 1, cwd = root } }
				end,
			},
			hosts = {
				list = function()
					return {}
				end,
				terminal = function(_self: any, _h: any, opts: any)
					table.insert(terminal_spawns, opts)
					return 700 + #terminal_spawns
				end,
			},
			sessions = {
				current = function()
					return { id = "s1", name = "main" }
				end,
				list = function()
					return { { id = "s1", name = "main" } }
				end,
			},
			toast = function() end,
		}
	end

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		kv_get = function(key: string): any
			if key == const.KV_BOARD_SELECTIONS then
				return {
					["10"] = { pid = cfg.pid, root = root, id_key = selected_id_key },
				}
			end
			return nil
		end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function(_self: any, spec: any)
				table.insert(registered_drafts, spec)
			end,
		} :: any,
		timer = function(ms: number, fn: (any) -> ())
			table.insert(queued_timers, { ms = ms, fn = fn })
		end,
	})

	-- Case 1: Backlog card -> sync step only prepares; timer #1 advances to Doing; timer #2 launches omp
	run_start_session_for_task(make_cx(), proj, selected_id_key)
	equal(#queued_timers, 1, "Backlog card schedules timer #1 for Doing transition")
	equal(queued_timers[1].ms, 1, "timer #1 delay is 1ms")
	equal(#terminal_spawns, 0, "omp not spawned synchronously inside start-session command")
	equal(proj.src_map["a1"].lane, "Backlog", "card not mutated synchronously before timer #1")

	queued_timers[1].fn(make_cx())
	equal(proj.src_map["a1"].lane, "Doing", "timer #1 advances Backlog card to Doing")
	equal(#terminal_spawns, 0, "omp not spawned in same slice as Doing mutation")
	equal(#queued_timers, 2, "timer #2 scheduled for omp launch")

	queued_timers[2].fn(make_cx())
	equal(#terminal_spawns, 1, "timer #2 launches omp terminal")
	equal(#registered_drafts, 1, "draft registered after omp launch")
	equal(registered_drafts[1].defer_paste, true, "launch_omp_for_prepared_card sets defer_paste=true")

	-- Case 2: Doing card -> skips advance slice and launches omp directly in timer #1
	queued_timers = {}
	selected_id_key = "a2"
	run_start_session_for_task(make_cx(), proj, selected_id_key)
	equal(#queued_timers, 1, "Doing card schedules single 1ms timer for omp launch")
	equal(#terminal_spawns, 1, "omp still not spawned synchronously")

	queued_timers[1].fn(make_cx())
	equal(#terminal_spawns, 2, "Doing card launches omp directly in timer #1")
	equal(#queued_timers, 1, "no extra timer scheduled for Doing card")

	tern.fs.remove(root)
end)

test("draft.new_manager register_draft with defer_paste=true skips sync is_pane_ready and pastes on idle", function()
	local ready_calls = 0
	local pasted: { string } = {}
	local scheduled_timers: { { ms: number, fn: (any) -> () } } = {}

	local mgr = draft.new_manager({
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
			timer = function(ms: number, fn: (any) -> ())
				table.insert(scheduled_timers, { ms = ms, fn = fn })
			end,
			is_pane_ready = function()
				ready_calls += 1
				return true, false
			end,
			paste_to_pane = function(_pane: number, payload: string, _cx: any, cb: (boolean, any) -> ())
				table.insert(pasted, payload)
				cb(true, nil)
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	mgr:register_draft({
		pane = 88,
		card = { proj = {}, id_key = "a8", task_id = "A8" },
		agent_cwd = "/tmp/repo",
		candidate_dirs = {},
		prompt = "Deferred paste prompt",
		before_by_dir = {},
		defer_paste = true,
	}, nil)

	equal(ready_calls, 0, "defer_paste=true skips synchronous is_pane_ready call")
	equal(#pasted, 0, "no synchronous paste before composer is ready")
	equal(#scheduled_timers, 1, "paste poll timer scheduled immediately")

	mgr:on_agent_state({ pane = 88, old = "starting", new = "idle" }, nil)
	equal(ready_calls, 1, "on_agent_state(idle) probes composer readiness")
	equal(#pasted, 1, "prompt pasted once composer becomes idle")
end)

test("start-session re-validates target Tern Session across timer hops and aborts if session drifts after switch", function()
	local root = "/tmp/tern-board-start-session-interleave-test"
	local target_cwd = root .. "/api-repo"
	pcall(tern.fs.remove, root)
	pcall(tern.fs.mkdir, root)
	pcall(tern.fs.mkdir, root .. "/.tern")
	pcall(tern.fs.mkdir, root .. "/data")
	pcall(tern.fs.mkdir, target_cwd)

	local cfg: config.BoardConfig = {
		root = root,
		pid = "interleave-12345678",
		name = "interleave",
		scan_paths = {},
		scan_interval_ms = 60000,
		agent_cwd = root,
		tag_sessions = {
			api = {
				tag = "API",
				session = "api",
				cwd = target_cwd,
			},
		},
	}
	local note_path = root .. "/tasks.md"
	cfg.scan_paths = { root }
	cfg.inbox_path = note_path
	local proj = state.new_project_state(cfg, root .. "/data")
	local note_md = "- [/] Cross-session task #API ➕ 2026-12-16 🆔 A1\n"
	seed_source_note(proj, note_path, note_md)

	local registered: { [string]: any } = {}
	commands.register(function(def: any)
		registered[def.id] = def
	end)

	local queued_timers: { { ms: number, fn: (any) -> () } } = {}
	local switches: { string } = {}
	local spawns: { { session: string, cwd: string? } } = {}
	local toasts: { { level: string, title: string } } = {}
	local active_session = { id = "s-api", name = "api", cwd = target_cwd }
	local all_sessions = {
		{ id = "s-api", name = "api", cwd = target_cwd },
		{ id = "s-other", name = "other", cwd = root },
	}

	local make_cx: () -> any
	make_cx = function(): any
		return {
			session = {
				focused = function()
					return 10
				end,
				pane = function()
					return { pane = 10, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = root, tab = 1 }
				end,
				panes = function()
					return { { pane = 10, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = root, tab = 1 } }
				end,
				tabs = function()
					return { { id = 1, cwd = root } }
				end,
			},
			hosts = {
				list = function()
					return {}
				end,
				terminal = function(_self: any, _h: any, opts: any)
					table.insert(spawns, { session = active_session.name, cwd = opts.cwd })
					return 800 + #spawns
				end,
			},
			sessions = {
				current = function()
					return active_session
				end,
				list = function()
					return all_sessions
				end,
				switch = function(_self: any, target: string)
					table.insert(switches, target)
					for _, s in ipairs(all_sessions) do
						if s.id == target or s.name == target then
							active_session = s
							break
						end
					end
				end,
			},
			toast = function(_self: any, level: string, title: string)
				table.insert(toasts, { level = level, title = title })
			end,
		}
	end

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		kv_get = function(key: string): any
			if key == const.KV_BOARD_SELECTIONS then
				return {
					["10"] = { pid = cfg.pid, root = root, id_key = "a1" },
				}
			end
			return nil
		end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
		} :: any,
		timer = function(ms: number, fn: (any) -> ())
			table.insert(queued_timers, { ms = ms, fn = fn })
		end,
	})

	-- Scenario A: Prepared while on `api` (cached `stay`), then user switches to `other` before timer #1 fires
	run_start_session_for_task(make_cx(), proj, "a1")
	equal(#queued_timers, 1, "timer #1 scheduled for launch")
	active_session = all_sessions[2] -- switch to `other` before timer fires

	queued_timers[1].fn(make_cx())
	equal(#switches, 1, "re-validates live session and switches back to api instead of trusting stale stay plan")
	equal(active_session.name, "api", "active session switched back to api")
	equal(#spawns, 0, "switch schedules deferred spawn timer")
	equal(#queued_timers, 2, "timer #2 scheduled after session switch")

	queued_timers[2].fn(make_cx())
	equal(#spawns, 1, "omp spawned after verifying active session is still api")
	equal(spawns[1].session, "api", "omp spawned inside target api session")

	-- Scenario B: After switch, active session drifts to `other` before timer #2 fires -> abort instead of spawning in wrong session
	queued_timers = {}
	switches = {}
	toasts = {}
	active_session = all_sessions[2] -- start on `other`
	run_start_session_for_task(make_cx(), proj, "a1")
	queued_timers[1].fn(make_cx()) -- switches to `api` and queues timer #2
	equal(#switches, 1, "switched to api in timer #1")
	active_session = all_sessions[2] -- drifts back to `other` before timer #2

	queued_timers[2].fn(make_cx())
	equal(#spawns, 1, "omp NOT spawned into drifted other session")
	equal(#toasts, 1, "error toast emitted when target session drifted before spawn")
	equal(toasts[1].level, "error", "toast level is error")

	tern.fs.remove(root)
end)

test("commands: continuationOf migrates card session pointer in-place while parentSession-only fork does not", function()
	local root = "/tmp/tern-board-continuation-migrate-" .. tostring(os.time())
	pcall(tern.fs.mkdir, root)
	local repo = root .. "/repo"
	local note_path = repo .. "/tasks.md"
	local sess_dir = root .. "/sessions"
	tern.fs.mkdir(repo)
	tern.fs.mkdir(sess_dir)

	local old_sid_1 = "11111111-aaaa-4111-8111-111111111111"
	local new_sid_1 = "22222222-bbbb-4222-8222-222222222222"
	local old_sid_2 = "33333333-cccc-4333-8333-333333333333"
	local fork_sid_2 = "44444444-dddd-4444-8444-444444444444"

	local f_cont = sess_dir .. "/2026-12-17T05-36-39-887Z_" .. new_sid_1 .. ".jsonl"
	local f_fork = sess_dir .. "/2026-12-17T05-40-00-000Z_" .. fork_sid_2 .. ".jsonl"
	local cont_content = '{"type":"title","v":1,"title":"Auto title"}\n'
		.. '{"type":"session","id":"'
		.. new_sid_1
		.. '","parentSession":"'
		.. old_sid_1
		.. '","continuationOf":"'
		.. old_sid_1
		.. '","cwd":"'
		.. repo
		.. '"}\n'
	local fork_content = '{"type":"title","v":1,"title":"Forked task"}\n'
		.. '{"type":"session","id":"'
		.. fork_sid_2
		.. '","parentSession":"'
		.. old_sid_2
		.. '","cwd":"'
		.. repo
		.. '"}\n'
	tern.fs.write(f_cont, cont_content)
	tern.fs.write(f_fork, fork_content)

	local note_initial = table.concat({
		"- [/] Task One 🆔 T1",
		"    💬 " .. old_sid_1 .. " 🌿 feat/t1 Keep Custom Title",
		"- [/] Task Two 🆔 T2",
		"    💬 " .. old_sid_2 .. " Task Two Session",
	}, "\n") .. "\n"

	local cfg: config.BoardConfig = {
		pid = "pid-cont",
		name = "Repo",
		root = repo,
		scan_paths = { repo },
		scan_interval_ms = 60000,
		inbox_path = note_path,
		exclude_tag_keys = {},
		agent_cwd = repo,
	}
	local proj = state.new_project_state(cfg)
	seed_source_note(proj, note_path, note_initial)

	local prev_by_pid = state.projects_by_pid
	local prev_by_root = state.projects_by_root
	local prev_omp = command_env.panes.omp_agent_panes
	local prev_sids = command_env.panes.pane_session_ids
	local prev_linked = command_env.panes.linked_task_by_pane
	local prev_live = command_env.panes.live_panes
	local prev_managed = command_env.panes.managed_tab_colors

	state.projects_by_pid = { [cfg.pid] = proj }
	state.projects_by_root = { [repo] = proj }
	command_env.panes.omp_agent_panes = { [9201] = true, [9202] = true }
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}
	command_env.panes.live_panes = { [old_sid_1:lower()] = 9201 }
	command_env.panes.managed_tab_colors = {}

	local tabs_list = {
		{ id = 61, color = nil :: string?, panes = { 9201 } },
		{ id = 62, color = nil :: string?, panes = { 9202 } },
	}
	local panes_list = {
		{ pane = 9201, tab = 61, kind = "agent", cwd = repo, program = "/bin/zsh" },
		{ pane = 9202, tab = 62, kind = "agent", cwd = repo, program = "/bin/zsh" },
	}
	local fake_cx: any = {
		session = {
			focused = function()
				return 9201
			end,
			tabs = function()
				return tabs_list
			end,
			panes = function()
				return panes_list
			end,
			pane = function(_self: any, pid: number)
				for _, p in ipairs(panes_list) do
					if p.pane == pid then
						return p
					end
				end
				return nil
			end,
		},
		layout = {
			color_tab = function(_self: any, tab_id: number, color: string?)
				for _, t in ipairs(tabs_list) do
					if t.id == tab_id then
						t.color = color
						break
					end
				end
			end,
		},
		toast = function() end,
	}

	local head_calls = 0
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = nil :: any,
		fs_read = function(path: string, max_bytes: number?): string
			head_calls += 1
			return tern.fs.read(path, max_bytes)
		end,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[2] == "inspect" then
				cb({
					status = 0,
					stdout = tern.json.encode({
						panes = {
							{ pane = 9201, omp_session_file = f_cont },
							{ pane = 9202, omp_session_file = f_fork },
						},
					}),
					stderr = "",
					timed_out = false,
				}, fake_cx)
			end
		end,
	})

	-- 1. Probe migrates T1 in-place from old_sid_1 -> new_sid_1, and ignores parentSession-only fork_sid_2
	agent_probe.probe_all_agent_pane_links(fake_cx, true)
	equal(head_calls, 2, "bounded fs_read called once per unlinked pane on first probe")
	equal(command_env.panes.linked_task_by_pane[9201], "T1", "continuation pane 9201 linked to T1")
	equal(command_env.panes.live_panes[old_sid_1:lower()], nil, "old session ID evicted from live_panes")
	equal(command_env.panes.live_panes[new_sid_1:lower()], 9201, "new continuation session ID bound in live_panes")
	equal(tabs_list[1].color, "blue", "tab 61 colored blue for Doing after migration")

	local updated_note = tern.fs.read(note_path)
	assert(
		updated_note:find("💬 " .. new_sid_1 .. " 🌿 feat/t1 Keep Custom Title", 1, true) ~= nil,
		"source note updated in-place preserving worktree branch and custom title"
	)
	assert(updated_note:find(old_sid_1, 1, true) == nil, "old session ID replaced in source note")

	-- Status bar for pane 9201 now shows Edit task + New worktree + Complete task
	local status_mod = require("../lib/domain/status")
	local segs_9201 = status_mod.format_status_segments(
		panes_list[1] :: any,
		state.projects_by_pid,
		command_env.panes.omp_agent_panes,
		command_env.panes.linked_task_by_pane
	)
	assert(segs_9201 ~= nil and #segs_9201 == 3, "migrated pane emits Edit task + New worktree + Complete task")
	equal((segs_9201 :: any)[1].text, "编辑任务", "segment 1 is 编辑任务")
	equal((segs_9201 :: any)[2].text, "新建 Worktree", "segment 2 is 新建 Worktree")
	equal((segs_9201 :: any)[3].text, "完成任务", "segment 3 is 完成任务")

	-- Fork-only pane 9202 is NOT migrated
	equal(command_env.panes.linked_task_by_pane[9202], nil, "parentSession-only fork pane remains unlinked")
	equal(tabs_list[2].color, nil, "fork tab remains uncolored")
	assert(updated_note:find(old_sid_2, 1, true) ~= nil, "T2 keeps its original session ID")
	assert(updated_note:find(fork_sid_2, 1, true) == nil, "fork session ID not written to T2")

	-- 2. Re-probing does NOT invoke `head` again (T1 now hits O(1) board match; fork_sid_2 is cached)
	agent_probe.probe_all_agent_pane_links(fake_cx, true)
	equal(head_calls, 2, "subsequent probe does not re-read jsonl headers")

	-- 3. Transient `head` timeout does NOT permanently poison cache; next probe retries and migrates T2
	local new_sid_2 = "55555555-eeee-4555-8555-555555555555"
	local f_cont_2 = sess_dir .. "/2026-12-17T06-00-00-000Z_" .. new_sid_2 .. ".jsonl"
	tern.fs.write(
		f_cont_2,
		'{"type":"title","v":1,"title":"Retry Title"}\n'
			.. '{"type":"session","id":"'
			.. new_sid_2
			.. '","continuationOf":"'
			.. old_sid_2
			.. '","cwd":"'
			.. repo
			.. '"}\n'
	)
	local fail_head_once = true
	local retry_head_calls = 0
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = nil :: any,
		fs_read = function(path: string, max_bytes: number?): string
			retry_head_calls += 1
			if fail_head_once then
				fail_head_once = false
				error("transient read error")
			end
			return tern.fs.read(path, max_bytes)
		end,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[2] == "inspect" then
				cb({
					status = 0,
					stdout = tern.json.encode({
						panes = {
							{ pane = 9202, omp_session_file = f_cont_2 },
						},
					}),
					stderr = "",
					timed_out = false,
				}, fake_cx)
			else
				cb({ status = -1, stdout = "", stderr = "timeout", timed_out = true }, fake_cx)
			end
		end,
	})

	agent_probe.probe_agent_pane_link(fake_cx, 9202, true)
	equal(retry_head_calls, 1, "first attempt ran bounded fs_read and hit transient error")
	equal(command_env.panes.linked_task_by_pane[9202], nil, "pane 9202 remains unlinked after read error")

	agent_probe.probe_agent_pane_link(fake_cx, 9202, true)
	equal(retry_head_calls, 2, "second probe retried bounded fs_read after transient error")
	equal(command_env.panes.linked_task_by_pane[9202], "T2", "pane 9202 linked to T2 after retry succeeds")
	equal(command_env.panes.live_panes[new_sid_2:lower()], 9202, "new_sid_2 bound in live_panes after retry")

	-- 4. If user deleted old link on disk while cache still had it, mutate_card no-op does NOT bind pane
	local new_sid_3 = "66666666-ffff-4666-8666-666666666666"
	local f_cont_3 = sess_dir .. "/2026-12-17T06-10-00-000Z_" .. new_sid_3 .. ".jsonl"
	tern.fs.write(
		f_cont_3,
		'{"type":"session","id":"'
			.. new_sid_3
			.. '","continuationOf":"'
			.. new_sid_2
			.. '","cwd":"'
			.. repo
			.. '"}\n'
	)
	-- Remove T2's session link directly on disk while leaving proj.src_map stale
	local escaped_sid_2 = new_sid_2:gsub("%-", "%%-")
	local note_without_t2_link = tern.fs.read(note_path):gsub("    💬 " .. escaped_sid_2 .. "[^\n]*\n", "")
	assert(note_without_t2_link:find(new_sid_2, 1, true) == nil, "T2 session link removed from disk")
	tern.fs.write(note_path, note_without_t2_link)
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = nil :: any,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[2] == "inspect" then
				cb({
					status = 0,
					stdout = tern.json.encode({
						panes = {
							{ pane = 9202, omp_session_file = f_cont_3 },
						},
					}),
					stderr = "",
					timed_out = false,
				}, fake_cx)
			elseif argv[1] == "head" then
				local data = tern.fs.read(argv[4])
				cb({ status = 0, stdout = data, stderr = "", timed_out = false }, fake_cx)
			end
		end,
	})
	agent_probe.probe_agent_pane_link(fake_cx, 9202, true)
	equal(command_env.panes.linked_task_by_pane[9202], nil, "stale cache no-op does not falsely bind pane 9202")
	equal(command_env.panes.live_panes[new_sid_3:lower()], nil, "new_sid_3 not falsely bound in live_panes")

	-- 5. Out-of-order async header callbacks (S3 resolves before S2 -> S1):
	-- S3 caches its `continuationOf=S2` without re-running `head` and migrates on the next probe after S2 lands.
	local sid_chain_2 = "77777777-aaaa-4777-8777-777777777777"
	local sid_chain_3 = "88888888-bbbb-4888-8888-888888888888"
	local f_chain_2 = sess_dir .. "/2026-12-17T06-20-00-000Z_" .. sid_chain_2 .. ".jsonl"
	local f_chain_3 = sess_dir .. "/2026-12-17T06-25-00-000Z_" .. sid_chain_3 .. ".jsonl"
	tern.fs.write(
		f_chain_2,
		'{"type":"session","id":"' .. sid_chain_2 .. '","continuationOf":"' .. new_sid_1 .. '","cwd":"' .. repo .. '"}\n'
	)
	tern.fs.write(
		f_chain_3,
		'{"type":"session","id":"' .. sid_chain_3 .. '","continuationOf":"' .. sid_chain_2 .. '","cwd":"' .. repo .. '"}\n'
	)
	local chain_read_calls = 0
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = nil :: any,
		fs_read = function(path: string, max_bytes: number?): string
			chain_read_calls += 1
			return tern.fs.read(path, max_bytes)
		end,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[2] == "inspect" then
				cb({
					status = 0,
					stdout = tern.json.encode({
						panes = {
							-- 故意让 S3 排在 S2 之前被探测：S3 先缓存 `continuationOf=S2` 但无法迁，随后 S2 迁移 T1
							{ pane = 9202, omp_session_file = f_chain_3 },
							{ pane = 9201, omp_session_file = f_chain_2 },
						},
					}),
					stderr = "",
					timed_out = false,
				}, fake_cx)
			end
		end,
	})
	agent_probe.probe_all_agent_pane_links(fake_cx, true)
	equal(chain_read_calls, 2, "both S3 and S2 read header once")
	equal(command_env.panes.linked_task_by_pane[9202], nil, "S3 cannot migrate before S2 lands on T1")
	equal(command_env.panes.linked_task_by_pane[9201], "T1", "S2 migrates T1 from new_sid_1 -> sid_chain_2")
	-- Next probe uses cached S3 header (no extra `fs_read`) and migrates T1: sid_chain_2 -> sid_chain_3
	agent_probe.probe_agent_pane_link(fake_cx, 9202, true)
	equal(chain_read_calls, 2, "S3 migration reuses cached continuationOf without re-reading file")
	equal(command_env.panes.linked_task_by_pane[9202], "T1", "S3 migrates T1 after S2 landed")

	state.projects_by_pid = prev_by_pid
	state.projects_by_root = prev_by_root
	command_env.panes.omp_agent_panes = prev_omp
	command_env.panes.pane_session_ids = prev_sids
	command_env.panes.linked_task_by_pane = prev_linked
	command_env.panes.live_panes = prev_live
	command_env.panes.managed_tab_colors = prev_managed
	tern.fs.remove(root)
end)

test("omp Agent Pane Add task: slices pick:next and prompt:next across 1ms timers and exports cleanly to large frontmatter inbox", function()
	local root = "/tmp/tern-board-add-task-slice-" .. tostring(os.time())
	pcall(tern.fs.remove, root)
	tern.fs.mkdir(root)
	local home = root .. "/home"
	local board_a_root = home .. "/BoardA"
	local board_b_root = home .. "/BoardB"
	local repo_cwd = home .. "/shared-repo"
	local data_dir = root .. "/data"
	tern.fs.mkdir(home)
	tern.fs.mkdir(board_a_root)
	tern.fs.mkdir(board_b_root)
	tern.fs.mkdir(repo_cwd)
	tern.fs.mkdir(data_dir)

	local sid = "77777777-aaaa-bbbb-cccc-777777777777"
	local sess_file = home .. "/2026-12-18T10-00-00-000Z_" .. sid .. ".jsonl"
	tern.fs.write(sess_file, '{"type":"title","v":1,"title":"Slice add-task await budget"}\n')

	local inbox_path = board_a_root .. "/inbox.md"
	local inbox_lines = { "---", "title: Inbox", "---", "", "# Inbox", "" }
	for i = 1, 150 do
		table.insert(inbox_lines, "- [ ] Existing inbox task " .. tostring(i) .. " #board 🆔 B" .. tostring(i))
	end
	tern.fs.write(inbox_path, table.concat(inbox_lines, "\n") .. "\n")

	local prev_home = command_env.cached_home
	local prev_by_pid = state.projects_by_pid
	local prev_by_root = state.projects_by_root
	local prev_omp = command_env.panes.omp_agent_panes
	local prev_live = command_env.panes.live_panes
	local prev_sids = command_env.panes.pane_session_ids
	local prev_linked = command_env.panes.linked_task_by_pane
	local prev_managed = command_env.panes.managed_tab_colors

	command_env.cached_home = home
	state.projects_by_pid = {}
	state.projects_by_root = {}
	command_env.panes.omp_agent_panes = {}
	command_env.panes.live_panes = {}
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}
	command_env.panes.managed_tab_colors = {}

	local cfg_a: config.BoardConfig = {
		root = board_a_root,
		pid = "slice-board-a",
		name = "BoardA",
		scan_paths = { board_a_root },
		scan_interval_ms = 60000,
		agent_cwd = repo_cwd,
		inbox_path = inbox_path,
		default_tag_key = "board",
		default_tag_label = "#board",
		tag_sessions = {
			["shared"] = { session = "shared", cwd = repo_cwd },
		},
		tag_labels = {
			["shared"] = "#shared",
		},
	}
	local cfg_b: config.BoardConfig = {
		root = board_b_root,
		pid = "slice-board-b",
		name = "BoardB",
		scan_paths = { board_b_root },
		inbox_path = board_b_root .. "/inbox.md",
		scan_interval_ms = 60000,
		agent_cwd = repo_cwd,
		tag_sessions = {
			["shared"] = { session = "shared", cwd = repo_cwd },
		},
		tag_labels = {
			["shared"] = "#shared",
		},
	}
	local proj_a = state.new_project_state(cfg_a, data_dir)
	local proj_b = state.new_project_state(cfg_b, data_dir)
	state.register_project(proj_a)
	state.register_project(proj_b)

	local registered: { [string]: any } = {}
	commands.register(function(def: any)
		registered[def.id] = def
	end)

	local queued_timers: { { ms: number, fn: (any?) -> () } } = {}
	local inspect_calls = 0
	local toasts: { { kind: string, title: string } } = {}
	local color_calls: { { tab: number, color: string? } } = {}
	local focused_pane = { pane = 9301, tab = 41, kind = "agent", cwd = repo_cwd, program = "/bin/zsh" }

	local function make_cx(): any
		local cx_obj: any = {}
		cx_obj.toast = function(_self: any, kind: string, title: string)
			table.insert(toasts, { kind = kind, title = title })
		end
		cx_obj.agents = {
			list = function()
				return { { pane = 9301, command = "omp", cwd = repo_cwd, state = "idle" } }
			end,
		}
		cx_obj.session = {
			focused = function()
				return 9301
			end,
			pane = function(_self: any, p: number)
				return if p == 9301 then focused_pane else nil
			end,
			panes = function()
				return { focused_pane }
			end,
			tabs = function()
				return { { id = 41, pane = 9301, title = "omp" } }
			end,
		}
		cx_obj.layout = {
			color_tab = function(_self: any, tab: number, color: string?)
				table.insert(color_calls, { tab = tab, color = color })
			end,
		}
		cx_obj.pick = function(_self: any, opts: any)
			return {
				next = function(_a: any, fn: any)
					local picked = opts.items[1]
					for _, it in ipairs(opts.items) do
						if it.label == "BoardA" then
							picked = it
							break
						end
					end
					fn(picked, nil, cx_obj)
				end,
			}
		end
		cx_obj.prompt = function(_self: any, opts: any)
			return {
				next = function(_a: any, fn: any)
					fn(opts.value, nil, cx_obj)
				end,
			}
		end
		return cx_obj
	end

	command_env.set_hooks({
		register_or_refresh_project = function(r: string)
			return state.projects_by_root[path_util.normalize(r)], nil
		end,
		resolve_active_project = function()
			return proj_a
		end,
		run_project_scan = function() end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
		} :: any,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[2] == "inspect" then
				inspect_calls += 1
				cb({
					status = 0,
					stdout = tern.json.encode({
						panes = { { pane = 9301, omp_session_file = sess_file } },
					}),
					stderr = "",
					timed_out = false,
				}, make_cx())
				return
			end
			cb({ status = 1, stdout = "", stderr = "", timed_out = false }, make_cx())
		end,
		timer = function(ms: number, fn: (any?) -> ())
			table.insert(queued_timers, { ms = ms, fn = fn })
		end,
	})

	-- Step 1: Multi-board pick:next schedules 1ms timer instead of running inspect synchronously in await hook
	registered["add-task"].run(make_cx())
	equal(inspect_calls, 0, "pick:next does not run inspect synchronously inside await hook")
	equal(#queued_timers, 1, "pick:next schedules 1ms timer for inspect")
	equal(queued_timers[1].ms, 1, "pick:next timer delay is 1ms")

	-- Step 2: Running inspect timer opens prompt; prompt:next schedules 1ms timer instead of running create_card synchronously
	queued_timers[1].fn(make_cx())
	equal(inspect_calls, 1, "inspect ran inside timer slice #1")
	equal(proj_a.src_map["a1"], nil, "prompt:next does not run create_card synchronously inside await hook")
	equal(#queued_timers, 2, "prompt:next schedules 1ms timer for create_card")
	equal(queued_timers[2].ms, 1, "prompt:next timer delay is 1ms")

	-- Step 3: Running create_card timer writes inbox, binds pane, and schedules 1ms timer for tab color sync
	queued_timers[2].fn(make_cx())
	local created_key: string? = nil
	local created_card: any = nil
	for k, card in pairs(proj_a.src_map) do
		created_key = k
		created_card = card
	end
	assert(created_card ~= nil and created_key ~= nil, "card created in timer slice #2")
	equal(created_card.lane, "Doing", "created card is in Doing")
	equal(command_env.panes.linked_task_by_pane[9301], created_card.id, "pane 9301 linked to created card")
	equal(#color_calls, 0, "tab color sync deferred to timer slice #3")
	equal(#queued_timers, 3, "tab color sync scheduled in timer slice #3")
	equal(toasts[#toasts].kind, "success", "success toast emitted after create_card")

	-- Verify fast-path inbox prepend kept exact line number after YAML frontmatter + H1 heading and preserved existing tasks
	local exported_src = proj_a.src_map[created_key :: string]
	assert(exported_src ~= nil, "exported card recorded in src_map")
	equal(exported_src.line, 7, "exported card line is 7 right after frontmatter + H1 heading + blank line")
	local updated_inbox = tern.fs.read(inbox_path)
	assert(string.find(updated_inbox, "Existing inbox task 150", 1, true) ~= nil, "existing inbox tasks preserved")

	-- Step 4: Running sync timer colors the linked agent tab
	queued_timers[3].fn(make_cx())
	equal(#color_calls, 1, "tab color synced in timer slice #3")

	command_env.cached_home = prev_home
	state.projects_by_pid = prev_by_pid
	state.projects_by_root = prev_by_root
	command_env.panes.omp_agent_panes = prev_omp
	command_env.panes.live_panes = prev_live
	command_env.panes.pane_session_ids = prev_sids
	command_env.panes.linked_task_by_pane = prev_linked
	command_env.panes.managed_tab_colors = prev_managed
	pcall(tern.fs.remove, root)
end)

test("Start worktree from linked omp Agent Pane: migration, working guard, stale link, and failure recovery", function()
	-- Verify unpack stdout parser ignores preceding status line
	equal(
		omp.parse_unpacked_session_path("Replaced the local copy of this session (abc).\n/tmp/s/2026-12-18_abc.jsonl\n"),
		"/tmp/s/2026-12-18_abc.jsonl",
		"parse_unpacked_session_path extracts trailing jsonl path"
	)
	equal(omp.parse_unpacked_session_path("only status line\n"), nil, "parse_unpacked_session_path returns nil without jsonl")

	local tmp_root = "/tmp/tern-board-agent-startwt-" .. tostring(os.time())
	pcall(tern.fs.mkdir, tmp_root)
	pcall(tern.fs.mkdir, tmp_root .. "/data")
	local note_path = tmp_root .. "/tasks.md"
	local sid1 = "cccc1111-1111-1111-1111-111111111111"
	local sid2 = "dddd2222-2222-2222-2222-222222222222"
	local sid3 = "eeee3333-3333-3333-3333-333333333333"
	local sid4 = "ffff4444-4444-4444-4444-444444444444"
	local note_text = table.concat({
		"- [ ] Migrate happy path ➕ 2026-12-18 🆔 A1",
		"    💬 " .. sid1 .. " Halfway design chat",
		"- [/] Pack failure fallback ➕ 2026-12-18 🆔 A2",
		"    💬 " .. sid2 .. " Pack fail chat",
		"- [/] Unpack failure restore ➕ 2026-12-18 🆔 A3",
		"    💬 " .. sid3 .. " Unpack fail chat",
		"- [/] Resume failure recovery ➕ 2026-12-18 🆔 A4",
		"    💬 " .. sid4 .. " Resume fail chat",
	}, "\n") .. "\n"

	local cfg: any = {
		root = tmp_root,
		pid = "agentstartwt-12345678",
		name = "agentstartwt",
		scan_paths = { tmp_root },
		inbox_path = note_path,
		scan_interval_ms = 300000,
		agent_cwd = tmp_root,
		tag_sessions = {},
		tag_labels = {},
	}
	local proj = state.new_project_state(cfg, tmp_root .. "/data")
	seed_source_note(proj, note_path, note_text)

	local prev_projects_by_pid = state.projects_by_pid
	local prev_live_panes = command_env.panes.live_panes
	local prev_pane_session_ids = command_env.panes.pane_session_ids
	local prev_linked_task_by_pane = command_env.panes.linked_task_by_pane
	local prev_home = command_env.cached_home
	state.projects_by_pid = { [cfg.pid] = proj }
	command_env.panes.live_panes = {}
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}
	command_env.cached_home = "/Users/test"

	local src_dir = omp.session_dir_for_cwd(tmp_root, command_env.cached_home)
	local src_file_by_sid: { [string]: string } = {
		[sid1] = src_dir .. "/2026-12-18T00-00-01-000Z_" .. sid1 .. ".jsonl",
		[sid2] = src_dir .. "/2026-12-18T00-00-02-000Z_" .. sid2 .. ".jsonl",
		[sid3] = src_dir .. "/2026-12-18T00-00-03-000Z_" .. sid3 .. ".jsonl",
		[sid4] = src_dir .. "/2026-12-18T00-00-04-000Z_" .. sid4 .. ".jsonl",
	}
	local existing_files: { [string]: boolean } = {
		[src_file_by_sid[sid1]] = true,
		[src_file_by_sid[sid2]] = true,
		[src_file_by_sid[sid3]] = true,
		[src_file_by_sid[sid4]] = true,
	}
	local removed_files: { string } = {}
	local closed_panes: { number } = {}
	local spawned_terms: { any } = {}
	local registered_drafts: { any } = {}
	local toasts: { any } = {}
	local proc_calls: { { string } } = {}
	local next_pane_id = 8200
	local focused_pane_id = 8101
	local agent_state_by_pane: { [number]: string } = {}
	local prompt_value_to_return: string? = nil
	local fail_pack = false
	local pack_lease_busy_remaining = 0
	local fail_unpack_wt = false
	local fail_unpack_restore = false
	local remove_src_on_unpack_fail = false
	local fail_terminal_resume = false
	local queued_retry_timers: { { ms: number, fn: (any) -> () } } = {}

	local fake_draft_mgr: any = {
		snapshot_candidate_dirs = function() return {} end,
		register_draft = function(_self: any, spec: any)
			table.insert(registered_drafts, spec)
		end,
	}

	local registered: { [string]: any } = {}
	local function make_cx(): any
		local cx: any
		cx = {
			toast = function(_self: any, kind: string, title: string, detail: string?)
				table.insert(toasts, { kind = kind, title = title, detail = detail })
			end,
			prompt = function(_self: any, opts: any)
				return {
					next = function(_p: any, fn: (string?, string?, any) -> ())
						fn(prompt_value_to_return or opts.value, nil, cx)
					end,
				}
			end,
			session = {
				focused = function() return focused_pane_id end,
				pane = function(_self: any, pid: number)
					if pid == focused_pane_id then
						return { pane = pid, kind = "agent", cwd = tmp_root, host = "local", program = "omp" }
					end
					return nil
				end,
				panes = function()
					return {
						{ pane = focused_pane_id, kind = "agent", cwd = tmp_root, host = "local", program = "omp" },
					}
				end,
				tabs = function() return {} end,
			},
			agents = {
				list = function()
					local out = {}
					for p, st in pairs(agent_state_by_pane) do
						table.insert(out, { pane = p, state = st, cwd = tmp_root })
					end
					return out
				end,
			},
			layout = {
				close = function(_self: any, p: number)
					table.insert(closed_panes, p)
				end,
				focus = function() end,
				color_tab = function() end,
			},
			hosts = {
				terminal = function(_self: any, host: string, opts: any)
					table.insert(spawned_terms, { host = host, cwd = opts.cwd, command = opts.command })
					if fail_terminal_resume and type(opts.command) == "string" and opts.command:find("--resume", 1, true) then
						error("terminal launch failed")
					end
					next_pane_id += 1
					return next_pane_id
				end,
			},
		}
		return cx
	end

	command_env.set_hooks({
		register_or_refresh_project = function() return proj, nil end,
		resolve_active_project = function() return proj end,
		run_project_scan = function() end,
		draft_manager = fake_draft_mgr,
		fs_exists = function(p: string): boolean
			if p:sub(-3) == "/wt" or p:sub(-4) == "/omp" then
				return true
			end
			if existing_files[p] ~= nil then
				return existing_files[p]
			end
			return tern.fs.exists(p)
		end,
		fs_list = function(dir: string): { string }
			if dir == src_dir then
				return {
					"2026-12-18T00-00-01-000Z_" .. sid1 .. ".jsonl",
					"2026-12-18T00-00-02-000Z_" .. sid2 .. ".jsonl",
					"2026-12-18T00-00-03-000Z_" .. sid3 .. ".jsonl",
					"2026-12-18T00-00-04-000Z_" .. sid4 .. ".jsonl",
				}
			end
			return {}
		end,
		fs_remove = function(p: string)
			table.insert(removed_files, p)
		end,
		timer = function(ms: number, fn: (any) -> ())
			table.insert(queued_retry_timers, { ms = ms, fn = fn })
		end,
		process_run = function(argv: { string }, _opts: any, cb: (any, any) -> ())
			table.insert(proc_calls, argv)
			if argv[2] == "switch" then
				local br = argv[4]
				local wt_path = tmp_root .. "/.worktrunk/worktrees/" .. br
				cb({
					status = 0,
					stdout = '{"path":"' .. wt_path .. '","branch":"' .. br .. '"}',
					stderr = "",
					timed_out = false,
				}, make_cx())
				return
			end
			if argv[2] == "session" and argv[3] == "pack" then
				if pack_lease_busy_remaining > 0 then
					pack_lease_busy_remaining -= 1
					cb({
						status = 1,
						stdout = "",
						stderr = "error: Cannot pack: another live omp process writes this session. Exit it first. Nothing was changed.",
						timed_out = false,
					}, make_cx())
				elseif fail_pack then
					cb({ status = 1, stdout = "", stderr = "pack failed", timed_out = false }, make_cx())
				else
					cb({ status = 0, stdout = argv[5] .. "\n", stderr = "", timed_out = false }, make_cx())
				end
				return
			end
			if argv[2] == "session" and argv[3] == "unpack" then
				local target_cwd = argv[6]
				if target_cwd == tmp_root then
					if fail_unpack_restore then
						cb({ status = 1, stdout = "", stderr = "restore unpack failed", timed_out = false }, make_cx())
						return
					end
					-- Restore to original cwd
					cb({
						status = 0,
						stdout = src_dir .. "/restored.jsonl\n",
						stderr = "",
						timed_out = false,
					}, make_cx())
					return
				end
				if fail_unpack_wt then
					if remove_src_on_unpack_fail then
						existing_files[src_file_by_sid[sid3]] = false
					end
					cb({ status = 1, stdout = "", stderr = "unpack failed", timed_out = false }, make_cx())
					return
				end
				local wt_jsonl = omp.session_dir_for_cwd(target_cwd, command_env.cached_home) .. "/2026-12-18T00-00-00-000Z_unpacked.jsonl"
				cb({
					status = 0,
					stdout = "Replaced the local copy of this session.\n" .. wt_jsonl .. "\n",
					stderr = "",
					timed_out = false,
				}, make_cx())
				return
			end
			cb({ status = 0, stdout = "", stderr = "", timed_out = false }, make_cx())
		end,
	})

	commands.register(function(spec: any)
		registered[spec.id] = spec
	end)

	-- Case 1: Stale link guard clears cache and never falls back to board selection
	focused_pane_id = 8100
	command_env.panes:set_pane_linked_task(8100, "A999")
	registered["start-worktree"].run(make_cx())
	equal(command_env.panes.linked_task_by_pane[8100], nil, "stale link cleared on start-worktree")
	equal(toasts[#toasts].title, "未找到关联任务", "stale link toast emitted")
	equal(#proc_calls, 0, "stale link does not spawn wt")

	-- Case 2: Working agent pane is blocked before prompt/wt creation
	focused_pane_id = 8101
	command_env.panes:bind_agent_pane(sid1, 8101)
	command_env.panes:set_pane_linked_task(8101, "A1")
	agent_state_by_pane[8101] = "working"
	registered["start-worktree"].run(make_cx())
	equal(toasts[#toasts].title, "Agent 仍在运行", "working agent pane blocked with toast")
	equal(#proc_calls, 0, "working agent pane does not spawn wt")

	-- Case 3: Happy path full session migration (Backlog -> Doing, pack -> close -> unpack -> resume -> card updated)
	agent_state_by_pane[8101] = "idle"
	prompt_value_to_return = "feat-a1"
	registered["start-worktree"].run(make_cx())
	equal(#closed_panes, 1, "original pane closed after pack succeeded")
	equal(closed_panes[1], 8101, "closed pane is source pane 8101")
	equal(#spawned_terms, 1, "new worktree omp pane spawned")
	equal(spawned_terms[1].cwd, tmp_root .. "/.worktrunk/worktrees/feat-a1", "new pane cwd is worktree path")
	assert(string.find(spawned_terms[1].command, "omp --resume '", 1, true) == 1, "new pane resumes quoted unpacked jsonl")
	equal(command_env.panes.live_panes[sid1], 8201, "live_panes re-bound to new worktree pane")
	equal(command_env.panes.linked_task_by_pane[8201], "A1", "new worktree pane linked to A1")
	equal(proj.src_map["a1"].lane, "Doing", "Backlog card promoted to Doing")
	assert(
		string.find(proj.src_map["a1"].body, "💬 " .. sid1 .. " 🌿 feat-a1 Halfway design chat", 1, true) ~= nil,
		"card session link updated inline with worktree branch while preserving title"
	)
	equal(#removed_files, 1, "temporary pack archive cleaned up")
	local expected_tmp_prefix = paths.data_dir() .. "/tmp/tern-mdboard-session-"
	assert(
		string.sub(removed_files[1], 1, #expected_tmp_prefix) == expected_tmp_prefix,
		"pack archive stored in private data_dir/tmp instead of shared /tmp: " .. tostring(removed_files[1])
	)
	equal(tern.fs.exists(paths.data_dir() .. "/tmp"), true, "private data_dir/tmp directory created")

	-- Case 4: Pack failure after closing source pane -> reopens untouched original pane + fallback fresh worktree with Previous Session ID
	focused_pane_id = 8102
	command_env.panes:bind_agent_pane(sid2, 8102)
	command_env.panes:set_pane_linked_task(8102, "A2")
	agent_state_by_pane[8102] = "idle"
	fail_pack = true
	prompt_value_to_return = "feat-a2"
	local prev_closed = #closed_panes
	local prev_terms_4 = #spawned_terms
	local prev_drafts = #registered_drafts
	registered["start-worktree"].run(make_cx())
	equal(#closed_panes, prev_closed + 1, "original pane closed before pack to release lease")
	equal(#spawned_terms, prev_terms_4 + 2, "reopens untouched original pane and opens fallback worktree pane")
	equal(spawned_terms[prev_terms_4 + 1].cwd, tmp_root, "reopened original pane uses original cwd")
	equal(spawned_terms[prev_terms_4 + 1].command, "omp --resume '" .. src_file_by_sid[sid2] .. "'", "reopened original pane resumes quoted untouched src jsonl")
	equal(#registered_drafts, prev_drafts + 1, "fallback launches fresh worktree draft")
	assert(
		string.find(registered_drafts[#registered_drafts].prompt, "Previous Agent Session ID: " .. sid2, 1, true) ~= nil,
		"fallback draft carries original Session ID"
	)
	equal(toasts[#toasts].title, "Agent 会话迁移失败", "pack failure emits migration fallback toast")
	fail_pack = false

	-- Case 5: Post-close `unpack` failure restores original session from archive and reopens original pane + fallback worktree
	focused_pane_id = 8103
	command_env.panes:bind_agent_pane(sid3, 8103)
	command_env.panes:set_pane_linked_task(8103, "A3")
	agent_state_by_pane[8103] = "idle"
	fail_unpack_wt = true
	remove_src_on_unpack_fail = true
	prompt_value_to_return = "feat-a3"
	local prev_terms_5 = #spawned_terms
	local prev_drafts_5 = #registered_drafts
	registered["start-worktree"].run(make_cx())
	equal(closed_panes[#closed_panes], 8103, "original pane was closed before unpack attempt")
	-- First spawned terminal restores original pane in tmp_root; second spawns fallback fresh omp in worktree
	equal(#spawned_terms, prev_terms_5 + 2, "reopens original pane and opens fallback worktree pane")
	equal(spawned_terms[prev_terms_5 + 1].cwd, tmp_root, "restored pane uses original cwd")
	equal(spawned_terms[prev_terms_5 + 1].command, "omp --resume '" .. src_dir .. "/restored.jsonl'", "restored pane resumes quoted restored archive")
	equal(command_env.panes.live_panes[sid3], next_pane_id - 1, "restored pane re-bound in live_panes")
	equal(#registered_drafts, prev_drafts_5 + 1, "fallback fresh worktree draft registered after restore")
	equal(toasts[#toasts].title, "Agent 会话迁移失败", "unpack failure toast emitted")
	fail_unpack_wt = false
	remove_src_on_unpack_fail = false

	-- Case 6: `unpack` succeeds but `omp --resume` terminal launch fails -> card updated + error toast points to Open session
	focused_pane_id = 8104
	command_env.panes:bind_agent_pane(sid4, 8104)
	command_env.panes:set_pane_linked_task(8104, "A4")
	agent_state_by_pane[8104] = "idle"
	fail_terminal_resume = true
	prompt_value_to_return = "feat-a4"
	registered["start-worktree"].run(make_cx())
	assert(
		string.find(proj.src_map["a4"].body, "💬 " .. sid4 .. " 🌿 feat-a4 Resume fail chat", 1, true) ~= nil,
		"card keeps updated worktree session link when resume terminal launch fails"
	)
	equal(toasts[#toasts].kind, "error", "resume failure emits error toast")
	equal(toasts[#toasts].title, "Agent 会话已迁移，但打开失败", "resume failure toast title")
	assert(
		string.find(toasts[#toasts].detail or "", "请在看板卡片点击会话条目恢复", 1, true) ~= nil,
		"resume failure toast guides user to click card session item"
	)
	fail_terminal_resume = false

	-- Case 7: Both target unpack (removing src jsonl) and rollback unpack fail -> preserve archive, do not claim restored
	focused_pane_id = 8105
	command_env.panes:bind_agent_pane(sid3, 8105)
	command_env.panes:set_pane_linked_task(8105, "A3")
	agent_state_by_pane[8105] = "idle"
	existing_files[src_file_by_sid[sid3]] = true
	fail_unpack_wt = true
	fail_unpack_restore = true
	remove_src_on_unpack_fail = true
	prompt_value_to_return = "feat-a3-double-fail"
	local prev_removed_7 = #removed_files
	local prev_terms_7 = #spawned_terms
	local prev_drafts_7 = #registered_drafts
	registered["start-worktree"].run(make_cx())
	equal(#removed_files, prev_removed_7, "backup archive MUST NOT be deleted when rollback unpack fails")
	equal(#spawned_terms, prev_terms_7 + 1, "does not reopen missing original pane; only opens fallback worktree pane")
	equal(#registered_drafts, prev_drafts_7 + 1, "fallback fresh worktree draft still registered")
	assert(
		string.find(toasts[#toasts].detail or "", "备份归档保留在 ", 1, true) ~= nil,
		"toast exposes preserved backup archive path"
	)
	assert(
		string.find(toasts[#toasts].detail or "", "已恢复原 Agent 会话", 1, true) == nil,
		"toast does not falsely claim original session was restored"
	)
	fail_unpack_wt = false
	fail_unpack_restore = false
	remove_src_on_unpack_fail = false

	-- Case 8: `omp session pack` retries while closed omp process releases lease, then completes full migration
	focused_pane_id = 8106
	command_env.panes:bind_agent_pane(sid1, 8106)
	command_env.panes:set_pane_linked_task(8106, "A1")
	agent_state_by_pane[8106] = "idle"
	pack_lease_busy_remaining = 2
	queued_retry_timers = {}
	prompt_value_to_return = "feat-a1-retry"
	local prev_terms_8 = #spawned_terms
	registered["start-worktree"].run(make_cx())
	equal(#queued_retry_timers, 1, "first lease-busy pack schedules retry timer")
	equal(#spawned_terms, prev_terms_8, "no terminal spawned before pack succeeds")
	queued_retry_timers[1].fn(make_cx())
	equal(#queued_retry_timers, 2, "second lease-busy pack schedules second retry timer")
	queued_retry_timers[2].fn(make_cx())
	equal(#spawned_terms, prev_terms_8 + 1, "third attempt succeeds and spawns resumed worktree pane")
	equal(spawned_terms[#spawned_terms].cwd, tmp_root .. "/.worktrunk/worktrees/feat-a1-retry", "retried migration opens worktree cwd")
	assert(string.find(spawned_terms[#spawned_terms].command, "omp --resume '", 1, true) == 1, "retried migration resumes quoted unpacked jsonl")
	pack_lease_busy_remaining = 0

	worktree_index.replace_for_main(state.worktree_index, tmp_root, {})
	state.projects_by_pid = prev_projects_by_pid
	command_env.panes.live_panes = prev_live_panes
	command_env.panes.pane_session_ids = prev_pane_session_ids
	command_env.panes.linked_task_by_pane = prev_linked_task_by_pane
	command_env.cached_home = prev_home
	pcall(tern.fs.remove, tmp_root)
end)

test("worktree: build_wt_switch_argv and is_branch_already_exists detection", function()
	local argv = worktree.build_wt_switch_argv("/opt/homebrew/bin/wt", "TASK-42")
	equal(argv[1], "/opt/homebrew/bin/wt", "switch argv[1] is wt_bin")
	equal(argv[2], "switch", "switch argv[2] is switch")
	equal(argv[3], "TASK-42", "switch argv[3] is branch (no --create)")
	equal(argv[4], "--no-cd", "switch argv[4] is --no-cd")
	equal(argv[5], "--format", "switch argv[5] is --format")
	equal(argv[6], "json", "switch argv[6] is json")
	equal(argv[7], "-y", "switch argv[7] is -y")

	equal(
		worktree.is_branch_already_exists({
			status = 2,
			stdout = "",
			stderr = "\27[31m✗\27[0m Branch feat-x already exists\n↳ To switch to the existing branch, run without --create: wt switch feat-x",
			timed_out = false,
		}),
		true,
		"matches standard wt branch-already-exists output"
	)
	equal(
		worktree.is_branch_already_exists({
			status = 2,
			stdout = "",
			stderr = "✗ Branch feat-x already exists",
			timed_out = false,
		}),
		true,
		"matches branch already exists without hint line"
	)
	equal(
		worktree.is_branch_already_exists({
			status = 1,
			stdout = "",
			stderr = "✗ Directory /tmp/repo/.worktrunk/worktrees/feat-x already exists; use --clobber",
			timed_out = false,
		}),
		false,
		"does NOT match stale directory already exists"
	)
	equal(
		worktree.is_branch_already_exists({
			status = 2,
			stdout = "",
			stderr = "✗ Branch feat-x already exists",
			timed_out = true,
		}),
		false,
		"does NOT match timed-out process"
	)
	equal(
		worktree.is_branch_already_exists({
			status = 0,
			stdout = '{"path":"/tmp/wt","branch":"feat-x"}',
			stderr = "",
			timed_out = false,
		}),
		false,
		"does NOT match successful exit"
	)

	-- is_main_worktree: exact match, subdirectory base_cwd, and Git .git/HEAD metadata
	equal(worktree.is_main_worktree("/repo", "/repo", nil), true, "exact repo root match is main worktree")
	equal(worktree.is_main_worktree("/repo", "/repo/packages/app", nil), true, "subdir base_cwd inside wt_path detects main worktree")
	equal(
		worktree.is_main_worktree("/private/repo", "/var/repo/packages/app", function(p)
			return p == "/private/repo/.git/HEAD"
		end),
		true,
		"git .git/HEAD directory check detects main worktree even across symlinked paths"
	)
	equal(
		worktree.is_main_worktree("/repo/.worktrunk/worktrees/feat-1", "/repo/packages/app", function(p)
			return p == "/repo/.git/HEAD"
		end),
		false,
		"linked worktree (no .git/HEAD dir, not ancestor of base_cwd) is NOT main worktree"
	)
end)

test("commands: start-worktree reuses existing worktree, guards main repo & same-dir agent pane", function()
	local prev_projects_by_pid = state.projects_by_pid
	local prev_live_panes = command_env.panes.live_panes
	local prev_pane_session_ids = command_env.panes.pane_session_ids
	local prev_linked_task_by_pane = command_env.panes.linked_task_by_pane
	local prev_home = command_env.cached_home

	local tmp_root = "/tmp/tern-board-wt-reuse-" .. tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999))
	local fake_home = tmp_root .. "/home"
	pcall(tern.fs.mkdir, tmp_root)
	pcall(tern.fs.mkdir, tmp_root .. "/data")
	pcall(tern.fs.mkdir, fake_home)
	command_env.cached_home = fake_home

	local note_path = tmp_root .. "/tasks.md"
	local sid1 = "aaaaaaaa-1111-4111-8111-111111111111"
	local sid2 = "bbbbbbbb-2222-4222-8222-222222222222"
	local note_text = table.concat({
		"- [ ] Reuse board card ➕ 2026-12-18 🆔 R1",
		"    🌿 feat-existing",
		"- [ ] Migrate to existing wt ➕ 2026-12-18 🆔 R2",
		"    💬 " .. sid1 .. " Design chat",
		"- [ ] Already inside wt ➕ 2026-12-18 🆔 R3",
		"    💬 " .. sid2 .. " Coding chat",
	}, "\n") .. "\n"

	local cfg: any = {
		root = tmp_root,
		pid = "wtreuse-12345678",
		name = "wtreuse",
		scan_paths = { tmp_root },
		inbox_path = note_path,
		scan_interval_ms = 300000,
		agent_cwd = tmp_root,
		tag_sessions = {},
		tag_labels = {},
	}
	local proj = state.new_project_state(cfg, tmp_root .. "/data")
	seed_source_note(proj, note_path, note_text)

	state.projects_by_pid = { [cfg.pid] = proj }
	command_env.panes.live_panes = {}
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}

	local src_dir = omp.session_dir_for_cwd(tmp_root, fake_home)
	local src_file_1 = src_dir .. "/2026-12-18T00-00-01-000Z_" .. sid1 .. ".jsonl"
	local existing_wt_r3 = tmp_root .. "/.worktrunk/worktrees/feat-r3"
	worktree_index.upsert(state.worktree_index, {
		path = existing_wt_r3,
		main_root = tmp_root,
		branch = "feat-r3",
	})
	local src_dir_r3 = omp.session_dir_for_cwd(existing_wt_r3, fake_home)
	local src_file_2 = src_dir_r3 .. "/2026-12-18T00-00-02-000Z_" .. sid2 .. ".jsonl"

	local closed_panes: { number } = {}
	local spawned_terms: { any } = {}
	local registered_drafts: { any } = {}
	local toasts: { any } = {}
	local proc_calls: { { string } } = {}
	local wt_states_observed_on_fallback: { string } = {}
	local next_pane_id = 9200
	local focused_pane_id = 9100
	local focused_pane_kind = "board"
	local focused_pane_cwd = tmp_root
	local selected_card_id = "R1"
	proj.last_selected_id_key = "r1"
	local prompt_value_to_return: string? = nil
	local wt_switch_mode = "existing" -- "existing" | "branch_only" | "main_repo" | "hook_fail" | "fallback_fail"

	local fake_draft_mgr: any = {
		snapshot_candidate_dirs = function() return {} end,
		register_draft = function(_self: any, spec: any)
			table.insert(registered_drafts, spec)
		end,
	}

	local registered: { [string]: any } = {}
	local function make_cx(): any
		local cx: any
		cx = {
			toast = function(_self: any, kind: string, title: string, detail: string?)
				table.insert(toasts, { kind = kind, title = title, detail = detail })
			end,
			prompt = function(_self: any, opts: any)
				return {
					next = function(_p: any, fn: (string?, string?, any) -> ())
						fn(prompt_value_to_return or opts.value, nil, cx)
					end,
				}
			end,
			session = {
				focused = function() return focused_pane_id end,
				pane = function(_self: any, pid: number)
					if pid == focused_pane_id then
						if focused_pane_kind == "agent" then
							return { pane = pid, kind = "agent", cwd = focused_pane_cwd, host = "local", program = "omp" }
						end
						return {
							pane = pid,
							kind = "terminal",
							cwd = tmp_root,
							host = "local",
						}
					end
					return nil
				end,
				panes = function()
					return { cx.session:pane(focused_pane_id) }
				end,
				tabs = function() return {} end,
			},
			agents = {
				list = function()
					if focused_pane_kind == "agent" then
						return { { pane = focused_pane_id, state = "idle", cwd = focused_pane_cwd } }
					end
					return {}
				end,
			},
			layout = {
				close = function(_self: any, p: number)
					table.insert(closed_panes, p)
				end,
				focus = function() end,
				color_tab = function() end,
			},
			hosts = {
				terminal = function(_self: any, host: string, opts: any)
					table.insert(spawned_terms, { host = host, cwd = opts.cwd, command = opts.command })
					next_pane_id += 1
					return next_pane_id
				end,
			},
		}
		return cx
	end

	command_env.set_hooks({
		register_or_refresh_project = function() return proj, nil end,
		resolve_active_project = function() return proj end,
		run_project_scan = function() end,
		draft_manager = fake_draft_mgr,
		fs_exists = function(p: string): boolean
			if p:sub(-3) == "/wt" or p:sub(-4) == "/omp" or p == src_file_1 or p == src_file_2 then
				return true
			end
			return tern.fs.exists(p)
		end,
		fs_list = function(dir: string): { string }
			if dir == src_dir then
				return { "2026-12-18T00-00-01-000Z_" .. sid1 .. ".jsonl" }
			elseif dir == src_dir_r3 then
				return { "2026-12-18T00-00-02-000Z_" .. sid2 .. ".jsonl" }
			end
			return {}
		end,
		fs_remove = function() end,
		process_run = function(argv: { string }, _opts: any, cb: (any, any) -> ())
			table.insert(proc_calls, argv)
			if argv[2] == "switch" and argv[3] == "--create" then
				local br = argv[4]
				if wt_switch_mode == "hook_fail" then
					cb({
						status = 1,
						stdout = "",
						stderr = "✗ pre-start hook failed: exit status 1",
						timed_out = false,
					}, make_cx())
					return
				end
				cb({
					status = 2,
					stdout = "",
					stderr = "✗ Branch " .. br .. " already exists\n↳ To switch to the existing branch, run without --create: wt switch " .. br,
					timed_out = false,
				}, make_cx())
				return
			end
			if argv[2] == "switch" and argv[3] ~= "--create" then
				table.insert(wt_states_observed_on_fallback, proj.wt_state)
				local br = argv[3]
				if wt_switch_mode == "fallback_fail" then
					cb({
						status = 1,
						stdout = "",
						stderr = "✗ Path occupied by another worktree",
						timed_out = false,
					}, make_cx())
					return
				end
				if wt_switch_mode == "main_repo" then
					cb({
						status = 0,
						stdout = '{"action":"existing","branch":"' .. br .. '","path":"' .. tmp_root .. '"}',
						stderr = "",
						timed_out = false,
					}, make_cx())
					return
				end
				local wt_path = tmp_root .. "/.worktrunk/worktrees/" .. br
				local action = if wt_switch_mode == "branch_only" then "created" else "existing"
				cb({
					status = 0,
					stdout = '{"action":"' .. action .. '","branch":"' .. br .. '","path":"' .. wt_path .. '"}',
					stderr = "",
					timed_out = false,
				}, make_cx())
				return
			end
			if argv[2] == "session" and argv[3] == "pack" then
				cb({ status = 0, stdout = argv[5] .. "\n", stderr = "", timed_out = false }, make_cx())
				return
			end
			if argv[2] == "session" and argv[3] == "unpack" then
				local target_cwd = argv[6]
				local wt_jsonl = omp.session_dir_for_cwd(target_cwd, fake_home) .. "/2026-12-18T00-00-00-000Z_unpacked.jsonl"
				cb({
					status = 0,
					stdout = "Replaced the local copy of this session.\n" .. wt_jsonl .. "\n",
					stderr = "",
					timed_out = false,
				}, make_cx())
				return
			end
			cb({ status = 0, stdout = "", stderr = "", timed_out = false }, make_cx())
		end,
	})

	commands.register(function(spec: any)
		registered[spec.id] = spec
	end)

	-- Case 1: Board-triggered start-worktree reuses existing worktree silently without duplicating 🌿 branch
	focused_pane_kind = "board"
	selected_card_id = "R1"
	proj.last_selected_id_key = "r1"
	wt_switch_mode = "existing"
	prompt_value_to_return = "feat-existing"
	registered["start-worktree"].run(make_cx())
	equal(#proc_calls, 2, "board reuse falls back from --create to wt switch <branch>")
	equal(proc_calls[1][3], "--create", "first attempt uses --create")
	equal(proc_calls[2][3], "feat-existing", "second attempt omits --create")
	equal(wt_states_observed_on_fallback[1], "Wt_Creating", "Wt_Creating lock held continuously across fallback")
	equal(proj.wt_state, "Wt_Active", "wt_state transitions to Wt_Active on reuse")
	equal(#registered_drafts, 1, "board reuse launches new worktree agent draft")
	equal(registered_drafts[1].worktree_branch, "feat-existing", "draft bound to reused branch")
	local _, br_count = string.gsub(proj.src_map["r1"].body, "🌿 feat%-existing", "")
	equal(br_count, 1, "existing 🌿 branch marker is not duplicated")
	equal(#toasts, 0, "board reuse emits no error toast")

	-- Case 2: Local branch exists without worktree -> fallback wt switch creates worktree and succeeds
	wt_switch_mode = "branch_only"
	prompt_value_to_return = "feat-branch-only"
	local prev_drafts_2 = #registered_drafts
	registered["start-worktree"].run(make_cx())
	equal(proj.wt_state, "Wt_Active", "branch-only fallback reaches Wt_Active")
	equal(#registered_drafts, prev_drafts_2 + 1, "branch-only fallback launches worktree draft")
	equal(registered_drafts[#registered_drafts].worktree_branch, "feat-branch-only", "draft bound to branch-only worktree")

	-- Case 3: Agent Pane triggered start-worktree reuses another existing worktree and migrates session
	focused_pane_id = 9102
	focused_pane_kind = "agent"
	focused_pane_cwd = tmp_root
	command_env.panes:bind_agent_pane(sid1, 9102)
	command_env.panes:set_pane_linked_task(9102, "R2")
	wt_switch_mode = "existing"
	prompt_value_to_return = "feat-r2-existing"
	local prev_closed_3 = #closed_panes
	registered["start-worktree"].run(make_cx())
	equal(#closed_panes, prev_closed_3 + 1, "agent pane closed for migration into reused worktree")
	equal(spawned_terms[#spawned_terms].cwd, tmp_root .. "/.worktrunk/worktrees/feat-r2-existing", "migrated pane opened in reused worktree")
	assert(
		string.find(proj.src_map["r2"].body, "💬 " .. sid1 .. " 🌿 feat-r2-existing Design chat", 1, true) ~= nil,
		"card session link updated inline with reused worktree branch"
	)

	-- Case 4: Agent Pane already inside target worktree -> skip close & migration, ensure 🌿 branch, emit info toast
	focused_pane_id = 9103
	focused_pane_kind = "agent"
	focused_pane_cwd = existing_wt_r3
	command_env.panes:bind_agent_pane(sid2, 9103)
	command_env.panes:set_pane_linked_task(9103, "R3")
	wt_switch_mode = "existing"
	prompt_value_to_return = "feat-r3"
	local prev_closed_4 = #closed_panes
	local prev_terms_4 = #spawned_terms
	local prev_calls_4 = #proc_calls
	registered["start-worktree"].run(make_cx())
	equal(#closed_panes, prev_closed_4, "same-worktree agent pane is NOT closed")
	equal(#spawned_terms, prev_terms_4, "same-worktree agent pane does NOT spawn new terminal")
	equal(#proc_calls, prev_calls_4 + 2, "same-worktree short-circuit runs only wt switch, no pack/unpack")
	equal(proj.wt_state, "Wt_Active", "same-worktree short-circuit sets Wt_Active")
	assert(
		string.find(proj.src_map["r3"].body, "💬 " .. sid2 .. " 🌿 feat-r3 Coding chat", 1, true) ~= nil,
		"same-worktree short-circuit fills missing 🌿 branch inline while preserving title"
	)
	equal(toasts[#toasts].kind, "info", "same-worktree emits info toast")
	equal(toasts[#toasts].title, "已在目标 Worktree 中", "same-worktree toast title")

	-- Case 5: Target resolves to main repository root (e.g. `main`) -> rejected before same-dir check or card mutation
	focused_pane_id = 9104
	focused_pane_kind = "agent"
	focused_pane_cwd = tmp_root
	command_env.panes:bind_agent_pane(sid1, 9104)
	command_env.panes:set_pane_linked_task(9104, "R2")
	wt_switch_mode = "main_repo"
	prompt_value_to_return = "main"
	local prev_closed_5 = #closed_panes
	registered["start-worktree"].run(make_cx())
	equal(proj.wt_state, "Wt_None", "main repo rejection resets wt_state to Wt_None")
	equal(#closed_panes, prev_closed_5, "main repo rejection does not close agent pane")
	equal(string.find(proj.src_map["r2"].body, "🌿 main", 1, true), nil, "main repo rejection does not write 🌿 main")
	equal(toasts[#toasts].kind, "error", "main repo rejection emits error toast")
	equal(toasts[#toasts].title, "不能将主仓库作为 Worktree", "main repo rejection toast title")

	-- Case 5b: Triggered from a subdirectory `agent_cwd` (e.g. monorepo package) -> `wt switch main` returns repo root, still rejected
	local prev_agent_cwd = proj.cfg.agent_cwd
	local sub_pkg = tmp_root .. "/packages/app"
	pcall(tern.fs.mkdir, tmp_root .. "/packages")
	pcall(tern.fs.mkdir, sub_pkg)
	proj.cfg.agent_cwd = sub_pkg
	focused_pane_id = 9100
	focused_pane_kind = "board"
	selected_card_id = "R1"
	proj.last_selected_id_key = "r1"
	wt_switch_mode = "main_repo"
	prompt_value_to_return = "main"
	local prev_drafts_5b = #registered_drafts
	registered["start-worktree"].run(make_cx())
	equal(proj.wt_state, "Wt_None", "subdir trigger main repo rejection resets wt_state to Wt_None")
	equal(#registered_drafts, prev_drafts_5b, "subdir trigger main repo rejection does not launch draft")
	equal(string.find(proj.src_map["r1"].body, "🌿 main", 1, true), nil, "subdir trigger main repo rejection does not write 🌿 main")
	equal(toasts[#toasts].kind, "error", "subdir trigger main repo rejection emits error toast")
	equal(toasts[#toasts].title, "不能将主仓库作为 Worktree", "subdir trigger main repo rejection toast title")
	proj.cfg.agent_cwd = prev_agent_cwd

	-- Case 6: Non-already-exists error (hook failure) does NOT fallback
	focused_pane_id = 9100
	focused_pane_kind = "board"
	selected_card_id = "R1"
	proj.last_selected_id_key = "r1"
	wt_switch_mode = "hook_fail"
	prompt_value_to_return = "feat-hook-err"
	local prev_calls_6 = #proc_calls
	registered["start-worktree"].run(make_cx())
	equal(#proc_calls, prev_calls_6 + 1, "hook failure does not trigger fallback wt switch")
	equal(proj.wt_state, "Wt_None", "hook failure resets wt_state to Wt_None")
	equal(toasts[#toasts].title, "创建 Worktree 失败", "hook failure emits error toast")

	-- Case 7: Fallback `wt switch <branch>` failure resets Wt_None and emits error toast
	wt_switch_mode = "fallback_fail"
	prompt_value_to_return = "feat-fallback-err"
	local prev_calls_7 = #proc_calls
	registered["start-worktree"].run(make_cx())
	equal(#proc_calls, prev_calls_7 + 2, "fallback failure invokes both attempts")
	equal(proj.wt_state, "Wt_None", "fallback failure resets wt_state to Wt_None")
	equal(toasts[#toasts].title, "创建 Worktree 失败", "fallback failure emits error toast")
	assert(
		string.find(toasts[#toasts].detail or "", "Path occupied", 1, true) ~= nil,
		"fallback failure toast surfaces second attempt error"
	)

	worktree_index.replace_for_main(state.worktree_index, tmp_root, {})
	state.projects_by_pid = prev_projects_by_pid
	command_env.panes.live_panes = prev_live_panes
	command_env.panes.pane_session_ids = prev_pane_session_ids
	command_env.panes.linked_task_by_pane = prev_linked_task_by_pane
	command_env.cached_home = prev_home
	pcall(tern.fs.remove, tmp_root)
end)

test("close_card_session_panes closes reload-probed panes tracked only in pane_session_ids", function()
	local sid = "01a282e5-39d1-710e-9801-ac75c126a199"
	command_env.panes:unbind_agent_pane_by_pane(812)
	command_env.panes:set_pane_session_id(812, sid)
	equal(command_env.panes.live_panes[sid], nil, "precondition: live_panes empty after reload")

	local closed_layout: { number } = {}
	local fake_cx = {
		layout = {
			close = function(_s: any, pid: number)
				table.insert(closed_layout, pid)
			end,
		},
	} :: any

	local body = "💬 " .. sid .. " 重载前会话"
	local closed = command_env.close_card_session_panes(fake_cx, body, nil, nil, nil)
	equal(closed[812], true, "close_card_session_panes closed reload-probed pane 812")
	equal(#closed_layout, 1, "layout:close invoked once")
	equal(closed_layout[1], 812, "layout:close received pane 812")
	equal(command_env.panes.pane_session_ids[812], nil, "pane_session_ids untracked after close")
end)

test("SM05 reload recovery: Discovering persists compact baseline to KV and captures delayed .jsonl + title across reloads", function()
	local session_dir = "/tmp/fake-omp-sessions/-Workspace-tern-board"
	local old_iso_1 = "2026-12-19T13-19-55-424Z_11111111-1111-1111-1111-111111111111.jsonl"
	local old_iso_2 = "2026-12-19T13-42-45-856Z_22222222-2222-2222-2222-222222222222.jsonl"
	local old_custom = "legacy_33333333-3333-3333-3333-333333333333.jsonl"
	local files_in_dir = { old_iso_1, old_iso_2, old_custom }
	local file_contents: { [string]: string } = {}
	local persisted_kv: { [string]: any } = {}
	local now_ms = 10000

	local proj_stub = {
		cfg = { pid = "notes-test-reload", root = "/tmp/fake-notes-reload" },
		src_map = {
			a331 = { id = "A331", id_key = "a331", lane = "Doing", body = "", raw_text = "tern-board 排序机制 🆔 A331" },
		},
	}
	state.projects_by_pid[proj_stub.cfg.pid] = proj_stub :: any

	local timers_1: { { ms: number, fn: (any) -> () } } = {}
	local mgr1 = draft.new_manager({
		host = {
			fs_list = function()
				return files_in_dir
			end,
			fs_read = function(p: string)
				return file_contents[p] or ""
			end,
			process_run = nil,
			json_decode = tern.json.decode,
			now_ms = function()
				return now_ms
			end,
			timer = function(ms: number, fn: (any) -> ())
				table.insert(timers_1, { ms = ms, fn = fn })
			end,
			paste_to_pane = function(_p: number, _t: string, cx: any, cb: (boolean, any) -> ())
				cb(true, cx)
			end,
			is_pane_ready = function()
				return true, true
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
		serialize_card_project = function(p: any)
			return p.cfg.pid, p.cfg.root
		end,
		on_persisted_drafts_changed = function(recs)
			persisted_kv[const.KV_PENDING_DRAFTS] = recs
		end,
	})

	local frozen = mgr1:snapshot_candidate_dirs({ session_dir })
	mgr1:register_draft({
		pane = 2538325672863,
		card = { proj = proj_stub, id_key = "a331", task_id = "A331" },
		agent_cwd = "/Users/test/Workspace/tern-board",
		candidate_dirs = { session_dir },
		prompt = "tern-board 排序机制",
		before_by_dir = frozen,
	}, nil)
	mgr1:on_agent_state({ pane = 2538325672863, old = "idle", new = "working" }, nil)

	local saved_map = persisted_kv[const.KV_PENDING_DRAFTS]
	assert(type(saved_map) == "table", "pending_drafts persisted to KV on Discovering")
	local saved_rec = saved_map["2538325672863"]
	assert(saved_rec ~= nil, "record keyed by formatted integer pane id")
	equal(saved_rec.state, "Discovering", "persisted state is Discovering")
	equal(saved_rec.prompt, "", "prompt stripped once past Spawning")
	equal(saved_rec.before_max_iso_by_dir[session_dir], old_iso_2, "only max ISO baseline filename persisted")
	assert(
		saved_rec.before_extra_by_dir ~= nil and saved_rec.before_extra_by_dir[session_dir][1] == old_custom,
		"non-ISO legacy filename preserved in before_extra_by_dir"
	)

	-- Reload #1 happens before .jsonl is created on disk (exact A331 timeline)
	local timers_2: { { ms: number, fn: (any) -> () } } = {}
	local linked_events: { { sid: string, title: string? } } = {}
	local titled_events: { { sid: string, title: string } } = {}
	local mgr2 = draft.new_manager({
		host = {
			fs_list = function()
				return files_in_dir
			end,
			fs_read = function(p: string)
				return file_contents[p] or ""
			end,
			process_run = nil,
			json_decode = tern.json.decode,
			now_ms = function()
				return now_ms + 6000
			end,
			timer = function(ms: number, fn: (any) -> ())
				table.insert(timers_2, { ms = ms, fn = fn })
			end,
			paste_to_pane = function(_p: number, _t: string, cx: any, cb: (boolean, any) -> ())
				cb(true, cx)
			end,
			is_pane_ready = function()
				return true, true
			end,
		},
		on_agent_session_linked = function(_card, sid, title)
			table.insert(linked_events, { sid = sid, title = title })
		end,
		on_title_updated = function(_card, sid, title)
			table.insert(titled_events, { sid = sid, title = title })
		end,
		serialize_card_project = function(p: any)
			return p.cfg.pid, p.cfg.root
		end,
		on_persisted_drafts_changed = function(recs)
			persisted_kv[const.KV_PENDING_DRAFTS] = recs
		end,
	})

	local fake_cx = {
		session = {
			panes = function()
				return { { pane = 2538325672863, kind = "agent", cwd = "/Users/test/Workspace/tern-board" } }
			end,
		},
		agents = {
			list = function()
				return { { pane = 2538325672863, state = "working" } }
			end,
		},
	} :: any

	orchestrator.reconcile_pending_drafts(fake_cx, {
		kv_get = function(k)
			return persisted_kv[k]
		end,
		kv_set = function(k, v)
			persisted_kv[k] = v
		end,
		draft_manager = mgr2 :: any,
	})

	equal(#linked_events, 0, "no premature link before .jsonl hits disk")
	assert(#timers_2 > 0, "Discovering poll timer resumed after reload")

	-- 11s later omp flushes its .jsonl to disk (initially untitled)
	local new_fname = "2026-12-19T14-02-44-949Z_01a28e9c-b755-7219-b9a2-b5ee168d90a4.jsonl"
	local new_fpath = session_dir .. "/" .. new_fname
	table.insert(files_in_dir, new_fname)
	file_contents[new_fpath] = '{"type":"title","v":1,"title":""}\n{"type":"session","id":"01a28e9c-b755-7219-b9a2-b5ee168d90a4"}\n'

	timers_2[#timers_2].fn(fake_cx)
	equal(#linked_events, 1, "delayed .jsonl captured after reload")
	equal(linked_events[1].sid, "01a28e9c-b755-7219-b9a2-b5ee168d90a4", "captured exact A331 session id")
	equal(linked_events[1].title, nil, "initially untitled")
	equal(persisted_kv[const.KV_PENDING_DRAFTS]["2538325672863"].state, "Linked_Untitled", "persisted Linked_Untitled for title healing")

	-- Reload #2 happens while waiting for title; title is now written to line 1
	file_contents[new_fpath] = '{"type":"title","v":1,"title":"对比泳道与分组排序逻辑"}\n{"type":"session","id":"01a28e9c-b755-7219-b9a2-b5ee168d90a4"}\n'
	local mgr3 = draft.new_manager({
		host = {
			fs_list = function()
				return files_in_dir
			end,
			fs_read = function(p: string)
				return file_contents[p] or ""
			end,
			process_run = nil,
			json_decode = tern.json.decode,
			now_ms = function()
				return now_ms + 30000
			end,
			timer = function() end,
			paste_to_pane = function(_p: number, _t: string, cx: any, cb: (boolean, any) -> ())
				cb(true, cx)
			end,
			is_pane_ready = function()
				return true, true
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function(_card, sid, title)
			table.insert(titled_events, { sid = sid, title = title })
		end,
		serialize_card_project = function(p: any)
			return p.cfg.pid, p.cfg.root
		end,
		on_persisted_drafts_changed = function(recs)
			persisted_kv[const.KV_PENDING_DRAFTS] = recs
		end,
	})

	orchestrator.reconcile_pending_drafts(fake_cx, {
		kv_get = function(k)
			return persisted_kv[k]
		end,
		kv_set = function(k, v)
			persisted_kv[k] = v
		end,
		draft_manager = mgr3 :: any,
	})
	equal(#titled_events, 1, "title healed immediately on reload #2")
	equal(titled_events[1].title, "对比泳道与分组排序逻辑", "healed exact title from .jsonl line 1")
	equal(persisted_kv[const.KV_PENDING_DRAFTS], nil, "KV cleaned up once Linked_Titled completes")

	state.projects_by_pid[proj_stub.cfg.pid] = nil
end)

test("SM05 reload recovery: idle pane after finished turn skips already-linked sibling sessions and dead panes abort with zero side effects", function()
	local session_dir = "/tmp/fake-omp-sessions/-Workspace-concurrent"
	local sibling_sid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
	local target_sid = "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb"
	local files_in_dir = {
		"2026-12-19T14-00-00-000Z_00000000-0000-0000-0000-000000000000.jsonl",
		"2026-12-19T14-05-00-000Z_" .. sibling_sid .. ".jsonl",
		"2026-12-19T14-04-00-000Z_" .. target_sid .. ".jsonl",
	}
	local file_contents: { [string]: string } = {
		[session_dir .. "/2026-12-19T14-05-00-000Z_" .. sibling_sid .. ".jsonl"] = '{"type":"title","v":1,"title":"Sibling Task"}\n',
		[session_dir .. "/2026-12-19T14-04-00-000Z_" .. target_sid .. ".jsonl"] = '{"type":"title","v":1,"title":"Target Task"}\n',
	}

	local proj_stub = {
		cfg = { pid = "notes-concurrent-test", root = "/tmp/fake-notes-concurrent" },
		src_map = {
			a1 = { id = "A1", id_key = "a1", lane = "Doing", body = "💬 " .. sibling_sid .. " Sibling Task", raw_text = "Sibling 🆔 A1" },
			a2 = { id = "A2", id_key = "a2", lane = "Doing", body = "", raw_text = "Target 🆔 A2" },
			a3 = { id = "A3", id_key = "a3", lane = "Doing", body = "", raw_text = "Closed pane 🆔 A3" },
		},
	}
	state.projects_by_pid[proj_stub.cfg.pid] = proj_stub :: any

	local persisted_kv: { [string]: any } = {
		[const.KV_PENDING_DRAFTS] = {
			["501"] = {
				pane = 501,
				state = "Discovering",
				project_pid = proj_stub.cfg.pid,
				project_root = proj_stub.cfg.root,
				id_key = "a2",
				task_id = "A2",
				agent_cwd = "/Users/test/Workspace/concurrent",
				candidate_dirs = { session_dir },
				before_max_iso_by_dir = {
					[session_dir] = "2026-12-19T14-00-00-000Z_00000000-0000-0000-0000-000000000000.jsonl",
				},
				prompt = "",
				created_at_ms = 1000,
			},
			["502"] = {
				pane = 502,
				state = "Discovering",
				project_pid = proj_stub.cfg.pid,
				project_root = proj_stub.cfg.root,
				id_key = "a3",
				task_id = "A3",
				agent_cwd = "/Users/test/Workspace/concurrent",
				candidate_dirs = { session_dir },
				before_max_iso_by_dir = {
					[session_dir] = "2026-12-19T14-00-00-000Z_00000000-0000-0000-0000-000000000000.jsonl",
				},
				prompt = "",
				created_at_ms = 1000,
			},
		},
	}

	local linked: { { task_id: string, sid: string, title: string? } } = {}
	local timeouts = 0
	local timers_scheduled = 0
	local mgr = draft.new_manager({
		host = {
			fs_list = function()
				return files_in_dir
			end,
			fs_read = function(p: string)
				return file_contents[p] or ""
			end,
			process_run = nil,
			json_decode = tern.json.decode,
			now_ms = function()
				return 5000
			end,
			timer = function()
				timers_scheduled += 1
			end,
			paste_to_pane = function(_p: number, _t: string, cx: any, cb: (boolean, any) -> ())
				cb(true, cx)
			end,
			is_pane_ready = function()
				return true, true
			end,
		},
		on_agent_session_linked = function(card, sid, title)
			table.insert(linked, { task_id = card.task_id, sid = sid, title = title })
		end,
		on_title_updated = function() end,
		on_poll_timeout = function()
			timeouts += 1
		end,
		serialize_card_project = function(p: any)
			return p.cfg.pid, p.cfg.root
		end,
		on_persisted_drafts_changed = function(recs)
			persisted_kv[const.KV_PENDING_DRAFTS] = recs
		end,
	})

	-- Pane 501 finished turn and returned to idle; pane 502 was closed during reload
	local fake_cx = {
		session = {
			panes = function()
				return { { pane = 501, kind = "agent", cwd = "/Users/test/Workspace/concurrent" } }
			end,
		},
		agents = {
			list = function()
				return { { pane = 501, state = "idle" } }
			end,
		},
	} :: any

	orchestrator.reconcile_pending_drafts(fake_cx, {
		kv_get = function(k)
			return persisted_kv[k]
		end,
		kv_set = function(k, v)
			persisted_kv[k] = v
		end,
		draft_manager = mgr :: any,
	})

	equal(#linked, 1, "only live Discovering pane 501 linked")
	equal(linked[1].task_id, "A2", "linked to A2")
	equal(linked[1].sid, target_sid, "skipped sibling_sid already linked to A1 even though newer")
	equal(linked[1].title, "Target Task", "captured title immediately")
	equal(timers_scheduled, 0, "no orphan timer scheduled for dead pane 502 or completed pane 501")
	equal(timeouts, 0, "zero timeout side effects on dead pane")
	equal(persisted_kv[const.KV_PENDING_DRAFTS], nil, "KV completely cleared after recovery")

	state.projects_by_pid[proj_stub.cfg.pid] = nil
end)

test("agent_probe forwards omp_session_file to Discovering draft (never Composing_Ready) and invalidates linked_cache", function()
	local tmp_root = "/tmp/tern-board-inspect-draft-" .. tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999))
	local session_dir = tmp_root .. "/sessions"
	local notes_dir = tmp_root .. "/notes"
	local note_path = notes_dir .. "/tasks.md"
	tern.fs.mkdir(tmp_root)
	tern.fs.mkdir(tmp_root .. "/.tern")
	tern.fs.mkdir(session_dir)
	tern.fs.mkdir(notes_dir)
	tern.fs.write(
		tmp_root .. "/.tern/mdboard.json",
		tern.json.encode({
			agent = { cwd = tmp_root },
			sync = { scan_paths = { notes_dir }, inbox_path = note_path },
		}, true)
	)

	local cfg = config.load_config(tmp_root, "/tmp", tern.fs.read, tern.json.decode)
	assert(cfg ~= nil, "config loaded")
	local proj = state.new_project_state(cfg :: any)
	seed_source_note(proj, note_path, "- [/] Task A331 🆔 A331\n")
	state.register_project(proj)

	local sid = "01a28e9c-b755-7219-b9a2-b5ee168d90a4"
	local session_file = session_dir .. "/2026-12-19T14-02-44-949Z_" .. sid .. ".jsonl"
	tern.fs.write(session_file, '{"type":"title","v":1,"title":"Inspect Captured"}\n{"type":"session","id":"' .. sid .. '"}\n')

	local mgr = draft.new_manager({
		host = {
			fs_list = tern.fs.list,
			fs_read = tern.fs.read,
			process_run = nil,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function() end,
			paste_to_pane = function(_p: number, _t: string, cx: any, cb: (boolean, any) -> ())
				cb(true, cx)
			end,
			is_pane_ready = function()
				return true, true
			end,
		},
		on_agent_session_linked = function(card, linked_sid, title, pane_id, link_cx)
			command_env.panes:bind_agent_pane(linked_sid, pane_id)
			command_env.panes:set_pane_linked_task(pane_id, card.task_id)
			source_sync.mutate_card(card.proj, card.id_key, {
				session_link_upsert = { session_id = linked_sid, title = title },
			}, link_cx)
		end,
		on_title_updated = function() end,
	})

	local prev_hooks = command_env.get_hooks()
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = mgr,
	})

	local pane_id = 9101
	command_env.panes.omp_agent_panes[pane_id] = true
	mgr:register_draft({
		pane = pane_id,
		card = { proj = proj, id_key = "a331", task_id = "A331" },
		agent_cwd = tmp_root,
		candidate_dirs = { session_dir },
		prompt = "",
		before_by_dir = { [session_dir] = {} },
		defer_paste = true,
	}, nil)

	local fake_cx = {
		session = {
			panes = function()
				return {
					{ pane = pane_id, kind = "agent", cwd = tmp_root, title = "omp" },
				}
			end,
			tabs = function()
				return {}
			end,
		},
	} :: any

	-- While still Composing_Ready, inspect MUST NOT prematurely bind pre-created session_file (SM05 zero side effects)
	agent_probe.apply_inspect_panes_snapshot(
		fake_cx,
		{ { pane = pane_id, omp_session_file = session_file } },
		tern.fs.exists,
		pane_id
	)
	equal(command_env.panes.linked_task_by_pane[pane_id], nil, "Composing_Ready does not prematurely bind on inspect")
	equal(tern.fs.read(note_path):find(sid, 1, true), nil, "source note untouched while Composing_Ready")

	-- Once agent enters working (Discovering), inspect binds immediately and updates linked_task_by_pane in the same pass
	mgr:on_agent_state({ pane = pane_id, old = "idle", new = "working" }, fake_cx)
	agent_probe.apply_inspect_panes_snapshot(
		fake_cx,
		{ { pane = pane_id, omp_session_file = session_file } },
		tern.fs.exists,
		pane_id
	)
	equal(command_env.panes.linked_task_by_pane[pane_id], "A331", "Discovering pane immediately bound via inspect snapshot")
	assert(tern.fs.read(note_path):find("💬 " .. sid .. " Inspect Captured", 1, true) ~= nil, "source note updated with session link and title")

	command_env.panes:unbind_agent_pane_by_pane(pane_id)
	command_env.panes:clear_omp_agent_pane(pane_id)
	state.projects_by_pid[proj.cfg.pid] = nil
	state.projects_by_root[proj.cfg.root] = nil
	if prev_hooks then
		command_env.set_hooks(prev_hooks)
	end
	pcall(tern.fs.remove, tmp_root)
end)

test("SM05 60s untitled fallback timer awaits async title probe completion before expiring entry", function()
	local sdir = "/tmp/fake-omp-async-fb"
	local sid = "77777777-8888-9999-aaaa-bbbbbbbbbbbb"
	local fname = "2026-12-20T12-00-00Z_" .. sid .. ".jsonl"
	local dir_files = {}
	local pending_cbs: { (title: string?, cb_cx: any) -> () } = {}
	local timers: { { ms: number, fn: (any) -> () } } = {}
	local title_updates: { string } = {}
	local last_persisted: { [string]: any }? = nil

	local async_sessions = {
		snapshot_session_files = omp.snapshot_session_files,
		find_new_session_file = omp.find_new_session_file,
		read_session_header = omp.read_session_header,
		read_first_line_title = function(_path: string, _pr: any, _fr: any, _jd: any, on_done: (string?, any) -> ())
			table.insert(pending_cbs, on_done)
		end,
	}

	local mgr = draft.new_manager({
		agent_sessions = async_sessions :: any,
		host = {
			fs_list = function(_d: string): { string }
				return dir_files
			end,
			fs_read = function(_p: string): string
				return '{"type":"session","id":"' .. sid .. '"}\n'
			end,
			process_run = function(_argv: { string }, _opts: any, _cb: (any, any) -> ()) end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function(ms: number, fn: (any) -> ())
				table.insert(timers, { ms = ms, fn = fn })
			end,
			paste_to_pane = function(_pane, _txt, _cx, cb)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, nil
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function(_card, _sid, title)
			table.insert(title_updates, title)
		end,
		serialize_card_project = function()
			return "pid-fb", "/tmp/fb"
		end,
		on_persisted_drafts_changed = function(recs)
			last_persisted = recs
		end,
	})

	mgr:register_draft({
		pane = 601,
		card = { proj = {}, id_key = "a601", task_id = "A601" },
		agent_cwd = "/tmp/fb",
		candidate_dirs = { sdir },
		prompt = "Do work",
	}, nil)

	dir_files = { fname }
	mgr:on_agent_state({ pane = 601, new = "working" }, nil)
	timers[#timers].fn(nil) -- Discovering -> Linked_Untitled (arms 60000ms fallback timer)

	local fb_timer = timers[#timers]
	equal(fb_timer.ms, 60000, "60s fallback timer armed for Linked_Untitled")
	fb_timer.fn(nil) -- triggers async title probe; MUST NOT drop entry before callback returns
	equal(#pending_cbs, 1, "60s fallback spawned async title probe")
	assert(
		last_persisted ~= nil and last_persisted["601"] ~= nil,
		"entry remains persisted while async 60s fallback probe is in flight"
	)

	-- Async callback returns healed title -> must commit title update and clean KV
	pending_cbs[1]("Recovered At 60s", nil)
	equal(#title_updates, 1, "async 60s fallback delivered healed title")
	equal(title_updates[1], "Recovered At 60s", "healed title matches async callback")
	equal(last_persisted, nil, "KV cleared after async title heal")

	-- Case 2: Async 60s fallback returns untitled -> must clean entry and KV after callback completes
	dir_files = {}
	mgr:register_draft({
		pane = 602,
		card = { proj = {}, id_key = "a602", task_id = "A602" },
		agent_cwd = "/tmp/fb",
		candidate_dirs = { sdir },
		prompt = "Do work 2",
	}, nil)
	local fname2 = "2026-12-20T12-01-00Z_88888888-8888-9999-aaaa-bbbbbbbbbbbb.jsonl"
	dir_files = { fname2 }
	mgr:on_agent_state({ pane = 602, new = "working" }, nil)
	timers[#timers].fn(nil)
	timers[#timers].fn(nil) -- fire 60s fallback
	equal(#pending_cbs, 2, "second pane 60s fallback spawned async probe")
	assert(
		last_persisted ~= nil and last_persisted["602"] ~= nil,
		"second entry stays persisted until async probe completes"
	)
	pending_cbs[2](nil, nil)
	equal(last_persisted, nil, "KV cleared after async 60s miss")
	mgr:on_title({ pane = 602, title = "Late Title After Expiry" }, nil)
	equal(#pending_cbs, 2, "expired entry no longer triggers probes on subsequent title events")
end)

test("Persisted KV TTL guards reject large negative clock jumps (cross-restart stale monotonic timestamps)", function()
	local mgr = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function()
				return ""
			end,
			process_run = nil,
			json_decode = tern.json.decode,
			now_ms = function()
				return 5000 -- simulates restarted process with small clock
			end,
			timer = function() end,
			paste_to_pane = function(_p, _t, cx, cb)
				cb(true, cx)
			end,
			is_pane_ready = function()
				return true, nil
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	local restored = mgr:restore_draft({
		pane = 701,
		state = "Discovering",
		project_pid = "p1",
		project_root = "/tmp/p1",
		id_key = "a701",
		task_id = "A701",
		agent_cwd = "/tmp/p1",
		candidate_dirs = { "/tmp/s" },
		before_max_iso_by_dir = {},
		created_at_ms = 5000000, -- stale clock from previous long-running process
	}, {}, { pane_alive = true, agent_state = "working" }, nil)
	equal(restored, false, "restore_draft rejects record with large negative clock delta")

	-- Same guard for reconcile_pending_wt_merges: large negative delta must not re-arm full 60s wait
	local tmp_root = "/tmp/tern-board-wt-clock-" .. tostring(os.time())
	pcall(tern.fs.remove, tmp_root)
	tern.fs.mkdir(tmp_root)
	local cfg: config.BoardConfig = {
		root = tmp_root,
		pid = "wt-clock-test",
		name = "wt-clock",
		scan_paths = {},
		scan_interval_ms = 60000,
		inbox_path = nil,
		default_tag_key = "tern-board",
		default_tag_label = "#tern-board",
		exclude_tag_keys = {},
		agent_cwd = tmp_root,
		tag_sessions = {},
		tag_labels = {},
	}
	local proj = state.new_project_state(cfg, tmp_root .. "/data")
	state.register_project(proj)

	local kv_store: { [string]: any } = {}
	local kv_get = function(k: string): any
		return kv_store[k]
	end
	local kv_set = function(k: string, v: any)
		kv_store[k] = v
	end
	worktree.save_pending_merge({
		pid = 43210,
		project_pid = proj.cfg.pid,
		project_root = tmp_root,
		id_key = "a702",
		task_id = "A702",
		branches = { "feat-x" },
		idx = 1,
		repo_cwd = tmp_root,
		visible_lane = "Doing",
		card_tags = {},
		started_ms = 5000000,
	}, kv_get, kv_set)

	local armed_timers = 0
	orchestrator.reconcile_pending_wt_merges(nil, {
		kv_get = kv_get,
		kv_set = kv_set,
		now_ms = function()
			return 5000
		end,
		timer = function()
			armed_timers += 1
		end,
		fs_exists = function()
			return false
		end,
		process_run = function(_argv, _opts, cb)
			cb({ status = 0, stdout = "wt merge --branch feat-x\n", stderr = "", timed_out = false }, nil)
		end,
	})
	equal(armed_timers, 0, "stale negative-delta pending merge is not kept alive for another 60s")
	equal(proj.wt_state, "Wt_Conflict", "stale negative-delta pending merge settles cleanly to Wt_Conflict")

	state.projects_by_pid[proj.cfg.pid] = nil
	state.projects_by_root[proj.cfg.root] = nil
	pcall(tern.fs.remove, tmp_root)
end)

test("Git native worktree metadata resolves arbitrary sibling slash branches (feat/login) across git_worktree, omp lookup, and pane closing", function()
	local tmp_root = "/tmp/tern-board-wt-slash-" .. tostring(os.time())
	local sibling_wt = tmp_root .. ".feat-login"
	pcall(tern.fs.remove, tmp_root)
	pcall(tern.fs.remove, sibling_wt)
	seed_git_worktree(tmp_root, sibling_wt, "feat-login", "feat/login")

	local resolved_dir, exists = git_worktree.resolve_dir_for_branch(
		tmp_root,
		"feat/login",
		tern.fs.list,
		tern.fs.read,
		tern.fs.exists
	)
	equal(exists, true, "git_worktree.resolve_dir_for_branch finds sibling dir for feat/login")
	equal(resolved_dir, path_util.normalize(sibling_wt), "resolved path points to sibling worktree dir")

	local active_wts = git_worktree.list_repo_worktrees(tmp_root, tern.fs.list, tern.fs.read, tern.fs.exists)
	equal(#active_wts, 1, "list_repo_worktrees finds 1 active worktree")
	equal(active_wts[1].branch, "feat/login", "real slash branch preserved from .git/worktrees/*/HEAD")
	worktree_index.replace_for_main(state.worktree_index, tmp_root, active_wts)

	local fake_home = tmp_root .. "/home"
	local sid = "99999999-aaaa-bbbb-cccc-dddddddddddd"
	local expected_sdir = omp.candidate_session_dirs_for_cwd(sibling_wt, fake_home)[1]
	local found_path, found_cwd, found_branch = omp.resolve_jsonl_path(
		tmp_root,
		fake_home,
		sid,
		"feat/login",
		function(dir: string): { string }
			if dir == expected_sdir then
				return { "2026-12-20T12-00-00Z_" .. sid .. ".jsonl" }
			end
			error("no such dir")
		end,
		active_wts
	)
	equal(found_path, expected_sdir .. "/2026-12-20T12-00-00Z_" .. sid .. ".jsonl", "omp.resolve_jsonl_path finds session under sibling worktree dir")
	equal(found_cwd, path_util.normalize(sibling_wt), "omp.resolve_jsonl_path returns sibling worktree cwd")
	equal(found_branch, "feat/login", "omp.resolve_jsonl_path preserves real branch feat/login")

	local closed_panes: { number } = {}
	local fake_cx = {
		session = {
			panes = function()
				return {
					{ pane = 8101, cwd = sibling_wt .. "/src", kind = "terminal" },
				}
			end,
		},
		layout = {
			close = function(_self: any, p: number)
				table.insert(closed_panes, p)
			end,
		},
	} :: any
	local closed = command_env.close_card_session_panes(fake_cx, "", "feat/login", tmp_root)
	equal(closed[8101], true, "close_card_session_panes closes pane inside sibling feat/login worktree via worktree_index")
	equal(#closed_panes, 1, "layout:close invoked for sibling worktree pane")

	worktree_index.remove_path(state.worktree_index, sibling_wt)
	pcall(tern.fs.remove, tmp_root)
	pcall(tern.fs.remove, sibling_wt)
end)

test("Open session defers terminal spawn across Tern Session switch and aborts on session drift", function()
	local tmp_root = "/tmp/tern-board-open-sess-defer-" .. tostring(os.time())
	local target_cwd = tmp_root .. "/target-repo"
	pcall(tern.fs.remove, tmp_root)
	tern.fs.mkdir(target_cwd)
	local sid = "12121212-3434-5656-7878-909090909090"
	local note_path = tmp_root .. "/tasks.md"
	local note_text = table.concat({
		"- [/] Open me #work #tern-board ➕ 2026-12-20 🆔 A820",
		"    💬 " .. sid .. " Existing Title",
	}, "\n") .. "\n"

	local cfg: config.BoardConfig = {
		root = tmp_root,
		pid = "defer-open-test",
		name = "defer-open",
		scan_paths = { tmp_root },
		scan_interval_ms = 60000,
		inbox_path = note_path,
		default_tag_key = "tern-board",
		default_tag_label = "#tern-board",
		exclude_tag_keys = {},
		agent_cwd = tmp_root,
		tag_sessions = {
			work = { session = "work-sess", cwd = target_cwd },
		},
		tag_labels = { work = "#work" },
	}
	local proj = state.new_project_state(cfg, tmp_root .. "/data")
	seed_source_note(proj, note_path, note_text)
	state.register_project(proj)

	local timers: { (any?) -> () } = {}
	local switches: { any } = {}
	local spawns: { any } = {}
	local toasts: { { level: string, title: string } } = {}
	local current_sess_name = "other-sess"

	local fake_cx = {
		session = {
			panes = function()
				return {}
			end,
			pane = function()
				return nil
			end,
			tabs = function()
				return {}
			end,
		},
		sessions = {
			current = function()
				return { id = 1, name = current_sess_name, host = 1, current = true }
			end,
			list = function()
				return {
					{ id = 1, name = "other-sess", host = 1, current = (current_sess_name == "other-sess") },
					{ id = 2, name = "work-sess", host = 1, current = (current_sess_name == "work-sess") },
				}
			end,
			switch = function(_self: any, target: any)
				table.insert(switches, target)
			end,
		},
		hosts = {
			list = function()
				return { { id = 1, kind = "local" } }
			end,
			terminal = function(_self: any, _h: string, opts: any)
				table.insert(spawns, opts)
				return 9301
			end,
		},
		toast = function(_self: any, level: string, title: string)
			table.insert(toasts, { level = level, title = title })
		end,
	} :: any

	local prev_hooks = command_env.get_hooks()
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = {} :: any,
		timer = function(_ms: number, fn: (any?) -> ())
			table.insert(timers, fn)
		end,
		fs_list = function()
			return {}
		end,
	})

	run_open_session_for_task(fake_cx, proj, "a820")
	equal(#switches, 1, "Open session switches to work-sess")
	equal(#spawns, 0, "Open session defers hosts:terminal across 1ms timer after switch")
	equal(#timers, 1, "1ms verification timer scheduled")

	-- Simulate session drift before timer fires -> must abort without spawning terminal
	timers[1](fake_cx)
	equal(#spawns, 0, "drift aborts terminal spawn")
	equal(toasts[#toasts].level, "error", "drift shows error toast")

	-- Now simulate successful switch to work-sess -> timer proceeds to spawn
	run_open_session_for_task(fake_cx, proj, "a820")
	current_sess_name = "work-sess"
	timers[#timers](fake_cx)
	equal(#spawns, 1, "spawn proceeds once target session is active")

	command_env.panes:unbind_agent_pane_by_pane(9301)
	state.projects_by_pid[proj.cfg.pid] = nil
	state.projects_by_root[proj.cfg.root] = nil
	if prev_hooks then
		command_env.set_hooks(prev_hooks)
	end
	pcall(tern.fs.remove, tmp_root)
end)

test("open-session startup grace preserves pre-bound task, syncs blue tab & buttons immediately on agent_state, and retries probe after short throttle", function()
	local root = "/tmp/tern-board-open-session-grace-" .. tostring(os.time())
	pcall(tern.fs.remove, root)
	tern.fs.mkdir(root)
	local repo = root .. "/Demo"
	local notes_dir = repo .. "/notes"
	local note_path = notes_dir .. "/tasks.md"
	tern.fs.mkdir(repo)
	tern.fs.mkdir(repo .. "/.tern")
	tern.fs.mkdir(notes_dir)
	tern.fs.mkdir(root .. "/data")
	tern.fs.write(
		repo .. "/.tern/mdboard.json",
		tern.json.encode({ sync = { scan_paths = { notes_dir }, inbox_path = note_path } }, true)
	)

	local sid = "01a2960a-8aea-7180-b94f-4401f11e84ee"
	local sess_file = root .. "/2026-12-21T00-40-03-050Z_" .. sid .. ".jsonl"
	tern.fs.write(sess_file, '{"type":"title","v":1,"title":"生成每日构建日报"}\n')

	local note_md = table.concat({
		"- [/] 生成每日构建日报 ⚡ 🆔 S20261221",
		"    💬 " .. sid .. " 生成每日构建日报",
	}, "\n") .. "\n"

	local prev_hooks = command_env.get_hooks()
	local prev_by_pid = state.projects_by_pid
	local prev_by_root = state.projects_by_root
	local prev_omp = command_env.panes.omp_agent_panes
	local prev_live = command_env.panes.live_panes
	local prev_sids = command_env.panes.pane_session_ids
	local prev_linked = command_env.panes.linked_task_by_pane
	local prev_managed = command_env.panes.managed_tab_colors
	local prev_pending = command_env.panes.pending_bind_until_ms

	state.projects_by_pid = {}
	state.projects_by_root = {}
	command_env.panes.omp_agent_panes = {}
	command_env.panes.live_panes = {}
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}
	command_env.panes.managed_tab_colors = {}
	command_env.panes.pending_bind_until_ms = {}

	local cfg = config.load_config(repo, command_env.cached_home, tern.fs.read, tern.json.decode)
	assert(cfg ~= nil, "config loaded")
	local proj = state.new_project_state(cfg :: any, root .. "/data")
	seed_source_note(proj, note_path, note_md)
	state.register_project(proj)

	local now = 1000
	local inspect_calls = 0
	local inspect_session_file: string? = nil

	local pane_9601 = { pane = 9601, tab = 61, kind = "terminal", cwd = repo, program = "/bin/zsh" }
	local pane_9602 = { pane = 9602, tab = 62, kind = "agent", cwd = repo, program = "/bin/zsh" }
	local tabs_list = {
		{ id = 61, pane = 9601, color = nil :: string? },
		{ id = 62, pane = 9602, color = nil :: string? },
	}
	local panes_list = { pane_9601, pane_9602 }
	local focused_id = 9601

	local fake_cx: any = {
		agents = {
			list = function()
				-- 模拟 Tern 刚识别出 agent 窗格但 command 仍是 /bin/zsh 包装壳的场景
				return {
					{ pane = 9601, command = "/bin/zsh", cwd = repo, state = "idle" },
					{ pane = 9602, command = "omp", cwd = repo, state = "idle" },
				}
			end,
		},
		session = {
			focused = function()
				return focused_id
			end,
			tabs = function()
				return tabs_list
			end,
			panes = function()
				return panes_list
			end,
			pane = function(_self: any, pid: number)
				for _, p in ipairs(panes_list) do
					if p.pane == pid then
						return p
					end
				end
				return nil
			end,
			surface = function()
				-- 模拟包装壳期间 surface 尚未切换到 omp.session 而返回其他 role 的场景
				return { surface = { role = "shell" } }
			end,
		},
		layout = {
			color_tab = function(_self: any, tab_id: number, color: string?)
				for _, t in ipairs(tabs_list) do
					if t.id == tab_id then
						t.color = color
						break
					end
				end
			end,
		},
		toast = function() end,
	}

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
			on_agent_state = function() end,
			on_title = function() end,
		} :: any,
		now_ms = function()
			return now
		end,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[2] == "inspect" then
				inspect_calls += 1
				cb({
					status = 0,
					stdout = tern.json.encode({
						panes = {
							{ pane = 9601, omp_session_file = inspect_session_file },
							{ pane = 9602, omp_session_file = nil },
						},
					}),
					stderr = "",
					timed_out = false,
				}, fake_cx)
			end
		end,
	})

	-- 1. 点击「打开会话」刚拉起终端：kind 仍为 terminal，预绑定写入但尚未上色
	command_env.bind_agent_pane_and_sync(fake_cx, sid, 9601, "S20261221")
	equal(command_env.panes.omp_agent_panes[9601], true, "bind_agent_pane_and_sync pre-marks omp_agent_panes")
	equal(command_env.panes.linked_task_by_pane[9601], "S20261221", "pre-bound to S20261221")
	equal(tabs_list[1].color, nil, "tab not colored while pane.kind is still terminal")

	-- 2. omp 启动后 Tern 将 pane 切换为 agent 并推送 agent_state，但此时 omp_session_file 尚未上报（nil）
	pane_9601.kind = "agent"
	orchestrator.on_agent_state({ pane = 9601, old = "starting", new = "idle" } :: any, fake_cx)
	equal(inspect_calls, 1, "on_agent_state ran initial tern inspect")
	equal(command_env.panes.omp_agent_panes[9601], true, "wrapper /bin/zsh and non-omp surface.role do not clobber pending omp flag")
	equal(command_env.panes.pane_session_ids[9601], sid:lower(), "empty omp_session_file during grace preserves session_id")
	equal(command_env.panes.linked_task_by_pane[9601], "S20261221", "empty omp_session_file during grace preserves linked task")
	equal(tabs_list[1].color, "blue", "tab 61 turns blue immediately on first agent_state")
	local segs = status.format_status_segments(
		pane_9601 :: any,
		state.projects_by_pid,
		command_env.panes.omp_agent_panes,
		command_env.panes.linked_task_by_pane
	)
	assert(segs ~= nil and #segs == 3, "status bar renders 3 linked task buttons immediately")
	equal((segs :: any)[1].text, "编辑任务", "first status button is 编辑任务")
	equal((segs :: any)[3].text, "完成任务", "third status button is 完成任务")

	-- 3. 扑空后使用 1s 短节流（而非锁死 10s）：500ms 内去重，1.1s 后再次触发事件立即重探并确认会话文件
	now = 1500
	orchestrator.on_title({ pane = 9601, title = "生成每日构建日报" } :: any, fake_cx)
	equal(inspect_calls, 1, "within 1s short retry throttle, probe is skipped")

	now = 2100
	inspect_session_file = sess_file
	orchestrator.on_title({ pane = 9601, title = "生成每日构建日报" } :: any, fake_cx)
	equal(inspect_calls, 2, "after 1s short retry throttle (< 10s), probe retries and observes session file")
	equal(command_env.panes.pending_bind_until_ms[9601], nil, "observing valid session file clears pending grace")
	equal(command_env.panes.linked_task_by_pane[9601], "S20261221", "pane 9601 stays linked to S20261221")

	-- 4. 观测到有效会话文件后恢复 10s 正常节流；10s 后若再次返回空 session_file（如切换空白会话），正常解绑
	now = 5000
	orchestrator.on_title({ pane = 9601, title = "生成每日构建日报" } :: any, fake_cx)
	equal(inspect_calls, 2, "valid observation restores 10s normal probe throttle")

	now = 15000
	inspect_session_file = nil
	orchestrator.on_title({ pane = 9601, title = "新会话" } :: any, fake_cx)
	equal(inspect_calls, 3, "probe runs again after 10s normal throttle")
	equal(command_env.panes.linked_task_by_pane[9601], nil, "after grace cleared, empty omp_session_file unlinks task")
	equal(tabs_list[1].color, nil, "tab 61 color cleared after unlink")

	-- 5. 宽限期自然过期后，空 omp_session_file 不会永久滞留旧绑定
	focused_id = 9602
	now = 20000
	command_env.bind_agent_pane_and_sync(fake_cx, sid, 9602, "S20261221")
	equal(command_env.panes.linked_task_by_pane[9602], "S20261221", "pane 9602 pre-bound")
	now = 20000 + const.PENDING_SESSION_BIND_GRACE_MS + 1
	agent_probe.probe_agent_pane_link(fake_cx, 9602, true)
	equal(command_env.panes.linked_task_by_pane[9602], nil, "expired startup grace allows empty inspect to unlink pane 9602")
	command_env.refresh_omp_agent_panes(fake_cx, 9601)
	equal(command_env.panes.omp_agent_panes[9601], false, "after grace cleared, non-omp surface.role updates omp_agent_panes to false")

	agent_probe.forget_agent_pane_probe(9601)
	agent_probe.forget_agent_pane_probe(9602)
	state.projects_by_pid = prev_by_pid
	state.projects_by_root = prev_by_root
	command_env.panes.omp_agent_panes = prev_omp
	command_env.panes.live_panes = prev_live
	command_env.panes.pane_session_ids = prev_sids
	command_env.panes.linked_task_by_pane = prev_linked
	command_env.panes.managed_tab_colors = prev_managed
	command_env.panes.pending_bind_until_ms = prev_pending
	if prev_hooks then
		command_env.set_hooks(prev_hooks)
	end
	pcall(tern.fs.remove, root)
end)

test("compose_agent_prompt and build_paste_argv compose body notes, strip SM01 metadata, and guard -- options", function()
	-- 1. 标题 + 多行正文 + 混排 💬/🌿/⚠️ + 首尾空白行 + 内部段落与缩进 + 子任务
	local mixed_body = table.concat({
		"   ",
		"💬 01a282e5-39d1-710e-9801-ac75c126f1f8 🌿 feat/old 旧会话",
		"",
		"需求背景：",
		"  - 支持多行缩进正文",
		"  - [ ] 补齐自动化测试",
		"",
		"🌿 feat/unbound",
		"参考：https://example.com/spec #API",
		"⚠️ Agent Session ID not detected",
		"   ",
	}, "\n")
	local expected_prompt = table.concat({
		"修复登录态",
		"",
		"需求背景：",
		"  - 支持多行缩进正文",
		"  - [ ] 补齐自动化测试",
		"",
		"参考：https://example.com/spec #API",
	}, "\n")
	equal(
		task_body.compose_agent_prompt("  修复登录态  ", mixed_body),
		expected_prompt,
		"title + multiline body strips SM01 metadata and edge blank lines while keeping internal structure"
	)

	-- 2. 无正文或仅含元数据行：与改造前逐字节一致
	equal(
		task_body.compose_agent_prompt("仅标题任务", ""),
		"仅标题任务",
		"title only without body stays identical"
	)
	equal(
		task_body.compose_agent_prompt(
			"仅元数据正文",
			"💬 01a282e5-39d1-710e-9801-ac75c126f1f8 标题\n🌿 feat/a\n⚠️ Agent Session ID not detected"
		),
		"仅元数据正文",
		"metadata-only body falls back to title only"
	)

	-- 3. 空标题 + 非空正文（含 - / -- 开头行）
	local dash_body = "💬 01a282e5-39d1-710e-9801-ac75c126f1f8\n\n--model neon\n- [ ] 第一步"
	equal(
		task_body.compose_agent_prompt("", dash_body),
		"--model neon\n- [ ] 第一步",
		"empty title with non-empty body uses trimmed notes directly"
	)
	equal(
		task_body.compose_agent_prompt("   ", "💬 01a282e5-39d1-710e-9801-ac75c126f1f8\n   \n🌿 feat/x"),
		"",
		"empty title with metadata/blank-only body yields empty prompt"
	)

	-- 4. build_paste_argv 显式插入 `--` 选项终止符并保留末尾防 `#` 补全单空格
	local argv_dash = orchestrator.build_paste_argv("/usr/local/bin/tern", 42, "--flag-line\n- item #API")
	equal(#argv_dash, 6, "build_paste_argv produces 6 tokens including -- separator")
	equal(argv_dash[1], "/usr/local/bin/tern", "argv[1] is tern binary")
	equal(argv_dash[2], "send", "argv[2] is send")
	equal(argv_dash[3], "42", "argv[3] is formatted pane id")
	equal(argv_dash[4], "paste", "argv[4] is paste")
	equal(argv_dash[5], "--", "argv[5] is -- option terminator")
	equal(argv_dash[6], "--flag-line\n- item #API ", "argv[6] appends trailing space after non-whitespace ending")
end)

test("start_session_for_task and start_worktree_for_task include stripped body notes and preserve migration fallback", function()
	local root = "/tmp/tern-board-body-launch-" .. tostring(math.floor(tern.now()))
	local notes_dir = root .. "/notes"
	local note_path = notes_dir .. "/tasks.md"
	pcall(tern.fs.remove, root)
	tern.fs.mkdir(root)
	tern.fs.mkdir(root .. "/.tern")
	tern.fs.mkdir(notes_dir)
	tern.fs.write(root .. "/.tern/mdboard.json", tern.json.encode({
		sync = { scan_paths = { notes_dir }, inbox_path = note_path, scan_interval = "5m" },
	}, true))

	local sid_fallback = "01a282e5-39d1-710e-9801-ac75c126f999"
	local note_md = table.concat({
		"- [ ] 重构登录校验 #work 🆔 B1",
		"    详细要求：",
		"      - 兼容旧 token",
		"    🌿 feat/old-branch",
		"    ⚠️ Agent Session ID not detected",
		"- [ ] #work 🆔 B2",
		"    --verbose 模式复现",
		"    - [ ] 记录日志",
		"- [ ] 迁移回退验证 #work 🆔 B3",
		"    保留上下文说明",
		"    💬 " .. sid_fallback .. " 原会话",
	}, "\n") .. "\n"

	local cfg, cfg_err = config.load_config(root, command_env.cached_home, tern.fs.read, tern.json.decode)
	assert(cfg ~= nil, "load_config failed: " .. tostring(cfg_err))
	local proj = state.new_project_state(cfg :: config.BoardConfig)
	seed_source_note(proj, note_path, note_md)

	local prev_by_pid = state.projects_by_pid
	local prev_by_root = state.projects_by_root
	local prev_hooks = command_env.get_hooks()
	local prev_live = command_env.panes.live_panes
	local prev_sids = command_env.panes.pane_session_ids
	local prev_linked = command_env.panes.linked_task_by_pane
	local prev_omp = command_env.panes.omp_agent_panes

	state.projects_by_pid = { [proj.cfg.pid] = proj }
	state.projects_by_root = { [proj.cfg.root] = proj }
	command_env.panes.live_panes = {}
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}
	command_env.panes.omp_agent_panes = {}

	local registered_drafts: { any } = {}
	local next_pane = 7100
	local wt_path_for_branch = root .. "/.worktrunk/worktrees/feat-b1"
	local focused_pane_id = 7000
	local prompt_branch_to_submit = "feat-b1"
	local fake_cx: any = nil

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = {
			snapshot_candidate_dirs = function(_self, dirs)
				local out: { [string]: { [string]: boolean } } = {}
				for _, d in ipairs(dirs) do
					out[d] = {}
				end
				return out
			end,
			register_draft = function(_self, spec)
				table.insert(registered_drafts, spec)
			end,
			on_pane_session_file = function()
				return false
			end,
		},
		fs_exists = function(p: string): boolean
			if p == "/usr/local/bin/wt" or p == "/opt/homebrew/bin/wt" then
				return true
			end
			return tern.fs.exists(p)
		end,
		fs_list = function(p: string): { string }
			if p == wt_path_for_branch or p == root .. "/.worktrunk/worktrees/feat-b3" then
				return {}
			end
			return tern.fs.list(p)
		end,
		process_run = function(argv: { string }, _opts: any, cb: any)
			local is_wt = string.find(argv[1] or "", "wt", 1, true) ~= nil
			if is_wt then
				local br = argv[4] or "feat-b1"
				local target_wt = if br == "feat-b3" then root .. "/.worktrunk/worktrees/feat-b3" else wt_path_for_branch
				cb({
					status = 0,
					stdout = tern.json.encode({ path = target_wt, branch = br }),
					stderr = "",
					timed_out = false,
				}, fake_cx)
				return
			end
			cb({ status = 1, stdout = "", stderr = "unexpected cmd", timed_out = false }, fake_cx)
		end,
		timer = function(_ms, fn)
			fn(fake_cx)
		end,
	})

	fake_cx = {
		toast = function() end,
		prompt = function(_self, _opts)
			return {
				next = function(_p, cb)
					cb(prompt_branch_to_submit, nil, fake_cx)
				end,
			}
		end,
		session = {
			focused = function()
				return focused_pane_id
			end,
			pane = function(_self, id: number)
				if id == 7000 then
					return { pane = 7000, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = root, title = "Board" }
				elseif id == 7003 then
					return { pane = 7003, kind = "agent", cwd = root, title = "omp" }
				end
				return nil
			end,
			panes = function()
				return {
					{ pane = 7000, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = root, title = "Board" },
					{ pane = 7003, kind = "agent", cwd = root, title = "omp" },
				}
			end,
			tabs = function()
				return { { id = 1, panes = { 7000, 7003 } } }
			end,
		},
		hosts = {
			terminal = function(_self, _host, _opts)
				next_pane += 1
				return next_pane
			end,
		},
		agents = {
			list = function()
				return { { pane = 7003, state = "idle" } }
			end,
		},
	}

	-- 1. 手动新建会话（标题 + 多行正文 + 元数据剥离）
	run_start_session_for_task(fake_cx, proj, "b1")
	equal(#registered_drafts, 1, "start_session_for_task registered 1 draft for B1")
	equal(
		registered_drafts[1].prompt,
		"重构登录校验\n\n详细要求：\n  - 兼容旧 token",
		"B1 start_session prompt includes stripped body notes"
	)

	-- 2. 空标题 + 非空正文（含 -- 开头行）
	run_start_session_for_task(fake_cx, proj, "b2")
	equal(#registered_drafts, 2, "start_session_for_task registered draft for empty-title B2")
	equal(
		registered_drafts[2].prompt,
		"--verbose 模式复现\n- [ ] 记录日志",
		"B2 empty-title start_session prompt uses trimmed notes directly"
	)

	-- 3. 看板触发新建 Worktree 带入标题与正文
	prompt_branch_to_submit = "feat-b1"
	run_start_worktree_for_task(fake_cx, proj, "b1")
	equal(#registered_drafts, 3, "start_worktree_for_task registered draft for B1")
	equal(
		registered_drafts[3].prompt,
		"重构登录校验\n\n详细要求：\n  - 兼容旧 token",
		"B1 start_worktree prompt includes stripped body notes"
	)

	-- 4. 聚焦已关联 Agent 窗格建 Worktree，当找不到原 .jsonl 回退新建会话时带入标题+正文+Previous Session ID
	local registered_cmds: { [string]: any } = {}
	commands.register(function(spec: any)
		registered_cmds[spec.id] = spec
	end)
	focused_pane_id = 7003
	command_env.panes:bind_agent_pane(sid_fallback, 7003)
	command_env.panes:set_pane_linked_task(7003, "B3")
	command_env.panes.omp_agent_panes[7003] = true
	prompt_branch_to_submit = "feat-b3"
	registered_cmds["start-worktree"].run(fake_cx)
	equal(#registered_drafts, 4, "agent-pane worktree fallback registered fresh draft for B3")
	equal(
		registered_drafts[4].prompt,
		"迁移回退验证\n\n保留上下文说明\n\nPrevious Agent Session ID: " .. sid_fallback,
		"agent-pane fallback prompt includes title, body notes, and Previous Agent Session ID"
	)

	state.projects_by_pid = prev_by_pid
	state.projects_by_root = prev_by_root
	command_env.panes.live_panes = prev_live
	command_env.panes.pane_session_ids = prev_sids
	command_env.panes.linked_task_by_pane = prev_linked
	command_env.panes.omp_agent_panes = prev_omp
	if prev_hooks then
		command_env.set_hooks(prev_hooks)
	end
	pcall(tern.fs.remove, root)
end)

test("R-10: outside-$HOME `--...--` encoded session dirs discover active worktrees and fallback globally by UUID for deleted worktrees", function()
	equal((omp :: any).get_default_home, nil, "dead omp.get_default_home export removed")
	equal((omp :: any).infer_worktree_branch_from_path, nil, "legacy infer_worktree_branch_from_path removed")
	local home = "/Users/tester"
	local outside_cwd = "/Volumes/ExtDisk/my-repo"
	local wt_cwd = "/Volumes/ExtDisk/my-repo.A1"
	local deleted_wt_cwd = "/Volumes/ExtDisk/my-repo.old-merged"
	equal(omp.encode_cwd(outside_cwd, home), "--Volumes-ExtDisk-my-repo--", "outside-home main repo encoded with --...--")
	equal(
		omp.encode_cwd(wt_cwd, home),
		"--Volumes-ExtDisk-my-repo.A1--",
		"outside-home sibling worktree encoded with --...--"
	)

	local sid_main = "aaaa1111-1111-1111-1111-111111111111"
	local sid_wt = "bbbb2222-2222-2222-2222-222222222222"
	local sid_deleted = "cccc3333-3333-3333-3333-333333333333"
	local root_sessions = home .. "/.omp/agent/sessions"
	local wt_dir = root_sessions .. "/--Volumes-ExtDisk-my-repo.A1--"
	local deleted_dir = root_sessions .. "/" .. omp.encode_cwd(deleted_wt_cwd, home)
	local wt_file = wt_dir .. "/2026-12-22T09-00-00-000Z_" .. sid_wt .. ".jsonl"
	local deleted_file = deleted_dir .. "/2026-12-20T09-00-00-000Z_" .. sid_deleted .. ".jsonl"

	local mock_fs: { [string]: { string } } = {
		[root_sessions] = {
			"--Volumes-ExtDisk-my-repo--",
			"--Volumes-ExtDisk-my-repo.A1--",
			omp.encode_cwd(deleted_wt_cwd, home),
		},
		[root_sessions .. "/--Volumes-ExtDisk-my-repo--"] = {
			"2026-12-22T08-00-00-000Z_" .. sid_main .. ".jsonl",
		},
		[wt_dir] = {
			"2026-12-22T09-00-00-000Z_" .. sid_wt .. ".jsonl",
		},
		[deleted_dir] = {
			"2026-12-20T09-00-00-000Z_" .. sid_deleted .. ".jsonl",
		},
	}

	local active_wts: { worktree_index.WorktreeEntry } = {
		{ path = wt_cwd, main_root = outside_cwd, branch = "feat/A1" },
	}
	local discovered = omp.discover_session_dirs_for_cwd(outside_cwd, home, function(d: string)
		return mock_fs[d] or {}
	end, active_wts)
	equal(#discovered, 2, "discovers only outside-home main dir + active worktree dir (deleted worktree omitted)")
	equal(discovered[1].worktree_branch, nil, "1st dir is main repo")
	equal(discovered[2].worktree_branch, "feat/A1", "2nd dir carries real branch feat/A1")
	equal(discovered[2].worktree_path, wt_cwd, "2nd dir carries actual sibling worktree path")

	local resolved_path, resolved_cwd, resolved_br = omp.resolve_jsonl_path(
		outside_cwd,
		home,
		sid_wt,
		nil,
		function(d: string)
			return mock_fs[d] or {}
		end,
		active_wts
	)
	equal(resolved_path, wt_file, "resolve_jsonl_path locates outside-home active worktree jsonl")
	equal(resolved_cwd, wt_cwd, "resolve_jsonl_path maps outside-home active worktree cwd")
	equal(resolved_br, "feat/A1", "resolve_jsonl_path returns real branch feat/A1")

	-- 已合并删除的 Worktree 历史会话：不出现在 discover/list_sessions，但凭 UUID 全局兜底仍可找回并回退到主仓 cwd
	local del_path, del_cwd, del_br = omp.resolve_jsonl_path(
		outside_cwd,
		home,
		sid_deleted,
		nil,
		function(d: string)
			return mock_fs[d] or {}
		end,
		active_wts
	)
	equal(del_path, deleted_file, "deleted worktree session still found via global UUID fallback")
	equal(del_cwd, outside_cwd, "deleted worktree session falls back to main repo cwd")
	equal(del_br, nil, "deleted worktree session preserves requested nil branch")
end)

test("R-21: parse_wt_merge_result ignores absent-like hook output and merge_worktree_for_card double-checks git refs/heads/<branch>", function()
	equal((worktree :: any).WT_CREATE_TIMEOUT_MS, nil, "dead worktree.WT_CREATE_TIMEOUT_MS removed")
	equal((worktree :: any).WT_REMOVE_TIMEOUT_MS, nil, "dead worktree.WT_REMOVE_TIMEOUT_MS removed")
	equal((worktree :: any).default_branch_for_card, nil, "dead worktree.default_branch_for_card removed")

	-- 1. pre-merge hook 失败且测试日志打印了 ABSENT_PATTERNS 关键词：绝不能误判为 already_absent
	local p_premerge, e_premerge = worktree.parse_wt_merge_result({
		status = 1,
		stdout = "FAIL suite: branch not found / worktree does not exist",
		stderr = "\226\151\142 Running pre-merge checks\n\226\156\151 Pre-merge hook failed",
		timed_out = false,
	}, tern.json.decode)
	equal(p_premerge, nil, "pre-merge hook failure with absent-like stdout is NEVER already_absent")
	assert(e_premerge ~= nil and e_premerge:find("Pre-merge", 1, true) ~= nil, "preserves pre-merge failure diagnostic")

	local p_hook_word, e_hook_word = worktree.parse_wt_merge_result({
		status = 1,
		stdout = "",
		stderr = "Hook 'verify' exited with status 1\nno worktree found in fixture",
		timed_out = false,
	}, tern.json.decode)
	equal(p_hook_word, nil, "hook failure context prevents already_absent misclassification")
	assert(e_hook_word ~= nil, "hook failure returns error")

	-- 2. 分支名本身包含 `webhook` 的真实 wt 缺失诊断仍正常识别为 already_absent
	local p_webhook, e_webhook = worktree.parse_wt_merge_result({
		status = 1,
		stdout = "",
		stderr = "\226\156\151 No branch or worktree named fix-webhook",
		timed_out = false,
	}, tern.json.decode)
	equal(e_webhook, nil, "branch named fix-webhook does not trigger false hook-failure context")
	assert(p_webhook ~= nil and p_webhook.outcome == "already_absent", "fix-webhook absent recognized")

	-- 3. merge_worktree_for_card 遇到疑似 already_absent 时通过 `git rev-parse --verify --quiet refs/heads/<branch>` 二次核实
	local git_verify_argv: { string }? = nil
	local unmerged_res: worktree.WtMergeResult? = nil
	local unmerged_err: string? = nil
	worktree.merge_worktree_for_card("feat-still-here", {
		wt_bin = "/opt/homebrew/bin/wt",
		repo_cwd = "/tmp/r21-repo",
		home = "/Users/test",
		json_decode = tern.json.decode,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[1] == "git" then
				git_verify_argv = argv
				-- status == 0 证明 refs/heads/feat-still-here 仍在本地仓库中未合入！
				cb({ status = 0, stdout = "0123456789abcdef0123456789abcdef01234567\n", stderr = "", timed_out = false }, nil)
				return
			end
			cb({
				status = 1,
				stdout = "",
				stderr = "\226\156\151 No worktree found for branch feat-still-here",
				timed_out = false,
			}, nil)
		end,
	}, nil, function(res, err)
		unmerged_res = res
		unmerged_err = err
	end)
	assert(git_verify_argv ~= nil, "ran git rev-parse secondary verification")
	if git_verify_argv then
		equal(
			table.concat(git_verify_argv, " "),
			"git -C /tmp/r21-repo rev-parse --verify --quiet refs/heads/feat-still-here",
			"exact git rev-parse argv"
		)
	end
	equal(unmerged_res, nil, "intercepts fake already_absent when git confirms refs/heads/<branch> still exists")
	assert(unmerged_err ~= nil and unmerged_err ~= "", "returns merge failure error instead of discarding branch")

	-- 当 git 返回非 0（证实分支确实不存在）时放行 already_absent
	local truly_gone_res: worktree.WtMergeResult? = nil
	worktree.merge_worktree_for_card("feat-truly-gone", {
		wt_bin = "/opt/homebrew/bin/wt",
		repo_cwd = "/tmp/r21-repo",
		home = "/Users/test",
		json_decode = tern.json.decode,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[1] == "git" then
				cb({ status = 1, stdout = "", stderr = "", timed_out = false }, nil)
				return
			end
			cb({
				status = 1,
				stdout = "",
				stderr = "\226\156\151 No branch or worktree named feat-truly-gone",
				timed_out = false,
			}, nil)
		end,
	}, nil, function(res, _err)
		truly_gone_res = res
	end)
	assert(truly_gone_res ~= nil and truly_gone_res.outcome == "already_absent", "confirmed absent branch proceeds")
end)

test("R-22: close_card_session_panes guards remote/block/foreign-task panes and Host-mode reload closes all card panes with empty src_map", function()
	local prev_by_pid = state.projects_by_pid
	local prev_by_root = state.projects_by_root
	local prev_hooks = command_env.get_hooks()
	command_env.panes:reset()

	local repo_cwd = "/tmp/r22-guard-repo"
	local wt_a2 = "/tmp/r22-guard-repo.A2"
	worktree_index.replace_for_main(state.worktree_index, repo_cwd, {
		{ path = wt_a2, main_root = repo_cwd, branch = "A2" },
	})
	local own_sid = "11111111-aaaa-bbbb-cccc-000000000001"
	local foreign_sid = "22222222-aaaa-bbbb-cccc-000000000002"
	local closed_ids: { [number]: boolean } = {}

	-- Pane 9401: 本地 terminal 位于 wt_a2 -> 应关闭
	-- Pane 9402: 远程 SSH terminal 位于同名路径 wt_a2 -> 严禁关闭
	-- Pane 9403: 本地 block 窗格位于 wt_a2 -> 严禁关闭
	-- Pane 9404: 本地 agent 窗格位于 wt_a2，但已绑定至其他任务 OTHER99 -> 严禁关闭
	-- Pane 9405: 本地 agent 窗格位于 wt_a2，属于当前卡片会话 own_sid -> 应关闭
	command_env.panes:set_pane_session_id(9404, foreign_sid)
	command_env.panes:set_pane_linked_task(9404, "OTHER99")
	command_env.panes:set_pane_session_id(9405, own_sid)
	command_env.panes:set_pane_linked_task(9405, "CUR1")

	local guard_cx: any = {
		session = {
			panes = function()
				return {
					{ pane = 9401, kind = "terminal", cwd = wt_a2 },
					{ pane = 9402, kind = "terminal", cwd = wt_a2, host = "ssh-prod" },
					{ pane = 9403, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = wt_a2 },
					{ pane = 9404, kind = "agent", cwd = wt_a2 },
					{ pane = 9405, kind = "agent", cwd = wt_a2 },
				}
			end,
		},
		layout = {
			close = function(_self: any, p: number)
				closed_ids[p] = true
			end,
		},
	}

	command_env.close_card_session_panes(guard_cx, "💬 " .. own_sid .. " 当前卡片主会话", "A2", repo_cwd, nil)
	equal(closed_ids[9401], true, "closes local terminal inside worktree")
	equal(closed_ids[9405], true, "closes current card's own agent pane inside worktree")
	equal(closed_ids[9402], nil, "never closes remote SSH pane")
	equal(closed_ids[9403], nil, "never closes block pane")
	equal(closed_ids[9404], nil, "never closes agent pane bound to another task")
	equal(command_env.panes.linked_task_by_pane[9404], "OTHER99", "foreign agent pane registration untouched")
	worktree_index.remove_path(state.worktree_index, wt_a2)

	-- 第二部分：Host 模式跨 Reload 恢复（新 Window VM 中 proj.src_map 为空 `{}`），多分支合入仍精准关闭主仓与各分支关联窗格
	local tmp_root = "/tmp/tern-board-r22-host-reload"
	local notes_dir = tmp_root .. "/notes"
	local note_path = notes_dir .. "/tasks.md"
	pcall(tern.fs.remove, tmp_root)
	tern.fs.mkdir(tmp_root)
	tern.fs.mkdir(tmp_root .. "/.tern")
	tern.fs.mkdir(notes_dir)
	tern.fs.write(
		tmp_root .. "/.tern/mdboard.json",
		tern.json.encode({ sync = { scan_paths = { notes_dir }, inbox_path = note_path } }, true)
	)

	local sid_main = "aaaa0000-0000-0000-0000-000000000001"
	local sid_br1 = "bbbb0000-0000-0000-0000-000000000002"
	local sid_br2 = "cccc0000-0000-0000-0000-000000000003"
	local note_content = table.concat({
		"- [?] Host reload multi-pane card 🆔 HR1",
		"    💬 " .. sid_main .. " 主仓讨论会话",
		"    💬 " .. sid_br1 .. " 🌿 br-1 分支一会话",
		"    💬 " .. sid_br2 .. " 🌿 br-2 分支二会话",
	}, "\n") .. "\n"
	tern.fs.write(note_path, note_content)

	local cfg: config.BoardConfig = {
		root = tmp_root,
		pid = "r22host-12345678",
		name = "r22host",
		scan_paths = { notes_dir },
		inbox_path = note_path,
		scan_interval_ms = 60000,
		agent_cwd = tmp_root,
	}
	local proj_before = state.new_project_state(cfg, tmp_root .. "/data")
	seed_source_note(proj_before, note_path, note_content)
	state.register_project(proj_before)

	local kv_store: { [string]: any } = {}
	local kv_get = function(k: string)
		return kv_store[k]
	end
	local kv_set = function(k: string, v: any)
		kv_store[k] = v
	end

	local spawned: { { pid: number, argv: { string } } } = {}
	local next_pid = 9600
	local active_proj = proj_before
	local closed_reload_panes: { [number]: boolean } = {}

	local reload_cx: any = {
		session = {
			focused = function()
				return 1
			end,
			panes = function()
				return {
					{ pane = 9501, kind = "agent", cwd = tmp_root },
					{ pane = 9502, kind = "agent", cwd = tmp_root },
					{ pane = 9503, kind = "agent", cwd = tmp_root },
				}
			end,
			pane = function(_self: any, p: number)
				if p >= 9501 and p <= 9503 then
					return { pane = p, kind = "agent", cwd = tmp_root }
				end
				return nil
			end,
			tabs = function()
				return {}
			end,
		},
		layout = {
			close = function(_self: any, p: number)
				closed_reload_panes[p] = true
			end,
		},
		toast = function() end,
	}

	command_env.set_hooks({
		register_or_refresh_project = function()
			return active_proj, nil
		end,
		resolve_active_project = function()
			return active_proj
		end,
		run_project_scan = function() end,
		kv_get = kv_get,
		kv_set = kv_set,
		fs_exists = function(p: string)
			if p:sub(-3) == "/wt" then
				return true
			end
			return tern.fs.exists(p)
		end,
		process_spawn = function(argv: { string }, _opts: any)
			next_pid += 1
			table.insert(spawned, { pid = next_pid, argv = argv })
			return { pid = next_pid, kill = function() end }
		end,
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

	-- 启动 Complete task -> 发起 br-1 的 wt merge (pid 9601)，检查点写入 KV
	local snap_hr1 = command_env.project_card(proj_before, "hr1", proj_before.src_map["hr1"], nil, "Review")
	local cmd_wt_merge = require("../lib/app/cmd_worktree_merge")
	cmd_wt_merge.complete_task_for_card(reload_cx, proj_before, "hr1", snap_hr1, nil)
	equal(#spawned, 1, "spawned wt merge for br-1")
	local saved_rec1 = worktree.load_pending_merges(kv_get)["9601"]
	local saved_links = if saved_rec1 ~= nil and type(saved_rec1.body_snapshot) == "string"
		then task_body.extract_session_links(saved_rec1.body_snapshot)
		else {}
	assert(saved_rec1 ~= nil and #saved_links == 3, "persisted all 3 session links in PendingWtMergeRecord.body_snapshot")

	-- 模拟 Host 模式下 Window VM 重载：新 ProjectState 的 `src_map` 完全为空 `{}`，所有写操作经 sync_client RPC 发往 Host Worker
	local sync_client = require("../lib/adapter/sync_client")
	sync_client.set_transport(function(cx, payload, on_reply)
		if payload.op == "mutate_card" then
			local ok_m, err_m = source_sync.mutate_card(proj_before, payload.id_key, payload.patch, cx)
			-- 模拟 Host RPC 不回传 src_task 或终步重载时 Window 侧 `src_map` 保持为空
			on_reply({ ok = ok_m, err = err_m }, nil, cx)
			return true
		elseif payload.op == "complete_card" then
			local res_c = source_sync.complete_card(proj_before, payload.id_key, payload.opts, cx)
			on_reply(res_c, nil, cx)
			return true
		end
		return false
	end)

	local proj_host_mirror = state.new_project_state(cfg, tmp_root .. "/data")
	equal(next(proj_host_mirror.src_map), nil, "Host-mode Window VM starts with empty proj.src_map")
	state.register_project(proj_host_mirror)
	active_proj = proj_host_mirror

	command_env.panes:reset()
	command_env.panes:set_pane_session_id(9501, sid_main)
	command_env.panes:set_pane_session_id(9502, sid_br1)
	command_env.panes:set_pane_session_id(9503, sid_br2)

	-- pid 9601 (`br-1`) 在重载后退出：仅关闭 br-1 的 pane 9502，并续跑 br-2 (pid 9602)
	orchestrator.on_process_exit({
		pid = 9601,
		status = 0,
		stdout = '{"committed":true,"removed":true}',
		stderr = "\226\156\147 Merged br-1",
		timed_out = false,
	}, reload_cx, { kv_get = kv_get, kv_set = kv_set })
	equal(closed_reload_panes[9502], true, "br-1 completion closed pane 9502 despite empty proj.src_map")
	equal(closed_reload_panes[9501], nil, "main-repo pane 9501 kept open until final branch merges")
	equal(closed_reload_panes[9503], nil, "br-2 pane 9503 kept open until br-2 merges")
	equal(#spawned, 2, "spawned wt merge for br-2 (pid 9602)")

	-- pid 9602 (`br-2`) 退出收尾：`finalize_task_done` 即使在 `proj_host_mirror.src_map` 为空时也能精准关闭主仓 pane 9501 与分支二 pane 9503
	equal(next(proj_host_mirror.src_map), nil, "proj.src_map still empty on final step")
	orchestrator.on_process_exit({
		pid = 9602,
		status = 0,
		stdout = '{"committed":true,"removed":true}',
		stderr = "\226\156\147 Merged br-2",
		timed_out = false,
	}, reload_cx, { kv_get = kv_get, kv_set = kv_set })
	equal(closed_reload_panes[9501], true, "finalize_task_done closed main-repo Agent Pane 9501 after reload with empty src_map")
	equal(closed_reload_panes[9503], true, "finalize_task_done closed br-2 Agent Pane 9503 after reload with empty src_map")

	sync_client.reset()
	command_env.panes:reset()
	state.projects_by_pid = prev_by_pid
	state.projects_by_root = prev_by_root
	if prev_hooks then
		command_env.set_hooks(prev_hooks)
	end
	pcall(tern.fs.remove, tmp_root)
end)

test("git_worktree metadata edges: relative gitdir, bare repo, detached HEAD, pruned dead entries, submodule exclusion, and scanner nested-worktree skip", function()
	local base = "/tmp/tern-board-git-wt-edges-" .. tostring(os.time())
	local main_repo = base .. "/repo"
	local sibling_abs = base .. "/repo.feat-slash"
	local sibling_rel = base .. "/repo.rel-wt"
	local detached_wt = base .. "/repo.detached"
	local gone_wt = base .. "/repo.deleted-unpruned"
	local submodule_dir = main_repo .. "/vendor/sub"
	local nested_wt = main_repo .. "/worktrees/nested-a"
	local nested_plain_repo = main_repo .. "/subrepo"
	pcall(tern.fs.remove, base)

	-- 1. 主仓 + 绝对路径 worktree + 相对路径 worktree + detached worktree + 已删未 prune 的幽灵 worktree
	seed_git_worktree(main_repo, sibling_abs, "feat-slash", "feat/oauth/v2")
	seed_git_worktree(main_repo, detached_wt, "detached", nil)
	seed_git_worktree(main_repo, nested_wt, "nested-a", "feat/nested")

	-- 相对路径 gitdir（Git 2.48+ extensions.relativeWorktrees）
	local rel_meta = main_repo .. "/.git/worktrees/rel-wt"
	pcall(tern.fs.mkdir, rel_meta)
	pcall(tern.fs.mkdir, sibling_rel .. "/src/deep")
	tern.fs.write(rel_meta .. "/gitdir", "../../../../repo.rel-wt/.git\n")
	tern.fs.write(rel_meta .. "/commondir", "../..\n")
	tern.fs.write(rel_meta .. "/HEAD", "ref: refs/heads/fix/rel-path\n")
	tern.fs.write(sibling_rel .. "/.git", "gitdir: ../repo/.git/worktrees/rel-wt\n")

	-- 已手动删目录但尚未 `git worktree prune` 的过期条目
	local gone_meta = main_repo .. "/.git/worktrees/gone"
	pcall(tern.fs.mkdir, gone_meta)
	tern.fs.write(gone_meta .. "/gitdir", gone_wt .. "/.git\n")
	tern.fs.write(gone_meta .. "/commondir", "../..\n")
	tern.fs.write(gone_meta .. "/HEAD", "ref: refs/heads/stale\n")

	-- Git submodule（`.git` 文件指向 `.git/modules/sub`，无 `commondir`/`gitdir`）
	pcall(tern.fs.mkdir, main_repo .. "/.git/modules/sub")
	pcall(tern.fs.mkdir, submodule_dir)
	tern.fs.write(main_repo .. "/.git/modules/sub/HEAD", "ref: refs/heads/main\n")
	tern.fs.write(submodule_dir .. "/.git", "gitdir: ../../.git/modules/sub\n")

	-- 嵌套普通独立 Git 子仓（`.git` 是目录）
	pcall(tern.fs.mkdir, nested_plain_repo .. "/.git")
	tern.fs.write(nested_plain_repo .. "/.git/HEAD", "ref: refs/heads/main\n")

	-- 验证 list_repo_worktrees：过滤掉不存在的 gone_wt，保留全部 4 个存活 worktree
	local listed = git_worktree.list_repo_worktrees(main_repo, tern.fs.list, tern.fs.read, tern.fs.exists)
	equal(#listed, 4, "list_repo_worktrees returns 4 live worktrees and filters dead unpruned entry")
	local by_path: { [string]: worktree_index.WorktreeEntry } = {}
	for _, item in ipairs(listed) do
		by_path[item.path] = item
	end
	assert(by_path[path_util.normalize(sibling_abs)] ~= nil, "absolute sibling worktree listed")
	equal(by_path[path_util.normalize(sibling_abs)].branch, "feat/oauth/v2", "multi-slash real branch preserved")
	assert(by_path[path_util.normalize(sibling_rel)] ~= nil, "relative-gitdir sibling worktree listed")
	equal(by_path[path_util.normalize(sibling_rel)].branch, "fix/rel-path", "relative-gitdir branch preserved")
	assert(by_path[path_util.normalize(detached_wt)] ~= nil, "detached worktree listed")
	equal(by_path[path_util.normalize(detached_wt)].branch, nil, "detached HEAD yields nil branch")
	equal(by_path[path_util.normalize(gone_wt)], nil, "dead unpruned worktree filtered when fs_exists provided")

	-- 验证 inspect_cwd：深层子目录反查、主仓返回 nil、submodule 绝不误判
	local insp_rel = git_worktree.inspect_cwd(sibling_rel .. "/src/deep", tern.fs.exists, tern.fs.read)
	assert(insp_rel ~= nil, "inspect_cwd resolves deep subdirectory inside relative-gitdir worktree")
	if insp_rel then
		equal(insp_rel.path, path_util.normalize(sibling_rel), "inspect_cwd returns worktree root")
		equal(insp_rel.main_root, path_util.normalize(main_repo), "inspect_cwd resolves main_root via commondir")
		equal(insp_rel.branch, "fix/rel-path", "inspect_cwd returns real HEAD branch")
	end
	equal(git_worktree.inspect_cwd(main_repo, tern.fs.exists, tern.fs.read), nil, "main repo .git dir returns nil")
	equal(git_worktree.inspect_cwd(submodule_dir, tern.fs.exists, tern.fs.read), nil, "git submodule is NOT misclassified as linked worktree")

	-- 2. Bare repo 布局兼容
	local bare_repo = base .. "/bare.git"
	local bare_wt = base .. "/bare-feat"
	pcall(tern.fs.mkdir, bare_repo .. "/worktrees/bare-feat")
	pcall(tern.fs.mkdir, bare_wt)
	tern.fs.write(bare_repo .. "/HEAD", "ref: refs/heads/main\n")
	tern.fs.write(bare_repo .. "/worktrees/bare-feat/gitdir", bare_wt .. "/.git\n")
	tern.fs.write(bare_repo .. "/worktrees/bare-feat/commondir", "../..\n")
	tern.fs.write(bare_repo .. "/worktrees/bare-feat/HEAD", "ref: refs/heads/feat/bare\n")
	tern.fs.write(bare_wt .. "/.git", "gitdir: " .. bare_repo .. "/worktrees/bare-feat\n")
	local bare_listed = git_worktree.list_repo_worktrees(bare_repo, tern.fs.list, tern.fs.read, tern.fs.exists)
	equal(#bare_listed, 1, "bare repo lists linked worktree")
	equal(bare_listed[1].branch, "feat/bare", "bare repo worktree branch parsed")
	local insp_bare = git_worktree.inspect_cwd(bare_wt, tern.fs.exists, tern.fs.read)
	assert(insp_bare ~= nil and insp_bare.main_root == path_util.normalize(bare_repo), "inspect_cwd resolves bare repo main_root")

	-- 3. Monorepo 子目录映射
	local mono_idx = worktree_index.new()
	worktree_index.replace_for_main(mono_idx, main_repo, listed)
	local ok_mono, br_mono = worktree_index.match_base_or_worktree(
		mono_idx,
		sibling_abs .. "/packages/api/src",
		main_repo .. "/packages/api"
	)
	equal(ok_mono, true, "monorepo subpackage matches corresponding subdir in sibling worktree")
	equal(br_mono, "feat/oauth/v2", "monorepo subpackage yields real branch")
	local ok_other_pkg, _ = worktree_index.match_base_or_worktree(
		mono_idx,
		sibling_abs .. "/packages/web",
		main_repo .. "/packages/api"
	)
	equal(ok_other_pkg, false, "monorepo subpackage rejects unrelated sibling package inside worktree")

	-- 4. scanner 跳过仓库内非隐藏嵌套 linked worktree（防重复 ID），但不误伤普通独立子仓或 submodule
	tern.fs.write(main_repo .. "/TASKS.md", "- [ ] Root task 🆔 R1\n")
	tern.fs.write(nested_wt .. "/TASKS.md", "- [ ] Duplicate inside nested worktree 🆔 R1\n")
	tern.fs.write(nested_plain_repo .. "/TASKS.md", "- [ ] Legit subrepo task 🆔 R2\n")
	tern.fs.write(submodule_dir .. "/TASKS.md", "- [ ] Legit submodule task 🆔 R3\n")

	local scan_cfg: config.BoardConfig = {
		root = main_repo,
		pid = "scan-wt-skip-1",
		name = "scan-wt-skip",
		scan_paths = { main_repo },
		inbox_path = main_repo .. "/TASKS.md",
		scan_interval_ms = 60000,
		agent_cwd = main_repo,
	}
	local scan_proj = state.new_project_state(scan_cfg, base .. "/data")
	local scan_result: source_sync.ScanCommitResult? = nil
	scanner.run(scan_proj, nil, function(res)
		scan_result = res
	end, nil, {
		now_ms = function() return 1000 end,
		timer = function(_ms, fn) fn(nil) end,
		fs_exists = tern.fs.exists,
		fs_list = tern.fs.list,
		read_file = function(p: string, max_bytes: number?): (string?, string?)
			local ok_r, data = pcall(tern.fs.read, p, max_bytes)
			if ok_r and type(data) == "string" then
				return data, nil
			end
			return nil, tostring(data)
		end,
	})
	assert(scan_result ~= nil, "scanner completed")
	assert(scan_proj.src_map["r1"] ~= nil, "root task R1 scanned")
	equal(scan_proj.duplicate_keys["r1"], nil, "nested linked worktree skipped -> no false duplicate ID R1")
	assert(scan_proj.src_map["r2"] ~= nil, "nested plain git subrepo task R2 NOT skipped")
	assert(scan_proj.src_map["r3"] ~= nil, "git submodule task R3 NOT skipped")

	pcall(tern.fs.remove, base)
end)

test("omp Agent Pane Link task: single/multi board, tag_sessions filtering & auto-tag, compare_cards order, lane advance, multi-session & FM-01..FM-08", function()
	local tmp_base = "/tmp/tern-board-omp-agent-link-test"
	local tmp_home = tmp_base .. "/home"
	local tmp_notes = tmp_home .. "/Notes"
	local tmp_second = tmp_home .. "/SecondBoard"
	local tmp_api = tmp_home .. "/api-service"
	local tmp_web = tmp_home .. "/web-app"
	local tmp_data = tmp_base .. "/data"
	pcall(tern.fs.remove, tmp_base)
	pcall(tern.fs.mkdir, tmp_base)
	pcall(tern.fs.mkdir, tmp_home)
	pcall(tern.fs.mkdir, tmp_notes)
	pcall(tern.fs.mkdir, tmp_second)
	pcall(tern.fs.mkdir, tmp_api)
	pcall(tern.fs.mkdir, tmp_web)
	pcall(tern.fs.mkdir, tmp_data)

	local sid_1 = "66666666-aaaa-4bbb-8ccc-666666666661"
	local sid_2 = "66666666-aaaa-4bbb-8ccc-666666666662"
	local sid_3 = "66666666-aaaa-4bbb-8ccc-666666666663"
	local sid_existing = "66666666-aaaa-4bbb-8ccc-666666666600"

	local tmp_api_wt = tmp_base .. "/api-service.feat-link"
	seed_git_worktree(tmp_api, tmp_api_wt, "feat-link", "feat/link")
	local enc_api_wt = omp.encode_cwd(tmp_api_wt, tmp_home)
	local sess_dir = tmp_home .. "/.omp/agent/sessions/" .. enc_api_wt
	pcall(tern.fs.mkdir, tmp_home .. "/.omp")
	pcall(tern.fs.mkdir, tmp_home .. "/.omp/agent")
	pcall(tern.fs.mkdir, tmp_home .. "/.omp/agent/sessions")
	pcall(tern.fs.mkdir, sess_dir)

	local sess_file_1 = sess_dir .. "/2026-12-26T10-00-00-000Z_" .. sid_1 .. ".jsonl"
	local sess_file_2 = sess_dir .. "/2026-12-26T10-05-00-000Z_" .. sid_2 .. ".jsonl"
	local sess_file_3 = sess_dir .. "/2026-12-26T10-10-00-000Z_" .. sid_3 .. ".jsonl"
	tern.fs.write(sess_file_1, '{"type":"title","v":1,"title":"Implement link API"}\n')
	tern.fs.write(sess_file_2, '{"type":"title","v":1,"title":"Review follow-up"}\n')
	tern.fs.write(sess_file_3, '{"type":"title","v":1,"title":"Second board session"}\n')

	local prev_home = command_env.cached_home
	local prev_projects_pid = state.projects_by_pid
	local prev_projects_root = state.projects_by_root
	local prev_omp_panes = command_env.panes.omp_agent_panes
	local prev_live_panes = command_env.panes.live_panes
	local prev_pane_session_ids = command_env.panes.pane_session_ids
	local prev_linked_task_by_pane = command_env.panes.linked_task_by_pane
	local prev_hooks = command_env.get_hooks()

	command_env.cached_home = tmp_home
	state.projects_by_pid = {}
	state.projects_by_root = {}
	command_env.panes.omp_agent_panes = {}
	command_env.panes.live_panes = {}
	command_env.panes.pane_session_ids = {}
	command_env.panes.linked_task_by_pane = {}

	local notes_inbox = tmp_notes .. "/inbox.md"
	tern.fs.write(
		notes_inbox,
		table.concat({
			"- [ ] Backlog untagged API task 📅 2026-12-28 ⏫ 🆔 10",
			"    Existing note line",
			"    💬 " .. sid_existing .. " Previous session",
			"- [<] Ready API urgent 📅 2026-12-25 #api 🆔 11",
			"- [?] Review API task #API 🆔 12",
			"- [/] Web repo task #web 🆔 13",
			"- [x] Done API task ✅ 2026-12-20 #API 🆔 14",
			"> - [ ] Callout API task #API 🆔 15",
		}, "\n") .. "\n"
	)

	local notes_cfg: config.BoardConfig = {
		root = tmp_notes,
		pid = "notes-linktest1",
		name = "Notes",
		scan_paths = { tmp_notes },
		inbox_path = notes_inbox,
		scan_interval_ms = 60000,
		agent_cwd = tmp_notes,
		tag_sessions = {
			["api"] = { session = "api-service", cwd = tmp_api },
			["web"] = { session = "web-app", cwd = tmp_web },
		},
		tag_labels = {
			["api"] = "#API",
			["web"] = "#web",
		},
	}
	local notes_proj = state.new_project_state(notes_cfg, tmp_data)
	for _, st in ipairs(task_writeback.parse_source_tasks(tern.fs.read(notes_inbox), notes_inbox, nil, nil)) do
		if st.id_key then
			notes_proj.src_map[st.id_key] = st
		end
	end
	notes_proj.has_scanned = true
	state.register_project(notes_proj)

	local registered: { [string]: any } = {}
	commands.register(function(def: any)
		registered[def.id] = def
	end)
	assert(registered["link-task"] ~= nil, "link-task command registered")

	local toasts: { { kind: string, title: string, detail: string? } } = {}
	local focused_pane: any = {
		pane = 8901,
		kind = "agent",
		cwd = tmp_api_wt,
		program = "/bin/zsh",
	}
	local agent_blocks: { any } = {
		{ pane = 8901, command = "omp", cwd = focused_pane.cwd, state = "idle" },
	}
	local inspect_stdout = ""
	local inspect_status = 0
	local pick_calls: { { opts: any, items: { any } } } = {}
	local pick_selector: ((items: { any }, opts: any) -> any)? = nil
	local focused_calls: { number } = {}
	local published_states = 0

	local function make_cx(): any
		local cx_obj: any = {}
		cx_obj.toast = function(_self: any, kind: string, title: string, detail: string?)
			table.insert(toasts, { kind = kind, title = title, detail = detail })
		end
		cx_obj.agents = {
			list = function()
				return agent_blocks
			end,
		}
		cx_obj.session = {
			focused = function()
				return if focused_pane then focused_pane.pane else nil
			end,
			pane = function(_self: any, p: number)
				if focused_pane and focused_pane.pane == p then
					return focused_pane
				end
				return nil
			end,
			panes = function()
				return if focused_pane then { focused_pane } else {}
			end,
			tabs = function()
				return {}
			end,
			surface = function()
				return nil
			end,
		}
		cx_obj.layout = {
			focus = function(_self: any, p: number)
				table.insert(focused_calls, p)
			end,
		}
		cx_obj.pick = function(_self: any, opts: any)
			table.insert(pick_calls, { opts = opts, items = opts.items or {} })
			local chosen = if pick_selector then pick_selector(opts.items or {}, opts) else nil
			return {
				next = function(_p: any, cb: any)
					cb(chosen, nil, cx_obj)
				end,
			}
		end
		return cx_obj
	end

	command_env.set_hooks({
		register_or_refresh_project = function(root: string)
			return state.projects_by_root[path_util.normalize(root)], nil
		end,
		resolve_active_project = function()
			return notes_proj
		end,
		run_project_scan = function() end,
		publish_agent_states = function()
			published_states += 1
		end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
		} :: any,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[2] == "inspect" then
				cb({ status = inspect_status, stdout = inspect_stdout, stderr = "", timed_out = false }, make_cx())
				return
			end
			cb({ status = 1, stdout = "", stderr = "", timed_out = false }, make_cx())
		end,
		timer = function(_ms: number, fn: (any) -> ())
			fn(nil)
		end,
	})

	local ok_run, run_err = pcall(function()
		-- 1. FM-01: 未落盘会话文件 -> 弹 info Toast 且不打开任务选择器
		inspect_stdout = tern.json.encode({ panes = { { pane = 8901, omp_session_file = tern.json.null } } })
		toasts = {}
		pick_calls = {}
		registered["link-task"].run(make_cx())
		equal(#pick_calls, 0, "FM-01: task picker not opened without session file")
		equal(toasts[#toasts].kind, "info", "FM-01: info toast shown")

		-- 2. 主路径：单命中 Notes（经 worktree + tag_sessions）、按 compare_cards 平铺排序、过滤 #web/Done/Callout、选中 Backlog 10 -> 推进 Doing + 自动补 #API + 保留原备注与原 💬 + 绑定运行时
		inspect_stdout = tern.json.encode({ panes = { { pane = 8901, omp_session_file = sess_file_1 } } })
		toasts = {}
		pick_calls = {}
		focused_calls = {}
		published_states = 0
		pick_selector = function(items: { any })
			for _, it in ipairs(items) do
				if it.task and it.task.id == "10" then
					return it
				end
			end
			return nil
		end
		registered["link-task"].run(make_cx())

		equal(#pick_calls, 1, "single board opens task picker directly")
		local shown_items = pick_calls[1].items
		equal(#shown_items, 3, "only 3 eligible tasks shown (11, 10, 12); #web 13, Done 14, Callout 15 excluded")
		equal(shown_items[1].task.id, "11", "compare_cards order #1: due 2026-12-25 (ID 11)")
		equal(shown_items[2].task.id, "10", "compare_cards order #2: due 2026-12-28 (ID 10)")
		equal(shown_items[3].task.id, "12", "compare_cards order #3: no due Review (ID 12)")
		equal(shown_items[2].label, "[10] Backlog untagged API task", "picker label format [ID] Title")
		assert(shown_items[2].detail:find("Backlog", 1, true) ~= nil, "picker detail includes lane")
		assert(shown_items[2].detail:find("💬 1", 1, true) ~= nil, "picker detail includes existing session count")

		equal(#focused_calls, 0, "focus stays on current Agent Pane")
		equal(command_env.panes.live_panes[sid_1:lower()], 8901, "live_panes bound to pane 8901")
		equal(command_env.panes.linked_task_by_pane[8901], "10", "linked_task_by_pane bound to task 10")
		assert(published_states >= 1, "publish_agent_states triggered")
		equal(toasts[#toasts].kind, "success", "success toast shown")

		local disk_1 = tern.fs.read(notes_inbox)
		assert(disk_1:find("- [/] Backlog untagged API task", 1, true) ~= nil, "Backlog task 10 advanced to Doing")
		assert(disk_1:find("#API", 1, true) ~= nil, "task 10 auto-tagged with #API")
		assert(disk_1:find("Existing note line", 1, true) ~= nil, "existing notes preserved")
		assert(disk_1:find("💬 " .. sid_existing .. " Previous session", 1, true) ~= nil, "existing 💬 preserved")
		assert(
			disk_1:find("💬 " .. sid_1 .. " 🌿 feat/link Implement link API", 1, true) ~= nil,
			"new 💬 with 🌿 branch and session title appended"
		)

		-- 3. FM-02: 同一已关联会话再次触发 -> 修复绑定并弹 error Toast，不弹任务选择器
		command_env.panes:set_pane_linked_task(8901, nil)
		toasts = {}
		pick_calls = {}
		registered["link-task"].run(make_cx())
		equal(#pick_calls, 0, "FM-02: already-linked session blocked before task picker")
		equal(toasts[#toasts].kind, "error", "FM-02: error toast emitted")
		equal(command_env.panes.linked_task_by_pane[8901], "10", "FM-02: pane linked task resynced to 10")

		-- 4. 选中 Review 任务 12（已带 #API）：保持 Review 泳道不变、不重复写 #API
		command_env.panes:unbind_agent_pane_by_pane(8901)
		inspect_stdout = tern.json.encode({ panes = { { pane = 8901, omp_session_file = sess_file_2 } } })
		toasts = {}
		pick_calls = {}
		pick_selector = function(items: { any })
			for _, it in ipairs(items) do
				if it.task and it.task.id == "12" then
					return it
				end
			end
			return nil
		end
		registered["link-task"].run(make_cx())
		local disk_2 = tern.fs.read(notes_inbox)
		local line12 = disk_2:match("- %[%?%] Review API task[^\n]*")
		assert(line12 ~= nil, "Review task 12 stays in Review lane")
		local _, api_count = line12:gsub("#[Aa][Pp][Ii]", "")
		equal(api_count, 1, "existing #API tag not duplicated")
		assert(
			disk_2:find("💬 " .. sid_2 .. " 🌿 feat/link Review follow-up", 1, true) ~= nil,
			"session 2 linked to task 12"
		)

		-- 5. FM-06: Esc 取消任务选择器 -> 静默退出不修改文件
		command_env.panes:unbind_agent_pane_by_pane(8901)
		inspect_stdout = tern.json.encode({ panes = { { pane = 8901, omp_session_file = sess_file_3 } } })
		toasts = {}
		pick_calls = {}
		pick_selector = function()
			return nil
		end
		registered["link-task"].run(make_cx())
		equal(#pick_calls, 1, "task picker opened before cancel")
		equal(#toasts, 0, "FM-06: cancel is silent")
		equal(command_env.panes.linked_task_by_pane[8901], nil, "FM-06: pane stays unlinked")

		-- 6. 多看板命中 + FM-05 空候选（未扫描 vs 已扫描无未完成任务）
		local sec_inbox = tmp_second .. "/inbox.md"
		tern.fs.write(sec_inbox, "- [x] Already done ✅ 2026-12-20 🆔 20\n")
		local sec_cfg: config.BoardConfig = {
			root = tmp_second,
			pid = "sec-linktest2",
			name = "SecondBoard",
			scan_paths = { tmp_second },
			inbox_path = sec_inbox,
			scan_interval_ms = 60000,
			agent_cwd = tmp_api,
		}
		local sec_proj = state.new_project_state(sec_cfg, tmp_data)
		sec_proj.has_scanned = false
		state.register_project(sec_proj)

		-- 6a. 选中未扫描空板 SecondBoard -> 提示「看板尚未完成扫描」，不弹任务选择器
		toasts = {}
		pick_calls = {}
		pick_selector = function(items: { any }, opts: any)
			if opts.placeholder == "选择目标看板" then
				for _, it in ipairs(items) do
					if it.label == "SecondBoard" then
						return it
					end
				end
			end
			return nil
		end
		registered["link-task"].run(make_cx())
		equal(#pick_calls, 1, "only board picker shown; empty task picker not opened")
		equal(toasts[#toasts].title, "看板尚未完成扫描", "FM-05: unscanned empty board emits wait-scan toast")

		-- 6b. SecondBoard 扫描完成但仅含 Done 任务 -> 提示「无可关联的未完成任务」
		sec_proj.has_scanned = true
		for _, st in ipairs(task_writeback.parse_source_tasks(tern.fs.read(sec_inbox), sec_inbox, nil, nil)) do
			if st.id_key then
				sec_proj.src_map[st.id_key] = st
			end
		end
		toasts = {}
		pick_calls = {}
		registered["link-task"].run(make_cx())
		equal(#pick_calls, 1, "only board picker shown when all tasks Done")
		equal(toasts[#toasts].title, "无可关联的未完成任务", "FM-05: scanned empty-eligible board emits info toast")

		-- 7. FM-07: 目标任务被并发标记重复 ID 导致写回失败 -> 弹 error Toast 且绝不绑定 pane_registry
		command_env.panes:unbind_agent_pane_by_pane(8901)
		notes_proj.duplicate_keys["11"] = true
		toasts = {}
		pick_calls = {}
		pick_selector = function(items: { any }, opts: any)
			if opts.placeholder == "选择目标看板" then
				for _, it in ipairs(items) do
					if it.label == "Notes" then
						return it
					end
				end
			end
			for _, it in ipairs(items) do
				if it.task and it.task.id == "11" then
					return it
				end
			end
			return nil
		end
		registered["link-task"].run(make_cx())
		equal(toasts[#toasts].kind, "error", "FM-07: duplicate Task ID blocks link-task writeback")
		equal(command_env.panes.linked_task_by_pane[8901], nil, "FM-07: failed writeback does NOT bind pane_registry")
		equal(command_env.panes.live_panes[sid_3:lower()], nil, "FM-07: failed writeback does NOT register live_panes")
		notes_proj.duplicate_keys["11"] = nil

		-- 8. FM-04: 远程 SSH 窗格、非 omp 窗格与非 agent 终端窗格触发 -> 弹 info Toast 中止
		focused_pane = { pane = 8902, host = "remote-box", kind = "agent", cwd = tmp_api_wt, program = "omp" }
		toasts = {}
		pick_calls = {}
		registered["link-task"].run(make_cx())
		equal(#pick_calls, 0, "FM-04: remote SSH agent pane aborted")
		equal(toasts[#toasts].kind, "info", "FM-04: remote SSH pane emits info toast")

		focused_pane = { pane = 8903, kind = "terminal", cwd = tmp_api_wt, program = "/bin/zsh" }
		toasts = {}
		pick_calls = {}
		registered["link-task"].run(make_cx())
		equal(#pick_calls, 0, "FM-04: plain terminal pane aborted")
		equal(toasts[#toasts].kind, "info", "FM-04: plain terminal pane emits info toast")
	end)

	command_env.cached_home = prev_home
	state.projects_by_pid = prev_projects_pid
	state.projects_by_root = prev_projects_root
	command_env.panes.omp_agent_panes = prev_omp_panes
	command_env.panes.live_panes = prev_live_panes
	command_env.panes.pane_session_ids = prev_pane_session_ids
	command_env.panes.linked_task_by_pane = prev_linked_task_by_pane
	command_env.set_hooks(prev_hooks)
	pcall(tern.fs.remove, tmp_base)

	if not ok_run then
		error(run_err, 0)
	end
end)

test("空 omp 窗格先进入 working 再落盘 omp_session_file 时，尾随重探自动刷新出新建/关联任务按钮", function()
	local prev_projects_pid = state.projects_by_pid
	local prev_projects_root = state.projects_by_root
	local prev_omp_panes = command_env.panes.omp_agent_panes
	local prev_live_panes = command_env.panes.live_panes
	local prev_pane_session_ids = command_env.panes.pane_session_ids
	local prev_linked_task_by_pane = command_env.panes.linked_task_by_pane
	local prev_hooks = command_env.get_hooks()

	local tmp_base = "/tmp/tern-board-working-probe-" .. tostring(math.floor(os.clock() * 1e6))
	local proj_root = tmp_base .. "/repo"
	local sess_dir = tmp_base .. "/sessions"
	tern.fs.mkdir(proj_root)
	tern.fs.mkdir(sess_dir)

	local sid = "77777777-8888-9999-aaaa-bbbbbbbbbbbb"
	local sess_file = sess_dir .. "/2026-12-26T21-30-00Z_" .. sid .. ".jsonl"

	local now = 1000
	local inspect_calls = 0
	local scheduled_timers: { { ms: number, fn: (WindowCx?) -> () } } = {}

	local pane_9701: any = {
		pane = 9701,
		tab = 71,
		kind = "agent",
		cwd = proj_root,
		program = "omp",
		title = "omp",
	}
	local tabs_list: { any } = {
		{ id = 71, pane = 9701, cwd = proj_root, color = nil },
	}
	local fake_cx: any = {
		agents = {
			list = function()
				return {
					{ pane = 9701, command = "omp", cwd = proj_root, state = "idle" },
				}
			end,
		},
		session = {
			focused = function()
				return 9701
			end,
			pane = function(_self: any, p: number)
				return if p == 9701 then pane_9701 else nil
			end,
			panes = function()
				return { pane_9701 }
			end,
			tabs = function()
				return tabs_list
			end,
			set_tab_color = function(_self: any, _tab_id: number, _color: string?) end,
		},
	}

	local ok_run, run_err = pcall(function()
		local cfg: config.BoardConfig = {
			root = proj_root,
			pid = "working-probe-1",
			name = "working-probe",
			scan_paths = { proj_root },
			inbox_path = proj_root .. "/TASKS.md",
			scan_interval_ms = 60000,
			agent_cwd = proj_root,
		}
		local proj = state.new_project_state(cfg, tmp_base .. "/data")
		proj.last_scan_ms = 1
		state.projects_by_pid = { [cfg.pid] = proj }
		state.projects_by_root = { [proj_root] = proj }
		command_env.panes.omp_agent_panes = {}
		command_env.panes.live_panes = {}
		command_env.panes.pane_session_ids = {}
		command_env.panes.linked_task_by_pane = {}
		agent_probe.forget_agent_pane_probe(9701)

		command_env.set_hooks({
			register_or_refresh_project = function()
				return proj, nil
			end,
			run_project_scan = function() end,
			resolve_active_project = function()
				return proj
			end,
			now_ms = function()
				return now
			end,
			timer = function(ms: number, fn: (WindowCx?) -> ())
				table.insert(scheduled_timers, { ms = ms, fn = fn })
			end,
			process_run = function(argv: { string }, _opts: any, cb: any)
				if argv[2] == "inspect" then
					inspect_calls += 1
					cb({
						status = 0,
						stdout = tern.json.encode({
							panes = {
								{
									pane = 9701,
									omp_session_file = sess_file,
								},
							},
						}),
						stderr = "",
						timed_out = false,
					}, fake_cx)
				end
			end,
		} :: any)

		-- 1. 聚焦空 omp 窗格：omp_session_file 尚未落盘 -> 隐藏状态栏按钮与 MD Board: 关联任务
		orchestrator.on_focus({ pane = 9701, tab = 71 } :: any, fake_cx)
		equal(inspect_calls, 1, "on_focus probes empty omp pane once")
		equal(command_env.panes.pane_session_ids[9701], nil, "no session id before file exists")
		equal(
			status.format_status_segments(
				pane_9701,
				state.projects_by_pid,
				command_env.panes.omp_agent_panes,
				command_env.panes.linked_task_by_pane,
				state.worktree_index,
				command_env.panes.pane_session_ids
			),
			nil,
			"status bar hides add/link buttons before session file is persisted"
		)
		equal(
			status.is_unlinked_agent_pane_command_available(
				pane_9701,
				state.projects_by_pid,
				command_env.panes.omp_agent_panes,
				command_env.panes.linked_task_by_pane,
				state.worktree_index,
				command_env.panes.pane_session_ids
			),
			false,
			"link-task command hidden before session file is persisted"
		)

		-- 2. 200ms 后用户发送首条消息进入 working：即时探测被 1s 节流跳过，但排入尾随重探定时器
		now = 1200
		scheduled_timers = {}
		orchestrator.on_agent_state({ pane = 9701, old = "idle", new = "working" } :: any, fake_cx)
		equal(inspect_calls, 1, "immediate probe within 1s throttle is skipped")
		equal(#scheduled_timers, 1, "working state schedules trailing retry timer")
		equal(scheduled_timers[1].ms, const.WORKING_SESSION_PROBE_RETRY_MS, "retry interval matches WORKING_SESSION_PROBE_RETRY_MS")

		-- 3. 第一次尾随重探：文件仍未落盘 -> 探测一次并继续排下一次重探，按钮保持隐藏
		now = 2200
		local first_retry = scheduled_timers[1].fn
		scheduled_timers = {}
		first_retry(fake_cx)
		equal(inspect_calls, 2, "first trailing retry runs tern inspect")
		equal(command_env.panes.pane_session_ids[9701], nil, "still no session id before file written")
		equal(#scheduled_timers, 1, "schedules next retry when still missing session file")

		-- 4. 会话文件落盘，下一次尾随重探立即捕获 session_id 并露出「新建任务」「关联任务」
		tern.fs.write(sess_file, '{"type":"session","id":"' .. sid .. '"}\n')
		now = 3200
		local second_retry = scheduled_timers[1].fn
		scheduled_timers = {}
		second_retry(fake_cx)
		equal(inspect_calls, 3, "second trailing retry observes persisted session file")
		equal(command_env.panes.pane_session_ids[9701], sid, "pane_session_ids updated once file is on disk")
		equal(#scheduled_timers, 0, "stops trailing retries once session id is captured")

		local segs = status.format_status_segments(
			pane_9701,
			state.projects_by_pid,
			command_env.panes.omp_agent_panes,
			command_env.panes.linked_task_by_pane,
			state.worktree_index,
			command_env.panes.pane_session_ids
		)
		assert(segs ~= nil and #segs == 2, "status bar now shows 新建任务 + 关联任务")
		equal((segs :: any)[1].text, "新建任务", "segment 1 is 新建任务")
		equal((segs :: any)[2].text, "关联任务", "segment 2 is 关联任务")
		equal(
			status.is_unlinked_agent_pane_command_available(
				pane_9701,
				state.projects_by_pid,
				command_env.panes.omp_agent_panes,
				command_env.panes.linked_task_by_pane,
				state.worktree_index,
				command_env.panes.pane_session_ids
			),
			true,
			"link-task command becomes available once session file is persisted"
		)

		-- 5. 短耗时回合（< 1s 内落盘并 working -> idle）：离开 working 时强制重探（绕过 1s 节流）并立即捕获 session_id
		pcall(tern.fs.remove, sess_file)
		command_env.panes:set_pane_session_id(9701, nil)
		now = 4500
		scheduled_timers = {}
		orchestrator.on_agent_state({ pane = 9701, old = "idle", new = "working" } :: any, fake_cx)
		equal(#scheduled_timers, 1, "retry scheduled on working without session file")
		local short_turn_retry = scheduled_timers[1].fn
		-- 200ms 后文件落盘并结束回合（< 1s 节流窗口内）
		now = 4700
		tern.fs.write(sess_file, '{"type":"session","id":"' .. sid .. '"}\n')
		local calls_before_leave = inspect_calls
		orchestrator.on_agent_state({ pane = 9701, old = "working", new = "idle" } :: any, fake_cx)
		equal(inspect_calls, calls_before_leave + 1, "leaving working forces probe even within 1s throttle")
		equal(command_env.panes.pane_session_ids[9701], sid, "short turn captures session id on working -> idle")
		-- 已被清空的尾随定时器不再重复探测
		scheduled_timers = {}
		now = 5500
		short_turn_retry(fake_cx)
		equal(inspect_calls, calls_before_leave + 1, "captured session cancels pending trailing retry")
		equal(#scheduled_timers, 0, "no further retry scheduled after capture")

		-- 6. 离开 working 时文件仍未落盘 -> 保留最后一次尾随检查且不再续排；exited 立即取消
		pcall(tern.fs.remove, sess_file)
		command_env.panes:set_pane_session_id(9701, nil)
		now = 7000
		scheduled_timers = {}
		orchestrator.on_agent_state({ pane = 9701, old = "idle", new = "working" } :: any, fake_cx)
		equal(#scheduled_timers, 1, "retry scheduled for final-attempt test")
		local final_retry = scheduled_timers[1].fn
		now = 7200
		orchestrator.on_agent_state({ pane = 9701, old = "working", new = "idle" } :: any, fake_cx)
		local calls_after_leave = inspect_calls
		scheduled_timers = {}
		now = 8000
		final_retry(fake_cx)
		equal(inspect_calls, calls_after_leave + 1, "final trailing retry runs once after leaving working without session")
		equal(#scheduled_timers, 0, "final trailing retry does not reschedule")

		now = 9500
		scheduled_timers = {}
		orchestrator.on_agent_state({ pane = 9701, old = "idle", new = "working" } :: any, fake_cx)
		equal(#scheduled_timers, 1, "retry scheduled before exited")
		local exited_retry = scheduled_timers[1].fn
		orchestrator.on_agent_state({ pane = 9701, old = "working", new = "exited" } :: any, fake_cx)
		local calls_after_exit = inspect_calls
		scheduled_timers = {}
		now = 10500
		exited_retry(fake_cx)
		equal(inspect_calls, calls_after_exit, "exited immediately cancels trailing retry")
		equal(#scheduled_timers, 0, "exited does not reschedule")
	end)

	agent_probe.forget_agent_pane_probe(9701)
	orchestrator.on_pane_closed({ pane = 9701 } :: any, fake_cx)
	state.projects_by_pid = prev_projects_pid
	state.projects_by_root = prev_projects_root
	command_env.panes.omp_agent_panes = prev_omp_panes
	command_env.panes.live_panes = prev_live_panes
	command_env.panes.pane_session_ids = prev_pane_session_ids
	command_env.panes.linked_task_by_pane = prev_linked_task_by_pane
	command_env.set_hooks(prev_hooks)
	pcall(tern.fs.remove, tmp_base)

	if not ok_run then
		error(run_err, 0)
	end
end)

return cases
