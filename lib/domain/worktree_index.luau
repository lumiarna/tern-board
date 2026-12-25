--!strict
-- Layer 1 (COLA domain): 纯内存 Git Worktree 拓扑索引（零 I/O、零宿主 `tern`、O(1) / 亚毫秒匹配）。
-- 由 `lib/infra/worktree/git_worktree` 从 `.git/worktrees/*` 与 worktree `.git` 文件刷新填充，
-- 供 `config` / `status` 在 `< 4ms` 热路径纯内存完成 Worktree 归属与真实分支匹配。

local path_util = require("./path_util")
local text = require("./text")

local worktree_index = {}

export type WorktreeEntry = {
	path: string,
	main_root: string,
	branch: string?,
}

export type WorktreeIndex = {
	by_main: { [string]: { WorktreeEntry } },
	by_path: { [string]: WorktreeEntry },
	main_key_by_path_key: { [string]: string },
}

export type PreparedCwd = {
	key_target: string,
	entry: WorktreeEntry?,
	entry_path_key: string?,
	entry_main_key: string?,
}

-- 快路径比较键：对已归一化的常见 POSIX 绝对路径零分配直出；Windows 路径自动小写，避免热路径反复跑 `path_util.normalize`。
local function fast_compare_key(raw_path: string): string
	local len = #raw_path
	if len == 0 then
		return ""
	end
	local b1 = string.byte(raw_path, 1)
	local b_last = string.byte(raw_path, len)
	if
		b1 == 47 -- '/'
		and len > 1
		and b_last ~= 47
		and b_last > 32
		and string.find(raw_path, "\\", 1, true) == nil
		and string.find(raw_path, "//", 1, true) == nil
		and string.find(raw_path, "/./", 1, true) == nil
		and string.find(raw_path, "/..", 1, true) == nil
		and string.sub(raw_path, -2) ~= "/."
		and string.sub(raw_path, 1, 9) ~= "/private/"
	then
		return raw_path
	end
	local norm = path_util.normalize(text.trim(raw_path))
	if norm == "" then
		return ""
	end
	local folded = path_util.strip_macos_private_prefix(norm)
	if path_util.is_windows_path(folded) then
		return folded:lower()
	end
	return folded
end

local function is_valid_key(key: string): boolean
	if key == "" or key == "." or key == "/" then
		return false
	end
	-- 排除 Windows 盘符根（`c:/`）与 UNC 根（`//host/share`）
	if #key == 3 and string.byte(key, 2) == 58 and string.byte(key, 3) == 47 then
		return false
	end
	if string.sub(key, 1, 2) == "//" and string.find(key, "/", 3, true) ~= nil then
		local first_slash = string.find(key, "/", 3, true) :: number
		if string.find(key, "/", first_slash + 1, true) == nil then
			return false
		end
	end
	return true
end

local compare_key = fast_compare_key

local function is_valid_dir_path(norm: string): boolean
	return norm ~= "" and norm ~= "." and not path_util.is_root(norm)
end

function worktree_index.new(): WorktreeIndex
	return {
		by_main = {},
		by_path = {},
		main_key_by_path_key = {},
	}
end

function worktree_index.clear(index: WorktreeIndex)
	table.clear(index.by_main)
	table.clear(index.by_path)
	if index.main_key_by_path_key ~= nil then
		table.clear(index.main_key_by_path_key)
	end
end

local function sanitize_entry(entry: WorktreeEntry): WorktreeEntry?
	if type(entry.path) ~= "string" or type(entry.main_root) ~= "string" then
		return nil
	end
	local norm_path = path_util.normalize(text.trim(entry.path))
	local norm_main = path_util.normalize(text.trim(entry.main_root))
	if not is_valid_dir_path(norm_path) or not is_valid_dir_path(norm_main) then
		return nil
	end
	local branch = if type(entry.branch) == "string" and text.trim(entry.branch) ~= ""
		then text.trim(entry.branch)
		else nil
	return {
		path = norm_path,
		main_root = norm_main,
		branch = branch,
	}
