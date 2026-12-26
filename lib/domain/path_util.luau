--!strict
-- Layer 1 (COLA domain): 跨平台纯路径值对象与确定性布局计算原语（零 I/O、零宿主 `tern`、零环境变量）。
-- 统一兼容 POSIX 路径、Windows 盘符路径（`C:/...` / `C:\...`）、UNC 路径（`//server/share/...`）与 Windows 扩展长度前缀（`\\?\...`）。

local const = require("./const")
local text = require("./text")

local path_util = {}

-- 剥离 Windows 扩展长度前缀（`\\?\C:\...` -> `C:/...`，`\\?\UNC\server\share\...` -> `//server/share/...`）。
function path_util.strip_extended_prefix(path: string): string
	if path == "" then
		return ""
	end
	local p = path:gsub("\\", "/")
	if p:sub(1, 4) == "//?/" then
		local rest = p:sub(5)
		local unc_tail = rest:match("^[Uu][Nn][Cc]/(.+)$")
		if unc_tail ~= nil then
			return "//" .. unc_tail
		end
		return rest
	end
	return p
end

function path_util.is_windows_drive_path(path: string): boolean
	if path == "" then
		return false
	end
	local p = path_util.strip_extended_prefix(path)
	return p:match("^[A-Za-z]:$") ~= nil or p:match("^[A-Za-z]:/") ~= nil
end

function path_util.is_unc_path(path: string): boolean
	if path == "" then
		return false
	end
	local p = path_util.strip_extended_prefix(path)
	return p:match("^//[^/]+/[^/]+") ~= nil
end

function path_util.is_windows_path(path: string): boolean
	return path_util.is_windows_drive_path(path) or path_util.is_unc_path(path)
end

function path_util.is_absolute(path: string): boolean
	if path == "" then
		return false
	end
	local p = path_util.strip_extended_prefix(path)
	if p:sub(1, 1) == "/" then
		return true
	end
	return p:match("^[A-Za-z]:$") ~= nil or p:match("^[A-Za-z]:/") ~= nil
end

function path_util.is_root(path: string): boolean
	if path == "" then
		return false
	end
	local norm = path_util.normalize(path)
	if norm == "/" then
		return true
	end
	if norm:match("^[A-Za-z]:/$") ~= nil then
		return true
	end
	if norm:match("^//[^/]+/[^/]+$") ~= nil then
		return true
	end
	return false
end

local function normalize_segments(raw_body: string, is_abs: boolean): { string }
	local parts: { string } = {}
	for part in raw_body:gmatch("[^/]+") do
		if part == "." then
			-- 忽略当前目录段
		elseif part == ".." then
			if #parts > 0 and parts[#parts] ~= ".." then
				table.remove(parts)
			elseif not is_abs then
				table.insert(parts, "..")
			end
		else
			table.insert(parts, part)
		end
	end
	return parts
end

function path_util.normalize(path: string): string
	if path == "" then
		return ""
	end
	local p = path_util.strip_extended_prefix(path)

	-- 1. UNC 路径：`//server/share[/...]`
	local unc_host, unc_share, unc_rest = p:match("^//([^/]+)/([^/]+)(.*)$")
	if unc_host ~= nil and unc_share ~= nil then
		local parts = normalize_segments(unc_rest or "", true)
		local root = "//" .. unc_host .. "/" .. unc_share
		if #parts == 0 then
			return root
		end
		return root .. "/" .. table.concat(parts, "/")
	end

	-- 2. Windows 盘符绝对路径：`C:/...` 或裸 `C:`（盘符统一大写，确保跨大小写稳定生成唯一 pid）
	local drive, drive_rest = p:match("^([A-Za-z]):(/.*)$")
	if drive == nil then
		local bare_drive = p:match("^([A-Za-z]):$")
		if bare_drive ~= nil then
			return bare_drive:upper() .. ":/"
		end
	else
		local parts = normalize_segments(drive_rest or "", true)
		local prefix = drive:upper() .. ":/"
		if #parts == 0 then
			return prefix
		end
		return prefix .. table.concat(parts, "/")
	end

	-- 3. POSIX 绝对路径与相对路径
	local is_abs = p:sub(1, 1) == "/"
	local parts = normalize_segments(p, is_abs)
	local joined = table.concat(parts, "/")
	if is_abs then
		return "/" .. joined
	end
	return if joined == "" then "." else joined
end

function path_util.join(base: string, child: string): string
	if base == "" then
		return path_util.normalize(child)
	end
	if child == "" then
		return path_util.normalize(base)
	end
	local norm_base = path_util.normalize(base)
	local clean_child = child:gsub("\\", "/"):gsub("^/+", "")
	if clean_child == "" then
		return norm_base
	end
	if norm_base == "/" or norm_base:sub(-1) == "/" then
		return path_util.normalize(norm_base .. clean_child)
	end
	return path_util.normalize(norm_base .. "/" .. clean_child)
end

local function join_under_root(root: string, suffix: string): string
	return path_util.join(root, suffix)
end

local function normalize_data_root(data_root: string?): string
	if data_root and data_root ~= "" then
		return path_util.normalize(data_root)
	end
	return ".tern-mdboard-data"
end

function path_util.parent_dir(path: string): string?
	local norm = path_util.normalize(path)
	if norm == "" or norm == "." or path_util.is_root(norm) then
		return nil
	end
	local parent = norm:match("^(.*)/[^/]+$")
	if not parent then
		return nil
	end
	if parent == "" then
		return "/"
	end
	if parent:match("^[A-Za-z]:$") ~= nil then
		return parent .. "/"
	end
	return parent
end

