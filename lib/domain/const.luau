--!strict
-- Layer 1: 泳道、复选框、13 项标准 Emoji 内联属性符号、Worktree 路径常量与运行时预算。

local const = {}

const.PLUGIN_ID = "board"
const.CMD_PREFIX = "plugin." .. const.PLUGIN_ID .. "."
const.CONFIG_REL_PATH = ".tern/board.json"
const.KV_WT_PENDING_MERGES = "wt_pending_merges"
const.KV_PENDING_DRAFTS = "pending_drafts"
const.BOARD_BLOCK_ID = "main"
const.BOARD_BLOCK_KIND = const.PLUGIN_ID .. "." .. const.BOARD_BLOCK_ID
const.BOARD_LINK_PREFIX = "tern-board://board?"
const.BOARD_CMD_KIND = "board"
const.BOARD_AUTOSAVE_MS = 500
const.KV_BOARD_AGENT_STATE = "board_agent_state"
const.KV_BOARD_CMD = "board_cmd"
const.KV_BOARD_PANES = "board_panes"
const.KV_BOARD_SELECTIONS = "board_selections"
const.KV_BOARD_VIEW_PREFS = "board_view_prefs"
const.KV_BOARD_PROJECT_STATUS = "board_project_status"
const.KV_SYNC_STATE = "sync_engine_state"
const.SYNC_ENGINE_KIND = "sync_engine"
const.SYNC_RPC_TIMEOUT_MS = 60000
const.WINDOW_SYNC_POLL_MS = 1000
const.BOARD_AGENT_POLL_MS = 400
const.BOARD_POLL_MS = 1200
const.BOARD_AI_TIMEOUT_MS = 90000
const.START_SESSION_BUSY_TIMEOUT_MS = 10000

-- Worktree 路径约定（统一给 paths / config / omp / worktree / commands 复用）
const.WORKTREE_PATH_INFIX = "/.worktrunk/worktrees/"
const.WORKTREE_ENCODED_INFIX = "-.worktrunk-worktrees-"

-- 5 条看板泳道及其复选框映射
const.VALID_LANES = {
	Backlog = true,
	Ready = true,
	Doing = true,
	Review = true,
	Done = true,
}

const.ACTIVE_LANES_SET = {
	Backlog = true,
	Ready = true,
	Doing = true,
	Review = true,
}

const.CHECKBOX_TO_LANE = {
	[" "] = "Backlog",
	["<"] = "Ready",
	["/"] = "Doing",
	["?"] = "Review",
	["x"] = "Done",
	["X"] = "Done",
}

const.LANE_TO_CHECKBOX = {
	["Backlog"] = " ",
	["Ready"] = "<",
	["Doing"] = "/",
	["Review"] = "?",
	["Done"] = "x",
}

const.LANE_TO_TAB_COLOR = {
	["Backlog"] = "purple",
	["Ready"] = "yellow",
	["Doing"] = "blue",
	["Review"] = "orange",
	["Done"] = "green",
}

-- Unicode 变体选择符
const.VAR_SEL_16 = "\239\184\143" -- U+FE0F
const.VAR_SEL_15 = "\239\184\142" -- U+FE0E

-- 13 项标准内联属性 Emoji（UTF-8 字节序列，遵循 Obsidian Tasks 规范）
const.PRIORITY_HIGHEST_EMOJI = "\240\159\148\186" -- 🔺 (1)
const.PRIORITY_HIGH_EMOJI = "\226\143\171" -- ⏫ (2)
const.PRIORITY_MEDIUM_EMOJI = "\240\159\148\188" -- 🔼 (3)
const.PRIORITY_LOW_EMOJI = "\240\159\148\189" -- 🔽 (4)
const.PRIORITY_LOWEST_EMOJI = "\226\143\172" -- ⏬ (5)

const.PRIORITY_EMOJIS = {
	const.PRIORITY_HIGHEST_EMOJI,
	const.PRIORITY_HIGH_EMOJI,
	const.PRIORITY_MEDIUM_EMOJI,
	const.PRIORITY_LOW_EMOJI,
	const.PRIORITY_LOWEST_EMOJI,
}

const.PRIORITY_TO_EMOJI = {
	["1"] = const.PRIORITY_HIGHEST_EMOJI,
	["2"] = const.PRIORITY_HIGH_EMOJI,
	["3"] = const.PRIORITY_MEDIUM_EMOJI,
	["4"] = const.PRIORITY_LOW_EMOJI,
	["5"] = const.PRIORITY_LOWEST_EMOJI,
}

