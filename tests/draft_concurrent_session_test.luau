--!strict
-- SM05 并发会话捕获竞态、跨 Session 探测与 Linked_Untitled 受控纠偏回归测试。

local agent_probe = require("../lib/infra/agent/agent_probe")
local command_env = require("../lib/infra/host/command_env")
local commands = require("../lib/adapter/commands")
local config = require("../lib/domain/config")
local draft = require("../lib/app/draft")
local omp = require("../lib/infra/agent/omp")
local source_sync = require("../lib/app/source_sync")
local state = require("../lib/domain/state")
local task_body = require("../lib/domain/task_body")
local task_format = require("../lib/domain/task_format")

local cases = 0

local function equal(actual: any, expected: any, msg: string)
	if actual ~= expected then
		error(string.format("%s: expected '%s', got '%s'", msg, tostring(expected), tostring(actual)), 2)
	end
end

local function test(name: string, fn: () -> ())
	cases += 1
	local ok, err = pcall(fn)
	if not ok then
		error(name .. " FAILED: " .. tostring(err), 2)
	end
end

test("omp.find_new_session_file respects allow_fallback=false and only returns marker matches", function()
	local sdir = "/tmp/fake-omp-allow-fallback"
	local sid_no_marker = "01a296ff-35c5-7326-8f1d-773b390a538c"
	local sid_with_marker = "01a296fe-46d9-721d-9e4e-fb7e5b39ac22"
	local fname_no_marker = "2026-12-21T05-07-17-573Z_" .. sid_no_marker .. ".jsonl"
	local fname_with_marker = "2026-12-21T05-06-16-409Z_" .. sid_with_marker .. ".jsonl"
	local files = { fname_no_marker }
	local contents: { [string]: string } = {
		[sdir .. "/" .. fname_no_marker] = '{"type":"title","v":1,"title":"创建 MR"}\n{"type":"session","id":"'
			.. sid_no_marker
			.. '"}\n',
		[sdir .. "/" .. fname_with_marker] = '{"type":"session","id":"'
			.. sid_with_marker
			.. '"}\n{"type":"message","text":"🆔 A360"}\n',
	}
	local fs_list = function(_d: string): { string }
		return files
	end
	local fs_read = function(p: string): string
		return contents[p] or ""
	end

	-- allow_fallback = false MUST NOT return markerless file
	local none_found = omp.find_new_session_file(sdir, {}, "A360", fs_list, fs_read, tern.json.decode, false)
	equal(none_found, nil, "allow_fallback=false skips markerless file")

	-- Default allow_fallback (nil) still returns fallback for compatibility
	local fb_found = omp.find_new_session_file(sdir, {}, "A360", fs_list, fs_read, tern.json.decode)
	assert(fb_found ~= nil, "default allow_fallback returns fallback")
	if fb_found then
		equal(fb_found.session_id, sid_no_marker, "fallback returned markerless session")
		equal(fb_found.matched_by_marker, false, "matched_by_marker is false on fallback")
	end

	-- Once a file with explicit marker appears, allow_fallback=false matches it
	table.insert(files, fname_with_marker)
	local marker_found = omp.find_new_session_file(sdir, {}, "A360", fs_list, fs_read, tern.json.decode, false)
	assert(marker_found ~= nil, "allow_fallback=false returns marker match")
	if marker_found then
		equal(marker_found.session_id, sid_with_marker, "matched session carrying task marker")
		equal(marker_found.matched_by_marker, true, "matched_by_marker is true")
	end

	-- Numeric task ID "1" MUST NOT false-match a session whose marker is "🆔 10"
	local sid_num10 = "01a296fe-46d9-721d-9e4e-fb7e5b39ac33"
	local fname_num10 = "2026-12-21T05-08-00-000Z_" .. sid_num10 .. ".jsonl"
	contents[sdir .. "/" .. fname_num10] = '{"type":"session","id":"'
		.. sid_num10
		.. '"}\n{"type":"message","text":"🆔 10"}\n'
	table.insert(files, fname_num10)
	local no_prefix_false_match = omp.find_new_session_file(sdir, {}, "1", fs_list, fs_read, tern.json.decode, false)
	equal(no_prefix_false_match, nil, "numeric task ID '1' must not match '🆔 10'")
end)

