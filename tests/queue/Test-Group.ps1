#requires -Version 7.6
# Real FIFO, dispatch, status and worker deadline. Every file and event is
# private to the fixture. WTS, desktop creation and Task Scheduler are stubs.
$ErrorActionPreference='Stop'
$root=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$root\Common.ps1"
. "$root\Session.ps1"
. "$root\WorkerSupport.ps1"
$token=[guid]::NewGuid().ToString('N')
$lab=Join-Path ([IO.Path]::GetTempPath()) "rdp-group-$token"
$sid='S-1-5-21-100-200-300-400'
$inbox="$lab\inbox\$sid"
$config=[pscustomobject]@{stateRoot=$lab;targetSid=$sid;submitterSids=@($sid);sharedLockFile="$lab\shared.lock"}
$identity=[pscustomobject]@{Session=1;UserSid=$sid;Elevated=$false}
. "$root\Queue.ps1"
Set-Item Function:Enter-RdpLocalTurn ([scriptblock]::Create(
    (Get-Command Enter-RdpLocalTurn).Definition.Replace('Local\RdpTestRunner.QueueActive',"Local\$token.active")))
. "$root\Group.ps1"

function Assert-GroupTest($Value,$Message) { if (!$Value) { throw $Message } }
function Assert-GroupRejected([scriptblock]$Call,[string]$Message) {
    try { $null=& $Call } catch {
        if ($Message -and $_.Exception.Message -cne $Message) { throw }
        return
    }
    throw 'An invalid group was accepted.'
}
function Enter-RdpLifecycle {
    if ($fixture.locked) { throw 'Nested lifecycle gate.' }
    $fixture.locked=$true
    $true
}
function Exit-RdpLifecycle {
    if (!$fixture.locked) { throw 'Gate released twice.' }
    $fixture.locked=$false
}
function Get-IsolatedConsoleSessionId { 1 }
function Get-RdpDesktopInfo {
    [pscustomobject]@{childSessionId=3;managed=($fixture.which -ne 'external')
        lifecycle=if ($fixture.which -eq 'external') { 'external' } else { 'managed' }}
}
function Get-IsolatedTestSessions {
    [pscustomobject]@{Id=3;UserSid=$sid;Account='lab\test';UserName='test';Protocol=2;State=0;Error=''}
}
function Get-RdpSubmissionTarget($Config,$Identity,$Selection,$ExistingOnly,$ManagedOnly,$Lease) {
    if (!$ManagedOnly -or $ExistingOnly -or $Selection.SessionId -ne -1 -or !$Lease) { throw 'Unsafe desktop selection.' }
    $fixture.selections++
    Get-IsolatedTestSessions
}
function Get-RdpHostPath { $lab }
function Get-RdpLiveHost {
    if ($fixture.which -eq 'external') { return }
    $key=if ($fixture.which -eq 'replaced' -and $fixture.count) { 'f'*32 } else { $token }
    [pscustomobject]@{session=3;token=$key}
}
function Resolve-RdpSuite {
    $snapshot=if ($fixture.which -eq 'changed' -and $fixture.count) { 'next' } else { 'stable' }
    if ($fixture.compare) {
        if ($args[1] -cnotin 'left','right' -or $args[2] -cne 'same') { throw 'Unknown registration.' }
        $snapshot=if ($args[1] -ceq 'left') { 'a'*64 } else { 'b'*64 }
        if ($fixture.which -eq 'changed' -and $fixture.count -ge 2) { $snapshot='c'*64 }
    }
    if ($fixture.drift -or ($fixture.which -eq 'mixed' -and $args[2] -eq 'second')) { $snapshot='other' }
    [pscustomobject]@{Snapshot=$snapshot}
}
function Get-RdpRequirements {
    [pscustomobject]@{requiresAdministrator=($fixture.which -eq 'admin');requiresInteraction=($fixture.which -eq 'manual')}
}
function Get-RdpAutoApproval {
    if ($fixture.which -eq 'slow' -and $fixture.count) { Start-Sleep -Milliseconds 5100 }
    if ($fixture.compare -and $args[1] -ceq 'right') {
        $granted=$fixture.which -ne 'denied' -and !($fixture.which -eq 'revoked' -and $fixture.count -ge 2)
        return [pscustomobject]@{approved=$granted;grantId='c'*32}
    }
    $granted=$fixture.compare -or ($fixture.which -ne 'denied' -and !($fixture.which -eq 'revoked' -and $fixture.count))
    [pscustomobject]@{approved=$granted;grantId=if ($fixture.newGrant) { 'b'*32 } else { 'a'*32 }}
}
function Test-RdpTaskBusy {
    if ($fixture.which -eq 'busy') {
        if (!$fixture.busy) { $fixture.busy=[Diagnostics.Stopwatch]::StartNew() }
        if ($fixture.busy.ElapsedMilliseconds -lt 300) { return $true }
        if ($fixture.count -eq 1 -and !$fixture.retried) { $fixture.retried=$true; return $true }
    }
    $false
}
function Get-RdpTask {
    $fake=[pscustomobject]@{}
    $fake | Add-Member ScriptMethod RunEx {
        param($key,$flags,$session,$user)
        $r=Read-RdpJson "$inbox\$key.json"
        $turns=@(Get-RdpTurns $config $identity $inbox)
        $view=@(Get-RdpQueueView $inbox $turns)
        if (!$fixture.locked -or $flags -ne 12 -or $session -ne 3 -or $user -ne $sid -or
            $view.Count -ne 1 -or $view[0].mode -cne 'group' -or $view[0].id -cne $r.groupId -or
            $r.ownerToken -cne $token -or $r.allowCurrent -or $r.interactive -or !$r.managed -or
            $r.requireAutoApproval -ne ($r.mode -ceq 'run') -or $r.id -cne $key) { throw 'Unsafe dispatch.' }
        $fixture.count++
        $ctx=[pscustomobject]@{Request=$r;Result=@{}}
        Initialize-RdpGroupDeadline $ctx
        $now=[DateTimeOffset]::UtcNow.ToString('o')
        $result=[ordered]@{id=$key;groupId=$ctx.Result.groupId;groupDeadlineUtc=$ctx.Result.groupDeadlineUtc
            session=3;userSid=$sid;account='lab\test';submitterSid=$sid;mode=$r.mode;originSessionId=1
            project=$r.project;suite=$r.suite;snapshot=$r.snapshot;approvalId=$r.approvalId;autoApproved=$r.requireAutoApproval
            state='passed';exitCode=0;started=$now;finished=$now}
        if ($fixture.count -eq 1) {
            if ($fixture.compare) { $fixture.initial=Read-RdpJson "$inbox\$($r.groupId).group.json" }
            switch ($fixture.which) {
                'assert' { $result.state='testFailed'; $result.exitCode=19 }
                'probe' { $result.state='testFailed'; $result.exitCode=17 }
                'fail' { $result.state='environmentFailed'; $result.exitCode=9 }
                'cancel' { $result.state='cancelled'; $result.exitCode=125 }
                'pause' { Write-RdpJson "$inbox\queue.pause.json" @{} }
                'badBinding' { $result.groupId='f'*32 }
                'badSession' { $result.session=4 }
                'badGrant' { $result.autoApproved=$false }
                'timeout' { $result.state='timedOut'; $result.exitCode=124; $result.reason='groupTimeout' }
                'late' { $result.finished=([DateTimeOffset]$r.groupDeadlineUtc).AddMilliseconds(1).ToString('o') }
            }
        }
        if ($fixture.which -eq 'compareAssert' -and $fixture.count -eq 2) { $result.state='testFailed'; $result.exitCode=19 }
        if ($fixture.which -eq 'exact' -and $fixture.count -eq 2) { $result.finished=$r.groupDeadlineUtc }
        [void][IO.Directory]::CreateDirectory("$lab\jobs\$key")
        Write-RdpJson "$lab\jobs\$key\result.json" $result
        [pscustomobject]@{InstanceGuid=[guid]::NewGuid().ToString('D')}
    }
    $fake
}

