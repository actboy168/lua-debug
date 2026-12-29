local rdebug = require 'luadebug.visitor'
local hookmgr = require 'luadebug.hookmgr'
local source = require 'backend.worker.source'
local luaver = require 'backend.worker.luaver'
local ev = require 'backend.event'

local watches = {}
local snapshot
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

local function resolve(depth, func, path)
    local fields = {}
    for name in path:gmatch("[_%a][_%w]*") do
        fields[#fields + 1] = name
    end
    if #fields == 0 or table.concat(fields, ".") ~= path then
        return nil, "Expected a variable or field path, e.g. player.hp"
    end
    local root, isLocal = bind(depth, func, table.remove(fields, 1))
    local w = { root = root, isLocal = isLocal, fields = fields }
    w.kind, w.value = read(w, depth, func)
    return w
end

function m.add(depth, path)
    local frame = rdebug.getinfo(depth, "f", {})
    if not frame then return false, "No such frame" end
    local w, err = resolve(depth, frame.func, path)
    if not w then return false, err end
    if not w.kind then return false, "Cannot read " .. path end
    w.host = hookmgr.gethost()
    w.level = hookmgr.stacklevel() - depth
    w.func = select(2, rdebug.value(frame.func))
    local info = rdebug.getinfo(0, "Sl", {})
    w.src, w.line = source.create(info.source), info.currentline
    watches[path] = w
    hookmgr.watch_open(true)
    return true, { expression = path, type = w.kind, result = display(w.kind, w.value) }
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
    if not m.active() then hookmgr.watch_open(false) end
    return true, { result = path }
end

function m.active()
    return next(watches) ~= nil
end

function m.sample(src, line)
    local host, level = hookmgr.gethost(), hookmgr.stacklevel()
    local caller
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
    if not m.active() then hookmgr.watch_open(false) end
end

ev.on('terminated', function()
    if m.active() then hookmgr.watch_open(false) end
    watches = {}
    snapshot = nil
end)

return m
