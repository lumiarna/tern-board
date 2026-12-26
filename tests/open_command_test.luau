--!strict
-- Layer 4 合并后 `open` 命令（`MD Board: 打开看板`）单元测试：
-- 1. 已配置项目：当前 session 无看板 -> 打开 `board.main` Block（`how = "tab"`）并触发扫描；
-- 2. 已配置项目：当前 session 已有同项目看板 -> `layout:focus(existing)` 不重复打开，按需触发扫描；
-- 3. 仅其他 session 打开了看板 -> 不跨 session 复用，在当前 session 新开 `board.main` Tab；
-- 4. 未配置 `.tern/mdboard.json`：依然打开 `board.main` 呈现配置指引空态，绝不自动生成 `{}\n` 或 `TASKS.md`，不触发扫描；
-- 5. 已存在 `.tern/mdboard.json` 但缺少 `sync.scan_paths` 或 `sync.inbox_path`：
--    - 缺少 `scan_paths` 时打开看板但不触发扫描，不创建 `TASKS.md`；
--    - 仅缺少 `inbox_path`（`scan_paths` 有效）时打开看板并允许只读扫描，不创建 `TASKS.md`。

local command_env = require("../lib/infra/host/command_env")
local commands = require("../lib/adapter/commands")
local config = require("../lib/domain/config")
local const = require("../lib/domain/const")
local path_util = require("../lib/domain/path_util")
local state = require("../lib/domain/state")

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

local registered: { [string]: any } = {}
commands.register(function(def: any)
	registered[def.id] = def
end)
assert(registered["open"] ~= nil, "open command registered")
equal(registered["open-organizer"], nil, "open-organizer command removed after merge")

local TMP_BASE = "/tmp/tern-board-open-command-test"
local seq = 0

local function make_temp_dir(tag: string): string
	seq += 1
	local dir = TMP_BASE .. "/" .. tag .. "-" .. tostring(seq)
	pcall(tern.fs.remove, dir)
	pcall(tern.fs.mkdir, TMP_BASE)
	pcall(tern.fs.mkdir, dir)
	return dir
end

type Calls = {
	blocks: { { kind: string, args: { string }, how: string? } },
	focused: { number },
	toasts: { { level: string, title: string, detail: string } },
}

local function make_cx(panes: { any }, focused_id: number, sessions: { any }?): (any, Calls)
	local calls: Calls = { blocks = {}, focused = {}, toasts = {} }
	local cx: any = {}
	cx.session = {
		focused = function()
			return focused_id
		end,
		panes = function()
			return panes
		end,
		pane = function(_self: any, id: number)
			for _, p in ipairs(panes) do
				if p.pane == id then
					return p
				end
			end
			return nil
		end,
		tab_of = function(_self: any, id: number)
			for _, p in ipairs(panes) do
				if p.pane == id then
					return p.tab
				end
			end
			return nil
		end,
		sessions = function()
			return sessions or { { id = 1, name = "current", current = true, locked = false, tabs = { 1, 2 } } }
		end,
		tabs = function()
			return {}
		end,
	}
	cx.new_block = function(_self: any, kind: string, args: { string }, how: string?)
		table.insert(calls.blocks, { kind = kind, args = args, how = how })
		return 900
	end
	cx.layout = {
		focus = function(_self: any, pane: number)
			table.insert(calls.focused, pane)
		end,
	}
	cx.toast = function(_self: any, level: string, title: string, detail: string)
		table.insert(calls.toasts, { level = level, title = title, detail = detail })
	end
	return cx, calls
end

local function make_configured_project(root: string, opts: { scan_paths: { string }?, inbox_path: string?, scan_paths_error: string?, inbox_path_error: string? }?): state.ProjectState
	local norm_root = path_util.normalize(root)
	local cfg: config.BoardConfig = {
		root = norm_root,
		pid = path_util.compute_pid(norm_root),
		name = path_util.basename(norm_root),
		scan_paths = if opts and opts.scan_paths ~= nil then opts.scan_paths else { norm_root .. "/notes" },
		inbox_path = if opts and opts.inbox_path ~= nil then opts.inbox_path else norm_root .. "/notes/Inbox.md",
		scan_interval_ms = 60000,
		agent_cwd = norm_root,
		exclude_tag_keys = {},
		tag_sessions = {},
		tag_labels = {},
		invalid_tags = {},
		scan_paths_error = if opts then opts.scan_paths_error else nil,
		inbox_path_error = if opts then opts.inbox_path_error else nil,
	}
	return state.new_project_state(cfg, norm_root .. "/data")
end

