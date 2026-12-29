local net = require 'common.net'
local proto = require 'common.protocol'
local async = require 'bee.async'
local socket = require 'bee.socket'
local time = require 'bee.time'
local fs = require 'bee.filesystem'
local platform = require 'bee.platform'

local loop = net.loop

local function parseAddress(param)
    local mode, address = param:match "^([a-z]+):(.*)"
    if mode ~= "connect" and mode ~= "listen" then
        error "Invalid socket mode."
    end
    if address:sub(1, 1) == '@' then
        local path = address:sub(2):gsub("%$tmp", function()
            return (fs.temp_directory_path():string():gsub("([/\\])$", ""))
        end)
        return mode, "unix", socket.endpoint("unix", path), path
    end
    local ipv4, port = address:match("(%d+%.%d+%.%d+%.%d+):(%d+)")
    if ipv4 then
        return mode, "tcp", socket.endpoint("hostname", ipv4, tonumber(port))
    end
    local ipv6, port = address:match("%[([%d:a-fA-F]+)%]:(%d+)")
    if ipv6 then
        return mode, "tcp6", socket.endpoint("hostname", ipv6, tonumber(port))
    end
    error "Invalid address."
end

local function close(fd)
    loop:cancel(fd)
    fd:close()
end

return function(param, options)
    local mode, protocol, endpoint, path = parseAddress(param)
    assert(endpoint, "Invalid address.")
    local sequential = options and options.sequential
    local listener, pending, session, accept
    local reader, writer
    local input = ""
    local output = {}
    local stat = {}
    local closefunc = function() end
    local m = { update = net.update }

    local function disconnect()
        close(session)
        session, reader, writer = nil, nil, nil
        input = ""
        stat = { debug = stat.debug }
        closefunc()
        -- For short-lived CLI clients a new connection can arrive before
        -- the previous close is delivered. Leave it in the listen backlog.
        if sequential and listener then
            assert(loop:submit_accept(listener, accept))
        end
    end

    local function connected(fd)
        local function complete(op, status)
            -- A cancelled operation may finish after the next client connects.
            if session ~= fd then
                return
            end
            if op == async.OP_WRITE then
                if status ~= async.SUCCESS or not reader then
                    disconnect()
                end
            elseif status == async.SUCCESS then
                input = input .. reader:read()
                if not reader:submit() then
                    disconnect()
                end
            elseif status == async.CLOSE and writer:buffered() > 0 then
                -- Finish queued replies after the peer shuts down its write side.
                reader = nil
            else
                disconnect()
            end
        end
        session = fd
        reader = loop:readbuf(fd, 65536, complete)
        writer = loop:writebuf(fd, complete)
        if not reader:submit() then
            disconnect()
            return
        end
        if #output > 0 then
            for _, data in ipairs(output) do
                writer:write(data)
            end
            output = {}
            if not writer:submit() then
                disconnect()
            end
        end
    end

    accept = function(_, status, fd)
        if listener and (not sequential or status ~= async.SUCCESS) then
            assert(loop:submit_accept(listener, accept))
        end
        if status == async.SUCCESS then
            if listener and not session then
                connected(fd)
            else
                fd:close()
            end
        end
    end

    local function connect()
        local fd = assert(socket.create(protocol))
        assert(loop:associate(fd))
        pending = fd
        local function finish(_, status)
            if pending ~= fd then
                return
            end
            pending = nil
            if status == async.SUCCESS then
                connected(fd)
            else
                close(fd)
                net.retry(connect)
            end
        end
        if not loop:submit_connect(fd, endpoint, finish) then
            finish(nil, async.ERROR)
        end
    end

    if mode == "connect" then
        connect()
    else
        listener = assert(socket.create(protocol))
        if path then
            fs.remove(path)
        end
        if platform.os ~= "windows" then
            assert(listener:option("reuseaddr", 1))
        end
        assert(listener:bind(endpoint))
        assert(listener:listen())
        assert(loop:associate(listener))
        assert(loop:submit_accept(listener, accept))
    end

    function m.event_close(f)
        closefunc = f
    end

    function m.debug(v)
        stat.debug = v
    end

    function m.sendmsg(pkg)
        local data = proto.send(pkg, stat)
        if not session then
            output[#output + 1] = data
            return
        end
        writer:write(data)
        -- false means an in-flight write will drain the rest of the queue.
        if writer:submit() == nil then
            disconnect()
        end
    end

    function m.recvmsg()
        local data = input
        input = ""
        return proto.recv(data, stat)
    end

    function m.closeall()
        net.cancel_retry(connect)
        if pending then
            close(pending)
            pending = nil
        end
        if listener then
            close(listener)
            listener = nil
        end
        -- Give final DAP events a chance to flush even if the peer stops reading.
        local deadline = time.monotonic() + 300
        while writer and writer:buffered() > 0 do
            local remaining = deadline - time.monotonic()
            if remaining <= 0 then
                break
            end
            net.update(remaining)
        end
        if session then
            disconnect()
        end
    end
    return m
end
