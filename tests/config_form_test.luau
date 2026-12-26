--!strict
-- `.tern/mdboard.json` 配置 UI（Domain `config_form` + `board_config_view` + `board_host_config`）完整离线测试套件。

local serde = require("@lune/serde")
local config = require("../lib/domain/config")
local config_form = require("../lib/domain/config_form")
local board_config_view = require("../lib/adapter/board_config_view")
local board_host = require("../lib/adapter/board_host")
local board_model = require("../lib/domain/board_model")
local board_view = require("../lib/adapter/board_view")

local cases = 0
local function equal(actual: any, expected: any, label: string)
	if actual ~= expected then
		error(label .. ": expected '" .. tostring(expected) .. "', got '" .. tostring(actual) .. "'", 2)
	end
end

local function is_true(val: any, label: string)
	if not val then
		error(label .. ": expected truthy, got " .. tostring(val), 2)
	end
end

local function contains(haystack: string, needle: string, label: string)
	if haystack:find(needle, 1, true) == nil then
		error(label .. ": expected to contain '" .. needle .. "', got '" .. haystack .. "'", 2)
	end
end

local function test(label: string, run: () -> ())
	local ok, err = pcall(run)
	if not ok then
		error(label .. " FAILED: " .. tostring(err), 2)
	end
	cases += 1
end

local function json_decode(s: string): any
	return serde.decode("json", s)
end

-- 最小纯表 UI 构造器（与 board_test 兼容）
local function make_ui(): any
	local ui: any = {}
	function ui.node(kind: string, props: any?, children: any?): any
		return { kind = kind, props = props or {}, children = children or {} }
	end
	function ui.col(children: any?, props: any?): any
		return ui.node("col", props, children)
	end
	function ui.row(children: any?, props: any?): any
		return ui.node("row", props, children)
	end
	function ui.span(t: string, style: string?): any
		return { kind = "span", text = t, style = style }
	end
	function ui.text(spans: any?, props: any?): any
		return ui.node("text", props, spans)
	end
	local VALID_VARIANTS = { default = true, primary = true, quiet = true, danger = true }
	function ui.button(label: string, props: any?): any
		local p = props or {}
		if p.variant ~= nil and not VALID_VARIANTS[p.variant] then
			error("invalid button variant: " .. tostring(p.variant), 2)
		end
		p.label = label
		return ui.node("button", p, {})
	end
	return ui
end

local function find_node_by_key(node: any, key: string): any
	if type(node) ~= "table" then
		return nil
	end
	if
		node.key == key
		or (type(node.p) == "table" and node.p.key == key)
		or (type(node.props) == "table" and node.props.key == key)
	then
		return node
	end
	if type(node.children) == "table" then
		for _, ch in ipairs(node.children) do
			local found = find_node_by_key(ch, key)
			if found ~= nil then
				return found
			end
		end
	end
	return nil
end

local function collect_texts(node: any, out: { string }?)
	local buf: { string } = out or {}
	if type(node) ~= "table" then
		return buf
	end
	if node.kind == "span" and type(node.text) == "string" then
		table.insert(buf, node.text)
	end
	if type(node.props) == "table" and type(node.props.label) == "string" then
		table.insert(buf, node.props.label)
	end
	if type(node.props) == "table" and type(node.props.head) == "string" then
		table.insert(buf, node.props.head)
	end
	if type(node.children) == "table" then
		for _, ch in ipairs(node.children) do
			collect_texts(ch, buf)
		end
	end
	return buf
end

-- ============================================================================
-- 1. Domain `config_form`：缺失 / 合法 / 损坏解析、校验、无损合并与编码
-- ============================================================================

