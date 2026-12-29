local mgr = require 'backend.master.mgr'
local response = require 'backend.master.response'
local event = require 'backend.master.event'
local ev = require 'backend.event'
local utility = require 'luadebug.utility'
local resolve_config = require 'backend.master.resolve_config'
local json = require 'common.json'

local request = {}

local firstWorker = true
local closeProcess = false
local pendingLocations = {}
local pendingData = {}
local stoppedThread
local memoryBases, memoryRanges, nextRange = {}, {}, 0
local state = 'none'
local config = {
    initialize = {},
    breakpoints = {},
    function_breakpoints = {},
    exception_breakpoints = {},
    instruction_breakpoints = {},
}

ev.on('close', function()
    state = "none"
    pendingLocations = {}
    pendingData = {}
    stoppedThread, memoryBases, memoryRanges = nil, {}, {}
    event.terminated()
end)

ev.on('stopped', function(w)
    stoppedThread = w
end)

local function checkThreadId(req, threadId)
    if type(threadId) ~= 'number' then
        response.error(req, "No threadId")
        return
    end
    if not mgr.hasThread(threadId) then
        response.error(req, "Not found thread ["..threadId.."]")
        return
    end
    return true
end

function request.initialize(req)
    firstWorker = true
    mgr.setClient(req.arguments)
    response.initialize(req)
    event.initialized()
    event.capabilities()
end

function request.attach(req)
    resolve_config(req.arguments)
    response.success(req)
    state = "initializing"
    mgr.setKeepSessionAlive(req.arguments.keepSessionAlive)
    config = {
        initialize = req.arguments,
        breakpoints = {},
        function_breakpoints = {},
        exception_breakpoints = {},
        instruction_breakpoints = {},
    }
end

function request.launch(req)
    request.attach(req)
    config.launch = true
end

local function tryStop(w)
    if firstWorker then
        if not not config.initialize.stopOnEntry then
            mgr.workerSend(w, {
                cmd = 'stop',
                reason = 'entry',
            })
            return
        end
    end
    if not not config.initialize.stopOnThreadEntry then
        mgr.workerSend(w, {
            cmd = 'stop',
            reason = 'entry',
        })
    end
end

local function initializeWorkerBreakpoints(w, source, breakpoints, seq)
    mgr.workerSend(w, {
        cmd = 'setBreakpoints',
        source = source,
        breakpoints = breakpoints,
        seq = seq,
    })
end

local function jsonvalue(v)
    if json.null == v then
        return
    end
    return v
end

local function initializeWorker(w)
    mgr.workerSend(w, {
        cmd = 'initializing',
        config = config.initialize,
    })
    for key, bp in pairs(config.breakpoints) do
        if type(key) == "string" or (key >> 32) == w then
            initializeWorkerBreakpoints(w, bp[1], bp[2])
        end
    end
    mgr.workerSend(w, {
        cmd = 'setFunctionBreakpoints',
        breakpoints = config.function_breakpoints,
    })
    mgr.workerSend(w, {
        cmd = 'setExceptionBreakpoints',
        arguments = config.exception_breakpoints,
    })
    mgr.workerSend(w, {
        cmd = 'setInstructionBreakpoints',
        breakpoints = config.instruction_breakpoints,
    })
    if firstWorker and config.launch then
        mgr.workerSend(w, {
            cmd = 'setSearchPath',
            path = jsonvalue(config.initialize.path),
            cpath = jsonvalue(config.initialize.cpath),
        })
    end
    tryStop(w)
    mgr.workerSend(w, {
        cmd = 'initialized',
    })
    firstWorker = false
end

ev.on('worker-ready', function(w)
    if state == "initialized" then
        initializeWorker(w)
    end
end)

function request.configurationDone(req)
    response.success(req)
    state = "initialized"
    for w in pairs(mgr.workers()) do
        initializeWorker(w)
    end
    mgr.initConfig(config)
end

