-- The CLI hides successful breakpoint verification. Check the DAP events
-- directly, while the target is still paused outside the loaded module.
local newSession = require 'frontend.cli.session'
local fs = require 'bee.filesystem'
local time = require 'bee.time'

local function test(s, version, output, start)
    local cwd = fs.current_path():string()
    local program = cwd .. "/test/cli/lines.lua"
    s.deadline = time.monotonic() + 10000
    s:launch {
        request = "launch", type = "lua", console = "internalConsole",
        program = program, cwd = cwd, workspaceFolder = cwd,
        luaVersion = version, sourceCoding = "utf8",
        stopOnEntry = false, outputCapture = {}, arg = {},
    }
    s:request("setBreakpoints", {
        source = { path = program },
        breakpoints = { { line = start } },
    })
    s:request("configurationDone", {})
    assert(s:waitForStop().frame.line == start)
    s:request("setBreakpoints", { source = { path = program }, breakpoints = {} })
    -- With the setup breakpoint cleared before dofile, only stepping can
    -- discover the module. In both cases the target stops before increment.
    while s.frame.line ~= 21 do
        s:request("stepIn", { threadId = s.threadId })
        s:waitForStop()
    end

    local bps = s:request("setBreakpoints", {
        source = { path = cwd .. "/test/cli/module.lua" },
        breakpoints = {
            { line = 3 },
            { line = 2, hitCondition = "== 2" },
            { line = 2, logMessage = "increment {n}" },
        },
    }).breakpoints
    local pending = {}
    for _, bp in ipairs(bps) do
        pending[bp.id] = true
    end
    while next(pending) do
        assert(time.monotonic() < s.deadline, "Verification waited for the next call")
        local msg = s.socket.recvmsg()
        if not msg then
            s.socket.update(10)
        elseif msg.event == "breakpoint" then
            local bp = msg.body.breakpoint
            assert(bp.verified and bp.line == 3, bp.message)
            pending[bp.id] = nil
        end
    end
    for i = 1, 2 do
        s:request("continue", { threadId = s.threadId })
        local stop = s:waitForStop()
        local ids = stop.hitBreakpointIds
        assert(stop.frame.line == 3 and #ids == i and ids[1] == bps[1].id)
        assert(i == 1 or ids[2] == bps[2].id)
        assert(table.concat(output):find("increment " .. (39 + i), 1, true))
        if stop.frame.instructionPointerReference then
            local code = s:request("disassemble", {
                memoryReference = stop.frame.instructionPointerReference,
                instructionCount = 2,
            }).instructions
            assert(code[1].line == stop.frame.line)
        end
    end
end

for _, version in ipairs { ... } do
    for _, start in ipairs { 21, 18 } do
        local output = {}
        local s = newSession(function(msg)
            if msg.output then
                output[#output + 1] = msg.output
            end
        end)
        local ok, err = xpcall(test, debug.traceback, s, version, output, start)
        s:close()
        assert(ok, err)
    end
    print(version, "DAP breakpoints passed")
end
