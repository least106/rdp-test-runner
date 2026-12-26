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

## 查询结果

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

## 排队与交接

同一提交账号的多个项目共用同一个安装目录时，按进入队列的顺序使用桌面。普通任务由后台调度器交接。[执行器更新](installation.md#升级)由发起更新的进程等待和执行。旧入口刚结束时，工作进程遇到短暂的共享锁冲突会在同一次派发内最多等 2 秒。回执中的 `sharedLockWaitMs` 记录实际等待时间。持续占用仍返回 `busy`。排队前已明确的桌面、快照或授权发生变化时，执行器会拒绝派发。

~~~powershell
& $entry -Action queue
& $entry -Action resources
~~~

- `paused` 表示手动暂停。暂停不会中断运行中的测试。
- `awaitingExitChoice` 表示等待本次退出选择。没有保护项时，默认 60 秒后让出队列位置。
- `blockedByApps` 表示还有全屏或指定的高负载程序，或无法确认它们已退出。恢复队列不会解除这项保护。
- 交互测试结束时，如果高负载程序同时列入本轮退出清单，即使窗口还没出现，执行器也会按测试会话、完整路径和启动时间检查它。仅凭这项检查只能暂缓交接，不能授权退出。

[暂停、恢复与交接保护](../skills/rdp-test-runner/references/setup.md#测试桌面交接保护) · [多项目排队](../skills/rdp-test-runner/references/setup.md#多项目排队) · [接收完成通知](../skills/rdp-test-runner/references/setup.md#把结果送回当前对话) · [接入已有调度器](../skills/rdp-test-runner/references/setup.md#接入已有调度器)

## 原生命令行

~~~powershell
$cli = Join-Path $runner 'rdp-test.ps1'
& $cli sessions
& $cli projects
& $cli probe
& $cli run --project desktop-sample --suite smoke --wait 60
~~~

CLI 可用 `inspect --project NAME --suite NAME`、`run --mode auto|interactive|assisted` 和 `resume ID --session N`。`--mode auto` 只选受管桌面，不与 `--desktop` 混用。CLI 默认 `--desktop managed`，也支持 `desktop`、`release` 与 `probe --desktop existing`。显式 `--desktop auto` 沿用优先选择已有连接的旧行为，只可用于专用测试环境。即使旧清单有 `allowCurrent`，调度器和工作进程也拒绝来源会话。
