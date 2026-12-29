local fs = require 'bee.filesystem'
local platform = require 'bee.platform'
local time = require 'bee.time'
local json = require 'common.json'
local newSession = require 'frontend.cli.session'
local readSource = require 'frontend.cli.source'

local usage = [[
Usage: lua-debug cli [options] SCRIPT [ARG ...]
       lua-debug cli --attach ADDRESS [options]
       lua-debug cli --session ID [--timeout MS] [-c COMMAND ...]
  --attach ADDRESS   Connect to a Lua debugger at IP:PORT, [IPv6]:PORT or @PATH
  --lua VERSION      lua51, lua52, lua53, lua54 (default), lua55, luajit, lua-latest
  --cwd DIR          Script working directory or local project root for --attach
  --break LOCATION   Run to a breakpoint (repeatable, e.g. "file.lua:5 if x > 2")
  --run              Skip the entry stop
  --timeout MS       Max time per command (default 10000)
  --keep             Keep the debugger alive between invocations
  --idle-timeout MS  Close an idle kept session (default 600000)
  --session ID       Send commands to a kept session (default: status)
  -c COMMAND         Run a command (repeatable)

Without -c or --keep, a new session reads commands from stdin. Results are JSON Lines.
With --attach, use --break FILE:N before the first stop. Quit detaches and resumes Lua.
Commands: status, break [FILE:]N [if EXPR], logpoint [FILE:]N MESSAGE, clear [FILE:]N,
          breakpoints, locations FIRST [LAST], continue, next, step, out, stack [N],
          frame N (1-based), source [N], locals [--names | NAME ...], scopes,
          variables REF [START COUNT], variables REF named START COUNT [TEXT],
          eval EXPR, snapshot [PATH ...], diff, watch PATH, unwatch [PATH], exception, quit
Variable pages use zero-based starts. TEXT matches part of a field name literally.
Watch a variable or dotted field (e.g. player.hp) at Lua line boundaries.
Snapshot saves named paths or all visible locals. Diff compares the selected frame to that snapshot.
Kept sessions also support run, pause, wait.
]]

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
    error("Expected --attach IP:PORT, [IPv6]:PORT or @PATH", 0)
end

