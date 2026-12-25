--!strict
-- Layer 2: 任务正文内联元数据状态机（SM01：💬 Agent Session Link、🌿 Worktree Branch Marker 与 ⚠️ 警告 FIFO 消费）。

local const = require("./const")
local text = require("./text")

local task_body = {}

export type SessionLink = {
	session_id: string,
	title: string,
	worktree_branch: string?,
	line_index: number,
}

export type BodyMetadataModel = {
	notes: string,
	session_links: { SessionLink },
	unbound_branches: { string },
	missing_session_warnings: number,
}

export type BodyEvent =
	{ kind: "branch_added", branch: string }
	| { kind: "session_upserted", session_id: string, title: string?, worktree_branch: string? }
	| { kind: "session_removed", session_id: string }
	| { kind: "branch_removed", branch: string }
	| { kind: "missing_warning_added" }

local STANDALONE_BRANCH_PAT = "^%s*" .. const.BRANCH_EMOJI .. "%s+([^%s]+)%s*$"

-- 清理单行标题中的换行符与首尾空白
local function sanitize_inline_title(title: string?): string
	if not title then
		return ""
	end
	return text.trim((title:gsub("[\r\n]+", " ")))
end

-- 解析独立的 `🌿 <branch>` 行
local function parse_standalone_branch_line(line: string): string?
	local br = line:match(STANDALONE_BRANCH_PAT)
	if br and br ~= "" then
		return br
	end
	return nil
end

function task_body.split_body(body: string): { string }
	return text.split_lines(body)
end

-- 仅接受标准 UUID（8-4-4-4-12 hex）或 `<provider>:<id>` 形态，避免普通 `💬` 备注被误判为会话链接
local function is_valid_session_id_token(tok: string): boolean
	if tok:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil then
		return true
	end
	if tok:match("^[a-z][a-z0-9_%-]*:[A-Za-z0-9._%-]+$") ~= nil then
		return true
	end
	return false
end

