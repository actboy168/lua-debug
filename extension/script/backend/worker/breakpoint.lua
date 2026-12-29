local rdebug = require 'luadebug.visitor'
local fs = require 'backend.worker.filesystem'
local source = require 'backend.worker.source'
local eval = require 'backend.worker.eval'
local ev = require 'backend.event'
local hookmgr = require 'luadebug.hookmgr'
local lineinfo = require 'backend.worker.lineinfo'
local stdout = require 'backend.worker.stdout'

local currentactive = {}
local waitverify = {}
local info = {}
local instbreakpoints = {}  -- {[proto] = {[pc] = bp}}
local protosById = {}       -- {["{ld}_{lld}_{srcId}"] = proto}
local waitinstbp = {}       -- {[funcId] = {[pc] = bp}}
local m = {}
local enable = false

local function updateHook(refresh)
    local needed = next(currentactive) ~= nil or next(waitverify) ~= nil
        or next(instbreakpoints) ~= nil or next(waitinstbp) ~= nil
    if enable ~= needed or (needed and refresh) then
        enable = needed
        hookmgr.break_open(needed)
    end
end

local function hasActiveBreakpoint(bps, activeline)
    if activeline then
        for line in pairs(bps) do
            if activeline[line] then
                return true
            end
        end
    end
    return false
end

local function bpClientKey(src)
    if src.sourceReference then
        return src.sourceReference
    end
    return fs.path_native(fs.path_normalize(src.path))
end

local function bpKey(src)
    -- The line hook looks up the same source for every iteration of a loop.
    if not src.bpKey then
        local key = bpClientKey(src)
        src.bpKey = src.startline and (key..":"..src.startline) or key
    end
    return src.bpKey
end

