# Offline only. No task, desktop, helper or elevated process is started.
$ErrorActionPreference='Stop'
$root=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$root\Common.ps1"
. "$root\Session.ps1"
. "$root\Queue.ps1"
. "$root\WorkerSupport.ps1"
function Require($Test,$Message) { if (!$Test) { throw $Message } }
function Test-RdpDispatchDesktop { return $false }
function Test-StandbyChoice([string]$Case) {
    # Real turns, receipts and lease. Only the scheduler and blocker probe are local fakes.
    $inbox="$lab\$Case"
    [void][IO.Directory]::CreateDirectory($inbox)
    $identity=@{UserSid='lab';Session=$origin;Elevated=$false}
    $config=@{targetSid='lab';stateRoot=$lab;sharedLockFile="$inbox\external.lock"}
    [IO.File]::WriteAllText($config.sharedLockFile,'')
    $source=$req.PSObject.Copy()
    $source | Add-Member NoteProperty cleanupGraceSeconds 60
    $ticket=New-RdpTurn $identity $id 'run' sample demo @()
    $ticket.request=$source
    Write-RdpJson "$inbox\$id.turn.json" $ticket
    Write-RdpJson "$inbox\$id.json" $source
    Write-RdpJson "$inbox\$id.initial.json" (Read-RdpJson "$box\$id.initial.json")
    $path="$inbox\$id.dispatch.json"
    if ($Case -eq 'broken') { [IO.File]::WriteAllText($path,'{') }
    elseif ($Case -ne 'missing') { Write-RdpJson $path @{instance=$instance} }
    $sim=$task.PSObject.Copy()
    function Get-RdpTask { $sim }
    function Test-RdpTaskBusy($Task) { $Task.State -in 2,4 -or $Task.GetInstances(0).Count -ne 0 }
    function Get-RdpHandoffBlockers { if ($Case -ne 'grace') { @{image='Guard.exe'} } }
    $monitor=@{inside=$false;waits=0}
    function Enter-RdpLifecycle { $monitor.inside=$true }
    function Exit-RdpLifecycle { $monitor.inside=$false }
    # Release an actual exclusive handle on the fourth backoff, without wall-clock races.
    function Start-Sleep([int]$Milliseconds) {
        if ($monitor.inside) { throw 'Backoff under lifecycle gate' }
        $monitor.waits++
        if ($Case -in 'short','bytes' -and $monitor.waits -eq 4) { $fileLock.Dispose() }
    }
    $fileLock=$null
    try {
        if ($Case -in 'short','held') { $fileLock=[IO.File]::Open($path,'Open','Read','None') }
        if ($Case -eq 'bytes') {
            $fileLock=[IO.File]::Open($path,'Open','Read','ReadWrite')
            $fileLock.Lock(0,1)
        }
        if ($Case -eq 'shared') { $fileLock=[IO.File]::Open($config.sharedLockFile,'Open','Read','None') }
        $turns=@(Get-RdpTurns $config $identity $inbox)
        Require ($turns.Count -eq 1 -and $turns[0].queueTicket.Reserved -and
            [bool]$turns[0].handoffBlocked -eq ($Case -ne 'grace')) "Wrong reservation $Case"
        Submit-RdpReviewChoice $config $identity $inbox $id $key showUac ''
    } finally { if ($fileLock) { $fileLock.Dispose() } }
    $choice=Read-RdpJson "$inbox\$id.choice.json"
    $expected=if ($Case -in 'short','bytes','grace') { 1 } else { 0 }
    if ($expected) {
        Require ($choice.choice -ceq 'showUac' -and !$choice.remind -and
            !(Read-RdpJson "$inbox\$key.dispatch.json").continuedFrom) "Missing independent dispatch $Case"
    } else {
        Require ($choice.choice -ceq 'busy' -and $choice.remind -and
            ![IO.File]::Exists("$inbox\$key.json")) "Not safely deferred $Case"
    }
    if ($Case -in 'short','bytes') { Require ($monitor.waits -eq 4) 'Short lock not retried' }
    if ($Case -eq 'held') { Require ($monitor.waits -eq 8) 'Unbounded lock retry' }
    $rejected=$false
    try { Submit-RdpReviewChoice $config $identity $inbox $id $key showUac '' }
    catch { $rejected=$_.Exception.Message -like 'Exit choice*' }
    Require ($rejected -and $sim.starts -eq $expected -and
        [IO.File]::Exists("$inbox\$key.review-attempt.json")) "Duplicate or lost dispatch $Case"
    "PASS standby delivery $Case"
}
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf='review-standby-'+[guid]::NewGuid().ToString('N')
$lab=Join-Path $parent $leaf
$id='1'*32; $original='2'*32; $key='3'*32
$box="$lab\inbox"; $dir="$lab\jobs\$id"
$session=[Diagnostics.Process]::GetCurrentProcess().SessionId
$origin=$session+1
$lease=$null
try {
    [void][IO.Directory]::CreateDirectory($box)
    [void][IO.Directory]::CreateDirectory($dir)
    $events="$lab\events"
    [void][IO.Directory]::CreateDirectory($events)
    $at=[DateTime]::UtcNow.AddSeconds(-10)
    foreach ($mark in 'finish.claim','console.guard','console.ready','uac.request') {
        [IO.File]::WriteAllText("$events\$mark",'')
        [IO.File]::SetCreationTimeUtc("$events\$mark",$at)
        $at=$at.AddMilliseconds(23)
    }
    $test=@{consentDesktop='console';state='declined'}
    Set-RdpConsentEvidence $test $events
    Require ($test.uacRequested -and $test.helperCheckMs -eq 69 -and $test.helperTiming.rdpMs -eq 23 -and
        $test.helperTiming.guardMs -eq 23 -and $test.helperTiming.consoleMs -eq 23) 'Helper phases'
    Require (!$test.helperTiming.rdp) 'Legacy marker must remain valid'
    $guard="$events\console.guard"
    $timing=[byte[]]::new(28)
    [Buffer]::BlockCopy([int[]]@(1,1000,2000,3000,4000,5000,6000),0,$timing,0,28)
    [IO.File]::WriteAllBytes($guard,$timing)
    $test=@{consentDesktop='console';state='declined'}
    Set-RdpConsentEvidence $test $events
    Require ($test.helperTiming.rdp.otherMs -eq 2 -and $test.helperTiming.rdp.fingerprintMs -eq 4 -and
        $test.helperTiming.rdp.authorityMs -eq 6 -and $test.reason -ceq 'consentDeclined') 'Timing decode'
    foreach($damage in 'short','long','version','negative','overBudget','zero'){
        $bad=$timing.Clone()
        switch($damage) {
            'short' {$bad=[byte[]]$timing[0..23]}
            'long' {$bad=[byte[]]($timing+0)}
            'version' {$bad[0]=2}
            'negative' {$bad[7]=255}
            'overBudget' {$bad[6]=1}
            'zero' {[Array]::Clear($bad,4,24)}
        }
        [IO.File]::WriteAllBytes($guard,$bad)
        $test=@{consentDesktop='console';state='declined'}
        Set-RdpConsentEvidence $test $events
        Require (!$test.helperTiming.rdp -and $test.helperCheckMs -eq 69 -and $test.uacRequested -and
            $test.reason -ceq 'consentDeclined') "Malformed telemetry changed the result: $damage"
    }
    'PASS helper phase data is bounded, optional and never overrides consent evidence'
    foreach ($mode in 'reverse','missing') {
        if ($mode -eq 'reverse') { [IO.File]::SetCreationTimeUtc("$events\console.ready",$at) }
        else { [IO.File]::Delete("$events\console.guard") }
        $test=@{consentDesktop='console';state='declined'}
        Set-RdpConsentEvidence $test $events
        Require ($test.uacRequested -and !$test.helperTiming -and $test.reason -ceq 'consentDeclined') 'Clock ordering must not change a decision'
    }
    'PASS helper marker intervals are diagnostic only and missing or reversed events add no evidence'
    $marker="$dir\review.idle"
    $lease=[RdpTest.ReviewStandby]::Enter($dir)
    Require ([RdpTest.ReviewStandby]::Active($dir,$PID,$session) -eq ($session -gt 0)) 'Lease identity'
    Require (![RdpTest.ReviewStandby]::Active($dir,$PID,$origin)) 'Wrong session'
    Require (![RdpTest.ReviewStandby]::Active($dir,$PID+1,$session)) 'Wrong worker'
    $rejected=$false
    try { [RdpTest.ReviewStandby]::Enter($dir).Dispose() } catch { $rejected=$true }
    Require $rejected 'Duplicate owner'
    $bytes=[IO.File]::Open($marker,'Open','Read',([IO.FileShare]'ReadWrite,Delete'))
    try { $copy=[byte[]]::new(12); $null=$bytes.Read($copy,0,12) } finally { $bytes.Dispose() }
    $lease.Dispose()
    Require (![IO.File]::Exists($marker)) 'Lease leaked'
    [IO.File]::WriteAllBytes($marker,$copy)
    Require (![RdpTest.ReviewStandby]::Active($dir,$PID,$session)) 'Stale marker was trusted'
    [IO.File]::Delete($marker)
    'PASS live writer, process identity and session required'
    Write-RdpJson "$box\$id.turn.json" @{id=$id}
    $clock=[Diagnostics.Stopwatch]::StartNew()
    [RdpTest.ReviewStandby]::Wait($box,$id,30)
    Require ($clock.ElapsedMilliseconds -ge 25) 'Unexpected early retirement'
    foreach ($suffix in 'allow.json','cancel','choice.json') {
        [IO.File]::WriteAllText("$box\$id.$suffix",'{}')
        $clock.Restart()
        [RdpTest.ReviewStandby]::Wait($box,$id,3000)
        Require ($clock.ElapsedMilliseconds -lt 2500) "Missed $suffix"
        [IO.File]::Delete("$box\$id.$suffix")
    }
    'PASS time limit, release, cancel and decision end the wait'
    $cfg=@{targetSid='lab';stateRoot=$lab}
    $s=@{id=$id;inbox=$box;directory=$dir;sid='lab';session=$session;origin=$origin;originalOffer=$original
        project='sample';suite='demo';snapshot='f'*64}
    $target=@{image='App.exe';registration='fixed';description='sample'}
    $req=[pscustomobject]@{id=$id;mode='run';originSessionId=$origin;targetSessionId=$session;targetUserSid='lab'
        project=$s.project;suite=$s.suite;snapshot=$s.snapshot;interactive=$true;managed=$false;confirmCleanup=$target;trackDelivery=$true}
    $now=[datetime]::UtcNow.AddSeconds(-1).ToString('o')
    $result=@{id=$id;mode='run';handoffGuard=$true;workerPid=$PID;originSessionId=$origin;session=$session;userSid='lab';submitterSid='lab'
        state='passed';exitCode=0;interactive=$true;managed=$false;project=$s.project;suite=$s.suite;snapshot=$s.snapshot
        confirmCleanup=$target;exitReview=@{offerId=$original;offeredAt=$now;state='awaitingChoice';trackDelivery=$true
            pid=42;image='App.exe';created='134426074999756776';logon='123'}}
    Write-RdpJson "$box\$id.json" $req
    Write-RdpJson "$dir\result.json" $result
    Write-RdpJson "$box\$id.initial.json" @{kind='initial';state='delivered';original=$original;id=$id;offerId=$key
        busyAt=$now;offeredAt=$now;claimedAt=$now}
    $instance=[guid]::NewGuid().ToString('B')
    Write-RdpJson "$box\$id.dispatch.json" @{instance=$instance}
    $task=[pscustomobject]@{state=4;instances=@([pscustomobject]@{InstanceGuid=$instance});starts=0}
    $task|Add-Member ScriptMethod GetInstances { $this.instances }
    $task|Add-Member ScriptMethod RunEx { $this.starts++;[pscustomobject]@{InstanceGuid=[guid]::NewGuid().ToString('B')} }
    $head=@{id=$id;queueTicket=@{Reserved=$true;Blocked=$true}}
    $job=Get-RdpStatus $cfg $req $box 'lab'
    $null=Read-RdpExitChoice $job $box
    Require (!(Get-RdpReviewHost $task $box $job $head)) 'Missing worker'
    $lease=[RdpTest.ReviewStandby]::Enter($dir)
    $route=Get-RdpReviewHost $task $box $job $head
    if ($session -gt 0) {
        Require ($route.id -ceq $id -and $route.pid -eq $PID -and $route.canContinue) 'No warm route'
        foreach ($case in 'short','bytes','held','missing','broken','shared','grace') { Test-StandbyChoice $case }
        $head.queueTicket.Blocked=$false
        $head.handoffBlocked=$true # stale projection cannot override a fresh ticket
        $grace=Get-RdpReviewHost $task $box $job $head
        Require ($grace -and !$grace.canContinue) 'Grace-only continuation'
        $head.queueTicket.Reserved=$false
        Require (!(Get-RdpReviewHost $task $box $job $head)) 'Unreserved head'
        $head.queueTicket=@{Reserved=$true;Blocked=$true}
        $task.instances+=@($task.instances[0])
        Require (!(Get-RdpReviewHost $task $box $job $head)) 'Ambiguous instances'
        $task.instances=@([pscustomobject]@{InstanceGuid=[guid]::NewGuid()})
        Require (!(Get-RdpReviewHost $task $box $job $head)) 'Wrong instance'
        'PASS a grace-only head can exclude its own standby, only a guarded head can reuse it'
    } else { $route=@{id=$id;pid=$PID;instance=$instance} }
    $lease.Dispose()
    $review=[pscustomobject]@{id=$key;mode='review';reviewOf=$id;consoleLogon='123';targetUserSid='lab'
        targetSessionId=$session;originSessionId=$origin;allowCurrent=$false;interactive=$true;managed=$false
        requireAutoApproval=$false;project=$s.project;suite=$s.suite;snapshot=$s.snapshot;requestedAt=$null}
    $turn=@{kind='review';id=$key;request=$review;submitterSid='lab'}
    Publish-RdpTurn $cfg @{} $box $turn $task $null $route @{taskMs=4}
    $receipt=Read-RdpJson "$box\$key.dispatch.json"
    Require (!$task.starts -and $receipt.instance -ceq $instance -and $receipt.reviewTiming.taskMs -eq 4) 'Unexpected cold start'
    Require (!(Get-RdpContinuation $cfg $s)) 'Receipt alone authorized work'
    Write-RdpJson "$box\$id.choice.json" @{id=$id;choice='showUac';offerId=$key;remind=$false;consoleLogon='123';chosenAt=$now}
    Require ((Get-RdpContinuation $cfg $s) -ceq $key) 'Lost console review'
    $rejected=$false
    try { Publish-RdpTurn $cfg @{} $box $turn $task $null } catch { $rejected=$true }
    Require ($rejected -and !$task.starts) 'Retried after durable publication'
    [IO.File]::WriteAllText("$box\$id.cancel",'')
    Require (!(Get-RdpContinuation $cfg $s)) 'Cancelled request'
    'PASS one durable dispatch with explicit choice, no retry on ambiguity'
    Assert-RdpContinuation $review $s 'lab'
    foreach ($field in 'reviewOf','project','suite','snapshot','mode','consoleLogon','targetSessionId','originSessionId') {
        $bad=$review.PSObject.Copy()
        $bad.$field=$null
        $rejected=$false
        try { Assert-RdpContinuation $bad $s 'lab' } catch { $rejected=$true }
        Require $rejected "Missing $field"
    }
    $review.id='4'*32; $turn.id=$review.id
    Publish-RdpTurn $cfg @{} $box $turn $task $null
    Require ($task.starts -eq 1 -and !(Read-RdpJson "$box\$($turn.id).dispatch.json").continuedFrom) 'Cold fallback'
    'PASS mismatched request rejected and cold route preserved'
} finally {
    if ($lease) { $lease.Dispose() }
    if ([IO.Path]::GetDirectoryName($lab) -eq $parent -and [IO.Path]::GetFileName($lab) -ceq $leaf -and
        [IO.Directory]::Exists($lab)) { [IO.Directory]::Delete($lab,$true) }
}
