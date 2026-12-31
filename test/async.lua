-- Run from the repository root with the published debugger's bee modules.
-- publish/bin/lua-debug -e "dofile 'test/async.lua'; os.exit(0, true)"
local channel = require 'bee.channel'
local fs = require 'bee.filesystem'
local socket = require 'bee.socket'
local time = require 'bee.time'
local net = require 'common.net'
local open = require 'common.socket'
local protocol = require 'common.protocol'

local inbox = channel.create("test.async")
local wait = net.watch(inbox)

local function await(f)
    local deadline = time.monotonic() + 5000
    repeat
        local result = f()
        if result then
            return result
        end
        wait(20)
    until time.monotonic() >= deadline
    error("Timed out waiting for debugger I/O", 2)
end

local function stdioPackets()
    local sp = require 'bee.subprocess'
    local stdio = require 'frontend.stdio'
    local first = protocol.send({ seq = 101 }, {})
    local second = protocol.send({ seq = 102 }, {})
    -- The last byte of the first packet arrives together with the second.
    local chunks = { first:sub(1, -2), false, first:sub(-1) .. second, false }
    local read = sp.read
    sp.read = function() return table.remove(chunks, 1) end
    assert(not stdio.recvmsg())
    assert(not stdio.recvmsg())
    assert(stdio.recvmsg().seq == 101)
    assert(stdio.recvmsg().seq == 102)
    sp.read = read
end

local function address(protocol, host)
    local fd <close> = assert(socket.create(protocol))
    assert(fd:bind(host, 0))
    local _, port = fd:info("socket"):value()
    return (protocol == "tcp" and "%s:%d" or "[%s]:%d"):format(host, port)
end

-- Exercise both public adapter entry points, including the first framed reply.
local function dap(port)
    local sp = require 'bee.subprocess'
    local child <close> = assert(sp.spawn {
        require("bee.sys").exe_path(), "dap", port,
        stdin = true, stdout = true, hideWindow = true,
    })
    local request = { type = "request", seq = 1, command = "initialize", arguments = { adapterID = "lua" } }
    local ok, err = pcall(function()
        local reply
        if port then
            local client = open("connect:127.0.0.1:" .. port)
            client.sendmsg(request)
            reply = await(client.recvmsg)
            client.closeall()
        else
            child.stdin:write(protocol.send(request, {}))
            child.stdin:flush()
            local state = {}
            reply = await(function()
                return protocol.recv(sp.read(child.stdout), state)
            end)
        end
        assert(reply.success and reply.command == "initialize" and reply.request_seq == 1)
    end)
    if child:is_running() then child:kill(9) end
    child:wait()
    assert(ok, err)
end

local function exchange(server, client)
    -- Both launch directions queue messages before the handshake completes.
    client.sendmsg { seq = 1 }
    server.sendmsg { seq = 2 }
    assert(await(server.recvmsg).seq == 1)
    assert(await(client.recvmsg).seq == 2)

    -- Cross buffer boundaries and append messages while the first write is pending.
    local payload = ("abcdefgh"):rep(32769)
    client.sendmsg { seq = 3, payload = payload }
    for i = 4, 100 do
        client.sendmsg { seq = i }
    end
    local msg = await(server.recvmsg)
    assert(msg.seq == 3 and msg.payload == payload)
    for i = 4, 100 do
        assert(await(server.recvmsg).seq == i)
    end
end

local function tcp(addr)
    local server = open("listen:" .. addr)
    local closed = 0
    server.event_close(function()
        closed = closed + 1
    end)
    local client = open("connect:" .. addr)
    exchange(server, client)

    -- Reject a concurrent client without disturbing the current session.
    local extra = open("connect:" .. addr)
    local rejected = false
    extra.event_close(function()
        rejected = true
    end)
    await(function() return rejected end)
    extra.closeall()
    client.sendmsg { event = "terminated" }
    client.closeall()
    assert(await(server.recvmsg).event == "terminated")
    await(function() return closed == 1 end)

    -- The same listener can accept a new session after a disconnect.
    local nextClient = open("connect:" .. addr)
    exchange(server, nextClient)
    server.closeall()
    assert(closed == 2)
    nextClient.closeall()
end

