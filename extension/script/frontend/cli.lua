local fs = require 'bee.filesystem'
local platform = require 'bee.platform'
local time = require 'bee.time'
local json = require 'common.json'
local newSession = require 'frontend.cli.session'
local readSource = require 'frontend.cli.source'
local help = require 'frontend.cli.help'

local function emit(value)
    local data = json.encode(value)
    -- Lua values may contain arbitrary bytes. Preserve the debugger's display
    -- string while keeping every line valid UTF-8 for a JSON reader.
    local _, bad = utf8.len(data)
    if bad then
        local pieces, start = {}, 1
        repeat
            pieces[#pieces + 1] = data:sub(start, bad - 1)
            pieces[#pieces + 1] = ("\\\\x%02X"):format(data:byte(bad))
            start = bad + 1
            _, bad = utf8.len(data, start)
        until not bad
        pieces[#pieces + 1] = data:sub(start)
        data = table.concat(pieces)
    end
    io.stdout:write(data, "\n")
end

local function positive(s, what)
    local n = tonumber(s)
    if not n or math.type(n) ~= "integer" or n <= 0 then
        error("Expected a positive integer for " .. what, 0)
    end
    return n
end

local function absolute(s)
    return fs.absolute(fs.path(s)):lexically_normal():string()
end

local function attachAddress(address)
    local endpoint = require("bee.socket").endpoint
    if address:sub(1, 1) == "@" then
        if #address > 1 and endpoint("unix", address:sub(2)) then return address end
    else
        local ip, port = address:match("^(.-):(%d+)$")
        port = tonumber(port)
        if port and port > 0 and port <= 65535 then
            local ipv6 = ip:match("^%[([%x:]+)%]$")
            if endpoint(ipv6 and "inet6" or "inet", ipv6 or ip, port) then return address end
        end
    end
    error("Expected IP:PORT, [IPv6]:PORT or @PATH", 0)
end

local function sessionCommands(argv, i, opts)
    if opts.command == "batch" then
        if not argv[i] then error("Expected at least one command for batch", 0) end
        for j = i, #argv do
            if not argv[j]:find("%S") then error("Empty batch command", 0) end
            opts.commands[#opts.commands + 1] = argv[j]
        end
    else
        opts.commands[1] = opts.command .. " " .. table.concat(argv, " ", i)
    end
end

local function parse(argv, opts)
    local command = opts.command
    if command == "help" or command == "--help" or command == "-h" then
        if argv[3] then error("Expected help [COMMAND]", 0) end
        local topic = argv[2] or "help"
        return help[topic] or error("Unknown command " .. topic, 0)
    end
    if not help[command] then error("Unknown command " .. command .. ". See lua-debug help", 0) end
    if argv[2] == "--help" or argv[2] == "-h" then return help[command] end
    if command == "dap" then
        if argv[3] then error("Expected dap [PORT]", 0) end
        if argv[2] then
            local port = argv[2]:match("^%d+$") and tonumber(argv[2])
            if not port or port < 1 or port > 65535 then error("Expected a port from 1 to 65535", 0) end
            opts.port = port
        end
        return
    end
    local i = 2
    local args, interactive, address, config, name
    if command == "launch" or command == "attach" then
        args = { request = command, type = "lua", console = "internalConsole" }
        opts.args = args
    else
        local id = argv[i]
        if not id then error("Expected a session ID. See lua-debug help " .. command, 0) end
        if #id ~= 16 or not id:match("^[a-f0-9]+$") then error("Invalid session ID", 0) end
        opts.sessionId = id
        i = i + 1
    end
    while argv[i] do
        local option = argv[i]
        local function value()
            i = i + 1
            if not argv[i] or argv[i] == "" then
                error("Missing argument for " .. option, 0)
            end
            return argv[i]
        end
        if option == "--help" or option == "-h" then
            return help[command]
        elseif option == "--timeout" then
            opts.timeout = positive(value(), "timeout")
        elseif option == "--" then
            i = i + 1
            break
        elseif not args then
            break
        elseif option == "--config" then
            config = absolute(value())
        elseif option == "--name" then
            name = value()
        elseif option == "--lua" and command == "launch" then
            args.luaVersion = value()
        elseif option == "--cwd" then
            args.cwd = absolute(value())
        elseif option == "--interactive" then
            interactive = true
        elseif option == "--keep" then
            opts.keep = true
        elseif option == "--idle-timeout" then
            opts.idleTimeout = positive(value(), "idle timeout")
        elseif option == "--break" then
            opts.breaks[#opts.breaks + 1] = value()
            args.stopOnEntry = false
        elseif option == "--run" then
            args.stopOnEntry = false
        elseif option == "-c" then
            opts.commands[#opts.commands + 1] = value()
        elseif option:sub(1, 1) == "-" then
            error("Unknown option " .. option .. " for " .. command, 0)
        elseif command == "attach" and not address then
            address = option
        else
            -- All arguments after SCRIPT belong to the target, including -e and empty strings.
            break
        end
        i = i + 1
    end
    if opts.sessionId then return sessionCommands(argv, i, opts) end
    if interactive and (opts.keep or #opts.commands > 0) then
        error("Cannot use --interactive with --keep or -c", 0)
    end
    opts.keep = opts.keep or (not interactive and #opts.commands == 0)
    if opts.idleTimeout and not opts.keep then
        error("--idle-timeout requires a kept session", 0)
    end
    if config then
        require("frontend.cli.config")(args, config, name)
        opts.projectRoot = args.workspaceFolder
    elseif name then
        error("--name requires --config", 0)
    end
    if args.stopOnEntry == nil then args.stopOnEntry = true end
    -- The bundled Windows interpreters read filenames through the CRT.
    args.sourceCoding = args.sourceCoding or (platform.os == "windows" and "ansi" or "utf8")
    args.outputCapture = args.outputCapture or {}
    args.cwd = args.cwd or fs.current_path():string()
    if not fs.is_directory(args.cwd) then
        error("Directory not found: " .. args.cwd, 0)
    end
    args.workspaceFolder = args.workspaceFolder or args.cwd
    if command == "attach" then
        if not address and argv[i] then
            address = argv[i]
            i = i + 1
        end
        address = address or args.address
        if type(address) ~= "string" or argv[i] then error("Expected attach [options] ADDRESS", 0) end
        args.address = attachAddress(address)
        opts.projectRoot = args.cwd
        opts.attachRunning = opts.keep and not args.stopOnEntry and #opts.breaks == 0
        return
    end
    local v = args.luaVersion or "lua54"
    if type(v) ~= "string" or (not v:match("^lua5[1-5]$") and v ~= "luajit" and v ~= "lua-latest") then
        error("Unknown Lua version " .. tostring(v), 0)
    end
    args.luaVersion = v
    if argv[i] then
        args.program = absolute(argv[i])
        if argv[i + 1] then args.arg = { table.unpack(argv, i + 1) } end
    elseif type(args.program) == "string" then
        args.program = (fs.path(args.cwd) / args.program):lexically_normal():string()
    else
        error("Expected a Lua script. See lua-debug help launch", 0)
    end
    if not fs.is_regular_file(args.program) then
        error("Script not found: " .. args.program, 0)
    end
    args.arg = args.arg or {}
end

local function editBreakpoint(s, location, command)
    local condition, logMessage
    if command == "logpoint" then
        local pos, message = location:match("^(%d+)%s+(.+)$")
        if not pos then pos, message = location:match("^(.-:%d+)%s+(.+)$") end
        location, logMessage = pos, message
        if not location then error("Expected a location and a log message", 0) end
    elseif command ~= "clear" then
        local pos, expr = location:match("^(.-%d)%s+if%s+(.+)$")
        if pos then
            location, condition = pos, expr
        end
    end
    local file, line = location:match("^(.+):(%d+)$")
    if file and s.projectRoot then file = fs.path(s.projectRoot) / file end
    local path = file and absolute(file) or s.program
    if not path then
        path = s.frame and s.frame.source and s.frame.source.path
        if not path then error("Expected FILE:N for an attached target without a current file", 0) end
    end
    line = positive(line or location, "breakpoint line")
    local list = s.breaks[path] or {}
    s.breaks[path] = list
    for i, bp in ipairs(list) do
        if bp.line == line then
            table.remove(list, i)
            break
        end
    end
    if command ~= "clear" then
        list[#list + 1] = { line = line, condition = condition, logMessage = logMessage }
    end
    return path
end

local function start(s, opts)
    s.breaks = {}
    s.program = opts.args.program
    s.projectRoot = opts.projectRoot
    for _, location in ipairs(opts.breaks) do
        editBreakpoint(s, location)
    end
    s:start(opts.args)
    for path in pairs(s.breaks) do
        s:setBreakpoints(path)
    end
    s:request("configurationDone", {})
    s.configured = true
    if opts.attachRunning and s.dapActive and not s.pendingStop then
        return s:status()
    end
    return s:waitForStop()
end

local function expand(s, arg)
    local id, first, count, match = arg:match("^(%d+)%s+named%s+(%d+)%s+(%S+)%s*(.*)$")
    local named = id ~= nil
    if not named then
        id, first, count = arg:match("^(%d+)%s+(%d+)%s+(%d+)$")
    end
    local ref = positive(id or arg, "reference")
    local sizes = s.references[ref]
    if not sizes then
        error("Unknown variablesReference for this stop", 0)
    end
    local size = sizes.indexed
    if first then
        count = positive(count, "count")
        first = math.tointeger(first)
        if not first or count > 1000 or (named and not sizes.named)
            or (not named and first >= size) or first > 0x7fffffff then
            error("Invalid variable range (maximum count is 1000)", 0)
        end
    end
    if first and not named then
        return s:request("variables", {
            variablesReference = ref, filter = "indexed", start = first, count = math.min(count, size - first),
        })
    end
    if not sizes.named then
        return s:request("variables", { variablesReference = ref })
    end
    first, count = first or 0, count or 100
    if match == "" then match = nil end
    local result = s:request("variables", {
        variablesReference = ref, filter = "named", start = first, count = count + 1, nameFilter = match,
    })
    if #result.variables > count then
        result.variables[count + 1] = nil
        result.nextNamed = first + count
    end
    if named then return result end
    if size > 0 then
        local indexed = s:request("variables", {
            variablesReference = ref, filter = "indexed", start = 0, count = math.min(size, 101),
        })
        for _, var in ipairs(indexed.variables) do
            result.variables[#result.variables + 1] = var
        end
        if size > 101 then
            result.nextIndex = 101
        end
    end
    return result
end

local resume = {
    continue = "continue",
    run = "continue",
    next = "next",
    step = "stepIn",
    out = "stepOut",
}

local function locals(s, arg)
    local names = arg == "--names"
    local filter = {}
    for key in arg:gmatch("%S+") do filter[key] = true end
    local body = s:request("scopes", { frameId = s.frame.id })
    local vars = {}
    for _, scope in ipairs(body.scopes) do
        if scope.name == "Parameter" or scope.name == "Local" then
            local ref = scope.variablesReference
            for _, var in ipairs(s:request("variables", { variablesReference = ref }).variables) do
                if names then
                    vars[#vars + 1] = { name = var.name, type = var.type }
                elseif arg == "" or filter[var.name] then
                    vars[#vars + 1] = var
                end
            end
        end
    end
    return { variables = vars }
end

local function execute(s, name, arg)
    if name == "quit" and arg == "" then return {} end
    if (name == "run" or name == "pause" or name == "wait") and not s.sessionId then
        error(name .. " requires a kept session", 0)
    end
    if s.pendingStop then s:waitForStop() end
    if (name == "status" or name == "wait") and arg == "" then
        return s:status()
    elseif name == "pause" and arg == "" then
        local threadId = s.threadId
        if not threadId then
            local thread = s:request("threads", {}).threads[1]
            if not thread then error("No active Lua thread", 0) end
            threadId = thread.id
        end
        if not s.stop and not s.pendingStop then
            s:request("pause", { threadId = threadId })
        end
        return {}
    elseif name == "breakpoints" and arg == "" then
        local list = {}
        for _, bp in pairs(s.breakpoints) do list[#list + 1] = bp end
        table.sort(list, function(a, b) return a.id < b.id end)
        return { breakpoints = list }
    elseif name == "break" or name == "clear" or name == "logpoint" then
        return s:setBreakpoints(editBreakpoint(s, arg, name))
    elseif not s.stop then
        error("Script is running. Use wait or pause first", 0)
    elseif name == "locations" then
        local first, last = arg:match("^(%d+)%s+(%d+)$")
        first = positive(first or arg, "first line")
        last = last and positive(last, "last line") or first
        if last < first or last - first >= 1000 then error("Expected a range of 1 to 1000 lines", 0) end
        return s:request("breakpointLocations", { source = s.frame.source, line = first, endLine = last })
    elseif name == "source" then
        local radius = arg == "" and 5 or positive(arg, "context lines")
        if radius > 100 then error("Maximum context is 100 lines", 0) end
        return readSource(s, radius) or error("Source unavailable for this frame", 0)
    elseif name == "stack" then
        local count = arg == "" and 100 or positive(arg, "frame count")
        local frames = s:stack()
        return { stackFrames = { table.unpack(frames, 1, math.min(count, #frames)) } }
    elseif name == "locals" then
        return locals(s, arg)
    elseif name == "snapshot" or (name == "diff" and arg == "") then
        if name == "diff" and s.snapshotThread ~= s.threadId then
            error("Use snapshot first on this thread", 0)
        end
        local result = s:request("evaluate", {
            expression = arg, frameId = s.frame.id, context = "lua-" .. name,
        })
        if name == "snapshot" then
            s.snapshotThread, s.snapshotStopId = s.threadId, s.stopId
            return { names = result.names }
        end
        return { fromStopId = s.snapshotStopId, changes = result.changes }
    elseif name == "eval" or name == "watch" or name == "unwatch" then
        if name ~= "unwatch" and arg == "" then
            error("Expected an expression", 0)
        end
        return s:request("evaluate", {
            expression = arg, frameId = s.frame.id, context = name == "eval" and "watch" or "lua-" .. name,
        })
    elseif name == "variables" then
        return expand(s, arg)
    elseif name == "frame" then
        local frame = s:stack()[positive(arg, "frame")]
        if not frame then
            error("No such frame", 0)
        end
        if not s.frame or s.frame.id ~= frame.id then
            s.references = {}
        end
        s.frame = frame
        return { frame = frame }
    elseif arg ~= "" then
        error("Unexpected argument for " .. name, 0)
    elseif resume[name] then
        s:resume(resume[name])
        if name == "run" then return { event = "running" } end
        return s:waitForStop()
    elseif name == "scopes" then
        return s:request("scopes", { frameId = s.frame.id })
    elseif name == "exception" then
        if s.stop.reason ~= "exception" then
            error("Not stopped on an exception", 0)
        end
        return s:request("exceptionInfo", { threadId = s.threadId })
    end
    error("Unknown command " .. name, 0)
end

-- Only expose references issued during the current stop. Omit UI metadata
-- that has no corresponding operation in the CLI.
local function prepare(s, result)
    local function variable(var)
        local ref = var.variablesReference
        if ref and ref > 0 then
            s.references[ref] = { indexed = var.indexedVariables or 0, named = var.namedVariables }
        end
        var.__vscodeVariableMenuContext = nil
        var.presentationHint = nil
        var.memoryReference = nil
    end
    local function frame(f)
        f.instructionPointerReference = nil
        f.presentationHint = nil
    end
    variable(result)
    for _, var in ipairs(result.variables or result.scopes or {}) do
        variable(var)
    end
    if result.frame then frame(result.frame) end
    for _, f in ipairs(result.stackFrames or {}) do
        frame(f)
    end
end

local function run(s, opts)
    local batch = s.sessionId ~= nil or #opts.commands > 0
    local i = 0
    local function respond(name, arg, starting)
        local ok, result, code, close
        local wait = name == "wait" and arg == ""
        if s.sessionId and not s.finished then
            result, code = s.beforeCommand(wait, opts.timeout)
        end
        -- A wait timeout applies to the stop, not to fetching its stack frame.
        s.deadline = time.monotonic() + (not wait and opts.timeout or 10000)
        if not result and not s.finished then
            if starting then
                ok, result = pcall(start, s, opts)
            else
                ok, result = pcall(execute, s, name, arg)
            end
            if ok and result.frame then
                local available, src = pcall(readSource, s, 0)
                if available and src then result.code = src.code end
            end
        end
        if s.finished then
            result = { event = s.finished.event, success = s.finished.success, exitCode = s.finished.exitCode }
            code, close = result.exitCode or 0, true
        elseif code then
            close = result.event == "terminated"
        elseif not ok or s.timedOut then
            result = { success = false, message = s.timedOut and "Debugger timed out" or tostring(result) }
            if s.timedOut then
                code, close = 124, true
            elseif starting then
                code, close = 1, true
            elseif batch then
                code = 1
            end
        else
            result.success = true
            prepare(s, result)
            if name == "quit" then code, close = 0, true end
        end
        result.command = name
        if not close then
            result.sessionId = s.sessionId
            result.stopId = s.stop and s.stopId
        end
        if code and i < #opts.commands then
            result.skippedCommands = { table.unpack(opts.commands, i + 1) }
        end
        s.emit(result)
        return code, close
    end
    local code, close
    if opts.args then code, close = respond(opts.args.request, nil, true) end
    while not code do
        if s.sessionId and not s.client then return 0 end
        local line
        if batch then
            i = i + 1
            line = opts.commands[i]
        else
            line = io.read "l"
        end
        if not line then
            return 0
        end
        local name, arg = line:match("^%s*(%S+)%s*(.-)%s*$")
        if name then
            code, close = respond(name, arg)
        end
    end
    return code, close
end

return function(argv)
    io.stdout:setvbuf "no"
    if argv[1] == "--host" then
        return require("frontend.cli.host").serve(run, argv[2])
    end
    local opts = { command = argv[1] or "help", commands = {}, breaks = {} }
    local ok, usage = pcall(parse, argv, opts)
    if not ok then
        emit { command = opts.command, success = false, message = tostring(usage) }
        return 2
    end
    if usage then
        io.write(usage)
        return 0
    end
    if opts.command == "dap" then
        return require("frontend.main")(opts.port)
    end
    if opts.keep or opts.sessionId then
        local success, code = pcall(require("frontend.cli.host").client, opts, emit)
        if success then return code end
        emit { command = opts.command, success = false, message = tostring(code) }
        return 1
    end
    local s = newSession(emit)
    local success, code = pcall(run, s, opts)
    s:close()
    if not success then
        emit { command = opts.command, success = false, message = tostring(code) }
        return 1
    end
    return code
end
