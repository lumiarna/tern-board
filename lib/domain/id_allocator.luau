--!strict
-- Layer 2 (COLA domain): 全局单调 Task ID 分配器（`A<n>`）与 `IdAllocatorStoragePort` 持久化端口。
-- 仅持久化单个整数计数器 `<data>/next-id`，严禁依赖宿主 `tern.*`。

local path_util = require("./path_util")

local id_allocator = {}

export type IdAllocatorStoragePort = {
	read_global_next_id: (data_root: string?, custom_ops: any?) -> number,
	write_global_next_id: (next_num: number, data_root: string?, custom_ops: any?) -> (boolean, string?),
	resolve_data_root: ((data_root: string?) -> string)?,
}

local storage_port: IdAllocatorStoragePort? = nil

function id_allocator.set_storage(port: IdAllocatorStoragePort?)
	storage_port = port
end

function id_allocator.get_storage(): IdAllocatorStoragePort?
	return storage_port
end

local function require_storage(): IdAllocatorStoragePort
	if storage_port == nil then
		error(
			"tern-board: id_allocator storage port is not installed; call id_allocator.set_storage(...) in composition root",
			2
		)
	end
	return storage_port
end

function id_allocator.resolve_data_root(data_root: string?): string
	if data_root and data_root ~= "" then
		return path_util.normalize(data_root)
	end
	if storage_port and storage_port.resolve_data_root then
		return path_util.normalize(storage_port.resolve_data_root(data_root))
	end
	return ".tern-board-data"
end

function id_allocator.parse_next_id(raw: string?): number
	if not raw then
		return 1
	end
	local n = tonumber(raw:match("^%s*(%d+)%s*$") or "")
	if not n or n < 1 then
		return 1
	end
	return math.floor(n)
end

function id_allocator.format_next_id(next_num: number): string
	return tostring(math.max(1, math.floor(next_num))) .. "\n"
end

function id_allocator.read_global_next_id(data_root: string?, custom_ops: any?): number
	return require_storage().read_global_next_id(data_root, custom_ops)
end

function id_allocator.write_global_next_id(
	next_num: number,
	data_root: string?,
	custom_ops: any?
): (boolean, string?)
	return require_storage().write_global_next_id(next_num, data_root, custom_ops)
end

-- 全局单调 ID 分配器：从 `<data>/next-id` 起步，跳过 `used_keys` 中已被占用的键；
-- 写盘持久化失败时中止分配且不污染 `used_keys` / `next_num`。
function id_allocator.make_allocator(
	used_keys: { [string]: boolean },
	read_next_fn: (() -> number)?,
	write_next_fn: ((number) -> ...any)?,
	data_root: string?,
	custom_ops: any?
): () -> (string?, string?, string?)
	local next_num: number? = nil
	local r_fn = read_next_fn or function(): number
		return id_allocator.read_global_next_id(data_root, custom_ops)
	end
	local w_fn: (number) -> ...any = write_next_fn or function(n: number): (boolean, string?)
		return id_allocator.write_global_next_id(n, data_root, custom_ops)
	end

	return function(): (string?, string?, string?)
		if next_num == nil then
			next_num = r_fn()
		end
		local num = math.max(1, math.floor(next_num :: number))
		while used_keys["a" .. tostring(num)] do
			num += 1
		end
		local candidate_next = num + 1
		local ok_w: any, w_err: any = w_fn(candidate_next)
		if ok_w == false then
			return nil, nil, "failed to persist global next-id: " .. tostring(w_err or "write failed")
		end
		local new_id = "A" .. tostring(num)
		local new_key = "a" .. tostring(num)
		used_keys[new_key] = true
		next_num = candidate_next
		return new_id, new_key, nil
	end
end

function id_allocator.allocate_global_id(
	used_keys: { [string]: boolean },
	data_root: string?,
	custom_ops: any?
): (string?, string?, string?)
	local alloc = id_allocator.make_allocator(used_keys, nil, nil, data_root, custom_ops)
	return alloc()
end

return id_allocator
