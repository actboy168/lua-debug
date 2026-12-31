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
    local deadline = time.monotonic() + (opts.timeout or 10000) + 2000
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
        elseif closed or not ready and (time.monotonic() >= deadline or process and not process:is_running()) then
            break
        else
            -- Once connected, the host owns each command's deadline.
            client.update(ready and -1 or 100)
        end
    end
    client.closeall()
    error("Session unavailable: " .. id, 0)
end

function host.serve(run, id)
    if not id or #id ~= 16 or not id:match("^[a-f0-9]+$") then return 2 end
    local s = newSession()
    s.sessionId = id
    local listener
    local clients, waiting = {}, {}
    local idle = 5000
    local deadline = time.monotonic() + idle

    local function accept(client)
        clients[client] = true
        client.event_close(function()
            clients[client] = nil
            if s.client == client then s.client = nil end
            if waiting[client] then
                waiting[client] = nil
                deadline = time.monotonic() + idle
            end
        end)
    end

    -- Suspend only between commands. DAP requests still run one at a time.
    function s.beforeCommand(wait, timeout)
        if s.stop or s.pendingStop then
            -- Deliver the stop to every waiter before a batch can resume or quit.
            if next(waiting) then return coroutine.yield() end
        elseif wait then
            waiting[s.client] = timeout and time.monotonic() + timeout or math.huge
            return coroutine.yield()
        end
    end

    -- Drain output and events during 'run' even without a client.
    local pending, bytes, dropped = {}, 0, 0
    function s.emit(msg)
        local size = #(msg.output or "") + #(msg.oldValue or "") + #(msg.newValue or "")
            + #(msg.breakpoint and msg.breakpoint.message or "")
        if s.client then
            s.client.sendmsg(msg)
        elseif msg.command then
            -- A disconnected client's reply does not belong to the next one.
            return
        elseif next(waiting) then
            for client in pairs(waiting) do client.sendmsg(msg) end
        elseif #pending < 256 and bytes + size <= 65536 then
            pending[#pending + 1] = msg
            bytes = bytes + size
        else
            dropped = dropped + 1
        end
    end

    local function dispatch(client, ...)
        waiting[client] = nil
        s.client = client
        local code, close = client.run(...)
        s.deadline = nil
        deadline = time.monotonic() + idle
        if s.client then
            s.client = nil
            if code then
                client.run = nil
                client.sendmsg { done = code }
            end
        end
        return close
    end

    local function step()
        local now = time.monotonic()
        local wake = next(waiting) and math.huge or deadline
        for client, expires in pairs(waiting) do
            if s.pendingStop or s.stop or s.finished then
                return dispatch(client)
            elseif now >= expires then
                return dispatch(client, { success = false, message = "Debugger timed out" }, 124)
            end
            wake = math.min(wake, expires)
        end
        if now >= wake then return true end
        for client in pairs(clients) do
            if client.run and not waiting[client] then
                return dispatch(client)
            end
            local req = client.recvmsg()
            if req and req.hello then
                client.sendmsg { ready = true }
                return
            elseif req then
                if not s.socket then
                    assert(req.args and req.keep)
                    idle = req.idleTimeout or 600000
                else
                    req.args = nil
                end
                for _, msg in ipairs(pending) do client.sendmsg(msg) end
                if dropped > 0 then client.sendmsg { event = "outputTruncated", droppedEvents = dropped } end
                pending, bytes, dropped = {}, 0, 0
                client.run = coroutine.wrap(run)
                return dispatch(client, s, req)
            end
        end
        local timeout = math.min(1000, wake - now)
        if not s.socket or s.finished then
            listener.update(timeout)
        else
            -- The CLI sockets and the DAP socket share the bee.async loop.
            if s.process and not (s.stop or s.pendingStop) then timeout = math.min(timeout, 10) end
            local ok, err = pcall(s.poll, s, timeout)
            if not ok and not s.finished then error(err, 0) end
        end
    end

    local dir = directory(id)
    assert(fs.create_directory(dir))
    local path = dir / "socket"
    local ok = pcall(function()
        if platform.os ~= "windows" then
            fs.permissions(dir, 0x1c0) -- 0700
        end
        listener = socket("listen:@" .. path:string(), accept)
        while not step() do end
        for client in pairs(clients) do
            if client.run then
                dispatch(client, { success = true, event = "terminated" }, 0)
            end
        end
    end)
    if listener then listener.closeall() end
    for client in pairs(clients) do client.closeall() end
    try.remove(path)
    try.remove(dir)
    s:close()
    return ok and 0 or 1
end

return host
