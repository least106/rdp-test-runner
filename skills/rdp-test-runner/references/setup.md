# 部署与接入

## 断网沙盒

断网沙盒需要同版 Skill 和执行器，64 位 PowerShell 7.6+、已启用的 Windows Sandbox 和已验证的微软沙盒包 0.8.114.0。沙盒固定 2 GiB。只允许审核过、可离线运行的普通 EXE 套件。它会获得已部署的快照，包括其中的数据。先检查内容，不要把凭据或个人数据随快照带入。无需沙盒时原有 RDP 入口照常工作。

每个账号、项目和套件独立登记。操作人核对登记版本和快照后，在本地普通权限的 PowerShell 7 中执行。需要额外 VC 运行库的套件可在 Grant 时提供已核对的 x64 目录 `-VcRuntime`。MCP 不能登记或扩大权限。

~~~powershell
$tool = "$env:LOCALAPPDATA\RdpTestRunner\Set-SandboxApproval.ps1"
$suite = @{Project='sample'; Suite='smoke'}
& $tool -Action Show @suite
$decision = & $tool -Action Grant @suite -Snapshot '<已审核的完整小写 SHA-256>'
# 临时授权用完后，按原登记编号撤销
& $tool -Action Revoke @suite -GrantId $decision.grantId
~~~

重新登记或换快照后须重新核对。源码、Skill 和 MCP 共用同一安装目录的 `state\background`。不要复制旧队列、重放旧请求或手工删除 `owner.json`。已存在其他实例时保留它。

系统重启或重新登录后，沙盒队列被唤醒时会先核对旧登录。需要手动复核时用本机 Skill 入口执行下列操作。核查不会启动或关闭沙盒。

~~~powershell
$homeDir = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
$entry = Join-Path $homeDir 'skills\rdp-test-runner\scripts\Invoke-RdpTest.ps1'
$check = & $entry -Action checkSandbox | ConvertFrom-Json
$check
$id = $check.id
# 仅在返回 eligible 并核对原 ID 后执行，仍会再次验证
if ($check.state -eq 'eligible') { & $entry -Action archiveSandbox -JobId $id }
~~~

`blocked` 时保留记录和实例。`currentLogin` 表示仍属本次登录，应走原任务恢复流程。`instancePresent`、`otherInstance`、`serverBusy` 或 `clientActive` 时等待原使用方结束后再核对。`evidenceUnverified` 时保留原始证据。未完成的任务按失败归档，`releaseEvidence=verifiedVacant` 表示两次查询确认无实例，`inputRemoved=false` 表示原输入仍保留。不要删除锁、篡改记录或重新发送旧请求。

## 本机安装

在测试程序所在的 Windows 主机安装。可以按需创建独立子会话，也可复用已经登录的测试 RDP。各电脑独立部署，不会通过网络控制另一台电脑。只复制 Skill 文件，不复制原机的任务、账号配置、结果或已安装的执行器目录。

## 一次性部署

