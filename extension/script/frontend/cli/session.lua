local sys = require 'bee.sys'
local fs = require 'bee.filesystem'
local sp = require 'bee.subprocess'
local time = require 'bee.time'
local socket = require 'common.socket'
local factory = require 'frontend.debuger_factory'

local session = {}
session.__index = session

local function readOutput(self, category)
    local pipe = self.process[category]
    local n = sp.peek(pipe)
    if not n or n == 0 then
        return false
    end
    local data = pipe:read(math.min(n, 8192))
    if not data then
        return false
    end
    local event = { event = "output", category = category, output = data }
    if not utf8.len(data) then
        event.encoding = "base64"
        event.output = require("common.base64").encode(data)
    end
    self.emit(event)
    return true
end

local function processMessage(self, msg)
    if msg.type == "response" then
        return msg
    elseif msg.event == "stopped" then
        self.pendingStop = msg.body
    elseif msg.event == "output" then
        local data = msg.body.data
        if type(data) == "table" and data.event == "watch" then
            data.source, data.line = msg.body.source, msg.body.line
            self.emit(data)
            return
        end
        msg.body.event = "output"
        self.emit(msg.body)
    elseif msg.event == "breakpoint" then
        local changed = msg.body.breakpoint
        local bp = self.breakpoints[changed.id]
        if bp then
            bp.verified = changed.verified
            bp.line = changed.line or bp.requestedLine
            bp.message = changed.message
        end
        if not changed.verified then
            self.emit { event = "breakpoint", breakpoint = bp or changed }
        end
    end
end

function session:poll(timeout)
    if self.deadline and time.monotonic() >= self.deadline then
        self.timedOut = true
        error("Debugger timed out", 0)
    end
    local msg = self.socket.recvmsg()
    if msg then
        return processMessage(self, msg)
    end
    local running = self.process:is_running()
    local stdout = readOutput(self, "stdout")
    local stderr = readOutput(self, "stderr")
    -- A final event can span several socket reads after the process exits.
    -- Launch failures before initialize have no connected socket to drain.
    if not running and not stdout and not stderr and not self.connected then
        self.exitCode = assert(self.process:wait())
        error("Debuggee exited", 0)
    end
    self.socket.update((stdout or stderr) and 0 or timeout or 10)
end

function session:send(command, arguments)
    self.seq = self.seq + 1
    self.socket.sendmsg {
        type = "request",
        command = command,
        seq = self.seq,
        arguments = arguments,
    }
end

function session:request(command, arguments)
    self:send(command, arguments)
    while true do
        local response = self:poll()
        if response and response.request_seq == self.seq then
            if not response.success then
                error(response.message or (command .. " failed"), 0)
            end
            return response.body
        end
    end
end

function session:resume(command)
    self:request(command, { threadId = self.threadId })
    self.stop, self.frame, self.frames = nil, nil, nil
    self.references = {}
end

function session:waitForStop()
    while not self.pendingStop do
        -- Finish DAP requests normally, but abandon a cancelled client's
        -- wait before its command deadline can tear down a kept session.
        if self.sessionId and not self.clientConnected then
            error("Client disconnected", 0)
        end
        self:poll()
    end
    local stop = self.pendingStop
    self.pendingStop = nil
    self.threadId = stop.threadId
    self.references = {}
    self.frames = nil
    -- The worker resets frame and variable references on this exact request.
    self.frame = self:request("stackTrace", {
        threadId = self.threadId,
        startFrame = 0,
        levels = 1,
    }).stackFrames[1]
    stop.event = "stopped"
    self.stopId = self.stopId + 1
    stop.stopId = self.stopId
    self.stop = stop
    return self:status()
end

function session:status()
    if not self.stop then
        return { event = "running" }
    end
    local result = { frame = self.frame }
    for k, v in pairs(self.stop) do
        result[k] = v
    end
    return result
end

function session:stack()
    if not self.frames then
        self.frames = self:request("stackTrace", {
            threadId = self.threadId,
            startFrame = 0,
            levels = 100,
        }).stackFrames
    end
    return self.frames
end

-- The pinned bee.subprocess on Windows inserts a NUL after a quoted empty
-- argument. Restore empty strings in the target if more arguments follow.
local function processArgs(args, root)
    if require("bee.platform").os ~= "windows" then
        return args
    end
    local empty = {}
    for i = 1, #args.arg do
        if args.arg[i] == "" then
            empty[#empty + 1] = i
        end
    end
    if #empty == 0 or empty[1] == #args.arg then
        return args
    end
    local wrapper = (root / "script/frontend/cli/args.lua"):string()
    local argv = { args.program, table.concat(empty, ",") }
    for _, v in ipairs(args.arg) do
        argv[#argv + 1] = v == "" and " " or v
    end
    args.skipFiles = { wrapper }
    return setmetatable({ program = wrapper, arg = argv }, { __index = args })
end

function session:launch(args)
    require("frontend.platform_os").init(args)
    local root = sys.exe_path():parent_path():parent_path()
    local pid = sp.get_id()
    local name = "luadbg_" .. pid
    self.socket = socket("connect:@$tmp/" .. name)
    -- Keep the CLI's command stream and JSON output private. Reading the
    -- child's pipes also captures errors before debugger initialization.
    local process, err = factory.create_luaexe_in_console(processArgs(args, root), root, pid, {
        stdin = false,
        stdout = true,
        stderr = true,
    })
    if not process then
        error(err, 0)
    end
    self.process = process
    self.socketPath = fs.temp_directory_path() / name
    process.stdout:setvbuf "no"
    process.stderr:setvbuf "no"
    self:request("initialize", {
        adapterID = "lua",
        clientID = "lua-debug-cli",
        linesStartAt1 = true,
        columnsStartAt1 = true,
        pathFormat = "path",
    })
    self.connected = true
    self.socket.event_close(function() self.connected = false end)
    self:request("launch", args)
    self:request("setExceptionBreakpoints", { filters = { "native", "panic" } })
end

function session:close()
    local process = self.process
    if not process then
        if self.socket then
            self.socket.closeall()
        end
        return
    end
    if not self.exitCode then
        if self.threadId and not self.timedOut and process:is_running() then
            self:send("disconnect", { terminateDebuggee = true })
            local deadline = time.monotonic() + 200
            while process:is_running() and time.monotonic() < deadline do
                self.socket.update(10)
            end
        end
        if process:is_running() then
            process:kill(9)
        end
        process:wait()
    end
    self.socket.closeall()
    require("bee.filesystem.try").remove(self.socketPath)
end

return function(emit)
    return setmetatable({ seq = 0, stopId = 0, breakpoints = {}, emit = emit }, session)
end
