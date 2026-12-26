--!strict
-- Layer 3: SM04 Epoch 门控分片目录扫描器（`lib/app/scanner.luau`）。
-- 核心不变量 7：每个时间片入口与 `FullReconcile` 前必须校验 `scan_epoch == proj.epoch`；
-- 若已被通道 1 作废，自动丢弃过期扫描结果并重启新一轮扫描。

local const = require("../domain/const")
local path_util = require("../domain/path_util")
local source_sync = require("./source_sync")
local state = require("../domain/state")
local task_writeback = require("../domain/task_writeback")

local scanner = {}

type DirQueueItem = {
	path: string,
	is_probe: boolean,
}

type WalkState = {
	proj: state.ProjectState,
	dir_queue: { DirQueueItem },
	file_queue: { string },
	seen_dirs: { [string]: boolean },
	seen_files: { [string]: boolean },
	scanned_files: { [string]: boolean },
	collected_tasks: { task_writeback.SourceTask },
	dir_count: number,
	file_count: number,
	truncated: boolean,
	failed_files: { [string]: boolean },
	failed_dirs: { [string]: boolean },
	realpath: ((string) -> string?)?,
	case_insensitive_fs: boolean?,
}

export type ScanDoneCallback = (res: source_sync.ScanCommitResult, done_cx: WindowCx?) -> ()

export type ScannerRuntime = {
	now_ms: () -> number,
	timer: (ms: number, fn: (WindowCx?) -> ()) -> (),
	fs_exists: (path: string) -> boolean,
	fs_list: (path: string) -> { string },
	read_file: (path: string, max_bytes: number?) -> (string?, string?),
	realpath: ((string) -> string?)?,
	case_insensitive_fs: boolean?,
	warn: ((msg: string) -> ())?,
	on_state_changed: ((proj: state.ProjectState?) -> ())?,
}

export type ScannerOpts = {
	now_ms: (() -> number)?,
	timer: ((ms: number, fn: (WindowCx?) -> ()) -> ())?,
	fs_exists: ((path: string) -> boolean)?,
	fs_list: ((path: string) -> { string })?,
	read_file: ((path: string, max_bytes: number?) -> (string?, string?))?,
	realpath: ((string) -> string?)?,
	case_insensitive_fs: boolean?,
	warn: ((msg: string) -> ())?,
	on_state_changed: ((proj: state.ProjectState?) -> ())?,
}

local runtime_port: ScannerRuntime? = nil

function scanner.set_runtime(rt: ScannerRuntime?)
	runtime_port = rt
end

type ResolvedScannerRuntime = {
	now_ms: () -> number,
	timer: (ms: number, fn: (WindowCx?) -> ()) -> (),
	fs_exists: (path: string) -> boolean,
	fs_list: (path: string) -> { string },
	read_file: (path: string, max_bytes: number?) -> (string?, string?),
	realpath: ((string) -> string?)?,
	case_insensitive_fs: boolean?,
	warn: ((msg: string) -> ())?,
	on_state_changed: ((proj: state.ProjectState?) -> ())?,
}

