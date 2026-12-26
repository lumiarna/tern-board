--!strict
-- Layer 2 核心域测试：`config`、`id_allocator`、`store`、`status`：
-- 1. 核心不变量 1：严格检查 `<cwd>/.tern/mdboard.json`（零父目录回溯、无配置不自动建空文件）
-- 2. `sync.scan_paths` 与 `sync.inbox_path` 双必填配置门禁、`effective_scan_targets` 去重合并
-- 3. `sync.exclude_tags`、`agent.tag_sessions` 与 Task-Board 通配符/层级标签匹配
-- 4. `id_allocator` 全局单调分配与 `store`（JSON 损坏 `.corrupt` 隔离、父目录守卫）
-- 5. `status` 状态栏（Agent 窗格联动按钮、看板 Block 零底部状态栏段）与 Tab 泳道着色规划

local command_env = require("../lib/infra/host/command_env")
local config = require("../lib/domain/config")
local id_allocator = require("../lib/domain/id_allocator")
local state = require("../lib/domain/state")
local status = require("../lib/domain/status")
local store = require("../lib/infra/fs/store")
local text = require("../lib/domain/text")
local worktree_index = require("../lib/domain/worktree_index")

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

-- 1. 核心不变量 1：严格检查 `<cwd>/.tern/mdboard.json`，绝不向父目录回溯
test("find_project_root 仅检查当前目录 .tern/mdboard.json 且绝不回溯父目录", function()
	local existing: { [string]: boolean } = {
		["/Users/test/Workspace/repo/.tern/mdboard.json"] = true,
	}
	local function fs_exists(p: string): boolean
		return existing[p] == true
	end

	equal(
		config.find_project_root("/Users/test/Workspace/repo", fs_exists),
		"/Users/test/Workspace/repo",
		"exact repo root matches"
	)
	equal(
		config.find_project_root("/Users/test/Workspace/repo/packages/sub", fs_exists),
		nil,
		"subdirectory does not climb to parent repo"
	)
	equal(
		config.find_project_root("/Users/test/Workspace/repo/.worktrunk/worktrees/feat-a", fs_exists),
		nil,
		"worktree directory does not climb to parent repo"
	)
end)

