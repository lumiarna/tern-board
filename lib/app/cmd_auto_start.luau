--!strict
-- Layer 3: 识别任务标题行 `⚡`（`auto_start`）自动启动并提交 `omp` Agent 会话的资格判定、串行队列与防刷屏抑制。

local cmd_ports = require("./cmd_ports")
local cmd_session = require("./cmd_session")
local config = require("../domain/config")
local source_sync = require("./source_sync")
local state = require("../domain/state")
local task_body = require("../domain/task_body")
local task_properties = require("../domain/task_properties")
local task_writeback = require("../domain/task_writeback")
local text = require("../domain/text")

local cmd_auto_start = {}

type QueueItem = {
	proj: state.ProjectState,
	id_key: string,
	key: string,
	today: string?,
	now_hhmm: string?,
}

local queue: { QueueItem } = {}
local in_flight: { [string]: boolean } = {}
local suppressed_failures: { [string]: string } = {}
local pump_running = false

local function make_task_key(proj: state.ProjectState, id_key: string): string
	return proj.cfg.pid .. "\0" .. id_key:lower()
end

-- 校验并返回精确合法 `YYYY-MM-DD` 日期字符串（校验闰年与月天数，供字典序比较）。
function cmd_auto_start.normalize_iso_date(raw: string?): string?
	if type(raw) ~= "string" or not text.is_valid_date_yyyy_mm_dd(raw) then
		return nil
	end
	return raw
end

-- 纯函数：校验任务是否满足 `⚡ [HH:MM]` 自动启动全部门控条件。
-- 门控日期取 `gate_date = max(⏳, 🛫)`（均无视同 today）：
-- `(gate_date < today) or (gate_date == today and now_hhmm >= (auto_start_time or "00:00"))`。
function cmd_auto_start.is_card_eligible(
	card: task_writeback.SourceTask?,
	today: string,
	now_hhmm: string?
): boolean
	if card == nil then
		return false
	end
	if card.id_status ~= "valid" or card.id_key == nil or card.id_key == "" then
		return false
	end
	if card.auto_start ~= true then
		return false
	end
	if card.lane ~= "Backlog" and card.lane ~= "Ready" then
		return false
	end
	if #task_body.extract_session_links(card.body) > 0 then
		return false
	end
	local scheduled_iso = cmd_auto_start.normalize_iso_date(card.scheduled)
	local start_iso = cmd_auto_start.normalize_iso_date(card.start_date)
	local gate_date: string? = nil
	if scheduled_iso ~= nil and start_iso ~= nil then
		gate_date = if scheduled_iso >= start_iso then scheduled_iso else start_iso
	else
		gate_date = scheduled_iso or start_iso
	end
	if gate_date ~= nil and gate_date > today then
		return false
	end
	local target_time = task_properties.normalize_auto_start_time(card.auto_start_time)
	if target_time ~= nil then
		-- 逾期（gate_date < today）直接放行补跑；当天或无日期任务须满足 `now_hhmm >= target_time`
		if gate_date == nil or gate_date == today then
			local eff_now = task_properties.normalize_auto_start_time(now_hhmm) or os.date("%H:%M")
			if eff_now < target_time then
				return false
			end
		end
	end
	if task_body.compose_agent_prompt(card.clean_title, card.body) == "" then
		return false
	end
	return true
end

-- 按源路径、行号与 id_key 确定性收集当前项目全部满足自动启动条件的源任务。
function cmd_auto_start.collect_eligible_cards(
	proj: state.ProjectState,
	today: string,
	now_hhmm: string?
): { task_writeback.SourceTask }
	local out: { task_writeback.SourceTask } = {}
	for _, card in pairs(proj.src_map) do
		if cmd_auto_start.is_card_eligible(card, today, now_hhmm) then
			table.insert(out, card)
		end
	end
	table.sort(out, function(a: task_writeback.SourceTask, b: task_writeback.SourceTask): boolean
		if a.path ~= b.path then
			return a.path < b.path
		end
		local la = a.line or 0
		local lb = b.line or 0
		if la ~= lb then
			return la < lb
		end
		return (a.id_key or "") < (b.id_key or "")
	end)
	return out
end

-- 计算用于失败防刷屏抑制的稳定签名：任务内容/泳道或相关 agent 配置任一变化即自动解除抑制。
function cmd_auto_start.compute_failure_sig(cfg: config.BoardConfig, card: task_writeback.SourceTask): string
	local parts: { string } = {
		card.lane or "",
		card.raw_text,
		card.body,
		cfg.agent_cwd,
	}
	local tag_keys: { string } = {}
	for k, _ in pairs(cfg.tag_sessions) do
		table.insert(tag_keys, k)
	end
	table.sort(tag_keys)
	for _, k in ipairs(tag_keys) do
		local t = cfg.tag_sessions[k]
		table.insert(parts, "ts:" .. k .. "=" .. t.session .. "@" .. t.cwd)
	end
	local inv_keys: { string } = {}
	for k, _ in pairs(cfg.invalid_tags) do
		table.insert(inv_keys, k)
	end
	table.sort(inv_keys)
	for _, k in ipairs(inv_keys) do
		table.insert(parts, "inv:" .. k .. "=" .. cfg.invalid_tags[k])
	end
	return table.concat(parts, "\31")
end

-- 供单元测试重置模块级队列与失败抑制状态。
function cmd_auto_start.reset_runtime_state()
	table.clear(queue)
	table.clear(in_flight)
	table.clear(suppressed_failures)
	pump_running = false
end