test("from_raw_json handles missing, valid, and corrupt JSON", function()
	local m = config_form.from_raw_json(nil, json_decode)
	equal(m.status, "missing", "missing status")
	equal(m.draft.inbox_path, "TASKS.md", "missing defaults inbox_path to TASKS.md")
	equal(#m.draft.scan_paths, 1, "missing has 1 empty scan path row")
	equal(m.draft.scan_paths[1].value, "", "empty scan path value")

	local c = config_form.from_raw_json("{ broken json", json_decode)
	equal(c.status, "corrupt", "corrupt status")
	is_true(c.parse_error ~= nil and c.parse_error ~= "", "corrupt parse_error present")

	local raw = [[{
  "customTop": { "flag": true },
  "sync": {
    "scan_paths": ["~/Notes/work", "./docs/tasks.md"],
    "inbox_path": "~/Notes/inbox.md",
    "scan_interval": "10m",
    "default_tag": "#proj",
    "exclude_tags": ["#archive", "#client/*"],
    "unknownSync": 42
  },
  "agent": {
    "cwd": "~/repo",
    "tag_sessions": {
      "#frontend": { "session": "web", "cwd": "~/repo/web" }
    },
    "unknownAgent": "keep"
  }
}]]
	local ok = config_form.from_raw_json(raw, json_decode)
	equal(ok.status, "ok", "valid status")
	equal(#ok.draft.scan_paths, 2, "2 scan paths")
	equal(ok.draft.scan_paths[1].value, "~/Notes/work", "preserves tilde path")
	equal(ok.draft.scan_paths[2].value, "./docs/tasks.md", "preserves relative path")
	equal(ok.draft.inbox_path, "~/Notes/inbox.md", "preserves inbox path")
	equal(ok.draft.scan_interval, "10m", "preserves scan_interval")
	equal(ok.draft.default_tag, "#proj", "preserves default_tag")
	equal(#ok.draft.exclude_tags, 2, "2 exclude tags")
	equal(ok.draft.agent_cwd, "~/repo", "preserves agent.cwd")
	equal(#ok.draft.tag_sessions, 1, "1 tag session")
	equal(ok.draft.tag_sessions[1].tag, "#frontend", "tag_sessions tag")
	equal(ok.draft.tag_sessions[1].session, "web", "tag_sessions session")
	equal(ok.draft.tag_sessions[1].cwd, "~/repo/web", "tag_sessions cwd")
end)

test("lossless merge preserves unknown fields, omits cleared optionals, never injects format", function()
	local raw = [[{
  "customTop": { "nested": [1, 2] },
  "sync": {
    "scan_paths": ["~/Notes/work"],
    "inbox_path": "~/Notes/inbox.md",
    "scan_interval": "10m",
    "default_tag": "#old",
    "exclude_tags": ["#archive"],
    "extraSync": "stay"
  },
  "agent": {
    "cwd": "~/repo",
    "extraAgent": true
  }
}]]
	local loaded = config_form.from_raw_json(raw, json_decode)
	local draft = loaded.draft
	-- 清空可选字段 scan_interval、default_tag、exclude_tags、agent.cwd
	draft.scan_interval = ""
	draft.default_tag = ""
	draft.exclude_tags = {}
	draft.agent_cwd = ""

	local merged = config_form.build_merged_table(draft, loaded.raw_root, "/work/proj", "/Users/dev")
	equal(merged.format, nil, "must never inject internal format field")
	equal(merged.customTop.nested[2], 2, "preserves unknown top-level field")
	equal(merged.sync.extraSync, "stay", "preserves unknown sync field")
	equal(merged.sync.scan_interval, nil, "clears empty scan_interval")
	equal(merged.sync.default_tag, nil, "clears empty default_tag")
	equal(merged.sync.exclude_tags, nil, "clears empty exclude_tags")
	equal(merged.agent.cwd, nil, "clears empty agent.cwd")
	equal(merged.agent.extraAgent, true, "preserves unknown agent field so agent object stays")

	local encoded = config_form.encode_json(merged)
	is_true(encoded:find('"format"', 1, true) == nil, "encoded JSON has no format key")
	contains(encoded, '"~/Notes/work"', "preserves tilde path in output")

	-- 必须能被 config.load_config 无错加载且 is_valid_config == true
	local cfg, err = config.load_config("/work/proj", "/Users/dev", function()
		return encoded
	end, json_decode)
	equal(err, nil, "config.load_config no error")
	is_true(config.is_valid_config(cfg), "loaded config is valid")
end)

test("lossless roundtrip preserves empty arrays and unknown keys inside agent.tag_sessions entries", function()
	local raw = [[{"extra":[],"nested":{"emptyArr":[],"emptyObj":{}},"sync":{"scan_paths":["~/Notes"],"inbox_path":"~/Notes/inbox.md"},"agent":{"tag_sessions":{"#x":{"session":"x","cwd":".","extra":true,"tags":[]}}}}]]
	local loaded = config_form.from_raw_json(raw, json_decode)
	equal(loaded.status, "ok", "valid status")

	-- 修改路由的 session，同时保持未知键 extra 与空数组 tags: [] 以及顶层 extra: []
	loaded.draft.tag_sessions[1].session = "x2"
	local merged = config_form.build_merged_table(loaded.draft, loaded.raw_root, "/work/proj", "/Users/dev")
	local encoded = config_form.encode_json(merged, loaded.empty_array_paths)

	contains(encoded, '"extra": []', "preserves top-level empty array")
	contains(encoded, '"emptyArr": []', "preserves nested empty array")
	contains(encoded, '"emptyObj": {}', "preserves nested empty object")
	contains(encoded, '"session": "x2"', "applies updated session")
	contains(encoded, '"extra": true', "preserves unknown key inside tag_sessions entry")
	contains(encoded, '"tags": []', "preserves empty array inside tag_sessions entry")
end)

test("validate catches all syntax errors and emits non-blocking path warnings", function()
	local draft = config_form.empty_draft()
	draft.scan_paths = { { id = 1, value = "   " } }
	draft.inbox_path = "~/Notes/dir/"
	draft.scan_interval = "30s"
	draft.default_tag = "#bad tag"
	draft.tag_sessions = {
		{ id = 10, tag = "#dup", session = "s1", cwd = "" },
		{ id = 11, tag = "#dup", session = "", cwd = "~/repo" },
	}

	local v = config_form.validate(draft, {
		root = "/work/proj",
		home = "/Users/dev",
		file_exists = function() return false end,
		is_existing_dir = function() return false end,
	})
	is_true(v.has_errors, "has hard errors")
	equal(v.scan_paths_error, nil, "empty scan_paths is optional and has no error")
	is_true(v.inbox_path_error ~= nil, "directory inbox_path error")
	is_true(v.scan_interval_error ~= nil, "< 60s scan_interval error")
	is_true(v.default_tag_error ~= nil, "space in default_tag error")
	is_true(v.tag_session_errors[10] ~= nil and v.tag_session_errors[10].cwd ~= nil, "missing cwd error")
	is_true(v.tag_session_errors[11] ~= nil and v.tag_session_errors[11].tag ~= nil, "duplicate tag error")
	is_true(v.tag_session_errors[11] ~= nil and v.tag_session_errors[11].session ~= nil, "missing session error")

	-- 语法合法但磁盘路径不存在（单项目 default_tag 场景）：不拦截保存，仅出黄字警告
	local valid_draft = config_form.empty_draft()
	valid_draft.scan_paths = { { id = 1, value = "~/NotCreatedYet" } }
	valid_draft.inbox_path = "~/NotCreatedYet/inbox.md"
	valid_draft.scan_interval = "2m"
	valid_draft.default_tag = "#work"
	valid_draft.exclude_tags = { "#work" }
	valid_draft.agent_cwd = "~/NoSuchDir"
	local v2 = config_form.validate(valid_draft, {
		root = "/work/proj",
		home = "/Users/dev",
		file_exists = function() return false end,
		is_existing_dir = function() return false end,
	})
	equal(v2.has_errors, false, "non-existent paths do not block save")
	is_true(v2.scan_path_warnings[1] ~= nil, "scan_path warning present")
	is_true(v2.inbox_path_warning ~= nil, "inbox_path parent warning present")
	is_true(v2.exclude_tags_warning ~= nil, "default_tag vs exclude_tags conflict warning present")
	is_true(v2.agent_cwd_warning ~= nil, "agent_cwd warning present")

	-- 多仓库 tag_sessions 路径不存在（不配 default_tag）：同样仅出黄字警告不拦截保存
	local multi_draft = config_form.empty_draft()
	multi_draft.inbox_path = "~/NotCreatedYet/inbox.md"
	multi_draft.tag_sessions = {
		{ id = 20, tag = "#api", session = "api", cwd = "~/NoSuchApiDir" },
	}
	local v2_multi = config_form.validate(multi_draft, {
		root = "/work/proj",
		home = "/Users/dev",
		file_exists = function() return false end,
		is_existing_dir = function() return false end,
	})
	equal(v2_multi.has_errors, false, "multi-repo draft without default_tag passes validation")
	is_true(v2_multi.tag_session_warnings[20] ~= nil, "tag_session cwd warning present")
	equal(v2_multi.tag_sessions_conflict_error, nil, "no conflict error without default_tag")

	-- 跨字段互斥：sync.default_tag 与 ≥ 1 条非空 agent.tag_sessions 行互斥，表单硬拦截且两端报错
	local conflict_draft = config_form.empty_draft()
	conflict_draft.default_tag = "#work"
	conflict_draft.tag_sessions = {
		{ id = 30, tag = "#api", session = "api", cwd = "~/repo/api" },
	}
	local v_conflict = config_form.validate(conflict_draft, {
		root = "/work/proj",
		home = "/Users/dev",
		file_exists = function() return true end,
		is_existing_dir = function() return true end,
	})
	equal(v_conflict.has_errors, true, "default_tag + tag_sessions blocks save")
	is_true(v_conflict.default_tag_error ~= nil, "default_tag_error set on conflict")
	is_true(v_conflict.tag_sessions_conflict_error ~= nil, "tag_sessions_conflict_error set on conflict")

	-- 即使 tag_sessions 仅填写了其中一个字段（如仅 tag），也视为非空行触发互斥
	conflict_draft.tag_sessions = {
		{ id = 31, tag = "#api", session = "", cwd = "" },
	}
	local v_partial_conflict = config_form.validate(conflict_draft, {
		root = "/work/proj",
		home = "/Users/dev",
		file_exists = function() return true end,
		is_existing_dir = function() return true end,
	})
	equal(v_partial_conflict.has_errors, true, "partial tag_session row still triggers conflict")
	is_true(v_partial_conflict.default_tag_error ~= nil, "default_tag_error set for partial row")
	is_true(v_partial_conflict.tag_sessions_conflict_error ~= nil, "tag_sessions_conflict_error set for partial row")

	-- 若 default_tag 本身格式非法且同时存在非空 tag_sessions 行，格式错误与互斥错误均保留
	conflict_draft.default_tag = "#bad tag"
	local v_bad_and_conflict = config_form.validate(conflict_draft, {
		root = "/work/proj",
		home = "/Users/dev",
		file_exists = function() return true end,
		is_existing_dir = function() return true end,
	})
	equal(v_bad_and_conflict.has_errors, true, "invalid default_tag + tag_sessions blocks save")
	contains(v_bad_and_conflict.default_tag_error or "", "不含空格", "preserves format error on default_tag")
	contains(v_bad_and_conflict.default_tag_error or "", "标签路由", "appends conflict error on default_tag")
	is_true(v_bad_and_conflict.tag_sessions_conflict_error ~= nil, "tag_sessions_conflict_error still set")

	-- 全空草稿路由行（点击添加路由未填写）不触发互斥
	local blank_row_draft = config_form.empty_draft()
	blank_row_draft.default_tag = "#work"
	blank_row_draft.tag_sessions = {
		{ id = 32, tag = " ", session = "", cwd = "" },
	}
	local v_blank_row = config_form.validate(blank_row_draft, {
		root = "/work/proj",
		home = "/Users/dev",
		file_exists = function() return true end,
		is_existing_dir = function() return true end,
	})
	equal(v_blank_row.has_errors, false, "blank tag_session draft row does not trigger conflict")
	equal(v_blank_row.default_tag_error, nil, "no default_tag_error for blank row")
	equal(v_blank_row.tag_sessions_conflict_error, nil, "no tag_sessions_conflict_error for blank row")

	-- 清空 default_tag 后立即解阻
	conflict_draft.default_tag = ""
	conflict_draft.tag_sessions = {
		{ id = 33, tag = "#api", session = "api", cwd = "~/repo/api" },
	}
	local v_resolved = config_form.validate(conflict_draft, {
		root = "/work/proj",
		home = "/Users/dev",
		file_exists = function() return true end,
		is_existing_dir = function() return true end,
	})
	equal(v_resolved.has_errors, false, "clearing default_tag resolves conflict")
	equal(v_resolved.default_tag_error, nil, "default_tag_error cleared")
	equal(v_resolved.tag_sessions_conflict_error, nil, "tag_sessions_conflict_error cleared")

	-- 默认空白草稿（预填 inbox_path = TASKS.md，scan_paths 留空）：直接通过校验，输出省略 scan_paths，且可被 config.load_config 合法加载并扫描
	local inbox_only_draft = config_form.empty_draft()
	equal(inbox_only_draft.inbox_path, "TASKS.md", "empty_draft prefills TASKS.md")
	local v3 = config_form.validate(inbox_only_draft, {
		root = "/work/proj",
		home = "/Users/dev",
		file_exists = function() return false end,
		is_existing_dir = function() return true end,
	})
	equal(v3.has_errors, false, "inbox_path-only draft passes validation")
	equal(v3.scan_paths_error, nil, "inbox_path-only draft has no scan_paths_error")
	local merged_only = config_form.build_merged_table(inbox_only_draft, nil, "/work/proj", "/Users/dev")
	equal(merged_only.sync.scan_paths, nil, "empty scan_paths omitted from merged table")
	equal(merged_only.sync.inbox_path, "TASKS.md", "inbox_path preserved")
	local encoded_only = config_form.encode_json(merged_only)
	local cfg_only, err_only = config.load_config("/work/proj", "/Users/dev", function()
		return encoded_only
	end, json_decode)
	equal(err_only, nil, "inbox_path-only board.json loads without fatal error")
	is_true(config.can_scan(cfg_only), "inbox_path-only config can scan")
	is_true(config.is_valid_config(cfg_only), "inbox_path-only config is valid")
end)

-- ============================================================================
-- 2. View 渲染：工具栏入口、空态入口、浮层各状态（正常 / 损坏 / 关闭确认）
-- ============================================================================

test("board_view renders config button in toolbar and inline config page when config missing", function()
	local ui = make_ui()
	local proj = board_model.project({}, board_model.default_layout(), {
		today = "2026-12-22",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = false,
		show_done = false,
	})
	local view = board_view.build(ui, proj, board_model.default_layout(), {
		project_name = "demo",
		project_root = "/work/demo",
		view = "priority",
		slice = "all",
		search = "",
		hide_future_start = false,
		show_done = false,
		layout_corrupt = false,
		missing_config = true,
		config_error = "Missing .tern/mdboard.json",
		cols = 120,
	})

	local toolbar_btn = find_node_by_key(view.main, "btn-config")
	is_true(toolbar_btn ~= nil, "toolbar has btn-config")
	equal(toolbar_btn.props.actions.click, "open-config-editor", "toolbar btn triggers open-config-editor")

	local modal_cfg = find_node_by_key(view.layer, "modal-config-editor")
	is_true(modal_cfg ~= nil, "missing config renders modal-config-editor directly in layer")
	is_true(find_node_by_key(modal_cfg, "cfg-save") ~= nil, "config overlay has save button")
	is_true(find_node_by_key(modal_cfg, "cfg-cancel") == nil, "locked config overlay omits cancel button")
	is_true(find_node_by_key(modal_cfg, "cfg-sec-maintenance") == nil, "locked config overlay hides maintenance section")

	-- sync 分区首项为收件箱文件（placeholder = TASKS.md），其次为可选扫描路径
	local sec_sync = find_node_by_key(modal_cfg, "cfg-sec-sync")
	is_true(sec_sync ~= nil, "cfg-sec-sync rendered")
	equal(sec_sync.children[2].props.key, "cfg-field-inbox", "inbox_path is first field in sync section")
	equal(sec_sync.children[3].props.key, "cfg-field-scan-paths", "scan_paths is second field in sync section")
	local inbox_input = find_node_by_key(modal_cfg, "cfg-inbox-path")
	is_true(inbox_input ~= nil, "cfg-inbox-path input rendered")
	equal(inbox_input.props.placeholder, "TASKS.md", "inbox_path placeholder is TASKS.md")
end)

test("board_config_view renders corrupt banner, overwrite confirm, close confirm, and maintenance section", function()
	local ui = make_ui()
	local draft = config_form.empty_draft()
	local v = config_form.validate(draft, { root = "/work/demo", home = "/Users/dev" })

	local corrupt_overlay = board_config_view.build_overlay(ui, {
		locked = false,
		config_path = "/work/demo/.tern/mdboard.json",
		status = "corrupt",
		parse_error = "unexpected EOF",
		draft = draft,
		cursors = {},
		exclude_tag_input = "",
		validation = v,
		dirty = false,
		saving = false,
		close_confirm = false,
		overwrite_confirm = false,
	}, 100)
	is_true(find_node_by_key(corrupt_overlay, "cfg-corrupt-banner") ~= nil, "corrupt banner rendered")
	is_true(find_node_by_key(corrupt_overlay, "cfg-sec-maintenance") == nil, "corrupt state hides maintenance section")
	local save_btn = find_node_by_key(corrupt_overlay, "cfg-save")
	equal(save_btn.props.actions.click, "config-request-overwrite", "corrupt state routes save to overwrite confirm")

	local close_overlay = board_config_view.build_overlay(ui, {
		locked = false,
		config_path = "/work/demo/.tern/mdboard.json",
		status = "ok",
		draft = draft,
		cursors = {},
		exclude_tag_input = "",
		validation = v,
		dirty = true,
		saving = false,
		close_confirm = true,
		overwrite_confirm = false,
	}, 100)
	is_true(find_node_by_key(close_overlay, "cfg-footer-close-confirm") ~= nil, "close confirm rendered when dirty")
	is_true(find_node_by_key(close_overlay, "cfg-close-discard") ~= nil, "discard button rendered")
	is_true(find_node_by_key(close_overlay, "cfg-sec-maintenance") ~= nil, "ok state renders maintenance section")
	local clean_btn = find_node_by_key(close_overlay, "cfg-clean-done")
	is_true(clean_btn ~= nil, "clean-done button rendered in maintenance section")
	equal(clean_btn.props.actions.click, "config-clean-done-request", "clean-done button triggers request action")

	local confirm_overlay = board_config_view.build_overlay(ui, {
		locked = false,
		config_path = "/work/demo/.tern/mdboard.json",
		status = "ok",
		draft = draft,
		cursors = {},
		exclude_tag_input = "",
		validation = v,
		dirty = false,
		saving = false,
		close_confirm = false,
		overwrite_confirm = false,
		clean_done_plan = {
			cutoff_date = "2026-11-22",
			candidates = {
				{ id_key = "a1", line = 1, raw_text = "- [x] old ✅ 2026-10-01 🆔 A1", source_path = "/work/demo/notes/a.md" },
			},
			skipped_live_pane = 1,
			skipped_unknown_source = 0,
			skipped_duplicate_id = 0,
			skipped_missing_date = 0,
			skipped_recent = 0,
			total_skipped_protected = 1,
			blocked_incomplete_scan = false,
		},
		clean_done_cleaning = false,
	}, 100)
	is_true(find_node_by_key(confirm_overlay, "cfg-clean-done-confirm-box") ~= nil, "inline confirm box rendered")
	is_true(find_node_by_key(confirm_overlay, "cfg-clean-done-confirm") ~= nil, "confirm delete button rendered")
	is_true(find_node_by_key(confirm_overlay, "cfg-clean-done-cancel") ~= nil, "cancel delete button rendered")
end)

-- ============================================================================
-- 3. Host 端到端闭环：首次配置落盘 -> 热重载 -> 自动触发扫描 + 未保存关闭确认 + 损坏重建
-- ============================================================================

test("board_host config_editor end-to-end flow: missing -> edit -> dirty close guard -> save & reload", function()
	local files: { [string]: string } = {}
	local reloaded_roots: { string } = {}
	local scan_triggers = 0
	local missing = true

	board_host.set_ports({
		store_format = 1,
		home = function() return "/Users/dev" end,
		data_dir = function() return "/tmp/tb-data" end,
		kv_get = function() return nil end,
		kv_set = function() end,
		read_text = function(p: string)
			return files[p], nil
		end,
		write_text = function(p: string, content: string)
			files[p] = content
			return true, nil
		end,
		file_exists = function(p: string)
			return files[p] ~= nil
		end,
		is_existing_dir = function() return true end,
		json_decode = json_decode,
		decode_json_raw = function(_p: string, raw: string)
			return json_decode(raw), nil
		end,
		read_json = function() return nil, nil end,
		write_json = function() return true, nil end,
		reload_project_config = function(root: string)
			table.insert(reloaded_roots, root)
			missing = false
			return true, nil
		end,
		system = require("../lib/infra/platform/system").create({ os_name = "macos" }),
		get_project_tasks_snapshot = function(pid: string, root: string?)
			return {
				pid = pid,
				root = root or "/work/demo",
				name = "demo",
				rev = if missing then 0 else 1,
				epoch = if missing then 0 else 1,
				missing_config = missing,
				config_error = if missing then "Missing .tern/mdboard.json" else nil,
				scan_paths_error = if missing then "Missing .tern/mdboard.json" else nil,
				inbox_path_error = if missing then "Missing .tern/mdboard.json" else nil,
				has_scanned = not missing,
				is_syncing = false,
				scan_incomplete = false,
				has_sync_conflicts = false,
				src_map = {},
				duplicate_keys = {},
				available_tags = {},
			}
		end,
		trigger_scan_direct = function(_pid: string, _root: string?, on_done: ((any) -> ())?)
			scan_triggers += 1
			if on_done then
				on_done({ ok = true })
			end
			return true, nil
		end,
	})

	local blk = board_host.create_block()
	local cx: any = {
		pane = 42,
		cwd = "/work/demo",
		cols = 120,
		render = function() end,
		save = function() end,
		frame = function() end,
	}
	local st = blk.init(cx, { "/work/demo" }, {})
	equal(st.missing_config, true, "starts in missing_config state")
	-- 缺失配置时自动进入内联配置页面，无需先点空态按钮
	is_true(
		st.active_modal ~= nil and st.active_modal.kind == "config_editor" and (st.active_modal :: any).locked == true,
		"missing config opens locked inline config page automatically"
	)

	-- 内联配置页点击聚焦并通过 paste 键盘事件粘贴扫描路径，再验证视图渲染的 input.text
	blk.event(st, { ev = "focus", id = "main.inline-config-editor.cfg-sec-sync.cfg-field-scan-paths.cfg-scan-row-1.cfg-scan-path-1" } :: any, cx)
	local pasted = blk.key(st, { name = "paste", text = "~/Notes/work" } :: any, cx)
	equal(pasted, true, "paste key event handled on focused scan_path input")
	-- 同时添加第二条路径与一条路由，确保渲染所有删除按钮并校验全部 button variant 合法
	blk.event(st, { ev = "action", act = "config-add-scan-path" } :: any, cx)
	blk.event(st, { ev = "action", act = "config-add-tag-session" } :: any, cx)
	local rendered_inline = board_config_view.build_overlay(make_ui(), {
		locked = true,
		focused_field = "cfg-scan-path-1",
		config_path = "/work/demo/.tern/mdboard.json",
		status = "missing",
		draft = (st.active_modal :: any).draft,
		cursors = (st.active_modal :: any).cursors,
		exclude_tag_input = "",
		validation = (st.active_modal :: any).validation,
		dirty = true,
		saving = false,
		close_confirm = false,
		overwrite_confirm = false,
	}, 120)
	is_true(find_node_by_key(rendered_inline, "cfg-rm-scan-path-1") ~= nil, "remove scan_path button rendered")
	is_true(find_node_by_key(rendered_inline, "cfg-rm-ts-3") ~= nil, "remove tag_session button rendered")
	blk.event(st, { ev = "action", act = "config-remove-scan-path", value = "2" } :: any, cx)
	blk.event(st, { ev = "action", act = "config-remove-tag-session", value = "3" } :: any, cx)
	local sp_node = find_node_by_key(rendered_inline, "cfg-scan-path-1")
	local inbox_node = find_node_by_key(rendered_inline, "cfg-inbox-path")
	is_true(sp_node ~= nil, "cfg-scan-path-1 rendered")
	equal(sp_node.props.text, "~/Notes/work", "input node uses text prop with pasted path")
	equal(type(sp_node.props.cursor), "number", "focused input node has numeric cursor")
	equal(inbox_node.props.cursor, nil, "unfocused input node has nil cursor")
	blk.event(st, { ev = "edit", id = "main.inline-config-editor.cfg-inbox-path", text = "~/Notes/inbox.md" } :: any, cx)
	blk.event(st, { ev = "action", act = "config-save" } :: any, cx)
	equal(st.active_modal, nil, "inline config closes after save")
	is_true(files["/work/demo/.tern/mdboard.json"] ~= nil, "board.json written")
	equal(#reloaded_roots, 1, "reload_project_config invoked")
	equal(scan_triggers, 1, "trigger_scan_direct invoked after save")
	equal(st.missing_config, false, "board leaves missing_config state")

	-- 配置正常后，点工具栏按钮打开同一个主区配置页面（非锁定，可返回看板/再次点击收起，不渲染 layer 浮层）
	blk.event(st, { ev = "action", act = "open-config-editor" } :: any, cx)
	is_true(
		st.active_modal ~= nil and st.active_modal.kind == "config_editor" and (st.active_modal :: any).locked == false,
		"toolbar opens same inline config page in unlocked mode"
	)
	blk.event(st, { ev = "action", act = "open-config-editor" } :: any, cx)
	equal(st.active_modal, nil, "clicking toolbar config button again closes clean config page")

	blk.event(st, { ev = "action", act = "open-config-editor" } :: any, cx)
	blk.event(st, { ev = "edit", id = "main.inline-config-editor.cfg-default-tag", text = "#work" } :: any, cx)
	blk.event(st, { ev = "action", act = "open-config-editor" } :: any, cx)
	is_true(st.active_modal ~= nil and (st.active_modal :: any).close_confirm == true, "dirty toggle asks confirmation")
	blk.event(st, { ev = "action", act = "open-config-editor" } :: any, cx)
	is_true(
		st.active_modal ~= nil and (st.active_modal :: any).close_confirm == true and (st.active_modal :: any).draft.default_tag == "#work",
		"repeated toolbar toggle never discards dirty draft without explicit discard"
	)
	blk.event(st, { ev = "action", act = "config-cancel-close" } :: any, cx)
	equal((st.active_modal :: any).close_confirm, false, "cancel close keeps editing")
	blk.event(st, { ev = "action", act = "config-discard-close" } :: any, cx)
	equal(st.active_modal, nil, "discard returns to board")

	-- 损坏 JSON：打开后直接点 config-save 必须被拦截进入 overwrite_confirm，未确认前不覆写磁盘
	files["/work/demo/.tern/mdboard.json"] = "{ invalid json"
	blk.event(st, { ev = "action", act = "open-config-editor" } :: any, cx)
	equal((st.active_modal :: any).status, "corrupt", "detects corrupt JSON")
	blk.event(st, { ev = "edit", id = "layer.modal-config-editor.cfg-scan-path-1", text = "~/Notes/new" } :: any, cx)
	blk.event(st, { ev = "edit", id = "layer.modal-config-editor.cfg-inbox-path", text = "~/Notes/new.md" } :: any, cx)
	blk.event(st, { ev = "action", act = "config-save" } :: any, cx)
	is_true(st.active_modal ~= nil and (st.active_modal :: any).overwrite_confirm == true, "corrupt blocks silent overwrite")
	equal(files["/work/demo/.tern/mdboard.json"], "{ invalid json", "disk file untouched before overwrite confirm")

	blk.event(st, { ev = "action", act = "config-confirm-overwrite" } :: any, cx)
	equal(st.active_modal, nil, "modal closes after confirmed overwrite")
	contains(files["/work/demo/.tern/mdboard.json"], "~/Notes/new.md", "new config written after confirm")

	local all_text = table.concat(collect_texts(board_config_view.build_overlay(make_ui(), {
		locked = false,
		config_path = "/work/demo/.tern/mdboard.json",
		status = "ok",
		draft = config_form.empty_draft(),
		cursors = {},
		exclude_tag_input = "",
		validation = config_form.validate(config_form.empty_draft(), { root = "/work/demo", home = "/Users/dev" }),
		dirty = false,
		saving = false,
		close_confirm = false,
		overwrite_confirm = false,
	}, 100)), " ")
	contains(all_text, "项目配置", "overlay title rendered")

	blk.unmount(st, cx)
	board_host.set_ports(nil)
end)

test("external config fix via subscribe_tasks callback exits inline config editor without nil cx error", function()
	local t: any = tern
	local prev_pane = t.pane
	t.pane = {
		list = function()
			return { { pane = 99 } }
		end,
	}
	local subscribed_listener: ((pid: string) -> ())? = nil
	local missing = true
	local rev = 0
	local render_count = 0
	local focus_calls: { any } = {}

	board_host.set_ports({
		store_format = 1,
		home = function() return "/Users/dev" end,
		data_dir = function() return "/tmp/tb-data" end,
		kv_get = function() return nil end,
		kv_set = function() end,
		read_text = function() return nil, nil end,
		write_text = function() return true, nil end,
		file_exists = function() return false end,
		is_existing_dir = function() return true end,
		json_decode = json_decode,
		decode_json_raw = function(_p: string, raw: string)
			return json_decode(raw), nil
		end,
		read_json = function() return nil, nil end,
		write_json = function() return true, nil end,
		system = require("../lib/infra/platform/system").create({ os_name = "macos" }),
		subscribe_tasks = function(listener: (pid: string) -> ())
			subscribed_listener = listener
		end,
		unsubscribe_tasks = function()
			subscribed_listener = nil
		end,
		get_project_tasks_snapshot = function(pid: string, root: string?)
			return {
				pid = pid,
				root = root or "/work/ext",
				name = "ext",
				rev = rev,
				epoch = rev,
				missing_config = missing,
				config_error = if missing then "Missing .tern/mdboard.json" else nil,
				scan_paths_error = if missing then "Missing .tern/mdboard.json" else nil,
				inbox_path_error = if missing then "Missing .tern/mdboard.json" else nil,
				has_scanned = not missing,
				is_syncing = false,
				scan_incomplete = false,
				has_sync_conflicts = false,
				src_map = {},
				duplicate_keys = {},
				available_tags = {},
			}
		end,
	})

	local blk = board_host.create_block()
	local cx: any = {
		pane = 99,
		cwd = "/work/ext",
		cols = 120,
		render = function()
			render_count += 1
		end,
		save = function() end,
		frame = function(_self: any, ops: any)
			table.insert(focus_calls, ops)
		end,
	}
	local st = blk.init(cx, { "/work/ext" }, {})
	is_true(
		st.active_modal ~= nil and st.active_modal.kind == "config_editor" and (st.active_modal :: any).locked == true,
		"starts with locked inline config page"
	)
	is_true(subscribed_listener ~= nil, "subscribe_tasks registered listener")

	-- 模拟外部补齐 .tern/mdboard.json 后 sync_host 通过订阅通知刷新看板
	missing = false
	rev = 1
	(subscribed_listener :: (string) -> ())(st.pid)

	equal(st.missing_config, false, "board leaves missing_config after subscription update")
	equal(st.active_modal, nil, "inline config editor exits automatically without crashing")
	is_true(render_count >= 1, "peer re-rendered after subscription update")

	blk.unmount(st, cx)
	board_host.set_ports(nil)
	t.pane = prev_pane
end)

test("path existence check defers until blur or add-scan-path instead of while typing", function()
	local disk_checks = 0
	board_host.set_ports({
		store_format = 1,
		home = function() return "/Users/dev" end,
		data_dir = function() return "/tmp/tb-data" end,
		kv_get = function() return nil end,
		kv_set = function() end,
		read_text = function() return nil, nil end,
		write_text = function() return true, nil end,
		file_exists = function()
			disk_checks += 1
			return false
		end,
		is_existing_dir = function()
			disk_checks += 1
			return false
		end,
		json_decode = json_decode,
		decode_json_raw = function(_p: string, raw: string)
			return json_decode(raw), nil
		end,
		read_json = function() return nil, nil end,
		write_json = function() return true, nil end,
		system = require("../lib/infra/platform/system").create({ os_name = "macos" }),
		get_project_tasks_snapshot = function(pid: string, root: string?)
			return {
				pid = pid,
				root = root or "/work/lazy",
				name = "lazy",
				rev = 0,
				epoch = 0,
				missing_config = true,
				config_error = "Missing .tern/mdboard.json",
				scan_paths_error = "Missing .tern/mdboard.json",
				inbox_path_error = "Missing .tern/mdboard.json",
				has_scanned = false,
				is_syncing = false,
				scan_incomplete = false,
				has_sync_conflicts = false,
				src_map = {},
				duplicate_keys = {},
				available_tags = {},
			}
		end,
	})

	local blk = board_host.create_block()
	local frame_ops: { any } = {}
	local cx: any = {
		pane = 77,
		cwd = "/work/lazy",
		cols = 120,
		render = function() end,
		save = function() end,
		frame = function(_self: any, ops: any)
			table.insert(frame_ops, ops)
		end,
	}
	local st = blk.init(cx, { "/work/lazy" }, {})
	disk_checks = 0

	-- 聚焦并边输入：不触发磁盘存在性检查，也不产生路径不存在警告
	blk.event(st, { ev = "focus", id = "main.inline-config-editor.cfg-scan-path-1" } :: any, cx)
	blk.event(st, { ev = "edit", id = "main.inline-config-editor.cfg-scan-path-1", text = "~/NotYet" } :: any, cx)
	equal(disk_checks, 0, "typing does not hit disk for path existence")
	equal((st.active_modal :: any).validation.scan_path_warnings[1], nil, "no path warning while typing")

	-- 离开焦点（切到 inbox 输入框）时触发磁盘存在性检查并显示警告
	blk.event(st, { ev = "focus", id = "main.inline-config-editor.cfg-inbox-path" } :: any, cx)
	is_true(disk_checks > 0, "blur triggers disk path existence check")
	is_true((st.active_modal :: any).validation.scan_path_warnings[1] ~= nil, "warning appears after blur")

	-- 点击「+ 添加路径」时应立即向宿主发送指向新行完整 node_id 的 focus frame，且可直接粘贴无需手动 focus
	frame_ops = {}
	blk.event(st, { ev = "action", act = "config-add-scan-path" } :: any, cx)
	is_true(#frame_ops >= 1, "add-scan-path emits focus frame")
	equal(
		frame_ops[#frame_ops][1][2],
		"layer.modal-config-editor.cfg-sec-sync.cfg-field-scan-paths.cfg-scan-row-2.cfg-scan-path-2",
		"add-scan-path focuses new scan_path input with full node_id"
	)
	disk_checks = 0
	local pasted_row2 = blk.key(st, { name = "paste", text = "~/AlsoMissing" } :: any, cx)
	equal(pasted_row2, true, "paste works immediately on newly added scan_path row")
	equal(disk_checks, 0, "typing/pasting in row 2 does not hit disk")
	equal((st.active_modal :: any).validation.scan_path_warnings[2], nil, "no warning while typing row 2")
	blk.event(st, { ev = "action", act = "config-add-scan-path" } :: any, cx)
	is_true(disk_checks > 0, "add-scan-path triggers disk check")
	is_true((st.active_modal :: any).validation.scan_path_warnings[2] ~= nil, "row 2 warning appears on add-scan-path")

	blk.unmount(st, cx)
	board_host.set_ports(nil)
end)

-- 真实按 `=` 拆分渲染按钮的 `actions.click` 并派发至 `blk.event`，防止 `:`/`=` 协议回归
local function click_rendered_button(blk: any, st: any, cx: any, tree: any, button_key: string)
	local btn = find_node_by_key(tree, button_key)
	is_true(btn ~= nil, "rendered button exists: " .. button_key)
	local raw_click = if type(btn.props) == "table" and type(btn.props.actions) == "table"
		then btn.props.actions.click
		else nil
	is_true(type(raw_click) == "string" and raw_click ~= "", "button has actions.click: " .. button_key)
	local act, val = (raw_click :: string):match("^([^=]+)=(.*)$")
	if act == nil then
		act = raw_click :: string
		val = ""
	end
	blk.event(st, { ev = "action", act = act, value = val } :: any, cx)
end

test("R-06: config overlay protocol uses = actions, board.ed-wrap-row, and standard overlay props", function()
	local cfg_json = [[{
  "sync": {
    "scan_paths": ["~/Notes/a", "~/Notes/b"],
    "inbox_path": "~/Notes/inbox.md",
    "exclude_tags": ["#archive", "#wip"]
  },
  "agent": {
    "tag_sessions": {
      "#api": { "session": "api", "cwd": "~/repo/api" },
      "#web": { "session": "web", "cwd": "~/repo/web" }
    }
  }
}]]
	local cfg_path = "/work/proto/.tern/mdboard.json"
	board_host.set_ports({
		store_format = 1,
		home = function() return "/Users/dev" end,
		data_dir = function() return "/tmp/tb-data" end,
		kv_get = function() return nil end,
		kv_set = function() end,
		read_text = function(path: string)
			if path == cfg_path then
				return cfg_json, nil
			end
			return nil, nil
		end,
		write_text = function() return true, nil end,
		file_exists = function(path: string) return path == cfg_path end,
		is_existing_dir = function() return true end,
		json_decode = json_decode,
		decode_json_raw = function(_p: string, raw: string)
			return json_decode(raw), nil
		end,
		read_json = function() return nil, nil end,
		write_json = function() return true, nil end,
		system = require("../lib/infra/platform/system").create({ os_name = "macos" }),
		get_project_tasks_snapshot = function(pid: string, root: string?)
			return {
				pid = pid,
				root = root or "/work/proto",
				name = "proto",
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
				src_map = {},
				duplicate_keys = {},
				available_tags = {},
			}
		end,
	})

	local blk = board_host.create_block()
	local cx: any = {
		pane = 88,
		cwd = "/work/proto",
		cols = 120,
		render = function() end,
		save = function() end,
		frame = function() end,
	}
	local st = blk.init(cx, { "/work/proto" }, {})
	blk.event(st, { ev = "action", act = "open-config-editor", value = "" } :: any, cx)

	local function render_overlay(): any
		local modal = st.active_modal :: any
		return board_config_view.build_overlay(make_ui(), {
			locked = modal.locked,
			focused_field = st.focused_field,
			config_path = modal.config_path,
			status = modal.status,
			parse_error = modal.parse_error,
			draft = modal.draft,
			cursors = modal.cursors,
			exclude_tag_input = modal.exclude_tag_input,
			exclude_tag_cursor = modal.exclude_tag_cursor,
			exclude_tag_input_error = modal.exclude_tag_input_error,
			validation = modal.validation,
			dirty = modal.dirty,
			saving = modal.saving,
			save_error = modal.save_error,
			close_confirm = modal.close_confirm,
			overwrite_confirm = modal.overwrite_confirm,
		}, 120)
	end

	local tree = render_overlay()
	equal(tree.props.key, "modal-config-editor", "overlay key")
	equal(tree.props.role, "board.modal-config-editor", "overlay role")
	equal(tree.props.anchor, "center", "overlay anchor=center")
	equal(tree.props.size, "lg", "overlay size=lg")
	equal(tree.props.modal, true, "overlay modal=true")
	equal(tree.props.width, nil, "overlay omits non-existent width prop")
	equal(tree.props.actions.outside, "config-close", "overlay uses actions.outside")
	equal(tree.props.actions.close, nil, "overlay omits non-existent actions.close")

	local chips_row = find_node_by_key(tree, "cfg-ex-tags-chips")
	is_true(chips_row ~= nil, "exclude tags chips row rendered")
	local chips_role = if type(chips_row.p) == "table" and chips_row.p.role ~= nil
		then chips_row.p.role
		else chips_row.props.role
	equal(chips_role, "board.ed-wrap-row", "exclude tags chips row uses board.ed-wrap-row")

	local modal = st.active_modal :: any
	local rm_sp_id = modal.draft.scan_paths[2].id
	local rm_ts_id = modal.draft.tag_sessions[1].id

	click_rendered_button(blk, st, cx, tree, "cfg-rm-scan-path-" .. tostring(rm_sp_id))
	equal(#modal.draft.scan_paths, 1, "rendered remove-scan-path button removes row via = protocol")

	tree = render_overlay()
	click_rendered_button(blk, st, cx, tree, "cfg-ex-tag-1")
	equal(#modal.draft.exclude_tags, 1, "rendered remove-exclude-tag button removes tag via = protocol")

	tree = render_overlay()
	click_rendered_button(blk, st, cx, tree, "cfg-rm-ts-" .. tostring(rm_ts_id))
	equal(#modal.draft.tag_sessions, 1, "rendered remove-tag-session button removes route via = protocol")

	blk.unmount(st, cx)
	board_host.set_ports(nil)
end)

test("board_config_view renders default_tag guidance and dual-side conflict errors", function()
	local ui = make_ui()
	local draft = config_form.empty_draft()
	draft.default_tag = "#work"
	draft.tag_sessions = {
		{ id = 10, tag = "#api", session = "api", cwd = "~/repo/api" },
	}
	local validation = config_form.validate(draft, {
		root = "/work/proj",
		home = "/Users/dev",
		file_exists = function() return true end,
		is_existing_dir = function() return true end,
	})
	local tree = board_config_view.build_overlay(ui, {
		locked = false,
		focused_field = nil,
		config_path = "/work/proj/.tern/mdboard.json",
		status = "ok",
		parse_error = nil,
		draft = draft,
		cursors = {},
		exclude_tag_input = "",
		exclude_tag_cursor = 0,
		exclude_tag_input_error = nil,
		validation = validation,
		dirty = true,
		saving = false,
		save_error = nil,
		close_confirm = false,
		overwrite_confirm = false,
	}, 120)

	local dt_input = find_node_by_key(tree, "cfg-default-tag")
	is_true(dt_input ~= nil, "default_tag input rendered")
	local dt_props = if type(dt_input.p) == "table" and dt_input.p.placeholder ~= nil then dt_input.p else dt_input.props
	contains(dt_props.placeholder or "", "单项目筛选", "default_tag placeholder explains single-project filter")
	contains(dt_props.placeholder or "", "互斥", "default_tag placeholder mentions mutual exclusion")

	local dt_field = find_node_by_key(tree, "cfg-field-default-tag")
	local ts_field = find_node_by_key(tree, "cfg-field-tag-sessions")
	is_true(dt_field ~= nil and ts_field ~= nil, "both field groups rendered")

	local function collect_error_texts(node: any, out: { string })
		if type(node) ~= "table" then
			return
		end
		if node.t == "span" and node.s == "error" and type(node.v) == "string" then
			table.insert(out, node.v)
		elseif node.kind == "span" and node.style == "error" and type(node.text) == "string" then
			table.insert(out, node.text)
		end
		for _, child in ipairs(node.children or node.c or {}) do
			collect_error_texts(child, out)
		end
		if type(node.spans) == "table" then
			for _, sp in ipairs(node.spans) do
				collect_error_texts(sp, out)
			end
		end
	end

	local dt_errs: { string } = {}
	collect_error_texts(dt_field, dt_errs)
	local ts_errs: { string } = {}
	collect_error_texts(ts_field, ts_errs)
	is_true(#dt_errs > 0, "default_tag field renders error span on conflict")
	is_true(#ts_errs > 0, "tag_sessions field renders error span on conflict")
	contains(table.concat(dt_errs, " "), "agent.tag_sessions", "default_tag error mentions agent.tag_sessions")
	contains(table.concat(ts_errs, " "), "sync.default_tag", "tag_sessions error mentions sync.default_tag")
end)

print("config_form_test: " .. tostring(cases) .. " cases passed")
return cases