function Invoke-GroupTest($Scenario,$Names='first,second',$Seconds=10) {
    $fixture=@{which=$Scenario;count=0;busy=0;selections=0;locked=$false}
    $id=[guid]::NewGuid().ToString('N')
    try {
        $g=Invoke-RdpGroup $config $identity $inbox example $Names $Seconds $id
        Assert-GroupTest (!$fixture.locked -and ![IO.File]::Exists("$inbox\$id.turn.json") -and ![IO.File]::Exists("$inbox\$id.local")) 'Group ticket leaked.'
        Assert-GroupTest ($fixture.count -eq @($g.items | Where-Object dispatched).Count -and $fixture.selections -le 1) 'Repeated dispatch or desktop selection.'
        $count=$fixture.count
        $again=Invoke-RdpGroup $config $identity $inbox example $Names $Seconds $id
        Assert-GroupTest ($again.items[0].id -ceq $g.items[0].id -and $fixture.count -eq $count -and !$again.intent -and !$again.owner) 'Idempotent replay failed.'
        Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox example 'changed,other' $Seconds $id }
        $g
    } finally { [IO.File]::Delete("$inbox\queue.pause.json") }
}

function Start-RdpGroupCoordinator($Config,$Identity,$Inbox,$Id,$Intent,$Worker,[string[]]$Inputs) {
    Assert-GroupTest ($Worker -ceq 'group-worker' -and $Inputs.Count -eq 5 -and $Inputs[3] -ceq $Id -and
        $Inputs[4] -cmatch '\A[A-F0-9]{64}\z' -and !$fixture.locked) 'Wrong worker binding.'
    $fixture.starts++
    $fixture.drift=$fixture.which -eq 'snapshotDrift'
    $fixture.newGrant=$fixture.which -eq 'grantDrift'
    if ($Inputs[0] -ceq '@compare') {
        $null=Invoke-RdpGroup $Config $Identity $Inbox $null $Inputs[1] $Inputs[2] $Id -ExpectedBinding $Inputs[4] -Comparison
    } else {
        $null=Invoke-RdpGroup $Config $Identity $Inbox $Inputs[0] $Inputs[1] $Inputs[2] $Id -ExpectedBinding $Inputs[4]
    }
    Get-RdpGroupStatus $Config $Identity $Inbox $Id $Intent
}