local function resolve_runtime(opts: ScannerOpts?): ResolvedScannerRuntime
	local rt = runtime_port
	local now_fn = if opts and opts.now_ms ~= nil then opts.now_ms elseif rt ~= nil then rt.now_ms else nil
	local timer_fn = if opts and opts.timer ~= nil then opts.timer elseif rt ~= nil then rt.timer else nil
	local fs_exists_fn = if opts and opts.fs_exists ~= nil
		then opts.fs_exists
		elseif rt ~= nil then rt.fs_exists
		else nil
	local fs_list_fn = if opts and opts.fs_list ~= nil
		then opts.fs_list
		elseif rt ~= nil then rt.fs_list
		else nil
	local read_file_fn = if opts and opts.read_file ~= nil
		then opts.read_file
		elseif rt ~= nil then rt.read_file
		else nil
	if now_fn == nil then
		error("scanner: clock (now_ms) not provided; pass opts.now_ms or call scanner.set_runtime()")
	end
	if timer_fn == nil then
		error("scanner: scheduler (timer) not provided; pass opts.timer or call scanner.set_runtime()")
	end
	if fs_exists_fn == nil then
		error("scanner: fs_exists not provided; pass opts.fs_exists or call scanner.set_runtime()")
	end
	if fs_list_fn == nil then
		error("scanner: fs_list not provided; pass opts.fs_list or call scanner.set_runtime()")
	end
	if read_file_fn == nil then
		error("scanner: read_file not provided; pass opts.read_file or call scanner.set_runtime()")
	end
	return {
		now_ms = now_fn,
		timer = timer_fn,
		fs_exists = fs_exists_fn,
		fs_list = fs_list_fn,
		read_file = read_file_fn,
		realpath = if opts and opts.realpath ~= nil then opts.realpath elseif rt ~= nil then rt.realpath else nil,
		case_insensitive_fs = if opts and opts.case_insensitive_fs ~= nil
			then opts.case_insensitive_fs
			elseif rt ~= nil then rt.case_insensitive_fs
			else nil,
		warn = if opts and opts.warn ~= nil then opts.warn elseif rt ~= nil then rt.warn else nil,
		on_state_changed = if opts and opts.on_state_changed ~= nil
			then opts.on_state_changed
			elseif rt ~= nil then rt.on_state_changed
			else nil,
	}
end

-- 生成用于去重表的规范路径键：优先 `realpath(p)` 消解软链，再在大小写不敏感文件系统上折叠为小写。
local function canonical_path_key(
	norm_path: string,
	realpath_fn: ((string) -> string?)?,
	case_insensitive_fs: boolean?
): string
	local key = norm_path
	if realpath_fn ~= nil then
		local ok, resolved = pcall(realpath_fn, norm_path)
		if ok and type(resolved) == "string" and resolved ~= "" then
			key = path_util.normalize(resolved)
		end
	end
	if case_insensitive_fs == true then
		key = key:lower()
	end
	return key
end

local function is_not_directory_error(err_msg: string): boolean
	local lower = err_msg:lower()
	return lower:find("not a directory", 1, true) ~= nil
		or lower:find("enotdir", 1, true) ~= nil
		or lower:find("os error 20", 1, true) ~= nil
end

local function warn_once(proj: state.ProjectState, key: string, msg: string, warn_fn: ((string) -> ())?)
	if not proj.warned_once[key] then
		proj.warned_once[key] = true
		if warn_fn ~= nil then
			pcall(warn_fn, msg)
		end
	end
end

local function create_walk_state(
	proj: state.ProjectState,
	fs_exists_fn: (string) -> boolean,
	realpath_fn: ((string) -> string?)?,
	case_insensitive_fs: boolean?
): WalkState
	local walk: WalkState = {
		proj = proj,
		dir_queue = {},
		file_queue = {},
		seen_dirs = {},
		seen_files = {},
		scanned_files = {},
		collected_tasks = {},
		dir_count = 0,
		file_count = 0,
		truncated = false,
		failed_files = {},
		failed_dirs = {},
		realpath = realpath_fn,
		case_insensitive_fs = case_insensitive_fs,
	}

	for _, sp in ipairs(proj.cfg.scan_paths or {}) do
		local norm = path_util.normalize(sp)
		if norm ~= "" then
			local canon_key = canonical_path_key(norm, realpath_fn, case_insensitive_fs)
			if norm:lower():sub(-3) == ".md" then
				if not walk.seen_files[canon_key] then
					walk.seen_files[canon_key] = true
					table.insert(walk.file_queue, norm)
				end
			elseif not walk.seen_dirs[canon_key] then
				walk.seen_dirs[canon_key] = true
				table.insert(walk.dir_queue, { path = norm, is_probe = false })
			end
		end
	end

	-- 确保 `sync.inbox_path` 即使不在 `scan_paths` 内也被扫描覆盖
	if proj.cfg.inbox_path and proj.cfg.inbox_path ~= "" then
		local norm_inbox = path_util.normalize(proj.cfg.inbox_path)
		local inbox_key = canonical_path_key(norm_inbox, realpath_fn, case_insensitive_fs)
		if not walk.seen_files[inbox_key] then
			local ok_ex, exists = pcall(fs_exists_fn, norm_inbox)
			if ok_ex and exists then
				walk.seen_files[inbox_key] = true
				table.insert(walk.file_queue, norm_inbox)
			end
		end
	end

	return walk
