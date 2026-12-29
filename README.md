# lua-debug

[![Build Status](https://github.com/actboy168/lua-debug/workflows/build/badge.svg)](https://github.com/actboy168/lua-debug/actions?workflow=build)

## Requirements

* Lua 5.1 - 5.5 or luajit (thanks [@fesily](https://github.com/fesily))
* Platform: Windows, macOS, Linux, Android, NetBSD, FreeBSD

## Feature

* Breakpoints
* Function breakpoints
* Conditional breakpoints
* Hit Conditional breakpoints
* Step over, step in, step out
* Watches
* Evaluate expressions
* Exception
* Remote debugging
* Support WSL

## Build

1. Install [luamake](https://github.com/actboy168/luamake)
``` bash
git clone https://github.com/actboy168/luamake
pushd luamake
git submodule init
git submodule update
.\compile\install.bat(msvc)
./compile/install.sh (other)
popd
```

2. Clone repo.
``` bash
git clone https://github.com/actboy168/lua-debug
cd lua-debug
git submodule init
git submodule update
```

3. Download deps.
``` bash
luamake lua compile/download_deps.lua
```

4. Build
```
luamake -mode release
```

## Command-line debugging

Run the debugger from a built checkout. On Windows, use `publish\bin\lua-debug.exe`.

```sh
publish/bin/lua-debug launch --break 3 test/cli/target.lua demo
```

Copy the `sessionId` from the JSON Lines output and replace `ID` in the following commands.

```sh
publish/bin/lua-debug locals ID
publish/bin/lua-debug eval ID "x + y"
publish/bin/lua-debug continue ID
```

Use `lua-debug quit ID` to close a session early. For a single invocation, use
`lua-debug launch --break 3 -c locals -c continue test/cli/target.lua demo`.
For an interactive session, use `lua-debug launch --interactive SCRIPT`.

Run `lua-debug help` or `lua-debug help attach` for command usage. See the
[lua-debug skill](skills/lua-debug/SKILL.md) for the debugging workflow.

Editors can start the Debug Adapter Protocol (DAP) server with `lua-debug dap`
over stdio or `lua-debug dap 4711` over TCP on `127.0.0.1:4711`.

## Install to VSCode

1. Install extension `actboy168.lua-debug`
2. Open [repo](https://github.com/actboy168/lua-debug) in VSCode
3. Run task：Copy Publish

## Todo

* iOS example.
