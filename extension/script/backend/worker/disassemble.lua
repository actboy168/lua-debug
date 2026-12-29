-- shared disassembly logic, version dispatch
-- version is always 53/54/55 (luaver.LUAVERSION format)

local lineinfo = require 'backend.worker.lineinfo'
local modules = {}

local function get_module(version)
    local v = version
    if not modules[v] then
        if v == 53 then
            modules[v] = require "backend.worker.disassemble.lua53"
        elseif v == 54 then
            modules[v] = require "backend.worker.disassemble.lua54"
        elseif v == 55 then
            modules[v] = require "backend.worker.disassemble.lua55"
        end
    end
    return modules[v]
end

local function disassemble_function(func, version)
    local mod = get_module(version)
    if not mod then
        return {}
    end
    local instructions = {}
    if not func.code or #func.code == 0 then
        return instructions
    end

    local line = func.linedefined
    local extra_arg = mod.precompute(func)

    for i = 1, #func.code do
        local inst = func.code[i]
        local d = mod.decode(inst)
        local pc = i - 1
        local opName = mod.OPCODES[d.op + 1] or ("UNKNOWN_%d"):format(d.op)
        local operands = mod.format(d)
        local cmt = mod.comment(opName, d, func, pc, extra_arg[pc])
        line = lineinfo.nextline(func, i, line)
        local hint = nil
        if opName == "EXTRAARG" or opName == "VARARGPREP" then
            hint = "invalid"
        end
        local r = {
            pc = pc,
            opName = opName,
            operands = operands,
            comment = cmt,
            line = line,
            address = ("0x%08X"):format(pc),
            instructionBytes = ("%08X"):format(inst & 0xFFFFFFFF),
        }
        if hint then
            r.presentationHint = hint
        end
        if mod.symbol then
            local s = mod.symbol(func, pc, d)
            if s then r.symbol = s end
        end
        instructions[#instructions + 1] = r
    end
    return instructions
end

return {
    get_module = get_module,
    disassemble_function = disassemble_function,
}
