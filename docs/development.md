# 开发和回归

[首页](../README.md) · [English overview](../README.en.md)

## 源码目录

从仓库根目录运行 `Install-Skill.ps1`、`Install-Runner.ps1` 和 `Update-Runner.ps1`。源码按职责分目录，发布包保留 `scripts/runner/` 布局，已安装的命令、计划任务和项目登记路径不变。

| 目录 | 职责 |
| --- | --- |
| [src/core](../src/core) | `Session.cs` 筛选 WTS 会话，`Queue.cs` 管理排序、暂停、存活检查与估时，`Dispatch.cs` 处理跨进程互斥、唤醒、派发与回执。`Common.ps1`、`Session.ps1` 提供共享接口 |
| [src/cli](../src/cli) | `rdp-test.ps1` 分发命令。`Invoke-ConsoleTest.ps1` 单独校验控制台和排队任务。同目录还有项目登记、自动授权与空闲时间设置 |
| [src/queue](../src/queue) | [双通道入口](channels.md)、路由、预算、排队和交接。`RdpLane.ps1` 对接已有 RDP 调度，`SandboxPump.ps1` 派发沙盒任务。`Group.ps1`、`LegacyGroup.ps1` 管理连续分组 |
| [src/sandbox](../src/sandbox) | 沙盒授权、启动、来宾执行与状态监视。`Recovery.ps1` 核对实例归属并恢复，`Archive.ps1` 处理重启或重新登录后的归档 |
| [src/desktop](../src/desktop) | `AutoDesktop.ps1` 管理连接生命周期。`JobView.cs`、`ViewClient.cs` 绑定单个任务，查看器不持有队列位置或桌面租约 |
| [src/worker](../src/worker) | `Worker.ps1`、`WorkerSupport.ps1` 执行测试并验证产物。`JobProcess.cs`、`Observation.cs` 校验进程归属并按需观察窗口，`probe/` 存放会话探测脚本 |
| [src/access](../src/access) | `Launch.cs`、`ExitReview.cs` 实现启动与退出助手，`ExitChoices.ps1` 处理逐次确认、跨对话提醒和送达回执 |
| [src/startup](../src/startup) | 自启动管理、过滤、观察与配置恢复，含旧版 PicPick 恢复支持。`Get-StartupDiagnostics.ps1` 只读检查启动来源和会话进程 |
| [src/setup](../src/setup) | 安装、升级历史与移除执行任务。`Update-Runner.ps1` 通过 `refresh` 票据排队，负责备份、替换、自检和回滚 |
| [skills/rdp-test-runner](../skills/rdp-test-runner) | Skill 与调用脚本。`Build-Mcp.ps1` 在握手前编译服务和提交组件，`McpServer.cs` 负责协议收发和并发控制，`McpTools.cs` 处理参数与回执筛选，`McpAdmission.cs` 核对已编译组件、管理运行空间和本次调用的计时 |
| [projects](../projects) | 独立窗口示例和 [FrameRai 旧入口适配器](installation.md#framerai-reimportmonitor)，按项目单独部署。`Install-Comparison.ps1`、`Resolve-Comparison.ps1` 为每个任务校验并绑定对照清单 |
| [tests](../tests) | 按职责分组的离线回归、测试辅助程序及 `live/` 中的真实桌面验收 |
| [prototypes/queue](../prototypes/queue) 与 [prototypes/sandbox](../prototypes/sandbox) | 故障注入、资源采样、人工演练和旧命令的转发脚本。发布包不依赖这两个目录 |
| [tools](../tools) | 源码与发布包路径映射、发布前升级历史维护 |

[RunnerLayout.ps1](../tools/RunnerLayout.ps1) 只在 `src/<模块>` 下查找 `Get-RdpRunnerFiles` 和安装工具清单中的文件。每个部署路径必须恰好对应一个源文件。移动模块时保留文件名和模块内相对路径，核对源码入口的路径校验及升级历史。请勿直接执行 `src/setup` 中尚未与依赖放在一起的安装脚本。

安装和升级时，系统编译器把会话、队列、调度和桌面连接所需的非图形代码编译为 `RdpCore.dll`，普通权限进程按需加载。Viewer.cs 的 ActiveX 连接和登录逻辑只编入桌面宿主，桌面查询无需反复编译。源码回归可在进程内编译。提升权限的临时助手编入所需的会话查询代码，不加载该调度库。

提交与实际派发分别复核桌面归属和快照。原始请求一旦写入，派发回执丢失也不能再次启动同一任务。文件通知仅用于提前唤醒，调度器在锁内重新读取记录。连接期间可查队列，禁止并行创建第二个桌面。跨线程等待不要持有线程绑定的互斥锁。

StartupManager.cs 提供按需界面，StartupStore.cs 和 StartupPolicy.cs 分别负责原始入口、恢复和准入。StartupFilter.cs 只接收已登记入口的内容摘要。回归用内存模拟 Run 项、临时快捷方式和独立的非输入桌面。

StartupObservation.cs 由连接器采样，管理器只读展示。仅处理通过归属校验的自动登录，前 12 秒按连接器约 400 毫秒的轮询间隔采样，随后约每 2 秒一次，约 45 秒后停止。同路径的并发实例先合计工作集，再求各采样中的最大值。仅保留最近一次登录的摘要，按登录时间和会话号与连接器回执匹配。任何一项诊断失败均不改变授权、队列、空闲计时或注销判断。

在 `ConnectChild` 前，连接器只在已确认的控制台会话采集基线。登录后的 45 秒内复用现有进程枚举，约每两秒对比一次。内存中按完整路径分组，并按 PID 和创建时间判断原实例是否存活。仅保存名称摘要、变化类型、相对时间和覆盖度，读取时绑定来源会话、目标会话、登录时间和本轮连接标识摘要。采样会漏掉短暂变化，部分进程可能不可读。打包应用清单仅在显式诊断时枚举，不增加排队或登录的清单扫描。

### 静默估时

CLI 在返回队列视图或未完成任务状态时计算估算。先在锁内取得队列顺序，再在锁外按提交者收件箱查最近 30 天的 128 个请求。仅使用与原始请求绑定的成功回执，忽略无效、超大或无法读取的文件。`TimingContext` 只在返回给调用方时结合截止时间和工作依赖，缺失的时间不按零计算。历史与预测不能参与授权、超时、取消或派发决策。普通任务按工作进程记录的开始到结束计时，旧入口只知道取得和归还位置的时刻，按账号在本机最多保留 64 条占用样本。

执行器启动从 `requestedAt` 算到 `started`。交接从前项 `finished` 算到本项 `requestedAt`，仅选下一项已在等待、同一来源与目标会话、模式一致的相邻成功派发。请求按派发时间及队列序号排序。失败、人工操作和交接保护会中断配对。没有独立派发记录的旧入口无法分离交接时间，混合队列保留未知。历史间隔可能包含当时的暂停、共享锁等待或更新开销。

从各阶段最近 20 个可比样本中选取长于当前已用时间的记录。至少 3 条才估算，先累加再向上取整。慢情形累加各阶段 P80，不能解释为整体 P80。排队超时风险只计算到实际派发，交付期限还包括本项启动与执行。

可信度按最弱环节给出。样本不足或缺失时为未知，3～4 条为低，5～9 条或跨快照参考为中，至少 10 条稳定样本为高。若最大耗时同时超过中位数的 3 倍和中位数加 2 秒，降为低。进行中超过可估范围时返回低可信度及空值。已启动的执行器若耗时超过同一异常门槛，暂不使用常规执行时长推断交接。此判断不取消、不重试、不写入历史。

`Test-Estimates.ps1` 用临时收件箱覆盖快照变化、正在执行的任务、排队累加、交接保护和不可信回执。`Test-LegacyTiming.ps1` 检查旧入口的计时边界。`Test-Core.ps1` 验证统计计算。

## 离线回归

在仓库根目录使用普通权限的 64 位 PowerShell 7.6+（7.x）。回归入口也会运行双通道队列、路由、恢复、命令超时和轮换的离线测试。需要已安装执行器或真实沙盒的演练独立运行。每组使用独立进程，默认同时运行两组，用 `-Parallelism` 设置 1 到 6 组。失败不自动重试，每次运行的日志和 `summary.json` 位于 `.deps/offline/<ID>/`。

验证升级时，准备 [v0.4.0](https://github.com/least106/windows-background-ui-runner/releases/tag/v0.4.0) 或 [v0.3.22](https://github.com/least106/windows-background-ui-runner/releases/tag/v0.3.22) 的原始 ZIP 和当前检出构建的候选包。将 `$stableZip` 指向旧包，`$kit` 指向解压后的 `rdp-test-runner` 目录，运行 `.\tests\install\Test-QueuedUpgrade.ps1 -StablePackage $stableZip -CandidateRoot "$kit\scripts\runner"`。脚本核对旧包摘要和候选源码，在临时目录编译原版，用文件占用触发回滚，再验证升级和重复安装。计划任务使用替身，队列和锁与日常安装隔离。

~~~powershell
.\tests\Invoke-OfflineTests.ps1 -List
.\tests\Invoke-OfflineTests.ps1
.\tests\Invoke-OfflineTests.ps1 -Suite Mcp,McpQueue,Group
~~~

离线测试按需在 `.deps/test-runner/` 生成与安装包布局相同的测试副本，文件内容改变后使用新目录。新增 `Test-*.ps1` 时先在入口里归类，否则检查会报错。`InputIsolation`、`Recovery`、`DesktopLoss` 需要专用桌面，只能单独运行。`ConsoleTest` 使用模拟会话和静默程序。

| 关注点 | 推荐组 |
| --- | --- |
| [MCP](mcp.md) 请求、回执和多客户端交接 | `Mcp` 用临时便携包和模拟 CLI 验证协议。`McpQueue` 使用真实 CLI 和模拟调度器 |
| 双通道 Skill 与 MCP | `tests/mcp/Test-Background.ps1` 使用两个 stdio 客户端和隔离注册表目录，验证同 ID、重复提交、授权撤销、取消和空闲释放。保持连接只查询状态，超过 30 秒后再次预检应新建运行空间并拒绝已撤销的授权。沙盒进程由测试锁代替。真实回收和项目断言需分别核对 |
| 交接和退出提醒 | `ReviewDelivery`、`ReviewRecovery`、`Worker`、`JobProcess` |
| 分组、快照绑定与旧入口 | `Group`、`LegacyGroup`、`ComparisonAdapter`、`ComparisonApproval` |
| 观察与按需显示 | `Observation`、`WindowCapture`、`JobView` |
| 双通道队列 | `LaneStore`、`Routing`、`RdpLaneRecovery`、`SandboxFairness` |
| 沙盒执行与回收 | `SandboxLab`、`SandboxRecovery`、`SandboxRotation`、`SandboxCommandTimeout` |
| 安装与升级 | `RunnerLayout`、`Skill`、`Upgrade`、`QueuedUpgrade`、`UpgradeHistory` |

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

`tests/queue/Test-Queue.ps1 -FullGrace` 另测完整的 60 秒等待期。分别运行 `tests/access/Test-ExitReview.ps1 -SlowDispatch` 和 `tests/access/Test-ExitReview.ps1 -SlowPreparation`，用真实文件锁模拟约 30 秒接单和 24 秒校验。两项都不请求提升权限。

排查相邻任务交接时，分别计算上一项 `finished` 到下一项 `requestedAt` 的间隔、下一项 `requestedAt` 到 `started` 的执行器启动耗时。排队派发的 `<id>.dispatch.json` 在 `timing` 下记录队首时间、忙碌次数、最终一轮锁等待、队列扫描、会话和快照复核等耗时。计数可能跨多轮，不能把一次扫描的毫秒数当作全部等待时间。

## 独立 RDP 验证

`tests/desktop/Test-DesktopHost.ps1` 在非输入桌面加载系统连接控件，不发起登录。`tests/live/Test-InputIsolation.ps1` 需要已经登记窗口示例的独立 RDP。它统计工作桌面前台窗口及输入变化次数，不记录坐标、按键内容或窗口标题。采样本身无法确认每次输入的来源。`tests/live/Test-Recovery.ps1` 和 `tests/live/Test-DesktopLoss.ps1` 需要另外登记 [恢复测试清单](../tests/recovery/desktop-tests.json) 并预留专用测试会话。
