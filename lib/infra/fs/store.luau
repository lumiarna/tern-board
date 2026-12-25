--!strict
-- Layer 2: JSON 持久化（format = 1 校验与 .corrupt 损坏隔离）、cx.docs 缓冲同步与 KV 读写原语。

local const = require("../../domain/const")
local id_allocator = require("../../domain/id_allocator")
local paths = require("./paths")

local store = {}

store.FORMAT = 1

export type FsOps = {
	exists: ((path: string) -> boolean)?,
	list: ((path: string) -> { string })?,
	read: ((path: string, max_bytes: number?) -> string)?,
	write: ((path: string, content: string) -> ())?,
	mkdir: ((path: string) -> ())?,
	json_encode: ((val: any, pretty: boolean?) -> string)?,
	json_decode: ((text: string) -> any)?,
	warn: ((msg: string) -> ())?,
}

type ResolvedFsOps = {
	exists: (string) -> boolean,
	list: ((string) -> { string })?,
	read: (string, number?) -> string,
	write: (string, string) -> (),
	mkdir: (string) -> (),
	json_encode: (any, boolean?) -> string,
	json_decode: (string) -> any,
	warn: (string) -> (),
}

-- 模块级缓存默认端口表（动态读取全局 `tern` 以兼容测试替身），避免每次 I/O 重复分配闭包。
local DEFAULT_OPS: ResolvedFsOps = {
	exists = function(p: string): boolean
		local t: any = tern
		return t.fs.exists(p)
	end,
	list = function(p: string): { string }
		local t: any = tern
		return t.fs.list(p)
	end,
	read = function(p: string, max: number?): string
		local t: any = tern
		return t.fs.read(p, max)
	end,
	write = function(p: string, c: string)
		local t: any = tern
		t.fs.write(p, c)
	end,
	mkdir = function(p: string)
		local t: any = tern
		t.fs.mkdir(p)
	end,
	json_encode = function(v: any, pretty: boolean?): string
		local t: any = tern
		return t.json.encode(v, pretty)
	end,
	json_decode = function(raw: string): any
		local t: any = tern
		return t.json.decode(raw)
	end,
	warn = function(msg: string)
		local t: any = tern
		if t and t.log and t.log.warn then
			t.log.warn(msg)
		end
	end,
}

local function resolve_ops(custom: FsOps?): ResolvedFsOps
	if custom == nil then
		return DEFAULT_OPS
	end
	return {
		exists = custom.exists or DEFAULT_OPS.exists,
		list = custom.list,
		read = custom.read or DEFAULT_OPS.read,
		write = custom.write or DEFAULT_OPS.write,
		mkdir = custom.mkdir or DEFAULT_OPS.mkdir,
		json_encode = custom.json_encode or DEFAULT_OPS.json_encode,
		json_decode = custom.json_decode or DEFAULT_OPS.json_decode,
		warn = custom.warn or DEFAULT_OPS.warn,
	}
end

function store.kv_get(key: string): any
	local t: any = tern
	if not (t and t.kv and t.kv.get) then
		return nil
	end
	local ok, val = pcall(t.kv.get, key)
	return if ok then val else nil
end

function store.kv_set(key: string, val: any)
	local t: any = tern
	if not (t and t.kv and t.kv.set) then
		return
	end
	pcall(t.kv.set, key, val)
end

-- 有界环形 KV 表写入：按 `entry.seq` 淘汰最旧条目，确保最多保留 `max_entries` 条记录。
function store.kv_upsert_bounded(
	kv_key: string,
	entry_key: string,
	entry_val: { [string]: any },
	max_entries: number
)
	local t: any = tern
	if not (t and t.kv and t.kv.get and t.kv.set) then
		return
	end
	local raw = store.kv_get(kv_key)
	local map: { [string]: any } = {}
	local keys: { { k: string, seq: number } } = {}
	if type(raw) == "table" then
		for k, v in pairs(raw) do
			if type(k) == "string" and type(v) == "table" then
				map[k] = v
				table.insert(keys, { k = k, seq = tonumber(v.seq) or 0 })
			end
		end
	end
	map[entry_key] = entry_val
	if #keys >= max_entries then
		table.sort(keys, function(a, b)
			return a.seq < b.seq
		end)
		for i = 1, #keys - (max_entries - 1) do
			map[keys[i].k] = nil
		end
	end
	store.kv_set(kv_key, map)
end

function store.file_exists(path: string, custom_ops: FsOps?): boolean
	local ops = resolve_ops(custom_ops)
	local ok, ex = pcall(ops.exists, path)
	return ok and ex == true
end

function store.warn(msg: string, custom_ops: FsOps?)
	local ops = resolve_ops(custom_ops)
	pcall(ops.warn, msg)
end

function store.read_text(path: string, max_bytes: number?, custom_ops: FsOps?): (string?, string?)
	local ops = resolve_ops(custom_ops)
	local ok, res = pcall(ops.read, path, max_bytes or const.MAX_FILE_BYTES)
	if not ok or type(res) ~= "string" then
		return nil, tostring(res)
	end
	return res, nil
