#requires -Version 7.6
# Two stdio clients, the production CLI, grants and FIFO, a private scheduler and no desktop.
$ErrorActionPreference='Stop'
$root=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$root\Common.ps1"
. "$root\AutoDesktop.ps1"
. "$PSScriptRoot\..\McpTestClient.ps1"

function Assert-McpQueue($Condition,[string]$Message) { if (!$Condition) { throw $Message } }
function Assert-NoObservation($Server,[string]$Id) {
    $r=Invoke-McpTestTool $Server rdp_observe @{jobId=$Id;screenshot=$true}
    Assert-McpQueue ($r.isError -and $r.content.Count -eq 1 -and $r.structuredContent.id -ceq $Id -and
        $r.structuredContent.observed -eq $false -and $r.structuredContent.reason -ceq 'notRunning' -and
        !$r.structuredContent.windows -and !$r.structuredContent.screenshot) 'An inactive job exposed an observation.'
    $v=Invoke-McpTestTool $Server rdp_view @{jobId=$Id}
    Assert-McpQueue ($v.isError -and $v.content.Count -eq 1 -and $v.structuredContent.id -ceq $Id -and
        $v.structuredContent.viewing -eq $false -and $v.structuredContent.reason -ceq 'notRunning') 'An inactive job opened a viewer.'
}
$token=[guid]::NewGuid().ToString('N')
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf="rdp-mcp-$token"
$lab=Join-Path $parent $leaf
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$inbox="$lab\state\inbox\$sid"
$one=$two=$lock=$stop=$refresh=$owner=$groupOwner=$null
$null=New-Item -ItemType Directory -Path $lab
try {
    foreach ($dir in $inbox,"$lab\state\jobs","$lab\registry","$lab\snapshots","$lab\fixture") {
        [void][IO.Directory]::CreateDirectory($dir)
    }
    foreach ($file in 'Common.ps1','Session.ps1','JobProcess.cs','rdp-test.ps1','Group.ps1','External.ps1','ExitChoices.ps1','Register-Project.ps1','Set-AutoApproval.ps1') {
        [IO.File]::Copy("$root\$file","$lab\$file")
    }
    # Private event and mutex names keep the real queue and viewer idle policy untouched.
    [IO.File]::WriteAllText("$lab\Queue.ps1",[IO.File]::ReadAllText("$root\Queue.ps1").Replace('Local\RdpTestRunner.QueueActive',"Local\$leaf.active"))
    [IO.File]::AppendAllText("$lab\Queue.ps1",[Environment]::NewLine + @'
function Get-RdpCapacitySample {
    [pscustomobject]@{CpuPercent=10;FreeMiB=6144;CommitFreeMiB=6144}
}
'@)
    New-RdpCoreBinary "$lab\RdpCore.dll"
    $stop=[Threading.EventWaitHandle]::new($false,'ManualReset',"Local\RdpTestRunner.Stop.$token")
    $refresh=[Threading.EventWaitHandle]::new($false,'ManualReset',"Local\RdpTestRunner.Refresh.$token")
    [IO.File]::WriteAllText("$lab\AutoDesktop.ps1",@'
function Get-RdpExecutionIdentity { [pscustomobject]@{Session=1;UserSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value} }
function Enter-RdpLifecycle {
    $gate=[Threading.Mutex]::new($false,('Local\'+[IO.Path]::GetFileName($PSScriptRoot)))
    try { if (!$gate.WaitOne(15000)) { throw 'Fixture mutex timeout.' } } catch [Threading.AbandonedMutexException] {}
    $gate
}
function Exit-RdpLifecycle($gate) { $gate.ReleaseMutex(); $gate.Dispose() }
function Get-IsolatedConsoleSessionId { 1 }
function Get-IsolatedTestSessions {
    [pscustomobject]@{Id=3;UserSid=$identity.UserSid;Account='lab\test';UserName='test';Protocol=2;State=0;Error=''}
}
function Get-RdpDesktopInfo { [pscustomobject]@{childSessionId=3;lifecycle='external';managed=$false} }
function Get-RdpSubmissionTarget($Config,$Identity) {
    if ([IO.File]::Exists("$PSScriptRoot\external")) {
        $ex=[InvalidOperationException]::new('private-name')
        Set-RdpDesktopBlocker $ex $Config $Identity
        throw $ex
    }
    Get-IsolatedTestSessions
}
function Get-RdpHostPath { $PSScriptRoot }
function Get-RdpLiveHost {
    if (![IO.File]::Exists("$PSScriptRoot\manual")) { [pscustomobject]@{session=3;token=[IO.Path]::GetFileName($PSScriptRoot).Split('-')[-1]} }
}
function Get-RdpLogonTime($Session) {
    if ($Session -eq 1) { return 100 }
    [long][IO.File]::ReadAllText("$PSScriptRoot\manual")
}
function Test-RdpTaskBusy { $false }
function Get-RdpTask {
    $stub=[pscustomobject]@{Root=$PSScriptRoot}
    $stub | Add-Member ScriptMethod RunEx {
        param($Job,$Flags,$Target,$User)
        $r=Read-RdpJson "$($this.Root)\state\inbox\$User\$Job.json"
        [IO.File]::AppendAllText("$($this.Root)\dispatch.log",$Job+[Environment]::NewLine)
        $probe=$r.groupId -and $r.mode -ceq 'probe'
        if ($r.externalLogon) {
            if ($r.managed -or !$r.interactive -or $r.externalLogon -ne '101' -or $r.approvalId -or
                $r.requireAutoApproval -or $Target -ne 3 -or $Flags -ne 12) { throw 'Wrong external dispatch.' }
        } elseif ($Flags -ne 12 -or $Target -ne 3 -or !$r.managed -or $r.interactive -or
            ($probe -and ($r.requireAutoApproval -or $r.approvalId -or $r.suite)) -or
            (!$probe -and ($r.mode -cne 'run' -or !$r.requireAutoApproval -or !$r.approvalId))) {
            throw 'Expected a guarded managed test.'
        }
        $dir="$($this.Root)\state\jobs\$Job"
        [void][IO.Directory]::CreateDirectory($dir)
        $now=[DateTimeOffset]::UtcNow.ToString('o')
        $failed=$r.groupId -and $r.suite -ceq 'second'
        $receipt=@{id=$Job;session=3;userSid=$User;account=$r.targetAccount;submitterSid=$User
            state=$(if ($failed) { 'testFailed' } else { 'passed' });exitCode=$(if ($failed) {19} else {0})
            processExitCode=$(if (!$probe) { if ($failed) {19} else {0} });workerPowerShell=$PSVersionTable.PSVersion.ToString()
            groupId=$r.groupId;groupDeadlineUtc=$r.groupDeadlineUtc;started=$now;finished=$now
            mode=$r.mode;project=$r.project;suite=$r.suite;snapshot=$r.snapshot;originSessionId=1
            approvalId=$r.approvalId;managed=$r.managed;autoApproved=$r.requireAutoApproval;approvalScope='managed-default-args'}
        if ($r.stage) {
            $record=Read-RdpJson "$($this.Root)\registry\$($r.project).json"
            $receipt.stageName=$r.stage
            $receipt.deploymentId=[IO.Path]::GetFileName($record.snapshotRoot)
            $receipt.deploymentManifest=$record.manifest
            $receipt.deploymentVerified=$true
            foreach ($path in "$($this.Root)\registry\$($r.project).json","$($record.snapshotRoot)\$($record.manifest)") {
                $blocked=$false
                try { [IO.File]::Open($path,'Open','Write','ReadWrite').Dispose() }
                catch [IO.IOException] { $blocked=($_.Exception.GetBaseException().HResult -band 65535) -eq 32 }
                if (!$blocked) { throw 'Deployment was not pinned.' }
            }
        }
        if ($r.externalLogon) {
            $receipt.interactive=$true
            $receipt.externalLogon=$r.externalLogon
            $receipt.approvalScope=$null
            $receipt.inputDesktop='Default'
            $receipt.protocol=2
        }
        Write-RdpJson "$dir\result.json" $receipt
        [pscustomobject]@{InstanceGuid=[guid]::NewGuid()}
    }
    $stub
}
'@)
    Write-RdpJson "$lab\runner.json" @{version=1;stateRoot="$lab\state";registryRoot="$lab\registry";snapshotRoot="$lab\snapshots"
        targetSid=$sid;submitterSids=@($sid);taskName='unused';sharedLockFile="$lab\external.lock"}
    New-RdpFrameworkImage "$lab\fixture\Sample.exe" @('class Sample { static int Main() { return 97; } }')
    $suite=@{executable='Sample.exe';workingDirectory='.';timeoutSeconds=5}
    Write-RdpJson "$lab\fixture\desktop-tests.json" @{version=1;project='example';suites=@{first=$suite;second=$suite;blocked=$suite}}
    $reg=& "$lab\Register-Project.ps1" -Manifest "$lab\fixture\desktop-tests.json" -Submitter $sid | ConvertFrom-Json
    foreach ($name in 'first','second') {
        $null=& "$lab\Set-AutoApproval.ps1" -Action Grant -Project example -Suite $name -Snapshot $reg.snapshot
    }
    $lock=[IO.File]::Open("$lab\external.lock",'CreateNew','ReadWrite','None')
    $one=Start-McpTestClient -InstallRoot $lab
    $two=Start-McpTestClient -InstallRoot $lab
    $projects=(Invoke-McpTestTool $one rdp_projects).structuredContent.projects
    Assert-McpQueue ($projects.Count -eq 1 -and $projects[0].project -ceq 'example' -and $projects[0].suites.Count -eq 3) 'Fixture registration missing.'
    $info=(Invoke-McpTestTool $one rdp_inspect @{project='example';suite='first'}).structuredContent
    Assert-McpQueue ($info.autoApproval.approved -and $info.snapshot -ceq $reg.snapshot -and !$info.autoApproval.grantId) 'Missing approval or exposed internal grant.'
    $blocked=[guid]::NewGuid().ToString('N')
    $denied=(Invoke-McpTestTool $one rdp_submit @{project='example';suite='blocked';requestId=$blocked}).structuredContent
    Assert-McpQueue ($denied.id -ceq $blocked -and $denied.state -ceq 'environmentFailed' -and $denied.reason -ceq 'approvalRequired' -and
        !(Test-Path "$inbox\$blocked.turn.json") -and !(Test-Path "$inbox\$blocked.json")) 'Unapproved suite was not rejected at intake.'
    'PASS unapproved request refused before scheduling'

    # A released external connection must not turn an identical retry into a new test.
    $occupied=[guid]::NewGuid().ToString('N')
    $attempt=@{project='example';suite='first';requestId=$occupied}
    [IO.File]::WriteAllText("$lab\external",'yes')
    $rejected=Invoke-McpTestTool $one rdp_submit $attempt
    [IO.File]::Delete("$lab\external")
    $retry=Invoke-McpTestTool $two rdp_submit $attempt
    $status=Invoke-McpTestTool $one rdp_status @{jobId=$occupied}
    $wait=Invoke-McpTestTool $two rdp_wait @{jobId=$occupied;waitSeconds=1}
    Assert-McpQueue ($rejected.isError -and $retry.isError -and !$status.isError -and !$wait.isError -and
        (Test-Path "$inbox\$occupied.queue-end.json") -and !(Test-Path "$inbox\$occupied.turn.json") -and
        !(Test-Path "$inbox\$occupied.json")) 'Blocked submit lost its receipt or entered the queue.'
    foreach ($reply in $rejected,$retry,$status,$wait) {
        $r=$reply.structuredContent
        Assert-McpQueue ($r.id -ceq $occupied -and $r.state -ceq 'environmentFailed' -and $r.reason -ceq 'desktopUnavailable' -and
            $r.exitCode -eq 1 -and !$r.dispatched -and $null -eq $r.session -and $r.desktopBlocker.session -eq 3 -and
            $r.desktopBlocker.ownership -ceq 'external' -and $r.desktopBlocker.nextAction -ceq 'waitForSignOut' -and
            ($reply|ConvertTo-Json -Depth 10) -notmatch 'private-name') 'Blocker changed or disclosed private details.'
    }
    'PASS external desktop diagnostics survive submit, retry, wait and status without redispatch'

    # Race identical submissions while a synthetic legacy participant holds the shared lock.
    $id=[guid]::NewGuid().ToString('N')
    $submit=@{project='example';suite='first';requestId=$id}
    foreach ($server in $one,$two) {
        Send-McpTestMessage $server @{jsonrpc='2.0';id='race';method='tools/call';params=@{name='rdp_submit';arguments=$submit}}
    }
    foreach ($server in $one,$two) {
        $reply=Read-McpTestReply $server
        $job=$reply.result.structuredContent
        Assert-McpQueue ($reply.id -ceq 'race' -and !$reply.result.isError -and $job.id -ceq $id -and $job.state -ceq 'queued') 'Duplicate request failed.'
    }
    $owner=(Read-RdpJson "$inbox\$id.turn.json").owner
    Assert-NoObservation $two $id
    $conflict=Invoke-McpTestTool $two rdp_submit @{project='example';suite='second';requestId=$id}
    $queue=(Invoke-McpTestTool $one rdp_queue).structuredContent
    Assert-McpQueue ($conflict.isError -and $conflict.structuredContent.reason -ceq 'requestConflict' -and
        $queue.count -eq 1 -and $queue.items[0].id -ceq $id -and $queue.items[0].suite -ceq 'first') 'Request ID conflict changed the queue.'
    'PASS concurrent retry across clients retains one ticket and conflicting reuse fails'

    # A stale PID/start pair represents an interrupted scheduler without killing any process.
    $orphan=Read-RdpJson "$inbox\$id.turn.json"
    Assert-McpQueue ($orphan.recovery.originLogon -ceq '100' -and $orphan.recovery.attempts -eq 0) 'No origin binding on the approved managed ticket.'
    $orphan.owner.start=1
    Write-RdpJson "$inbox\$id.turn.json" $orphan -Replace
    $before=(Get-FileHash "$inbox\$id.turn.json").Hash
    $stale=(Invoke-McpTestTool $two rdp_status @{jobId=$id}).structuredContent
    $line=(Invoke-McpTestTool $one rdp_queue).structuredContent
    $paused=(Invoke-McpTestTool $two rdp_wait @{jobId=$id;waitSeconds=2}).structuredContent
    Assert-McpQueue ($paused.recoveryPending -and !$paused.waitExpired -and
        $stale.recoveryPending -and $line.items[0].recoveryPending -and
        (Get-FileHash "$inbox\$id.turn.json").Hash -ceq $before) 'Read-only recovery detection changed the ticket or hid the interruption.'
    foreach ($server in $one,$two) {
        Send-McpTestMessage $server @{jsonrpc='2.0';id='resume';method='tools/call';params=@{name='rdp_submit';arguments=$submit}}
    }
    foreach ($server in $one,$two) {
        $reply=Read-McpTestReply $server
        $job=$reply.result.structuredContent
        Assert-McpQueue (!$reply.result.isError -and $job.state -ceq 'queued' -and $job.coordinatorRecovered -and !$job.recoveryPending -and $job.id -ceq $id) 'Concurrent recovery failed.'
    }
    $resumed=Read-RdpJson "$inbox\$id.turn.json"
    $owner=$resumed.owner
    Assert-McpQueue ($owner.start -gt 1 -and $resumed.recovery.attempts -eq 1 -and $resumed.sequence -eq $orphan.sequence -and
        $resumed.queuedAt -ceq $orphan.queuedAt) 'Coordinator recovery lost queue rank or reused the stale PID.'
    'PASS two clients safely adopt an approved interrupted coordinator once at the same FIFO position'

    $wait=(Invoke-McpTestTool $two rdp_wait @{jobId=$id;waitSeconds=1;userUrgency='urgent'}).structuredContent
    Assert-McpQueue ($wait.waitExpired -and $wait.id -ceq $id -and $wait.state -ceq 'queued' -and
        $wait.estimate.urgency.reason -ceq 'userUrgent') 'Wait did not preserve the pending request or explicit urgency.'
    $other=[guid]::NewGuid().ToString('N')
    $queued=(Invoke-McpTestTool $two rdp_submit @{project='example';suite='second';requestId=$other;impact='blocking'}).structuredContent
    Assert-McpQueue ($queued.id -ceq $other -and $queued.position -eq 2 -and $queued.estimate.urgency.level -ceq 'elevated') 'Second request did not join the FIFO with its estimate.'
    $ticketHash=(Get-FileHash "$inbox\$other.turn.json").Hash
    $retry=(Invoke-McpTestTool $two rdp_submit @{project='example';suite='second';requestId=$other;impact='background';userUrgency='urgent'}).structuredContent
    $normal=(Invoke-McpTestTool $one rdp_status @{jobId=$other;userUrgency='normal';neededBy='2020-01-01T00:00:00Z'}).structuredContent
    $unhinted=(Invoke-McpTestTool $two rdp_status @{jobId=$other}).structuredContent
    Assert-McpQueue ($retry.id -ceq $other -and $retry.position -eq 2 -and $retry.estimate.urgency.reason -ceq 'userUrgent' -and
        $normal.position -eq 2 -and $normal.estimate.urgency.reason -ceq 'userNormal' -and $unhinted.position -eq 2 -and
        $unhinted.estimate.urgency.reason -ceq 'noContext' -and
        (Get-FileHash "$inbox\$other.turn.json").Hash -ceq $ticketHash) 'Hint changed FIFO, ticket or a later reply.'
    'PASS explicit user urgency overrides the estimate for just this call, preserving FIFO and replay'
    $cancel=(Invoke-McpTestTool $two rdp_cancel @{jobId=$other}).structuredContent
    Assert-McpQueue ($cancel.id -ceq $other -and $cancel.state -ceq 'cancelled' -and $cancel.exitCode -eq 125) 'Cancellation did not yield a terminal receipt.'
    'PASS wait timeout retains the first ticket and explicit cancellation removes the second'

    $revoked=[guid]::NewGuid().ToString('N')
    $pending=(Invoke-McpTestTool $one rdp_submit @{project='example';suite='second';requestId=$revoked}).structuredContent
    Assert-McpQueue ($pending.id -ceq $revoked -and $pending.position -eq 2) 'Cancelled ticket still held its slot.'
    $null=& "$lab\Set-AutoApproval.ps1" -Action Revoke -Project example -Suite second -Snapshot $reg.snapshot
    Stop-McpTestClient $one
    $one=$null
    $lock.Dispose()
    $lock=$null
    $done=(Invoke-McpTestTool $two rdp_wait @{jobId=$id;waitSeconds=15}).structuredContent
    $replay=(Invoke-McpTestTool $two rdp_submit $submit).structuredContent
    foreach ($receipt in $done,$replay) {
        Assert-McpQueue ($receipt.id -ceq $id -and $receipt.state -ceq 'passed' -and $receipt.exitCode -eq 0 -and
            $receipt.autoApproved -and $receipt.managed -and $receipt.coordinatorRecovered -and !$receipt.userSid -and !$receipt.approvalId -and !$receipt.jobDirectory) 'Terminal receipt missing, mismatched or unfiltered.'
    }
    $refused=(Invoke-McpTestTool $two rdp_wait @{jobId=$revoked;waitSeconds=15}).structuredContent
    Assert-McpQueue ($refused.id -ceq $revoked -and $refused.state -ceq 'environmentFailed' -and $refused.reason -ceq 'dispatchRejected' -and
        !(Test-Path "$inbox\$revoked.json")) 'Queued job executed after approval was revoked.'
    $again=(Invoke-McpTestTool $two rdp_status @{jobId=$other}).structuredContent
    Assert-McpQueue ($again.state -ceq 'cancelled' -and $again.id -ceq $other) 'Cancelled job was revived.'
    'PASS client disconnect preserves the queue and dispatch rechecks the grant'
    Assert-NoObservation $two $id
    Assert-NoObservation $two $other
    'PASS queued, completed and cancelled jobs cannot return a screenshot, open a viewer or affect dispatch'
    Assert-McpQueue (([IO.File]::ReadAllLines("$lab\dispatch.log") -join ',') -ceq $id) 'Expected one dispatch for the original request only.'
    Assert-McpQueue ((Read-RdpJson "$inbox\$id.dispatch.json").timing.coordinatorRecovered) 'Missing recovered dispatch evidence.'
    'PASS shared terminal result, retry after completion and exactly one dispatch'

    # Hold the legacy lock while two independent clients submit the same group.
    # The session and queue below still point entirely at this fixture.
    $lock=[IO.File]::Open("$lab\external.lock",'OpenOrCreate','ReadWrite','None')
    $one=Start-McpTestClient -InstallRoot $lab
    $group=@{project='example';suites=@('@probe','first','second','first');budgetSeconds=60;requestId=[guid]::NewGuid().ToString('N')}
    $unapproved=Invoke-McpTestTool $one rdp_group $group
    Assert-McpQueue ($unapproved.isError -and $unapproved.structuredContent.reason -ceq 'approvalRequired' -and
        !(Test-Path "$inbox\$($group.requestId).*")) 'Rejected group created a queue ticket or started a probe.'
    $null=& "$lab\Set-AutoApproval.ps1" -Action Grant -Project example -Suite second -Snapshot $reg.snapshot
    $groupId=$group.requestId=[guid]::NewGuid().ToString('N')
    foreach ($server in $one,$two) {
        Send-McpTestMessage $server @{jsonrpc='2.0';id='group';method='tools/call';params=@{name='rdp_group';arguments=$group}}
    }
    foreach ($server in $one,$two) {
        $reply=Read-McpTestReply $server
        $g=$reply.result.structuredContent
        Assert-McpQueue (!$reply.result.isError -and $g.id -ceq $groupId -and $g.state -ceq 'queued' -and
            $g.sequence -gt 0 -and $g.snapshot -ceq $reg.snapshot -and $g.items.Count -eq 4 -and
            !($g.items | Where-Object { $_.id -or $_.dispatched -or $_.state -cne 'pending' })) 'Duplicate group did not preserve a single queued receipt.'
    }
    $groupOwner=(Read-RdpJson "$inbox\$groupId.group.json").owner
    $groupHint=(Invoke-McpTestTool $two rdp_status @{jobId=$groupId;userUrgency='urgent'}).structuredContent
    Assert-McpQueue ($groupHint.estimate.urgency.reason -ceq 'userUrgent' -and $groupHint.state -ceq 'queued') 'Missing explicit urgency on a queued group.'
    $different=$group.Clone();$different.suites=@('@probe','second','first','first')
    $conflict=Invoke-McpTestTool $two rdp_group $different
    $waiting=(Invoke-McpTestTool $two rdp_wait @{jobId=$groupId;waitSeconds=1}).structuredContent
    Assert-McpQueue ($conflict.isError -and $conflict.structuredContent.reason -ceq 'requestConflict' -and
        $waiting.waitExpired -and $waiting.state -ceq 'queued') 'Changed order reused a request ID or local wait cancelled the group.'
    $next=@{project='example';suite='first';requestId=[guid]::NewGuid().ToString('N')}
    $behind=(Invoke-McpTestTool $one rdp_submit $next).structuredContent
    $queue=(Invoke-McpTestTool $two rdp_queue).structuredContent
    Assert-McpQueue ($behind.position -eq 2 -and $queue.count -eq 2 -and $queue.items[0].id -ceq $groupId -and
        $queue.items[0].mode -ceq 'group' -and $queue.items[1].id -ceq $next.requestId) 'A group must occupy one queue slot.'
    $entry="$PSScriptRoot\..\..\skills\rdp-test-runner\scripts\Invoke-RdpTest.ps1"
    $prioritize=@('-NoProfile','-NonInteractive','-File',$entry,'-InstallRoot',$lab,'-Action','prioritize','-JobId')
    $first=& "$PSHOME\pwsh.exe" @prioritize $next.requestId | ConvertFrom-Json
    Assert-McpQueue ($LASTEXITCODE -eq 0 -and $first.items[0].id -ceq $next.requestId -and $first.items[0].prioritized) 'Ordinary run was not moved to the next slot.'
    $selected=& "$PSHOME\pwsh.exe" @prioritize $groupId | ConvertFrom-Json
    Assert-McpQueue ($LASTEXITCODE -eq 0 -and $selected.items[0].id -ceq $groupId -and $selected.items[0].prioritized) 'Queued group was not prioritized as a whole.'
    $repeated=& "$PSHOME\pwsh.exe" @prioritize $next.requestId | ConvertFrom-Json
    $groupPosition=(Invoke-McpTestTool $two rdp_status @{jobId=$groupId}).structuredContent
    $behind=(Invoke-McpTestTool $one rdp_status @{jobId=$next.requestId}).structuredContent
    Assert-McpQueue ($LASTEXITCODE -eq 0 -and $repeated.items[0].id -ceq $groupId -and $groupPosition.position -eq 1 -and
        $groupPosition.prioritized -and $behind.prioritized -and $behind.position -eq 2) 'A replay undid later user instructions or MCP hid the new positions.'
    'PASS explicit local promotion of a queued test and whole group is visible over MCP and replay-safe'
    Stop-McpTestClient $one
    $one=$null
    $lock.Dispose()
    $lock=$null
    $done=(Invoke-McpTestTool $two rdp_wait @{jobId=$groupId;waitSeconds=15}).structuredContent
    $otherDone=(Invoke-McpTestTool $two rdp_wait @{jobId=$next.requestId;waitSeconds=15}).structuredContent
    $replay=(Invoke-McpTestTool $two rdp_group $group).structuredContent
    foreach ($operation in 'rdp_wait','rdp_group') {
        $g=if ($operation -eq 'rdp_wait') { $done } else { $replay }
        $sequence=@($g.items | ForEach-Object { "$($_.mode)/$($_.suite)=$($_.state):$($_.exitCode)" }) -join ','
        Assert-McpQueue ($g.id -ceq $groupId -and $g.state -ceq 'testFailed' -and $g.exitCode -eq 19 -and
            $g.managed -and $g.autoApproved -and $g.snapshot -ceq $reg.snapshot -and $g.items[0].mode -ceq 'probe' -and
            ($g.items.state -join ',') -ceq 'passed,passed,testFailed,passed' -and $g.items[2].processExitCode -eq 19 -and
            ($g.items[1..3].suite -join ',') -ceq 'first,second,first' -and
            !($g.items[1..3] | Where-Object { $_.snapshot -cne $reg.snapshot -or !$_.autoApproved -or $_.session -ne 3 })) "Incomplete group receipt from $operation. Group $($g.state):$($g.exitCode) reason=$($g.reason) stage=$($g.failureStage) message=$($g.message) items=$sequence"
    }
    foreach ($child in $done.items) {
        $receipt=(Invoke-McpTestTool $two rdp_status @{jobId=$child.id}).structuredContent
        Assert-McpQueue ($receipt.id -ceq $child.id -and $receipt.state -ceq $child.state -and
            $receipt.exitCode -eq $child.exitCode -and !$receipt.approvalId -and !$receipt.userSid) 'Child status disagrees with group.'
    }
    $expected=@($id)+$done.items.id+@($next.requestId)
    Assert-McpQueue ($otherDone.state -ceq 'passed' -and
        ([IO.File]::ReadAllLines("$lab\dispatch.log") -join ',') -ceq ($expected -join ',')) 'Group was interrupted, replayed or failed to hand off.'
    'PASS concurrent same-snapshot group, rejected reorder, disconnect, probe, failed middle item, repeated suite and FIFO handoff'

    $broken=[guid]::NewGuid().ToString('N')
    [IO.File]::WriteAllText("$inbox\$broken.group.json",'private-fixture-text')
    $bad=Invoke-McpTestTool $two rdp_wait @{jobId=$broken;waitSeconds=1}
    $detail=$bad.structuredContent
    Assert-McpQueue ($bad.isError -and $detail.id -ceq $broken -and $detail.reason -ceq 'runnerUnavailable' -and
        $detail.failureStage -ceq 'groupReceiptRead' -and ($bad | ConvertTo-Json -Depth 10) -notmatch 'private-fixture-text|rdp-mcp-|ConvertFrom-Json' -and
        ([IO.File]::ReadAllLines("$lab\dispatch.log") -join ',') -ceq ($expected -join ',')) 'Group read failure leaked details, hid the stage or dispatched.'
    'PASS failed MCP group reads return one sanitized failure stage and never dispatch'

    # Two independent registrations stand in for two deployed versions. No
    # project adapter, application code, real WTS query or scheduler is used.
    Write-RdpJson "$lab\fixture\desktop-tests.json" @{version=1;project='candidate';suites=@{measure=$suite}} -Replace
    $candidate=& "$lab\Register-Project.ps1" -Manifest "$lab\fixture\desktop-tests.json" -Submitter $sid | ConvertFrom-Json
    $a=@{project='example';suite='first';snapshot=$reg.snapshot}
    $b=@{project='candidate';suite='measure';snapshot=$candidate.snapshot}
    $pair=@{requestId=[guid]::NewGuid().ToString('N');runs=@($a,$b,$a);budgetSeconds=60}
    $bad=Invoke-McpTestTool $two rdp_compare $pair
    Assert-McpQueue ($bad.isError -and $bad.structuredContent.reason -ceq 'approvalRequired' -and
        !(Test-Path "$inbox\$($pair.requestId).*")) 'Missing second approval took a ticket.'
    $null=& "$lab\Set-AutoApproval.ps1" -Action Grant -Project candidate -Suite measure -Snapshot $candidate.snapshot

    # The next submitter need not know about a stale ticket from another project.
    $lock=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    foreach ($fault in 'originLogon','digest','secondLoss','normal') {
        $submit.requestId=$key=[guid]::NewGuid().ToString('N')
        $pending=(Invoke-McpTestTool $two rdp_submit $submit).structuredContent
        Assert-McpQueue ($pending.state -ceq 'queued') 'The synthetic lock did not hold the managed test.'
        $missing=Read-RdpJson "$inbox\$key.turn.json"
        $missing.owner.start=1
        switch ($fault) {
            originLogon { $missing.recovery.originLogon='99' }
            digest { $missing.request.ownerToken=[guid]::NewGuid().ToString('N') }
            secondLoss { $missing.recovery.attempts=1 }
        }
        Write-RdpJson "$inbox\$key.turn.json" $missing -Replace
        if ($fault -eq 'normal') { break }
        $denied=(Invoke-McpTestTool $two rdp_submit $submit).structuredContent
        Assert-McpQueue ($denied.reason -ceq 'coordinatorStopped' -and !(Test-Path "$inbox\$key.json")) "Unexpected recovery after $fault."
    }
    $nextId=[guid]::NewGuid().ToString('N')
    $follower=(Invoke-McpTestTool $two rdp_submit @{project='candidate';suite='measure';requestId=$nextId}).structuredContent
    Assert-McpQueue ($follower.position -eq 2) 'A new project bypassed the interrupted job.'
    $owner=(Read-RdpJson "$inbox\$nextId.turn.json").owner
    $lock.Dispose()
    $lock=$null
    $first=(Invoke-McpTestTool $two rdp_wait @{jobId=$key;waitSeconds=15}).structuredContent
    $second=(Invoke-McpTestTool $two rdp_wait @{jobId=$nextId;waitSeconds=15}).structuredContent
    Assert-McpQueue ($first.state -ceq 'passed' -and $second.state -ceq 'passed' -and
        (Read-RdpJson "$inbox\$key.dispatch.json").timing.coordinatorRecovered -and
        ([IO.File]::ReadAllLines("$lab\dispatch.log")[-2..-1] -join ',') -ceq "$key,$nextId") 'Cross-project FIFO recovery stalled or changed order.'
    'PASS the next project resumes a valid orphan but refuses a changed origin, modified request or second loss'

    $submitted=Invoke-McpTestTool $two rdp_compare $pair
    Assert-McpQueue (!$submitted.isError -and $submitted.structuredContent.comparison) "Generic comparison submission failed: $($submitted.structuredContent.reason)"
    $paired=(Invoke-McpTestTool $two rdp_wait @{jobId=$pair.requestId;waitSeconds=20}).structuredContent
    Assert-McpQueue ($paired.state -ceq 'passed' -and $paired.items.Count -eq 4 -and $paired.items[0].mode -eq 'probe' -and
        ($paired.items[1..3].project -join ',') -ceq 'example,candidate,example' -and
        ($paired.items[1..3].snapshot -join ',') -ceq ($pair.runs.snapshot -join ',')) 'Generic comparison did not preserve separate snapshots.'
    'PASS generic MCP comparison binds each deployment and runs a probe and A/B/A with separate receipts'

    $base=@{name='baseline';project='example';snapshot=$reg.snapshot;suites=@('first')}
    $middle=@{name='other';project='candidate';snapshot=$candidate.snapshot;suites=@('measure')}
    $again=@{name='verify';reuse='baseline';suites=@('second','first');onFailure='stop'}
    $last=@{name='finish';reuse='other';suites=@('measure')}
    $plan=@{requestId=[guid]::NewGuid().ToString('N');stages=@($base,$middle,$again,$last);budgetSeconds=60}
    $again.suites=@('blocked')
    $refused=Invoke-McpTestTool $two rdp_compare $plan
    Assert-McpQueue ($refused.isError -and $refused.structuredContent.reason -ceq 'approvalRequired' -and
        !(Test-Path "$inbox\$($plan.requestId).*")) 'A deployment reference inherited a suite grant.'
    $again.suites=@('second','first')
    $ordered=Invoke-McpTestTool $two rdp_compare $plan
    Assert-McpQueue (!$ordered.isError -and $ordered.structuredContent.staged) "Stage submission failed: $($ordered.structuredContent.reason)"
    $completed=(Invoke-McpTestTool $two rdp_wait @{jobId=$plan.requestId;waitSeconds=20}).structuredContent
    $againRun=(Invoke-McpTestTool $two rdp_compare $plan).structuredContent
    Assert-McpQueue ($completed.state -ceq 'testFailed' -and $completed.exitCode -eq 19 -and
        $completed.reason -ceq 'stageFailed' -and ($completed.items.state -join ',') -ceq 'passed,passed,passed,testFailed,passed,skipped' -and
        ($completed.items[1..5].stage -join ',') -ceq 'baseline,other,verify,verify,finish' -and
        $completed.items[3].reuse -ceq 'baseline' -and !$completed.items[5].deploymentVerified -and
        !($completed.items[1..4] | Where-Object { !$_.deploymentVerified -or $_.deploymentId }) -and
        ($againRun.items.id -join ',') -ceq ($completed.items.id -join ',')) "Stage stop/replay failed: $($completed.state) $($completed.reason)"
    $again.onFailure='continue'
    $conflict=Invoke-McpTestTool $two rdp_compare $plan
    Assert-McpQueue ($conflict.isError -and $conflict.structuredContent.reason -ceq 'requestConflict') 'Changed stage policy reused the same ID.'
    $plan.requestId=[guid]::NewGuid().ToString('N')
    $null=Invoke-McpTestTool $two rdp_compare $plan
    $continued=(Invoke-McpTestTool $two rdp_wait @{jobId=$plan.requestId;waitSeconds=20}).structuredContent
    Assert-McpQueue ($continued.state -ceq 'testFailed' -and $continued.exitCode -eq 19 -and
        $continued.items[-1].state -ceq 'passed' -and $continued.items[-1].deploymentVerified) 'Continue lost the assertion failure or skipped the last stage.'
    'PASS approved custom stages pin deployments, isolate suite grants, stop or continue at boundaries and replay once'

    # A newly registered identical tree has a different deployment identity.
    # Change only the fixture while it is waiting, never a real registration.
    $lock=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    $plan.requestId=[guid]::NewGuid().ToString('N')
    $pending=(Invoke-McpTestTool $two rdp_compare $plan).structuredContent
    Assert-McpQueue ($pending.state -ceq 'queued') 'Stage admission was not held by the shared lock.'
    $groupOwner=(Read-RdpJson "$inbox\$($plan.requestId).group.json").owner
    $previous=[IO.File]::ReadAllText("$lab\dispatch.log")
    $otherReg=& "$lab\Register-Project.ps1" -Manifest "$lab\fixture\desktop-tests.json" -Submitter $sid -Replace | ConvertFrom-Json
    Assert-McpQueue ($otherReg.snapshot -ceq $candidate.snapshot -and $otherReg.snapshotRoot -cne $candidate.snapshotRoot) 'Failed to replace idle deployment.'
    $lock.Dispose()
    $lock=$null
    $drift=(Invoke-McpTestTool $two rdp_wait @{jobId=$plan.requestId;waitSeconds=15}).structuredContent
    Assert-McpQueue ($drift.state -ceq 'environmentFailed' -and $drift.reason -ceq 'deploymentChanged' -and
        !($drift.items|Where-Object dispatched) -and [IO.File]::ReadAllText("$lab\dispatch.log") -ceq $previous) 'Replacement reached probe or dispatched a changed deployment.'
    'PASS registration replacement while waiting is rejected before the probe, even for identical bytes'

    $check=@{project='example';suite='first';sessionId=3}
    $bad=Invoke-McpTestTool $two rdp_preflight $check
    Assert-McpQueue ($bad.isError -and $bad.structuredContent.reason -ceq 'externalSessionUnavailable') 'Accepted a managed desktop as external.'
    [IO.File]::WriteAllText("$lab\manual",'101')
    $info=(Invoke-McpTestTool $two rdp_preflight $check).structuredContent
    Assert-McpQueue ($info.authorizationRequired -and $info.snapshot -ceq $reg.snapshot -and $info.session -eq 3) 'External preflight lost target.'
    $manual=$check.Clone()
    $manual.requestId=[guid]::NewGuid().ToString('N')
    $manual.snapshot=$reg.snapshot
    $reqId=$manual.requestId
    $view=@{jobId=$reqId}
    foreach ($action in 'rdp_preview','rdp_submit_external') {
        $data=if ($action -eq 'rdp_preview') {$view} else {$manual}
        $bad=Invoke-McpTestTool $two $action $data
        Assert-McpQueue ($bad.isError -and $bad.structuredContent.reason -ceq 'approvalRequired' -and
            !(Test-Path "$inbox\$reqId.*") -and !(Test-Path "$lab\registry\external.$reqId.*")) 'Managed approval or preview authorized external execution.'
    }
    $permit=& "$PSHOME\pwsh.exe" -NoProfile -NonInteractive -File $entry -InstallRoot $lab -Action authorizeExternal -Project example -Suite first -SessionId 3 -Snapshot $reg.snapshot -RequestId $reqId | ConvertFrom-Json
    Assert-McpQueue ($LASTEXITCODE -eq 0 -and $permit.canSubmit) 'Could not authorize exact local request.'
    $digest=(Get-FileHash "$lab\registry\external.$reqId.permit").Hash
    $selected=(Invoke-McpTestTool $two rdp_preview $view).structuredContent
    Assert-McpQueue ($selected.phase -ceq 'authorized' -and $selected.canSubmit -and !$selected.uacRequested -and
        !(Test-Path "$inbox\$reqId.*") -and $digest -ceq (Get-FileHash "$lab\registry\external.$reqId.permit").Hash) 'Preview changed the scope or joined the FIFO.'
    $swap=$manual.Clone();$swap.suite='second'
    $bad=Invoke-McpTestTool $two rdp_submit_external $swap
    Assert-McpQueue ($bad.isError -and $bad.structuredContent.reason -eq 'requestConflict') 'Reused a decision for another suite.'
    [IO.File]::WriteAllText("$lab\manual",'102')
    $bad=Invoke-McpTestTool $two rdp_submit_external $manual
    Assert-McpQueue ($bad.isError -and $bad.structuredContent.reason -eq 'bindingChanged' -and !(Test-Path "$inbox\$reqId.*")) 'Reused a decision after a new login.'
    [IO.File]::WriteAllText("$lab\manual",'101')
    $sent=Invoke-McpTestTool $two rdp_submit_external $manual
    $same=Invoke-McpTestTool $two rdp_submit_external $manual
    $preview=(Invoke-McpTestTool $two rdp_preview $view).structuredContent
    Assert-McpQueue (!$sent.isError -and !$same.isError -and $same.structuredContent.id -ceq $reqId -and
        $preview.phase -ceq 'submitted' -and !$preview.canSubmit -and
        @([IO.File]::ReadAllLines("$lab\dispatch.log")|Where-Object {$_ -eq $reqId}).Count -eq 1) "Lost the one-use decision: $($sent.structuredContent.reason)"
    'PASS external preflight, read-only preview, exact single-use dispatch, logon drift and replay'
    # The dual-lane CLI can add a dispatch reserve to an authorized external turn.
    # A duplicate with another reserve must neither change the binding nor consume it again.
    $budgetId=[guid]::NewGuid().ToString('N')
    $budgetPermit=& "$PSHOME\pwsh.exe" -NoProfile -NonInteractive -File $entry -InstallRoot $lab -Action authorizeExternal -Project example -Suite first -SessionId 3 -Snapshot $reg.snapshot -RequestId $budgetId | ConvertFrom-Json
    Assert-McpQueue ($LASTEXITCODE -eq 0 -and $budgetPermit.canSubmit) 'Missing external decision for the budget fixture.'
    $command=@('-NoProfile','-NonInteractive','-File',"$lab\rdp-test.ps1",'submitexternal','--project','example','--suite','first',
        '--session','3','--snapshot',$reg.snapshot,'--request-id',$budgetId,'--start-reserve-mib')
    $null=& "$PSHOME\pwsh.exe" @command '1' 2>$null
    Assert-McpQueue ($LASTEXITCODE -ne 0 -and [IO.File]::Exists("$lab\registry\external.$budgetId.permit")) 'Invalid budget consumed the decision.'
    foreach($attempt in 1..2){
        $answer=& "$PSHOME\pwsh.exe" @command '6144' | ConvertFrom-Json
        Assert-McpQueue ($LASTEXITCODE -eq 0 -and $answer.id -ceq $budgetId) "Failed external admission on attempt $attempt."
    }
    $null=& "$PSHOME\pwsh.exe" @command '3328' 2>$null
    Assert-McpQueue ($LASTEXITCODE -ne 0 -and (Read-RdpJson "$inbox\$budgetId.json").startReserveMiB -eq 6144 -and
        @([IO.File]::ReadAllLines("$lab\dispatch.log")|Where-Object {$_ -eq $budgetId}).Count -eq 1) 'External reserve or duplicate dispatch mismatch.'
    'PASS external decision survives invalid reserve and binds a single dispatch to the agreed budget'
    $expiredId=[guid]::NewGuid().ToString('N')
    $expired=Read-RdpJson "$lab\registry\external.$reqId.permit.used"
    $expired.id=$expiredId
    $past=[DateTimeOffset]::UtcNow.AddMinutes(-6)
    $expired.issuedAt=$past.ToString('o')
    $expired.expiresAt=$past.AddMinutes(5).ToString('o')
    Write-RdpJson "$lab\registry\external.$expiredId.permit" $expired
    $manual.requestId=$expiredId
    $declined=(Invoke-McpTestTool $two rdp_preview @{jobId=$expiredId}).structuredContent
    $bad=Invoke-McpTestTool $two rdp_submit_external $manual
    Assert-McpQueue (!$declined.canSubmit -and $declined.phase -ceq 'expired' -and $bad.isError -and
        $bad.structuredContent.reason -ceq 'approvalExpired' -and !(Test-Path "$inbox\$expiredId.*")) 'Expired permission started an external job.'
    'PASS expired permissions cannot enter the queue'
    # Complete the flat installation for the opt-in path. An existing client
    # and a fresh one use the same Skill and fake native scheduler.
    foreach($name in 'Admission.ps1','Channels.ps1','Invoke-BackgroundTest.ps1','Invoke-NativeHandoff.ps1',
        'LaneStore.cs','RdpLane.ps1','Routing.ps1','SandboxPump.ps1','Sandbox.ps1','Archive.ps1','Recovery.ps1'){
        [IO.File]::Copy("$root\$name","$lab\$name")
    }
    [IO.File]::AppendAllText("$lab\Admission.ps1",[Environment]::NewLine + @'
function Get-HostSample {Get-RdpCapacitySample}
function Get-SandboxPeer {'idle'}
'@)
    $routed=[guid]::NewGuid().ToString('N')
    $decision=& "$PSHOME\pwsh.exe" -NoProfile -NonInteractive -File $entry -InstallRoot $lab -Action authorizeExternal -Project example -Suite first -SessionId 3 -Snapshot $reg.snapshot -RequestId $routed |ConvertFrom-Json
    Assert-McpQueue ($decision.canSubmit -and $LASTEXITCODE -eq 0) 'Missing routed decision.'
    $routable=@{project='example';suite='first';sessionId=3;snapshot=$reg.snapshot;requestId=$routed;channel='rdp';load='normal'}
    $sent=Invoke-McpTestTool $two rdp_submit_external $routable
    Assert-McpQueue (!$sent.isError -and $sent.structuredContent.channel -ceq 'rdp' -and
        $sent.structuredContent.budget.requiredMiB -eq 4096) "Missing routed submission. $($sent.structuredContent|ConvertTo-Json -Compress)"
    $one=Start-McpTestClient -InstallRoot $lab
    $again=Invoke-McpTestTool $one rdp_submit_external $routable
    $bound=Read-RdpJson "$inbox\$routed.json"
    Assert-McpQueue (!$again.isError -and $again.structuredContent.id -ceq $routed -and
        $bound.startCapacity.requiredMiB -eq 4096 -and $bound.startCapacity.freeMiB -eq 6144 -and
        @([IO.File]::ReadAllLines("$lab\dispatch.log")|Where-Object {$_ -eq $routed}).Count -eq 1) 'Routed native lease lost the receipt or dispatched twice.'
    'PASS routed external handoff, native capacity and single-use dispatch across clients'

    $source="$lab\script source"
    [void][IO.Directory]::CreateDirectory($source)
    [IO.File]::WriteAllText("$source\Check.ps1",'throw "Do not execute during review"')
    [IO.File]::WriteAllText("$source\Admin.ps1","#requires -RunAsAdministrator")
    $definition=@{executable='Check.ps1';workingDirectory='.';arguments=@('fixed');timeoutSeconds=10}
    Write-RdpJson "$source\desktop-tests.json" @{version=1;project='scripts';suites=@{
        ordinary=$definition;admin=@{executable='Admin.ps1';timeoutSeconds=10;workingDirectory='.'}
        interactive=($definition+@{requiresInteraction=$true})
    }}
    $scripts=& "$lab\Register-Project.ps1" -Manifest "$source\desktop-tests.json" -Submitter $sid | ConvertFrom-Json
    foreach ($case in @(
        @{suite='ordinary';session=3;review=$true},@{suite='interactive';session=3;review=$false},
        @{suite='ordinary';session=1;reason='externalSessionUnavailable'},@{suite='admin';session=3;reason='unsupportedSuite'}
    )) {
        $target=@{project='scripts';suite=$case.suite;sessionId=$case.session}
        $pf=Invoke-McpTestTool $one rdp_preflight $target
        $plan=Invoke-McpTestTool $two rdp_plan ($target+@{channel='rdp';snapshot=$scripts.snapshot})
        $p=$plan.structuredContent
        if ($case.reason) {
            Assert-McpQueue ($plan.isError -and $pf.isError -and $p.state -ceq 'blocked' -and !$p.budget -and
                $p.reason -ceq $case.reason -and $pf.structuredContent.reason -ceq $case.reason) "Plan mismatch: $($case.reason)"
        } else {
            Assert-McpQueue (!$plan.isError -and !$pf.isError -and $p.state -ceq 'planned' -and $p.requiresExternalDecision -and
                !$p.admitted -and $p.context.RdpAvailable -and $p.context.externalSession -eq 3 -and $p.budget.allowed -and
                $pf.structuredContent.authorizationRequired -and $pf.structuredContent.scriptReviewRequired -eq $case.review -and
                $p.scriptReviewRequired -eq $case.review) "Plan and preflight disagree: $($p|ConvertTo-Json -Compress)"
        }
    }
    $dep="$lab\local dependency"
    [IO.File]::WriteAllText($dep,'reviewed')
    $scope=@{Project='scripts';Suite='ordinary';Snapshot=$scripts.snapshot}
    $details=& "$lab\Set-AutoApproval.ps1" -Action ReviewScript @scope -ScriptDependency $dep | ConvertFrom-Json
    $key=[guid]::NewGuid().ToString('N')
    $local=@('-NoProfile','-NonInteractive','-File',$entry,'-InstallRoot',$lab,'-Action','authorizeExternal',
        '-Project','scripts','-Suite','ordinary','-Snapshot',$scripts.snapshot,'-SessionId','3','-RequestId',$key)
    $review=@('-ScriptReview',$details.reviewHash,'-ScriptDependency',$dep)
    foreach ($attempt in @($local,($local+@('-ScriptReview',$details.reviewHash)),($local+$review+@('-CleanupDescription','Stop app')))) {
        $null=& "$PSHOME\pwsh.exe" @attempt 2>&1
        Assert-McpQueue ($LASTEXITCODE -ne 0 -and !(Test-Path "$lab\registry\external.$key.*")) 'Accepted an incomplete or extended script decision.'
    }
    $issued=& "$PSHOME\pwsh.exe" @local @review | ConvertFrom-Json
    Assert-McpQueue ($LASTEXITCODE -eq 0 -and $issued.scriptReviewed -and $issued.canSubmit) 'Exact script review rejected.'
    $request=@{project='scripts';suite='ordinary';snapshot=$scripts.snapshot;sessionId=3;channel='rdp';requestId=$key}
    [IO.File]::WriteAllText($dep,'changed')
    $preview=(Invoke-McpTestTool $one rdp_preview @{jobId=$key}).structuredContent
    $refused=Invoke-McpTestTool $two rdp_submit_external $request
    Assert-McpQueue ($preview.phase -ceq 'changed' -and !$preview.canSubmit -and $refused.isError -and
        ![IO.File]::Exists("$inbox\$key.json")) 'Stale dependency dispatched.'
    [IO.File]::WriteAllText($dep,'reviewed')
    $preview=(Invoke-McpTestTool $two rdp_preview @{jobId=$key}).structuredContent
    Assert-McpQueue ($preview.scriptReviewed -and $preview.canSubmit -and !$preview.cleanupApps -and
        ($preview|ConvertTo-Json -Compress) -notmatch 'reviewHash|dependencies|local dependency') 'Unsafe script preview.'
    $sent=Invoke-McpTestTool $two rdp_submit_external $request
    $again=Invoke-McpTestTool $one rdp_submit_external $request
    $bound=Read-RdpJson "$inbox\$key.json"
    $inspect=(Invoke-McpTestTool $two rdp_inspect @{project='scripts';suite='ordinary'}).structuredContent
    Assert-McpQueue (!$sent.isError -and !$again.isError -and $bound.externalScriptReview.reviewHash -ceq $details.reviewHash -and
        !$bound.requireAutoApproval -and !$bound.approvalId -and !$bound.managed -and !$inspect.autoApproval.approved -and
        $inspect.autoApproval.reason -ceq 'unverifiedPermissions' -and
        @([IO.File]::ReadAllLines("$lab\dispatch.log")|Where-Object {$_ -eq $key}).Count -eq 1) 'Replay, missing binding or implicit grant.'
    'PASS matching external plans, local script review, dependency drift and exactly one limited external dispatch'
    # Consumption is final even if the dependency changes before the FIFO reaches this request.
    $lock=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    $key=[guid]::NewGuid().ToString('N')
    $request.requestId=$key
    $local[-1]=$key
    $issued=& "$PSHOME\pwsh.exe" @local @review | ConvertFrom-Json
    $waiting=Invoke-McpTestTool $one rdp_submit_external $request
    Assert-McpQueue ($issued.canSubmit -and $waiting.structuredContent.state -ceq 'queued') 'Expected a queued reviewed external script.'
    [IO.File]::WriteAllText($dep,'changed while queued')
    $lock.Dispose()
    $lock=$null
    $drift=(Invoke-McpTestTool $two rdp_wait @{jobId=$key;waitSeconds=15}).structuredContent
    $used=(Invoke-McpTestTool $one rdp_preview @{jobId=$key}).structuredContent
    Assert-McpQueue ($drift.state -ceq 'environmentFailed' -and $drift.reason -ceq 'scriptReviewChanged' -and
        !$used.canSubmit -and $used.phase -ceq 'submitted' -and [IO.File]::ReadAllLines("$lab\dispatch.log") -notcontains $key) 'Drift dispatched or revived a consumed permission.'
    'PASS queued script dependency change consumes the decision without starting a worker'
} finally {
    if ($lock) { $lock.Dispose() }
    try { Stop-McpTestClient $one } finally { Stop-McpTestClient $two }
    foreach ($owner in $owner,$groupOwner) {
        if (!$owner) { continue }
        $process=Get-Process -Id $owner.pid -ErrorAction SilentlyContinue
        if ($process -and $process.StartTime.ToUniversalTime().Ticks -eq $owner.start -and !$process.WaitForExit(5000)) {
            throw "Coordinator still running. Preserving $lab."
        }
    }
    if ($stop) { $stop.Dispose() }
    if ($refresh) { $refresh.Dispose() }
    $resolved=(Get-Item -LiteralPath $lab).FullName
    if ([IO.Path]::GetDirectoryName($resolved) -ieq $parent -and [IO.Path]::GetFileName($resolved) -ceq $leaf) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
