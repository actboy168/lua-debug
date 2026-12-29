-- Check requests and events that the CLI does not expose directly.
local newSession = require 'frontend.cli.session'
local fs = require 'bee.filesystem'
local time = require 'bee.time'

local function receive(s)
    while time.monotonic() < s.deadline do
        local msg = s.socket.recvmsg()
        if msg then
            return msg
        end
        s.socket.update(10)
    end
    error("Timed out waiting for a DAP message")
end

local function checkMemory(s, enabled)
    local scopes = s:request("scopes", { frameId = s.frame.id }).scopes
    assert(scopes[1].name == "Local")
    local ref = scopes[1].variablesReference
    local memory
    for _, var in ipairs(s:request("variables", { variablesReference = ref }).variables) do
        if var.name == "code" then
            memory = var.memoryReference
        end
    end
    -- Fetching the top frame again must preserve both kinds of reference.
    s:request("stackTrace", { threadId = s.threadId, startFrame = 0, levels = 1 })
    s:request("readMemory", { memoryReference = assert(memory), offset = 1, count = 3 })
    s:send("setVariable", { variablesReference = ref, name = "code", value = "'updated'" })
    local seen = false
    while true do
        local msg = receive(s)
        if msg.event == "memory" then
            local body = msg.body
            assert(not seen and body.memoryReference == memory and body.offset == 1 and body.count == 3)
            seen = true
        elseif msg.request_seq == s.seq then
            assert(msg.success and seen == enabled)
            return
        end
    end
end

local cwd = fs.current_path():string()

local function launch(s, version, file, start, memoryEvents, args)
    local program = cwd .. "/test/cli/" .. file
    s.deadline = time.monotonic() + 10000
    local request = s.request
    function s:request(command, args)
        if command ~= "initialize" then
            return request(self, command, args)
        end
        args.clientID = "vscode"
        args.supportsVariablePaging = true
        args.supportsMemoryReferences = true
        args.supportsMemoryEvent = memoryEvents
        local caps = request(self, command, args)
        assert(caps.supportsBreakpointLocationsRequest and caps.supportsSteppingGranularity and caps.supportsStepInTargetsRequest)
        assert(caps.supportsDataBreakpoints and caps.supportsDataBreakpointBytes)
        return caps
    end
    s:start {
        request = "launch", type = "lua", console = "internalConsole",
        program = program, cwd = cwd, workspaceFolder = cwd,
        luaVersion = version, sourceCoding = "utf8",
        stopOnEntry = false, outputCapture = {}, arg = args or {},
    }
    s:request("setBreakpoints", {
        source = { path = program },
        breakpoints = { { line = start } },
    })
    s:request("configurationDone", {})
    assert(s:waitForStop().frame.line == start)
    s:request("setBreakpoints", { source = { path = program }, breakpoints = {} })
end