local breakpointID = 0
local function genBreakpointID()
    breakpointID = breakpointID + 1
    return breakpointID
end

function request.dataBreakpointInfo(req)
    local args = req.arguments
    local w, variable, frame, memory, offset
    local ref = args.variablesReference or args.frameId
    if args.asAddress then
        local address = type(args.name) == "string" and tonumber(args.name)
        local range = math.type(address) == 'integer' and memoryRanges[address >> 32]
        if range then
            w, memory, offset = range.threadId, range.ref, address & 0xFFFFFFFF
        end
    elseif math.type(ref) == "integer" then
        w = ref >> 24
        if args.variablesReference then
            variable = ref & 0xFFFFFF
        else
            frame = ref & 0xFFFFFF
        end
    elseif not ref then
        w = stoppedThread or next(mgr.workers())
    end
    if not w or not mgr.hasThread(w) then
        response.success(req, { dataId = json.null, description = "Unknown data location" })
        return
    end
    mgr.workerSend(w, {
        cmd = req.command, command = req.command, seq = req.seq,
        name = args.name, valueId = variable, frameId = frame,
        memory = memory, offset = offset, bytes = args.bytes,
    })
end

local function finishData(query)
    if next(query.waiting) then return end
    pendingData[query.req.seq] = nil
    response.success(query.req, { breakpoints = query.results })
end

ev.on('setDataBreakpoints', function(w, msg)
    local query = pendingData[msg.seq]
    if not query or not query.waiting[w] then return end
    for _, bp in ipairs(msg.results) do
        query.results[bp.index] = bp
        bp.index = nil
    end
    query.waiting[w] = nil
    finishData(query)
end)

