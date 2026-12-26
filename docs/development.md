# 开发和回归

[首页](../README.md) · [English overview](../README.en.md)

## 模块职责

| 文件 | 职责 |
| --- | --- |
| `Session.cs` | WTS 枚举、会话身份和唯一候选筛选 |
| `Update-Runner.ps1` | 通过原有 refresh 票据进入本机队列，备份、替换、自检和回滚。更新路径和命令只在更新进程内使用 |
| `Queue.cs` | 排序、存活检查、超时、暂停、保留队列位置、退出优先级和耗时分布 |
| `Dispatch.cs` | 跨进程互斥、唤醒、队首派发、调度回执 |
| `Queue.ps1`、`Session.ps1` | 原调用接口、磁盘格式、项目权限复核和系统调用 |
| `ExitChoices.ps1` | 一次性退出选择、跨对话提醒和送达确认 |
| `AutoDesktop.ps1`、`WorkerSupport.ps1` | 连接生命周期、工作进程和产物验证 |
| `PicPickStartup.cs`、`Set-PicPickStartup.ps1` | 登录归属复核与旧版 PicPick 恢复支持 |
| `Get-StartupDiagnostics.ps1` | 只读检查启动来源和受管会话的进程 |

安装和升级时，系统编译器把会话、队列、调度和桌面连接所需的非图形代码编译为 `RdpCore.dll`，普通权限进程按需加载。Viewer.cs 的 ActiveX 连接和登录逻辑只编入桌面宿主，桌面查询无需反复编译。源码回归可在进程内编译。提升权限的临时助手编入所需的会话查询代码，不加载该调度库。

提交与实际派发分别复核桌面归属和快照。原始请求一旦写入，派发回执丢失也不能再次启动同一任务。文件通知仅用于提前唤醒，调度器在锁内重新读取记录。连接期间可查队列，禁止并行创建第二个桌面。跨线程等待不要持有线程绑定的互斥锁。

StartupManager.cs 提供按需界面，StartupStore.cs 和 StartupPolicy.cs 分别负责原始入口、恢复和准入。StartupFilter.cs 只接收已登记入口的内容摘要。回归用内存模拟 Run 项、临时快捷方式和独立的非输入桌面。

StartupObservation.cs 由连接器采样，管理器只读展示。仅处理通过归属校验的自动登录，前 12 秒按连接器约 400 毫秒的轮询间隔采样，随后约每 2 秒一次，约 45 秒后停止。同路径的并发实例先合计工作集，再求各采样中的最大值。仅保留最近一次登录的摘要，按登录时间和会话号与连接器回执匹配。任何一项诊断失败均不改变授权、队列、空闲计时或注销判断。

### 静默估时

CLI 在返回队列视图或未完成任务状态时计算估算。先在锁内取得队列顺序，再在锁外按提交者收件箱查最近 30 天的 128 个请求。仅使用与原始请求绑定的成功回执，忽略无效、超大或无法读取的文件。`TimingContext` 只在返回给调用方时结合截止时间和工作依赖，缺失的时间不按零计算。历史与预测不能参与授权、超时、取消或派发决策。普通任务按工作进程记录的开始到结束计时，旧入口只知道取得和归还位置的时刻，按账号在本机最多保留 64 条占用样本。

`Test-Estimates.ps1` 用临时收件箱覆盖快照变化、正在执行的任务、排队累加、交接保护和不可信回执。`Test-LegacyTiming.ps1` 检查旧入口的计时边界。`Test-Core.ps1` 验证统计计算。

## 打包

在源码根目录运行 `.\Install-Skill.ps1 -PackagePath .\rdp-test-runner.zip` 构建便携包。打包只收录指定的运行脚本、说明和许可证。

## 离线回归

在仓库根目录的普通权限 PowerShell 运行下列命令。一次只用一个解释器，每个脚本在独立进程内执行。可换用 Windows PowerShell 5.1 验证兼容性。

~~~powershell
$shell = Join-Path $PSHOME 'pwsh.exe'
if (!(Test-Path -LiteralPath $shell)) { $shell = Join-Path $PSHOME 'powershell.exe' }
foreach ($name in 'Core','Estimates','LegacyTiming','Queue','Worker','Launch','ExitReview','ReviewDelivery','ReviewRecovery','JobProcess','Upgrade','QueuedUpgrade','Skill',
    'Registration','Assistance','AutoApproval','AutoDesktop','DesktopHost','StatusRecovery','ConsoleStartup',
    'PicPickStartup','StartupDiagnostics','StartupPolicy','StartupStore','StartupManagerUI','StartupObservation') {
    & $shell -NoProfile -NonInteractive -File ".\tests\Test-$name.ps1"
    if ($LASTEXITCODE) { throw "Failed $name" }
}
~~~

`Test-ReviewRecovery.ps1` 在临时目录并发运行两个独立 CLI 客户端，核对领取、送达、中断接管及超时后的新选择。模拟调度器拦截派发，不连接真实桌面或请求 UAC。

`Test-Queue.ps1 -FullGrace` 另测完整的 60 秒等待期。分别运行 `Test-ExitReview.ps1 -SlowDispatch` 和 `Test-ExitReview.ps1 -SlowPreparation`，用真实文件锁模拟约 30 秒接单和 24 秒校验。两项都不请求提升权限。

## 独立 RDP 验证

`Test-DesktopHost.ps1` 在非输入桌面加载系统连接控件，不发起登录。`Test-InputIsolation.ps1` 需要已经登记窗口示例的独立 RDP。它统计工作桌面前台窗口及输入变化次数，不记录坐标、按键内容或窗口标题。采样本身无法确认每次输入的来源。`Test-Recovery.ps1` 和 `Test-DesktopLoss.ps1` 需要另外登记 [恢复测试清单](../tests/recovery/desktop-tests.json) 并预留专用测试会话。
