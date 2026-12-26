--!strict
-- Layer 2: `.tern/mdboard.json` 配置加载、Task-Board 通配符/层级标签匹配、Worktree 目录归属匹配与 Tern Session 规划。

local const = require("./const")
local path_util = require("./path_util")
local text = require("./text")
local worktree_index = require("./worktree_index")

local config = {}

export type TagTernSessionTarget = {
	session: string,
	cwd: string,
}

type ValidatedConfigData = {
	scan_paths: { string },
	scan_interval_ms: number,
	inbox_path: string?,
	default_tag_key: string?,
	default_tag_label: string?,
	exclude_tag_keys: { string },
	agent_cwd: string,
	tag_sessions: { [string]: TagTernSessionTarget },
	tag_labels: { [string]: string },
	invalid_tags: { [string]: string },
	warnings: { string },
	default_tag_conflict_warning: string?,
	scan_paths_error: string?,
	inbox_path_error: string?,
	config_error: string?,
}

config.INTERVAL_UNIT_MS = {
	[""] = 1000,
	s = 1000,
	m = 60 * 1000,
	h = 60 * 60 * 1000,
	d = 24 * 60 * 60 * 1000,
} :: { [string]: number }

-- 解析原始 `scan_interval` 表达式，返回 `(raw_ms_or_nil, is_below_min)`，供 `config` 与 `config_form` 共用。
function config.parse_interval_raw(raw: any): (number?, boolean)
	if type(raw) == "number" then
		if raw ~= raw or raw < 0 or raw == math.huge then
			return nil, false
		end
		local ms = math.floor(raw * 1000)
		return ms, ms < const.MIN_SCAN_INTERVAL_MS
	end
	if type(raw) ~= "string" then
		return nil, false
	end
	local num_str, unit = raw:match("^%s*(%d+)%s*([smhdSMHD]?)%s*$")
	local n = if num_str then tonumber(num_str) else nil
	if not n then
		return nil, false
	end
	local mult = config.INTERVAL_UNIT_MS[(unit or ""):lower()] or 1000
	local ms = n * mult
	return ms, ms < const.MIN_SCAN_INTERVAL_MS
end

local function parse_interval_ms(raw: any, warnings: { string }?): number
	local raw_ms, below_min = config.parse_interval_raw(raw)
	if raw_ms == nil then
		if warnings ~= nil then
			table.insert(warnings, "Invalid sync.scan_interval '" .. tostring(raw) .. "': using default 5m")
		end
		return const.DEFAULT_SCAN_INTERVAL_MS
	end
	if below_min then
		if warnings ~= nil then
			table.insert(warnings, "sync.scan_interval '" .. tostring(raw) .. "' is below minimum 60s; clamped to 60s")
		end
		return const.MIN_SCAN_INTERVAL_MS
	end
	return raw_ms
end

local function validate_scan_paths(raw_paths: any, norm_root: string, home: string): { string }
	local scan_paths: { string } = {}
	if type(raw_paths) ~= "table" then
		return scan_paths
	end
	local seen: { [string]: boolean } = {}
	for _, p in ipairs(raw_paths) do
		if type(p) == "string" and text.trim(p) ~= "" then
			local expanded = path_util.expand(p, norm_root, home)
			if not seen[expanded] then
				seen[expanded] = true
				table.insert(scan_paths, expanded)
			end
		end
	end
	return scan_paths
end

