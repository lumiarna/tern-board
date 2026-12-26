--!strict
-- Layer 2: 看板「AI 自动排优先级」纯领域模块（零宿主 `tern.` 耦合）。
-- 负责：候选卡片筛选、提示词构造、`omp -p` 参数组装与 JSON 提取校验。

local const = require("./const")
local board_model = require("./board_model")
local text = require("./text")

local board_ai = {}

export type AiScope = "unassigned" | "current"

export type AiProposalItem = {
	id_key: string,
	id: string,
	clean_title: string,
	current_priority: string?,
	proposed_priority: string?, -- "1" | "2" | "3" | "4" | "5" | nil (0 - None)
	changed: boolean,
	selected: boolean,
	reason: string,
	rank: number,
}

export type AiPrioritizePlan = {
	items: { AiProposalItem },
	changed_count: number,
	total_count: number,
	summary: string?,
}

export type CandidateSelection = {
	cards: { board_model.CardProjection },
	total_eligible: number,
	truncated_count: number,
}

board_ai.MAX_CANDIDATES = 60

local function normalize_priority_value(raw: any): (string?, boolean)
	if raw == nil then
		return nil, true
	end
	if type(raw) == "number" then
		local n = math.floor(raw)
		if n == 0 then
			return nil, true
		elseif n >= 1 and n <= 5 then
			return tostring(n), true
		end
		return nil, false
	end
	if type(raw) ~= "string" then
		return nil, false
	end
	local s = text.trim(raw):lower()
	if s == "" or s == "0" or s == "none" or s == "0 - none" or s == "clear" or s == "null" then
		return nil, true
	elseif s == "1" or s == "highest" or s == "1 - highest" or s == const.PRIORITY_HIGHEST_EMOJI then
		return "1", true
	elseif s == "2" or s == "high" or s == "2 - high" or s == const.PRIORITY_HIGH_EMOJI then
		return "2", true
	elseif s == "3" or s == "medium" or s == "3 - medium" or s == const.PRIORITY_MEDIUM_EMOJI then
		return "3", true
	elseif s == "4" or s == "low" or s == "4 - low" or s == const.PRIORITY_LOW_EMOJI then
		return "4", true
	elseif s == "5" or s == "lowest" or s == "5 - lowest" or s == const.PRIORITY_LOWEST_EMOJI then
		return "5", true
	end
	return nil, false
end

function board_ai.priority_short_badge(p: string?): (string, string)
	local def = board_model.priority_group_def(board_model.priority_to_group_id(p)) :: board_model.PriorityGroupDef
	return def.short_label, def.tone
end

-- 从当前投影中收集可供 AI 排优先级的候选任务（按优先级组顺序采集，过滤 Done，超过上限时截断）。
function board_ai.select_candidates(
	proj: board_model.BoardProjection,
	scope: AiScope,
	max_candidates: number?
): CandidateSelection
	local limit = max_candidates or board_ai.MAX_CANDIDATES
	local eligible: { board_model.CardProjection } = {}
	local seen: { [string]: boolean } = {}

	local function try_add(c: board_model.CardProjection)
		if c.is_done or seen[c.id_key] then
			return
		end
		if scope == "unassigned" and c.priority ~= nil then
			return
		end
		seen[c.id_key] = true
		table.insert(eligible, c)
	end

	-- 优先采集硬截止（确保不会因为上限截断遗漏硬截止任务）
	for _, c in ipairs(proj.hard_deadlines) do
		if proj.cards_by_key[c.id_key] ~= nil then
			-- 仅当卡片在当前匹配集（priority_groups）中时前置
			local pg = proj.priority_groups_by_id[c.priority_group_id]
			if pg then
				for _, card in ipairs(pg.cards) do
					if card.id_key == c.id_key then
						try_add(c)
						break
					end
				end
			end
		end
	end

	for _, pg in ipairs(proj.priority_groups) do
		for _, card in ipairs(pg.cards) do
			try_add(card)
		end
	end

	local total_eligible = #eligible
	local cards: { board_model.CardProjection } = {}
	local take = math.min(total_eligible, limit)
	for i = 1, take do
		table.insert(cards, eligible[i])
	end

	return {
		cards = cards,
		total_eligible = total_eligible,
		truncated_count = math.max(0, total_eligible - take),
	}
end