local function toast_safe(cx: WindowCx?, level: ToastLevel, title: string, detail: string)
	if cx ~= nil then
		pcall(function()
			cx:toast(level, title, detail)
		end)
	end
end

-- 成功 Toast 仅展示单行标题，空标题时回退到提示词首条非空行，避免多行正文刷屏。
local function summarize_toast_prompt(clean_title: string?, prompt: string): string
	local title = text.trim(clean_title or "")
	if title ~= "" then
		return title
	end
	for _, line in ipairs(text.split_lines(prompt)) do
		local trimmed = text.trim(line)
		if trimmed ~= "" then
			return trimmed
		end
	end
	return ""
end

local function abort_queue_without_suppressing()
	for _, pending in ipairs(queue) do
		in_flight[pending.key] = nil
	end
	table.clear(queue)
	pump_running = false
end

local drain_next: (active_cx: WindowCx?) -> ()

local function schedule_next(cx: WindowCx?)
	if #queue == 0 then
		pump_running = false
		return
	end
	cmd_ports.host().schedule_yield(1, cx, function(next_cx: WindowCx?)
		drain_next(next_cx)
	end)
end

function drain_next(active_cx: WindowCx?)
	if #queue == 0 then
		pump_running = false
		return
	end
	if active_cx == nil then
		abort_queue_without_suppressing()
		return
	end

	local item = table.remove(queue, 1) :: QueueItem
	local proj = item.proj
	local id_key = item.id_key
	local task_key = item.key
	local today = item.today or os.date("%Y-%m-%d")
	local now_hhmm = item.now_hhmm or os.date("%H:%M")

	if proj.scan_incomplete == true or proj.has_sync_conflicts == true or next(proj.duplicate_keys) ~= nil then
		in_flight[task_key] = nil
		schedule_next(active_cx)
		return
	end

	local card = proj.src_map[id_key]
	if not cmd_auto_start.is_card_eligible(card, today, now_hhmm) then
		in_flight[task_key] = nil
		schedule_next(active_cx)
		return
	end

	local failure_sig = cmd_auto_start.compute_failure_sig(proj.cfg, card)
	if suppressed_failures[task_key] == failure_sig then
		in_flight[task_key] = nil
		schedule_next(active_cx)
		return
	end

	local host = cmd_ports.host()
	local snap = host.project_card(proj, id_key, card, nil)
	local prep, prep_err_title, prep_err_detail =
		host.prepare_card_snapshot_for_agent_silent(active_cx, proj, id_key, snap)
	if not prep then
		suppressed_failures[task_key] = failure_sig
		in_flight[task_key] = nil
		toast_safe(active_cx, "error", prep_err_title or "自动启动会话失败", prep_err_detail or "")
		schedule_next(active_cx)
		return
	end
	local omp_cmd, model_err = cmd_ports.agent().build_omp_start_command(prep.model)
	if not omp_cmd then
		suppressed_failures[task_key] = failure_sig
		in_flight[task_key] = nil
		toast_safe(active_cx, "error", "模型配置无效", model_err or "")
		schedule_next(active_cx)
		return
	end
	prep.omp_command = omp_cmd

	cmd_session.launch_auto_start_for_prepared_card(
		active_cx,
		prep,
		function(ok: boolean, err_title: string?, err_detail: string?, done_cx: WindowCx?)
			in_flight[task_key] = nil
			local eff_cx = done_cx or active_cx
			if ok then
				suppressed_failures[task_key] = nil
				cmd_ports.host().publish_agent_states(eff_cx)
				toast_safe(
					eff_cx,
					"success",
					"已自动启动会话: " .. snap.card_id,
					summarize_toast_prompt(snap.clean_title, prep.prompt)
				)
			else
				suppressed_failures[task_key] = failure_sig
				toast_safe(eff_cx, "error", err_title or "自动启动会话失败", err_detail or "")
			end
			schedule_next(eff_cx)
		end
	)
end

-- 同步完成后的统一入口：安全门禁通过后将到期 `⚡ [HH:MM]` 任务加入串行队列。
function cmd_auto_start.scan_and_enqueue(
	proj: state.ProjectState,
	res: source_sync.ScanCommitResult?,
	cx: WindowCx?,
	today_override: string?,
	now_hhmm_override: string?
)
	if cx == nil then
		return
	end
	if proj.scan_incomplete == true or proj.has_sync_conflicts == true or next(proj.duplicate_keys) ~= nil then
		return
	end
	if res ~= nil then
		if res.invalidated == true or res.scan_incomplete == true then
			return
		end
		if res.conflicts ~= nil and #res.conflicts > 0 then
			return
		end
	end

	local today = today_override or os.date("%Y-%m-%d")
	local now_hhmm = now_hhmm_override or os.date("%H:%M")
	local eligible = cmd_auto_start.collect_eligible_cards(proj, today, now_hhmm)
	if #eligible == 0 then
		return
	end

	local enqueued = false
	for _, card in ipairs(eligible) do
		local id_key = card.id_key :: string
		local task_key = make_task_key(proj, id_key)
		local failure_sig = cmd_auto_start.compute_failure_sig(proj.cfg, card)
		if not in_flight[task_key] and suppressed_failures[task_key] ~= failure_sig then
			in_flight[task_key] = true
			table.insert(queue, {
				proj = proj,
				id_key = id_key,
				key = task_key,
				today = today_override,
				now_hhmm = now_hhmm_override,
			})
			enqueued = true
		end
	end

	if enqueued and not pump_running then
		pump_running = true
		schedule_next(cx)
	end
end

return cmd_auto_start