-- 校验 `sync.inbox_path`，返回 `(resolved_path_or_nil, error_code_or_nil, error_message_or_nil)`，供 `config` 与 `config_form` 共用。
function config.validate_inbox_path_value(
	raw_inbox_field: any,
	norm_root: string,
	home: string
): (string?, string?, string?)
	if raw_inbox_field == nil then
		return nil, "missing", "Missing sync.inbox_path: configure a .md file path for new and scheduled tasks"
	end
	if type(raw_inbox_field) ~= "string" then
		return nil, "type", "Invalid sync.inbox_path: must be a string path to a .md file"
	end
	local raw_inbox = text.trim(raw_inbox_field)
	if raw_inbox == "" then
		return nil, "empty", "Invalid sync.inbox_path: path cannot be empty"
	end
	local tail = raw_inbox:sub(-1)
	if tail == "/" or tail == "\\" then
		return nil, "directory", "Invalid sync.inbox_path '" .. raw_inbox .. "': must be a .md file, not a directory"
	end
	local resolved_inbox = path_util.expand(raw_inbox, norm_root, home)
	if resolved_inbox:lower():sub(-3) ~= ".md" then
		return nil, "extension", "Invalid sync.inbox_path '" .. raw_inbox .. "': target file must have a .md extension"
	end
	return resolved_inbox, nil, nil
end

-- 校验单个标签值，返回 `(clean_key, clean_label)`，供 `config` 与 `config_form` 共用。
function config.validate_single_tag(raw_tag_field: any): (string?, string?)
	if type(raw_tag_field) ~= "string" then
		return nil, nil
	end
	local clean_label = text.clean_tag_name(raw_tag_field)
	local clean_key = text.normalize_tag_key(raw_tag_field)
	if not clean_label or not clean_key then
		return nil, nil
	end
	return clean_key, clean_label
end

local function validate_inbox_path(
	raw_inbox_field: any,
	norm_root: string,
	home: string,
	warnings: { string }
): (string?, string?)
	local resolved_inbox, err_code, err_msg = config.validate_inbox_path_value(raw_inbox_field, norm_root, home)
	if err_msg ~= nil and err_code ~= "missing" then
		table.insert(warnings, err_msg)
	end
	return resolved_inbox, err_msg
end

local function validate_default_tag(raw_tag_field: any, warnings: { string }): (string?, string?)
	if raw_tag_field == nil then
		return nil, nil
	end
	if type(raw_tag_field) ~= "string" then
		table.insert(warnings, "Invalid sync.default_tag: must be a non-empty tag string")
		return nil, nil
	end
	local clean_key, clean_label = config.validate_single_tag(raw_tag_field)
	if not clean_label or not clean_key then
		table.insert(
			warnings,
			"Invalid sync.default_tag '" .. tostring(raw_tag_field) .. "': must be a single non-empty tag without spaces"
		)
		return nil, nil
	end
	return clean_key, clean_label
end

