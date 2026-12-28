-- See processArgs in session.lua. This chunk runs in the target Lua version.
arg[0] = table.remove(arg, 1)
local empty = table.remove(arg, 1)
for i in empty:gmatch("%d+") do
    arg[tonumber(i)] = ""
end
return assert(loadfile(arg[0]))((table.unpack or unpack)(arg))
