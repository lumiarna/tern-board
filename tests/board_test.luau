--!strict
-- 看板（`board.main`）全量测试套件（同 Host VM 内存直连架构）：
-- 1. 标题收口「看板」、6 档优先级视图与日期双视图投影、layout.json 持久化与损坏恢复
-- 2. 配置门禁空态（缺 .tern/mdboard.json / 缺 scan_paths）、缺 inbox_path 提示与建卡拦截、首次扫描加载态
-- 3. 同 VM 内存直连写回（拖拽改优先级、快捷/自定义日期、多 Pane 同步、失败保护）
-- 4. 同 Block 编辑层（标题/备注/泳道/优先级/标签/删除直调 sync_host + expected_clean_title/expected_notes CAS 冲突刷新与 Toast）
-- 5. AI 自动排优先级端到端与单步撤销（batch_mutate_cards_direct + CAS 守卫）
-- 6. board_bridge 职责收窄（仅路由命令/会话/Worktree/同步/弹窗/Toast，不承载纯数据写回）

local bootstrap = require("../lib/bootstrap")
local cmd_ports = require("../lib/app/cmd_ports")
local cmd_session = require("../lib/app/cmd_session")
local config = require("../lib/domain/config")
local const = require("../lib/domain/const")
local board_ai = require("../lib/domain/board_ai")
local board_bridge = require("../lib/adapter/board_bridge")
local board_cards = require("../lib/adapter/board_cards")
local board_host = require("../lib/adapter/board_host")
local board_host_sync = require("../lib/adapter/board_host_sync")
local board_model = require("../lib/domain/board_model")
local board_view = require("../lib/adapter/board_view")
local path_util = require("../lib/domain/path_util")
local paths = require("../lib/infra/fs/paths")
local source_sync = require("../lib/app/source_sync")
local state = require("../lib/domain/state")
local store = require("../lib/infra/fs/store")
local system = require("../lib/infra/platform/system")
local task_body = require("../lib/domain/task_body")
local task_writeback = require("../lib/domain/task_writeback")
local text = require("../lib/domain/text")
local worktree = require("../lib/infra/worktree/worktree")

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

local function find_node(root: any, target_key: string): any
	if type(root) ~= "table" then
		return nil
	end
	if type(root.p) == "table" and root.p.key == target_key then
		return root
	end
	if type(root.c) == "table" then
		for _, ch in ipairs(root.c) do
			local hit = find_node(ch, target_key)
			if hit ~= nil then
				return hit
			end
		end
	end
	return nil
end

local function collect_node_text(node: any, acc: { string }?)
	local out = acc or {}
	if type(node) == "string" then
		table.insert(out, node)
		return out
	end
	if type(node) ~= "table" then
		return out
	end
	if type(node.t) == "string" then
		table.insert(out, node.t)
	end
	if type(node.label) == "string" then
		table.insert(out, node.label)
	end
	if type(node.p) == "table" then
		if type(node.p.text) == "string" then
			table.insert(out, node.p.text)
		end
		if type(node.p.label) == "string" then
			table.insert(out, node.p.label)
		end
		if type(node.p.head) == "string" then
			table.insert(out, node.p.head)
		end
	end
	if type(node.c) == "table" then
		for _, ch in ipairs(node.c) do
			collect_node_text(ch, out)
		end
	end
	for _, item in ipairs(node) do
		collect_node_text(item, out)
	end
	return out
end

local function tree_text(root: any): string
	return table.concat(collect_node_text(root, {}), "\n")
end

-- 将外部 Markdown 笔记文本直接解析为 `src_map`（唯一事实源模型）
local function parse_note_to_src_map(note_md: string, note_path: string?): { [string]: task_writeback.SourceTask }
	local tasks = task_writeback.parse_source_tasks(note_md, note_path or "/tmp/demo/notes/Tasks.md")
	local map: { [string]: task_writeback.SourceTask } = {}
	local anon_idx = 0
	for _, st in ipairs(tasks) do
		if st.id_key ~= nil and st.id_key ~= "" then
			map[st.id_key:lower()] = st
		else
			anon_idx += 1
			map["__unassigned_" .. tostring(anon_idx)] = st
		end
	end
	return map
end

local function make_view(
	proj: board_model.BoardProjection,
	layout: board_model.LayoutData,
	overrides: { [string]: any }?
): any
	local opts: { [string]: any } = {
		project_name = "demo",
		project_root = "/tmp/demo",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = true,
		selected_id = nil,
		modal = nil,
		layout_corrupt = false,
		has_scanned = true,
		missing_config = false,
		cols = 165,
	}
	if overrides then
		for k, v in pairs(overrides) do
			opts[k] = v
		end
	end
	return board_view.build(tern.ui, proj, layout, opts :: any)
end

-- 内存态同 VM `sync_host` 替身：支持快照查询、订阅推送、单卡/批量直写（含 CAS 校验）与删卡。
type MutateCall = {
	pid: string,
	id_key: string,
	patch: source_sync.CardMutationPatch,
}

type BatchCall = {
	pid: string,
	updates: { source_sync.BatchCardMutation },
}

type DeleteCall = {
	pid: string,
	id_key: string,
}

type HostHarness = {
	def: any,
	dir: string,
	pid: string,
	layout_path: string,
	opened_urls: { string },
	renders: { [number]: number },
	src_map: { [string]: task_writeback.SourceTask },
	mutate_calls: { MutateCall },
	batch_calls: { BatchCall },
	delete_calls: { DeleteCall },
	merge_calls: { { pid: string, source_id_key: string, target_id_key: string } },
	make_cx: (pane_id: number, on_open: ((url: string) -> ())?) -> any,
	drain_timers: (max_steps: number?) -> (),
	step_next_timer: () -> boolean,
	set_alive_panes: (next_ids: { number }) -> (),
	set_proc_result: (res: any) -> (),
	last_proc_argv: () -> { string }?,
	proc_run_count: () -> number,
	set_snapshot_meta: (patch: { [string]: any }) -> (),
	set_src_map: (next_map: { [string]: task_writeback.SourceTask }) -> (),
	set_mutate_override: (
		fn: ((pid: string, root: string?, id_key: string, patch: source_sync.CardMutationPatch) -> board_host_sync.DirectMutateResult)?
	) -> (),
	set_batch_override: (
		fn: ((pid: string, root: string?, updates: { source_sync.BatchCardMutation }) -> board_host_sync.DirectBatchMutateResult)?
	) -> (),
	set_delete_override: (
		fn: ((pid: string, root: string?, id_key: string) -> source_sync.DeleteCardResult)?
	) -> (),
	set_merge_override: (
		fn: ((pid: string, root: string?, source_id_key: string, target_id_key: string) -> source_sync.MergeCardsResult)?
	) -> (),
	push_tasks_update: () -> (),
}

local function apply_patch_to_task(
	st: task_writeback.SourceTask,
	patch: source_sync.CardMutationPatch
): (boolean, string?, boolean?)
	if patch.expected_clean_title ~= nil and st.clean_title ~= patch.expected_clean_title then
		return false, "外部已修改标题（CAS 冲突）", true
	end
	if patch.expected_notes ~= nil then
		local cur_notes = if st.body ~= "" then task_body.parse_body_metadata(st.body).notes else ""
		if cur_notes ~= patch.expected_notes then
			return false, "外部已修改备注（CAS 冲突）", true
		end
	end
	if patch.expected_priority ~= nil then
		local cur_p = st.priority or ""
		local exp_p = if patch.expected_priority == false then "" else tostring(patch.expected_priority)
		if cur_p ~= exp_p then
			return false, "外部已修改优先级（CAS 冲突）", true
		end
	end

	if patch.clean_title ~= nil then
		st.clean_title = patch.clean_title
	end
	if patch.lane ~= nil then
		st.lane = patch.lane
		st.checkbox = const.LANE_TO_CHECKBOX[patch.lane] or " "
	end
	if patch.priority ~= nil then
		st.priority = if patch.priority == false then nil else tostring(patch.priority)
	end
	if patch.due ~= nil then
		st.due = if patch.due == false then nil else tostring(patch.due)
	end
	if patch.scheduled ~= nil then
		st.scheduled = if patch.scheduled == false then nil else tostring(patch.scheduled)
	end
	if patch.tags ~= nil then
		local next_tags: { string } = {}
		for _, tg in ipairs(patch.tags) do
			table.insert(next_tags, tg)
		end
		st.tags = next_tags
	elseif (patch :: any).tags_add ~= nil or (patch :: any).tags_remove ~= nil then
		local rm_set: { [string]: boolean } = {}
		if type((patch :: any).tags_remove) == "table" then
			for _, rt in ipairs((patch :: any).tags_remove) do
				local c = text.clean_tag_name(rt)
				if c then
					rm_set[c:lower()] = true
				end
			end
		end
		local next_tags: { string } = {}
		for _, tg in ipairs(st.tags or {}) do
			local c = text.clean_tag_name(tg)
			if c and not rm_set[c:lower()] then
				text.add_unique_tag(next_tags, c)
			end
		end
		if type((patch :: any).tags_add) == "table" then
			for _, at in ipairs((patch :: any).tags_add) do
				local c = text.clean_tag_name(at)
				if c then
					text.add_unique_tag(next_tags, c)
				end
			end
		end
		st.tags = next_tags
	end
	if patch.notes ~= nil then
		local meta = if st.body ~= "" then task_body.parse_body_metadata(st.body) else task_body.parse_body_metadata("")
		meta.notes = patch.notes
		st.body = task_body.render_body_metadata(meta)
	end
	return true, nil, false
end

local function collect_tags_from_src_map(src_map: { [string]: task_writeback.SourceTask }): { string }
	local seen: { [string]: boolean } = {}
	local out: { string } = {}
	for _, st in pairs(src_map) do
		for _, tg in ipairs(st.tags or {}) do
			local clean = text.clean_tag_name(tg)
			if clean and not seen[clean:lower()] then
				seen[clean:lower()] = true
				table.insert(out, clean)
			end
		end
	end
	table.sort(out)
	return out
end

