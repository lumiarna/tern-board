--!strict
-- Layer 2 (COLA infra/worktree): 零进程 Git 原生 Worktree 元数据读取器（零全局 `tern` 依赖）。
-- 直接读取标准 `.git/worktrees/<id>/{gitdir,HEAD,commondir}` 与 worktree `.git` 指针文件，
-- 兼容任意目录布局（Worktrunk 默认兄弟目录、自定义模板、原生 `git worktree add`、bare repo、相对路径 `gitdir`）。

local path_util = require("../../domain/path_util")
local text = require("../../domain/text")
local worktree_index = require("../../domain/worktree_index")

local git_worktree = {}

export type WorktreeEntry = worktree_index.WorktreeEntry

local MAX_META_READ_BYTES = 4096
local MAX_ANCESTOR_DEPTH = 16

local function read_first_line(
	path: string,
	fs_read: (string, number?) -> string
): string?
	local ok, raw = pcall(fs_read, path, MAX_META_READ_BYTES)
	if not ok or type(raw) ~= "string" or raw == "" then
		return nil
	end
	local nl = raw:find("\n", 1, true)
	local line = if nl ~= nil then raw:sub(1, nl - 1) else raw
	line = line:gsub("\r$", "")
	local trimmed = text.trim(line)
	return if trimmed ~= "" then trimmed else nil
end

local function exists_safe(path: string, fs_exists: ((string) -> boolean)?): boolean
	if fs_exists == nil then
		return false
	end
	local ok, ex = pcall(fs_exists, path)
	return ok and ex == true
end

local function strip_trailing_dot_git(norm_path: string): string?
	if #norm_path <= 5 then
		return nil
	end
	if norm_path:sub(-5):lower() == "/.git" then
		local root = norm_path:sub(1, -6)
		if root ~= "" and not path_util.is_root(root) then
			return root
		end
	end
	return nil
end

function git_worktree.parse_gitdir_pointer(content: string, dot_git_parent_dir: string): string?
	if type(content) ~= "string" or content == "" then
		return nil
	end
	local nl = content:find("\n", 1, true)
	local line = (if nl ~= nil then content:sub(1, nl - 1) else content):gsub("\r$", "")
	local raw_target = line:match("^%s*gitdir:%s*(.-)%s*$")
	if not raw_target or raw_target == "" then
		return nil
	end
	return path_util.resolve_relative(dot_git_parent_dir, raw_target)
end

function git_worktree.parse_head_branch(content: string?): string?
	if type(content) ~= "string" or content == "" then
		return nil
	end
	local nl = content:find("\n", 1, true)
	local line = text.trim((if nl ~= nil then content:sub(1, nl - 1) else content):gsub("\r$", ""))
	local branch = line:match("^ref:%s*refs/heads/(.+)$")
	if not branch then
		return nil
	end
	local clean = text.trim(branch)
	return if clean ~= "" then clean else nil
end

-- 解析 linked worktree 私有元数据目录（`<common>/.git/worktrees/<id>`）对应的 common git dir 与主仓根。
-- 要求 `<wt_gitdir>/commondir` 与 `<wt_gitdir>/gitdir` 同时存在，以严格区分 linked worktree 与 git submodule。
local function resolve_linked_worktree_common(
	wt_gitdir: string,
	fs_read: (string, number?) -> string
): (string?, string?)
	local commondir_raw = read_first_line(path_util.join(wt_gitdir, "commondir"), fs_read)
	if commondir_raw == nil then
		return nil, nil
	end
	local back_gitdir = read_first_line(path_util.join(wt_gitdir, "gitdir"), fs_read)
	if back_gitdir == nil then
		return nil, nil
	end
	local common_dir = path_util.resolve_relative(wt_gitdir, commondir_raw)
	if common_dir == "" or common_dir == "." or path_util.is_root(common_dir) then
		return nil, nil
	end
	local main_root = strip_trailing_dot_git(common_dir) or common_dir
	return common_dir, main_root
end

