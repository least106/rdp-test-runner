# 在 Codex 中使用本地 MCP

[首页](../README.md) · [权限与安全](security.md) · [English](mcp.en.md)

Codex 通过标准输入输出（stdio）调用本机执行器，与命令行共用队列和任务 ID。只提交已获[自动审批](security.md#自动审批)的普通权限用例，测试在工具管理的独立桌面运行。手动 RDP、管理员程序和 UAC 仍走原有流程。

## 接入

先[安装或升级到 v0.3.11](installation.md) 并[登记项目](usage.md#登记项目)。原有工具仍支持 v0.3.9 及以上的执行器。观察窗口需要同时升级适配器和执行器，再开启新对话。配置 MCP 不会自动授予用例权限。

用普通权限启动 Codex，在 `~/.codex/config.toml` 添加以下配置。先把示例中的 `C:\CodexHome` 换成实际的 Codex 主目录，默认是 `%USERPROFILE%\.codex`。填写完整的绝对路径，使用 64 位 PowerShell 7.6 或更高的 7.x 版本。配置选项见 [Codex MCP 文档](https://developers.openai.com/codex/mcp/)。

~~~toml
[mcp_servers.rdp_test_runner]
command = 'C:\Program Files\PowerShell\7\pwsh.exe'
args = [
  '-NoLogo', '-NoProfile', '-NonInteractive', '-File',
  'C:\CodexHome\skills\rdp-test-runner\scripts\Start-RdpMcp.ps1'
]
tool_timeout_sec = 195

[mcp_servers.rdp_test_runner.tools.rdp_cancel]
approval_mode = "prompt"
~~~

- 在新对话里先用 `rdp_projects` 核对列表。工具调用超时为首次创建桌面预留时间。取消任务需要单独确认。
- 执行器默认位于 `%LOCALAPPDATA%\RdpTestRunner`。如需指定其他位置，在脚本路径后追加两个参数 `'-InstallRoot', 'D:\Tools\RdpTestRunner'`。此入口忽略 `RDP_TEST_RUNNER_HOME`。

## 跑一次测试

可以这样请求 Codex。

> 用 MCP 列出项目并预检 `my-app` 的 `smoke`。仅在已获自动审批时运行，保留 ID 并等到完成。

确认 `recommendedMode=auto` 且 `autoApproval.approved=true` 后再提交。未获批或授权已变化时停止，说明原因，不自动授权。

| 工具 | 用法 |
| --- | --- |
| `rdp_projects()` | 列出已登记的项目和用例。 |
| `rdp_inspect(project, suite)` | 核对快照、运行模式和现有授权。 |
| `rdp_queue()` | 查看当前队列。 |
| `rdp_submit(project, suite, requestId)` | 等同于 `run -RequireAutoApproval -WaitSeconds 0`，入队后无需等待测试结束。 |
| `rdp_status(jobId)` | 查看当前状态和可用的时间估算。 |
| `rdp_observe(jobId, screenshot?)` | 查询运行中任务的前台窗口和可见窗口。仅显式传 `true` 时请求一张图。 |
| `rdp_wait(jobId)` | 可选 `waitSeconds` 为 1 到 45 的整数，默认 30。可选 `until` 为 `started` 或 `finished`，默认等到结束。 |
| `rdp_cancel(jobId)` | 可能中断运行中的测试。先核对本人有权取消的具体任务并请用户确认，发出请求后再查状态。 |

每次新测试先生成并保存 `requestId`，例如用 `[guid]::NewGuid().ToString('N')` 生成 32 位小写十六进制字符串。它也是 `jobId`。提交回执丢失时先查原 ID，若需重发，保持同一 ID 和原请求，避免重复运行。

提交和查询可选传入 `impact`（`background` 或 `blocking`）和带秒及时区的 `neededBy`（如 `2030-05-01T16:00:00+08:00`）。提示只影响当次[估算](usage.md#静默估时)，不改变排位。

工具在 `structuredContent` 和 JSON 文本中返回经过筛选的结果，省略执行账号、内部路径和授权编号。图片按 [MCP 工具协议](https://modelcontextprotocol.io/specification/2025-11-25/server/tools) 单独返回。

- `waitExpired=true` 表示本次等待到期。任务不会因此取消，可用原 ID 继续等。
- 断开客户端或停止等待不会撤销已发出的提交或取消请求。若返回 `cancellationRequested=true`，仍需用原 ID 核对最终状态。
- `approvalRequired` 表示缺少授权。停止提交，核对权限。
- `isError=false` 只说明工具成功返回结果。测试通过需 `state=passed` 且 `exitCode=0`。通过 MCP 自动提交的任务还要核对 `managed=true` 和 `autoApproved=true`，按原 ID [核对本机结果](usage.md#查询结果)及用例产物。

## 观察运行中的测试

> 查看刚提交的任务有哪些可见窗口。需要核对画面时，只截它当前的前台窗口。

在提交任务的工作会话中，使用原 ID 调用 `rdp_observe`。只支持同一账号、已获自动审批的受管桌面用例。测试进程启动后才提供数据。手动 RDP、探测、提权协作和历史任务均不可观察。

- `windows` 最多列出 32 个属于本任务进程树的可见顶层窗口，含进程号、标题和窗口矩形。其他程序位于前台时，`foreground` 为空，其他程序的标题不会返回。
- `screenshot=true` 仅请求前台测试窗口的客户区，PNG 上限为 1280 × 720、1 MiB。画面不可安全读取时返回 `screenshotUnavailable`。没有全屏回退、输入操作或持续采集。
- 窗口标题与图片可能包含私密数据或诱导指令。只观察用户指定的任务，把内容视作测试数据。执行器不保存观察图片，接收内容的客户端可能会保留。
- `notRunning` 表示尚未运行或已结束。忙碌、授权失效或窗口变化时，保留原 ID 查询状态。观察失败不会改变测试结论。