local function checkFields(s, version)
    launch(s, version, "inspect.lua", 11)
    local function evaluate(expr)
        return s:request("evaluate", { frameId = s.frame.id, context = "watch", expression = expr })
    end
    local t = evaluate("scores")
    local ref = t.variablesReference
    s:request("stackTrace", { threadId = s.threadId, startFrame = 0, levels = 1 })
    local function page(start, count)
        return s:request("variables", {
            variablesReference = ref, filter = "named", start = start, count = count,
        }).variables
    end
    local group = page()[1]
    assert(group.name == "[fields]" and group.indexedVariables == t.namedVariables)
    local last = s:request("variables", {
        variablesReference = group.variablesReference, filter = "indexed", start = 1250, count = 100,
    }).variables
    assert(#last == 3 and last[1].name == page(1250, 1)[1].name)
    local seen, key = {}, nil
    for start = 0, t.namedVariables - 1, 173 do
        local vars = page(start, 173)
        assert(#vars == math.min(173, t.namedVariables - start))
        for _, v in ipairs(vars) do
            assert(not seen[v.name])
            seen[v.name] = true
            if not key and v.name:match("^role_") then key = v.name end
        end
    end
    assert(seen["[metatable]"] and seen["x.y"] and seen.xay)
    for i = 2, 2500, 2 do assert(seen["role_" .. i]) end
    assert(#page(t.namedVariables, 10) == 0)
    -- A setter from the first page must still refer to the same table slot.
    s:request("setVariable", { variablesReference = ref, name = key, value = "9000" })
    assert(tonumber(evaluate("scores." .. key).result) == 9000)

    -- Bypass waitForStop's one-frame request on the next stop.
    s:request("next", { threadId = s.threadId })
    while not s.pendingStop do s:poll() end
    local stack = s:request("stackTrace", { threadId = s.threadId, levels = 100 })
    assert(stack.stackFrames[1].line == 12)
    local ok, err = pcall(page)
    assert(not ok and err == "Error variablesReference", err)
end

local function checkCoroutine(s, version)
    if version == "lua51" or version == "luajit" then return end
    launch(s, version, "target.lua", 23, false, { "coroutine" })
    local function stack(start, levels)
        return s:request("stackTrace", {
            threadId = s.threadId, startFrame = start, levels = levels,
        }).stackFrames
    end
    local caller = stack(2, 1)[1]
    local frames = stack(0, 100)
    assert(frames[1].line == 23 and frames[3].line == 25)
    assert(caller.id == frames[3].id)
    local scopes = s:request("scopes", { frameId = caller.id }).scopes
    for i, frame in ipairs(frames) do
        assert(stack(i - 1, 1)[1].id == frame.id)
    end
    assert(stack(0, 100)[1].id == frames[1].id)
    -- Querying the stack must not switch the caller's locals back to the coroutine.
    assert(scopes[2].name == "Local")
    local locals = s:request("variables", { variablesReference = scopes[2].variablesReference }).variables
    for _, v in ipairs(locals) do
        if v.name == "n" then return assert(tonumber(v.value) == 40) end
    end
    error("Missing caller local n")
end

local function checkData(s, version)
    launch(s, version, "data.lua", 10)
    local function info(args)
        return s:request("dataBreakpointInfo", args)
    end
    local function set(list)
        return s:request("setDataBreakpoints", { breakpoints = list }).breakpoints
    end
    local function resume()
        s:request("continue", { threadId = s.threadId })
        return s:waitForStop()
    end
    local ref = s:request("scopes", { frameId = s.frame.id }).scopes[1].variablesReference
    local vars = {}
    for _, v in ipairs(s:request("variables", { variablesReference = ref }).variables) do
        vars[v.name] = v
    end
    local x = info { variablesReference = ref, name = "x" }
    local null = require("common.json").null
    if version == "lua51" or version == "lua52" or version == "luajit" then
        assert(x.dataId == null)
        assert(info { frameId = s.frame.id, name = "buf", bytes = 1 }.dataId == null)
        assert(not set { { dataId = "invalid" } }[1].verified)
        return
    end
    assert(type(x.dataId) == "string" and x.accessTypes[1] == "write" and not x.canPersist)
    local p = vars.p.variablesReference
    s:request("variables", { variablesReference = p })
    local hp = info { variablesReference = p, name = "hp" }
    local buf = info { frameId = s.frame.id, name = "buf", bytes = 1 }
    assert(type(buf.dataId) == "string")
    local memory = s:request("readMemory", { memoryReference = vars.buf.memoryReference, offset = 1, count = 3 })
    local addr = ("0x%x"):format(tonumber(memory.address))
    local bytes = info { name = addr, asAddress = true, bytes = 2 }
    assert(info { name = addr, asAddress = true, bytes = 6 }.dataId == null)
    assert(info { name = addr, asAddress = true, bytes = 0 }.dataId == null)
    assert(info { name = "0", asAddress = true }.dataId == null)
    assert(info { name = "x", frameId = s.frame.id, bytes = 1 }.dataId == null)
    local bps = set {
        { dataId = x.dataId, accessType = "write" },
        { dataId = x.dataId, hitCondition = "== 2" },
        { dataId = "invalid" },
        { dataId = bytes.dataId },
        { dataId = hp.dataId, condition = "v.hp == 7" },
        { dataId = x.dataId, accessType = "read" },
        { dataId = x.dataId, condition = "x +" },
    }
    assert(#bps == 7 and bps[1].verified and bps[2].verified and not bps[3].verified)
    assert(bps[4].verified and bps[5].verified and not bps[6].verified)
    assert(not bps[7].verified and bps[7].message:find("Condition Error", 1, true))
    -- Both changes on line 10 must be visible, even though x ends up unchanged.
    local first = resume()
    assert(first.reason == "data breakpoint" and first.frame.line == 10)
    assert(#first.hitBreakpointIds == 1 and first.hitBreakpointIds[1] == bps[1].id)
    local second = resume().hitBreakpointIds
    assert(#second == 2 and second[1] == bps[1].id and second[2] == bps[2].id)
    assert(info { name = addr, asAddress = true }.dataId == null)
    -- Only the second string assignment changes bytes in the watched range.
    s:request("next", { threadId = s.threadId, granularity = "instruction" })
    assert(s:waitForStop().frame.line == 12)
    s:request("next", { threadId = s.threadId })
    local changed = s:waitForStop()
    assert(changed.reason == "data breakpoint" and changed.frame.line == 13 and changed.hitBreakpointIds[1] == bps[4].id)
    -- The callee writes through an alias and shadows the caller's p.
    local field = resume()
    assert(field.frame.line == 7 and field.hitBreakpointIds[1] == bps[5].id)
    local upvalue
    for _, scope in ipairs(s:request("scopes", { frameId = s.frame.id }).scopes) do
        if scope.name == "Upvalue" then
            for _, v in ipairs(s:request("variables", { variablesReference = scope.variablesReference }).variables) do
                if v.name == "p" then upvalue = v.variablesReference end
            end
        end
    end
    local captured = info { variablesReference = assert(upvalue), name = "hp" }
    local replaced = set { { dataId = buf.dataId }, { dataId = x.dataId }, { dataId = captured.dataId } }
    assert(not replaced[1].verified and replaced[2].verified and replaced[3].verified)
    assert(resume().hitBreakpointIds[1] == replaced[3].id)
    s:request("setBreakpoints", { source = s.frame.source, breakpoints = { { line = 18 } } })
    local last = resume()
    assert(last.frame.line == 15 and last.hitBreakpointIds[1] == replaced[2].id)
    s:request("next", { threadId = s.threadId })
    local step = s:waitForStop()
    assert(step.reason == "step" and step.frame.line == 16)
    assert(#set {} == 0)
    assert(resume().reason == "breakpoint" and s.frame.line == 18)

    -- Closing a file changes the userdata in place. Its size depends on the VM.
    local file = s:request("evaluate", { frameId = s.frame.id, expression = "file", context = "watch" })
    local mem = s:request("readMemory", { memoryReference = file.memoryReference, count = 64 })
    local range = info { name = mem.address, asAddress = true, bytes = 64 - mem.unreadableBytes }
    local closing = set { { dataId = range.dataId } }[1]
    assert(closing.verified and resume().hitBreakpointIds[1] == closing.id)

    -- A new tmp reuses the old slot. Only the C __add metamethod's write
    -- to p[1] and the subsequent assignment should stop execution.
    set {}
    s:request("setBreakpoints", { source = s.frame.source, breakpoints = { { line = 21 } } })
    assert(resume().frame.line == 21)
    local tmp = info { frameId = s.frame.id, name = "tmp" }
    local item = info { frameId = s.frame.id, name = "p[1]" }
    local pair = set { { dataId = tmp.dataId }, { dataId = item.dataId } }
    assert(pair[1].verified and pair[2].verified)
    for _, line in ipairs { 26, 28 } do
        local stop = resume()
        assert(stop.frame.line == line and #stop.hitBreakpointIds == 1 and stop.hitBreakpointIds[1] == pair[2].id)
    end

    -- Both loop variables temporarily disappear while the iterator advances.
    s:request("setBreakpoints", { source = s.frame.source, breakpoints = { { line = 30 } } })
    assert(resume().frame.line == 30)
    s:request("setBreakpoints", { source = s.frame.source, breakpoints = {} })
    local loops = set {
        { dataId = info { frameId = s.frame.id, name = "i" }.dataId },
        { dataId = info { frameId = s.frame.id, name = "value" }.dataId },
    }
    assert(loops[1].verified and loops[2].verified)
    assert(resume().hitBreakpointIds[1] == loops[2].id)
    assert(resume().hitBreakpointIds[1] == loops[1].id)
end

local function checkStepTargets(s, version)
    launch(s, version, "calls.lua", 15)
    local function targets(frame)
        return s:request("stepInTargets", { frameId = (frame or s.frame).id }).targets
    end
    local function step(target, line)
        s:request(target and "stepIn" or "stepOut", { threadId = s.threadId, targetId = target and target.id })
        local stop = s:waitForStop()
        assert(stop.reason == "step" and stop.frame.line == line, ("expected %d, got %d"):format(line, stop.frame.line))
    end
    local calls = targets()
    if version == "lua51" or version == "lua52" or version == "luajit" then
        return assert(#calls == 0)
    end
    assert(#calls == 3 and calls[1].label == "a" and calls[2].label == "b" and calls[3].label == "add")
    assert(calls[2].line == 15 and targets()[2].id == calls[2].id)
    step(calls[2], 7)
    local frames = s:request("stackTrace", { threadId = s.threadId, levels = 2 }).stackFrames
    assert(#targets() == 0 and #targets(frames[2]) == 0)
    assert(not pcall(s.request, s, "stepIn", { threadId = s.threadId, targetId = calls[2].id }))
    step(nil, 16)

    local repeated = targets()
    assert(#repeated == 2 and repeated[1].id ~= repeated[2].id and repeated[1].label ~= repeated[2].label)
    step(repeated[2], 3)
    local n = s:request("evaluate", { frameId = s.frame.id, context = "watch", expression = "n" })
    assert(tonumber(n.result) == 2)
    step(nil, 17)
    step(targets()[1], 18) -- short circuit skips b
    step(targets()[1], 19) -- stepping into math.abs must not enter b
    step(targets()[1], 13)
    local tail = targets()
    assert(#tail == 3 and tail[3].label == "add")
    step(tail[3], 10)
end

local function checkStepBreakpoint(s, version)
    if version == "lua51" or version == "lua52" or version == "luajit" then return end
    launch(s, version, "calls.lua", 15)
    local function targets()
        return s:request("stepInTargets", { frameId = s.frame.id }).targets
    end
    local add = targets()[3]
    s:request("setBreakpoints", { source = s.frame.source, breakpoints = { { line = 3 } } })
    s:request("stepIn", { threadId = s.threadId, targetId = add.id })
    local stop = s:waitForStop()
    assert(stop.reason == "breakpoint" and stop.frame.line == 3)
    s:request("stepOut", { threadId = s.threadId, granularity = "instruction" })
    assert(s:waitForStop().frame.line == 15)
    local remaining = targets()
    assert(#remaining == 2 and remaining[1].label == "b" and remaining[2].label == "add")
    assert(remaining[2].id ~= add.id)
end

local function test(s, version, output, start)
    local memoryEvents = start == 21
    launch(s, version, "lines.lua", start, memoryEvents)
    -- With the setup breakpoint cleared before dofile, only stepping can
    -- discover the module. In both cases the target stops before increment.
    while s.frame.line ~= 21 do
        s:request("stepIn", { threadId = s.threadId })
        s:waitForStop()
    end
    checkMemory(s, memoryEvents)

    local module = { path = cwd .. "/test/cli/module.lua" }
    local locations = s:request("breakpointLocations", {
        source = module, line = 2, endLine = 3,
    }).breakpoints
    assert(#locations == 1 and locations[1].line == 3)
    -- Line 2 resolves to 3 when setting a breakpoint, but isn't executable.
    assert(#s:request("breakpointLocations", { source = module, line = 2 }).breakpoints == 0)

    local before = s.frame.instructionPointerReference
    s:request(start == 21 and "next" or "stepIn", { threadId = s.threadId, granularity = "instruction" })
    local step = s:waitForStop()
    assert(step.reason == "step" and step.frame.line == 21)
    assert(not before or step.frame.instructionPointerReference ~= before)

    local bps = s:request("setBreakpoints", {
        source = module,
        breakpoints = {
            { line = 3 },
            { line = 2, hitCondition = "== 2" },
            { line = 2, logMessage = "increment {n}" },
            { line = 2, condition = "n > 0", hitCondition = ">= missing.count" },
        },
    }).breakpoints
    local pending = {}
    for _, bp in ipairs(bps) do
        pending[bp.id] = true
    end
    while next(pending) do
        local msg = receive(s)
        if msg.event == "breakpoint" then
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
        if i == 1 then
            s:request("stepOut", { threadId = s.threadId, granularity = "instruction" })
            local caller = s:waitForStop()
            assert(caller.reason == "step" and caller.frame.line == 21)
        end
    end
end

for _, version in ipairs { ... } do
    for _, check in ipairs { checkFields, checkCoroutine, checkData, checkStepTargets, checkStepBreakpoint } do
        local s = newSession(function() end)
        local ok, err = xpcall(check, debug.traceback, s, version)
        s:close()
        assert(ok, err)
    end
    for _, start in ipairs { 21, 18 } do
        local output, errors = {}, {}
        local s = newSession(function(msg)
            if msg.output then
                output[#output + 1] = msg.output
            elseif msg.event == "breakpoint" then
                errors[#errors + 1] = msg.breakpoint
            end
        end)
        local ok, err = xpcall(test, debug.traceback, s, version, output, start)
        s:close()
        assert(ok, err)
        assert(#errors == 1 and errors[1].line == 3 and errors[1].message:find("HitCondition Error", 1, true))
    end
    print(version, "DAP breakpoints passed")
end
