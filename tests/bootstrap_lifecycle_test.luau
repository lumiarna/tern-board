--!strict
-- SM10 `window.luau` 真实行为测试（R-20 + T5-08）：
-- 通过 `@lune/luau` 在独立沙箱环境中执行真实 `window.luau` 源码，不污染全局 `tern` 与其他单测模块状态。

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local process = require("@lune/process")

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

local WINDOW_SRC = fs.readFile(process.cwd .. "/window.luau")
local WINDOW_BYTECODE = luau.compile(WINDOW_SRC)

type ToastRecord = {
	level: string,
	title: string,
	detail: string?,
}

type SandboxOptions = {
	os_name: string?,
	start_os_time: number?,
	load_step_ms: number?,
	fail_module: string?,
	fail_error: string?,
	on_orchestrator_start: ((cx: any, early_exits: { any }) -> ())?,
}

local function create_window_sandbox(opts: SandboxOptions?)
	local cfg = opts or {}
	local current_os_time = cfg.start_os_time or 1000
	local current_now_ms = 0
	local load_step_ms = cfg.load_step_ms or 4

	local timers: { { ms: number, fn: (any?) -> () } } = {}
	local event_handlers: { [string]: { (any, any) -> () } } = {}
	local event_reg_count = 0
	local loaded_modules: { string } = {}
	local warn_logs: { string } = {}
	local debug_logs: { string } = {}
	local toasts: { ToastRecord } = {}

	local install_ports_calls = 0
	local commands_register_calls = 0
	local orchestrator_start_calls = 0
	local focus_calls: { { ev: any, cx: any } } = {}
	local process_exit_calls: { { ev: any, cx: any } } = {}

	local bootstrap_stub = {
		install_runtime_ports = function()
			install_ports_calls += 1
		end,
	}
	local commands_stub = {
		register = function()
			commands_register_calls += 1
		end,
	}
	local orchestrator_stub = {
		on_focus = function(ev: any, cx: any)
			table.insert(focus_calls, { ev = ev, cx = cx })
		end,
		on_process_exit = function(ev: any, cx: any)
			table.insert(process_exit_calls, { ev = ev, cx = cx })
		end,
		on_cwd = function() end,
		on_agent_state = function() end,
		on_title = function() end,
		on_agent_finished = function() end,
		on_pane_closed = function() end,
		on_budget = function() end,
		start = function(cx: any, early_exits: { any })
			orchestrator_start_calls += 1
			if cfg.on_orchestrator_start ~= nil then
				cfg.on_orchestrator_start(cx, early_exits)
			end
		end,
	}

	local loaded_cache: { [string]: any } = {}
	local function fake_require(mod_path: string): any
		if loaded_cache[mod_path] ~= nil then
			return loaded_cache[mod_path]
		end
		table.insert(loaded_modules, mod_path)
		current_now_ms += load_step_ms
		if cfg.fail_module ~= nil and mod_path == cfg.fail_module then
			error(cfg.fail_error or ("injected load failure for " .. mod_path))
		end
		local mod_val: any
		if mod_path == "./lib/bootstrap" then
			mod_val = bootstrap_stub
		elseif mod_path == "./lib/adapter/commands" then
			mod_val = commands_stub
		elseif mod_path == "./lib/adapter/orchestrator" then
			mod_val = orchestrator_stub
		else
			mod_val = { __stub = mod_path }
		end
		loaded_cache[mod_path] = mod_val
		return mod_val
	end

	local fake_tern = {
		runtime = { os = cfg.os_name or "macos" },
		now = function(): number
			return current_now_ms
		end,
		timer = function(ms: number, fn: (any?) -> ())
			table.insert(timers, { ms = ms, fn = fn })
		end,
		on = function(event_name: string, fn: (any, any) -> ())
			event_reg_count += 1
			if event_handlers[event_name] == nil then
				event_handlers[event_name] = {}
			end
			table.insert(event_handlers[event_name], fn)
		end,
		log = {
			warn = function(msg: string)
				table.insert(warn_logs, msg)
			end,
			debug = function(msg: string)
				table.insert(debug_logs, msg)
			end,
			info = function(_msg: string) end,
			error = function(_msg: string) end,
		},
	}

	local env = {
		tern = fake_tern,
		os = {
			time = function(): number
				return current_os_time
			end,
		},
		require = fake_require,
		pcall = pcall,
		tostring = tostring,
		string = string,
		table = table,
		ipairs = ipairs,
		pairs = pairs,
		type = type,
	}

	local function make_cx(focused_pane: number?): any
		return {
			session = {
				focused = function(): number?
					return focused_pane
				end,
			},
			toast = function(_self: any, level: string, title: string, detail: string?)
				table.insert(toasts, { level = level, title = title, detail = detail })
			end,
		}
	end

	local function emit(event_name: string, ev: any, cx: any)
		for _, fn in ipairs(event_handlers[event_name] or {}) do
			fn(ev, cx)
		end
	end

	local function drain_timers(cx: any?, max_steps: number?): number
		local limit = max_steps or 200
		local ran = 0
		while #timers > 0 do
			ran += 1
			assert(ran <= limit, "timer queue did not converge within " .. tostring(limit) .. " steps")
			local next_timer = table.remove(timers, 1)
			if next_timer ~= nil then
				next_timer.fn(cx)
			end
		end
		return ran
	end

	local chunk = luau.load(WINDOW_BYTECODE, {
		debugName = "window.luau",
		environment = env,
	})
	chunk()

	return {
		timers = timers,
		event_handlers = event_handlers,
		loaded_modules = loaded_modules,
		warn_logs = warn_logs,
		debug_logs = debug_logs,
		toasts = toasts,
		focus_calls = focus_calls,
		process_exit_calls = process_exit_calls,
		orchestrator = orchestrator_stub,
		make_cx = make_cx,
		emit = emit,
		drain_timers = drain_timers,
		advance_os_time = function(delta_sec: number)
			current_os_time += delta_sec
		end,
		get_counts = function()
			return {
				event_reg_count = event_reg_count,
				install_ports_calls = install_ports_calls,
				commands_register_calls = commands_register_calls,
				orchestrator_start_calls = orchestrator_start_calls,
			}
		end,
	}
