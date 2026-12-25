--!strict
-- Layer 4: Host 侧看板的跨优先级拖放源笔记直写与日期直写模块。
-- 同 Host VM 直调 `sync_host` 原子写回外部源笔记。

local const = require("../domain/const")
local host_sync = require("./board_host_sync")
local board_model = require("../domain/board_model")
local task_format = require("../domain/task_format")
local text = require("../domain/text")

type BlockState = host_sync.BlockState

local M = {}

local function extract_card_id_from_node_id(node_id: string?): string?
	if type(node_id) ~= "string" or node_id == "" then
		return nil
	end
	local leaf = node_id:match("([^%.]+)$") or node_id
	local prefixed = leaf:match("^card%-(.+)$")
	return if prefixed and prefixed ~= "" then prefixed:lower() else nil
end

local function extract_priority_group_id_from_node_id(node_id: string?): string?
	if type(node_id) ~= "string" or node_id == "" then
		return nil
	end
	local fallback_gid: string? = nil
	for seg in node_id:gmatch("[^%.]+") do
		if seg:sub(1, 8) == "pl-done-" then
			local gid = seg:sub(9)
			if board_model.is_valid_priority_group_id(gid) then
				return gid
			end
		elseif seg:sub(1, 3) == "pl-" then
			local gid = seg:sub(4)
			if board_model.is_valid_priority_group_id(gid) then
				return gid
			end
		elseif seg:sub(1, 3) == "pg-" then
			local gid = seg:sub(4)
			if board_model.is_valid_priority_group_id(gid) then
				fallback_gid = gid
			end
		end
	end
	return fallback_gid
end

local function extract_date_bucket_and_priority_from_node_id(node_id: string?): (string?, string?)
	if type(node_id) ~= "string" or node_id == "" then
		return nil, nil
	end
	local bucket_key: string? = nil
	local prio_gid: string? = nil
	for seg in node_id:gmatch("[^%.]+") do
		if seg:sub(1, 7) == "bucket-" then
			local bk = seg:sub(8)
			if board_model.DATE_BUCKET_KEYS[bk] then
				bucket_key = bk
			end
		elseif seg:sub(1, 8) == "dl-done-" then
			local bk, gid = seg:sub(9):match("^(.+)%-(p[0-5])$")
			if bk and gid and board_model.DATE_BUCKET_KEYS[bk] and board_model.is_valid_priority_group_id(gid) then
				bucket_key = bk
				prio_gid = gid
			end
		elseif seg:sub(1, 3) == "dl-" or seg:sub(1, 3) == "sg-" then
			local bk, gid = seg:sub(4):match("^(.+)%-(p[0-5])$")
			if bk and gid and board_model.DATE_BUCKET_KEYS[bk] and board_model.is_valid_priority_group_id(gid) then
				bucket_key = bk
				prio_gid = gid
			end
		end
	end
	return bucket_key, prio_gid
end

