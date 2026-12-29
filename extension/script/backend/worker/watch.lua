local rdebug = require 'luadebug.visitor'
local hookmgr = require 'luadebug.hookmgr'
local source = require 'backend.worker.source'
local luaver = require 'backend.worker.luaver'
local ev = require 'backend.event'

local watches = {}
local m = {}

-- Bind the root once. Re-reading the slot in its original frame also works
-- when a callee changes the table through an alias.
local function bind(depth, func, name)
    local slot
    for i = 1, math.maxinteger do
        local key = rdebug.getlocalv(depth, i)
        if not key then break end
        if key == name then slot = i end
    end
    if slot then
        return function(level)
            local key, value = rdebug.getlocalv(level, slot)
            return key == name, value
        end, true
    end
    local env
    for i = 1, math.maxinteger do
        local key = rdebug.getupvaluev(func, i)
        if not key then break end
        if key == name then
            return function(_, f)
                return rdebug.getupvaluev(f, i)
            end
        end
        if key == "_ENV" then env = i end
    end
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
        value = rdebug.fieldv(value, field)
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

function m.add(depth, path)
    local fields = {}
    for name in path:gmatch("[_%a][_%w]*") do
        fields[#fields + 1] = name
    end
    if #fields == 0 or table.concat(fields, ".") ~= path then
        return false, "Expected a variable or field path, e.g. player.hp"
    end
    local frame = rdebug.getinfo(depth, "f", {})
    if not frame then return false, "No such frame" end
    local _, id = rdebug.value(frame.func)
    local root, isLocal = bind(depth, frame.func, table.remove(fields, 1))
    local w = {
        host = hookmgr.gethost(),
        level = hookmgr.stacklevel() - depth,
        func = id,
        root = root,
        isLocal = isLocal,
        fields = fields,
    }
    w.kind, w.value = read(w, depth, frame.func)
    if not w.kind then return false, "Cannot read " .. path end
    local info = rdebug.getinfo(0, "Sl", {})
    w.src, w.line = source.create(info.source), info.currentline
    watches[path] = w
    hookmgr.watch_open(true)
    return true, { expression = path, type = w.kind, result = display(w.kind, w.value) }
end

function m.remove(path)
    if path == "" then
        watches = {}
    elseif watches[path] then
        watches[path] = nil
    else
        return false, "No watch for " .. path
    end
    if not m.active() then hookmgr.watch_open(false) end
    return true, { result = path }
end

function m.active()
    return next(watches) ~= nil
end

function m.sample(src, line)
    local host, level = hookmgr.gethost(), hookmgr.stacklevel()
    for path, w in pairs(watches) do
        if host ~= w.host then goto continue end
        local depth = level - w.level
        -- Lua 5.1/5.2 truncate the returning frame before the return hook.
        -- Its local names can still be visible after the slots have gone.
        if not src and depth == 0 and w.isLocal and luaver.LUAVERSION <= 52 and not luaver.isjit then
            watches[path] = nil
            goto continue
        end
        local frame = depth >= 0 and rdebug.getinfo(depth, "f", {})
        local kind, value
        if frame and select(2, rdebug.value(frame.func)) == w.func then
            kind, value = read(w, depth, frame.func)
        end
        if kind and (kind ~= w.kind or not equal(value, w.value)) then
            local before, after = display(w.kind, w.value), display(kind, value)
            m.pending = true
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
        end
        ::continue::
    end
    if not m.active() then hookmgr.watch_open(false) end
end

ev.on('terminated', function()
    if m.active() then hookmgr.watch_open(false) end
    watches = {}
    m.pending = false
end)

return m
