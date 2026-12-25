-- 在 Lune 中安装 `tern` 宿主 shim 后运行单个 tern-board 单测文件。
-- 用法：lune run tests/run_one.luau <不含扩展名的测试文件名>

local process = require("@lune/process")
local shim = require("./tern_shim")

tern = shim

-- 测试组合根：复用生产端口装配入口，确保单测与运行时使用同一套 Gateway 契约（单测可随时替换为纯内存 Fake）。
local bootstrap = require("../lib/bootstrap")
bootstrap.install_runtime_ports()

local target = process.args[1]
if not target or target == "" then
	print("用法：lune run tests/run_one.luau <测试文件名>")
	process.exit(2)
end

local ok, result = pcall(require, "./" .. target)
if not ok then
	print("FAIL " .. target .. ": " .. tostring(result))
	process.exit(1)
end

if not (type(result) == "number" and result > 0) then
	print("FAIL " .. target .. ": expected positive case count, got " .. type(result) .. "(" .. tostring(result) .. ")")
	process.exit(1)
end

print("PASS " .. target .. " (" .. tostring(result) .. " cases)")