end

-- 判断递归探测到的子目录是否为嵌套 Git linked worktree（`.git` 文件 `gitdir:` 且目标目录同时含 `commondir` 与 `gitdir`）。
-- 绝不跳过普通多仓库子目录（`.git` 为目录）或 git submodule（不含 `commondir`/`gitdir`）。
local function is_nested_git_worktree(
	dir_path: string,
	entries: { string },
	fs_exists_fn: (string) -> boolean,
	read_file_fn: (path: string, max_bytes: number?) -> (string?, string?)
): boolean
	local has_dot_git = false
	for _, name in ipairs(entries) do
		if name == ".git" then
			has_dot_git = true
			break
		end
	end
	if not has_dot_git then
		return false
	end
	local content = read_file_fn(path_util.join(dir_path, ".git"), 512)
	if type(content) ~= "string" or content == "" then
		return false
	end
	local nl = content:find("\n", 1, true)
	local line = (if nl ~= nil then content:sub(1, nl - 1) else content):gsub("\r$", "")
	local raw_target = line:match("^%s*gitdir:%s*(.-)%s*$")
	if not raw_target or raw_target == "" then
		return false
	end
	local wt_gitdir = path_util.resolve_relative(dir_path, raw_target)
	local ok_c, has_common = pcall(fs_exists_fn, path_util.join(wt_gitdir, "commondir"))
	if not (ok_c and has_common == true) then
		return false
	end
	local ok_g, has_gitdir = pcall(fs_exists_fn, path_util.join(wt_gitdir, "gitdir"))
	return ok_g and has_gitdir == true
end

local function enqueue_directory_item(
	walk: WalkState,
	item: DirQueueItem,
	fs_list_fn: (string) -> { string },
	fs_exists_fn: (string) -> boolean,
	read_file_fn: (path: string, max_bytes: number?) -> (string?, string?),
	warn_fn: ((string) -> ())?
)
	local ok_list, entries_or_err = pcall(fs_list_fn, item.path)
	if ok_list and type(entries_or_err) == "table" then
		if item.is_probe and is_nested_git_worktree(item.path, entries_or_err, fs_exists_fn, read_file_fn) then
			return
		end
		walk.dir_count += 1
		for _, name in ipairs(entries_or_err) do
			if not const.SKIP_DIRS[name] and name:sub(1, 1) ~= "." then
				local norm_child = path_util.join(item.path, name)
				local lower_name = name:lower()
				if lower_name:sub(-3) == ".md" then
					local child_key = canonical_path_key(norm_child, walk.realpath, walk.case_insensitive_fs)
					if not walk.seen_files[child_key] then
						if #walk.file_queue < const.MAX_FILES then
							walk.seen_files[child_key] = true
							table.insert(walk.file_queue, norm_child)
						else
							walk.truncated = true
							warn_once(
								walk.proj,
								"cap:max_files",
								"tern-mdboard: scan exceeded MAX_FILES ("
									.. tostring(const.MAX_FILES)
									.. "); source retirement paused",
								warn_fn
							)
						end
					end
				else
					local ext = lower_name:match("%.([a-z0-9]+)$")
					if not (ext and const.NON_DIR_EXTS[ext]) then
						local dir_key = canonical_path_key(norm_child, walk.realpath, walk.case_insensitive_fs)
						if not walk.seen_dirs[dir_key] then
							if walk.dir_count + #walk.dir_queue < const.MAX_DIRS then
								walk.seen_dirs[dir_key] = true
								table.insert(walk.dir_queue, { path = norm_child, is_probe = true })
							else
								walk.truncated = true
								warn_once(
									walk.proj,
									"cap:max_dirs",
									"tern-mdboard: scan exceeded MAX_DIRS ("
										.. tostring(const.MAX_DIRS)
										.. "); source retirement paused",
									warn_fn
								)
							end
						end
					end
				end
			end
		end
		return
	end

	local err_s = tostring(entries_or_err)
	if item.is_probe then
		-- 仅当明确为非目录（ENOTDIR）时静默跳过；权限/挂载/I/O 错误须记录以保护该子树下的已追踪卡片。
		if not is_not_directory_error(err_s) then
			walk.failed_dirs[item.path] = true
			warn_once(walk.proj, "dir:" .. item.path, "tern-mdboard: cannot list " .. item.path .. ": " .. err_s, warn_fn)
		end
		return
	end
	walk.failed_dirs[item.path] = true
	warn_once(walk.proj, "dir:" .. item.path, "tern-mdboard: cannot list " .. item.path .. ": " .. err_s, warn_fn)
