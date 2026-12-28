#requires -Version 7.6
# One local operator decision. No MCP route, scheduled task, RDP fallback or input injection.
[CmdletBinding(PositionalBinding=$false)]
param(
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$Suite,
    [Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{64}\z',Options='None')][string]$Snapshot,
    [Parameter(Mandatory)][string]$RequestId,
    [string]$QueuedJobId,
    [switch]$ConfirmConsole
)
$ErrorActionPreference='Stop'
if (!$ConfirmConsole) { throw 'Explicit -ConfirmConsole is required for this foreground test.' }
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\Session.ps1"
. "$PSScriptRoot\AutoDesktop.ps1"
. "$PSScriptRoot\Queue.ps1"

function Assert-LocalConsole {
    $rows=@(Get-IsolatedTestSessions | Where-Object Id -eq $identity.Session)
    if ($identity.Elevated -or $identity.Session -le 0 -or $identity.Session -ne (Get-IsolatedConsoleSessionId) -or
        $config.targetSid -cne $identity.UserSid -or $config.submitterSids -cnotcontains $identity.UserSid -or
        $rows.Count -ne 1 -or $rows[0].State -ne 0 -or $rows[0].Protocol -ne 0 -or $rows[0].Error -cne '' -or
        $rows[0].UserSid -cne $identity.UserSid -or $rows[0].Account -ine $identity.Account -or
        $logon -le 0 -or $logon -ne (Get-RdpLogonTime $identity.Session) -or (Get-RdpInputDesktop) -ine 'Default') {
        throw 'Expected the original limited user on the active local console and Default desktop.'
    }
}

# Inspect only this ticket, while holding the same gate as publication and cancellation.
function Get-ConsoleTransfer {
    $key=$QueuedJobId
    foreach ($ext in 'json','queue-end.json','group.json','intake.json','cancel','local') {
        if (Test-Path -LiteralPath "$inbox\$key.$ext") { throw 'Original job is not transferable.' }
    }
    $records=@{}
    $ticket=Read-RdpTicket (Get-RdpLocalPath "$inbox\$key.turn.json") $records
    $turn=$records[$key]
    $old=$turn.request
    $now=[DateTimeOffset]::UtcNow
    if ($ticket.Id -cne $key -or !$ticket.Background -or $ticket.Sequence -le 0 -or $ticket.QueuedAt -gt $now -or
        $ticket.QueuedAt.ToFileTime() -lt $logon -or
        $ticket.Evaluate($now,$false,$false,[RdpTest.QueueStore]::Alive($ticket.Owner,$ticket.Started)) -ne 'Keep' -or
        $turn.kind -cne 'run' -or $turn.project -cne $Project -or $turn.suite -cne $Suite -or
        $turn.submitterSid -cne $identity.UserSid -or $turn.originSessionId -ne $identity.Session -or
        $old.version -ne 1 -or $old.id -cne $key -or $old.mode -cne 'run' -or $old.requestedAt -or
        $old.sequence -ne $turn.sequence -or $old.queuedAt -cne $turn.queuedAt -or
        $old.originSessionId -ne $identity.Session -or $old.targetUserSid -cne $identity.UserSid -or
        $old.targetSessionId -le 0 -or $old.targetSessionId -eq $identity.Session -or
        $old.project -cne $Project -or $old.suite -cne $Suite -or $old.snapshot -cne $Snapshot -or
        $old.managed -isnot [bool] -or !$old.managed -or $old.ownerToken -cnotmatch '\A[a-f0-9]{32}\z' -or
        $old.allowCurrent -isnot [bool] -or $old.allowCurrent -or $old.interactive -isnot [bool] -or $old.interactive -or
        $old.groupId -or $old.confirmCleanup -or $old.promptForCleanup -or $old.highLoadApps -or $old.externalLogon -or
        @($old.overrides.PSObject.Properties).Count -or $old.requireAutoApproval -isnot [bool] -or
        (!$old.requireAutoApproval -and $old.approvalId) -or
        ($old.requireAutoApproval -and (!$approval.approved -or $old.approvalId -cne $approval.grantId)) -or
        (Test-Path -LiteralPath "$state\jobs\$key")) { throw 'Expected your own queued, unchanged single managed run.' }
    $turn
}

if (![RdpTest.QueueStore]::ValidId($RequestId) -or ($PSBoundParameters.ContainsKey('QueuedJobId') -and
    (![RdpTest.QueueStore]::ValidId($QueuedJobId) -or $RequestId -ceq $QueuedJobId))) { throw 'Use distinct valid job IDs.' }
$config=Get-RdpConfiguration
$identity=Get-RdpExecutionIdentity
$logon=Get-RdpLogonTime $identity.Session
Assert-LocalConsole
$state=Get-RdpLocalPath $config.stateRoot -Directory
$inbox=Get-RdpLocalPath "$state\inbox\$($identity.UserSid)" -Directory
$bound=Resolve-RdpSuite $config $Project $Suite $identity.UserSid ([pscustomobject]@{})
$needs=Get-RdpRequirements $bound
if (!$bound.AllowConsole -or $bound.Snapshot -cne $Snapshot -or $bound.DesktopProbe -or $bound.HighLoadApps.Count -or
    $needs.requiresAdministrator -or $needs.requiresInteraction -or $needs.uiAccess -or
    (!$bound.IsScript -and $needs.executionLevel -cne 'asInvoker')) { throw 'This snapshot is not eligible for console testing.' }
if (!('RdpTest.JobProcess' -as [type])) { Add-Type -Path "$PSScriptRoot\JobProcess.cs" }
$dir="$state\console\$RequestId"
$output="$dir\output"
$environment=$bound.Environment.Clone()
foreach ($name in $bound.Environment.Keys) { $environment[$name]=$bound.Environment[$name].Replace('{output}',$output) }
$environment.RDP_TEST_OUTPUT=$output
$environment.RDP_TEST_JOB_ID=$RequestId
$environment.RDP_TEST_SESSION_ID=''
$environment.RDP_TEST_CONSOLE='1'
$argv=$bound.Arguments
if ($bound.IsScript) {
    $argv=@(Get-RdpReviewedArguments $bound)
    $environment.PSExecutionPolicyPreference=''
}
[string[]]$arguments=@(foreach ($a in $argv) { $a.Replace('{output}',$output) })
$result=[ordered]@{id=$RequestId;mode='console';queuedJobId=$QueuedJobId;moved=$false;project=$Project;suite=$Suite
    snapshot=$Snapshot;registrationId=$bound.RegistrationId;session=$identity.Session;userSid=$identity.UserSid
    managed=$false;autoApproved=$false;state='preparing';started=$null;finished=$null;exitCode=$null;processExitCode=$null}
$held=$reserved=$false
$job=$null
$mutex=[Threading.Mutex]::new($false,"Local\RdpTestRunner.Console.$($identity.UserSid)")
try {
    try { $held=$mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $held=$true }
    if (!$held) { throw 'Console test busy.' }
    $gate=Enter-RdpLifecycle -Milliseconds 3000
    try {
        if (Test-RdpQueuePaused $inbox) { throw 'Queue paused.' }
        $registration=Read-RdpJson "$($config.registryRoot)\$Project.json"
        if ($registration.snapshotRoot -cne $bound.SnapshotRoot -or $registration.snapshot -cne $Snapshot -or
            $registration.submitterSids -cnotcontains $identity.UserSid) { throw 'Registration changed.' }
        $approval=Get-RdpAutoApproval $config $Project $Suite $identity.UserSid $bound $needs $null
        if ($bound.IsScript -and (!$approval.approved -or $approval.scope -cne 'scriptSnapshot')) {
            throw 'Console scripts also require an active exact script review.'
        }
        if ($bound.IsScript) { $result.scriptGrantId=$approval.grantId }
        if ($QueuedJobId) { $turn=Get-ConsoleTransfer }
        if ((Test-Path -LiteralPath $dir) -or (Test-Path -LiteralPath "$state\jobs\$RequestId") -or
            [IO.Directory]::GetFiles($inbox,"$RequestId.*").Length -or
            [IO.Directory]::GetFiles($config.registryRoot,"external.$RequestId.*").Length) { throw 'Use a fresh console request ID.' }
        [void][IO.Directory]::CreateDirectory("$state\console")
        $null=Get-RdpLocalPath "$state\console" -Directory
        [void][IO.Directory]::CreateDirectory($output)
        $null=Get-RdpLocalPath $output -Directory
        Write-RdpJson "$dir\started.json" $result
        $reserved=$true
        Assert-LocalConsole
        if ($QueuedJobId) {
            Stop-RdpTurn $inbox $turn 'userCancelled' "Moved to console job $RequestId."
            $cancel=Read-RdpJson "$inbox\$QueuedJobId.queue-end.json"
            if ($cancel.id -cne $QueuedJobId -or $cancel.state -cne 'cancelled' -or $cancel.exitCode -ne 125 -or
                $cancel.dispatched) { throw 'Could not confirm cancellation of the queued job.' }
            $result.moved=$true
        }
        $timer=[Diagnostics.Stopwatch]::StartNew()
        $job=[RdpTest.JobProcess]::Start($bound.Executable,$arguments,$bound.WorkingDirectory,$environment,"$dir\stdout.txt","$dir\stderr.txt")
        $result.started=[DateTimeOffset]::UtcNow.ToString('o')
        $result.state='running'
        Write-RdpJson "$dir\started.json" $result -Replace
    } finally { Exit-RdpLifecycle $gate }
    while ($job.ActiveProcesses) {
        if ($timer.Elapsed.TotalSeconds -ge $bound.TimeoutSeconds) {
            $job.TerminateAndWait(124)
            $result.state='timedOut'; $result.exitCode=124
            break
        }
        Start-Sleep -Milliseconds 100
        Assert-LocalConsole
    }
    Assert-LocalConsole
    $result.processExitCode=$job.ExitCode
    $result.artifacts=@(Get-RdpJobArtifacts $output $bound.Artifacts)
    if ($null -eq $result.exitCode) {
        $result.exitCode=$job.ExitCode
        if (!$result.exitCode -and ($result.artifacts | Where-Object { !$_.present })) {
            $result.exitCode=1; $result.reason='missingArtifacts'
        }
        $result.state=if ($result.exitCode) { 'testFailed' } else { 'passed' }
    }
} catch {
    if (!$reserved) { throw }
    $result.state='environmentFailed'; $result.error=$_.Exception.Message; $result.exitCode=1
} finally {
    if ($job) { $job.Dispose() }
    if ($held) { $mutex.ReleaseMutex() }
    $mutex.Dispose()
}
$result.finished=[DateTimeOffset]::UtcNow.ToString('o')
Write-RdpJson "$dir\result.json" $result
$result | ConvertTo-Json -Depth 5
exit $result.exitCode