-- 反向解析任意 `cwd`：检查自身或祖先目录是否存在 linked worktree `.git` 指针文件，
-- 返回 `{ path = worktree_root, main_root = main_repo_root, branch = real_branch }`；主仓或非 Git 目录返回 `nil`。
function git_worktree.inspect_cwd(
	cwd: string?,
	fs_exists: (string) -> boolean,
	fs_read: (string, number?) -> string
): WorktreeEntry?
	if type(cwd) ~= "string" or text.trim(cwd) == "" then
		return nil
	end
	local dir: string? = path_util.normalize(text.trim(cwd))
	local depth = 0
	while dir ~= nil and dir ~= "" and dir ~= "." and not path_util.is_root(dir) and depth < MAX_ANCESTOR_DEPTH do
		depth += 1
		local dot_git = path_util.join(dir, ".git")
		if exists_safe(dot_git, fs_exists) then
			local first_line = read_first_line(dot_git, fs_read)
			if first_line == nil then
				-- `.git` 为目录（普通主仓根目录），绝非 linked worktree
				return nil
			end
			local wt_gitdir = git_worktree.parse_gitdir_pointer(first_line, dir)
			if wt_gitdir == nil then
				return nil
			end
			local _, main_root = resolve_linked_worktree_common(wt_gitdir, fs_read)
			if main_root == nil then
				return nil
			end
			local head_line = read_first_line(path_util.join(wt_gitdir, "HEAD"), fs_read)
			local branch = git_worktree.parse_head_branch(head_line)
			return {
				path = dir,
				main_root = main_root,
				branch = branch,
			}
		end
		dir = path_util.parent_dir(dir)
	end
	return nil
end

-- 定位给定目录所属 Git 仓库的 common git dir 与主仓根（兼容普通仓、monorepo 子目录、linked worktree 及 bare repo）。
local function resolve_repo_git_dir(
	repo_root: string,
	fs_list: (string) -> { string },
	fs_read: (string, number?) -> string,
	fs_exists: ((string) -> boolean)?
): (string?, string?)
	local norm_start = path_util.normalize(text.trim(repo_root))
	if norm_start == "" or norm_start == "." or path_util.is_root(norm_start) then
		return nil, nil
	end

	-- 快速路径：直接检查 `<norm_start>/.git`（当注入 `fs_exists` 时先判存在，避免对非 Git 目录无谓读盘）
	local direct_git = path_util.join(norm_start, ".git")
	if fs_exists == nil or exists_safe(direct_git, fs_exists) then
		local direct_dot_git_line = read_first_line(direct_git, fs_read)
		if direct_dot_git_line ~= nil then
			local wt_gitdir = git_worktree.parse_gitdir_pointer(direct_dot_git_line, norm_start)
			if wt_gitdir ~= nil then
				local common_dir, main_root = resolve_linked_worktree_common(wt_gitdir, fs_read)
				if common_dir ~= nil and main_root ~= nil then
					return common_dir, main_root
				end
			end
		else
			local ok_l, wt_entries = pcall(fs_list, path_util.join(direct_git, "worktrees"))
			if ok_l and type(wt_entries) == "table" then
				return direct_git, norm_start
			end
			if exists_safe(path_util.join(direct_git, "HEAD"), fs_exists) then
				return direct_git, norm_start
			end
		end
	end

	-- Bare repo 检测：`<norm_start>/HEAD` 与 `<norm_start>/worktrees`
	local bare_wt_dir = path_util.join(norm_start, "worktrees")
	if fs_exists == nil or exists_safe(bare_wt_dir, fs_exists) then
		local ok_bare, bare_entries = pcall(fs_list, bare_wt_dir)
		if ok_bare and type(bare_entries) == "table" then
			local bare_head_path = path_util.join(norm_start, "HEAD")
			if exists_safe(bare_head_path, fs_exists) or read_first_line(bare_head_path, fs_read) ~= nil then
				return norm_start, norm_start
			end
		end
	end

	-- Monorepo 子目录向上探测主仓 `.git`
	local dir = path_util.parent_dir(norm_start)
	local depth = 1
	while dir ~= nil and dir ~= "" and dir ~= "." and not path_util.is_root(dir) and depth < MAX_ANCESTOR_DEPTH do
		depth += 1
		local anc_git = path_util.join(dir, ".git")
		if fs_exists == nil or exists_safe(anc_git, fs_exists) then
			local anc_line = read_first_line(anc_git, fs_read)
			if anc_line ~= nil then
				local wt_gitdir = git_worktree.parse_gitdir_pointer(anc_line, dir)
				if wt_gitdir ~= nil then
					local common_dir, main_root = resolve_linked_worktree_common(wt_gitdir, fs_read)
					if common_dir ~= nil and main_root ~= nil then
						return common_dir, main_root
					end
				end
				return nil, nil
			elseif exists_safe(path_util.join(anc_git, "HEAD"), fs_exists) then
				return anc_git, dir
			else
				local ok_al, anc_wt = pcall(fs_list, path_util.join(anc_git, "worktrees"))
				if ok_al and type(anc_wt) == "table" then
					return anc_git, dir
				end
			end
		end
		dir = path_util.parent_dir(dir)
	end

	return nil, nil
