-- Run after building, e.g. luamake lua test/cli.lua lua54 lua55
local sp = require 'bee.subprocess'
local fs = require 'bee.filesystem'
local json = dofile "3rd/json.lua/json.lua"
local exe = require("bee.platform").os == "windows" and "lua-debug.exe" or "lua-debug"
local cli = fs.absolute(fs.path("publish/bin") / exe)
local target = "test/cli/target.lua"

local function spawn(...)
    return assert(sp.spawn {
        stdin = true,
        stdout = true,
        hideWindow = true,
        cli, "cli", ...,
    })
end

local function check(p, code)
    local result = assert(p:wait())
    assert(result == code, ("exit code %s, expected %d"):format(result, code))
end

local function batch(code, ...)
    local p <close> = spawn(...)
    p.stdin:close()
    local responses, output = {}, { stdout = "", stderr = "" }
    for line in p.stdout:lines() do
        local msg = json.decode(line)
        if msg.event == "output" then
            if msg.encoding == "base64" then
                output.binary = msg.output
            else
                output[msg.category] = output[msg.category] .. msg.output
            end
        else
            responses[#responses + 1] = msg
        end
    end
    check(p, code)
    assert(#responses > 0)
    return responses, output
end

local function interactive(version)
    local p <close> = spawn("--lua", version, target, "input")
    local nextLine = p.stdout:lines()
    local function command(line, success)
        if line then
            p.stdin:write(line .. "\n")
            p.stdin:flush()
        end
        local raw = assert(nextLine(), "Missing reply to " .. tostring(line))
        assert(utf8.len(raw))
        local msg = json.decode(raw)
        assert(msg.command == (line and line:match "^%S+" or "launch"), raw)
        assert(msg.success == (success ~= false), raw)
        return msg
    end
    assert(command().reason == "entry")
    -- Hooks are already enabled for another file when we add the local breakpoint.
    command("break test/cli/module.lua:3")
    command("break 6")
    command("break " .. target .. ":3 if y == 2")
    assert(command("continue").frame.line == 6)
    assert(command("step").frame.line == 2)
    assert(command("next").frame.line == 3)
    assert(command("stack").stackFrames[2].line == 6)
    assert(command("frame 2").frame.line == 6)
    assert(tonumber(command("eval n").result) == 40)
    command("frame 1")
    assert(tonumber(command("eval x + y").result) == 42)
    assert(command("eval string.char(255, 0)").type == "string")
    local vars = command("locals").variables
    local ref
    for _, v in ipairs(vars) do
        if v.name == "t" then
            ref = v.variablesReference
        end
    end
    assert(ref and ref > 0)
    assert(#command("variables " .. ref).variables == 3)
    for _ = 1, 2 do
        local page = command("variables " .. ref .. " 2 1").variables
        assert(#page == 1 and tonumber(page[1].value) == 2)
    end
    command("eval !!!", false)
    command("unknown", false)
    command("clear 3")
    assert(command("out").frame.line == 7)
    command("variables " .. ref, false)
    command("quit")
    check(p, 0)
end

local function activeLines(version)
    local path = "test/cli/lines.lua"
    local args = {
        "--lua", version, "--break", "test/cli/dynamic.lua:2",
        "--break", "3", "--break", "13", "--break", "19",
        -- All three resolve to line 9. The last condition must not mask the others.
        "--break", "9", "--break", "8", "--break", "7 if false",
    }
    -- Lua 5.2-5.4 fold the break into the test, so line 3 moves to line 5.
    local folded = version == "lua52" or version == "lua53" or version == "lua54"
    local expected = { folded and 5 or 3, 9, 3, 14, 19 }
    for _ = 1, #expected do
        table.insert(args, "-c")
        table.insert(args, "continue")
    end
    table.insert(args, path)
    local replies = batch(0, table.unpack(args))
    for i, line in ipairs(expected) do
        assert(replies[i].reason == "breakpoint" and replies[i].frame.line == line)
        if line == 9 then
            local ids = replies[i].hitBreakpointIds
            assert(#ids == 2 and ids[1] ~= ids[2])
        end
    end
    assert(replies[#expected + 1].event == "exited")
    if version == "luajit" then
        -- No source breakpoint hook is active while stepping over dofile.
        local step = batch(0, "--lua", version, "--break", "18",
            "-c", "clear 18", "-c", "next", "-c", "continue", path)
        assert(step[3].reason == "step" and step[3].frame.line == 19)
    end
end

local function test(version)
    local r, output = batch(0, "--lua", version, "--break", "3 if x == 40",
        "-c", "eval x + y", "-c", "continue", target, "args", "-e", "two words", "")
    assert(r[1].reason == "breakpoint" and r[1].frame.line == 3)
    assert(tonumber(r[2].result) == 42)
    assert(r[3].event == "exited" and r[3].exitCode == 0)
    assert(output.stdout:find("args\t42", 1, true) and output.stderr:find("done", 1, true))

    local failure, logs = batch(1, "--lua", version, "--run", "-c", "exception", "-c", "continue", target, "error")
    if version == "luajit" and failure[1].event == "exited" then
        -- Some LuaJIT errors go directly to stderr without an exception hook.
        assert(logs.stderr:find("test failure", 1, true))
    else
        assert(failure[1].reason == "exception")
        assert(failure[2].exceptionId:find("test failure", 1, true))
    end
    assert(failure[#failure].event == "exited" and failure[#failure].exitCode == 1)
    interactive(version)
    activeLines(version)
    if version ~= "lua51" and version ~= "luajit" then
        local co = batch(0, "--lua", version, "--break", "23",
            "-c", "frame 3", "-c", "eval n", "-c", "frame 1", "-c", "eval n", "-c", "continue", target, "coroutine")
        assert(tonumber(co[3].result) == 40 and tonumber(co[5].result) == 9)
    end
    print(version, "CLI passed")
end

if #arg == 0 then
    arg[1] = "lua54"
end
for _, version in ipairs(arg) do
    test(version)
end

do
    local run = "assert(loadfile('test/breakpoint.lua'))(table.unpack(arg, 3)); os.exit(0, true)"
    local p <close> = assert(sp.spawn { cli, "-e", run, arg, hideWindow = true })
    check(p, 0)
end

local bad = batch(2, "--unknown", target)
assert(not bad[1].success)
local invalid = batch(1, "--lua", arg[1], "-c", "eval !!!", target)
assert(not invalid[2].success)
local exit = batch(7, "--lua", arg[1], "--run", target, "exit")
assert(exit[1].exitCode == 7)
local timeout = batch(124, "--lua", arg[1], "--timeout", "1000", "--run", target, "timeout")
assert(not timeout[1].success)
local _, bytes = batch(0, "--lua", arg[1], "--run", target, "binary")
assert(bytes.binary)
print("CLI error handling passed")
