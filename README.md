# rdp-test-runner

[English](README.en.md) · [下载 Skill](https://github.com/least106/rdp-test-runner/releases/latest/download/rdp-test-runner.zip) · [SHA-256](https://github.com/least106/rdp-test-runner/releases/latest/download/rdp-test-runner.zip.sha256) · [MIT](LICENSE)

在 Windows 工作桌面发起 GUI 测试，让点击、拖动和窗口激活发生在**同一台电脑的另一个 RDP 会话**。可以用 Codex Skill，也可以直接用 Windows PowerShell。每个任务都有独立的 ID、退出码、日志和产物目录。

> 用 $rdp-test-runner 在独立 RDP 会话跑当前项目的 smoke，给我任务 ID 和测试结果。

## 使用前

- 使用 Windows PowerShell 5.1。目标主机需要支持独立的交互会话，并已登录和解锁另一个 RDP 桌面。远程画面需要可绘制。只安装 Skill 无法创建第二个桌面。
- 保留原有账号、远程桌面和 UAC 设置。运行器通过 Windows 任务计划程序按需启动，使用已登录账号的最低权限令牌，无需保存密码或启动常驻服务。
- 只登记可信的静音测试程序。桌面分离不会隔离同一账号的文件权限或音频设备。不同信任级别的项目应使用独立账号和安装目录。

## 1. 安装 Codex Skill

下载上方 ZIP 和校验文件，在下载目录打开 Windows PowerShell。先检查文件，再解压到当前用户的技能目录。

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

`sessions` 在安装执行器前也能运行。确认有 `eligible=true` 的会话。没有候选时先连接独立测试桌面。Skill 始终拒绝工作会话、控制台和会话 0。换电脑时重复本节和下一节，不复制旧电脑的安装状态。

## 2. 每台电脑配置一次执行器

下面使用同一账号的两个会话。操作者需要有权在指定位置新建目录和注册任务。已有适用执行器可直接复用，跳过 `Install-Runner.ps1`。

~~~powershell
$entry = Join-Path $kit 'scripts\Invoke-RdpTest.ps1'
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
& "$kit\scripts\runner\Install-Runner.ps1" -InstallRoot $runner -TaskName RdpTestRunner-Local -TargetUser $user -Submitter $user
& $entry -Action probe -WaitSeconds 30
& $entry -Action projects
~~~

探测返回 `state=passed` 且 `exitCode=0` 表示身份、会话、输入桌面和结果通道可用。新安装的项目列表为空。若有多个符合条件的会话，根据当前列表用 `-SessionId` 指定一个。

- 自选路径时，在可信 NTFS 父目录下选择全新目录。用 `-InstallRoot` 或环境变量 `RDP_TEST_RUNNER_HOME` 告诉 Skill 安装位置。目标账号必须能访问该目录。
- 多个新版执行器对同一测试会话互斥。若旧调度器使用独占文件锁，安装时加 `-SharedLockFile` 并传入其已有的本机 `.lock` 文件。整个任务期间只读独占，冲突返回 `busy`，文件丢失则停下。
- 只想用 PowerShell 时，在源码根目录直接运行 `.\Install-Runner.ps1`，参数相同。可跳过 Skill 安装，使用下文的原生命令。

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

Skill 默认立即返回任务 ID。保存这个 ID，在同一提交账号下查询。仅在确实要停止任务时执行取消。

~~~powershell
& $entry -Action status -JobId $job.id
# & $entry -Action cancel -JobId $job.id
~~~

| 结果 | 处理方式 |
| --- | --- |
| `queued`、`running` 或 `waitExpired` | 继续查询原 ID。等待到期时命令行返回 3，远端任务仍可能运行。 |
| `passed` 且退出码为 0 | 核对 `result.json`、快照标识和项目断言。 |
| `testFailed` | 查看 `stdout.txt`、`stderr.txt` 和 `output`。声明的产物缺失也会导致失败。 |
| `environmentFailed` | 检查 `reason`、`error`、会话和输入桌面。遇到 `busy` 先等占用者结束。 |
| `timedOut` 或 `cancelled` | 超时返回 124，取消返回 125。等待终态后再重试。 |

`jobDirectory` 下保存结果与产物。若会话消失，查询可能返回恢复生成的失败回执。请勿把含账号、路径或桌面内容的回执和截图直接贴到公开 issue。

### 原生命令行

~~~powershell
$cli = Join-Path $runner 'rdp-test.ps1'
& $cli sessions
& $cli projects
& $cli probe
& $cli run --project desktop-sample --suite smoke --wait 60
~~~

原生命令在显式选取当前 RDP 且清单允许 `allowCurrent` 时可在当前 RDP 运行。需要严格隔离的项目应省略该字段或设为 `false`，并通过 Skill 入口调用。

## 维护

- 测试程序可读取 `RDP_TEST_JOB_ID`、`RDP_TEST_SESSION_ID`、`RDP_TEST_OUTPUT`。清单的 `desktopProbe` 可在测试前检查绘制、截图与命中。用 `artifacts` 声明必须存在的输出文件。
- 在源码根目录运行 `.\Install-Skill.ps1 -PackagePath .\rdp-test-runner.zip` 构建便携包。打包只收录指定的运行脚本、说明和许可证。
- 升级前等全部任务结束，备份结果和自定义配置。新 Skill 不会自动升级已安装的执行器。卸载执行器时由部署者运行 `& "$runner\Remove-RunnerTask.ps1"`，会核对注册动作和活跃实例，保留快照与结果。另行移除技能目录即可取消 Codex 集成。

### 本地回归

下列检查无需交互桌面。逐个运行，失败时查看具体报错。

~~~powershell
.\tests\Test-JobProcess.ps1
.\tests\Test-Worker.ps1
.\tests\Test-Registration.ps1
.\tests\Test-StatusRecovery.ps1
.\tests\Test-Skill.ps1
~~~

`Test-InputIsolation.ps1` 需要已经登记窗口示例的独立 RDP。它统计工作桌面前台窗口及输入变化次数，不记录坐标、按键内容或窗口标题。采样本身无法确认每次输入的来源。`Test-Recovery.ps1` 和 `Test-DesktopLoss.ps1` 需要另外登记 [恢复测试清单](tests/recovery/desktop-tests.json) 并预留专用测试会话。
