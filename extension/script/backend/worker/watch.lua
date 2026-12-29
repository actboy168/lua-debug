local rdebug = require 'luadebug.visitor'
local hookmgr = require 'luadebug.hookmgr'
local source = require 'backend.worker.source'
local luaver = require 'backend.worker.luaver'
local ev = require 'backend.event'
local breakpoint = require 'backend.worker.breakpoint'
local disassemble = require 'backend.worker.disassemble'

local watches = {}
local data, pending, globalIds = {}, {}, {}
local nextId = 0
local snapshot
local info = {}
local m = {}

local function updateHook()
    -- An empty set watches only non-local storage. Nil disables the hook.
    local slots
    for _, w in pairs(data) do
        slots = slots or {}
        if w.slot then slots[w.slot] = true end
    end
    hookmgr.watch_open(next(watches) ~= nil, slots)
end

-- Bind the root once. Re-reading the slot in its original frame also works
-- when a callee changes the table through an alias.
local function bind(depth, func, name, scope)
    if not depth then
        return function() return true, rdebug.fieldv(rdebug._G, name) end
    end
    local first, last = 1, math.maxinteger
    if scope == "Parameter" then
        last = rdebug.getinfo(depth, "u", info).nparams
    elseif scope == "Local" then
        first = rdebug.getinfo(depth, "u", info).nparams + 1
    elseif scope == "Upvalue" then
        last = 0
    end
    local slot
    for i = first, last do
        local key = rdebug.getlocalv(depth, i)
        if not key then break end
        if key == name then slot = i end
    end
    if slot then
        return function(level)
            local key, value = rdebug.getlocalv(level, slot)
            return key == name, value
        end, "local", slot
    end
    if scope == "Local" or scope == "Parameter" then return end
    local env
    for i = 1, math.maxinteger do
        local key = rdebug.getupvaluev(func, i)
        if not key then break end
        if key == name then
            return function(_, f)
                return rdebug.getupvaluev(f, i)
            end, "upvalue"
        end
        if key == "_ENV" then env = i end
    end
    if scope == "Upvalue" then return end
    return function(_, f)
        local globals
        if env then
            _, globals = rdebug.getupvaluev(f, env)
        else
            globals = rdebug.getfenv(f) or rdebug._G
        end
        return true, rdebug.fieldv(globals, name)
    end
end

local function read(w, depth, func)
    local valid, value = w.root(depth, func)
    if not valid then return end
    for _, field in ipairs(w.fields) do
        if rdebug.type(value) ~= "table" then
            if w.kind then return "nil" end
            return
        end
        if type(field) == 'number' then
            local slot = field - (luaver.isjit and 0 or 1)
            value = rdebug.tablearrayv(value, slot, slot)[1]
        else
            value = rdebug.fieldv(value, field)
        end
    end
    if w.bytes then
        local kind, raw = rdebug.value(value)
        if kind == 'string' then
            return kind, raw:sub(w.offset + 1, w.offset + w.bytes)
        elseif kind == 'userdata' then
            return kind, rdebug.udread(value, w.offset, w.bytes)
        end
        return kind
    end
    return rdebug.value(value)
end

local function display(kind, value)
    if kind == 'string' then return ("%q"):format(value) end
    return tostring(value)
end

local function equal(a, b)
    return a == b or (a ~= a and b ~= b) -- Two NaNs do not represent a change.
end