local function with_host_env(
	dir: string,
	note_md: string,
	pane_ids: { number },
	fn: (h: HostHarness) -> (),
	initial_meta: { [string]: any }?
)
	pcall(tern.fs.mkdir, dir)
	local pid = path_util.compute_pid(dir)
	local lpath = paths.layout_path(pid)
	local vprefs_path = paths.board_view_prefs_path()
	pcall(tern.fs.remove, lpath)
	pcall(tern.fs.remove, lpath .. ".corrupt")
	pcall(tern.fs.remove, vprefs_path)
	pcall(tern.fs.remove, vprefs_path .. ".corrupt")

	local prev_pane = (tern :: any).pane
	local prev_sha256 = (tern :: any).sha256
	local prev_timer = (tern :: any).timer
	local prev_process = (tern :: any).process
	local prev_cmd = tern.kv.get(const.KV_BOARD_CMD)
	local prev_agent = tern.kv.get(const.KV_BOARD_AGENT_STATE)
	local prev_panes = tern.kv.get(const.KV_BOARD_PANES)
	local prev_selections = tern.kv.get(const.KV_BOARD_SELECTIONS)
	tern.kv.set(const.KV_BOARD_CMD, nil)
	tern.kv.set(const.KV_BOARD_AGENT_STATE, nil)
	tern.kv.set(const.KV_BOARD_PANES, nil)
	tern.kv.set(const.KV_BOARD_SELECTIONS, nil)

	local alive = {}
	for _, p in ipairs(pane_ids) do
		table.insert(alive, { pane = p })
	end
	local timer_queue: { { ms: number, fn: () -> () } } = {}
	local next_proc_result: any = nil
	local captured_argv: { string }? = nil
	local proc_runs = 0
	local opened_urls: { string } = {}
	local renders: { [number]: number } = {}

	local src_map = parse_note_to_src_map(note_md, dir .. "/notes/Tasks.md")
	local rev = 1
	local meta: { [string]: any } = {
		missing_config = false,
		config_error = nil,
		scan_paths_error = nil,
		inbox_path_error = nil,
		default_tag_conflict_warning = nil,
		has_scanned = true,
		is_syncing = false,
		scan_incomplete = false,
		has_sync_conflicts = false,
	}
	if initial_meta ~= nil then
		for k, v in pairs(initial_meta) do
			meta[k] = v
		end
	end

	local listeners: { [(string) -> ()]: boolean } = {}
	local mutate_calls: { MutateCall } = {}
	local batch_calls: { BatchCall } = {}
	local delete_calls: { DeleteCall } = {}
	local merge_calls: { { pid: string, source_id_key: string, target_id_key: string } } = {}
	local merge_override: ((string, string?, string, string) -> source_sync.MergeCardsResult)? = nil
	local mutate_override: any = nil
	local batch_override: any = nil
	local delete_override: any = nil

	local function fire_listeners()
		for l in pairs(listeners) do
			pcall(l, pid)
		end
	end

	;(tern :: any).pane = {
		list = function()
			return alive
		end,
	}
	;(tern :: any).sha256 = function(s: string): string
		return tostring(#s) .. ":" .. path_util.djb2_hex(s)
	end
	;(tern :: any).timer = function(ms: number, cb: () -> ())
		table.insert(timer_queue, { ms = ms, fn = cb })
	end
	;(tern :: any).process = {
		run = function(argv: { string }, _opts: any, cb: (res: any) -> ())
			proc_runs += 1
			captured_argv = argv
			cb(next_proc_result)
		end,
	}

	board_host.set_ports({
		store_format = store.FORMAT,
		home = function(): string
			return paths.HOME
		end,
		data_dir = paths.data_dir,
		kv_get = store.kv_get,
		kv_set = store.kv_set,
		read_text = store.read_text,
		decode_json_raw = store.decode_json_raw,
		read_json = store.read_json,
		write_json = store.write_json,
		system = system.from_host(),
		get_project_tasks_snapshot = function(req_pid: string, req_root: string?): board_host_sync.InVmTasksSnapshot
			return {
				pid = req_pid,
				root = req_root or dir,
				name = path_util.basename(req_root or dir),
				rev = rev,
				epoch = 1,
				missing_config = meta.missing_config == true,
				config_error = meta.config_error,
				scan_paths_error = meta.scan_paths_error,
				inbox_path_error = meta.inbox_path_error,
				default_tag_conflict_warning = meta.default_tag_conflict_warning,
				has_scanned = meta.has_scanned == true,
				is_syncing = meta.is_syncing == true,
				scan_incomplete = meta.scan_incomplete == true,
				has_sync_conflicts = meta.has_sync_conflicts == true,
				src_map = src_map,
				duplicate_keys = {},
				available_tags = collect_tags_from_src_map(src_map),
			}
		end,
		subscribe_tasks = function(listener: (string) -> ())
			listeners[listener] = true
		end,
		unsubscribe_tasks = function(listener: (string) -> ())
			listeners[listener] = nil
		end,
		mutate_card_direct = function(
			req_pid: string,
			req_root: string?,
			id_key: string,
			patch: source_sync.CardMutationPatch
		): board_host_sync.DirectMutateResult
			table.insert(mutate_calls, { pid = req_pid, id_key = id_key:lower(), patch = patch })
			if mutate_override ~= nil then
				return mutate_override(req_pid, req_root, id_key, patch)
			end
			local nk = id_key:lower()
			local st = src_map[nk]
			if not st then
				return { ok = false, err = "card not found: " .. id_key }
			end
			local ok_m, err_m, conflict = apply_patch_to_task(st, patch)
			if not ok_m then
				return { ok = false, err = err_m, conflict = conflict == true, card = st }
			end
			rev += 1
			return {
				ok = true,
				conflict = false,
				card = st,
				available_tags = collect_tags_from_src_map(src_map),
			}
		end,
		batch_mutate_cards_direct = function(
			req_pid: string,
			req_root: string?,
			updates: { source_sync.BatchCardMutation }
		): board_host_sync.DirectBatchMutateResult
			table.insert(batch_calls, { pid = req_pid, updates = updates })
			if batch_override ~= nil then
				return batch_override(req_pid, req_root, updates)
			end
			local applied: { string } = {}
			local conflicts: { string } = {}
			for _, u in ipairs(updates) do
				local nk = u.id_key:lower()
				local st = src_map[nk]
				if st then
					local ok_m, _, is_conf = apply_patch_to_task(st, u.patch)
					if ok_m then
						table.insert(applied, nk)
					elseif is_conf then
						table.insert(conflicts, nk)
					end
				end
			end
			if #applied > 0 then
				rev += 1
			end
			return {
				ok = true,
				applied_ids = applied,
				conflict_ids = conflicts,
			}
		end,
		delete_card_direct = function(req_pid: string, req_root: string?, id_key: string): source_sync.DeleteCardResult
			table.insert(delete_calls, { pid = req_pid, id_key = id_key:lower() })
			if delete_override ~= nil then
				return delete_override(req_pid, req_root, id_key)
			end
			local nk = id_key:lower()
			local st = src_map[nk]
			if not st then
				return { ok = false, not_found = true, err = "not found" }
			end
			src_map[nk] = nil
			rev += 1
			return { ok = true, task_label = st.id or nk:upper(), card_title = st.clean_title }
		end,
		merge_cards_direct = function(
			req_pid: string,
			req_root: string?,
			source_id_key: string,
			target_id_key: string
		): source_sync.MergeCardsResult
			local sk = source_id_key:lower()
			local tk = target_id_key:lower()
			table.insert(merge_calls, { pid = req_pid, source_id_key = sk, target_id_key = tk })
			if merge_override ~= nil then
				return merge_override(req_pid, req_root, sk, tk)
			end
			local src_t = src_map[sk]
			local tgt_t = src_map[tk]
			if not src_t or not tgt_t then
				return { ok = false, err = "not found" }
			end
			if tgt_t.has_callout == true then
				return {
					ok = false,
					callout_blocked = true,
					err = "引用/Callout 任务不支持缩进正文，无法作为合并目标。",
				}
			end
			src_map[sk] = nil
			rev += 1
			return {
				ok = true,
				source_label = src_t.id or sk:upper(),
				target_label = tgt_t.id or tk:upper(),
				target_card = tgt_t,
			}
		end,

		trigger_scan_direct = function(_req_pid: string, _req_root: string?, on_done: ((any) -> ())?)
			rev += 1
			meta.has_scanned = true
			meta.is_syncing = false
			fire_listeners()
			if on_done then
				on_done({ ok = true })
			end
			return true, nil
		end,
	})

	local function step_next_timer(): boolean
		for i, item in ipairs(timer_queue) do
			if item.ms ~= const.BOARD_AGENT_POLL_MS then
				table.remove(timer_queue, i).fn()
				return true
			end
		end
		return false
	end

	local function drain_timers(max_steps: number?)
		local limit = max_steps or 24
		for _ = 1, limit do
			if not step_next_timer() then
				break
			end
		end
	end

	local function make_cx(pane_id: number, on_open: ((url: string) -> ())?): any
		renders[pane_id] = renders[pane_id] or 0
		return {
			pane = pane_id,
			cwd = dir,
			cols = 165,
			rows = 60,
			render = function()
				renders[pane_id] += 1
			end,
			save = function() end,
			exit = function() end,
			frame = function() end,
			blob = function()
				return ""
			end,
			status = function() end,
			toast = function() end,
			open = function(_self: any, url: string)
				table.insert(opened_urls, url)
				if on_open then
					on_open(url)
				end
			end,
			copy = function() end,
		}
	end

	local block_def = board_host.create_block()

	local ok_run, run_err = pcall(function()
		fn({
			def = block_def,
			dir = dir,
			pid = pid,
			layout_path = lpath,
			opened_urls = opened_urls,
			renders = renders,
			src_map = src_map,
			mutate_calls = mutate_calls,
			batch_calls = batch_calls,
			delete_calls = delete_calls,
			merge_calls = merge_calls,
			make_cx = make_cx,
			drain_timers = drain_timers,
			step_next_timer = step_next_timer,
			set_alive_panes = function(next_ids: { number })
				alive = {}
				for _, p in ipairs(next_ids) do
					table.insert(alive, { pane = p })
				end
			end,
			set_proc_result = function(res: any)
				next_proc_result = res
			end,
			last_proc_argv = function()
				return captured_argv
			end,
			proc_run_count = function()
				return proc_runs
			end,
			set_snapshot_meta = function(patch: { [string]: any })
				for k, v in pairs(patch) do
					meta[k] = v
				end
				rev += 1
			end,
			set_src_map = function(next_map: { [string]: task_writeback.SourceTask })
				src_map = next_map
				rev += 1
			end,
			set_mutate_override = function(ov)
				mutate_override = ov
			end,
			set_batch_override = function(ov)
				batch_override = ov
			end,
			set_delete_override = function(ov)
				delete_override = ov
			end,
			set_merge_override = function(ov)
				merge_override = ov
			end,
			push_tasks_update = function()
				rev += 1
				fire_listeners()
			end,
		})
	end)

	board_host.set_ports(nil)
	;(tern :: any).pane = prev_pane
	;(tern :: any).sha256 = prev_sha256
	;(tern :: any).timer = prev_timer
	;(tern :: any).process = prev_process
	tern.kv.set(const.KV_BOARD_CMD, prev_cmd)
	tern.kv.set(const.KV_BOARD_AGENT_STATE, prev_agent)
	tern.kv.set(const.KV_BOARD_PANES, prev_panes)
	tern.kv.set(const.KV_BOARD_SELECTIONS, prev_selections)
	pcall(tern.fs.remove, lpath)
	pcall(tern.fs.remove, lpath .. ".corrupt")
	pcall(tern.fs.remove, vprefs_path)
	pcall(tern.fs.remove, vprefs_path .. ".corrupt")

	if not ok_run then
		error(run_err, 0)
	end
end

local SAMPLE_NOTE = table.concat({
	"- [ ] 逾期死线一 📅 2026-12-16 ⏫ ➕ 2026-12-10 #demo 🆔 A1",
	"- [ ] 硬截止二 📅 2026-12-18 🛫 2026-12-20 ➕ 2026-12-12 #demo 🆔 A2",
	"- [ ] 硬截止三 📅 2026-12-18 ➕ 2026-12-15 #demo 🆔 A3",
	"- [ ] 未来开始任务 🛫 2026-12-25 ➕ 2026-12-15 #demo 🆔 A4",
	"- [ ] 计划今天普通任务 ⏳ 2026-12-18 ⏫ ➕ 2026-12-15 #api 🆔 A10",
	"- [ ] 计划明天任务 ⏳ 2026-12-19 ⏫ ➕ 2026-12-16 #api 🆔 A11",
	"- [ ] 未排期高优先级 🔺 ➕ 2026-12-16 #ops 🆔 A12",
	"- [ ] 未来截止任务 📅 2026-12-25 🔽 ➕ 2026-12-16 #demo 🆔 A13",
	"- [ ] 低优先级今日计划 ⏳ 2026-12-18 ⏬ ➕ 2026-12-16 #demo 🆔 A14",
	"- [ ] 暂无 ID 待同步任务",
	"- [/] 正在跑 Agent 的任务 ⏳ 2026-12-18 🔼 ➕ 2026-12-14 #demo 🆔 A20",
	"  💬 01a282e5-39d1-710e-9801-ac75c126f1f8 🌿 feat-a20 修复支付超时",
	"- [x] 已完成的历史任务 ✅ 2026-12-17 ⏫ 🆔 A99",
}, "\n") .. "\n"

-- ============================================================================
-- 用例 1：标题收口「Board」与 6 档优先级 / 硬截止 / 日期双视图投影
-- ============================================================================

test("title is unified to Board, 6 priority groups partition tasks, and hard deadlines stay unfiltered in date view", function()
	local src_map = parse_note_to_src_map(SAMPLE_NOTE)
	local proj = board_model.project(src_map, board_model.default_layout(), {
		today = "2026-12-18",
		view = "date",
		slice = "all",
		search = "不存在的关键词",
		hide_future_start = true,
	})
	equal(#proj.hard_deadlines, 3, "hard deadlines count includes overdue + today + future-start due today")
	equal(proj.hard_deadlines[1].id, "A1", "overdue deadline ranked first")
	equal(proj.unassigned_id_count, 1, "unassigned task counted")
	equal(proj.date_buckets[1].key, "1_hard_due", "date bucket 1 is hard due")
	equal(proj.date_buckets[1].total, 3, "date bucket 1 keeps all 3 hard deadlines even when search misses")

	local prio_proj = board_model.project(src_map, board_model.default_layout(), {
		today = "2026-12-18",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = true,
	})
	equal(#prio_proj.priority_groups, 6, "6 priority groups")
	equal(prio_proj.priority_groups_by_id["p1"].cards[1].id, "A12", "p1 highest card")
	equal(prio_proj.priority_groups_by_id["p2"].cards[1].id, "A1", "p2 high overdue card first")
	equal(prio_proj.priority_groups_by_id["p3"].cards[1].id, "A20", "p3 medium card")
	equal(prio_proj.priority_groups_by_id["p4"].cards[1].id, "A13", "p4 low card")
	equal(prio_proj.priority_groups_by_id["p5"].cards[1].id, "A14", "p5 lowest card")
	equal(prio_proj.priority_groups_by_id["p0"].cards[1].id, "A3", "p0 unassigned priority card (A2 hidden by future start)")

	with_host_env("/tmp/tern-org-title", SAMPLE_NOTE, { 1 }, function(h)
		local cx = h.make_cx(1)
		local st = h.def.init(cx, { h.dir }, nil)
		equal(h.def.title(st), "Board", "block title is strictly Board")
		h.def.unmount(st, cx)
	end)
end)

-- ============================================================================
-- 用例 2：配置门禁空态（缺 .tern/mdboard.json / 缺 scan_paths）、缺 inbox_path 提示与建卡拦截、首次扫描加载态
-- ============================================================================

test("config gate empty states: missing board.json, missing scan_paths, missing inbox_path banner & add-task block, initial scanning state", function()
	-- 2a. 未配置 .tern/mdboard.json -> 直接在 layer 弹出配置浮层
	with_host_env("/tmp/tern-org-missing-cfg", "", { 10 }, function(h)
		local cx = h.make_cx(10)
		local st = h.def.init(cx, { h.dir }, nil)
		local v = h.def.view(st, cx)
		local modal_node = find_node(v.layer, "modal-config-editor")
		assert(modal_node ~= nil, "missing_config renders modal-config-editor directly in layer")
		local txt = tree_text(modal_node)
		assert(txt:find("项目配置", 1, true) ~= nil, "config overlay heading")
		local meta_txt = if type(modal_node.p) == "table" and type(modal_node.p.meta) == "string" then modal_node.p.meta else ""
		assert((txt .. " " .. meta_txt):find(".tern/mdboard.json", 1, true) ~= nil, "config overlay mentions .tern/mdboard.json")
		assert(txt:find("scan_paths", 1, true) ~= nil, "config overlay renders scan_paths field")
		assert(txt:find("inbox_path", 1, true) ~= nil, "config overlay renders inbox_path field")
		assert(find_node(modal_node, "cfg-save") ~= nil, "save button present")
		assert(find_node(modal_node, "cfg-recheck") ~= nil, "recheck button present")
		h.def.unmount(st, cx)
	end, {
		missing_config = true,
		config_error = "未找到 .tern/mdboard.json",
		scan_paths_error = "Missing .tern/mdboard.json",
		inbox_path_error = "Missing .tern/mdboard.json",
		has_scanned = false,
	})

	-- 2b. 有 .tern/mdboard.json 但缺少 scan_paths -> 同样直接弹出配置浮层
	with_host_env("/tmp/tern-org-missing-scan", "", { 11 }, function(h)
		local cx = h.make_cx(11)
		local st = h.def.init(cx, { h.dir }, nil)
		local v = h.def.view(st, cx)
		assert(find_node(v.layer, "modal-config-editor") ~= nil, "scan_paths_error renders modal-config-editor in layer")
		h.def.unmount(st, cx)
	end, {
		missing_config = false,
		scan_paths_error = "Missing sync.scan_paths",
		config_error = "Missing sync.scan_paths",
		has_scanned = false,
	})

	-- 2c. 合法 scan_paths 但缺少 inbox_path -> 渲染补齐提示徽章，且 board_bridge 路由 op=add-task 被拦截
	with_host_env("/tmp/tern-org-missing-inbox", SAMPLE_NOTE, { 12 }, function(h)
		local cx = h.make_cx(12)
		local st = h.def.init(cx, { h.dir }, nil)
		local v = h.def.view(st, cx)
		assert(find_node(v.layer, "modal-config-editor") == nil, "cards still visible when only inbox_path missing")
		local sub_txt = tree_text(find_node(v.main, "toolbar-sub"))
		assert(
			sub_txt:find("缺少合法 sync.inbox_path", 1, true) ~= nil,
			"toolbar-sub warns about missing sync.inbox_path"
		)
		h.def.unmount(st, cx)
	end, {
		missing_config = false,
		scan_paths_error = nil,
		inbox_path_error = "Missing sync.inbox_path",
		has_scanned = true,
	})

	-- 2d. 手改 JSON 同时存在 sync.default_tag 与 agent.tag_sessions -> 看板顶栏渲染非阻断冲突 warning badge
	with_host_env("/tmp/tern-org-default-tag-conflict", SAMPLE_NOTE, { 13 }, function(h)
		local cx = h.make_cx(13)
		local st = h.def.init(cx, { h.dir }, nil)
		local v = h.def.view(st, cx)
		assert(find_node(v.layer, "modal-config-editor") == nil, "cards still visible when default_tag conflicts with tag_sessions")
		local sub_txt = tree_text(find_node(v.main, "toolbar-sub"))
		assert(
			sub_txt:find("sync.default_tag 与 agent.tag_sessions 冲突", 1, true) ~= nil,
			"toolbar-sub warns about default_tag vs tag_sessions conflict"
		)
		h.def.unmount(st, cx)
	end, {
		missing_config = false,
		scan_paths_error = nil,
		inbox_path_error = nil,
		default_tag_conflict_warning = "Conflicting sync.default_tag '#work' with agent.tag_sessions",
		has_scanned = true,
	})

	-- 验证 Window 侧 board_bridge 处理 op=add-task 时遇到缺失 inbox_path 会直接拦截并弹 Toast（不弹 prompt）
	bootstrap.install_runtime_ports()
	local saved_pid = state.projects_by_pid
	local saved_root = state.projects_by_root
	state.projects_by_pid = {}
	state.projects_by_root = {}
	local ok_b, err_b = pcall(function()
		local cfg = assert(config.load_config(
			"/tmp/tern-org-no-inbox",
			"/tmp/home",
			function()
				return '{"name":"NoInbox","sync":{"scan_paths":["notes"]}}'
			end,
			tern.json.decode
		))
		assert(cfg.inbox_path_error ~= nil, "config marks inbox_path_error")
		local proj = state.new_project_state(cfg, "/tmp/data")
		state.register_project(proj)

		local toasts: { { level: string, title: string, body: string } } = {}
		local prompt_called = false
		local fake_cx: any = {
			toast = function(_self: any, level: string, title: string, body: string)
				table.insert(toasts, { level = level, title = title, body = body or "" })
			end,
			prompt = function()
				prompt_called = true
				return { next = function() end }
			end,
		}
		local dec = board_bridge.handle_link({
			url = const.BOARD_LINK_PREFIX
				.. "pid="
				.. text.url_encode(proj.cfg.pid)
				.. "&root="
				.. text.url_encode(proj.cfg.root)
				.. "&op=add-task",
		} :: any, fake_cx)
		assert(dec ~= nil and dec.handled == true, "add-task link handled")
		equal(prompt_called, false, "add-task blocked before prompt when inbox_path missing")
		equal(#toasts, 1, "add-task emits blocking toast")
		equal(toasts[1].level, "error", "blocking toast level is error")
		assert(toasts[1].title:find("inbox_path", 1, true) ~= nil, "toast mentions inbox_path")
	end)
	state.projects_by_pid = saved_pid
	state.projects_by_root = saved_root
	if not ok_b then
		error(err_b, 0)
	end

	-- 2d. 首次扫描未完成（has_scanned=false 且 src_map 为空）-> 渲染「正在扫描 Markdown 源文档…」，推送后自动切换卡片
	with_host_env("/tmp/tern-org-initial-scan", "", { 13 }, function(h)
		local cx = h.make_cx(13)
		local st = h.def.init(cx, { h.dir }, nil)
		local v1 = h.def.view(st, cx)
		local scan_node = find_node(v1.main, "empty-initial-scan")
		assert(scan_node ~= nil, "renders empty-initial-scan before first scan completes")
		assert(tree_text(scan_node):find("正在扫描 Markdown 源文档…", 1, true) ~= nil, "shows scanning copy")

		-- 模拟同 VM sync_host 首次扫描完成并推送 subscribe_tasks
		h.set_src_map(parse_note_to_src_map("- [ ] 扫描完成后的首张卡片 🆔 A1\n"))
		h.set_snapshot_meta({ has_scanned = true, is_syncing = false })
		h.push_tasks_update()
		local v2 = h.def.view(st, cx)
		assert(find_node(v2.main, "empty-initial-scan") == nil, "initial scan placeholder cleared")
		assert(find_node(v2.main, "card-a1") ~= nil, "card A1 rendered after push")
		h.def.unmount(st, cx)
	end, {
		missing_config = false,
		scan_paths_error = nil,
		inbox_path_error = nil,
		has_scanned = false,
		is_syncing = true,
	})
end)

-- ============================================================================
-- 用例 3：layout.json 持久化与损坏恢复 + 双 Pane 同项目同步
-- ============================================================================

test("layout.json persists format=1 collapsed_groups, recovers from corrupt JSON, ignores legacy priority_orders, and syncs two live panes", function()
	local dir = "/tmp/tern-org-layout-sync"
	with_host_env(dir, SAMPLE_NOTE, { 21, 22 }, function(h)
		-- 写入损坏 JSON 验证恢复
		store.write_text(h.layout_path, "{ broken json")
		local loaded, corrupt = board_host_sync.load_layout_by_path(h.layout_path)
		equal(corrupt, true, "corrupt layout detected")
		equal(next(loaded.collapsed_groups), nil, "fallback to default layout")

		-- 旧版 layout.json 中的 priority_orders 会被安全忽略
		store.write_text(h.layout_path, '{"format":1,"priority_orders":{"p2":["a10"]},"collapsed_groups":{"p3":true}}')
		local legacy, legacy_corrupt = board_host_sync.load_layout_by_path(h.layout_path)
		equal(legacy_corrupt, false, "legacy layout parses cleanly")
		equal(legacy.collapsed_groups["p3"], true, "legacy collapsed_groups preserved")
		equal((legacy :: any).priority_orders, nil, "legacy priority_orders stripped")

		local cx1 = h.make_cx(21)
		local cx2 = h.make_cx(22)
		local st1 = h.def.init(cx1, { h.dir }, nil)
		local st2 = h.def.init(cx2, { h.dir }, nil)

		-- Pane 1 折叠 p4
		h.def.event(st1, { ev = "toggle", id = "main.grid.pg-p4", key = "pg-p4", collapsed = true }, cx1)
		equal(st1.layout.collapsed_groups["p4"], true, "pane 1 collapsed p4")
		equal(st2.layout.collapsed_groups["p4"], true, "pane 2 immediately synced collapse p4")

		-- Pane 2 折叠 p2，同时保留 Pane 1 的折叠态
		h.def.event(st2, { ev = "toggle", id = "main.grid.pg-p2", key = "pg-p2", collapsed = true }, cx2)
		equal(st1.layout.collapsed_groups["p4"], true, "pane 1 collapse preserved after pane 2 toggle")
		equal(st1.layout.collapsed_groups["p2"], true, "pane 1 synced p2 collapse from pane 2")

		h.def.unmount(st1, cx1)
		h.def.unmount(st2, cx2)
	end)
end)

-- ============================================================================
-- 用例 4：同 VM 直调 mutate_card_direct（跨优先级拖拽、快捷/自定义日期、失败保护不污染 layout）
-- ============================================================================

test("drag priority & date actions call mutate_card_direct directly without bridge round-trip and protect layout on failure", function()
	local dir = "/tmp/tern-org-direct-drag"
	with_host_env(dir, SAMPLE_NOTE, { 31 }, function(h)
		local cx = h.make_cx(31)
		local st = h.def.init(cx, { h.dir }, nil)

		-- 4a. 跨优先级拖拽：将 A10 (p2) 拖到 p1
		h.def.event(st, {
			ev = "action",
			act = "drop-priority",
			id = "main.grid.pg-p1.pl-p1",
			item = "main.grid.pg-p2.pl-p2.card-a10",
		}, cx)
		equal(#h.mutate_calls, 1, "drop-priority invoked mutate_card_direct once")
		equal(h.mutate_calls[1].id_key, "a10", "mutated card a10")
		equal(h.mutate_calls[1].patch.priority, "1", "priority patch is 1 (highest)")
		equal(h.src_map["a10"].priority, "1", "in-VM src_map updated")
		equal(#h.opened_urls, 0, "no board_bridge URL emitted for priority drag")

		-- 4b. 失败保护：mutate_card_direct 失败时不污染 layout.json 并发送错误 Toast
		h.set_mutate_override(function()
			return { ok = false, err = "disk readonly" }
		end)
		h.def.event(st, {
			ev = "action",
			act = "drop-priority",
			id = "main.grid.pg-p5.pl-p5",
			item = "main.grid.pg-p1.pl-p1.card-a10",
		}, cx)
		equal(h.src_map["a10"].priority, "1", "failed drag leaves priority unchanged")
		assert(#h.opened_urls == 1 and h.opened_urls[1]:find("op=toast", 1, true) ~= nil, "error toast sent")
		h.set_mutate_override(nil)

		-- 4c. 快捷日期与自定义日历弹窗均直调 mutate_card_direct
		local calls_before = #h.mutate_calls
		local urls_before = #h.opened_urls
		h.def.event(st, { ev = "action", act = "set-due", value = "a10:0" }, cx)
		h.def.event(st, { ev = "action", act = "sched-only", value = "a10:+1" }, cx)
		equal(#h.mutate_calls, calls_before + 2, "set-due and sched-only both call mutate_card_direct")
		assert(type(h.mutate_calls[calls_before + 1].patch.due) == "string", "due ISO date set")
		assert(type(h.mutate_calls[calls_before + 2].patch.scheduled) == "string", "scheduled ISO date set")
		equal(#h.opened_urls, urls_before, "date shortcuts never round-trip through board_bridge")

		-- 自定义日期弹窗
		h.def.event(st, { ev = "action", act = "open-custom-date", value = "due:a10" }, cx)
		assert(st.active_modal ~= nil and st.active_modal.kind == "custom_date", "custom_date modal opened")
		;(st.active_modal :: any).text = "2026-12-31"
		h.def.event(st, { ev = "action", act = "custom-date-confirm" }, cx)
		equal(h.src_map["a10"].due, "2026-12-31", "custom date written via mutate_card_direct")
		equal(st.active_modal, nil, "custom date modal closed")

		h.def.unmount(st, cx)
	end)
end)

-- ============================================================================
-- 用例 5：同 Block 编辑层（标题/备注/泳道/优先级/标签/删除 + CAS 冲突刷新与 Toast）
-- ============================================================================

test("in-block task editor calls mutate_card_direct & delete_card_direct, passes expected_clean_title/expected_notes, and heals CAS conflicts", function()
	local dir = "/tmp/tern-org-editor-cas"
	local note = table.concat({
		"- [ ] 原始标题 #demo 🆔 A1",
		"  初始备注行",
		"  💬 01a282e5-39d1-710e-9801-ac75c126f1f8 🌿 feat-a1 会话标题",
		"- [ ] 第二张任务 #ops 🆔 A2",
	}, "\n") .. "\n"

	with_host_env(dir, note, { 41 }, function(h)
		local cx = h.make_cx(41)
		local st = h.def.init(cx, { h.dir }, nil)

		-- 打开编辑层
		h.def.event(st, { ev = "action", act = "edit-task", value = "a1" }, cx)
		assert(st.active_modal ~= nil and st.active_modal.kind == "task_editor", "task editor opened")
		local ed = st.active_modal :: board_host_sync.TaskEditorModalState
		equal(ed.title_baseline, "原始标题", "title baseline initialized")
		equal(ed.notes_baseline, "初始备注行", "notes baseline initialized")

		-- 5a. 修改泳道、优先级、标签均直调 mutate_card_direct
		local urls_before = #h.opened_urls
		h.def.event(st, { ev = "action", act = "editor-set-lane", value = "Doing" }, cx)
		h.def.event(st, { ev = "action", act = "editor-set-priority", value = "2" }, cx)
		h.def.event(st, { ev = "action", act = "editor-toggle-tag", value = "ops" }, cx)
		equal(h.src_map["a1"].lane, "Doing", "lane updated directly")
		equal(h.src_map["a1"].priority, "2", "priority updated directly")
		equal(#h.opened_urls, urls_before, "editor lane/priority/tag never emit bridge URL")

		-- 5b. 正常保存标题与备注：验证传递 expected_clean_title / expected_notes
		h.def.event(st, { ev = "focus", key = "editor-title-input" }, cx)
		h.def.event(st, { ev = "edit", key = "editor-title-input", from = 0, to = text.utf16_len("原始标题"), text = "更新后标题" }, cx)
		h.drain_timers()
		local last_title_call = h.mutate_calls[#h.mutate_calls]
		equal(last_title_call.patch.clean_title, "更新后标题", "title patch value")
		equal(last_title_call.patch.expected_clean_title, "原始标题", "CAS expected_clean_title passed")
		equal(ed.title_baseline, "更新后标题", "title baseline updated after save")
		equal(ed.title_dirty, false, "title dirty cleared")

		h.def.event(st, { ev = "focus", key = "editor-notes-editor" }, cx)
		h.def.event(st, { ev = "edit", key = "editor-notes-editor", from = 0, to = text.utf16_len("初始备注行"), text = "新备注内容" }, cx)
		h.drain_timers()
		local last_notes_call = h.mutate_calls[#h.mutate_calls]
		equal(last_notes_call.patch.notes, "新备注内容", "notes patch value")
		equal(last_notes_call.patch.expected_notes, "初始备注行", "CAS expected_notes passed")
		equal(ed.notes_baseline, "新备注内容", "notes baseline updated after save")
		-- SM01 元数据完整保留
		assert(h.src_map["a1"].body:find("💬 01a282e5-39d1-710e-9801-ac75c126f1f8", 1, true) ~= nil, "SM01 session link preserved")

		-- 5c. 模拟外部并发修改标题 -> 触发 CAS 冲突 -> 自动刷新为外部最新标题并弹警告 Toast
		h.src_map["a1"].clean_title = "外部 Obsidian 改写的标题"
		h.def.event(st, { ev = "edit", key = "editor-title-input", from = 0, to = text.utf16_len("更新后标题"), text = "本地冲突标题" }, cx)
		h.drain_timers()
		equal(ed.title_text, "外部 Obsidian 改写的标题", "title refreshed to disk truth on CAS conflict")
		equal(ed.title_baseline, "外部 Obsidian 改写的标题", "title baseline synced to disk truth")
		equal(ed.title_dirty, false, "title dirty cleared after CAS conflict refresh")
		local last_toast_p = board_bridge.parse_link_url(h.opened_urls[#h.opened_urls])
		assert(
			last_toast_p ~= nil and last_toast_p.op == "toast" and last_toast_p.level == "warning"
				and (last_toast_p.title or ""):find("标题存在外部并发修改", 1, true) ~= nil,
			"CAS conflict warning toast emitted for title"
		)

		-- 5d. 模拟外部并发修改备注 -> 触发 CAS 冲突 -> 自动刷新为外部最新备注并弹警告 Toast
		local ext_meta = task_body.parse_body_metadata(h.src_map["a1"].body)
		ext_meta.notes = "外部 Obsidian 改写的备注"
		h.src_map["a1"].body = task_body.render_body_metadata(ext_meta)
		h.def.event(st, { ev = "edit", key = "editor-notes-editor", from = 0, to = text.utf16_len("新备注内容"), text = "本地冲突备注" }, cx)
		h.drain_timers()
		equal(ed.notes_text, "外部 Obsidian 改写的备注", "notes refreshed to disk truth on CAS conflict")
		equal(ed.notes_baseline, "外部 Obsidian 改写的备注", "notes baseline synced to disk truth")
		equal(ed.notes_dirty, false, "notes dirty cleared after CAS conflict refresh")
		local notes_toast_p = board_bridge.parse_link_url(h.opened_urls[#h.opened_urls])
		assert(
			notes_toast_p ~= nil and notes_toast_p.op == "toast" and notes_toast_p.level == "warning"
				and (notes_toast_p.title or ""):find("备注存在外部并发修改", 1, true) ~= nil,
			"CAS conflict warning toast emitted for notes"
		)

		-- 5e. 行内二次确认删除 -> 直调 delete_card_direct -> 关闭编辑层
		h.def.event(st, { ev = "action", act = "editor-delete-request" }, cx)
		equal(ed.delete_confirm, true, "inline delete confirm armed")
		h.def.event(st, { ev = "action", act = "editor-delete-confirm" }, cx)
		equal(#h.delete_calls, 1, "delete_card_direct called once")
		equal(h.delete_calls[1].id_key, "a1", "deleted a1")
		equal(h.src_map["a1"], nil, "a1 removed from src_map")
		equal(st.active_modal, nil, "editor closed after deletion")

		-- 5f. Window -> Host 定向命令 open_editor / select_card
		local delivered = board_host.handle_message({
			data = {
				kind = const.BOARD_CMD_KIND,
				pid = h.pid,
				op = "open_editor",
				id_key = "a2",
				cmd_id = "test-5f:1",
			},
		}, nil)
		equal(delivered, true, "open_editor command delivered to live pane")
		assert(st.active_modal ~= nil and st.active_modal.kind == "task_editor", "editor opened for a2")
		equal((st.active_modal :: any).id_key, "a2", "editor targeting a2")

		h.def.unmount(st, cx)
	end)
end)

-- ============================================================================
-- 用例 6：AI 自动排优先级端到端 + 单步撤销（直调 batch_mutate_cards_direct + CAS 守卫）
-- ============================================================================

test("AI prioritize parses JSON, applies via batch_mutate_cards_direct, and single-step undo respects CAS", function()
	local sample_proj = board_model.project(
		parse_note_to_src_map("- [ ] 核心任务 🆔 A2\n"),
		board_model.default_layout(),
		{ today = "2026-12-18", view = "priority", slice = "all", search = "", hide_future_start = true }
	)
	local parsed, perr = board_ai.parse_response(
		'```json\n{"items":[{"id":"A2","priority":"1","reason":"核心死线"},{"id":"UNKNOWN","priority":"2","reason":"忽略"}]}\n```',
		{ assert(sample_proj.cards_by_key["a2"]) },
		tern.json.decode
	)
	equal(perr, nil, "parse_response err")
	assert(parsed ~= nil and #parsed.items == 1 and parsed.items[1].id_key == "a2", "unknown ID ignored and A2 parsed")

	local num_proj = board_model.project(
		parse_note_to_src_map("- [ ] 纯数字任务 🆔 12\n"),
		board_model.default_layout(),
		{ today = "2026-12-18", view = "priority", slice = "all", search = "", hide_future_start = true }
	)
	local parsed_num, perr_num = board_ai.parse_response(
		'{"items":[{"id":12,"priority":"2","reason":"纯数字 ID 兼容 number"}]}',
		{ assert(num_proj.cards_by_key["12"]) },
		tern.json.decode
	)
	equal(perr_num, nil, "parse_response numeric id err")
	assert(parsed_num ~= nil and #parsed_num.items == 1 and parsed_num.items[1].id_key == "12", "JSON number id 12 parsed")

	local dir = "/tmp/tern-org-ai-direct"
	local note = table.concat({
		"- [ ] 待排期任务一 🆔 A1",
		"- [ ] 待排期任务二 🆔 A2",
	}, "\n") .. "\n"

	with_host_env(dir, note, { 51 }, function(h)
		local cx = h.make_cx(51)
		local st = h.def.init(cx, { h.dir }, nil)

		h.set_proc_result({
			status = 0,
			stdout = '{"items":[{"id":"A1","priority":"1","reason":"最高优先"},{"id":"A2","priority":"2","reason":"次高优先"}]}',
			stderr = "",
		})

		h.def.event(st, { ev = "action", act = "open-ai-prioritize" }, cx)
		h.def.event(st, { ev = "action", act = "ai-start" }, cx)
		equal(st.ai.phase, "preview", "AI reached preview phase")

		-- 应用 AI 建议 -> 直调 batch_mutate_cards_direct
		h.def.event(st, { ev = "action", act = "ai-apply" }, cx)
		equal(#h.batch_calls, 1, "ai-apply called batch_mutate_cards_direct once")
		equal(h.src_map["a1"].priority, "1", "A1 updated to p1")
		equal(h.src_map["a2"].priority, "2", "A2 updated to p2")
		assert(st.ai_last_undo ~= nil, "undo snapshot saved")

		-- 人工修改 A2 优先级为 4（模拟应用后手工调整），再点击撤销 -> A1 恢复无优先级，A2 受 CAS 守卫保护不被回滚
		h.src_map["a2"].priority = "4"
		h.def.event(st, { ev = "action", act = "ai-undo-last" }, cx)
		equal(#h.batch_calls, 2, "ai-undo-last called batch_mutate_cards_direct")
		equal(h.src_map["a1"].priority, nil, "A1 reverted to unassigned priority")
		equal(h.src_map["a2"].priority, "4", "A2 manual edit protected by expected_priority CAS guard")

		h.def.unmount(st, cx)
	end)
end)

-- ============================================================================
-- 用例 7：键盘工作流、实时 Agent 状态高亮、多会话行点击与 board_bridge 职责收窄
-- ============================================================================

test("keyboard workflow, live agent card highlight, session row click, and board_bridge narrowed scope", function()
	local sid1 = "01a282e5-39d1-710e-9801-ac75c126f1f8"
	local dir = "/tmp/tern-org-bridge-narrow"
	with_host_env(dir, SAMPLE_NOTE, { 61 }, function(h)
		tern.kv.set(const.KV_BOARD_AGENT_STATE, {
			[sid1] = { pane = 99, session_id = sid1, state = "working" },
		})
		local cx = h.make_cx(61)
		local st = h.def.init(cx, { h.dir }, nil)

		-- 键盘 / 聚焦搜索、Esc 退出搜索、Down/Enter 打开编辑层
		equal(h.def.key(st, { name = "/", text = "/" }, cx), true, "/ focuses search")
		equal(st.search_focused, true, "search focused")
		equal(h.def.key(st, { name = "escape" }, cx), true, "Esc blurs search")
		equal(st.search_focused, false, "search blurred")
		st.selected_id = "a20"
		equal(h.def.key(st, { name = "enter" }, cx), true, "Enter opens editor for selected card")
		assert(st.active_modal ~= nil and st.active_modal.kind == "task_editor", "editor opened via Enter")
		h.def.event(st, { ev = "action", act = "close-modal" }, cx)

		-- 验证实时 Agent 状态高亮与会话行点击路由携带 sid
		local proj = assert(st.projection)
		equal(proj.cards_by_key["a20"].agent_state, "working", "a20 reflects live working state")
		local v = h.def.view(st, cx)
		local card_node = find_node(v.main, "card-a20")
		assert(card_node ~= nil, "card-a20 rendered")
		assert(tree_text(card_node):find("修复支付超时", 1, true) ~= nil, "session title rendered on card")

		h.def.event(st, { ev = "action", act = "open-session", value = "a20:" .. sid1 }, cx)
		local p = board_bridge.parse_link_url(h.opened_urls[#h.opened_urls])
		assert(p ~= nil and p.op == "open-session" and p.id == "a20" and p.sid == sid1, "open-session routes sid")

		h.def.unmount(st, cx)
	end)

	-- 验证 board_bridge 仅路由命令/会话/Worktree/同步/弹窗/Toast，不再承载纯数据编辑
	bootstrap.install_runtime_ports()
	local saved_pid = state.projects_by_pid
	local saved_root = state.projects_by_root
	state.projects_by_pid = {}
	state.projects_by_root = {}
	local ok_br, err_br = pcall(function()
		local cfg = assert(config.load_config(
			"/tmp/tern-org-bridge-proj",
			"/tmp/home",
			function()
				return '{"name":"BridgeDemo","sync":{"scan_paths":["notes"],"inbox_path":"notes/Inbox.md"}}'
			end,
			tern.json.decode
		))
		local proj = state.new_project_state(cfg, "/tmp/data")
		state.register_project(proj)

		local synced = 0
		local toasts: { { level: string, title: string } } = {}
		local fake_cx: any = {
			toast = function(_self: any, level: string, title: string, _body: string?)
				table.insert(toasts, { level = level, title = title })
			end,
		}
		board_bridge.set_project_sync_handler(function(_cx, _p)
			synced += 1
		end)

		-- 1. op=toast
		board_bridge.handle_link({
			url = const.BOARD_LINK_PREFIX .. "op=toast&level=success&title=" .. text.url_encode("同步完成"),
		} :: any, fake_cx)
		equal(#toasts, 1, "op=toast routed")
		equal(toasts[1].title, "同步完成", "toast title decoded")

		-- 2. op=sync
		board_bridge.handle_link({
			url = const.BOARD_LINK_PREFIX
				.. "pid="
				.. text.url_encode(proj.cfg.pid)
				.. "&op=sync",
		} :: any, fake_cx)
		equal(synced, 1, "op=sync routed to project_sync_handler")

		-- 3. 已废弃的纯数据编辑操作（如 edit-card / set-priority / delete-card）不再被桥接器执行
		local resolve_called = false
		local orig_resolve = cmd_ports.host().resolve_card_snapshot_by_id_async
		cmd_ports.host().resolve_card_snapshot_by_id_async = function(...)
			resolve_called = true
		end
		for _, legacy_op in ipairs({ "edit-card", "set-priority", "set-due", "delete-card", "batch-priority" }) do
			local dec = board_bridge.handle_link({
				url = const.BOARD_LINK_PREFIX
					.. "pid="
					.. text.url_encode(proj.cfg.pid)
					.. "&op="
					.. legacy_op
					.. "&id=a1",
			} :: any, fake_cx)
			assert(dec ~= nil and dec.handled == true, "legacy op ignored cleanly without falling through")
		end
		cmd_ports.host().resolve_card_snapshot_by_id_async = orig_resolve
		equal(resolve_called, false, "board_bridge never resolves/mutates cards for removed pure-data ops")

		-- 3.5 op=pick-session-link 正确调用 5 参 cmd_session.prompt_and_pick_omp_session、写回会话链接并对齐推进 Backlog/Ready -> Doing
		local picked_args: { sid: string?, title: string?, wt: string?, advance: boolean?, unique: boolean? } = {}
		local orig_pick = cmd_session.prompt_and_pick_omp_session
		local orig_resolve2 = cmd_ports.host().resolve_card_snapshot_by_id_async
		local orig_mutate_card_sync = source_sync.mutate_card
		cmd_ports.host().resolve_card_snapshot_by_id_async = function(_p, _id, _cx, cb)
			cb("a1", {
				id_key = "a1",
				card_id = "A1",
				task_id = "A1",
				lane = "Backlog",
				raw_text = "Task A1 🆔 A1",
				clean_title = "Task A1",
				body = "",
				tags = { "app" },
				source_path = "/tmp/v/inbox.md",
				source_line = 1,
			}, nil, _cx)
		end
		cmd_session.prompt_and_pick_omp_session = function(pick_cx, _p, _tags, _excl, on_picked)
			assert(type(on_picked) == "function", "5th arg on_picked must be a function (no stray id_key arg)")
			on_picked("11111111-1111-4111-8111-111111111111", "Picked Title", pick_cx, "feat-picked")
		end
		source_sync.mutate_card = function(_p, _id, patch)
			picked_args.advance = patch.advance_to_doing
			picked_args.unique = patch.enforce_unique_session_id
			if patch.session_link_upsert then
				picked_args.sid = patch.session_link_upsert.session_id
				picked_args.title = patch.session_link_upsert.title
				picked_args.wt = patch.session_link_upsert.worktree_branch
			end
			return true, nil, false
		end
		board_bridge.handle_link({
			url = const.BOARD_LINK_PREFIX
				.. "pid="
				.. text.url_encode(proj.cfg.pid)
				.. "&op=pick-session-link&id=a1",
		} :: any, fake_cx)
		cmd_session.prompt_and_pick_omp_session = orig_pick
		cmd_ports.host().resolve_card_snapshot_by_id_async = orig_resolve2
		source_sync.mutate_card = orig_mutate_card_sync
		equal(picked_args.sid, "11111111-1111-4111-8111-111111111111", "pick-session-link upserted session_id")
		equal(picked_args.title, "Picked Title", "pick-session-link upserted title")
		equal(picked_args.wt, "feat-picked", "pick-session-link upserted worktree_branch")
		equal(picked_args.advance, true, "pick-session-link enables advance_to_doing")
		equal(picked_args.unique, true, "pick-session-link enables enforce_unique_session_id")

		-- 4. open_board_for_root 去重：已有同项目窗格时直接 focus，不新建 tab；
		--    但仅有静态标题 "Board" 且无 KV/CWD 归属信息的窗格不得跨项目误命中
		local focused_pane: number? = nil
		local new_block_calls = 0
		local pane_list: { any } = {
			{ pane = 77, tab = 100, kind = "block", block = const.BOARD_BLOCK_KIND, title = "Board", cwd = cfg.root },
		}
		local tab_cx: any = {
			session = {
				focused = function() return 1 end,
				tab_of = function() return 100 end,
				sessions = function() return { { current = true, tabs = { 100 } } } end,
				panes = function()
					return pane_list
				end,
			},
			layout = {
				focus = function(_self: any, p_id: number)
					focused_pane = p_id
				end,
			},
			new_block = function()
				new_block_calls += 1
				return 88
			end,
			toast = function() end,
		}
		board_bridge.open_board_for_root(tab_cx, cfg.root, nil)
		equal(focused_pane, 77, "open_board_for_root focused existing Board pane")
		equal(new_block_calls, 0, "open_board_for_root did not spawn duplicate tab")

		focused_pane = nil
		pane_list = {
			{ pane = 78, tab = 100, kind = "block", block = const.BOARD_BLOCK_KIND, title = "Board", cwd = "" },
		}
		board_bridge.open_board_for_root(tab_cx, cfg.root, nil)
		equal(focused_pane, nil, "open_board_for_root does not falsely focus unattributed Board pane")
		equal(new_block_calls, 1, "open_board_for_root opens a new tab when existing Board pane lacks KV/CWD")

		board_bridge.set_project_sync_handler(nil)
	end)
	state.projects_by_pid = saved_pid
	state.projects_by_root = saved_root
	if not ok_br then
		error(err_br, 0)
	end
end)

-- ============================================================================
-- 用例 8：board_model 正文混合内联与独立 worktree 分支保序 + 相对日期标签
-- ============================================================================

test("board_model preserves document order for mixed worktree branches and board_cards formats relative labels", function()
	local md = table.concat({
		"- [ ] 混合分支顺序任务 🆔 A50",
		"  🌿 feat-standalone-first",
		"  💬 11111111-1111-4111-8111-111111111111 🌿 feat-inline-second 会话二",
		"  🌿 feat-standalone-third",
	}, "\n") .. "\n"
	local proj = board_model.project(parse_note_to_src_map(md), board_model.default_layout(), {
		today = "2026-12-18",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = true,
	})
	local card = assert(proj.cards_by_key["a50"])
	equal(#card.worktree_branches, 3, "3 branches extracted")
	equal(card.worktree_branches[1], "feat-standalone-first", "branch 1 order preserved")
	equal(card.worktree_branches[2], "feat-inline-second", "branch 2 order preserved")
	equal(card.worktree_branches[3], "feat-standalone-third", "branch 3 order preserved")

	local targets = board_cards.compute_date_targets("2026-12-18")
	equal(targets.today, "2026-12-18", "today target")
	equal(targets.tomorrow, "2026-12-19", "tomorrow target")
end)

-- ============================================================================
-- 用例 9：顶部「已完成」勾选框（投影、排序、范围/日期视图、拖拽隔离、AI 隔离与持久化）
-- ============================================================================

test("show_done checkbox filters, orders, isolates drag/AI, and persists across reload", function()
	local md = table.concat({
		"- [ ] 高优今日未完成 ⏫ 📅 2026-12-18 🆔 A1",
		"- [x] 高优今日已完成 ⏫ 📅 2026-12-18 ✅ 2026-12-18 🆔 A2",
		"- [x] 高优未来开始已完成 ⏫ 🛫 2026-12-25 📅 2026-12-19 ✅ 2026-12-18 🆔 A3",
		"- [x] 中优无日期已完成 🔼 ✅ 2026-12-17 🆔 A4",
		"- [x] 高优远期已完成 ⏫ 📅 2026-12-28 ✅ 2026-12-18 🆔 A5",
		"- [ ] 中优未完成 🔼 🆔 A6",
	}, "\n") .. "\n"
	local src_map = parse_note_to_src_map(md)
	local layout = board_model.default_layout()

	-- 1. 默认 show_done = false：不出现已完成任务，slice_counts 仅统计未完成
	local proj_off = board_model.project(src_map, layout, {
		today = "2026-12-18",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = true,
	})
	equal(proj_off.total_open, 2, "total_open == 2")
	equal(proj_off.total_done, 4, "total_done == 4")
	equal(proj_off.matched_count, 2, "default matched_count excludes done")
	equal(proj_off.slice_counts.all, 2, "default slice all excludes done")
	equal(proj_off.slice_counts.today, 2, "default slice today excludes done")
	equal(proj_off.slice_counts.tomorrow, 2, "default slice tomorrow excludes done")
	equal(proj_off.slice_counts.week, 2, "default slice week excludes done")

	equal(#proj_off.hard_deadlines, 1, "default hard_deadlines excludes done A2 when show_done=false")

	-- 2. show_done = true + 全部范围：已完成排在未完成之后，未来 start_date 与未完成同口径折叠
	local proj_all = board_model.project(src_map, layout, {
		today = "2026-12-18",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = true,
		show_done = true,
	})
	equal(proj_all.matched_count, 5, "show_done all hides future-start done A3 just like open tasks")
	equal(proj_all.future_start_count, 1, "future_start_count tracks A3 when hidden")
	equal(proj_all.slice_counts.all, 5, "slice_counts.all excludes deferred A3")
	equal(proj_all.slice_counts.today, 4, "slice_counts.today includes today/unplanned done (A1,A2,A4,A6)")
	equal(proj_all.slice_counts.tomorrow, 4, "slice_counts.tomorrow also defers A3 (start 12-25 > tomorrow 12-19)")
	equal(proj_all.slice_counts.week, 4, "slice_counts.week excludes far done A5 (12-28 > 12-25) and deferred A3")
	local p2_all = proj_all.priority_groups_by_id["p2"]
	equal(#p2_all.cards, 3, "p2 has 1 open + 2 visible done (A3 deferred)")
	equal(p2_all.cards[1].id_key, "a1", "open card strictly precedes done cards despite manual order")
	equal(p2_all.cards[2].is_done, true, "second card in p2 is done")

	-- 关闭未开始折叠时，未来 start_date 的已完成任务 A3 正常展开
	local proj_all_unfolded = board_model.project(src_map, layout, {
		today = "2026-12-18",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = false,
		show_done = true,
	})
	equal(proj_all_unfolded.matched_count, 6, "unfolding future start shows A3")
	equal(proj_all_unfolded.future_start_count, 1, "future_start_count stays 1 when unfolded")
	local has_a3_unfolded = false
	for _, c in ipairs(proj_all_unfolded.priority_groups_by_id["p2"].cards) do
		if c.id_key == "a3" then
			has_a3_unfolded = true
		end
	end
	equal(has_a3_unfolded, true, "unfolding future start makes A3 visible in p2")

	-- 3. 范围切片（today / tomorrow）与搜索对已完成同口径生效
	local proj_today = board_model.project(src_map, layout, {
		today = "2026-12-18",
		view = "priority",
		slice = "today",
		search = "",
		hide_future_start = true,
		show_done = true,
	})
	equal(proj_today.matched_count, 4, "today slice includes A1, A2, A4, A6")
	local proj_search = board_model.project(src_map, layout, {
		today = "2026-12-18",
		view = "priority",
		slice = "all",
		search = "远期已完成",
		hide_future_start = true,
		show_done = true,
	})
	equal(proj_search.matched_count, 1, "search matches done card when show_done=true")
	equal(proj_search.priority_groups_by_id["p2"].cards[1].id_key, "a5", "matched done card A5")

	-- 3b. 跨视图一致性：start_date == tomorrow 的任务在「优先级·明天」与「日期视图」下均只在勾选未开始时可见
	local tomorrow_start_map = parse_note_to_src_map(
		"- [ ] 明日开始任务 🛫 2026-12-19 ⏳ 2026-12-19 🆔 B1\n"
	)
	for _, vcase in ipairs({
		{ label = "priority-tomorrow", view = "priority", slice = "tomorrow" },
		{ label = "date", view = "date", slice = "all" },
	}) do
		local proj_hidden = board_model.project(tomorrow_start_map, layout, {
			today = "2026-12-18",
			view = vcase.view,
			slice = vcase.slice,
			search = "",
			hide_future_start = true,
		})
		equal(proj_hidden.matched_count, 0, vcase.label .. " hides start_date==tomorrow when hide_future_start=true")
		equal(proj_hidden.future_start_count, 1, vcase.label .. " counts start_date==tomorrow in future_start_count")
		equal(proj_hidden.slice_counts.tomorrow, 0, vcase.label .. " slice_counts.tomorrow excludes future-start when hidden")

		local proj_shown = board_model.project(tomorrow_start_map, layout, {
			today = "2026-12-18",
			view = vcase.view,
			slice = vcase.slice,
			search = "",
			hide_future_start = false,
		})
		equal(proj_shown.matched_count, 1, vcase.label .. " shows start_date==tomorrow when hide_future_start=false")
		equal(proj_shown.future_start_count, 1, vcase.label .. " future_start_count stays 1 when unfolded")
		equal(proj_shown.slice_counts.tomorrow, 1, vcase.label .. " slice_counts.tomorrow includes future-start when unfolded")
	end

	-- 4. 日期视图：与未完成完全一致（due<=today 进 1_hard_due 且排在未完成之后，未来 start_date 按同口径折叠）
	local proj_date = board_model.project(src_map, layout, {
		today = "2026-12-18",
		view = "date",
		slice = "all",
		search = "",
		hide_future_start = false,
		show_done = true,
	})
	local bucket_by_key: { [string]: board_model.DateBucket } = {}
	for _, b in ipairs(proj_date.date_buckets) do
		bucket_by_key[b.key] = b
	end
	equal(bucket_by_key["1_hard_due"].total, 2, "1_hard_due includes both open A1 and done A2 when show_done=true")
	equal(#bucket_by_key["1_hard_due"].subgroups, 6, "non-empty date bucket always renders all 6 priority subgroups")
	local hd_p2 = bucket_by_key["1_hard_due"].subgroups[2]
	equal(hd_p2.priority_group_id, "p2", "subgroup 2 is p2")
	equal(hd_p2.cards[1].id_key, "a1", "1_hard_due puts open A1 before done A2")
	equal(hd_p2.cards[2].id_key, "a2", "1_hard_due puts done A2 after open A1")
	equal(#bucket_by_key["1_hard_due"].subgroups[1].cards, 0, "empty priority subgroup p1 is preserved for drag drop")
	equal(bucket_by_key["3_tomorrow"].total, 1, "done A3 with due==tomorrow falls into 3_tomorrow when unfolded")
	equal(bucket_by_key["6_unplanned"].total, 2, "unplanned has open A6 and done A4")
	equal(#bucket_by_key["6_unplanned"].subgroups, 6, "unplanned bucket renders all 6 priority subgroups")
	local unplanned_p3 = bucket_by_key["6_unplanned"].subgroups[3]
	equal(unplanned_p3.priority_group_id, "p3", "subgroup 3 is p3")
	equal(unplanned_p3.cards[1].id_key, "a6", "date subgroup puts open A6 before done A4")
	equal(unplanned_p3.cards[2].id_key, "a4", "date subgroup puts done A4 after open A6")

	-- 5. AI 排优先级隔离：即使 show_done = true，候选集也绝不包含已完成任务
	local ai_sel = board_ai.select_candidates(proj_all, "current")
	equal(ai_sel.total_eligible, 2, "AI candidates exclude all done cards even when show_done=true")
	for _, c in ipairs(ai_sel.cards) do
		equal(c.is_done, false, "AI candidate must not be done")
	end

	-- 6. 视图渲染：工具栏位置、勾选状态、已完成卡片样式与非拖拽隔离、选中隐藏快捷条
	local ui = board_host_sync.ui()
	local view_prio = board_view.build(ui, proj_all, layout, {
		project_name = "demo",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = true,
		show_done = true,
		selected_id = "a2",
		layout_corrupt = false,
		cols = 140,
	})
	local top_row = assert(find_node(view_prio.main, "toolbar-top"))
	local keys_order: { string } = {}
	for _, ch in ipairs(top_row.c) do
		if type(ch.p) == "table" and type(ch.p.key) == "string" then
			table.insert(keys_order, ch.p.key)
		end
	end
	equal(keys_order[1], "view-group", "priority toolbar has view-group")
	equal(keys_order[2], "slice-group", "priority toolbar has slice-group")
	equal(keys_order[3], "show-future-group", "priority toolbar places show-future-group right before show-done-group")
	equal(keys_order[4], "show-done-group", "priority toolbar places show-done-group right after show-future-group")
	local future_cb_node = assert(find_node(view_prio.main, "toggle-future-start"))
	equal(future_cb_node.p.type, "checkbox", "toggle-future-start is a checkbox")
	equal(future_cb_node.p.checked, false, "future checkbox reflects hide_future_start=true")
	equal(
		tree_text(assert(find_node(view_prio.main, "show-future-group"))):find("未开始 %(1%)", 1) ~= nil,
		true,
		"future checkbox label shows future_start_count"
	)
	local sub_row = find_node(view_prio.main, "toolbar-sub")
	equal(if sub_row ~= nil then find_node(sub_row, "toggle-future-start") else nil, nil, "toolbar-sub no longer renders duplicate future-start button")
	local cb_node = assert(find_node(view_prio.main, "toggle-show-done"))
	equal(cb_node.p.checked, true, "checkbox reflects show_done=true")
	equal(tree_text(assert(find_node(view_prio.main, "show-done-group"))):find("已完成 %(4%)", 1) ~= nil, true, "checkbox label shows total_done count")

	-- 优先级列中每张卡片独占单子元素 drag 容器（禁用同组排序并允许同组卡片 drop 合并）
	local pl_p2 = assert(find_node(view_prio.main, "pl-p2"))
	local pl_done_p2 = assert(find_node(view_prio.main, "pl-done-p2"))
	equal(pl_p2.p.drag, nil, "open list disables same-group reorder drag")
	equal(pl_done_p2.p.drag, nil, "done list disables same-group reorder drag")
	equal(pl_done_p2.p.drop, "drop-priority", "done list supports cross-priority drop")
	local dw_a1 = assert(find_node(pl_p2, "dw-a1"))
	equal(dw_a1.p.drag, "drag-priority", "open card wrapped in single-child drag slot")
	local dw_a2 = assert(find_node(pl_done_p2, "dw-a2"))
	equal(dw_a2.p.drag, "drag-priority", "done card wrapped in single-child drag slot")
	local card_a2 = assert(find_node(pl_done_p2, "card-a2"))
	equal(card_a2.p.drop, "drop-card", "done card supports drop target")
	equal(tostring(card_a2.p.role):find("board.card-done", 1, true) ~= nil, true, "done card has board.card-done role")
	local title_a2 = assert(find_node(card_a2, "card-title-text"))
	equal(tostring(title_a2.p.role):find("board.card-done-title", 1, true) ~= nil, true, "done title has line-through role")
	local done_icon_a2 = assert(find_node(card_a2, "card-done-icon"))
	equal(done_icon_a2.p.name, "check", "done card shows native check icon")
	equal(tree_text(card_a2):find("2026-12-18", 1, true) ~= nil, true, "done card shows completed date")
	equal(find_node(card_a2, "card-agent"), nil, "selected done card hides agent action strip")
	equal(find_node(card_a2, "card-dates"), nil, "selected done card hides date quick buttons")
	equal(find_node(card_a2, "card-edit-task") ~= nil, true, "selected done card keeps edit icon button")

	-- 日期视图下工具栏无 slice-group，show-done-group 紧跟 view-group
	local view_date = board_view.build(ui, proj_date, layout, {
		project_name = "demo",
		view = "date",
		slice = "all",
		search = "",
		hide_future_start = true,
		show_done = true,
		selected_id = nil,
		layout_corrupt = false,
		cols = 140,
	})
	local date_top_row = assert(find_node(view_date.main, "toolbar-top"))
	local date_keys: { string } = {}
	for _, ch in ipairs(date_top_row.c) do
		if type(ch.p) == "table" and type(ch.p.key) == "string" then
			table.insert(date_keys, ch.p.key)
		end
	end
	equal(date_keys[1], "view-group", "date toolbar has view-group")
	equal(date_keys[2], "show-future-group", "date toolbar places show-future-group right after view-group")
	equal(date_keys[3], "show-done-group", "date toolbar places show-done-group right after show-future-group")
	local dl_done = assert(find_node(view_date.main, "dl-done-6_unplanned-p3"))
	equal(dl_done.p.drag, nil, "date done list disables same-group reorder drag")
	equal(dl_done.p.drop, "drop-date-priority", "date done list supports cross-priority drop")
	local dw_date_done = assert(find_node(dl_done, "dw-a4"))
	equal(dw_date_done.p.drag, "drag-date-priority", "date done card wrapped in single-child drag slot")

	-- 7. Host 事件切换、拖拽已完成卡片与 view_prefs 持久化恢复（复用 with_host_env 隔离清理）
	local root_dir = "/tmp/tern-board-show-done-" .. tostring(os.clock()):gsub("%.", "")
	local host_md = md .. "- [ ] 远期未来开始未完成 ⏫ 🛫 2099-12-25 🆔 A7\n"
	with_host_env(root_dir, host_md, { 901, 902 }, function(h)
		local saved_count = 0
		local fake_cx = h.make_cx(901)
		fake_cx.save = function()
			saved_count += 1
		end
		-- 旧 saved 缺 show_done 字段时默认回落 false
		local st1 = h.def.init(fake_cx, { root_dir }, { view = "priority", priority_slice = "all" })
		equal(st1.show_done, false, "legacy saved without show_done defaults to false")

		-- 触发 checkbox change 事件开启 show_done
		h.def.event(st1, {
			ev = "change",
			id = "main.toolbar.toolbar-top.show-done-group.toggle-show-done",
			checked = true,
		}, fake_cx)
		equal(st1.show_done, true, "change event turns show_done on")
		equal(saved_count >= 1, true, "change event triggers cx:save()")

		-- 拖拽已完成卡片 A2 到其他优先级组支持直写更新优先级
		h.def.event(st1, {
			ev = "action",
			act = "drop-priority",
			id = "main.grid.pg-p1.pl-p1",
			item = "main.grid.pl-done-p2.card-a2",
		}, fake_cx)
		equal(h.src_map["a2"].priority, "1", "dragging done card updates priority")

		-- 选中已完成卡片 A2 -> 取消勾选 -> 自动清除隐藏 Done 选择并回落到可见未完成卡片，按 Enter 不打开隐藏卡片
		h.def.event(st1, { ev = "action", act = "select", value = "a2" }, fake_cx)
		equal(st1.selected_id, "a2", "selected done card a2 while show_done=true")
		h.def.event(st1, {
			ev = "change",
			id = "main.toolbar.toolbar-top.show-done-group.toggle-show-done",
			checked = false,
		}, fake_cx)
		equal(st1.show_done, false, "change event turns show_done off")
		equal(st1.selected_id ~= "a2", true, "turning off show_done clears hidden done selection")
		equal(st1.selected_id, "a1", "selection falls back to first visible open card")
		local enter_handled = h.def.key(st1, { name = "enter" }, fake_cx)
		equal(enter_handled, true, "enter opens fallback visible card editor")
		equal(
			st1.active_modal ~= nil and st1.active_modal.kind == "task_editor" and st1.active_modal.id_key == "a1",
			true,
			"enter opens visible card a1 rather than hidden done card a2"
		)
		st1.active_modal = nil

		-- 重新开启 show_done，并通过未开始复选框切换 hide_future_start、验证选中回落与持久化恢复
		h.def.event(st1, {
			ev = "change",
			id = "main.toolbar.toolbar-top.show-done-group.toggle-show-done",
			checked = true,
		}, fake_cx)
		equal(st1.hide_future_start, true, "default hide_future_start is true")
		h.def.event(st1, {
			ev = "change",
			id = "main.toolbar.toolbar-top.show-future-group.toggle-future-start",
			checked = true,
		}, fake_cx)
		equal(st1.hide_future_start, false, "checking future checkbox sets hide_future_start=false")
		h.def.event(st1, { ev = "action", act = "select", value = "a7" }, fake_cx)
		equal(st1.selected_id, "a7", "selected future-start card a7 while unfolded")
		h.def.event(st1, {
			ev = "change",
			id = "main.toolbar.toolbar-top.show-future-group.toggle-future-start",
			checked = false,
		}, fake_cx)
		equal(st1.hide_future_start, true, "unchecking future checkbox sets hide_future_start=true")
		equal(st1.selected_id ~= "a7", true, "hiding future-start clears hidden card selection")
		-- 再次勾选以便验证持久化恢复
		h.def.event(st1, {
			ev = "change",
			id = "main.toolbar.toolbar-top.show-future-group.toggle-future-start",
			checked = true,
		}, fake_cx)

		-- 同 Pane 重载恢复 show_done = true 与 hide_future_start = false
		local saved_blob = h.def.save(st1)
		equal(saved_blob.show_done, true, "save() persists show_done=true")
		equal(saved_blob.hide_future_start, false, "save() persists hide_future_start=false")
		h.def.unmount(st1, fake_cx)
		local st2 = h.def.init(fake_cx, { root_dir }, saved_blob)
		equal(st2.show_done, true, "same pane reload restores show_done=true")
		equal(st2.hide_future_start, false, "same pane reload restores hide_future_start=false")
		h.def.unmount(st2, fake_cx)

		-- 关闭后重开同项目新 Pane（saved 为空）继承 pid 级 show_done = true 与 hide_future_start = false
		local new_cx = h.make_cx(902)
		local st3 = h.def.init(new_cx, { root_dir }, nil)
		equal(st3.show_done, true, "new pane for same project inherits persisted show_done=true")
		equal(st3.hide_future_start, false, "new pane for same project inherits persisted hide_future_start=false")
		h.def.unmount(st3, new_cx)
	end)
	pcall(tern.fs.remove, root_dir)
end)

test("priority week slice: 7-day cutoff boundary, counts, view button and persistence", function()
	-- 1. 归一化校验
	equal(board_model.normalize_slice_filter("week"), "week", "normalize recognizes week")
	equal(board_model.normalize_slice_filter("unknown"), "all", "normalize falls back unknown to all")
	equal(board_model.normalize_slice_filter(nil), "all", "normalize falls back nil to all")

	-- 2. today = 2026-12-22 -> week_end = 2026-12-29（today + 7）
	local md = table.concat({
		"- [ ] 逾期硬截止 ⏫ 📅 2026-12-21 🆔 W1",
		"- [ ] 今日计划 ⏫ ⏳ 2026-12-22 🆔 W2",
		"- [ ] 明日截止 🔼 📅 2026-12-23 🆔 W3",
		"- [ ] 第七天截止 🔼 📅 2026-12-29 🆔 W4",
		"- [ ] 第七天计划 🔼 ⏳ 2026-12-29 🆔 W5",
		"- [ ] 未排期任务 🆔 W6",
		"- [ ] 第八天截止 🔼 📅 2026-12-30 🆔 W7",
		"- [ ] 第八天计划 🔼 ⏳ 2026-12-30 🆔 W8",
		"- [ ] 第七天但未开始 🔼 🛫 2026-12-25 📅 2026-12-29 🆔 W9",
		"- [x] 七天内已完成 🔼 📅 2026-12-29 ✅ 2026-12-22 🆔 W10",
		"- [x] 八天后已完成 🔼 📅 2026-12-30 ✅ 2026-12-22 🆔 W11",
	}, "\n") .. "\n"
	local src_map = parse_note_to_src_map(md)
	local layout = board_model.default_layout()

	-- 2a. 默认 hide_future_start = true, show_done = false
	local proj_week = board_model.project(src_map, layout, {
		today = "2026-12-22",
		view = "priority",
		slice = "week",
		search = "",
		hide_future_start = true,
		show_done = false,
	})
	equal(proj_week.matched_count, 6, "week slice includes W1..W6")
	equal(proj_week.slice_counts.week, 6, "slice_counts.week matches matched_count")
	equal(proj_week.slice_counts.today, 3, "slice_counts.today includes W1, W2, W6")
	equal(proj_week.slice_counts.tomorrow, 4, "slice_counts.tomorrow includes W1, W2, W3, W6")
	equal(proj_week.slice_counts.all, 8, "slice_counts.all includes W1..W8 (W9 deferred, W10/W11 done)")
	equal(proj_week.future_start_count, 1, "W9 counted in future_start_count under week slice")
	equal(proj_week.future_hidden_count, 2, "W7 and W8 counted in future_hidden_count under week slice")

	-- 2b. 展开未开始（hide_future_start = false）后 W9 进入 week 切片
	local proj_unfolded = board_model.project(src_map, layout, {
		today = "2026-12-22",
		view = "priority",
		slice = "week",
		search = "",
		hide_future_start = false,
		show_done = false,
	})
	equal(proj_unfolded.matched_count, 7, "unfolded week slice includes W1..W6 + W9")
	equal(proj_unfolded.slice_counts.week, 7, "slice_counts.week increments with W9")
	equal(proj_unfolded.future_start_count, 1, "future_start_count stays 1 when unfolded")

	-- 2c. 勾选已完成（show_done = true）后仅 W10 进入 week 切片，W11 仍被排除
	local proj_done = board_model.project(src_map, layout, {
		today = "2026-12-22",
		view = "priority",
		slice = "week",
		search = "",
		hide_future_start = true,
		show_done = true,
	})
	equal(proj_done.matched_count, 7, "week slice with show_done includes W10 but excludes W11")
	equal(proj_done.slice_counts.week, 7, "slice_counts.week includes W10")
	equal(proj_done.future_hidden_count, 3, "W7, W8, W11 counted in future_hidden_count")

	-- 3. 视图工具栏渲染顺序、文案、激活态与点击动作
	local ui = board_host_sync.ui()
	local view_week = board_view.build(ui, proj_week, layout, {
		project_name = "demo",
		view = "priority",
		slice = "week",
		search = "",
		hide_future_start = true,
		show_done = false,
		selected_id = nil,
		layout_corrupt = false,
		cols = 140,
	})
	local slice_btns = assert(find_node(view_week.main, "slice-btns"))
	equal(#slice_btns.c, 4, "slice-btns renders 4 scope buttons")
	equal(slice_btns.c[1].p.key, "slice-all", "button 1 is slice-all")
	equal(slice_btns.c[2].p.key, "slice-today", "button 2 is slice-today")
	equal(slice_btns.c[3].p.key, "slice-tomorrow", "button 3 is slice-tomorrow")
	equal(slice_btns.c[4].p.key, "slice-week", "button 4 is slice-week")
	local week_btn = slice_btns.c[4]
	equal(tree_text(week_btn), "7 天内 (6)", "slice-week label shows count")
	equal(week_btn.p.on, true, "slice-week is active when slice==week")
	equal(week_btn.p.title, "显示截至 7 天内（含今天/逾期）及未排期任务", "slice-week tooltip")
	equal(week_btn.p.actions.click, "set-slice=week", "slice-week click action")

	-- 4. Host set-slice=week 切换、视图切回保留与 save()/init() 持久化恢复（复用 with_host_env 隔离清理）
	local root_dir = "/tmp/tern-board-week-slice-" .. tostring(os.clock()):gsub("%.", "")
	with_host_env(root_dir, md, { 911 }, function(h)
		local fake_cx = h.make_cx(911)
		local st1 = h.def.init(fake_cx, { root_dir }, nil)
		equal(st1.priority_slice, "all", "default priority_slice remains all")

		h.def.event(st1, { ev = "action", act = "set-slice", value = "week" }, fake_cx)
		equal(st1.priority_slice, "week", "set-slice=week switches priority_slice to week")

		h.def.event(st1, { ev = "action", act = "set-view", value = "date" }, fake_cx)
		equal(st1.view, "date", "switched to date view")
		h.def.event(st1, { ev = "action", act = "set-view", value = "priority" }, fake_cx)
		equal(st1.priority_slice, "week", "switching back to priority preserves week slice")

		local saved_blob = h.def.save(st1)
		equal(saved_blob.priority_slice, "week", "save() persists priority_slice=week")
		h.def.unmount(st1, fake_cx)

		local st2 = h.def.init(fake_cx, { root_dir }, saved_blob)
		equal(st2.priority_slice, "week", "reload restores priority_slice=week")
		h.def.unmount(st2, fake_cx)
	end)
	pcall(tern.fs.remove, root_dir)
end)

test("start-session shows busy loading state on card and editor, blocks duplicates, and clears on ack or timeout", function()
	local root_dir = "/tmp/tern-board-start-session-busy-test"
	local data_dir = root_dir .. "/data"
	pcall(tern.fs.remove, root_dir)
	pcall(tern.fs.mkdir, root_dir)
	pcall(tern.fs.mkdir, root_dir .. "/.tern")
	pcall(tern.fs.mkdir, data_dir)

	local notes_path = root_dir .. "/notes/Tasks.md"
	local task_a1: task_writeback.SourceTask = {
		path = notes_path,
		line = 1,
		end_line = 1,
		task_indent = 0,
		lead_prefix = "",
		prefix_before_checkbox = "- ",
		checkbox = " ",
		raw_text = "演示新建会话加载态 🆔 A1",
		clean_title = "演示新建会话加载态",
		original_task_line = "- [ ] 演示新建会话加载态 🆔 A1",
		body = "",
		body_lines = {},
		body_prefix = nil,
		has_callout = false,
		callout_blank_prefix = "",
		lane = "Backlog",
		importable = true,
		id_status = "valid",
		id = "A1",
		id_key = "a1",
		invalid_id = nil,
		created = "2026-12-20",
		start_date = nil,
		scheduled = nil,
		due = nil,
		completed = nil,
		cancelled_date = nil,
		priority = nil,
		depends_on = nil,
		recurrence = nil,
		on_completion = nil,
		tags = {},
	}
	local src_map: { [string]: task_writeback.SourceTask } = { a1 = task_a1 }
	tern.fs.write(
		root_dir .. "/.tern/mdboard.json",
		'{"sync":{"scan_paths":["notes"],"inbox_path":"notes/Tasks.md"}}\n'
	)

	local t_any: any = tern
	local orig_timer = t_any.timer
	local orig_now = t_any.now
	local orig_pane = t_any.pane
	local prev_kv_cmd = tern.kv.get(const.KV_BOARD_CMD)
	local prev_kv_agent = tern.kv.get(const.KV_BOARD_AGENT_STATE)
	local prev_kv_panes = tern.kv.get(const.KV_BOARD_PANES)
	local prev_kv_sel = tern.kv.get(const.KV_BOARD_SELECTIONS)
	tern.kv.set(const.KV_BOARD_CMD, nil)
	tern.kv.set(const.KV_BOARD_AGENT_STATE, nil)
	tern.kv.set(const.KV_BOARD_PANES, nil)
	tern.kv.set(const.KV_BOARD_SELECTIONS, nil)
	local fake_now = 1000
	local timers: { { ms: number, fn: () -> () } } = {}
	t_any.timer = function(ms: number, fn: () -> ())
		table.insert(timers, { ms = ms, fn = fn })
	end
	t_any.now = function(): number
		return fake_now
	end
	t_any.pane = {
		list = function()
			return { { pane = 912, kind = "block", block = const.BOARD_BLOCK_KIND } }
		end,
	}

	board_host.set_ports({
		store_format = store.FORMAT,
		home = function(): string return paths.HOME end,
		data_dir = function(): string return data_dir end,
		kv_get = store.kv_get,
		kv_set = store.kv_set,
		read_text = store.read_text,
		decode_json_raw = store.decode_json_raw,
		read_json = store.read_json,
		write_json = store.write_json,
		system = system.from_host(),
		get_project_tasks_snapshot = function(req_pid: string, req_root: string?): board_host_sync.InVmTasksSnapshot
			return {
				pid = req_pid,
				root = req_root or root_dir,
				name = "demo",
				rev = 1,
				epoch = 1,
				missing_config = false,
				config_error = nil,
				scan_paths_error = nil,
				inbox_path_error = nil,
				has_scanned = true,
				is_syncing = false,
				scan_incomplete = false,
				has_sync_conflicts = false,
				src_map = src_map,
				duplicate_keys = {},
				available_tags = {},
			}
		end,
		subscribe_tasks = function(_listener: (string) -> ()) end,
		unsubscribe_tasks = function(_listener: (string) -> ()) end,
	} :: any)

	local ok_host, err_host = pcall(function()
		local opened_urls: { string } = {}
		local render_count = 0
		local spec = board_host.create_block()
		local fake_cx: any = {
			pane = 912,
			cols = 140,
			cwd = root_dir,
			save = function() end,
			render = function()
				render_count += 1
			end,
			frame = function() end,
			focus = function() end,
			toast = function() end,
			open = function(_self: any, url: string)
				table.insert(opened_urls, url)
			end,
		}
		local st = spec.init(fake_cx, { root_dir }, nil)
		spec.event(st, { ev = "action", act = "select", value = "a1" }, fake_cx)
		spec.event(st, { ev = "action", act = "edit-task", value = "a1" }, fake_cx)

		-- 点击新建会话前：卡片与编辑抽屉按钮均为正常态
		local v0 = spec.view(st, fake_cx)
		local btn_card0 = find_node(v0.main, "card-start-session")
		local btn_ed0 = find_node(v0.layer, "editor-start-session")
		assert(btn_card0 ~= nil and btn_ed0 ~= nil, "both start-session buttons exist")
		equal(btn_card0.p.busy, false, "card button not busy initially")
		equal(tree_text(btn_card0), "新建会话", "card button initial label")
		equal(btn_ed0.p.busy, false, "editor button not busy initially")

		-- 点击新建会话：立即进入 busy 加载态；重复点击被忽略
		spec.event(st, { ev = "action", act = "start-session", value = "a1" }, fake_cx)
		spec.event(st, { ev = "action", act = "start-session", value = "a1" }, fake_cx)
		equal(#opened_urls, 1, "duplicate start-session click ignored while busy")

		local v1 = spec.view(st, fake_cx)
		local btn_card1 = find_node(v1.main, "card-start-session")
		local btn_ed1 = find_node(v1.layer, "editor-start-session")
		equal(btn_card1.p.busy, true, "card button busy immediately after click")
		equal(tree_text(btn_card1), "启动中…", "card button shows loading label")
		equal(btn_ed1.p.busy, true, "editor button busy immediately after click")
		equal(tree_text(btn_ed1), "启动中…", "editor button shows loading label")

		-- 收到 Window 侧 start_session_done 回执后立即恢复正常态并触发渲染
		local renders_before = render_count
		local delivered = board_host.handle_message({
			data = {
				kind = const.BOARD_CMD_KIND,
				pid = st.pid,
				op = "start_session_done",
				id_key = "a1",
				cmd_id = "test-start-ack:1",
			},
		}, nil)
		equal(delivered, true, "start_session_done delivered to peer")
		assert(render_count > renders_before, "start_session_done triggers render")

		local v2 = spec.view(st, fake_cx)
		local btn_card2 = find_node(v2.main, "card-start-session")
		equal(btn_card2.p.busy, false, "card button cleared after ack")
		equal(tree_text(btn_card2), "新建会话", "card button label restored after ack")

		-- 再次点击后不发回执，推进时钟触发兜底超时自动清除
		spec.event(st, { ev = "action", act = "start-session", value = "a1" }, fake_cx)
		equal(#opened_urls, 2, "second start-session allowed after ack")
		fake_now += const.START_SESSION_BUSY_TIMEOUT_MS + 1
		local v3 = spec.view(st, fake_cx)
		local btn_card3 = find_node(v3.main, "card-start-session")
		equal(btn_card3.p.busy, false, "card button cleared after timeout")

		spec.unmount(st, fake_cx)
	end)

	t_any.timer = orig_timer
	t_any.now = orig_now
	t_any.pane = orig_pane
	tern.kv.set(const.KV_BOARD_CMD, prev_kv_cmd)
	tern.kv.set(const.KV_BOARD_AGENT_STATE, prev_kv_agent)
	tern.kv.set(const.KV_BOARD_PANES, prev_kv_panes)
	tern.kv.set(const.KV_BOARD_SELECTIONS, prev_kv_sel)
	board_host.set_ports(nil)
	pcall(tern.fs.remove, root_dir)
	if not ok_host then
		error(err_host, 0)
	end
end)

test("tag view groups, ordering, collapse, drag writeback, and done drag across views", function()
	-- 1. VIEW_DEFS 顺序与 normalize_view
	equal(#board_model.VIEW_DEFS, 3, "VIEW_DEFS has 3 views")
	equal(board_model.VIEW_DEFS[1].id, "priority", "first view is priority")
	equal(board_model.VIEW_DEFS[2].id, "tag", "second view is tag")
	equal(board_model.VIEW_DEFS[2].supports_slice, true, "tag view supports slice")
	equal(board_model.VIEW_DEFS[3].id, "date", "third view is date")
	equal(board_model.normalize_view("tag"), "tag", "normalize_view preserves tag")
	equal(board_model.encode_tag_node_token("tag:v1.2"), "v1%2E2", "dot in tag name is percent-encoded")
	equal(board_model.decode_tag_node_token("v1%2E2"), "tag:v1.2", "dot in tag node token decodes back")
	equal(board_model.is_valid_collapsible_group_key("tag:__untagged__"), true, "untagged key is collapsible")
	equal(board_model.is_valid_collapsible_group_key("tag:v1.2"), true, "dotted tag key is collapsible")

	-- 2. 投影：最左固定无标签、多标签重复归组、大小写合并、字母序、组内已完成置尾
	local md = table.concat({
		"- [ ] 多标签任务 #API #bug 📅 2026-12-22 🆔 T1",
		"- [ ] 小写同名与层级标签 #api #proj/sub 📅 2026-12-22 🆔 T2",
		"- [x] 已完成任务 #api #docs ✅ 2026-12-21 📅 2026-12-22 🆔 T3",
		"- [ ] 无标签任务 📅 2026-12-22 🆔 T4",
		"- [ ] 远期任务 #later 📅 2027-01-15 🆔 T5",
	}, "\n") .. "\n"
	local src_map = parse_note_to_src_map(md)
	local layout = board_model.default_layout()

	local proj = board_model.project(src_map, layout, {
		today = "2026-12-22",
		view = "tag",
		slice = "today",
		show_done = true,
		hide_future_start = true,
	})
	-- today 切片包含 T1, T2, T3, T4，排除远期 T5(#later)
	equal(proj.matched_count, 4, "tag view today slice matches 4 cards")
	equal(#proj.tag_groups, 5, "tag_groups has untagged + api + bug + docs + v1.2")
	equal(proj.tag_groups[1].key, board_model.UNTAGGED_GROUP_KEY, "first group is untagged")
	equal(proj.tag_groups[1].is_untagged, true, "first group marked is_untagged")
	equal(proj.tag_groups[1].total_count, 1, "untagged has T4")
	equal(proj.tag_groups[2].key, "tag:api", "second group is api")
	equal(proj.tag_groups[2].total_count, 3, "api merges #API and #api with T1, T2, T3")
	equal(proj.tag_groups[2].cards[3].id_key, "t3", "done card T3 placed at end of api group")
	equal(proj.tag_groups[3].key, "tag:bug", "third group is bug")
	equal(proj.tag_groups[4].key, "tag:docs", "fourth group is docs")
	equal(proj.tag_groups[5].key, "tag:proj/sub", "fifth group is proj/sub")
	equal(proj.tag_groups[5].node_token, "proj/sub", "proj/sub keeps safe node_token")

	-- 无无标签任务时仍预置最左侧「无标签」分组
	local src_no_untagged = parse_note_to_src_map("- [ ] 有标签任务 #only 📅 2026-12-22 🆔 U1\n")
	local proj_empty_untagged = board_model.project(src_no_untagged, layout, {
		today = "2026-12-22",
		view = "tag",
		slice = "all",
	})
	equal(#proj_empty_untagged.tag_groups, 2, "untagged group still present when 0 untagged tasks")
	equal(proj_empty_untagged.tag_groups[1].is_untagged, true, "first group is still untagged")
	equal(proj_empty_untagged.tag_groups[1].total_count, 0, "untagged group count is 0")

	-- 3. 视图渲染：工具栏按钮顺序、slice-group 显示、无标签虚线样式、空搜索面板
	local ui = board_host_sync.ui()
	local rendered = board_view.build(ui, proj, layout, {
		project_name = "demo",
		view = "tag",
		slice = "today",
		search = "",
		hide_future_start = true,
		show_done = true,
		selected_id = nil,
		layout_corrupt = false,
		cols = 140,
	})
	local view_btns = assert(find_node(rendered.main, "view-btns"))
	equal(view_btns.c[1].p.key, "view-priority", "toolbar view btn 1 is priority")
	equal(view_btns.c[2].p.key, "view-tag", "toolbar view btn 2 is tag")
	equal(view_btns.c[2].p.on, true, "tag view button is active")
	equal(view_btns.c[3].p.key, "view-date", "toolbar view btn 3 is date")
	equal(find_node(rendered.main, "slice-group") ~= nil, true, "tag view renders slice-group")

	local untagged_card = assert(find_node(rendered.main, "tg-__untagged__"))
	equal(
		tostring(untagged_card.p.role):find("board.bucket-unassigned", 1, true) ~= nil,
		true,
		"untagged group uses dashed board.bucket-unassigned style"
	)
	equal(#proj.tag_groups[2].subgroups, 6, "api group always has all 6 priority subgroups")
	equal(proj.tag_groups[2].subgroups[4].priority_group_id, "p0", "subgroup 4 is p0")
	equal(#proj.tag_groups[2].subgroups[4].cards, 3, "p0 subgroup holds T1, T2, T3")
	local api_p1_empty = assert(find_node(rendered.main, "tsg-api-p1"))
	equal(api_p1_empty.p.drop, "drop-tag", "empty priority subgroup p1 is a drop-tag target")
	assert(
		tostring(api_p1_empty.p.role):find("board.date-section-empty", 1, true) ~= nil,
		"empty priority subgroup uses compact board.date-section-empty style"
	)
	equal(find_node(rendered.main, "tsg-api-p0") ~= nil, true, "tag view renders priority subgroup container")
	equal(find_node(rendered.main, "tsgh-api-p0") ~= nil, true, "tag view renders priority subgroup header")
	local api_done_list = assert(find_node(rendered.main, "tl-done-api-p0"))
	equal(api_done_list.p.drag, nil, "tag done list disables same-group reorder drag")
	equal(api_done_list.p.drop, "drop-tag", "tag done list supports drop-tag")
	local dw_tag_done = assert(find_node(api_done_list, "dw-t3"))
	equal(dw_tag_done.p.drag, "drag-tag", "tag done card wrapped in single-child drag slot")

	-- 3b. 标签组内按 6 档标准优先级拆分子组（含空子组），并按子组顺序生成可见卡片顺序
	local md_prio_tags = table.concat({
		"- [ ] 低优任务 🔽 #dev 📅 2026-12-22 🆔 P4",
		"- [ ] 最高优任务 🔺 #dev 📅 2026-12-22 🆔 P1",
		"- [ ] 无优任务 #dev 📅 2026-12-22 🆔 P0",
		"- [ ] 高优任务 ⏫ #dev 📅 2026-12-22 🆔 P2",
	}, "\n") .. "\n"
	local proj_prio_tags = board_model.project(parse_note_to_src_map(md_prio_tags), layout, {
		today = "2026-12-22",
		view = "tag",
		slice = "all",
	})
	local dev_grp = assert(proj_prio_tags.tag_groups_by_key["tag:dev"])
	equal(#dev_grp.subgroups, 6, "dev tag group always renders all 6 priority subgroups")
	equal(dev_grp.subgroups[1].priority_group_id, "p1", "subgroup 1 is p1")
	equal(#dev_grp.subgroups[1].cards, 1, "p1 has 1 card")
	equal(dev_grp.subgroups[2].priority_group_id, "p2", "subgroup 2 is p2")
	equal(#dev_grp.subgroups[2].cards, 1, "p2 has 1 card")
	equal(dev_grp.subgroups[3].priority_group_id, "p3", "subgroup 3 is p3")
	equal(#dev_grp.subgroups[3].cards, 0, "p3 is empty")
	equal(dev_grp.subgroups[4].priority_group_id, "p0", "subgroup 4 is p0")
	equal(#dev_grp.subgroups[4].cards, 1, "p0 has 1 card")
	equal(dev_grp.subgroups[5].priority_group_id, "p4", "subgroup 5 is p4")
	equal(#dev_grp.subgroups[5].cards, 1, "p4 has 1 card")
	equal(dev_grp.subgroups[6].priority_group_id, "p5", "subgroup 6 is p5")
	equal(#dev_grp.subgroups[6].cards, 0, "p5 is empty")
	local vis_tag_ids = board_host_sync.collect_visible_card_ids("tag", proj_prio_tags)
	equal(table.concat(vis_tag_ids, ","), "p1,p2,p0,p4", "tag visible card order follows priority subgroups")

	local proj_search_empty = board_model.project(src_map, layout, {
		today = "2026-12-22",
		view = "tag",
		slice = "today",
		search = "不存在关键词",
	})
	local rendered_empty = board_view.build(ui, proj_search_empty, layout, {
		project_name = "demo",
		view = "tag",
		slice = "today",
		search = "不存在关键词",
		hide_future_start = true,
		show_done = false,
		selected_id = nil,
		layout_corrupt = false,
		cols = 140,
	})
	equal(find_node(rendered_empty.main, "tag-search-empty") ~= nil, true, "tag view renders empty search panel")

	-- 穷举所有 VIEW_DEFS：均支持 collect_visible_card_ids 与 board_view.build，且 tag 视图去重多标签卡
	for _, def in ipairs(board_model.VIEW_DEFS) do
		local ids = board_host_sync.collect_visible_card_ids(def.id, proj)
		equal(type(ids), "table", "collect_visible_card_ids works for view " .. def.id)
		local built = board_view.build(ui, proj, layout, {
			project_name = "demo",
			view = def.id,
			slice = "today",
			search = "",
			hide_future_start = true,
			show_done = true,
			selected_id = nil,
			layout_corrupt = false,
			cols = 140,
		})
		equal(built.main ~= nil, true, "board_view.build works for view " .. def.id)
	end
	local tag_visible_ids = board_host_sync.collect_visible_card_ids("tag", proj)
	equal(#tag_visible_ids, 4, "tag visible card ids deduplicates multi-tag cards")
	equal(table.concat(tag_visible_ids, ","), "t4,t2,t1,t3", "tag visible ids follow untagged then alpha order")

	-- 4. Host 侧：视图切换与持久化、分组折叠、跨标签拖拽写回（增量 tags_add/tags_remove）与日期视图已完成拖拽
	local root_dir = "/tmp/tern-board-tag-view-" .. tostring(os.clock()):gsub("%.", "")
	with_host_env(root_dir, md, { 8101, 8199 }, function(h)
		local fake_cx = h.make_cx(8101)
		local st = h.def.init(fake_cx, { root_dir }, {})
		-- 切换到标签视图并开启已完成
		h.def.event(st, { ev = "action", act = "set-view", value = "tag" }, fake_cx)
		h.def.event(st, {
			ev = "change",
			id = "main.toolbar.toolbar-top.show-done-group.toggle-show-done",
			checked = true,
		}, fake_cx)
		equal(st.view, "tag", "set-view switches to tag")

		-- 重载恢复 tag 视图
		local saved_blob = h.def.save(st)
		local st_reloaded = h.def.init(fake_cx, { root_dir }, saved_blob)
		equal(st_reloaded.view, "tag", "reload restores tag view")
		h.def.unmount(st_reloaded, fake_cx)

		-- 新窗格（saved 为空、selected_id 初始为 nil）从 by_pid 恢复进入 tag 视图并选中首张可见卡
		local new_pane_cx = h.make_cx(8199)
		local st_new_pane = h.def.init(new_pane_cx, { root_dir }, {})
		equal(st_new_pane.view, "tag", "new pane inherits tag view from by_pid")
		equal(st_new_pane.selected_id, "t4", "new pane in tag view selects first visible card without crashing")

		-- 多标签卡片在 tag 视图按 Down 键遍历全部可见卡不死循环
		local visited: { string } = { st_new_pane.selected_id :: string }
		for _ = 1, 4 do
			h.def.key(st_new_pane, { name = "down" }, new_pane_cx)
			table.insert(visited, st_new_pane.selected_id :: string)
		end
		equal(table.concat(visited, ","), "t4,t2,t1,t3,t5", "down key traverses all deduplicated cards in tag view")

		-- tag 视图下选中已完成卡片 T3 后取消勾选「已完成」，安全回落至首张可见未完成卡
		h.def.event(st_new_pane, { ev = "action", act = "select", value = "t3" }, new_pane_cx)
		equal(st_new_pane.selected_id, "t3", "selected done card t3 in tag view")
		h.def.event(st_new_pane, {
			ev = "change",
			id = "main.toolbar.toolbar-top.show-done-group.toggle-show-done",
			checked = false,
		}, new_pane_cx)
		equal(st_new_pane.selected_id, "t4", "hiding done card in tag view falls back to first visible open card")
		h.def.unmount(st_new_pane, new_pane_cx)

		-- 折叠无标签与点号/层级标签分组并验证持久化
		h.def.event(st, { ev = "toggle", id = "main.tag-grid.__mcol_1__.tg-__untagged__", collapsed = true }, fake_cx)
		h.def.event(st, { ev = "toggle", id = "main.tag-grid.__mcol_2__.tg-v1%2E2", collapsed = true }, fake_cx)
		h.def.event(st, { ev = "toggle", id = "main.tag-grid.__mcol_2__.tg-proj/sub", collapsed = true }, fake_cx)
		equal(st.layout.collapsed_groups["tag:__untagged__"], true, "untagged collapse saved")
		equal(st.layout.collapsed_groups["tag:v1.2"], true, "dotted tag collapse saved")
		equal(st.layout.collapsed_groups["tag:proj/sub"], true, "nested tag collapse saved")

		-- 拖拽 1：多标签 T1 (#API, #bug) 从 #api 拖到 #docs -> 发增量 tags_remove/tags_add，移除 #API，保留 #bug，新增 #docs
		h.def.event(st, {
			ev = "action",
			act = "drop-tag",
			id = "main.tag-grid.__mcol_2__.tg-docs.tl-docs",
			item = "main.tag-grid.__mcol_1__.tg-api.tl-api.card-t1",
		}, fake_cx)
		local drag1_patch: any = h.mutate_calls[#h.mutate_calls].patch
		equal(drag1_patch.tags, nil, "R-11: tag drag sends incremental patch without full tags overwrite")
		equal(drag1_patch.tags_remove[1], "api", "R-11: tag drag sends tags_remove")
		equal(drag1_patch.tags_add[1], "docs", "R-11: tag drag sends tags_add")
		equal(table.concat(h.src_map["t1"].tags, ","), "bug,docs", "multi-tag A->B removes A and adds B")

		-- 拖拽 2：多标签 T1 (#bug, #docs) 从 #bug 拖到 #docs（目标已存在）-> 仅移除 #bug，不重复添加 #docs
		h.def.event(st, {
			ev = "action",
			act = "drop-tag-card",
			id = "main.tag-grid.__mcol_2__.tg-docs.tl-docs.card-t1",
			item = "main.tag-grid.__mcol_1__.tg-bug.tl-bug.card-t1",
		}, fake_cx)
		equal(table.concat(h.src_map["t1"].tags, ","), "docs", "same-card cross-group drop deduplicates target tag")

		-- 拖拽 3：无标签 T4 从「无标签」拖到 #proj/sub -> 仅发 tags_add
		h.def.event(st, {
			ev = "action",
			act = "drop-tag",
			id = "main.tag-grid.__mcol_2__.tg-proj/sub.tl-proj/sub",
			item = "main.tag-grid.__mcol_1__.tg-__untagged__.tl-__untagged__.card-t4",
		}, fake_cx)
		local drag3_patch: any = h.mutate_calls[#h.mutate_calls].patch
		equal(drag3_patch.tags_remove, nil, "R-11: untagged->tag omits tags_remove")
		equal(drag3_patch.tags_add[1], "proj/sub", "R-11: untagged->tag sends tags_add")
		equal(table.concat(h.src_map["t4"].tags, ","), "proj/sub", "untagged->tag adds target tag")

		-- 拖拽 4：多标签 T2 (#api, #proj/sub) 从 #proj/sub 拖到「无标签」-> 仅发 tags_remove，保留 api
		h.def.event(st, {
			ev = "action",
			act = "drop-tag",
			id = "main.tag-grid.__mcol_1__.tg-__untagged__.tl-__untagged__",
			item = "main.tag-grid.__mcol_2__.tg-proj/sub.tl-proj/sub.card-t2",
		}, fake_cx)
		local drag4_patch: any = h.mutate_calls[#h.mutate_calls].patch
		equal(drag4_patch.tags_add, nil, "R-11: tag->untagged omits tags_add")
		equal(drag4_patch.tags_remove[1], "proj/sub", "R-11: tag->untagged sends tags_remove")
		equal(table.concat(h.src_map["t2"].tags, ","), "api", "multi-tag->untagged removes only source tag")

		-- 拖拽 5：单标签 T2 (#api) 从 #api 拖到「无标签」-> 变为无标签
		h.def.event(st, {
			ev = "action",
			act = "drop-tag",
			id = "main.tag-grid.__mcol_1__.tg-__untagged__.tl-__untagged__",
			item = "main.tag-grid.__mcol_1__.tg-api.tl-api.card-t2",
		}, fake_cx)
		equal(#h.src_map["t2"].tags, 0, "single-tag->untagged clears to untagged")

		-- 拖拽 6：已完成卡片 T3 (#api, #docs) 从 tl-done-api-p0 拖到 #proj/sub -> 成功更新标签
		h.def.event(st, {
			ev = "action",
			act = "drop-tag",
			id = "main.tag-grid.__mcol_2__.tg-proj/sub.tsg-proj/sub-p0.tl-proj/sub-p0",
			item = "main.tag-grid.__mcol_1__.tg-api.tsg-api-p0.tl-done-api-p0.card-t3",
		}, fake_cx)
		equal(table.concat(h.src_map["t3"].tags, ","), "docs,proj/sub", "done card cross-tag drag updates tags")

		-- 拖拽 6b：同标签组内拖到另一优先级子组空白区 -> 直接改写优先级
		h.def.event(st, {
			ev = "action",
			act = "drop-tag",
			id = "main.tag-grid.__mcol_2__.tg-docs.tsg-docs-p1.tl-docs-p1",
			item = "main.tag-grid.__mcol_2__.tg-docs.tsg-docs-p0.tl-docs-p0.card-t1",
		}, fake_cx)
		equal(st.active_modal, nil, "same-tag cross-priority empty drop needs no choice modal")
		equal(h.src_map["t1"].priority, "1", "same-tag cross-priority empty drop updates priority to 1")

		-- 拖拽 6c：跨标签组拖到不同优先级子组空白区 -> 直接移入目标标签组（仅改标签，保留原优先级，不弹窗）
		h.def.event(st, {
			ev = "action",
			act = "drop-tag",
			id = "main.tag-grid.__mcol_2__.tg-proj/sub.tsg-proj/sub-p4.tl-proj/sub-p4",
			item = "main.tag-grid.__mcol_2__.tg-docs.tsg-docs-p1.tl-docs-p1.card-t1",
		}, fake_cx)
		equal(st.active_modal, nil, "cross-tag diff-priority empty drop opens no modal")
		equal(table.concat(h.src_map["t1"].tags, ","), "proj/sub", "cross-tag empty drop moves tag directly")
		equal(h.src_map["t1"].priority, "1", "cross-tag empty drop preserves priority")
		-- 恢复 T1 到 #docs (p0) 供后续断言复用
		h.def.event(st, {
			ev = "action",
			act = "drop-tag",
			id = "main.tag-grid.__mcol_2__.tg-docs.tsg-docs-p1.tl-docs-p1",
			item = "main.tag-grid.__mcol_2__.tg-proj/sub.tsg-proj/sub-p1.tl-proj/sub-p1.card-t1",
		}, fake_cx)
		h.def.event(st, {
			ev = "action",
			act = "drop-tag",
			id = "main.tag-grid.__mcol_2__.tg-docs.tsg-docs-p0.tl-docs-p0",
			item = "main.tag-grid.__mcol_2__.tg-docs.tsg-docs-p1.tl-docs-p1.card-t1",
		}, fake_cx)
		equal(table.concat(h.src_map["t1"].tags, ","), "docs", "restored T1 to #docs")
		equal(h.src_map["t1"].priority, nil, "restored T1 priority to p0")

		-- 拖拽 7：同组拖拽不触发写回
		local calls_before_noop = #h.mutate_calls
		h.def.event(st, {
			ev = "action",
			act = "drop-tag",
			id = "main.tag-grid.__mcol_2__.tg-docs.tl-docs",
			item = "main.tag-grid.__mcol_2__.tg-docs.tl-docs.card-t1",
		}, fake_cx)
		equal(#h.mutate_calls, calls_before_noop, "same-group tag drop is a no-op")

		-- 拖拽 8：写回失败弹出 error toast
		h.set_mutate_override(function()
			h.set_mutate_override(nil)
			return { ok = false, err = "disk write failed" }
		end)
		h.def.event(st, {
			ev = "action",
			act = "drop-tag",
			id = "main.tag-grid.__mcol_1__.tg-__untagged__.tl-__untagged__",
			item = "main.tag-grid.__mcol_2__.tg-docs.tl-docs.card-t1",
		}, fake_cx)
		equal(
			#h.opened_urls >= 1 and h.opened_urls[#h.opened_urls]:find("level=error", 1, true) ~= nil,
			true,
			"failed tag drop emits error toast"
		)

		-- 拖拽 9：日期视图同日期栏内已完成卡片 T3 跨优先级拖拽写回成功
		h.def.event(st, {
			ev = "action",
			act = "drop-date-priority",
			id = "main.date-grid.bucket-1_hard_due.sg-1_hard_due-p1.dl-1_hard_due-p1",
			item = "main.date-grid.bucket-1_hard_due.sg-1_hard_due-p0.dl-done-1_hard_due-p0.card-t3",
		}, fake_cx)
		equal(h.src_map["t3"].priority, "1", "done card date-view cross-priority drag updates priority")
		h.def.unmount(st, fake_cx)
	end)
	pcall(tern.fs.remove, root_dir)
end)

-- ============================================================================
-- R-07 / R-09 / R-11 / R-24 行为回归测试
-- ============================================================================

test("R-07: editor date toggle handles ev.collapsed and action month updates modal month fields", function()
	local dir = "/tmp/tern-board-r07-date"
	with_host_env(dir, SAMPLE_NOTE, { 701 }, function(h)
		local cx = h.make_cx(701)
		local st = h.def.init(cx, { dir }, nil)
		h.def.event(st, { ev = "action", act = "edit-task", value = "a1" }, cx)
		local modal = assert(st.active_modal) :: any

		-- Tern date 控件 toggle 事件传 ev.collapsed=false 表示展开，true 表示折叠
		h.def.event(st, {
			ev = "toggle",
			id = "layer.modal-task-editor.editor-due-field.editor-due-row.editor-due-date",
			collapsed = false,
		}, cx)
		equal(modal.due_open, true, "collapsed=false opens due date popover")
		h.def.event(st, {
			ev = "toggle",
			id = "layer.modal-task-editor.editor-due-field.editor-due-row.editor-due-date",
			collapsed = true,
		}, cx)
		equal(modal.due_open, false, "collapsed=true closes due date popover")

		-- Tern date 控件翻月发 action(act="month", id="...editor-*-date", value="YYYY-MM")
		h.def.event(st, {
			ev = "action",
			act = "month",
			id = "layer.modal-task-editor.editor-due-field.editor-due-row.editor-due-date",
			value = "2027-01",
		}, cx)
		h.def.event(st, {
			ev = "action",
			act = "month",
			id = "layer.modal-task-editor.editor-scheduled-field.editor-scheduled-row.editor-scheduled-date",
			value = "2027-02",
		}, cx)
		h.def.event(st, {
			ev = "action",
			act = "month",
			id = "layer.modal-task-editor.editor-start-field.editor-start-row.editor-start-date",
			value = "2027-03",
		}, cx)
		equal(modal.due_month, "2027-01", "action month updates due_month")
		equal(modal.scheduled_month, "2027-02", "action month updates scheduled_month")
		equal(modal.start_month, "2027-03", "action month updates start_month")

		-- 仍兼容 change 事件携带 ev.month
		h.def.event(st, {
			ev = "change",
			id = "layer.modal-task-editor.editor-due-field.editor-due-row.editor-due-date",
			month = "2027-04",
		}, cx)
		equal(modal.due_month, "2027-04", "change ev.month backward compatibility preserved")
		h.def.unmount(st, cx)
	end)
	pcall(tern.fs.remove, dir)
end)

test("R-09: KV_BOARD_CMD uses unique cmd_id, clears after consume, drops stale (>15s), and accepts same seq with distinct cmd_id", function()
	local dir = "/tmp/tern-board-r09-cmd"
	with_host_env(dir, SAMPLE_NOTE, { 709, 710 }, function(h)
		local cx1 = h.make_cx(709)
		local st1 = h.def.init(cx1, { dir }, nil)

		-- 1. push_board_cmd 写入带唯一 cmd_id 与 issued_wall_ms 的 KV 命令
		local ok_p = board_bridge.push_board_cmd(nil, st1.pid, { op = "open_editor", id_key = "a1" })
		equal(ok_p, false, "push_board_cmd returns false without hosts.send but writes KV")
		local raw_kv = tern.kv.get(const.KV_BOARD_CMD)
		assert(type(raw_kv) == "table" and type(raw_kv[st1.pid]) == "table", "KV_BOARD_CMD written for pid")
		local entry1 = raw_kv[st1.pid]
		assert(type(entry1.cmd_id) == "string" and entry1.cmd_id ~= "", "cmd_id populated")
		assert(type(entry1.issued_wall_ms) == "number", "issued_wall_ms populated")

		-- 2. handle_message 立即消费并清理 KV_BOARD_CMD[pid]；新开看板不会重放历史编辑层
		local delivered = board_host.handle_message({ data = entry1 }, nil)
		equal(delivered, true, "open_editor command delivered")
		assert(st1.active_modal ~= nil and st1.active_modal.kind == "task_editor", "editor opened on st1")
		local kv_after = tern.kv.get(const.KV_BOARD_CMD)
		equal(if type(kv_after) == "table" then kv_after[st1.pid] else nil, nil, "KV_BOARD_CMD cleared after consume")

		local cx2 = h.make_cx(710)
		local st2 = h.def.init(cx2, { dir }, nil)
		equal(st2.active_modal, nil, "reopened board does not replay consumed open_editor command")

		-- 3. 超过 15s 的陈旧 KV 命令在新建看板 init 轮询时被忽略并清理
		h.def.unmount(st2, cx2)
		tern.kv.set(const.KV_BOARD_CMD, {
			[st1.pid] = {
				kind = const.BOARD_CMD_KIND,
				pid = st1.pid,
				op = "open_editor",
				id_key = "a1",
				seq = 99,
				cmd_id = "stale-win:99",
				issued_wall_ms = os.time() * 1000 - 20000,
			},
		})
		local st3 = h.def.init(cx2, { dir }, nil)
		equal(st3.active_modal, nil, "stale (>15s) KV command ignored on board open")
		local kv_after_stale = tern.kv.get(const.KV_BOARD_CMD)
		equal(if type(kv_after_stale) == "table" then kv_after_stale[st1.pid] else nil, nil, "stale KV command purged")

		-- 4. 多窗口/重载后 seq 同为 1 但 cmd_id 不同 -> start_session_done 不被误丢弃
		board_host_sync.mark_starting_session(st1, cx1, "a1")
		local d1 = board_host.handle_message({
			data = {
				kind = const.BOARD_CMD_KIND,
				pid = st1.pid,
				op = "start_session_done",
				id_key = "a1",
				seq = 1,
				cmd_id = "winA:1",
				issued_wall_ms = os.time() * 1000,
			},
		}, nil)
		equal(d1, true, "first seq=1 cmd_id=winA:1 delivered")
		board_host_sync.mark_starting_session(st1, cx1, "a1")
		local d2 = board_host.handle_message({
			data = {
				kind = const.BOARD_CMD_KIND,
				pid = st1.pid,
				op = "start_session_done",
				id_key = "a1",
				seq = 1,
				cmd_id = "winB:1",
				issued_wall_ms = os.time() * 1000,
			},
		}, nil)
		equal(d2, true, "second seq=1 cmd_id=winB:1 not dropped")
		equal(board_host_sync.is_starting_session(st1, "a1"), false, "starting session cleared by second window ack")

		h.def.unmount(st3, cx2)
		h.def.unmount(st1, cx1)
	end)
	pcall(tern.fs.remove, dir)
end)

test("R-11: task editor add-tag and toggle-tag send incremental tags_add/tags_remove patches", function()
	local dir = "/tmp/tern-board-r11-editor-tags"
	with_host_env(dir, "- [ ] Editor tag task #alpha 🆔 E1\n", { 711 }, function(h)
		local cx = h.make_cx(711)
		local st = h.def.init(cx, { dir }, nil)
		h.def.event(st, { ev = "action", act = "edit-task", value = "e1" }, cx)

		-- 输入新标签 #beta 并添加 -> 仅发 tags_add={"beta"}
		local modal = assert(st.active_modal) :: any
		modal.tag_text = "#beta"
		h.def.event(st, { ev = "action", act = "editor-add-tag", value = "" }, cx)
		local add_patch: any = h.mutate_calls[#h.mutate_calls].patch
		equal(add_patch.tags, nil, "editor-add-tag omits full tags overwrite")
		equal(add_patch.tags_add[1], "beta", "editor-add-tag sends tags_add")
		equal(table.concat(h.src_map["e1"].tags, ","), "alpha,beta", "beta appended preserving alpha")

		-- toggle 移除已有标签 alpha -> 仅发 tags_remove={"alpha"}
		h.def.event(st, { ev = "action", act = "editor-toggle-tag", value = "alpha" }, cx)
		local rm_patch: any = h.mutate_calls[#h.mutate_calls].patch
		equal(rm_patch.tags, nil, "editor-toggle-tag remove omits full tags overwrite")
		equal(rm_patch.tags_remove[1], "alpha", "editor-toggle-tag sends tags_remove")
		equal(table.concat(h.src_map["e1"].tags, ","), "beta", "alpha removed preserving beta")
		h.def.unmount(st, cx)
	end)
	pcall(tern.fs.remove, dir)
end)

test("R-24: done-only groups omit empty drop-list and editor CAS conflict clears residual save_error", function()
	-- 1. 仅含已完成卡片的优先级与标签分组省略空 drop-list 并为 done-list 附加 board.done-list-only
	local done_only_md = "- [x] 已完成高优 ⏫ #onlydone ✅ 2026-12-20 🆔 D1\n"
	local src_map = parse_note_to_src_map(done_only_md)
	local layout = board_model.default_layout()
	local ui = board_host_sync.ui()

	local proj_prio = board_model.project(src_map, layout, {
		today = "2026-12-22",
		view = "priority",
		slice = "all",
		show_done = true,
	})
	local view_prio = board_view.build(ui, proj_prio, layout, {
		project_name = "demo",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = true,
		show_done = true,
		layout_corrupt = false,
		cols = 140,
	})
	equal(find_node(view_prio.main, "pl-p2"), nil, "priority group with only done cards omits empty drop-list")
	local p2_done = assert(find_node(view_prio.main, "pl-done-p2"))
	assert(tostring(p2_done.p.role):find("board.done-list-only", 1, true) ~= nil, "done-only priority list omits top dashed border via done-list-only")
	assert(find_node(view_prio.main, "pl-p1") ~= nil, "completely empty priority group keeps drop-list")

	local proj_tag = board_model.project(src_map, layout, {
		today = "2026-12-22",
		view = "tag",
		slice = "all",
		show_done = true,
	})
	local view_tag = board_view.build(ui, proj_tag, layout, {
		project_name = "demo",
		view = "tag",
		slice = "all",
		search = "",
		hide_future_start = true,
		show_done = true,
		layout_corrupt = false,
		cols = 140,
	})
	equal(find_node(view_tag.main, "tl-onlydone-p2"), nil, "tag subgroup with only done cards omits empty drop-list")
	local tag_done = assert(find_node(view_tag.main, "tl-done-onlydone-p2"))
	assert(tostring(tag_done.p.role):find("board.done-list-only", 1, true) ~= nil, "done-only tag list has board.done-list-only")

	-- 2. 标题/备注 CAS 冲突刷新为磁盘最新值后重置 save_status="idle" 与 save_error=nil
	local dir = "/tmp/tern-board-r24-cas"
	with_host_env(dir, "- [ ] 初始标题 🆔 C1\n  初始备注\n", { 724 }, function(h)
		local cx = h.make_cx(724)
		local st = h.def.init(cx, { dir }, nil)
		h.def.event(st, { ev = "action", act = "edit-task", value = "c1" }, cx)
		local modal = assert(st.active_modal) :: any

		-- 外部修改磁盘标题后触发标题 CAS 冲突
		h.src_map["c1"].clean_title = "外部更新的标题"
		h.def.event(st, { ev = "focus", id = "layer.modal-task-editor.editor-title-input" }, cx)
		h.def.event(st, { ev = "edit", id = "layer.modal-task-editor.editor-title-input", text = "本地冲突标题" }, cx)
		h.def.key(st, { name = "enter" }, cx)

		equal(modal.title_text, "外部更新的标题", "title refreshed to disk truth")
		equal(modal.title_dirty, false, "title_dirty cleared")
		equal(modal.save_status, "idle", "save_status reset to idle after title CAS refresh")
		equal(modal.save_error, nil, "save_error cleared after title CAS refresh")

		-- 外部修改磁盘备注后触发备注 CAS 冲突
		h.src_map["c1"].body = "外部更新的备注"
		h.def.event(st, { ev = "focus", id = "layer.modal-task-editor.editor-notes-editor" }, cx)
		h.def.event(st, { ev = "edit", id = "layer.modal-task-editor.editor-notes-editor", text = "本地冲突备注" }, cx)
		h.def.key(st, { name = "escape" }, cx)

		equal(modal.notes_text, "外部更新的备注", "notes refreshed to disk truth")
		equal(modal.notes_dirty, false, "notes_dirty cleared")
		equal(modal.save_status, "idle", "save_status reset to idle after notes CAS refresh")
		equal(modal.save_error, nil, "save_error cleared after notes CAS refresh")
		h.def.unmount(st, cx)
	end)
	pcall(tern.fs.remove, dir)
end)

test("R-04 回归：编辑层备注输入尾换行或空行段落连续自动保存，零假 CAS 冲突且不丢字", function()
	local source_sync = require("../lib/app/source_sync")
	local state_mod = require("../lib/domain/state")
	local dir = "/tmp/tern-board-r04-notes-cas"
	pcall(tern.fs.mkdir, dir)
	local note_path = dir .. "/Notes.md"
	local sid = "11111111-2222-4333-8444-555555555555"
	local initial_md = table.concat({
		"- [ ] 连续备注任务 🆔 N1",
		"    💬 " .. sid .. " 保留会话",
	}, "\n") .. "\n"

	with_host_env(dir, initial_md, { 725 }, function(h)
		local files: { [string]: string } = { [note_path] = initial_md }
		local proj = state_mod.new_project_state({
			root = dir,
			pid = path_util.compute_pid(dir),
			scan_paths = { dir },
			inbox_path = note_path,
			default_tag = nil,
			exclude_tags = {},
			scan_interval_ms = 60000,
			agent_cwd = dir,
			tag_sessions = {},
		} :: any)
		local cb: any = {
			read_file = function(p: string)
				return files[p], if files[p] then nil else "not found"
			end,
			write_file = function(p: string, content: string)
				files[p] = content
				return true, nil
			end,
			file_exists = function(p: string)
				return files[p] ~= nil
			end,
			is_existing_dir = function()
				return true
			end,
			today = function()
				return "2026-12-23"
			end,
		}
		local parsed = task_writeback.parse_source_tasks(initial_md, note_path, nil)
		source_sync.commit_full_scan(proj, parsed, proj.epoch, nil, cb)
		h.src_map["n1"] = proj.src_map["n1"]

		-- 将 Host 直写端口切换为真实 source_sync.mutate_card（走真实 task_writeback 与 CAS 3 校验）
		h.set_mutate_override(function(_req_pid: string, _req_root: string?, id_key: string, patch: any)
			local nk = id_key:lower()
			local ok_m, err_m, conflict = source_sync.mutate_card(proj, nk, patch, nil, cb)
			if proj.src_map[nk] ~= nil then
				h.src_map[nk] = proj.src_map[nk]
			end
			return {
				ok = ok_m,
				err = err_m,
				conflict = conflict == true,
				card = proj.src_map[nk],
			}
		end)

		local cx = h.make_cx(725)
		local st = h.def.init(cx, { dir }, nil)
		h.def.event(st, { ev = "action", act = "edit-task", value = "n1" }, cx)
		local modal = assert(st.active_modal) :: any

		local function count_toast_urls(): number
			local n = 0
			for _, u in ipairs(h.opened_urls) do
				if u:find("op=toast", 1, true) ~= nil then
					n += 1
				end
			end
			return n
		end

		-- 1. 输入「第一行\n」（回车换行）并触发 500ms 自动保存
		h.def.event(st, { ev = "focus", id = "layer.modal-task-editor.editor-notes-editor" }, cx)
		h.def.event(st, { ev = "edit", id = "layer.modal-task-editor.editor-notes-editor", text = "第一行\n" }, cx)
		h.drain_timers()
		equal(modal.notes_dirty, false, "first save with trailing newline clears dirty")
		equal(modal.notes_baseline, "第一行", "baseline normalized to match folded disk content")
		equal(modal.notes_text, "第一行\n", "editor preserves user trailing newline while typing")
		equal(modal.save_status, "saved", "first save completes cleanly")
		equal(count_toast_urls(), 0, "no false conflict toast on first save")

		-- 2. 继续输入第二行触发第二次自动保存：不得触发假 CAS 冲突或丢字
		h.def.event(st, { ev = "edit", id = "layer.modal-task-editor.editor-notes-editor", text = "第二行" }, cx)
		h.drain_timers()
		equal(modal.notes_dirty, false, "second save succeeds cleanly")
		equal(modal.notes_text, "第一行\n第二行", "second line preserved without being overwritten")
		equal(modal.notes_baseline, "第一行\n第二行", "baseline tracks both lines")
		equal(count_toast_urls(), 0, "zero false CAS conflict toasts after second save")

		-- 3. 继续敲空行输入第三段，首次保存后再续写第四段并二次保存
		h.def.event(st, { ev = "edit", id = "layer.modal-task-editor.editor-notes-editor", text = "\n\n段3" }, cx)
		h.drain_timers()
		equal(modal.notes_baseline, "第一行\n第二行\n段3", "blank-line paragraph baseline folded")
		equal(count_toast_urls(), 0, "no conflict on blank-line paragraph first save")

		h.def.event(st, { ev = "edit", id = "layer.modal-task-editor.editor-notes-editor", text = "\n段4" }, cx)
		h.drain_timers()
		equal(modal.notes_dirty, false, "subsequent save after blank-line paragraph succeeds")
		equal(modal.notes_text, "第一行\n第二行\n\n段3\n段4", "fourth paragraph not wiped by false CAS conflict")
		equal(count_toast_urls(), 0, "zero conflict toasts across all consecutive blank-line saves")
		assert(
			files[note_path]:find("    第一行\n    第二行\n    段3\n    段4\n    💬 " .. sid .. " 保留会话", 1, true) ~= nil,
			"disk preserves all paragraphs and session link"
		)

		h.def.unmount(st, cx)
	end)
	pcall(tern.fs.remove, dir)
end)

-- 用例：source_sync.merge_cards 同文件原子写回、跨文件预检与删 A 失败容错、Callout 拦截与 Done 卡片合并
test("source_sync.merge_cards merges same-file atomically, cross-file safely, blocks callout, and supports Done cards", function()
	local state_mod = require("../lib/domain/state")
	local sid_a = "11111111-1111-4111-8111-111111111111"
	local sid_b = "22222222-2222-4222-8222-222222222222"
	local sid_shared = "33333333-3333-4333-8333-333333333333"

	local function make_mem_proj(file_contents: { [string]: string }, fail_write_paths: { [string]: boolean }?)
		local files: { [string]: string } = {}
		for p, c in pairs(file_contents) do
			files[p] = c
		end
		local write_counts: { [string]: number } = {}
		local proj = state_mod.new_project_state({
			root = "/tmp/tern-merge-unit",
			pid = path_util.compute_pid("/tmp/tern-merge-unit"),
			scan_paths = { "/tmp/tern-merge-unit" },
			inbox_path = "/tmp/tern-merge-unit/same.md",
			default_tag = nil,
			exclude_tags = {},
			scan_interval_ms = 60000,
			agent_cwd = "/tmp/tern-merge-unit",
			tag_sessions = {},
		} :: any)
		local cb: source_sync.SourceSyncCallbacks = {
			read_file = function(p: string)
				if files[p] ~= nil then
					return files[p], nil
				end
				return nil, "not found"
			end,
			write_file = function(p: string, content: string)
				if fail_write_paths ~= nil and fail_write_paths[p] then
					return false, "disk full"
				end
				write_counts[p] = (write_counts[p] or 0) + 1
				files[p] = content
				return true, nil
			end,
			read_next_id = function()
				return 100
			end,
			write_next_id = function()
				return true, nil
			end,
			warn = function() end,
			file_exists = function(p: string)
				return files[p] ~= nil
			end,
			is_existing_dir = function()
				return true
			end,
			today = function()
				return "2026-12-23"
			end,
		}
		local all_parsed: { task_writeback.SourceTask } = {}
		for p, c in pairs(files) do
			for _, t in ipairs(task_writeback.parse_source_tasks(c, p, nil)) do
				table.insert(all_parsed, t)
			end
		end
		source_sync.commit_full_scan(proj, all_parsed, proj.epoch, nil, cb)
		return proj, cb, files, write_counts
	end

	-- 1. 同文件原子合并（A 在 B 之前，测试行号不偏移；覆盖正文、标签大小写去重、💬/🌿 去重不复制 ⚠️、标量补缺而已有值保留）
	local p1 = "/tmp/tern-merge-unit/same.md"
	local same_md = table.concat({
		"- [ ] 源任务 A ⏫ 🛫 2026-12-24 ⏳ 2026-12-25 📅 2026-12-28 #Alpha #Shared 🆔 M1",
		"    源备注第一行",
		"    💬 " .. sid_a .. " 🌿 feat/a 源会话",
		"    💬 " .. sid_shared .. " 共享会话",
		"    🌿 feat/standalone-a",
		"    ⚠️ Agent Session ID not detected",
		"- [/] 目标任务 B ⏳ 2026-12-23 #shared #Beta 🆔 M2",
		"    目标原有备注",
		"    💬 " .. sid_b .. " 目标会话",
		"    💬 " .. sid_shared .. " 共享会话",
		"- [ ] 尾部任务 C 🆔 M3",
	}, "\n") .. "\n"

	local proj1, cb1, files1, writes1 = make_mem_proj({ [p1] = same_md })
	local res1 = source_sync.merge_cards(proj1, "m1", "m2", nil, cb1)
	equal(res1.ok, true, "same-file merge succeeds: " .. tostring(res1.err))
	equal(writes1[p1], 1, "same-file merge writes file exactly once atomically")
	equal(proj1.src_map["m1"], nil, "source M1 removed from src_map")
	local m2 = assert(proj1.src_map["m2"], "target M2 remains in src_map")
	equal(m2.clean_title, "目标任务 B", "target title preserved")
	equal(m2.lane, "Doing", "target lane preserved")
	equal(m2.priority, "2", "missing target priority filled from source")
	equal(m2.due, "2026-12-28", "missing target due filled from source")
	equal(m2.start_date, "2026-12-24", "missing target start_date filled from source")
	equal(m2.scheduled, "2026-12-23", "existing target scheduled preserved over source")
	equal(table.concat(m2.tags, ","), "shared,Beta,Alpha", "tags merged with case-insensitive dedup")
	local m2_meta = task_body.parse_body_metadata(m2.body)
	equal(m2_meta.notes, "目标原有备注\n- 源任务 A\n源备注第一行", "source title bullet and notes appended to target notes")
	equal(#m2_meta.session_links, 3, "session links merged and deduplicated")
	equal(m2_meta.missing_session_warnings, 0, "source missing-session warning not copied")
	local m2_branches = task_body.extract_worktree_branches(m2.body)
	equal(#m2_branches, 2, "inline and standalone worktree branches preserved")
	equal(files1[p1]:find("🆔 M1", 1, true), nil, "M1 line removed from disk file")
	assert(proj1.src_map["m3"] ~= nil and proj1.src_map["m3"].line > m2.line, "trailing task M3 line number refreshed")

	-- 1b. 验收标准 6.2：源卡片 M1 关联的活跃 Agent Pane，在合并后经 revalidate_linked_agent_panes 自动将 linked_task_by_pane 迁至目标 M2
	local agent_probe = require("../lib/infra/agent/agent_probe")
	local command_env = require("../lib/infra/host/command_env")
	local _, owners_after_merge = source_sync.collect_linked_session_ids(proj1)
	equal(owners_after_merge[sid_a], "M2", "merged session sid_a owner updated from M1 to M2")
	local prev_linked_map = command_env.panes.linked_task_by_pane
	local prev_session_map = command_env.panes.pane_session_ids
	local prev_live_map = command_env.panes.live_panes
	local prev_hooks = command_env.get_hooks()
	local prev_app_ports = command_env.get_app_ports()
	command_env.panes.linked_task_by_pane = { [8901] = "M1" }
	command_env.panes.pane_session_ids = { [8901] = sid_a }
	command_env.panes.live_panes = { [sid_a] = 8901 }
	local prev_proj_entry = state_mod.projects_by_pid[proj1.cfg.pid]
	state_mod.projects_by_pid[proj1.cfg.pid] = proj1
	local fake_win_cx = {
		session = {
			panes = function()
				return { { pane = 8901, kind = "agent", cwd = "/tmp/tern-merge-unit", tab = 1 } }
			end,
			pane = function(_self: any, p: number)
				if p == 8901 then
					return { pane = 8901, kind = "agent", cwd = "/tmp/tern-merge-unit", tab = 1 }
				end
				return nil
			end,
			tabs = function()
				return { { id = 1, panes = { 8901 } } }
			end,
		},
		layout = {
			color_tab = function() end,
		},
	}
	command_env.set_app_ports({
		collect_linked_session_ids = function(p: any)
			return source_sync.collect_linked_session_ids(p)
		end,
		mutate_card_async = prev_app_ports.mutate_card_async,
		get_card_detail_async = prev_app_ports.get_card_detail_async,
		build_omp_start_command = prev_app_ports.build_omp_start_command,
		kv_get = prev_app_ports.kv_get,
	})
	agent_probe.revalidate_linked_agent_panes(fake_win_cx :: any)
	equal(command_env.panes.linked_task_by_pane[8901], "M2", "live Agent Pane linked_task_by_pane migrated from M1 to M2")
	state_mod.projects_by_pid[proj1.cfg.pid] = prev_proj_entry
	command_env.set_app_ports(prev_app_ports)
	command_env.set_hooks(prev_hooks)
	command_env.panes.linked_task_by_pane = prev_linked_map
	command_env.panes.pane_session_ids = prev_session_map
	command_env.panes.live_panes = prev_live_map


	-- 2. Done 卡片作为源或目标均可合并，且保留目标 Done 状态
	local p_done = "/tmp/tern-merge-unit/done.md"
	local done_md = table.concat({
		"- [x] 已完成目标 ✅ 2026-12-22 🆔 D1",
		"- [ ] 活跃源任务 🆔 D2",
	}, "\n") .. "\n"
	local proj_done, cb_done = make_mem_proj({ [p_done] = done_md })
	local res_done = source_sync.merge_cards(proj_done, "d2", "d1", nil, cb_done)
	equal(res_done.ok, true, "active card can merge into Done target")
	equal(proj_done.src_map["d2"], nil, "source D2 deleted")
	equal(proj_done.src_map["d1"].lane, "Done", "Done target preserves Done lane")
	assert(proj_done.src_map["d1"].body:find("- 活跃源任务", 1, true) ~= nil, "source title appended into Done target")

	-- 3. Callout 目标拦截且零写入
	local p_co = "/tmp/tern-merge-unit/callout.md"
	local co_md = table.concat({
		"- [ ] 普通源任务 🆔 C1",
		"> - [ ] 引用目标任务 🆔 C2",
	}, "\n") .. "\n"
	local proj_co, cb_co, files_co, writes_co = make_mem_proj({ [p_co] = co_md })
	local res_co = source_sync.merge_cards(proj_co, "c1", "c2", nil, cb_co)
	equal(res_co.ok, false, "callout target blocked")
	equal(res_co.callout_blocked, true, "callout_blocked flag set")
	equal(writes_co[p_co] or 0, 0, "callout block writes nothing")
	equal(files_co[p_co], co_md, "callout file untouched")

	-- 4. 跨文件合并成功 + 删 A 失败时保留 B 已合入内容并返回 partial_delete_failed
	local p_src = "/tmp/tern-merge-unit/src.md"
	local p_tgt = "/tmp/tern-merge-unit/tgt.md"
	local src_md = "- [ ] 跨文件源任务 📅 2026-12-30 #cross 🆔 X1\n    跨文件备注\n"
	local tgt_md = "- [ ] 跨文件目标任务 🆔 X2\n"
	local proj_cf, cb_cf, files_cf, writes_cf = make_mem_proj({ [p_src] = src_md, [p_tgt] = tgt_md })
	local res_cf = source_sync.merge_cards(proj_cf, "x1", "x2", nil, cb_cf)
	equal(res_cf.ok, true, "cross-file merge succeeds")
	equal(writes_cf[p_tgt], 1, "target file written once")
	equal(writes_cf[p_src], 1, "source file written once")
	equal(proj_cf.src_map["x1"], nil, "cross-file source X1 removed")
	assert(files_cf[p_tgt]:find("- 跨文件源任务", 1, true) ~= nil, "cross-file target receives source title")
	equal(files_cf[p_src]:find("🆔 X1", 1, true), nil, "cross-file source X1 deleted from disk")

	-- 跨文件：写 B 成功但删 A 失败
	local proj_part, cb_part, files_part = make_mem_proj(
		{ [p_src] = src_md, [p_tgt] = tgt_md },
		{ [p_src] = true }
	)
	local res_part = source_sync.merge_cards(proj_part, "x1", "x2", nil, cb_part)
	equal(res_part.ok, false, "partial delete failure returns ok=false")
	equal(res_part.partial_delete_failed, true, "partial_delete_failed flag set")
	assert(files_part[p_tgt]:find("- 跨文件源任务", 1, true) ~= nil, "target file keeps merged content on partial failure")
	assert(files_part[p_src]:find("🆔 X1", 1, true) ~= nil, "source file unchanged when delete write fails")

	-- 跨文件：预检发现源文件存在重复 ID 时拦截且双方文件零写入
	local dup_src_md = "- [ ] 重复一 🆔 X1\n- [ ] 重复二 🆔 X1\n"
	local proj_dup, cb_dup, files_dup, writes_dup = make_mem_proj({ [p_src] = src_md, [p_tgt] = tgt_md })
	files_dup[p_src] = dup_src_md
	local res_dup = source_sync.merge_cards(proj_dup, "x1", "x2", nil, cb_dup)
	equal(res_dup.ok, false, "duplicate ID precheck blocks cross-file merge")
	equal(res_dup.duplicate_blocked, true, "duplicate_blocked flag set")
	equal(writes_dup[p_tgt] or 0, 0, "target file untouched when precheck fails")
	equal(writes_dup[p_src] or 0, 0, "source file untouched when precheck fails")
end)

-- 用例：看板三视图拖放卡片到卡片弹出合并确认弹窗、跨组保留移入分组选项、日期跨栏仅允许合并、Callout 禁用合并
test("board card-to-card drop opens merge confirm modal across priority, tag, and date views", function()
	local dir = "/tmp/tern-org-merge-modal"
	local md = table.concat({
		"- [ ] 高优源任务 ⏫ ⏳ 2026-12-23 #api 🆔 M10",
		"    源任务说明",
		"- [ ] 高优目标任务 ⏫ ⏳ 2026-12-23 #api 🆔 M11",
		"- [ ] 低优目标任务 🔽 ⏳ 2026-12-24 #docs 🆔 M12",
		"> - [ ] 引用目标任务 ⏫ ⏳ 2026-12-23 #api 🆔 M13",
	}, "\n") .. "\n"

	with_host_env(dir, md, { 901 }, function(h)
		local cx = h.make_cx(901)
		local st = h.def.init(cx, { dir }, nil)

		-- 0. Shift Left 架构不变量：三视图（priority / tag / date）中所有带 p.drag 的节点必须且仅包含 1 个子元素（禁止同组排序）
		local function assert_all_drag_nodes_single_child(root_node: any, view_name: string)
			local drag_count = 0
			local function walk(node: any)
				if type(node) ~= "table" then
					return
				end
				if type(node.p) == "table" and node.p.drag ~= nil then
					drag_count += 1
					local child_count = if type(node.c) == "table" then #node.c else 0
					equal(
						child_count,
						1,
						view_name .. " drag node '" .. tostring(node.p.key) .. "' must have exactly 1 child"
					)
				end
				if type(node.c) == "table" then
					for _, ch in ipairs(node.c) do
						walk(ch)
					end
				end
			end
			walk(root_node)
			assert(drag_count > 0, view_name .. " view must render draggable card slots")
		end
		for _, vname in ipairs({ "priority", "tag", "date" }) do
			h.def.event(st, { ev = "action", act = "set-view", value = vname }, cx)
			assert_all_drag_nodes_single_child(h.def.view(st, cx).main, vname)
		end
		h.def.event(st, { ev = "action", act = "set-view", value = "priority" }, cx)

		-- 1. 优先级视图同组拖到卡片 B（真实单卡片 drag-slot 嵌套路径）：弹出合并确认弹窗
		h.def.event(st, {
			ev = "action",
			act = "drop-card",
			id = "main.prio-grid.__mcol_1__.pg-p2.pl-p2.dw-m11.card-m11",
			item = "main.prio-grid.__mcol_1__.pg-p2.pl-p2.dw-m10.card-m10",
		}, cx)
		assert(st.active_modal ~= nil and st.active_modal.kind == "merge_confirm", "same-group drop opens merge_confirm modal")
		local v1 = h.def.view(st, cx)
		assert(find_node(v1.layer, "modal-merge-confirm") ~= nil, "modal-merge-confirm overlay rendered")
		assert(find_node(v1.layer, "merge-confirm") ~= nil, "merge-confirm button rendered")

		-- 取消关闭弹窗且不触发写回
		h.def.event(st, { ev = "action", act = "close-modal" }, cx)
		equal(st.active_modal, nil, "close-modal dismisses merge_confirm")
		equal(#h.merge_calls, 0, "cancel does not call merge_cards_direct")

		-- 拖到自身无弹窗
		h.def.event(st, {
			ev = "action",
			act = "drop-card",
			id = "main.prio-grid.__mcol_1__.pg-p2.pl-p2.dw-m10.card-m10",
			item = "main.prio-grid.__mcol_1__.pg-p2.pl-p2.dw-m10.card-m10",
		}, cx)
		equal(st.active_modal, nil, "dropping card onto itself opens no modal")

		-- 2. 优先级视图跨组拖到卡片 M12：直接移入目标优先级组，不弹窗
		h.def.event(st, {
			ev = "action",
			act = "drop-card",
			id = "main.prio-grid.__mcol_2__.pg-p4.pl-p4.dw-m12.card-m12",
			item = "main.prio-grid.__mcol_1__.pg-p2.pl-p2.dw-m10.card-m10",
		}, cx)
		equal(st.active_modal, nil, "cross-group priority drop opens no modal")
		equal(#h.merge_calls, 0, "cross-group priority drop does not merge cards")
		equal(#h.mutate_calls, 1, "cross-group priority drop mutates priority once")
		equal(h.src_map["m10"].priority, "4", "cross-group priority drop updates M10 priority to 4")

		-- 3. 日期视图：跨日期栏无操作；同栏跨优先级子组弹选择弹窗（改优先级 vs 合并，Enter 不误触发）；同栏同优先级弹纯合并确认
		h.def.event(st, { ev = "action", act = "set-view", value = "date" }, cx)
		local mutates_before_date = #h.mutate_calls
		h.def.event(st, {
			ev = "action",
			act = "drop-date-card",
			id = "main.date-grid.bucket-3_tomorrow.sg-3_tomorrow-p4.dl-3_tomorrow-p4.dw-m12.card-m12",
			item = "main.date-grid.bucket-2_today.sg-2_today-p4.dl-2_today-p4.dw-m10.card-m10",
		}, cx)
		equal(st.active_modal, nil, "cross-date-bucket card drop opens no modal")
		equal(#h.mutate_calls, mutates_before_date, "cross-date-bucket card drop performs no mutation")

		-- 日期视图同栏跨优先级子组拖到卡片 M11（p2）：弹窗让用户选择改优先级或合并，按 Enter 不误触发
		h.def.event(st, {
			ev = "action",
			act = "drop-date-card",
			id = "main.date-grid.bucket-2_today.sg-2_today-p2.dl-2_today-p2.dw-m11.card-m11",
			item = "main.date-grid.bucket-2_today.sg-2_today-p4.dl-2_today-p4.dw-m10.card-m10",
		}, cx)
		assert(st.active_modal ~= nil and st.active_modal.kind == "merge_confirm", "same-date-bucket cross-priority drop opens choice modal")
		local v3 = h.def.view(st, cx)
		assert(find_node(v3.layer, "drop-move-priority") ~= nil, "date cross-priority modal renders priority move button")
		assert(find_node(v3.layer, "merge-confirm") ~= nil, "date cross-priority modal renders merge button")
		h.def.key(st, { name = "enter", ctrl = false, alt = false, shift = false, meta = false }, cx)
		equal(#h.merge_calls, 0, "Enter on multi-option drop modal does not auto-merge")
		equal(#h.mutate_calls, mutates_before_date, "Enter on multi-option drop modal does not auto-mutate")
		h.def.event(st, { ev = "action", act = "drop-choice-move", value = "priority" }, cx)
		equal(st.active_modal, nil, "choosing date priority move closes modal")
		equal(h.src_map["m10"].priority, "2", "choosing date priority move updates M10 back to p2")

		-- 日期视图同栏同优先级子组拖到卡片 M11（均在 today p2）：弹出纯合并确认弹窗
		h.def.event(st, {
			ev = "action",
			act = "drop-date-card",
			id = "main.date-grid.bucket-2_today.sg-2_today-p2.dl-2_today-p2.dw-m11.card-m11",
			item = "main.date-grid.bucket-2_today.sg-2_today-p2.dl-2_today-p2.dw-m10.card-m10",
		}, cx)
		assert(st.active_modal ~= nil and st.active_modal.kind == "merge_confirm", "same-date-bucket same-priority drop opens merge modal")
		equal(st.active_modal.move_options, nil, "same-date-bucket same-priority drop has no move options")
		h.def.event(st, { ev = "action", act = "close-modal" }, cx)

		-- 4. Callout 目标卡片 M13（同在 p2 组）：弹窗禁用合并按钮并显示错误提示，按 Enter 不触发合并
		h.def.event(st, { ev = "action", act = "set-view", value = "priority" }, cx)
		h.def.event(st, {
			ev = "action",
			act = "drop-card",
			id = "main.prio-grid.__mcol_1__.pg-p2.pl-p2.dw-m13.card-m13",
			item = "main.prio-grid.__mcol_1__.pg-p2.pl-p2.dw-m10.card-m10",
		}, cx)
		local v4 = h.def.view(st, cx)
		local btn_merge = find_node(v4.layer, "merge-confirm")
		assert(btn_merge ~= nil and btn_merge.p.disabled == true, "callout target disables merge-confirm button")
		assert(find_node(v4.layer, "merge-callout-error") ~= nil, "callout target shows error notice")
		h.def.key(st, { name = "enter", ctrl = false, alt = false, shift = false, meta = false }, cx)
		equal(#h.merge_calls, 0, "Enter on callout-blocked merge modal does not invoke merge")
		h.def.event(st, { ev = "action", act = "close-modal" }, cx)

		-- 4b. 右侧编辑抽屉存在 500ms 防抖期内未保存 dirty 文本时同组拖放卡片：先 flush 落盘再打开合并弹窗
		h.def.event(st, { ev = "action", act = "edit-task", value = "m10" }, cx)
		h.def.event(st, { ev = "focus", id = "layer.modal-task-editor.editor-title-input" }, cx)
		h.def.event(st, { ev = "edit", id = "layer.modal-task-editor.editor-title-input", text = "-未防抖" }, cx)
		local mutates_before_flush = #h.mutate_calls
		h.def.event(st, {
			ev = "action",
			act = "drop-card",
			id = "main.prio-grid.__mcol_1__.pg-p2.pl-p2.dw-m11.card-m11",
			item = "main.prio-grid.__mcol_1__.pg-p2.pl-p2.dw-m10.card-m10",
		}, cx)
		equal(#h.mutate_calls, mutates_before_flush + 1, "dirty editor title flushed before opening merge modal")
		equal(h.src_map["m10"].clean_title, "高优源任务-未防抖", "flushed title persisted before merge")
		h.def.event(st, { ev = "action", act = "close-modal" }, cx)

		-- 5. 标签视图：跨标签组拖到不同优先级子组卡片 M12（#docs p4）直接移入目标标签组（保留原优先级，不弹窗）
		h.def.event(st, { ev = "action", act = "set-view", value = "tag" }, cx)
		h.def.event(st, {
			ev = "action",
			act = "drop-tag-card",
			id = "main.tag-grid.__mcol_2__.tg-docs.tsg-docs-p4.tl-docs-p4.dw-m12.card-m12",
			item = "main.tag-grid.__mcol_1__.tg-api.tsg-api-p2.tl-api-p2.dw-m10.card-m10",
		}, cx)
		equal(st.active_modal, nil, "cross-tag card drop opens no modal")
		equal(#h.merge_calls, 0, "cross-tag card drop does not merge cards")
		equal(table.concat(h.src_map["m10"].tags, ","), "docs", "cross-tag card drop moves M10 tag from api to docs")
		equal(h.src_map["m10"].priority, "2", "cross-tag card drop preserves M10 priority p2")

		-- 5b. 同标签组（均在 #docs 下）跨优先级子组（p2 -> p4）拖到卡片 M12：弹出选择弹窗（改优先级 vs 合并）
		h.def.event(st, {
			ev = "action",
			act = "drop-tag-card",
			id = "main.tag-grid.__mcol_2__.tg-docs.tsg-docs-p4.tl-docs-p4.dw-m12.card-m12",
			item = "main.tag-grid.__mcol_2__.tg-docs.tsg-docs-p2.tl-docs-p2.dw-m10.card-m10",
		}, cx)
		assert(st.active_modal ~= nil and st.active_modal.kind == "merge_confirm", "same-tag cross-priority card drop opens choice modal")
		local v5b = h.def.view(st, cx)
		assert(find_node(v5b.layer, "drop-move-priority") ~= nil, "same-tag cross-priority modal renders priority move button")
		assert(find_node(v5b.layer, "merge-confirm") ~= nil, "same-tag cross-priority modal renders merge button")
		h.def.event(st, { ev = "action", act = "drop-choice-move", value = "priority" }, cx)
		equal(st.active_modal, nil, "choosing same-tag priority move closes modal")
		equal(h.src_map["m10"].priority, "4", "choosing same-tag priority move updates M10 to p4")

		-- 5c. 同标签组同优先级（均在 #docs p4 下）将 M10 拖到 M12，搜索框聚焦态应失焦并按 Enter 直接确认合并
		h.def.event(st, { ev = "focus", id = "main.toolbar.toolbar-top.toolbar-right.search-input" }, cx)
		equal(st.search_focused, true, "search input focused before drop")
		h.def.event(st, {
			ev = "action",
			act = "drop-tag-card",
			id = "main.tag-grid.__mcol_2__.tg-docs.tsg-docs-p4.tl-docs-p4.dw-m12.card-m12",
			item = "main.tag-grid.__mcol_2__.tg-docs.tsg-docs-p4.tl-docs-p4.dw-m10.card-m10",
		}, cx)
		equal(st.search_focused, false, "search_focused cleared when merge_confirm modal opens")
		assert(st.active_modal ~= nil and st.active_modal.kind == "merge_confirm", "same-tag same-priority card drop opens pure merge modal")
		equal(st.active_modal.move_options, nil, "same-tag same-priority card drop has no move options")
		h.def.key(st, { name = "enter", ctrl = false, alt = false, shift = false, meta = false }, cx)
		equal(st.active_modal, nil, "merge-confirm closes modal")
		equal(#h.merge_calls, 1, "merge-confirm invokes merge_cards_direct once")
		equal(h.merge_calls[1].source_id_key, "m10", "merge source is m10")
		equal(h.merge_calls[1].target_id_key, "m12", "merge target is m12")
		equal(st.selected_id, "m12", "target card M12 selected after merge")
		equal(h.src_map["m10"], nil, "source card M10 removed after merge")
		local saw_success_toast = false
		for _, u in ipairs(h.opened_urls) do
			if u:find("op=toast", 1, true) ~= nil and u:find("level=success", 1, true) ~= nil then
				saw_success_toast = true
				break
			end
		end
		equal(saw_success_toast, true, "success toast emitted after merge")

		h.def.unmount(st, cx)
	end)
	pcall(tern.fs.remove, dir)
end)

test("draggable cards render inert in-place drag-ghost sibling without duplicate motionKey or drop handlers", function()
	local md = table.concat({
		"- [ ] 拖拽原位保留测试 ⏫ #api 📅 2026-12-22 🆔 G1",
	}, "\n") .. "\n"
	local layout = board_model.default_layout()
	local src_map = parse_note_to_src_map(md)
	local views = {
		{ view = "priority", expected_drag = "drag-priority" },
		{ view = "date", expected_drag = "drag-date-priority" },
		{ view = "tag", expected_drag = "drag-tag" },
	}
	local function assert_no_interactive_props(node: any, is_root: boolean)
		if type(node) ~= "table" then
			return
		end
		if type(node.p) == "table" then
			equal(node.p.motionKey, nil, "drag ghost strips motionKey")
			equal(node.p.drop, nil, "drag ghost strips drop")
			equal(node.p.drag, nil, "drag ghost strips drag")
			equal(node.p.actions, nil, "drag ghost strips actions")
			equal(node.p.hovercard, nil, "drag ghost strips hovercard")
			equal(node.p.title, nil, "drag ghost strips title")
			if not is_root then
				equal(node.p.key, nil, "drag ghost descendants strip key to avoid id collisions")
			end
		end
		if type(node.c) == "table" then
			for _, ch in ipairs(node.c) do
				if type(ch) == "table" and (ch.k ~= nil or ch.p ~= nil or ch.c ~= nil) then
					assert_no_interactive_props(ch, false)
				end
			end
		end
	end

	for _, spec in ipairs(views) do
		local proj = board_model.project(src_map, layout, {
			today = "2026-12-22",
			view = spec.view,
			slice = "all",
		})
		local rendered = board_view.build(tern.ui, proj, layout, {
			project_name = "demo",
			view = spec.view,
			slice = "all",
			search = "",
			hide_future_start = false,
			show_done = false,
			selected_id = "g1",
			layout_corrupt = false,
			cols = 140,
		})
		local dwrap = assert(find_node(rendered.main, "dwrap-g1"), spec.view .. " renders dwrap-g1")
		equal(dwrap.p.role, "board.drag-wrap", spec.view .. " wrapper uses board.drag-wrap role")
		equal(#dwrap.c, 2, spec.view .. " drag-wrap has drag-slot and drag-ghost children")
		local dslot = dwrap.c[1]
		local dghost = dwrap.c[2]
		equal(dslot.p.key, "dw-g1", spec.view .. " first child is dw-g1")
		equal(dslot.p.role, "board.drag-slot", spec.view .. " first child has board.drag-slot role")
		equal(dslot.p.drag, spec.expected_drag, spec.view .. " drag-slot carries drag action")
		equal(#dslot.c, 1, spec.view .. " drag-slot remains single-child container")
		equal(dslot.c[1].p.key, "card-g1", spec.view .. " drag-slot wraps real card-g1")
		equal(dghost.p.key, "dg-g1", spec.view .. " second child is dg-g1")
		assert(
			tostring(dghost.p.role):find("board.card", 1, true) ~= nil
				and tostring(dghost.p.role):find("board.drag-ghost", 1, true) ~= nil,
			spec.view .. " ghost keeps board.card role and adds board.drag-ghost"
		)
		assert(
			tree_text(dghost):find("拖拽原位保留测试", 1, true) ~= nil,
			spec.view .. " ghost preserves card content for exact height"
		)
		assert_no_interactive_props(dghost, true)
	end
end)

test("编辑抽屉标题使用自动折行 editor 节点并保持单行文本语义", function()
	local dir = "/tmp/tern-org-editor-title-wrap"
	local note = "- [ ] QA 环境的 OB Mysql 目前已经迁移到了这个地址: 10.11.12.13:3306 🆔 A1\n"
	with_host_env(dir, note, { 91 }, function(h)
		local cx = h.make_cx(91)
		local st = h.def.init(cx, { h.dir }, nil)
		h.def.event(st, { ev = "action", act = "edit-task", value = "a1" }, cx)
		local rendered = h.def.view(st, { cols = 140, rows = 40 })
		local title_node = assert(find_node(rendered.layer, "editor-title-input"), "editor-title-input rendered")
		equal(title_node.k, "editor", "title uses soft-wrapping editor node")
		equal(title_node.p.maxLines, 5, "title editor caps height with maxLines")
		equal(title_node.p.aria, "任务标题", "title editor preserves accessible label")

		-- 粘贴含换行的文本仍归一为空格，不写入硬换行
		h.def.event(st, { ev = "focus", key = "editor-title-input" }, cx)
		local ed = st.active_modal :: board_host_sync.TaskEditorModalState
		h.def.event(st, {
			ev = "edit",
			key = "editor-title-input",
			from = 0,
			to = text.utf16_len(ed.title_text),
			text = "第一行\n第二行",
		}, cx)
		equal(ed.title_text, "第一行 第二行", "multiline paste into title collapses newlines to space")

		-- 回车提交保存并失焦，不插入换行符
		local handled = h.def.key(st, { name = "enter" }, cx)
		equal(handled, true, "enter handled in title editor")
		equal(ed.title_text, "第一行 第二行", "enter does not insert newline into title")
		equal(st.focused_field, nil, "enter unfocuses title editor after save")
		equal(h.src_map["a1"].clean_title, "第一行 第二行", "enter persists updated single-line title")

		h.def.unmount(st, cx)
	end)
end)

return cases
