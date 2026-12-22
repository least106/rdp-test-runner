# 部署与接入

在测试程序所在的 Windows 主机安装。需要本机有另一个已登录的 RDP 桌面。各电脑独立部署，不会通过网络控制另一台电脑。只复制 Skill 文件，不复制原机的任务、账号配置、结果或已安装的执行器目录。

## 一次性部署

在安装后的 Skill 目录打开 Windows PowerShell 5.1。以下示例使用同一账号的两个会话。先用 `sessions` 核对候选项。仅在已获授权时为该账号创建新的最低权限、按需运行的交互式任务。已有适用执行器直接复用。不要提交密码、提升执行权限、覆盖已有任务或修改远程桌面策略。

~~~powershell
$entry = Join-Path $PWD 'scripts\Invoke-RdpTest.ps1'
& $entry -Action sessions
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
& .\scripts\runner\Install-Runner.ps1 -InstallRoot $runner -TaskName RdpTestRunner-Local -TargetUser $user -Submitter $user
& $entry -Action probe -InstallRoot $runner -WaitSeconds 30
~~~

如果另一套调度器也在使用这个桌面，且它通过独占打开一个固定文件来互斥，可在安装时加 `-SharedLockFile <已有的本机 .lock 文件>`。执行端会在整个任务期间以只读方式独占该文件。占用时返回 `busy`，文件丢失或不可读时停止，不会创建或修改该文件。未配置时只与同一会话的其他新版执行器互斥。

选择现有可信 NTFS 父目录下的全新路径。若另用测试账号，需让它能遍历到安装目录，并明确指定 `-TargetUser` 和 `-Submitter`。临时验收另选唯一的新路径和任务名。结束后确认所有任务终止，再用该安装目录的 `Remove-RunnerTask.ps1` 移除本次临时任务，保留结果。等待到期时先按 ID 查到终态。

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

在项目工作目录把 `$manifest` 设为该快照清单的绝对路径。需更新现有登记时先确认旧任务已结束，核对项目名和授权的提交账号，再显式加 `-Replace`。只更换程序或 DLL 也要重新登记。

~~~powershell
& "$runner\Register-Project.ps1" -Manifest $manifest -Submitter $user
& $entry -Action projects -InstallRoot $runner
& $entry -Action run -InstallRoot $runner -Manifest $manifest -Suite smoke -WaitSeconds 120
~~~

登记是由部署者授权程序在测试账号下运行。会话隔离只分开桌面输入，相同账号仍共享文件权限。只运行可信测试。安装授权仅限本机，本机的会话号也不能复用于另一台电脑。