end

-- 原子替换某个主仓下的全部活跃 Worktree 条目，并清理该主仓已消失的旧路径键。
function worktree_index.replace_for_main(
	index: WorktreeIndex,
	main_root: string,
	entries: { WorktreeEntry }
)
	local norm_main = path_util.normalize(text.trim(main_root))
	if not is_valid_dir_path(norm_main) then
		return
	end
	local main_key = compare_key(norm_main)
	local prev = index.by_main[main_key]
	local mk_map = index.main_key_by_path_key
	if mk_map == nil then
		mk_map = {}
		index.main_key_by_path_key = mk_map
	end
	if prev ~= nil then
		for _, old in ipairs(prev) do
			local old_key = compare_key(old.path)
			local cur = index.by_path[old_key]
			if cur ~= nil and (mk_map[old_key] or compare_key(cur.main_root)) == main_key then
				index.by_path[old_key] = nil
				mk_map[old_key] = nil
			end
		end
	end

	local next_list: { WorktreeEntry } = {}
	local seen_path: { [string]: boolean } = {}
	for _, raw_entry in ipairs(entries) do
		local clean = sanitize_entry({
			path = raw_entry.path,
			main_root = if raw_entry.main_root ~= "" then raw_entry.main_root else norm_main,
			branch = raw_entry.branch,
		})
		if clean ~= nil then
			local pkey = compare_key(clean.path)
			if not seen_path[pkey] then
				seen_path[pkey] = true
				table.insert(next_list, clean)
				index.by_path[pkey] = clean
				mk_map[pkey] = compare_key(clean.main_root)
			end
		end
	end

	if #next_list > 0 then
		table.sort(next_list, function(a: WorktreeEntry, b: WorktreeEntry): boolean
			return a.path < b.path
		end)
		index.by_main[main_key] = next_list
	else
		index.by_main[main_key] = nil
	end
end

-- 增量写入或更新单条活跃 Worktree 记录（如 `wt switch --create` 乐观写入或按需懒发现）。
function worktree_index.upsert(index: WorktreeIndex, raw_entry: WorktreeEntry): WorktreeEntry?
	local clean = sanitize_entry(raw_entry)
	if clean == nil then
		return nil
	end
	local pkey = compare_key(clean.path)
	local main_key = compare_key(clean.main_root)

	local old = index.by_path[pkey]
	if old ~= nil then
		local old_main_key = compare_key(old.main_root)
		if old_main_key ~= main_key then
			local old_list = index.by_main[old_main_key]
			if old_list ~= nil then
				for i = #old_list, 1, -1 do
					if compare_key(old_list[i].path) == pkey then
						table.remove(old_list, i)
					end
				end
				if #old_list == 0 then
					index.by_main[old_main_key] = nil
				end
			end
		end
	end

	local mk_map = index.main_key_by_path_key
	if mk_map == nil then
		mk_map = {}
		index.main_key_by_path_key = mk_map
	end
	index.by_path[pkey] = clean
	mk_map[pkey] = main_key
	local list = index.by_main[main_key]
	if list == nil then
		index.by_main[main_key] = { clean }
	else
		local replaced = false
		for i, item in ipairs(list) do
			if compare_key(item.path) == pkey then
				list[i] = clean
				replaced = true
				break
			end
		end
		if not replaced then
			table.insert(list, clean)
			table.sort(list, function(a: WorktreeEntry, b: WorktreeEntry): boolean
				return a.path < b.path
			end)
		end
	end
	return clean
end

function worktree_index.remove_path(index: WorktreeIndex, wt_path: string)
	local pkey = compare_key(wt_path)
	if pkey == "" then
		return
	end
	local existing = index.by_path[pkey]
	if existing == nil then
		return
	end
	index.by_path[pkey] = nil
	if index.main_key_by_path_key ~= nil then
		index.main_key_by_path_key[pkey] = nil
	end
	local main_key = compare_key(existing.main_root)
	local list = index.by_main[main_key]
	if list ~= nil then
		for i = #list, 1, -1 do
			if compare_key(list[i].path) == pkey then
				table.remove(list, i)
			end
		end
		if #list == 0 then
			index.by_main[main_key] = nil
		end
	end