test("task_body.replace_session_link_id supports overwrite_title for misbound session correction", function()
	local wrong_sid = "01a296ff-35c5-7326-8f1d-773b390a538c"
	local real_sid = "01a296fe-46d9-721d-9e4e-fb7e5b39ac22"
	local body = "💬 " .. wrong_sid .. " 创建 MR"

	-- Default (overwrite_title nil/false): preserves existing title (continuation migration contract)
	local kept_body, ok_kept = task_body.replace_session_link_id(body, wrong_sid, real_sid, "新标题")
	equal(ok_kept, true, "default replace succeeded")
	equal(kept_body, "💬 " .. real_sid .. " 创建 MR", "default preserves existing non-empty title")

	-- overwrite_title = true with new title: replaces both ID and title
	local replaced_body, ok_rep = task_body.replace_session_link_id(body, wrong_sid, real_sid, "改造维护队列WQ查询逻辑", true)
	equal(ok_rep, true, "overwrite_title replace succeeded")
	equal(replaced_body, "💬 " .. real_sid .. " 改造维护队列WQ查询逻辑", "overwrite_title replaces wrong title")

	-- overwrite_title = true with nil title: clears wrong title so untitled real session can heal cleanly
	local cleared_body, ok_clr = task_body.replace_session_link_id(body, wrong_sid, real_sid, nil, true)
	equal(ok_clr, true, "overwrite_title nil replace succeeded")
	equal(cleared_body, "💬 " .. real_sid, "overwrite_title=true with nil clears stale wrong title")
end)