function request.setDataBreakpoints(req)
    local query = { req = req, waiting = {}, results = {} }
    pendingData[req.seq] = query
    for i, bp in ipairs(req.arguments.breakpoints) do
        local w, key = tostring(bp.dataId):match("^data_(%d+)x(%d+)$")
        w = tonumber(w)
        query.results[i] = { verified = false, message = "Invalid data breakpoint" }
        if w and mgr.hasThread(w) then
            local list = query.waiting[w] or {}
            query.waiting[w] = list
            bp.id, bp.index, bp.key = genBreakpointID(), i, tonumber(key)
            list[#list + 1] = bp
        end
    end
    -- The request replaces the entire list, including workers with no new entries.
    for w in pairs(mgr.workers()) do
        mgr.workerSend(w, { cmd = req.command, seq = req.seq, breakpoints = query.waiting[w] or {} })
    end
    finishData(query)
end

local function isValidPath(path)
    local prefix = path:match "^(%a+):"
    return not (prefix and #prefix > 1)
end

local function finishLocations(query)
    -- A file can be loaded by several workers. Once every requested line
    -- has a location we have the full result, even if a worker is still busy.
    if next(query.waiting) and #query.breakpoints < query.count then
        return
    end
    pendingLocations[query.req.seq] = nil
    table.sort(query.breakpoints, function(a, b) return a.line < b.line end)
    response.success(query.req, { breakpoints = query.breakpoints })
end

ev.on('breakpointLocations', function(w, msg)
    local query = pendingLocations[msg.seq]
    if query and query.waiting[w] then
        query.waiting[w] = nil
        for _, line in ipairs(msg.lines) do
            if not query.seen[line] then
                query.seen[line] = true
                query.breakpoints[#query.breakpoints + 1] = { line = line - query.offset }
            end
        end
        finishLocations(query)
    end
end)

ev.on('worker-exit', function(w)
    if stoppedThread == w then stoppedThread = nil end
    for _, query in pairs(pendingData) do
        query.waiting[w] = nil
        finishData(query)
    end
    for _, query in pairs(pendingLocations) do
        query.waiting[w] = nil
        finishLocations(query)
    end
end)

function request.breakpointLocations(req)
    local args = req.arguments or {}
    local src = args.source or {}
    local ref = src.sourceReference or 0
    if not args.line or (not src.path and ref <= 0) then
        response.error(req, "Expected source and line")
        return
    end
    local owner = ref > 0 and ref >> 32
    local client = mgr.getClient()
    local offset = client.linesStartAt1 == false and 1 or 0
    local column = client.columnsStartAt1 == false and 0 or 1
    local first = args.line + offset
    local last = (args.endLine or args.line) + offset
    -- Lua has one breakpoint position per executable line, at its start.
    if args.column and args.column > column then
        first = first + 1
    end
    if args.endColumn and args.endColumn < column then
        last = last - 1
    end
    local query = {
        req = req, offset = offset, count = last - first + 1,
        waiting = {}, seen = {}, breakpoints = {},
    }
    pendingLocations[req.seq] = query
    for w in pairs(mgr.workers()) do
        if first <= last and (not owner or w == owner) then
            query.waiting[w] = true
            mgr.workerSend(w, {
                cmd = 'breakpointLocations',
                seq = req.seq,
                source = owner and { sourceReference = ref & 0xFFFFFFFF } or { path = src.path },
                first = first,
                last = last,
            })
        end
    end
    finishLocations(query)
end

function request.setBreakpoints(req)
    local args = req.arguments
    local invalidPath = args.source.path and not isValidPath(args.source.path)
    -- A paused client can ask for confirmation from its current worker.
    local threadId = args.threadId
    if state ~= "initialized" or invalidPath or args.source.sourceReference or not mgr.hasThread(threadId) then
        threadId = nil
    end
    for _, bp in ipairs(args.breakpoints) do
        bp.column = nil
        bp.endColumn = nil
        bp.id = genBreakpointID()
        bp.verified = false
        bp.message = invalidPath
            and ("Does not support path: `%s`"):format(args.source.path)
            or "Wait verify. (The source file is not loaded.)"
    end
    response.success(req, {
        breakpoints = args.breakpoints,
        pendingThreadId = threadId,
    })
    if invalidPath then
        return
    end
    if args.source.sourceReference then
        local sourceReference = args.source.sourceReference
        local w = sourceReference >> 32
        args.source.sourceReference = args.source.sourceReference & 0xFFFFFFFF
        config.breakpoints[sourceReference] = {
            args.source,
            args.breakpoints,
        }
        if state == "initialized" then
            initializeWorkerBreakpoints(w, args.source, args.breakpoints)
        end
    else
        --TODO path 无视大小写？
        config.breakpoints[args.source.path] = {
            args.source,
            args.breakpoints,
        }
        if state == "initialized" then
            for w in pairs(mgr.workers()) do
                initializeWorkerBreakpoints(w, args.source, args.breakpoints, w == threadId and req.seq or nil)
            end
        end
    end
end

function request.setFunctionBreakpoints(req)
    local args = req.arguments
    for _, bp in ipairs(args.breakpoints) do
        bp.id = genBreakpointID()
        bp.verified = false
        bp.message = "Wait verify."
    end
    response.success(req, {
        breakpoints = args.breakpoints
    })
    config.function_breakpoints = args.breakpoints
    if state == "initialized" then
        mgr.workerBroadcast {
            cmd = 'setFunctionBreakpoints',
            breakpoints = args.breakpoints,
        }
    end
end

function request.setInstructionBreakpoints(req)
    local args = req.arguments
    for _, bp in ipairs(args.breakpoints) do
        bp.id = genBreakpointID()
        bp.verified = false
        bp.message = "Wait verify."
    end
    response.success(req, { breakpoints = args.breakpoints })
    config.instruction_breakpoints = {}
    for _, bp in ipairs(args.breakpoints) do
        local ref = bp.instructionReference
        if type(ref) == "string" then
            local threadId, rest = ref:match("^inst_(%d+)x(.+)$")
            threadId = tonumber(threadId)
            if threadId and rest then
                bp.instructionReference = rest
                config.instruction_breakpoints[#config.instruction_breakpoints + 1] = bp
            end
        end
    end
    if state == "initialized" then
        for w in pairs(mgr.workers()) do
            mgr.workerSend(w, {
                cmd = 'setInstructionBreakpoints',
                breakpoints = config.instruction_breakpoints,
            })
        end
    end
end

function request.setExceptionBreakpoints(req)
    local args = req.arguments
    local breakpoints = {}
    local filter = {}
    local function addExceptionBreakpoint(opt)
        local id = genBreakpointID()
        breakpoints[#breakpoints + 1] = {
            id = id,
            verified = false,
            message = "Wait verify."
        }
        filter[#filter + 1] = {
            id = id,
            filterId = opt.filterId,
            condition = opt.condition,
        }
    end
    for _, filterId in ipairs(args.filters) do
        addExceptionBreakpoint {
            filterId = filterId
        }
    end
    if args.filterOptions then
        for _, opt in ipairs(args.filterOptions) do
            addExceptionBreakpoint(opt)
        end
    end
    response.success(req, {
        breakpoints = breakpoints,
    })
    config.exception_breakpoints = filter
    if state == "initialized" then
        mgr.workerBroadcast {
            cmd = 'setExceptionBreakpoints',
            arguments = filter,
        }
    end
end

function request.stackTrace(req)
    local args = req.arguments
    local threadId = args.threadId
    if not checkThreadId(req, threadId) then
        return
    end
    mgr.workerSend(threadId, {
        cmd = 'stackTrace',
        command = req.command,
        seq = req.seq,
        startFrame = args.startFrame,
        levels = args.levels,
    })
end

local function frameRequest(req)
    local args = req.arguments
    if type(args.frameId) ~= 'number' then
        response.error(req, "No frameId")
        return
    end

    local threadId = args.frameId >> 24
    local frameId = args.frameId & 0x00FFFFFF
    if not checkThreadId(req, threadId) then
        return
    end

    mgr.workerSend(threadId, {
        cmd = req.command,
        command = req.command,
        seq = req.seq,
        threadId = threadId,
        frameId = frameId,
    })
end

request.scopes = frameRequest
request.stepInTargets = frameRequest

function request.variables(req)
    local args = req.arguments
    local threadId = args.variablesReference >> 24
    local valueId = args.variablesReference & 0x00FFFFFF
    if not checkThreadId(req, threadId) then
        return
    end
    mgr.workerSend(threadId, {
        cmd = 'variables',
        command = req.command,
        seq = req.seq,
        valueId = valueId,
        filter = args.filter,
        start = args.start,
        count = args.count,
        nameFilter = args.nameFilter,
        groupNamed = mgr.getClient().clientID == "vscode" and args.filter ~= "indexed"
            and not args.start and not args.count,
    })
end

function request.evaluate(req)
    local args = req.arguments
    if type(args.frameId) ~= 'number' then
        response.error(req, "Please pause to evaluate expressions")
        return
    end
    if type(args.expression) ~= 'string' then
        response.error(req, "Error expression")
        return
    end
    local threadId = args.frameId >> 24
    local frameId = args.frameId & 0x00FFFFFF
    if not checkThreadId(req, threadId) then
        return
    end
    mgr.workerSend(threadId, {
        cmd = 'evaluate',
        command = req.command,
        seq = req.seq,
        frameId = frameId,
        context = args.context,
        expression = args.expression,
    })
end

function request.threads(req)
    response.threads(req, mgr.threads())
end

function request.disconnect(req)
    response.success(req)
    local args = req.arguments
    if args.terminateDebuggee == nil then
        args.terminateDebuggee = not not config.launch
    end
    mgr.workerBroadcast {
        cmd = 'disconnect',
    }
    if args.suspendDebuggee then
        mgr.workerBroadcast {
            cmd = 'suspend',
        }
    elseif args.terminateDebuggee then
        if closeProcess then
            mgr.setTerminateDebuggeeCallback(function()
                os.exit(true, true)
            end)
        else
            os.exit(true, true)
        end
    end
    return true
end

function request.terminate(req)
    response.success(req)
    if utility.closewindow() then
        return
    end
    --TODO:
    --  现在调试器激活是会屏蔽SIGINT，导致closeprocess无法生效，所以需要先将调试器关闭，再调用closeprocess。
    --  或许需要让调试器和SIGINT不再冲突。
    --
    mgr.workerBroadcast {
        cmd = 'disconnect',
    }
    mgr.setTerminateDebuggeeCallback(function()
        closeProcess = true
        utility.closeprocess()
    end)
    return true
end

function request.restart(req)
    local args = req.arguments.arguments
    response.success(req)
    mgr.workerBroadcast {
        cmd = 'disconnect',
    }
    mgr.setTerminateDebuggeeCallback(function()
        if args then
            config.initialize = args
        end
        for w in pairs(mgr.workers()) do
            initializeWorker(w)
        end
        mgr.initConfig(config)
    end)
end

function request.terminateThreads(req)
    local args = req.arguments
    response.success(req)
    for _, w in ipairs(args.threadIds) do
        mgr.workerSend(w, {
            cmd = 'disconnect',
        })
    end
end

function request.pause(req)
    local args = req.arguments
    local threadId = args.threadId
    if not checkThreadId(req, threadId) then
        return
    end
    mgr.workerSend(threadId, {
        cmd = 'stop',
        reason = 'pause',
    })
    response.success(req)
end

function request.continue(req)
    memoryBases, memoryRanges = {}, {}
    mgr.workerBroadcast {
        cmd = 'run'
    }
    response.success(req, {
        allThreadsContinued = true,
    })
end

local function stepStarted(threadId, req)
    memoryBases, memoryRanges = {}, {}
    mgr.workerBroadcastExclude(threadId, {
        cmd = 'run'
    })
    event.continued {
        allThreadsContinued = true,
    }
    response.success(req)
end

ev.on('step', stepStarted)

local function step(req)
    local args = req.arguments
    local threadId = args.threadId
    if not checkThreadId(req, threadId) then
        return
    end
    mgr.workerSend(threadId, {
        cmd = 'step',
        command = req.command,
        seq = req.seq,
        targetId = args.targetId,
        instruction = args.granularity == 'instruction',
    })
    -- A selected target must still belong to this stop before other threads run.
    if args.targetId == nil then
        stepStarted(threadId, req)
    end
end

request.next = step
request.stepOut = step
request.stepIn = step

function request.source(req)
    local args = req.arguments
    local threadId = args.sourceReference >> 32
    local sourceReference = args.sourceReference & 0xFFFFFFFF
    if not checkThreadId(req, threadId) then
        return
    end
    mgr.workerSend(threadId, {
        cmd = 'source',
        command = req.command,
        seq = req.seq,
        sourceReference = sourceReference,
    })
end

function request.exceptionInfo(req)
    local args = req.arguments
    local threadId = args.threadId
    if not checkThreadId(req, threadId) then
        return
    end
    mgr.workerSend(threadId, {
        cmd = 'exceptionInfo',
        command = req.command,
        seq = req.seq,
    })
end

function request.setVariable(req)
    local args = req.arguments
    local threadId = args.variablesReference >> 24
    local valueId = args.variablesReference & 0x00FFFFFF
    if not checkThreadId(req, threadId) then
        return
    end
    mgr.workerSend(threadId, {
        cmd = 'setVariable',
        command = req.command,
        seq = req.seq,
        valueId = valueId,
        name = args.name,
        value = args.value,
    })
end

function request.setExpression(req)
    local args = req.arguments
    local threadId = args.frameId >> 24
    local frameId = args.frameId & 0x00FFFFFF
    if not checkThreadId(req, threadId) then
        return
    end
    mgr.workerSend(threadId, {
        cmd = 'setExpression',
        command = req.command,
        seq = req.seq,
        frameId = frameId,
        expression = args.expression,
        value = args.value,
    })
end

function request.loadedSources(req)
    response.success(req, {
        sources = {}
    })
    mgr.workerBroadcast {
        cmd = 'loadedSources'
    }
end

function request.restartFrame(req)
    local args = req.arguments
    local threadId = args.frameId >> 24
    local frameId = args.frameId & 0x00FFFFFF
    if not checkThreadId(req, threadId) then
        return
    end
    memoryBases, memoryRanges = {}, {}
    response.success(req)
    mgr.workerSend(threadId, {
        cmd = 'restartFrame',
        frameId = frameId,
    })
end

function request.readMemory(req)
    local args = req.arguments
    local memoryReference = args.memoryReference
    local threadId, refId = memoryReference:match "memory_(%d+)x(%d+)"
    threadId = tonumber(threadId)
    refId = tonumber(refId)
    if not threadId or not refId then
        response.error(req, "Error memoryReference")
        return
    end
    if not checkThreadId(req, threadId) then
        return
    end
    local offset = args.offset or 0
    if math.type(offset) ~= 'integer' or offset < 0 or offset > 0xFFFFFFFF then
        response.error(req, "Invalid memory offset")
        return
    end
    -- An address identifies a Lua memory reference plus a byte offset.
    -- Never interpret client input as a pointer into the debuggee.
    local base = memoryBases[memoryReference]
    if not base then
        nextRange = nextRange + 1
        base = nextRange << 32
        memoryBases[memoryReference] = base
        memoryRanges[nextRange] = { threadId = threadId, ref = refId }
    end
    mgr.workerSend(threadId, {
        cmd = 'readMemory',
        address = tostring(base + offset),
        command = req.command,
        seq = req.seq,
        memoryReference = refId,
        offset = offset,
        count = args.count,
    })
end

function request.writeMemory(req)
    local args = req.arguments
    local memoryReference = args.memoryReference
    local threadId, refId = memoryReference:match "memory_(%d+)x(%d+)"
    threadId = tonumber(threadId)
    refId = tonumber(refId)
    if not threadId or not refId then
        response.error(req, "Error memoryReference")
        return
    end
    if not checkThreadId(req, threadId) then
        return
    end
    mgr.workerSend(threadId, {
        cmd = 'writeMemory',
        command = req.command,
        seq = req.seq,
        memoryReference = refId,
        offset = args.offset,
        data = args.data,
        allowPartial = args.allowPartial,
    })
end

function request.disassemble(req)
    local args = req.arguments
    local memoryReference = args.memoryReference
    -- inst_<threadId>x<rest> (from instructionPointerReference)
    local threadId, refId = memoryReference:match("inst_(%d+)x(.+)$")
    if not refId then
        -- memory_<threadId>x<refId> (from variable with memoryReference)
        threadId, refId = memoryReference:match("memory_(%d+)x(%d+)")
    end
    threadId = tonumber(threadId)
    if not threadId or not refId then
        response.error(req, "Invalid memoryReference")
        return
    end
    if not checkThreadId(req, threadId) then
        return
    end
    mgr.workerSend(threadId, {
        cmd = 'disassemble',
        command = req.command,
        seq = req.seq,
        refId = refId,
        offset = args.offset,
        instructionOffset = args.instructionOffset,
        instructionCount = args.instructionCount,
        resolveSymbols = args.resolveSymbols,
    })
end

function request.customRequestShowIntegerAsDec(req)
    response.success(req)
    mgr.workerBroadcast {
        cmd = 'customRequestShowIntegerAsDec'
    }
end

function request.customRequestShowIntegerAsHex(req)
    response.success(req)
    mgr.workerBroadcast {
        cmd = 'customRequestShowIntegerAsHex'
    }
end

--function print(...v)
--    local t = {}
--    for i = 1, #v do
--        t[i] = tostring(v[i])
--    end
--    event.output {
--        category = 'stdout',
--        output = table.concat(t, '\t')..'\n',
--    }
--end

return request