-- 解析 `💬 <uuid|provider:id> [🌿 <branch>] [<title>]`
function task_body.parse_session_link_line(line: string): (string?, string?, string?)
	local after_chat = line:match("^%s*" .. const.CHAT_EMOJI .. "%s+(.+)$")
	if not after_chat then
		return nil, nil, nil
	end
	local sid, rest = after_chat:match("^([^%s]+)%s*(.*)$")
	if not sid or sid == "" or not is_valid_session_id_token(sid) then
		return nil, nil, nil
	end

	local remainder = text.trim(rest or "")
	local branch: string? = nil
	local title = remainder

	if text.starts_with(remainder, const.BRANCH_EMOJI) then
		local after_branch = text.trim(remainder:sub(#const.BRANCH_EMOJI + 1))
		local b_tok, b_rest = after_branch:match("^([^%s]+)%s*(.*)$")
		if b_tok and b_tok ~= "" then
			branch = b_tok
			title = text.trim(b_rest or "")
		end
	end

	return sid, title, branch
end

function task_body.format_session_link_line(
	session_id: string,
	title: string?,
	worktree_branch: string?
): string
	local parts: { string } = { const.CHAT_EMOJI, text.trim(session_id) }
	if worktree_branch and text.trim(worktree_branch) ~= "" then
		table.insert(parts, const.BRANCH_EMOJI)
		table.insert(parts, text.trim(worktree_branch))
	end
	local clean_t = sanitize_inline_title(title)
	if clean_t ~= "" then
		table.insert(parts, clean_t)
	end
	return table.concat(parts, " ")
end

function task_body.extract_session_links(body: string): { SessionLink }
	if body == "" or string.find(body, const.CHAT_EMOJI, 1, true) == nil then
		return {}
	end
	local links = task_body.extract_links_and_branches(body)
	return links
end

function task_body.is_session_missing_note_line(line: string): boolean
	local trimmed = text.trim(line)
	if trimmed == const.SESSION_MISSING_NOTE then
		return true
	end
	return trimmed:match("^" .. const.WARN_BASE_EMOJI .. ".*Agent Session ID not detected$") ~= nil
end

function task_body.is_standalone_branch_line(line: string): boolean
	return parse_standalone_branch_line(line) ~= nil
end

-- 仅提取独立的 `🌿 <branch>` 行
function task_body.extract_standalone_worktree_branches(body: string): { string }
	local branches: { string } = {}
	if body == "" then
		return branches
	end
	local seen: { [string]: boolean } = {}
	for _, line in ipairs(task_body.split_body(body)) do
		local br = parse_standalone_branch_line(line)
		if br and not seen[br] then
			seen[br] = true
			table.insert(branches, br)
		end
	end
	return branches
end

-- 提取正文中的所有 Worktree 分支（包括内联 `💬 <uuid> 🌿 <branch>` 与独立 `🌿 <branch>`）
function task_body.extract_worktree_branches(body: string): { string }
	local _, branches = task_body.extract_links_and_branches(body)
	return branches
end

-- 单趟按正文行顺序同时提取全部 SessionLink 与去重 Worktree 分支（保持内联与独立行原文顺序）
function task_body.extract_links_and_branches(body: string): ({ SessionLink }, { string })
	local links: { SessionLink } = {}
	local branches: { string } = {}
	if
		body == ""
		or (
			string.find(body, const.CHAT_EMOJI, 1, true) == nil
			and string.find(body, const.BRANCH_EMOJI, 1, true) == nil
		)
	then
		return links, branches
	end
	local seen_br: { [string]: boolean } = {}
	for idx, line in ipairs(task_body.split_body(body)) do
		local sid, title, inline_br = task_body.parse_session_link_line(line)
		local br: string? = nil
		if sid then
			table.insert(links, {
				session_id = sid,
				title = title or "",
				worktree_branch = inline_br,
				line_index = idx,
			})
			if inline_br and inline_br ~= "" then
				br = inline_br
			end
		else
			br = parse_standalone_branch_line(line)
		end
		if br and not seen_br[br] then
			seen_br[br] = true
			table.insert(branches, br)
		end
	end
	return links, branches
end

function task_body.parse_body_metadata(body: string): BodyMetadataModel
	if body == "" then
		return {
			notes = "",
			session_links = {},
			unbound_branches = {},
			missing_session_warnings = 0,
		}
	end

	local links: { SessionLink } = {}
	local branches: { string } = {}
	local seen_branches: { [string]: boolean } = {}
	local note_lines: { string } = {}
	local missing_warnings = 0

	for idx, line in ipairs(task_body.split_body(body)) do
		local sid, title, inline_br = task_body.parse_session_link_line(line)
		if sid then
			table.insert(links, {
				session_id = sid,
				title = title or "",
				worktree_branch = inline_br,
				line_index = idx,
			})
		else
			local br = parse_standalone_branch_line(line)
			if br then
				if not seen_branches[br] then
					seen_branches[br] = true
					table.insert(branches, br)
				end
			elseif task_body.is_session_missing_note_line(line) then
				missing_warnings += 1
			else
				table.insert(note_lines, line)
			end
		end
	end

	while #note_lines > 0 and text.trim(note_lines[#note_lines]) == "" do
		table.remove(note_lines)
	end

	return {
		notes = table.concat(note_lines, "\n"),
		session_links = links,
		unbound_branches = branches,
		missing_session_warnings = missing_warnings,
	}
end

local function apply_branch_added(model: BodyMetadataModel, raw_branch: string): boolean
	local trimmed = text.trim(raw_branch)
	if trimmed == "" then
		return false
	end
	for _, s in ipairs(model.session_links) do
		if s.worktree_branch == trimmed then
			return false
		end
	end
	for _, br in ipairs(model.unbound_branches) do
		if br == trimmed then
			return false
		end
	end
	table.insert(model.unbound_branches, trimmed)
	return true
end

local function apply_session_upserted(
	model: BodyMetadataModel,
	session_id: string,
	title: string?,
	worktree_branch: string?
): boolean
	local sid = text.trim(session_id)
	if sid == "" then
		return false
	end
	local target_key = sid:lower()
	local clean_title = sanitize_inline_title(title)
	local clean_branch: string? = if worktree_branch and text.trim(worktree_branch) ~= ""
		then text.trim(worktree_branch)
		else nil

	local updated = false
	for _, item in ipairs(model.session_links) do
		if item.session_id:lower() == target_key then
			if clean_title ~= "" then
				item.title = clean_title
			end
			if clean_branch ~= nil then
				item.worktree_branch = clean_branch
			end
			clean_branch = item.worktree_branch
			updated = true
			break
		end
	end

	-- 当存在绑定分支时，吸收正文中同名的独立 `🌿 <clean_branch>` 行
	if clean_branch then
		for i = #model.unbound_branches, 1, -1 do
			if model.unbound_branches[i] == clean_branch then
				table.remove(model.unbound_branches, i)
			end
		end
	end

	-- 新增会话链接时按 FIFO 至多消费一条缺失会话警告
	if not updated then
		if (model.missing_session_warnings or 0) > 0 then
			model.missing_session_warnings = (model.missing_session_warnings or 0) - 1
		end
		table.insert(model.session_links, {
			session_id = sid,
			title = clean_title,
			worktree_branch = clean_branch,
			line_index = #model.session_links + 1,
		})
	end
	return true
end

local function apply_session_removed(model: BodyMetadataModel, session_id: string): boolean
	local target_key = text.trim(session_id):lower()
	local removed = false
	local orphaned_branches: { string } = {}
	for i = #model.session_links, 1, -1 do
		local link = model.session_links[i]
		if link.session_id:lower() == target_key then
			if type(link.worktree_branch) == "string" and text.trim(link.worktree_branch) ~= "" then
				table.insert(orphaned_branches, text.trim(link.worktree_branch))
			end
			table.remove(model.session_links, i)
			removed = true
		end
	end
	-- SM06 守卫：解绑携带 Worktree 分支的会话时，若无其他会话或独立行引用该分支，自动降级保留为独立 `🌿 <branch>` 行
	for _, br in ipairs(orphaned_branches) do
		local still_referenced = false
		for _, link in ipairs(model.session_links) do
			if link.worktree_branch == br then
				still_referenced = true
				break
			end
		end
		if not still_referenced then
			for _, ub in ipairs(model.unbound_branches) do
				if ub == br then
					still_referenced = true
					break
				end
			end
		end
		if not still_referenced then
			table.insert(model.unbound_branches, br)
		end
	end
	return removed
end

local function apply_branch_removed(model: BodyMetadataModel, raw_branch: string): boolean
	local target = text.trim(raw_branch)
	if target == "" then
		return false
	end
	local changed = false
	-- 将内联 `💬 <uuid> 🌿 <branch>` 降级为 `💬 <uuid> [<title>]`
	for _, s in ipairs(model.session_links) do
		if s.worktree_branch == target then
			s.worktree_branch = nil
			changed = true
		end
	end
	-- 移除匹配的独立 `🌿 <branch>` 行
	for i = #model.unbound_branches, 1, -1 do
		if model.unbound_branches[i] == target then
			table.remove(model.unbound_branches, i)
			changed = true
		end
	end
	return changed
end

function task_body.apply_body_event(model: BodyMetadataModel, ev: BodyEvent): boolean
	if ev.kind == "missing_warning_added" then
		model.missing_session_warnings = (model.missing_session_warnings or 0) + 1
		return true
	elseif ev.kind == "branch_added" then
		return apply_branch_added(model, ev.branch)
	elseif ev.kind == "session_upserted" then
		return apply_session_upserted(model, ev.session_id, ev.title, ev.worktree_branch)
	elseif ev.kind == "session_removed" then
		return apply_session_removed(model, ev.session_id)
	elseif ev.kind == "branch_removed" then
		return apply_branch_removed(model, ev.branch)
	end
	return false
end

-- 规范化非 Callout 备注文本：统一换行并折叠纯空行/空白行，使内存渲染、写盘结果与 CAS 基线保持严格一致。
function task_body.normalize_notes(notes: string?): string
	if not notes or notes == "" then
		return ""
	end
	local kept: { string } = {}
	for _, l in ipairs(task_body.split_body(notes)) do
		if text.trim(l) ~= "" then
			table.insert(kept, l)
		end
	end
	return table.concat(kept, "\n")
end

function task_body.render_body_metadata(model: BodyMetadataModel): string
	local out_lines: { string } = {}
	local clean_notes = task_body.normalize_notes(model.notes)
	if clean_notes ~= "" then
		for _, l in ipairs(task_body.split_body(clean_notes)) do
			table.insert(out_lines, l)
		end
	end
	for _, s in ipairs(model.session_links) do
		table.insert(out_lines, task_body.format_session_link_line(s.session_id, s.title, s.worktree_branch))
	end
	for _, br in ipairs(model.unbound_branches) do
		local trimmed = text.trim(br)
		if trimmed ~= "" then
			table.insert(out_lines, const.BRANCH_EMOJI .. " " .. trimmed)
		end
	end
	local warns = model.missing_session_warnings or 0
	for _ = 1, warns do
		table.insert(out_lines, const.SESSION_MISSING_NOTE)
	end
	return table.concat(out_lines, "\n")
end

function task_body.append_session_missing_note(body: string): string
	local model = task_body.parse_body_metadata(body)
	task_body.apply_body_event(model, { kind = "missing_warning_added" })
	return task_body.render_body_metadata(model)
end

function task_body.append_or_update_session_link(
	body: string,
	session_id: string,
	title: string?,
	worktree_branch: string?
): string
	local model = task_body.parse_body_metadata(body)
	task_body.apply_body_event(model, {
		kind = "session_upserted",
		session_id = session_id,
		title = title,
		worktree_branch = worktree_branch,
	})
	return task_body.render_body_metadata(model)
end

function task_body.replace_session_link_id(
	body: string,
	old_session_id: string,
	new_session_id: string,
	new_title: string?,
	overwrite_title: boolean?
): (string, boolean)
	if body == "" then
		return "", false
	end
	local old_sid = text.trim(old_session_id)
	local new_sid = text.trim(new_session_id)
	if old_sid == "" or new_sid == "" then
		return body, false
	end
	local old_key = old_sid:lower()
	local new_key = new_sid:lower()
	if old_key == new_key then
		return body, false
	end

	local model = task_body.parse_body_metadata(body)
	for _, item in ipairs(model.session_links) do
		if item.session_id:lower() == new_key then
			return body, false
		end
	end

	local clean_title = sanitize_inline_title(new_title)
	local replaced = false
	for _, item in ipairs(model.session_links) do
		if item.session_id:lower() == old_key then
			item.session_id = new_sid
			if overwrite_title == true then
				item.title = clean_title
			elseif item.title == "" and clean_title ~= "" then
				item.title = clean_title
			end
			replaced = true
			break
		end
	end
	if not replaced then
		return body, false
	end
	return task_body.render_body_metadata(model), true
end

function task_body.remove_session_link_from_body(body: string, session_id: string): (string, boolean)
	if body == "" then
		return "", false
	end
	local model = task_body.parse_body_metadata(body)
	local changed = task_body.apply_body_event(model, {
		kind = "session_removed",
		session_id = session_id,
	})
	return task_body.render_body_metadata(model), changed
end

function task_body.append_worktree_branch_to_body(body: string, branch: string): string
	local model = task_body.parse_body_metadata(body)
	task_body.apply_body_event(model, {
		kind = "branch_added",
		branch = branch,
	})
	return task_body.render_body_metadata(model)
end

-- 当 Done 泳道完成 Worktree 清理时，剥离内联 `🌿 <branch>` 并移除独立 `🌿 <branch>` 行
function task_body.remove_worktree_branch_from_body(body: string, branch: string): (string, boolean)
	if body == "" then
		return "", false
	end
	local model = task_body.parse_body_metadata(body)
	local changed = task_body.apply_body_event(model, {
		kind = "branch_removed",
		branch = branch,
	})
	return task_body.render_body_metadata(model), changed
end

-- 将 `from_body` 中缺失的 `💬` 会话链接（及更完整的标题/分支信息）合并进 `base_body`
function task_body.merge_missing_session_links(base_body: string, from_body: string): string
	local merged = base_body
	local by_key: { [string]: SessionLink } = {}
	for _, l in ipairs(task_body.extract_session_links(merged)) do
		by_key[l.session_id:lower()] = l
	end
	for _, l in ipairs(task_body.extract_session_links(from_body)) do
		local ex = by_key[l.session_id:lower()]
		if not ex then
			merged = task_body.append_or_update_session_link(merged, l.session_id, l.title, l.worktree_branch)
		elseif (ex.title == "" and l.title ~= "") or (ex.worktree_branch == nil and l.worktree_branch ~= nil) then
			merged = task_body.append_or_update_session_link(
				merged,
				l.session_id,
				if ex.title ~= "" then ex.title else l.title,
				ex.worktree_branch or l.worktree_branch
			)
		end
	end
	return merged
end

-- 将 `from_body` 中缺失的独立 `🌿 <branch>` 行合并进 `base_body`
function task_body.merge_missing_worktree_branches(base_body: string, from_body: string): string
	local merged = base_body
	for _, br in ipairs(task_body.extract_standalone_worktree_branches(from_body)) do
		merged = task_body.append_worktree_branch_to_body(merged, br)
	end
	return merged
end

-- 裁掉首尾纯空白行，保留正文内部段落空行与相对缩进
local function trim_blank_edge_lines(raw: string): string
	if raw == "" then
		return ""
	end
	local lines = task_body.split_body(raw)
	local first = 1
	while first <= #lines and text.trim(lines[first]) == "" do
		first += 1
	end
	local last = #lines
	while last >= first and text.trim(lines[last]) == "" do
		last -= 1
	end
	if first > last then
		return ""
	end
	if first == 1 and last == #lines then
		return raw
	end
	local out: { string } = {}
	for i = first, last do
		table.insert(out, lines[i])
	end
	return table.concat(out, "\n")
end

-- 复用 SM01 正文解析剥离 `💬`/`🌿`/`⚠️` 元数据后，将任务标题与用户正文确定性拼装为 Agent 提示词
function task_body.compose_agent_prompt(clean_title: string?, body: string?): string
	local title = text.trim(clean_title or "")
	local parsed = task_body.parse_body_metadata(body or "")
	local notes = trim_blank_edge_lines(parsed.notes)
	if title ~= "" and notes ~= "" then
		return title .. "\n\n" .. notes
	elseif title ~= "" then
		return title
	end
	return notes
end

return task_body
