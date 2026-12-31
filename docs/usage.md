# 运行测试

[首页](../README.md) · [安装](installation.md) · [English](usage.en.md)

以下示例使用默认安装路径。在新 PowerShell 窗口先设置变量。

~~~powershell
$codex = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
$kit = Join-Path $codex 'skills\rdp-test-runner'
$entry = Join-Path $kit 'scripts\Invoke-RdpTest.ps1'
$runner = if ($env:RDP_TEST_RUNNER_HOME) { $env:RDP_TEST_RUNNER_HOME } else { Join-Path $env:LOCALAPPDATA 'RdpTestRunner' }
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
~~~

## 登记项目

为每个项目准备一个独立快照目录，里面只放测试程序、运行库、必要素材和 `desktop-tests.json`。**登记会复制整个目录**，请勿在源码根目录或含密钥的目录中登记。参考[最小清单](../skills/rdp-test-runner/references/setup.md#新项目)和[独立窗口示例](../projects/desktop-sample/desktop-tests.json)。

已有测试快照时，把下面的路径换成自己的清单。示例假定有 `smoke` 套件。

~~~powershell
$manifest = (Get-Item -LiteralPath '.\snapshot\desktop-tests.json').FullName
& "$runner\Register-Project.ps1" -Manifest $manifest -Submitter $user
& $entry -Action projects
& $entry -Action run -Manifest $manifest -Suite smoke -WaitSeconds 120
~~~

以后按登记名调用即可。若要验证修改后的程序，先构建并准备全新快照，确认旧任务结束后重新登记并显式加 `-Replace`。用 `-Manifest` 提交会核对完整快照，能发现只有 EXE 或 DLL 变化的情况。按 `-Project` 提交使用已登记版本。

## 从源码试跑独立窗口示例

需要 Visual C++ Build Tools 和 Windows SDK。在仓库根目录运行以下命令。只在独立 RDP 桌面运行窗口测试。

~~~powershell
$dest = Join-Path $PWD ('.deps\sample-' + [guid]::NewGuid().ToString('N'))
$manifest = .\projects\desktop-sample\New-Snapshot.ps1 -Destination $dest
& "$runner\Register-Project.ps1" -Manifest $manifest -Submitter $user
$job = & $entry -Action run -Project desktop-sample -Suite smoke -WaitSeconds 60 | ConvertFrom-Json
$job | Select-Object id,state,exitCode,jobDirectory
if ($job.state -eq 'passed') { .\tests\Confirm-DesktopResult.ps1 -JobDirectory $job.jobDirectory }
~~~

`smoke` 验证按钮点击及截图。另一个套件 `failure-evidence` 故意令断言失败，用来检查失败证据和退出码。

## 本次在主桌面直接测试

只有本人明确指定本次测试使用主桌面时才使用此入口。测试可能打断当前操作。清单须 **事先** 声明 `"allowConsole": true`，旧的 `allowCurrent` 无效。先用 `inspect` 核对项目、用例和快照。仅限普通权限、无桌面探测的非交互测试。脚本还要有[精确快照授权](security.md#审核-powershell-脚本)。

~~~powershell
$newId = [guid]::NewGuid().ToString('N')
& "$runner\Invoke-ConsoleTest.ps1" -ConfirmConsole -Project $project -Suite $suite -Snapshot $snapshot -RequestId $newId
~~~

要转移已有排队单项，在同一命令追加 `-QueuedJobId $oldId`。先核对原单项仍在等待且内容匹配，再取消原排队，保留其回执。按新 ID 在 `state\console\<新 ID>` 核对执行结果。已派发任务和整组不能搬移。此入口不会通过 MCP 自动触发。

## 查询结果

自动桌面受阻时，先看 `desktopBlocker`。其中 `session` 是已核实的同账号会话号，`protocol` 是连接类型，`ownership` 和 `state` 说明谁在管理及当时的连接状态。身份未核实时不提供会话号。

| `nextAction` | 建议操作 |
| --- | --- |
| `waitForSignOut` | 外部客户端占用。用完并保存工作后，由本人在测试桌面注销。仅关闭连接窗口可能保留会话。 |
| `waitForRelease` | 等待受管桌面完成释放。 |
| `checkDesktop` | 用 `desktop` 和 `sessions` 只读核对，保留现有连接。 |

历史回执记录受阻时的状态。它不会授予接管权限，也不会自动重新提交。

Skill 提交默认立即返回任务 ID。保存这个 ID，在同一提交账号下查询。下例的 `$job.id` 取自上面的示例，也可换成已保存的任务 ID。仅在确实要停止任务时执行取消。

~~~powershell
& $entry -Action status -JobId $job.id
# & $entry -Action cancel -JobId $job.id
~~~

| 结果 | 处理方式 |
| --- | --- |
| `queued`、`running` 或 `waitExpired` | 用 `wait` 继续等待原 ID。等待到期返回 3 和 `waitExpired=true`，不会取消测试。 |
| `passed` 且退出码为 0 | 核对 `result.json`、快照标识和项目断言。 |
| `testFailed` | 查看 `stdout.txt`、`stderr.txt` 和 `output`。声明的产物缺失也会导致失败。 |
| `environmentFailed` | 检查 `reason`、`error`、会话和输入桌面。遇到 `busy` 先等占用者结束。 |
| `timedOut` 或 `cancelled` | 超时返回 124，取消返回 125。等待终态后再重试。 |

`jobDirectory` 下保存结果与产物。若会话消失，查询可能返回恢复生成的失败回执。请勿把含账号、路径或桌面内容的回执和截图直接贴到公开 issue。

## 受管连接断开时

`desktop` 报告 `lifecycle=disconnected` 且 `canReconnect=true` 时，下一次自动提交可按需恢复原登录。执行器核对原连接器已退出、父子会话、账号、两端登录时间及最近一次连接时间。重连后重新验证身份并更换连接令牌，`recoveries` 记录次数。此功能仅适用于默认系统外壳和具备完整记录的受管连接。

指定外部 RDP、仅用现有连接、注销中或归属存疑时不会接管。不要把恢复登录当作续跑测试，已派发任务仍须[按原 ID 核对](mcp.md#客户端中断后)。

## 连续对照测试

在 PowerShell 7.6 或更新的 7.x 中，为同一个项目准备已登记且已自动授权的普通权限用例。下例使用同一快照，先探测桌面，再依次执行两个用例。把项目名和用例名换成自己的。

~~~powershell
$id = [guid]::NewGuid().ToString('N')
& $entry -Action group -Project demo -Suites '@probe,prebuilt,ondemand' -BudgetSeconds 180 -RequestId $id
& $entry -Action status -JobId $id
~~~

组占一个队列位置。要在入队后立即返回，可用 [MCP 的 `rdp_group`](mcp.md) 或将 `-Action group` 换成 `-Action submitGroup`（v0.3.16+）。上面的同步命令会一直等到完成。请保留调用进程。在另一个终端用组 ID 查进度，用 `items[].id` 查各项的回执和产物。相同 ID 和参数只返回现有摘要。中断后先查原 ID，不自动重放。

- 2 至 8 项，逗号分隔，允许重复。可在首位加 `@probe`，计入总数。只允许同一受管桌面、同一快照的无人值守用例，每项派发前复核授权。普通登记项目直接通过 CLI 或 Skill 使用 `-Suites`，无需适配。
- 总预算 5 至 1800 秒，从轮到该组时起算，含桌面创建和交接。单项超时仍然有效。达到组上限时停止继续派发，执行端按截止时间结束当前项，回收和写回执可能多花几秒。
- 普通测试失败后继续对照，整组返回首个测试失败码。环境异常、授权变动、暂停或超时会阻止后续派发，未派发项记为 `skipped`。组内没有其他队列任务插入，机器负载和缓存仍可能变化。

### 跨项目和版本

使用 [MCP 的 `rdp_compare`](mcp.md)，按顺序填写 2 至 7 个已登记、已获自动授权的项目名、用例名和快照。不同版本分别登记，例如 `reader-a`、`reader-b`。执行器先探测一次，再按清单逐项运行。组内可重复，按 `items[].id` 取回各自的产物。准确率等指标由项目测试计算。

### FrameRai ReimportMonitor

仅使用 FrameRai 旧入口时需[一次性安装适配器](installation.md#framerai-reimportmonitor)。先按项目的动态缩放对照流程准备两份可信快照。使用相同的构建、素材、依赖和参数，仅预建组加 `-PrepareScale`。两组都要启用缩放器复用、分片线程、快速定位和压力采样，不能启用固定缩放或排队停顿注入。若使用会切换全局清单的 `-Stage`，先等其他测试结束。

记下测试根目录下 `.deps\reimport-monitor-snapshots` 中两个不同的快照目录名（各为非零的 32 位小写十六进制 ID）。已[单独授权这对快照](installation.md#可选的-mcp-对照授权)时，可通过 [MCP 提交并等待](mcp.md#framerai-reimportmonitor)。以下同步命令无需切换全局清单或指定会话。

~~~powershell
$prebuilt = Read-Host '预建快照 ID'
$onDemand = Read-Host '按需快照 ID'
$id = [guid]::NewGuid().ToString('N')
& $entry -Action group -Project framerai -PrebuiltSnapshot $prebuilt -OnDemandSnapshot $onDemand -BudgetSeconds 1200 -RequestId $id
& $entry -Action status -JobId $id
~~~

保留提交进程。探测、预建、按需在同一受管桌面顺序执行，只排一次队。从组入场起共用 30 至 1800 秒预算。普通测试失败仍可继续对照，探测失败、环境变化或暂停则不再派发。预算不足时跳过余项，整组返回 124。已启动的旧任务可能继续运行，队列等它退出并释放共享锁后才交接。

用组 ID 查 `items[].role` 和 `items[].id`。每个已派发项的回执在测试根目录的 `.jobs\<子任务 ID>\result.json`。探测另有 `probe.json`，两组明细分别在各自任务目录的 `.deps\reimport-monitor-results\<子任务 ID>\job.json`。若状态为 `unknown`，先核对原回执和计划任务状态，避免重复启动。

## 查看运行中的窗口

明确需要看画面时，执行 `& $entry -Action view -JobId $job.id`。分组时请用正在运行的子任务 ID。查看器在提交桌面显示一个不激活的小窗，约每秒更新一次，只显示受管测试中属于该任务的前台窗口客户区。没有合格窗口时显示等待状态。不会转发鼠标、键盘或保存画面。点 × 只关闭查看器，任务结束后它也会自行关闭。权限和限制见[本地 MCP](mcp.md)。

## 核对交互任务退出

对手动连接上的交互任务，用原 ID 查 `status`，看 `exitReceipt`。先看 `windowsRequest`，再核对 `apps` 里每个程序的 PID、创建时间、状态和 `nextAction`。`attempted` 仅表示调用了 Windows，不能证明弹窗可见或用户同意。`notAttempted` 表示尚未调用，`unknown` 表示证据不足。遇到不明状态先复查，不重复发起 UAC。联动启动的程序可能被记录，但 `inOffer=false` 的实例不在本次授权范围内。手动处理前先核对路径和实例。

v0.3.16 起，查询受限时按会话和创建时间复核原 PID。`exited` 表示已退出，`replaced` 表示 PID 已被复用，均不允许操作替代实例。`observedAt` 记录首次确认的时间，实际退出可能更早。证据不足时保留 `unknown`，仅当 `allExited=true` 才能确认所有已记录的原实例均已退出。

`exitReceipt.allOfferedExited=true` 单独确认退出清单内的全部原实例已结束。若额外观察到的进程尚在或状态未知，`allExited` 仍为 `false`。清单为空、缺少目标或观测不完整时不报告清单全部退出。该字段不改变授权或交接条件。

如果外部 RDP 交互任务已登记退出提醒且仍有交接保护，原普通权限执行进程可在释放锁后等待最多 120 秒。仅首次选择在主桌面确认时，原进程才可接收本任务的退出请求。若交接保护已解除、队首仍在退出宽限期内，执行器核实唯一待命实例后可另行派发。选择有效期和 Windows 确认要求不变。

派发记录短暂被占用时，执行器会先在队列锁外短暂等待。若仍无法核实待命实例且任务繁忙，首次选择会记录为 `busy` 并保留一次空闲提醒。请等新提问，无需重发原选择。主桌面助手遇到预读冲突时沿用原截止时间，收到就绪信号后重新核验。

查看退出任务的 `workerTiming.reused` 可核对是否复用。`exitReview.dispatchMs` 包含选择落盘到写入请求、写入请求到执行端认领两段。冷启动时，`requestToShellMs`、`shellBootMs`、`scriptToClaimMs` 分别记录启动 PowerShell 前、进入工作脚本前和认领前的阶段耗时，单位为毫秒。

普通执行器和退出助手分别打开文件，每次都读到末尾并比对完整 SHA-256。至少有两个大文件（各达到 32 MiB）且运行时可用逻辑处理器不少于 4 个时，优先计算最大的文件，最多同时计算两个文件。含大文件的批次每路使用 512 KiB 缓冲区，其余使用 128 KiB。校验不改变进程优先级或 CPU 亲和性。

按退出任务 ID 查看本地回执的 `exitReview`。以下时间均为毫秒。

- `targetMs` 是普通执行器整批复核的耗时。`targetTiming.files` 按登记顺序列出每个文件的字节数、路径检查、版本检查和打开时间。指纹阶段从 `startMs` 开始，经过 `wallMs`，其中 `readMs` 和 `hashMs` 包含等待。`reads` 记录非空读取次数，`maxReadMs`、`maxHashMs` 是单次最大耗时，`slowReads`、`slowHashes` 统计达到约 16 毫秒的调用。线程的 `cpuMs` 为近似值，缺失时为空。并行时间有重叠，墙钟时间减 CPU 时间也包含 I/O 等待。
- `helperCheckMs` 从助手获得本轮工作许可到请求 Windows。主桌面确认时，若时间戳完整有序，`helperTiming` 分别记录 RDP 助手启动与独立校验（`rdpMs`）、跨会话保护和发布准备（`guardMs`）、主桌面发现就绪到请求 Windows 的阶段（`consoleMs`，含通知等待）。这些数据只用于诊断，不能证明弹窗已显示。
- RDP 助手正常写回计时后，`helperTiming.rdp` 将 `rdpMs` 细分为会话核对、任务记录扫描、授权绑定、完整文件指纹、窗口与摘要校验和最后的授权检查。`otherMs` 是未覆盖的差额，可能包含进程启动、运行时初始化和调度等待。缺少计时不代表检查被跳过。
- `catalogMs` 包含读取本次退出请求和核对实例归属。每次复核都会检查本次登录的活动记录，只对可能重叠的历史实例继续加载启动记录。运行中的任务即使还没有活动记录也能阻止退出。手动选择窗口仍列出全部符合条件的残留。

## 排队与交接

同一提交账号的多个项目共用同一个安装目录时，按进入队列的顺序使用桌面。普通任务由后台调度器交接。[执行器更新](installation.md#升级)由发起更新的进程等待和执行。旧入口刚结束时，工作进程遇到短暂的共享锁冲突会在同一次派发内最多等 2 秒。回执中的 `sharedLockWaitMs` 记录实际等待时间。持续占用仍返回 `busy`。排队前已明确的桌面、快照或授权发生变化时，执行器会拒绝派发。

~~~powershell
& $entry -Action queue
& $entry -Action resources
~~~

- `paused` 表示手动暂停。暂停不会中断运行中的测试。
- `awaitingExitChoice` 表示等待本次退出选择。没有保护项时，默认 60 秒后让出队列位置。
- `blockedByApps` 表示还有全屏或指定的高负载程序，或无法确认它们已退出。恢复队列不会解除这项保护。
- 后续任务看到 `waitingClientAction=waitForHandoff` 时静默等待自己的 ID 或原命令。前一项可能还在准备退出确认，请勿据此催用户手动关闭。
- 交互测试结束时，如果高负载程序同时列入本轮退出清单，即使窗口还没出现，执行器也会按测试会话、完整路径和启动时间检查它。仅凭这项检查只能暂缓交接，不能授权退出。

[暂停、恢复与交接保护](../skills/rdp-test-runner/references/setup.md#测试桌面交接保护) · [多项目排队](../skills/rdp-test-runner/references/setup.md#多项目排队) · [接收完成通知](../skills/rdp-test-runner/references/setup.md#把结果送回当前对话) · [接入已有调度器](../skills/rdp-test-runner/references/setup.md#接入已有调度器)

### 明确要求优先执行

用户明确要求某项优先时，从原提交会话执行 `& $entry -Action prioritize -JobId $id`。指定仍在排队的单项、探测或整个组。已开始的工作和交接保护继续占位，指定项排在其后，其他任务相对次序不变。暂停仍生效，原超时继续计算。用 `position` 和 `prioritized` 核对，`sequence` 仅表示原入队顺序。重复同一请求不会再次调序。若仍有旧版调度器排队，先等它完成。

### 静默估时

`queue` 的每一项和提交、查询时返回的未完成任务可包含 `estimate`。工具不会因排队太久打断你、调整顺序或切换到工作桌面。

- 从 v0.3.9 起，`wait.typicalSeconds` 和 `wait.slowSeconds` 估算从查询到本项开跑还需多久，分别按各阶段中位数和 P80 累加。包含前序任务的剩余占用、交接和本项执行器启动时间。入队前的桌面创建不计入。
- `handoff` 估算前项结束到本项派发的时间，`startup` 估算派发到执行器开始工作的剩余时间。这两项已计入等待，不要重复相加。`startupElapsedSeconds` 显示本项已派发但仍在等待执行器的秒数。
- `confidence.level` 表示这次耗时估算的可信度，分为高、中、低和未知。低可信度数字只作粗略参考。`startupOverdue` 表示启动耗时已超出可估范围，此时本项和后续项都不报等待秒数。启动后若实测延迟异常，`slowStartup` 表示暂不预测这项任务的剩余执行时间和后续交接时间。
- `execution` 单独估算当前用例的时长，返回 `samples`、`scope`、`medianSeconds` 与 `p80Seconds`。已开始时只选取总耗时大于 `elapsedSeconds` 的样本，估算剩余时间。
- 按项目、用例和运行模式选取近期记录，优先使用相同快照。相同快照少于 3 条时参考同用例其他构建（`scope=suite`）。旧入口从升级后开始累计位置占用时间。
- 可比样本少于 3 条、等待人工操作或交接受阻时，对应数值为空，`reason` 说明原因。估算不改变超时或授权期限。

### 预测紧急程度

用户说“很急”时传 `-UserUrgency urgent`，说“不急”时传 `-UserUrgency normal`。这两项指令优先于预测，返回 `high/userUrgent` 或 `normal/userNormal`。适用于 `run`、`probe`、`resume`、`status` 和等待开始或完成的 `wait`。按原 ID 继续查询时重新传入。原生命令行用 `--user-urgency`。

提交或查询时可给出这次工作的依赖和期限。例如发布要等本次检查通过，且有明确的交付时间。

~~~powershell
& $entry -Action status -JobId $id -Impact blocking -NeededBy '2030-05-01T16:00:00+08:00'
~~~

`run`、`probe`、`resume`、`status` 都支持这两项。独立的例行检查可用 `-Impact background`。期限要带秒和时区。不确定时可省略任一项。原生命令行对应 `--impact` 和 `--needed-by`。参数只用于当次回复，不保存或传给程序。

`estimate.urgency` 的 `level` 与 `reason` 表示判断和依据。`high` 表示未指定时已到期或按典型耗时将用尽时间。`elevated` 表示偏慢情况下可能赶不上、可能触及排队上限，或结果阻塞下一步。时间充足时为 `normal`，后台例行任务为 `low`。缺少判断依据时为 `unknown`。`slackSeconds` 与 `slowSlackSeconds` 给出两种情形下的时间余量。即使显示紧急，任务仍在原位置静默排队，权限和超时均不改变。

## 原生命令行

~~~powershell
$cli = Join-Path $runner 'rdp-test.ps1'
& $cli sessions
& $cli projects
& $cli probe
& $cli run --project desktop-sample --suite smoke --wait 60
~~~

CLI 可用 `inspect --project NAME --suite NAME`、`run --mode auto|interactive|assisted` 和 `resume ID --session N`。`--mode auto` 只选受管桌面，不与 `--desktop` 混用。CLI 默认 `--desktop managed`，也支持 `desktop`、`release` 与 `probe --desktop existing`。显式 `--desktop auto` 沿用优先选择已有连接的旧行为，只可用于专用测试环境。即使旧清单有 `allowCurrent`，调度器和工作进程也拒绝来源会话。
