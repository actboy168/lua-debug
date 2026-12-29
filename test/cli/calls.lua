local n = 0
local function a()
    n = n + 1
    return 20
end
local function b()
    return 22
end
local function add(x, y)
    return x + y
end
local function nested()
    return add(a(), b())
end
local x = add(a(), b())
local y = a() + a()
local z = x == 0 and b()
local w = math.abs(-1) + b()
local result = nested()
assert(x == 42 and y == 40 and not z and w == 23 and result == 42)
