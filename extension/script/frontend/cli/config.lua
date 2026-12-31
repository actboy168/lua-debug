local fs = require 'bee.filesystem'
local platform = require 'bee.platform'
-- jsonc extends the bundled JSON module under its upstream name.
package.loaded.json = require 'common.json'
local json = require 'common.jsonc'

local function selectConfig(path, request, name)
    local file <close>, err = io.open(path, "rb")
    if not file then error(err, 0) end
    local data = assert(file:read("a")):gsub("^\xEF\xBB\xBF", "")
    local ok, doc = pcall(json.decode_jsonc, data)
    if not ok then error(path .. ": " .. doc, 0) end
    if type(doc) ~= "table" or type(doc.configurations) ~= "table" then
        error("Expected a configurations array in " .. path, 0)
    end
    local selected
    for _, config in ipairs(doc.configurations) do
        if type(config) == "table" and config.type == "lua" and config.request == request
            and (not name or name == config.name) then
            if selected then
                error("Multiple Lua " .. request .. " configurations match. Select one with --name", 0)
            end
            selected = config
        end
    end
    if not selected then
        error("No Lua " .. request .. " configuration" .. (name and " named " .. name or "") .. " in " .. path, 0)
    end
    return selected
end

local function expand(value, variables)
    if type(value) == "string" then
        return (value:gsub("%${([^}]+)}", function(key)
            if key:sub(1, 4) == "env:" then return os.getenv(key:sub(5)) or "" end
            return variables[key]
        end))
    elseif type(value) == "table" then
        for k, v in pairs(value) do value[k] = expand(v, variables) end
    end
    return value
end

return function(args, path, name)
    local config = selectConfig(path, args.request, name)
    local root = fs.path(path):parent_path()
    if root:filename():string() == ".vscode" then root = root:parent_path() end
    local oskey = platform.os == "macos" and "osx" or platform.os
    local overrides = config[oskey]
    config.windows, config.osx, config.linux = nil, nil, nil
    if type(overrides) == "table" then
        for k, v in pairs(overrides) do config[k] = v end
    end
    local variables = {
        workspaceFolder = root:string(),
        workspaceFolderBasename = root:filename():string(),
        cwd = fs.current_path():string(),
    }
    args.workspaceFolder = variables.workspaceFolder
    for key, value in pairs(config) do
        if args[key] == nil and value ~= json.null then
            args[key] = expand(value, variables)
        end
    end
    if args.sourceMaps then
        for _, pair in ipairs(args.sourceMaps) do
            if type(pair) ~= "table" or #pair ~= 2 or type(pair[1]) ~= "string" or type(pair[2]) ~= "string" then
                error("Expected sourceMaps to contain pairs of paths in " .. path, 0)
            end
        end
    end
    args.cwd = args.cwd and (root / args.cwd):lexically_normal():string() or variables.workspaceFolder
    if args.request == "attach" then args.sourceCoding = args.sourceCoding or "utf8" end
end
