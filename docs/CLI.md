# 用命令行调试 Lua 脚本

`lua-debug cli` 启动一个本地 Lua 脚本。AI 可以一次提交多条命令，也可以保留一个进程，读取每次暂停的位置和变量后再决定下一步。无需 VS Code、Node.js 或额外的调试服务。

按 [README](../README.md#build) 构建后，从仓库根目录运行下面的示例。Windows 可执行文件是 `publish\bin\lua-debug.exe`。移动调试器时保留 `publish` 下的 `bin`、`script`、`runtime` 及对应平台的运行库。

## 一次完成调试

```sh
publish/bin/lua-debug cli --break 3 -c locals -c "eval x + y" -c out -c continue test/cli/target.lua demo
```

[示例脚本](../test/cli/target.lua) 在第 3 行返回两个数的和。这条命令先在函数内暂停，列出局部变量和参数，计算出 `42`，再跳出函数并继续到脚本结束。

遇到错误时，可以先收集异常、调用栈和局部变量。

```sh
publish/bin/lua-debug cli --run -c exception -c stack -c locals test/cli/target.lua error
```

命令在脚本退出时结束。若最后一条命令执行完毕时脚本仍暂停，CLI 会结束这个子进程。希望脚本跑完时，最后一条命令应使用 `continue`，并留意它是否又遇到断点或异常。

## 在一个进程中连续交互

```sh
publish/bin/lua-debug cli --break "3 if x == 40" test/cli/target.lua demo
```

不传 `-c` 时，先读取 `launch` 的结果，然后向标准输入逐行写入命令。每次写入后刷新管道。以下为示例输入。

```text
stack
locals
eval t
frame 2
eval n
frame 1
out
continue
```

`locals` 或 `eval t` 的结果中若有正整数 `variablesReference`，可在当前暂停和栈帧中用 `variables 数字` 展开。切换栈帧或恢复运行后，请重新获取引用。不同进程之间不共享断点或变量。

## 启动参数

```text
lua-debug cli [options] [--] SCRIPT [ARG ...]
```

| 参数 | 行为 |
| --- | --- |
| `--lua VERSION` | 使用已构建的 `lua51`、`lua52`、`lua53`、`lua54`（默认）、`lua55`、`luajit` 或 `lua-latest` |
| `--cwd DIR` | 设置目标脚本的工作目录。脚本路径、断点文件路径均相对启动 CLI 的目录解析 |
| `--break "[FILE:]N [if EXPR]"` | 设置行断点，可重复。省略文件名时使用入口脚本。启动后跳过入口暂停 |
| `--run` | 跳过入口暂停，运行到断点、异常或进程退出 |
| `--timeout MS` | 启动和每条命令各有独立的等待时限，默认 10000 毫秒。等待用户输入的时间不计入 |
| `-c COMMAND` | 按顺序执行，可重复。批处理遇到命令错误即结束 |
| `--` | 结束选项解析，适用于文件名以 `-` 开头的脚本 |
| `--help` | 输出纯文本帮助 |

默认停在入口的第一条可执行语句。脚本名之后的参数都传给脚本，包含 `-e`。脚本的标准输入为 EOF。脚本、条件断点和求值表达式均以当前用户权限执行，仅用于可信代码。

调试器根据目标 Lua 实际加载的代码判断哪些行可以暂停。请求的行不可执行时，断点会尝试顺延到下一条可执行语句，最多到下一个函数的声明行。被编译器合并的 `break` 也遵循这一规则，断点可能停在循环继续执行的分支上。

多个断点落在同一行时，各自的条件和命中次数独立计算。一次执行只暂停一次，`hitBreakpointIds` 包含本次触发暂停的所有断点 ID。请用 `frame.line` 判断实际停点，清除断点时仍用最初请求的行号。例如，`break 3` 顺延到第 5 行后，应使用 `clear 3`。

## 调试命令

| 命令 | 结果 |
| --- | --- |
| `break [FILE:]N [if EXPR]` | 添加或更新指定行的断点，保留同文件其他断点 |
| `clear [FILE:]N` | 清除该行断点 |
| `continue`、`next`、`step`、`out` | 继续、单步跳过、单步进入、跳出，等待下一次暂停或退出 |
| `stack` | 返回最多 100 个栈帧，顺序从栈顶开始 |
| `frame N` | 按 `stackFrames` 中的位置选择栈帧，从 1 开始。每次暂停默认选择栈顶 |
| `locals` | 返回当前帧的参数和局部变量 |
| `scopes` | 列出作用域及其变量引用，包括上值和全局变量 |
| `variables REF` | 展开引用，返回命名字段和索引 0 至 100 范围内的元素。还有后续索引时返回 `nextIndex` |
| `variables REF START COUNT` | 查询指定索引范围，`START` 为起始下标，`COUNT` 最多 1000 |
| `eval EXPR` | 在当前帧计算 Lua 表达式。结果为调试器显示字符串，可能同时返回类型和变量引用 |
| `exception` | 在异常暂停时获取错误信息和回溯 |
| `quit` | 结束本次调试及其启动的脚本。输入 EOF 也会关闭会话 |

## 解析输出

标准输出为 UTF-8 JSON Lines，每一行是独立的 JSON 对象。下面是一次求值及随后的脚本输出、退出结果。

```jsonl
{"command":"eval","success":true,"result":"42","type":"integer","variablesReference":0}
{"event":"output","category":"stdout","output":"demo\t42\n"}
{"command":"continue","success":true,"event":"exited","exitCode":0}
```

* 先等待带 `command` 的响应，再发送下一条命令。启动响应的命令名是 `launch`。不带 `command` 的通知可以先于响应到达。
* `event = "stopped"` 时查看 `reason`、`frame.source.path` 和 `frame.line`。暂停原因可能是 `entry`、`breakpoint`、`step` 或 `exception`。异常暂停时还会提供 `text`。
* `event = "output"` 表示目标输出片段，按 `category` 分流。若有 `encoding = "base64"`，先将本片段还原为字节，再按流拼接。求值和变量显示中的无效 UTF-8 字节以 `\xNN` 形式展示。
* 断点可能要等文件加载后才能验证。设置时的 `verified = false` 可能表示正在等待验证。后端报告验证失败时，CLI 会发出 `event = "breakpoint"` 通知。
* `success = false` 的命令错误带有 `message`。交互模式可修正后重试。收到 `event = "exited"` 后停止发命令，使用 `exitCode` 判断目标进程的结果。

CLI 正常关闭返回 0，启动选项错误返回 2，批处理命令错误或调试器启动失败返回 1，超时返回 124。目标自然退出时透传其退出码。相同的数值可能来自不同来源，可通过 JSON 的 `event` 和 `message` 区分。脚本停在异常处和脚本已退出是两个不同状态。

## 范围和验证

当前入口面向本地单脚本启动。需要跨多次决策保留现场时，保持同一个 CLI 进程及其管道。脚本启动过快或存在语法错误时，可能直接得到标准错误和退出码。LuaJIT 的部分错误也可能直接退出。Lua 5.1 和 LuaJIT 可能只返回当前协程的调用栈。

构建后可在仓库根目录运行集成测试，按本机已构建的版本选择参数。

```sh
luamake lua test/cli.lua lua54 lua55
```
