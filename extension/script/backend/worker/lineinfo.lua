local m = {}

-- Lua 5.4+ stores signed deltas with occasional absolute line numbers.
-- Both tables use the same one-based instruction index as the code array.
function m.nextline(proto, i, line)
    local n = proto.lineinfo[i]
    if n and proto.abslineinfo then
        return proto.abslineinfo[i] or line + n
    end
    return n
end

-- Keep the source cache indexed by requested line and by function range.
-- A late attach may only expose a subtree of the file.
function m.collect(protos, startline, lineinfo)
    local active, owner = {}, {}
    local offset = startline and startline - 2 or 0
    local first = math.max(protos[1].linedefined, startline and 2 or 1)
    local last = protos[1].lastlinedefined
    for _, proto in ipairs(protos) do
        local key = proto.linedefined .. "-" .. proto.lastlinedefined
        local lines = lineinfo[key] or {}
        lineinfo[key] = lines
        for n = proto.linedefined, proto.lastlinedefined do
            owner[n] = key
        end
        -- VARARGPREP contributes to the line delta but has no line hook.
        local skipFirst = proto.abslineinfo and proto.is_vararg ~= 0
        local line = proto.linedefined
        for i = 1, #proto.lineinfo do
            line = m.nextline(proto, i, line)
            if line > 0 and (i > 1 or not skipFirst) then
                active[line] = true
                lines[line + offset] = true
                last = math.max(last, line)
            end
        end
    end

    -- A breakpoint may move to an executable declaration, but not past it.
    local nextline
    for n = last, first, -1 do
        if active[n] then
            nextline = n + offset
        elseif owner[n] ~= owner[n + 1] and not active[n + 1] then
            nextline = nil
        end
        lineinfo[n + offset] = nextline
    end
end

return m
