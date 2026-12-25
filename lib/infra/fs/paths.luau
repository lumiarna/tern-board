--!strict
-- Layer 1 (COLA infra/fs): 宿主环境路径（`HOME`、`tern.plugin.data`）与磁盘目录探测；纯路径计算委托 `lib/domain/path_util.luau`。

local path_util = require("../../domain/path_util")

local paths = {}

local function resolve_data_root(data_root: string?): string
	return if data_root and data_root ~= "" then path_util.normalize(data_root) else paths.data_dir()
end

local function get_env_home(): string
	if tern and tern.getenv then
		local is_win = tern.runtime ~= nil and tern.runtime.os == "windows"
		local order = if is_win then { "USERPROFILE", "HOME" } else { "HOME", "USERPROFILE" }
		for _, key in ipairs(order) do
			local ok, h = pcall(tern.getenv, key)
			if ok and type(h) == "string" and h ~= "" then
				return path_util.normalize(h)
			end
		end
		if is_win then
			local ok_d, drive = pcall(tern.getenv, "HOMEDRIVE")
			local ok_p, hpath = pcall(tern.getenv, "HOMEPATH")
			if ok_d and ok_p and type(drive) == "string" and drive ~= "" and type(hpath) == "string" and hpath ~= "" then
				return path_util.normalize(drive .. hpath)
			end
		end
	end
	return ""
end

paths.HOME = get_env_home()

function paths.set_home(home: string)
	if type(home) == "string" and home ~= "" then
		paths.HOME = path_util.normalize(home)
	end
end

paths.normalize = path_util.normalize
paths.parent_dir = path_util.parent_dir
paths.is_root = path_util.is_root
paths.djb2_hex = path_util.djb2_hex
paths.compute_pid = path_util.compute_pid

function paths.resolve_worktree_dir_for_branch(
	base_dir: string,
	branch: string,
	is_dir_fn: ((string) -> boolean)?
): (string, boolean)
	local check_dir = is_dir_fn or paths.is_existing_dir
	local candidates = path_util.candidate_worktree_dirs_for_branch(base_dir, branch)
	for _, dir in ipairs(candidates) do
		if check_dir(dir) then
			return dir, true
		end
	end
	return candidates[1], false
end

-- 仅检查 `<cwd>/.tern/board.json`（不回溯父目录）。
function paths.has_config_in_cwd(cwd: string, fs_exists: ((string) -> boolean)?): boolean
	if cwd == "" then
		return false
	end
	local norm = paths.normalize(cwd)
	if norm == "" or norm == "." or path_util.is_root(norm) then
		return false
	end
	local cfg_path = path_util.config_in_cwd(norm)
	local exists_fn = fs_exists or (if tern and tern.fs then tern.fs.exists else nil)
	if not exists_fn then
		return false
	end
	local ok, exists = pcall(exists_fn, cfg_path)
	return ok and exists == true
end

function paths.find_project_in_cwd(cwd: string, fs_exists: ((string) -> boolean)?): string?
	if paths.has_config_in_cwd(cwd, fs_exists) then
		return paths.normalize(cwd)
	end
	return nil
end

function paths.data_dir(): string
	if tern and tern.plugin and tern.plugin.data then
		return paths.normalize(tern.plugin.data)
	end
	return ".tern-board-data"
end

function paths.projects_registry_path(data_root: string?): string
	return path_util.projects_registry_path(resolve_data_root(data_root))
end

function paths.global_next_id_path(data_root: string?): string
	return path_util.global_next_id_path(resolve_data_root(data_root))
end

function paths.project_data_dir(pid: string, data_root: string?): string
	return path_util.project_data_dir(pid, resolve_data_root(data_root))
end

function paths.layout_path(pid: string, data_root: string?): string
	return path_util.layout_path(pid, resolve_data_root(data_root))
end

function paths.board_view_prefs_path(data_root: string?): string
	return path_util.board_view_prefs_path(resolve_data_root(data_root))
end


function paths.is_existing_dir(path: string): boolean
	local norm = paths.normalize(path)
	if norm == "" then
		return false
	end
	local ok, entries = pcall(tern.fs.list, norm)
	return ok and type(entries) == "table"
end

return paths
