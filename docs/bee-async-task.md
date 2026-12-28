# lua-debug 接入 bee.async 和 bee.task 的实验

实验基于 lua-debug `a03441b2`、bee.lua `846baff` 和本次 [CLI](CLI.md)。以下网络和调度改动仅在实验副本中验证。

**建议先用通道通知唤醒 Master 和暂停中的 Worker，保留现有网络层。** 单脚本 CLI 直接使用现有 DAP 后端即可。若将来需要管理多路独立调试会话，可在前端引入 `bee.task`。

## 暂停时的请求延迟

在 Windows 上启动 x64 Lua 5.5，运行同一脚本并停在同一个断点。用一个常驻 CLI 进程从标准输入逐条发送 `eval x+y`，收到上一条 JSON 结果后才发送下一条。每个版本跑两轮，第二轮颠倒版本顺序。每轮先预热 5 次，再记录 100 次。计时从客户端写入命令到读到完整结果，不含启动和首次暂停。

| 实验版本 | 第一次测量的中位数 | 复测中位数 | 复测 P95 |
| --- | ---: | ---: | ---: |
| 原有轮询 | 31.24 ms | 31.02 ms | 31.59 ms |
| epoll 等待通道通知 | 0.23 ms | 0.20 ms | 0.36 ms |
| socket 建连，async 收发并等待通道 | 0.20 ms | 0.16 ms | 0.26 ms |

大部分收益来自消除固定休眠。两个唤醒版本相差约 0.04 ms，差值受机器负载和调度影响。这个测试只衡量本机暂停时的短请求，不能据此推算吞吐量、执行中断延迟或多会话性能。

* [Master](../extension/script/backend/master/mgr.lua) 读完工作通道、输出重定向和网络后，空闲时固定休眠 10 ms。实验把 `masterThread:fd()` 注册到 [common.net](../extension/script/common/net.lua) 已有的 epoll 中，空闲时用 `socket.update(10)` 等待网络或通道。
* [Worker](../extension/script/backend/worker.lua) 原本在处理消息后休眠，收到继续执行的消息也可能多等一次。实验只在暂停或等待初始化时，用 `workerThread:fd()` 等待可读，然后清空通道。运行中的 hook 继续非阻塞检查。
* 通道的 fd 只负责通知。消息应通过 `channel:pop()` 取出，清空队列时 bee 会清除通知。
* [VS Code 代理](../extension/script/frontend/proxy.lua) 另有 `net.update(10)` 和标准输入探测。CLI 没经过这层代理。标准输入和 [重定向输出](../src/luadebug/rdebug_redirect.cpp) 仍有独立的管道，切换为无限等待会有漏读风险。

## bee.async 的兼容性

| 实际测试 | Windows | Linux x64（WSL） |
| --- | --- | --- |
| TCP 本机异步接受、连接、收发 | 通过 | 通过 |
| Unix 域套接字异步接受和连接 | 两者均失败 | 通过 |
| Unix 域套接字通过 bee.socket 建连，异步读写 144 KiB | 通过 | 通过 |
| 通道在每次通知后重新提交 submit_poll | 连续 3 次通过 | 连续 3 次通过 |
| 对 channel:fd() 调用 cancel | 参数类型错误 | 参数类型错误 |

本地调试默认采用 `@$tmp/luadbg_<pid>`。在 Windows 测试机上，`submit_accept` 返回失败且错误码为 0，`submit_connect` 返回 10022。实验在建连阶段用 `bee.socket` 和 `bee.select`，连接成功后使用 `associate`、`readbuf` 和 `writebuf`。该原型只覆盖单个本地 CLI 会话。

如继续迁移，建议保持 [common.socket](../extension/script/common/socket.lua) 的收发接口和 [DAP 分帧器](../extension/script/common/protocol.lua)。读完成后消费数据并重新提交读请求，写入前考虑 `buffered()` 的积压。通道轮询为一次性操作，超时后原请求仍可能有效。需要覆盖连接重试、半关闭、延迟完成、取消、标准流和多会话回归。Windows 的本地建连和通道 fd 取消能力仍需单独处理。

## bee.task 的适用范围

[前端构建](../compile/common/bee.lua) 已包含原生绑定。默认发布目录缺少 `service.lua`。实验将 bee 的 `lualib/?.lua` 加入搜索路径，用一个调度线程创建回显服务，完成 RPC、定时等待并让 `task.run` 返回 42。

[调试虚拟机](../src/luadebug/luadbg/bee_module.cpp) 单独编译并注册 bee 模块。实验为它加入 async、task、time、等待事件的实现和 Lua 绑定，补齐 `lua_KContext`、`lua_KFunction` 的重命名。Windows x64 Lua 5.5 的实验 DLL 从 759296 字节增至 838656 字节。默认服务启动会生成字节码，[内嵌 Lua](../src/luadebug/luadbg/onelua.c) 禁用了字节码加载。使用 `service_source` 传入 `service.lua` 源码，服务回显、定时器和退出码测试均通过。

`task.run` 到调度器退出才返回。启动模块只允许加载一次，多个调试 VM 独立初始化会冲突。任务服务拥有独立 Lua 状态。调试 Worker 需在目标线程的 [hook](../src/luadebug/rdebug_hookmgr.cpp) 中访问暂停现场，变量引用依赖目标栈帧和 VM。把这些引用传给任务服务无法保留现场。

前端可考虑用服务管理多个独立会话、超时和进程退出。若要封装为 AI 工具服务，建议每个任务只持有自己启动的 CLI 子进程，通过命令和 JSON 消息交互，避免把调度器放进被调试脚本。
