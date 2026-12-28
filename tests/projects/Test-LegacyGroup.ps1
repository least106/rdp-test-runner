#requires -Version 7.6
# Use the real FIFO, bindings, shared file lock and synchronous script calls.
# The scheduled task, linked checkout and managed session are private fakes.
$ErrorActionPreference='Stop'
$source=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$source\Common.ps1"
. "$source\Session.ps1"
. "$source\Queue.ps1"
. "$source\Group.ps1"
. "$source\LegacyGroup.ps1"
$token=[guid]::NewGuid().ToString('N')
Set-Item Function:Enter-RdpLocalTurn ([scriptblock]::Create(
    (Get-Command Enter-RdpLocalTurn).Definition.Replace('Local\RdpTestRunner.QueueActive',"Local\$token.active")))
$sid='S-1-5-21-100-200-300-400'
$lab=[IO.Directory]::CreateTempSubdirectory("legacy-$token-").FullName
$inbox="$lab\inbox\$sid"
$config=[pscustomobject]@{stateRoot=$lab;targetSid=$sid;submitterSids=@($sid);sharedLockFile="$lab\.jobs\dispatch.lock"}
$identity=[pscustomobject]@{UserSid=$sid;Session=1;Elevated=$false}
$pre='a'*32
$demand='b'*32
$shell=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PowerShell\7\pwsh.exe'
function Confirm-Test($Value,$Message) { if (!$Value) { throw $Message } }
function Confirm-Rejected([scriptblock]$Call) {
    try { $null=& $Call } catch { return }
    throw 'Unsafe or conflicting request was accepted.'
}
function Enter-RdpLifecycle {
    if ($case.locked) { throw 'Nested gate.' }
    $case.locked=$true
    $true
}
function Exit-RdpLifecycle {
    if (!$case.locked) { throw 'Unexpected gate release.' }
    $case.locked=$false
}
function Get-IsolatedConsoleSessionId { 1 }
function Get-RdpDesktopInfo { [pscustomobject]@{childSessionId=12;managed=$false;lifecycle='external'} }
function Get-IsolatedTestSessions {
    [pscustomobject]@{Id=12;UserSid=$sid;Account='lab\test';UserName='test';Protocol=2;State=0;Error=''}
}
function Get-RdpHostPath { $lab }
function Get-RdpLiveHost {
    $key=if ($case.name -eq 'reconnect' -and $case.calls) { 'f'*32 } else { $token }
    [pscustomobject]@{session=3;token=$key}
}
function Get-RdpGroupTarget {
    $case.selected++
    if ($case.name -eq 'external') { throw 'Managed test desktop unavailable.' }
    Get-RdpLiveHost
}
function Get-RdpTask { 'runner' }
function Test-RdpTaskBusy($Task) {
    if ($Task -eq 'runner') { return $false }
    if ($case.name -eq 'busy' -and $case.calls -eq 1 -and !$case.rechecked) {
        $case.rechecked=$true
        return $true
    }
    $case.busy
}
function New-Object([string]$ComObject) {
    if ($ComObject -cne 'Schedule.Service') { throw 'Unexpected COM request.' }
    $stub=[pscustomobject]@{}
    $stub|Add-Member ScriptMethod Connect {}
    $stub|Add-Member ScriptMethod GetFolder { $this }
    $stub|Add-Member ScriptMethod GetTask {
        param($name)
        if ($name -cne 'FrameRai-IsolatedTests') { throw 'Unexpected task.' }
        $fakeTask
    }
    $stub
}
$actions=[pscustomobject]@{Count=1}
$actions|Add-Member ScriptMethod Item {
    [pscustomobject]@{Type=0;Path=$shell;WorkingDirectory=$lab
        Arguments=('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$lab+'\Run-RemoteJob.ps1"')}
}
$fakeTask=[pscustomobject]@{Enabled=$true;Definition=@{Settings=@{AllowDemandStart=$true}
    Principal=@{RunLevel=0;LogonType=3};Actions=$actions}}

# Match the existing dispatcher's nested script, session assignment and exit.
$dispatcher=@'
param($Mode,$SessionId,[ValidateRange(10,7200)]$TimeoutSeconds)
$taskId=[guid]::NewGuid().ToString('N')
if ($case.name -eq 'repeatId' -and $case.calls) { $taskId=$RdpLegacyBatch.group.items[0].id }
$slot=& {
    $project=if ($case.name -eq 'foreignProject') { 'foreign' } else { 'framerai' }
    $ticket=Enter-RdpLocalTurn $config $identity $taskId 'legacy' $project $Mode 'FrameRai-IsolatedTests'
    $ticket|Add-Member NoteProperty session $SessionId
    $ticket
}
$lock=$null
try {
    $lock=[IO.File]::Open($config.sharedLockFile,'Open','ReadWrite','Read')
    $request=[pscustomobject]@{id=$taskId;mode=$Mode;originSessionId=1;targetSessionId=$SessionId
        targetUserSid=$sid;sequence=$slot.sequence;queuedAt=$slot.queuedAt}
    switch ($case.name) {
        'wrongSession' { $request.targetSessionId=1 }
        'wrongTicket' { $request.sequence++ }
        'expired' { $RdpLegacyBatch.deadline=[DateTimeOffset]::UtcNow.AddSeconds(-1) }
        'revoked' { if ($case.calls -eq 1) { [IO.File]::Delete($permitFile) } }
        'replaced' {
            if ($case.calls -eq 1) {
                $other=Read-RdpJson $permitFile
                $other.grantId=[guid]::NewGuid().ToString('N')
                Write-RdpJson $permitFile $other -Replace
            }
        }
        'stolen' {
            $ticketFile="$inbox\$($slot.groupId).turn.json"
            $ticket=Read-RdpJson $ticketFile
            $ticket.originSessionId=99
            Write-RdpJson $ticketFile $ticket -Replace
        }
    }
    Set-RdpLegacyGroupRequest $slot $request
    $rc=Write-FakeReceipt $request
    Write-Host 'Unstructured legacy output'
    exit $rc
} finally {
    if ($lock) { $lock.Dispose() }
    Exit-RdpLocalTurn $slot
}
'@
function Write-FakeReceipt($Request) {
    $case.calls++
    $id=$Request.id
    $tickets=@(Get-RdpTurns $config $identity $inbox)
    $rows=@(Get-RdpQueueView $inbox $tickets)
    Confirm-Test ($rows.Count -eq 1 -and $rows[0].id -ceq $case.id -and $rows[0].mode -ceq 'group' -and
        $rows[0].state -ceq 'running' -and $rows[0].sequence -eq $Request.sequence) 'Lost single FIFO ticket.'
    $dir="$lab\.jobs\$id"
    [void][IO.Directory]::CreateDirectory($dir)
    $now=[DateTimeOffset]::UtcNow.ToString('o')
    $start=@{id=$id;mode=$Request.mode;session=3;userSid=$sid;workerShell=$shell;workerPowerShell='7.6.11'
        protocol=2;adminToken=$false;originSessionId=1;started=$now}
    $result=@{id=$id;mode=$Request.mode;session=3;userSid=$sid;workerShell=$shell;workerPowerShell='7.6.11'
        exitCode=0;finished=$now}
    if ($Request.mode -ceq 'Probe') {
        switch ($case.name) {
            'probeFailed' { $result.exitCode=7 }
            'pause' { Write-RdpJson "$inbox\queue.pause.json" @{} }
            'late' { $result.finished=([DateTimeOffset]$Request.groupDeadlineUtc).AddMilliseconds(1).ToString('o') }
            'short' { $RdpLegacyBatch.deadline=[DateTimeOffset]::UtcNow.AddSeconds(9) }
            'manifestChanged' {
                [IO.File]::AppendAllText("$lab\.deps\reimport-monitor-snapshots\$pre\snapshot.json",' ')
            }
            'deploymentChanged' { [IO.File]::AppendAllText("$lab\scripts\Group-MixedTimeline.ps1",' ') }
        }
        Write-RdpJson "$dir\probe.json" @{id=$id;session=3;protocol=2;userSid=$sid;inputDesktop='Default';testRootWritable=$true}
    } else {
        $out="$dir\.deps\reimport-monitor-results\$id"
        [void][IO.Directory]::CreateDirectory($out)
        $report=@{job=$id;session=3;protocol=2;sid=$sid;status='passed';steps=@(@{exitCode=0})
            snapshot="$lab\.deps\reimport-monitor-snapshots\$($Request.groupSnapshot)";manifestHash=$Request.groupManifestHash}
        if ($Request.groupRole -ceq 'prebuilt') {
            switch ($case.name) {
                'assertion' { $report.status='failed'; $report.steps[0].exitCode=8; $result.exitCode=8 }
                'workerSid' { $result.userSid='other' }
                'workerId' { $result.id='e'*32 }
                'workerAdmin' { $start.adminToken=$true }
                'workerSession' { $start.session=1 }
                'workerVersion' { $start.workerPowerShell='5.1' }
                'reportJob' { $report.job='c'*32 }
                'reportSnapshot' { $report.snapshot=$lab }
                'reportHash' { $report.manifestHash='b'*64 }
                'failedStep' { $report.steps[0].exitCode=1 }
                'reqDeadline' { $Request.groupDeadlineUtc=$now }
                'reqGroup' { $Request.groupId='c'*32 }
                'reqSnapshot' { $Request.groupSnapshot=$demand }
            }
        }
        Write-RdpJson "$out\job.json" $report
    }
    Write-RdpJson "$dir\request.json" $Request
    Write-RdpJson "$dir\started.json" $start
    if ($case.name -eq 'timeoutBusy' -and $case.calls -eq 2) {
        # The legacy CLI timed out. Its worker still owns the desktop.
        $case.busy=$true
        $RdpLegacyBatch.deadline=[DateTimeOffset]::UtcNow.AddSeconds(-1)
        return 1
    }
    Write-RdpJson "$dir\result.json" $result
    $result.exitCode
}
function Set-FakeSnapshot($Id,$Prepare,$Pairs=1) {
    $dir="$lab\.deps\reimport-monitor-snapshots\$Id"
    [void][IO.Directory]::CreateDirectory("$dir\fixture")
    $opts=@{helper=$true;reuse=$true;fast=$true;pressure=$true;pairs=$Pairs}
    if ($Prepare) { $opts.prepareScale=$true }
    Write-RdpJson "$dir\fixture\real.json" $opts -Replace:([IO.File]::Exists("$dir\fixture\real.json"))
    $files=@{'fixture/real.json'=(Get-FileHash "$dir\fixture\real.json").Hash;'worker'='a'*64}
    Write-RdpJson "$dir\snapshot.json" @{snapshot=$dir;git='1'*40;files=$files} -Replace:([IO.File]::Exists("$dir\snapshot.json"))
}
function Invoke-Scenario($Name) {
    $case=@{name=$Name;calls=0;selected=0;id=[guid]::NewGuid().ToString('N');locked=$false;busy=$false}
    try { $g=Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 30 $case.id }
    finally { [IO.File]::Delete("$inbox\queue.pause.json") }
    Confirm-Test (!$case.locked -and $case.selected -eq 1) "Lock or session leak in $Name"
    Confirm-Test ($g.id -ceq $case.id -and $g.items.Count -eq 3 -and $case.calls -eq @($g.items|Where-Object dispatched).Count) "Unexpected dispatch count in $Name"
    if ($Name -eq 'busy') { Confirm-Test $case.rechecked 'Did not wait for the previous worker.' }
    if ($Name -eq 'stolen') {
        $held=Read-RdpJson "$inbox\$($g.id).turn.json"
        Confirm-Test ($held.originSessionId -eq 99 -and [IO.File]::Exists("$inbox\$($g.id).local")) 'Released a replaced turn.'
        [RdpTest.QueueStore]::Retire($inbox,$g.id,$true)
    }
    if ($Name -eq 'timeoutBusy') {
        $left=@(Get-RdpTurns $config $identity $inbox)
        Confirm-Test ($left.Count -eq 1 -and $left[0].id -ceq $g.id -and $left[0].queueTicket.Local -and
            $left[0].owner.pid -eq 0) 'Timed-out worker lost its reservation.'
        $case.busy=$false
        Confirm-Test (@(Get-RdpTurns $config $identity $inbox).Count -eq 0) 'Completed worker blocked the next turn.'
    }
    Confirm-Test (![IO.File]::Exists("$inbox\$($g.id).turn.json") -and ![IO.File]::Exists("$inbox\$($g.id).local")) "Leaked group ticket in $Name"
    $g
}
try {
    foreach ($dir in $inbox,"$lab\.jobs","$lab\scripts","$lab\jobs") { [void][IO.Directory]::CreateDirectory($dir) }
    [IO.File]::WriteAllText($config.sharedLockFile,'')
    [IO.File]::WriteAllText("$lab\Invoke-Tests.ps1",$dispatcher)
    $installed=@{}
    foreach ($file in 'Invoke-IsolatedTests.ps1','Run-IsolatedTestJob.ps1','Group-MixedTimeline.ps1','Resolve-Comparison.ps1','Test-Session.ps1') {
        [IO.File]::WriteAllText("$lab\scripts\$file",'# RdpLinkedGroupV1')
        $installed[$file]=(Get-FileHash "$lab\scripts\$file").Hash
    }
    [IO.File]::WriteAllText("$lab\Run-RemoteJob.ps1",'# Stub')
    Write-RdpJson "$lab\.jobs\RdpLinkedGroupV1.json" @{version=1;installed=$installed}
    Set-FakeSnapshot $pre $true
    Set-FakeSnapshot $demand $false
    $g=Invoke-Scenario 'external'
    $saved=Get-RdpGroupStatus $config $identity $inbox $g.id
    Confirm-Test ($g.state -ceq 'environmentFailed' -and $g.reason -ceq 'desktopUnavailable' -and $null -eq $g.session -and
        $g.exitCode -eq 1 -and $g.desktopBlocker.session -eq 12 -and $saved.desktopBlocker.nextAction -ceq 'waitForSignOut' -and
        $saved.desktopBlocker.protocol -ceq 'rdp' -and $saved.desktopBlocker.ownership -ceq 'external' -and
        ($saved.items.state -join ',') -ceq 'skipped,skipped,skipped') 'Lost external session diagnostic or dispatched after refusal.'
    'PASS external RDP refusal persists with no dispatch and no retained FIFO slot'
    $g=Invoke-Scenario 'busy'
    Confirm-Test ($g.state -ceq 'passed' -and $g.exitCode -eq 0 -and $g.session -eq 3 -and
        ($g.items.role -join ',') -ceq 'probe,prebuilt,ondemand' -and @($g.items.id|Sort-Object -Unique).Count -eq 3) 'Comparison did not run.'
    foreach ($child in $g.items) {
        $req=Read-RdpJson "$lab\.jobs\$($child.id)\request.json"
        Confirm-Test ($req.groupId -ceq $g.id -and $req.sequence -eq $g.sequence -and $req.groupDeadlineUtc -ceq $g.deadlineUtc -and
            $req.groupRole -ceq $child.role -and $req.groupSnapshot -ceq $child.snapshot) 'Binding mismatch.'
    }
    'PASS legacy probe and both comparison arms use one managed desktop, ticket and deadline with three receipts'
    $case=@{locked=$false}
    $again=Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 30 $g.id
    Confirm-Test (($again.items.id -join ',') -ceq ($g.items.id -join ',') -and !$again.owner -and !$again.intent) 'Replay duplicated an item.'
    Confirm-Rejected { Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 31 $g.id }
    $new=[guid]::NewGuid().ToString('N')
    Confirm-Rejected { Invoke-RdpFrameComparison $config $identity $inbox $demand $pre 30 $new }
    Confirm-Rejected { Invoke-RdpFrameComparison $config $identity $inbox $pre $pre 30 $new }
    Confirm-Rejected { Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 29 $new }
    Set-FakeSnapshot $demand $false 2
    Confirm-Rejected { Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 30 $new }
    Confirm-Test (![IO.File]::Exists("$inbox\$new.group.json")) 'Invalid input consumed a ticket.'
    Set-FakeSnapshot $demand $false
    'PASS original request is idempotent, role swaps and input drift are rejected before admission'
    $permitFile="$inbox\framerai-comparison.approval.json"
    $permit=New-RdpComparisonApproval $config $identity $pre $demand 60
    Confirm-Rejected { Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 30 $new -ExpectedGrant $permit.grantId }
    Write-RdpJson $permitFile $permit
    Confirm-Rejected { Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 61 $new -Background }
    Confirm-Rejected { Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 30 $new -ExpectedGrant ('d'*32) }
    Confirm-Rejected { Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 30 $g.id -Background }
    foreach ($change in @{maxBudgetSeconds=90},@{prebuilt=$demand},@{binding=('C'*64)},@{userSid='other'},@{version='1'}) {
        $bad=$permit.psobject.Copy()
        foreach ($field in $change.Keys) { $bad.$field=$change.$field }
        Write-RdpJson $permitFile $bad -Replace
        Confirm-Rejected { Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 30 $new -ExpectedGrant $permit.grantId }
    }
    Confirm-Test (![IO.File]::Exists("$inbox\$new.group.json")) 'Rejected pair took a ticket.'
    'PASS comparison requires a matching local grant, exact deployment, budget and identity, separate from manual groups'
    foreach ($n in 'approved','revoked','replaced') {
        Write-RdpJson $permitFile $permit -Replace:([IO.File]::Exists($permitFile))
        $case=@{name=$n;calls=0;selected=0;id=[guid]::NewGuid().ToString('N');locked=$false;busy=$false}
        $approved=Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 30 $case.id -ExpectedGrant $permit.grantId
        if ($n -eq 'approved') {
            Confirm-Test ($approved.autoApproved -and $approved.managed -and $approved.state -ceq 'passed' -and $case.calls -eq 3) 'Approved group failed.'
            [IO.File]::Delete($permitFile)
            $replay=Invoke-RdpFrameComparison $config $identity $inbox $pre $demand 30 $case.id -Background
            Confirm-Test ($replay.id -ceq $approved.id -and $replay.items[2].id -ceq $approved.items[2].id -and $case.calls -eq 3) 'Client replay started work.'
        } else {
            Confirm-Test ($approved.reason -ceq 'approvalRequired' -and $case.calls -eq 1 -and !$approved.items[1].dispatched -and
                $approved.items[2].state -ceq 'skipped' -and ![IO.File]::Exists("$inbox\$($case.id).turn.json")) 'Revoked consent accepted.'
        }
    }
    'PASS idempotent client recovery, deletion and replacement at the shared dispatch lock'
    $g=Invoke-Scenario 'assertion'
    Confirm-Test ($g.state -ceq 'testFailed' -and $g.exitCode -eq 8 -and $g.items[2].state -ceq 'passed') 'Assertion discarded comparison.'
    $g=Invoke-Scenario 'probeFailed'
    Confirm-Test ($g.exitCode -eq 7 -and $g.items[1].state -ceq 'skipped' -and !$g.items[2].id) 'Continued after probe failure.'
    $g=Invoke-Scenario 'pause'
    Confirm-Test ($g.reason -ceq 'queuePaused' -and $g.items[1].state -ceq 'skipped') 'Queue pause ignored.'
    'PASS ordinary test failure preserves the comparison, probe failure and queue pause stop further dispatch'
    foreach ($name in 'wrongSession','wrongTicket','foreignProject','stolen','repeatId','reconnect','manifestChanged','deploymentChanged') {
        $g=Invoke-Scenario $name
        Confirm-Test ($g.state -ceq 'environmentFailed' -and !$g.items[1].dispatched -and !$g.items[2].dispatched) "Unsafe continuation after $name."
    }
    [IO.File]::WriteAllText("$lab\scripts\Group-MixedTimeline.ps1",'# RdpLinkedGroupV1')
    'PASS parent ownership, dispatcher, selected desktop, deployment and manifest are rechecked for children'
    foreach ($name in 'workerSid','workerId','workerAdmin','workerSession','workerVersion','reportJob','reportSnapshot',
                        'reportHash','failedStep','reqGroup','reqDeadline','reqSnapshot') {
        $g=Invoke-Scenario $name
        Confirm-Test ($g.reason -ceq 'invalidReceipt' -and $g.items[1].state -ceq 'unknown' -and
            $g.items[2].state -ceq 'skipped' -and !$g.items[2].id) "Invalid evidence accepted for $name."
    }
    'PASS independent request, worker and project receipts reject changed identities, snapshots and failed checks'
    foreach ($name in 'expired','late','short','timeoutBusy') {
        $g=Invoke-Scenario $name
        Confirm-Test ($g.exitCode -eq 124 -and $g.reason -ceq 'groupTimeout' -and !$g.items[2].dispatched) "Budget failure in $name."
        if ($name -eq 'expired') { Confirm-Test (!$g.items[0].dispatched) 'Dispatched after deadline.' }
        if ($name -eq 'timeoutBusy') { Confirm-Test ($g.items[1].state -ceq 'unknown') 'Missing worker outcome was assumed.' }
    }
    'PASS deadline blocks new work, late results and caller timeout retain active worker ownership until idle'
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $budget=@{clock=$clock;group=@{budgetSeconds=30};deadline=[DateTimeOffset]::UtcNow.AddSeconds(14.9)}
    Confirm-Test ((Assert-RdpLegacyBudget $budget 10) -eq 15) 'Legacy wait would end before the precise deadline.'
    'PASS fractional budget keeps waiting for the last receipt without admitting a late step'
} finally {
    if ([IO.Path]::GetDirectoryName($lab) -ieq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($lab).StartsWith("legacy-$token-")) { [IO.Directory]::Delete($lab,$true) }
}
