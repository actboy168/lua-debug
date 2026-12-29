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

After building, run the debugger directly from the repository root.

```sh
publish/bin/lua-debug cli --break 3 -c locals -c "eval x + y" -c continue test/cli/target.lua demo
```

On Windows, use `publish\bin\lua-debug.exe`. To debug across shell commands,
launch with `--keep`, then pass the returned `sessionId` to
`lua-debug cli --session ID -c locals`. End the session with `-c quit`.
For a single interactive process, omit `--keep` and `-c` and send one command
per line on stdin. The CLI writes JSON Lines to stdout, including the
script's output and exit code. Run `lua-debug cli --help` for the command
list or see the [lua-debug skill](skills/lua-debug/SKILL.md) for a debugging
workflow across shell calls.

## Install to VSCode

1. Install extension `actboy168.lua-debug`
2. Open [repo](https://github.com/actboy168/lua-debug) in VSCode
3. Run task：Copy Publish

## Todo

* iOS example.