local function extract_body_snippet(body: string, max_chars: number): string?
	if body == "" then
		return nil
	end
	local kept: { string } = {}
	for _, line in ipairs(text.split_lines(body)) do
		local t = text.trim(line)
		if
			t ~= ""
			and not text.starts_with(t, const.CHAT_EMOJI)
			and not text.starts_with(t, const.BRANCH_EMOJI)
			and not text.starts_with(t, const.WARN_BASE_EMOJI)
		then
			table.insert(kept, t)
			if #kept >= 2 then
				break
			end
		end
	end
	if #kept == 0 then
		return nil
	end
	return text.truncate_utf8(table.concat(kept, " / "), max_chars)
end

local function format_card_line_for_prompt(c: board_model.CardProjection): string
	local parts: { string } = {
		"- ID=" .. c.id,
		"标题=" .. c.clean_title,
		"泳道=" .. c.lane,
		"当前优先级=" .. (c.priority or "0"),
	}
	if c.due then
		table.insert(parts, "截止=" .. c.due .. (if c.overdue_days > 0 then ("(逾期" .. tostring(c.overdue_days) .. "天)") else ""))
	end
	if c.scheduled then
		table.insert(parts, "计划=" .. c.scheduled)
	end
	if c.delay_days > 0 then
		table.insert(parts, "已停留=" .. tostring(c.delay_days) .. "天")
	end
	if #c.tags > 0 then
		local tg_list: { string } = {}
		for _, tg in ipairs(c.tags) do
			table.insert(tg_list, "#" .. tg)
		end
		table.insert(parts, "标签=" .. table.concat(tg_list, ","))
	end
	if c.agent_state then
		table.insert(parts, "Agent状态=" .. c.agent_state)
	end
	local snippet = extract_body_snippet(c.body, 120)
	if snippet then
		table.insert(parts, "备注=" .. snippet)
	end
	return table.concat(parts, " | ")
end

