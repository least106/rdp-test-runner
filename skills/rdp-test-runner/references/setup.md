# 部署与接入

在测试程序所在的 Windows 主机安装。可以按需创建独立子会话，也可复用已经登录的测试 RDP。各电脑独立部署，不会通过网络控制另一台电脑。只复制 Skill 文件，不复制原机的任务、账号配置、结果或已安装的执行器目录。

## 一次性部署

在安装后的 Skill 目录打开 Windows PowerShell 5.1。以下示例使用同一账号的两个会话。先用 `sessions` 核对候选项。仅在已获授权时为该账号创建新的最低权限、按需运行的交互式任务。已有适用执行器直接复用。不要提交密码、提升执行权限、覆盖已有任务或修改远程桌面策略。

~~~powershell
$entry = Join-Path $PWD 'scripts\Invoke-RdpTest.ps1'
& $entry -Action sessions
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
& .\scripts\runner\Install-Runner.ps1 -InstallRoot $runner -TaskName RdpTestRunner-Local -TargetUser $user -Submitter $user
& $entry -Action desktop -InstallRoot $runner
& $entry -Action probe -InstallRoot $runner -WaitSeconds 30
~~~

如果另一套调度器也在使用这个桌面，且它通过独占打开一个固定文件来互斥，可在安装时加 `-SharedLockFile <已有的本机 .lock 文件>`。执行端会在整个任务期间以只读方式独占该文件。占用时返回 `busy`，文件丢失或不可读时停止，不会创建或修改该文件。未配置时只与同一会话的其他新版执行器互斥。

选择现有可信 NTFS 父目录下的全新路径。若另用测试账号，需让它能遍历到安装目录，并明确指定 `-TargetUser` 和 `-Submitter`。临时验收另选唯一的新路径和任务名。结束后确认所有任务终止，再用该安装目录的 `Remove-RunnerTask.ps1` 移除本次临时任务，保留结果。等待到期时先按 ID 查到终态。

### 自动桌面的前提

从工作电脑的本地控制台用普通权限调用。自动模式要求执行账号与当前账号相同，Windows 支持并已启用[子会话](https://learn.microsoft.com/zh-cn/windows/win32/termserv/child-sessions)，本机远程桌面服务和系统 RDP ActiveX 控件可用。只支持本机。无需新增常驻服务、客户端安装包或测试账号。

- `-Action desktop` 只读查询。`enabled` 表示系统功能已开启，`canCreate` 表示来源和空闲条件符合，登录与绘制仍须实测。`childSessionId=-1` 表示没有编号。`reserved=true` 表示 Windows 保留了未登录的编号，未发现对应会话。不要自行按编号注销。
- 若 `enabled=false`，请由电脑管理员按本机策略决定是否使用 [WTSEnableChildSessions](https://learn.microsoft.com/en-us/windows/win32/api/wtsapi32/nf-wtsapi32-wtsenablechildsessions) 启用。启用后可能需重新登录父会话。运行器不会改远程桌面、注册表、防火墙或凭据保护设置。也可继续连接独立测试 RDP，传 `-ExistingOnly`。
- `probe` 与 `run` 优先复用合格的测试会话。Windows 同时只支持一个活动子会话。未指定会话且不存在可用目标时才尝试创建。多个候选用 `-SessionId` 明确选择。来自其他客户端的连接由原客户端管理，操作者需确认它专用于测试且不会转发鼠标移动。
- `managed=true` 表示当前安装持有连接。任务运行时保持连接，任务结束后空闲约 60 秒自动注销。要提前释放，确认所有任务结束后执行 `& $entry -Action release`。只对工具本次创建且身份仍匹配的空闲连接有效。不要在自动桌面进行日常工作或保留未保存文件。
- 连接窗口运行在非输入 Win32 桌面，禁用焦点捕获、鼠标指针同步、剪贴板、磁盘和音频重定向。测试进程仍在另一个真实 RDP 会话内运行。此隔离不限制同账号文件访问。没有合格会话时会报错。

### Windows 要求额外登录时

先用正常的 Windows 登录状态探测一次。若提示 `2055` 或登录超时，先核实账号、主机策略和系统支持。若组织允许保存凭据，可由用户本人一次性完成以下设置。

1. 在本机运行 `whoami` 确认当前完整账号。打开控制面板中的“凭据管理器 → Windows 凭据 → 添加普通凭据”。
2. 地址填 `rdp-test-runner/localhost`，用户名填上述完整账号，在 Windows 界面输入该账号密码。PIN 不适用。不要将密码输入聊天、命令、清单或配置文件。
3. 再运行一次 `probe`。如果仍然失败，停止重试并检查账号或密码是否已变更。不要关闭系统安全功能。

这项配置是可选的。存在该条目时，专用连接进程优先使用它，只接受当前账号和本机子会话。**同一用户身份运行的其他软件也可能读取普通凭据。** 不接受该风险时，保留手动连接方式。要撤销此设置，在凭据管理器中删除该条目。卸载、换机或更改密码后也应检查该条目。

### 从 v0.1.0 升级

等任务结束，备份本地定制。将新版压缩包解压到新的空目录，在新版 `rdp-test-runner` 目录运行以下命令。脚本只更新未定制的程序文件，保留原安装目录、计划任务、项目和历史结果。

~~~powershell
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
& .\scripts\runner\Update-Runner.ps1 -InstallRoot $runner
& .\scripts\Invoke-RdpTest.ps1 -Action desktop -InstallRoot $runner
~~~

核对成功后，将旧 Skill 移至技能目录之外，再将新目录装入同一位置。自定义执行器路径要相应替换。不要重复注册任务。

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
