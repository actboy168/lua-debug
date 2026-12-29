local fs = require 'bee.filesystem'
local try = require 'bee.filesystem.try'
local sp = require 'bee.subprocess'
local platform = require 'bee.platform'
local time = require 'bee.time'
local socket = require 'common.socket'
local newSession = require 'frontend.cli.session'

local host = {}

local function directory(id)
    return fs.temp_directory_path() / ("luacli_" .. id)
end

local function start(id)
    local args = {
        require("bee.sys").exe_path(), "--host", id,
        detached = true, hideWindow = true,
    }
    -- On Windows any redirection enables handle inheritance, which keeps the
    -- calling shell's output pipe open until the debugger exits.
    if platform.os ~= "windows" then
        args.stdin, args.stdout, args.stderr = false, false, false
        -- The launcher exits immediately. On POSIX bee warns on collection
        -- of any live child, including one intentionally left running.
        warn("@off")
    end
    return assert(sp.spawn(args))
end

function host.client(opts, emit)
    local id = opts.sessionId or ("%016x"):format(math.random(0))
    local dir = directory(id)
    if not opts.keep and not fs.is_directory(dir) then error("Session not found: " .. id, 0) end
    local process <close> = opts.keep and start(id)
    local client = socket("connect:@" .. (dir / "socket"):string())
    local ready, closed = false, false
    client.event_close(function() closed = true end)
    -- A queued client can be cancelled before the host accepts it. Send
    -- commands only after the host is ready for this particular connection.
    client.sendmsg { hello = true }
    local deadline = time.monotonic() + opts.timeout + 2000
    while true do
        local msg = client.recvmsg()
        if msg then
            if msg.ready then
                -- The socket can still hold output after the host exits.
                ready = true
                client.sendmsg(opts)
            elseif msg.done then
                client.closeall()
                return msg.done
            else
                emit(msg)
            end
            deadline = time.monotonic() + opts.timeout + 2000
        elseif closed or time.monotonic() >= deadline or (not ready and process and not process:is_running()) then
            break
        else
            client.update(100)
        end
    end
    client.closeall()
    error("Session unavailable: " .. id, 0)
end

local function serve(s, listener, run)
    local idle
    local deadline = time.monotonic() + 5000
    listener.event_close(function() s.clientConnected = false end)

    -- Drain output and events during 'run' even without a client.
    local pending, bytes, dropped = {}, 0, 0
    function s.emit(msg)
        local size = #(msg.output or "") + #(msg.oldValue or "") + #(msg.newValue or "")
            + #(msg.breakpoint and msg.breakpoint.message or "")
        if s.clientConnected then
            listener.sendmsg(msg)
        elseif msg.command then
            -- A disconnected client's reply does not belong to the next one.
            return
        elseif #pending < 256 and bytes + size <= 65536 then
            pending[#pending + 1] = msg
            bytes = bytes + size
        else
            dropped = dropped + 1
        end
    end

    while time.monotonic() < deadline do
        local req = listener.recvmsg()
        if req and req.hello then
            listener.sendmsg { ready = true }
        elseif req then
            s.clientConnected = true
            for _, msg in ipairs(pending) do listener.sendmsg(msg) end
            if dropped > 0 then listener.sendmsg { event = "outputTruncated", droppedEvents = dropped } end
            pending, bytes, dropped = {}, 0, 0
            if not s.socket then
                assert(req.args and req.keep)
                idle = req.idleTimeout or 600000
            else
                req.args = nil
            end
            local code, close = run(s, req)
            s.deadline = nil
            if s.clientConnected then listener.sendmsg { done = code } end
            s.clientConnected = false
            if close then return end
            deadline = time.monotonic() + idle
        else
            local timeout = math.min(1000, math.max(0, deadline - time.monotonic()))
            if not s.socket or s.finished then
                listener.update(timeout)
            else
                -- The CLI socket and the DAP socket share the bee.async loop.
                local ok, err = pcall(s.poll, s, (not s.process or s.stop or s.pendingStop) and timeout or 10)
                if not ok and not s.finished then error(err, 0) end
            end
        end
    end
end

function host.serve(run, id)
    if not id or #id ~= 16 or not id:match("^[a-f0-9]+$") then return 2 end
    local s = newSession()
    s.sessionId = id
    local dir = directory(s.sessionId)
    assert(fs.create_directory(dir))
    local path = dir / "socket"
    local listener
    local ok = pcall(function()
        if platform.os ~= "windows" then
            fs.permissions(dir, 0x1c0) -- 0700
        end
        listener = socket("listen:@" .. path:string(), { sequential = true })
        serve(s, listener, run)
    end)
    if listener then listener.closeall() end
    try.remove(path)
    try.remove(dir)
    s:close()
    return ok and 0 or 1
end

return host
