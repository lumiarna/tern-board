--!strict
-- Clean Architecture / COLA 分层依赖规则与端到端集成不变量测试套件：
-- 1. `window.luau` / `host.luau` ≤ 120 行、全部模块 `--!strict`、iOS 提前返回、按拓扑分片加载全部 `lib/` 模块
-- 2. 严格无环依赖图 + 现行 `MODULE_LAYERS`（Layer N 严禁依赖 Layer > N）+ 拓扑加载顺序一致
-- 3. COLA 零容忍分层依赖门禁（`COLA_TARGET_LAYERS`）与全量 `domain`/`app` 无条件零全局 `tern` 守卫
-- 4. `commands.register()` 按精确顺序注册 6 条 Palette 命令且按上下文控制任务命令可用性
-- 5. Shift Left 架构门禁（Infra Host 负向边界、ARCHITECTURE.md 端口符号一致性、cmd_ports 零死字段）与 SM07 / 调度公平性回归用例

local process = require("@lune/process")
local cmd_ports = require("../lib/app/cmd_ports")
local cmd_session = require("../lib/app/cmd_session")
local command_env = require("../lib/infra/host/command_env")
local commands = require("../lib/adapter/commands")
local config = require("../lib/domain/config")
local const = require("../lib/domain/const")
local draft = require("../lib/app/draft")
local id_allocator = require("../lib/domain/id_allocator")
local omp = require("../lib/infra/agent/omp")
local orchestrator = require("../lib/adapter/orchestrator")
local pane_registry = require("../lib/infra/host/pane_registry")
local state = require("../lib/domain/state")
local task_writeback = require("../lib/domain/task_writeback")
local text = require("../lib/domain/text")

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

local REPO_ROOT = process.cwd

-- Clean Architecture 显式分层表（Layer 1 -> Layer 4，依赖仅允许指向同层或内层）
local MODULE_LAYERS: { [string]: number } = {
	-- Layer 1: 纯原语
	const = 1,
	text = 1,
	path_util = 1,
	worktree_index = 1,
	system_gateway = 1,
	paths = 1,
	-- Layer 2: 领域实体、格式解析/写回、持久化、平台实现与状态机
	system_posix = 2,
	system_windows = 2,
	git_worktree = 2,
	config = 2,
	config_form = 2,
	id_allocator = 2,
	store = 2,
	task_body = 2,
	task_properties = 2,
	task_sanitize = 2,
	task_writeback = 2,
	task_recurrence = 2,
	board_model = 2,
	board_ai = 2,
	reconcile_duplicates = 2,
	state = 2,
	status = 2,
	-- Layer 3: 应用用例与领域服务
	system = 3,
	omp = 3,
	worktree = 3,
	draft = 3,
	cmd_ports = 3,
	source_clean_done = 3,
	source_conflicts = 3,
	source_sync = 3,
	scanner = 3,
	cmd_session = 3,
	cmd_worktree_create = 3,
	cmd_worktree_merge = 3,
	cmd_auto_start = 3,
	-- Layer 4: 接口适配器、命令处理器与组合根
	board_cards = 4,
	board_config_view = 4,
	board_view = 4,
	sync_client = 4,
	sync_host = 4,
	pane_registry = 4,
	command_env = 4,
	agent_probe = 4,
	board_bridge = 4,
	board_host_sync = 4,
	board_host_drag = 4,
	board_host_edit = 4,
	board_host_config = 4,
	board_host_ai = 4,
	board_host = 4,
	commands = 4,
	orchestrator = 4,
	-- Layer 5: Window 组合根（Main Component）
	bootstrap = 5,
}

-- 仅在 Host VM（`host.luau`）运行的模块清单：严禁被 Window VM 模块依赖，也不应由 `window.luau` 预加载
local HOST_ONLY_MODULES: { [string]: boolean } = {
	sync_host = true,
	config_form = true,
	board_model = true,
	board_ai = true,
	board_cards = true,
	board_config_view = true,
	board_view = true,
	board_host_sync = true,
	board_host_drag = true,
	board_host_edit = true,
	board_host_config = true,
	board_host_ai = true,
	board_host = true,
}

type ColaLayer = "domain" | "app" | "infra" | "adapter" | "bootstrap"
type InfraSubdomain = "fs" | "agent" | "worktree" | "host" | "platform"
type ColaTargetSpec = {
	layer: ColaLayer,
	infra_sub: InfraSubdomain?,
}

-- 目标 COLA 分层映射（与 ARCHITECTURE.md 对齐；覆盖全部 `lib/*.luau`）
local COLA_TARGET_LAYERS: { [string]: ColaTargetSpec } = {
	-- Domain (`lib/domain/`): 仅允许依赖同层 domain，目标零 `tern.*`
	const = { layer = "domain" },
	text = { layer = "domain" },
	path_util = { layer = "domain" },
	worktree_index = { layer = "domain" },
	system_gateway = { layer = "domain" },
	id_allocator = { layer = "domain" },
	task_body = { layer = "domain" },
	task_properties = { layer = "domain" },
	task_sanitize = { layer = "domain" },
	task_writeback = { layer = "domain" },
	task_recurrence = { layer = "domain" },
	board_model = { layer = "domain" },
	board_ai = { layer = "domain" },
	state = { layer = "domain" },
	status = { layer = "domain" },
	config = { layer = "domain" },
	config_form = { layer = "domain" },
	reconcile_duplicates = { layer = "domain" },
	-- App (`lib/app/`): 仅允许依赖 domain 与同层 app，目标零 `tern.*`
	draft = { layer = "app" },
	cmd_ports = { layer = "app" },
	source_sync = { layer = "app" },
	source_clean_done = { layer = "app" },
	source_conflicts = { layer = "app" },
	scanner = { layer = "app" },
	cmd_session = { layer = "app" },
	cmd_worktree_create = { layer = "app" },
	cmd_worktree_merge = { layer = "app" },
	cmd_auto_start = { layer = "app" },
	-- Infrastructure (`lib/infra/`): 仅允许依赖 domain 或同子域 infra
	store = { layer = "infra", infra_sub = "fs" },
	paths = { layer = "infra", infra_sub = "fs" },
	omp = { layer = "infra", infra_sub = "agent" },
	agent_probe = { layer = "infra", infra_sub = "agent" },
	git_worktree = { layer = "infra", infra_sub = "worktree" },
	worktree = { layer = "infra", infra_sub = "worktree" },
	pane_registry = { layer = "infra", infra_sub = "host" },
	command_env = { layer = "infra", infra_sub = "host" },
	system_posix = { layer = "infra", infra_sub = "platform" },
	system_windows = { layer = "infra", infra_sub = "platform" },
	system = { layer = "infra", infra_sub = "platform" },
	-- Adapter (`lib/adapter/`): 仅允许依赖 domain / app / 同层 adapter，不直接依赖 infra 实现
	sync_client = { layer = "adapter" },
	sync_host = { layer = "adapter" },
	commands = { layer = "adapter" },
	orchestrator = { layer = "adapter" },
	board_cards = { layer = "adapter" },
	board_config_view = { layer = "adapter" },
	board_view = { layer = "adapter" },
	board_bridge = { layer = "adapter" },
	board_host = { layer = "adapter" },
	board_host_sync = { layer = "adapter" },
	board_host_drag = { layer = "adapter" },
	board_host_edit = { layer = "adapter" },
	board_host_config = { layer = "adapter" },
	board_host_ai = { layer = "adapter" },
	-- Bootstrap (`lib/bootstrap.luau`): Window VM 组合根（Main Component），允许装配内层，但严禁被任何层反向依赖
	bootstrap = { layer = "bootstrap" },
}

-- 非 Domain/App、但保持零宿主 `tern` 耦合的纯视图与纯协议模块清单（防止退化）
local EXTRA_ZERO_HOST_MODULES = {
	"omp",
	"git_worktree",
	"pane_registry",
	"system_posix",
	"system_windows",
	"board_cards",
	"board_config_view",
	"board_view",
}

local function is_cola_dep_allowed(from_spec: ColaTargetSpec, to_spec: ColaTargetSpec): boolean
	if from_spec.layer == "domain" then
		return to_spec.layer == "domain"
	elseif from_spec.layer == "app" then
		return to_spec.layer == "domain" or to_spec.layer == "app"
	elseif from_spec.layer == "infra" then
		if to_spec.layer == "domain" then
			return true
		end
		return to_spec.layer == "infra" and from_spec.infra_sub ~= nil and from_spec.infra_sub == to_spec.infra_sub
	elseif from_spec.layer == "adapter" then
		return to_spec.layer == "domain" or to_spec.layer == "app" or to_spec.layer == "adapter"
	elseif from_spec.layer == "bootstrap" then
		return to_spec.layer == "domain"
			or to_spec.layer == "app"
			or to_spec.layer == "infra"
			or to_spec.layer == "adapter"
	end
	return false
end

local function format_cola_spec(spec: ColaTargetSpec): string
	if spec.layer == "infra" and spec.infra_sub ~= nil then
		return "infra/" .. spec.infra_sub
	end
	return spec.layer
end

local function expected_cola_rel_dir(spec: ColaTargetSpec): string
	if spec.layer == "bootstrap" then
		return ""
	elseif spec.layer == "infra" and spec.infra_sub ~= nil then
		return "infra/" .. spec.infra_sub
	end
	return spec.layer
end

