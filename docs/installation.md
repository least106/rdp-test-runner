# 安装和升级 Background UI Runner

[首页](../README.md) · [English](installation.en.md) · [下载 ZIP 和 SHA-256](https://github.com/least106/windows-background-ui-runner/releases/latest)

## v0.4 预览

上方链接指向稳定版。预览请先等待旧沙盒实验结束，再在已核对的 `codex/v0.4-preview` 检出目录用 64 位 PowerShell 7.6+ 构建独立包。

~~~powershell
$kit = .\Install-Skill.ps1 -SkillsDirectory (Join-Path $env:TEMP ([guid]::NewGuid().ToString('N')))
Set-Location -LiteralPath $kit
~~~

已有执行器时从此目录执行[升级](#升级)，成功后用同一包更新 Skill。新机按下文初始化。重新连接 MCP 后应可发现 `rdp_plan`。预览服务标识为 `0.4.0-preview.8`，复用 `0.3.22.0` 的宿主程序集。原 RDP 用法无需开启沙盒。要运行断网沙盒，请先核对[所需组件和快照授权](../skills/rdp-test-runner/references/setup.md#断网沙盒)。

可从 `v0.3.22` 或旧预览版直接排队升级，无需逐版安装。升级会等待已占用的沙盒释放，保留手动 RDP 连接。`preview.6` 的监视器绑定问题已修复。升级不重放旧任务，先查原 ID 再决定是否重新提交。

## 运行环境

推荐使用 [PowerShell 7.6 或更高的 7.x 版本](https://learn.microsoft.com/zh-cn/powershell/scripting/install/install-powershell-on-windows)，Windows PowerShell 5.1 为可选兼容环境。请使用 64 位安装程序，为所有用户安装到 `%ProgramFiles%\PowerShell\7`。部署和运行使用 Windows 自带的 .NET Framework 编译器，无需安装 .NET SDK。

无控制台执行器优先选用上述目录中的 `pwsh.exe`。没有合适的版本时才查找系统的 `powershell.exe`。任务开始后不会换版本重试。脚本套件和绘制探针沿用执行进程的版本，队列调度沿用提交端版本。可在 `started.json` 和 `result.json` 中查看 `workerEdition` 与 `workerPowerShell`。旧版直接以 Windows PowerShell 启动的计划任务会保留原入口。

系统支持且已启用 Windows 子会话时，可以从本机控制台自动连接。也可手动连接同一台电脑的专用 RDP。每台电脑单独安装，只迁移便携包和可信测试源文件。

## 安装 Skill

v0.3.10 起，安装包也提供[可选的 Codex MCP 接口](mcp.md)。先安装或升级，再按需配置。仅使用命令行或原有 Skill 无需增加 MCP 配置。

v0.3.7 的[跨对话退出提醒](security.md#对话中断后继续处理)需要同时升级执行器和 Skill。已有项目清单无需修改。新交互任务加 `-TrackDelivery` 即可启用，旧任务不会补发首次提问。

下载 `rdp-test-runner.zip` 和 `rdp-test-runner.zip.sha256`。安装目录名仍为 `rdp-test-runner`，已有的 `$rdp-test-runner` 调用无需修改。

在下载目录打开 PowerShell。已有安装时只执行前三行校验，然后跳到[升级](#升级)。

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

## 安装普通权限执行器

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
- 只想用 PowerShell 时，在源码根目录直接运行 `.\Install-Runner.ps1`，参数相同。可跳过 Skill 安装，使用[原生命令行](usage.md#原生命令行)。

安装成功后可在 Codex 新对话中使用，也可直接[接入项目](usage.md#登记项目)。

## 连接方式

| 操作 | 行为 |
|---|---|
| `-Action desktop` | 只读。查看系统支持、是否可尝试创建和 `managed` 归属。 |
| `-Action probe` 或 `-Action run` | 复用 `managed=true` 的独立桌面。`canCreate=true` 且没有合格会话时，自动建立 1920 × 1080 子会话。 |
| 加 `-ExistingOnly` 或指定 `-SessionId` | 仅使用已有连接，找不到合格目标就停止。 |
| `-Action release` | 提前释放本工具创建的空闲桌面。外部登录保持原状。 |

外部连接请明确指定已确认的专用会话号。自动登录可能触发已有登录项。遇到冲突先查看[登录检查与启动配置](../skills/rdp-test-runner/references/setup.md#自动桌面的前提)。不要在聊天、命令行或日志中提供密码。

## 空闲释放

默认空闲 60 秒后自动注销。可按安装目录设置 15 至 3600 的整数秒数。连续测试可保留默认值，想尽快回收内存可设为 15 秒。设置只在下次自动创建时读取，已连接的桌面和手动 RDP 保持原状。

~~~powershell
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
& "$runner\Set-DesktopIdle.ps1"             # 查询
& "$runner\Set-DesktopIdle.ps1" -Seconds 15 # 改为 15 秒，传 60 恢复默认
~~~

`-Action desktop` 的 `configuredIdleSeconds` 表示下次新建值，`idleSeconds` 表示当前受管桌面的值。配置文件 `desktop-idle.json` 无效会阻止新建，可重新设置修复。等待期间有任务会继续保留桌面，Windows 注销另需时间。不要在自动桌面保存未完成的工作。

仅对自动连接请求精简外壳。`shell=minimal` 表示专用外壳已响应。若 Windows 启动了资源管理器，`shell=system` 会保留它和原有策略。`diagnostics.shellEvidence` 区分已确认的外壳与等待超时。连接器尝试关闭持久位图缓存并共享本地帧缓冲，`diagnostics` 反映客户端设置，实际内存占用以测量为准。

Windows 接受注销后，`desktop.release.state` 先为 `pending`。18 秒内未完成时，连接器退出，后续 `-Action desktop` 只读复核。等到 `released` 并确认 `canCreate` 后再新建。`replaced` 表示原会话号已换成其他登录，`unknown` 表示证据不足，`error` 表示请求失败。不要重发注销或接管其他连接。

Windows 分配的会话号可能递增或被重复使用。查看 `-Action desktop` 的 `lifecycle` 判断当前状态。最近一次自动桌面已注销时，`cleanup.verified=true` 表示复核时旧会话已消失、连接器已退出、旧会话进程数为零。资料不足时显示未知。手动连接显示 `external`，此时 `cleanup` 如有值仍对应之前的自动桌面。

## 自启动管理器

在工作桌面用普通权限打开安装目录的 `StartupManager.exe`。新装默认不选任何程序。勾选想在自动测试桌面跳过的程序，核对路径后点“保存并应用”，确认变更清单。取消勾选可以恢复。选中行后也可单独恢复，搜索和筛选不会丢掉尚未保存的勾选。

默认隐藏有明确禁用标记的入口，可勾选“显示已禁用”。无法判断的条目和需要恢复的规则仍然可见。按 F5 刷新前先保存希望保留的选择。

- 只有执行器自动创建的桌面会采样。连接器在就绪后约 45 秒内采集，保留最近一次登录的摘要。标题显示状态与采样时间。注销后仍可回看。工作桌面和手动连接不采样。
- “持续运行”指末次采样时已连续观察到至少 10 秒。“短暂运行”表示末次未再看到，首次至末次观察间隔不足 5 秒。仅在确认本次跳过回执后显示“已跳过”。未观察到的程序可能在采样间隔内运行过，也可能延迟启动。
- 工作集按程序路径合计，含共享页。仍在运行时取末次样本，已消失时标出采样峰值。路径无法核实时“同名进程”仅供参考。采样不能证明入口触发了进程，工作集也不能直接换算为可节省内存。
- Process Lasso 的管理界面与会话代理分开显示，计划任务仍只读。雷蛇外设组件同时受硬件和参数检查保护。不通过修改提权任务或关闭进程来过滤它们。
- `state\desktops\startup.json` 仅在本机保存会话和时间、映像路径或文件名摘要、工作集等统计，不保存原始路径、窗口标题或命令行。该文件不参与授权，可在自动桌面空闲注销后删除。

- 仅支持当前用户已启用的标准 `Run` 字符串和个人启动文件夹内的普通 `.lnk`。目标须为本地普通 GUI 应用，有可离线验证的签名、匹配的文件信息和普通权限清单。只接受无参数或简单开关。脚本、提权程序、系统、安全、驱动、输入法和硬件控制相关程序会受保护。无法确定的条目只读。程序用途无法完全靠文件信息判断，请核对发布者和路径。
- 修改前分别备份原命令或快捷方式原始字节。选中项由同一个 `StartupFilter.exe` 在登录时按需处理。仅在账号、会话、登录时间、运行中的连接器及程序文件都匹配时才跳过。工作桌面、手动 RDP 或无法确认会话归属时按原方式启动。已经运行的程序保持原状。不会为追赶启动顺序而结束进程。
- 程序更新可能改变文件或重写登录项。请刷新核对，必要时恢复后再选。管理器不会覆盖打开窗口后发生的外部变更。计划任务和计算机级入口只读。旧的 FanControl 和 Wallpaper Engine 策略独立于这里的选择。
- **移动或删除安装目录前**，在管理器中点“全部恢复”或双击 `Restore-Startup.cmd`，核对清单并确认。保留 `startup` 下的本机记录和备份至恢复成功。缺失启动器或两份副本都损坏时，登录项可能无法启动。备份包含本机路径、账号标识和参数，不要上传。

升级不会自动转换旧 PicPick 选择。旧规则仍有效。可用管理器恢复旧项再重新勾选，或仅对已启用的标准旧规则执行下方迁移。此命令不能添加新选择。原有 `Restore-PicPickStartup.cmd` 仍可用于单项恢复。

~~~powershell
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
$p = Start-Process "$runner\StartupManager.exe" -ArgumentList '--migrate-picpick' -WindowStyle Hidden -PassThru -Wait
if ($p.ExitCode) { throw 'Check the original PicPick rule and backup.' }
~~~

按需用 `& "$runner\Get-StartupDiagnostics.ps1" -Name picpick,explorer -Json` 只读排查。来源按文件名匹配，`partialSources` 表示不完整的来源。只有 `scope=managed` 含进程数和工作集（含共享页）。`skipRecorded=true` 表示本次登录至少跳过一项同名启动请求，之后仍可手动运行。

### 登录期间的工作桌面变化

可在运行前或自动桌面注销后用普通权限执行 `& "$runner\Get-StartupDiagnostics.ps1" -Name example,editor -Json`。省略 `-Name` 可查看已识别的所有条目。该命令不触发登录，也不修改启动设置。

- `packagedStartup` 表示打包应用声明了启动任务。`packagedTasks[]` 分别列出声明的 `manifestEnabled` 和当前用户状态 `state`。状态来自本机可读的系统记录，可能为启用、禁用、用户禁用或策略控制。未知值标为 `unknown`。清单默认值不能代替实际设置。同名任务分别保留，仅供诊断。缺少系统 Appx 模块时列入 `partialSources`，不会启动兼容进程。
- `loginImpact` 单独显示最近一次可核实的受管登录，核对 `sessionId` 和 `sampledUtc`。`changes` 只返回本报告所列文件名的变化。`started` 是新出现，`exited` 是原实例都已消失，`replaced` 是同路径原实例都已消失且出现新实例。`observedMs` 从登录后开始采样算起。名称匹配不能确定启动来源，时间重合也不能证明 RDP 触发重启。
- `loginImpact=null` 表示没有可用证据。`finished=false` 表示采样窗口未完成，`limited=true` 表示覆盖有限，如部分进程不可读。空列表只表示未观察到匹配变化。先核对同一次登录的报告和主桌面现象，再决定是否处理启动项。诊断不会取消任务或关闭应用。

## 升级

从新版安装包执行更新。使用同一安装和提交账号的 v0.3.x 会自动排队，其他项目可以继续提交。原有 v0.1.0 和 v0.2.0 至 v0.2.21 安装仍须在空闲时升级。仅支持未定制的运行文件。将校验过的压缩包解压到新目录，在其中的 `rdp-test-runner` 目录打开 PowerShell 7。自定义安装请修改 `$runner`。保留 `Update-Runner.ps1` 同目录的 `UpgradeHistory.ps1` 和 `UpgradeHistory.json`，升级时需要它核对旧版源码。

~~~powershell
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
& .\scripts\runner\Update-Runner.ps1 -InstallRoot $runner
if (!$?) { throw 'Runner upgrade failed' }
$expected = & { . .\scripts\runner\Session.ps1; Get-RdpRunnerVersion }
foreach ($name in 'RdpCore.dll','RdpDesktop.exe','RdpCleanup.exe','StartupManager.exe','StartupFilter.exe') {
    $version = [Reflection.AssemblyName]::GetAssemblyName((Join-Path $runner $name)).Version
    if ($version -ne $expected) { throw "Unexpected version of $name" }
}
~~~

保留更新进程直到结束。队列默认最多等 7200 秒，`-QueueTimeoutSeconds` 可缩短等待，`-NoWait` 仅在空闲时更新。更新不会注销手动连接。自动桌面若仍有任务等着复用，会让这些任务先执行，再等桌面按原策略释放。排队期间旧版可能显示 `refresh`，新版显示 `update`。不要为加速升级而恢复已暂停的队列。

更新 ID 和本地路径会写到终端。`state\updates\<ID>\result.json` 记录结果，`backup` 目录保存替换前的程序文件，`backup.json` 记录原始哈希。更新不改写项目、授权、测试结果或登录配置。新进程会加载执行器完成离线自检，无需连接 RDP。源码和程序集版本均匹配时只自检。

确认 `updated` 或 `unchanged` 且 `selfCheck=true` 后，将旧 Skill 备份到技能目录之外，再把新版放到原位置，重新连接 MCP。`rolledBack` 表示已恢复原文件并撤回新增文件。此时保留旧 Skill，执行 `& "$runner\rdp-test.ps1" selfcheck`，确认 `verified` 并解决占用等原因后再正常排队。若显示 `rollbackFailed`，保留备份与暂停状态，核对 `failedFiles` 后再处理。进程被强制终止或断电时请先检查回执和备份。

### 无控制台执行器

新安装通过 `RdpDesktop.exe --worker` 启动执行器，避免为测试脚本打开额外的终端。测试应用自己的窗口照常显示。旧安装升级后保留原动作，执行器会先核验身份再脱离自己的控制台，启动瞬间仍可能闪窗。

要切换旧入口，请等所有任务结束、受管桌面释放，关闭退出授权窗口，备份计划任务定义和权限。由部署者在新版 Skill 目录运行下面的命令。仅在有 Windows PowerShell 5.1 的机器上，可用 `-WorkerHost Legacy` 回退。更新只接受符合原安装路径、账号及最低权限要求的任务。

~~~powershell
& .\scripts\runner\Update-Runner.ps1 -InstallRoot $runner -WorkerHost Windowless
~~~

运行一次 `probe` 核对回执。`workerConsole=none` 表示执行器没有控制台，`detached` 表示从既有控制台脱离。

## FrameRai ReimportMonitor

仅使用 [FrameRai 旧入口连续对照](usage.md#framerai-reimportmonitor)时需要额外安装。普通登记项目可直接分组。同步 CLI 需要 v0.3.13+，MCP 对照需要 v0.3.14+ 的执行器和 Skill。确认当前账号的 `FrameRai-IsolatedTests` 已通过测试根目录下的 `.jobs\dispatch.lock` 接入本机队列。

在与执行器版本匹配的[源码仓库](../projects/framerai/)根目录执行一次。适配器不在 Skill 压缩包内。使用普通权限 64 位 PowerShell 7.6 或更新的 7.x，两个计划任务均需空闲。

~~~powershell
$testRoot = Read-Host 'FrameRai 旧部署根目录，包含 Invoke-Tests.ps1'
$sourceRoot = Read-Host 'FrameRai 源码根目录，包含支持动态缩放预建的 scripts\Test-MixedTimeline.ps1'
$adapter = '.\projects\framerai\Install-Comparison.ps1'
& $adapter -TestRoot $testRoot -SourceRoot $sourceRoot
# 仅在需要恢复原入口时运行
# & $adapter -TestRoot $testRoot -Restore
~~~

安装器取得共享锁后备份旧调度和执行脚本，添加分组入口及独立的测试脚本副本。原单项脚本、全局快照和计划任务保持不变。备份见返回的 `backup` 路径。写入失败会尝试回滚，恢复时发现外部改动会停止。更换项目端脚本或卸载前先恢复。

### 可选的 MCP 对照授权

只有本人明确同意后，才在同一源码仓库根目录为 [`rdp_compare`](mcp.md#framerai-reimportmonitor) 授权。同一安装的当前账号只保留一对快照及其预算上限（30 至 1800 秒）。更换快照、旧入口部署或上限时，先撤销原授权，再确认新范围。仅用同步 CLI 时无需此步骤。

~~~powershell
$approval = '.\projects\framerai\Set-ComparisonApproval.ps1'
$prebuilt = Read-Host '预建快照 ID'
$onDemand = Read-Host '按需快照 ID'
& $approval -PrebuiltSnapshot $prebuilt -OnDemandSnapshot $onDemand -MaxBudgetSeconds 1200
# 撤销时使用同一对 ID
# & $approval -PrebuiltSnapshot $prebuilt -OnDemandSnapshot $onDemand -Revoke
~~~

## 卸载

等所有任务结束。如更改过启动配置，先按[备份与恢复说明](../skills/rdp-test-runner/references/setup.md#可选的启动配置)还原。由部署者运行 `& "$runner\Remove-RunnerTask.ps1"`，会核对注册动作和活跃实例，保留快照与结果。另行移除技能目录。如果配置过专用凭据，请在 Windows 凭据管理器中自行移除。
