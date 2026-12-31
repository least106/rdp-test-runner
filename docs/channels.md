# RDP 与断网沙盒的双通道队列

在同一台电脑上给人工 RDP 和断网沙盒各留一个执行位置。两边符合预算时可以同时运行，各自串行。源码、Skill 和 [MCP](mcp.md#双通道执行) 共用安装目录下的队列和实例记录。未指定通道的原调用和升级仍走原 RDP 队列。没有常驻后台服务。

## 自动分流与优先级

1. 显式指定 `-Channel Rdp`、`-Channel Sandbox` 或 `-SessionId` 优先。会话号只对应 RDP，必须另有该 ID 的一次性决定。条件冲突时拒绝，资源不足时不换地方。没有工作桌面通道。
2. 选择 `-Channel Auto` 时，只有 `-Portable` 才表示调用者确认本次精确快照可复制到断网沙盒运行。仍需普通权限、无人工交互且未登记高负载程序。不会从成功历史推断许可。自动模式只会使用获批的受管 RDP，绝不接管用户现有连接。
3. `-Network offline` 强制断网沙盒。`-Network required` 和 `-RequiresHost` 分别表示需要网络和本机已安装环境，当前都只能选 RDP。前者不保证网络连通。默认 `any` 表示两者均可。`-Repeat` 大于 1 时要求同一沙盒连续运行。显式 RDP 不接受沙盒参数。
4. 两边都符合条件时优先复用空闲的受管 RDP。否则优先空闲沙盒。沙盒忙或内存余量只够启动 RDP 时可用空闲受管 RDP。入队后固定位置，重复提交只读原回执。

## 提交与查询

下面示例从仓库根目录调用源码。已安装的执行器可以直接把脚本路径替换为 `"$env:LOCALAPPDATA\RdpTestRunner\Invoke-BackgroundTest.ps1"`。使用普通用户和 64 位 PowerShell 7.6+。先核对已安装执行器、项目登记和[沙盒条件与授权](../skills/rdp-test-runner/references/setup.md#断网沙盒)。示例假定该用例可以在两种环境中运行。如须断网，给 `$route` 加上 `-Network offline`。在提交前保存新的请求 ID。每个 ID 仅对应一个通道和一份计划。提交、等待和查询均输出 JSON。

~~~powershell
$pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe'
$cli = @('-NoProfile','-NonInteractive','-File','.\src\queue\Invoke-BackgroundTest.ps1')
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

- **沙盒**使用 2048 MiB 和断网配置。仅提交本人已审核、依赖可复制的普通权限 EXE。脚本、提权、人工参与和已登记高负载的套件不接受。按需提供微软签名的 x64 运行库。默认每份请求新建一个实例，内部 1 至 10 轮共用它，首个失败即停止。实例已占用时保留原队位，队首按现有两小时等待预算检查超时。其他资源或快照检查失败会报错。不会改投 RDP。
- **RDP**仍由已安装的执行器负责授权、派发、交接和回执。受管模式需要已有普通权限自动授权。外部模式需要用户逐次确认，并提前给同一请求 ID、会话、项目、套件、快照登记一次性决定。这里不授予权限。不能为外部会话临时换 ID。请按需要选择下面的一种调用。

~~~powershell
# 受管模式
& $pwsh @cli -Action Submit -Channel Rdp -RequestId $newId @plan
# 已获得单次决定的外部 RDP
& $pwsh @cli -Action Submit -Channel Rdp -RequestId $authorizedId @plan -SessionId $session
~~~

调试时按上例传入同一份计划和新 ID，将通道参数改为 `-Channel Sandbox -Portable -VcRuntime $crt -TraceQtShortcuts`。仅记录来宾内的[前台变化与快捷键诊断](../prototypes/sandbox/README.md#前台诊断)。更改诊断开关须用新的请求 ID。

## 预算和预检

`Plan` 在本机只读试算，不分配队位或消费授权。`context.RdpAvailable` 表示受管模式可用性，`unchecked` 表示该项无需探测。指定外部会话时看 `requiresExternalDecision`，提交才会核对一次性决定。环境可能在试算后变化。需要锁定位置时在提交时指定通道。

- `-Load light|normal|heavy` 默认 normal。仅两个明确的轻量任务允许并行。需要人工交互的普通权限 `asInvoker` EXE 可以在指定的外部 RDP 上以 `light` 运行，仍需逐次授权，也不能进入沙盒。脚本、需要提权或 UIAccess 的程序、权限无法确认的程序都不能按轻量并行。已登记高负载程序或 `-PeakMiB` 超过 1280 的任务按重载处理，不能进入 2 GiB 沙盒。`-PeakMiB` 表示预计的应用峰值，0 表示使用预算默认值。遇到未识别的旧任务、其他沙盒、暂停或交接保护时不尝试抢占。
- 启动前按需采样约 200 毫秒。CPU 忙碌度达到 85%，或可用物理内存、提交余量任一小于预算，就不启动。保留宿主 1536 MiB，沙盒再计 2048 MiB 和 768 MiB 查看器等开销。RDP 再计 1024 MiB 和应用峰值，轻、普通、重载默认分别为 768、1536、4096 MiB，重载最低按 4096 MiB 计。另一轻量任务在运行时再预留 2816 MiB。这些值用于启动前估算，不限制进程实际占用。
- 沙盒在准备快照前、创建实例前各核对一次预算。第二次检查发现资源不足时，在原队位等待，每轮重查实例、另一通道和主机余量，等待时释放启动锁。只有同一登录中已实际派发的轻量任务才允许重叠。无法核实另一通道时暂缓启动。
- `blocked` 表示缺少可行位置。沙盒队首会重新采样，资源紧张时保留队位，条件恢复后按原 ID 启动。已入队的沙盒请求不需要保留提交端进程。
- 受管 RDP 仍走正式队列。提交时可加 `-BudgetWaitSeconds 60`，在当前命令内最多等待 60 秒的资源准入，默认 0，最大 600。等待时不持有启动锁或 RDP 队位，选定位置不变。真正提交时重新核对授权与快照。外部会话不允许延迟消费人工决定。自动模式选中沙盒时按沙盒规则等待。
- 如果没有等待或等待到期，`deferred` 和 `admitted=false` 表示尚未入队。此时不要调用 Wait 等待不存在的任务。确认条件允许后用同一 ID 和参数重提，若已有记录则只读原状态。入队后的 `-Action Wait -WaitSeconds` 仅限制查询时长。发生过等待时，`routing.firstBlock` 与 `routing.budgetWaitMs` 分别记录首个原因及到领取沙盒任务或登记 RDP 请求的时间，不包含测试耗时。
- 这些检查只限制新任务启动，不会终止或降速正在运行的程序。既有 RDP 入口仍可独立接单，不能保证开跑后的 CPU、显存、网络流量或后续其他入口的负载。

预检保守看待尚未归档的原生票，不清退过期任务。已有 ID 只返回 `bound` 和原通道路由，当前结果用 Status 查询。明确指定外部会话时，先核对会话和用例要求，通过后才返回预算。普通权限的人工交互 EXE 可以显式声明轻量。普通脚本返回 `scriptReviewRequired=true`，须先[核对精确快照并取得一次许可](mcp.md#指定外部-rdp)。预算不足时沙盒先等待，放行后才读取并复核整个部署。

从 v0.4.0 起，双通道入口还把 RDP 的内存预算随原票保存，轮到队首才复查可用物理内存、提交余量和 CPU。失败时保留原顺序，约 3 秒后重新采样，沿用队列总超时。放行时原生收件箱的请求记录会保留 `startCapacity` 采样值和时间。使用旧版执行器时仅做提交前检查。其他入口不会被自动加上这个限制。

原生提交可能晚于发起客户端超时。调用方持有启动锁，实际提交进程在写票前核对同一 ID 并独占 `native.lock`，退出时由系统释放。下一次预算检查遇到提交在途就等待。若子进程还没接管，下一次检查会使未消费的旧意图失效，迟到进程不能再提交。查不到原生票时仍须保留原请求 ID，不能自动重发。

## 旧入口连续提交时的顺序

沙盒队首确认可以独立启动、但与当前 RDP 测试不能并行时，会在同一用户的 RDP 队尾临时排一次队。`rdp_queue` 中的 `rdp-test-runner / sandbox`（`mode=refresh`）就是这个位置。它不会调用 RDP 工作进程、申请会话或更改授权。请一直用原沙盒任务 ID 等待、查询或取消。

例如，旧入口的 A 正在执行。沙盒 B 排到这个位置后，旧入口再提交 C。A 正常结束，B 复查资源并在断网沙盒运行，随后 C 在原 RDP 会话启动。已排队的测试和连续分组保持先后次序。用户明确指定的优先级仍适用于等待中的 RDP 任务。满足并行条件的轻量任务仍可直接并行。

- 等待期间不持有启动锁或生命周期锁。轮到沙盒时重查原登录、队首归属、实例和资源。领取前不满足条件就让出临时位置，沙盒保留原 ID 和队位。暂停、退出交接保护和原有等待时限仍生效。
- 位置只覆盖当前沙盒请求，包括同一请求的多轮测试。领取后仍要通过创建前的预算检查。取消或失败时释放临时位置，调度器意外退出时由原生队列按进程号和创建时间核销。沙盒本身的回收和恢复仍以实例归属和回执为准。
- 只有接入同一原生队列的调用参与排序。已在前面的长任务、显式优先任务或资源不足仍会延长等待时间。

沙盒控制器等待队首任务时，每次唤醒仍检查取消、时限和登录状态。只要能确认前一项仍在运行，就可以暂缓解析整份队列。队列目录变化、旧入口退出或工作进程发布结果都会触发完整核对，即使没有事件，每隔约 5 秒也会重查。取得位置前，控制器必须在生命周期锁内重新核对整个队列。

等待超过 5 秒后，临时控制器会在锁外检查自身的托管堆。首次检查后至少间隔 60 秒。托管堆已用和已提交空间相对上次整理后的基线都增长不足 16 MiB 时跳过回收。这个操作不改变系统内存策略，也不调整其他进程的工作集。

## 按需短时复用

同一可信套件需要根据上一项结果决定是否再跑时，可显式设置 `-ReuseGroup`。每组生成新的随机值，每次提交仍使用不同的请求 ID。限显式指定的轻量断网沙盒，每次只运行一项。已知固定轮数可直接使用 `-Repeat`。

在同一个 64 位 PowerShell 7.6+ 进程中用 `&` 逐项调用脚本，可省去反复启动 PowerShell、加载模块和编译队列类型的开销。脚本仍会为每个新 ID 核对快照和审批。更新执行器后请在新进程中使用新版本。是否设置复用组与客户端进程是否复用相互独立。

~~~powershell
# 在仓库根目录执行，沿用上文已核对的 $snapshot 和 $crt
$background = (Resolve-Path '.\src\queue\Invoke-BackgroundTest.ps1').Path
$request = @{
    Project = 'framerai'; Suite = 'dropdowns'; Snapshot = $snapshot
    Channel = 'Sandbox'; Network = 'offline'; Load = 'light'; VcRuntime = $crt
    ReuseGroup = [guid]::NewGuid().ToString('N')
}
$first = [guid]::NewGuid().ToString('N')
& $background -Action Submit -RequestId $first @request
$progress = & $background -Action Wait -RequestId $first -Until tested -WaitSeconds 60 | ConvertFrom-Json
if ($progress.tested -and $progress.state -eq 'running') {
    $last = [guid]::NewGuid().ToString('N')
    & $background -Action Submit -RequestId $last @request -EndReuse
    & $background -Action Wait -RequestId $last -Until finished -WaitSeconds 60
}
& $background -Action Wait -RequestId $first -Until finished -WaitSeconds 60
~~~

- 每台实例最多接收 3 份相邻请求。空闲最多等待 15 秒，末项加 `-EndReuse` 可立即回收。不同组、取消、失败、排在前面的其他工作或预算不足都会结束复用机会。未领取的任务按原队位重新检查。复用无保证，也不会跳队。取消已经完成测试、仍在等待下一项的成员时，下一次轮询就会结束等待，已完成的结果保留。
- 同一登录、项目、套件、精确快照、运行库和审批均须匹配。每项重拷贝程序和运行库，分开进程树、工作目录、临时目录和输出。沙盒内的 Windows 账号、注册表和系统缓存仍共享。不同信任来源或要求全新系统状态时省略组号。
- `tested=true` 只表示该项已通过执行检查。用各自 ID 等待最终回执，核对 `completed`、`stopVerified`、`inputRemoved` 和断言。`reused` 与 `instanceRequestId` 标明是否共用实例。查询超时继续查原 ID。中断后先核对原实例，已领取的任务不会自动重发。

## 区分提交、排队和开测

新沙盒请求的提交回执和后续查询包含 `submissionMs`。每个字段是该阶段用时，单位为毫秒。重查或重试同一 ID 返回首次记录。旧任务可能没有这份数据。

| 字段 | 测量范围 |
| --- | --- |
| `process` | 仅在可确认直接用绝对路径 `-File` 启动本入口时记录，从 PowerShell 进程创建到脚本入口 |
| `imports`、`queueInit`、`lookup` | 加载脚本与确认身份、初始化队列类型、查找原 ID |
| `snapshot`、`eligibility` | 校验登记和完整快照、检查用例资格与授权 |
| `queueRead`、`sampleInit`、`package`、`inventory` | 读取沙盒队首、开始采样、检查 Windows 沙盒包、按需查询实例 |
| `native`、`sample`、`routing` | 读取 RDP 队列、完成资源采样、检查执行位置和预算 |
| `validation`、`lockWait`、`reservation` | 复核登记、权限及登录，等待准入锁，检查 ID 占用 |

`toQueue` 是脚本入口至 `queuedAt` 的合计，不含 `process`。首次提交另返 `ticketWriteMs`，记录分配序号和落盘时间。排队等待从 `queuedAt` 开始，勿将写入时间重复累加。

一次提交只做一次完整快照校验和一次沙盒包检查。每次校验用一个 128 KiB 缓冲区逐个读取文件，避免为大量小文件反复分配大块内存。每个文件都重新计算摘要。提交前重读登记与授权，派发时独立复核环境和快照。

CPU 采样与包和实例查询重叠，间隔不足 200 毫秒会补足，超过 500 毫秒会重新采样。派发前的资源检查仍独立运行。排查长尾时，将 `submissionMs` 与 [MCP 的计时数据](mcp.md) 中的进程 CPU 时间、GC 暂停和定时器延迟一起对照。整机 CPU 占用较低时，局部争用仍有可能拖慢请求。

## 定位沙盒冷启动耗时

在默认状态根 `%LOCALAPPDATA%\RdpTestRunner\state\background` 下，先查 `queue\<SID>\history\<请求 ID>.json` 的 `QueuedAt` 和 `ClaimedAt`，再看 `<请求 ID>\result.json`。首轮 `results[0].guest.started` 减去领取时刻是领取到开测的时间，减去入队时刻则包括排队。跨主机和来宾的时间差受时钟同步精度影响。

主机里程碑的单位是毫秒，零点为回执的 `started`。相邻数值相减可得各段耗时。旧回执和未走完的阶段可能缺少字段。

| 里程碑 | 该时刻已完成的操作 |
| --- | --- |
| `startupMs.prepared → copied → runtime → compiled → stamped` | 领取和准备、复制套件、检查运行库、生成来宾程序、核对输入快照并生成恢复凭据 |
| `startupMs.handoff → rechecked`，再到 `stagedMs` | 等待上个实例释放、结束创建前复核、准备发起创建 |
| `startupMs.startReturned`，再到 `createdMs` | 创建调用返回、核实唯一实例归属 |
| `startupMs.viewer`，再到 `readyMs` | 启动隔离显示进程、收到并验证来宾就绪回执 |
| `results[0].sentMs → firstReceiptMs` | 发出首轮指令、收到来宾启动回执 |

主机在查询实例列表前开始采样 CPU，查询后核对队列、暂停、交接和可用内存。采样不足 200 毫秒会补足，超过 500 毫秒会重新采样。每次退避后都重新检查。`startupMs.budgetMs` 只累计查询返回后检查预算的耗时，`startupMs.backoffMs` 记录重试休眠，两者都已包含在复核耗时内。

来宾回执中的 `guest.entered` 是普通权限助手进入主函数的 UTC 时间。下列毫秒数只用于诊断，不参与调度或授权。

- `checkedMs` 表示从进入主函数到确认身份、权限、输入桌面和断网条件的用时。
- 通过检查后才会并行读取计划和复制固定目录。`preflightMs` 计到计划解析完成，包含前面的检查。`copyMs` 单独统计复制用时。`overlapMs` 是两项重叠的部分。
- `preparedMs` 是从进入主函数到两项都完成且取得屏幕尺寸的总用时。直接用它衡量来宾准备耗时。复用请求仍从只读输入复制到独立目录。

进一步定位登录开销时，可按 `viewerPid` 和本次创建时间范围筛选宿主 RDP 客户端事件。事件 1027、来宾登录、外壳进程创建和登录助手进程创建是不同的观测点。从事件 1027 到 `guest.entered` 的间隔还包含首个助手启动、降权和普通权限进程加载。外壳进程创建时间只能帮助划分阶段，不能据此判断哪个组件在等待。常规任务不采集这些进程时间，也不依赖这些事件放行。

## 中断和交接

- 等待到期返回 `waitExpired`，不会取消任务。若还带有 `queryTimedOut`，说明状态查询也超时，返回本次等待中最后一次查到的状态，未查到时返回 `waiting`。原 ID、原参数重提只查询，跨通道或变更参数会拒绝。RDP 返回 `dispatchUnknown` 时只查原 ID，不能推断任务未启动。
- 默认状态根为 `%LOCALAPPDATA%\RdpTestRunner\state\background`。同一安装的各个入口共享 `queue\<SID>` 和请求 ID。`<请求 ID>\output` 保留各轮产物，`result.json` 记录整个请求。双通道 CLI 的终态为 `completed`、`failed` 或 `cancelled`。Skill 和 MCP 将已核实回收的成功映射为 `passed`，用例失败为 `testFailed`。队列超时、领取前中断和已核实的创建前故障返回 `environmentFailed`。旧检出目录的历史文件留在原处，不自动迁移或重放。
- 沙盒实例锁与 `owner.json` 共同保护启动和回收。监视器只处理本次请求及其原登录，归属未决时升级也会等待。只读记录不能代替重新验证实例身份。
- 调度进程意外退出后，原监视器有一次恢复机会。恢复完成并释放实例锁后，会唤醒队列核对原回执。若恰在启动或归档时中断，可以用 `& $pwsh @cli -Action Resume -RequestId $id` 唤醒队列。它不重发已领取任务。`needsReview` 表示无法确认，先按[原 ID 恢复说明](../prototypes/sandbox/README.md#中断后按原-id-恢复)核对，再唤醒。创建结果或归属不明时，可能仍需人工核查，不能按进程名清理或跳过队首。
- 测试执行限定在原登录期。[重启或重新登录后](#已重启或重新登录)可以核查和归档原任务。`CheckSandbox` 只读核查，`ArchiveSandbox` 必须指定原 ID。失败归档不会重发测试。
- 两边共用 CPU、内存和磁盘。预算只检查启动条件，不做持续限流。没有联网沙盒或跨通道重试。旧路径 `prototypes/queue/Invoke-BackgroundTest.ps1` 转发到正式入口，共用同一份 ID 索引。绕过双通道队列的原生 RDP 调用和直接启动的沙盒演练不使用这份索引。

| 状态 | 安全处理 |
| --- | --- |
| 沙盒 queued，原因 peerBusy | 排位只反映沙盒队列。检查 RDP 队列的临时位置、暂停或交接状态。保留原 ID 查询，无需重复提交。 |
| 沙盒 queued，原因 startBusy | 其他操作正持有启动锁。队首自动重查，无需解锁或重新排队。 |
| 沙盒 preparing | 已预留资源，尚未允许创建实例。调度中断后重新唤醒队列，以失败归档未领取的请求。 |
| 沙盒 running | 已绑定监视器并领取。监视器在结果写入后继续等待，直到原票归档且下一项接手或队列为空。 |
| 沙盒 sandboxLost | 已收到启动回执，尚未收到结果时实例消失。两次确认空闲并核实原查看器已退出后，以环境失败交接。已完成的项保留，中断项和未启动的项不重发。 |
| 沙盒 receiptCollectionFailed | 来宾已返回结果，宿主未能收齐产物或回执。仅对共享冲突短暂重试当前文件，失败后停止复用，保留来宾退出码。 |
| 沙盒 cleanupFailed | 测试已通过，但无法删除本次暂存输入。核对 `inputRemoved`。原有的测试失败、取消或中断仍保留原原因。 |
| 沙盒 sandboxServiceUnavailable | 领取前，应用包查询报错或实例列表不可读时保留排位，沿用队列时限，间隔从 2 秒逐步增加到 20 秒。 |
| 沙盒 sandboxPackageMissing / sandboxPackageUnsupported | 已核实包缺失或不兼容，按启动前环境失败结束。修复环境后另行提交。 |
| 沙盒已领取、尚未创建 | 实例列表和预算复查共用 60 秒窗口，也受原任务总时限约束。等待中每秒检查取消。时限到达后不再发起新一轮检查，已有查询返回后按环境失败收尾，保留阻塞原因，不重新领取。 |
| 沙盒 archived | 旧登录结束。未启动的 `staleBeforeStart` 和有 `beforeCreation` 证据的归档返回 `environmentFailed`。已派发后中断的任务保留 `testFailed`。归档锁被占用时，未领取的原票和取消标记保留，下一次唤醒先核对既有回执。 |
| RDP notSubmitted | 已预登记，尚未进入提交阶段。仅原控制台登录、预登记未满两小时且 `canResume=true` 的受管单项可用原 ID 调用 Resume，复核快照、授权和预算。外部连接须用新 ID 重新取得独立决定。 |
| RDP recoveryPending | 仅受管单项可在 Resume 时核验原生队位、原登录和权限，接管一次。 |
| RDP dispatchUnknown | 派发证据不充分。只查询原 ID，不重发。原生调用限时返回，超时不会结束已提交的测试。 |

## 已重启或重新登录

同一账号重新登录后，下一次唤醒沙盒队列或提交双通道 RDP 任务时会核对旧记录。没有登录脚本或常驻服务。需要提前检查时，在同账号的本机控制台运行下列命令。

~~~powershell
$background = '.\src\queue\Invoke-BackgroundTest.ps1'
$check = & $background -Action CheckSandbox | ConvertFrom-Json
$check
# 确认原 ID 且状态为 eligible 后，可单独运行下一行进行归档。
# & $background -Action ArchiveSandbox -RequestId $check.id
~~~

`CheckSandbox` 优先检查占位记录，缺少占位时检查沙盒队首。也可用 `-RequestId` 指明原 ID。它不会改动票据或控制实例。`ArchiveSandbox` 重新核查后才提交，成功后可唤醒后续队列。两者都不会向旧实例发送创建、输入或关闭请求。

- 原登录须已结束。核对账号、WTS 登录时间、控制台、控制进程创建时间、快照和任务顺序。会话号可能重复，断开连接或单调时钟重置不足以证明原登录已结束。
- 有占位记录时，持有实例锁并两次确认沙盒列表为空，排除在途客户端和查看器。仅允许同一路径、同一新登录、两次身份一致的新版沙盒服务进程留在场。旧服务、其他实例和身份不明都会阻止归档。
- 已核实的终态原样保留。未开始的旧任务记为 `staleBeforeStart`，其他未完成任务按 `previousBoot` 或 `previousLogin` 失败归档。已完成的子项不会重跑。先写终态，再把占位记录移入原 ID 目录的 `archived-owner.json`，最后将队首移到历史。原检查点、输入和输出留在原处。
- 已有失败回执的任务即使随后收到取消请求，也保留原失败。归档锁冲突时按 5 秒间隔重试 3 次，仍被占用则保留队首，待下一次唤醒再核查。`staleBeforeStart` 及 `releaseEvidence=beforeCreation` 对应未启动的环境失败。后者需要空的结果列表且无派发或实例创建证据。
- `-WaitForStart` 保留原始启动选项，`startReleased` 记录已放行。旧版独立实验只在有派发进度时接受等待标记由真变假。旧任务仅剩创建前失败或取消回执时，须核实原登录、票据、控制器退出及没有领取、占位或派发证据。遇锁保留原终态，下次唤醒重试归档。
- `blocked` 时按原因处理。`currentLogin` 先看[中断和交接](#中断和交接)。`instancePresent`、`otherInstance` 或 `clientActive` 等原使用方结束后再查。`evidenceUnverified`、`ownerMissing` 等情况保留现场。不要删除锁、手工改票或用新 ID 重放测试。
