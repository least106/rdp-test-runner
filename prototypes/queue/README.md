# 双通道队列演练

[双通道使用说明](../../docs/channels.md) · [队列源码](../../src/queue) · [离线回归](../../docs/development.md#离线回归)

本目录保留需要本机安装或真实环境的演练。旧的 `Invoke-BackgroundTest.ps1` 只转发到 [正式入口](../../src/queue/Invoke-BackgroundTest.ps1)，两者共用任务 ID、授权和队列。新调用请使用正式入口。测试脚本按下列条件单独执行。

## 中断和交接

处理正在运行的任务时先[核对原 ID 和交接状态](../../docs/channels.md#中断和交接)。下方故障演练只用于新建的测试任务。

## 回归

`fixtures/Test-SandboxHandoff.ps1` 在临时目录验证领取、归档、服务取消、释放证明和后续唤醒。`fixtures/Test-SandboxArchive.ps1` 使用独立目录、互斥量和模拟系统状态验证跨登录归档。[RdpLaneRecovery](../../tests/queue/Test-RdpLaneRecovery.ps1) 模拟中断、超时、授权漂移和重复恢复。

用 PowerShell 7.6 运行 `./fixtures/Test-Stability.ps1 -Seconds 180` 可重复检查资源争用、取消、逐项回执、交接标记和四把锁的释放。省略参数只跑一批。它使用临时队列和模拟的资源样本、RDP 状态及来宾回执，报告的是测试进程的资源占用。

- `fixtures\Test-BudgetWait.ps1` 使用已安装的公共类型和模拟锁，检查超时、默认立即返回、人工授权和启动争用。不派发测试。
- `fixtures\Test-PressureRecovery.ps1 -Snapshot $snapshot -VcRuntime $crt` 仅在两边都空闲时运行。它只对这张新票的前三次采样依次收紧可用物理内存、提交余量和 CPU，随后恢复真实采样。不分配大块内存，不人为占满 CPU。通过条件包括三次等待期间队号不变、未创建实例、最终只执行一轮真实 dropdowns。原始采样与演练值保存在该实验的 `pressure.json` 中。
- 验证自动创建与复用时，先确认无人使用手动 RDP，并核对该快照已有受管自动授权。新 ID 用 `-Channel Auto` 提交，不声明可复制。核验结束后，在空闲释放前用新 ID 加上 `-Portable -VcRuntime $crt`。只有受管桌面仍在且队列空闲时才预期 `reuseManaged`。比对两次会话与查看器身份，等待默认空闲释放，不注销用户手动连接。

[Routing](../../tests/queue/Test-Routing.ps1) 和 [LaneStore](../../tests/queue/Test-LaneStore.ps1) 已纳入默认离线回归，旧路径仍可单独运行。

在两条队列和沙盒均空闲时，可显式运行 `fixtures\Test-QueueRecovery.ps1 -Snapshot $snapshot -VcRuntime $crt -Fault Controller` 或 `-Fault Instance`。每次在 `.deps` 下创建独立副本和队列，读取已登记的 FrameRai 快照，按顺序排入 3 轮和 1 轮 dropdowns。故障注入只存在于测试副本中，不升级本机执行器，不触碰 RDP。

- `Controller` 核实进程句柄、创建时间、命令行和队列后，中断本轮调度器。监视器须接管原来宾、读回同一进程的结果，再自动交接。
- `Instance` 在第二轮收到启动回执后，重新核实来宾、实例和两张票，调用 Windows 沙盒停止接口模拟实例丢失。第一轮应保留，第二轮标为中断，第三轮不派发。后继请求必须在确认释放后通过。两种演练都核对各轮原始回执与应用断言，保留目录供复核。
- `Combined` 在确认演练实例已停止、调度器尚未来得及记录结果时，再中断本轮调度器。监视器须根据原检查点和两次空列表确认释放，仅接管一次。

默认 2 GiB 断网配置已用 FrameRai dropdowns 验证这三种情况。只中断调度器时原来宾完成三轮。两种实例丢失场景都保留首轮、报告第二轮中断、跳过第三轮。三组后继任务均自行接手。这些演练没有模拟磁盘写入丢失或主机断电。