type LibModuleEntry = {
	name: string,
	rel_dir: string,
	rel_path: string,
	mod_path: string,
	full_path: string,
}

local function collect_lib_modules(): ({ LibModuleEntry }, { [string]: LibModuleEntry }, { [string]: LibModuleEntry })
	local entries: { LibModuleEntry } = {}
	local by_name: { [string]: LibModuleEntry } = {}
	local by_mod_path: { [string]: LibModuleEntry } = {}

	local function walk(rel_dir: string)
		local abs_dir = if rel_dir == "" then REPO_ROOT .. "/lib" else REPO_ROOT .. "/lib/" .. rel_dir
		local names = tern.fs.list(abs_dir)
		table.sort(names)
		for _, entry in ipairs(names) do
			local rel = if rel_dir == "" then entry else rel_dir .. "/" .. entry
			if entry:sub(-5) == ".luau" then
				local mod_name = entry:sub(1, -6)
				local mod_path = rel:sub(1, -6)
				assert(
					by_name[mod_name] == nil,
					"Duplicate module basename across lib/ subdirectories: " .. mod_name
				)
				local item: LibModuleEntry = {
					name = mod_name,
					rel_dir = rel_dir,
					rel_path = rel,
					mod_path = mod_path,
					full_path = REPO_ROOT .. "/lib/" .. rel,
				}
				table.insert(entries, item)
				by_name[mod_name] = item
				by_mod_path[mod_path] = item
			else
				local ok_sub, sub_entries = pcall(tern.fs.list, REPO_ROOT .. "/lib/" .. rel)
				if ok_sub and type(sub_entries) == "table" then
					walk(rel)
				end
			end
		end
	end

	walk("")
	return entries, by_name, by_mod_path
end

