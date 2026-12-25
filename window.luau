--!strict
-- Layer 0: `tern-board` 分阶段引导入口（≤ 120 行，SM10 状态机）。
-- 按 Clean Architecture 拓扑顺序按时间片（10ms 预算）批量加载 Window VM 模块，再启动编排器。

if tern.runtime.os == "ios" then
	return
end

-- 仅分片加载 Window VM 实际使用的模块（Host 侧 `board_host*` / `board_view` 等仅由 `host.luau` 加载）。
local MODULES = {
	-- Layer 1: 纯原语
	"./lib/domain/const", "./lib/domain/text", "./lib/domain/path_util", "./lib/domain/worktree_index", "./lib/domain/system_gateway", "./lib/infra/fs/paths",
	-- Layer 2: 领域实体、格式解析/写回、持久化、平台实现与状态机
	"./lib/infra/platform/system_posix", "./lib/infra/platform/system_windows", "./lib/infra/worktree/git_worktree",
	"./lib/domain/config", "./lib/domain/id_allocator", "./lib/infra/fs/store", "./lib/domain/task_body",
	"./lib/domain/task_properties", "./lib/domain/task_sanitize", "./lib/domain/task_writeback",
	"./lib/domain/task_recurrence", "./lib/domain/task_format", "./lib/domain/reconcile_duplicates",
	"./lib/domain/state", "./lib/domain/status",
	-- Layer 3: 应用用例与基础设施服务
	"./lib/infra/platform/system", "./lib/infra/agent/omp", "./lib/infra/worktree/worktree", "./lib/app/draft", "./lib/app/cmd_ports",
	"./lib/app/source_clean_done", "./lib/app/source_conflicts", "./lib/app/source_sync", "./lib/app/scanner",
	"./lib/app/cmd_session", "./lib/app/cmd_worktree_create", "./lib/app/cmd_worktree_merge", "./lib/app/cmd_auto_start",
	-- Layer 4: 接口适配器与宿主探测
	"./lib/adapter/sync_client",
	"./lib/infra/host/pane_registry", "./lib/infra/host/command_env", "./lib/infra/agent/agent_probe",
	"./lib/adapter/board_bridge", "./lib/adapter/commands", "./lib/adapter/orchestrator",
	-- Layer 5: Window 组合根（Main Component）
	"./lib/bootstrap",
}

local load_module: (string) -> any = require :: any
local started_at = os.time()
type BootState = "Loading" | "Stalled" | "Ready"
local boot_state: BootState = "Loading"
local loading = MODULES[1]
local on_focus: ((ev: FocusEvent, cx: WindowCx) -> ())? = nil
local on_process_exit: ((ev: ProcessExitEvent, cx: WindowCx) -> ())? = nil
local early_exits: { ProcessExitEvent } = {}

local function register(cx: WindowCx?)
	boot_state = "Ready"
	local bootstrap = load_module("./lib/bootstrap")
	local commands = load_module("./lib/adapter/commands")
	local orchestrator = load_module("./lib/adapter/orchestrator")
	bootstrap.install_runtime_ports()

	on_focus = orchestrator.on_focus
	on_process_exit = orchestrator.on_process_exit
	tern.on("cwd", orchestrator.on_cwd)
	tern.on("agent_state", orchestrator.on_agent_state)
	tern.on("title", orchestrator.on_title)
	tern.on("agent_finished", orchestrator.on_agent_finished)
	tern.on("pane_closed", orchestrator.on_pane_closed)
	tern.on("budget", function(ev: BudgetEvent, b_cx: WindowCx)
		orchestrator.on_budget(ev, nil, b_cx)
	end)

	commands.register()
	orchestrator.start(cx, early_exits)
	early_exits = {}

	if cx ~= nil then
		local ok_f, fid = pcall(function() return cx.session:focused() end)
		if ok_f and fid then
			orchestrator.on_focus({ pane = fid, tab = 0 }, cx)
		end
	end
end

local function step(i: number)
	tern.timer(1, function(timer_cx: WindowCx?)
		local slice_start, idx = tern.now(), i
		while idx <= #MODULES do
			loading = MODULES[idx]
			local t0 = tern.now()
			local ok_mod, err_mod = pcall(load_module, loading)
			if not ok_mod then
				boot_state = "Stalled"
				tern.log.warn("tern-board: failed loading " .. loading .. ": " .. tostring(err_mod))
				if timer_cx ~= nil then
					pcall(function() timer_cx:toast("error", "看板模块加载失败", loading .. ": " .. tostring(err_mod)) end)
				end
				return
			end
			local ms = tern.now() - t0
			local log_fn = if ms >= 15 then tern.log.warn else tern.log.debug
			log_fn(string.format("tern-board: loaded %s in %.1f ms", loading, ms))
			idx += 1
			if (tern.now() - slice_start) >= 10 then break end
		end
		if idx > #MODULES then tern.timer(1, register); return end
		step(idx)
	end)
end

tern.on("process_exit", function(ev: ProcessExitEvent, cx: WindowCx)
	if boot_state == "Ready" and on_process_exit then
		on_process_exit(ev, cx)
	else
		table.insert(early_exits, ev)
	end
end)

tern.on("focus", function(ev: FocusEvent, cx: WindowCx)
	if boot_state == "Ready" and on_focus then
		on_focus(ev, cx)
	elseif boot_state == "Loading" and os.time() - started_at >= 20 then
		boot_state = "Stalled"
		tern.log.warn("tern-board: startup stalled while loading " .. loading)
		pcall(function() cx:toast("error", "看板启动超时未完成", "请在命令面板运行 Reload plugins。") end)
	end
end)

step(1)
