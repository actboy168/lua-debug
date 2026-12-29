for i = 1, 2 do
    if i == 2 then
        break
    end
    print(i)
end

-- Lua 5.5 cannot compile assignments to a for-loop variable.
local compile = loadstring or load
local body = _VERSION == "Lua 5.5" and "assert(i == 1)" or "i = i + 1"
local code = "for i = 1, 1 do\n\n" .. body .. "\nend"
assert(compile(code, "@test/cli/dynamic.lua"))()
-- The first line of the function contains an executable statement.
local function twice(n) n = n * 2
    return n
end
assert(twice(21) == 42)
local increment = dofile("test/cli/module.lua")
local n = 40
collectgarbage("collect")
n = increment(n)
assert(increment(n) == 42)
