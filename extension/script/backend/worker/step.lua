local rdebug = require 'luadebug.visitor'
local hookmgr = require 'luadebug.hookmgr'
local disassemble = require 'backend.worker.disassemble'
local lineinfo = require 'backend.worker.lineinfo'
local luaver = require 'backend.worker.luaver'
local source = require 'backend.worker.source'

local step = {}
local nextId = 0

-- Find the instruction that loaded the callee, without evaluating the expression.
local function callName(mod, proto, frame, pc, register)
    for i = pc, 1, -1 do
        local d = mod.decode(proto.code[i])
        if d.A == register then
            local op = mod.OPCODES[d.op + 1]
            if op == 'MOVE' then
                return rdebug.getlocal(0, d.B + 1)
            elseif op == 'GETUPVAL' then
                return rdebug.getupvalue(frame.func, d.B + 1)
            elseif luaver.LUAVERSION == 53 then
                if (op == 'GETTABUP' or op == 'GETTABLE' or op == 'SELF') and d.C >= 256 then
                    return proto.k[(d.C & 0xFF) + 1]
                end
            elseif op == 'GETTABUP' or op == 'GETFIELD' or (op == 'SELF' and (luaver.LUAVERSION == 55 or d.k == 1)) then
                return proto.k[d.C + 1]
            end
            break
        end
    end
end

function step.targets(threadId)
    local result = { list = {}, pcs = {} }
    local mod = disassemble.get_module(luaver.LUAVERSION)
    if not mod or not rdebug.currentpc then return result end
    local pc = rdebug.currentpc(0)
    local frame = rdebug.getinfo(0, 'Slf', {})
    if pc < 0 or not frame or frame.currentline <= 0 then return result end
    local src = source.create(frame.source)
    if not source.valid(src) then return result end
    local proto, ptr = rdebug.dumpproto(0)
    if not proto then return result end
    result.proto, result.previous = ptr, pc
    local line = source.line(src, frame.currentline)
    local names = {}
    for i = pc + 1, #proto.code do
        if i > pc + 1 and lineinfo.nextline(proto, i, frame.currentline) ~= frame.currentline then
            break
        end
        local d = mod.decode(proto.code[i])
        local op = mod.OPCODES[d.op + 1]
        if op == 'CALL' or op == 'TAILCALL' then
            local name = callName(mod, proto, frame, i - 1, d.A)
            if type(name) ~= 'string' or name == '' or name:sub(1, 1) == '(' then
                name = 'call'
            end
            names[name] = (names[name] or 0) + 1
            local label = names[name] == 1 and name or ('%s (%d)'):format(name, names[name])
            nextId = (nextId + 1) & 0xFFFFFF
            local id = (threadId << 24) | nextId
            result.pcs[id] = i - 1
            result.list[#result.list + 1] = { id = id, label = label, line = line }
        end
        result.last = i - 1
    end
    return result
end

-- Step over earlier calls. Only the selected CALL may enter a new frame.
function step.advance(target, proto, pc)
    if proto ~= target.proto or pc <= target.previous then
        return false
    end
    target.previous = pc
    if pc < target.pc then
        return true
    elseif pc == target.pc then
        hookmgr.step_in(true)
        return true
    elseif not target.instruction and pc <= target.last then
        -- A short circuit skipped the call, or the callee returned from C.
        hookmgr.step_over(false)
        return true
    end
    return false
end

return step