-- 2. `sync.*` 与 `agent.*` 正常解析与 `effective_scan_targets` 去重合并
test("load_config 正常解析双必填配置、合并去重 effective_scan_targets 与 agent.tag_sessions", function()
	local cfg, err = config.load_config(
		"/Users/test/Workspace/tern-board",
		"/Users/test",
		function(_p: string): string
			return "{}"
		end,
		function(_t: string): any
			return {
				sync = {
					scan_paths = { "~/Notes/Tasks/", "docs/tasks.md", "~/Notes/Tasks" },
					inbox_path = "~/Notes/Inbox.md",
					default_tag = "#tern-board",
					scan_interval = "2m",
				},
				agent = {
					cwd = "~/Workspace/tern-board",
					tag_sessions = {
						["#API"] = {
							session = "api-service",
							cwd = "~/Workspace/api-service",
						},
					},
				},
			}
		end
	)
	equal(err, nil, "load_config error is nil")
	assert(cfg ~= nil, "cfg is non-nil")
	if cfg then
		equal(#cfg.scan_paths, 2, "duplicate scan_paths deduplicated to 2")
		equal(cfg.scan_paths[1], "/Users/test/Notes/Tasks", "tilde scan_path expanded")
		equal(cfg.scan_paths[2], "/Users/test/Workspace/tern-board/docs/tasks.md", "relative scan_path expanded")
		equal(cfg.inbox_path, "/Users/test/Notes/Inbox.md", "sync.inbox_path expanded")
		equal(cfg.scan_paths_error, nil, "scan_paths_error nil")
		equal(cfg.inbox_path_error, nil, "inbox_path_error nil")
		equal(cfg.config_error, nil, "config_error nil")
		equal(config.can_scan(cfg), true, "can_scan true")
		equal(config.can_create_task(cfg), true, "can_create_task true")
		equal(config.is_valid_config(cfg), true, "is_valid_config true")

		-- effective_scan_targets 隐式合并 inbox_path
		local targets = config.effective_scan_targets(cfg)
		equal(#targets, 3, "effective_scan_targets appends distinct inbox_path")
		equal(targets[3], "/Users/test/Notes/Inbox.md", "inbox_path appended as target 3")

		-- 当 inbox_path 已在 scan_paths 中时去重不重复添加
		local cfg_dup = table.clone(cfg)
		cfg_dup.inbox_path = "/Users/test/Workspace/tern-board/docs/tasks.md"
		local dedup_targets = config.effective_scan_targets(cfg_dup)
		equal(#dedup_targets, 2, "effective_scan_targets deduplicates inbox_path already in scan_paths")

		equal(cfg.default_tag_key, "tern-board", "sync.default_tag key normalized")
		equal(cfg.default_tag_label, "tern-board", "sync.default_tag label normalized")
		equal(cfg.scan_interval_ms, 120000, "sync.scan_interval 2m = 120000ms")
		equal(cfg.agent_cwd, "/Users/test/Workspace/tern-board", "agent.cwd expanded")
		local ts = cfg.tag_sessions and cfg.tag_sessions["api"]
		assert(ts ~= nil, "#API tag_session entry present")
		if ts then
			equal(ts.session, "api-service", "tag_session name")
			equal(ts.cwd, "/Users/test/Workspace/api-service", "tag_session cwd")
		end
		assert(
			cfg.default_tag_conflict_warning ~= nil and cfg.default_tag_conflict_warning:find("agent.tag_sessions", 1, true) ~= nil,
			"load_config records default_tag vs tag_sessions conflict warning without blocking scan"
		)
		local found_conflict_warn = false
		for _, w in ipairs(cfg.warnings or {}) do
			if w:find("agent.tag_sessions", 1, true) ~= nil and w:find("sync.default_tag", 1, true) ~= nil then
				found_conflict_warn = true
				break
			end
		end
		equal(found_conflict_warn, true, "conflict warning appended to cfg.warnings")
	end
end)

-- 3. 双必填配置门禁：缺失/空 scan_paths、缺失/非法 inbox_path（非 .md / 目录路径）
test("load_config 双必填配置门禁对缺失或非法 scan_paths 与 inbox_path 生成结构化错误", function()
	local function load_raw(raw_tbl: any): config.BoardConfig
		local cfg, err = config.load_config(
			"/Users/test/Workspace/tern-board",
			"/Users/test",
			function(_p: string): string
				return "{}"
			end,
			function(_t: string): any
				return raw_tbl
			end
		)
		equal(err, nil, "load_config returns BoardConfig instead of fatal err")
		assert(cfg ~= nil, "BoardConfig is non-nil")
		return cfg :: config.BoardConfig
	end

	-- 3a. 完全缺失 sync 段
	local cfg_empty = load_raw({})
	assert(cfg_empty.scan_paths_error ~= nil, "missing sync sets scan_paths_error")
	assert(cfg_empty.inbox_path_error ~= nil, "missing sync sets inbox_path_error")
	assert(cfg_empty.config_error ~= nil, "missing sync sets config_error")
	equal(config.can_scan(cfg_empty), false, "can_scan false when missing")
	equal(config.can_create_task(cfg_empty), false, "can_create_task false when missing")
	equal(config.is_valid_config(cfg_empty), false, "is_valid_config false when missing")

	-- 3b. scan_paths 为空数组，inbox_path 合法 -> 允许仅扫描 inbox_path，配置整体有效
	local cfg_empty_scan = load_raw({
		sync = {
			scan_paths = {},
			inbox_path = "~/Vault/Inbox.md",
		},
	})
	equal(cfg_empty_scan.scan_paths_error, nil, "empty scan_paths allowed when inbox_path valid")
	equal(cfg_empty_scan.inbox_path_error, nil, "valid inbox_path has nil inbox_path_error")
	equal(cfg_empty_scan.config_error, nil, "config_error nil when inbox_path valid")
	equal(config.can_scan(cfg_empty_scan), true, "can_scan true via inbox_path when scan_paths empty")
	equal(config.can_create_task(cfg_empty_scan), true, "can_create_task true when inbox_path valid")
	equal(config.is_valid_config(cfg_empty_scan), true, "is_valid_config true when inbox_path valid")
	local targets_inbox_only = config.effective_scan_targets(cfg_empty_scan)
	equal(#targets_inbox_only, 1, "effective_scan_targets falls back to inbox_path")
	equal(targets_inbox_only[1], "/Users/test/Vault/Inbox.md", "effective_scan_targets contains expanded inbox_path")

	-- 3c. inbox_path 非 .md 扩展名被拦截
	local cfg_non_md = load_raw({
		sync = {
			scan_paths = { "~/Vault/Tasks" },
			inbox_path = "~/Vault/inbox.txt",
		},
	})
	assert(
		cfg_non_md.inbox_path_error ~= nil and cfg_non_md.inbox_path_error:find(".md", 1, true) ~= nil,
		"non-.md inbox_path rejected"
	)
	equal(config.can_create_task(cfg_non_md), false, "can_create_task false for non-.md")

	-- 3d. inbox_path 为目录路径（尾随 /）被拦截
	local cfg_dir = load_raw({
		sync = {
			scan_paths = { "~/Vault/Tasks" },
			inbox_path = "~/Vault/Inbox/",
		},
	})
	assert(
		cfg_dir.inbox_path_error ~= nil and cfg_dir.inbox_path_error:find("directory", 1, true) ~= nil,
		"directory inbox_path rejected"
	)
	equal(config.can_create_task(cfg_dir), false, "can_create_task false for directory path")

	-- 3e. configs_equal 能感知 config_error / inbox_path_error 变化
	equal(config.configs_equal(cfg_dir, cfg_non_md), false, "configs_equal detects different inbox_path_error")
end)

-- 4. ensure_project_initialized 不再自动创建空 `{}` 或 `TASKS.md`
test("ensure_project_initialized 无 .tern/mdboard.json 时返回明确错误且不写入任何文件", function()
	local existing: { [string]: boolean } = {
		["/Users/test/Workspace/existing-proj"] = true,
		["/Users/test/Workspace/existing-proj/.tern/mdboard.json"] = true,
		["/Users/test/Workspace/new-proj"] = true,
	}
	local mkdir_calls = 0
	local write_calls = 0
	local cb: config.AutoInitCallbacks = {
		fs_exists = function(p: string): boolean
			return existing[p] == true
		end,
		fs_mkdir = function(_p: string)
			mkdir_calls += 1
		end,
		fs_write = function(_p: string, _c: string)
			write_calls += 1
		end,
	}

	-- 已存在 .tern/mdboard.json 直接命中
	local ok_res = config.ensure_project_initialized("/Users/test/Workspace/existing-proj", "/Users/test", cb)
	equal(ok_res.root, "/Users/test/Workspace/existing-proj", "existing project root returned")
	equal(ok_res.created_config, false, "created_config is false")
	equal(ok_res.error, nil, "no error for existing project")

	-- 未配置 .tern/mdboard.json 拒绝自动建文件并返回错误
	local miss_res = config.ensure_project_initialized("/Users/test/Workspace/new-proj", "/Users/test", cb)
	equal(miss_res.root, nil, "unconfigured dir returns root = nil")
	equal(miss_res.created_config, false, "created_config stays false")
	assert(
		miss_res.error ~= nil and miss_res.error:find("board.json", 1, true) ~= nil,
		"unconfigured dir returns guidance error mentioning board.json"
	)
	equal(mkdir_calls, 0, "does not auto mkdir")
	equal(write_calls, 0, "does not auto write empty {} or TASKS.md")

	-- $HOME 与根目录同样拒绝
	local home_res = config.ensure_project_initialized("/Users/test", "/Users/test", cb)
	equal(home_res.root, nil, "$HOME rejected")
	assert(home_res.error ~= nil, "$HOME returns error")
end)

-- 5. `match_tag_filter`（Task-Board 层级 `#tag/...` 与 `*` 通配符）
test("match_tag_filter 支持精确、层级 #tag/sub 与 * 通配符匹配", function()
	equal(text.match_tag_filter("tern-board", { "tern-board" }), true, "exact tag match")
	equal(text.match_tag_filter("#tern-board", { "Tern-Board/v2/ui" }), true, "hierarchical child tag match")
	equal(text.match_tag_filter("tern-board", { "tern-board2" }), false, "prefix without slash does not match")
	equal(text.match_tag_filter("tern-board", { "other/tern-board" }), false, "different root tag does not match")

	equal(text.match_tag_filter("tern*", { "tern-board" }), true, "trailing wildcard matches >=1 suffix chars")
	equal(text.match_tag_filter("tern*", { "tern" }), false, "trailing wildcard * (.+) does not match 0 suffix chars")
	equal(text.match_tag_filter("*board", { "my-board" }), true, "leading wildcard matches")
	equal(text.match_tag_filter("*board", { "board" }), false, "leading wildcard * (.+) does not match 0 prefix chars")
	equal(text.match_tag_filter("dev/*/frontend", { "dev/team-a/frontend" }), true, "middle wildcard matches")
	equal(text.match_tag_filter("dev/*/frontend", { "dev/team-a/backend" }), false, "non-matching wildcard rejected")
end)

-- 6. `id_allocator` 与 `store`（全局单调 ID 分配、持久化端口、JSON 损坏备份与父目录守卫）
test("id_allocator 与 store 支持全局单调 ID 分配、.corrupt 隔离与父目录守卫", function()
	-- parse_next_id / format_next_id 边界值
	equal(id_allocator.parse_next_id(nil), 1, "nil raw parses to 1")
	equal(id_allocator.parse_next_id(""), 1, "empty raw parses to 1")
	equal(id_allocator.parse_next_id("0"), 1, "0 clamps to 1")
	equal(id_allocator.parse_next_id("abc"), 1, "garbage parses to 1")
	equal(id_allocator.parse_next_id("  42\n"), 42, "valid integer with whitespace parsed")
	equal(id_allocator.format_next_id(42), "42\n", "format_next_id appends newline")
	equal(id_allocator.format_next_id(0), "1\n", "format_next_id clamps <1 to 1")

	local files: { [string]: string } = {
		["/data/settings.json"] = "{ invalid json",
	}
	local existing_dirs: { [string]: boolean } = {
		["/vault"] = true,
	}
	local warnings: { string } = {}
	local ops: store.FsOps = {
		exists = function(p: string): boolean
			return files[p] ~= nil or existing_dirs[p] == true
		end,
		list = function(p: string): { string }
			if existing_dirs[p] then
				return {}
			end
			error("not a dir")
		end,
		read = function(p: string): string
			if files[p] == nil then
				error("not found")
			end
			return files[p]
		end,
		write = function(p: string, c: string)
			files[p] = c
		end,
		mkdir = function(p: string)
			existing_dirs[p] = true
		end,
		json_encode = tern.json.encode,
		json_decode = tern.json.decode,
		warn = function(m: string)
			table.insert(warnings, m)
		end,
	}

	-- store.read_json 损坏 JSON 备份到 .corrupt
	local bad_val, bad_err = store.read_json("/data/settings.json", nil, ops)
	equal(bad_val, nil, "corrupt json returns nil")
	assert(bad_err ~= nil, "corrupt json returns error")
	equal(files["/data/settings.json.corrupt"], "{ invalid json", ".corrupt backup written")
	equal(#warnings, 1, "warning logged for corrupt JSON")

	-- store.write_json 与读取往返
	local ok_j, j_err = store.write_json("/data/valid.json", { hello = "world" }, ops)
	equal(ok_j, true, "write_json succeeded: " .. tostring(j_err))
	local reloaded, r_err = store.read_json("/data/valid.json", nil, ops)
	equal(r_err, nil, "read_json succeeded")
	assert(type(reloaded) == "table", "reloaded is table")
	equal((reloaded :: any).hello, "world", "json field preserved")
	equal((reloaded :: any).format, store.FORMAT, "format version stamped")

	-- store.write_text_existing_parent 父目录不存在时拒绝写入且不自动建目录（FM-4）
	local ok_missing_parent, mp_err = store.write_text_existing_parent("/vault/missing/Inbox.md", "- [ ] A\n", ops)
	equal(ok_missing_parent, false, "write_text_existing_parent fails when parent dir missing")
	assert(mp_err ~= nil, "missing parent returns error")
	equal(existing_dirs["/vault/missing"], nil, "write_text_existing_parent does not auto mkdir missing parent")
	equal(files["/vault/missing/Inbox.md"], nil, "file not created when parent missing")

	-- 父目录存在时允许创建新文件
	local ok_present_parent, pp_err = store.write_text_existing_parent("/vault/Inbox.md", "- [ ] A\n", ops)
	equal(ok_present_parent, true, "write_text_existing_parent succeeds when parent dir exists: " .. tostring(pp_err))
	equal(files["/vault/Inbox.md"], "- [ ] A\n", "Inbox.md written")

	-- id_allocator 通过 store.create_id_allocator_storage() 持久化 `<data>/next-id`
	local prev_storage = id_allocator.get_storage()
	id_allocator.set_storage(store.create_id_allocator_storage())
	local ok_alloc, alloc_err = pcall(function()
		local used: { [string]: boolean } = { ["1"] = true, ["2"] = true }
		local id1, key1 = id_allocator.allocate_global_id(used, "/data", ops)
		equal(id1, "3", "skipped 1 and 2 -> allocated 3")
		equal(key1, "3", "key is 3")
		equal(id_allocator.read_global_next_id("/data", ops), 4, "global next-id persisted as 4")
		equal(files["/data/next-id"], "4\n", "next-id file content is '4\\n'")

		-- 连续分配单调递增并跳过新占用的 4
		used["4"] = true
		local id2, key2 = id_allocator.allocate_global_id(used, "/data", ops)
		equal(id2, "5", "skipped 4 -> allocated 5")
		equal(key2, "5", "key is 5")
		equal(id_allocator.read_global_next_id("/data", ops), 6, "global next-id persisted as 6")
	end)
	id_allocator.set_storage(prev_storage)
	if not ok_alloc then
		error(alloc_err)
	end
end)

-- 7. `status` 状态栏（Agent 窗格联动按钮、Worktree 进度、精确目录归属与多项目匹配优先级）
test("status.format_status_segments 输出本地 omp Agent 窗格联动按钮并严格按当前目录解析项目", function()
	local proj = {
		cfg = {
			root = "/Users/test/Workspace/tern-board",
			pid = "ternboard-12345678",
			name = "tern-board",
			scan_paths = { "/Users/test/Vault/Tasks" },
			inbox_path = "/Users/test/Vault/Tasks/Inbox.md",
			scan_interval_ms = 300000,
			agent_cwd = "/Users/test/Workspace/tern-board",
		},
		scanner_state = "Idle",
		wt_state = "Wt_None",
		src_map = {
			a162 = { id = "A162", lane = "Doing" },
			a163 = { id = "A163", lane = "Done" },
		},
	}
	local by_pid = { [proj.cfg.pid] = proj }

	-- 精确项目根目录命中
	local resolved_root = status.resolve_project_for_pane(
		{ kind = "terminal", cwd = "/Users/test/Workspace/tern-board" },
		by_pid
	)
	equal(resolved_root, proj, "exact root cwd matches project")

	-- Worktree 或子目录绝不回溯命中外层项目
	local resolved_wt = status.resolve_project_for_pane(
		{ kind = "terminal", cwd = "/Users/test/Workspace/tern-board/.worktrunk/worktrees/A1" },
		by_pid
	)
	equal(resolved_wt, nil, "worktree cwd does not bind outer project")

	-- 普通文件/终端窗格不输出底部状态栏段
	equal(
		status.format_status_segments(
			{ kind = "terminal", cwd = "/Users/test/Workspace/tern-board" },
			by_pid
		),
		nil,
		"terminal pane emits nil status segments"
	)

	local notes_proj = {
		cfg = {
			root = "/Users/test/Notes",
			pid = "notes-87654321",
			name = "Notes",
			scan_paths = { "/Users/test/Notes/Tasks" },
			inbox_path = "/Users/test/Notes/Inbox.md",
			scan_interval_ms = 300000,
			agent_cwd = "/Users/test/Notes",
			tag_sessions = {
				["api"] = { session = "api-service", cwd = "/Users/test/Workspace/api-service" },
				["shared/*"] = { session = "shared", cwd = "/Users/test/Workspace/shared-repo" },
			},
			tag_labels = {
				["api"] = "#API",
				["shared/*"] = "#shared/*",
			},
		},
		scanner_state = "Idle",
		wt_state = "Wt_None",
		src_map = {},
	}
	local both_by_pid = {
		[proj.cfg.pid] = proj,
		[notes_proj.cfg.pid] = notes_proj,
	}
	local omp_cache = { [501] = true, [502] = false }
	local wt_idx = worktree_index.new()
	worktree_index.upsert(wt_idx, {
		path = "/Users/test/Workspace/tern-board.feat-x",
		main_root = "/Users/test/Workspace/tern-board",
		branch = "feat/x",
	})
	worktree_index.upsert(wt_idx, {
		path = "/Users/test/Worktrees/api-service-fix-1",
		main_root = "/Users/test/Workspace/api-service",
		branch = "fix/1",
	})

	local active_sessions = { [501] = "11111111-1111-1111-1111-111111111111" }

	-- 尚无落盘活跃会话文件的本地 omp Agent Pane 隐藏「新建任务」「关联任务」按钮与 link-task 命令
	equal(
		status.format_status_segments(
			{ pane = 501, kind = "agent", cwd = "/Users/test/Workspace/tern-board.feat-x", program = "/bin/zsh" },
			both_by_pid,
			omp_cache,
			nil,
			wt_idx,
			nil
		),
		nil,
		"omp Agent Pane without persisted session file hides status segments"
	)
	equal(
		status.format_status_segments(
			{ pane = 501, kind = "agent", cwd = "/Users/test/Workspace/tern-board.feat-x", program = "/bin/zsh" },
			both_by_pid,
			omp_cache,
			nil,
			wt_idx,
			{}
		),
		nil,
		"omp Agent Pane with empty session map hides status segments"
	)
	equal(
		status.is_unlinked_agent_pane_command_available(
			{ pane = 501, kind = "agent", cwd = "/Users/test/Workspace/tern-board.feat-x", program = "/bin/zsh" },
			both_by_pid,
			omp_cache,
			nil,
			wt_idx,
			{}
		),
		false,
		"omp pane without persisted session file disallows link-task"
	)

	-- 已有落盘活跃会话且未关联任务的本地 omp Agent Pane（位于任意兄弟目录 Worktree）依次输出「新建任务」「关联任务」两个按钮
	local agent_segs = status.format_status_segments(
		{ pane = 501, kind = "agent", cwd = "/Users/test/Workspace/tern-board.feat-x", program = "/bin/zsh" },
		both_by_pid,
		omp_cache,
		nil,
		wt_idx,
		active_sessions
	)
	assert(agent_segs ~= nil, "omp Agent Pane matching worktree cwd emits status segments")
	if agent_segs then
		equal(#agent_segs, 2, "unlinked omp Agent Pane emits 2 status segments")
		equal(agent_segs[1].text, "新建任务", "segment 1 text is 新建任务")
		equal(agent_segs[1].icon, "plus", "segment 1 icon is plus")
		equal(agent_segs[1].command, "plugin.mdboard.add-task", "segment 1 command")
		equal(agent_segs[2].text, "关联任务", "segment 2 text is 关联任务")
		equal(agent_segs[2].icon, "link", "segment 2 icon is link")
		equal(agent_segs[2].command, "plugin.mdboard.link-task", "segment 2 command")
	end
	equal(
		status.is_unlinked_agent_pane_command_available(
			{ pane = 501, kind = "agent", cwd = "/Users/test/Workspace/tern-board.feat-x", program = "/bin/zsh" },
			both_by_pid,
			omp_cache,
			nil,
			wt_idx,
			active_sessions
		),
		true,
		"unlinked matching omp pane with active session allows link-task"
	)
	equal(
		status.is_unlinked_agent_pane_command_available(
			{ pane = 501, kind = "agent", cwd = "/Users/test/Workspace/tern-board.feat-x", program = "/bin/zsh" },
			both_by_pid,
			omp_cache,
			{ [501] = "A162" },
			wt_idx,
			active_sessions
		),
		false,
		"linked omp pane disallows link-task"
	)
	equal(
		status.is_unlinked_agent_pane_command_available(
			{ pane = 502, kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "codex" },
			both_by_pid,
			omp_cache,
			nil,
			wt_idx,
			{ [502] = "22222222-2222-2222-2222-222222222222" }
		),
		false,
		"non-omp agent pane disallows link-task"
	)
	equal(
		status.is_unlinked_agent_pane_command_available(
			{ pane = 501, host = "remote", kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "omp" },
			both_by_pid,
			omp_cache,
			nil,
			wt_idx,
			active_sessions
		),
		false,
		"remote omp pane disallows link-task"
	)

	-- 已关联非 Done 任务的 omp Agent Pane 输出 3 个联动按钮
	local linked_segs = status.format_status_segments(
		{ pane = 501, kind = "agent", cwd = "/Users/test/Workspace/tern-board.feat-x", program = "/bin/zsh" },
		both_by_pid,
		omp_cache,
		{ [501] = "A162" },
		wt_idx
	)
	assert(linked_segs ~= nil, "linked omp Agent Pane emits status segments")
	if linked_segs then
		equal(#linked_segs, 3, "linked non-Done omp Agent Pane emits 3 status segments")
		equal(linked_segs[1].text, "编辑任务", "segment 1 is 编辑任务")
		equal(linked_segs[1].command, "plugin.mdboard.edit-task", "segment 1 command")
		equal(linked_segs[2].text, "新建 Worktree", "segment 2 is 新建 Worktree")
		equal(linked_segs[2].command, "plugin.mdboard.start-worktree", "segment 2 command")
		equal(linked_segs[3].text, "完成任务", "segment 3 is 完成任务")
		equal(linked_segs[3].command, "plugin.mdboard.complete-task", "segment 3 command")
	end

	-- Wt_Creating 进度禁用「新建 Worktree」按钮
	state.set_wt_state(proj :: any, "Wt_Creating", nil)
	state.set_wt_progress(proj :: any, "Preparing branch")
	local linked_creating_segs = status.format_status_segments(
		{ pane = 501, kind = "agent", cwd = "/Users/test/Workspace/tern-board.feat-x", program = "/bin/zsh" },
		both_by_pid,
		omp_cache,
		{ [501] = "A162" },
		wt_idx
	)
	assert(linked_creating_segs ~= nil, "linked creating segments returned")
	if linked_creating_segs then
		equal(#linked_creating_segs, 3, "still 3 segments while creating")
		equal(linked_creating_segs[2].text, "创建中: Preparing branch", "segment 2 shows creating progress")
		equal(linked_creating_segs[2].tone, "muted", "segment 2 muted while creating")
		equal(linked_creating_segs[2].command, nil, "segment 2 disabled while creating")
		equal(linked_creating_segs[3].command, "plugin.mdboard.complete-task", "segment 3 remains enabled")
	end

	-- Wt_Merging 进度禁用「完成任务」按钮
	state.set_wt_state(proj :: any, "Wt_Merging", nil)
	state.set_wt_progress(proj :: any, "Rebasing onto main")
	local linked_merging_segs = status.format_status_segments(
		{ pane = 501, kind = "agent", cwd = "/Users/test/Workspace/tern-board.feat-x", program = "/bin/zsh" },
		both_by_pid,
		omp_cache,
		{ [501] = "A162" },
		wt_idx
	)
	assert(linked_merging_segs ~= nil, "linked merging segments returned")
	if linked_merging_segs then
		equal(#linked_merging_segs, 3, "still 3 segments while merging")
		equal(linked_merging_segs[2].command, "plugin.mdboard.start-worktree", "segment 2 remains enabled")
		equal(linked_merging_segs[3].text, "合并中: Rebasing onto main", "segment 3 shows merge progress")
		equal(linked_merging_segs[3].tone, "muted", "segment 3 muted while merging")
		equal(linked_merging_segs[3].command, nil, "segment 3 disabled while merging")
	end
	state.set_wt_state(proj :: any, "Wt_None", nil)

	-- 已关联 Done 任务的 omp Agent Pane 仅保留「编辑任务」
	local linked_done_segs = status.format_status_segments(
		{ pane = 501, kind = "agent", cwd = "/Users/test/Workspace/tern-board.feat-x", program = "/bin/zsh" },
		both_by_pid,
		omp_cache,
		{ [501] = "A163" },
		wt_idx
	)
	assert(linked_done_segs ~= nil, "linked Done segments returned")
	if linked_done_segs then
		equal(#linked_done_segs, 1, "Done task hides Start worktree and Complete task")
		equal(linked_done_segs[1].text, "编辑任务", "Done task keeps 编辑任务")
	end

	-- tag_sessions cwd 匹配与 auto_tag 推导（支持任意外部目录 Worktree 与含 `/` 真实分支名）
	local m_api = config.match_agent_cwd_to_board(notes_proj.cfg :: any, "/Users/test/Worktrees/api-service-fix-1/src", wt_idx)
	equal(m_api.matched, true, "tag_sessions worktree cwd matches Notes board")
	equal(m_api.worktree_branch, "fix/1", "real git branch with slash extracted")
	equal(m_api.auto_tag, "API", "sole concrete tag_sessions entry yields auto_tag API")

	local m_wild = config.match_agent_cwd_to_board(notes_proj.cfg :: any, "/Users/test/Workspace/shared-repo")
	equal(m_wild.matched, true, "wildcard tag_sessions cwd matches Notes board")
	equal(m_wild.auto_tag, nil, "wildcard tag_sessions entry does NOT yield auto_tag")

	-- 排序优先级：cfg.root (1) > agent_cwd (2) > tag_sessions (3)
	local api_root_proj = {
		cfg = {
			root = "/Users/test/Workspace/api-service",
			pid = "apiservice-ffff0001",
			name = "api-service",
			agent_cwd = "/Users/test/Workspace/api-service",
		},
		scanner_state = "Idle",
		wt_state = "Wt_None",
	}
	local tag_hub_proj = {
		cfg = {
			root = "/Users/test/Notes/TagHub",
			pid = "taghub-00000001",
			name = "TagHub",
			agent_cwd = "/Users/test/Notes/TagHub",
			tag_sessions = {
				["api"] = { session = "api", cwd = "/Users/test/Workspace/api-service" },
			},
			tag_labels = { ["api"] = "#API" },
		},
		scanner_state = "Idle",
		wt_state = "Wt_None",
	}
	local agent_cwd_proj = {
		cfg = {
			root = "/Users/test/Notes/Hub",
			pid = "hub-00000002",
			name = "Hub",
			agent_cwd = "/Users/test/Workspace/api-service",
		},
		scanner_state = "Idle",
		wt_state = "Wt_None",
	}
	local multi_by_pid = {
		[tag_hub_proj.cfg.pid] = tag_hub_proj,
		[agent_cwd_proj.cfg.pid] = agent_cwd_proj,
		[api_root_proj.cfg.pid] = api_root_proj,
	}
	local ordered = status.match_projects_for_agent_cwd("/Users/test/Workspace/api-service", multi_by_pid)
	equal(#ordered, 3, "all 3 matching boards returned")
	equal(ordered[1].proj.cfg.name, "api-service", "cfg.root match ranks first despite larger pid")
	equal(ordered[1].match.match_rank, 1, "cfg.root match_rank is 1")
	equal(ordered[2].proj.cfg.name, "Hub", "agent_cwd match ranks second")
	equal(ordered[2].match.match_rank, 2, "agent_cwd match_rank is 2")
	equal(ordered[3].proj.cfg.name, "TagHub", "tag_sessions match ranks third")
	equal(ordered[3].match.match_rank, 3, "tag_sessions match_rank is 3")

	-- 非 omp、远程 SSH 与未注册目录均返回 nil
	equal(
		status.format_status_segments(
			{ pane = 502, kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "claude" },
			both_by_pid,
			omp_cache
		),
		nil,
		"non-omp Agent Pane returns nil"
	)
	equal(
		status.format_status_segments(
			{ pane = 501, host = "devbox", kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "omp" },
			both_by_pid,
			omp_cache
		),
		nil,
		"remote SSH omp Agent Pane returns nil"
	)
	equal(
		status.format_status_segments(
			{ pane = 501, kind = "agent", cwd = "/Users/test/Workspace/unregistered", program = "omp" },
			both_by_pid,
			omp_cache
		),
		nil,
		"unregistered cwd omp Agent Pane returns nil"
	)
end)

-- 8. `sync.exclude_tags` 与 `configs_equal`
test("load_config 解析 sync.exclude_tags（数组、单字符串、去重、告警、冲突）且 configs_equal 感知变更", function()
	local cfg, err = config.load_config(
		"/Users/test/Workspace/tern-board",
		"/Users/test",
		function(_p: string): string
			return "{}"
		end,
		function(_t: string): any
			return {
				sync = {
					scan_paths = { "~/Vault" },
					inbox_path = "~/Vault/Inbox.md",
					default_tag = "#Work",
					exclude_tags = { "#Archive", "archive", "#work/icebox", "someday/*", "", "bad tag", "##double", 123 },
				},
			}
		end
	)
	equal(err, nil, "load_config array exclude_tags err is nil")
	assert(cfg ~= nil, "cfg is non-nil")
	if cfg then
		assert(cfg.exclude_tag_keys ~= nil, "exclude_tag_keys present")
		if cfg.exclude_tag_keys then
			equal(#cfg.exclude_tag_keys, 3, "deduped valid exclude_tag_keys count")
			equal(cfg.exclude_tag_keys[1], "archive", "first exclude key")
			equal(cfg.exclude_tag_keys[2], "work/icebox", "second exclude key")
			equal(cfg.exclude_tag_keys[3], "someday/*", "third exclude key")
		end
		equal(cfg.warnings and #cfg.warnings or 0, 4, "4 warnings for 4 invalid entries")
	end

	local cfg_single, err_s = config.load_config(
		"/Users/test/Workspace/tern-board",
		"/Users/test",
		function(_p: string): string
			return "{}"
		end,
		function(_t: string): any
			return {
				sync = {
					scan_paths = { "~/Vault" },
					inbox_path = "~/Vault/Inbox.md",
					default_tag = "#work/backend",
					exclude_tags = "#WORK",
				},
			}
		end
	)
	equal(err_s, nil, "single string exclude_tags err is nil")
	assert(cfg_single ~= nil, "cfg_single is non-nil")
	if cfg_single then
		equal(cfg_single.exclude_tag_keys and #cfg_single.exclude_tag_keys or 0, 1, "single string normalized")
		equal(cfg_single.exclude_tag_keys and cfg_single.exclude_tag_keys[1], "work", "normalized key")
		assert(cfg_single.warnings ~= nil and #cfg_single.warnings == 1, "conflict warning recorded")
	end

	local base_cfg: config.BoardConfig = {
		root = "/Users/test/Workspace/tern-board",
		pid = "tern-board-11111111",
		name = "tern-board",
		scan_paths = { "/vault" },
		inbox_path = "/vault/Inbox.md",
		scan_interval_ms = 60000,
		default_tag_key = "work",
		default_tag_label = "work",
		exclude_tag_keys = {},
		agent_cwd = "/Users/test/Workspace/tern-board",
	}
	local nil_excl_cfg = table.clone(base_cfg)
	nil_excl_cfg.exclude_tag_keys = nil
	equal(config.configs_equal(base_cfg, nil_excl_cfg), true, "nil and empty exclude_tag_keys compare equal")

	local added_excl_cfg = table.clone(base_cfg)
	added_excl_cfg.exclude_tag_keys = { "wontfix" }
	equal(config.configs_equal(base_cfg, added_excl_cfg), false, "adding exclude_tag_keys invalidates configs_equal")

	equal(text.matches_sync_tag_filter(nil, { "archive", "someday/*" }, { "work" }), true, "non-excluded passes")
	equal(text.matches_sync_tag_filter(nil, { "archive", "someday/*" }, { "work", "Archive/2026" }), false, "hierarchical exclude matches")
	equal(text.matches_sync_tag_filter("work", { "work/icebox" }, { "work/ui" }), true, "included subtag passes")
	equal(text.matches_sync_tag_filter("work", { "work/icebox" }, { "work/icebox" }), false, "excluded subtag rejected")
end)

-- 9. Agent Tab 泳道着色同步、手动改色保护与分屏焦点优先级
test("status: Agent Tab 泳道着色同步、手动改色保护与分屏焦点优先级", function()
	local proj = {
		cfg = {
			root = "/Users/test/Workspace/tern-board",
			pid = "ternboard-aaaa1111",
			name = "tern-board",
			agent_cwd = "/Users/test/Workspace/tern-board",
		},
		src_map = {
			a1 = { id = "A1", lane = "Backlog" },
			a2 = { id = "A2", lane = "Ready" },
			a3 = { id = "A3", lane = "Doing" },
			a4 = { id = "A4", lane = "Review" },
			a5 = { id = "A5", lane = "Done" },
		},
	}
	local projects_by_pid = { [proj.cfg.pid] = proj }
	local omp_panes = {
		[101] = true,
		[102] = true,
		[103] = true,
		[104] = true,
		[105] = true,
		[106] = true,
		[107] = true,
		[108] = true,
	}
	local linked = {
		[101] = "A1",
		[102] = "A2",
		[103] = "A3",
		[104] = "A4",
		[105] = "A5",
		[107] = "A3",
		[108] = "A4",
	}
	local managed: { [number]: string } = {}

	local tabs_list: { any } = {
		{ id = 1, pane = 101, color = nil },
		{ id = 2, pane = 102, color = nil },
		{ id = 3, pane = 103, color = nil },
		{ id = 4, pane = 104, color = nil },
		{ id = 5, pane = 105, color = nil },
		{ id = 6, pane = 106, color = nil },
		{ id = 7, pane = 107, color = "red" },
		{ id = 8, pane = 200, color = nil },
	}
	local panes_list: { any } = {
		{ pane = 101, tab = 1, kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "/bin/zsh" },
		{ pane = 102, tab = 2, kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "/bin/zsh" },
		{ pane = 103, tab = 3, kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "/bin/zsh" },
		{ pane = 104, tab = 4, kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "/bin/zsh" },
		{ pane = 105, tab = 5, kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "/bin/zsh" },
		{ pane = 106, tab = 6, kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "/bin/zsh" },
		{ pane = 107, tab = 7, kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "/bin/zsh" },
		{ pane = 200, tab = 8, kind = "terminal", cwd = "/Users/test/Workspace/tern-board", program = "/bin/zsh" },
		{ pane = 108, tab = 8, kind = "agent", cwd = "/Users/test/Workspace/tern-board", program = "/bin/zsh" },
	}

	local fake_cx: any = {
		session = {
			tabs = function(_self: any)
				return tabs_list
			end,
			panes = function(_self: any)
				return panes_list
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
	}

	command_env.sync_agent_tab_colors_for(fake_cx, projects_by_pid, omp_panes, linked, managed)
	equal(tabs_list[1].color, "purple", "Backlog -> purple")
	equal(tabs_list[2].color, "yellow", "Ready -> yellow")
	equal(tabs_list[3].color, "blue", "Doing -> blue")
	equal(tabs_list[4].color, "orange", "Review -> orange")
	equal(tabs_list[5].color, "green", "Done -> green")
	equal(tabs_list[6].color, nil, "unlinked stays nil")
	equal(tabs_list[7].color, "red", "pre-existing user color preserved")
	equal(managed[7], nil, "user-colored tab not tracked")
	equal(tabs_list[8].color, "orange", "split tab falls back to linked Agent Pane color")

	-- 用户手动改色后不被泳道变更或解绑覆盖
	tabs_list[3].color = "pink"
	proj.src_map.a3.lane = "Review"
	command_env.sync_agent_tab_colors_for(fake_cx, projects_by_pid, omp_panes, linked, managed)
	equal(tabs_list[3].color, "pink", "user override preserved on lane change")

	-- 恢复插件托管色后重新接管
	tabs_list[3].color = "blue"
	command_env.sync_agent_tab_colors_for(fake_cx, projects_by_pid, omp_panes, linked, managed)
	equal(tabs_list[3].color, "orange", "restoring managed color resumes sync")

	-- 托管 Tab 随泳道更新并在解绑后清空颜色
	proj.src_map.a1.lane = "Done"
	command_env.sync_agent_tab_colors_for(fake_cx, projects_by_pid, omp_panes, linked, managed)
	equal(tabs_list[1].color, "green", "managed tab updates Backlog -> Done")
	linked[101] = nil
	command_env.sync_agent_tab_colors_for(fake_cx, projects_by_pid, omp_panes, linked, managed)
	equal(tabs_list[1].color, nil, "managed tab clears color on unlink")
	equal(managed[1], nil, "cleared tab removed from managed")

	-- 分屏两 Agent Pane 跟随焦点窗格
	table.insert(panes_list, {
		pane = 109,
		tab = 8,
		kind = "agent",
		cwd = "/Users/test/Workspace/tern-board",
		program = "/bin/zsh",
	})
	omp_panes[109] = true
	linked[109] = "A2"
	tabs_list[8].pane = 109
	command_env.sync_agent_tab_colors_for(fake_cx, projects_by_pid, omp_panes, linked, managed)
	equal(tabs_list[8].color, "yellow", "split tab follows focused pane 109")

	-- 已关闭 Tab 从 managed 中清理
	table.remove(tabs_list, 2)
	command_env.sync_agent_tab_colors_for(fake_cx, projects_by_pid, omp_panes, linked, managed)
	equal(managed[2], nil, "closed tab pruned from managed_tab_colors")
end)

-- 10. 看板 Block (`mdboard.main`) 零底部状态栏段且项目解析保持完整
test("status: mdboard.main 全状态不输出底部状态栏段且项目解析完整", function()
	local proj = {
		cfg = {
			root = "/Users/test/Workspace/api-service",
			pid = "api-service-22222222",
			name = "api-service",
			scan_paths = { "/Users/test/Notes/API" },
			inbox_path = "/Users/test/Notes/API/Inbox.md",
			scan_interval_ms = 300000,
			agent_cwd = "/Users/test/Workspace/api-service",
		},
		scanner_state = "Idle",
		wt_state = "Wt_None",
	}
	local by_pid = { [proj.cfg.pid] = proj }

	equal(status.is_board_pane({ block = "mdboard.main" }), true, "mdboard.main detected")
	equal(status.is_board_pane({ block = "plugin.mdboard.main" }), true, "plugin.mdboard.main detected")
	equal(status.is_board_pane({ program = "mdboard.main" }), true, "program=mdboard.main detected")
	equal(status.is_board_pane({ block = "mdboard.main", host = "ssh-dev" }), false, "remote board rejected")

	equal(
		status.resolve_board_pane_project(
			{ pane = 8801, block = "mdboard.main", cwd = "/Users/test/unrelated" },
			by_pid,
			{ ["8801"] = proj.cfg.pid }
		),
		proj,
		"resolve_board_pane_project resolves via KV pid"
	)
	equal(
		status.resolve_board_pane_project(
			{ pane = 8802, program = "plugin.mdboard.main", cwd = "/Users/test/Workspace/api-service" },
			by_pid
		),
		proj,
		"resolve_board_pane_project resolves via cwd fallback"
	)

	equal(
		status.format_status_segments(
			{ pane = 8801, block = "mdboard.main", cwd = "/Users/test/unrelated" },
			by_pid,
			nil,
			nil,
			{ ["8801"] = proj.cfg.pid }
		),
		nil,
		"idle mdboard.main emits nil status bar segments"
	)

	proj.scanner_state = "Walking"
	equal(
		status.format_status_segments(
			{ pane = 8802, program = "plugin.mdboard.main", cwd = "/Users/test/Workspace/api-service" },
			by_pid
		),
		nil,
		"scanning mdboard.main emits nil status bar segments"
	)
	proj.scanner_state = "Idle"

	state.set_wt_state(proj :: any, "Wt_Creating", nil)
	equal(
		status.format_status_segments(
			{ pane = 8802, program = "plugin.mdboard.main", cwd = "/Users/test/Workspace/api-service" },
			by_pid
		),
		nil,
		"Wt_Creating mdboard.main emits nil status bar segments"
	)
	state.set_wt_state(proj :: any, "Wt_None", nil)
end)

test("D1-14 & D1-16: id_allocator 写失败中止分配；config/config_form 共享低值 scan_interval 处理", function()
	local used: { [string]: boolean } = { a1 = true }
	local alloc = id_allocator.make_allocator(used, function()
		return 1
	end, function(_n: number)
		return false, "disk full"
	end)
	local nid, nkey, err = alloc()
	equal(nid, nil, "failed write aborts id allocation")
	equal(nkey, nil, "failed write returns nil key")
	assert(err ~= nil and err:find("disk full", 1, true) ~= nil, "error propagates write failure")
	equal(used["a2"], nil, "used_keys not polluted on write failure")

	local raw_ms, below = config.parse_interval_raw("30s")
	equal(raw_ms, 30000, "parse_interval_raw parses 30s")
	equal(below, true, "30s flagged below min")

	local cfg, cfg_err = config.load_config(
		"/Users/test/Workspace/tern-board",
		"/Users/test",
		function()
			return "{}"
		end,
		function()
			return {
				sync = {
					scan_paths = { "notes" },
					inbox_path = "notes/Inbox.md",
					scan_interval = "30s",
				},
			}
		end
	)
	equal(cfg_err, nil, "load_config ok")
	assert(cfg ~= nil, "cfg returned")
	if cfg then
		equal(cfg.scan_interval_ms, 60000, "30s clamped to 60s")
		assert(cfg.warnings ~= nil and #cfg.warnings >= 1, "clamping emits warning")
	end

	local config_form = require("../lib/domain/config_form")
	local loaded = config_form.from_raw_json(
		'{"sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md","scan_interval":"30s"}}',
		tern.json.decode
	)
	equal(loaded.draft.scan_interval, "60s", "form normalizes legacy <60s scan_interval so other fields remain saveable")
	local vr = config_form.validate(loaded.draft, { root = "/Users/test/Workspace/tern-board", home = "/Users/test" })
	equal(vr.has_errors, false, "normalized legacy config passes validation")
end)

return cases