end

-- 正向列举主仓当前全部活跃 linked worktrees（读取 `<git_dir>/worktrees/<id>/{gitdir,HEAD}`）。
function git_worktree.list_repo_worktrees(
	repo_root: string?,
	fs_list: (string) -> { string },
	fs_read: (string, number?) -> string,
	fs_exists: ((string) -> boolean)?
): { WorktreeEntry }
	if type(repo_root) ~= "string" or text.trim(repo_root) == "" then
		return {}
	end
	local git_dir, main_root = resolve_repo_git_dir(repo_root, fs_list, fs_read, fs_exists)
	if git_dir == nil or main_root == nil then
		return {}
	end
	local worktrees_dir = path_util.join(git_dir, "worktrees")
	local ok_list, ids = pcall(fs_list, worktrees_dir)
	if not ok_list or type(ids) ~= "table" or #ids == 0 then
		return {}
	end

	local out: { WorktreeEntry } = {}
	local seen: { [string]: boolean } = {}
	for _, id in ipairs(ids) do
		if type(id) == "string" and id ~= "" and id:sub(1, 1) ~= "." then
			local meta_dir = path_util.join(worktrees_dir, id)
			local raw_gitdir = read_first_line(path_util.join(meta_dir, "gitdir"), fs_read)
			if raw_gitdir ~= nil then
				local wt_git_file = path_util.resolve_relative(meta_dir, raw_gitdir)
				local wt_root = strip_trailing_dot_git(wt_git_file)
				if wt_root ~= nil then
					-- 若调用方提供 `fs_exists`，过滤已被手工删除但尚未 `git worktree prune` 的过期元数据。
					local alive = true
					if fs_exists ~= nil then
						alive = exists_safe(wt_git_file, fs_exists) or exists_safe(wt_root, fs_exists)
					end
					if alive then
						local key = path_util.canonical_compare_key(path_util.strip_macos_private_prefix(wt_root))
						if not seen[key] then
							seen[key] = true
							local head_line = read_first_line(path_util.join(meta_dir, "HEAD"), fs_read)
							local branch = git_worktree.parse_head_branch(head_line)
							table.insert(out, {
								path = wt_root,
								main_root = main_root,
								branch = branch,
							})
						end
					end
				end
			end
		end
	end

	table.sort(out, function(a: WorktreeEntry, b: WorktreeEntry): boolean
		return a.path < b.path
	end)
	return out
end

-- 按真实分支名（或兼容旧卡片残留的 `/` -> `-` 形式）从主仓活跃 worktrees 中解析目录路径。
function git_worktree.resolve_dir_for_branch(
	repo_root: string?,
	branch: string?,
	fs_list: (string) -> { string },
	fs_read: (string, number?) -> string,
	fs_exists: ((string) -> boolean)?
): (string?, boolean)
	if type(repo_root) ~= "string" or type(branch) ~= "string" then
		return nil, false
	end
	local target = text.trim(branch)
	if target == "" then
		return nil, false
	end
	local entries = git_worktree.list_repo_worktrees(repo_root, fs_list, fs_read, fs_exists)
	for _, entry in ipairs(entries) do
		if entry.branch == target then
			return entry.path, true
		end
	end
	local target_sanitized = (target:gsub("[/\\]+", "-"))
	for _, entry in ipairs(entries) do
		if entry.branch ~= nil and (entry.branch:gsub("[/\\]+", "-")) == target_sanitized then
			return entry.path, true
		end
	end
	return nil, false
end

return git_worktree