local function updateBreakpoint(src, breakpoints)
    local bpkey = bpKey(src)
    local bps
    if breakpoints == nil then
        bps = currentactive[bpkey]
        if not bps then
            return
        end
    else
        bps = {}
        for _, bp in ipairs(breakpoints) do
            if bp.source == src then
                local list = bps[bp.line] or {}
                list[#list + 1] = bp
                bps[bp.line] = list
            end
        end
    end
    if next(bps) == nil then
        currentactive[bpkey] = nil
        for proto in pairs(src.protos) do
            if not instbreakpoints[proto] then
                hookmgr.break_del(proto)
            end
        end
    else
        currentactive[bpkey] = bps
        local lineinfo = src.lineinfo
        if lineinfo then
            for proto, key in pairs(src.protos) do
                if hasActiveBreakpoint(bps, lineinfo[key]) then
                    hookmgr.break_add(proto)
                elseif not instbreakpoints[proto] then
                    hookmgr.break_del(proto)
                end
            end
        else
            for proto in pairs(src.protos) do
                hookmgr.break_add(proto)
            end
        end
    end
    updateHook()
end

local function NormalizeErrorMessage(what, err)
    local message = (err or "Non-string error"):gsub("^:%d+: ", ""):gsub("^%(EVAL%):%d+: ", "")
    return ("%s: %s."):format(what, message)
end

local function setBreakPointUnverified(bp, errmsg)
    bp.unverified = true
    ev.emit('breakpoint', 'changed', {
        id = bp.id,
        message = errmsg,
        verified = false,
    })
end

function m.conditionError(bp)
    if bp.condition then
        local ok, err = eval.verify(bp.condition)
        if not ok then
            return NormalizeErrorMessage("Condition Error", err)
        end
    end
    if bp.hitCondition then
        local ok, err = eval.verify('0 '..bp.hitCondition)
        if not ok then
            return NormalizeErrorMessage("HitCondition Error", err)
        end
    end
end

local function valid(bp)
    local err = m.conditionError(bp)
    if err then
        setBreakPointUnverified(bp, err)
        return false
    end
    return true
end

local function verifyBreakpoint(breakpoints)
    for _, bp in ipairs(breakpoints) do
        if not valid(bp) then
            goto continue
        end
        bp.realLine = bp.line
        bp.statHit = 0
        if bp.logMessage then
            local n = 0
            bp.statLog = {}
            bp.statLog[1] = bp.logMessage:gsub('%b{}', function(str)
                n = n + 1
                local key = ('{%d}'):format(n)
                bp.statLog[key] = str:sub(2, -2)
                return key
            end)
            bp.statLog[1] = bp.statLog[1]..'\n'
        end
        ::continue::
    end
end

local function verifyBreakpointByLineInfo(src, breakpoints)
    for _, bp in ipairs(breakpoints) do
        if not bp.unverified then
            local line = src.lineinfo[bp.realLine]
            if line then
                if bp.source ~= src or bp.line ~= line then
                    bp.source = src
                    bp.line = line
                    bp.verified = true
                    ev.emit('breakpoint', 'changed', {
                        id = bp.id,
                        line = line,
                        verified = true,
                    })
                end
            elseif not src.startline and src.lineinfo["0-0"] then
                setBreakPointUnverified(bp, "The breakpoint didn't hit a valid line.")
            end
        end
    end
end

function m.find(src, currentline)
    if not enable then return end
    local currentBP = currentactive[bpKey(src)]
    if not currentBP then
        hookmgr.break_closeline()
        return
    end
    return currentBP[currentline]
end

-- Read the line tables while the function is on the target stack.
function m.cacheLineInfo(src, level, key)
    if src.lineinfo and (src.lineinfo["0-0"] or src.lineinfo[key]) then
        return
    end
    local protos = rdebug.lineinfo(level)
    if protos then
        src.lineinfo = src.lineinfo or {}
        lineinfo.collect(protos, src.startline, src.lineinfo)
    end
end

local function applyBreakpoints(src, breakpoints)
    if not src.lineinfo then
        return
    end
    if not src.startline and src.lineinfo["0-0"] then
        waitverify[bpClientKey(src)] = nil
    end
    verifyBreakpointByLineInfo(src, breakpoints)
    updateBreakpoint(src, breakpoints)
end

function m.set_bp(clientsrc, breakpoints)
    verifyBreakpoint(breakpoints)
    waitverify[bpClientKey(clientsrc)] = #breakpoints > 0 and breakpoints or nil
    for _, src in ipairs(source.c2s(clientsrc) or {}) do
        applyBreakpoints(src, breakpoints)
    end
    -- The paused function may now need a line hook even if hooks were on.
    updateHook(true)
end

local function evalCondition(bp, kind, expression, level, symbol)
    local ok, res = eval.eval(expression, level, symbol)
    local err = bp.conditionError
    if ok then
        -- A successful condition cannot clear an error in the hit count check.
        if not err or err.kind ~= kind then return res end
        bp.conditionError = nil
    else
        if err and err.kind == kind and err.value == res then return false end
        bp.conditionError = { kind = kind, value = res }
    end
    ev.emit('breakpoint', 'changed', {
        id = bp.id,
        line = bp.line,
        verified = true,
        message = not ok and NormalizeErrorMessage(kind, res) or nil,
    })
    return ok and res
end

function m.exec(bp)
    if bp.condition and not evalCondition(bp, "Condition Error", bp.condition) then
        return false
    end
    bp.statHit = bp.statHit + 1
    if bp.hitCondition and evalCondition(bp, "HitCondition Error", bp.statHit..' '..bp.hitCondition) ~= true then
        return false
    end
    if bp.statLog then
        local res = bp.statLog[1]:gsub('{%d+}', function(key)
            local info = bp.statLog[key]
            if not info then
                return key
            end
            local ok, res = eval.eval(info)
            if not ok then
                return '{'..info..'}'
            end
            return tostring(res)
        end)
        rdebug.getinfo(0, "Sl", info)
        stdout(res, info)
        return false
    end
    return true
end

function m.newproto(proto, src, key, level)
    m.cacheLineInfo(src, level, key)
    src.protos[proto] = key
    if rdebug.currentpc then
        local funcId = key .. "_" .. bpClientKey(src)
        protosById[funcId] = proto
        local pending = waitinstbp[funcId]
        if pending then
            waitinstbp[funcId] = nil
            for pc, bp in pairs(pending) do
                if valid(bp) then
                    if not instbreakpoints[proto] then
                        instbreakpoints[proto] = {}
                    end
                    instbreakpoints[proto][pc] = bp
                    bp.verified = true
                    bp.statHit = 0
                    hookmgr.break_add(proto)
                    ev.emit('breakpoint', 'changed', bp)
                end
            end
            updateHook()
        end
    end
    local pending = waitverify[bpClientKey(src)]
    if pending then
        applyBreakpoints(src, pending)
    else
        updateBreakpoint(src)
    end
end

local funcs = {}
function m.set_funcbp(breakpoints)
    funcs = {}
    for _, bp in ipairs(breakpoints) do
        local ok, err = eval.verify(bp.name)
        if not ok then
            setBreakPointUnverified(bp, NormalizeErrorMessage("Error", err))
            goto continue
        end
        if not valid(bp) then
            goto continue
        end
        funcs[#funcs + 1] = bp
        bp.verified = true
        bp.statHit = 0
        ev.emit('breakpoint', 'changed', bp)
        ::continue::
    end
    hookmgr.funcbp_open(#funcs > 0)
end

function m.hit_bp(src, currentline)
    local list = m.find(src, currentline)
    if not list then
        return
    end
    local ids
    for _, bp in ipairs(list) do
        if m.exec(bp) then
            ids = ids or {}
            ids[#ids + 1] = bp.id
        end
    end
    return ids
end

function m.hit_funcbp(func)
    for _, bp in ipairs(funcs) do
        local ok, res = eval.eval(bp.name, 1)
        if ok and res == func and m.exec(bp) then
            return bp
        end
    end
end

local exceptionFilters = {}

function m.hitExceptionBreakpoint(flags, level, error)
    for _, flag in ipairs(flags) do
        local bp = exceptionFilters[flag]
        if bp then
            if not bp.condition or evalCondition(bp, "Condition Error", bp.condition, level, { error = error }) then
                return bp
            end
        end
    end
end

function m.setExceptionBreakpoints(breakpoints)
    exceptionFilters = {}
    for _, filter in ipairs(breakpoints) do
        if not filter.condition then
            exceptionFilters[filter.filterId] = {
                id = filter.id,
            }
            ev.emit('breakpoint', 'changed', {
                id = filter.id,
                verified = true,
            })
            goto continue
        end
        local ok, err = eval.verify(filter.condition)
        if not ok then
            setBreakPointUnverified(filter, NormalizeErrorMessage("Error", err))
            goto continue
        end
        exceptionFilters[filter.filterId] = {
            id = filter.id,
            condition = filter.condition,
        }
        ev.emit('breakpoint', 'changed', {
            id = filter.id,
            verified = true,
        })
        ::continue::
    end
    if hookmgr.exception_open then
        hookmgr.exception_open(next(exceptionFilters) ~= nil)
    end
end

function m.set_instbp(breakpoints)
    -- clear all existing instruction breakpoints
    instbreakpoints = {}
    waitinstbp = {}
    -- add new breakpoints
    for _, bp in ipairs(breakpoints) do
        local ld, lld, pc, srcId = bp.instructionReference:match("^bp_(%d+)_(%d+)_(%d+)_(.+)$")
        if not ld then
            bp.message = nil
            setBreakPointUnverified(bp, "Invalid instruction reference")
            goto continue
        end
        pc = tonumber(pc) + (bp.offset or 0)
        local funcId = ld .. "-" .. lld .. "_" .. srcId
        local proto = protosById[funcId]
        if not proto then
            bp.message = nil
            setBreakPointUnverified(bp, "Function not yet loaded")
            waitinstbp[funcId] = waitinstbp[funcId] or {}
            waitinstbp[funcId][pc] = bp
            goto continue
        end
        if not valid(bp) then
            goto continue
        end
        if not instbreakpoints[proto] then
            instbreakpoints[proto] = {}
        end
        instbreakpoints[proto][pc] = bp
        bp.verified = true
        bp.statHit = 0
        hookmgr.break_add(proto)
        ev.emit('breakpoint', 'changed', bp)
        ::continue::
    end
    hookmgr.instbreak_open(next(instbreakpoints) ~= nil)
    updateHook()
end

function m.hit_instbp(proto, pc)
    local pcs = instbreakpoints[proto]
    if not pcs then
        return nil
    end
    local bp = pcs[pc]
    if bp and m.exec(bp) then
        return bp
    end
    return nil
end

function m.gate_instbreak(proto)
    if not proto or next(instbreakpoints) == nil then
        return
    end
    hookmgr.instbreak_open(instbreakpoints[proto] ~= nil)
end

function m.get_proto(funcId)
    return protosById[funcId]
end

ev.on('terminated', function()
    currentactive = {}
    waitverify = {}
    instbreakpoints = {}
    protosById = {}
    waitinstbp = {}
    info = {}
    enable = false
    hookmgr.break_open(false)
    if hookmgr.instbreak_open then
        hookmgr.instbreak_open(false)
    end
end)

return m
