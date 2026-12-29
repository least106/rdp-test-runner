# Background UI Runner

在 Windows 后台运行图形界面（GUI）测试。常规测试在同一台电脑的独立桌面上点击、拖动和切换窗口，不会移动你的鼠标，也不会抢走当前窗口的焦点。

[下载安装包和校验文件](https://github.com/least106/windows-background-ui-runner/releases/latest) · [升级](docs/installation.md#升级) · [English](README.en.md) · [MIT](LICENSE)

**v0.4.0** · 在专用 RDP 里做人工测试时，可把已审核的便携 GUI 测试交给 2 GiB 的断网 Windows 沙盒。两条队列按资源余量并行运行，已有调用仍走 RDP。[配置双通道执行](docs/mcp.md#双通道执行)

## 在 Codex 里使用

登记项目后，使用 `$rdp-test-runner` 调用。

> 用 $rdp-test-runner 在独立桌面跑当前项目的 smoke。忙时排队，完成后告诉我任务 ID、结果和失败截图的位置。

在支持的电脑上，工具会按需创建并复用测试桌面，默认空闲 60 秒后自动注销，可[调整等待时间](docs/installation.md#空闲释放)。也可以指定已有的专用远程桌面（RDP）连接，测试结束后会保留连接。

多个项目的 RDP 测试和执行器升级共用一个队列。需要连续比较时，可以[把相关用例排在一起](docs/usage.md#连续对照测试)。想看进度时，可[打开只读查看器](docs/usage.md#查看运行中的窗口)，关掉它不会停止测试。

## 第一次使用

准备 Windows 和 64 位 PowerShell。推荐 PowerShell 7.6 及以上的 7.x 版本，Windows PowerShell 5.1 可选。安装时使用系统自带的 .NET Framework 编译器，无需 SDK 或常驻服务。

1. **每台电脑配置一次。** [校验安装包、部署执行器并探测桌面](docs/installation.md)。探测返回 `passed` 且退出码为 0 后再接入项目。
2. **登记测试快照。** 将测试程序、依赖和 `desktop-tests.json` 放到[专用目录](docs/usage.md#登记项目)。登记会复制整个目录，请排除密钥和私有文件。
3. **运行用例。** 使用上面的 Codex 示例或下面的 PowerShell 命令。按项目名运行会使用已登记的快照，重新构建后请先更新快照。

## 从 PowerShell 运行

将 `my-app` 和 `smoke` 换成已登记的项目和用例。

~~~powershell
$codex = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
$entry = Join-Path $codex 'skills\rdp-test-runner\scripts\Invoke-RdpTest.ps1'
& $entry -Action projects
& $entry -Action run -Project my-app -Suite smoke -WaitSeconds 120
~~~

等待超时不会取消任务。请保留返回的 ID，[查询原任务](docs/usage.md#查询结果)，避免重复启动。

## 使用边界

只运行可信、静音的测试。同一账号在不同桌面仍共享文件权限，测试也会占用本机显卡和音频设备。需要管理员权限时须由本人确认 Windows 用户账户控制（UAC）提示。只有你主动选择在工作桌面显示提示时，它才会短暂打断输入。

| 需要帮助 | 参考 |
| --- | --- |
| 创建桌面或使用已有连接 | [连接条件](skills/rdp-test-runner/references/setup.md#自动桌面的前提) |
| 查看自动桌面的启动采样、工作集和只读原因，勾选要跳过的程序 | [自启动管理器与恢复](docs/installation.md#自启动管理器) |
| 运行示例、查询或取消任务 | [使用指南](docs/usage.md) |
| 从 Codex 运行用例、查看测试窗口和按需截图 | [本地 MCP 接口](docs/mcp.md) |
| 给 RDP 和断网沙盒分流、检查预算与恢复任务 | [双通道队列](docs/channels.md) |
| 多项目排队、全屏程序占用桌面 | [排队与交接](docs/usage.md#排队与交接) |
| 自动审批、管理员程序、退出清理 | [权限与安全](docs/security.md) |
| 开发、打包、回归 | [开发指南](docs/development.md) |