local function validate_exclude_tags(raw_exclude: any, warnings: { string }): { string }
	local exclude_tag_keys: { string } = {}
	if raw_exclude == nil then
		return exclude_tag_keys
	end

	local seen_exclude: { [string]: boolean } = {}
	local function add_exclude_entry(entry: any)
		local clean_key = if type(entry) == "string" then text.normalize_tag_key(entry) else nil
		if not clean_key then
			table.insert(
				warnings,
				"Invalid sync.exclude_tags entry '" .. tostring(entry) .. "': must be a non-empty tag without spaces"
			)
			return
		end
		if not seen_exclude[clean_key] then
			seen_exclude[clean_key] = true
			table.insert(exclude_tag_keys, clean_key)
		end
	end

	if type(raw_exclude) == "string" then
		add_exclude_entry(raw_exclude)
	elseif type(raw_exclude) == "table" and (#raw_exclude > 0 or next(raw_exclude) == nil) then
		for idx = 1, #raw_exclude do
			add_exclude_entry(raw_exclude[idx])
		end
	else
		table.insert(warnings, "Invalid sync.exclude_tags: must be a tag string or array of tag strings")
	end

	return exclude_tag_keys
end

local function compose_config_error(scan_paths_error: string?, inbox_path_error: string?): string?
	if scan_paths_error ~= nil and inbox_path_error ~= nil then
		return scan_paths_error .. "; " .. inbox_path_error
	end
	return scan_paths_error or inbox_path_error
end

local function validate_sync_section(
	sync_tbl: any,
	norm_root: string,
	home: string,
	out: ValidatedConfigData
)
	if type(sync_tbl) ~= "table" then
		out.scan_paths_error = "Missing scan targets: configure sync.inbox_path or at least one sync.scan_paths entry"
		out.inbox_path_error = "Missing sync.inbox_path: configure a .md file path for new and scheduled tasks"
		out.config_error = compose_config_error(out.scan_paths_error, out.inbox_path_error)
		return
	end
	if sync_tbl.scan_paths ~= nil and type(sync_tbl.scan_paths) ~= "table" then
		table.insert(out.warnings, "Invalid sync.scan_paths: must be an array of path strings")
	end
	out.scan_paths = validate_scan_paths(sync_tbl.scan_paths, norm_root, home)
	if sync_tbl.scan_interval ~= nil then
		out.scan_interval_ms = parse_interval_ms(sync_tbl.scan_interval, out.warnings)
	end
	out.inbox_path, out.inbox_path_error = validate_inbox_path(sync_tbl.inbox_path, norm_root, home, out.warnings)
	if #out.scan_paths == 0 and (out.inbox_path == nil or out.inbox_path == "") then
		out.scan_paths_error = "Missing scan targets: configure sync.inbox_path or at least one sync.scan_paths entry"
	end
	out.config_error = compose_config_error(out.scan_paths_error, out.inbox_path_error)
	out.default_tag_key, out.default_tag_label = validate_default_tag(sync_tbl.default_tag, out.warnings)
	out.exclude_tag_keys = validate_exclude_tags(sync_tbl.exclude_tags, out.warnings)

	if
		out.default_tag_key ~= nil
		and #out.exclude_tag_keys > 0
		and text.matches_any_tag(out.exclude_tag_keys, { out.default_tag_key })
	then
		table.insert(
			out.warnings,
			"Conflicting sync.exclude_tags: excludes sync.default_tag '#"
				.. (out.default_tag_label or out.default_tag_key)
				.. "' (exclusion takes precedence)"
		)
	end
end

local function validate_tag_session_entry(
	raw_tag_key: any,
	raw_entry: any,
	norm_root: string,
	home: string,
	out: ValidatedConfigData
)
	if type(raw_tag_key) ~= "string" then
		return
	end
	local tkey = text.normalize_tag_key(raw_tag_key)
	if not tkey then
		table.insert(out.warnings, "Invalid tag key '" .. tostring(raw_tag_key) .. "' in agent.tag_sessions")
		return
	end
	local trimmed_key = text.trim(raw_tag_key)
	local display_tag = if trimmed_key:sub(1, 1) == "#" then trimmed_key else "#" .. tkey
	out.tag_labels[tkey] = display_tag

	if type(raw_entry) ~= "table" then
		local msg = "Invalid agent.tag_sessions entry for " .. display_tag .. ": expected { session, cwd } object"
		out.invalid_tags[tkey] = msg
		table.insert(out.warnings, msg)
		return
	end

	local sess_name = if type(raw_entry.session) == "string" then text.trim(raw_entry.session) else ""
	local cwd_str = if type(raw_entry.cwd) == "string" then text.trim(raw_entry.cwd) else ""
	if sess_name == "" or cwd_str == "" then
		local msg = "Invalid agent.tag_sessions entry for "
			.. display_tag
			.. ": both 'session' and 'cwd' must be non-empty strings"
		out.invalid_tags[tkey] = msg
		table.insert(out.warnings, msg)
		return
	end

	out.tag_sessions[tkey] = {
		session = sess_name,
		cwd = path_util.expand(cwd_str, norm_root, home),
	}
end

local function validate_agent_section(
	agent_tbl: any,
	norm_root: string,
	home: string,
	out: ValidatedConfigData
)
	if type(agent_tbl) ~= "table" then
		return
	end
	if type(agent_tbl.cwd) == "string" and text.trim(agent_tbl.cwd) ~= "" then
		out.agent_cwd = path_util.expand(agent_tbl.cwd, norm_root, home)
	end
	local raw_ts = agent_tbl.tag_sessions
	if raw_ts == nil then
		return
	end
	if type(raw_ts) ~= "table" then
		table.insert(out.warnings, "Invalid agent.tag_sessions: must be an object mapping #tag to { session, cwd }")
		return
	end
	for raw_tag_key, raw_entry in pairs(raw_ts) do
		validate_tag_session_entry(raw_tag_key, raw_entry, norm_root, home, out)
	end
end

local function validate_raw_config(raw_table: any, norm_root: string, home: string): ValidatedConfigData
	local out: ValidatedConfigData = {
		scan_paths = {},
		scan_interval_ms = const.DEFAULT_SCAN_INTERVAL_MS,
		inbox_path = nil,
		default_tag_key = nil,
		default_tag_label = nil,
		exclude_tag_keys = {},
		agent_cwd = norm_root,
		tag_sessions = {},
		tag_labels = {},
		invalid_tags = {},
		warnings = {},
		default_tag_conflict_warning = nil,
		scan_paths_error = nil,
		inbox_path_error = nil,
		config_error = nil,
	}
	if type(raw_table) ~= "table" then
		out.scan_paths_error = "Missing scan targets: configure sync.inbox_path or at least one sync.scan_paths entry"
		out.inbox_path_error = "Missing sync.inbox_path: configure a .md file path for new and scheduled tasks"
		out.config_error = compose_config_error(out.scan_paths_error, out.inbox_path_error)
		return out
	end
	validate_sync_section(raw_table.sync, norm_root, home, out)
	validate_agent_section(raw_table.agent, norm_root, home, out)
	if
		out.default_tag_key ~= nil
		and (next(out.tag_sessions) ~= nil or next(out.invalid_tags) ~= nil)
	then
		local msg = "Conflicting sync.default_tag '#"
			.. (out.default_tag_label or out.default_tag_key)
			.. "' with agent.tag_sessions: remove sync.default_tag when using tag_sessions routing"
		out.default_tag_conflict_warning = msg
		table.insert(out.warnings, msg)
	end
	return out
end

export type HostLike = {
	id: number,
	kind: string,
}

export type TernSessionLike = {
	id: number,
	name: string,
	host: number,
	current: boolean,
}

export type TernSessionPlan = {
	action: "stay" | "switch" | "create",
	session_id: number?,
	session_name: string,
	cwd: string,
}

export type BoardConfig = {
	root: string,
	pid: string,
	name: string,
	scan_paths: { string },
	scan_interval_ms: number,
	inbox_path: string?,
	default_tag_key: string?,
	default_tag_label: string?,
	exclude_tag_keys: { string }?,
	agent_cwd: string,
	tag_sessions: { [string]: TagTernSessionTarget }?,
	tag_labels: { [string]: string }?,
	invalid_tags: { [string]: string }?,
	warnings: { string }?,
	default_tag_conflict_warning: string?,
	scan_paths_error: string?,
	inbox_path_error: string?,
	config_error: string?,
}

export type TagSessionResolution = {
	status: "none" | "match" | "conflict" | "invalid",
	target: TagTernSessionTarget?,
	matched_tag: string?,
	error: string?,
}

export type AgentBoardMatch = {
	matched: boolean,
	base_cwd: string?,
	worktree_branch: string?,
	auto_tag: string?,
	match_rank: number?,
}

export type AutoInitCallbacks = {
	fs_exists: (path: string) -> boolean,
	fs_mkdir: ((path: string) -> ())?,
	fs_write: ((path: string, content: string) -> ())?,
}

export type AutoInitResult = {
	root: string?,
	created_config: boolean,
	error: string?,
}

-- 核心不变量 1：仅检查 `<cwd>/.tern/mdboard.json`，绝不向父目录回溯。
function config.find_project_root(start_path: string, fs_exists: (string) -> boolean): string?
	if start_path == "" then
		return nil
	end
	local norm = path_util.normalize(start_path)
	if norm == "" or norm == "." or path_util.is_root(norm) then
		return nil
	end
	local cfg_path = path_util.config_in_cwd(norm)
	local ok, exists = pcall(fs_exists, cfg_path)
	if ok and exists == true then
		return norm
	end
	return nil
end

function config.can_scan(cfg: BoardConfig?): boolean
	if cfg == nil then
		return false
	end
	return cfg.scan_paths_error == nil and #config.effective_scan_targets(cfg) > 0
end

function config.can_create_task(cfg: BoardConfig?): boolean
	if cfg == nil then
		return false
	end
	return cfg.inbox_path_error == nil and type(cfg.inbox_path) == "string" and cfg.inbox_path ~= ""
end

function config.is_valid_config(cfg: BoardConfig?): boolean
	if cfg == nil then
		return false
	end
	return cfg.config_error == nil and config.can_scan(cfg) and config.can_create_task(cfg)
end

-- 运行时有效扫描路径集合（`scan_paths ∪ { inbox_path }`，按归一化路径去重）
function config.effective_scan_targets(cfg: BoardConfig?): { string }
	local out: { string } = {}
	if cfg == nil then
		return out
	end
	local seen: { [string]: boolean } = {}
	for _, p in ipairs(cfg.scan_paths or {}) do
		local norm = path_util.normalize(p)
		if norm ~= "" and not seen[norm] then
			seen[norm] = true
			table.insert(out, norm)
		end
	end
	if type(cfg.inbox_path) == "string" and cfg.inbox_path ~= "" then
		local norm_inbox = path_util.normalize(cfg.inbox_path)
		if norm_inbox ~= "" and not seen[norm_inbox] then
			seen[norm_inbox] = true
			table.insert(out, norm_inbox)
		end
	end
	return out
end

local function string_lists_equal(a: { string }?, b: { string }?): boolean
	local la = a or {}
	local lb = b or {}
	if #la ~= #lb then
		return false
	end
	for i = 1, #la do
		if la[i] ~= lb[i] then
			return false
		end
	end
	return true
end

local function string_maps_equal(a: { [string]: string }?, b: { [string]: string }?): boolean
	local ma = a or {}
	local mb = b or {}
	for k, va in pairs(ma) do
		if mb[k] ~= va then
			return false
		end
	end
	for k, _ in pairs(mb) do
		if ma[k] == nil then
			return false
		end
	end
	return true
end

local function tag_sessions_equal(
	a: { [string]: TagTernSessionTarget }?,
	b: { [string]: TagTernSessionTarget }?
): boolean
	local ma = a or {}
	local mb = b or {}
	for k, va in pairs(ma) do
		local vb = mb[k]
		if not vb or va.session ~= vb.session or va.cwd ~= vb.cwd then
			return false
		end
	end
	for k, _ in pairs(mb) do
		if not ma[k] then
			return false
		end
	end
	return true
end

function config.configs_equal(a: BoardConfig?, b: BoardConfig?): boolean
	if a == nil or b == nil then
		return a == b
	end
	return a.root == b.root
		and a.pid == b.pid
		and a.scan_interval_ms == b.scan_interval_ms
		and a.inbox_path == b.inbox_path
		and a.default_tag_key == b.default_tag_key
		and a.default_tag_label == b.default_tag_label
		and a.agent_cwd == b.agent_cwd
		and a.default_tag_conflict_warning == b.default_tag_conflict_warning
		and a.scan_paths_error == b.scan_paths_error
		and a.inbox_path_error == b.inbox_path_error
		and a.config_error == b.config_error
		and string_lists_equal(a.scan_paths, b.scan_paths)
		and string_lists_equal(a.exclude_tag_keys, b.exclude_tag_keys)
		and tag_sessions_equal(a.tag_sessions, b.tag_sessions)
		and string_maps_equal(a.tag_labels, b.tag_labels)
		and string_maps_equal(a.invalid_tags, b.invalid_tags)
end

function config.load_config(
	root: string,
	home: string,
	fs_read: (string, number?) -> string,
	json_decode: (string) -> any
): (BoardConfig?, string?)
	local norm_root = path_util.normalize(root)
	local cfg_path = path_util.config_in_cwd(norm_root)
	local ok_read, raw_text = pcall(fs_read, cfg_path, 65536)
	if not ok_read or type(raw_text) ~= "string" then
		return nil, "failed to read " .. cfg_path
	end
	local decoded: any = {}
	if text.trim(raw_text) ~= "" then
		local ok_json, raw_decoded = pcall(json_decode, raw_text)
		if not ok_json or type(raw_decoded) ~= "table" or #raw_decoded > 0 then
			return nil, "invalid JSON in " .. cfg_path
		end
		decoded = raw_decoded
	end

	local validated = validate_raw_config(decoded, norm_root, home)
	return {
		root = norm_root,
		pid = path_util.compute_pid(norm_root),
		name = path_util.basename(norm_root),
		scan_paths = validated.scan_paths,
		scan_interval_ms = validated.scan_interval_ms,
		inbox_path = validated.inbox_path,
		default_tag_key = validated.default_tag_key,
		default_tag_label = validated.default_tag_label,
		exclude_tag_keys = validated.exclude_tag_keys,
		agent_cwd = validated.agent_cwd,
		tag_sessions = validated.tag_sessions,
		tag_labels = validated.tag_labels,
		invalid_tags = validated.invalid_tags,
		warnings = validated.warnings,
		default_tag_conflict_warning = validated.default_tag_conflict_warning,
		scan_paths_error = validated.scan_paths_error,
		inbox_path_error = validated.inbox_path_error,
		config_error = validated.config_error,
	}, nil
end

function config.is_valid_auto_init_dir(
	dir: string,
	home: string,
	fs_exists: (string) -> boolean
): (boolean, string?)
	local trimmed = text.trim(dir)
	if trimmed == "" then
		return false, "Working directory is empty"
	end
	local norm = path_util.normalize(trimmed)
	if norm == "" or norm == "." or path_util.is_root(norm) then
		return false, "Cannot initialize a board in root directory '" .. norm .. "'"
	end
	local norm_home = if home ~= "" then path_util.normalize(home) else ""
	if norm_home ~= "" and path_util.paths_equal(norm, norm_home) then
		return false, "Cannot auto-initialize a board directly in $HOME (" .. norm_home .. ")"
	end
	local ok, exists = pcall(fs_exists, norm)
	if not ok or not exists then
		return false, "Working directory does not exist: " .. norm
	end
	return true, nil
end

local function make_auto_init_result(
	root: string?,
	created_config: boolean,
	err: string?
): AutoInitResult
	return {
		root = root,
		created_config = created_config,
		error = err,
	}
end

-- 核心不变量 1：仅检查 `<start_dir>/.tern/mdboard.json` 是否存在（绝不回溯父目录，也不自动生成空 `{}` 或 `TASKS.md`）。
function config.ensure_project_initialized(
	start_dir: string,
	home: string,
	cb: AutoInitCallbacks
): AutoInitResult
	local trimmed = text.trim(start_dir)
	if trimmed == "" then
		return make_auto_init_result(nil, false, "No active local working directory found")
	end

	local norm_dir = path_util.normalize(trimmed)
	local existing_root = config.find_project_root(norm_dir, cb.fs_exists)
	if existing_root ~= nil then
		return make_auto_init_result(existing_root, false, nil)
	end

	local valid_dir, invalid_reason = config.is_valid_auto_init_dir(norm_dir, home, cb.fs_exists)
	if not valid_dir then
		return make_auto_init_result(nil, false, invalid_reason)
	end

	local cfg_file = path_util.config_in_cwd(norm_dir)
	return make_auto_init_result(
		nil,
		false,
		"未找到 " .. cfg_file .. "：请创建配置文件并设置 sync.inbox_path（可选 sync.scan_paths）"
	)
end

local function sorted_map_keys<V>(tbl: { [string]: V }): { string }
	local keys: { string } = {}
	for k, _ in pairs(tbl) do
		table.insert(keys, k)
	end
	table.sort(keys)
	return keys
end

local function targets_differ(targets: { TagTernSessionTarget }): boolean
	local first = targets[1]
	for i = 2, #targets do
		local other = targets[i]
		if other.session ~= first.session or other.cwd ~= first.cwd then
			return true
		end
	end
	return false
end

function config.resolve_card_tag_session(cfg: BoardConfig, card_tags: { string }?): TagSessionResolution
	if not card_tags or #card_tags == 0 then
		return { status = "none", target = nil, matched_tag = nil, error = nil }
	end
	local ts_map = cfg.tag_sessions or {}
	local inv_map = cfg.invalid_tags or {}
	local labels = cfg.tag_labels or {}
	local ordered_cfg_keys = sorted_map_keys(ts_map)

	local matched_targets: { TagTernSessionTarget } = {}
	local matched_labels: { string } = {}
	local seen_keys: { [string]: boolean } = {}

	for _, raw_tag in ipairs(card_tags) do
		local tkey = text.normalize_tag_key(raw_tag)
		if tkey then
			if inv_map[tkey] ~= nil then
				return {
					status = "invalid",
					target = nil,
					matched_tag = labels[tkey] or ("#" .. tkey),
					error = inv_map[tkey],
				}
			end
			for _, cfg_key in ipairs(ordered_cfg_keys) do
				if not seen_keys[cfg_key] and text.match_tag_filter(cfg_key, { tkey }) then
					seen_keys[cfg_key] = true
					table.insert(matched_targets, ts_map[cfg_key])
					table.insert(matched_labels, labels[cfg_key] or ("#" .. cfg_key))
				end
			end
		end
	end

	if #matched_targets == 0 then
		return { status = "none", target = nil, matched_tag = nil, error = nil }
	end
	if #matched_targets > 1 and targets_differ(matched_targets) then
		return {
			status = "conflict",
			target = nil,
			matched_tag = matched_labels[1],
			error = "Card has multiple mapped tags ("
				.. table.concat(matched_labels, ", ")
				.. ") pointing to different Tern Sessions.",
		}
	end

	return {
		status = "match",
		target = matched_targets[1],
		matched_tag = matched_labels[1],
		error = nil,
	}
end

local NO_AGENT_MATCH: AgentBoardMatch = {
	matched = false,
	base_cwd = nil,
	worktree_branch = nil,
	auto_tag = nil,
	match_rank = nil,
}

-- 零排序、零重复 normalize 的内部匹配核心（供 `status.match_projects_for_agent_cwd` 跨项目复用同一 `PreparedCwd`）。
function config.match_agent_cwd_to_board_prepared(
	cfg: BoardConfig,
	prepared: worktree_index.PreparedCwd?
): AgentBoardMatch
	if prepared == nil then
		return NO_AGENT_MATCH
	end

	local matched = false
	local matched_base: string? = nil
	local matched_branch: string? = nil
	local match_rank: number? = nil

	local function record_match(base: string, branch: string?, rank: number)
		matched = true
		if not matched_base then
			matched_base = path_util.normalize(base)
		end
		if not matched_branch and branch then
			matched_branch = branch
		end
		if not match_rank then
			match_rank = rank
		end
	end

	local ok_root, br_root = worktree_index.match_prepared_base(prepared, cfg.root)
	if ok_root then
		record_match(cfg.root, br_root, 1)
	end

	if cfg.agent_cwd ~= nil and cfg.agent_cwd ~= cfg.root then
		local ok_agent, br_agent = worktree_index.match_prepared_base(prepared, cfg.agent_cwd)
		if ok_agent then
			record_match(cfg.agent_cwd, br_agent, 2)
		end
	elseif ok_root then
		record_match(cfg.agent_cwd, br_root, 2)
	end

	local ts_map = cfg.tag_sessions
	local matched_tag_count = 0
	local sole_tag_key: string? = nil
	if ts_map ~= nil and next(ts_map) ~= nil then
		local best_ts_key: string? = nil
		local best_ts_cwd: string? = nil
		local best_ts_branch: string? = nil
		for cfg_key, target in pairs(ts_map) do
			if type(target) == "table" and type(target.cwd) == "string" then
				local ok_ts, br_ts = worktree_index.match_prepared_base(prepared, target.cwd)
				if ok_ts then
					matched_tag_count += 1
					if matched_tag_count == 1 then
						sole_tag_key = cfg_key
					end
					if best_ts_key == nil or cfg_key < best_ts_key then
						best_ts_key = cfg_key
						best_ts_cwd = target.cwd
						best_ts_branch = br_ts
					end
				end
			end
		end
		if best_ts_cwd ~= nil then
			record_match(best_ts_cwd, best_ts_branch, 3)
		end
	end

	if not matched then
		return NO_AGENT_MATCH
	end

	local auto_tag: string? = nil
	if matched_tag_count == 1 and sole_tag_key ~= nil and sole_tag_key:find("*", 1, true) == nil then
		local labels = cfg.tag_labels
		local raw_label = if labels ~= nil then labels[sole_tag_key] else nil
		auto_tag = text.clean_tag_name(raw_label or sole_tag_key)
	end

	return {
		matched = true,
		base_cwd = matched_base,
		worktree_branch = matched_branch,
		auto_tag = auto_tag,
		match_rank = match_rank,
	}
end

function config.match_agent_cwd_to_board(
	cfg: BoardConfig,
	raw_cwd: string?,
	wt_index: worktree_index.WorktreeIndex?
): AgentBoardMatch
	local prepared = worktree_index.prepare_cwd(wt_index, raw_cwd)
	if prepared == nil then
		return NO_AGENT_MATCH
	end
	return config.match_agent_cwd_to_board_prepared(cfg, prepared)
end

local function build_local_host_predicate(hosts: { HostLike }?): (TernSessionLike) -> boolean
	local local_host_ids: { [number]: boolean } = {}
	local has_host_info = false
	if type(hosts) == "table" and #hosts > 0 then
		for _, h in ipairs(hosts) do
			if type(h) == "table" and type(h.id) == "number" then
				has_host_info = true
				if h.kind == "local" then
					local_host_ids[h.id] = true
				end
			end
		end
	end
	return function(s: TernSessionLike): boolean
		return not has_host_info or local_host_ids[s.host] == true
	end
end

local function find_matching_session(
	sessions: { TernSessionLike },
	is_local: (TernSessionLike) -> boolean,
	predicate: (TernSessionLike) -> boolean
): TernSessionLike?
	for _, s in ipairs(sessions) do
		if is_local(s) and predicate(s) then
			return s
		end
	end
	return nil
end

function config.plan_tern_session_for_target(
	target: TagTernSessionTarget,
	current_session: TernSessionLike?,
	all_sessions: { TernSessionLike }?,
	hosts: { HostLike }?
): TernSessionPlan
	local is_local = build_local_host_predicate(hosts)
	local target_name = target.session
	local target_lower = target_name:lower()

	if
		current_session ~= nil
		and is_local(current_session)
		and (current_session.name == target_name or current_session.name:lower() == target_lower)
	then
		return {
			action = "stay",
			session_id = current_session.id,
			session_name = current_session.name,
			cwd = target.cwd,
		}
	end

	if type(all_sessions) == "table" then
		local matched = find_matching_session(all_sessions, is_local, function(s)
			return s.name == target_name
		end) or find_matching_session(all_sessions, is_local, function(s)
			return s.name:lower() == target_lower
		end)
		if matched then
			return {
				action = if matched.current then "stay" else "switch",
				session_id = matched.id,
				session_name = matched.name,
				cwd = target.cwd,
			}
		end
	end

	return {
		action = "create",
		session_id = nil,
		session_name = target_name,
		cwd = target.cwd,
	}
end

return config