end

local function scan_next_markdown_file(
	walk: WalkState,
	fpath: string,
	read_file_fn: (path: string, max_bytes: number?) -> (string?, string?),
	warn_fn: ((string) -> ())?
)
	walk.file_count += 1
	if walk.file_count > const.MAX_FILES then
		walk.truncated = true
		warn_once(
			walk.proj,
			"cap:max_files",
			"tern-mdboard: scan exceeded MAX_FILES (" .. tostring(const.MAX_FILES) .. "); source retirement paused",
			warn_fn
		)
		return
	end
	if #walk.collected_tasks >= const.MAX_TASKS then
		walk.truncated = true
		warn_once(
			walk.proj,
			"cap:max_tasks",
			"tern-mdboard: scan exceeded MAX_TASKS (" .. tostring(const.MAX_TASKS) .. "); source retirement paused",
			warn_fn
		)
		return
	end
	local content, r_err = read_file_fn(fpath, const.MAX_FILE_BYTES)
	if content == nil then
		if r_err ~= nil then
			walk.failed_files[fpath] = true
			warn_once(walk.proj, "file:" .. fpath, "tern-mdboard: cannot read " .. fpath .. ": " .. tostring(r_err), warn_fn)
		end
		return
	end
	local parsed = task_writeback.parse_source_tasks(
		content,
		fpath,
		walk.proj.cfg.default_tag_key,
		walk.proj.cfg.exclude_tag_keys
	)
	local file_truncated = false
	for _, t in ipairs(parsed) do
		if t.importable or t.id_key ~= nil then
			if #walk.collected_tasks < const.MAX_TASKS then
				table.insert(walk.collected_tasks, t)
			else
				walk.truncated = true
				file_truncated = true
				warn_once(
					walk.proj,
					"cap:max_tasks",
					"tern-mdboard: scan exceeded MAX_TASKS (" .. tostring(const.MAX_TASKS) .. "); source retirement paused",
					warn_fn
				)
				break
			end
		end
	end
	if not file_truncated then
		walk.scanned_files[fpath] = true
	end
end

local function build_scan_completeness(walk: WalkState): source_sync.ScanCompleteness?
	if walk.truncated or next(walk.failed_files) ~= nil or next(walk.failed_dirs) ~= nil then
		return {
			truncated = walk.truncated,
			failed_files = walk.failed_files,
			failed_dirs = walk.failed_dirs,
			scanned_files = walk.scanned_files,
		}
	end
	return nil
end

