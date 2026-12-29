---
name: lua-debug
description: Debug local Lua scripts with the lua-debug CLI. Use to reproduce a runtime error, trace an unexpected value, or inspect a live Lua stack across shell calls.
---

# Debug a Lua script

Use `bin/lua-debug` in a published build or `publish/bin/lua-debug` in a built checkout. On Windows use `lua-debug.exe`. Run `lua-debug cli --help` for the full command list. Match the project's Lua version, working directory and script arguments. Only run trusted scripts and expressions.

## Reproduce the failure

For an incorrect value, stop before its first incorrect use and trace it back to its producer. Adapt the file, line and expression to the target.

```sh
lua-debug cli --keep --lua lua54 --break "main.lua:7 if total < 0" main.lua
```

For an uncaught error, replace `--break "…"` with `--run`. At an exception stop, use `exception` and start with the first relevant application frame.

Parse stdout as JSON Lines. Find the response whose `command` is `launch` among the output notifications. If it stopped, save its `sessionId` and inspect `reason`, `frame.source.path`, `frame.line` and `code`. If it exited, check `exitCode`, stderr and `skippedCommands`. A successful exit can mean the breakpoint never fired.

## Attach to a running script

Use `--attach` when the target already listens for a debugger, for example via `dofile("publish/script/debugger.lua"):start("127.0.0.1:4278")`. For short scripts, append `:event("wait")` to wait for the client before continuing.

```sh
lua-debug cli --attach 127.0.0.1:4278 --keep --break "main.lua:17"
```

Use a trusted `IP:PORT`, `[IPv6]:PORT` or `@PATH`. Omit the script and `--lua`. Resolve relative breakpoint paths from `--cwd` (default current directory). Omit `--break` to stop at the next available Lua line. Save the `sessionId` from the `attach` response.

`quit` detaches and lets Lua continue. The target keeps its own standard streams. A `terminated` event ends the debug session without a process exit code.

## Inspect the same process

Replace `ID` with the returned identifier. Make one call at a time and choose the next command from the evidence.

```sh
lua-debug cli --session ID -c "stack 4" -c "locals --names"
lua-debug cli --session ID -c "source 2" -c "locals total price"
lua-debug cli --session ID -c "frame 2" -c "locals --names"
lua-debug cli --session ID -c "frame 1" -c next
```

- Use `breakpoints` to compare `requestedLine` with the verified `line`. Check executable lines with `locations 1 20`. Clear a breakpoint by its requested line.
- Check `breakpoint.message` on `breakpoint` events. A syntax error leaves the breakpoint unverified. If a condition fails at runtime, the breakpoint stays verified and the debugger retries it on the next hit.
- Expand a table with `variables REF` using a positive `variablesReference`. Use `variables REF named START COUNT` from `nextNamed` for fields and `variables REF START COUNT` from `nextIndex` for array elements. Starts are zero-based. To search field names for literal text, use `variables REF named 0 20 price` and keep the same text on later pages.
- Get fresh references after switching frames or resuming. Repeated hits on the same line have distinct `stopId` values. Avoid `eval` calls that could change the state under investigation.
- Use `continue` to wait for a stop or exit. For a long run, send `run` and query `lua-debug cli --session ID` later. After requesting `pause`, confirm the stop with `status` or `wait`. A command timeout closes the session.

## Compare two stops

Use a snapshot to find what changed between stops without tracing every line.

```sh
lua-debug cli --session ID -c "snapshot player.hp score" -c next -c diff
```

`snapshot` alone saves the selected frame's visible locals and named parameters. It returns the captured names. Tables are compared by identity, so name individual fields to see edits inside a table. Paths use raw reads and cannot call functions.

`diff` compares the currently selected frame by name against `fromStopId`. Only `changes` are returned. A missing `oldType` means a name appeared, a missing `newType` means it left scope, and `"nil"` is a Lua value. The baseline stays fixed until the next successful `snapshot` in that session.

## Trace changes

Pause while the variable is in scope, then run `lua-debug cli --session ID -c "watch player.hp" -c continue`. Read the `watch` events for `source`, `line`, `oldValue` and `newValue`. Tracing continues across stops until the selected frame exits or you run `unwatch player.hp` or `unwatch` (all).

Watch accepts a name or dotted table fields. It reads raw values without calling metamethods. It samples at Lua line boundaries, so multiple writes on one line can coalesce. Lua 5.1 and 5.2 can miss a final local change when the frame returns. Enable tracing only around the relevant code because each line adds work.

Close sessions you started with `lua-debug cli --session ID -c quit` when finished. Report the location and observed values that explain the failure. After a fix, repeat the same input in a fresh process and verify the expected result.
