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
	return ".tern-board-data"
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

-- 核心不变量 1：仅定位 `<cwd>/.tern/board.json`，绝不向父目录回溯。
function path_util.config_in_cwd(cwd: string): string
	return join_under_root(cwd, const.CONFIG_REL_PATH)
end

function path_util.sanitize_worktree_branch_dir(branch: string): string
	return (branch:gsub("[/\\]+", "-"))
end

function path_util.worktree_dir_for_branch(base_dir: string, branch: string): string
	return join_under_root(base_dir, const.WORKTREE_PATH_INFIX .. branch)
end

-- 兼容 Worktrunk `{{ branch | sanitize }}`（如 `feat/login` -> `feat-login`）与原始分支目录名；优先默认 sanitize 路径。
function path_util.candidate_worktree_dirs_for_branch(base_dir: string, branch: string): { string }
	local raw_dir = path_util.worktree_dir_for_branch(base_dir, branch)
	local sanitized = path_util.sanitize_worktree_branch_dir(branch)
	local sanitized_dir = path_util.worktree_dir_for_branch(base_dir, sanitized)
	if sanitized_dir == raw_dir then
		return { raw_dir }
	end
	return { sanitized_dir, raw_dir }
end

-- 判断 `norm_cwd` 是否精确等于 `raw_base` 或位于 `<raw_base>/.worktrunk/worktrees/<branch>[/...]` 下。
function path_util.match_base_or_worktree_dir(
	norm_cwd: string,
	raw_base: string?,
	case_insensitive: boolean?
): (boolean, string?)
	if type(raw_base) ~= "string" or raw_base == "" then
		return false, nil
	end
	local norm_base = path_util.normalize(raw_base)
	if norm_base == "" or norm_base == "." or path_util.is_root(norm_base) then
		return false, nil
	end
	local norm_target = path_util.normalize(norm_cwd)
	local ci = case_insensitive == true or path_util.is_windows_path(norm_target) or path_util.is_windows_path(norm_base)
	local cmp_target = if ci then norm_target:lower() else norm_target
	local cmp_base = if ci then norm_base:lower() else norm_base

	if cmp_target == cmp_base then
		return true, nil
	end
	local wt_prefix = cmp_base .. const.WORKTREE_PATH_INFIX
	if cmp_target:sub(1, #wt_prefix) == wt_prefix and #cmp_target > #wt_prefix then
		-- 从原始大小写的 `norm_target` 提取分支名，保留分支原始大小写。
		local rest = norm_target:sub(#wt_prefix + 1)
		local branch = rest:match("^([^/]+)")
		if branch and branch ~= "" then
			return true, branch
		end
	end
	return false, nil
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

function path_util.is_path_inside_dir(
	target_path: string?,
	dir_path: string?,
	case_insensitive: boolean?
): boolean
	if type(target_path) ~= "string" or type(dir_path) ~= "string" then
		return false
	end
	local norm_target = path_util.normalize(text.trim(target_path))
	local norm_dir = path_util.normalize(text.trim(dir_path))
	if norm_target == "" or norm_dir == "" or norm_dir == "." or path_util.is_root(norm_dir) then
		return false
	end
	local ci = case_insensitive == true or path_util.is_windows_path(norm_target) or path_util.is_windows_path(norm_dir)
	local cmp_target = if ci then norm_target:lower() else norm_target
	local cmp_dir = if ci then norm_dir:lower() else norm_dir
	return cmp_target == cmp_dir or text.starts_with(cmp_target, cmp_dir .. "/")
end

return path_util