function path_util.dirname(path: string): string
	return path_util.parent_dir(path) or "."
end

function path_util.basename(path: string): string
	local norm = path_util.normalize(path)
	if norm == "" or path_util.is_root(norm) then
		return "project"
	end
	local name = norm:match("([^/]+)$")
	return name or "project"
end

function path_util.expand(raw: string, root: string, home: string?): string
	local effective_home = if home and home ~= "" then home else ""
	local trimmed = text.trim(raw)
	if trimmed == "" then
		return path_util.normalize(root)
	end
	if trimmed == "~" then
		return if effective_home ~= "" then path_util.normalize(effective_home) else trimmed
	end
	local tilde_prefix = trimmed:sub(1, 2)
	if tilde_prefix == "~/" or tilde_prefix == "~\\" then
		if effective_home ~= "" then
			return path_util.join(effective_home, trimmed:sub(3))
		end
		return path_util.normalize(trimmed)
	end
	if path_util.is_absolute(trimmed) then
		return path_util.normalize(trimmed)
	end
	return path_util.join(root, trimmed)
end

-- macOS 上 `/var` 与 `/tmp` 为 `/private/var` 与 `/private/tmp` 的符号链接；
-- 仅用于路径比较键折叠，不改变原始展示路径。
function path_util.strip_macos_private_prefix(norm_path: string): string
	if norm_path == "/private/var" or text.starts_with(norm_path, "/private/var/") then
		return norm_path:sub(9)
	end
	if norm_path == "/private/tmp" or text.starts_with(norm_path, "/private/tmp/") then
		return norm_path:sub(9)
	end
	return norm_path
end

function path_util.resolve_relative(base_dir: string, raw_path: string): string
	local trimmed = text.trim(raw_path)
	if trimmed == "" then
		return path_util.normalize(base_dir)
	end
	if path_util.is_absolute(trimmed) then
		return path_util.normalize(trimmed)
	end
	return path_util.join(base_dir, trimmed)
end

function path_util.canonical_compare_key(path: string, case_insensitive: boolean?): string
	local norm = path_util.normalize(path)
	if case_insensitive == true or path_util.is_windows_path(norm) then
		return norm:lower()
	end
	return norm
end

function path_util.paths_equal(a: string?, b: string?, case_insensitive: boolean?): boolean
	if type(a) ~= "string" or type(b) ~= "string" then
		return false
	end
	local na = path_util.normalize(text.trim(a))
	local nb = path_util.normalize(text.trim(b))
	if na == "" or nb == "" then
		return false
	end
	local ci = case_insensitive == true or path_util.is_windows_path(na) or path_util.is_windows_path(nb)
	if ci then
		return na:lower() == nb:lower()
	end
	return na == nb
end

function path_util.djb2_hex(s: string): string
	local h: number = 5381
	for i = 1, #s do
		h = bit32.band(bit32.lshift(h, 5) + h + string.byte(s, i), 0xFFFFFFFF)
	end
	return string.format("%08x", h)
end

function path_util.compute_pid(root: string): string
	local norm = path_util.normalize(root)
	local base = path_util.basename(norm):lower():gsub("[^a-z0-9]+", "")
	if base == "" then
		base = "project"
	end
	return base .. "-" .. path_util.djb2_hex(norm)
end

-- 核心不变量 1：仅定位 `<cwd>/.tern/mdboard.json`，绝不向父目录回溯。
function path_util.config_in_cwd(cwd: string): string
	return join_under_root(cwd, const.CONFIG_REL_PATH)
end

function path_util.projects_registry_path(data_root: string?): string
	return path_util.join(normalize_data_root(data_root), "projects.json")
end

function path_util.global_next_id_path(data_root: string?): string
	return path_util.join(normalize_data_root(data_root), "next-id")
end

function path_util.project_data_dir(pid: string, data_root: string?): string
	return path_util.join(normalize_data_root(data_root), "projects/" .. pid)
end

function path_util.layout_path(pid: string, data_root: string?): string
	return path_util.join(path_util.project_data_dir(pid, data_root), "layout.json")
end

function path_util.board_view_prefs_path(data_root: string?): string
	return path_util.join(normalize_data_root(data_root), "board_view_prefs.json")
end

-- 若 `target_path` 等于或位于 `dir_path` 内，返回相对路径（相等时返回 `""`）；否则返回 `nil`。
function path_util.relative_within_dir(
	target_path: string?,
	dir_path: string?,
	case_insensitive: boolean?
): string?
	if type(target_path) ~= "string" or type(dir_path) ~= "string" then
		return nil
	end
	local norm_target = path_util.strip_macos_private_prefix(path_util.normalize(text.trim(target_path)))
	local norm_dir = path_util.strip_macos_private_prefix(path_util.normalize(text.trim(dir_path)))
	if norm_target == "" or norm_dir == "" or norm_dir == "." or path_util.is_root(norm_dir) then
		return nil
	end
	local ci = case_insensitive == true or path_util.is_windows_path(norm_target) or path_util.is_windows_path(norm_dir)
	local cmp_target = if ci then norm_target:lower() else norm_target
	local cmp_dir = if ci then norm_dir:lower() else norm_dir
	if cmp_target == cmp_dir then
		return ""
	end
	local prefix = cmp_dir .. "/"
	if text.starts_with(cmp_target, prefix) then
		return norm_target:sub(#prefix + 1)
	end
	return nil
end

function path_util.is_path_inside_dir(
	target_path: string?,
	dir_path: string?,
	case_insensitive: boolean?
): boolean
	return path_util.relative_within_dir(target_path, dir_path, case_insensitive) ~= nil
end

return path_util
