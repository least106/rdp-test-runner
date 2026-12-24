#requires -Version 5.1
# Real concurrent PowerShell dispatchers with synthetic WTS and scheduler, no desktop.
$ErrorActionPreference='Stop'
$runner=Split-Path $PSScriptRoot -Parent
. "$runner\Common.ps1"
$ps=Get-RdpPowerShell
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf='rdp-queue-'+[guid]::NewGuid().ToString('N')
$lab=Join-Path $parent $leaf
$cli="$lab\rdp-test.ps1"
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$inbox="$lab\state\inbox\$sid"
$lock=$null
$observers=[Collections.Generic.List[object]]::new()
function Require($Test,[string]$Message) { if (!$Test) { throw $Message } }
function Start-ReceiptWait([string]$Id,[string]$Until='finished',[int]$Seconds=20) {
    $entry="$runner\skills\rdp-test-runner\scripts\Invoke-RdpTest.ps1"
    $base="$lab\wait-$Id-$Until-$Seconds"
    $tokens=@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',('"{0}"' -f $entry),
        '-InstallRoot',('"{0}"' -f $lab),'-Action','wait','-JobId',$Id,'-Until',$Until,'-WaitSeconds',$Seconds)
    $child=Start-Process -FilePath $ps -ArgumentList $tokens -WindowStyle Hidden -PassThru -RedirectStandardOutput "$base.out" -RedirectStandardError "$base.err"
    # Windows PowerShell needs an open handle to read ExitCode after redirection.
    $null=$child.Handle
    $observers.Add($child)
    [pscustomobject]@{process=$child;base=$base;id=$Id}
}
function Receive-Receipt($Observer,[int]$Code,[string]$State) {
    $p=$Observer.process
    Require ($p.WaitForExit(7000)) "No event for $($Observer.id) before recovery timer."
    $p.WaitForExit()
    $err=[IO.File]::ReadAllText("$($Observer.base).err")
    Require ($p.ExitCode -eq $Code -and !$err) "Receipt exit $($p.ExitCode), expected $Code. $err $([IO.File]::ReadAllText("$($Observer.base).out"))"
    $reply=Read-RdpJson "$($Observer.base).out"
    Require ($reply.id -ceq $Observer.id -and $reply.state -ceq $State) "Unexpected receipt for $($Observer.id)."
    $reply
}
function Invoke-TestCli([string[]]$Tokens,[int]$Expected=0,[string]$Pattern) {
    $ErrorActionPreference='Continue'
    $raw=@(& $ps -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $cli @Tokens 2> "$lab\err.txt")
    $rc=$LASTEXITCODE
    $err=Get-Content -Raw -LiteralPath "$lab\err.txt"
    if ($rc -ne $Expected -or ($Pattern -and $err -notlike $Pattern)) { throw "Unexpected exit $rc for $Tokens. $err $raw" }
    if (!$Pattern) { $raw -join ' ' | ConvertFrom-Json }
}
function Submit-Probe([string]$Id) { Invoke-TestCli @('probe','--session','3','--request-id',$Id,'--wait','0') }
function Wait-ForFile([string]$File) {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while (![IO.File]::Exists($File)) {
        if ($clock.Elapsed.TotalSeconds -gt 16) { throw "Missing queue evidence: $File" }
        Start-Sleep -Milliseconds 150
    }
}
try {
    foreach ($dir in $inbox,"$lab\state\jobs","$lab\registry","$lab\snapshots") { [void][IO.Directory]::CreateDirectory($dir) }
    foreach ($file in 'Common.ps1','Session.ps1','rdp-test.ps1','Queue.ps1','Register-Project.ps1','JobProcess.cs') {
        [IO.File]::WriteAllText("$lab\$file",[IO.File]::ReadAllText("$runner\$file").Replace('Local\RdpTestRunner.QueueActive',"Local\$leaf.active"))
    }
    [IO.File]::WriteAllText("$lab\AutoDesktop.ps1",@'
function Get-RdpExecutionIdentity { [pscustomobject]@{Session=1;UserSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value} }
function Enter-RdpLifecycle {
    $m=[Threading.Mutex]::new($false,('Local\'+[IO.Path]::GetFileName($PSScriptRoot)))
    try { if (!$m.WaitOne(15000)) { throw 'Test mutex timeout.' } } catch [Threading.AbandonedMutexException] {}
    return $m
}
function Exit-RdpLifecycle($m) { $m.ReleaseMutex();$m.Dispose() }
function Get-IsolatedConsoleSessionId { 1 }
function Get-IsolatedTestSessions {
    [pscustomobject]@{Id=3;UserSid=$identity.UserSid;Account='lab\test';UserName='test';Protocol=2;State=0;Error=''}
}
function Get-RdpSubmissionTarget { Get-IsolatedTestSessions }
function Get-RdpHostPath { "$PSScriptRoot\owner" }
function Get-RdpLiveHost($Path) { if ([IO.File]::Exists($Path)) { [pscustomobject]@{session=3;token='changed'} } }
function Test-RdpTaskBusy { return $false }
function Test-RdpInstanceRunning { throw 'The observer cannot read Task Scheduler.' }
function Get-RdpTask {
    $stub=[pscustomobject]@{Root=$PSScriptRoot}
    $stub | Add-Member ScriptMethod RunEx {
        param($Job,$Flags,$Target,$User)
        $root=$this.Root
        $r=Read-RdpJson "$root\state\inbox\$User\$Job.json"
        if ($Flags -ne 12 -or $Target -ne 3) { throw 'Unexpected synthetic session.' }
        $dir="$root\state\jobs\$Job"
        if ([IO.File]::Exists("$root\$Job.defer")) { return [pscustomobject]@{InstanceGuid=[guid]::NewGuid()} }
        [void][IO.Directory]::CreateDirectory($dir)
        [IO.File]::AppendAllText("$root\order.txt",$Job+[Environment]::NewLine)
        if ($r.mode -eq 'review') {
            Write-RdpJson "$dir\result.json" @{id=$Job;session=3;userSid=$User;account=$r.targetAccount;submitterSid=$User
                state='passed';exitCode=0;mode='review';project=$r.project;suite=$r.suite;snapshot=$r.snapshot;originSessionId=1
                reviewOf=$r.reviewOf;exitReview=@{state='declined';reviewJobId=$Job}}
            return [pscustomobject]@{InstanceGuid=[guid]::NewGuid()}
        }
        Write-RdpJson "$dir\result.json" @{id=$Job;session=3;userSid=$User;account=$r.targetAccount;submitterSid=$User
            state='passed';exitCode=0;mode=$r.mode;project=$r.project;suite=$r.suite;snapshot=$r.snapshot;originSessionId=1;approvalId=$r.approvalId}
        [pscustomobject]@{InstanceGuid=[guid]::NewGuid()}
    }
    $stub
}
'@)
    Write-RdpJson "$lab\runner.json" @{version=1;stateRoot="$lab\state";registryRoot="$lab\registry";snapshotRoot="$lab\snapshots"
        targetSid=$sid;submitterSids=@($sid);taskName='unused';sharedLockFile="$lab\external.lock"}
    $lock=[IO.File]::Open("$lab\external.lock",'CreateNew','ReadWrite','None')
    $a=[guid]::NewGuid().ToString('N')
    $b=[guid]::NewGuid().ToString('N')
    $c=[guid]::NewGuid().ToString('N')
    $first=Submit-Probe $a
    $again=Submit-Probe $a
    Require ($first.state -ceq 'queued' -and !$first.dispatched -and $first.id -ceq $a -and $again.id -ceq $a) 'No stable queued ID.'
    Invoke-TestCli @('probe','--session','4','--request-id',$a,'--wait','0') 1 '*different submission*'
    $second=Submit-Probe $b
    $third=Invoke-TestCli @('probe','--session','3','--request-id',$c,'--wait','1') 3
    $list=Invoke-TestCli @('queue')
    Require ($third.waitExpired -and $list.count -eq 3 -and $second.position -eq 2 -and
        ($list.items.id -join ',') -ceq "$a,$b,$c" -and ![IO.File]::Exists("$lab\order.txt")) 'Conflicting or reordered requests.'
    $owner=(Read-RdpJson "$inbox\$a.turn.json").owner
    Require ($owner.pid -eq (Read-RdpJson "$inbox\$c.turn.json").owner.pid) 'More than one coordinator.'
    'PASS shared lock, FIFO positions, one coordinator, idempotency, key collision and wait timeout'
    $watchA=Start-ReceiptWait $a 'started'
    $watchB=Start-ReceiptWait $b
    $watchC=Start-ReceiptWait $c
    $expires=Receive-Receipt (Start-ReceiptWait $c 'started' 1) 3 'queued'
    Require ($expires.waitExpired -and !$expires.dispatched -and !$watchC.process.HasExited) 'A local deadline changed the job.'
    $cancel=Invoke-TestCli @('cancel',$b) 125
    $cancelled=Invoke-TestCli @('status',$b) 125
    Require ($cancelled.state -eq 'cancelled' -and !$cancel.dispatched) 'Cancellation failed.'
    $notice=Receive-Receipt $watchB 125 'cancelled'
    Require (!$notice.dispatched -and !$watchA.process.HasExited -and !$watchC.process.HasExited) 'Cancellation notified an unrelated observer.'
    $lock.Dispose();$lock=$null
    $null=Receive-Receipt $watchA 0 'passed'
    $null=Receive-Receipt $watchC 0 'passed'
    'PASS concurrent waiters distinguish their own fast finish, cancellation and local deadline'
    Wait-ForFile "$lab\state\jobs\$c\result.json"
    $repeat=Submit-Probe $a
    $done=Invoke-TestCli @('status',$c)
    Require ($repeat.state -eq 'passed' -and $done.state -eq 'passed' -and ((Get-Content "$lab\order.txt") -join ',') -ceq "$a,$c" -and
        !(Test-Path "$inbox\$b.json") -and (Invoke-TestCli @('queue')).count -eq 0) 'Duplicate execution or cancellation reached worker.'
    'PASS autonomous handoff after all CLI callers exit, skip cancelled tickets, exactly one dispatch'
    . "$lab\AutoDesktop.ps1"
    . "$lab\Queue.ps1"
    $identity=Get-RdpExecutionIdentity
    $cfg=Read-RdpJson "$lab\runner.json"
    $legacy=Enter-RdpLocalTurn $cfg $identity ([guid]::NewGuid().ToString('N')) 'legacy' 'sample' 'tests'
    try {
        $p=Submit-Probe ([guid]::NewGuid().ToString('N'))
        $view=Invoke-TestCli @('queue')
        Require ($p.position -eq 2 -and $view.items[0].mode -eq 'legacy' -and $view.items[0].state -eq 'running') 'Partner overtaken.'
        [IO.File]::WriteAllText("$lab\owner",'changed')
    } finally { Exit-RdpLocalTurn $legacy }
    Wait-ForFile "$inbox\$($p.id).queue-end.json"
    $rejected=Invoke-TestCli @('status',$p.id) 1
    Require ($rejected.reason -eq 'dispatchRejected' -and !$rejected.dispatched -and $rejected.error -like '*ownership*') 'Ownership change ignored.'
    [IO.File]::Delete("$lab\owner")
    'PASS legacy participant blocks later submissions and changed desktop ownership fails closed'
    $lock=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    $keys=@(1..4 | ForEach-Object { [guid]::NewGuid().ToString('N') })
    $children=foreach($key in ($keys+@($keys[1]))) {
        $arg='-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $cli + '" probe --session 3 --request-id '+$key+' --wait 0'
        Start-Process -FilePath $ps -ArgumentList $arg -WindowStyle Hidden -PassThru
    }
    foreach($p in $children){
        Require ($p.WaitForExit(18000) -and $p.ExitCode -eq 0) 'A concurrent submitter failed.'
        $p.Dispose()
    }
    $batch=Invoke-TestCli @('queue')
    Require ($batch.count -eq 4 -and !(Compare-Object $keys $batch.items.id)) 'Simultaneous submissions duplicated or missing.'
    $owners=@($keys | ForEach-Object { (Read-RdpJson "$inbox\$_.turn.json").owner.pid } | Select-Object -Unique)
    Require ($owners.Count -eq 1) 'Multiple coordinators during burst.'
    $lock.Dispose();$lock=$null
    Wait-ForFile "$lab\state\jobs\$($batch.items[-1].id)\result.json"
    $order=@(Get-Content "$lab\order.txt" | Select-Object -Skip 2)
    Require (($order -join ',') -ceq ($batch.items.id -join ',')) 'Execution order differs from admission order.'
    'PASS five simultaneous submissions produce four FIFO jobs with one coordinator'
    # Release the synthetic worker in two stages. No file is written to the live installation.
    $slow=[guid]::NewGuid().ToString('N')
    [IO.File]::WriteAllText("$lab\$slow.defer",'')
    $null=Submit-Probe $slow
    $onStart=Start-ReceiptWait $slow 'started'
    $onEnd=Start-ReceiptWait $slow
    $pending=Receive-Receipt (Start-ReceiptWait $slow 'finished' 1) 3 'queued'
    Require ($pending.waitExpired -and $pending.jobDirectory -and !$onStart.process.HasExited) 'Dispatch was mistaken for startup.'
    $dir="$lab\state\jobs\$slow"
    [void][IO.Directory]::CreateDirectory($dir)
    $claim=[IO.File]::Open("$dir\claimed",'CreateNew','Write','None')
    try {
        $record=Read-RdpJson "$lab\state\jobs\$a\result.json"
        $record.id=$slow
        $record.state='running'
        $record.exitCode=$null
        Write-RdpJson "$dir\started.json" $record
        $null=Receive-Receipt $onStart 0 'running'
        Require (!$onEnd.process.HasExited) 'Started was reported as finished.'
        $record.state='testFailed'
        $record.exitCode=23
        Write-RdpJson "$dir\result.json" $record
    } finally { $claim.Dispose() }
    $null=Receive-Receipt $onEnd 23 'testFailed'
    $null=Receive-Receipt (Start-ReceiptWait $slow 'started') 23 'testFailed'
    'PASS scheduled, running and finished are distinct and reattaching preserves the test failure'
    & "$PSScriptRoot\New-PermissionFixture.ps1" -Destination "$lab\fixture"
    $manifest="$lab\fixture\desktop-tests.json"
    $null=& "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid
    $lock=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    $job=Invoke-TestCli @('run','--project','permission-check-023','--suite','native','--session','3','--wait','0')
    [IO.File]::WriteAllText("$lab\fixture\revision.txt",'different')
    $null=& "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid -Replace
    $lock.Dispose();$lock=$null
    Wait-ForFile "$inbox\$($job.id).queue-end.json"
    $mismatch=Invoke-TestCli @('status',$job.id) 1
    Require ($mismatch.error -like '*snapshot changed*' -and !$mismatch.dispatched -and !(Test-Path "$inbox\$($job.id).json")) 'Queued build drift went unnoticed.'
    'PASS changing the registered snapshot while waiting prevents any worker launch'
    $lost=[guid]::NewGuid().ToString('N')
    $item=New-RdpTurn $identity $lost 'probe' $null $null @()
    $item.owner.start=1
    Write-RdpJson "$inbox\$lost.turn.json" $item
    $failure=Invoke-TestCli @('status',$lost) 1
    Require ($failure.reason -eq 'coordinatorStopped' -and !$failure.dispatched) 'Stale PID was reused.'
    $expired=[guid]::NewGuid().ToString('N')
    $item=New-RdpTurn $identity $expired 'probe' $null $null @()
    $item.queuedAt=[DateTimeOffset]::UtcNow.AddHours(-3).ToString('o')
    Write-RdpJson "$inbox\$expired.turn.json" $item
    $failure=Invoke-TestCli @('status',$expired) 124
    Require ($failure.reason -eq 'queueTimeout' -and !(Test-Path "$inbox\$expired.json")) 'Queue timeout was not terminal.'
    'PASS abandoned or expired reservations fail without dispatch or replay'

    foreach ($case in 'expired','keep','busy','showUac') {
        $id=[guid]::NewGuid().ToString('N')
        $offer=[guid]::NewGuid().ToString('N')
        $dir="$lab\state\jobs\$id"
        [void][IO.Directory]::CreateDirectory($dir)
        $time=[DateTime]::UtcNow
        if ($case -eq 'expired') { $time=$time.AddMinutes(-6) }
        $target=@{image='Sample.exe';registration=[guid]::NewGuid().ToString('N');description='Blank test app'}
        Write-RdpJson "$inbox\$id.json" @{id=$id;targetSessionId=3;targetAccount='lab\test';targetUserSid=$sid
            mode='run';project='demo';suite='check';snapshot='original';originSessionId=1;interactive=$true;managed=$false;confirmCleanup=$target}
        Write-RdpJson "$dir\result.json" @{id=$id;session=3;account='lab\test';submitterSid=$sid;userSid=$sid;exitCode=0
            mode='run';project='demo';suite='check';snapshot='original';originSessionId=1;interactive=$true;managed=$false
            confirmCleanup=$target;state='passed';activity=@{id=$id;interactive=$true;session=3;externalProcesses=@()}
            exitReview=@{state='awaitingChoice';offerId=$offer;logon='1234567';offeredAt=$time.ToString('o')
                pid=123;created='134426074999756776';image='Sample.exe';uacRequested=$false}}
        $hash=(Get-FileHash "$dir\result.json").Hash
        $choice=@('review',$id,'--offer',$offer,'--choice')
        $pending=Invoke-TestCli @('status',$id)
        Require ($pending.reviewPending -eq ($case -ne 'expired') -and !(Test-Path "$inbox\$offer.json") -and
            !(Test-Path "$inbox\$id.choice.json")) 'A read selected a choice, or returned stale state.'
        if($case -eq 'expired'){
            Invoke-TestCli ($choice+'showUac') 1 '*expired*'
            Require ($pending.exitReview.state -eq 'expired') 'No-answer expiry not recorded.'
            continue
        }
        if ($case -eq 'busy') {
            $held=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
            try { $reply=Invoke-TestCli ($choice+'showUac') 4 }
            finally { $held.Dispose() }
            Require ($reply.exitReview.state -eq 'busy' -and !(Test-Path "$inbox\$offer.turn.json")) 'Busy review was queued.'
        } elseif ($case -eq 'keep') {
            $reply=Invoke-TestCli ($choice+'keep')
            Require ($reply.exitReview.state -eq 'kept') 'Keep was lost.'
        } else {
            Invoke-TestCli @('review',$id,'--offer',$id,'--choice','showUac') 1 '*mismatched*'
            $reply=Invoke-TestCli ($choice+'showUac')
            Require ($reply.exitReview.state -eq 'declined' -and $reply.exitReview.reviewJobId -eq $offer) 'Wrong follow-up receipt.'
        }
        Invoke-TestCli ($choice+'showUac') 1 '*already consumed*'
        Require (!$reply.reviewPending -and $reply.state -eq 'passed' -and
            ([IO.File]::Exists("$inbox\$offer.json") -eq ($case -eq 'showUac')) -and
            $hash -ceq (Get-FileHash "$dir\result.json").Hash) 'Review changed the test result or dispatched unexpectedly.'
    }
    'PASS ignored, expired, kept, busy, explicit, wrong and replayed exit choices with immutable test results'
} finally {
    if ($lock) { $lock.Dispose() }
    foreach ($child in $observers) {
        if (!$child.HasExited) { $null=$child.WaitForExit(23000) }
        $child.Dispose()
    }
    if ($owner) {
        $process=Get-Process -Id $owner.pid -ErrorAction SilentlyContinue
        if ($process -and $process.StartTime.ToUniversalTime().Ticks -eq $owner.start) { $null=$process.WaitForExit(4000) }
    }
    if (Test-Path -LiteralPath $lab) {
        $resolved=(Get-Item -LiteralPath $lab).FullName
        if ([IO.Path]::GetDirectoryName($resolved) -ieq $parent -and [IO.Path]::GetFileName($resolved) -ceq $leaf) {
            Remove-Item -LiteralPath $resolved -Recurse -Force
        }
    }
}