end

-- Case 1: 正常分片引导 + Ready 后 focus 转发
test("SM10 Case 1: phased timer bootstrap reaches Ready and forwards focus events to orchestrator.on_focus", function()
	local sb = create_window_sandbox({ load_step_ms = 4 })

	-- 引导尚未推进：仅注册了首片 timer 与 Loading 期事件，尚未调用 register()
	equal(#sb.timers, 1, "initial bootstrap queues first timer slice")
	equal(sb.get_counts().install_ports_calls, 0, "ports not installed before timers drain")
	equal(sb.get_counts().orchestrator_start_calls, 0, "orchestrator not started before timers drain")

	local boot_cx = sb.make_cx(nil)
	local slices = sb.drain_timers(boot_cx)
	assert(slices > 2, "phased loader split module loading across multiple timer slices, got " .. tostring(slices))
	assert(#sb.loaded_modules > 10, "all Window VM modules loaded")

	local counts = sb.get_counts()
	equal(counts.install_ports_calls, 1, "bootstrap.install_runtime_ports invoked once")
	equal(counts.commands_register_calls, 1, "commands.register invoked once")
	equal(counts.orchestrator_start_calls, 1, "orchestrator.start invoked once")
	assert(sb.event_handlers["cwd"] ~= nil, "cwd listener registered on Ready")
	assert(sb.event_handlers["pane_closed"] ~= nil, "pane_closed listener registered on Ready")
	assert(sb.event_handlers["budget"] ~= nil, "budget listener registered on Ready")

	local focus_cx = sb.make_cx(77)
	local focus_ev = { pane = 77, tab = 3 }
	sb.emit("focus", focus_ev, focus_cx)
	equal(#sb.focus_calls, 1, "Ready state forwards focus event to orchestrator.on_focus")
	equal(sb.focus_calls[1].ev.pane, 77, "forwarded focus pane matches")
	equal(sb.focus_calls[1].ev.tab, 3, "forwarded focus tab matches")
	equal(sb.focus_calls[1].cx, focus_cx, "forwarded focus cx matches")
end)

-- Case 2: early_exits 异步保活（R-20）
test("SM10 Case 2: early_exits passed to orchestrator.start survive deferred async consumption after register()", function()
	local deferred_consume: (() -> ())? = nil
	local sb: any = nil
	sb = create_window_sandbox({
		load_step_ms = 6,
		on_orchestrator_start = function(start_cx: any, early_exits: { any })
			-- 模拟 R-20 场景：orchestrator.start 延迟到异步回调才读取 early_exits，
			-- 此时 window.luau 的 register() 已执行完毕（含重置本地 early_exits 引用）。
			deferred_consume = function()
				for _, ev in ipairs(early_exits) do
					sb.orchestrator.on_process_exit(ev, start_cx)
				end
			end
		end,
	})

	local loading_cx = sb.make_cx(nil)
	sb.emit("process_exit", { pid = 1001, status = 0 }, loading_cx)
	sb.emit("process_exit", { pid = 1002, status = 1 }, loading_cx)
	equal(#sb.process_exit_calls, 0, "Loading phase buffers process_exit instead of dropping or dispatching early")

	local ready_cx = sb.make_cx(nil)
	sb.drain_timers(ready_cx)
	assert(deferred_consume ~= nil, "orchestrator.start captured deferred consumer")
	equal(#sb.process_exit_calls, 0, "deferred consumer not executed yet")

	-- 执行异步消费：验证早到的 process_exit 事件列表未被 window.luau 原地清空
	local consume = deferred_consume :: () -> ()
	consume()
	equal(#sb.process_exit_calls, 2, "both buffered early_exits delivered asynchronously")
	equal(sb.process_exit_calls[1].ev.pid, 1001, "first early_exit pid preserved")
	equal(sb.process_exit_calls[2].ev.pid, 1002, "second early_exit pid preserved")
	equal(sb.process_exit_calls[2].ev.status, 1, "second early_exit status preserved")

	-- Ready 后新到达的 process_exit 立即转发，不受早期缓冲影响
	sb.emit("process_exit", { pid = 1003, status = 0 }, ready_cx)
	equal(#sb.process_exit_calls, 3, "post-Ready process_exit forwarded immediately")
	equal(sb.process_exit_calls[3].ev.pid, 1003, "post-Ready process_exit pid matches")
end)

-- Case 3: 20s 卡死单次告警
test("SM10 Case 3: stall timeout >= 20s transitions to Stalled and pops error toast exactly once across repeated focus", function()
	local sb = create_window_sandbox({ start_os_time = 2000 })
	local focus_cx = sb.make_cx(10)

	-- 未满 20s：静默等待，不弹告警
	sb.advance_os_time(19)
	sb.emit("focus", { pane = 10, tab = 1 }, focus_cx)
	equal(#sb.toasts, 0, "no stall toast before 20s threshold")

	-- 推进至 25s 后连续触发两次 focus：仅弹 1 次错误 Toast
	sb.advance_os_time(6)
	sb.emit("focus", { pane = 10, tab = 1 }, focus_cx)
	sb.emit("focus", { pane = 10, tab = 1 }, focus_cx)
	equal(#sb.toasts, 1, "stall error toast shown exactly once")
	equal(sb.toasts[1].level, "error", "stall toast level is error")
	equal(#sb.focus_calls, 0, "stalled bootstrap does not forward focus to orchestrator")
end)

-- Case 4: 模块加载失败转 Stalled，后续超 20s focus 不重复弹 Toast
test("SM10 Case 4: module require failure transitions to Stalled, pops failure toast once, and suppresses 20s focus toast", function()
	local sb = create_window_sandbox({
		start_os_time = 3000,
		load_step_ms = 2,
		fail_module = "./lib/app/scanner",
		fail_error = "synthetic syntax fault",
	})

	local timer_cx = sb.make_cx(nil)
	sb.drain_timers(timer_cx)

	equal(sb.get_counts().orchestrator_start_calls, 0, "register/start aborted after module load failure")
	equal(#sb.toasts, 1, "module load failure popped error toast")
	equal(sb.toasts[1].level, "error", "module load failure toast level is error")
	assert(
		type(sb.toasts[1].detail) == "string" and (sb.toasts[1].detail :: string):find("./lib/app/scanner", 1, true) ~= nil,
		"failure toast detail names failed module"
	)

	-- 超过 20s 后触发 focus：因已处于 Stalled，不得再弹出第二次超时 Toast
	sb.advance_os_time(30)
	local focus_cx = sb.make_cx(20)
	sb.emit("focus", { pane = 20, tab = 2 }, focus_cx)
	sb.emit("focus", { pane = 20, tab = 2 }, focus_cx)
	equal(#sb.toasts, 1, "no duplicate stall toast after module load failure")
end)

-- Case 5: iOS 早退
test("SM10 Case 5: iOS runtime exits immediately without registering timers or event listeners", function()
	local sb = create_window_sandbox({ os_name = "ios" })

	equal(#sb.timers, 0, "iOS registers no bootstrap timers")
	equal(sb.get_counts().event_reg_count, 0, "iOS registers no tern.on event listeners")
	equal(#sb.loaded_modules, 0, "iOS loads no lib modules")
	equal(#sb.toasts, 0, "iOS pops no toasts")
end)

return cases