local function extract_tag_group_and_priority_from_node_id(node_id: string?): (string?, string?)
	if type(node_id) ~= "string" or node_id == "" then
		return nil, nil
	end
	local exact_token: string? = nil
	local group_key: string? = nil
	local prio_gid: string? = nil

	-- 第一遍：优先从外层 tg-<token> 获取精确标签 token（避免标签名本身以 -p[0-5] 结尾时误拆分）。
	for seg in node_id:gmatch("[^%.]+") do
		if seg:sub(1, 3) == "tg-" then
			local tok = seg:sub(4)
			local decoded = board_model.decode_tag_node_token(tok)
			if decoded ~= nil then
				exact_token = tok
				group_key = decoded
			end
		end
	end

	-- 第二遍：提取子组优先级（tsg-/tl-/tl-done-），并在缺少 tg- 段时回退提取 group_key。
	for seg in node_id:gmatch("[^%.]+") do
		local rest: string? = nil
		if seg:sub(1, 8) == "tl-done-" then
			rest = seg:sub(9)
		elseif seg:sub(1, 4) == "tsg-" then
			rest = seg:sub(5)
		elseif seg:sub(1, 3) == "tl-" then
			rest = seg:sub(4)
		end
		if rest ~= nil and rest ~= "" then
			if exact_token ~= nil then
				local prefix = exact_token .. "-"
				if rest:sub(1, #prefix) == prefix then
					local candidate_gid = rest:sub(#prefix + 1)
					if board_model.is_valid_priority_group_id(candidate_gid) then
						prio_gid = candidate_gid
					end
				end
			else
				local tok, gid = rest:match("^(.+)%-(p[0-5])$")
				if tok and gid and board_model.is_valid_priority_group_id(gid) then
					local decoded = board_model.decode_tag_node_token(tok)
					if decoded ~= nil then
						group_key = decoded
						prio_gid = gid
					end
				else
					local decoded = board_model.decode_tag_node_token(rest)
					if decoded ~= nil then
						group_key = decoded
					end
				end
			end
		end
	end

	return group_key, prio_gid
end

local function apply_priority_action(st: BlockState, cx: BlockCx, id_key: string, prio_spec: string)
	local is_clear = (prio_spec == "clear" or prio_spec == "__clear__" or prio_spec == "")
	local res = host_sync.mutate_card_direct(st, id_key, {
		priority = if is_clear then false else prio_spec,
	})
	host_sync.reload_from_memory(st, true)
	if not res.ok then
		host_sync.send_toast(st, cx, "error", id_key:upper() .. " 优先级更新失败", tostring(res.err or "写回失败"))
		host_sync.compute_projection(st)
		cx:render()
		return
	end

	host_sync.compute_projection(st)
	host_sync.sync_peers_after_board_change(st)
	cx:render()
end

local function needs_priority_writeback(st: BlockState, dragged: string, target_gid: string): boolean
	local proj = st.projection or host_sync.compute_projection(st)
	local cur_card = proj.cards_by_key[dragged]
	if not cur_card then
		return false
	end
	if cur_card.priority_group_id ~= target_gid then
		return true
	end
	local disk_prio, found = host_sync.read_task_priority(st.src_map, dragged)
	return found and board_model.priority_to_group_id(disk_prio) ~= target_gid
end

local function drop_on_priority_group(st: BlockState, cx: BlockCx, target_gid: string, dragged: string)
	if needs_priority_writeback(st, dragged, target_gid) then
		local pspec = board_model.group_id_to_priority_spec(target_gid)
		if pspec then
			apply_priority_action(st, cx, dragged, pspec)
		end
	end
end

function M.handle_drop_priority(st: BlockState, ev: UiEvent, cx: BlockCx)
	local target_gid = extract_priority_group_id_from_node_id(ev.id)
	local dragged = extract_card_id_from_node_id(ev.item)
	if target_gid and dragged then
		drop_on_priority_group(st, cx, target_gid, dragged)
	end
end

local function build_priority_move_option(target_gid: string): host_sync.DropMoveOption?
	local def = board_model.priority_group_def(target_gid)
	if def == nil then
		return nil
	end
	return {
		id = "priority",
		label = "改为 " .. def.short_label,
		detail = "改写优先级为 " .. def.title,
		priority_gid = target_gid,
	}
end

local function open_merge_confirm_modal(
	st: BlockState,
	cx: BlockCx,
	source_id_key: string,
	target_id_key: string,
	move_options: { host_sync.DropMoveOption }?
)
	if source_id_key == target_id_key then
		return
	end
	local proj = st.projection or host_sync.compute_projection(st)
	if
		(st.src_map[source_id_key] == nil and proj.cards_by_key[source_id_key] == nil)
		or (st.src_map[target_id_key] == nil and proj.cards_by_key[target_id_key] == nil)
	then
		return
	end
	st.active_modal = {
		kind = "merge_confirm",
		source_id_key = source_id_key,
		target_id_key = target_id_key,
		move_options = if move_options ~= nil and #move_options > 0 then move_options else nil,
	}
	cx:render()
end

function M.handle_drop_card(st: BlockState, ev: UiEvent, cx: BlockCx)
	local dragged = extract_card_id_from_node_id(ev.item)
	local target_card = extract_card_id_from_node_id(ev.id)
	local target_gid = extract_priority_group_id_from_node_id(ev.id)
	if not dragged or not target_card or dragged == target_card then
		return
	end
	-- 跨优先级组直接移入目标分组，仅同组触发合并确认。
	if target_gid ~= nil and needs_priority_writeback(st, dragged, target_gid) then
		drop_on_priority_group(st, cx, target_gid, dragged)
		return
	end
	open_merge_confirm_modal(st, cx, dragged, target_card)
end

-- 日期视图同栏内跨优先级子组拖放：仅改写优先级（禁止跨不同日期栏误改）。
function M.handle_drop_date_priority(st: BlockState, ev: UiEvent, cx: BlockCx)
	local dst_bucket, dst_gid = extract_date_bucket_and_priority_from_node_id(ev.id)
	local src_bucket, _ = extract_date_bucket_and_priority_from_node_id(ev.item)
	local dragged = extract_card_id_from_node_id(ev.item)
	if dst_bucket and dst_gid and dragged and src_bucket == dst_bucket then
		drop_on_priority_group(st, cx, dst_gid, dragged)
	end
end

function M.handle_drop_date_card(st: BlockState, ev: UiEvent, cx: BlockCx)
	local dragged = extract_card_id_from_node_id(ev.item)
	local target_card = extract_card_id_from_node_id(ev.id)
	local dst_bucket, dst_gid = extract_date_bucket_and_priority_from_node_id(ev.id)
	local src_bucket, _ = extract_date_bucket_and_priority_from_node_id(ev.item)
	if not dragged or not target_card or dragged == target_card then
		return
	end
	-- 日期视图禁止跨日期栏拖拽；同日期栏内跨优先级子组拖到卡片弹窗选择「改写优先级」或「合并」，同子组直接弹合并确认。
	if src_bucket == nil or dst_bucket == nil or src_bucket ~= dst_bucket then
		return
	end
	local move_options: { host_sync.DropMoveOption }? = nil
	if dst_gid ~= nil and needs_priority_writeback(st, dragged, dst_gid) then
		local opt = build_priority_move_option(dst_gid)
		if opt ~= nil then
			move_options = { opt }
		end
	end
	open_merge_confirm_modal(st, cx, dragged, target_card, move_options)
end

local function apply_tags_patch_action(st: BlockState, cx: BlockCx, id_key: string, patch: { [string]: any })
	local res = host_sync.mutate_card_direct(st, id_key, patch :: any)
	host_sync.reload_from_memory(st, true)
	if not res.ok then
		host_sync.send_toast(st, cx, "error", id_key:upper() .. " 标签更新失败", tostring(res.err or "写回失败"))
		host_sync.compute_projection(st)
		cx:render()
		return
	end

	host_sync.compute_projection(st)
	host_sync.sync_peers_after_board_change(st)
	cx:render()
end

local function drop_on_tag_group(
	st: BlockState,
	cx: BlockCx,
	src_group_key: string,
	dst_group_key: string,
	dragged: string
)
	if src_group_key == dst_group_key then
		return
	end
	local proj = st.projection or host_sync.compute_projection(st)
	if st.src_map[dragged] == nil and proj.cards_by_key[dragged] == nil then
		return
	end
	local prefix_len = #board_model.TAG_GROUP_KEY_PREFIX
	local src_tag: string? = if src_group_key == board_model.UNTAGGED_GROUP_KEY
		then nil
		else src_group_key:sub(prefix_len + 1)
	local dst_lower: string? = if dst_group_key == board_model.UNTAGGED_GROUP_KEY
		then nil
		else dst_group_key:sub(prefix_len + 1)
	local dst_group = proj.tag_groups_by_key[dst_group_key]
	local dst_tag: string? = if dst_lower ~= nil
		then (if dst_group ~= nil and type(dst_group.tag) == "string" and dst_group.tag ~= ""
			then dst_group.tag
			else dst_lower)
		else nil

	local patch: { [string]: any } = {}
	if src_tag ~= nil then
		patch.tags_remove = { src_tag }
	end
	if dst_tag ~= nil then
		patch.tags_add = { dst_tag }
	end
	if patch.tags_remove == nil and patch.tags_add == nil then
		return
	end
	apply_tags_patch_action(st, cx, dragged, patch)
end

function M.handle_drop_tag(st: BlockState, ev: UiEvent, cx: BlockCx)
	local src_group_key, _ = extract_tag_group_and_priority_from_node_id(ev.item)
	local dst_group_key, dst_gid = extract_tag_group_and_priority_from_node_id(ev.id)
	local dragged = extract_card_id_from_node_id(ev.item)
	if not src_group_key or not dst_group_key or not dragged then
		return
	end
	if src_group_key == dst_group_key then
		-- 同标签组内拖到另一优先级子组空白区：直接改写优先级。
		if dst_gid ~= nil then
			drop_on_priority_group(st, cx, dst_gid, dragged)
		end
		return
	end
	-- 跨标签组直接移入目标标签组（仅修改标签，保留原优先级）。
	drop_on_tag_group(st, cx, src_group_key, dst_group_key, dragged)
end

function M.handle_drop_tag_card(st: BlockState, ev: UiEvent, cx: BlockCx)
	local src_group_key, _ = extract_tag_group_and_priority_from_node_id(ev.item)
	local dst_group_key, dst_gid = extract_tag_group_and_priority_from_node_id(ev.id)
	local dragged = extract_card_id_from_node_id(ev.item)
	local target_card = extract_card_id_from_node_id(ev.id)
	if not dragged or not target_card then
		return
	end
	-- 跨标签组直接移入目标标签组（含多标签卡片落到自身另一实例）。
	if src_group_key ~= nil and dst_group_key ~= nil and src_group_key ~= dst_group_key then
		drop_on_tag_group(st, cx, src_group_key, dst_group_key, dragged)
		return
	end
	if dragged == target_card then
		return
	end
	-- 同标签组内跨优先级子组拖到卡片：弹窗选择「改写优先级」或「合并」；同子组直接弹合并确认。
	local move_options: { host_sync.DropMoveOption }? = nil
	if dst_gid ~= nil and needs_priority_writeback(st, dragged, dst_gid) then
		local opt = build_priority_move_option(dst_gid)
		if opt ~= nil then
			move_options = { opt }
		end
	end
	open_merge_confirm_modal(st, cx, dragged, target_card, move_options)
end

-- 构造合并确认 / 跨子组拖放选择弹窗视图模型
function M.build_merge_confirm_ui_state(st: BlockState, proj: board_model.BoardProjection): any?
	local modal = st.active_modal
	if modal == nil or modal.kind ~= "merge_confirm" then
		return nil
	end
	local sk = modal.source_id_key
	local tk = modal.target_id_key
	local src_task = st.src_map[sk]
	local src_card = proj.cards_by_key[sk]
	local source_id = if src_task and src_task.id then src_task.id elseif src_card then src_card.id else sk:upper()
	local source_title = if src_task then src_task.clean_title elseif src_card then src_card.clean_title else ""

	local move_options_ui: { { id: string, label: string, detail: string } }? = nil
	if modal.move_options ~= nil and #modal.move_options > 0 then
		move_options_ui = {}
		for _, opt in ipairs(modal.move_options) do
			table.insert(move_options_ui :: any, {
				id = opt.id,
				label = opt.label,
				detail = opt.detail,
			})
		end
	end

	local tgt_task = st.src_map[tk]
	local tgt_card = proj.cards_by_key[tk]

	local target_id = if tgt_task and tgt_task.id then tgt_task.id elseif tgt_card then tgt_card.id else tk:upper()
	local target_title = if tgt_task then tgt_task.clean_title elseif tgt_card then tgt_card.clean_title else ""
	local callout_blocked = (tgt_task ~= nil and tgt_task.has_callout == true)

	local summary_items: { string } = {}
	local src_body = if src_task then src_task.body else ""
	local tgt_body = if tgt_task then tgt_task.body else ""
	local src_meta = task_format.parse_body_metadata(src_body)
	if text.trim(src_meta.notes) ~= "" then
		table.insert(summary_items, "将 " .. source_id .. " 的标题与备注追加到 " .. target_id .. " 正文")
	else
		table.insert(summary_items, "将 " .. source_id .. " 的标题追加到 " .. target_id .. " 正文")
	end

	-- 统计新增标签数
	local tgt_tags_seen: { [string]: boolean } = {}
	for _, t in ipairs(if tgt_task then tgt_task.tags elseif tgt_card then tgt_card.tags else {}) do
		tgt_tags_seen[t:lower()] = true
	end
	local new_tag_count = 0
	for _, t in ipairs(if src_task then src_task.tags elseif src_card then src_card.tags else {}) do
		if not tgt_tags_seen[t:lower()] then
			tgt_tags_seen[t:lower()] = true
			new_tag_count += 1
		end
	end
	if new_tag_count > 0 then
		table.insert(summary_items, string.format("合并 %d 个新标签", new_tag_count))
	end

	-- 统计迁移会话与分支数
	local tgt_sids: { [string]: boolean } = {}
	for _, l in ipairs(task_format.extract_session_links(tgt_body)) do
		tgt_sids[l.session_id:lower()] = true
	end
	local new_session_count = 0
	for _, l in ipairs(task_format.extract_session_links(src_body)) do
		if not tgt_sids[l.session_id:lower()] then
			tgt_sids[l.session_id:lower()] = true
			new_session_count += 1
		end
	end
	if new_session_count > 0 then
		table.insert(summary_items, string.format("迁移 %d 条 Agent 会话链接", new_session_count))
	end

	local tgt_branches: { [string]: boolean } = {}
	for _, br in ipairs(task_format.extract_worktree_branches(tgt_body)) do
		tgt_branches[br] = true
	end
	local new_branch_count = 0
	for _, br in ipairs(task_format.extract_worktree_branches(src_body)) do
		if not tgt_branches[br] then
			tgt_branches[br] = true
			new_branch_count += 1
		end
	end
	if new_branch_count > 0 then
		table.insert(summary_items, string.format("迁移 %d 个 Worktree 分支标记", new_branch_count))
	end

	-- 统计补缺标量属性
	local fill_fields: { string } = {}
	if src_task ~= nil and tgt_task ~= nil then
		if tgt_task.priority == nil and src_task.priority ~= nil then
			table.insert(fill_fields, "优先级")
		end
		if tgt_task.due == nil and src_task.due ~= nil then
			table.insert(fill_fields, "截止日期")
		end
		if tgt_task.scheduled == nil and src_task.scheduled ~= nil then
			table.insert(fill_fields, "计划日期")
		end
		if tgt_task.start_date == nil and src_task.start_date ~= nil then
			table.insert(fill_fields, "开始日期")
		end
	end
	if #fill_fields > 0 then
		table.insert(summary_items, "补齐缺失属性：" .. table.concat(fill_fields, "、"))
	end

	return {
		source_id_key = sk,
		source_id = source_id,
		source_title = source_title,
		target_id_key = tk,
		target_id = target_id,
		target_title = target_title,
		summary_items = summary_items,
		callout_blocked = callout_blocked,
		move_options = move_options_ui,
	}
end

function M.confirm_drop_move(st: BlockState, cx: BlockCx, option_id: string)
	local modal = st.active_modal
	if modal == nil or modal.kind ~= "merge_confirm" or modal.move_options == nil then
		return
	end
	local chosen: host_sync.DropMoveOption? = nil
	for _, opt in ipairs(modal.move_options) do
		if opt.id == option_id then
			chosen = opt
			break
		end
	end
	if chosen == nil then
		return
	end
	local sk = modal.source_id_key
	st.active_modal = nil
	drop_on_priority_group(st, cx, chosen.priority_gid, sk)
end

function M.confirm_merge_cards(st: BlockState, cx: BlockCx)
	local modal = st.active_modal
	if modal == nil or modal.kind ~= "merge_confirm" then
		return
	end
	local sk = modal.source_id_key
	local tk = modal.target_id_key
	st.active_modal = nil

	local tgt_task = st.src_map[tk]
	if tgt_task ~= nil and tgt_task.has_callout == true then
		host_sync.send_toast(st, cx, "error", "无法合并任务", "引用/Callout 任务不支持缩进正文，无法作为合并目标。")
		cx:render()
		return
	end

	local res = host_sync.merge_cards_direct(st, sk, tk)
	host_sync.reload_from_memory(st, true)
	host_sync.compute_projection(st)
	if res.ok then
		st.selected_id = tk
		st.selection_cleared = false
		host_sync.sync_pane_selection_kv(st, false)
		host_sync.sync_peers_after_board_change(st)
		local src_lbl = res.source_label or sk:upper()
		local tgt_lbl = res.target_label or tk:upper()
		host_sync.send_toast(st, cx, "success", string.format("已将 %s 合并至 %s", src_lbl, tgt_lbl), "")
	else
		if res.partial_delete_failed == true then
			st.selected_id = tk
			st.selection_cleared = false
			host_sync.sync_pane_selection_kv(st, false)
			host_sync.sync_peers_after_board_change(st)
		end
		host_sync.send_toast(st, cx, "error", "合并任务失败", tostring(res.err or "写回失败"))
	end
	cx:render()
end


-- 日期写回辅助函数
local function resolve_offset_date(offset_spec: string): string
	if offset_spec == "clear" then
		return "__clear__"
	end
	return board_model.offset_iso_date(host_sync.today_iso(), tonumber(offset_spec) or 0)
end

local function apply_date_mutation(
	st: BlockState,
	cx: BlockCx,
	id_key: string,
	kind: "due" | "sched" | "start",
	date_val: string
)
	local label = if kind == "due"
		then "截止日期"
		elseif kind == "sched" then "计划日期"
		else "开始日期"
	local field_val: string | false = if date_val == "__clear__" then false else date_val
	local patch: any = if kind == "due"
		then { due = field_val }
		elseif kind == "sched" then { scheduled = field_val }
		else { start_date = field_val }

	local res = host_sync.mutate_card_direct(st, id_key, patch)
	host_sync.reload_from_memory(st, true)
	if not res.ok then
		host_sync.send_toast(st, cx, "error", id_key:upper() .. " " .. label .. "更新失败", tostring(res.err or "写回失败"))
	else
		host_sync.sync_peers_after_board_change(st)
	end
	cx:render()
end

function M.apply_scheduled_action(st: BlockState, cx: BlockCx, id_key: string, offset_spec: string)
	apply_date_mutation(st, cx, id_key, "sched", resolve_offset_date(offset_spec))
end

function M.apply_due_action(st: BlockState, cx: BlockCx, id_key: string, offset_spec: string)
	apply_date_mutation(st, cx, id_key, "due", resolve_offset_date(offset_spec))
end

function M.apply_start_action(st: BlockState, cx: BlockCx, id_key: string, offset_spec: string)
	apply_date_mutation(st, cx, id_key, "start", resolve_offset_date(offset_spec))
end

function M.apply_iso_date_action(
	st: BlockState,
	cx: BlockCx,
	id_key: string,
	kind: "due" | "sched" | "start",
	iso_date: string
)
	apply_date_mutation(st, cx, id_key, kind, iso_date)
end

-- 卡片级泳道直写（仅允许切换至 4 个活跃泳道，含从 Done 重开 Reopen；严禁绕过 complete-task 直接切入 Done）。
function M.apply_lane_action(st: BlockState, cx: BlockCx, id_key: string, target_lane: string)
	if const.ACTIVE_LANES_SET[target_lane] ~= true then
		return
	end
	local res = host_sync.mutate_card_direct(st, id_key, { lane = target_lane })
	host_sync.reload_from_memory(st, true)
	if not res.ok then
		host_sync.send_toast(st, cx, "error", id_key:upper() .. " 泳道更新失败", tostring(res.err or "写回失败"))
	else
		host_sync.sync_peers_after_board_change(st)
	end
	cx:render()
end

return M
