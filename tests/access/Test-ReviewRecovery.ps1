#requires -Version 5.1
# Real CLI processes and on-disk delivery records. No installed runner, WTS,
# live application, scheduler, or Windows consent helper is used.
$ErrorActionPreference='Stop'
$runner=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$runner\Common.ps1"
. "$runner\AutoDesktop.ps1"
$ps=Get-RdpPowerShell
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf='review-recovery-'+[guid]::NewGuid().ToString('N')
$lab=Join-Path $parent $leaf
$sid='S-1-5-21-100-200-300-1001'
$inbox="$lab\state\inbox\$sid"
$jobs="$lab\state\jobs"
$clients=[Collections.Generic.List[object]]::new()
function Require($Test,$Message) { if (!$Test) { throw $Message } }
function Start-Client([string[]]$Tokens) {
    $base="$lab\cli-$($clients.Count)"
    $argsList=@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',('"{0}\rdp-test.ps1"' -f $lab))+$Tokens
    $child=Start-Process -FilePath $ps -ArgumentList $argsList -WindowStyle Hidden -PassThru -RedirectStandardOutput "$base.out" -RedirectStandardError "$base.err"
    $null=$child.Handle
    $clients.Add($child)
    [pscustomobject]@{process=$child;base=$base;command=($Tokens -join ' ')}
}
function Receive-Client($Client,[int[]]$Expected=@(0)) {
    $child=$Client.process
    Require ($child.WaitForExit(30000)) "No response for $($Client.command)"
    $child.WaitForExit()
    $err=[IO.File]::ReadAllText("$($Client.base).err")
    $out=[IO.File]::ReadAllText("$($Client.base).out")
    Require ($child.ExitCode -in $Expected) "$($Client.command) returned $($child.ExitCode). $err $out"
    if ($child.ExitCode -eq 1) {
        Require ($err -match 'stale|mismatch|expired|consumed|pending|delivery' -and !$out) "Unexpected rejection for $($Client.command). $err"
        return
    }
    Require (!$err -and $out) "$($Client.command) missing reply. $err"
    ConvertFrom-RdpJson $out
}
function Invoke-Client([string[]]$Tokens,[int]$Expected=0) {
    Receive-Client (Start-Client $Tokens) $Expected
}
function Invoke-ClientRace([string[]]$First,[string[]]$Second,[switch]$Submit) {
    # Both processes must reach the dispatcher before either can inspect the inbox.
    [IO.File]::WriteAllText("$lab\gate",'')
    try {
        $a=Start-Client $First
        $b=Start-Client $Second
        $clock=[Diagnostics.Stopwatch]::StartNew()
        foreach ($client in $a,$b) {
            while (![IO.File]::Exists("$lab\$($client.process.Id).ready")) {
                if ($client.process.HasExited) { Receive-Client $client; throw 'Client skipped the barrier.' }
                Require ($clock.Elapsed.TotalSeconds -lt 15) 'Client barrier timed out.'
                Start-Sleep -Milliseconds 25
            }
        }
    } finally { [IO.File]::Delete("$lab\gate") }
    if ($Submit) {
        $accepted=@(Receive-Client $a @(0,1); Receive-Client $b @(0,1))
        Require ($accepted.Count -eq 1) 'Expected one review submission and one rejected duplicate.'
        return $accepted[0]
    }
    $replies=@(Receive-Client $a @(0,3); Receive-Client $b @(0,3))
    $winners=@($replies | Where-Object reminderClaimed)
    Require ($replies.Count -eq 2 -and $winners.Count -eq 1 -and
        @($replies | Where-Object { $_.items.Count -eq 0 }).Count -eq 1 -and $winners[0].items.Count -eq 1) 'Expected exactly one client with one claim.'
    $winners[0].items[0]
}
function New-TestRun([int]$Origin=1,[switch]$Legacy,[int]$AgeMinutes=3) {
    $id=[guid]::NewGuid().ToString('N')
    $offer=[guid]::NewGuid().ToString('N')
    $time=[DateTime]::UtcNow.AddMinutes(-$AgeMinutes)
    $target=@{image='Sample.exe';registration=[guid]::NewGuid().ToString('N');description='Blank test app'}
    $source=@{id=$id;targetSessionId=3;targetAccount='lab\test';targetUserSid=$sid;requestedAt=$time.AddMinutes(-1).ToString('o')
        mode='run';project='demo';suite='check';snapshot='original';originSessionId=$Origin;interactive=$true;managed=$false;confirmCleanup=$target}
    $review=@{state='awaitingChoice';offerId=$offer;logon='1234567';offeredAt=$time.ToString('o')
        pid=123;created='134426074999756776';image=$target.image;uacRequested=$false}
    if (!$Legacy) {
        $source.trackDelivery=$review.trackDelivery=$true
        Write-RdpJson "$inbox\$id.notice.json" @{id=$id;offerId=$offer;offeredAt=$review.offeredAt}
    }
    $dir="$jobs\$id"
    [void][IO.Directory]::CreateDirectory($dir)
    Write-RdpJson "$inbox\$id.json" $source
    Write-RdpJson "$dir\result.json" @{id=$id;session=3;account=$source.targetAccount;submitterSid=$sid;userSid=$sid;exitCode=0
        mode='run';project=$source.project;suite=$source.suite;snapshot=$source.snapshot;originSessionId=$Origin;interactive=$true;managed=$false
        confirmCleanup=$target;state='passed';activity=@{id=$id;interactive=$true;session=3;externalProcesses=@()};exitReview=$review}
    [pscustomobject]@{id=$id;offer=$offer;time=$time;hash=(Get-FileHash "$dir\result.json").Hash}
}
function New-TimeoutRun {
    $run=New-TestRun
    $id=$run.id
    $key=[guid]::NewGuid().ToString('N')
    $t=$run.time
    $note=@{id=$id;kind='initial';original=$run.offer;offerId=$key;batchId=$null;busyAt=$t.ToString('o')
        claimedAt=$t.AddSeconds(1).ToString('o');state='claimed'}
    Write-RdpJson "$inbox\$id.initial-claim.json" $note
    $note.state='delivered'
    $note.offeredAt=$t.AddSeconds(2).ToString('o')
    Write-RdpJson "$inbox\$id.initial.json" $note
    Write-RdpJson "$inbox\$key.review-attempt.json" @{id=$id;offerId=$key;batchId=$null;desktop='rdp';retry=$false;receivedAt=$t.AddSeconds(3).ToString('o')}
    Write-RdpJson "$inbox\$id.choice.json" @{id=$id;offerId=$key;batchId=$null;choice='showUac';remind=$false;chosenAt=$t.AddSeconds(4).ToString('o')}
    $common=@{id=$key;mode='review';reviewOf=$id;originSessionId=1;project='demo';suite='check';snapshot='original';interactive=$true;managed=$false}
    Write-RdpJson "$inbox\$key.json" ($common+@{version=1;targetSessionId=3;targetUserSid=$sid;targetAccount='lab\test'
        allowCurrent=$false;requireAutoApproval=$false;requestedAt=$t.AddSeconds(5).ToString('o')})
    Write-RdpJson "$inbox\$key.dispatch.json" @{instance=[guid]::NewGuid().ToString('D');time=$t.AddSeconds(6).ToString('o')}
    $dir="$jobs\$key"
    [void][IO.Directory]::CreateDirectory($dir)
    [IO.File]::WriteAllText("$dir\claimed",'')
    $worker=$common+@{started=$t.AddSeconds(7).ToString('o');workerPid=456;session=3;account='lab\test';userSid=$sid;submitterSid=$sid}
    Write-RdpJson "$dir\started.json" ($worker+@{state='running';exitCode=$null})
    Write-RdpJson "$dir\result.json" ($worker+@{state='passed';stage='complete';exitCode=0;finished=$t.AddSeconds(39).ToString('o')
        exitReview=@{state='expired';stage='binding';reason='dispatchTimeout';reviewJobId=$key;consentDesktop='rdp'
            uacRequested=$false;handoff='ready';finished=$t.AddSeconds(38).ToString('o')}})
    [pscustomobject]@{id=$id;key=$key;dir=$dir;hash=$run.hash;receiptHash=(Get-FileHash "$dir\result.json").Hash}
}
try {
    foreach ($dir in $inbox,$jobs,"$lab\registry","$lab\snapshots") { [void][IO.Directory]::CreateDirectory($dir) }
    foreach ($file in 'Common.ps1','Session.ps1','Session.cs','Queue.cs','Dispatch.cs','ReviewFingerprints.cs','rdp-test.ps1','Queue.ps1','ExitChoices.ps1') {
        [IO.File]::WriteAllText("$lab\$file",[IO.File]::ReadAllText("$runner\$file").Replace('Local\RdpTestRunner.QueueActive',"Local\$leaf.active"))
    }
    New-RdpCoreBinary "$lab\RdpCore.dll"
    [IO.File]::WriteAllText("$lab\external.lock",'')
    Write-RdpJson "$lab\runner.json" @{version=1;stateRoot="$lab\state";registryRoot="$lab\registry";snapshotRoot="$lab\snapshots"
        targetSid=$sid;submitterSids=@($sid);taskName='unused';sharedLockFile="$lab\external.lock"}
    [IO.File]::WriteAllText("$lab\AutoDesktop.ps1",@'
function Get-RdpExecutionIdentity {
    if ([IO.File]::Exists("$PSScriptRoot\gate")) {
        [IO.File]::WriteAllText("$PSScriptRoot\$PID.ready",'')
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while ([IO.File]::Exists("$PSScriptRoot\gate")) {
            if ($clock.Elapsed.TotalSeconds -gt 20) { throw 'Parent left barrier closed.' }
            Start-Sleep -Milliseconds 20
        }
    }
    [pscustomobject]@{Session=1;UserSid=(Get-RdpConfiguration).targetSid;Elevated=$false}
}
function Enter-RdpLifecycle([int]$Milliseconds=15000,[switch]$QueueOnly) {
    $m=[Threading.Mutex]::new($false,('Local\'+[IO.Path]::GetFileName($PSScriptRoot)))
    try { if (!$m.WaitOne($Milliseconds)) { $m.Dispose();return } } catch [Threading.AbandonedMutexException] {}
    return $m
}
function Exit-RdpLifecycle($m) { $m.ReleaseMutex();$m.Dispose() }
function Get-RdpTask { [pscustomobject]@{Root=$PSScriptRoot} }
function Test-RdpTaskBusy { return $false }
function Get-IsolatedConsoleSessionId { return 1 }
function Get-IsolatedTestSessions { throw 'Unexpected desktop lookup.' }
function Test-RdpInstanceRunning { throw 'Unexpected scheduler lookup.' }
'@)
    [IO.File]::AppendAllText("$lab\Queue.ps1",[Environment]::NewLine+@'
function Test-RdpReminderTarget($Config,$Identity,$Job,$Source) {
    return ![IO.File]::Exists("$PSScriptRoot\$($Job.id).gone")
}
function Get-RdpCleanup($Status,$Request,$Identity,$Inbox,[switch]$Stop) {
    if ($Stop) { throw 'Unexpected stop.' }
    @{remaining=1;apps=@()}
}
function Test-RdpLegacyBusy { throw 'Unexpected legacy scheduler lookup.' }
# No scheduler invocation. Expose a queued request only for the synthetic
# second choice, and count every attempted submission, including duplicates.
function Write-RdpSubmission($Config,$Identity,$Inbox,$Request) {
    [IO.File]::AppendAllText("$PSScriptRoot\dispatch",$Request.id)
    if ($Request.mode -cne 'review' -or $Request.id -cne [IO.File]::ReadAllText("$PSScriptRoot\allowed")) { throw 'Unexpected dispatch.' }
    $Request.requestedAt=[datetime]::UtcNow.ToString('o')
    Write-RdpJson "$Inbox\$($Request.id).json" $Request
}
'@)
    $legacy=New-TestRun -Legacy
    $foreign=New-TestRun -Origin 9
    $old=New-TestRun -AgeMinutes 121
    $released=New-TestRun
    Write-RdpJson "$inbox\$($released.id).allow.json" @{id=$released.id}
    # The obsolete raw offer is more than five minutes old. Only delivery
    # of a new claim starts a choice window, never an extension of FIFO.
    $run=New-TestRun -AgeMinutes 9
    $id=$run.id
    $status=Invoke-Client @('status',$id)
    Require ($status.initialPending -and $status.exitReview.state -ceq 'pendingDelivery' -and !$status.reviewPending -and
        !(Test-Path "$inbox\$id.initial-claim.json")) 'Status issued or lost an initial question.'
    $scan=Invoke-Client @('recover','--wait','0')
    Require ($scan.pendingCount -eq 1 -and !$scan.reminderClaimed -and !(Test-Path "$inbox\$id.initial-claim.json")) 'Discovery claimed or counted an ineligible job.'
    Require (!(Invoke-Client @('claim',$released.id)).reminderClaimed) 'Explicit claim reopened a released handoff.'
    $first=Invoke-ClientRace @('claim',$id) @('recover','--wait','10')
    $claimFile="$inbox\$id.initial-claim.json"
    $claim=Read-RdpJson $claimFile
    Require ($first.kind -ceq 'initial' -and $first.id -ceq $id -and $first.originalOfferId -ceq $run.offer -and
        $first.offerId -cne $run.offer -and $claim.offerId -ceq $first.offerId -and !(Test-Path "$inbox\$id.initial.json")) 'Claim was missing, duplicated, or delivered prematurely.'
    foreach ($key in $run.offer,$first.offerId) {
        Invoke-Client @('review',$id,'--offer',$key,'--choice','showUac') 1
        Require (!(Test-Path "$inbox\$key.review-attempt.json") -and !(Test-Path "$inbox\$id.choice.json")) 'Undelivered offer was consumed.'
    }
    Require (!(Invoke-Client @('claim',$id)).reminderClaimed) 'Live lease stolen.'
    'PASS status and scan are passive, concurrent claim/recover get one lease, no pre-delivery consent'

    # Only the lease clock changes. The disappeared client cannot acknowledge
    # either the expired lease or the new one with its original token.
    $claim.claimedAt=[DateTime]::UtcNow.AddSeconds(-56).ToString('o')
    Write-RdpJson $claimFile $claim -Replace
    # The abandoned lease expires while another project still has the
    # desktop. Only the question can be recovered, not an exit slot.
    $external=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    try { $next=Invoke-ClientRace @('recover','--wait','12') @('recover','--wait','12') }
    finally { $external.Dispose() }
    Require (([DateTimeOffset]::Parse($next.claimedAt)-[DateTimeOffset]::Parse($claim.claimedAt)).TotalSeconds -ge 60) 'Active lease broken early.'
    Require ($next.id -ceq $id -and $next.kind -ceq 'initial' -and $next.offerId -notin $run.offer,$first.offerId) 'Recovery reused an expired token.'
    Invoke-Client @('delivered',$id,'--offer',$first.offerId) 1
    $ack=Invoke-Client @('delivered',$id,'--offer',$next.offerId)
    $duplicate=Invoke-Client @('delivered',$id,'--offer',$next.offerId)
    $status=Invoke-Client @('status',$id)
    Require ($ack.delivered -and $ack.offeredAt -ceq $duplicate.offeredAt -and !$status.reviewPending -and
        !$status.initialPending -and $status.exitReview.state -ceq 'awaitingChoice' -and
        $status.exitReview.offerId -ceq $next.offerId -and (Invoke-Client @('recover','--wait','0')).pendingCount -eq 0) 'Delivery was lost, extended, or recoverable twice.'
    Invoke-Client @('review',$id,'--offer',$first.offerId,'--choice','showUac') 1
    $kept=Invoke-Client @('review',$id,'--offer',$next.offerId,'--choice','keep')
    Require ($kept.exitReview.state -ceq 'kept' -and (Get-FileHash "$jobs\$id\result.json").Hash -ceq $run.hash) 'Keep changed the original test.'
    foreach ($ignored in $legacy,$foreign,$released,$old) {
        Require (!(Test-Path "$inbox\$($ignored.id).initial-claim.json")) 'Claimed an unrelated or released offer.'
    }
    'PASS expired client replaced once, stale acknowledgement rejected, delivery idempotent, result immutable'

    # Reproduce a blocked first selection with the real cross-project lock.
    $busy=New-TestRun
    $id=$busy.id
    $start=(Invoke-Client @('claim',$id)).items[0]
    $null=Invoke-Client @('delivered',$id,'--offer',$start.offerId)
    $external=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    try {
        $blocked=Invoke-Client @('review',$id,'--offer',$start.offerId,'--choice','showUac') 4
        Require ($blocked.reminderPending -and $blocked.exitReview.state -ceq 'busy' -and
            !(Invoke-Client @('claim',$id)).reminderClaimed) 'Busy decision reopened the first question.'
    } finally { $external.Dispose() }
    $notice=Invoke-Client @('remind',$id,'--wait','12')
    $second=$notice.reminderClaim
    Require ($notice.reminderClaimed -and $second.kind -ceq 'busy' -and $second.originalOfferId -ceq $start.offerId) 'Busy reminder lost the delivered first ID.'
    $null=Invoke-Client @('delivered',$id,'--offer',$second.offerId)
    $again=Invoke-Client @('delivered',$id,'--offer',$start.offerId)
    $final=Invoke-Client @('review',$id,'--offer',$second.offerId,'--choice','keep')
    Require ($again.offeredAt -cne $final.exitReview.offeredAt -and $final.exitReview.state -ceq 'kept' -and
        !$final.reminderPending -and !(Test-Path "$lab\dispatch")) 'Old acknowledgement confused the two deliveries.'
    'PASS tracked busy choice gets one independent idle question and keeping it dispatches nothing'

    # Give discovery several almost identical receipts in the same inbox.
    # Only an unambiguous, completed pre-Windows timeout may be recovered.
    $good=New-TimeoutRun
    $gone=New-TimeoutRun
    [IO.File]::WriteAllText("$lab\$($gone.id).gone",'')
    $held=New-TimeoutRun
    $invalid=@(foreach ($case in 'requested','unknown','unfinished','differentWorker','helperReceipt','helperTiming','dispatchError','uac.request','finish.claim','console.ready') {
        $bad=New-TimeoutRun
        $path="$($bad.dir)\result.json"
        $result=Read-RdpJson $path
        switch ($case) {
            'requested' { $result.exitReview.uacRequested=$true; Write-RdpJson $path $result -Replace }
            'unknown' { $result.exitReview.PSObject.Properties.Remove('uacRequested'); Write-RdpJson $path $result -Replace }
            'unfinished' { [IO.File]::Delete($path) }
            'helperTiming' { $result.exitReview | Add-Member NoteProperty helperTiming $null; Write-RdpJson $path $result -Replace }
            'differentWorker' { $result.workerPid++; Write-RdpJson $path $result -Replace }
            'helperReceipt' { $result.exitReview | Add-Member NoteProperty helperExitCode 0; Write-RdpJson $path $result -Replace }
            'dispatchError' { Write-RdpJson "$inbox\$($bad.key).dispatch.json" @{error='failed'} -Replace }
            default { [IO.File]::WriteAllText("$($bad.dir)\$case",'') }
        }
        $bad
    })
    $lock=[IO.File]::Open("$($held.dir)\claimed",'Open','ReadWrite','None')
    try {
        $id=$good.id
        $status=Invoke-Client @('status',$id)
        Require ($status.reminderPending -and $status.reminderKind -ceq 'preWindowsTimeout' -and
            $status.reminderTarget.offerId -ceq $good.key -and $status.reminderTarget.pid -eq 123 -and
            !$status.exitReview.uacRequested -and $status.exitReview.reason -ceq 'dispatchTimeout') 'Timeout status lost the safe reminder.'
        $retry=Invoke-ClientRace @('recover','--wait','10') @('recover','--wait','10')
        Require ($retry.id -ceq $id -and $retry.kind -ceq 'preWindowsTimeout' -and $retry.offerId -cne $good.key) 'Incorrect timeout recovery.'
        foreach ($bad in $invalid+@($held,$gone)) {
            Require (!(Test-Path "$inbox\$($bad.id).reminder-claim.json")) 'Uncertain worker or exited instance became eligible.'
        }
        Invoke-Client @('review',$id,'--offer',$good.key,'--choice','showUac') 1
        Invoke-Client @('review',$id,'--offer',$retry.offerId,'--choice','showUac') 1
        $ack=Invoke-Client @('delivered',$id,'--offer',$retry.offerId)
        Require ($ack.delivered -and !(Test-Path "$inbox\$($retry.offerId).review-attempt.json")) 'Recovery submitted a Windows request.'
        Require (!(Test-Path "$lab\dispatch")) 'Dispatched before receiving an explicit second choice.'
        [IO.File]::WriteAllText("$lab\allowed",$retry.offerId)
        $tokens=@('review',$id,'--offer',$retry.offerId,'--choice','showUac')
        $reply=Invoke-ClientRace $tokens $tokens -Submit
        Require ($reply.exitReview.state -ceq 'requested' -and $reply.exitReview.reviewJobId -ceq $retry.offerId -and
            [IO.File]::ReadAllText("$lab\dispatch") -ceq $retry.offerId -and !(Invoke-Client @('recover','--wait','10')).reminderClaimed -and
            (Get-FileHash "$jobs\$id\result.json").Hash -ceq $good.hash -and
            (Get-FileHash "$($good.dir)\result.json").Hash -ceq $good.receiptHash) 'Timeout replay or immutable receipt changed.'
    } finally { $lock.Dispose() }
    'PASS one pre-Windows timeout reminder and one simulated submission, incomplete or uncertain receipts and exited instances excluded'
} finally {
    foreach ($child in $clients) {
        try { if (!$child.HasExited) { $null=$child.WaitForExit(30000) } } finally { $child.Dispose() }
    }
    if ([IO.Directory]::Exists($lab)) {
        $path=(Get-Item -LiteralPath $lab).FullName
        if ([IO.Path]::GetDirectoryName($path) -ne $parent -or [IO.Path]::GetFileName($path) -cne $leaf -or
            ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected temporary path.' }
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