test("open opens board.main block in a new tab and triggers scan for configured project", function()
	local root = make_temp_dir("fresh")
	local proj = make_configured_project(root)
	local scan_calls = 0

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function()
			scan_calls += 1
		end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
		},
	})

	local panes = {
		{ pane = 1, tab = 1, kind = "terminal", cwd = root },
	}
	local cx, calls = make_cx(panes, 1)
	registered["open"].run(cx)

	equal(#calls.blocks, 1, "new_block called once")
	equal(calls.blocks[1].kind, const.BOARD_BLOCK_KIND, "opens board.main block")
	equal(calls.blocks[1].args[1], path_util.normalize(root), "passes normalized project root")
	equal(calls.blocks[1].how, "tab", "opens in new tab")
	equal(#calls.focused, 0, "no focus call on fresh open")
	equal(scan_calls, 1, "triggers scan when config.can_scan is true")
	equal(tern.fs.exists(root .. "/TASKS.md"), false, "never creates TASKS.md")

	pcall(tern.fs.remove, root)
end)

test("open focuses existing board.main pane in current session without opening duplicate", function()
	local root = make_temp_dir("focus")
	local proj = make_configured_project(root)
	local scan_calls = 0

	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function()
			scan_calls += 1
		end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
		},
	})

	local panes = {
		{ pane = 1, tab = 1, kind = "terminal", cwd = root },
		{ pane = 2, tab = 2, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = root, title = "Board" },
		{ pane = 3, tab = 2, kind = "terminal", cwd = root },
	}
	local cx, calls = make_cx(panes, 1)
	registered["open"].run(cx)

	equal(#calls.blocks, 0, "does not open duplicate board.main block")
	equal(#calls.focused, 1, "layout:focus called once")
	equal(calls.focused[1], 2, "focused existing board.main pane")
	equal(scan_calls, 1, "refreshes scan on focus")

	pcall(tern.fs.remove, root)
end)

test("open ignores board.main in another session and opens a new tab in current session", function()
	local root = make_temp_dir("other-session")
	local proj = make_configured_project(root)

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
		},
	})

	local panes = {
		{ pane = 1, tab = 1, kind = "terminal", cwd = root },
		{ pane = 2, tab = 20, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = root, title = "Board" },
	}
	local sessions = {
		{ id = 1, name = "current", current = true, locked = false, tabs = { 1 } },
		{ id = 2, name = "other", current = false, locked = false, tabs = { 20 } },
	}
	local cx, calls = make_cx(panes, 1, sessions)
	registered["open"].run(cx)

	equal(#calls.focused, 0, "does not focus board in another session")
	equal(#calls.blocks, 1, "opens new board.main block in current session")
	equal(calls.blocks[1].kind, const.BOARD_BLOCK_KIND, "block kind is board.main")
	equal(calls.blocks[1].how, "tab", "requests how='tab'")

	pcall(tern.fs.remove, root)
end)

test("open without .tern/mdboard.json opens config guidance empty state and never creates board.json or TASKS.md", function()
	local root = make_temp_dir("unconfigured")
	local scan_calls = 0
	local register_calls = 0

	command_env.set_hooks({
		register_or_refresh_project = function()
			register_calls += 1
			return nil, "missing config"
		end,
		resolve_active_project = function()
			return nil
		end,
		run_project_scan = function()
			scan_calls += 1
		end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
		},
	})

	local panes = {
		{ pane = 1, tab = 1, kind = "terminal", cwd = root },
	}
	local cx, calls = make_cx(panes, 1)
	registered["open"].run(cx)

	equal(#calls.blocks, 1, "still opens board.main block for config guidance")
	equal(calls.blocks[1].kind, const.BOARD_BLOCK_KIND, "opens board.main block")
	equal(calls.blocks[1].args[1], path_util.normalize(root), "passes start_dir root")
	equal(register_calls, 0, "does not attempt register when .tern/mdboard.json is absent")
	equal(scan_calls, 0, "does not trigger scan when unconfigured")
	equal(tern.fs.exists(root .. "/.tern/mdboard.json"), false, "never auto-creates .tern/mdboard.json")
	equal(tern.fs.exists(root .. "/TASKS.md"), false, "never auto-creates TASKS.md")

	pcall(tern.fs.remove, root)
end)

test("open with incomplete .tern/mdboard.json (missing scan_paths or inbox_path) opens guidance and respects can_scan gate", function()
	-- Case 1a: .tern/mdboard.json 仅有 inbox_path（无 scan_paths）-> 允许扫描 inbox_path、不自动生成 TASKS.md
	local root_inbox_only = make_temp_dir("inbox-only")
	tern.fs.mkdir(root_inbox_only .. "/.tern")
	tern.fs.write(root_inbox_only .. "/.tern/mdboard.json", '{"sync":{"inbox_path":"notes/Inbox.md"}}\n')

	local cfg_inbox_only = config.load_config(root_inbox_only, "/tmp", tern.fs.read, tern.json.decode)
	assert(cfg_inbox_only ~= nil, "load_config returns valid BoardConfig for inbox_path-only")
	equal(config.can_scan(cfg_inbox_only :: config.BoardConfig), true, "can_scan is true with valid inbox_path alone")
	local proj_inbox_only = state.new_project_state(cfg_inbox_only :: config.BoardConfig, root_inbox_only .. "/data")

	local scan_calls_1a = 0
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj_inbox_only, nil
		end,
		resolve_active_project = function()
			return nil
		end,
		run_project_scan = function()
			scan_calls_1a += 1
		end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
		},
	})

	local cx1a, calls1a = make_cx({ { pane = 1, tab = 1, kind = "terminal", cwd = root_inbox_only } }, 1)
	registered["open"].run(cx1a)
	equal(#calls1a.blocks, 1, "opens board.main when inbox_path is configured")
	equal(scan_calls_1a, 1, "triggers scan for inbox_path-only config")
	equal(tern.fs.exists(root_inbox_only .. "/TASKS.md"), false, "does not create TASKS.md")
	pcall(tern.fs.remove, root_inbox_only)

	-- Case 1b: .tern/mdboard.json 既无 scan_paths 也无 inbox_path -> 打开看板、跳过扫描、不生成 TASKS.md
	local root_no_scan = make_temp_dir("missing-scan")
	tern.fs.mkdir(root_no_scan .. "/.tern")
	tern.fs.write(root_no_scan .. "/.tern/mdboard.json", '{"sync":{}}\n')

	local cfg_no_scan = config.load_config(root_no_scan, "/tmp", tern.fs.read, tern.json.decode)
	assert(cfg_no_scan ~= nil, "load_config returns BoardConfig with error metadata")
	equal(config.can_scan(cfg_no_scan :: config.BoardConfig), false, "can_scan is false without scan_paths or inbox_path")
	local proj_no_scan = state.new_project_state(cfg_no_scan :: config.BoardConfig, root_no_scan .. "/data")

	local scan_calls_1 = 0
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj_no_scan, nil
		end,
		resolve_active_project = function()
			return nil
		end,
		run_project_scan = function()
			scan_calls_1 += 1
		end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
		},
	})

	local cx1, calls1 = make_cx({ { pane = 1, tab = 1, kind = "terminal", cwd = root_no_scan } }, 1)
	registered["open"].run(cx1)
	equal(#calls1.blocks, 1, "opens board.main when scan targets missing")
	equal(scan_calls_1, 0, "skips scan when can_scan is false")
	equal(tern.fs.exists(root_no_scan .. "/TASKS.md"), false, "does not create TASKS.md")

	-- Case 2: .tern/mdboard.json 仅有 scan_paths 但缺少 inbox_path -> 打开看板并允许只读扫描，不生成 TASKS.md
	local root_no_inbox = make_temp_dir("missing-inbox")
	tern.fs.mkdir(root_no_inbox .. "/.tern")
	tern.fs.write(root_no_inbox .. "/.tern/mdboard.json", '{"sync":{"scan_paths":["notes/"]}}\n')

	local cfg_no_inbox = config.load_config(root_no_inbox, "/tmp", tern.fs.read, tern.json.decode)
	assert(cfg_no_inbox ~= nil, "load_config returns BoardConfig when inbox_path missing")
	equal(config.can_scan(cfg_no_inbox :: config.BoardConfig), true, "can_scan is true with valid scan_paths")
	equal(config.can_create_task(cfg_no_inbox :: config.BoardConfig), false, "can_create_task is false without inbox_path")
	local proj_no_inbox = state.new_project_state(cfg_no_inbox :: config.BoardConfig, root_no_inbox .. "/data")

	local scan_calls_2 = 0
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj_no_inbox, nil
		end,
		resolve_active_project = function()
			return nil
		end,
		run_project_scan = function()
			scan_calls_2 += 1
		end,
		draft_manager = {
			snapshot_candidate_dirs = function()
				return {}
			end,
			register_draft = function() end,
		},
	})

	local cx2, calls2 = make_cx({ { pane = 1, tab = 1, kind = "terminal", cwd = root_no_inbox } }, 1)
	registered["open"].run(cx2)
	equal(#calls2.blocks, 1, "opens board.main when inbox_path missing")
	equal(scan_calls_2, 1, "triggers read-only scan when scan_paths valid")
	equal(tern.fs.exists(root_no_inbox .. "/TASKS.md"), false, "does not create TASKS.md")

	pcall(tern.fs.remove, root_no_scan)
	pcall(tern.fs.remove, root_no_inbox)
end)

return cases
