# v0.4 实验 · 在 RDP 旁运行断网 Windows 沙盒

专用 RDP 正由人操作时，另一份普通权限 GUI 套件可在资源允许时交给断网沙盒。日常使用请走[双通道队列](../queue/README.md)或[本地 MCP](../../docs/mcp.md#双通道预览)。本文是单实例实验入口，复用同一安装的状态目录和实例保护，遇到排队任务或归属未决时停止。它不会创建自动授权。

## 运行一份已核对的快照

在仓库根目录使用本机控制台的普通用户和 64 位 PowerShell 7.6+。要求已有 Windows Sandbox、64 位 .NET Framework 编译器、本机执行器和已登记的可信套件。当前只接受本机验证过的微软沙盒包 0.8.114.0。查看器版本不匹配、已有实例或可用内存不足时直接返回失败，不接管已有实例，也不会转到工作桌面。

~~~powershell
$pwsh = 'C:\Program Files\PowerShell\7\pwsh.exe'
$lab = '.\prototypes\sandbox'
$state = "$env:LOCALAPPDATA\RdpTestRunner\state\background"
& $pwsh -NoProfile -NonInteractive -File "$lab\Test-Lab.ps1"

# 查看登记记录，核对套件与源快照后填写预期的完整摘要。不要自动信任最新的登记记录。
Get-Content "$env:LOCALAPPDATA\RdpTestRunner\registry\framerai.json"
$snapshot = '<已审核的 64 位小写十六进制摘要>'
$crt = '<本机 x64\Microsoft.VC145.CRT 目录的绝对路径>'
$id = [guid]::NewGuid().ToString('N')
& $pwsh -NoProfile -NonInteractive -File "$lab\Invoke-SandboxLab.ps1" `
    -Project framerai -Suite dropdowns -Snapshot $snapshot -LabId $id -VcRuntime $crt -Repeat 3
if ($LASTEXITCODE) { throw "核对 $state\$id\result.json" }
& "$lab\fixtures\Confirm-Dropdowns.ps1" -Directory "$state\$id" -Snapshot $snapshot
~~~

- 通用入口读取项目清单，要求普通权限、无交互、无高负载程序声明的 `asInvoker` EXE。只引用快照内资源及 `{output}`，宿主机上的工具、盘符和环境不会自动带入。所有依赖都随快照提供时可省略 `-VcRuntime`。本次 FrameRai 另带 5 个经过微软签名检查的 VC++ DLL，哈希单列在回执中。
- 新实例默认 2048 MiB，可用 `-MemoryMiB` 指定 2048 至 4096。可用物理内存须比配置值至少多 1536 MiB。`-Repeat` 取 1 至 10，同一来宾顺序执行，复用副本，工作目录和缓存可能保留。每次独立 ID 和输出，首个失败停止。单次上限取套件时限与 180 秒的较小值，宿主轮询另有 420 秒上限，启动和回收操作另计。
- `%LOCALAPPDATA%\RdpTestRunner\state\background\<id>` 中的 `ready.json` 记录检查结果，`result.json` 记录各次耗时、退出码和回收状态。`output` 留存来宾回执和产物。`stopVerified` 表示已确认本次实例消失、查看器退出。`inputRemoved` 只指暂存输入已清除。执行器通过不代替项目断言。
- `-WaitForStart` 用于协调并发验证。看到 `ready.json` 后，75 秒内在同目录创建空文件 `start`。运行期间在该目录创建 `cancel` 可请求取消。请让执行器完成回收再核对结果。

### 反向启动与断线演练

`-Step` 只用于把连续测试对齐到外部事件。首项按原计划开始，从第 2 项起等待宿主目录的 `continue-2` 至 `continue-N`。每次至多 180 秒，原实验总预算 420 秒保持不变。它不写入来宾派发文件，重复观察同一事件不增加任务。未传该参数时自动连续执行。

1. 用 `fixtures/New-DisconnectCheck.ps1` 生成临时的 `sandbox-disconnect/observe`，按现有执行器流程登记和预检。先向用户确认专用的手动 RDP、断开时机和重连安排，保存两个新 ID。仅授权这个 RDP 请求，先不提交。
2. 启动 `fixtures/Watch-Disconnect.ps1 -LabId $id -JobId $rdpJobId -SessionId $session`，使用同一实验 ID 和 `-Repeat 10 -Step` 运行断网沙盒。首个用例的完成回执落盘后，才提交已授权的 RDP 观察任务。观察器只读本机 WTS 与原 RDP 回执，只在宿主实验目录写采样与放行标记，不操作连接。
3. 看到 RDP 窗口心跳后让它与第 2 至 4 项重叠，再请用户仅断开连接，保留登录。第 5 至 7 项在同账号同登录的断开状态下放行。第 7 项完成后请用户重新连接。只有重新核实原登录和活动 RDP 协议后才放行最后 3 项。
4. 核对原 RDP 最终状态和中断原因。断线用例可能被执行器主动终止，不能按成功任务统计。即使用户重连，也不自动重发或转移到沙盒。重新测试 RDP 需新的专用会话授权。
5. 用同一份时间线核实任务顺序、断开期间的执行情况和重连身份。默认第 7 项为断线期间的最后一项。如果安排第 8 项也在断线期间完成，在观察器和核验器上同时使用 `-LastOfflineStep 8`。实际状态与计划不符时核验会失败。

~~~powershell
& "$lab\fixtures\Confirm-Disconnect.ps1" -Directory "$state\$id" `
    -Snapshot $snapshot -JobId $rdpJobId -ManualSnapshot $manualSnapshot -LastOfflineStep 8
~~~

## 中断后按原 ID 恢复

宿主在创建实例前启动普通权限的临时监视器 `LabWatch.exe`，核对本次 PowerShell 进程的句柄与创建时间，最多等 12 分钟。单实例等到结果落盘，队列任务还要等交接确认。调度器提前退出时，监视器按原 ID 尝试一次恢复。使用独立的 `pwsh -File` 进程和默认执行器安装目录。

~~~powershell
& $pwsh -NoProfile -NonInteractive -File "$lab\Invoke-SandboxLab.ps1" -Recover -LabId $id
~~~

- `$id` 是原沙盒实验 ID。自动接管期间无需手动再调。监视器也中断时，先查看原目录的 `checkpoint.json`、`watch.err` 和 `result.json`。原调度器仍持锁会拒绝接管。已有终态时原样读取，不启动沙盒、不重新派发。取消时先在原目录创建 `cancel`，已中断才调用恢复入口。
- 接管先核对控制台、账号、已登记快照、暂存输入、实例 ID、原查看器路径、进程创建时间和私有桌面。沙盒还要从原只读映射读取新的随机值，并通过输出目录回写同一来宾启动标识。停止前再次验证。只把本次任务的两个子目录映射给沙盒，宿主检查点和监视程序在映射之外。
- 同一登录期内，已启动的测试等待结果时若实例消失，控制器和接管进程都要核对原占位记录，间隔至少 500 毫秒观察两次空列表，并排除在途的沙盒客户端。只回收已核实的原查看器。`sandboxLost` 表示这一项的结果未能确认，`releaseEvidence=verifiedVacant` 只证明已核实释放。若列表变化或登录身份不符，保留现场待查。
- 宿主先原子记录派发意图，再写开始信号。来宾在启动每个任务前以独占新建方式写入 `*.accepted.json`。恢复只等已发任务原来的回执，继续尚未派发的部分。已有意图但信号对不上时停止本轮。缺失回执不会触发重跑，超时也不会自动延长原实验预算。
- 若实例刚创建但还未保存查看器身份、实例被替换、原查看器丢失、来宾不再回应或状态损坏，可能需要人工核对。不能确认归属就保留实例。来宾结束后最多继续回应约 10 分钟。锁屏、整机重启、监视器或恢复进程再次被中断均不保证自动回收。请勿用新 ID 代替恢复，也不要仅依据 `wsb list --raw` 中的 ID 结束实例。

### 创建或关闭结果不明

创建、停止、派发和输入都不自动重发。每次调用 `wsb.exe` 都将进程退出与输出管道读取计入同一时限。列表查询超时或服务取消时重查一次。创建前若仍不可用，排队任务按[队列状态](../queue/README.md#中断和交接)处理，独立实验最多再查三轮。上次回收后 8 至 11 秒内，若旧沙盒服务的会话、路径、PID 和创建时间仍然匹配，最多等待 3 秒。即使服务退出也须重新核对实例。

`fixtures/Test-CommandTimeout.ps1` 用两个后台 PowerShell 7 进程验证父进程退出、子进程仍持有输出管道的情况。该检查不调用 Windows 沙盒。

如果创建回执丢失、上次停止请求未确认或原实例已由本人关闭，先核对原实验记录及沙盒列表。**仅当本人已确认没有沙盒或在途请求**，才可在原控制台用原 ID 明确收尾。只适用于原系统启动周期、原控制台登录期。

~~~powershell
& $pwsh -NoProfile -NonInteractive -File "$lab\Invoke-SandboxLab.ps1" -Recover -LabId $id -ConfirmNoInstance
~~~

此命令核对原请求与检查点，等待旧服务退出并再次确认空列表。发现活动客户端、查看器或实例时拒绝。核对成功将原任务记为失败，保留待核实的旧回执并唤醒队列。不得把这一步当作测试通过或超时后的自动清理。运行 `Test-Recovery.ps1` 可离线检查这些分支。

### 已重启或重新登录

同一账号重新登录后，下一次唤醒沙盒队列或提交双通道 RDP 任务时会核对旧记录。没有登录脚本或常驻服务。需要提前检查时，在同账号的本机控制台运行下列命令。预览版升级遇到旧实例占位时，也可从新版源码目录先核查原安装。

~~~powershell
$cli = '.\prototypes\queue\Invoke-BackgroundTest.ps1'
$check = & $cli -Action CheckSandbox | ConvertFrom-Json
$check
# 若已核对原 ID 且状态为 eligible，可显式归档
if ($check.state -eq 'eligible') { & $cli -Action ArchiveSandbox -RequestId $check.id }
~~~

`CheckSandbox` 优先检查占位记录，缺少占位时检查沙盒队首。也可用 `-RequestId` 指明原 ID。它不会改动票据或控制实例。`ArchiveSandbox` 重新核查后才提交，成功后可唤醒后续队列。两者都不会向旧实例发送创建、输入或关闭请求。

- 原登录须已结束。核对账号、WTS 登录时间、控制台、控制进程创建时间、快照和任务顺序。会话号可能重复，断开连接或单调时钟重置不足以证明原登录已结束。
- 有占位记录时，持有实例锁并两次确认沙盒列表为空，排除在途客户端和查看器。仅允许同一路径、同一新登录、两次身份一致的新版沙盒服务进程留在场。旧服务、其他实例和身份不明都会阻止归档。
- 已核实的终态原样保留。未开始的旧任务记为 `staleBeforeStart`，其他未完成任务按 `previousBoot` 或 `previousLogin` 失败归档。已完成的子项不会重跑。先写终态，再把占位记录移入原 ID 目录的 `archived-owner.json`，最后将队首移到历史。原检查点、输入和输出留在原处。
- 已有失败回执的任务即使随后收到取消请求，也保留原失败。归档锁冲突时按 5 秒间隔重试 3 次，仍被占用则保留队首，待下一次唤醒再核查。`staleBeforeStart` 及 `releaseEvidence=beforeCreation` 对应未启动的环境失败。后者需要空的结果列表且无派发或实例创建证据。
- `-WaitForStart` 保留原始启动选项，`startReleased` 记录已放行。旧版独立实验只在有派发进度时接受等待标记由真变假。旧任务仅剩创建前失败或取消回执时，须核实原登录、票据、控制器退出及没有领取、占位或派发证据。遇锁保留原终态，下次唤醒重试归档。
- `blocked` 时按原因处理。`currentLogin` 走上方同登录恢复流程。`instancePresent`、`otherInstance` 或 `clientActive` 等原使用方结束后再查。`evidenceUnverified`、`ownerMissing` 等情况保留现场。不要删除锁、手工改票或用新 ID 重放测试。

## 前台诊断

单实例和显式沙盒队列均可加 `-TraceQtShortcuts`。来宾在受限令牌和断网检查后记录前台进程名、PID、窗口类与相对时间，覆盖部署、等待、运行和用例间隔。前台时间线 `output/foreground.jsonl` 不采集标题、键入内容或工作桌面，事件最多 1024 条，截断另有标志。Qt 自身的快捷键日志可能包含测试键值，仅对无敏感输入的合成测试开启。

~~~powershell
& "$lab\fixtures\Read-Foreground.ps1" -Directory "$state\$id" |
    Format-Table step,phase,traceMs,ms,maxGapMs,processName,windowClass,own
~~~

`traceMs` 从来宾诊断开始计时，`ms` 从当前子测试启动计时。短于采样间隔的切换可能漏记。`own=false` 也可能是正常的启动或退出。应将窗口变化与断言和测试日志一起核对。诊断不激活窗口、不补发按键、不更改登录任务。

对于 dropdowns，核对最后一次 Esc、快捷键 ExactMatch 和 dispatchEvent。成功派发不保证工具状态改变，仍以原断言和产物为准。诊断可能改变时序，应保留不开诊断的对照。

## 中断演练

仅在沙盒空闲并已核对快照后运行。下列命令启动默认 2 GiB 沙盒，使用本次创建的调度器句柄中断该进程，保留检查点。`BeforeReady` 和 `BeforeStart` 验证取消后零派发，后者还验证并发领取只有一个成功。`Running` 要求恢复第一个用例的原进程，完成 3 次下拉框测试。每轮结束后再次读取终态并检查结果文件未被改写。

~~~powershell
& $pwsh -NoProfile -NonInteractive -File "$lab\fixtures\Test-Interrupted.ps1" `
    -Stage Running -Snapshot $snapshot -VcRuntime $crt
~~~

## 隔离与边界

1. [wsb](https://learn.microsoft.com/en-us/windows/security/application-security/application-isolation/windows-sandbox/windows-sandbox-cli) 按新 GUID 启动实例。[配置](https://learn.microsoft.com/en-us/windows/security/application-security/application-isolation/windows-sandbox/windows-sandbox-configure-using-wsb-file)禁用网络、虚拟 GPU、剪贴板、麦克风、摄像头和打印机。宿主只映射本次只读输入和单独可写输出，不映射仓库、用户目录或注册快照目录。来宾再次检查是否有启用的非回环网络接口。
2. 用 [CreateDesktopW](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-createdesktopw) 创建宿主私有桌面，仅把 `WindowsSandboxRemoteSession.exe --id` 查看器放在那里。此查看器入口依赖实测版本。轮询核实窗口归属并检查输入桌面，确认后才发放运行 ID。没有切换桌面或发送宿主输入的步骤。真正的 GUI 用例运行在沙盒内部自己的 Default 桌面。
3. 本机沙盒默认登录账号具备管理员权限。来宾引导程序先[创建受限令牌](https://learn.microsoft.com/en-us/windows/win32/api/securitybaseapi/nf-securitybaseapi-createrestrictedtoken)，禁用管理员组及额外特权，降到中完整性。只调整该令牌新建对象的默认 ACL，让来宾用户和 SYSTEM 可访问，避免 ffprobe 等子进程初始化失败。通过检查后再复制套件，使用已有的 JobProcess 管理进程树。宿主账号及其权限不变。
4. 只运行已审核、不会发声的套件。SDL 使用 dummy 音频驱动，禁用麦克风并不能保证任意程序静音。输出映射允许写入且未做磁盘配额，来宾能写回回执。通用入口不验证所有产物的业务语义，也不能将测试回执当作对不可信程序的证明。暂不支持联网、脚本、UAC、依赖真实显卡或物理输入的任务。

## 重现并发验证

`fixtures\New-ManualCheck.ps1 -Destination <新的绝对路径>` 生成临时套件 `sandbox-manual/confirm`。按现有执行器流程登记，仅向本人确认过的可见专用 RDP 提交该交互任务。不要在宿主直接打开样例。短码输入框只收四位数字，在该控件禁用输入法，避免输入法启动的辅助进程拖延任务退出。只记录状态和时间，不保存短码。确认后保留约 30 秒进度记录，窗口自行关闭。沙盒预热后启动连续测试，人在 RDP 输入短码并点击确认。结束后运行下列核验。

~~~powershell
& "$lab\fixtures\Confirm-Overlap.ps1" -Directory "$state\$id" `
    -Snapshot $snapshot -JobId $rdpJobId -ManualSnapshot $manualSnapshot
~~~

核验要求每个沙盒用例的宿主回执时间段内至少有两次 RDP 窗口进度记录，且确认点击恰好落在其中一个时间段内。FrameRai 的 11 个控件、5 种状态、对比度、Qt 日志和两张 PNG 仅在 `fixtures` 中校验。

## 轮换和回收

在另一个普通权限进程中启动 `Measure-Lab.ps1 -Directory <独立空目录> -Seconds 1800 -IntervalMs 1500 -SkipGpu`。看到 `meter.ready` 后，按队列入口逐次提交已核对的快照，保存每次的请求 ID。每张票创建一个新实例，`-Repeat` 只控制同一实例内执行的次数。可向 `meter.phase` 写阶段名。最后一张交接后预留一段空闲时间，再创建 `meter.stop` 让采样器写出 CSV 和 JSON。需要 GPU 数据时去掉 `-SkipGpu`，指定 `-RdpSessionId` 可额外统计对应会话。

在宿主上按提交顺序传入 ID 数组，核对同一快照、同一重复次数的一组 2 GiB 成功任务。例如每个实例跑三次时，执行

~~~powershell
$runs = & "$lab\fixtures\Read-Rotation.ps1" -Directory $state -MeterDirectory $meter -LabId $ids -Snapshot $snapshot -Repeat 3
$runs | Format-Table lab,readyMs,releaseMs,vmmemMiB,viewerMiB,viewerHandles,watcherHandles,serverHandles
~~~

报告按 UTC 起止时间给出各组的采样峰值，核对来宾启动标识、子任务 ID、停止回执、输入目录移除和交接标记。每组需要相同的项目、套件和快照。项目断言仍需单独核对。可用 `fixtures/Test-Rotation.ps1` 离线验证报告。

要观察回收，在选中的轮次结束后留出至少 20 秒。报告只看结束后 30 秒以内，遇到下一实例开始即截止。`firstEmptyMs` 是首次采到查看器、监视器、虚拟机候选和沙盒服务同时为零时的间隔。`drainSamples` 统计第 15 至 30 秒内的样本数，`drainViewerCount` 等列给出该区间的进程数峰值。连续交接可能没有空闲样本，相关列会留空。新的清单查询可能在下一实例开始前唤起服务，需要结合时间和实例清单判读。

- `MiB` 是工作集，含共享页。`PrivateMiB` 是进程专用提交量，`Handles` 是打开的句柄数。峰值未必同时发生，不能相加当作宿主净占用。
- `viewer` 为查看器，`watcher` 为临时监视器，`server` 为微软沙盒服务。`vmmem` 可能包含其他虚拟机。服务仍在或单个样本为零都不能单独证明实例状态，应结合停止回执、空闲期采样和实例清单核对。