end

function worktree_index.remove_by_branch(index: WorktreeIndex, main_root: string, branch: string)
	local main_key = compare_key(main_root)
	local clean_branch = text.trim(branch)
	if main_key == "" or clean_branch == "" then
		return
	end
	local list = index.by_main[main_key]
	if list == nil then
		return
	end
	for i = #list, 1, -1 do
		if list[i].branch == clean_branch then
			local pk = compare_key(list[i].path)
			index.by_path[pk] = nil
			if index.main_key_by_path_key ~= nil then
				index.main_key_by_path_key[pk] = nil
			end
			table.remove(list, i)
		end
	end
	if #list == 0 then
		index.by_main[main_key] = nil
	end
end

-- 查询某主仓根（或其子目录，如 monorepo 子包）关联的活跃 Worktree 列表。
function worktree_index.list_for_base(index: WorktreeIndex?, base_dir: string?): { WorktreeEntry }
	if index == nil or type(base_dir) ~= "string" or base_dir == "" then
		return {}
	end
	local norm_base = path_util.normalize(text.trim(base_dir))
	if not is_valid_dir_path(norm_base) then
		return {}
	end
	local direct = index.by_main[compare_key(norm_base)]
	if direct ~= nil then
		return table.clone(direct)
	end
	-- Monorepo 子目录投影：若 `base_dir` 位于已索引主仓内部，返回对应的 worktree 子目录条目。
	local out: { WorktreeEntry } = {}
	for _, list in pairs(index.by_main) do
		if #list > 0 then
			local main_root = list[1].main_root
			local rel = path_util.relative_within_dir(norm_base, main_root)
			if rel ~= nil and rel ~= "" then
				for _, item in ipairs(list) do
					table.insert(out, {
						path = path_util.join(item.path, rel),
						main_root = norm_base,
						branch = item.branch,
					})
				end
			end
		end
	end
	table.sort(out, function(a: WorktreeEntry, b: WorktreeEntry): boolean
		return a.path < b.path
	end)
	return out
end

local function find_entry_by_key(
	index: WorktreeIndex,
	cmp_cwd: string
): (WorktreeEntry?, string?)
	local direct = index.by_path[cmp_cwd]
	if direct ~= nil then
		return direct, cmp_cwd
	end

	local best: WorktreeEntry? = nil
	local best_key: string? = nil
	local best_len = -1
	for wt_key, entry in pairs(index.by_path) do
		local klen = #wt_key
		if
			klen > best_len
			and #cmp_cwd > klen
			and string.byte(cmp_cwd, klen + 1) == 47
			and string.sub(cmp_cwd, 1, klen) == wt_key
		then
			best_len = klen
			best = entry
			best_key = wt_key
		end
	end
	return best, best_key
end

-- 一次性预计算 `raw_cwd` 的比较键与命中的活跃 Worktree，供多项目/多 `tag_sessions` 批量匹配复用（零重复扫描）。
function worktree_index.prepare_cwd(
	index: WorktreeIndex?,
	raw_cwd: string?
): PreparedCwd?
	if type(raw_cwd) ~= "string" or raw_cwd == "" then
		return nil
	end
	local key_target = fast_compare_key(raw_cwd)
	if not is_valid_key(key_target) then
		return nil
	end
	if index == nil or next(index.by_path) == nil then
		return {
			key_target = key_target,
			entry = nil,
			entry_path_key = nil,
			entry_main_key = nil,
		}
	end
	local entry, entry_path_key = find_entry_by_key(index, key_target)
	if entry == nil or entry_path_key == nil then
		return {
			key_target = key_target,
			entry = nil,
			entry_path_key = nil,
			entry_main_key = nil,
		}
	end
	local mk_map = index.main_key_by_path_key
	local entry_main_key = if mk_map ~= nil and mk_map[entry_path_key] ~= nil
		then mk_map[entry_path_key]
		else fast_compare_key(entry.main_root)
	return {
		key_target = key_target,
		entry = entry,
		entry_path_key = entry_path_key,
		entry_main_key = entry_main_key,
	}