local function resolve(depth, func, path, w)
    local name, pos = path:match('^([_%a][_%w]*)()')
    local fields = {}
    while pos and pos <= #path do
        local field, nextpos = path:match('^%.([_%a][_%w]*)()', pos)
        if not field then
            field, nextpos = path:match('^%["([^"\\]*)"%]()', pos)
        end
        if not field then
            local index
            index, nextpos = path:match('^%[(%d+)%]()', pos)
            field = tonumber(index)
            if field and (field < (luaver.isjit and 0 or 1) or field > 0xFFFFFFFF) then return nil, "Invalid index" end
        end
        fields[#fields + 1] = field
        pos = nextpos
    end
    if not pos then
        return nil, "Expected a variable or field path, e.g. player.hp"
    end
    w = w or {}
    w.root, w.storage, w.slot = bind(depth, func, name, w.scope)
    if not w.root then return nil, "Unknown variable" end
    w.fields = fields
    w.kind, w.value = read(w, depth, func)
    return w
end

local function observe(depth, path, options)
    local frame = depth and rdebug.getinfo(depth, "f", {})
    if depth and not frame then return nil, "No such frame" end
    local w, err = resolve(depth, frame and frame.func, path, options)
    if not w then return nil, err end
    if not w.kind then return nil, "Cannot read " .. path end
    if frame then
        w.host = hookmgr.gethost()
        w.level = hookmgr.stacklevel() - depth
        w.func = select(2, rdebug.value(frame.func))
    end
    return w
end

function m.add(depth, path)
    local w, err = observe(depth, path)
    if not w then return false, err end
    local info = rdebug.getinfo(0, "Sl", {})
    w.src, w.line = source.create(info.source), info.currentline
    watches[path] = w
    updateHook()
    return true, { expression = path, type = w.kind, result = display(w.kind, w.value) }
end

function m.dataInfo(depth, path, scope, offset, bytes)
    if not rdebug.dumpproto then return nil, "Data breakpoints require Lua 5.3 or later" end
    if type(path) ~= "string" then return nil, "Unknown variable" end
    if offset then bytes = bytes or 1 end
    offset = offset or 0
    if bytes ~= nil and (math.type(bytes) ~= "integer" or bytes <= 0 or bytes > 0xFFFFFFFF - offset) then
        return nil, "Invalid byte count"
    end
    local w, err = observe(depth, path, { scope = scope, offset = offset, bytes = bytes })
    if not w then return nil, err end
    if bytes then
        if type(w.value) ~= "string" or #w.value ~= bytes then return nil, "Unavailable byte range" end
        path = ("%s [%d..%d]"):format(path, offset, offset + bytes - 1)
    elseif w.kind == "nil" and (not w.storage or #w.fields > 0) then
        return nil, "Unknown variable"
    end
    -- Global IDs remain valid across stops. Reuse one per location.
    if not depth and globalIds[path] then return globalIds[path], path end
    nextId = nextId + 1
    if not depth then
        globalIds[path] = nextId
        w.value = nil
    end
    pending[nextId] = w
    return nextId, path
end

function m.resume()
    -- Installed breakpoints keep the binding, not the suspended variable reference.
    for id, w in pairs(pending) do
        if w.host then pending[id] = nil end
    end
end

local function sampleValue(w, depth)
    if depth then
        if depth < 0 or not rdebug.getinfo(depth, "f", info) or select(2, rdebug.value(info.func)) ~= w.func then
            return
        end
        return read(w, depth, info.func)
    end
    return read(w)
end

function m.setDataBreakpoints(list)
    local active, results = {}, {}
    for _, bp in ipairs(list) do
        local w = pending[bp.key] or data[bp.key]
        local result = { index = bp.index, id = bp.id, verified = false }
        if not w then
            result.message = "Expired data breakpoint"
        elseif bp.accessType and bp.accessType ~= 'write' then
            result.message = "Only write access is supported"
        else
            result.message = breakpoint.conditionError(bp)
        end
        if not result.message then
            if not active[bp.key] then
                -- The target may have changed since dataBreakpointInfo.
                if not w.host or w.host == hookmgr.gethost() then
                    w.kind, w.value = sampleValue(w, w.host and hookmgr.stacklevel() - w.level)
                end
                w.breakpoints = {}
                active[bp.key] = w
            end
            bp.statHit = 0
            w.breakpoints[#w.breakpoints + 1] = bp
            result.verified = true
        end
        results[#results + 1] = result
    end
    data = active
    updateHook()
    return results
end

function m.dataActive()
    return next(data) ~= nil
end

-- Loop variables leave lexical scope while the VM advances the iterator.
-- Keep their binding until we know whether execution enters the body again.
local function advancingLoop(slot, depth)
    if not slot or depth < 0 then return false end
    local _, inst = rdebug.currentpc(depth)
    if not inst then return false end
    local mod = disassemble.get_module(luaver.LUAVERSION)
    local d = mod.decode(inst)
    local op = mod.OPCODES[d.op + 1]
    if op == "FORLOOP" then
        return slot == d.A + (luaver.LUAVERSION == 55 and 3 or 4)
    elseif op == "TFORCALL" then
        local base = d.A + (luaver.LUAVERSION == 54 and 4 or 3)
        return slot > base and slot <= base + d.C
    end
end

function m.hitData()
    if not m.dataActive() then return end
    local host, level = hookmgr.gethost(), hookmgr.stacklevel()
    local ids
    for key, w in pairs(data) do
        if w.host and host ~= w.host then goto continue end
        local depth = w.host and level - w.level
        local kind, value = sampleValue(w, depth)
        if not kind then
            if not advancingLoop(w.slot, depth) then data[key] = nil end
        elseif kind ~= w.kind or not equal(value, w.value) then
            w.kind, w.value = kind, value
            for _, bp in ipairs(w.breakpoints) do
                if breakpoint.exec(bp) then
                    ids = ids or {}
                    ids[#ids + 1] = bp.id
                end
            end
        end
        ::continue::
    end
    if not next(data) then updateHook() end
    return ids
end

-- Capture values, never references to slots that can be reused after a resume.
local function capture(depth, paths, comparing)
    local values = {}
    if paths == "" then
        for i = 1, math.maxinteger do
            local name, v = rdebug.getlocalv(depth, i)
            if not name then break end
            if name:sub(1, 1) ~= "(" then
                -- A later slot shadows an earlier local of the same name.
                local kind, value = rdebug.value(v)
                values[name] = { kind = kind, value = value }
            end
        end
    else
        local frame = rdebug.getinfo(depth, "f", {})
        if not frame then return nil, "No such frame" end
        for path in paths:gmatch("%S+") do
            local w, err = resolve(depth, frame.func, path)
            if not w then return nil, err end
            -- A valid path can lose its parent table between stops.
            if not w.kind and not comparing then return nil, "Cannot read " .. path end
            values[path] = { kind = w.kind or "nil", value = w.value }
        end
    end
    return values
end

function m.snapshot(depth, paths)
    local values, err = capture(depth, paths)
    if not values then return false, err end
    local names = {}
    for name in pairs(values) do names[#names + 1] = name end
    table.sort(names)
    snapshot = { paths = paths, values = values }
    return true, { names = names }
end

function m.diff(depth)
    if not snapshot then return false, "Use snapshot first" end
    local values, err = capture(depth, snapshot.paths, true)
    if not values then return false, err end
    local changes = {}
    local function change(name, old, new)
        changes[#changes + 1] = {
            name = name,
            oldType = old and old.kind, oldValue = old and display(old.kind, old.value),
            newType = new and new.kind, newValue = new and display(new.kind, new.value),
        }
    end
    for name, old in pairs(snapshot.values) do
        local new = values[name]
        if not new or old.kind ~= new.kind or not equal(old.value, new.value) then
            change(name, old, new)
        end
        values[name] = nil
    end
    for name, new in pairs(values) do change(name, nil, new) end
    table.sort(changes, function(a, b) return a.name < b.name end)
    return true, { changes = changes }
end

function m.remove(path)
    if path == "" then
        watches = {}
    elseif watches[path] then
        watches[path] = nil
    else
        return false, "No watch for " .. path
    end
    updateHook()
    return true, { result = path }
end

function m.active()
    return next(watches) ~= nil
end

function m.sample(src, line)
    local host, level = hookmgr.gethost(), hookmgr.stacklevel()
    if not src and next(data) then
        for id, w in pairs(data) do
            if host == w.host and level <= w.level then data[id] = nil end
        end
        if not next(data) then updateHook() end
        if not m.active() then return end
    end
    local caller
    for path, w in pairs(watches) do
        if host ~= w.host then goto continue end
        local depth = level - w.level
        -- Lua 5.1/5.2 truncate the returning frame before the return hook.
        -- Its local names can still be visible after the slots have gone.
        if not src and depth == 0 and w.storage == "local" and luaver.LUAVERSION <= 52 and not luaver.isjit then
            watches[path] = nil
            goto continue
        end
        local kind, value = sampleValue(w, depth)
        if kind and (kind ~= w.kind or not equal(value, w.value)) then
            local before, after = display(w.kind, w.value), display(kind, value)
            ev.emit('output', {
                category = 'console',
                output = ("%s: %s -> %s\n"):format(path, before, after),
                source = source.output(w.src),
                line = source.line(w.src, w.line),
                data = { event = "watch", expression = path, oldValue = before, newValue = after },
            })
            w.kind, w.value = kind, value
        end
        if not kind or (not src and depth == 0) then
            watches[path] = nil
        elseif src then
            -- A Lua line hook runs before the instruction at this line.
            w.src, w.line = src, line
        else
            -- The caller can assign the result before its next line hook.
            caller = caller or rdebug.getinfo(1, "Sl", {})
            if caller and caller.currentline > 0 then
                w.src, w.line = source.create(caller.source), caller.currentline
            end
        end
        ::continue::
    end
    if not m.active() then updateHook() end
end

ev.on('terminated', function()
    if m.active() or next(data) then hookmgr.watch_open(false) end
    watches = {}
    data, pending, globalIds = {}, {}, {}
    snapshot = nil
end)

return m
