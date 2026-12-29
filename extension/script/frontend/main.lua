local sys = require 'bee.sys'
local socket = require 'common.socket'
local proxy = require 'frontend.proxy'
WORKDIR = sys.exe_path():parent_path():parent_path()

local function run(port)
    local client = port and socket("listen:127.0.0.1:" .. port) or require 'frontend.stdio'
    proxy.init(client)

    while true do
        proxy.update()
    end
end

local log = require 'common.log'
log.root = (WORKDIR / "script"):string()
log.file = (WORKDIR / "client.log"):string()

return function(port)
    local ok, errmsg = xpcall(run, debug.traceback, port)
    if not ok then
        log.error(errmsg)
        return 1
    end
    return 0
end
