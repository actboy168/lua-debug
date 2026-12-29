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
    assert(not command("break test/cli/module.lua:3").breakpoints[1].verified)
    assert(command("break 6").breakpoints[1].verified)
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

local function kept(version)
    local r = batch(0, "--lua", version, "--keep", "--idle-timeout", "15000",
        "--break", "test/cli/module.lua:2", "-c", "eval n", "test/cli/lines.lua")
    local id = assert(r[1].sessionId)
    assert(r[1].stopId == 1 and r[1].frame.line == 3 and r[1].code:find("return n + 1", 1, true))
    assert(r[2].sessionId == id and tonumber(r[2].result) == 40)

    -- Each batch below starts a separate CLI process.
    local status = batch(0, "--session", id)
    assert(status[1].command == "status" and status[1].stopId == 1)
    local info = batch(0, "--session", id, "-c", "breakpoints", "-c", "locations 2 3",
        "-c", "source 1", "-c", "stack 1", "-c", "locals --names")
    local bp = info[1].breakpoints[1]
    assert(bp.id == r[1].hitBreakpointIds[1] and bp.verified and bp.requestedLine == 2 and bp.line == 3)
    assert(#info[2].breakpoints == 1 and info[2].breakpoints[1].line == 3)
    assert(info[3].line == 3 and #info[3].lines == 3 and info[3].lines[2].code == r[1].code)
    assert(#info[4].stackFrames == 1)
    local n = info[5].variables[1]
    assert(n.name == "n" and n.type and not n.value and not n.variablesReference)

    local failed = batch(1, "--session", id, "-c", "eval !!!", "-c", "quit")
    assert(not failed[1].success and failed[1].skippedCommands[1] == "quit")
    local second = batch(0, "--session", id, "-c", "run", "-c", "wait", "-c", "locals n")
    assert(second[1].event == "running" and not second[1].stopId)
    assert(second[2].stopId == 2 and second[2].frame.line == 3)
    assert(tonumber(second[3].variables[1].value) == 41)
    local done = batch(0, "--session", id, "-c", "clear test/cli/module.lua:2",
        "-c", "breakpoints", "-c", "continue")
    assert(#done[2].breakpoints == 0 and done[3].event == "exited")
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

local function inspect(version)
    local file = "test/cli/inspect.lua"
    local first = batch(0, "--lua", version, "--keep", "--idle-timeout", "15000",
        "--break", "11", "-c", "locals scores", "-c", "watch player.hp", file)
    local id = assert(first[1].sessionId)
    local scores = first[2].variables[1]
    assert(scores.namedVariables == 1253 and tonumber(first[3].result) == 100)
    local vars = "variables " .. scores.variablesReference
    local page = batch(0, "--session", id, "-c", vars, "-c", vars .. " named 0 5 x.y",
        "-c", vars .. " named 1250 10", "-c", vars .. " 1 2")
    assert(page[1].nextNamed == 100 and page[1].variables[1].name == "[metatable]")
    assert(#page[2].variables == 1 and page[2].variables[1].name == "x.y")
    assert(#page[3].variables == 3 and not page[3].nextNamed)
    assert(#page[4].variables == 2 and tonumber(page[4].variables[2].value) == 9)
    assert(not batch(1, "--session", id, "-c", "watch damage(player)")[1].success)
    local r = batch(0, "--session", id, "-c", "clear 11", "-c", "watch player.missing",
        "-c", "next", "-c", "unwatch player.hp", "-c", "continue")
    assert(r[2].type == "nil")
    for i, hp in ipairs { 100, 80 } do
        local e = r[i + 2]
        assert(e.event == "watch" and e.expression == "player.hp" and e.source.name == "inspect.lua")
        assert(e.line == 6 + i and tonumber(e.oldValue) == hp and tonumber(e.newValue) == (i == 1 and 80 or 75))
    end
    assert(r[5].reason == "step" and r[5].frame.line == 12)
    assert(r[6].command == "unwatch" and r[7].event == "exited")

    local changes = batch(0, "--lua", version, "--break", "15", "-c", "watch player.hp",
        "-c", "watch n", "-c", "watch flag", "-c", "continue", file)
    local expected = { "nil", "40", "nil", "false" }
    for i, value in ipairs(expected) do
        local e = changes[i + 4]
        assert(e.event == "watch" and e.line == i + 14)
        assert(e.newValue == value or (i == 2 and tonumber(e.newValue) == 40))
    end
    -- The final assignment has no subsequent line event.
    if version ~= "lua51" and version ~= "lua52" then
        assert(changes[9].line == 20 and changes[9].newValue == "true")
    end
    assert(changes[#changes].event == "exited")

    -- The last change spans several socket reads. It must arrive before exit.
    local long = batch(0, "--lua", version, "--break", "15", "-c", "watch player.hp", "-c", "continue", file, "long")
    assert(long[4].event == "watch" and long[4].newValue == '"' .. string.rep("x", 70000) .. '"')
    assert(long[5].event == "exited" and long[5].exitCode == 0)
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
    kept(version)
    activeLines(version)
    inspect(version)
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
local missed = batch(0, "--lua", arg[1], "--break", "3 if x == 0",
    "-c", "eval x + y", "-c", "locals", target, "demo")
assert(#missed == 1 and missed[1].event == "exited" and missed[1].exitCode == 0)
assert(missed[1].skippedCommands[1] == "eval x + y" and missed[1].skippedCommands[2] == "locals")
local log, output = batch(0, "--lua", arg[1], "-c", "logpoint 6 n={n}",
    "-c", "break 3", "-c", "continue", "-c", "locals x t", "-c", "continue", target, "demo")
assert(log[4].frame.line == 3 and output.stdout:find("n=40", 1, true))
assert(#log[5].variables == 2)
assert(not batch(2, "--session", "../bad")[1].success)
assert(not batch(2, "--session", "aaaaaaaaaaaaaaaa", target)[1].success)
assert(not batch(2, "--idle-timeout", "1000", target)[1].success)

local first = batch(0, "--lua", arg[1], "--keep", "--idle-timeout", "15000",
    "--break", "3", "-c", "eval t", target, "demo")
local id = first[1].sessionId
local ref = first[2].variablesReference
local frame = batch(0, "--session", id, "-c", "variables " .. ref, "-c", "frame 2")
assert(#frame[1].variables == 3 and frame[2].frame.line == 6)
local caller = batch(0, "--session", id, "-c", "status", "-c", "eval n")
assert(caller[1].frame.line == 6 and tonumber(caller[2].result) == 40)
assert(not batch(1, "--session", id, "-c", "variables " .. ref)[1].success)
assert(batch(0, "--session", id, "-c", "quit")[1].success)

local running = batch(0, "--lua", arg[1], "--keep", "--idle-timeout", "5000",
    "-c", "run", target, "timeout")
id = running[1].sessionId
local busy = batch(1, "--session", id, "-c", "status", "-c", "locals")
assert(busy[1].event == "running" and not busy[2].success)
do
    -- Cancelling a shell invocation must not let its wait time out and
    -- close the session, or execute the remaining quit command.
    local waiter <close> = spawn("--session", id, "--timeout", "2000", "-c", "status", "-c", "wait", "-c", "quit")
    local read = waiter.stdout:lines()
    local reply
    repeat
        reply = json.decode(assert(read()))
    until reply.command
    assert(reply.command == "status" and reply.event == "running")
    -- A client cancelled in the accept queue must not leave a pending quit.
    local queued <close> = spawn("--session", id, "-c", "quit")
    require("bee.thread").sleep(50)
    assert(queued:kill(9))
    queued:wait()
    assert(waiter:kill(9))
    waiter:wait()
end
local paused = batch(0, "--session", id, "-c", "pause", "-c", "quit")
assert(paused[1].success and not paused[1].event and paused[2].success)

local background, early = batch(0, "--lua", arg[1], "--keep", "--idle-timeout", "5000",
    "-c", "run", target, "exit")
local finished, logs = batch(7, "--session", background[1].sessionId, "-c", "wait")
assert(finished[1].event == "exited" and finished[1].exitCode == 7)
assert((early.stdout .. logs.stdout):find("exit\t42", 1, true))

local expiring = batch(0, "--lua", arg[1], "--keep", "--idle-timeout", "100", target, "demo")
id = expiring[1].sessionId
local dir = fs.temp_directory_path() / ("luacli_" .. id)
for _ = 1, 100 do
    if not fs.exists(dir) then break end
    require("bee.thread").sleep(20)
end
assert(not fs.exists(dir))
assert(not batch(1, "--session", id)[1].success)
print("CLI error handling passed")