local function unix()
    local name = "luadbg_test_" .. require("bee.subprocess").get_id()
    local addr = "@$tmp/" .. name
    local cancelled = open("connect:" .. addr)
    cancelled.closeall()
    local client = open("connect:" .. addr)
    for _ = 1, 5 do
        wait(10)
    end
    local clients = {}
    local server = open("listen:" .. addr, function(peer)
        clients[#clients + 1] = peer
    end)
    local first = await(function() return clients[1] end)
    exchange(first, client)
    -- Each CLI connection has independent framing and can outlive its peers.
    local nextClient = open("connect:" .. addr)
    local second = await(function() return clients[2] end)
    nextClient.sendmsg { seq = 102 }
    client.sendmsg { seq = 101 }
    assert(await(second.recvmsg).seq == 102)
    assert(await(first.recvmsg).seq == 101)
    client.closeall()
    first.closeall()
    second.sendmsg { seq = 103 }
    assert(await(nextClient.recvmsg).seq == 103)
    nextClient.closeall()
    second.closeall()
    server.closeall()
    fs.remove(fs.temp_directory_path() / name)
end

local function halfClose()
    local listener <close> = assert(socket.create "tcp")
    assert(listener:bind("127.0.0.1", 0))
    assert(listener:listen())
    local _, port = listener:info("socket"):value()
    local client = open("connect:127.0.0.1:" .. port)
    local peer <close> = await(function() return listener:accept() end)
    local request = protocol.send({ seq = 1 }, {})
    assert(peer:send(request:sub(1, 7)) == 7)
    wait(20)
    assert(not client.recvmsg())
    assert(peer:send(request:sub(8)) == #request - 7)
    assert(await(client.recvmsg).seq == 1)

    local response = { body = ("x"):rep(256 * 1024) }
    client.sendmsg(response)
    assert(peer:shutdown("w"))
    local stat = {}
    local reply = await(function()
        local data = peer:recv(65536)
        assert(data ~= nil, "EOF before complete reply")
        if data then
            return protocol.recv(data, stat)
        end
    end)
    assert(reply.body == response.body)
    client.closeall()
end

-- A lost connection at a breakpoint must release the worker's blocking wait.
local function dropWhileStopped()
    local factory = require 'frontend.debuger_factory'
    local root = fs.absolute(fs.path "publish")
    local addr = address("tcp", "127.0.0.1")
    local client = open("listen:" .. addr)
    local args = {
        request = "attach",
        luaVersion = "lua55",
        program = fs.absolute(fs.path "test/cli/target.lua"):string(),
        cwd = fs.current_path():string(),
        sourceCoding = "utf8",
        stopOnEntry = true,
        outputCapture = {},
    }
    local child <close> = assert(factory.create_luaexe_in_console(args, root, "c:" .. addr, {
        stdout = true,
        stderr = true,
    }))
    local ok, err = pcall(function()
        client.sendmsg { type = "request", command = "initialize", seq = 1, arguments = { adapterID = "lua" } }
        client.sendmsg { type = "request", command = "attach", seq = 2, arguments = args }
        client.sendmsg { type = "request", command = "configurationDone", seq = 3, arguments = {} }
        repeat
            local msg = await(client.recvmsg)
            assert(msg.success ~= false, msg.message)
        until msg.event == "stopped"
        client.closeall()
        await(function() return not child:is_running() end)
    end)
    if child:is_running() then
        child:kill(9)
    end
    local code = child:wait()
    assert(ok, err)
    assert(code == 0 and child.stdout:read("a"):find("42", 1, true))
end

for _ = 1, 5 do
    wait(0)
end
for i = 1, 3 do
    inbox:push(i)
    inbox:push(-i)
    wait(1000)
    local ok, value = inbox:pop()
    assert(ok and value == i)
    ok, value = inbox:pop()
    assert(ok and value == -i)
    assert(not inbox:pop())
end
stdioPackets()
dap()
dap(address("tcp", "127.0.0.1"):match(":(%d+)$"))
unix()
tcp(address("tcp", "127.0.0.1"))
tcp(address("tcp6", "::1"))
halfClose()
dropWhileStopped()
net.loop:stop()
channel.destroy("test.async")
print("Async debugger transport passed")
