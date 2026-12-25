--!strict
-- Layer 1 (COLA domain): 纯路径值对象与确定性布局计算原语（零 I/O、零宿主 `tern`、零环境变量）。

local const = require("./const")
local text = require("./text")

local path_util = {}

local function join_under_root(root: string, suffix: string): string
	local norm = path_util.normalize(root)
	local prefix = if norm == "/" then "" else norm
	return path_util.normalize(prefix .. suffix)
end

local function normalize_data_root(data_root: string?): string
	if data_root and data_root ~= "" then
		return path_util.normalize(data_root)
	end
	return ".tern-board-data"
end

function path_util.normalize(path: string): string
	if path == "" then
		return ""
	end
	local p = path:gsub("\\", "/")
	local is_abs = p:sub(1, 1) == "/"
	local parts: { string } = {}
	for part in p:gmatch("[^/]+") do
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
	local joined = table.concat(parts, "/")
	if is_abs then
		return "/" .. joined
	end
	return if joined == "" then "." else joined
end

function path_util.parent_dir(path: string): string?
	local norm = path_util.normalize(path)
	if norm == "/" or norm == "" or norm == "." then
		return nil
	end
	local parent = norm:match("^(.*)/[^/]+$")
	if not parent then
		return nil
	end
	if parent == "" then
		return "/"
	end
	return parent
end

function path_util.dirname(path: string): string
	return path_util.parent_dir(path) or "."
end

function path_util.basename(path: string): string
	local norm = path_util.normalize(path)
	if norm == "/" or norm == "" then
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
	if trimmed:sub(1, 2) == "~/" then
		if effective_home ~= "" then
			return path_util.normalize(effective_home .. trimmed:sub(2))
		end
		return path_util.normalize(trimmed)
	end
	if trimmed:sub(1, 1) == "/" then
		return path_util.normalize(trimmed)
	end
	return path_util.normalize(root .. "/" .. trimmed)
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
	return join_under_root(cwd, "/" .. const.CONFIG_REL_PATH)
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
function path_util.match_base_or_worktree_dir(norm_cwd: string, raw_base: string?): (boolean, string?)
	if type(raw_base) ~= "string" or raw_base == "" then
		return false, nil
	end
	local norm_base = path_util.normalize(raw_base)
	if norm_base == "" or norm_base == "." or norm_base == "/" then
		return false, nil
	end
	if norm_cwd == norm_base then
		return true, nil
	end
	local wt_prefix = norm_base .. const.WORKTREE_PATH_INFIX
	if norm_cwd:sub(1, #wt_prefix) == wt_prefix and #norm_cwd > #wt_prefix then
		local rest = norm_cwd:sub(#wt_prefix + 1)
		local branch = rest:match("^([^/]+)")
		if branch and branch ~= "" then
			return true, branch
		end
	end
	return false, nil
end

function path_util.projects_registry_path(data_root: string?): string
	return normalize_data_root(data_root) .. "/projects.json"
end

function path_util.global_next_id_path(data_root: string?): string
	return normalize_data_root(data_root) .. "/next-id"
end

function path_util.project_data_dir(pid: string, data_root: string?): string
	return normalize_data_root(data_root) .. "/projects/" .. pid
end


function path_util.layout_path(pid: string, data_root: string?): string
	return path_util.project_data_dir(pid, data_root) .. "/layout.json"
end

function path_util.board_view_prefs_path(data_root: string?): string
	return normalize_data_root(data_root) .. "/board_view_prefs.json"
end


function path_util.is_path_inside_dir(target_path: string?, dir_path: string?): boolean
	if type(target_path) ~= "string" or type(dir_path) ~= "string" then
		return false
	end
	local norm_target = path_util.normalize(text.trim(target_path))
	local norm_dir = path_util.normalize(text.trim(dir_path))
	if norm_target == "" or norm_dir == "" or norm_dir == "/" or norm_dir == "." then
		return false
	end
	return norm_target == norm_dir or text.starts_with(norm_target, norm_dir .. "/")
end

return path_util
