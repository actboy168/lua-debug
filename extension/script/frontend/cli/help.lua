local commands = {
    "Start debugging",
    { "launch [options] [SCRIPT [ARG ...]]", "Start a Lua script." },
    { "attach [options] [ADDRESS]", "Connect to a Lua debugger at IP:PORT, [IPv6]:PORT or @PATH." },
    { "dap [PORT]", "Run the debug adapter over stdio or listen on 127.0.0.1:PORT." },

    "Control a session",
    { "status ID", "Show the current stop or running state." },
    { "continue ID", "Resume and wait for the next stop or exit." },
    { "next ID", "Step over a line." },
    { "step ID", "Step into a call." },
    { "out ID", "Step out of the current function." },
    { "run ID", "Resume without waiting for a stop." },
    { "pause ID", "Request a pause. Use wait to receive the stop." },
    { "wait ID [--timeout MS]", "Wait for a stop or exit without blocking other commands." },
    { "batch ID COMMAND [COMMAND ...]", "Run one command per argument, stopping on failure or exit." },
    { "quit ID", "End a launched script or detach and let the attached script resume." },

    "Manage breakpoints",
    { "break ID [FILE:]N [if EXPR]", "Set a breakpoint, optionally with a condition." },
    { "logpoint ID [FILE:]N MESSAGE", "Log a message with {expressions} and continue." },
    { "clear ID [FILE:]N", "Remove a breakpoint by its requested line." },
    { "breakpoints ID", "List breakpoints and their verified locations." },
    { "locations ID FIRST [LAST]", "List executable lines in the selected source." },

    "Inspect a stop",
    { "stack ID [N]", "Show up to N stack frames." },
    { "frame ID N", "Select a stack frame, starting at 1." },
    { "source ID [N]", "Show N lines of context around the selected line." },
    { "locals ID [--names | NAME ...]", "Show parameters and locals in the selected frame." },
    { "scopes ID", "List variable scopes." },
    { "variables ID REF [START COUNT | named START COUNT [TEXT]]", "Expand a reference. Pages start at 0. TEXT matches field names literally." },
    { "eval ID EXPR", "Evaluate a Lua expression in the selected frame." },
    { "snapshot ID [PATH ...]", "Save variables or dotted fields. Defaults to all visible locals." },
    { "diff ID", "Compare the selected frame with the last snapshot." },
    { "watch ID PATH", "Trace a variable or dotted field at Lua line boundaries." },
    { "unwatch ID [PATH]", "Stop tracing one path or all watches." },
    { "exception ID", "Show the current exception." },
}

local startOptions = [[
  --config FILE      Load a Lua configuration from launch.json
  --name NAME        Select a configuration when several match
  --break LOCATION   Run to a breakpoint (repeatable, e.g. "file.lua:5 if x > 2")
  --run              Skip the entry stop
  --timeout MS       Command timeout (default 10000, unlimited for wait)
  --idle-timeout MS  Close an idle session (default 600000)
  --interactive      Read commands from stdin in the foreground
  -c COMMAND         Run commands in order and exit (repeatable)
  --keep             Keep the session open after -c commands

Pass the returned sessionId to 'lua-debug status ID'.
]]

local help = {}
local overview = {
    "Usage: lua-debug COMMAND [ARGS ...]",
    "       lua-debug help [COMMAND]",
}
for _, entry in ipairs(commands) do
    if type(entry) == "string" then
        overview[#overview + 1] = "\n" .. entry
    else
        local syntax, description = entry[1], entry[2]
        local name = syntax:match "^%S+"
        local usage = "Usage: lua-debug " .. syntax .. "\n" .. description .. "\n"
        if name == "launch" or name == "attach" then
            if name == "launch" then
                usage = usage .. [[

  --lua VERSION      lua51, lua52, lua53, lua54 (default), lua55, luajit, lua-latest
  --cwd DIR          Script working directory
]]
            else
                usage = usage .. [[
Use --run to attach without waiting for a stop, or --break FILE:N to wait
for a breakpoint. Quit detaches and resumes Lua.

  --cwd DIR          Local project root for relative breakpoints
]]
            end
            usage = usage .. startOptions
        elseif name == "wait" then
            usage = usage .. "Wait indefinitely by default. A timeout exits with code 124 and keeps the session open.\n"
        elseif name == "batch" then
            usage = usage .. "Use --timeout MS after ID to set a per-command timeout (default 10000, unlimited for wait).\n"
        elseif name ~= "dap" then
            usage = usage .. "Use --timeout MS directly after ID to change the 10000 ms timeout.\n"
        end
        help[name] = usage
        overview[#overview + 1] = ("  %-13s%s"):format(name, description)
    end
end
overview[#overview + 1] = [[

Use the sessionId from launch or attach as ID, e.g. 'lua-debug locals ID'.
Debug commands write JSON Lines. Use 'lua-debug help COMMAND' for usage.
]]
help.help = table.concat(overview, "\n")
return help