end

function store.write_text(path: string, content: string, custom_ops: FsOps?): (boolean, string?)
	local ops = resolve_ops(custom_ops)
	local parent = paths.parent_dir(path)
	if parent and parent ~= "" and parent ~= "." and not paths.is_root(parent) then
		pcall(ops.mkdir, parent)
	end
	local ok, err = pcall(ops.write, path, content)
	if not ok then
		return false, tostring(err)
	end
	return true, nil
end

-- Core Invariant 8: JSON 解码与 format = 1 校验 + .corrupt 损坏备份（供已有文本直接复用，避免二次读盘）。
function store.decode_json_raw(path: string, raw: string, custom_ops: FsOps?): (any?, string?)
	local ops = resolve_ops(custom_ops)
	local ok_d, val = pcall(ops.json_decode, raw)
	if not ok_d or type(val) ~= "table" then
		local corrupt_path = path .. ".corrupt"
		pcall(ops.write, corrupt_path, raw)
		ops.warn("tern-board: corrupt JSON backed up to " .. corrupt_path)
		return nil, "corrupt JSON in " .. path
	end
	if type(val.format) == "number" and val.format > store.FORMAT then
		ops.warn("tern-board: " .. path .. " has unsupported format version " .. tostring(val.format))
		return nil, "unsupported format version " .. tostring(val.format)
	end
	return val, nil
end

function store.read_json(path: string, max_bytes: number?, custom_ops: FsOps?): (any?, string?)
	local ops = resolve_ops(custom_ops)
	local ok_ex, exists = pcall(ops.exists, path)
	if not ok_ex or not exists then
		return nil, nil
	end
	local ok_r, raw = pcall(ops.read, path, max_bytes or const.MAX_JSON_BYTES)
	if not ok_r or type(raw) ~= "string" then
		return nil, "failed to read " .. path .. ": " .. tostring(raw)
	end
	return store.decode_json_raw(path, raw, custom_ops)
end

function store.write_json(path: string, data: { [string]: any }, custom_ops: FsOps?): (boolean, string?, string?)
	local ops = resolve_ops(custom_ops)
	data.format = store.FORMAT
	local ok_enc, encoded = pcall(ops.json_encode, data, true)
	if not ok_enc or type(encoded) ~= "string" then
		return false, "failed to encode JSON for " .. path, nil
	end
	if encoded:sub(-1) ~= "\n" then
		encoded = encoded .. "\n"
	end
	local parent = paths.parent_dir(path)
	if parent and parent ~= "" and parent ~= "." then
		pcall(ops.mkdir, parent)
	end
	local ok_w, err_w = pcall(ops.write, path, encoded)
	if not ok_w then
		return false, tostring(err_w), nil
	end
	return true, nil, encoded
end

-- 校验目标路径父目录已存在后再写入（不自动 `mkdir` 跨级创建目录，满足 FM-4）。
function store.write_text_existing_parent(path: string, content: string, custom_ops: FsOps?): (boolean, string?)
	local ops = resolve_ops(custom_ops)
	local parent = paths.parent_dir(path)
	if parent and parent ~= "" and parent ~= "." and parent ~= "/" then
		local ok_ex, exists = pcall(ops.exists, parent)
		if not ok_ex or not exists then
			return false, "父目录不存在：" .. parent
		end
		if ops.list ~= nil then
			local ok_l, entries = pcall(ops.list, parent)
			if not ok_l or type(entries) ~= "table" then
				return false, "父路径不是有效目录：" .. parent
			end
		end
	end
	local ok, err = pcall(ops.write, path, content)
	if not ok then
		return false, tostring(err)
	end
	return true, nil
end

-- 将外部 Markdown 笔记写入磁盘（严禁自动创建跨级不存在父目录，且严禁插件侧整缓冲 `cx.docs:write`/`save` 覆盖，
-- 已打开的 Tern `file` 块由宿主原生文件监听器安全处理重载）。
function store.write_markdown(path: string, content: string, _cx: WindowCx?, custom_ops: FsOps?): (boolean, string?)
	return store.write_text_existing_parent(path, content, custom_ops)
end

-- 为 Domain `id_allocator.IdAllocatorStoragePort` 提供基于磁盘 `<data>/next-id` 的具体实现。
function store.create_id_allocator_storage(): id_allocator.IdAllocatorStoragePort
	return {
		read_global_next_id = function(data_root: string?, custom_ops: any?): number
			local npath = paths.global_next_id_path(data_root)
			local raw, _ = store.read_text(npath, 64, custom_ops :: FsOps?)
			return id_allocator.parse_next_id(raw)
		end,
		write_global_next_id = function(
			next_num: number,
			data_root: string?,
			custom_ops: any?
		): (boolean, string?)
			local npath = paths.global_next_id_path(data_root)
			return store.write_text(npath, id_allocator.format_next_id(next_num), custom_ops :: FsOps?)
		end,
		resolve_data_root = function(data_root: string?): string
			return if data_root and data_root ~= "" then paths.normalize(data_root) else paths.data_dir()
		end,
	}
end

return store