推荐使用 [PowerShell 7.6 或更高的 7.x 版本](https://learn.microsoft.com/zh-cn/powershell/scripting/install/install-powershell-on-windows)，Windows PowerShell 5.1 为可选兼容环境。请使用 64 位安装程序，为所有用户安装到 `%ProgramFiles%\PowerShell\7`。部署和运行使用 Windows 自带的 .NET Framework 编译器，无需安装 .NET SDK。

无控制台执行器优先选用上述目录中的 `pwsh.exe`。没有合适的版本时才查找系统的 `powershell.exe`。任务开始后不会换版本重试。脚本套件和绘制探针沿用执行进程的版本，队列调度沿用提交端版本。可在 `started.json` 和 `result.json` 中查看 `workerEdition` 与 `workerPowerShell`。旧版直接以 Windows PowerShell 启动的计划任务会保留原入口。

在安装后的 Skill 目录打开 PowerShell，运行 `$PSVersionTable.PSVersion` 查看调用端版本。以下示例使用同一账号的两个会话。先用 `sessions` 核对候选项。仅在已获授权时为该账号创建新的最低权限、按需运行的交互式任务。已有适用执行器直接复用。不要提交密码、提升执行权限、覆盖已有任务或修改远程桌面策略。

~~~powershell
$entry = Join-Path $PWD 'scripts\Invoke-RdpTest.ps1'
& $entry -Action sessions
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
& .\scripts\runner\Install-Runner.ps1 -InstallRoot $runner -TaskName RdpTestRunner-Local -TargetUser $user -Submitter $user
& $entry -Action desktop -InstallRoot $runner
$probeKey = [guid]::NewGuid().ToString('N')
& $entry -Action probe -InstallRoot $runner -RequestId $probeKey -WaitSeconds 30
~~~

如果另一套调度器也在使用这个桌面，且它通过独占打开一个固定文件来互斥，可在安装时加 `-SharedLockFile <已有的本机 .lock 文件>`。执行端会在整个任务期间以只读方式独占该文件。在派发前发现占用会排队，其他调度器在派发瞬间抢到锁时仍可能返回 `busy`。文件丢失或不可读时停止，不会创建或修改该文件。未配置时只与同一会话的其他新版执行器互斥。

选择现有可信 NTFS 父目录下的全新路径。若另用测试账号，需让它能遍历到安装目录，并明确指定 `-TargetUser` 和 `-Submitter`。临时验收另选唯一的新路径和任务名。结束后确认所有任务终止，再用该安装目录的 `Remove-RunnerTask.ps1` 移除本次临时任务，保留结果。等待到期时先按 ID 查到终态。

### 自动桌面的前提

从工作电脑的本地控制台用普通权限调用。自动模式要求执行账号与当前账号相同，Windows 支持并已启用[子会话](https://learn.microsoft.com/zh-cn/windows/win32/termserv/child-sessions)，本机远程桌面服务和系统 RDP ActiveX 控件可用。只支持本机。无需新增常驻服务、客户端安装包或测试账号。

- `-Action desktop` 只读查询。`enabled` 表示系统功能已开启，`canCreate` 表示来源、空闲条件和启动检查通过，登录与绘制仍须实测。`childSessionId=-1` 表示没有编号。`reserved=true` 表示 Windows 保留了未登录的编号，未发现对应会话。不要自行按编号注销。
- 若 `enabled=false`，请由电脑管理员按本机策略决定是否使用 [WTSEnableChildSessions](https://learn.microsoft.com/en-us/windows/win32/api/wtsapi32/nf-wtsapi32-wtsenablechildsessions) 启用。启用后可能需重新登录父会话。运行器不会改远程桌面、注册表、防火墙或凭据保护设置。也可继续连接独立测试 RDP，传 `-ExistingOnly`。
- v0.2.7 的 `probe` 与 `run` 默认只复用本工具创建的桌面，空闲时可自动创建。Windows 同时只支持一个活动子会话。已有外部连接时，仅在确认专用于测试且不会转发鼠标移动后，在两个命令上都指定 `-SessionId`。只有普通单次运行或探测且唯一候选已确认专供测试时才用 `-ExistingOnly`。它不能和 `-Mode interactive` 或 `-RequireAutoApproval` 组合。需要用户在场时只用 `-Mode interactive -SessionId $session`，未就绪时省略会话号。
- 新登录前检查两类风险。检查器会比对工作会话的进程名与当前账号可见的、在 Microsoft 目录以外的交互式登录任务，也会检查当前用户的 `Run\WallpaperEngine` 与已运行的壁纸引擎。仅当任务策略是 `IgnoreNew`、状态为运行中且任务计划程序仍持有实例时，才跳过此任务的重名警告。只有同名进程不能证明该任务仍在运行。其余发现重名时，`logonConflicts` 给出程序名，`canCreate=false` 阻止新登录。该检查可能误报，无法覆盖脚本间接启动、服务、组任务或检查后发生的变更。不要为绕过检查而关闭用户程序或改启动配置。
- 安装时使用 .NET Framework 的本地编译器生成 `RdpDesktop.exe`，仅在维持连接时运行。工具申请用最小启动程序代替常规桌面。用 `-Action desktop` 查看 `viewerPid` 和 `shell`。值为 `minimal` 表示已收到该程序的启动信号，`system` 表示未确认，Windows 仍可能启动资源管理器与登录项。两种情况下系统登录任务都可能运行，不承诺账号隔离。
- `managed=true` 表示当前安装持有连接。任务运行时保持连接，任务结束后默认空闲 60 秒自动注销。仅在用户明确要求时用安装目录的 `Set-DesktopIdle.ps1 -Seconds 15` 修改下一次自动连接的等待时间（15 至 3600 秒，默认 60）。`desktop` 返回 `configuredIdleSeconds` 和当前的 `idleSeconds`。不要为测试临时改变其他项目正在使用的桌面。要提前释放，确认所有任务结束后执行 `& $entry -Action release`。只对工具本次创建且身份仍匹配的空闲连接有效。不要在自动桌面进行日常工作或保留未保存文件。
- 连接窗口运行在非输入 Win32 桌面，禁用焦点捕获、鼠标指针同步、剪贴板、磁盘和音频重定向。测试进程仍在另一个真实 RDP 会话内运行。此隔离不限制同账号文件访问。没有合格会话时会报错。

### Windows 要求额外登录时

先用正常的 Windows 登录状态探测一次。若提示 `2055` 或登录超时，先核实账号、主机策略和系统支持。若组织允许保存凭据，可由用户本人一次性完成以下设置。

1. 在本机运行 `whoami` 确认当前完整账号。打开控制面板中的“凭据管理器 → Windows 凭据 → 添加普通凭据”。
2. 地址填 `rdp-test-runner/localhost`，用户名填上述完整账号，在 Windows 界面输入该账号密码。PIN 不适用。不要将密码输入聊天、命令、清单或配置文件。
3. 再运行一次 `probe`。如果仍然失败，停止重试并检查账号或密码是否已变更。不要关闭系统安全功能。

这项配置是可选的。存在该条目时，专用连接进程优先使用它，只接受当前账号和本机子会话。**同一用户身份运行的其他软件也可能读取普通凭据。** 不接受该风险时，保留手动连接方式。要撤销此设置，在凭据管理器中删除该条目。卸载、换机或更改密码后也应检查该条目。

### 自启动管理器

从 `desktop.lifecycle` 判断桌面状态。优先告知用户“使用中 / 正在注销 / 已注销 / 外部连接 / 待核实”，会话号只用于定位，不能由编号递增推断残留。仅在 `cleanup.verified=true` 时报告该次自动登录的会话已消失、连接器退出且残留为零。外部会话存在时不要把上次结果归给它。

管理器默认隐藏已禁用项。仅在自动桌面就绪后的约 45 秒内采样，标出会话和采样时间，注销后显示历史。工作集含共享页，短暂运行项显示采样峰值。不要把同名进程当作路径确认，也不要把未观察到当作已跳过。

启动项由用户本人选择。只读检查可用执行器目录的 `Get-StartupDiagnostics.ps1 -Name picpick,explorer -Json`。仅 `scope=managed` 含本次登录的进程数据。来源按名称匹配，留意 `partialSources`。只有 `skipRecorded=true` 才能确认同名程序至少有一次自启动被跳过。

v0.3.21 起，报告 `packagedTasks` 分开列出当前用户的 `state` 和 `manifestEnabled`，无证据为 `unknown`，不修改打包应用。登录时工作应用异常重启，先用 `-Name` 限定相关程序，核对 `loginImpact.sessionId`、`sampledUtc`、`finished`、`limited` 和 `changes`。这是最近一次受管登录的历史观察，与实时进程快照分开。`replaced` 仅表示同路径原进程全部消失且有新实例。不能据此认定触发原因、禁用启动项或申请结束进程。

用户需要调整时，提供安装目录下 `StartupManager.exe` 的路径，由本人核对勾选并保存。AI 不修改名单、不代操作窗口、不绕过受保护行。只支持当前用户的普通 Run 项和标准快捷方式。旧 PicPick 规则仍然有效，可手动恢复后重新勾选。移动或卸载前请本人在管理器里全部恢复，或使用 `Restore-Startup.cmd`。备份留在本机。

### 可选的启动配置

仅适用于同时有两项标准配置、使用简体中文或英文登录事件的 Windows 电脑。需要当前用户的 FanControl 任务（唯一触发器为任意用户登录、延迟 30 秒、最高权限交互令牌），以及当前用户 `Run` 中的 `WallpaperEngine`（双引号包围的本地 wallpaper32.exe 或 wallpaper64.exe 路径，参数仅为 `-silent`）。不符合条件时保留原状。普通测试、安装和升级都不自动调整启动配置。

1. 在工作桌面从可信的安装目录运行预览和备份。首次备份会把原任务 XML、权限、启动值及类型写到 `%LOCALAPPDATA%\RdpTestRunner-Startup\original.json`。在本机保留文件，不要上传、替换或复制到其他账号。再次运行不会覆盖它。
2. 核对预览后，只在同一账号的管理员 PowerShell 中执行 Apply。不要更换用户。该步骤单独进行，之后的桌面测试继续使用普通权限。
3. 在下一次正常本地登录后，确认风扇控制和壁纸按预期运行。如应用自行重写设置、日志不可用或本地语言发生变化，先核对实际状态。不要自动触发 FanControl 进行试验。

~~~powershell
Set-Location (Join-Path $env:LOCALAPPDATA 'RdpTestRunner')
.\Set-ConsoleStartup.ps1 -Action Preview
.\Set-ConsoleStartup.ps1 -Action Backup
# Once, from an administrator PowerShell under the same account
.\Set-ConsoleStartup.ps1 -Action Apply
.\Set-ConsoleStartup.ps1 -Action Status
~~~

两项均订阅本机 LocalSessionManager 的 21 号登录事件，要求账号匹配且地址为“本地”或 `LOCAL`。手动 RDP 与自动子会话都跳过这两项。地址字段取决于当前系统的事件格式。预览会核对本次启动以来的实际控制台事件。FanControl 保留原有动作、权限与 30 秒延时。壁纸引擎使用普通权限、延时 5 秒的单独任务，确认后移除原 Run 值。不修改风扇曲线，不结束任何已运行的程序。成功后应看到 `fan=Console`、`wallTask=true`、`wallRun=false`、`hasBackup=true`。

**一键恢复**时双击安装目录的 `Restore-ConsoleStartup.cmd`，使用原账号完成 Windows 的管理员确认。也可在该账号的管理员 PowerShell 执行 `.\Set-ConsoleStartup.ps1 -Action Restore`。成功后 `fan=Original`、`wallTask=false`、`wallRun=true`。恢复只修改已核对的触发器、Run 值与本工具创建的壁纸任务。遇到无法核对的改动会停止，请保留备份并检查差异。卸载前若要还原旧行为，先恢复再移除文件。

### 升级执行器

从新版安装包执行更新。使用同一安装和提交账号时，v0.3.x 和 v0.4.x 的升级会自动排队，其他项目可以继续提交。原有 v0.1.0 和 v0.2.0 至 v0.2.21 安装仍须在空闲时升级。仅支持未定制的运行文件。将校验过的压缩包解压到新目录，在其中的 `rdp-test-runner` 目录打开 PowerShell 7。自定义安装请修改 `$runner`。保留 `Update-Runner.ps1` 同目录的 `UpgradeHistory.ps1` 和 `UpgradeHistory.json`，升级时需要它核对旧版源码。

~~~powershell
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
& .\scripts\runner\Update-Runner.ps1 -InstallRoot $runner
if (!$?) { throw 'Runner upgrade failed' }
$expected = & { . .\scripts\runner\Session.ps1; Get-RdpRunnerVersion }
foreach ($name in 'RdpCore.dll','RdpDesktop.exe','RdpCleanup.exe','StartupManager.exe','StartupFilter.exe') {
    $version = [Reflection.AssemblyName]::GetAssemblyName((Join-Path $runner $name)).Version
    if ($version -ne $expected) { throw "Unexpected version of $name" }
}
& .\scripts\Invoke-RdpTest.ps1 -Action desktop -InstallRoot $runner
~~~

保留更新进程直到结束。队列默认最多等 7200 秒，`-QueueTimeoutSeconds` 可缩短等待，`-NoWait` 仅在空闲时更新。更新不会注销手动连接。自动桌面若仍有任务等着复用，会让这些任务先执行，再等桌面按原策略释放。排队期间旧版可能显示 `refresh`，新版显示 `update`。不要为加速升级而恢复已暂停的队列。

更新 ID 和本地路径会写到终端。`state\updates\<ID>\result.json` 记录结果，`backup` 目录保存替换前的程序文件，`backup.json` 记录原始哈希。更新不改写项目、授权、测试结果或登录配置。新进程会加载执行器完成离线自检，无需连接 RDP。源码和程序集版本均匹配时只自检。

确认 `updated` 或 `unchanged` 且 `selfCheck=true` 后，将旧 Skill 备份到技能目录之外，再把新版放到原位置，启动新对话。`rolledBack` 表示已恢复原文件。若显示 `rollbackFailed`，保留备份与暂停状态，核对 `failedFiles` 后再处理。进程被强制终止或断电时请先检查回执和备份。

新安装默认用 `RdpDesktop.exe --worker` 无控制台启动。旧安装只更新文件会保留 PowerShell 入口，核对身份和独立桌面后，执行器只脱离自己的控制台，启动瞬间仍可能短暂显示终端。`workerConsole` 为 `none` 表示没有控制台，`detached` 表示已脱离，`attached` 或 `detachFailed` 表示仍需检查。经部署者授权，备份任务定义和权限，再对上面的更新命令加 `-WorkerHost Windowless`。回退入口用 `-WorkerHost Legacy`。两个入口都强制校验账号、最低权限、无触发器和原安装路径。此选项不影响测试应用主动创建的窗口，也不修改其他调度器的任务。

### 测试桌面交接保护

高负载名单与本次退出清单中重合的程序，即使还没出现窗口，也会按测试会话、完整路径和本轮创建时间检查。此时可能同时出现 `blockedByApps` 与 `manualReview`。只用于交接保护的记录不授予退出权限，不能据此发起批量退出。若交互套件主动启动这些程序，应等目标窗口就绪且执行器已观察到实例后再返回。

交互测试结束时，执行器检查本轮在专用 RDP 新观察到的外部窗口进程。覆盖显示器的非最小化窗口自动受保护。对退出全屏后仍可能占用资源的程序，可在 `requiresInteraction: true` 的套件里配置 `"highLoadApps": ["Render.exe"]`，或在本轮 `run -Mode interactive -SessionId $session`、`resume -SessionId $session` 加 `-HighLoadApps 'Render.exe|Viewer.exe'`。两份名单合并，每份最多 16 个不同的 EXE 文件名，不接受路径和通配符。名称仅用于暂停交接，不能用于授权退出。

- 用 `-Action queue` 查看 `paused`、`handoffBlocked` 和 `blockingApps`。出现 `blockedByApps` 时原结果已经可读。即使选择保留、无人回答、UAC 被拒绝或已过期，后续测试仍排队。按原会话、PID 和创建时间确认所有阻塞实例已退出或被替换，才自动交接。核对失败保持等待。
- 按任务 ID 分工。`waitingClientAction=waitForHandoff` 表示后续任务静默等待原 ID 或原命令。旧版没有该字段时同样处理。不能从交接保护、排位、`review` 或等待超时推断 UAC 结果，不能因此请用户关程序或另发请求。只有原任务处理方或独立领取到有效提醒的客户端跟进退出。原任务的自动流程和补问都结束后，复查仍需处理的实例再决定是否说明人工操作。
- `-Action pause` 暂停本安装下同一提交账号的后续派发，运行中的测试继续。已接入的旧入口也等待，暂停期间不会创建新桌面。`-Action resumeQueue` 只撤销手动暂停。暂停跨对话保留，排队任务仍有原来的两小时上限。恢复无需重新提交。
- `-Action resources` 按需查询阻塞实例的工作集、最忙 GPU 引擎百分比和独立显存字节。无计数器或身份无法核实时指标可能为空。不会根据读数自动关闭、挂起、最小化或切换窗口，暂停队列也不会释放现有显存。
- 在原测试桌面正常退出应用，或按已核实的本轮清单亲自确认一次 Windows UAC。经用户明确同意保留程序并接受干扰时，才可从原提交会话执行 `-Action allowHandoff -JobId $originalId`。仅放行这一项并记入回执，不清除手动暂停，不终止进程。普通小窗口仍按原交接等待规则处理。

原生命令使用 `queue`、`resources`、`pause`、`resumeQueue`、`allowHandoff ID` 和 `--high-load-apps 'Render.exe|Viewer.exe'`。复用同一请求 ID 时名单必须保持不变。暂停和保护仅影响本工具接入的队列，不限制独立启动的第三方程序。已在测试前运行或没有可观察窗口的后台进程可能无法识别。

### 主桌面启动

仅适用于从普通权限的本机控制台调度到同账号、可见、专用的 RDP。先 `probe` 核对会话，再 `inspect` 核对受信任、无 `cleanupTarget`、明确 `requiresInteraction=true` 的普通权限观察用例。自动桌面、自动审批和要求管理员权限的套件均不支持。先确认没有同名测试进程。工作桌面的同名程序不纳入启动或退出范围，但应用自身仍可能共享配置、占用 GPU 或激活其他实例。

核对每个本机可信 EXE 的完整路径、版本、签名和依赖目录。启动助手直接启动的程序将以管理员身份无参数运行，不能用脚本、解释器、安装器或来历不明的下载。文件摘要无法证明依赖安全。同账号下的脚本、安装目录及项目须可信。

v0.3.15 起，可从本轮退出清单按原顺序选出 1 至 2 个直接启动项。下例只启动第一个程序，第二个由第一个联动打开。若两者都应由助手直接启动，改用 `$direct = $files`。交接保护必须覆盖全部程序。两份清单绑定同一快照和本次预览，不能中途新增目标。

```powershell
# $paths 是分别审核过的两个 EXE 的完整路径数组。
$files = $paths -join '|'
$direct = $paths[0]
$names = ($paths | ForEach-Object { [IO.Path]::GetFileName($_) }) -join '|'
$job = & $entry -Action run -Project $project -Suite $suite -Mode interactive `
  -SessionId $session -RequestId $key -HighLoadApps $names -CleanupPaths $files `
  -CleanupDescription 'Exit this test pair after observation' -TrackDelivery -WaitSeconds 0 | ConvertFrom-Json
# 等到 status 为 running 且 activity.rootPid 已出现，观察用例需要保持运行。
$preview = & $entry -Action prepareLaunch -JobId $job.id -LaunchPaths $direct | ConvertFrom-Json
$preview | Format-List session, targets, cleanupOnly, expiresAt
```

在这里停下。复核 `targets` 中直接启动的程序和 `cleanupOnly` 中只登记退出的程序。向用户分别说明两者、风险和所选桌面。只有用户明确要求本次启动并愿意被打断，才在预览有效的五分钟内执行下一条命令。

```powershell
& $entry -Action launch -JobId $job.id -LaunchPaths $direct -LaunchId $preview.launchId
```

本人在主桌面核对 Windows 显示的 `RdpLaunch.exe`，请在 60 秒内处理。启动助手由本机 .NET Framework 按本轮清单临时生成，没有发布者签名。命令行不接受目标程序参数。Windows 任务计划程序只在本人同意后用于选择 RDP 会话。临时任务没有触发器和密码，权限限管理员和系统。核实任务已删除后才按顺序启动。两个程序时，最多等首个主窗口稳定 8 秒，未出现便停止并报告部分启动。默认不切换前台，需要最后一个程序获得焦点时见下节。启动助手随后退出，不改变原执行器的权限。系统策略限制时停止，不降低 UAC 防护。

同一任务只能请求启动一次。拒绝、过期、部分启动或结果未知时，查询原 ID 的 `launch.state`、`activity` 和 `cleanup`，不要自动重发。`started` 仅表示助手启动了清单内进程，仍需核对实际窗口和用例结果。若助手意外中断并报告清理不完整，先核对任务计划程序和 Program Files 下的 `RdpTestRunner-Launch-` 临时项，不通过重试处理。正常退出授权仍独立进行，可选 `showConsoleUac`。未获授权不强制结束。应用自行触发的额外 UAC 不由本工具接管。

#### 仅让最后一个程序在测试桌面取得前台

启动前明确需要窗口焦点时，可在上面的预览和确认两条命令末尾都加 `-ForegroundLast`。原生命令行在对应命令末尾都加 `--foreground-last`。预览必须返回 `foregroundLast=true`。它只适用于清单末位的本次新实例，不能给出 PID 或切到旧窗口。清单顺序、路径、文件和前台选项均绑定本次 `launchId`。这不增加一次 UAC。

启动助手在已绑定的测试 RDP 内等待目标主窗口稳定，最多等 18 秒。已在前台时直接复核。否则核对两边登录、原任务存活、窗口归属、可见性和测试桌面的输入活动，短暂显示自己的 RDP 状态窗口（无需点击），仅在取得前台且目标仍匹配时把焦点交给目标。Windows UI 自动化只访问启动器自己的状态窗口，原生无边框目标无需支持窗口自动化。助手不切换工作桌面的窗口，不更改前台锁定设置，不最小化其他程序。用户正在操作测试桌面、窗口最小化、提供程序超时或身份变化时停止。

`status` 的 `launch.foregroundImage` 标明目标。`launch.foreground` 为 `alreadyForeground` 或 `activated` 表示连续 4 次采样均确认前台窗口属于新进程。命令返回 4 且 `launch.state=foregroundUnconfirmed` 时，查 `windowNotReady`、`contextChanged`、`providerTimeout`、`providerUnavailable` 或 `notConfirmed`。目标可能已经在运行，不要重发启动。测试是否全屏、后续窗口是否保持前台须按实际用例验收，失败时保留原结论和退出流程。

### 一次确认

从 v0.2.10 起，部署者可以在登记项目时给一个交互套件指定一个独立、仅供测试的窗口程序。程序必须放在原清单目录顶层并随快照登记。文件名只用英文字母、数字、下划线或连字符，扩展名为 `.exe`。请使用与日常程序分开的测试副本。不要把常用应用、系统工具、服务或可能承载未保存工作的程序设为退出目标。只在信任同账号程序、安装目录和快照的环境使用。

~~~powershell
& "$runner\Register-Project.ps1" -Manifest $manifest -Submitter $sid -CleanupSuite observe -CleanupApp TestWindow.exe
$info = & $entry -Action inspect -Manifest $manifest -Suite observe | ConvertFrom-Json
$key = [guid]::NewGuid().ToString('N')
& $entry -Action run -Mode interactive -SessionId $session -Manifest $manifest -Suite observe -RequestId $key -ConfirmCleanup $info.cleanupTarget.image -CleanupDescription '本次验证设置窗口的专用样例'
~~~

`$sid` 是当前同账号的 SID，`$session` 是已探测且由本人指定的可见测试 RDP。`observe` 需要 `requiresInteraction=true`，测试入口本身仍须以普通权限运行。登记时固定原路径和文件哈希，清单不能自行声明此能力。重新登记需再次指定，自动刷新不会继承。调用方可在 `resume` 时传同样的参数。原生命令用 `--cleanup confirm --cleanup-app TestWindow.exe --cleanup-description "Test settings window"`。说明为 4 至 80 个字符的单行文字，只用于展示。不要包含敏感信息、命令或换行。

#### 本轮退出清单

交互任务的 `launch.launchImages` 和 `launch.cleanupOnlyImages` 记录本次提交给助手的范围，进程是否出现以实际观测为准。仅凭父子进程关系不能申请退出。每个目标都须是这次测试中新出现、仍具备可核对身份的实例。缺项、路径变化或归属不清时保留程序，按手动核对流程处理。启动同意不含退出授权。

若交互套件没有登记退出目标，可在提交或恢复测试时声明本轮专用的管理员程序。AI 从可信的测试配置核实完整路径，无需把应用复制到快照、变更项目登记或让用户手动填写 PID。路径只用于比对，不会启动程序或授予退出权限。

~~~powershell
# $paths 是已核对的本机 EXE 绝对路径数组，每个程序列一次。
$key = [guid]::NewGuid().ToString('N')
& $entry -Action run -Mode interactive -SessionId $session -Project $project -Suite $suite -RequestId $key -CleanupPaths ($paths -join '|') -CleanupDescription '本轮测试启动的两个空白验证窗口'
~~~

原生命令使用 `--cleanup paths --cleanup-paths "$joinedPaths" --cleanup-description "Test windows"`。只允许本机固定磁盘上 1 至 16 个文件名互不相同的 EXE，拒绝链接、系统组件和受保护程序。完整路径和 SHA-256 记录在本机任务中，不能在结束时补填或更改。程序必须在本次测试期间新启动、仍然可见且身份明确。同一目标有已退出、状态不明、同名冲突，或清单中的程序缺失时，不会自动缩小范围。其他名称的进程只作观察记录。命名、路径、哈希或归属不明时保留人工核对。请勿选择常用软件或承载未保存数据的程序。

#### 交接等待

以下放行规则适用于没有手动暂停、也没有受保护残留的队列。退出选择期限不会因保护而延长。

仅在 `run` 或 `resume` 指定 `-CleanupPaths` 或 `-ConfirmCleanup` 时可以设置 `-CleanupGraceSeconds`。默认 60 秒，可选 0 至 300 的整数。原生命令行使用 `--cleanup-grace 60`。同一请求 ID 重发时须保持时长一致。设置为 0 可立即交接，仍保留有效的聊天退出选择。

- 原任务先返回测试结果。只有执行器生成首次有效退出选择，才保留原任务的队列位置。以生成选择的时刻为起点，不按收到消息或回复的时间重新计时。`queue` 中显示 `awaitingExitChoice` 和 `handoffUntil`，原任务的 `exitReview.handoffUntil` 给出同一截止时间。
- 选择保留或改用手动勾选时立即回复 `keep`。选择显示时，退出任务在原位置启动，等待 Windows 确认处理完毕后再按原顺序放行后续项目。外部锁或正在运行的任务仍有优先权。
- 无人回答不会弹 UAC。交接截止后自动放行，原选择在最初的 5 分钟内仍有效。若这时桌面已忙，按下方空闲提醒处理。补问没有新的保留期。没有退出选择的任务照常交接。

#### 提问与确认

**只在这一次切到工作桌面确认**　默认的 `-Choice showUac` 仍在可见测试 RDP 内请求 Windows 确认。若本人对本轮列出的实例明确选择“这次在主桌面显示退出 UAC”，用 `-Choice showConsoleUac` 替代它，多实例仍须给出同一个 `-BatchId`。此操作会打断主桌面输入。只允许从原本机控制台、同一登录和同一账号发起，RDP 必须仍可用。核对 Windows 显示的是 `RdpCleanup.exe` 后由本人决定。成功后只结束已核实的测试实例，可能丢失未保存内容。工作桌面程序始终排除。拒绝、超时、核验失败或无人回答时不会换桌面重试，也不记住上次选择。结果中 `exitReview.consentDesktop` 记录请求位置，`uacRequested` 记录是否尝试调用 Windows。

退出助手仅处理本轮退出，启动需要单独核对和确认。执行器先绑定原任务、测试登录、进程及选择。普通权限的主桌面助手只在测试端准备好后向 Windows 请求本次确认。提权助手独立重新核验，并要求仍在线的测试端再核对窗口。全程不搬移窗口、不代点、不关闭安全桌面。命令可能会等待本人响应。

默认由用户在套件运行期间手动启动专用程序，也可使用上面的主桌面启动流程。用例通过、正常返回正的失败码或缺少声明的产物时，执行器只为本次新观察到且仍可见的匹配实例提供选择。跟踪任务先返回 `pendingDelivery`，确认送达后变为 `awaitingChoice`。原任务立即返回结果，存在可用选择时按上节等待交接。测试 RDP 不显示退出说明或倒计时，也没有后台进程等回复。

1. 用原 ID 等待用例终态。`testFailed` 仍返回非零，保留错误并解析 JSON。清理不会改变测试结果。超时、取消、控制台中断或环境异常不提供此流程。跟踪任务先[领取，提问后确认送达](#跨对话恢复)，旧任务只处理本次刚返回的 `reviewPending=true`。Codex 在当前对话中提问一次，说明会话、用途、程序、PID、为何退出和强制退出可能丢失未保存内容。默认选项为保留程序。
2. 不回答就保留程序。跟踪任务自确认送达起、旧任务自生成选择起 5 分钟内可选择一次，超时后查询会显示 `expired`。选择保留时提交 `keep`，回执为 `kept`。两者都不会请求 UAC。
3. 仅当本人明确选择「我已在测试 RDP，现在显示 Windows UAC」后才发送 `showUac`。若原会话忙碌，按下文等待空闲提醒，不延迟弹窗。请求成功后在本次选定的会话亲自核对 Windows 显示的 `RdpCleanup.exe`。同意后助手再次核验任务、登录、进程创建时间、项目、路径、文件哈希和系统进程保护，只能结束列出的实例。拒绝则保留程序。
4. 提问和回复由 Skill 处理，命令行无法验证对话来源。同账号能调用执行器的其他程序也能发起显示请求。选择、描述和一次性编号都不授予管理员权限。Windows 仍要求本人确认。仅在可信的本机使用。

~~~powershell
$job = & $entry -Action wait -JobId $id -Until review | ConvertFrom-Json
$offer = $job.exitReview.offerId
# 在这里停下。核对结果并提问。不要预先运行下面任何一条命令。
~~~

**同一任务的多个实例**　当同一任务留下 2 至 16 个可核实实例时，允许同一个已登记程序或本轮清单中不同的程序。`exitReview.instances` 给出按 PID 排序的固定清单，`batchId` 标识该批次。按每项 `image` 和 PID 向本人列出全部程序、用途和风险，提供保留全部、一次 UAC 结束整批和手动勾选三个选项。只有明确同意对整批显示 UAC 时才传批次。一个实例继续用 `exitReview.pid` 和 `created`。不能合并其他任务，不能向 CLI 传入自选 PID。超过 16 个、归属不清或只想结束部分时使用下方人工窗口。

用户明确选择保留时可执行 `& $entry -Action review -JobId $id -OfferId $offer -Choice keep`。以下命令仅适用于明确选择现在显示 Windows UAC 的情况。

~~~powershell
$extra = @{}
if ($job.exitReview.instances) {
    $count = @($job.exitReview.instances).Count
    if ($count -lt 2 -or $count -gt 16 -or $job.exitReview.batchId -cnotmatch '^[a-f0-9]{32}$') { throw 'Invalid batch' }
    $extra.BatchId = $job.exitReview.batchId
}
$reply = & $entry -Action review -JobId $id -OfferId $offer -Choice showUac @extra | ConvertFrom-Json
if ($reply.exitReview.reviewJobId -ceq $offer -and $offer) {
    & $entry -Action wait -JobId $offer
}
& $entry -Action status -JobId $id
~~~

原生命令行使用 `review ID --offer OFFER --choice keep` 、`showUac` 或本次明选的 `showConsoleUac`。多实例显示请求附加 `--batch BATCH_ID`。一次选择只对应同一原任务的固定实例。助手先核对整批并固定全部句柄，逐个复核关键进程保护及授权有效期，遇到失败停止。已经退出的程序无法回滚。`partial` 表示部分退出，分别核对 `exitReview.instances` 与 `cleanup.apps`，禁止重试。退出任务使用独立 ID，启动过迟会拒绝。`result.json` 保留用例原始结果。按原 ID 查询最终 `exitReview.state` 和 `cleanup.apps`，只有 `exited` 表示已确认退出。`busy`、`declined`、`expired`、`unavailable` 或未确认时禁止重试。无法核实时，使用下方手动核对方式。

#### 未看到退出 UAC

先分清 Codex 是否获准运行命令，以及 Windows 是否收到退出请求。原测试的 `status` 会附带 `exitDelivery`，读取不会打开窗口或授予权限。

| `stage` | 含义和处理 |
| --- | --- |
| `pendingDelivery` | 首次问题尚未确认送达。只凭本次有效领取提问，不能提交选择。 |
| `notReceived` | 尚无执行器接收记录。核对平台原始提示，不能据此断定命令未执行。 |
| `received`、`preparing` | 已留有接收记录或正在准备。不要重发，查看原任务回执。 |
| `windowsRequested` | 助手尝试调用了 Windows。本人在所选桌面处理。 |
| `busy`、`kept` | 忙碌按原流程补问一次，选择保留不弹窗。 |
| `failed`、`declined`、`expired` | 查看 `reason` 和实际残留，通知用户，不重复请求。 |
| `completed` | 逐个核实退出记录，原测试结论独立保留。 |

`codexApproval=notObservable` 表示本机无法得知平台结论。仅在平台明确报告执行前审核超时、确认命令未运行且准予再试时，才可按原选择重试一次。先检查同一有效选择、桌面和完整批次、`notReceived` 及实例归属。在相同 `review` 命令末尾加 `-RetryAfterApprovalTimeout`（原生命令行 `--retry-after-approval-timeout`）。`timeoutReported` 表示调用方报告了超时。重试仍经过同样的权限审核和本人 Windows 确认。发现任何不确定记录立即停止。

用原测试 ID 查询 `status` 的 `exitReview`。收到 `state=requested` 只说明退出任务已提交，校验可能仍在进行。等退出任务结束再核对最终结果。不要重发、代点或切换前台窗口。

- **执行器接收**　接单与后续准备共用从记录选择开始的 60 秒，接单不会重新计时。接单耗时 `dispatchMs` 分为记录选择至生成请求的 `choiceToRequestMs`，以及生成请求至执行器领取的 `requestToClaimMs`。后者包含系统调度和进程启动。接单超时记为 `dispatchTimeout`。v0.3.6 的独立接单上限为 15 秒。已经接收的选择不能按平台审核超时重发。
- **准备和核验**　从记录选择到尝试调用 Windows 须少于 60 秒。执行器完整复核快照和目标文件，耗时见 `snapshotMs`、`targetMs`。从取得任务锁到建立临时授权的总准备耗时见 `preparationMs`。超时为 `preparationTimeout`。校验失败时检查 `stage`、`reason` 和可用的 `error`，例如 `snapshotFailed`、`targetsFailed` 或 `helperValidationFailed`。
- **Windows 确认**　`uacRequested=false` 表示尚无调用 Windows 的记录。为 `true` 时，`uacRequestedAt` 和 `helperCheckMs` 标记尝试调用的时间和助手校验耗时，不能证明本人看到了提示。旧版记录缺少字段时按未知处理。`windowsRequestFailed` 表示调用失败，`consentDeclined` 表示 Windows 返回取消，`consentTimeout` 表示已过期。临时授权仍从助手启动前建立授权锁起算，最长 60 秒。`-CleanupGraceSeconds` 只控制等待首次选择时的队列交接。

#### 队列空闲后补问一次

首次选择现在显示时，若有其他项目运行、共享锁被占用，或已不再保留原位置且有人排队，命令返回 4，原测试结果不变。此时仅记录 `exitReview.state=busy` 和 `reminderPending=true`。旧选择已失效。用原任务 ID 在当前对话中启动一次等待。

~~~powershell
$notice = & $entry -Action wait -JobId $id -Until reminder | ConvertFrom-Json
if ($notice.reminderClaimed) {
    $item = $notice.reminderClaim
    # 核对领取期限及原任务，在 Codex 中重新提问。
}
~~~

- 等待使用临时文件监听，结合计划任务和共享锁检查。其他项目照常进入 FIFO。等待本身不占队列位置、不保留桌面、不启动退出助手。队列空闲，或仅原任务的交接保护挡住队首，且执行器和共享锁连续空闲 3 秒后才核对账号、登录、登记、原程序及创建时间。只有一个等待方能收到新提问。工作桌面无法直接查询管理员进程时，仅用本机 CIM 核对该实例的进程号、会话、映像名和创建时间。实际退出前仍由专用 RDP 中的助手复核完整路径、文件哈希和进程句柄。
- 最长自首次忙碌等 2 小时。`-WaitSeconds` 可缩短当前调用，0 只查询，等待超时返回 3。关闭对话后不会自动新开对话。下次使用 Skill 时可以自动接管尚未发出的提醒。原生命令为 `remind ID --wait SECONDS`。
- 下方送达确认成功后，新编号有效 5 分钟。只在补问得到明确答复后按上文提交新选择。再次忙碌、无回复、保留、拒绝、目标已退出或无法确认时，不再补问或重试。已经显示的 Windows UAC 仍需本人处理。正常测试有优先权，已经发起的 UAC 处理期间，后来提交的测试需等桌面安全交接。

#### 跨对话恢复

跟踪新任务时在 `run` 或 `resume` 的 `-CleanupPaths` 或 `-ConfirmCleanup` 参数旁加 `-TrackDelivery`（原生 `--delivery tracked`）。只用于同账号的可见专用测试桌面。用例结束后若 `initialPending=true`，用 `& $entry -Action claim -JobId $id`（原生 `claim ID`）立即领取首次提问。普通状态查询不会领取，原始提问编号不能用于同意退出。未启用跟踪的旧任务保留原有行为，不补发历史首问。

新对话首次使用时后台调用一次 `& $entry -Action recover`。只读取同一安装、同一账号、原调度会话内的记录。无需任务 ID，不读取聊天记录，不需要常驻服务。

| `kind` | 可领取的条件 |
| --- | --- |
| `initial` | 首次提问未确认送达，距原任务生成选择不足两小时。允许直接领取，不延长队列保留时间。 |
| `busy` | 第一次选择因桌面忙碌跳过。原任务仍在等待补问。 |
| `preWindowsTimeout` | 仅跟踪任务。上次执行器已结束并释放锁，完整回执证明在请求 Windows 前接单或准备超时。`reminderKind` 和 `reminderTarget` 用于复核。 |

后两类共用一次补问机会，从首次选择计时两小时。只有 `reminderPending=true` 才按原 ID 后台等待。单独看到 `uacRequested=false` 不足以补问。出现 Windows 请求痕迹、状态未知、用户拒绝或已经手动放行，都不再请求。

- **原监听者优先**。按 ID 等待与自动恢复共用每个任务的 Windows 互斥量。等待进程结束或被中断时系统自动释放。原进程仍在时，其他恢复调用跳过该项。没有可接管项时立即返回。最初的两小时期限不会重置。
- **领取 60 秒**。仅处理 `reminderClaimed=true` 的 `items` 或按 ID 等待的 `reminderClaim`。按 `claimExpiresAt` 核对时间。领取不改变原任务结果。新会话可后台等到领取到期后自动接管，重新核对目标，换发新编号。过期客户端既不能确认送达，也不能提交选择。领取不占用测试桌面。
- **提问后立即确认**。只有异步提问工具已接受问题（如 `accepted=true`）时，才对实际问到的每项立即运行 `& $entry -Action delivered -JobId $item.id -OfferId $item.offerId`，原生命令为 `delivered ID --offer OFFER`。确认 `delivered=true` 和相同编号，之后才可按本次答复继续。无需等到本人回复才写回执，重传同一确认不会延长选择期限。普通查询、后台通知和本地领取均不算提问。没有异步提问接口时只查数量。
- **送达边界**。这里只记录宿主接受提问，无法证明本人已经阅读。宿主已接收而确认尚未写入时若发生崩溃，后续仍可能补问。确认成功后，无论是否答复都不会再发。确认失败时不要请求退出。已发出的旧版提醒不会再次领取。
- **一次汇总，逐项选择**。每项带原任务 `id`、项目、用例、RDP 会话、程序名、PID、创建时间、用途、原编号和新编号。按原 ID 查询并核对。用一次多项提问分别确认，每项都要本人重新明确选择。用该项的 `id` 和全新 `offerId` 提交选择。每个任务独立处理，一个任务的多个实例按上文整批核对。恢复本身不会派发退出任务或请求 UAC。
- 原生命令为 `recover --wait SECONDS`。Skill 默认最多等 7200 秒。恢复回执使用 JSON Unicode 转义保留非 ASCII 文本，按 JSON 解析后读取用途。用 `& $entry -Action recover -WaitSeconds 0` 只读检查 `pendingCount`，其中可包含其他对话正在等待或尚未复核进程的记录，不能据此提问。等待到期返回 3。不要阻塞本项目提交，不要在每个测试后重复扫描。

已发起的退出授权最长 60 秒，过期后不能再结束程序。助手正常返回时，`exitReview.helperExitCode` 和 `claimAgeMs` 记录返回码及该次授权已过去的毫秒数。若助手返回 5 且已达 60 秒，结果记为 `expired`。只有 `exited` 加上实例退出记录才能确认结束。已出现的 Windows 弹窗由系统控制。若仍显示，请本人点「否」收起。执行器核对本次助手的进程句柄和同一会话的桌面状态，最多再等 90 秒交接。`exitReview.handoff` 和 `handoffWaitMs` 记录结果。这个等待只适用于已经发起的退出请求。

### 本次退出授权

只适用于同一账号手动连接的独立测试 RDP 和已派发的 `interactive` 用例。执行器仍是普通权限。无需安装服务。每次选用前核对本机生成的 `RdpCleanup.exe` 来源，确保工具目录可信。同账号程序能修改的目录不构成安全隔离边界。无法信任安装环境时请手动退出应用。

1. 等测试程序启动后，在测试 RDP 里手动打开应用，亲自确认应用所需的 UAC。`status` 的 `activity.externalProcesses` 只跟踪测试期间在该会话新出现、有可核实创建时间的外部窗口进程。隐藏进程、很短的弹窗、已有实例和测试结束后才启动的程序可能无法记录。它不读取标题、命令行、截图和按键。
2. 本人仅在该 RDP 中双击安装目录里的 `RdpCleanup.exe`。有候选程序时亲自确认 Windows UAC。窗口自动读取当前登录中的交互任务和历史残留，不用粘贴 ID。核对项目、用例、完整路径和 PID，逐项勾选后点击授权。默认全不选。列表中的程序可能与用例无关。强制退出可能丢失未保存的内容。
3. 窗口仅保留已选进程的句柄。关闭窗口、过期（最多 10 分钟）、退出或发现会话失效就撤销。每个实例只有一次机会，不包括新实例或未勾选的子进程。拒绝系统目录、受保护和关键进程、服务、异账号、桌面外壳、终端、执行器和风扇控制等程序，无法确认身份也拒绝。不要为排查拒绝而放宽保护。
4. 原提交会话的普通权限调用方使用 `-Action status -JobId $id` 核对 `cleanup.apps`。只在需要清理已勾选程序时使用 `-Action stop -JobId $id`，最后再查询原 ID。授权期间，同一账号的其他本机程序也可能发出请求。`stop` 仅请求终止已勾选的实例，不能启动程序、代替 UAC、传入进程号、运行命令或取消测试。`cancel` 仍只作用于执行器管理的任务。

`result.json` 永久保留用例结束时的观测。`status`、`wait` 与 `stop` 复核外部实例，在提交收件箱的 `<id>.cleanup.json` 记录变化。`exitObservedAt` 是首次观察到退出或实例更换的时间，不能证明用户点击过关闭。`acknowledged` 表示授权窗口确认结束，未确认时核对残留。`stop` 返回 4 表示已知残留、状态未知或记录失败。手动核对的残留不占据任务队列。没有常驻监视器，任务结束后首次查询前的变化无法精确计时。

工作桌面上的普通权限查询可能被 Windows 拒绝。此时 `state=unknown` 只表示调度端无法独立查看进程。若测试 RDP 的授权窗口已核实、绑定并持有该实例的句柄，仍可显示 `approved=true`。请求只会交给匹配原任务、会话、进程号及创建时间的授权窗口，由它再次核验句柄并执行。授权窗口确认结束后，系统的跨会话查询可能稍晚才反映退出。此时按原 ID 重新查询，不重复发送 `stop`。

#### 手动核对

旧参数 `-PromptForCleanup` 和 `--cleanup prompt` 仅保留兼容性，发现外部应用时记录 `cleanupNotice=manualReview`，不会显示说明或发起 UAC。

窗口在打开或点击「刷新」时检查当前登录，按运行中、历史残留和任务开始时间排列。为防止选择变化，先取消勾选再刷新。没有存活实例的历史任务、其他会话或上次登录的记录、旧 PID 对应的新实例、归属不明确的重复记录都会排除。允许一次勾选多个任务的实例，退出请求仍按各自原始任务 ID 隔离。管理员程序自己的 UAC 仍由本人确认。

## 多项目排队

默认按入队先后执行。用户另行明确要求优先时，核实原 ID 和专用会话，使用 `& $entry -Action prioritize -JobId $id`。仅限原提交会话的排队中用例、探测或整个组。已派发任务、正在执行的组及交接保护不可超越，队列暂停时只调序，不恢复。查询 `position` 核对顺序，原入队 `sequence`、ID 和超时不变。同一 ID 重复请求无额外效果。另一项新请求优先时，原已优先项退居其后。旧版调度进程仍在等待时暂不调序。

### 静默估时

`run`、`probe`、`resume` 和 `status` 支持可选的 `-Impact blocking|background` 与 `-NeededBy`。例如用户明确要求在北京时间 2030 年 5 月 1 日 16 点前完成检查，且依赖结果才能交付时，可在原命令末尾加 `-Impact blocking -NeededBy '2030-05-01T16:00:00+08:00'`。不传对话内容。相关信息不写入队列，旧版执行器省略这两个参数。

v0.3.18 起，用户明确表示紧急或不急时，传 `-UserUrgency urgent` 或 `-UserUrgency normal`。对同一任务后续的 `status` 和 `wait`（开始或完成）重复传入最新指令，优先于推断。原因分别为 `userUrgent` 和 `userNormal`，不改变实际排位。

`estimate.urgency.level` 可为 `high`、`elevated`、`normal`、`low` 或 `unknown`。`reason` 说明判断依据。`slackSeconds`、`slowSlackSeconds` 分别表示按典型和偏慢耗时计算的剩余余量，可以为负或未知。已到期或典型估算会用尽时间时为高，偏慢情形有风险、预计可能排队超时或阻塞后续步骤时为较高。没有期限、依赖或排队超时风险等依据时保留未知。

执行器 v0.3.8 起，`queue` 各项以及 `run`、`probe`、`resume`、`status` 的进行中回执可含 `estimate`。`execution` 给出本任务的 `samples`、`scope`、`medianSeconds` 和 `p80Seconds`。`scope=suite` 表示相同快照不足，参考了同用例的其他构建。`elapsedSeconds` 只算执行时间。运行中只统计比本次已用时间更长的样本。

v0.3.9 起，`wait.typicalSeconds` 与 `wait.slowSeconds` 从查询时刻算到执行器启动，包含前序剩余时间、必要交接和本次启动。两者分别累加各阶段中位数与 P80。v0.3.8 仅估计前序执行耗时。查看 `startup`、`startupElapsedSeconds` 和 `handoff` 可区分执行器启动与相邻任务交接。启动超出可估范围时 `wait.reason=startupOverdue`。队首等待派发、人工处理、交接受阻或历史不足时，等待时间也可能为空。保留原请求并照常等待。

`confidence.level` 取 `high`、`medium`、`low` 或 `unknown`。这是对时间估算的定性判断，和紧急程度相互独立。用户主动询问时，低可信度数字须注明不确定性，空值只说明原因。估算不会唤醒会话或触发提醒。

### 提交与等待

同一台电脑、同一安装和同一提交账号共用一个先进先出队列。所有 AI 项目应使用同一个 `-InstallRoot`。不同账号和不同安装有独立的收件箱，仍由执行端互斥锁保护桌面，不保证跨收件箱的排队顺序。只有通过预检的任务才加入队列。授权失败和等待人工协作的记录不占位。

~~~powershell
& $entry -Action queue
$key = [guid]::NewGuid().ToString('N')
# Choose a new ID per test, and keep it if the client loses the reply.
$job = & $entry -Action run -Project $project -Suite $suite -RequestId $key -RequireAutoApproval -WaitSeconds 0 | ConvertFrom-Json
if ($job.state -in 'queued','running') {
    & $entry -Action wait -JobId $job.id
} else {
    $job
}
# Only on an explicit cancellation request
# & $entry -Action cancel -JobId $key
~~~

先按[自动审批](#自动审批)核对授权和探测结果。这里演示已授权的运行。探测也会排队，使用另一个 ID。原生命令行支持 `queue` 和 `--request-id`。ID 为 32 位小写十六进制非零 GUID。重复同一提交只查询已有任务，参数、套件或快照改变时不要复用 ID。不指定 ID 时自动生成，每次提交都算新请求。

- `queue` 返回 `count`、`items`。每项含任务 ID、项目、套件、顺序、位置及从入队起的秒数。位置 1 表示队首，可能仍在等待共享锁。计划任务已提交时为 `dispatched`，执行器报告启动后为 `running`。用 `status` 查询单个独立执行器任务。
- `-WaitSeconds` 限制调用方等待时间，返回 3 后仍可能自动运行。排队最长两小时，不占用套件的运行超时。提前取消会返回 125 且不启动测试。撤销、暂停、重新授权、快照变化或桌面所有权变化会阻止不匹配的任务运行。不要在排队期间替换测试文件。
- 遇到竞争时按需启动一个隐藏的普通权限 PowerShell 调度进程，所有待提交的独立任务交接后退出。提交终端退出不代表取消。若调度进程异常退出，查询或下次提交会将未派发的任务标为 `coordinatorStopped`。不会自动重放。已派发的任务继续按原 ID 追踪。
- `refresh` 和接入队列的旧调度器保持同步等待，调用方自行执行原有操作。它们不接受独立执行器的 `cancel`。同步提交者退出后，活动的旧计划任务仍占用位置。管理或升级前确认队列已空、任务已经停止并且受管桌面已释放。

### 把结果送回当前对话

使用 v0.2.7 Skill 和执行器。`wait` 是 Skill 入口的动作。沿用提交时的安装目录和账号。等待命令只跟踪一个已有 ID，临时监听该任务的收件箱或结果目录，收到文件事件后用执行器的 `status` 重新验证。监听前后都读取状态，任务已结束时直接返回。若一直没有文件事件，等待进程每 15 秒复核一次。它不会发起连接、授权、重新提交或取消任务。

执行器运行期间会独占任务文件。校验任务绑定后，观察者可用占用状态确认任务仍待完成，只有已验证的启动记录能证明测试已启动。文件锁无法证明成功。缺少结果且文件锁已释放时，恢复逻辑仍会核对计划任务实例。当前环境无法核对时，保留 ID，从有权查询的普通权限环境重新等待。不要重提测试。

- 默认等到终态或需要人工处理，返回一次 JSON 和相应退出码。需要单独确认启动时加 `-Until started`，以执行器的 `running` 回执为准。若先收到终态，直接处理该结果。只有 `running` 时才继续等待完成。
- `& $entry -Action wait -JobId $key -Until review` 现在等待用例结束。`initialPending=true` 时先领取。旧任务的 `reviewPending=true` 表示本轮有可供用户选择的实例，按[一次确认](#一次确认)处理。直接查询旧任务时不要重复提问。
- 只在本次显示请求遇到占用或满足上述 Windows 请求前超时条件，且 `reminderPending=true` 时，用 `-Until reminder` [等待一次空闲提醒](#队列空闲后补问一次)。下方后台示例中，在 `-Action wait` 后加上 `-Until reminder`。收到结果只在 `reminderClaimed=true` 时核对和补问。
- `wait` 默认最多等 86400 秒，`-WaitSeconds 0` 只查一次。等候到期返回 3 和 `waitExpired=true`，原任务继续。用原 ID 重新等待。测试本身也可能返回 3，要核对回执。人工待办立即返回 4，先处理人工步骤。
- 在有 `functions.exec`、`notify` 和后台命令会话的 Codex 环境里，替换下面的 ID，在一个后台调用内运行。示例使用默认安装位置的 PowerShell 7 和默认 Skill 路径。5.1 环境用系统目录下的 `powershell.exe`。自定义目录时沿用原入口与 `-InstallRoot`。只把任务 ID 带入命令，不拼接测试输出。 外层 PowerShell 用 `exit $LASTEXITCODE` 保留具体退出码。

~~~javascript
// @exec: {"yield_time_ms": 1}
const id = "REPLACE_WITH_JOB_ID"
if (!/^[0-9a-f]{32}$/.test(id)) throw Error("Invalid job ID")
const cmd = '& "$env:ProgramFiles\\PowerShell\\7\\pwsh.exe" -NoProfile -NonInteractive -File "$HOME\\.codex\\skills\\rdp-test-runner\\scripts\\Invoke-RdpTest.ps1" -Action wait -JobId ' + id + '\nexit $LASTEXITCODE'
let task = await tools.exec_command({cmd, yield_time_ms: 30000})
let output = task.output
while (task.session_id) {
  task = await tools.write_stdin({session_id: task.session_id, chars: "", yield_time_ms: 300000})
  output += task.output
}
let receipt
try { receipt = JSON.parse(output) } catch {}
const state = receipt?.id === id ? receipt.state : "unverified"
notify({id, state, exitCode: task.exit_code, waitExpired: receipt?.waitExpired === true, reminderClaimed: receipt?.reminderClaimed === true})
text(output)
~~~

后台恢复时，沿用示例的进程等待方式，删除两行 ID 准备和校验，将命令中的 `-Action wait -JobId ' + id + '` 换成 `-Action recover`。将最后三行改为以下内容，只在有新提醒时唤醒当前对话。

~~~javascript
if (task.exit_code === 0 && receipt?.reminderClaimed && receipt.items?.length) {
  notify({reminderClaimed: true, count: receipt.items.length})
}
text(output)
~~~

保留本轮调用。用 `functions.wait` 收取同一调用的完整结果，没有其他工作时可以直接挂起等待。核对命令退出码及 JSON 中的 ID、状态、审批和结果文件，`unverified` 需要排查命令错误。这里的空输入只收取同一进程的输出。旧入口和 `refresh` 可以用相同方式等待原提交命令返回，不能对这两类任务另发 `wait`。若宿主没有后台通知接口，直接等待同一条 PowerShell 命令返回。工具中断时保留 ID，恢复后再等同一个任务。关闭对话或结束本轮后不会自动发起新对话。不要为此添加定时任务、弹窗或跨对话消息。

### 通用对照授权

优先使用 `rdp_compare(runs, budgetSeconds, requestId)`。传入 2 至 7 个有序的 `{project, suite, snapshot}`，各自使用 `inspect` 核对过的 64 位小写快照摘要。项目和版本可以不同，也可重复。每一项均须已获[自动审批](#自动审批)，脚本只认其精确快照授权。无需额外授予整组权限。执行器先探测一次，所有项共用一个受管桌面、一个排位和 5 至 1800 秒预算。按组 ID 查看 `items`，保留每个子任务的回执。授权不符时停止，不改用其他入口。

### FrameRai 对照授权

仅当使用 FrameRai 旧入口的 `rdp_compare(prebuiltSnapshot, onDemandSnapshot, budgetSeconds, requestId)` 时，才需单独授权预建和按需快照及预算上限。此格式不能和 `runs` 混用。授权脚本位于对应版本的源码仓库，使用普通提交账号，不能通过 MCP 授权。下列变量分别为已核对的两个快照目录 ID。

~~~powershell
$approval = '.\projects\framerai\Set-ComparisonApproval.ps1'
& $approval -PrebuiltSnapshot $prebuiltId -OnDemandSnapshot $onDemandId -MaxBudgetSeconds 1200
# 撤销时使用原来的一对 ID
# & $approval -PrebuiltSnapshot $prebuiltId -OnDemandSnapshot $onDemandId -Revoke
~~~

同一安装的当前账号一次只保留一对授权。快照、旧入口部署或预算上限改变时，先撤销原授权，再由用户明确批准新范围。收到 `approvalRequired` 不自动改授权或改用同步入口。已提交的对照组用原组 ID 调用 `rdp_status`、`rdp_wait`，等待到期不会取消任务。

### 接入已有调度器

仅指定 `-SharedLockFile` 会保留双方互斥，并让本工具在共享锁被占用时等待。要让旧入口也按顺序等待，在旧调度脚本中从可信安装目录加载 `Common.ps1`、`Session.ps1`、`AutoDesktop.ps1` 和 `Queue.ps1`，先验证原计划任务及其工作目录。使用本机普通权限提交令牌。以下代码只展示排队范围。

~~~powershell
$config = Get-RdpConfiguration
$identity = Get-RdpExecutionIdentity
$id = [guid]::NewGuid().ToString('N')
$turn = Enter-RdpLocalTurn $config $identity $id 'legacy' $project $suite $existingTaskName
try {
    # Reselect and validate the dedicated desktop. Acquire the shared lock,
    # run the existing validated task and check its own result while holding it.
} finally {
    Exit-RdpLocalTurn $turn
}
~~~

先排队，再取得共享锁。不得持锁等队首。确认旧工作进程在提交者退出后仍有互斥保护。传入固定的本地任务名，仅用它查询运行状态。不要从排队文件读取命令或脚本来执行。旧入口仍负责其快照、权限、身份校验和结果。明确指定已有会话时必须核对用途。默认只允许工具维护的桌面。

## 自动审批

授权保存在这台电脑执行器的登记目录，随工具包复制的只有代码。使用前确认测试程序和依赖可信、静音、只在独立会话操作，核对参数、环境变量和产物。普通权限程序依然能访问当前账号的文件。所有授权都绑定同一个提交和执行账号、项目、套件与固定参数，只限受管桌面上的普通权限非交互测试。快照授权还绑定一次登记和完整快照。直接 EXE 须内嵌 `asInvoker` 清单且未申请 UIAccess。PowerShell 脚本需[单独审核](#脚本精确快照授权)，不允许项目级授权或临时参数覆盖。

部署者在 PowerShell 中用下面的命令管理授权。先检查 `$report`，从实际审查的版本填写 `$reviewed`，不要自动把当前快照当作已授权版本。将套件名和项目名替换为本机已登记的值。

~~~powershell
$project = 'my-app'
$suite = 'smoke'
$report = & $entry -Action inspect -Project $project -Suite $suite | ConvertFrom-Json
$report | Select-Object project,suite,snapshot,requirements,autoApproval
~~~

明确同意后，部署者选择授权范围。以下默认快照授权命令仅用于直接 EXE。只有安装目录的登记写入者能管理授权。授权不会改变 Windows 权限，也不代替 Codex 的命令审批。

~~~powershell
$reviewed = '<reviewed 64-character snapshot SHA-256>'
& "$runner\Set-AutoApproval.ps1" -Action Grant -Project $project -Suite $suite -Snapshot $reviewed
~~~

每次重新运行 `inspect`，确认 `autoApproval.approved=true`，记录 `autoApproval.grantId`，再检查可用的受管桌面并探测。提交时保留审批检查。

~~~powershell
$key = [guid]::NewGuid().ToString('N')
& $entry -Action run -Project $project -Suite $suite -RequestId $key -RequireAutoApproval -WaitSeconds 120
~~~

撤销时使用授予时的原始快照标识。即使内容相同，重新登记也会使快照授权失效。撤销会阻止后续启动，已在运行的进程需另行按任务 ID 取消。用户明确要求的单次普通运行保留原有入口，它不会创建或续期授权。

~~~powershell
& "$runner\Set-AutoApproval.ps1" -Action Revoke -Project $project -Suite $suite -Snapshot $reviewed
~~~

### 脚本精确快照授权

在为所有用户安装的 64 位 PowerShell 7.6+（7.x）中用普通权限操作。先核对登记副本和整份快照。未获授权的普通脚本仍报 `unverifiedPermissions`。不允许 `#requires -RunAsAdministrator`、需要人工交互或会自行提权的脚本。

~~~powershell
$policy = Join-Path $runner 'Set-AutoApproval.ps1'
$reviewed = '<已核对的 64 位小写快照 SHA-256>'
$scope = @{ Project=$project; Suite=$suite; Snapshot=$reviewed }
# 如需固定快照外依赖，列出 1 至 16 个本地文件的绝对路径
# $scope.ScriptDependency = @('C:\Tools\TestHost.exe')
$r = & $policy -Action ReviewScript @scope | ConvertFrom-Json
$r
~~~

`ReviewScript` 只输出候选记录，`approved=false`。核对 64 位小写 `reviewHash` 及其对应的登记副本、实际调用和依赖。桌面隔离不会限制脚本对用户文件的读写，摘要不能判定行为安全，也无法覆盖全部系统运行时和环境。无法完成审核时停止。

**外部专用 RDP 单次执行（v0.4）**。`rdp_preflight` 要求 `scriptReviewRequired=true` 时，先核对上面的审核结果。用户明确同意此次调用、会话和快照后，用同一份 `$scope` 通过本机入口登记。`$id` 是预先保存的全新任务 ID。仅授权在 5 分钟内提交一次，许可不包含清理、提权或其他桌面。

~~~powershell
& $entry -Action authorizeExternal @scope -SessionId $sessionId -RequestId $id -ScriptReview $r.reviewHash
~~~

用 `rdp_preview` 核对 `scriptReviewed=true`、`phase=authorized` 和 `canSubmit=true`，再用同一 ID 调用 `rdp_submit_external`。到此结束，跳过下面的自动审批设置。若脚本、登记副本、解释器或列出的依赖变化，需重新审核。

**受管 RDP 自动审批**。仅在用户单独明确批准自动执行后，部署者才可用原参数和依赖清单执行下面的命令。不得由 MCP 或测试流程自动授权、替换或续期。

~~~powershell
& $policy -Action Grant @scope -ScriptReview $r.reviewHash
~~~

重新 `inspect`，核对 `autoApproval.approved=true`、`autoApproval.scope=scriptSnapshot` 和授权 ID。完整快照、固定参数、工作目录、清单环境、解释器路径、版本、哈希及列出的外部文件都必须匹配。重新登记或内容变化后须重新审核。用原项目、套件和快照执行 `Pause`、`Resume` 或 `Revoke`，无需重复传审核摘要和依赖清单。

### 项目和测试用例授权

仅在信任本机整个开发流程及其未来代码时选用。项目授权允许一个固定测试 EXE 的内容更新。程序依然可以用当前账号读写文件。构建输出的路径和内容匹配只表示它和本机文件一致，不能证明是谁编译了它。其他同账号程序也可能修改本机文件。外部代码和需要固定版本的验收请用快照授权。

部署者先核对登记版本并单独执行授权。每个账号、项目、套件只有一个授权位置。切换范围前先撤销原授权。以下 `$root` 指真实项目目录，`-BuildEntry` 为审核过的构建定义文件，`-BuildOutput` 为本机实际生成的 EXE，两者使用相对路径。执行器不运行构建脚本。授予时 EXE 必须与已登记版本一致。

~~~powershell
$root = (Get-Item -LiteralPath '.').FullName
$policy = Join-Path $runner 'Set-AutoApproval.ps1'
& $policy -Action Grant -Scope Project -Project $project -Suite $suite -Snapshot $reviewed -ProjectRoot $root -BuildEntry 'CMakeLists.txt' -BuildOutput 'build\gui-test.exe'
~~~

后续按项目约定编译，在该项目目录下的独立子目录中准备完整快照。构建定义、测试清单、路径、参数、环境、依赖及其余文件内容须保持不变。每次都重新检查权限和完整快照哈希。只允许更新固定 EXE，禁止链接路径和临时参数。不要用同名项目或不同目录的输出替代已授权来源。

~~~powershell
$manifest = (Get-Item -LiteralPath '.\snapshot\desktop-tests.json').FullName
$prior = & $policy -Action Status -Project $project -Suite $suite | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $prior.scope -ne 'project' -or !$prior.grantId -or $prior.paused) { throw 'Review the project grant.' }
$refresh = & $entry -Action refresh -Manifest $manifest -Suite $suite | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $refresh.project -cne $project -or $refresh.suite -cne $suite) { throw 'Refresh failed. Review the build before proceeding.' }
$report = & $entry -Action inspect -Manifest $manifest -Suite $suite | ConvertFrom-Json
if ($LASTEXITCODE -ne 0 -or $report.project -cne $project -or $report.suite -cne $suite -or
    $report.snapshot -cne $refresh.snapshot -or !$report.autoApproval.approved -or
    $report.autoApproval.scope -ne 'project' -or $report.autoApproval.grantId -cne $prior.grantId) { throw 'Review authorization.' }
# After desktop checks and a successful probe
$key = [guid]::NewGuid().ToString('N')
& $entry -Action run -Manifest $manifest -Suite $suite -RequestId $key -RequireAutoApproval -WaitSeconds 120
~~~

刷新只适用于单账号登记。候选快照通过检查后才更新项目登记。它影响共享程序的套件和旧快照授权，不为其他套件授予权限。相同构建返回 `refreshed=false`，不重复登记。旧快照保留，按需由部署者核对后清理。

管理授权时，`Status` 的 `snapshot` 是授权时的原始标识，即使已刷新也不变。`granted` 表示本机有记录，`approved` 表示当前可用。暂停和恢复都会更换授权 ID，旧请求不能复活。只有部署者按用户指令管理授权。

~~~powershell
$status = & $policy -Action Status -Project $project -Suite $suite | ConvertFrom-Json
# Select one action. Keep the original snapshot ID.
& $policy -Action Pause -Project $project -Suite $suite -Snapshot $status.snapshot
# & $policy -Action Resume -Project $project -Suite $suite -Snapshot $status.snapshot
# & $policy -Action Revoke -Project $project -Suite $suite -Snapshot $status.snapshot
~~~

## 新项目

将测试程序、依赖和 `desktop-tests.json` 放入专用目录。登记会复制整个目录，避免放入源码树、密钥或私人素材。仅登记经过检查、可信且静音的程序。示例要求程序把 `report.json` 写入 `RDP_TEST_OUTPUT` 环境变量指定的输出目录，正常完成返回 0。

~~~json
{
  "version": 1,
  "project": "my-app",
  "suites": {
    "smoke": {
      "executable": "bin/gui-test.exe",
      "workingDirectory": ".",
      "arguments": ["--smoke"],
      "timeoutSeconds": 90,
      "desktopProbe": true,
      "artifacts": ["report.json"]
    }
  }
}
~~~

套件可指定布尔值 `requiresAdministrator` 和 `requiresInteraction`，默认均为 false。前者用于标记需要提升权限的入口或其子程序，后者要求人工可见的独立会话。直接启动的 EXE 还会检查嵌入式应用程序清单。显式 false 不能覆盖 `requireAdministrator`。脚本、外部清单、运行中启动的其他程序和兼容性设置无法完全预判，`highestAvailable` 的实际行为取决于账号。执行器始终使用最低权限，避免登记会自行请求提权或必须交互登录的无人值守用例。

在项目工作目录把 `$manifest` 设为该快照清单的绝对路径。需更新现有登记时先确认旧任务已结束，核对项目名和授权的提交账号，再显式加 `-Replace`。仅更新项目授权允许的 EXE 时，按[项目和测试用例授权](#项目和测试用例授权)执行 `refresh`。更换 DLL、参数等内容须由部署者重新审核，不能把 `-Replace` 当作刷新失败后的重试。

~~~powershell
& "$runner\Register-Project.ps1" -Manifest $manifest -Submitter $user
& $entry -Action projects -InstallRoot $runner
& $entry -Action inspect -InstallRoot $runner -Manifest $manifest -Suite smoke
~~~

以上步骤只登记和检查，不授予无人值守权限。需要重复运行时参阅[自动审批](#自动审批)。

登记是由部署者授权程序在测试账号下运行。会话隔离只分开桌面输入，相同账号仍共享文件权限。只运行可信测试。安装授权仅限本机，本机的会话号也不能复用于另一台电脑。