-- 中断在途扫描（如 `on_budget` 预算暂停），递增 `scan_token` 使滞留定时器静默失效，
-- 并将尚未完成的回调无损放回 `proj.rescan_callbacks` 等待恢复扫描执行。
function scanner.cancel_active_scan(proj: state.ProjectState): boolean
	proj.scan_token = (proj.scan_token or 0) + 1
	local was_active = state.is_scanning(proj) or proj.active_scan_callbacks ~= nil
	if proj.active_scan_callbacks ~= nil and #proj.active_scan_callbacks > 0 then
		local merged: { (res: any, done_cx: WindowCx?) -> () } = {}
		for _, cb_fn in ipairs(proj.active_scan_callbacks) do
			table.insert(merged, cb_fn)
		end
		for _, cb_fn in ipairs(proj.rescan_callbacks or {}) do
			table.insert(merged, cb_fn)
		end
		proj.rescan_callbacks = merged
		proj.rescan_requested = true
	elseif was_active then
		proj.rescan_requested = true
	end
	proj.active_scan_callbacks = nil
	state.set_scanner_state(proj, "Idle")
	return was_active
end

function scanner.run(
	proj: state.ProjectState,
	initial_cx: WindowCx?,
	on_done: ScanDoneCallback?,
	on_reconciled: ((proj: state.ProjectState, res: source_sync.ScanCommitResult, cx: WindowCx?) -> ())?,
	opts: ScannerOpts?
)
	-- SM04 单活门控：即使当前为 `Invalidated` 也由在途扫描协程自行接续重启，禁止外部调用抢跑并发启动第二路扫描。
	if state.is_scanning(proj) then
		proj.rescan_requested = true
		proj.rescan_callbacks = proj.rescan_callbacks or {}
		if on_done ~= nil then
			table.insert(proj.rescan_callbacks, on_done)
		end
		return
	end

	-- 接管此前残留（如 `on_budget` 中断保留）的排队回调与本次 `on_done`，避免多余二轮扫描或丢失回调。
	local own_callbacks: { ScanDoneCallback } = {}
	for _, cb_fn in ipairs(proj.rescan_callbacks or {}) do
		table.insert(own_callbacks, cb_fn)
	end
	if on_done ~= nil then
		table.insert(own_callbacks, on_done)
	end
	proj.rescan_requested = false
	proj.rescan_callbacks = {}
	proj.active_scan_callbacks = own_callbacks

	local rt = resolve_runtime(opts)
	local now_fn = rt.now_ms
	local timer_fn = rt.timer
	local fs_exists_fn = rt.fs_exists
	local fs_list_fn = rt.fs_list
	local read_file_fn = rt.read_file
	local warn_fn = rt.warn
	local notify_state_changed = rt.on_state_changed

	local function start_walk(start_cx: WindowCx?)
		proj.scan_token = (proj.scan_token or 0) + 1
		local my_token = proj.scan_token
		state.set_scanner_state(proj, "Walking")
		local scan_epoch = proj.epoch
		if notify_state_changed ~= nil then
			pcall(notify_state_changed, proj)
		end

		local walk = create_walk_state(proj, fs_exists_fn, rt.realpath, rt.case_insensitive_fs)
		local cur_initial_cx = start_cx

		local function finish_or_restart(active_cx: WindowCx?, res: source_sync.ScanCommitResult?)
			if my_token ~= proj.scan_token then
				return
			end
			proj.active_scan_callbacks = nil
			state.set_scanner_state(proj, "Idle")
			proj.last_scan_ms = now_fn()
			if notify_state_changed ~= nil then
				pcall(notify_state_changed, proj)
			end

			if res and on_reconciled then
				on_reconciled(proj, res, active_cx)
			end
			if res then
				for _, cb_fn in ipairs(own_callbacks) do
					cb_fn(res, active_cx)
				end
			end

			local queued_cbs = proj.rescan_callbacks or {}
			if proj.rescan_requested or #queued_cbs > 0 then
				scanner.run(proj, active_cx, nil, on_reconciled, opts)
			end
		end

		local function restart_invalidated_scan(active_cx: WindowCx?)
			if my_token ~= proj.scan_token then
				return
			end
			state.set_scanner_state(proj, "Invalidated")
			start_walk(active_cx)
		end

		local function warn_if_slow(elapsed_ms: number, op_entry: state.ActiveTimerOp?)
			if warn_fn ~= nil and elapsed_ms >= const.HOST_SLOW_TIMER_WARN_MS then
				pcall(
					warn_fn,
					string.format(
						"tern-mdboard: slow scan slice (%.1fms): %s",
						elapsed_ms,
						state.format_timer_op(op_entry, nil)
					)
				)
			end
		end

		local function step(step_cx: WindowCx?)
			if my_token ~= proj.scan_token then
				return
			end
			local active_cx = step_cx or cur_initial_cx
			if scan_epoch ~= proj.epoch or proj.scanner_state == "Invalidated" then
				restart_invalidated_scan(active_cx)
				return
			end

			local slice_start = now_fn()
			local prev_op = state.begin_timer_op("scanner:walk", proj.cfg.name, proj.cfg.pid, nil, slice_start)
			local function leave_slice()
				local elapsed_ms, done_op = state.end_timer_op(prev_op, now_fn())
				warn_if_slow(elapsed_ms, done_op)
			end
			local did_work_in_slice = false
			while not did_work_in_slice or (now_fn() - slice_start) < const.SCAN_SLICE_MS do
				if my_token ~= proj.scan_token then
					leave_slice()
					return
				end
				if scan_epoch ~= proj.epoch or proj.scanner_state == "Invalidated" then
					leave_slice()
					restart_invalidated_scan(active_cx)
					return
				end

				if #walk.dir_queue > 0 then
					did_work_in_slice = true
					local dir_item = table.remove(walk.dir_queue, 1) :: DirQueueItem
					state.update_timer_op_detail("dir:" .. path_util.basename(dir_item.path))
					enqueue_directory_item(walk, dir_item, fs_list_fn, fs_exists_fn, read_file_fn, warn_fn)
				elseif #walk.file_queue > 0 then
					did_work_in_slice = true
					local file_path = table.remove(walk.file_queue, 1) :: string
					state.update_timer_op_detail(path_util.basename(file_path))
					scan_next_markdown_file(walk, file_path, read_file_fn, warn_fn)
				else
					-- 本片刚扫描到 >= 20 条源任务时先让出一次时间片，使 FullReconcile 在独立片内运行，避免阻塞同 Host 的 Block 渲染
					if did_work_in_slice and #walk.collected_tasks >= 20 then
						break
					end
					if scan_epoch ~= proj.epoch or proj.scanner_state == "Invalidated" then
						leave_slice()
						restart_invalidated_scan(active_cx)
						return
					end
					local completeness = build_scan_completeness(walk)
					local r_prev = state.begin_timer_op(
						"scanner:commit_full_scan",
						proj.cfg.name,
						proj.cfg.pid,
						string.format("source(%d tasks)", #walk.collected_tasks),
						now_fn()
					)
					local res = source_sync.commit_full_scan(
						proj,
						walk.collected_tasks,
						scan_epoch,
						active_cx,
						nil,
						completeness
					)
					local r_elapsed, r_done = state.end_timer_op(r_prev, now_fn())
					warn_if_slow(r_elapsed, r_done)
					leave_slice()
					if res.invalidated then
						restart_invalidated_scan(active_cx)
						return
					end
					finish_or_restart(active_cx, res)
					return
				end
			end

			leave_slice()
			-- `cur_initial_cx` 不可跨异步定时器边界复用
			cur_initial_cx = nil
			timer_fn(const.SCAN_YIELD_MS, step)
		end

		step(start_cx)
	end

	start_walk(initial_cx)
end

return scanner
