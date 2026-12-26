-- 供 Lune 运行插件 Luau 单测的最小 `tern` 宿主 shim。
-- 真实插件运行在 Tern 内；单测只需要 fs、json、ui、timer、process 与少量 no-op chrome/log 钩子。

local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")

local shim = {}

local function metadata(path: string): any
	local ok, meta = pcall(fs.metadata, path)
	if ok and type(meta) == "table" then
		return meta
	end
	return nil
end

local function exists(path: string): boolean
	local meta = metadata(path)
	return meta ~= nil and meta.exists == true
end

shim.fs = {}

function shim.fs.exists(path: string): boolean
	return exists(path)
end

function shim.fs.list(path: string): { string }
	return fs.readDir(path)
end

function shim.fs.mkdir(path: string)
	if not exists(path) then
		fs.writeDir(path)
	end
end

function shim.fs.read(path: string, _max_bytes: number?): string
	return fs.readFile(path)
end

function shim.fs.write(path: string, contents: string)
	fs.writeFile(path, contents)
end

function shim.fs.remove(path: string)
	local meta = metadata(path)
	if not meta or meta.exists ~= true then
		return
	end
	if meta.kind == "dir" then
		fs.removeDir(path)
	else
		fs.removeFile(path)
	end
end

shim.json = {
	encode = function(value: any): string
		return serde.encode("json", value)
	end,
	decode = function(text: string): any
		return serde.decode("json", text)
	end,
	array = function(value: any): any
		return value
	end,
	-- Tern 有 JSON null；Lune serde 没有对应哨兵。空表会序列化为 `{}`，
	-- 单测只关心“不是字符串”，因此可接受。
	null = {},
}

local function node(props: any?, children: any?): any
	return { p = props or {}, c = children or {} }
end

local ui = {}
function ui.card(_title: any, children: any?, opts: any?): any
	return node(opts, children)
end
function ui.row(children: any?, opts: any?): any
	return node(opts, children)
end
function ui.col(children: any?, opts: any?): any
	return node(opts, children)
end
function ui.text(child: any): any
	return node({}, { child })
end
function ui.span(text: any, tone: any?): any
	return { t = text, tone = tone }
end
function ui.button(label: any, opts: any?): any
	return { p = opts or {}, label = label }
end
function ui.node(kind: string, props: any?, children: any?): any
	return { k = kind, p = props or {}, c = children or {} }
end
setmetatable(ui, {
	__index = function(_self: any, _name: string): any
		return function(...: any): any
			return node({}, { ... })
		end
	end,
})
shim.ui = ui

function shim.now(): number
	return math.floor(os.clock() * 1000)
end

function shim.timer(_ms: number, _fn: (any?) -> ())
	-- 单测自行推进时间，无需真正调度定时器。
end

function shim.getenv(name: string): string?
	return process.env[name]
end

local kv: { [string]: any } = {}
shim.kv = {
	get = function(key: string): any
		return kv[key]
	end,
	set = function(key: string, value: any)
		kv[key] = value
	end,
}

shim.plugin = { data = "/tmp/tern-mdboard-lune-data" }
pcall(fs.writeDir, shim.plugin.data)

shim.runtime = { os = process.os }
shim.log = {
	warn = function(_message: string) end,
	info = function(_message: string) end,
	error = function(_message: string) end,
	debug = function(_message: string) end,
}
shim.chrome = {
	refresh = function() end,
	status = function(_fn: any) end,
	widget = function(_id: string, _spec: any) end,
}
shim.command = function(_def: any) end
shim.on = function(_event: string, _fn: any) end

shim.process = {}

function shim.process.run(argv: { string }, opts: any?, cb: ((res: any, cx: any?) -> ())?)
	opts = opts or {}
	local exec_opts = {
		cwd = opts.cwd,
		env = opts.env,
	}
	local ok, res = pcall(function()
		return process.exec(argv[1], { table.unpack(argv, 2) }, exec_opts)
	end)
	local result
	if ok and type(res) == "table" then
		result = {
			status = res.code,
			stdout = res.stdout or "",
			stderr = res.stderr or "",
			timed_out = false,
		}
	else
		result = {
			status = 1,
			stdout = "",
			stderr = tostring(res),
			timed_out = false,
		}
	end
	if cb then
		cb(result, nil)
	end
end

return shim
