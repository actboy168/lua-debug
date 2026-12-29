local subprocess = require 'bee.subprocess'
local platform = require 'bee.platform'
local proto = require 'common.protocol'
local STDIN = io.stdin
local STDOUT = io.stdout
if platform.os == "windows" then
    local windows = require 'bee.windows'
    windows.filemode(STDOUT, 'b')
end
STDOUT:setvbuf 'no'

local m = {}
local stat = {}
function m.debug(v)
    stat.debug = v
end
function m.sendmsg(pkg)
    STDOUT:write(proto.send(pkg, stat))
end
function m.recvmsg()
    return proto.recv(subprocess.read(STDIN, 65536), stat)
end

return m
