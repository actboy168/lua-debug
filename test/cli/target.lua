local function add(x, y)
    local t = { x, y, name = "sum" }
    return t[1] + t[2]
end
local n = 40
local result = add(n, 2)
print(arg[1], result)
io.stderr:write("done\n")
if arg[1] == "error" then
    error("test failure")
elseif arg[1] == "timeout" then
    while true do end
elseif arg[1] == "args" then
    assert(arg[2] == "-e" and arg[3] == "two words" and arg[4] == "")
    assert(io.read() == nil)
elseif arg[1] == "binary" then
    io.write("\255\0")
elseif arg[1] == "exit" then
    os.exit(7)
elseif arg[1] == "coroutine" then
    local co = coroutine.create(function()
        local n = 9
        coroutine.yield(n)
    end)
    local ok, value = coroutine.resume(co)
    assert(ok and value == 9)
elseif arg[1] == "output" then
    local size = tonumber(arg[2])
    io.write(("o"):rep(size))
    io.stderr:write(("e"):rep(size))
end
if jit and jit.os == "Windows" then
    local ffi = require "ffi"
    ffi.cdef "void * __stdcall GetConsoleWindow(void);"
    assert(ffi.C.GetConsoleWindow() == nil, "CLI target acquired a console")
end