end

function worktree_index.match_prepared_base(
	prepared: PreparedCwd?,
	raw_base: string?
): (boolean, string?)
	if prepared == nil or type(raw_base) ~= "string" or raw_base == "" then
		return false, nil
	end
	local key_base = fast_compare_key(raw_base)
	if not is_valid_key(key_base) then
		return false, nil
	end
	local key_target = prepared.key_target
	if key_target == key_base then
		return true, nil
	end
	local entry = prepared.entry
	if entry == nil then
		return false, nil
	end
	local key_main = prepared.entry_main_key :: string
	if key_main == key_base then
		return true, entry.branch
	end
	-- Monorepo 子目录场景：`raw_base` 为 `entry.main_root` 的子目录，验证 `key_target` 位于对应 worktree 投影内。
	local mlen = #key_main
	if #key_base > mlen and string.byte(key_base, mlen + 1) == 47 and string.sub(key_base, 1, mlen) == key_main then
		local rel_sub = string.sub(key_base, mlen + 2)
		local expected_sub = (prepared.entry_path_key :: string) .. "/" .. rel_sub
		local elen = #expected_sub
		if
			key_target == expected_sub
			or (#key_target > elen and string.byte(key_target, elen + 1) == 47 and string.sub(key_target, 1, elen) == expected_sub)
		then
			return true, entry.branch
		end
	end
	return false, nil
end

-- 查找包含 `raw_cwd` 的活跃 Worktree（优先精确 O(1) 命中，否则最长前缀匹配支持 worktree 子目录）。
function worktree_index.find_for_cwd(index: WorktreeIndex?, raw_cwd: string?): WorktreeEntry?
	if index == nil or type(raw_cwd) ~= "string" or raw_cwd == "" then
		return nil
	end
	if next(index.by_path) == nil then
		return nil
	end
	local cmp_cwd = fast_compare_key(raw_cwd)
	if not is_valid_key(cmp_cwd) then
		return nil
	end
	local entry, _ = find_entry_by_key(index, cmp_cwd)
	return entry
end

-- 按真实分支名（或旧卡片残留的 `/` -> `-` 规范化分支名）查找主仓对应的活跃 Worktree。
function worktree_index.find_by_branch(
	index: WorktreeIndex?,
	base_dir: string?,
	branch: string?
): WorktreeEntry?
	if index == nil or type(base_dir) ~= "string" or type(branch) ~= "string" then
		return nil
	end
	local target = text.trim(branch)
	if target == "" then
		return nil
	end
	local entries = worktree_index.list_for_base(index, base_dir)
	for _, entry in ipairs(entries) do
		if entry.branch == target then
			return entry
		end
	end
	local target_sanitized = (target:gsub("[/\\]+", "-"))
	for _, entry in ipairs(entries) do
		if entry.branch ~= nil and (entry.branch:gsub("[/\\]+", "-")) == target_sanitized then
			return entry
		end
	end
	return nil
end

-- 纯内存判断 `norm_cwd` 是否精确等于 `raw_base`，或位于 `raw_base` 关联的某个活跃 Worktree 内。
-- 严格遵守核心不变量 1：主仓仅精确匹配 `raw_base`（不回溯父目录）；Worktree 支持其根目录及子目录，并返回真实分支名。
function worktree_index.match_base_or_worktree(
	index: WorktreeIndex?,
	norm_cwd: string,
	raw_base: string?
): (boolean, string?)
	local prepared = worktree_index.prepare_cwd(index, norm_cwd)
	if prepared == nil then
		return false, nil
	end
	return worktree_index.match_prepared_base(prepared, raw_base)
end

return worktree_index