const.CREATED_EMOJI = "\226\158\149" -- ➕
const.START_EMOJI = "\240\159\155\171" -- 🛫
const.SCHEDULED_EMOJI = "\226\143\179" -- ⏳
const.SCHEDULED_ALT_EMOJI = "\226\140\155" -- ⌛
const.DUE_EMOJI = "\240\159\147\133" -- 📅
const.DUE_ALT1_EMOJI = "\240\159\147\134" -- 📆
const.DUE_ALT2_EMOJI = "\240\159\151\147" -- 🗓
const.DEPENDS_EMOJI = "\226\155\148" -- ⛔
const.RECURRENCE_EMOJI = "\240\159\148\129" -- 🔁
const.ON_COMPLETION_EMOJI = "\240\159\143\129" -- 🏁
const.DONE_EMOJI = "\226\156\133" -- ✅
const.CANCELLED_EMOJI = "\226\157\140" -- ❌
const.ID_EMOJI = "\240\159\134\148" -- 🆔
const.AUTO_START_EMOJI = "\226\154\161" -- ⚡
const.MODEL_EMOJI = "\240\159\164\150" -- 🤖

const.OMP_THINKING_LEVELS = {
	off = true,
	minimal = true,
	low = true,
	medium = true,
	high = true,
	xhigh = true,
	max = true,
	persistent = true,
	auto = true,
}

-- 正文元数据 Emoji
const.CHAT_EMOJI = "\240\159\146\172" -- 💬
const.BRANCH_EMOJI = "\240\159\140\191" -- 🌿
const.WARN_EMOJI = "\226\154\160\239\184\143" -- ⚠️
const.WARN_BASE_EMOJI = "\226\154\160" -- ⚠
const.SESSION_MISSING_NOTE = const.WARN_EMOJI .. " Agent Session ID not detected"

-- 时间预算与规模上限（同步引擎运行在 2000ms Host Worker；Window 仅留极薄 UI 适配）
const.SLICE_MS = 18
const.SCAN_SLICE_MS = 120
const.HOST_SLOW_TIMER_WARN_MS = 500
const.SLOW_TIMER_WARN_MS = 25
const.CONFLICT_SLICE_BUDGET_MS = 120
const.YIELD_MS = 60
const.SCAN_YIELD_MS = 16
const.HEAL_RETRY_COOLDOWN_MS = 5 * 60 * 1000
const.PERIODIC_TICK_MS = 5 * 1000
const.DEFAULT_SCAN_INTERVAL_MS = 5 * 60 * 1000
const.MIN_SCAN_INTERVAL_MS = 60 * 1000
const.PROBE_THROTTLE_MS = 10 * 1000
const.PROBE_RETRY_THROTTLE_MS = 1000
const.PENDING_SESSION_BIND_GRACE_MS = 30 * 1000

const.MAX_FILE_BYTES = 512 * 1024
const.MAX_JSON_BYTES = 1024 * 1024
const.HEADER_READ_MAX_LINES = 4
const.HEADER_READ_MAX_BYTES = 4096
const.HEADER_FAST_READ_MAX_BYTES = 64 * 1024
const.MAX_FILES = 2000
const.MAX_DIRS = 4000
const.MAX_TASKS = 1000
const.TOP_SESSIONS_LIMIT = 30

-- Draft 与 Worktree 超时及重试预算
const.DRAFT_TTL_MS = 3600 * 1000
const.PASTE_POLL_MS = 150
const.PASTE_MAX_ATTEMPTS = 80
const.SESSION_POLL_MS = 250
const.SESSION_POLL_MAX_ATTEMPTS = 240 -- 60s
const.WT_CREATE_TIMEOUT_MS = 600000
const.WT_REMOVE_TIMEOUT_MS = 600000
const.WT_PACK_RETRY_MS = 250
const.WT_PACK_MAX_ATTEMPTS = 12

const.WT_STREAM_CAPTURE_BYTES = 65536
const.WT_PROGRESS_MAX_CHARS = 32
const.WT_PROGRESS_REFRESH_MS = 100

const.AGENT_STATE_URGENCY = {
	waiting_input = 4,
	working = 3,
	idle = 2,
	exited = 1,
}

function const.agent_state_urgency(s: string?): number
	if s ~= nil then
		return const.AGENT_STATE_URGENCY[s] or 0
	end
	return 0
end

const.SKIP_DIRS = {
	[".git"] = true,
	[".obsidian"] = true,
	[".tern"] = true,
	["node_modules"] = true,
	[".trash"] = true,
	[".DS_Store"] = true,
	[".worktrunk"] = true,
}

const.NON_DIR_EXTS = {
	png = true,
	jpg = true,
	jpeg = true,
	gif = true,
	webp = true,
	svg = true,
	pdf = true,
	zip = true,
	tar = true,
	gz = true,
	json = true,
	toml = true,
	yaml = true,
	yml = true,
	luau = true,
	lua = true,
	js = true,
	ts = true,
	tsx = true,
	jsx = true,
	py = true,
	rs = true,
	go = true,
	java = true,
	kt = true,
	c = true,
	cpp = true,
	h = true,
	css = true,
	html = true,
	sqlite = true,
	db = true,
	canvas = true,
	base = true,
	mp3 = true,
	mp4 = true,
	mov = true,
}

return const
