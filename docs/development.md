# 开发和回归

[首页](../README.md) · [English overview](../README.en.md)

## 模块职责

| 文件 | 职责 |
| --- | --- |
| `Session.cs` | WTS 枚举、会话身份和唯一候选筛选 |
| `Update-Runner.ps1` | 通过原有 refresh 票据进入本机队列，备份、替换、自检和回滚。更新路径和命令只在更新进程内使用 |
| `Queue.cs` | 排序、存活检查、超时、暂停、保留队列位置、退出优先级和耗时分布 |
| `Dispatch.cs` | 跨进程互斥、唤醒、队首派发、调度回执 |
| `Observation.cs`、`JobProcess.cs` | 按任务建立临时管道，校验进程归属，按需读取测试窗口和前台客户区 |
| `ViewClient.cs`、`JobView.cs` | 复用窗口启动器和观察管道，绑定单个任务。查看器在来源会话显示画面，不持有队列位置或桌面租约 |
| `Group.ps1` | 用一个队列位置串行派发多个子任务。组摘要只记录进度，独立执行回执决定结果 |
| `LegacyGroup.ps1` | 复用组位置，检查剩余时间、受管会话和旧入口回执。FrameRai 只接受已链接目录下的两份对照快照 |
| `projects/framerai/Install-Comparison.ps1`、`Resolve-Comparison.ps1` | [一次性适配旧入口](installation.md#framerai-reimportmonitor)，在各任务目录内校验并绑定清单。适配器单独从源码部署 |
| `Queue.ps1`、`Session.ps1` | 原调用接口、磁盘格式、项目权限复核和系统调用 |
| `Invoke-ConsoleTest.ps1` | 显式本机测试的独立入口，校验当前控制台和原排队任务，不经过 RDP 工作进程 |
| `ExitChoices.ps1` | 一次性退出选择、跨对话提醒和送达确认 |
| `AutoDesktop.ps1`、`WorkerSupport.ps1` | 连接生命周期、工作进程和产物验证 |
| `skills/rdp-test-runner/scripts/McpServer.cs`、`McpTools.cs` | 可选的本地 stdio 接口。协议收发和并发控制与工具参数、回执筛选分开维护 |
| `PicPickStartup.cs`、`Set-PicPickStartup.ps1` | 登录归属复核与旧版 PicPick 恢复支持 |
| `Get-StartupDiagnostics.ps1` | 只读检查启动来源和受管会话的进程 |

安装和升级时，系统编译器把会话、队列、调度和桌面连接所需的非图形代码编译为 `RdpCore.dll`，普通权限进程按需加载。Viewer.cs 的 ActiveX 连接和登录逻辑只编入桌面宿主，桌面查询无需反复编译。源码回归可在进程内编译。提升权限的临时助手编入所需的会话查询代码，不加载该调度库。

提交与实际派发分别复核桌面归属和快照。原始请求一旦写入，派发回执丢失也不能再次启动同一任务。文件通知仅用于提前唤醒，调度器在锁内重新读取记录。连接期间可查队列，禁止并行创建第二个桌面。跨线程等待不要持有线程绑定的互斥锁。

StartupManager.cs 提供按需界面，StartupStore.cs 和 StartupPolicy.cs 分别负责原始入口、恢复和准入。StartupFilter.cs 只接收已登记入口的内容摘要。回归用内存模拟 Run 项、临时快捷方式和独立的非输入桌面。

StartupObservation.cs 由连接器采样，管理器只读展示。仅处理通过归属校验的自动登录，前 12 秒按连接器约 400 毫秒的轮询间隔采样，随后约每 2 秒一次，约 45 秒后停止。同路径的并发实例先合计工作集，再求各采样中的最大值。仅保留最近一次登录的摘要，按登录时间和会话号与连接器回执匹配。任何一项诊断失败均不改变授权、队列、空闲计时或注销判断。

### 静默估时

CLI 在返回队列视图或未完成任务状态时计算估算。先在锁内取得队列顺序，再在锁外按提交者收件箱查最近 30 天的 128 个请求。仅使用与原始请求绑定的成功回执，忽略无效、超大或无法读取的文件。`TimingContext` 只在返回给调用方时结合截止时间和工作依赖，缺失的时间不按零计算。历史与预测不能参与授权、超时、取消或派发决策。普通任务按工作进程记录的开始到结束计时，旧入口只知道取得和归还位置的时刻，按账号在本机最多保留 64 条占用样本。

执行器启动从 `requestedAt` 算到 `started`。交接从前项 `finished` 算到本项 `requestedAt`，仅选下一项已在等待、同一来源与目标会话、模式一致的相邻成功派发。请求按派发时间及队列序号排序。失败、人工操作和交接保护会中断配对。没有独立派发记录的旧入口无法分离交接时间，混合队列保留未知。历史间隔可能包含当时的暂停、共享锁等待或更新开销。

从各阶段最近 20 个可比样本中选取长于当前已用时间的记录。至少 3 条才估算，先累加再向上取整。慢情形累加各阶段 P80，不能解释为整体 P80。排队超时风险只计算到实际派发，交付期限还包括本项启动与执行。

可信度按最弱环节给出。样本不足或缺失时为未知，3～4 条为低，5～9 条或跨快照参考为中，至少 10 条稳定样本为高。若最大耗时同时超过中位数的 3 倍和中位数加 2 秒，降为低。进行中超过可估范围时返回低可信度及空值。已启动的执行器若耗时超过同一异常门槛，暂不使用常规执行时长推断交接。此判断不取消、不重试、不写入历史。

`Test-Estimates.ps1` 用临时收件箱覆盖快照变化、正在执行的任务、排队累加、交接保护和不可信回执。`Test-LegacyTiming.ps1` 检查旧入口的计时边界。`Test-Core.ps1` 验证统计计算。

## 离线回归

在仓库根目录使用普通权限的 64 位 PowerShell 7.6+（7.x）。每组使用独立进程，默认同时运行两组，用 `-Parallelism` 设置 1 到 6 组。失败不自动重试，每次运行的日志和 `summary.json` 位于 `.deps/offline/<ID>/`。

~~~powershell
.\tests\Invoke-OfflineTests.ps1 -List
.\tests\Invoke-OfflineTests.ps1
.\tests\Invoke-OfflineTests.ps1 -Suite Mcp,McpQueue,Group
~~~

新增 `Test-*.ps1` 时先在入口里归类，否则检查会报错。`InputIsolation`、`Recovery`、`DesktopLoss` 需要专用桌面，只能单独运行。`ConsoleTest` 使用模拟会话和静默程序。

| 关注点 | 推荐组 |
| --- | --- |
| [MCP](mcp.md) 请求、回执和多客户端交接 | `Mcp` 用临时便携包和模拟 CLI 验证协议。`McpQueue` 使用真实 CLI 和模拟调度器 |
| 交接和退出提醒 | `ReviewDelivery`、`ReviewRecovery`、`Worker`、`JobProcess` |
| 分组、快照绑定与旧入口 | `Group`、`LegacyGroup`、`ComparisonAdapter`、`ComparisonApproval` |
| 观察与按需显示 | `Observation`、`WindowCapture`、`JobView` |
| 安装与升级 | `Skill`、`Upgrade`、`QueuedUpgrade`、`UpgradeHistory` |

## 打包和升级历史

`Session.ps1` 的 `Get-RdpRunnerVersion` 统一提供编译和加载所用的程序集版本。`McpServer.cs` 的 `serverInfo.version` 与发行版本同步，由 `Mcp` 回归检查。各功能对旧执行器的最低版本要求独立维护。

在仓库根目录运行 `.\Install-Skill.ps1 -PackagePath .\rdp-test-runner.zip`。包内的 `UpgradeHistory.json`、`UpgradeHistory.ps1` 和更新脚本配套分发，无需放到执行器安装目录。升级器核对规范化后的源码摘要，旧程序集按版本检查。编译完成后按原始字节核对备份，发现本机文件变化就停止替换。

发布前从已核实的上一版正式 ZIP 补齐变更文件的摘要。先预览，核对列表后才加 `-Write`，再次预览应显示 `changed=0`。摘要须来自独立可信的发布记录。工具不执行旧代码，不从本机安装目录采集摘要。增删文件时先人工检查 `Get-RdpRunnerFiles` 和历史清单，只有旧版确实缺少的文件才允许 `null`。新文件先手工登记为 `[null]`。

~~~powershell
.\tools\Update-UpgradeHistory.ps1 -PreviousPackage $previousZip -Sha256 $publishedHash
~~~

## 排查调度

MCP 每个连接最多同时处理 4 次工具调用，等待最多占 2 个位置，状态与取消保留 1 个位置。输入每行最多 64 KiB，单次 CLI 回执上限为 1,048,576 个 UTF-16 代码单元。标准输出只传递 JSON-RPC，不转发 CLI 标准错误或项目原始输出。适配器不保存任务状态。

真实验收按[连续对照说明](usage.md#framerai-reimportmonitor)核对三项共用同一组 ID、队列序号和受管会话，子任务 ID 各异。通过 MCP 提交时，先验证未授权拒绝，再用已获授权的一对快照提交，换客户端按原 ID 等待。回执应与原任务逐项一致。超时后等待旧任务和共享锁释放，禁止重放仍在执行的子项。

`Test-Queue.ps1 -FullGrace` 另测完整的 60 秒等待期。分别运行 `Test-ExitReview.ps1 -SlowDispatch` 和 `Test-ExitReview.ps1 -SlowPreparation`，用真实文件锁模拟约 30 秒接单和 24 秒校验。两项都不请求提升权限。

排查相邻任务交接时，分别计算上一项 `finished` 到下一项 `requestedAt` 的间隔、下一项 `requestedAt` 到 `started` 的执行器启动耗时。排队派发的 `<id>.dispatch.json` 在 `timing` 下记录队首时间、忙碌次数、最终一轮锁等待、队列扫描、会话和快照复核等耗时。计数可能跨多轮，不能把一次扫描的毫秒数当作全部等待时间。

## 独立 RDP 验证

`Test-DesktopHost.ps1` 在非输入桌面加载系统连接控件，不发起登录。`Test-InputIsolation.ps1` 需要已经登记窗口示例的独立 RDP。它统计工作桌面前台窗口及输入变化次数，不记录坐标、按键内容或窗口标题。采样本身无法确认每次输入的来源。`Test-Recovery.ps1` 和 `Test-DesktopLoss.ps1` 需要另外登记 [恢复测试清单](../tests/recovery/desktop-tests.json) 并预留专用测试会话。
