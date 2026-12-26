# 权限和人工确认

[首页](../README.md) · [运行测试](usage.md) · [English](security.en.md)

## 先确认边界

测试桌面隔离鼠标和窗口焦点。同账号程序仍能访问该账号有权读取的文件，程序还会共享显卡、音频设备和部分登录配置。请用可信快照、静音测试和专用桌面。不能确认会话身份时停止。没有用户明确选择时，不在工作桌面显示 UAC。

## 自动审批

仅对明确授权的普通权限套件生效。需要对固定构建授权时使用[快照授权](../skills/rdp-test-runner/references/setup.md#自动审批)。需要信任后续构建时，先核对[项目和用例授权](../skills/rdp-test-runner/references/setup.md#项目和测试用例授权)限定的入口、路径和文件范围。审批不会授权管理员操作，也不会自动同意 Windows 提示。

`-Mode interactive` 与 `-ExistingOnly` 互斥。用户已指定可见专用连接时，用 `-Mode interactive -SessionId $session`。未准备好时只传 `-Mode interactive` 生成待办。

## 人工协作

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

1. 使用同账号的可见专用 RDP，先运行普通权限观察用例。需要额外启动程序时核实路径、签名和用途，预览本轮清单，按[启动说明](../skills/rdp-test-runner/references/setup.md#主桌面启动)让本人确认。全屏程序可选[最后一个窗口取得前台](../skills/rdp-test-runner/references/setup.md#仅让最后一个程序在测试桌面取得前台)。
2. 结束时核对原任务、程序和 PID。本人选择显示后仍需在 Windows 确认。批量结束只作用于这次列出的实例，可能丢失未保存内容。用途和风险见[一次确认](../skills/rdp-test-runner/references/setup.md#一次确认)。
3. 无法确认归属时[手动核对](../skills/rdp-test-runner/references/setup.md#手动核对)。未回答、拒绝或过期时保留程序，不重发 UAC。另一个项目正在使用桌面时，按[空闲提醒](../skills/rdp-test-runner/references/setup.md#队列空闲后补问一次)处理。退出结果与测试结果分别记录。

## 诊断

[没有看到退出提示](../skills/rdp-test-runner/references/setup.md#未看到退出-uac) · [恢复未送达的提醒](../skills/rdp-test-runner/references/setup.md#跨对话恢复) · [全屏或高负载残留](../skills/rdp-test-runner/references/setup.md#测试桌面交接保护)
