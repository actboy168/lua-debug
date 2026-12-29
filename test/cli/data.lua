local x = 0
local buf = "abcdef"
local p = setmetatable({ 5, 6, hp = 10 }, { __add = table.remove })
local function damage(v)
    local p = { hp = p.hp - 2 }
    v.hp = 7
    v.hp = 6
    return p.hp
end
x = 1; x = 0
buf = "Xbcdef"
buf = "XbCdef"
local v = damage(p)
x = 4
local result = v + x
x = 5
local file = assert(io.open("test/cli/data.lua", "rb"))
assert(file:close())
do
    local tmp = 1
    local y = tmp
    y = y + 1
end
local tmp = 2
local removed = p + 1
tmp = tmp + 1
p[1] = 5
for i = 1, 2 do
    for _, value in ipairs { 1, 2 } do
        tmp = tmp + i * value
    end
end
assert(result == 12 and p.hp == 6 and x == 5 and removed == 5 and tmp == 12)