$stop=$refresh=$null
try {
    [void][IO.Directory]::CreateDirectory($inbox)
    [void][IO.Directory]::CreateDirectory("$lab\jobs")
    [IO.File]::WriteAllText($config.sharedLockFile,'')
    $stop=[Threading.EventWaitHandle]::new($false,'ManualReset',"Local\RdpTestRunner.Stop.$token")
    $refresh=[Threading.EventWaitHandle]::new($false,'ManualReset',"Local\RdpTestRunner.Refresh.$token")
    $g=Invoke-GroupTest 'busy' '@probe,first,first'
    Assert-GroupTest ($g.state -ceq 'passed' -and $g.exitCode -eq 0 -and $g.session -eq 3 -and $g.items.Count -eq 3 -and
        $g.items[0].mode -ceq 'probe' -and !$g.items[0].autoApproved -and $g.items[1].autoApproved -and $g.items[2].autoApproved -and
        $g.items[1].id -cne $g.items[2].id -and $refresh.WaitOne(0)) 'Managed probe and repeated suite failed.'
    foreach ($child in $g.items) {
        $request=Read-RdpJson "$inbox\$($child.id).json"
        Assert-GroupTest ($request.groupDeadlineUtc -ceq $g.deadlineUtc -and $request.groupId -ceq $g.id -and
            [IO.File]::Exists("$inbox\$($child.id).dispatch.json")) 'Group deadline or dispatch lost.'
    }
    Assert-GroupTest (([DateTimeOffset]$g.started-[DateTimeOffset]$g.queuedAt).TotalMilliseconds -ge 250 -and
        ([DateTimeOffset]$g.deadlineUtc-[DateTimeOffset]$g.started).TotalSeconds -eq 10) 'Queue wait was charged to execution budget.'
    'PASS one FIFO position, one managed session, independent receipts, budget after queueing and idempotent replay'
    $g=Invoke-GroupTest 'assert'
    Assert-GroupTest ($g.state -ceq 'testFailed' -and $g.exitCode -eq 19 -and $g.items[1].state -ceq 'passed') 'A/B comparison was lost.'
    $g=Invoke-GroupTest 'exact'
    Assert-GroupTest ($g.state -ceq 'passed') 'A result at the cutoff was lost.'
    foreach ($scenario in 'probe','fail','cancel','pause','badBinding','badSession','badGrant','timeout','late','replaced','changed','revoked') {
        $names=if ($scenario -eq 'probe') { '@probe,second' } else { 'first,second' }
        $g=Invoke-GroupTest $scenario $names
        Assert-GroupTest ($g.exitCode -ne 0 -and $g.items[0].dispatched -and $g.items[1].state -ceq 'skipped' -and !$g.items[1].dispatched) "Unsafe continuation after $scenario."
        if ($scenario -eq 'badSession') { Assert-GroupTest ($g.items[0].state -ceq 'unknown') 'Unbound result was trusted.' }
        if ($scenario -eq 'late') { Assert-GroupTest ($g.reason -ceq 'groupTimeout') 'Late result did not stop the group.' }
        if ($scenario -eq 'replaced') {
            Assert-GroupTest ($g.reason -ceq 'dispatchRejected' -and $g.desktopBlocker.ownership -ceq 'managed' -and
                $g.desktopBlocker.nextAction -ceq 'checkDesktop') 'Managed ownership change misreported.'
        }
    }
    $path="$inbox\$($g.id).group.json"
    $aborted=Read-RdpJson $path
    $aborted.state='running'
    $aborted.exitCode=$null
    $aborted.owner.pid=0
    $aborted.items[0].state='running'
    $aborted.items[1].state='pending'
    Write-RdpJson $path $aborted -Replace
    $status=Get-RdpGroupStatus $config $identity $inbox $g.id
    Assert-GroupTest ($status.reason -ceq 'coordinatorStopped' -and $status.items[0].state -ceq 'unknown' -and
        $status.items[1].state -ceq 'skipped') 'Interrupted coordinator was treated as active.'
    'PASS assertion failure preserves comparison, unsafe changes and interruption stop later children'
    foreach ($scenario in 'denied','admin','manual','external') {
        $g=Invoke-GroupTest $scenario
        Assert-GroupTest ($g.state -ceq 'environmentFailed' -and !($g.items.dispatched -contains $true)) "Unsafe preflight for $scenario."
        if ($scenario -eq 'external') {
            Assert-GroupTest ($g.reason -ceq 'desktopUnavailable' -and $null -eq $g.session -and
                $g.desktopBlocker.session -eq 3 -and $g.desktopBlocker.nextAction -ceq 'waitForSignOut') 'Missing external RDP details.'
        } else { Assert-GroupTest (!$g.desktopBlocker) 'Unapproved group disclosed a desktop.' }
    }
    $id=[guid]::NewGuid().ToString('N')
    foreach ($names in 'only','first,@probe','@probe,@probe','first,,second','first,-set','first, second','a,b,c,d,e,f,g,h,i') {
        Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox example $names 15 $id }
    }
    foreach ($budget in 4,1801) { Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox example 'first,second' $budget $id } }
    'PASS argument, consent and desktop restrictions'
    $names='@probe,first,second,first'
    $fixture=@{count=0;starts=0}
    $g=Invoke-RdpGroup $config $identity $inbox example $names 30 $id -Background
    $again=Invoke-RdpGroup $config $identity $inbox example $names 30 $id -Background
    Assert-GroupTest ($g.sequence -gt 0 -and $g.managed -and $g.autoApproved -and $g.snapshot -ceq 'stable' -and
        $g.state -ceq 'passed' -and $fixture.starts -eq 1 -and $fixture.count -eq 4 -and $fixture.selections -eq 1 -and
        ($again.items.id -join ',') -ceq ($g.items.id -join ',') -and @($g.items.id|Sort-Object -Unique).Count -eq 4) 'Async replay changed the group.'
    Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox example $names 31 $id -Background }
    Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox example 'first,second' 30 $id -Background }
    Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox example $names 30 $id }
    foreach ($which in 'denied','mixed','manual','admin','grantDrift','snapshotDrift') {
        $id=[guid]::NewGuid().ToString('N')
        $fixture=@{which=$which;count=0;starts=0}
        Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox example $names 30 $id -Background }
        Assert-GroupTest (!$fixture.count -and !$fixture.selections -and ![IO.File]::Exists("$inbox\$id.group.json") -and
            $fixture.starts -eq [int]($which.EndsWith('Drift'))) "Unexpected admission for $which."
    }
    'PASS async worker binds the same snapshot and grants before joining and replays only the original group'
    $path="$inbox\$($g.id).group.json"
    $original=Read-RdpJson $path
    foreach ($access in 'read','replace') {
        $reader=[PowerShell]::Create()
        $gate=[Threading.ManualResetEventSlim]::new()
        $file=[IO.File]::Open($path,'Open','Read','None')
        try {
            $null=$reader.AddScript('param($gate,$file) $gate.Set(); Start-Sleep -Milliseconds 120; $file.Dispose()').AddArgument($gate).AddArgument($file)
            $release=$reader.BeginInvoke()
            Assert-GroupTest ($gate.Wait(5000)) 'Test reader failed to start.'
            if ($access -eq 'replace') { Write-RdpJson $path $original -Replace }
            $after=Get-RdpGroupStatus $config $identity $inbox $g.id
            $null=$reader.EndInvoke($release)
            Assert-GroupTest ($after.sequence -eq $g.sequence -and $after.state -ceq 'passed' -and
                ($after.items.id -join ',') -ceq ($g.items.id -join ',')) 'Sharing violation lost the recorded group.'
        } finally { $file.Dispose(); $reader.Dispose(); $gate.Dispose() }
    }
    'PASS transient exclusive open cannot hide the final receipt or trigger another dispatch'
    $left="left:same:$('a'*64)"
    $right="right:same:$('b'*64)"
    $runs="$left,$right,$left"
    $id=[guid]::NewGuid().ToString('N')
    $fixture=@{compare=$true;which='compareAssert';count=0;starts=0}
    $g=Invoke-RdpGroup $config $identity $inbox $null $runs 30 $id -Comparison -Background
    $again=Invoke-RdpGroup $config $identity $inbox $null $runs 30 $id -Comparison -Background
    Assert-GroupTest ($g.mode -ceq 'group' -and $g.comparison -and $g.project -ceq 'left' -and $null -eq $g.snapshot -and
        $g.state -ceq 'testFailed' -and $g.exitCode -eq 19 -and ($g.items.state -join ',') -ceq 'passed,testFailed,passed,passed' -and
        $g.items[0].mode -ceq 'probe' -and !$g.items[0].project -and !$g.items[0].snapshot -and
        $fixture.starts -eq 1 -and $fixture.count -eq 4 -and $fixture.selections -eq 1 -and
        ($g.items.id -join ',') -ceq ($again.items.id -join ',') -and @($g.items.id | Sort-Object -Unique).Count -eq 4) 'Comparison replay or continuation failed.'
    foreach ($index in 1..3) {
        $item=$g.items[$index]
        $pending=$fixture.initial.items[$index]
        $request=Read-RdpJson "$inbox\$($item.id).json"
        $grant=if ($index -eq 2) { 'c'*32 } else { 'a'*32 }
        Assert-GroupTest ($pending.state -ceq 'pending' -and $pending.project -ceq $item.project -and $pending.snapshot -ceq $item.snapshot -and
            "$($item.project):$($item.suite):$($item.snapshot)" -ceq $runs.Split(',')[$index-1] -and $request.approvalId -ceq $grant -and
            $request.project -ceq $item.project -and $request.snapshot -ceq $item.snapshot -and $request.suite -ceq $item.suite -and
            $request.groupId -ceq $id -and $request.groupDeadlineUtc -ceq $g.deadlineUtc -and $request.sequence -eq $g.sequence) 'Cross-project binding lost.'
    }
    Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox $null "$right,$left,$left" 30 $id -Comparison -Background }
    'PASS comparison binds each pending and dispatched snapshot and grant across projects, repeats and assertion failures'
    $id=[guid]::NewGuid().ToString('N')
    $fixture=@{compare=$true;count=0;starts=0}
    Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox '@compare' $runs 30 $id -Background }
    Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox left $runs 30 $id -Comparison }
    foreach ($invalid in $left,("$left,"*7+$right),"@probe,$left","../$right,$left","$left,$right/abc",
             "$left,$right=arg","$left,$($right):extra","$left,right:same:$('B'*64)","$left,right:same:$('b'*63)") {
        Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox $null $invalid 30 $id -Comparison -Background }
    }
    foreach ($invalid in "$left,left:same:$('b'*64)","$left,other:same:$('b'*64)") {
        Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox $null $invalid 30 $id -Comparison } 'Group approval required.'
    }
    Assert-GroupTest (!$fixture.count -and !$fixture.starts -and ![IO.File]::Exists("$inbox\$id.group.json")) 'Malformed comparison admitted.'
    foreach ($which in 'denied','manual','admin','snapshotDrift','grantDrift') {
        $fixture=@{which=$which;compare=$true;count=0;starts=0}
        Assert-GroupRejected { Invoke-RdpGroup $config $identity $inbox $null $runs 30 $id -Comparison -Background } 'Group approval required.'
        Assert-GroupTest (!$fixture.count -and !$fixture.selections -and ![IO.File]::Exists("$inbox\$id.group.json") -and
            $fixture.starts -eq [int]($which.EndsWith('Drift'))) "Unexpected comparison admission for $which."
    }
    foreach ($which in 'changed','revoked') {
        $id=[guid]::NewGuid().ToString('N')
        $fixture=@{which=$which;compare=$true;count=0;starts=0}
        $g=Invoke-RdpGroup $config $identity $inbox $null $runs 30 $id -Comparison
        Assert-GroupTest ($fixture.count -eq 2 -and $g.reason -ceq 'dispatchRejected' -and
            ($g.items.state -join ',') -ceq 'passed,passed,skipped,skipped' -and $g.items[2].project -ceq 'right' -and
            $g.items[2].snapshot -ceq ('b'*64) -and !$g.items[2].dispatched) "Stale comparison dispatched for $which."
    }
    'PASS comparison rejects paths, overrides, stale snapshots and grant changes before each dispatch'
    $g=Invoke-GroupTest 'slow' 'first,second' 5
    Assert-GroupTest ($g.state -ceq 'timedOut' -and $g.exitCode -eq 124 -and $g.items[1].state -ceq 'skipped' -and
        ![IO.File]::Exists("$inbox\$($g.items[1].id).json")) 'Late grant check published after budget.'
    'PASS budget enforced at dispatch boundary'

    # Recreate ReplaceFile's transient missing name deterministically. Publish
    # the next generation on the first retry, without depending on thread timing.
    & {
        $key=$g.id
        $summary="$inbox\$key.group.json"
        $original=Read-RdpJson $summary
        $ticket="$inbox\$key.turn.json"
        Write-RdpJson $ticket @{id=$key;kind='refresh';suite='group'}
        [IO.File]::Delete($summary)
        $gap=@{sleeps=0;publish=$false}
        function Start-Sleep([int]$Milliseconds) {
            $gap.sleeps++
            if ($gap.publish) { Write-RdpJson $summary $original }
        }
        Assert-GroupTest (Test-RdpGroupReceipt $inbox $key) 'Lost group identity during replacement.'
        Assert-GroupRejected { Invoke-RdpReceiptIO { [IO.File]::OpenRead($summary) } }
        Assert-GroupTest (!$gap.sleeps) 'Retried a missing file outside group reads.'
        $gap.publish=$true
        $before=$fixture.count
        $after=Invoke-RdpGroup $config $identity $inbox example 'first,second' 5 $key
        Assert-GroupTest ($gap.sleeps -eq 1 -and $before -eq $fixture.count -and $after.id -ceq $key -and
            $after.state -ceq $g.state -and ($after.items.id -join ',') -ceq ($g.items.id -join ',')) 'Replay missed the receipt or dispatched again.'
        Assert-GroupRejected { Get-RdpGroupStatus $config $identity $inbox $key 'wrong-intent' }
        Assert-GroupTest ($gap.sleeps -eq 1) 'A conflicting intent triggered another read.'
        [IO.File]::Delete($summary)
        $gap.publish=$false
        Assert-GroupRejected { Invoke-RdpReceiptIO { [IO.File]::OpenRead($summary) } -OpenGroup }
        Assert-GroupTest ($gap.sleeps -eq 9) 'Missing group read exceeded its retry limit or gave up early.'
        foreach ($kind in 'legacy','run') {
            Write-RdpJson $ticket @{id=$key;kind=$kind;suite='group'} -Replace
            Assert-GroupTest ((Test-RdpGroupReceipt $inbox $key) -eq ($kind -ceq 'legacy')) 'Ordinary test named group was mistaken for a group.'
        }
        [IO.File]::Delete($ticket)
    }
    'PASS a missing group generation retries only the bound read with a finite limit, preserving intent and dispatch count'
} finally {
    if ($refresh) { $refresh.Dispose() }
    if ($stop) { $stop.Dispose() }
    if ([IO.Path]::GetFullPath($lab) -ceq (Join-Path ([IO.Path]::GetFullPath([IO.Path]::GetTempPath())) "rdp-group-$token")) {
        Remove-Item -LiteralPath $lab -Recurse -Force
    }
}
