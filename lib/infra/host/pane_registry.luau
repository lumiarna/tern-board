--!strict
-- Layer 4 (COLA infra/host): 宿主 Agent Pane / Tab 颜色运行时注册表容器（零全局 `tern` 耦合，支持多实例隔离）。

local pane_registry = {}

export type PaneRegistry = {
	live_panes: { [string]: number }, -- lowercased session UUID -> pane id
	pane_session_ids: { [number]: string }, -- pane id -> lowercased session UUID
	linked_task_by_pane: { [number]: string }, -- pane id -> task ID its session is linked to
	omp_agent_panes: { [number]: boolean }, -- pane id -> true (omp) / false (non-omp)
	managed_tab_colors: { [number]: string }, -- tab id -> last TabColor applied by this plugin
	pending_bind_until_ms: { [number]: number }, -- pane id -> 启动恢复预绑定宽限截止时间（ms）
	bind_agent_pane: (self: PaneRegistry, session_id: string, pane_id: number) -> (),
	unbind_agent_pane_by_pane: (self: PaneRegistry, pane_id: number) -> (),
	set_pane_session_id: (self: PaneRegistry, pane_id: number, session_id: string?) -> (),
	set_pane_linked_task: (self: PaneRegistry, pane_id: number, task_id: string?) -> (),
	mark_pending_session_bind: (self: PaneRegistry, pane_id: number, until_ms: number) -> (),
	clear_pending_session_bind: (self: PaneRegistry, pane_id: number) -> (),
	has_pending_session_bind: (self: PaneRegistry, pane_id: number, now_ms: number) -> boolean,
	resolve_live_agent_pane: (self: PaneRegistry, session_id: string, is_pane_alive: (number) -> boolean) -> number?,
	clear_omp_agent_pane: (self: PaneRegistry, pane_id: number) -> (),
	reset: (self: PaneRegistry) -> (),
}

local function bind_agent_pane(self: PaneRegistry, session_id: string, pane_id: number)
	local key = session_id:lower()
	local prev_sid = self.pane_session_ids[pane_id]
	if prev_sid ~= nil and prev_sid ~= key and self.live_panes[prev_sid] == pane_id then
		self.live_panes[prev_sid] = nil
	end
	self.live_panes[key] = pane_id
	self.pane_session_ids[pane_id] = key
end

local function unbind_agent_pane_by_pane(self: PaneRegistry, pane_id: number)
	for sid, pid in pairs(self.live_panes) do
		if pid == pane_id then
			self.live_panes[sid] = nil
		end
	end
	self.pane_session_ids[pane_id] = nil
	self.linked_task_by_pane[pane_id] = nil
	self.pending_bind_until_ms[pane_id] = nil
end

local function set_pane_session_id(self: PaneRegistry, pane_id: number, session_id: string?)
	local prev_sid = self.pane_session_ids[pane_id]
	local next_sid = if session_id and session_id ~= "" then session_id:lower() else nil
	if prev_sid ~= nil and prev_sid ~= next_sid and self.live_panes[prev_sid] == pane_id then
		self.live_panes[prev_sid] = nil
	end
	self.pane_session_ids[pane_id] = next_sid
end

local function set_pane_linked_task(self: PaneRegistry, pane_id: number, task_id: string?)
	self.linked_task_by_pane[pane_id] = task_id
end

local function mark_pending_session_bind(self: PaneRegistry, pane_id: number, until_ms: number)
	self.pending_bind_until_ms[pane_id] = until_ms
end

local function clear_pending_session_bind(self: PaneRegistry, pane_id: number)
	self.pending_bind_until_ms[pane_id] = nil
end

local function has_pending_session_bind(self: PaneRegistry, pane_id: number, now_ms: number): boolean
	local until_ms = self.pending_bind_until_ms[pane_id]
	if until_ms == nil then
		return false
	end
	if now_ms > until_ms then
		self.pending_bind_until_ms[pane_id] = nil
		return false
	end
	return true
end

-- SM07: 优先校验 `live_panes[sid]` 存活态，若为幽灵窗格则驱逐并从 `pane_session_ids` 自愈回填。
local function resolve_live_agent_pane(
	self: PaneRegistry,
	session_id: string,
	is_pane_alive: (number) -> boolean
): number?
	local key = session_id:lower()
	local existing_pane = self.live_panes[key]
	if existing_pane ~= nil then
		if is_pane_alive(existing_pane) then
			return existing_pane
		end
		self.live_panes[key] = nil
		self.pane_session_ids[existing_pane] = nil
		self.linked_task_by_pane[existing_pane] = nil
		self.pending_bind_until_ms[existing_pane] = nil
	end

	local stale_panes: { number } = {}
	local matched_pane: number? = nil
	for pane_id, sid in pairs(self.pane_session_ids) do
		if sid == key then
			if is_pane_alive(pane_id) then
				if matched_pane == nil or pane_id < matched_pane then
					matched_pane = pane_id
				end
			else
				table.insert(stale_panes, pane_id)
			end
		end
	end
	for _, pane_id in ipairs(stale_panes) do
		self.pane_session_ids[pane_id] = nil
		self.linked_task_by_pane[pane_id] = nil
		self.pending_bind_until_ms[pane_id] = nil
	end
	if matched_pane ~= nil then
		self.live_panes[key] = matched_pane
		return matched_pane
	end
	return nil
end

local function clear_omp_agent_pane(self: PaneRegistry, pane_id: number)
	self.omp_agent_panes[pane_id] = nil
end

local function reset(self: PaneRegistry)
	self.live_panes = {}
	self.pane_session_ids = {}
	self.linked_task_by_pane = {}
	self.omp_agent_panes = {}
	self.managed_tab_colors = {}
	self.pending_bind_until_ms = {}
end

function pane_registry.new(): PaneRegistry
	return {
		live_panes = {},
		pane_session_ids = {},
		linked_task_by_pane = {},
		omp_agent_panes = {},
		managed_tab_colors = {},
		pending_bind_until_ms = {},
		bind_agent_pane = bind_agent_pane,
		unbind_agent_pane_by_pane = unbind_agent_pane_by_pane,
		set_pane_session_id = set_pane_session_id,
		set_pane_linked_task = set_pane_linked_task,
		mark_pending_session_bind = mark_pending_session_bind,
		clear_pending_session_bind = clear_pending_session_bind,
		has_pending_session_bind = has_pending_session_bind,
		resolve_live_agent_pane = resolve_live_agent_pane,
		clear_omp_agent_pane = clear_omp_agent_pane,
		reset = reset,
	}
end

return pane_registry
