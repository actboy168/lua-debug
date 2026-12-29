local fs = require 'bee.filesystem.try'

-- A frame can refer to a file, an in-memory chunk, or code without source.
-- Missing source must never turn a successful stop into a command error.
return function(s, radius)
    local frame = s.frame
    local src = frame and frame.source
    if not src or not frame.line or frame.line < 1 then return end
    local file <close> = src.path and fs.is_regular_file(src.path) and io.open(src.path, "rb")
    local lines
    if file then
        lines = file:lines()
    elseif (src.sourceReference or 0) > 0 then
        local response = s:request("source", { sourceReference = src.sourceReference })
        if not response.content then return end
        lines = (response.content .. "\n"):gmatch("([^\n]*)\n")
    else
        return
    end

    local result = { source = src, line = frame.line, lines = {} }
    local n = 0
    for text in lines do
        n = n + 1
        if n == 1 and text:byte() == 27 then return end
        if n >= frame.line - radius then
            local code = text:gsub("\r$", "")
            if #code > 1024 then code = code:sub(1, 1024) .. "..." end
            result.lines[#result.lines + 1] = { line = n, code = code }
            if n == frame.line then result.code = code end
        end
        if n >= frame.line + radius then break end
    end
    if result.code then return result end
end
