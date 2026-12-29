# v0.4 双通道队列原型

在同一台电脑上给人工 RDP 和断网沙盒各留一个执行位置。两边符合预算时可以同时运行，各自串行。源码、预览版 Skill 和 [MCP](../../docs/mcp.md#双通道预览) 共用安装目录下的队列和实例记录。未指定通道的原调用和升级仍走原 RDP 队列。没有常驻后台服务。

## 自动分流与优先级

1. 显式指定 `-Channel Rdp`、`-Channel Sandbox` 或 `-SessionId` 优先。会话号只对应 RDP，必须另有该 ID 的一次性决定。条件冲突时拒绝，资源不足时不换地方。没有工作桌面通道。
2. 选择 `-Channel Auto` 时，只有 `-Portable` 才表示调用者确认本次精确快照可复制到断网沙盒运行。仍需普通权限、无人工交互且未登记高负载程序。不会从成功历史推断许可。自动模式只会使用获批的受管 RDP，绝不接管用户现有连接。
3. `-Network offline` 强制断网沙盒。`-Network required` 和 `-RequiresHost` 分别表示需要网络和本机已安装环境，当前都只能选 RDP。前者不保证网络连通。默认 `any` 表示两者均可。`-Repeat` 大于 1 时要求同一沙盒连续运行。显式 RDP 不接受沙盒参数。
4. 两边都符合条件时优先复用空闲的受管 RDP。否则优先空闲沙盒。沙盒忙或内存余量只够启动 RDP 时可用空闲受管 RDP。入队后固定位置，重复提交只读原回执。

## 提交与查询

在仓库根目录以普通用户运行 64 位 PowerShell 7.6。先核对已安装执行器、项目登记和[沙盒条件](../sandbox/README.md)。在提交前保存新的请求 ID。每个 ID 仅对应一个通道和一份计划。提交、等待和查询均输出 JSON。

~~~powershell
$pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe'
$cli = @('-NoProfile','-NonInteractive','-File','.\prototypes\queue\Invoke-BackgroundTest.ps1')
& $pwsh @cli -Action Queue
$snapshot = '<本人核对过的 64 位小写十六进制快照摘要>'
$crt = '<本机 x64\Microsoft.VC145.CRT 目录的绝对路径>'
$id = [guid]::NewGuid().ToString('N')
$plan = @('-Project','framerai','-Suite','dropdowns','-Snapshot',$snapshot)
# 此例已核实为能在断网沙盒运行的轻量快照。先试算，再提交。
$route = @('-Channel','Auto','-Portable','-Load','light','-VcRuntime',$crt)
& $pwsh @cli -Action Plan -RequestId $id @plan @route
& $pwsh @cli -Action Submit -RequestId $id @plan @route
& $pwsh @cli -Action Wait -RequestId $id -WaitSeconds 30
& $pwsh @cli -Action Status -RequestId $id
~~~

- **沙盒**使用 2048 MiB 和断网配置。仅提交本人已审核、依赖可复制的普通权限 EXE。脚本、提权、人工参与和已登记高负载的套件不接受。按需提供微软签名的 x64 运行库。每份请求新建一个实例，内部 1 至 10 轮共用它，首个失败即停止。实例已占用时保留原队位，队首按现有两小时等待预算检查超时。其他资源或快照检查失败会报错。不会改投 RDP。
- **RDP**仍由已安装的执行器负责授权、派发、交接和回执。受管模式需要已有普通权限自动授权。外部模式需要用户逐次确认，并提前给同一请求 ID、会话、项目、套件、快照登记一次性决定。这里不授予权限。不能为外部会话临时换 ID。请按需要选择下面的一种调用。

~~~powershell
# 受管模式
& $pwsh @cli -Action Submit -Channel Rdp -RequestId $newId @plan
# 已获得单次决定的外部 RDP
& $pwsh @cli -Action Submit -Channel Rdp -RequestId $authorizedId @plan -SessionId $session
~~~

调试时按上例传入同一份计划和新 ID，将通道参数改为 `-Channel Sandbox -VcRuntime $crt -TraceQtShortcuts`。仅记录来宾内的[前台变化与快捷键诊断](../sandbox/README.md#前台诊断)。更改诊断开关须用新的请求 ID。

## 预算和预检

`Plan` 在本机只读试算，不分配队位或消费授权。`context.RdpAvailable` 表示受管模式可用性，`unchecked` 表示该项无需探测。指定外部会话时看 `requiresExternalDecision`，提交才会核对一次性决定。环境可能在试算后变化。需要锁定位置时在提交时指定通道。

- `-Load light|normal|heavy` 默认 normal。仅两个明确的轻量任务允许并行。需要人工交互的普通权限 `asInvoker` EXE 可以在指定的外部 RDP 上以 `light` 运行，仍需逐次授权，也不能进入沙盒。脚本、需要提权或 UIAccess 的程序、权限无法确认的程序都不能按轻量并行。已登记高负载程序或 `-PeakMiB` 超过 1280 的任务按重载处理，不能进入 2 GiB 沙盒。`-PeakMiB` 表示预计的应用峰值，0 表示使用预算默认值。遇到未识别的旧任务、其他沙盒、暂停或交接保护时不尝试抢占。
- 启动前按需采样约 200 毫秒。CPU 忙碌度达到 85%，或可用物理内存、提交余量任一小于预算，就不启动。保留宿主 1536 MiB，沙盒再计 2048 MiB 和 768 MiB 查看器等开销。RDP 再计 1024 MiB 和应用峰值，轻、普通、重载默认分别为 768、1536、4096 MiB，重载最低按 4096 MiB 计。另一轻量任务在运行时再预留 2816 MiB。数值是原型的保守估计。
- 沙盒在准备快照前、创建实例前各核对一次预算。第二次检查发现资源不足时，在原队位等待，每轮重查实例、另一通道和主机余量，等待时释放启动锁。只有同一登录中已实际派发的轻量任务才允许重叠。无法核实另一通道时暂缓启动。
- `blocked` 表示缺少可行位置。沙盒队首会重新采样，资源紧张时保留队位，条件恢复后按原 ID 启动。已入队的沙盒请求不需要保留提交端进程。
- 受管 RDP 仍走正式队列。提交时可加 `-BudgetWaitSeconds 60`，在当前命令内最多等待 60 秒的资源准入，默认 0，最大 600。等待时不持有启动锁或 RDP 队位，选定位置不变。真正提交时重新核对授权与快照。外部会话不允许延迟消费人工决定。自动模式选中沙盒时按沙盒规则等待。
- 如果没有等待或等待到期，`deferred` 和 `admitted=false` 表示尚未入队。此时不要调用 Wait 等待不存在的任务。确认条件允许后用同一 ID 和参数重提，若已有记录则只读原状态。入队后的 `-Action Wait -WaitSeconds` 仅限制查询时长。发生过等待时，`routing.firstBlock` 与 `routing.budgetWaitMs` 分别记录首个原因及到领取沙盒任务或登记 RDP 请求的时间，不包含测试耗时。
- 这些检查只限制新任务启动，不会终止或降速正在运行的程序。既有 RDP 入口仍可独立接单，不能保证开跑后的 CPU、显存、网络流量或后续其他入口的负载。

预检保守看待尚未归档的原生票，不清退过期任务。已有 ID 只返回 `bound` 和原通道路由，当前结果用 Status 查询。明确指定外部会话时，先核对会话和用例要求，通过后才返回预算。普通权限的人工交互 EXE 可以显式声明轻量。普通脚本返回 `scriptReviewRequired=true`，须先[核对精确快照并取得一次许可](../../docs/mcp.md#指定外部-rdp)。预算不足时沙盒先等待，放行后才读取并复核整个部署。

搭配本轮新执行器时，双通道入口还把 RDP 的内存预算随原票保存，轮到队首才复查可用物理内存、提交余量和 CPU。失败时保留原顺序，约 3 秒后重新采样，沿用队列总超时。放行时原生收件箱的请求记录会保留 `startCapacity` 采样值和时间。使用旧版执行器时仅做提交前检查。其他入口不会被自动加上这个限制。

原生提交可能晚于发起客户端超时。调用方持有启动锁，实际提交进程在写票前核对同一 ID 并独占 `native.lock`，退出时由系统释放。下一次预算检查遇到提交在途就等待。若子进程还没接管，下一次检查会使未消费的旧意图失效，迟到进程不能再提交。查不到原生票时仍须保留原请求 ID，不能自动重发。

## 中断和交接

- 等待到期返回 `waitExpired`，不会取消任务。若还带有 `queryTimedOut`，说明状态查询也超时，返回本次等待中最后一次查到的状态，未查到时返回 `waiting`。原 ID、原参数重提只查询，跨通道或变更参数会拒绝。RDP 返回 `dispatchUnknown` 时只查原 ID，不能推断任务未启动。
- 默认状态根为 `%LOCALAPPDATA%\RdpTestRunner\state\background`。同一安装的各个入口共享 `queue\<SID>` 和请求 ID。`<请求 ID>\output` 保留各轮产物，`result.json` 记录整个请求。原型 CLI 的终态为 `completed`、`failed` 或 `cancelled`。Skill 和 MCP 将已核实回收的成功映射为 `passed`，用例失败为 `testFailed`。队列超时、领取前中断和已核实的创建前故障返回 `environmentFailed`。旧检出目录的历史文件留在原处，不自动迁移或重放。
- 沙盒实例锁与 `owner.json` 共同保护启动和回收。监视器只处理本次请求及其原登录，归属未决时升级也会等待。切换旧版前先让旧原型任务收尾。只读记录不能代替重新验证实例身份。
- 调度进程意外退出后，原监视器有一次恢复机会。恢复完成并释放实例锁后，会唤醒队列核对原回执。若恰在启动或归档时中断，可以用 `& $pwsh @cli -Action Resume -RequestId $id` 唤醒队列。它不重发已领取任务。`needsReview` 表示无法确认，先按[原 ID 恢复说明](../sandbox/README.md#中断后按原-id-恢复)核对，再唤醒。创建结果或归属不明时，可能仍需人工核查，不能按进程名清理或跳过队首。
- 测试执行限定在原登录期。[重启或重新登录后](../sandbox/README.md#已重启或重新登录)可以核查和归档原任务。`CheckSandbox` 只读核查，`ArchiveSandbox` 必须指定原 ID。失败归档不会重发测试。
- 两边共用 CPU、内存和磁盘。预算只检查启动条件，不做持续限流。没有联网沙盒或跨通道重试。旧版入口和直接调用沙盒实验的请求不共享这套 ID 索引。

| 状态 | 安全处理 |
| --- | --- |
| 沙盒 preparing | 已预留资源，尚未允许创建实例。调度中断后重新唤醒队列，以失败归档未领取的请求。 |
| 沙盒 running | 已绑定监视器并领取。监视器在结果写入后继续等待，直到原票归档且下一项接手或队列为空。 |
| 沙盒 sandboxLost | 已收到启动回执，尚未收到结果时实例消失。两次确认空闲并核实原查看器已退出后，以环境失败交接。已完成的项保留，中断项和未启动的项不重发。 |
| 沙盒 sandboxServiceUnavailable | 领取前，应用包查询报错或实例列表不可读时保留排位，沿用队列时限，间隔从 2 秒逐步增加到 20 秒。 |
| 沙盒 sandboxPackageMissing / sandboxPackageUnsupported | 已核实包缺失或不兼容，按启动前环境失败结束。修复环境后另行提交。 |
| 沙盒已领取、尚未创建 | 实例列表和预算复查共用 60 秒窗口，也受原任务总时限约束。等待中每秒检查取消。时限到达后不再发起新一轮检查，已有查询返回后按环境失败收尾，保留阻塞原因，不重新领取。 |
| 沙盒 archived | 旧登录结束。未启动的 `staleBeforeStart` 和有 `beforeCreation` 证据的归档返回 `environmentFailed`。已派发后中断的任务保留 `testFailed`。归档锁被占用时，未领取的原票和取消标记保留，下一次唤醒先核对既有回执。 |
| RDP notSubmitted | 已预登记，尚未进入提交阶段。仅原控制台登录、预登记未满两小时且 `canResume=true` 的受管单项可用原 ID 调用 Resume，复核快照、授权和预算。外部连接须用新 ID 重新取得独立决定。 |
| RDP recoveryPending | 仅受管单项可在 Resume 时核验原生队位、原登录和权限，接管一次。 |
| RDP dispatchUnknown | 派发证据不充分。只查询原 ID，不重发。原生调用限时返回，超时不会结束已提交的测试。 |

## 回归

`fixtures/Test-SandboxHandoff.ps1` 在临时目录验证领取、归档、服务取消、释放证明和后续唤醒。`fixtures/Test-SandboxArchive.ps1` 使用独立目录、互斥量和模拟系统状态验证跨登录归档。`fixtures/Test-RdpLaneRecovery.ps1` 模拟中断、超时、授权漂移和重复恢复。

用 PowerShell 7.6 运行 `./fixtures/Test-Stability.ps1 -Seconds 180` 可重复检查资源争用、取消、逐项回执、交接标记和四把锁的释放。省略参数只跑一批。它使用临时队列和模拟的资源样本、RDP 状态及来宾回执，报告的是测试进程的资源占用。

- `fixtures\Test-BudgetWait.ps1` 使用已安装的公共类型和模拟锁，检查超时、默认立即返回、人工授权和启动争用。不派发测试。
- `fixtures\Test-PressureRecovery.ps1 -Snapshot $snapshot -VcRuntime $crt` 仅在两边都空闲时运行。它只对这张新票的前三次采样依次收紧可用物理内存、提交余量和 CPU，随后恢复真实采样。不分配大块内存，不人为占满 CPU。通过条件包括三次等待期间队号不变、未创建实例、最终只执行一轮真实 dropdowns。原始采样与演练值保存在该实验的 `pressure.json` 中。
- 验证自动创建与复用时，先确认无人使用手动 RDP，并核对该快照已有受管自动授权。新 ID 用 `-Channel Auto` 提交，不声明可复制。核验结束后，在空闲释放前用新 ID 加上 `-Portable -VcRuntime $crt`。只有受管桌面仍在且队列空闲时才预期 `reuseManaged`。比对两次会话与查看器身份，等待默认空闲释放，不注销用户手动连接。

`Test-Routing.ps1` 使用模拟采样检查决策。`Test-LaneStore.ps1` 只读写临时测试目录，模拟 RDP 回执。

在两条队列和沙盒均空闲时，可显式运行 `fixtures\Test-QueueRecovery.ps1 -Snapshot $snapshot -VcRuntime $crt -Fault Controller` 或 `-Fault Instance`。每次在 `.deps` 下创建独立副本和队列，读取已登记的 FrameRai 快照，按顺序排入 3 轮和 1 轮 dropdowns。故障注入只存在于测试副本中，不升级本机执行器，不触碰 RDP。

- `Controller` 核实进程句柄、创建时间、命令行和队列后，中断本轮调度器。监视器须接管原来宾、读回同一进程的结果，再自动交接。
- `Instance` 在第二轮收到启动回执后，重新核实来宾、实例和两张票，调用 Windows 沙盒停止接口模拟实例丢失。第一轮应保留，第二轮标为中断，第三轮不派发。后继请求必须在确认释放后通过。两种演练都核对各轮原始回执与应用断言，保留目录供复核。
- `Combined` 在确认演练实例已停止、调度器尚未来得及记录结果时，再中断本轮调度器。监视器须根据原检查点和两次空列表确认释放，仅接管一次。

默认 2 GiB 断网配置已用 FrameRai dropdowns 验证这三种情况。只中断调度器时原来宾完成三轮。两种实例丢失场景都保留首轮、报告第二轮中断、跳过第三轮。三组后继任务均自行接手。这些演练没有模拟磁盘写入丢失或主机断电。