test("SM05 slow first write + concurrent fast pane in same cwd never steals sibling session when probe_pane_session is active", function()
	local tmp_root = "/tmp/tern-board-concurrent-race-" .. tostring(os.time()) .. "-" .. tostring(math.random(1000, 9999))
	local session_dir = tmp_root .. "/sessions"
	local notes_dir = tmp_root .. "/notes"
	local note_path = notes_dir .. "/tasks.md"
	tern.fs.mkdir(tmp_root)
	tern.fs.mkdir(tmp_root .. "/.tern")
	tern.fs.mkdir(session_dir)
	tern.fs.mkdir(notes_dir)
	tern.fs.write(
		tmp_root .. "/.tern/board.json",
		tern.json.encode({
			agent = { cwd = tmp_root },
			sync = {
				scan_paths = { notes_dir },
				inbox_path = note_path,
			},
		}, true)
	)
	tern.fs.write(note_path, "- [/] 维护队列改成不分页 🆔 A360\n")

	local cfg = config.load_config(tmp_root, "/tmp", tern.fs.read, tern.json.decode)
	assert(cfg ~= nil, "config loaded")
	local proj = state.new_project_state(cfg :: any)
	local parsed = task_format.parse_source_tasks(
		tern.fs.read(note_path),
		note_path,
		(cfg :: any).default_tag_key,
		(cfg :: any).exclude_tag_keys
	)
	source_sync.commit_full_scan(proj, parsed, proj.epoch)
	state.register_project(proj)

	local slow_pane = 9701
	local fast_pane = 9702
	local slow_sid = "01a296fe-46d9-721d-9e4e-fb7e5b39ac22"
	local fast_sid = "01a296ff-35c5-7326-8f1d-773b390a538c"
	local slow_file = session_dir .. "/2026-12-21T05-06-16-409Z_" .. slow_sid .. ".jsonl"
	local fast_file = session_dir .. "/2026-12-21T05-07-17-573Z_" .. fast_sid .. ".jsonl"

	local timers: { { ms: number, fn: (any) -> () } } = {}
	local probe_calls = 0
	local linked_records: { { pane: number, sid: string, title: string? } } = {}

	local mgr = draft.new_manager({
		host = {
			fs_list = tern.fs.list,
			fs_read = tern.fs.read,
			process_run = nil,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function(ms: number, fn: (any) -> ())
				table.insert(timers, { ms = ms, fn = fn })
			end,
			paste_to_pane = function(_p: number, _t: string, cx: any, cb: (boolean, any) -> ())
				cb(true, cx)
			end,
			is_pane_ready = function()
				return true, true
			end,
			probe_pane_session = function(_pane_id: number, _cx: any)
				probe_calls += 1
			end,
		},
		on_agent_session_linked = function(card, linked_sid, title, pane_id, link_cx)
			table.insert(linked_records, { pane = pane_id, sid = linked_sid, title = title })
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
		draft_manager = mgr :: any,
	})

	local frozen = mgr:snapshot_candidate_dirs({ session_dir })
	mgr:register_draft({
		pane = slow_pane,
		card = { proj = proj, id_key = "a360", task_id = "A360" },
		agent_cwd = tmp_root,
		candidate_dirs = { session_dir },
		prompt = "",
		before_by_dir = frozen,
		defer_paste = true,
	}, nil)

	-- 1. Slow pane enters working (Discovering); its own .jsonl is NOT on disk yet.
	local bg_cx = {
		session = {
			-- Simulate user having switched to another Tern session (slow_pane not in active session panes)
			panes = function()
				return {}
			end,
			tabs = function()
				return {}
			end,
		},
	} :: any
	mgr:on_agent_state({ pane = slow_pane, old = "idle", new = "working" }, bg_cx)
	equal(probe_calls, 1, "entering Discovering immediately triggers pane-scoped probe")

	-- 2. Concurrent fast pane writes its markerless .jsonl first ("创建MR").
	tern.fs.write(
		fast_file,
		'{"type":"title","v":1,"title":"创建 MR"}\n{"type":"session","id":"' .. fast_sid .. '","cwd":"' .. tmp_root .. '"}\n'
	)
	local first_poll = timers[#timers]
	first_poll.fn(bg_cx)
	equal(#linked_records, 0, "directory poll MUST NOT steal sibling fast pane markerless .jsonl")
	equal(tern.fs.read(note_path):find(fast_sid, 1, true), nil, "source note not polluted by sibling session")
	assert(probe_calls >= 2, "poll tick keeps probing pane-scoped inspect")

	-- 3. Inspect snapshot sees fast_pane owns fast_file while slow_pane still has nil -> still not linked.
	agent_probe.apply_inspect_panes_snapshot(
		bg_cx,
		{
			{ pane = fast_pane, omp_session_file = fast_file },
			{ pane = slow_pane, omp_session_file = nil },
		},
		tern.fs.exists,
		slow_pane
	)
	equal(#linked_records, 0, "inspect reporting sibling pane file never links slow_pane")

	-- 4. Slow pane finally flushes its own .jsonl and inspect reports it (even from a background Tern session).
	tern.fs.write(
		slow_file,
		'{"type":"title","v":1,"title":"改造维护队列WQ查询逻辑"}\n{"type":"session","id":"' .. slow_sid .. '","cwd":"' .. tmp_root .. '"}\n'
	)
	agent_probe.apply_inspect_panes_snapshot(
		bg_cx,
		{
			{ pane = fast_pane, omp_session_file = fast_file },
			{ pane = slow_pane, omp_session_file = slow_file },
		},
		tern.fs.exists,
		slow_pane
	)
	equal(#linked_records, 1, "slow_pane linked once its own omp_session_file lands")
	equal(linked_records[1].sid, slow_sid, "linked exact slow_pane session ID")
	assert(
		tern.fs.read(note_path):find("💬 " .. slow_sid .. " 改造维护队列WQ查询逻辑", 1, true) ~= nil,
		"source note updated with exact session link"
	)

	command_env.panes:unbind_agent_pane_by_pane(slow_pane)
	command_env.panes:clear_omp_agent_pane(slow_pane)
	commands.forget_agent_pane_probe(slow_pane)
	state.projects_by_pid[proj.cfg.pid] = nil
	state.projects_by_root[proj.cfg.root] = nil
	if prev_hooks then
		command_env.set_hooks(prev_hooks)
	end
	pcall(tern.fs.remove, tmp_root)
end)

test("SM05 Linked_Untitled directory guess self-corrects when on_pane_session_file reports authoritative different session", function()
	local sdir = "/tmp/fake-omp-correction"
	local wrong_sid = "11111111-2222-3333-4444-555555555555"
	local real_sid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
	local wrong_fname = "2026-12-21T05-07-17-573Z_" .. wrong_sid .. ".jsonl"
	local real_fname = "2026-12-21T05-06-16-409Z_" .. real_sid .. ".jsonl"
	local wrong_path = sdir .. "/" .. wrong_fname
	local real_path = sdir .. "/" .. real_fname

	local dir_files: { string } = {}
	local contents: { [string]: string } = {}
	local timers: { { ms: number, fn: (any) -> () } } = {}
	local linked_log: { string } = {}
	local corrected_log: { { old_sid: string, new_sid: string, title: string? } } = {}
	local title_log: { { sid: string, title: string } } = {}

	local mgr = draft.new_manager({
		host = {
			fs_list = function()
				return dir_files
			end,
			fs_read = function(p: string)
				return contents[p] or ""
			end,
			process_run = nil,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function(ms: number, fn: (any) -> ())
				table.insert(timers, { ms = ms, fn = fn })
			end,
			paste_to_pane = function(_p, _t, cx, cb)
				cb(true, cx)
			end,
			is_pane_ready = function()
				return true, true
			end,
		},
		on_agent_session_linked = function(_card, sid)
			table.insert(linked_log, sid)
		end,
		on_agent_session_corrected = function(_card, old_sid, new_sid, title)
			table.insert(corrected_log, { old_sid = old_sid, new_sid = new_sid, title = title })
		end,
		on_title_updated = function(_card, sid, title)
			table.insert(title_log, { sid = sid, title = title })
		end,
	})

	local frozen = mgr:snapshot_candidate_dirs({ sdir })
	mgr:register_draft({
		pane = 8801,
		card = { proj = {}, id_key = "a360", task_id = "A360" },
		agent_cwd = "/tmp/ws",
		candidate_dirs = { sdir },
		prompt = "",
		before_by_dir = frozen,
		defer_paste = true,
	}, nil)

	-- Fallback mode (no probe_pane_session) guesses wrong_fname into Linked_Untitled
	mgr:on_agent_state({ pane = 8801, old = "idle", new = "working" }, nil)
	table.insert(dir_files, wrong_fname)
	contents[wrong_path] = '{"type":"session","id":"' .. wrong_sid .. '"}\n'
	timers[#timers].fn(nil)
	equal(#linked_log, 1, "fallback linked wrong_sid into Linked_Untitled")
	equal(linked_log[1], wrong_sid, "initial guess was wrong_sid")

	-- Authoritative inspect now reports pane 8801 actually owns real_path (still untitled)
	table.insert(dir_files, real_fname)
	contents[real_path] = '{"type":"session","id":"' .. real_sid .. '"}\n'
	local did_correct = mgr:on_pane_session_file(8801, real_path, nil)
	equal(did_correct, true, "on_pane_session_file corrected directory-guessed Linked_Untitled entry")
	equal(#corrected_log, 1, "on_agent_session_corrected invoked once")
	equal(corrected_log[1].old_sid, wrong_sid, "old_sid passed to correction callback")
	equal(corrected_log[1].new_sid, real_sid, "new_sid passed to correction callback")

	-- Subsequent stray different file MUST NOT overwrite an inspect-verified Linked_Untitled entry
	local stray_sid = "99999999-8888-7777-6666-555555555555"
	local stray_path = sdir .. "/2026-12-21T05-08-00-000Z_" .. stray_sid .. ".jsonl"
	contents[stray_path] = '{"type":"session","id":"' .. stray_sid .. '"}\n'
	equal(mgr:on_pane_session_file(8801, stray_path, nil), false, "inspect-verified entry refuses second overwrite")
	equal(#corrected_log, 1, "no second correction triggered")

	-- Title heal reads from real_path (not wrong_path)
	contents[wrong_path] = '{"type":"title","v":1,"title":"创建 MR"}\n{"type":"session","id":"' .. wrong_sid .. '"}\n'
	contents[real_path] = '{"type":"title","v":1,"title":"改造维护队列WQ查询逻辑"}\n{"type":"session","id":"' .. real_sid .. '"}\n'
	mgr:on_title({ pane = 8801, title = "ignored" }, nil)
	equal(#title_log, 1, "title healed after correction")
	equal(title_log[1].sid, real_sid, "title healed against real_sid")
	equal(title_log[1].title, "改造维护队列WQ查询逻辑", "title read from real_path")

	-- Released wrong_fname can still be claimed by another draft pane (e.g. pane 8802)
	mgr:register_draft({
		pane = 8802,
		card = { proj = {}, id_key = "a361", task_id = "A361" },
		agent_cwd = "/tmp/ws",
		candidate_dirs = { sdir },
		prompt = "",
		before_by_dir = { [sdir] = {} },
		defer_paste = true,
	}, nil)
	mgr:on_agent_state({ pane = 8802, old = "idle", new = "working" }, nil)
	equal(mgr:on_pane_session_file(8802, wrong_path, nil), true, "released wrong_fname is claimable by its real owner pane")
end)

test("SM05 observe_pane_session_file excludes sibling pane files even in fallback mode without probe_pane_session", function()
	local sdir = "/tmp/fake-omp-observe-exclude"
	local sibling_sid = "12121212-3434-5656-7878-909090909090"
	local own_sid = "abababab-cdcd-efef-0101-232323232323"
	local sibling_fname = "2026-12-21T05-07-17-573Z_" .. sibling_sid .. ".jsonl"
	local own_fname = "2026-12-21T05-06-16-409Z_" .. own_sid .. ".jsonl"

	local dir_files = { sibling_fname }
	local contents: { [string]: string } = {
		[sdir .. "/" .. sibling_fname] = '{"type":"session","id":"' .. sibling_sid .. '"}\n',
		[sdir .. "/" .. own_fname] = '{"type":"session","id":"' .. own_sid .. '"}\n',
	}
	local timers: { { ms: number, fn: (any) -> () } } = {}
	local linked_sid: string? = nil

	local mgr = draft.new_manager({
		host = {
			fs_list = function()
				return dir_files
			end,
			fs_read = function(p: string)
				return contents[p] or ""
			end,
			process_run = nil,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function(ms: number, fn: (any) -> ())
				table.insert(timers, { ms = ms, fn = fn })
			end,
			paste_to_pane = function(_p, _t, cx, cb)
				cb(true, cx)
			end,
			is_pane_ready = function()
				return true, true
			end,
		},
		on_agent_session_linked = function(_card, sid)
			linked_sid = sid
		end,
		on_title_updated = function() end,
	})

	mgr:register_draft({
		pane = 8901,
		card = { proj = {}, id_key = "a362", task_id = "A362" },
		agent_cwd = "/tmp/ws",
		candidate_dirs = { sdir },
		prompt = "",
		before_by_dir = { [sdir] = {} },
		defer_paste = true,
	}, nil)

	-- Inspect observed sibling pane 8902 owns sibling_fname
	mgr:observe_pane_session_file(8902, sdir .. "/" .. sibling_fname)
	mgr:on_agent_state({ pane = 8901, old = "idle", new = "working" }, nil)
	timers[#timers].fn(nil)
	equal(linked_sid, nil, "fallback poll skips file observed on sibling pane 8902")

	table.insert(dir_files, own_fname)
	timers[#timers].fn(nil)
	equal(linked_sid, own_sid, "fallback poll claims pane 8901 own file once it appears")
end)

test("R-23: agent_probe preserves pending session bind across async writeback and skips continuation probe", function()
	local repo_dir = "/tmp/r23-probe-repo"
	local sdir = "/tmp/r23-probe-sessions"
	local sid = "01a30000-1111-7222-8333-444455556666"
	local sfile = sdir .. "/2026-12-22T10-00-00-000Z_" .. sid .. ".jsonl"

	local cfg: config.BoardConfig = {
		root = repo_dir,
		pid = "r23probe-12345678",
		name = "r23probe",
		scan_paths = { repo_dir .. "/notes" },
		inbox_path = repo_dir .. "/notes/inbox.md",
		scan_interval_ms = 60000,
		agent_cwd = repo_dir,
	}
	local proj = state.new_project_state(cfg, repo_dir .. "/data")

	local prev_projects = state.projects_by_pid
	local prev_hooks = command_env.get_hooks()
	local prev_ports = command_env.get_app_ports()
	state.projects_by_pid = { [cfg.pid] = proj }
	command_env.panes:reset()
	agent_probe.forget_agent_pane_probe(9051)

	local now_clock = 5000
	local async_writeback_landed = false
	local head_continuation_calls = 0
	local should_link_on_first_inspect = true

	local fake_cx: any = {
		session = {
			panes = function()
				return {
					{ pane = 9051, kind = "agent", cwd = repo_dir, tab = 1 },
				}
			end,
			pane = function(_self: any, p: number)
				if p == 9051 then
					return { pane = 9051, kind = "agent", cwd = repo_dir, tab = 1 }
				end
				return nil
			end,
			tabs = function()
				return { { id = 1, panes = { 9051 } } }
			end,
		},
		layout = {
			color_tab = function() end,
		},
	}

	command_env.set_app_ports({
		collect_linked_session_ids = function()
			if async_writeback_landed then
				return { [sid:lower()] = true }, { [sid:lower()] = "A500" }
			end
			return {}, {}
		end,
		mutate_card = prev_ports.mutate_card,
		mutate_card_async = prev_ports.mutate_card_async,
		build_omp_start_command = prev_ports.build_omp_start_command,
		kv_get = prev_ports.kv_get,
	})

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		now_ms = function()
			return now_clock
		end,
		process_run = function(argv: { string }, _opts: any, cb: any)
			if argv[1] == "head" then
				head_continuation_calls += 1
			end
			cb({ status = 1, stdout = "", stderr = "", timed_out = false }, fake_cx)
		end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
			on_pane_session_file = function(_self: any, pane_id: number, _sf: string, cx: any): boolean
				if should_link_on_first_inspect and pane_id == 9051 then
					should_link_on_first_inspect = false
					-- 模拟异步 Host RPC 尚未更新 linked_sessions 时，on_agent_session_linked 先完成窗格预绑定
					command_env.bind_agent_pane_and_sync(cx, sid, 9051, "A500")
					return true
				end
				return false
			end,
		},
	})

	command_env.panes.omp_agent_panes[9051] = true

	-- 1. 首次 inspect：`on_pane_session_file` 返回 true，尽管 owner 仍为 nil，绝不能抹掉 A500 或跑 continuation 迁移
	agent_probe.apply_inspect_panes_snapshot(
		fake_cx,
		{ { pane = 9051, omp_session_file = sfile } },
		function(p: string)
			return p == sfile
		end,
		9051
	)
	equal(command_env.panes.linked_task_by_pane[9051], "A500", "linked_task_by_pane preserved right after on_pane_session_file=true")
	equal(head_continuation_calls, 0, "skipped try_migrate_continuation_session on freshly bound session")

	-- 2. 异步 RPC 仍在途（+500ms 宽限期内）：再次 inspect 及 revalidate_linked_agent_panes 均不得清零 A500
	now_clock = 5500
	agent_probe.apply_inspect_panes_snapshot(
		fake_cx,
		{ { pane = 9051, omp_session_file = sfile } },
		function(p: string)
			return p == sfile
		end,
		9051
	)
	equal(command_env.panes.linked_task_by_pane[9051], "A500", "second inspect within pending grace keeps A500")
	equal(head_continuation_calls, 0, "second inspect within pending grace still skips continuation probe")

	agent_probe.revalidate_linked_agent_panes(fake_cx)
	equal(command_env.panes.linked_task_by_pane[9051], "A500", "revalidate_linked_agent_panes respects pending bind grace")

	-- 3. 异步写回落盘后复验：确认关联稳定并释放 pending grace；若此后用户主动解绑会话则立即清零
	async_writeback_landed = true
	agent_probe.revalidate_linked_agent_panes(fake_cx)
	equal(command_env.panes.linked_task_by_pane[9051], "A500", "confirmed owner keeps A500")
	equal(command_env.panes:has_pending_session_bind(9051, now_clock), false, "pending grace cleared once owner confirmed")

	async_writeback_landed = false
	agent_probe.revalidate_linked_agent_panes(fake_cx)
	equal(command_env.panes.linked_task_by_pane[9051], nil, "subsequent explicit unlink clears linked_task_by_pane immediately")

	command_env.panes:reset()
	command_env.set_app_ports(prev_ports)
	if prev_hooks then
		command_env.set_hooks(prev_hooks)
	end
	state.projects_by_pid = prev_projects
end)

test("R-23: Linked_Untitled heals final title via detached fs_read probe on exited/closed while clearing KV immediately", function()
	equal((draft :: any).get_default_agent_sessions, nil, "dead draft.get_default_agent_sessions export removed")
	local sdir = "/tmp/r23-detached-final-title"
	local sid1 = "11112222-3333-4444-5555-666677778881"
	local sid2 = "11112222-3333-4444-5555-666677778882"
	local fname1 = "2026-12-22T11-00-01-000Z_" .. sid1 .. ".jsonl"
	local fname2 = "2026-12-22T11-00-02-000Z_" .. sid2 .. ".jsonl"
	local path1 = sdir .. "/" .. fname1
	local path2 = sdir .. "/" .. fname2

	local contents: { [string]: string } = {
		[path1] = '{"type":"session","id":"' .. sid1 .. '"}\n',
		[path2] = '{"type":"session","id":"' .. sid2 .. '"}\n',
	}
	local proc_calls = 0
	local exit_reads = 0
	local count_exit_reads = false
	local persisted_kv: any = "uninitialized"
	local healed_titles: { { id_key: string, sid: string, title: string, branch: string? } } = {}

	local mgr = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function(p: string)
				if count_exit_reads then
					exit_reads += 1
				end
				return contents[p] or ""
			end,
			process_run = function(_argv: { string }, _opts: any, _cb: any)
				proc_calls += 1
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 2000
			end,
			timer = function() end,
			paste_to_pane = function(_p, _t, cx, cb)
				cb(true, cx)
			end,
			is_pane_ready = function()
				return true, true
			end,
		},
		serialize_card_project = function(_p: any)
			return "r23pid", "/tmp/r23root"
		end,
		on_persisted_drafts_changed = function(records)
			persisted_kv = records
		end,
		on_agent_session_linked = function() end,
		on_title_updated = function(card, sid, title, _cx, wt_branch)
			table.insert(healed_titles, {
				id_key = card.id_key,
				sid = sid,
				title = title,
				branch = wt_branch,
			})
		end,
	})

	-- 注册两个无标题会话并推进至 Linked_Untitled
	mgr:register_draft({
		pane = 9101,
		card = { proj = {}, id_key = "t1", task_id = "T1", worktree_branch = "wt-a" },
		agent_cwd = "/tmp/r23root",
		candidate_dirs = { sdir },
		prompt = "",
		worktree_branch = "wt-a",
		before_by_dir = { [sdir] = {} },
		defer_paste = true,
	}, nil)
	mgr:on_agent_state({ pane = 9101, old = "idle", new = "working" }, nil)
	equal(mgr:on_pane_session_file(9101, path1, nil), true, "pane 9101 entered Linked_Untitled")

	mgr:register_draft({
		pane = 9102,
		card = { proj = {}, id_key = "t2", task_id = "T2" },
		agent_cwd = "/tmp/r23root",
		candidate_dirs = { sdir },
		prompt = "",
		before_by_dir = { [sdir] = {} },
		defer_paste = true,
	}, nil)
	mgr:on_agent_state({ pane = 9102, old = "idle", new = "working" }, nil)
	equal(mgr:on_pane_session_file(9102, path2, nil), true, "pane 9102 entered Linked_Untitled")
	assert(type(persisted_kv) == "table", "both Linked_Untitled entries persisted in KV while alive")

	-- 退出前标题已落盘；Pane 9101 连续收到 on_agent_finished("exited") 与 on_agent_state("exited")，仅触发一次探测
	contents[path1] = '{"type":"title","v":1,"title":"快速单轮执行标题"}\n'
	contents[path2] = '{"type":"title","v":1,"title":"退出前落盘标题"}\n'
	count_exit_reads = true
	mgr:on_agent_finished({ pane = 9101, result = "exited" }, nil)
	mgr:on_agent_state({ pane = 9101, old = "working", new = "exited" }, nil)
	mgr:on_agent_state({ pane = 9102, old = "working", new = "exited" }, nil)

	-- 常驻内存与持久化 KV 已立即清空，零外部 head 进程，且每个窗格仅发起一次脱离探测并自愈标题
	equal(persisted_kv, nil, "persisted KV cleared immediately on agent exit")
	equal(proc_calls, 0, "zero external head processes spawned")
	equal(exit_reads, 2, "exactly one detached fs_read probe per exited Linked_Untitled pane")
	equal(#healed_titles, 2, "both detached probes healed titles when pane entries were removed")
	equal(healed_titles[1].id_key, "t1", "1st healed card id_key")
	equal(healed_titles[1].sid, sid1, "1st healed session id")
	equal(healed_titles[1].title, "快速单轮执行标题", "1st healed title")
	equal(healed_titles[1].branch, "wt-a", "1st healed worktree_branch preserved")
	equal(healed_titles[2].id_key, "t2", "2nd healed card id_key")
	equal(healed_titles[2].sid, sid2, "2nd healed session id")
	equal(healed_titles[2].title, "退出前落盘标题", "2nd healed title")
end)

return cases
