# rdp-test-runner

[English](README.en.md) · [下载 Skill](https://github.com/least106/rdp-test-runner/releases/latest/download/rdp-test-runner.zip) · [SHA-256](https://github.com/least106/rdp-test-runner/releases/latest/download/rdp-test-runner.zip.sha256) · [MIT](LICENSE)

在 Windows 工作桌面发起 GUI 测试，让点击、拖动和窗口激活发生在**同一台电脑的另一个 RDP 会话**。可以用 Codex Skill，也可以直接用 PowerShell。每个任务都有独立的 ID、退出码、日志和产物目录。

> 用 $rdp-test-runner 在独立 RDP 会话跑当前项目的 smoke，给我任务 ID 和测试结果。

## 使用前

推荐使用 [PowerShell 7.6 或更高的 7.x 版本](https://learn.microsoft.com/zh-cn/powershell/scripting/install/install-powershell-on-windows)，Windows PowerShell 5.1 为可选兼容环境。请使用 64 位安装程序，为所有用户安装到 `%ProgramFiles%\PowerShell\7`。部署和运行使用 Windows 自带的 .NET Framework 编译器，无需安装 .NET SDK。

无控制台执行器优先选用上述目录中的 `pwsh.exe`。没有合适的版本时才查找系统的 `powershell.exe`。任务开始后不会换版本重试。脚本套件和绘制探针沿用执行进程的版本，队列调度沿用提交端版本。可在 `started.json` 和 `result.json` 中查看 `workerEdition` 与 `workerPowerShell`。旧版直接以 Windows PowerShell 启动的计划任务会保留原入口。

- **v0.2.21 默认只复用工具管理的测试桌面。** 在同一账号的本机控制台上发起测试。系统支持并已启用 [Windows 子会话](https://learn.microsoft.com/zh-cn/windows/win32/termserv/child-sessions) 并通过登录前检查时，可以从没有 RDP 连接的状态直接发起测试。
- 每台电脑只需配置一次最低权限的按需计划任务。无需常驻服务。使用外部 RDP 时需指定专用测试连接。系统无法自动登录时，可选择[一次性本地配置或手动连接](skills/rdp-test-runner/references/setup.md#windows-要求额外登录时)。
- 只登记可信的静音测试程序。桌面分离不会隔离同一账号的文件权限或音频设备。不同信任级别的项目应使用独立账号和安装目录。

## 1. 安装 Codex Skill

下载上方 ZIP 和校验文件，在下载目录打开 PowerShell，先用 `$PSVersionTable.PSVersion` 确认调用端版本。首次安装运行整个代码块。已有安装时，只运行前三行校验文件，然后跳到[升级到 v0.2.21](#升级到-v0221)。

~~~powershell
$zip = Join-Path $PWD 'rdp-test-runner.zip'
$expected = ((Get-Content -LiteralPath "$zip.sha256" -Raw).Trim() -split '\s+')[0]
if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ine $expected) { throw 'Checksum mismatch' }

$codex = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
$skills = Join-Path $codex 'skills'
$kit = Join-Path $skills 'rdp-test-runner'
if (Test-Path -LiteralPath $kit) { throw 'Check the existing installation before updating' }
Expand-Archive -LiteralPath $zip -DestinationPath $skills
$entry = Join-Path $kit 'scripts\Invoke-RdpTest.ps1'
& $entry -Action sessions
~~~

已有源码时，也可以在仓库根目录运行 `.\Install-Skill.ps1`，用其返回值作为 `$kit`。安装脚本会把通用执行器一并装入 Skill。不要单独复制源码里的 `skills/rdp-test-runner` 子目录。

`sessions` 在安装执行器前也能运行。没有候选时，安装执行器后可查询自动桌面条件。Skill 始终拒绝工作会话、控制台和会话 0。换电脑时重复本节和下一节，不复制旧电脑的安装状态。

### 升级到 v0.2.21

支持未定制的 v0.1.0 和 v0.2.0 至 v0.2.20。等任务结束、自动桌面释放，关闭退出授权窗口并备份本地配置。把校验过的 ZIP 解压到新的空目录，在新解压的 `rdp-test-runner` 目录打开 PowerShell，先用 `$PSVersionTable.PSVersion` 确认调用端版本。自定义安装请将 `$runner` 改为原执行器目录。

~~~powershell
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
& .\scripts\runner\Update-Runner.ps1 -InstallRoot $runner
if (!$?) { throw 'Runner upgrade failed' }
foreach ($name in 'RdpDesktop.exe','RdpCleanup.exe') {
    $version = [Reflection.AssemblyName]::GetAssemblyName((Join-Path $runner $name)).Version
    if ($version -ne [version]'0.2.21.0') { throw "Unexpected version of $name" }
}
~~~

两项版本检查都通过后，把旧 Skill 备份到技能目录之外，将新解压的 `rdp-test-runner` 放到原位置，再开启新对话。默认保留计划任务、项目、授权和历史结果，无需重新注册。执行器与 Skill 需一同更新才能使用前台交接。详见[升级执行器](skills/rdp-test-runner/references/setup.md#升级执行器)。

## 2. 每台电脑配置一次执行器

以下首次安装示例使用同一账号的两个会话。操作者需要有权在指定位置新建目录和注册任务。

~~~powershell
$entry = Join-Path $kit 'scripts\Invoke-RdpTest.ps1'
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
& "$kit\scripts\runner\Install-Runner.ps1" -InstallRoot $runner -TaskName RdpTestRunner-Local -TargetUser $user -Submitter $user
& $entry -Action desktop
& $entry -Action probe -WaitSeconds 30
& $entry -Action projects
~~~

探测返回 `state=passed` 且 `exitCode=0` 表示身份、会话、输入桌面和结果通道可用。新安装的项目列表为空。若有多个符合条件的会话，根据当前列表用 `-SessionId` 指定一个。

- 自选路径时，在可信 NTFS 父目录下选择全新目录。用 `-InstallRoot` 或环境变量 `RDP_TEST_RUNNER_HOME` 告诉 Skill 安装位置。目标账号必须能访问该目录。
- 多个新版执行器对同一测试会话互斥。若旧调度器使用独占文件锁，安装时加 `-SharedLockFile` 并传入其已有的本机 `.lock` 文件。发现占用先等待，执行期间只读独占。双方接入同一队列后按序交接，文件丢失则停下。
- 只想用 PowerShell 时，在源码根目录直接运行 `.\Install-Runner.ps1`，参数相同。可跳过 Skill 安装，使用下文的原生命令。

### 无控制台执行器

从 v0.2.8 起，新安装通过 `RdpDesktop.exe --worker` 启动执行器，避免为测试脚本打开额外的终端。测试应用自己的窗口照常显示。旧安装升级后保留原动作，执行器会先核验身份再脱离自己的控制台，启动瞬间仍可能闪窗。

要切换旧入口，请等所有任务结束、受管桌面释放，关闭退出授权窗口，备份计划任务定义和权限。由部署者在新版 Skill 目录运行下面的命令。仅在有 Windows PowerShell 5.1 的机器上，可用 `-WorkerHost Legacy` 回退。更新只接受符合原安装路径、账号及最低权限要求的任务。

~~~powershell
& .\scripts\runner\Update-Runner.ps1 -InstallRoot $runner -WorkerHost Windowless
~~~

运行一次 `probe` 核对回执。`workerConsole=none` 表示执行器没有控制台，`detached` 表示从既有控制台脱离。

### 桌面如何创建和释放

| 操作 | 行为 |
|---|---|
| `-Action desktop` | 只读。查看系统支持、是否可尝试创建和 `managed` 归属。 |
| `-Action probe` 或 `-Action run` | 复用 `managed=true` 的独立桌面。`canCreate=true` 且没有合格会话时，自动建立 1920 × 1080 子会话。 |
| 加 `-ExistingOnly` 或指定 `-SessionId` | 仅使用已有连接，找不到合格目标就停止。 |
| `-Action release` | 提前释放本工具创建的空闲桌面。外部登录保持原状。 |

新登录前检查两类风险。检查器会比对工作会话的进程名与当前账号可见的、在 Microsoft 目录以外的交互式登录任务，也会检查当前用户的 `Run\WallpaperEngine` 与已运行的壁纸引擎。仅当任务策略是 `IgnoreNew`、状态为运行中且任务计划程序仍持有实例时，才跳过此任务的重名警告。只有同名进程不能证明该任务仍在运行。其余发现重名时，`logonConflicts` 给出程序名，`canCreate=false` 阻止新登录。该检查可能误报，无法覆盖脚本间接启动、服务、组任务或检查后发生的变更。不要为绕过检查而关闭用户程序或改启动配置。

对 FanControl 和 Wallpaper Engine 同时启用本地登录筛选时，先读[可选的启动配置](skills/rdp-test-runner/references/setup.md#可选的启动配置)。设置工具单独执行，保留原始备份并提供一键恢复。手动 RDP 也会跳过这两项。

安装时用本机 .NET Framework 编译连接器，空闲释放后没有常驻进程。`desktop` 会报告 `viewerPid` 与 `shell`。Windows 可以忽略精简启动请求，`shell=system` 时仍可能运行普通桌面的启动项。即使 `shell=minimal`，登录任务仍可能触发。

连接进程运行在非输入 Win32 桌面。测试程序通过最低权限的计划任务运行在另一个 RDP 会话，每次启动前核对账号、协议、会话和输入桌面。自动桌面连续复用，任务结束后约 60 秒空闲即注销，连接进程随之退出。请勿在其中保留未保存文件。Windows 同时只允许一个活动子会话。外部客户端的指针同步由该客户端控制。

[配置与安全说明](skills/rdp-test-runner/references/setup.md#自动桌面的前提)包含可选的 Windows 普通凭据配置。同账号运行的软件也可能读取这条凭据。运行器不改系统策略，禁止在聊天或命令参数中提供密码。

## 3. 登记和运行项目

为每个项目准备一个独立快照目录，里面只放测试程序、运行库、必要素材和 `desktop-tests.json`。**登记会复制整个目录**，请勿在源码根目录或含密钥的目录中登记。参考[最小清单](skills/rdp-test-runner/references/setup.md#新项目)和[独立窗口示例](projects/desktop-sample/desktop-tests.json)。

已有测试快照时，把下面的路径换成自己的清单。示例假定有 `smoke` 套件。

~~~powershell
$manifest = (Get-Item -LiteralPath '.\snapshot\desktop-tests.json').FullName
& "$runner\Register-Project.ps1" -Manifest $manifest -Submitter $user
& $entry -Action projects
& $entry -Action run -Manifest $manifest -Suite smoke -WaitSeconds 120
~~~

以后按登记名调用即可。若要验证修改后的程序，先构建并准备全新快照，确认旧任务结束后重新登记并显式加 `-Replace`。用 `-Manifest` 提交会核对完整快照，能发现只有 EXE 或 DLL 变化的情况。按 `-Project` 提交使用已登记版本。

### 多个项目同时提交

默认按进入队列的顺序自动交接测试桌面。同一安装、同一提交账号共用一个队列。不同项目可以并行开发和打包。已接入的旧入口和 `refresh` 保持同步等待，探测和测试可以异步提交。没有常驻服务。

~~~powershell
& $entry -Action queue
$key = [guid]::NewGuid().ToString('N')
# For a reviewed, approved suite after a successful probe
$job = & $entry -Action run -Project $project -Suite $suite -RequireAutoApproval -RequestId $key -WaitSeconds 0 | ConvertFrom-Json
if ($job.state -in 'queued','running') {
    & $entry -Action wait -JobId $job.id
} else {
    $job
}
~~~

`queue` 显示项目、用例、位置和入队时长。用 `wait` 接收原 ID 的结果。重发同一请求时复用 `-RequestId`，另一次测试生成新 ID。排队时间上限两小时，独立于调用方等待和用例运行时间。排到队首时再次核对会话、快照和授权。失效或已取消的任务不会启动测试。详见[多项目排队及旧入口接入](skills/rdp-test-runner/references/setup.md#多项目排队)。

### 测试桌面交接保护

交互测试结束时，执行器检查本轮在专用 RDP 新观察到的外部窗口进程。覆盖显示器的非最小化窗口自动受保护。对退出全屏后仍可能占用资源的程序，可在 `requiresInteraction: true` 的套件里配置 `"highLoadApps": ["Render.exe"]`，或在本轮 `run -Mode interactive -SessionId $session`、`resume -SessionId $session` 加 `-HighLoadApps 'Render.exe|Viewer.exe'`。两份名单合并，每份最多 16 个不同的 EXE 文件名，不接受路径和通配符。名称仅用于暂停交接，不能用于授权退出。

- 用 `-Action queue` 查看 `paused`、`handoffBlocked` 和 `blockingApps`。出现 `blockedByApps` 时原结果已经可读。即使选择保留、无人回答、UAC 被拒绝或已过期，后续测试仍排队。按原会话、PID 和创建时间确认所有阻塞实例已退出或被替换，才自动交接。核对失败保持等待。
- `-Action pause` 暂停本安装下同一提交账号的后续派发，运行中的测试继续。已接入的旧入口也等待，暂停期间不会创建新桌面。`-Action resumeQueue` 只撤销手动暂停。暂停跨对话保留，排队任务仍有原来的两小时上限。恢复无需重新提交。
- `-Action resources` 按需查询阻塞实例的工作集、最忙 GPU 引擎百分比和独立显存字节。无计数器或身份无法核实时指标可能为空。不会根据读数自动关闭、挂起、最小化或切换窗口，暂停队列也不会释放现有显存。
- 在原测试桌面正常退出应用，或按已核实的本轮清单亲自确认一次 Windows UAC。经用户明确同意保留程序并接受干扰时，才可从原提交会话执行 `-Action allowHandoff -JobId $originalId`。仅放行这一项并记入回执，不清除手动暂停，不终止进程。普通小窗口仍按原交接等待规则处理。

### 在当前对话接收通知

v0.2.7 起，Skill 可以在后台等待任务。支持后台通知的 Codex 环境会把结果交回当前仍在执行的调用，期间可以继续做其他工作。结束本轮后不会自动重启对话。没有通知接口时，PowerShell 的等待命令直接返回 JSON 和退出码。详见[接收通知](skills/rdp-test-runner/references/setup.md#把结果送回当前对话)。

用 `& $entry -Action wait -JobId $id -Until review` 等用例结束。仅当本轮终态含 `reviewPending=true` 时，Codex 才提问一次。选择显示时，用原任务 ID 和 `exitReview.offerId` 发起独立的 `review` 任务。聊天回复不能授予管理员权限。

- `-Action wait -JobId $id` 等待最终结果或人工处理请求。已完成的任务立即返回。中断后用原 ID 继续等。
- 需要确认启动时加 `-Until started`。收到 `running` 后再等终态。快速结束的任务可能直接返回终态。
- 等待命令只监听本次任务的文件变化，没有事件时每 15 秒复核状态。未能确认结果时保留原 ID，不重新提交。

### 快照授权和项目授权

默认保留原来的快照授权。对可信的本地项目，可以另选项目和测试用例授权，让日常重编译后继续自动测试。操作者须先审核程序、构建入口和依赖，按[授权与撤销说明](skills/rdp-test-runner/references/setup.md#自动审批)单独授权。登记项目不会自动授权。

| 范围 | 选项 | 重新编译后 |
| --- | --- | --- |
| 快照 | 默认 `-Scope Snapshot` | 只认原登记及完整快照。重新登记后需要重新授权。 |
| 项目和用例 | `-Scope Project` | 绑定项目根目录、构建定义文件及其哈希、构建输出路径和具名套件。允许通过核验的 EXE 更新。 |

两种范围都限于同账号、受管桌面和固定参数，只接受内嵌 `asInvoker` 且没有 UIAccess 的直接 EXE。脚本、交互测试、管理员权限和参数覆盖均不支持自动审批。授权不会改变 UAC 或 Codex 命令审批。普通权限代码依然可以访问账号文件，项目授权意味着信任将来的代码。工具验证路径和字节一致性，无法证明编译过程或程序行为安全。

- 新构建须在可信项目目录内打包，先用 `-Action refresh -Manifest $manifest -Suite $suite` 核对候选快照。可执行文件必须与固定构建输出一致，清单、依赖和其他文件保持不变。失败时保留原登记，禁止降级或无条件替换。相同内容跳过重复登记。刷新会更新整个项目当前使用的快照，其他套件不会因此获得授权。
- 刷新后用 `inspect` 核对项目、套件、快照、授权 ID 和 `autoApproval.approved=true`，再检查受管桌面、探测和运行。使用 `& $entry -Action run -Manifest $manifest -Suite $suite -RequireAutoApproval -WaitSeconds 120`。原生命令支持 `refresh --project MANIFEST --suite NAME` 和 `run --project MANIFEST --suite NAME --approval auto`。
- 核对终态回执 `autoApproved=true`、`approvalScope` 和 `approvalId`。使用 `Set-AutoApproval.ps1` 的 `Status`、`Pause`、`Resume`、`Revoke` 管理授权。暂停和恢复会轮换 ID，运行中的任务单独取消。只选择 `-Mode auto` 不会检查持续授权。普通单次运行需要当次指令。

`-Mode interactive` 与 `-ExistingOnly` 互斥。用户已指定可见专用连接时，用 `-Mode interactive -SessionId $session`。未准备好时只传 `-Mode interactive` 生成待办。

### 权限与人工协作

先运行 `& $entry -Action inspect -Project $project -Suite $suite`。它校验已登记的快照并读取 EXE 内嵌清单，不连接桌面。套件可用布尔字段 `requiresAdministrator` 和 `requiresInteraction` 声明额外要求。脚本、运行过程中启动的程序和 Windows 兼容性设置无法完全预判。

| 预检建议 | 调度方式 |
| --- | --- |
| `auto` | 默认只创建或复用本工具维护的桌面。先确认允许创建或复用，再探测、运行。 |
| `interactive` | 需要用户在可见的专用 RDP 中配合。没有明确的会话号时，`run` 会返回待办 ID。 |
| `unsupported` | 入口要求管理员权限。`run` 返回 `environmentFailed/elevationRequired`，不调度、不提示提权。把管理员准备步骤和普通权限验证分开。 |

需要人工准备时可主动选用 `assisted`。待办不启动任务或连接，不占用桌面。用户确认准备好后，从原提交会话检查并指定可见、专用的外部 RDP。恢复只接受原快照和参数，同一 ID 只能调度一次。

~~~powershell
$pending = & $entry -Action run -Project $project -Suite $suite -Mode assisted | ConvertFrom-Json
# Set $session to the dedicated session confirmed by the operator
if ($pending.state -eq 'waitingForUser') {
    $probe = & $entry -Action probe -SessionId $session -WaitSeconds 30 | ConvertFrom-Json
    if ($probe.state -eq 'passed' -and $probe.session -eq $session -and !$probe.managed) {
        & $entry -Action resume -JobId $pending.id -SessionId $session -WaitSeconds 120
    }
}
~~~

`waitingForUser` 的命令退出码为 4，任务退出码为空。可用 `status` 查询或 `cancel` 取消。`dispatched=false` 表示没有执行端目录。运行中检查 `stage` 和 `reason`，进程创建失败的 `nativeErrorCode` 与程序自己的 `processExitCode` 分开记录。Windows 错误 740 表示启动需要提升，5 表示访问被拒绝，1223 表示操作取消。输入桌面不可用时仅报告 `inputDesktopUnavailable`，不能据此断言出现 UAC。

### 从源码试跑独立窗口示例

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

## 4. 查询、取消和排查

Skill 提交默认立即返回任务 ID。保存这个 ID，在同一提交账号下查询。仅在确实要停止任务时执行取消。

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

### 在主桌面分别确认启动和退出

v0.2.21 可为**可见、同账号的专用 RDP** 一次启动一到两个用户指定的可信桌面程序。先运行普通权限观察用例。用 `prepareLaunch` 核对清单，明确选择后才由 `launch` 提请本人在主桌面确认 `RdpLaunch.exe`。程序只在指定 RDP 启动。结束时按实际观察到的实例重新询问，选 `showConsoleUac` 才在主桌面确认 `RdpCleanup.exe`。两次独立决定，不保存启动授权。

无管理员常驻服务。启动助手通过 Windows 任务计划程序短暂进入本轮 RDP，删除无触发器的临时任务后才能启动程序。只用可信程序及其安装目录，不接受命令行参数。应用自身的额外提示、系统策略、启动失败或退出归属不明，均可能使两次确认无法完成。详见[主桌面启动](skills/rdp-test-runner/references/setup.md#主桌面启动)。

需要全屏程序主动取得前台时，把它放在核准列表的最后一项，并在预览和启动时都加 `-ForegroundLast`。启动器只在指定的 RDP 内短暂显示状态窗口，无需点击。`launch.foreground` 返回 `activated` 或 `alreadyForeground` 表示已连续核对前台。`foregroundUnconfirmed` 表示程序可能已启动，先按原 ID 查看状态，不要重发启动。全屏状态仍由测试用例独立验证。详见[前台选项](skills/rdp-test-runner/references/setup.md#仅让最后一个程序在测试桌面取得前台)。

### 手动启动的程序和退出授权

在同账号的可见专用 RDP 中，`requiresInteraction=true` 的套件可以使用[一次确认](skills/rdp-test-runner/references/setup.md#一次确认)。只选择可信、专供测试的窗口程序。测试入口仍以普通权限运行。启动程序所需的 UAC 由本人另行确认。

**本轮退出清单**　如果套件没有登记退出目标，提交或恢复测试时可以指定本轮的程序，无需改动项目登记。下面的 `$session` 是已确认的测试会话，`$paths` 是从可信配置核对过的 EXE 绝对路径数组。请按实际用途填写说明。

~~~powershell
$key = [guid]::NewGuid().ToString('N')
& $entry -Action run -Mode interactive -SessionId $session -Project $project -Suite $suite -RequestId $key -CleanupPaths ($paths -join '|') -CleanupDescription '本轮测试使用的两个空白验证窗口'
~~~

清单可包含本机固定磁盘上 1 至 16 个文件名互不相同的 EXE。执行器在提交时记录完整路径和 SHA-256，不会据此启动程序或授予退出权限。只核对本次运行期间新出现、仍可见的实例。不能在测试结束后追加目标或 PID。清单有缺项、同名冲突或身份不明时请手动核对。

**已登记的退出目标**　仍可在登记时给 `Register-Project.ps1` 添加 `-CleanupSuite observe -CleanupApp TestWindow.exe`，程序须在原清单所在目录。运行时使用 `-ConfirmCleanup TestWindow.exe -CleanupDescription '本次验证设置窗口的专用样例'`。两种方式不能混用。

**测试结果与退出分开记录**　用例通过、正常返回正的失败码或缺少声明的产物时，都可能提供退出选择。`testFailed` 仍返回非零，调用方也要解析 JSON。仅当本轮结果为 `reviewPending=true` 时提问。取消、超时、中断或环境异常不触发此流程。退出流程保留原测试结果。

**交接等待**　未暂停且没有受保护残留时，有有效退出选择的任务，执行器默认保留原队列位置 60 秒。选择保留立即放行，选择退出则在原位置处理。无人回答就自动交接。用 `queue` 查看 `awaitingExitChoice` 和 `handoffUntil`。提交或恢复上述交互测试时可用 [`-CleanupGraceSeconds`](skills/rdp-test-runner/references/setup.md#交接等待) 调整，范围为 0 至 300 秒，0 表示立即交接。普通测试和空闲补问不占位。

**只在这一次切到工作桌面确认**　默认的 `-Choice showUac` 仍在可见测试 RDP 内请求 Windows 确认。若本人对本轮列出的实例明确选择“这次在主桌面显示退出 UAC”，用 `-Choice showConsoleUac` 替代它，多实例仍须给出同一个 `-BatchId`。此操作会打断主桌面输入。只允许从原本机控制台、同一登录和同一账号发起，RDP 必须仍可用。核对 Windows 显示的是 `RdpCleanup.exe` 后由本人决定。成功后只结束已核实的测试实例，可能丢失未保存内容。工作桌面程序始终排除。拒绝、超时、核验失败或无人回答时不会换桌面重试，也不记住上次选择。结果中 `exitReview.consentDesktop` 记录请求位置，`uacRequested` 记录是否尝试调用 Windows。

Codex 在提问中说明用途、文件名、PID 和退出风险。RDP 内没有说明窗口或倒计时。不回答或选择保留均不会请求 UAC。只有本人在 5 分钟内明确选择现在显示，Skill 才提交一次显示请求。如果首次显示请求遇到其他项目占用，Skill 在原对话中用 `-Action wait -JobId $id -Until reminder` 等待。最多等 2 小时，不占队列。连续空闲 3 秒且目标仍匹配时，Codex 补问一次。新选择 5 分钟内有效，必须重新明确选择。再次忙碌就结束流程。Windows 仍由本人确认，接受 `RdpCleanup.exe` 的 UAC 会强制结束已确认的实例，可能丢失未保存内容。

**没有看到 UAC 时**　按原任务 ID 查询 `exitReview`。`requested` 只表示已提交退出任务。助手尝试调用 Windows 时记录 `uacRequested=true`，无法证明用户看到了弹窗。执行器须在选择后 15 秒内接收任务。文件校验可继续进行，但选择后满 60 秒就不再发起 UAC。若超时发生在准备阶段，程序会保留，结果为 `expired`，原因为 `preparationTimeout`。正在进行的读取可能晚于期限完成。查看[分段耗时与失败原因](skills/rdp-test-runner/references/setup.md#未看到退出-uac)，不要重发。

**跨对话恢复**　每次对话首次使用 Skill 时，Codex 在后台运行一次 [`-Action recover`](skills/rdp-test-runner/references/setup.md#跨对话恢复)。当前监听者优先。队列空闲后，客户端先领取提醒，提问工具接受问题后立即用 `-Action delivered` 确认送达。若领取后对话中断，其他对话可在 60 秒领取期满后自动接管。送达不会触发退出，用户仍需作出新的选择。确认送达后不会重发。若提问成功后、回执写入前中断，仍可能重复补问。

**同一任务的批量退出**　同一交互任务留下 2 至 16 个可核实实例时，可以一次处理同一程序的多个实例，也可以处理本轮清单中的不同程序。Codex 会列出每个文件名和 PID。明确同意整批退出后，在所选桌面亲自确认一次 UAC。助手核对整批并固定每个进程句柄，禁止跨任务合并和追加同名进程。临时授权仍限 60 秒，保留系统关键进程保护。中途失败时核对逐实例结果。归属不清、超过上限或只想结束部分时使用手动勾选。

`activity.json` 保存主进程身份、起止时间、退出码和执行器发出的终止请求。控制退出码不能确定是谁关了窗口。对专用可见 RDP 里的 `interactive` 用例，执行器还会记录用例启动后新出现的外部窗口进程。时间关联不能证明归属，已有进程、短暂窗口和无窗口程序可能不在记录内。

没有触发交接保护的小窗口不阻塞队列。若已发起 UAC，拒绝或过期后会等本次退出助手退出且桌面可用，最多额外 90 秒。请对仍显示的过期 UAC 点「否」。交接情况见 `exitReview.handoff` 和 `handoffWaitMs`。用 `-Action status -JobId $id` 查看 `cleanup.apps`、剩余数量和未知状态。`result.json` 保留原用例结论。后续退出在查询时另行记录。

**手动勾选**　未提前指定退出目标、无法确认归属或只想结束部分实例时，才需要这一步。仅在同账号的可见测试 RDP 内，确认本机安装目录和程序可信后，双击 `RdpCleanup.exe`。检测到候选程序时由本人确认 UAC。授权窗口按本次登录自动列出「运行中」和「历史残留」的程序，无需粘贴任务 ID。任务交接后可点「刷新」。请核对项目、用例、PID 和完整路径，再逐项勾选并授权。默认全不选。强制结束可能丢失未保存的数据。

旧参数 `-PromptForCleanup` 和 `--cleanup prompt` 只记录需要手动核对的状态，测试桌面不再显示提示。

仅在上述授权有效时，从原提交会话用 `& $entry -Action stop -JobId $id` 请求结束所选实例。已选实例一旦退出或更换，授权不转移。每个实例最多一次，最长十分钟，关闭授权窗口可撤销。其他同账号程序也可能请求使用有效授权。详见[适用范围与保护规则](skills/rdp-test-runner/references/setup.md#本次退出授权)。

`stop` 与 `cancel` 各自独立。前者只清理明确授权的外部实例，返回 4 表示还有残留、观测出错或请求未确认。后者取消执行器管理的任务。两者都不能启动管理员程序。

### 原生命令行

~~~powershell
$cli = Join-Path $runner 'rdp-test.ps1'
& $cli sessions
& $cli projects
& $cli probe
& $cli run --project desktop-sample --suite smoke --wait 60
~~~

CLI 可用 `inspect --project NAME --suite NAME`、`run --mode auto|interactive|assisted` 和 `resume ID --session N`。`--mode auto` 只选受管桌面，不与 `--desktop` 混用。CLI 默认 `--desktop managed`，也支持 `desktop`、`release` 与 `probe --desktop existing`。显式 `--desktop auto` 沿用优先选择已有连接的旧行为，只可用于专用测试环境。从 v0.2.0 起，即使旧清单有 `allowCurrent`，调度器和工作进程也拒绝来源会话。

## 维护

- 测试程序可读取 `RDP_TEST_JOB_ID`、`RDP_TEST_SESSION_ID`、`RDP_TEST_OUTPUT`。清单的 `desktopProbe` 可在测试前检查绘制、截图与命中。用 `artifacts` 声明必须存在的输出文件。
- 在源码根目录运行 `.\Install-Skill.ps1 -PackagePath .\rdp-test-runner.zip` 构建便携包。打包只收录指定的运行脚本、说明和许可证。
- 升级前等全部任务结束，备份结果和自定义配置。新 Skill 不会自动升级已安装的执行器。卸载执行器时由部署者运行 `& "$runner\Remove-RunnerTask.ps1"`，会核对注册动作和活跃实例，保留快照与结果。另行移除技能目录。如果配置过专用凭据，请在 Windows 凭据管理器中自行移除。

### 本地回归

下列检查在普通权限 PowerShell 7.6 和兼容的 Windows PowerShell 5.1 中均可运行。每个脚本用独立进程运行。退出授权检查只使用临时创建的静默样例，不提升权限。逐个运行，失败时查看具体报错。

~~~powershell
.\tests\Test-JobProcess.ps1
.\tests\Test-Queue.ps1
.\tests\Test-Worker.ps1
.\tests\Test-Launch.ps1
.\tests\Test-ExitReview.ps1  # 可加 -SlowPreparation 模拟慢速校验，不请求 UAC
.\tests\Test-AutoDesktop.ps1
.\tests\Test-Upgrade.ps1
.\tests\Test-ConsoleStartup.ps1
.\tests\Test-Assistance.ps1
.\tests\Test-AutoApproval.ps1
.\tests\Test-Registration.ps1
.\tests\Test-StatusRecovery.ps1
.\tests\Test-Skill.ps1
~~~

`Test-DesktopHost.ps1` 在非输入桌面加载系统连接控件，不发起登录。`Test-InputIsolation.ps1` 需要已经登记窗口示例的独立 RDP。它统计工作桌面前台窗口及输入变化次数，不记录坐标、按键内容或窗口标题。采样本身无法确认每次输入的来源。`Test-Recovery.ps1` 和 `Test-DesktopLoss.ps1` 需要另外登记 [恢复测试清单](tests/recovery/desktop-tests.json) 并预留专用测试会话。
