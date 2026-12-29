local scores = setmetatable({ 7, 9, ["x.y"] = 42, xay = 43 }, {})
for i = 1, 2500 do scores["role_" .. i] = i end
for i = 1, 2500, 2 do scores["role_" .. i] = nil end
local player = setmetatable({ hp = 100 }, { __index = function() error("unexpected lookup") end })
local function damage(target)
    local player = { hp = 42 }
    target.hp = target.hp - 20
    target.hp = target.hp - 5
    return player.hp
end
local result = damage(player)
player.hp = player.hp - 80
assert(result == 42 and player.hp == -5)
local n, flag = 0 / 0, false
player = nil
player = { hp = arg[1] == "long" and string.rep("x", 70000) or 40 }
flag = nil
flag = false
assert(n ~= n)
flag = true
