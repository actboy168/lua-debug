---
name: lua-debug
description: Debug local Lua scripts with the lua-debug CLI. Use to reproduce a runtime error, trace an unexpected value, or inspect a live Lua stack across shell calls.
---

# Debug a Lua script

Use `bin/lua-debug` in a published build or `publish/bin/lua-debug` in a built checkout. On Windows use `lua-debug.exe`. Run `lua-debug help` for the command list and `lua-debug help COMMAND` for usage. Match the project's Lua version, working directory and script arguments. Only run trusted scripts and expressions.

## Reproduce the failure

For an incorrect value, stop before its first incorrect use and trace it back to its producer. Adapt the file, line and expression to the target.

```sh
lua-debug launch --lua lua54 --break "main.lua:7 if total < 0" main.lua
```

For an uncaught error, replace `--break "…"` with `--run`. At an exception stop, use `exception` and start with the first relevant application frame.

Parse stdout as JSON Lines. Find the response whose `command` is `launch` among the output notifications. If it stopped, save its `sessionId` and inspect `reason`, `frame.source.path`, `frame.line` and `code`. If it exited, check `exitCode`, stderr and `skippedCommands`. A successful exit can mean the breakpoint never fired.

## Attach to a running script

Use `attach` when the target already listens for a debugger, for example via `dofile("publish/script/debugger.lua"):start("127.0.0.1:4278")`. For short scripts, append `:event("wait")` to wait for the client before continuing.

```sh
lua-debug attach --break "main.lua:17" 127.0.0.1:4278
```

Use a trusted `IP:PORT`, `[IPv6]:PORT` or `@PATH`. Omit the script and `--lua`. Resolve relative breakpoint paths from `--cwd` (default current directory).

To reuse VS Code's address and source mappings, run `lua-debug attach --config .vscode/launch.json --run`. Both `attach` and `launch` accept `--config FILE`. Add `--name NAME` if several Lua configurations match. Command-line options override the selected configuration.

By default, `attach` stops at the next available Lua line. Use `attach --run ADDRESS` to get a `sessionId` without pausing. Set a breakpoint with `break ID FILE:N` and start `wait ID` in the background. You can still query `status` or edit breakpoints. A hit returns `event: "stopped"` with `reason: "breakpoint"` and the breakpoint ID in `hitBreakpointIds`. Editing breakpoints in a file replaces their IDs.

`quit` detaches and lets Lua continue. The target keeps its own standard streams. A `terminated` event ends the debug session without a process exit code.

## Inspect the same process

Replace `ID` with the returned `sessionId`. For multiple commands, pass the ID once after `batch`, then pass each command as a separate argument. Check `skippedCommands` if a command fails or the script exits early.

```sh
lua-debug stack ID 4
lua-debug locals ID --names
lua-debug batch ID "source 2" "locals total price"
lua-debug batch ID "frame 2" "locals --names"
lua-debug batch ID "frame 1" next
```

- Use `breakpoints ID` to compare `requestedLine` with the verified `line`. Check executable lines with `locations ID 1 20`. Clear a breakpoint by its requested line.
- Check `breakpoint.message` on `breakpoint` events. A syntax error leaves the breakpoint unverified. If a condition fails at runtime, the breakpoint stays verified and the debugger retries it on the next hit.
- Expand a table with `variables ID REF` using a positive `variablesReference`. Use `variables ID REF named START COUNT` from `nextNamed` for fields and `variables ID REF START COUNT` from `nextIndex` for array elements. Starts are zero-based. To search field names for literal text, use `variables ID REF named 0 20 price` and keep the same text on later pages.
- Get fresh references after switching frames or resuming. Repeated hits on the same line have distinct `stopId` values. Avoid `eval` calls that could change the state under investigation.
- Use `continue` to resume and wait for a short run. For longer runs, use `run` followed by `wait ID`. A plain `wait` waits indefinitely and returns immediately if already stopped. Cancelling it or reaching an explicit timeout (`lua-debug wait ID --timeout 30000`, exit 124) keeps the session open. Other command timeouts close the session.

## Compare two stops

Use a snapshot to find what changed between stops without tracing every line.

```sh
lua-debug snapshot ID player.hp score
lua-debug next ID
lua-debug diff ID
```

`snapshot` alone saves the selected frame's visible locals and named parameters. It returns the captured names. Tables are compared by identity, so name individual fields to see edits inside a table. Paths use raw reads and cannot call functions.

`diff` compares the currently selected frame by name against `fromStopId`. Only `changes` are returned. A missing `oldType` means a name appeared, a missing `newType` means it left scope, and `"nil"` is a Lua value. The baseline stays fixed until the next successful `snapshot` in that session.

## Trace changes

Pause while the variable is in scope, then run `lua-debug batch ID "watch player.hp" continue`. Read the `watch` events for `source`, `line`, `oldValue` and `newValue`. Tracing continues across stops until the selected frame exits or you run `unwatch ID player.hp` or `unwatch ID` (all).

Watch accepts a name or dotted table fields. It reads raw values without calling metamethods. It samples at Lua line boundaries, so multiple writes on one line can coalesce. Lua 5.1 and 5.2 can miss a final local change when the frame returns. Enable tracing only around the relevant code because each line adds work.

Close sessions you started with `lua-debug quit ID` when finished. Report the location and observed values that explain the failure. After a fix, repeat the same input in a fresh process and verify the expected result.