local function parse(argv, opts)
    local args = {
        request = "launch",
        type = "lua",
        stopOnEntry = true,
        -- The bundled Windows interpreters read filenames through the CRT.
        sourceCoding = platform.os == "windows" and "ansi" or "utf8",
        console = "internalConsole",
        cwd = fs.current_path():string(),
        outputCapture = {},
    }
    opts.args = args
    local i = 2
    local launchOption
    while argv[i] and argv[i]:sub(1, 1) == "-" do
        local option = argv[i]
        i = i + 1
        local function value()
            if not argv[i] or argv[i] == "" then
                error("Missing argument for " .. option, 0)
            end
            i = i + 1
            return argv[i - 1]
        end
        if option ~= "--session" and option ~= "--timeout" and option ~= "-c" then
            launchOption = option
        end
        if option == "--" then
            break
        elseif option == "--help" or option == "-h" then
            return
        elseif option == "--attach" then
            args.request = "attach"
            if args.address then error("Duplicate --attach", 0) end
            args.address = attachAddress(value())
        elseif option == "--lua" then
            local v = value()
            if not v:match("^lua5[1-5]$") and v ~= "luajit" and v ~= "lua-latest" then
                error("Unknown Lua version " .. v, 0)
            end
            args.luaVersion = v
        elseif option == "--cwd" then
            args.cwd = absolute(value())
        elseif option == "--timeout" then
            opts.timeout = positive(value(), "timeout")
        elseif option == "--keep" then
            opts.keep = true
        elseif option == "--idle-timeout" then
            opts.idleTimeout = positive(value(), "idle timeout")
        elseif option == "--session" then
            if opts.sessionId then error("Duplicate --session", 0) end
            opts.sessionId = value()
            if #opts.sessionId ~= 16 or not opts.sessionId:match("^[a-f0-9]+$") then
                error("Invalid session ID", 0)
            end
        elseif option == "--break" then
            opts.breaks[#opts.breaks + 1] = value()
            args.stopOnEntry = false
        elseif option == "--run" then
            args.stopOnEntry = false
        elseif option == "-c" then
            opts.commands[#opts.commands + 1] = value()
        else
            error("Unknown option " .. option, 0)
        end
    end
    if opts.sessionId then
        if launchOption or argv[i] then
            error("Cannot use --session with " .. (launchOption or "a script"), 0)
        end
        opts.args = nil
        if #opts.commands == 0 then opts.commands[1] = "status" end
        return opts
    end
    if opts.idleTimeout and not opts.keep then
        error("--idle-timeout requires --keep", 0)
    end
    if not fs.is_directory(args.cwd) then
        error("Directory not found: " .. args.cwd, 0)
    end
    args.workspaceFolder = args.cwd
    if args.request == "attach" then
        if argv[i] then error("Cannot use --attach with a script", 0) end
        if args.luaVersion then error("Cannot use --attach with --lua", 0) end
        return opts
    end
    if not argv[i] then
        error("Expected a Lua script. See lua-debug cli --help", 0)
    end
    args.luaVersion = args.luaVersion or "lua54"
    args.program = absolute(argv[i])
    if not fs.is_regular_file(args.program) then
        error("Script not found: " .. args.program, 0)
    end
    args.arg = { table.unpack(argv, i + 1) }
    return opts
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

local function setBreakpoints(s, path)
    local result = s:request("setBreakpoints", {
        source = { path = path },
        breakpoints = s.breaks[path],
    })
    -- setBreakpoints replaces the entire file and issues new IDs.
    for id, bp in pairs(s.breakpoints) do
        if bp.path == path then s.breakpoints[id] = nil end
    end
    for i, bp in ipairs(result.breakpoints) do
        bp.path = path
        bp.requestedLine = s.breaks[path][i].line
        s.breakpoints[bp.id] = bp
    end
    -- The master acknowledges before the worker verifies the breakpoints.
    -- A location query on the paused worker collects its changes in order.
    if s.stop and result.breakpoints[1] then
        s:request("breakpointLocations", { source = { path = path }, line = result.breakpoints[1].line })
    end
    return result
end

local function start(s, opts)
    s.breaks = {}
    s.program = opts.args.program
    if opts.args.request == "attach" then s.projectRoot = opts.args.cwd end
    for _, location in ipairs(opts.breaks) do
        editBreakpoint(s, location)
    end
    s:start(opts.args)
    for path in pairs(s.breaks) do
        setBreakpoints(s, path)
    end
    s:request("configurationDone", {})
    s.configured = true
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
    if name == "status" and arg == "" then
        return s:status()
    elseif name == "pause" and arg == "" then
        if not s.stop then
            s:request("pause", { threadId = s.threadId })
        end
        return {}
    elseif name == "wait" and arg == "" then
        return s.stop and s:status() or s:waitForStop()
    elseif name == "breakpoints" and arg == "" then
        local list = {}
        for _, bp in pairs(s.breakpoints) do list[#list + 1] = bp end
        table.sort(list, function(a, b) return a.id < b.id end)
        return { breakpoints = list }
    elseif not s.stop then
        error("Script is running. Use wait or pause first", 0)
    elseif name == "break" or name == "clear" or name == "logpoint" then
        return setBreakpoints(s, editBreakpoint(s, arg, name))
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
    local function respond(name, f, ...)
        s.deadline = time.monotonic() + opts.timeout
        local ok, result, code, close
        if not s.finished then
            ok, result = pcall(f, s, ...)
            if ok and result.frame then
                local available, src = pcall(readSource, s, 0)
                if available and src then result.code = src.code end
            end
        end
        if s.finished then
            result = s.finished
            code, close = result.exitCode or 0, true
        elseif not ok or s.timedOut then
            result = { success = false, message = s.timedOut and "Debugger timed out" or tostring(result) }
            if s.timedOut then
                code, close = 124, true
            elseif f == start then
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
    if opts.args then code, close = respond(opts.args.request, start, opts) end
    while not code do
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
            code, close = respond(name, execute, name, arg)
        end
    end
    return code, close
end

return function(argv)
    io.stdout:setvbuf "no"
    if argv[2] == "--host" then
        return require("frontend.cli.host").serve(run, argv[3])
    end
    local options = { timeout = 10000, commands = {}, breaks = {} }
    local ok, opts = pcall(parse, argv, options)
    if not ok then
        emit { command = options.args.request, success = false, message = tostring(opts) }
        return 2
    end
    if not opts then
        io.write(usage)
        return 0
    end
    if opts.keep or opts.sessionId then
        local success, code = pcall(require("frontend.cli.host").client, opts, emit)
        if success then return code end
        emit { command = opts.args and opts.args.request or "session", success = false, message = tostring(code) }
        return 1
    end
    local s = newSession(emit)
    local success, code = pcall(run, s, opts)
    s:close()
    if not success then
        emit { success = false, message = tostring(code) }
        return 1
    end
    return code
end
