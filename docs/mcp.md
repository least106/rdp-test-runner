# 在 Codex 中使用本地 MCP

[首页](../README.md) · [权限与安全](security.md) · [English](mcp.en.md)

Codex 通过标准输入输出（stdio）调用本机执行器，与命令行共用队列和任务 ID。只提交已获[自动审批](security.md#自动审批)的普通权限用例，测试在工具管理的独立桌面运行。手动 RDP、管理员程序和 UAC 仍走原有流程。

## 接入

先[安装或升级到 v0.3.10](installation.md) 并[登记项目](usage.md#登记项目)。适配器也支持已安装的 v0.3.9 执行器。授权与安装分开管理，配置 MCP 不会自动授予用例权限。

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
| `rdp_wait(jobId)` | 可选 `waitSeconds` 为 1 到 45 的整数，默认 30。可选 `until` 为 `started` 或 `finished`，默认等到结束。 |
| `rdp_cancel(jobId)` | 可能中断运行中的测试。先核对本人有权取消的具体任务并请用户确认，发出请求后再查状态。 |

每次新测试先生成并保存 `requestId`，例如用 `[guid]::NewGuid().ToString('N')` 生成 32 位小写十六进制字符串。它也是 `jobId`。提交回执丢失时先查原 ID，若需重发，保持同一 ID 和原请求，避免重复运行。

提交和查询可选传入 `impact`（`background` 或 `blocking`）和带秒及时区的 `neededBy`（如 `2030-05-01T16:00:00+08:00`）。提示只影响当次[估算](usage.md#静默估时)，不改变排位。

按照 [MCP 工具协议](https://modelcontextprotocol.io/specification/2025-11-25/server/tools)，工具在 `structuredContent` 和 JSON 文本中返回经过筛选的结果，保留状态及可用的 `estimate`，省略账号、路径和授权编号。较早的客户端只接收 JSON 文本。

- `waitExpired=true` 表示本次等待到期。任务不会因此取消，可用原 ID 继续等。
- 断开客户端或停止等待不会撤销已发出的提交或取消请求。若返回 `cancellationRequested=true`，仍需用原 ID 核对最终状态。
- `approvalRequired` 表示缺少授权。停止提交，核对权限。
- `isError=false` 只说明工具成功返回结果。测试通过需 `state=passed` 且 `exitCode=0`。通过 MCP 自动提交的任务还要核对 `managed=true` 和 `autoApproved=true`，按原 ID [核对本机结果](usage.md#查询结果)及用例产物。