local function resolve_relative_mod_path(from_rel_dir: string, req_path: string): string
	local parts: { string } = {}
	if from_rel_dir ~= "" then
		for seg in from_rel_dir:gmatch("[^/]+") do
			table.insert(parts, seg)
		end
	end
	for seg in req_path:gmatch("[^/]+") do
		if seg == ".." then
			assert(#parts > 0, "Relative require escapes lib/ root: " .. req_path .. " from " .. from_rel_dir)
			table.remove(parts)
		elseif seg ~= "." and seg ~= "" then
			table.insert(parts, seg)
		end
	end
	return table.concat(parts, "/")
end

-- 检查 `src` 在 `pos` 处是否为 Luau 长括号起始 `[=[`（返回等号数量与正文首字节位置）。
local function match_long_bracket_open(src: string, pos: number): (number?, number?)
	if src:sub(pos, pos) ~= "[" then
		return nil, nil
	end
	local j = pos + 1
	local n = #src
	while j <= n and src:sub(j, j) == "=" do
		j += 1
	end
	if j <= n and src:sub(j, j) == "[" then
		return (j - pos - 1), j + 1
	end
	return nil, nil
end

local function parse_quoted_string(src: string, pos: number): (string?, number?)
	local quote = src:sub(pos, pos)
	if quote ~= '"' and quote ~= "'" then
		return nil, nil
	end
	local chars: { string } = {}
	local i = pos + 1
	local n = #src
	while i <= n do
		local c = src:sub(i, i)
		if c == "\\" and i < n then
			table.insert(chars, src:sub(i + 1, i + 1))
			i += 2
		elseif c == quote then
			return table.concat(chars), i + 1
		elseif c == "\n" then
			return nil, nil
		else
			table.insert(chars, c)
			i += 1
		end
	end
	return nil, nil
end

-- 剥离 Luau 行注释与块注释（`--[[...]]` / `--[=[...]=]`），可选同时剥离字符串字面量，
-- 完整保留换行符以维持精确行号映射。
local function strip_luau_source(src: string, strip_strings: boolean): string
	local out: { string } = {}
	local i = 1
	local n = #src
	while i <= n do
		local ch = src:sub(i, i)
		if ch == "-" and src:sub(i, i + 1) == "--" then
			local eq_count, content_start = match_long_bracket_open(src, i + 2)
			if eq_count ~= nil and content_start ~= nil then
				local close_pat = "]" .. string.rep("=", eq_count) .. "]"
				local _, close_e = src:find(close_pat, content_start, true)
				local stop_idx = if close_e ~= nil then close_e else n
				local seg = src:sub(i, stop_idx)
				for _ in seg:gmatch("\n") do
					table.insert(out, "\n")
				end
				table.insert(out, " ")
				i = stop_idx + 1
			else
				local nl = src:find("\n", i + 2, true)
				if nl ~= nil then
					table.insert(out, "\n")
					i = nl + 1
				else
					break
				end
			end
		elseif ch == "[" then
			local eq_count, content_start = match_long_bracket_open(src, i)
			if eq_count ~= nil and content_start ~= nil then
				local close_pat = "]" .. string.rep("=", eq_count) .. "]"
				local _, close_e = src:find(close_pat, content_start, true)
				local stop_idx = if close_e ~= nil then close_e else n
				local seg = src:sub(i, stop_idx)
				if strip_strings then
					for _ in seg:gmatch("\n") do
						table.insert(out, "\n")
					end
					table.insert(out, " ")
				else
					table.insert(out, seg)
				end
				i = stop_idx + 1
			else
				table.insert(out, ch)
				i += 1
			end
		elseif ch == '"' or ch == "'" then
			local quote = ch
			local start_i = i
			i += 1
			while i <= n do
				local c = src:sub(i, i)
				if c == "\\" and i < n then
					if strip_strings and src:sub(i + 1, i + 1) == "\n" then
						table.insert(out, "\n")
					end
					i += 2
				elseif c == quote then
					i += 1
					break
				elseif c == "\n" then
					if strip_strings then
						table.insert(out, "\n")
					end
					i += 1
					break
				else
					i += 1
				end
			end
			if strip_strings then
				table.insert(out, " ")
			else
				table.insert(out, src:sub(start_i, i - 1))
			end
		else
			table.insert(out, ch)
			i += 1
		end
	end
	return table.concat(out)
end

local function strip_comments_only(src: string): string
	return strip_luau_source(src, false)
end

local function strip_comments_and_strings(src: string): string
	return strip_luau_source(src, true)
end

-- 提取 `lib/` 模块中的全部本地相对 `require`（同时支持双引号与单引号），并拒绝动态 `require(<非字面量>)` 绕过。
local function extract_local_requires(
	src: string,
	from_rel_dir: string,
	by_mod_path: { [string]: LibModuleEntry }
): { string }
	local seen: { [string]: boolean } = {}
	local deps: { string } = {}
	local no_comments = strip_comments_only(src)
	local n = #no_comments
	local i = 1
	local last_sig_ch = ""

	local function record_req(req: string)
		assert(
			req:sub(1, 2) == "./" or req:sub(1, 3) == "../",
			string.format("Non-relative require '%s' is forbidden in lib/%s", req, from_rel_dir)
		)
		local resolved_path = resolve_relative_mod_path(from_rel_dir, req)
		local target = by_mod_path[resolved_path]
		assert(
			target ~= nil,
			string.format(
				"Unresolved relative require '%s' (resolved to lib/%s.luau) from lib/%s",
				req,
				resolved_path,
				from_rel_dir
			)
		)
		if not seen[target.name] then
			seen[target.name] = true
			table.insert(deps, target.name)
		end
	end

	while i <= n do
		local ch = no_comments:sub(i, i)
		if ch == '"' or ch == "'" then
			local _, after_str = parse_quoted_string(no_comments, i)
			i = if after_str ~= nil then after_str else (i + 1)
			last_sig_ch = ch
		elseif ch == "[" then
			local eq_count, content_start = match_long_bracket_open(no_comments, i)
			if eq_count ~= nil and content_start ~= nil then
				local close_pat = "]" .. string.rep("=", eq_count) .. "]"
				local _, close_e = no_comments:find(close_pat, content_start, true)
				i = if close_e ~= nil then (close_e + 1) else (n + 1)
				last_sig_ch = "]"
			else
				last_sig_ch = ch
				i += 1
			end
		elseif ch:match("[%a_]") ~= nil then
			local start_i = i
			while i <= n and no_comments:sub(i, i):match("[%w_]") ~= nil do
				i += 1
			end
			local ident = no_comments:sub(start_i, i - 1)
			if ident == "require" and last_sig_ch ~= "." and last_sig_ch ~= ":" then
				local j = i
				while j <= n and no_comments:sub(j, j):match("%s") ~= nil do
					j += 1
				end
				local next_ch = no_comments:sub(j, j)
				if next_ch == "(" then
					local k = j + 1
					while k <= n and no_comments:sub(k, k):match("%s") ~= nil do
						k += 1
					end
					local req, after_str = parse_quoted_string(no_comments, k)
					if req ~= nil and after_str ~= nil then
						local m = after_str
						while m <= n and no_comments:sub(m, m):match("%s") ~= nil do
							m += 1
						end
						if no_comments:sub(m, m) == ")" then
							record_req(req)
							i = m + 1
							last_sig_ch = ")"
						else
							error(
								string.format(
									"Dynamic require(...) expression is forbidden in lib/%s",
									from_rel_dir
								)
							)
						end
					else
						error(
							string.format("Dynamic require(<non-literal>) is forbidden in lib/%s", from_rel_dir)
						)
					end
				elseif next_ch == '"' or next_ch == "'" then
					local req, after_str = parse_quoted_string(no_comments, j)
					assert(
						req ~= nil and after_str ~= nil,
						string.format("Malformed require string literal in lib/%s", from_rel_dir)
					)
					record_req(req)
					i = after_str
					last_sig_ch = next_ch
				else
					error(string.format("Dynamic/aliased require is forbidden in lib/%s", from_rel_dir))
				end
			else
				last_sig_ch = ident:sub(-1)
			end
		else
			if ch:match("%s") == nil then
				last_sig_ch = ch
			end
			i += 1
		end
	end
	return deps
end

-- 严格识别代码中的任意全局 `tern` 标识符引用（含 `tern.xxx`、`local t = tern`、`_G.tern`、`_ENV.tern` 及下标绕过）
local function find_first_tern_ref_line(src: string): number?
	local stripped_lines = text.split_lines(strip_comments_and_strings(src))
	local no_comment_lines = text.split_lines(strip_comments_only(src))
	for idx, code_part in ipairs(stripped_lines) do
		local padded = " " .. code_part .. " "
		if
			padded:find("[^%w_.]tern[^%w_]", 1, false) ~= nil
			or padded:find("[^%w_.]_G%s*%.%s*tern[^%w_]", 1, false) ~= nil
			or padded:find("[^%w_.]_ENV%s*%.%s*tern[^%w_]", 1, false) ~= nil
		then
			return idx
		end
		local nc_padded = " " .. (no_comment_lines[idx] or "") .. " "
		if
			nc_padded:find("[^%w_.]_G%s*%[%s*[\"']tern[\"']%s*%]", 1, false) ~= nil
			or nc_padded:find("[^%w_.]_ENV%s*%[%s*[\"']tern[\"']%s*%]", 1, false) ~= nil
		then
			return idx
		end
	end
	return nil
end

local function extract_port_fields(src: string, port_name: string): { string }
	local stripped = strip_comments_and_strings(src)
	local lines = text.split_lines(stripped)
	local fields: { string } = {}
	local in_port = false
	local brace_depth = 0
	local paren_depth = 0
	local header_pat = "^%s*export%s+type%s+" .. port_name .. "%s*=%s*{"
	for _, line in ipairs(lines) do
		if not in_port then
			if line:find(header_pat) ~= nil then
				in_port = true
				brace_depth = 1
				paren_depth = 0
			end
		else
			if brace_depth == 1 and paren_depth == 0 then
				local field = line:match("^%s*([A-Za-z_][A-Za-z0-9_]*)%s*:")
				if field ~= nil then
					table.insert(fields, field)
				end
			end
			for i = 1, #line do
				local ch = line:sub(i, i)
				if ch == "{" then
					brace_depth += 1
				elseif ch == "}" then
					brace_depth -= 1
					if brace_depth == 0 then
						return fields
					end
				elseif ch == "(" then
					paren_depth += 1
				elseif ch == ")" then
					paren_depth -= 1
				end
			end
		end
	end
	error("Port type not found or unterminated: " .. port_name)
end

test("window.luau & host.luau line count <= 120, strict headers on all modules, and complete topological phased loader", function()
	local win_src = tern.fs.read(REPO_ROOT .. "/window.luau")
	local win_lines = text.split_lines(win_src)
	equal(win_lines[1], "--!strict", "window.luau starts with --!strict")
	assert(#win_lines <= 120, "window.luau must be <= 120 lines, got " .. tostring(#win_lines))
	assert(win_src:find('tern.runtime.os == "ios"', 1, true) ~= nil, "window.luau has iOS early return")
	assert(win_src:find("tern.timer(1,", 1, true) ~= nil, "window.luau uses timer-stepped module loader")

	local host_src = tern.fs.read(REPO_ROOT .. "/host.luau")
	local host_lines = text.split_lines(host_src)
	equal(host_lines[1], "--!strict", "host.luau starts with --!strict")
	assert(#host_lines <= 120, "host.luau must be <= 120 lines, got " .. tostring(#host_lines))

	local lib_modules, _, by_mod_path = collect_lib_modules()
	local expected_win_count = 0
	for _, entry in ipairs(lib_modules) do
		if not HOST_ONLY_MODULES[entry.name] then
			expected_win_count += 1
		end
	end

	local mod_index_in_loader: { [string]: number } = {}
	local loader_count = 0
	for mod_path in win_src:gmatch('"./lib/([a-z0-9_/]+)"') do
		local entry = by_mod_path[mod_path]
		assert(entry ~= nil, "window.luau references nonexistent module ./lib/" .. mod_path)
		assert(HOST_ONLY_MODULES[entry.name] == nil, "Host-only module " .. entry.name .. " must not be preloaded in window.luau")
		if mod_index_in_loader[entry.name] == nil then
			loader_count += 1
			mod_index_in_loader[entry.name] = loader_count
		end
	end
	equal(
		loader_count,
		expected_win_count,
		"window.luau MODULES covers all Window VM lib modules"
	)

	local existing_mods: { [string]: boolean } = {}
	for _, entry in ipairs(lib_modules) do
		local mod_name = entry.name
		existing_mods[mod_name] = true
		assert(MODULE_LAYERS[mod_name] ~= nil, "lib/" .. entry.rel_path .. " must be assigned a Clean Architecture layer")
		local cola_spec = COLA_TARGET_LAYERS[mod_name]
		assert(cola_spec ~= nil, "lib/" .. entry.rel_path .. " must be assigned a target COLA layer in COLA_TARGET_LAYERS")
		if cola_spec.layer == "infra" then
			assert(
				cola_spec.infra_sub ~= nil,
				"Infra module lib/" .. entry.rel_path .. " must specify infra_sub (fs/agent/worktree/host)"
			)
		end
		local expected_dir = expected_cola_rel_dir(cola_spec)
		equal(
			entry.rel_dir,
			expected_dir,
			string.format("lib/%s physical directory matches COLA layer %s", entry.rel_path, format_cola_spec(cola_spec))
		)
		if not HOST_ONLY_MODULES[mod_name] then
			assert(mod_index_in_loader[mod_name] ~= nil, "lib/" .. entry.rel_path .. " must be listed in window.luau MODULES")
		end
		local src = tern.fs.read(entry.full_path)
		local first_line = (src:match("^([^\r\n]*)") or "")
		equal(first_line, "--!strict", "lib/" .. entry.rel_path .. " starts with --!strict")
	end
	for mod_name, _ in pairs(COLA_TARGET_LAYERS) do
		assert(existing_mods[mod_name], "Stale COLA_TARGET_LAYERS entry for removed module: " .. mod_name)
	end
end)

test("module require graph is strictly acyclic, obeys Dependency Rule, and matches phased loader order", function()
	local lib_modules, _, by_mod_path = collect_lib_modules()
	local win_src = tern.fs.read(REPO_ROOT .. "/window.luau")
	local load_order: { [string]: number } = {}
	local seq = 0
	for mod_path in win_src:gmatch('"./lib/([a-z0-9_/]+)"') do
		local entry = by_mod_path[mod_path]
		if entry ~= nil and load_order[entry.name] == nil then
			seq += 1
			load_order[entry.name] = seq
		end
	end

	local deps_by_mod: { [string]: { string } } = {}
	for _, entry in ipairs(lib_modules) do
		local mod_name = entry.name
		local src = tern.fs.read(entry.full_path)
		local deps = extract_local_requires(src, entry.rel_dir, by_mod_path)
		for _, req in ipairs(deps) do
			-- Clean Architecture Dependency Rule：内层模块绝不允许依赖外层模块
			local my_layer = MODULE_LAYERS[mod_name]
			local dep_layer = MODULE_LAYERS[req]
			assert(dep_layer ~= nil, "Unknown layer for dependency " .. req .. " required by " .. mod_name)
			assert(
				dep_layer <= my_layer,
				string.format(
					"Dependency Rule violation: %s (Layer %d) must not require %s (Layer %d)",
					mod_name,
					my_layer,
					req,
					dep_layer
				)
			)
			-- VM 隔离规则：Window VM 模块绝不允许依赖 Host-only 模块
			if not HOST_ONLY_MODULES[mod_name] then
				assert(
					not HOST_ONLY_MODULES[req],
					string.format("VM isolation violation: Window module %s must not require Host-only %s", mod_name, req)
				)
				-- 拓扑顺序校验：被依赖模块必须在 window.luau MODULES 中先于依赖方加载
				assert(
					load_order[req] < load_order[mod_name],
					string.format(
						"Phased loader order violation: %s (#%d) requires %s (#%d)",
						mod_name,
						load_order[mod_name],
						req,
						load_order[req]
					)
				)
			end
		end
		deps_by_mod[mod_name] = deps
	end

	-- DFS 环检测
	local visiting: { [string]: boolean } = {}
	local visited: { [string]: boolean } = {}
	local function visit(node: string)
		if visited[node] then
			return
		end
		if visiting[node] then
			error("Cycle detected in require graph involving " .. node)
		end
		visiting[node] = true
		for _, dep in ipairs(deps_by_mod[node] or {}) do
			assert(deps_by_mod[dep] ~= nil, "Unknown module dependency: " .. dep .. " required by " .. node)
			visit(dep)
		end
		visiting[node] = false
		visited[node] = true
	end

	for mod_name, _ in pairs(deps_by_mod) do
		visit(mod_name)
	end
end)

test("COLA dependency gate enforces strict zero-violation layer boundaries", function()
	local lib_modules, _, by_mod_path = collect_lib_modules()
	for _, entry in ipairs(lib_modules) do
		local mod_name = entry.name
		local from_spec = COLA_TARGET_LAYERS[mod_name]
		assert(from_spec ~= nil, "Missing COLA_TARGET_LAYERS entry for " .. mod_name)
		local src = tern.fs.read(entry.full_path)
		for _, req in ipairs(extract_local_requires(src, entry.rel_dir, by_mod_path)) do
			local to_spec = COLA_TARGET_LAYERS[req]
			assert(to_spec ~= nil, "Missing COLA_TARGET_LAYERS entry for dependency " .. req)
			assert(
				is_cola_dep_allowed(from_spec, to_spec),
				string.format(
					"COLA dependency violation: %s (%s) must not require %s (%s). Route via Gateway/port and wire in Bootstrap.",
					mod_name,
					format_cola_spec(from_spec),
					req,
					format_cola_spec(to_spec)
				)
			)
		end
	end
end)

test("COLA domain/app and extra zero-host modules never reference global tern runtime", function()
	local _, by_name = collect_lib_modules()
	for mod_name, spec in pairs(COLA_TARGET_LAYERS) do
		if spec.layer == "domain" or spec.layer == "app" then
			local entry = by_name[mod_name]
			assert(entry ~= nil, "Missing module file for " .. mod_name)
			local src = tern.fs.read(entry.full_path)
			local ref_line = find_first_tern_ref_line(src)
			assert(
				ref_line == nil,
				string.format(
					"Zero-host violation: COLA %s module lib/%s:%d must not reference global tern runtime",
					spec.layer,
					entry.rel_path,
					ref_line or 0
				)
			)
		end
	end

	for _, mod_name in ipairs(EXTRA_ZERO_HOST_MODULES) do
		local entry = by_name[mod_name]
		assert(entry ~= nil, "Missing module file for " .. mod_name)
		local src = tern.fs.read(entry.full_path)
		local ref_line = find_first_tern_ref_line(src)
		assert(
			ref_line == nil,
			string.format("Zero-host module lib/%s:%d must not reference global tern runtime", entry.rel_path, ref_line or 0)
		)
	end

	-- Domain 语义纯度门禁：全部 COLA domain 模块不得引入 Tern 宿主类型或窗格/UI 协议概念
	local forbidden_domain_tokens = {
		"WindowCx",
		"PaneInfo",
		"omp.session",
		"paste_to_pane",
		"is_pane_ready",
	}
	for mod_name, spec in pairs(COLA_TARGET_LAYERS) do
		if spec.layer == "domain" then
			local entry = by_name[mod_name]
			assert(entry ~= nil, "Missing module file for " .. mod_name)
			local src = tern.fs.read(entry.full_path)
			for line_idx, code_part in ipairs(text.split_lines(strip_comments_only(src))) do
				for _, tok in ipairs(forbidden_domain_tokens) do
					assert(
						code_part:find(tok, 1, true) == nil,
						string.format(
							"COLA domain module lib/%s:%d must not reference host/UI concept '%s'",
							entry.rel_path,
							line_idx,
							tok
						)
					)
				end
			end
		end
	end
end)

test("static gate helpers self-test: single-quote require, dynamic require, _G/_ENV.tern, and block comments", function()
	local _, _, by_mod_path = collect_lib_modules()

	-- 单引号跨层 require 必须被提取并在 COLA 门禁下被拒绝
	local single_quote_deps = extract_local_requires("local s = require('../infra/fs/store')", "domain", by_mod_path)
	equal(#single_quote_deps, 1, "single-quoted require extracted")
	equal(single_quote_deps[1], "store", "single-quoted require resolves to store")
	equal(
		is_cola_dep_allowed(COLA_TARGET_LAYERS["const"], COLA_TARGET_LAYERS[single_quote_deps[1]]),
		false,
		"domain -> infra/fs single-quoted require rejected by COLA gate"
	)

	-- 动态 require 绕过必须直接抛错拒绝
	local ok_dyn_var = pcall(extract_local_requires, "local m = require(mod_path)", "domain", by_mod_path)
	equal(ok_dyn_var, false, "dynamic require(var) rejected")
	local ok_dyn_concat = pcall(extract_local_requires, 'local m = require("../infra/" .. name)', "domain", by_mod_path)
	equal(ok_dyn_concat, false, "dynamic require(concat) rejected")
	-- 注释内的 require(...) 不得误报
	local commented_deps = extract_local_requires("--[[ require(dynamic_mod) ]]\n-- require(other)\nlocal x = 1", "domain", by_mod_path)
	equal(#commented_deps, 0, "commented require ignored")

	-- `_G.tern` / `_ENV.tern` / `_G['tern']` 必须被拦截
	equal(find_first_tern_ref_line("local x = _G.tern.fs.read('a')"), 1, "_G.tern rejected")
	equal(find_first_tern_ref_line("local a = 1\nlocal y = _ENV.tern.now()"), 2, "_ENV.tern rejected")
	equal(find_first_tern_ref_line('local z = _G["tern"].now()'), 1, '_G["tern"] rejected')

	-- Luau 块注释 `--[[ tern.fs.read ]]` 与多行 `--[=[...]=]` 必须放行，但块注释后同行代码仍需拦截
	equal(find_first_tern_ref_line("--[[ tern.fs.read ]]"), nil, "single-line block comment allowed")
	equal(
		find_first_tern_ref_line("--[=[\nlocal a = tern.fs.read('x')\nlocal b = _G.tern\n]=]\nlocal safe = 1"),
		nil,
		"multi-line block comment allowed"
	)
	equal(
		find_first_tern_ref_line("--[[ safe comment ]] local bad = tern.now()"),
		1,
		"code after block comment on same line still rejected"
	)
end)

test("Shift Left Gate: 4ms chrome.status formatter and command available predicate never invoke tern.kv", function()
	local function assert_no_kv(label: string, body: string?)
		assert(body ~= nil and body ~= "", label .. " function body found")
		assert(
			(body :: string):find("read_board_pane_pids", 1, true) == nil
				and (body :: string):find("read_board_selection_for_pane", 1, true) == nil
				and (body :: string):find("kv_get", 1, true) == nil
				and (body :: string):find("tern.kv", 1, true) == nil,
			label .. " (4ms budget) must NEVER read tern.kv"
		)
	end

	local orch_src = strip_comments_only(tern.fs.read(REPO_ROOT .. "/lib/adapter/orchestrator.luau"))
	assert_no_kv(
		"orchestrator.register_status_bar_formatter",
		orch_src:match("local%s+function%s+register_status_bar_formatter%s*%(.-%)(.-)\nend")
	)

	local cmd_src = strip_comments_only(tern.fs.read(REPO_ROOT .. "/lib/adapter/commands.luau"))
	assert_no_kv(
		"commands.make_agent_pane_task_available",
		cmd_src:match("local%s+function%s+make_agent_pane_task_available%s*%(.-%)(.-)\nend")
	)
end)

test("Shift Left Gate A: lib/infra/host must not assemble Agent CLI commands (omp --model / omp --resume)", function()
	local lib_modules = collect_lib_modules()
	local scanned = 0
	local forbidden_patterns = {
		"omp%s+%-%-model",
		"omp%s+%-%-resume",
		"omp%s+%-%-",
	}
	for _, entry in ipairs(lib_modules) do
		if entry.rel_dir == "infra/host" then
			scanned += 1
			local src = tern.fs.read(entry.full_path)
			for line_idx, code_part in ipairs(text.split_lines(strip_comments_only(src))) do
				for _, pat in ipairs(forbidden_patterns) do
					assert(
						code_part:find(pat) == nil,
						string.format(
							"Infra Host negative boundary violation: lib/%s:%d must not assemble Agent CLI (%s)",
							entry.rel_path,
							line_idx,
							pat
						)
					)
				end
			end
		end
	end
	assert(scanned > 0, "Expected at least one module in lib/infra/host")
end)

test("Shift Left Gate B: ARCHITECTURE.md backticked *Port/*Runtime/*Gateway symbols exist as export type in lib/", function()
	local lib_modules = collect_lib_modules()
	local exported_types: { [string]: string } = {}
	for _, entry in ipairs(lib_modules) do
		local src = tern.fs.read(entry.full_path)
		for type_name in strip_comments_only(src):gmatch("export%s+type%s+([A-Za-z_][A-Za-z0-9_]*)") do
			exported_types[type_name] = entry.rel_path
		end
	end

	local arch_src = tern.fs.read(REPO_ROOT .. "/ARCHITECTURE.md")
	local checked: { [string]: boolean } = {}
	local checked_count = 0
	for token in arch_src:gmatch("`([A-Za-z_][A-Za-z0-9_]*)`") do
		if
			token:sub(-4) == "Port"
			or token:sub(-5) == "Ports"
			or token:sub(-7) == "Runtime"
			or token:sub(-7) == "Gateway"
		then
			if not checked[token] then
				checked[token] = true
				checked_count += 1
				assert(
					exported_types[token] ~= nil,
					string.format(
						"ARCHITECTURE.md references `%s`, but no `export type %s` exists in lib/**/*.luau",
						token,
						token
					)
				)
			end
		end
	end
	assert(checked_count > 0, "ARCHITECTURE.md must reference at least one *Port/*Runtime/*Gateway symbol")
end)

test("Shift Left Gate C: cmd_ports.luau FsPort/AgentPort/WorktreePort/HostPort have zero dead fields", function()
	local lib_modules = collect_lib_modules()
	local cmd_ports_src = tern.fs.read(REPO_ROOT .. "/lib/app/cmd_ports.luau")

	local consumer_chunks: { string } = {}
	for _, entry in ipairs(lib_modules) do
		if (entry.rel_dir == "app" or entry.rel_dir == "adapter") and entry.name ~= "cmd_ports" then
			table.insert(consumer_chunks, strip_comments_and_strings(tern.fs.read(entry.full_path)))
		end
	end
	local combined_consumers = " " .. table.concat(consumer_chunks, "\n ") .. " "

	local ports = { "FsPort", "AgentPort", "WorktreePort", "HostPort" }
	for _, port_name in ipairs(ports) do
		local fields = extract_port_fields(cmd_ports_src, port_name)
		assert(#fields > 0, "Expected non-empty field list for " .. port_name)
		for _, field_name in ipairs(fields) do
			local used = combined_consumers:find("[.:]" .. field_name .. "[^%w_]", 1, false) ~= nil
			assert(
				used,
				string.format(
					"Dead port field detected: %s.%s is never accessed in lib/app/ or lib/adapter/",
					port_name,
					field_name
				)
			)
		end
	end

	-- 同样校验 `SystemGateway` 零死字段（跨 app / adapter / infra / bootstrap / host 消费方）
	local sys_gw_src = tern.fs.read(REPO_ROOT .. "/lib/domain/system_gateway.luau")
	local sys_consumer_chunks: { string } = {
		strip_comments_and_strings(tern.fs.read(REPO_ROOT .. "/host.luau")),
	}
	for _, entry in ipairs(lib_modules) do
		if entry.name ~= "system_gateway" and entry.rel_dir ~= "infra/platform" then
			table.insert(sys_consumer_chunks, strip_comments_and_strings(tern.fs.read(entry.full_path)))
		end
	end
	local combined_sys_consumers = " " .. table.concat(sys_consumer_chunks, "\n ") .. " "
	local sys_fields = extract_port_fields(sys_gw_src, "SystemGateway")
	assert(#sys_fields > 0, "Expected non-empty field list for SystemGateway")
	for _, field_name in ipairs(sys_fields) do
		local used = combined_sys_consumers:find("[.:]" .. field_name .. "[^%w_]", 1, false) ~= nil
		assert(
			used,
			string.format(
				"Dead SystemGateway field detected: SystemGateway.%s is never accessed outside lib/infra/platform/",
				field_name
			)
		)
	end

	-- 同样校验 Host/Infra 侧 `SyncHostPorts`、`HostInfraPorts`、`AppPorts` 零死字段
	local extra_port_checks = {
		{
			file = REPO_ROOT .. "/lib/adapter/sync_host.luau",
			port_name = "SyncHostPorts",
			consumers = { REPO_ROOT .. "/lib/adapter/sync_host.luau" },
		},
		{
			file = REPO_ROOT .. "/lib/adapter/board_host_sync.luau",
			port_name = "HostInfraPorts",
			consumers = {
				REPO_ROOT .. "/lib/adapter/board_host.luau",
				REPO_ROOT .. "/lib/adapter/board_host_sync.luau",
				REPO_ROOT .. "/lib/adapter/board_host_drag.luau",
				REPO_ROOT .. "/lib/adapter/board_host_edit.luau",
				REPO_ROOT .. "/lib/adapter/board_host_config.luau",
				REPO_ROOT .. "/lib/adapter/board_host_ai.luau",
			},
		},
		{
			file = REPO_ROOT .. "/lib/infra/host/command_env.luau",
			port_name = "AppPorts",
			consumers = {
				REPO_ROOT .. "/lib/infra/host/command_env.luau",
				REPO_ROOT .. "/lib/infra/agent/agent_probe.luau",
			},
		},
	}
	for _, chk in ipairs(extra_port_checks) do
		local port_src = tern.fs.read(chk.file)
		local fields = extract_port_fields(port_src, chk.port_name)
		assert(#fields > 0, "Expected non-empty field list for " .. chk.port_name)
		local chunks: { string } = {}
		for _, cpath in ipairs(chk.consumers) do
			table.insert(chunks, strip_comments_and_strings(tern.fs.read(cpath)))
		end
		local combined = " " .. table.concat(chunks, "\n ") .. " "
		for _, field_name in ipairs(fields) do
			local used = combined:find("[.:]" .. field_name .. "[^%w_]", 1, false) ~= nil
			assert(
				used,
				string.format("Dead port field detected: %s.%s is never accessed by its consumers", chk.port_name, field_name)
			)
		end
	end
end)

test("commands.register registers exact 6 Palette commands with context-gated task commands", function()
	local registered_ids: { string } = {}
	local registered_by_id: { [string]: any } = {}
	commands.register(function(def: any)
		table.insert(registered_ids, def.id)
		registered_by_id[def.id] = def
	end)
	equal(#registered_ids, 6, "exactly 6 palette commands registered")
	local expected_order = {
		"open",
		"add-task",
		"link-task",
		"edit-task",
		"start-worktree",
		"complete-task",
	}
	for i, exp_id in ipairs(expected_order) do
		equal(registered_ids[i], exp_id, "command #" .. tostring(i) .. " is " .. exp_id)
	end
	equal(registered_by_id["open"].title, "MD Board: 打开看板", "open title")
	equal(registered_by_id["open"].available, nil, "open is always available")
	equal(registered_by_id["add-task"].title, "MD Board: 新建任务", "add-task title")
	equal(registered_by_id["add-task"].icon, "plus", "add-task icon")
	equal(registered_by_id["add-task"].available, nil, "add-task is always available")
	equal(registered_by_id["link-task"].title, "MD Board: 关联任务", "link-task title")
	equal(registered_by_id["link-task"].icon, "link", "link-task icon")
	assert(type(registered_by_id["link-task"].available) == "function", "link-task declares available predicate")
	equal(registered_by_id["complete-task"].title, "MD Board: 完成任务", "complete-task title")
	equal(registered_by_id["complete-task"].icon, "check", "complete-task icon")
	assert(type(registered_by_id["edit-task"].available) == "function", "edit-task declares available predicate")
	assert(
		type(registered_by_id["start-worktree"].available) == "function",
		"start-worktree declares available predicate"
	)
	assert(
		type(registered_by_id["complete-task"].available) == "function",
		"complete-task declares available predicate"
	)

	-- 验证 available 谓词仅在已关联任务的 omp Agent 窗格返回 true，且已完成任务隐藏 start-worktree / complete-task
	local prev_projects = state.projects_by_pid
	local avail_cfg: config.BoardConfig = {
		root = "/tmp/avail-proj",
		pid = "avail-1",
		name = "avail",
		scan_paths = { "/tmp/avail-vault" },
		scan_interval_ms = 60000,
		agent_cwd = "/tmp/avail-proj",
	}
	local avail_proj = state.new_project_state(avail_cfg, "/tmp/avail-data")
	avail_proj.src_map["a1"] = {
		path = "/tmp/avail-vault/t.md",
		line = 1,
		end_line = 1,
		lane = "Doing",
		importable = true,
		raw_text = "Task 1 🆔 A1",
		clean_title = "Task 1",
		original_task_line = "- [/] Task 1 🆔 A1",
		body = "",
		body_lines = {},
		body_prefix = "    ",
		id_status = "valid",
		id = "A1",
		id_key = "a1",
		tags = {},
	}
	avail_proj.src_map["a2"] = {
		path = "/tmp/avail-vault/t.md",
		line = 2,
		end_line = 2,
		lane = "Done",
		importable = true,
		raw_text = "Task 2 ✅ 2026-12-22 🆔 A2",
		clean_title = "Task 2",
		original_task_line = "- [x] Task 2 ✅ 2026-12-22 🆔 A2",
		body = "",
		body_lines = {},
		body_prefix = "    ",
		id_status = "valid",
		id = "A2",
		id_key = "a2",
		tags = {},
	}
	state.projects_by_pid = { [avail_cfg.pid] = avail_proj }
	local current_pane: any = { pane = 301, kind = "terminal", cwd = "/tmp/avail-proj", program = "/bin/zsh" }
	local avail_cx: any = {
		session = {
			focused = function()
				return current_pane and current_pane.pane or nil
			end,
			pane = function(_self: any, p: number)
				return if current_pane and current_pane.pane == p then current_pane else nil
			end,
		},
	}

	-- 1) 普通终端窗格：四条上下文命令均不可用
	equal(registered_by_id["link-task"].available(avail_cx), false, "terminal pane hides link-task")
	equal(registered_by_id["edit-task"].available(avail_cx), false, "terminal pane hides edit-task")
	equal(registered_by_id["start-worktree"].available(avail_cx), false, "terminal pane hides start-worktree")
	equal(registered_by_id["complete-task"].available(avail_cx), false, "terminal pane hides complete-task")

	-- 2) 看板窗格：四条上下文命令均不可用
	current_pane = { pane = 302, kind = "block", block = const.BOARD_BLOCK_KIND, cwd = "/tmp/avail-proj" }
	equal(registered_by_id["link-task"].available(avail_cx), false, "board pane hides link-task")
	equal(registered_by_id["edit-task"].available(avail_cx), false, "board pane hides edit-task")
	equal(registered_by_id["start-worktree"].available(avail_cx), false, "board pane hides start-worktree")
	equal(registered_by_id["complete-task"].available(avail_cx), false, "board pane hides complete-task")

	-- 2b) 远程 SSH omp 窗格与未匹配目录 omp 窗格：link-task 不可用
	current_pane = { pane = 304, host = "devbox", kind = "agent", cwd = "/tmp/avail-proj", program = "omp" }
	equal(registered_by_id["link-task"].available(avail_cx), false, "remote omp pane hides link-task")
	current_pane = { pane = 305, kind = "agent", cwd = "/tmp/other-proj", program = "omp" }
	equal(registered_by_id["link-task"].available(avail_cx), false, "unmatched cwd omp pane hides link-task")

	-- 3a) 未关联任务且尚无落盘会话文件的本地匹配 omp 窗格：四条上下文命令均不可用
	current_pane = { pane = 303, kind = "agent", cwd = "/tmp/avail-proj", program = "omp" }
	command_env.panes.omp_agent_panes[303] = true
	command_env.panes:set_pane_session_id(303, nil)
	equal(registered_by_id["link-task"].available(avail_cx), false, "unlinked omp pane without session hides link-task")
	equal(registered_by_id["edit-task"].available(avail_cx), false, "unlinked omp pane without session hides edit-task")
	equal(registered_by_id["start-worktree"].available(avail_cx), false, "unlinked omp pane without session hides start-worktree")
	equal(registered_by_id["complete-task"].available(avail_cx), false, "unlinked omp pane without session hides complete-task")

	-- 3b) 已有落盘会话且未关联任务的本地匹配 omp 窗格：仅 link-task 可用，已关联三者不可用
	command_env.panes:set_pane_session_id(303, "33333333-3333-3333-3333-333333333333")
	equal(registered_by_id["link-task"].available(avail_cx), true, "unlinked matching omp pane shows link-task")
	equal(registered_by_id["edit-task"].available(avail_cx), false, "unlinked omp pane hides edit-task")
	equal(registered_by_id["start-worktree"].available(avail_cx), false, "unlinked omp pane hides start-worktree")
	equal(registered_by_id["complete-task"].available(avail_cx), false, "unlinked omp pane hides complete-task")

	-- 4) 已关联未完成任务的 omp 窗格：link-task 隐藏，已关联三者均可用
	command_env.panes:set_pane_linked_task(303, "A1")
	equal(registered_by_id["link-task"].available(avail_cx), false, "linked undone omp pane hides link-task")
	equal(registered_by_id["edit-task"].available(avail_cx), true, "linked undone omp pane shows edit-task")
	equal(registered_by_id["start-worktree"].available(avail_cx), true, "linked undone omp pane shows start-worktree")
	equal(registered_by_id["complete-task"].available(avail_cx), true, "linked undone omp pane shows complete-task")

	-- 5) 已关联 Done 任务的 omp 窗格：仅 edit-task 可用，link-task / start-worktree / complete-task 隐藏
	command_env.panes:set_pane_linked_task(303, "A2")
	equal(registered_by_id["link-task"].available(avail_cx), false, "linked done omp pane hides link-task")
	equal(registered_by_id["edit-task"].available(avail_cx), true, "linked done omp pane still shows edit-task")
	equal(registered_by_id["start-worktree"].available(avail_cx), false, "linked done omp pane hides start-worktree")
	equal(registered_by_id["complete-task"].available(avail_cx), false, "linked done omp pane hides complete-task")

	command_env.panes.omp_agent_panes[303] = nil
	command_env.panes:set_pane_session_id(303, nil)
	command_env.panes:set_pane_linked_task(303, nil)
	state.projects_by_pid = prev_projects
end)


test("config.configs_equal detects changes in tag_labels and invalid_tags", function()
	local base: config.BoardConfig = {
		root = "/tmp/p",
		pid = "p-1",
		name = "p",
		scan_paths = {},
		scan_interval_ms = 60000,
		agent_cwd = "/tmp/p",
		tag_labels = { work = "#Work" },
		invalid_tags = {},
	}
	local same: config.BoardConfig = {
		root = "/tmp/p",
		pid = "p-1",
		name = "p",
		scan_paths = {},
		scan_interval_ms = 60000,
		agent_cwd = "/tmp/p",
		tag_labels = { work = "#Work" },
		invalid_tags = {},
	}
	local changed_label: config.BoardConfig = {
		root = "/tmp/p",
		pid = "p-1",
		name = "p",
		scan_paths = {},
		scan_interval_ms = 60000,
		agent_cwd = "/tmp/p",
		tag_labels = { work = "#WORK" },
		invalid_tags = {},
	}
	local changed_invalid: config.BoardConfig = {
		root = "/tmp/p",
		pid = "p-1",
		name = "p",
		scan_paths = {},
		scan_interval_ms = 60000,
		agent_cwd = "/tmp/p",
		tag_labels = { work = "#Work" },
		invalid_tags = { bad = "missing cwd" },
	}
	equal(config.configs_equal(base, same), true, "identical configs are equal")
	equal(config.configs_equal(base, changed_label), false, "different tag_labels detected")
	equal(config.configs_equal(base, changed_invalid), false, "different invalid_tags detected")
end)

test("draft stale paste-poll timer ignores replaced entry on the same pane", function()
	local timers: { (any?) -> () } = {}
	local pasted: { string } = {}
	local mgr = draft.new_manager({
		host = {
			fs_list = function()
				return {}
			end,
			fs_read = function()
				return ""
			end,
			json_decode = tern.json.decode,
			now_ms = function()
				return 1000
			end,
			timer = function(_ms: number, fn: (any?) -> ())
				table.insert(timers, fn)
			end,
			paste_to_pane = function(_pane: number, prompt_text: string, _cx: any?, cb: (boolean, any?) -> ())
				table.insert(pasted, prompt_text)
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, nil
			end,
		},
		on_agent_session_linked = function() end,
		on_title_updated = function() end,
	})

	local card_a = { proj = {}, id_key = "a1", task_id = "A1" }
	local card_b = { proj = {}, id_key = "a2", task_id = "A2" }
	mgr:register_draft({
		pane = 42,
		card = card_a,
		agent_cwd = "/tmp/proj",
		candidate_dirs = {},
		prompt = "first",
		defer_paste = true,
	}, nil)
	mgr:register_draft({
		pane = 42,
		card = card_b,
		agent_cwd = "/tmp/proj",
		candidate_dirs = {},
		prompt = "second",
		defer_paste = true,
	}, nil)

	-- 触发第一个已失效的 poll 定时器：不得粘贴替换后的第二个草稿
	timers[1](nil)
	equal(#pasted, 0, "stale poll timer must not fire on replacement draft")
	-- 触发第二个当前草稿的 poll 定时器：正常粘贴
	timers[2](nil)
	equal(#pasted, 1, "active poll timer pastes replacement draft")
	equal(pasted[1], "second ", "pasted prompt matches replacement draft")
end)

test("omp.resolve_jsonl_path matches resolve_jsonl_paths_batch and commands.summarize_conflicts formats stats", function()
	local home = "/Users/tester"
	local cwd = "/Users/tester/proj"
	local wt_cwd = "/Users/tester/proj.feat-x"
	local wt_dir = omp.session_dir_for_cwd(wt_cwd, home)
	local known_wts = { { path = wt_cwd, main_root = cwd, branch = "feat/x" } }
	local sid = "01a1b622-67c0-7143-a8c6-5534b62d82f8"
	local fname = "2026-12-18T10-00-00-000Z_" .. sid .. ".jsonl"
	local fake_fs_list = function(dir: string): { string }
		if dir == wt_dir then
			return { fname }
		end
		return {}
	end
	local single_path, single_cwd, single_br = omp.resolve_jsonl_path(cwd, home, sid, "feat/x", fake_fs_list, known_wts)
	local batch = omp.resolve_jsonl_paths_batch(cwd, home, { { session_id = sid, worktree_branch = "feat/x" } }, fake_fs_list, known_wts)[1]
	equal(single_path, batch.path, "single path equals batch path")
	equal(single_cwd, wt_cwd, "single cwd resolves to sibling worktree path")
	equal(single_cwd, batch.cwd, "single cwd equals batch cwd")
	equal(single_br, "feat/x", "single branch preserves real slash branch")
	equal(single_br, batch.worktree_branch, "single branch equals batch branch")

	local summary = commands.summarize_conflicts({
		merged_deleted = 2,
		source_reassigned = 3,
		session_links_stripped = 2,
	}, 1)
	equal(summary, "合并删除 2 · 重分配 ID 3 · 移除重复 💬 2 · 跳过 1", "conflict stats summary")
end)

test("open-session switches Tern Session when focusing an already-open live pane", function()
	local registered: { [string]: any } = {}
	commands.register(function(def: any)
		registered[def.id] = def
	end)
	local cfg: config.BoardConfig = {
		root = "/tmp/tern-board-opensess-test",
		pid = "opensess-12345678",
		name = "opensess",
		scan_paths = { "/tmp/vault" },
		inbox_path = "/tmp/vault/inbox.md",
		scan_interval_ms = 60000,
		agent_cwd = "/tmp/tern-board-opensess-test",
	}
	local proj = state.new_project_state(cfg, "/tmp/tern-board-opensess-data")
	local sid = "01a1b622-67c0-7143-a8c6-5534b62d82f8"
	local src_task: task_writeback.SourceTask = {
		path = "/tmp/vault/notes.md",
		line = 2,
		end_line = 3,
		lane = "Doing",
		importable = true,
		raw_text = "重构数据同步模块 #backend ➕ 2026-11-08 🆔 A8",
		clean_title = "重构数据同步模块",
		original_task_line = "- [/] 重构数据同步模块 #backend ➕ 2026-11-08 🆔 A8",
		body = "💬 " .. sid .. " 🌿 A8 同步模块重构方案讨论",
		body_lines = { "💬 " .. sid .. " 🌿 A8 同步模块重构方案讨论" },
		body_prefix = "    ",
		id_status = "valid",
		id = "A8",
		id_key = "a8",
		tags = { "backend" },
	}
	proj.src_map["a8"] = src_task
	proj.last_selected_id_key = "a8"
	command_env.panes.live_panes[sid] = 777
	command_env.set_hooks({
		register_or_refresh_project = function()
			return proj, nil
		end,
		resolve_active_project = function()
			return proj
		end,
		run_project_scan = function() end,
		draft_manager = nil :: any,
	})

	local switched_session: any = nil
	local focused_pane: number? = nil
	local fake_cx: any = {
		session = {
			focused = function()
				return 100
			end,
			pane = function(_self: any, p: number)
				if p == 777 then
					return { pane = 777, kind = "terminal", title = "omp" }
				end
				return nil
			end,
			panes = function()
				return {}
			end,
			tab_of = function(_self: any, p: number)
				return if p == 777 then 555 else nil
			end,
			tabs = function()
				return { { id = 555, session = 42, panes = 1, pane = 777 } }
			end,
		},
		sessions = {
			switch = function(_self: any, s: any)
				switched_session = s
			end,
		},
		layout = {
			focus = function(_self: any, p: number)
				focused_pane = p
			end,
		},
		toast = function() end,
	}
	local snap = command_env.project_card(proj, "a8", src_task, nil)
	cmd_session.open_session_for_card(fake_cx, proj, "a8", snap)
	equal(switched_session, 42, "switched to session 42 holding pane 777")
	equal(focused_pane, 777, "focused live pane 777")
	command_env.panes.live_panes[sid] = nil
end)

test("orchestrator.pick_next_due_project schedules oldest last_scan_ms first without starvation across 6 projects", function()
	local projects: { [string]: state.ProjectState } = {}
	local pids = {
		"notes-3160f520",
		"taskboard-f4d8e3f6",
		"taskboard-786e1836",
		"ternboard-15f3c589",
		"hub-3161066c",
		"apiservice-b34163ad",
	}
	for _, pid in ipairs(pids) do
		local cfg: config.BoardConfig = {
			root = "/tmp/" .. pid,
			pid = pid,
			name = pid,
			scan_paths = { "/tmp/vault" },
			scan_interval_ms = 60000,
			agent_cwd = "/tmp/" .. pid,
		}
		local p = state.new_project_state(cfg, "/tmp/tern-board-sched-test")
		p.last_scan_ms = 0
		projects[pid] = p
	end

	local now_ms = 60000
	local visited: { [string]: number } = {}
	for step = 0, 17 do
		local tick_ms = now_ms + step * const.PERIODIC_TICK_MS
		local picked = orchestrator.pick_next_due_project(projects, tick_ms)
		if picked then
			visited[picked.cfg.pid] = (visited[picked.cfg.pid] or 0) + 1
			picked.last_scan_ms = tick_ms
		end
	end
	for _, pid in ipairs(pids) do
		equal(visited[pid], 2, "project " .. pid .. " scheduled fairly without starvation")
	end
end)

test("Domain ports work offline with pure in-memory Fake AgentSessionPort (non-omp) and Fake IdAllocatorStoragePort", function()
	-- 1. 非 omp Fake AgentSessionPort 验证 draft 状态机零 omp 协议泄漏
	local fake_files: { [string]: { string } } = {
		["/fake-agent/sessions"] = { "claude-sess-old.log" },
	}
	local fake_headers: { [string]: { sid: string, title: string? } } = {
		["/fake-agent/sessions/claude-sess-new.log"] = { sid = "claude:001", title = nil },
	}
	local fake_agent_port: draft.AgentSessionPort<any> = {
		parse_session_id_from_filename = function(filename: string): string?
			return filename:match("^(claude%-[%w%-]+)%.log$")
		end,
		snapshot_session_files = function(session_dir: string, fs_list: (string) -> { string }): { [string]: boolean }
			local snap: { [string]: boolean } = {}
			for _, name in ipairs(fs_list(session_dir)) do
				snap[name] = true
			end
			return snap
		end,
		find_new_session_file = function(session_dir: string, before: { [string]: boolean }, _task_id: string?, fs_list: (string) -> { string }): draft.AgentSessionInfo?
			for _, name in ipairs(fs_list(session_dir)) do
				if not before[name] then
					local full = session_dir .. "/" .. name
					local hdr = fake_headers[full]
					if hdr then
						return { session_id = hdr.sid, title = hdr.title, path = full, filename = name }
					end
				end
			end
			return nil
		end,
		read_session_header = function(path: string): (string?, string?)
			local hdr = fake_headers[path]
			if hdr then
				return hdr.title, hdr.sid
			end
			return nil, nil
		end,
		read_first_line_title = function(path: string, _pr: any, _fr: any, _jd: any, on_done: (string?, any) -> ())
			local hdr = fake_headers[path]
			on_done(if hdr then hdr.title else nil, nil)
		end,
	}

	local linked_sid: string? = nil
	local healed_title: string? = nil
	local timers: { { ms: number, fn: () -> () } } = {}
	local dm = draft.new_manager({
		host = {
			fs_list = function(dir: string)
				return fake_files[dir] or {}
			end,
			fs_read = function()
				return ""
			end,
			json_decode = function()
				return {}
			end,
			now_ms = function()
				return 1000
			end,
			timer = function(ms: number, fn: (any?) -> ())
				table.insert(timers, {
					ms = ms,
					fn = function()
						fn(nil)
					end,
				})
			end,
			paste_to_pane = function(_pane: number, _text: string, _cx: any?, cb: (boolean, any?) -> ())
				cb(true, nil)
			end,
			is_pane_ready = function()
				return true, false
			end,
		},
		agent_sessions = fake_agent_port,
		on_agent_session_linked = function(_card: any, sid: string)
			linked_sid = sid
		end,
		on_title_updated = function(_card: any, _sid: string, title: string)
			healed_title = title
		end,
	})

	dm:register_draft({
		pane = 9501,
		card = { proj = "fake-proj", id_key = "f1", task_id = "F1" },
		agent_cwd = "/fake-repo",
		candidate_dirs = { "/fake-agent/sessions" },
		prompt = "Implement fake agent",
	}, nil)
	local function drain_timers(max_ms: number?)
		local limit = max_ms or 5000
		local idx = 1
		while idx <= #timers do
			if timers[idx].ms <= limit then
				local entry = table.remove(timers, idx)
				if entry then
					entry.fn()
				end
			else
				idx += 1
			end
		end
	end

	table.insert(fake_files["/fake-agent/sessions"], "claude-sess-new.log")
	dm:on_agent_state({ pane = 9501, old = "idle", new = "working" }, nil)
	drain_timers()
	equal(linked_sid, "claude:001", "non-omp fake agent session captured")
	fake_headers["/fake-agent/sessions/claude-sess-new.log"].title = "Fake Claude Title"
	dm:on_agent_state({ pane = 9501, old = "working", new = "idle" }, nil)
	drain_timers()
	equal(healed_title, "Fake Claude Title", "non-omp fake agent title healed")

	-- 2. 纯内存 Fake IdAllocatorStoragePort 验证 id_allocator + state.new_project_state 脱离 store/paths 独立运行
	local prev_storage = id_allocator.get_storage()
	local next_id_mem = 41
	local fake_storage: id_allocator.IdAllocatorStoragePort = {
		read_global_next_id = function(): number
			return next_id_mem
		end,
		write_global_next_id = function(n: number): (boolean, string?)
			next_id_mem = n
			return true, nil
		end,
		resolve_data_root = function(dr: string?): string
			return dr or "/mem-data"
		end,
	}
	id_allocator.set_storage(fake_storage)
	local ok_fake, fake_err = pcall(function()
		local cfg: config.BoardConfig = {
			root = "/mem-repo",
			pid = "mem-001",
			name = "mem",
			scan_paths = { "/mem-vault" },
			inbox_path = "/mem-vault/inbox.md",
			scan_interval_ms = 60000,
			agent_cwd = "/mem-repo",
		}
		local proj = state.new_project_state(cfg)
		equal(proj.data_dir, "/mem-data/projects/mem-001", "state.new_project_state uses injected data_root")
		equal(proj.next_id_path, "/mem-data/next-id", "state.new_project_state computes next_id_path from injected data_root")
		local id1, key1 = id_allocator.allocate_global_id({ ["41"] = true })
		equal(id1, "42", "fake storage allocator skips used key")
		equal(key1, "42", "fake storage allocator key")
		equal(next_id_mem, 43, "fake storage persisted next_id")
	end)
	id_allocator.set_storage(prev_storage)
	assert(ok_fake, tostring(fake_err))
end)

test("SM07: ghost pane in pane_registry is evicted and open_session_for_card spawns omp --resume and binds new pane", function()
	local sid = "11223344-5566-7788-99aa-bbccddeeff00"
	local sid_key = sid:lower()

	-- 1) 直接验证 pane_registry:resolve_live_agent_pane 驱逐幽灵窗格 99
	local unit_reg = pane_registry.new()
	unit_reg:bind_agent_pane(sid, 99)
	unit_reg:set_pane_linked_task(99, "A1")
	local unit_resolved = unit_reg:resolve_live_agent_pane(sid, function(_pane_id: number): boolean
		return false
	end)
	equal(unit_resolved, nil, "ghost pane 99 resolves to nil")
	equal(unit_reg.live_panes[sid_key], nil, "ghost pane evicted from live_panes")
	equal(unit_reg.pane_session_ids[99], nil, "ghost pane evicted from pane_session_ids")
	equal(unit_reg.linked_task_by_pane[99], nil, "ghost pane evicted from linked_task_by_pane")

	-- 2) 端到端验证 cmd_session.open_session_for_card：驱逐幽灵窗格 99 -> 走 `omp --resume` -> 绑定新窗格 188
	local prev_ports = cmd_ports.get()
	local reg = pane_registry.new()
	reg:bind_agent_pane(sid, 99)
	reg:set_pane_linked_task(99, "A1")

	local alive_panes: { [number]: PaneInfo } = {}
	local find_pane_checked_99 = false
	local ghost_evicted_before_spawn = false
	local spawned_cwd: string? = nil
	local spawned_cmd: string? = nil
	local focus_called = false

	local host_override: { [string]: any } = {}
	for k, v in pairs(prev_ports.host :: any) do
		host_override[k] = v
	end
	host_override.panes = reg
	host_override.cached_home = function(): string
		return "/tmp/sm07-home"
	end
	host_override.fs_list = function(): (string) -> { string }
		return function(_dir: string): { string }
			return {}
		end
	end
	host_override.find_pane_info = function(_cx: WindowCx, pane_id: number?): PaneInfo?
		if pane_id == 99 then
			find_pane_checked_99 = true
			return nil
		end
		return if pane_id ~= nil then alive_panes[pane_id] else nil
	end
	host_override.focus_existing_pane_across_sessions = function(_cx: WindowCx, _pane_id: number)
		focus_called = true
	end
	host_override.resolve_and_validate_card_tern_session = function(_cx: WindowCx, cfg: config.BoardConfig, _tags: { string })
		return true, nil, nil, cfg.agent_cwd
	end
	host_override.run_after_tern_session_plan = function(
		cx: WindowCx,
		_target: any,
		_plan: any,
		on_ready: (WindowCx) -> boolean?
	): boolean
		return on_ready(cx) == true
	end
	host_override.bind_agent_pane_and_sync = function(
		_cx: WindowCx?,
		bound_sid: string,
		bound_pane: number,
		owner_id: string?
	)
		reg:bind_agent_pane(bound_sid, bound_pane)
		reg:set_pane_linked_task(bound_pane, owner_id)
	end

	local agent_override: { [string]: any } = {}
	for k, v in pairs(prev_ports.agent :: any) do
		agent_override[k] = v
	end
	local fake_jsonl = "/tmp/sm07-home/.omp/agent/sessions/--tmp-sm07-repo--/2026-12-23_" .. sid .. ".jsonl"
	agent_override.resolve_jsonl_path = function(
		cwd: string,
		_home: string,
		_sid: string,
		_branch: string?,
		_fs_list: (string) -> { string }
	): (string?, string, string?)
		return fake_jsonl, cwd, nil
	end
	agent_override.build_omp_resume_command = omp.build_omp_resume_command

	local fs_override: { [string]: any } = {}
	for k, v in pairs(prev_ports.fs :: any) do
		fs_override[k] = v
	end
	fs_override.is_existing_dir = function(_path: string): boolean
		return true
	end

	cmd_ports.set({
		fs = fs_override :: any,
		agent = agent_override :: any,
		worktree = prev_ports.worktree,
		host = host_override :: any,
		system = prev_ports.system,
	})

	local ok_sm07, sm07_err = pcall(function()
		local proj_cfg: config.BoardConfig = {
			root = "/tmp/sm07-repo",
			pid = "sm07-1",
			name = "sm07",
			scan_paths = { "/tmp/sm07-vault" },
			scan_interval_ms = 60000,
			agent_cwd = "/tmp/sm07-repo",
		}
		local proj = state.new_project_state(proj_cfg, "/tmp/sm07-data")
		local snap: cmd_ports.CardSnapshot = {
			id_key = "a1",
			card_id = "A1",
			task_id = "A1",
			lane = "Doing",
			raw_text = "Fix ghost pane 🆔 A1",
			clean_title = "Fix ghost pane",
			body = "💬 " .. sid .. " Ghost Pane Session",
			tags = {},
			source_line = 1,
		}
		local fake_cx: any = {
			hosts = {
				terminal = function(_self: any, host_name: string, opts: { cwd: string?, command: string? }): number
					equal(host_name, "local", "resume terminal runs on local host")
					ghost_evicted_before_spawn = (reg.live_panes[sid_key] == nil and reg.pane_session_ids[99] == nil)
					spawned_cwd = opts.cwd
					spawned_cmd = opts.command
					alive_panes[188] = { pane = 188, kind = "agent", cwd = opts.cwd or "" } :: any
					return 188
				end,
			},
			toast = function(_self: any, level: string, title: string, detail: string?)
				error("Unexpected toast during SM07 resume: " .. level .. " " .. title .. " " .. tostring(detail))
			end,
		}

		cmd_session.open_session_for_card(fake_cx, proj, "a1", snap)

		equal(find_pane_checked_99, true, "find_pane_info probed ghost pane 99")
		equal(focus_called, false, "must not focus evicted ghost pane")
		equal(ghost_evicted_before_spawn, true, "ghost pane 99 evicted before spawning replacement")
		equal(spawned_cwd, "/tmp/sm07-repo", "resume spawned in resolved cwd")
		assert(
			type(spawned_cmd) == "string" and spawned_cmd:find("omp --resume", 1, true) ~= nil,
			"resume command uses omp --resume, got " .. tostring(spawned_cmd)
		)
		assert(
			type(spawned_cmd) == "string" and spawned_cmd:find(fake_jsonl, 1, true) ~= nil,
			"resume command targets session jsonl path"
		)
		equal(reg.pane_session_ids[99], nil, "ghost pane 99 removed from pane_session_ids")
		equal(reg.linked_task_by_pane[99], nil, "ghost pane 99 removed from linked_task_by_pane")
		equal(reg.live_panes[sid_key], 188, "new pane 188 bound in live_panes")
		equal(reg.pane_session_ids[188], sid_key, "new pane 188 bound in pane_session_ids")
		equal(reg.linked_task_by_pane[188], "A1", "new pane 188 linked to task A1")
		equal(
			reg:resolve_live_agent_pane(sid, function(p: number): boolean
				return alive_panes[p] ~= nil
			end),
			188,
			"subsequent resolve_live_agent_pane hits new live pane 188"
		)
	end)

	cmd_ports.set(prev_ports)
	assert(ok_sm07, tostring(sm07_err))
end)

test("plugin.toml 与 styles.css 的插件 ID / surface / 命令前缀选择器保持一致且零旧 ID 残留", function()
	local manifest = tern.fs.read(REPO_ROOT .. "/plugin.toml")
	assert(type(manifest) == "string" and manifest ~= "", "plugin.toml readable")
	local manifest_id = manifest:match('\nid%s*=%s*"([^"]+)"')
	equal(manifest_id, const.PLUGIN_ID, "plugin.toml id matches const.PLUGIN_ID")

	local css = tern.fs.read(REPO_ROOT .. "/styles.css")
	assert(type(css) == "string" and css ~= "", "styles.css readable")

	local expected_surface = 'data-surface="plugin.' .. const.PLUGIN_ID .. "." .. const.BOARD_BLOCK_ID .. '"'
	local expected_cmd_prefix = 'title^="' .. const.CMD_PREFIX .. '"'
	assert(css:find(expected_surface, 1, true) ~= nil, "styles.css must contain " .. expected_surface)
	assert(css:find(expected_cmd_prefix, 1, true) ~= nil, "styles.css must contain " .. expected_cmd_prefix)
	assert(css:find("plugin.board.", 1, true) == nil, "styles.css must not contain stale plugin.board. selectors")

	for found_surface in css:gmatch('data%-surface="(plugin%.[^"]+)"') do
		equal(
			found_surface,
			"plugin." .. const.PLUGIN_ID .. "." .. const.BOARD_BLOCK_ID,
			"every plugin data-surface selector in styles.css matches const.PLUGIN_ID/BOARD_BLOCK_ID"
		)
	end
	for found_prefix in css:gmatch('title%^="(plugin%.[^"]+)"') do
		equal(
			found_prefix,
			const.CMD_PREFIX,
			"every plugin title^= selector in styles.css matches const.CMD_PREFIX"
		)
	end
	for found_plugin in css:gmatch('data%-plugin="([^"]+)"') do
		equal(
			found_plugin,
			const.PLUGIN_ID,
			"every data-plugin selector in styles.css matches const.PLUGIN_ID"
		)
	end
end)

return cases
