local fs = require 'bee.filesystem'
local platform = require 'bee.platform'
local time = require 'bee.time'
local json = require 'common.json'
local newSession = require 'frontend.cli.session'

local usage = [[
Usage: lua-debug cli [options] SCRIPT [ARG ...]
  --lua VERSION      lua51, lua52, lua53, lua54 (default), lua55, luajit, lua-latest
  --cwd DIR          Working directory of the script
  --break LOCATION   Run to a breakpoint (repeatable, e.g. "file.lua:5 if x > 2")
  --run              Skip the entry stop
  --timeout MS       Max time per command (default 10000)
  -c COMMAND         Run a command (repeatable), then close the session

With no -c, read one command per line from stdin. Results are JSON Lines.
Commands: break [FILE:]N [if EXPR], clear [FILE:]N, continue, next, step, out,
          stack, frame N (1-based), locals, scopes, variables REF [START COUNT], eval EXPR,
          exception, quit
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

local function parse(argv)
    local opts = { timeout = 10000, commands = {}, breaks = {} }
    local args = {
        request = "launch",
        type = "lua",
        luaVersion = "lua54",
        stopOnEntry = true,
        -- The bundled Windows interpreters read filenames through the CRT.
        sourceCoding = platform.os == "windows" and "ansi" or "utf8",
        console = "internalConsole",
        cwd = fs.current_path():string(),
        outputCapture = {},
    }
    opts.args = args
    local i = 2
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
        if option == "--" then
            break
        elseif option == "--help" or option == "-h" then
            return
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
    if not argv[i] then
        error("Expected a Lua script. See lua-debug cli --help", 0)
    end
    args.program = absolute(argv[i])
    if not fs.is_regular_file(args.program) then
        error("Script not found: " .. args.program, 0)
    end
    if not fs.is_directory(args.cwd) then
        error("Directory not found: " .. args.cwd, 0)
    end
    args.workspaceFolder = args.cwd
    args.arg = { table.unpack(argv, i + 1) }
    return opts
end

local function editBreakpoint(s, location, clear)
    local pos, condition = location:match("^(.-%d)%s+if%s+(.+)$")
    if pos and not clear then
        location = pos
    end
    local file, line = location:match("^(.+):(%d+)$")
    local path = file and absolute(file) or s.program
    line = positive(line or location, "breakpoint line")
    local list = s.breaks[path] or {}
    s.breaks[path] = list
    for i, bp in ipairs(list) do
        if bp.line == line then
            table.remove(list, i)
            break
        end
    end
    if not clear then
        list[#list + 1] = { line = line, condition = condition }
    end
    return path
end

local function setBreakpoints(s, path)
    return s:request("setBreakpoints", {
        source = { path = path },
        breakpoints = s.breaks[path],
    })
end

local function launch(s, opts)
    s.breaks = {}
    s.program = opts.args.program
    for _, location in ipairs(opts.breaks) do
        editBreakpoint(s, location)
    end
    s:launch(opts.args)
    for path in pairs(s.breaks) do
        setBreakpoints(s, path)
    end
    s:request("configurationDone", {})
    return s:waitForStop()
end

local function expand(s, arg)
    local id, first, count = arg:match("^(%d+)%s+(%d+)%s+(%d+)$")
    local ref = positive(id or arg, "reference")
    local size = s.references[ref]
    if not size then
        error("Unknown variablesReference for this stop", 0)
    end
    if first then
        count = positive(count, "count")
        first = math.tointeger(first)
        if not first or first >= size or count > 1000 then
            error("Invalid array range (maximum count is 1000)", 0)
        end
        return s:request("variables", {
            variablesReference = ref, filter = "indexed", start = first, count = math.min(count, size - first),
        })
    end
    local result = s:request("variables", { variablesReference = ref })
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
    next = "next",
    step = "stepIn",
    out = "stepOut",
}

local function execute(s, name, arg)
    if name == "break" or name == "clear" then
        return setBreakpoints(s, editBreakpoint(s, arg, name == "clear"))
    elseif name == "eval" then
        if arg == "" then
            error("Expected an expression", 0)
        end
        return s:request("evaluate", {
            expression = arg, frameId = s.frame.id, context = "watch",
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
        s:request(resume[name], { threadId = s.threadId })
        return s:waitForStop()
    elseif name == "stack" then
        return { stackFrames = s:stack() }
    elseif name == "scopes" or name == "locals" then
        local body = s:request("scopes", { frameId = s.frame.id })
        if name == "scopes" then
            return body
        end
        local vars = {}
        for _, scope in ipairs(body.scopes) do
            if scope.name == "Parameter" or scope.name == "Local" then
                local ref = scope.variablesReference
                for _, var in ipairs(s:request("variables", { variablesReference = ref }).variables) do
                    vars[#vars + 1] = var
                end
            end
        end
        return { variables = vars }
    elseif name == "exception" then
        if s.reason ~= "exception" then
            error("Not stopped on an exception", 0)
        end
        return s:request("exceptionInfo", { threadId = s.threadId })
    elseif name == "quit" then
        return {}
    end
    error("Unknown command " .. name, 0)
end

-- Only expose references issued during the current stop. Omit UI metadata
-- that has no corresponding operation in the CLI.
local function prepare(s, result)
    local function variable(var)
        local ref = var.variablesReference
        if ref and ref > 0 then
            s.references[ref] = var.indexedVariables or 0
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
    local batch = #opts.commands > 0
    local i = 0
    local function respond(name, f, ...)
        s.deadline = time.monotonic() + opts.timeout
        local ok, result = pcall(f, s, ...)
        if s.exitCode then
            emit { command = name, success = s.exitCode == 0, event = "exited", exitCode = s.exitCode }
            return s.exitCode
        end
        if not ok then
            emit { command = name, success = false, message = tostring(result) }
            if s.timedOut then return 124 end
            if batch or name == "launch" then return 1 end
            return
        end
        result.command = name
        result.success = true
        prepare(s, result)
        emit(result)
        if name == "quit" then return 0 end
    end
    local code = respond("launch", launch, opts)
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
            code = respond(name, execute, name, arg)
        end
    end
    return code
end

return function(argv)
    io.stdout:setvbuf "no"
    local ok, opts = pcall(parse, argv)
    if not ok then
        emit { command = "launch", success = false, message = tostring(opts) }
        return 2
    end
    if not opts then
        io.write(usage)
        return 0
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
