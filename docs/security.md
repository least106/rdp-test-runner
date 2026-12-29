# 权限和人工确认

[首页](../README.md) · [运行测试](usage.md) · [English](security.en.md)

## 先确认边界

测试桌面隔离鼠标和窗口焦点。同账号程序仍能访问该账号有权读取的文件，程序还会共享显卡、音频设备和部分登录配置。请用可信快照、静音测试和专用桌面。不能确认会话身份时停止。没有用户明确选择时，不在工作桌面显示 UAC。

## 自动审批

仅限同账号受管桌面上的普通权限、非交互用例，按登记参数运行。直接 EXE 必须内嵌 `asInvoker` 清单且未申请 UIAccess。固定构建使用[快照授权](../skills/rdp-test-runner/references/setup.md#自动审批)。仅在信任后续构建时使用限定 EXE 路径和文件范围的[项目和用例授权](../skills/rdp-test-runner/references/setup.md#项目和测试用例授权)。审批不会授权管理员操作或自动同意 Windows 提示。

### 审核 PowerShell 脚本

脚本只支持精确快照。请在本机为所有用户安装的 64 位 PowerShell 7.6+（7.x）中，以普通权限[设置调用路径](usage.md)，填写已登记的项目名、用例名和核对过的快照。声明 `#requires -RunAsAdministrator` 的脚本不适用。

~~~powershell
$policy = Join-Path $runner 'Set-AutoApproval.ps1'
$reviewed = '<已核对的 64 位小写快照 SHA-256>'
$scope = @{ Project=$project; Suite=$suite; Snapshot=$reviewed }
# 如有外部依赖，列出 1 至 16 个本地文件的绝对路径
# $scope.ScriptDependency = @('C:\Tools\TestHost.exe')
$r = & $policy -Action ReviewScript @scope | ConvertFrom-Json
$r
~~~

`ReviewScript` 仅生成候选记录，返回 `approved=false` 和 64 位小写 `reviewHash`。逐一审核登记副本中的脚本、调用链、输入和实际依赖。普通权限脚本仍可读写用户文件。哈希无法判断行为是否安全，也不涵盖全部系统运行时和环境。无法审清时不要授权。

**仅本次使用外部 RDP**。在用户确认这次调用、快照和专用会话后，使用 `& $entry -Action authorizeExternal @scope -SessionId $sessionId -RequestId $id -ScriptReview $r.reviewHash`，然后按[外部 RDP 流程](mcp.md#指定外部-rdp)预览并提交。到此结束。该许可只对本次请求有效，`autoApproval.approved` 保持原值。

**受管 RDP 自动执行**。仅在本人单独批准自动执行后，使用原参数和原依赖清单执行以下命令。MCP 不签发或续期授权。

~~~powershell
& $policy -Action Grant @scope -ScriptReview $r.reviewHash
~~~

用 `inspect` 核对 `autoApproval.approved=true` 和 `autoApproval.scope=scriptSnapshot`。未授权的普通脚本仍报 `unverifiedPermissions`。重新登记或更改完整快照、固定参数、工作目录、清单环境、解释器路径、版本、哈希或所列依赖会使审核结果不再匹配。可用原项目、用例和快照执行 `Pause`、`Resume`、`Revoke`。更换版本须重新审核。

[通用对照](mcp.md#跨项目对照)使用 `rdp_compare(runs, budgetSeconds, requestId)`，每项独立核对授权。组内脚本也须精确匹配，不能借用其他项目的授权。

## 人工协作

`-Mode interactive` 与 `-ExistingOnly` 互斥。用户已指定可见专用连接时，用 `-Mode interactive -SessionId $session`。未准备好时只传 `-Mode interactive` 生成待办。

先[设置调用路径](usage.md)，将 `$project` 和 `$suite` 设为要检查的项目和用例名。运行 `& $entry -Action inspect -Project $project -Suite $suite`。它校验已登记的快照并读取 EXE 内嵌清单，不连接桌面。套件可用布尔字段 `requiresAdministrator` 和 `requiresInteraction` 声明额外要求。脚本、运行过程中启动的程序和 Windows 兼容性设置无法完全预判。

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

## 管理员程序

v0.3.15 起，若工具 A 联动启动应用 B，提交观察用例时用 `-CleanupPaths "$a|$b"` 预登记两份已核实的完整路径，两者都纳入交接保护。预览和启动只传 `-LaunchPaths $a`。预览的 `targets` 只列 A，`cleanupOnly` 列 B。启动助手只运行 A，前台选项也只作用于直接启动项。退出时另行确认原会话内本轮新出现的实例。清单不完整或身份存疑时保留程序，不能凭进程关系扩大权限。

1. 使用同账号的可见专用 RDP，先运行普通权限观察用例。需要额外启动程序时核实路径、签名和用途，预览本轮清单，按[启动说明](../skills/rdp-test-runner/references/setup.md#主桌面启动)让本人确认。全屏程序可选[最后一个窗口取得前台](../skills/rdp-test-runner/references/setup.md#仅让最后一个程序在测试桌面取得前台)。
2. 结束时核对原任务、程序和 PID。本人选择显示后仍需在 Windows 确认。批量结束只作用于这次列出的实例，可能丢失未保存内容。用途和风险见[一次确认](../skills/rdp-test-runner/references/setup.md#一次确认)。
3. 无法确认归属时[手动核对](../skills/rdp-test-runner/references/setup.md#手动核对)。未回答、拒绝或过期时保留程序，不重发 UAC。另一个项目正在使用桌面时，按[空闲提醒](../skills/rdp-test-runner/references/setup.md#队列空闲后补问一次)处理。退出结果与测试结果分别记录。

## 对话中断后继续处理

给同账号交互测试的 `-CleanupPaths` 或 `-ConfirmCleanup` 加上 `-TrackDelivery`。`initialPending=true` 时，先用 `-Action claim -JobId $id` 领取首次提问，宿主接受提问后再确认送达。未送达的领取在 60 秒后失效，新对话可在原两小时内接管。送达后即使未回答也不再重复。若宿主接受后、写入回执前中断，仍可能重复提问。

桌面忙碌和请求 Windows 前超时共用一次补问机会。后者要求 `reminderPending=true`、`reminderKind=preWindowsTimeout`，用 `reminderTarget` 核对原实例。仅有 `uacRequested=false` 不够。执行器须已结束并释放锁，旧记录完整且没有请求 Windows 的痕迹。必须重新选择，不能沿用原回答或默认沿用上次的确认桌面。

原任务因自己的残留停在队首时，执行器和共享锁连续空闲 3 秒后可处理自己的补问。不会自动解除暂停或放行其他项目。

## 诊断

退出选择须在提问有效期内被记录。接单、校验和尝试请求 Windows 共用从记录选择开始的 60 秒。接单超时报 `dispatchTimeout`，接单后准备超时报 `preparationTimeout`。二者都不会自动重发。Windows 确认另有 60 秒有效期，从建立临时授权锁开始。请按原任务 ID 核对退出回执和实例，不能仅凭进程号判断残留。

[没有看到退出提示](../skills/rdp-test-runner/references/setup.md#未看到退出-uac) · [恢复未送达的提醒](../skills/rdp-test-runner/references/setup.md#跨对话恢复) · [全屏或高负载残留](../skills/rdp-test-runner/references/setup.md#测试桌面交接保护)
