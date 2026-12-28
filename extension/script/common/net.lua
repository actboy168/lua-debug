local async = require 'bee.async'
local time = require 'bee.time'

-- The frontend can have both a TCP client and a debuggee on the same loop.
local loop = assert(async.create())
local retries = {}
local net = { loop = loop }

function net.retry(connect)
    retries[connect] = time.monotonic() + 10
end

function net.cancel_retry(connect)
    retries[connect] = nil
end

function net.update(timeout)
    if next(retries) then
        local now = time.monotonic()
        -- A failed submission can schedule the same connection again.
        local pending = retries
        retries = {}
        for connect, deadline in pairs(pending) do
            if now >= deadline then
                connect()
            else
                retries[connect] = deadline
            end
        end
        for _, deadline in pairs(retries) do
            local delay = deadline - now
            if timeout < 0 or delay < timeout then
                timeout = delay
            end
        end
    end
    for op, callback, status, result, code in loop:wait(timeout) do
        callback(op, status, result, code)
    end
end

-- A poll is one-shot. A timeout or another socket's completion leaves it armed.
function net.watch(channel)
    local fd = channel:fd()
    assert(loop:associate(fd))
    local armed = false
    local function ready(_, status, _, code)
        armed = false
        assert(status == async.SUCCESS, code)
    end
    return function(timeout)
        if not armed then
            assert(loop:submit_poll(fd, ready))
            armed = true
        end
        net.update(timeout)
    end
end

return net
