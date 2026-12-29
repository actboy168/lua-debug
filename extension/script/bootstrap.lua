local root; do
    local pattern = "[/][^/]+"
    root = package.cpath:match("(.+)"..pattern..pattern.."$")
end
package.path = root.."/script/?.lua"

-- The development launcher prepends -e and an empty program name.
-- Everything after the subcommand belongs to the CLI or to the Lua script.
if arg[1] == "-e" then
    local expr = assert(arg[2], "'-e' needs argument")
    assert(load(expr, "=(command line)"))()
    table.remove(arg, 1)
    table.remove(arg, 1)
    if arg[1] == "" then table.remove(arg, 1) end
end

os.exit(require("frontend.cli")(arg), true)
