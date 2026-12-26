# rdp-test-runner

在本机独立的 Windows RDP 桌面运行界面测试。测试可以点击、拖动和切换窗口，你可以在工作桌面继续打字。多个项目共用队列，执行器更新也能排队。没有合适的桌面时，执行器会停止并说明原因。

[下载安装包和校验文件](https://github.com/least106/rdp-test-runner/releases/latest) · [升级](docs/installation.md#升级) · [English](README.en.md) · [MIT](LICENSE)

## 在 Codex 里使用

登记项目后，可以直接说出想测试的内容。

> 用 $rdp-test-runner 在独立桌面跑当前项目的 smoke。忙时排队，完成后告诉我任务 ID、结果和失败截图的位置。

支持自动创建时，工具会按需建立测试桌面，后续任务可以复用。默认空闲 60 秒后自动注销，可[调整等待时间](docs/installation.md#空闲释放)。你也可以指定已连接的专用 RDP，工具会保留该连接。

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

只运行可信、静音的测试。同一账号在不同桌面仍共享文件权限，测试也会占用本机显卡和音频设备。需要管理员权限时须由本人确认 Windows UAC。主桌面确认会打断输入，默认关闭。

| 需要帮助 | 参考 |
| --- | --- |
| 创建桌面或使用已有连接 | [连接条件](skills/rdp-test-runner/references/setup.md#自动桌面的前提) |
| 查看自动桌面的启动采样、工作集和只读原因，勾选要跳过的程序 | [自启动管理器与恢复](docs/installation.md#自启动管理器) |
| 运行示例、查询或取消任务 | [使用指南](docs/usage.md) |
| 多项目排队、全屏程序占用桌面 | [排队与交接](docs/usage.md#排队与交接) |
| 自动审批、管理员程序、退出清理 | [权限与安全](docs/security.md) |
| 开发、打包、回归 | [开发指南](docs/development.md) |