function board_ai.build_prompt(
	candidates: { board_model.CardProjection },
	today: string,
	project_name: string,
	custom_guidance: string?
): string
	local trimmed_guidance = if custom_guidance then text.trim(custom_guidance) else ""
	local lines: { string } = {
		"你是任务优先级规划助手。请根据任务的截止日期、计划日期、当前推进状态（泳道/Agent）、停留时长与任务语义重要性，为以下待办任务分配合理的优先级，并按重要性从高到低输出预览列表。",
		"",
		"项目: " .. project_name .. " | 今天日期: " .. today,
		"",
		"优先级 6 档定义（只能输出以下字符串值之一）：",
		'- "1": 1 - Highest（最高：今天/逾期硬截止、线上故障或阻塞发布、必须立刻推进）',
		'- "2": 2 - High（高：近期硬截止、核心业务交付、正在推进或等待人工决策的重要事项）',
		'- "3": 3 - Medium（中：常规计划推进、有明确价值但非立刻阻断的事项）',
		'- "4": 4 - Low（低：非紧急优化、调研、清理、可顺延事项）',
		'- "5": 5 - Lowest（最低：冰柜/有空再看）',
		'- "0": 0 - None（信息过少难以判断，保持无优先级）',
		"",
		"规则：",
		"1. 避免把所有任务都标成 1 或 2，请拉开梯队区分度（通常 1 档仅放最关键的少数几项）。",
		"2. 仅输出下面列表里存在的任务 ID，不要编造新 ID，也不要遗漏。",
		"3. items 数组按重要性从高到低排列用于预览展示（应用后仅写回优先级，同优先级内按看板固定规则排序）。",
		"4. 每条给出简短中文 reason（不超过 28 字）。",
	}
	if trimmed_guidance ~= "" then
		table.insert(lines, "5. 用户补充要求（最高优先遵循）：" .. trimmed_guidance)
	end

	table.insert(lines, "")
	table.insert(lines, "输出格式要求：只输出合法 JSON 对象，不要包含 Markdown 解释或多余前后缀：")
	table.insert(lines, '{"summary":"一句话总结整体分级思路","items":[{"id":"1","priority":"1","reason":"今天硬截止且阻塞下游"}]}')

	table.insert(lines, "")
	table.insert(lines, "待评估任务列表（共 " .. tostring(#candidates) .. " 条）：")
	for _, c in ipairs(candidates) do
		table.insert(lines, format_card_line_for_prompt(c))
	end

	return table.concat(lines, "\n")
end

function board_ai.build_omp_argv(omp_bin: string, prompt: string): { string }
	return {
		omp_bin,
		"-p",
		"--no-session",
		"--no-tools",
		"--no-extensions",
		"--no-skills",
		"--no-rules",
		"--no-context-files",
		"--no-title",
		"--no-lsp",
		"--no-pty",
		"--thinking",
		"low",
		prompt,
	}
end

-- 从模型输出中稳健提取最外层 JSON 对象（支持纯 JSON、```json 代码块或夹杂说明文本）。
local function extract_json_text(raw: string): string?
	if type(raw) ~= "string" then
		return nil
	end
	local trimmed = text.trim(raw)
	if trimmed == "" then
		return nil
	end

	-- 优先匹配 ```json ... ``` 或 ``` ... ``` 代码块
	local fenced = trimmed:match("```json%s*(.-)%s*```") or trimmed:match("```%s*(.-)%s*```")
	if fenced and text.trim(fenced) ~= "" then
		trimmed = text.trim(fenced)
	end

	-- 扫描首个完整配对的 `{ ... }`（跳过字符串字面量内的括号与转义字符）
	local start_idx = trimmed:find("{", 1, true)
	if not start_idx then
		return nil
	end
	local depth = 0
	local in_str = false
	local escaped = false
	for i = start_idx, #trimmed do
		local ch = trimmed:sub(i, i)
		if in_str then
			if escaped then
				escaped = false
			elseif ch == "\\" then
				escaped = true
			elseif ch == '"' then
				in_str = false
			end
		else
			if ch == '"' then
				in_str = true
			elseif ch == "{" then
				depth += 1
			elseif ch == "}" then
				depth -= 1
				if depth == 0 then
					return trimmed:sub(start_idx, i)
				end
			end
		end
	end
	return nil
end

local function normalize_entry_id(raw: any): string?
	if type(raw) == "string" then
		local trimmed = text.trim(raw)
		if trimmed ~= "" then
			return trimmed:lower()
		end
		return nil
	end
	if type(raw) == "number" and raw == raw and math.abs(raw) ~= math.huge and math.floor(raw) == raw then
		return tostring(raw)
	end
	return nil
end

local function parse_proposal_entry(
	entry: any,
	by_key: { [string]: board_model.CardProjection },
	seen: { [string]: boolean },
	next_rank: number
): AiProposalItem?
	if type(entry) ~= "table" then
		return nil
	end
	local id_key = normalize_entry_id(entry.id)
	if not id_key then
		return nil
	end
	local card = by_key[id_key]
	if not card or seen[id_key] then
		return nil
	end
	local prop_prio, prio_ok = normalize_priority_value(entry.priority)
	if not prio_ok then
		return nil
	end
	seen[id_key] = true
	local changed = (prop_prio ~= card.priority)
	local reason = if type(entry.reason) == "string"
		then text.trim((entry.reason:gsub("[\r\n]+", " ")))
		else ""
	return {
		id_key = id_key,
		id = card.id,
		clean_title = card.clean_title,
		current_priority = card.priority,
		proposed_priority = prop_prio,
		changed = changed,
		selected = changed,
		reason = reason,
		rank = next_rank,
	}
end

function board_ai.parse_response(
	stdout: string,
	candidates: { board_model.CardProjection },
	json_decode: (string) -> any
): (AiPrioritizePlan?, string?)
	local json_str = extract_json_text(stdout)
	if not json_str then
		return nil, "AI 返回中未找到合法 JSON 对象"
	end

	local ok_dec, decoded = pcall(json_decode, json_str)
	if not ok_dec or type(decoded) ~= "table" then
		return nil, "AI 返回的 JSON 解析失败"
	end

	local raw_items = if type(decoded.items) == "table" then decoded.items else nil
	if raw_items == nil then
		return nil, "AI 返回缺少 items 数组"
	end

	local by_key: { [string]: board_model.CardProjection } = {}
	for _, c in ipairs(candidates) do
		by_key[c.id_key] = c
	end

	local items: { AiProposalItem } = {}
	local seen: { [string]: boolean } = {}
	local changed_count = 0
	local rank = 0

	for _, entry in ipairs(raw_items) do
		local item = parse_proposal_entry(entry, by_key, seen, rank + 1)
		if item ~= nil then
			rank = item.rank
			if item.changed then
				changed_count += 1
			end
			table.insert(items, item)
		end
	end

	if #items == 0 then
		return nil, "AI 返回中未包含有效的候选任务 ID"
	end

	local summary: string? = nil
	if type(decoded.summary) == "string" then
		local s = text.trim((decoded.summary:gsub("[\r\n]+", " ")))
		if s ~= "" then
			summary = s
		end
	end

	return {
		items = items,
		changed_count = changed_count,
		total_count = #items,
		summary = summary,
	},
		nil
end

return board_ai
