-- 在独立的 Lune 进程中自动发现并运行全部 tern-board Luau 单测。
-- 用法：lune run tests/run_all.luau

local fs = require("@lune/fs")
local process = require("@lune/process")

local tests: { string } = {}
for _, entry in ipairs(fs.readDir("tests")) do
	if #entry > 10 and entry:sub(-10) == "_test.luau" then
		table.insert(tests, entry:sub(1, -6))
	end
end
table.sort(tests)
assert(#tests > 0, "未在 tests/ 目录发现任何 *_test.luau 测试文件")

local failed = 0
for _, name in ipairs(tests) do
	local result = process.exec("lune", { "run", "tests/run_one.luau", name }, { cwd = process.cwd })
	if result.stdout ~= "" then
		print(result.stdout)
	end
	if not result.ok then
		failed += 1
		if result.stderr ~= "" then
			print(result.stderr)
		end
	end
end

if failed > 0 then
	print(tostring(failed) .. " 个测试文件失败")
	process.exit(1)
end

print("全部 " .. tostring(#tests) .. " 个测试文件通过")
