--!strict
-- Layer 3 (COLA infra/platform): SystemGateway 平台工厂，按宿主 OS 选择 POSIX 或 Windows 实现。

local system_gateway = require("../../domain/system_gateway")
local system_posix = require("./system_posix")
local system_windows = require("./system_windows")

export type SystemGateway = system_gateway.SystemGateway

export type CreateOptions = {
	os_name: string?,
	getenv: ((string) -> string?)?,
}

local system = {}

function system.create(opts: CreateOptions?): SystemGateway
	local os_name = if opts and type(opts.os_name) == "string" and opts.os_name ~= "" then opts.os_name else "macos"
	local getenv_fn = if opts then opts.getenv else nil
	if os_name == "windows" then
		return system_windows.new({ getenv = getenv_fn })
	end
	return system_posix.new({ os_name = os_name, getenv = getenv_fn })
end

function system.from_host(): SystemGateway
	local t: any = tern
	local os_name = if t and t.runtime and type(t.runtime.os) == "string" then t.runtime.os else "macos"
	local getenv_fn: ((string) -> string?)? = if t and t.getenv
		then function(name: string): string?
			return t.getenv(name)
		end
		else nil
	return system.create({
		os_name = os_name,
		getenv = getenv_fn,
	})
end

return system
