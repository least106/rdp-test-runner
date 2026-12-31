#requires -Version 5.1
# Real concurrent PowerShell dispatchers with synthetic WTS and scheduler, no desktop.
param([switch]$FullGrace)
$ErrorActionPreference='Stop'
$runner=& "$PSScriptRoot\..\Get-TestRunner.ps1"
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
    $entry="$PSScriptRoot\..\..\skills\rdp-test-runner\scripts\Invoke-RdpTest.ps1"
    $base="$lab\wait-$Id-$Until-$Seconds"
    $tokens=@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',('"{0}"' -f $entry),
        '-InstallRoot',('"{0}"' -f $lab),'-WaitSeconds',$Seconds)
    if ($Until -eq 'recover') { $tokens+=@('-Action','recover') }
    else { $tokens+=@('-Action','wait','-JobId',$Id,'-Until',$Until) }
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
    if ($State -eq 'batch') { return $reply }
    Require ($reply.id -ceq $Observer.id -and $reply.state -ceq $State) "Unexpected receipt for $($Observer.id)."
    $reply
}
function Invoke-TestCli([string[]]$Tokens,[int]$Expected=0,[string]$Pattern) {
    $ErrorActionPreference='Continue'
    $raw=@(& $ps -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $cli @Tokens 2> "$lab\err.txt")
    $rc=$LASTEXITCODE
    $err=Get-Content -Raw -LiteralPath "$lab\err.txt"
    if ($rc -ne $Expected -or ($Pattern -and $err -notlike $Pattern)) { throw "Unexpected exit $rc for $Tokens. $err $raw" }
    if (!$Pattern) { ConvertFrom-RdpJson ($raw -join ' ') }
}
function Submit-Probe([string]$Id) { Invoke-TestCli @('probe','--session','3','--request-id',$Id,'--wait','0') }
function Wait-ForFile([string]$File,[int]$Timeout=16) {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while (![IO.File]::Exists($File)) {
        if ($clock.Elapsed.TotalSeconds -gt $Timeout) { throw "Missing queue evidence: $File" }
        Start-Sleep -Milliseconds 150
    }
}
try {
    foreach ($dir in $inbox,"$lab\state\jobs","$lab\registry","$lab\snapshots") { [void][IO.Directory]::CreateDirectory($dir) }
    foreach ($file in 'Common.ps1','Session.ps1','Session.cs','Queue.cs','Dispatch.cs','ReviewFingerprints.cs','rdp-test.ps1','Queue.ps1','ExitChoices.ps1','Register-Project.ps1','JobProcess.cs') {
        [IO.File]::WriteAllText("$lab\$file",[IO.File]::ReadAllText("$runner\$file").Replace('Local\RdpTestRunner.QueueActive',"Local\$leaf.active"))
    }
    . "$runner\AutoDesktop.ps1"
    # Exercise the production precompiled assembly in every child dispatcher.
    New-RdpCoreBinary "$lab\RdpCore.dll"
    # The original FIFO coordinator may be a legacy host. Exercise its
    # compiler and runtime from PS7 without invoking Windows PowerShell.
    New-RdpFrameworkImage "$lab\Sample.exe" @([IO.File]::ReadAllText("$runner\HostBudget.cs"),@'
class Sample {
    static int Main() {
        var s=SandboxLab.HostBudget.Sample();
        return s.CpuPercent>=0 && s.CpuPercent<=100 && s.FreeMiB>=0 && s.CommitFreeMiB>=0 ? 0 : 1;
    }
}
'@)
    $sampleProcess=[Diagnostics.Process]::Start([Diagnostics.ProcessStartInfo]@{
        FileName="$lab\Sample.exe";UseShellExecute=$false;CreateNoWindow=$true})
    try{Require ($sampleProcess.WaitForExit(10000) -and !$sampleProcess.ExitCode) 'Framework sampler unavailable.'}
    finally{$sampleProcess.Dispose()}
    'PASS native capacity sampling under the .NET Framework compiler and runtime'
    New-RdpFrameworkImage "$lab\RdpCleanup.exe" @('[assembly:System.Reflection.AssemblyVersion("0.2.20.0")] public class CheckVersion { public static void Main() {} }')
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
    [IO.File]::AppendAllText("$lab\Queue.ps1", [Environment]::NewLine + @'
function Get-RdpCapacitySample {
    $pressure=Join-Path $PSScriptRoot 'simulated-pressure'
    if ([IO.File]::Exists($pressure)) {
        [IO.File]::WriteAllText("$pressure.observed",'1')
        return [pscustomobject]@{FreeMiB=3300;CommitFreeMiB=65536;CpuPercent=5}
    }
    [pscustomobject]@{FreeMiB=65536;CommitFreeMiB=65536;CpuPercent=5}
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
    $second=Invoke-TestCli @('probe','--session','3','--request-id',$b,'--wait','0','--impact','blocking')
    Require ($second.estimate.urgency.level -ceq 'elevated' -and $second.estimate.urgency.reason -ceq 'blockingNextStep') 'Impact hint missing'
    $third=Invoke-TestCli @('probe','--session','3','--request-id',$c,'--wait','1') 3
    $list=Invoke-TestCli @('queue')
    Require ($third.waitExpired -and $list.count -eq 3 -and $second.position -eq 2 -and
        ($list.items.id -join ',') -ceq "$a,$b,$c" -and ![IO.File]::Exists("$lab\order.txt")) 'Conflicting or reordered requests.'
    $eta=Invoke-TestCli @('status',$b)
    Require ($first.estimate.wait.reason -ceq 'dispatchPending' -and $second.estimate.ahead -eq 1 -and
        $third.estimate.ahead -eq 2 -and $list.items[1].estimate.execution.reason -ceq 'insufficientHistory' -and
        $eta.estimate.ahead -eq 1 -and $null -eq $eta.estimate.wait.typicalSeconds -and
        !(Read-RdpJson "$inbox\$b.turn.json").estimate) 'Prediction altered the FIFO or was missing from a live reply.'
    'PASS shared lock and unknown history report no ETA without changing the tickets'
    $before=(Get-FileHash "$inbox\$b.turn.json").Hash
    $late=Invoke-TestCli @('status',$b,'--needed-by','2000-01-01T00:00:00Z')
    $repeat=Invoke-TestCli @('probe','--session','3','--request-id',$b,'--wait','0','--impact','background')
    Invoke-TestCli @('status',$b,'--needed-by','2020-01-01') 1 '*needed-by*'
    Invoke-TestCli @('cancel',$b,'--impact','blocking') 1 '*Unexpected*'
    Require ($late.estimate.urgency.level -ceq 'high' -and $late.estimate.urgency.reason -ceq 'deadlinePassed' -and
        $eta.estimate.urgency.level -ceq 'unknown' -and $list.items[1].estimate.urgency.level -ceq 'unknown' -and
        $repeat.estimate.urgency.level -ceq 'low' -and $repeat.id -ceq $b -and $repeat.position -eq 2 -and
        $before -ceq (Get-FileHash "$inbox\$b.turn.json").Hash -and !(Test-Path "$inbox\$b.cancel") -and
        [IO.File]::ReadAllText("$inbox\$b.turn.json") -notmatch 'blocking|neededBy|--impact|urgency') 'Hints escaped into the queue'
    'PASS one-call urgency does not persist, cancel, reorder, change intent or resubmit'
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
    $firstTiming=(Read-RdpJson "$inbox\$a.dispatch.json").timing
    $lastTiming=(Read-RdpJson "$inbox\$c.dispatch.json").timing
    Require ($firstTiming.sharedLockBusyChecks -gt 0 -and $firstTiming.taskBusyChecks -eq 0 -and
        $lastTiming.sharedLockBusyChecks -eq 0 -and $lastTiming.pumpAt -ceq $firstTiming.pumpAt -and
        [DateTimeOffset]$firstTiming.headAt -le [DateTimeOffset]$firstTiming.validationAt -and
        [DateTimeOffset]$lastTiming.headAt -ge [DateTimeOffset]$firstTiming.validationAt -and
        $null -ne $lastTiming.gateWaitMs -and $null -ne $lastTiming.publishMs -and
        !(Read-RdpJson "$inbox\$c.json").timing) 'Lost or leaked queue timing evidence.'
    'PASS dispatch timing counts only its own busy checks and stays out of the request'
    . "$lab\Session.ps1"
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
    & {
        function Get-RdpLogonTime([int]$Session) {
            Require ($Session -eq 3) 'Wrong WTS lookup.'
            if ($scenario -eq 'unavailable') { throw 'WTS query failed.' }
            if ($scenario -eq 'before' -or ($scenario -eq 'during' -and $fixture.resolved)) { return 224L }
            223L
        }
        function Get-RdpLiveHost {
            if ($scenario -eq 'managed' -and $fixture.resolved) { [pscustomobject]@{session=3;token='managed'} }
        }
        function Resolve-RdpSuite {
            $fixture.resolved=$true
            [pscustomobject]@{Snapshot='stable';RegistrationId=if ($scenario -eq 'registration') {'c'*32} else {'e'*32}}
        }
        function Get-RdpRequirements { [pscustomobject]@{requiresAdministrator=$false;requiresInteraction=$true} }
        $task=[pscustomobject]@{calls=0}
        $task|Add-Member ScriptMethod RunEx {
            $this.calls++
            [pscustomobject]@{InstanceGuid=[guid]::NewGuid()}
        }
        foreach ($scenario in 'before','during','managed','unavailable','registration','valid') {
            $fixture=@{resolved=$false}
            $id=[guid]::NewGuid().ToString('N')
            $turn=New-RdpTurn $identity $id 'run' 'sample' 'one' @()
            $turn.request=[pscustomobject]@{id=$id;mode='run';project='sample';suite='one';snapshot='stable'
                targetUserSid=$sid;targetAccount='lab\test';originSessionId=1;targetSessionId=3
                allowCurrent=$false;interactive=$true;managed=$false;requireAutoApproval=$false
                requestedAt=$null;externalLogon='223';externalRegistration=('e'*32)}
            Write-RdpJson "$inbox\$id.turn.json" $turn
            Invoke-RdpDispatch $cfg $identity $inbox $turn $task
            if ($scenario -eq 'valid') {
                Require ($task.calls -eq 1 -and (Read-RdpJson "$inbox\$id.json").externalLogon -ceq '223') 'External logon was lost.'
                [IO.File]::Delete("$inbox\$id.turn.json")
                continue
            }
            $end=Read-RdpJson "$inbox\$id.queue-end.json"
            $expected=if ($scenario -eq 'registration') { 'externalRegistrationChanged' } else { 'externalSessionChanged' }
            Require (!$task.calls -and !$end.dispatched -and $end.reason -ceq $expected -and
                $fixture.resolved -eq ($scenario -in 'during','managed','registration') -and ![IO.File]::Exists("$inbox\$id.json") -and
                ![IO.File]::Exists("$inbox\$id.turn.json")) "External desktop drift ignored in $scenario."
        }
    }
    'PASS external logon and ownership rechecked before and after queued snapshot validation'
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
        $record|Add-Member NoteProperty protocol 2
        $record|Add-Member NoteProperty inputDesktop 'Default'
        $record|Add-Member NoteProperty managed $false
        $record|Add-Member NoteProperty interactive $false
        Write-RdpJson "$dir\started.json" $record
        $seen=Receive-Receipt $onStart 0 'running'
        Require ($seen.session -eq 3 -and $seen.mode -ceq 'probe') 'Verified session missing on start.'
        Require (!$onEnd.process.HasExited) 'Started was reported as finished.'
        $later=@(1..3 | ForEach-Object { (Submit-Probe ([guid]::NewGuid().ToString('N'))).id })
        $target=$later[2]
        $original=Read-RdpJson "$inbox\$target.turn.json"
        $null=Invoke-TestCli @('prioritize',$slow) 1 '*Only a queued*'
        $promoted=Invoke-TestCli @('prioritize',$target)
        $hash=(Get-FileHash "$inbox\$target.turn.json").Hash
        $repeat=Invoke-TestCli @('prioritize',$target)
        $ordered=@($target,$later[0],$later[1])
        $next=Invoke-TestCli @('status',$target)
        Require (($promoted.items.id -join ',') -ceq "$slow,$($ordered -join ',')" -and $promoted.items[0].state -eq 'running' -and
            ($repeat.items.id -join ',') -ceq ($promoted.items.id -join ',') -and $next.prioritized -and $next.position -eq 2 -and
            $next.sequence -eq $original.sequence -and $next.queuedAt -ceq $original.queuedAt -and
            $hash -ceq (Get-FileHash "$inbox\$target.turn.json").Hash -and ![IO.File]::Exists("$inbox\$target.json")) 'Priority disturbed active work, timestamps or the remaining FIFO.'
        $record.state='testFailed'
        $record.exitCode=23
        Write-RdpJson "$dir\result.json" $record
    } finally { $claim.Dispose() }
    $null=Receive-Receipt $onEnd 23 'testFailed'
    $null=Receive-Receipt (Start-ReceiptWait $slow 'started') 23 'testFailed'
    'PASS scheduled, running and finished are distinct and reattaching preserves the test failure'
    Wait-ForFile "$lab\state\jobs\$($ordered[-1])\result.json"
    $null=Invoke-TestCli @('prioritize',$target) 1 '*Only a queued*'
    Require (((Get-Content "$lab\order.txt" -Tail 3) -join ',') -ceq ($ordered -join ',') -and
        (Invoke-TestCli @('queue')).count -eq 0) 'Priority did not dispatch next or a completed test replayed.'
    'PASS user priority after an active worker, original receipt, stable remaining order and inert retries'
    & "$PSScriptRoot\..\support\New-PermissionFixture.ps1" -Destination "$lab\fixture"
    $manifest="$lab\fixture\desktop-tests.json"
    $null=& "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid
    if ($PSVersionTable.PSVersion.Major -eq 7) {
        $plan=@('run','--project','permission-check-023','--suite','native','--session','3','--wait','0','--start-reserve-mib')
        $null=Invoke-TestCli ($plan+'-1') 1 '*Invalid start memory reserve*'
        $lock=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
        $pending=Invoke-TestCli ($plan+'3328')
        $key=$pending.id
        $pressure="$lab\simulated-pressure"
        [IO.File]::WriteAllText($pressure,'1')
        $lock.Dispose();$lock=$null
        Wait-ForFile "$pressure.observed"
        $turn=Read-RdpJson "$inbox\$key.turn.json"
        Require ($turn.request.startReserveMiB -eq 3328 -and ![IO.File]::Exists("$inbox\$key.json")) 'Insufficient capacity failed to hold the original ticket.'
        [IO.File]::Delete($pressure)
        Wait-ForFile "$lab\state\jobs\$key\result.json"
        $sample=(Read-RdpJson "$inbox\$key.json").startCapacity
        Require ($sample.requiredMiB -eq 3328 -and $sample.freeMiB -ge 3328 -and $sample.cpuPercent -lt 85) 'No passing dispatch sample.'
        Require (@(Get-Content "$lab\order.txt" | Where-Object {$_ -ceq $key}).Count -eq 1) 'Capacity recovery replayed a task.'
        'PASS late memory pressure at the queue head, automatic dispatch once after recovery'
    }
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

    # Stub only WTS / process checks for the no-desktop fixture.
    [IO.File]::AppendAllText("$lab\Queue.ps1",[Environment]::NewLine+@'
function Get-RdpGuardState($App,$Session) {
    $file="$PSScriptRoot\$($App.pid).observed"
    if ([IO.File]::Exists($file)) { return [IO.File]::ReadAllText($file) }
    return 'present'
}
function Test-RdpReminderTarget($Config,$Identity,$Job,$Source) {
    return ![IO.File]::Exists("$PSScriptRoot\gone")
}
'@)
    foreach ($case in 'expired','keep','busy','showUac','retry') {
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
            Invoke-TestCli ($choice+'showUac'+'--retry-after-approval-timeout') 1 '*expired*'
            Invoke-TestCli ($choice+'showUac') 1 '*expired*'
            Require ($pending.exitReview.state -eq 'expired') 'No-answer expiry not recorded.'
            continue
        }
        Require ($pending.exitDelivery.stage -ceq 'notReceived' -and
            $pending.exitDelivery.codexApproval -ceq 'notObservable') 'Inferred approval from a missing receipt.'
        if ($case -eq 'busy') {
            $held=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
            try { $reply=Invoke-TestCli ($choice+'showUac') 4 }
            finally { $held.Dispose() }
            $busyId=$id
            $busyOffer=$offer
            Require ($reply.reminderPending -and $reply.exitReview.state -eq 'busy' -and !(Test-Path "$inbox\$offer.turn.json")) 'Busy review was queued.'
        } elseif ($case -eq 'keep') {
            Invoke-TestCli ($choice+'keep'+'--retry-after-approval-timeout') 1 '*Retry requires*'
            $reply=Invoke-TestCli ($choice+'keep')
            Require ($reply.exitReview.state -eq 'kept') 'Keep was lost.'
        } elseif ($case -eq 'retry') {
            $retry=$choice+'showUac'+'--retry-after-approval-timeout'
            [IO.File]::WriteAllText("$lab\gone",'')
            try { Invoke-TestCli $retry 1 '*No retry*' } finally { [IO.File]::Delete("$lab\gone") }
            Require (!(Test-Path "$inbox\$offer.review-attempt.json")) 'Changed target dispatched.'
            $reply=Invoke-TestCli $retry
            Require ($reply.exitDelivery.codexApproval -ceq 'timeoutReported' -and
                $reply.exitDelivery.stage -ceq 'declined' -and $reply.exitDelivery.notify) 'Retry lost the refusal receipt.'
        } else {
            Invoke-TestCli @('review',$id,'--offer',$id,'--choice','showUac') 1 '*mismatched*'
            $reply=Invoke-TestCli ($choice+'showUac')
            Require ($reply.exitReview.state -eq 'declined' -and $reply.exitReview.reviewJobId -eq $offer) 'Wrong follow-up receipt.'
        }
        Invoke-TestCli ($choice+'showUac') 1 '*already consumed*'
        Invoke-TestCli ($choice+'showUac'+'--retry-after-approval-timeout') 1 '*already consumed*'
        Require (!$reply.reviewPending -and $reply.state -eq 'passed' -and
            ([IO.File]::Exists("$inbox\$offer.json") -eq ($case -in 'showUac','retry')) -and
            $hash -ceq (Get-FileHash "$dir\result.json").Hash) 'Review changed the test result or dispatched unexpectedly.'
    }
    'PASS ignored, expired, kept, busy, explicit, wrong and replayed exit choices with immutable test results'

    # Retain a completed run's original turn while two real PS callers wait.
    function New-HandoffRun([int]$Grace=60, [switch]$BeforeResult, [switch]$Failed) {
        $key=[guid]::NewGuid().ToString('N')
        $folder="$lab\state\jobs\$key"
        [void][IO.Directory]::CreateDirectory($folder)
        $request=Read-RdpJson "$inbox\$id.json"
        $request.id=$key
        $request | Add-Member NoteProperty cleanupGraceSeconds $Grace
        $request | Add-Member NoteProperty requestedAt ([datetime]::UtcNow.ToString('o'))
        $result=Read-RdpJson "$dir\result.json"
        $result.id=$result.activity.id=$key
        $result.exitReview.offerId=[guid]::NewGuid().ToString('N')
        $result.exitReview.offeredAt=[datetime]::UtcNow.ToString('o')
        if ($Failed) {
            $result.state='testFailed'
            $result.exitCode=19
            $result|Add-Member -NotePropertyMembers @{stage='test';reason='processExit';processExitCode=19}
            $result.activity|Add-Member -NotePropertyMembers @{rootExitCode=19;rootExitedAt=$result.exitReview.offeredAt
                exitSource='processExit';rootTerminationRequested=$false}
        }
        $turn=New-RdpTurn $identity $key run demo check @()
        $turn.request=$request
        Write-RdpJson "$inbox\$key.json" $request
        Write-RdpJson "$inbox\$key.turn.json" $turn
        if (!$BeforeResult) { Write-RdpJson "$folder\result.json" $result }
        $result
    }

    [IO.File]::WriteAllText("$lab\legacy.ps1",@'
param($Id)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\Session.ps1"
. "$PSScriptRoot\AutoDesktop.ps1"
. "$PSScriptRoot\Queue.ps1"
$config=Read-RdpJson "$PSScriptRoot\runner.json"
$identity=Get-RdpExecutionIdentity
$slot=Enter-RdpLocalTurn $config $identity $Id legacy other smoke
try { [IO.File]::AppendAllText("$PSScriptRoot\order.txt",$Id+[Environment]::NewLine) }
finally { Exit-RdpLocalTurn $slot }
'@)
    function New-BlockedRun {
        $item=New-HandoffRun -Grace 0 -BeforeResult
        $item | Add-Member NoteProperty handoffGuard @{instances=@(
            @{pid=900111;image='Render.exe';created='132020000000000000';fullscreen=$false;highLoad=$true}
            @{pid=900112;image='View.exe';created='132020000000000001';fullscreen=$true;highLoad=$false}
        )}
        Write-RdpJson "$lab\state\jobs\$($item.id)\result.json" $item
        $item
    }
    $heavy=New-BlockedRun
    $v=Invoke-TestCli @('pause')
    Require ($v.paused -and $v.handoffBlocked -and $v.blockingApps.Count -eq 2) 'Pause lost guarded applications.'
    $p=Submit-Probe ([guid]::NewGuid().ToString('N'))
    $v=Invoke-TestCli @('prioritize',$p.id)
    Require ($v.paused -and $v.handoffBlocked -and $v.items[0].id -eq $heavy.id -and $v.items[1].prioritized -and
        !(Test-Path "$inbox\$($p.id).json")) 'Priority bypassed a pause or guard.'
    $v=Invoke-TestCli @('resumeQueue')
    Require (!$v.paused -and $v.items[0].state -eq 'blockedByApps' -and $v.items[1].id -eq $p.id) 'Resume ignored the active guard.'
    Require (!$v.items[0].waitingClientAction -and $v.items[1].waitingClientAction -ceq 'waitForHandoff' -and
        (Invoke-TestCli @('status',$p.id)).waitingClientAction -ceq 'waitForHandoff') 'Only followers should receive handoff advice.'
    $v=Invoke-TestCli @('review',$heavy.id,'--offer',$heavy.exitReview.offerId,'--choice','keep')
    Require ($v.handoffBlocked -and $v.exitReview.state -eq 'kept') 'Keep overrode a guard.'
    [IO.File]::WriteAllText("$lab\900111.observed",'exited')
    [IO.File]::WriteAllText("$lab\900112.observed",'unknown')
    $v=Invoke-TestCli @('queue')
    Require ($v.handoffBlocked -and $v.blockingApps.Count -eq 1 -and $v.blockingApps[0].state -eq 'unknown' -and
        !(Test-Path "$inbox\$($p.id).json")) 'Partial exit or access denial released a blocked job.'
    [IO.File]::WriteAllText("$lab\900112.observed",'replaced')
    Wait-ForFile "$lab\state\jobs\$($p.id)\result.json"
    [IO.File]::Delete("$lab\900111.observed")
    [IO.File]::Delete("$lab\900112.observed")
    'PASS zero grace, pause, resume, keep, partial exit and PID recycling during guarded handoff'

    $heavy=New-BlockedRun
    $null=Invoke-TestCli @('pause')
    $p=Submit-Probe ([guid]::NewGuid().ToString('N'))
    $null=Invoke-TestCli @('allowHandoff',$p.id) 1 '*blocked original*'
    $v=Invoke-TestCli @('allowHandoff',$heavy.id)
    Require (!$v.handoffBlocked -and $v.paused -and $v.count -eq 1 -and !(Test-Path "$inbox\$($p.id).json")) 'Override cleared an independent pause.'
    $null=Invoke-TestCli @('review',$heavy.id,'--offer',$heavy.exitReview.offerId,'--choice','showUac') 1 '*consumed*'
    $v=Invoke-TestCli @('status',$heavy.id)
    Require ($v.handoffOverridden -and !$v.reviewPending -and !$v.handoffBlocked) 'Release was not recorded.'
    $null=Invoke-TestCli @('resumeQueue')
    Wait-ForFile "$lab\state\jobs\$($p.id)\result.json"
    'PASS one original guard can be released without resuming a pause or approving a review'

    $null=Invoke-TestCli @('pause')
    $p=Submit-Probe ([guid]::NewGuid().ToString('N'))
    Require ($p.position -eq 1 -and $p.paused -and !$p.dispatched -and !$p.handoffBlocked) 'Empty paused queue dispatched.'
    $null=Invoke-TestCli @('resumeQueue')
    Wait-ForFile "$lab\state\jobs\$($p.id)\result.json"
    $heavy=New-BlockedRun
    $null=Invoke-TestCli @('pause')
    $p=Submit-Probe ([guid]::NewGuid().ToString('N'))
    $v=Invoke-TestCli @('review',$heavy.id,'--offer',$heavy.exitReview.offerId,'--choice','showUac')
    Require ($v.exitReview.state -eq 'declined' -and $v.handoffBlocked) 'Declined review bypassed the guard.'
    $v=Invoke-TestCli @('resumeQueue')
    Require ($v.handoffBlocked -and !(Test-Path "$inbox\$($p.id).json")) 'Resume after refusal should keep the guard.'
    $null=Invoke-TestCli @('allowHandoff',$heavy.id)
    Wait-ForFile "$lab\state\jobs\$($p.id)\result.json"
    'PASS pause on empty queue and explicit review of a guarded turn during pause, with refusal'

    # An external lock can defer the guarded owner's first choice. Its own
    # queue ticket and a waiting probe must not prevent the one idle reminder.
    $heavy=New-BlockedRun
    $null=Invoke-TestCli @('pause')
    $p=Submit-Probe ([guid]::NewGuid().ToString('N'))
    $lock=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    try {
        $deferred=Invoke-TestCli @('review',$heavy.id,'--offer',$heavy.exitReview.offerId,'--choice','showUac') 4
        $waiting=Invoke-TestCli @('recover','--wait','4') 3
        Require ($deferred.reminderPending -and !$waiting.reminderClaimed -and $waiting.waitExpired) 'Shared lock bypassed during guard recovery.'
    } finally { $lock.Dispose();$lock=$null }
    $free=[DateTimeOffset]::UtcNow
    $batch=Invoke-TestCli @('recover','--wait','15')
    $own=$batch.items[0]
    Require ($batch.reminderClaimed -and $batch.count -eq 1 -and $own.id -ceq $heavy.id -and
        ([DateTimeOffset]::Parse($own.claimedAt)-$free).TotalSeconds -ge 2.9 -and
        !(Test-Path "$inbox\$busyId.reminder-claim.json") -and !(Test-Path "$inbox\$($own.offerId).json") -and
        !(Test-Path "$inbox\$($p.id).json")) 'Wrong, early or unsolicited reminder for a protected head.'
    $null=Invoke-TestCli @('delivered',$own.id,'--offer',$own.offerId)
    $v=Invoke-TestCli @('review',$own.id,'--offer',$own.offerId,'--choice','showUac')
    Require ($v.exitReview.state -ceq 'declined' -and $v.handoffBlocked) 'The reminder released the guard or failed to bind the new choice.'
    $v=Invoke-TestCli @('allowHandoff',$heavy.id)
    Require ($v.paused -and !$v.handoffBlocked -and !(Test-Path "$inbox\$($p.id).json")) 'Guard recovery lost the manual pause.'
    $null=Invoke-TestCli @('resumeQueue')
    Wait-ForFile "$lab\state\jobs\$($p.id)\result.json"
    'PASS only the guarded owner receives a reminder after a busy choice, preserving pause, shared lock and follower'

    & {
        $head=[RdpTest.Ticket]::new($heavy.id,'run',1,[DateTimeOffset]::UtcNow)
        $head.Origin=1
        $head.Published=$head.Completed=$head.Blocked=$true
        $other=[RdpTest.Ticket]::new($p.id,'run',2,[DateTimeOffset]::UtcNow)
        $rows=@(@{queueTicket=$head},@{queueTicket=$other})
        Require ((Get-RdpReminderScope $rows 1) -ceq $head.Id -and !(Get-RdpReminderScope $rows 4)) 'Guard reminder scope lost its owner.'
        $other.Published=$true
        Require (!(Get-RdpReminderScope $rows 1)) 'Active worker ignored.'
        $other.Published=$false
        $other.Local=$true
        Require (!(Get-RdpReminderScope $rows 1)) 'Active maintenance ignored.'
        $other.Local=$false
        $other.HoldUntil=[DateTimeOffset]::UtcNow.AddMinutes(1).ToString('o')
        Require (!(Get-RdpReminderScope $rows 1)) 'Another reservation ignored.'
        $other.HoldUntil=$null
        $head.Blocked=$false
        Require (!(Get-RdpReminderScope $rows 1)) 'Released guard retained a reservation.'
    }
    'PASS guarded reminder refuses another session, running worker, local maintenance, concurrent reservation and released guard'

    $heldJob=New-HandoffRun -BeforeResult -Failed
    $heldId=$heldJob.id
    $offerKey=$heldJob.exitReview.offerId
    $partner=[guid]::NewGuid().ToString('N')
    $tokens=@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',('"{0}"' -f "$lab\legacy.ps1"),$partner)
    $child=Start-Process -FilePath $ps -ArgumentList $tokens -WindowStyle Hidden -PassThru -RedirectStandardError "$lab\legacy.err"
    $null=$child.Handle
    $observers.Add($child)
    Wait-ForFile "$inbox\$partner.turn.json"
    $p=Submit-Probe ([guid]::NewGuid().ToString('N'))
    $heldJob.exitReview.offeredAt=[datetime]::UtcNow.ToString('o')
    Write-RdpJson "$lab\state\jobs\$heldId\result.json" $heldJob
    $pending=Invoke-TestCli @('status',$heldId) 19
    $view=Invoke-TestCli @('queue')
    $until=$pending.exitReview.handoffUntil
    Require ($pending.reviewPending -and $until -and $view.count -eq 3 -and
        $view.items[0].state -ceq 'awaitingExitChoice' -and $view.items[0].handoffUntil -ceq $until -and
        !$view.items[0].waitingClientAction -and $view.items[1].waitingClientAction -ceq 'waitForHandoff' -and
        $view.items[2].waitingClientAction -ceq 'waitForHandoff' -and
        $view.items[1].id -ceq $partner -and $view.items[2].id -ceq $p.id -and
        ([datetimeoffset]::Parse($until)-[datetimeoffset]::Parse($heldJob.exitReview.offeredAt)).TotalSeconds -eq 60) 'Lost the failed test handoff.'
    $null=Invoke-TestCli @('review',$heldId,'--offer',$partner,'--choice','showUac') 1 '*mismatched*'
    Require ((Invoke-TestCli @('queue')).items[0].handoffUntil -ceq $until) 'A recheck extended or consumed the handoff.'
    'PASS failed result is visible immediately while legacy and async submissions wait for the original deadline'
    [IO.File]::WriteAllText("$lab\$offerKey.defer",'')
    $chosen=Invoke-TestCli @('review',$heldId,'--offer',$offerKey,'--choice','showUac')
    $view=Invoke-TestCli @('queue')
    Require ($chosen.exitReview.state -ceq 'requested' -and $chosen.exitCode -eq 19 -and
        $view.items[0].id -ceq $offerKey -and $view.items[0].mode -ceq 'review' -and
        !$view.items[0].waitingClientAction -and $view.items[1].waitingClientAction -ceq 'waitForHandoff' -and
        $view.items[2].waitingClientAction -ceq 'waitForHandoff' -and
        !$child.HasExited -and !(Test-Path "$inbox\$partner.local") -and !(Test-Path "$inbox\$($p.id).json")) 'Review lost the original slot.'
    $folder="$lab\state\jobs\$offerKey"
    [void][IO.Directory]::CreateDirectory($folder)
    Require ($chosen.exitReview.uacRequested -eq $false -and !$chosen.exitReview.uacRequestedAt) 'Dispatch is not Windows consent.'
    Require ($chosen.exitDelivery.stage -ceq 'preparing') 'Worker dispatch mistaken for a Windows request.'
    [IO.File]::WriteAllText("$folder\uac.request",'')
    $attempted=Invoke-TestCli @('status',$heldId) 19
    Require ($attempted.exitDelivery.stage -ceq 'windowsRequested') 'Missing Windows request receipt.'
    Require ($attempted.exitReview.uacRequested -and $attempted.exitReview.uacRequestedAt -and
        $attempted.exitReview.state -ceq 'requested') 'Missing pending Windows request evidence.'
    'PASS a pending worker and an attempted Windows prompt are distinguishable'
    Write-RdpJson "$folder\result.json" @{id=$offerKey;session=3;userSid=$sid;account='lab\test';submitterSid=$sid
        state='passed';exitCode=0;mode='review';project='demo';suite='check';snapshot='original';originSessionId=1
        reviewOf=$heldId;exitReview=@{state='declined';reviewJobId=$offerKey}}
    Wait-ForFile "$lab\state\jobs\$($p.id)\result.json"
    Require ($child.WaitForExit(5000) -and $child.ExitCode -eq 0 -and
        ((Get-Content "$lab\order.txt" -Tail 2) -join ',') -ceq "$partner,$($p.id)") 'FIFO did not resume after review.'
    $decline=Invoke-TestCli @('status',$heldId) 19
    Require ($decline.exitReview.state -eq 'declined' -and $decline.exitDelivery.windowsRequestAttempted) 'Decline lost Windows evidence or rewrote the failed test.'
    'PASS only explicit review inherits the slot, then legacy and async callers run in FIFO order'

    $heldJob=New-HandoffRun
    $p=Submit-Probe ([guid]::NewGuid().ToString('N'))
    Require ($p.position -eq 2) 'Keep fixture did not start queued.'
    $reply=Invoke-TestCli @('review',$heldJob.id,'--offer',$heldJob.exitReview.offerId,'--choice','keep')
    Wait-ForFile "$lab\state\jobs\$($p.id)\result.json"
    Require ($reply.exitReview.state -eq 'kept' -and !(Test-Path "$inbox\$($heldJob.exitReview.offerId).json")) 'Keep dispatched a review.'
    'PASS keep releases a waiting project immediately without a review'

    $seconds=if ($FullGrace) { 60 } else { 4 }
    $heldJob=New-HandoffRun $seconds
    $p=Submit-Probe ([guid]::NewGuid().ToString('N'))
    Require ($p.position -eq 2) 'Silent fixture did not start queued.'
    Wait-ForFile "$inbox\$($p.id).json" ($seconds+16)
    $stamp=[datetimeoffset]::Parse((Read-RdpJson "$inbox\$($p.id).json").requestedAt)
    $delta=($stamp-[datetimeoffset]::Parse($heldJob.exitReview.offeredAt)).TotalSeconds
    $pending=Invoke-TestCli @('status',$heldJob.id)
    Require ($delta -ge $seconds -and $delta -lt ($seconds+10) -and !$pending.exitReview.handoffUntil -and $pending.reviewPending -and
        !(Test-Path "$inbox\$($heldJob.id).choice.json") -and !(Test-Path "$inbox\$($heldJob.exitReview.offerId).json")) 'Silence lost the deadline or triggered consent.'
    $slot=Enter-RdpLocalTurn $cfg $identity ([guid]::NewGuid().ToString('N')) legacy other smoke
    try { $reply=Invoke-TestCli @('review',$heldJob.id,'--offer',$heldJob.exitReview.offerId,'--choice','showUac') 4 }
    finally { Exit-RdpLocalTurn $slot }
    Require ($reply.reminderPending -and $reply.exitReview.state -eq 'busy') 'Late choice overtook another project.'
    # Exclude this synthetic reminder from the independent recovery cases below.
    [IO.File]::WriteAllText("$inbox\$($heldJob.id).cancel",'cancel')
    "PASS silence hands off after $delta seconds without UAC and a late busy choice still gets a reminder"

    $heldJob=New-HandoffRun 0
    Require (!(Invoke-TestCli @('queue')).count -and (Invoke-TestCli @('status',$heldJob.id)).reviewPending) 'Zero handoff disabled the offer.'
    $heldJob=New-HandoffRun
    Write-RdpJson "$inbox\$($heldJob.id).cleanup.json" @{id=$heldJob.id;session=3
        apps=@(@{pid=123;created=$heldJob.exitReview.created;exitObservedAt=[datetime]::UtcNow.ToString('o')})}
    Require (!(Invoke-TestCli @('queue')).count) 'Already exited target held the queue.'
    'PASS zero grace and a recorded manual exit allow immediate handoff'

    $heldJob=New-HandoffRun
    $held=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    try { $reply=Invoke-TestCli @('review',$heldJob.id,'--offer',$heldJob.exitReview.offerId,'--choice','showUac') 4 }
    finally { $held.Dispose() }
    Require ($reply.reminderPending -and $reply.exitReview.state -ceq 'busy' -and
        !(Test-Path "$inbox\$($heldJob.exitReview.offerId).json") -and !(Invoke-TestCli @('queue')).count) 'Grace bypassed a real shared lock.'
    [IO.File]::WriteAllText("$inbox\$($heldJob.id).cancel",'cancel')
    foreach ($reason in 'nothingToClose','manualReview','unavailable') {
        $none=New-HandoffRun -BeforeResult
        $none.exitReview.state=$reason
        Write-RdpJson "$lab\state\jobs\$($none.id)\result.json" $none
    }
    Require (!(Invoke-TestCli @('queue')).count) 'No actionable offer should reserve a slot.'
    'PASS an external lock wins even during grace and incomplete offers hold no slot'

    # Use the real reminder waiter against the synthetic scheduler. A late
    # submission must be able to run before either observer receives a question.
    function New-TestOffer([string]$Project='demo') {
        $key=[guid]::NewGuid().ToString('N')
        $offerKey=[guid]::NewGuid().ToString('N')
        $folder="$lab\state\jobs\$key"
        [void][IO.Directory]::CreateDirectory($folder)
        $rootJob=Read-RdpJson "$inbox\$id.json"
        $rootJob.id=$key
        $rootJob.project=$Project
        $result=Read-RdpJson "$dir\result.json"
        $result.id=$key
        $result.project=$Project
        if ($Project -eq 'other') {
            $rootJob.confirmCleanup.description=$result.confirmCleanup.description='Sample '+[char]0x4E2D+[char]0x6587
        }
        $result.activity.id=$key
        $result.exitReview.offerId=$offerKey
        $result.exitReview.offeredAt=[DateTime]::UtcNow.AddMinutes(-10).ToString('o')
        Write-RdpJson "$inbox\$key.json" $rootJob
        Write-RdpJson "$folder\result.json" $result
        Write-RdpJson "$inbox\$key.choice.json" @{id=$key;offerId=$offerKey;choice='busy';remind=$true
            chosenAt=[DateTime]::UtcNow.AddMinutes(-9).ToString('o')}
        return $key
    }
    $lock=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    $firstWait=Start-ReceiptWait $busyId reminder 34
    $otherWait=Start-ReceiptWait $busyId reminder 35
    $stopped=Receive-Receipt (Start-ReceiptWait $busyId reminder 1) 3 passed
    Require ($stopped.reminderPending -and $stopped.waitExpired -and !(Test-Path "$inbox\$busyId.reminder.json")) 'Timeout consumed reminder.'
    $probeId=[guid]::NewGuid().ToString('N')
    $probe=Submit-Probe $probeId
    Require ($probe.position -eq 1 -and $probe.state -eq 'queued') 'Idle waiter reserved a turn.'
    $lock.Dispose();$lock=$null
    Wait-ForFile "$lab\state\jobs\$probeId\result.json"
    Start-Sleep -Milliseconds 1150
    $fast=[guid]::NewGuid().ToString('N')
    $null=Submit-Probe $fast
    Wait-ForFile "$lab\state\jobs\$fast\result.json"
    $last=[IO.File]::GetCreationTimeUtc("$lab\state\jobs\$fast\result.json")
    $replies=@((Receive-Receipt $firstWait 0 passed),(Receive-Receipt $otherWait 0 passed))
    $fresh=@($replies|Where-Object reminderClaimed)
    $again=Invoke-TestCli @('remind',$busyId,'--wait','1')
    $new=$fresh[0].reminderClaim.offerId
    $issuedAt=[DateTimeOffset]::Parse($fresh[0].reminderClaim.claimedAt).UtcDateTime
    Require ($fresh.Count -eq 1 -and $new -and $new -cne $busyOffer -and !$fresh[0].reviewPending -and !$fresh[0].reminderIssued -and
        ($issuedAt-$last).TotalSeconds -ge 2.9 -and !$again.reminderClaimed -and !(Test-Path "$inbox\$busyId.reminder.json") -and !$again.reviewPending -and
        !(Test-Path "$inbox\$new.json") -and !(Test-Path "$inbox\$new.turn.json")) 'Duplicate reminder, early wake or unsolicited dispatch.'
    'PASS racing waiters, quick intervening test, reattach after timeout, no turn or UAC on notification'
    $null=Invoke-TestCli @('review',$busyId,'--offer',$new,'--choice','showUac') 1 '*already consumed*'
    $null=Invoke-TestCli @('delivered',$busyId,'--offer',$busyOffer) 1 '*mismatched*'
    $delivery=Invoke-TestCli @('delivered',$busyId,'--offer',$new)
    $duplicate=Invoke-TestCli @('delivered',$busyId,'--offer',$new)
    Require ($delivery.delivered -and $delivery.offerId -ceq $new -and $delivery.offeredAt -ceq $duplicate.offeredAt -and
        !(Test-Path "$inbox\$new.json")) 'Delivery retried, changed the deadline or launched a job.'
    'PASS a claim is not a delivery, an undelivered claim cannot authorize review, delivery is idempotent'
    Invoke-TestCli @('review',$busyId,'--offer',$busyOffer,'--choice','showUac') 1 '*already consumed*'
    $lock=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    $lost=Invoke-TestCli @('review',$busyId,'--offer',$new,'--choice','showUac') 4
    $lock.Dispose();$lock=$null
    $ended=Invoke-TestCli @('remind',$busyId,'--wait','5')
    Require ($lost.exitReview.state -ceq 'busy' -and !$lost.reminderPending -and !$ended.reminderClaimed -and
        !(Test-Path "$inbox\$new.json")) 'Second conflict repeated the reminder or queued consent.'
    'PASS second busy response is final and the first selection cannot be replayed'

    $key=New-TestOffer
    $asked=Invoke-TestCli @('remind',$key,'--wait','15')
    Require ($asked.reminderClaimed -and !$asked.reviewPending -and $asked.reminderPending) 'Missing original claim.'
    $abandoned=$asked.reminderClaim.offerId
    $short=Invoke-TestCli @('recover','--wait','1') 3
    Require ($short.waitExpired -and !$short.reminderClaimed) 'Unexpired claim was stolen.'
    $claim=Read-RdpJson "$inbox\$key.reminder-claim.json"
    $claim.claimedAt=[DateTimeOffset]::UtcNow.AddSeconds(-61).ToString('o')
    Write-RdpJson "$inbox\$key.reminder-claim.json" $claim -Replace
    $null=Invoke-TestCli @('delivered',$key,'--offer',$abandoned) 1 '*stale*'
    $recovery=Invoke-TestCli @('recover','--wait','15')
    $latest=$recovery.items[0].offerId
    Require ($recovery.count -eq 1 -and $recovery.reminderClaimed -and $latest -cne $abandoned) 'Claim did not transfer.'
    $null=Invoke-TestCli @('delivered',$key,'--offer',$abandoned) 1 '*stale*'
    $null=Invoke-TestCli @('delivered',$key,'--offer',$latest)
    $asked=Invoke-TestCli @('status',$key)
    Require ($asked.exitReview.reminded -and $asked.exitReview.offerId -ceq $latest -and !$asked.reminderPending) 'No delivery.'
    $null=Invoke-TestCli @('review',$key,'--offer',$abandoned,'--choice','showUac') 1 '*already consumed*'
    'PASS claim expiry transfers an unasked reminder to another client and fences off all stale replies'
    $args2=@('review',$key,'--offer',$asked.exitReview.offerId,'--choice','showUac')
    $resolved=Invoke-TestCli $args2
    Invoke-TestCli $args2 1 '*already consumed*'
    Require ($resolved.exitReview.state -ceq 'declined' -and $resolved.exitReview.reviewJobId -ceq $asked.exitReview.offerId) 'Reminder did not bind the reply.'
    'PASS new 5-minute choice after a long queue dispatches only once on explicit reply'

    # An active per-ID listener has priority. Simulate an interrupted chat by
    # ending only this test's local waiting client, never a queue worker.
    $x=New-TestOffer
    $lock=[IO.File]::Open("$lab\external.lock",'Open','ReadWrite','None')
    $original=Start-ReceiptWait $x reminder 30
    . "$runner\Queue.ps1"
    $name='Local\RdpTestRunner.Reminder.'+(Get-RdpIntent @($inbox.ToUpperInvariant(),$x))
    $watch=[Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $existing=$null
        if ([Threading.Mutex]::TryOpenExisting($name,[ref]$existing)) { $existing.Dispose();break }
        Require ($watch.Elapsed.TotalSeconds -lt 5) 'Original listener did not claim the reminder.'
        Start-Sleep -Milliseconds 80
    }
    $quiet=Invoke-TestCli @('recover','--wait','5')
    Require ($quiet.ownedElsewhere -eq 1 -and !$quiet.reminderClaimed -and !$quiet.items.Count) 'A scan displaced the original waiter.'
    $original.process.Kill()
    Require ($original.process.WaitForExit(3000)) 'Test listener still alive.'
    $timed=Invoke-TestCli @('recover','--wait','1') 3
    Require ($timed.waitExpired -and !$timed.reminderClaimed -and !(Test-Path "$inbox\$x.reminder.json")) 'Recovery timeout consumed the notice.'
    'PASS original listener wins, interruption releases ownership, a short recovery timeout preserves the deadline'

    $y=New-TestOffer 'other'
    foreach ($bad in 'owner','origin','cancel','released','manual','failed','reply','late','corrupt','description') {
        $z=New-TestOffer
        $rPath="$lab\state\jobs\$z\result.json"
        $badJob=Read-RdpJson $rPath
        switch ($bad) {
            owner { $badJob.submitterSid='S-1-5-18' }
            origin { $badJob.originSessionId=4 }
            cancel { [IO.File]::WriteAllText("$inbox\$z.cancel",'cancel') }
            released { Write-RdpJson "$inbox\$z.allow.json" @{id=$z} }
            manual { $badJob.interactive=$false }
            failed { $badJob.state='testFailed';$badJob.exitCode=1 }
            reply { Write-RdpJson "$inbox\$z.reply.json" @{} }
            late { $badJob.exitReview.offeredAt=[datetime]::UtcNow.AddHours(-2).ToString('o') }
            corrupt { [IO.File]::WriteAllText("$inbox\$z.choice.json",'{') }
            description { $badJob.confirmCleanup.description='Unbound description' }
        }
        Write-RdpJson $rPath $badJob -Replace
    }
    $preview=Invoke-TestCli @('recover','--wait','0')
    Require ($preview.pendingCount -eq 2 -and !$preview.items.Count -and !$preview.reminderClaimed -and
        !(Test-Path "$inbox\$x.reminder.json") -and !(Test-Path "$inbox\$y.reminder.json")) 'Discovery disclosed or consumed a choice.'
    $null=Invoke-TestCli @('recover','--wait','7201') 1 '*Expected recover*'
    $null=Invoke-TestCli @('recover','--wait','2','--choice','showUac') 1 '*Expected recover*'
    'PASS read-only count skips damaged, foreign, cancelled, manually released, failed, replied and invalid records'

    $one=Start-ReceiptWait 'one' recover 25
    $two=Start-ReceiptWait 'two' recover 25
    $after=[guid]::NewGuid().ToString('N')
    $queued=Submit-Probe $after
    Require ($queued.position -eq 1 -and $queued.state -eq 'queued') 'Recovery occupied a FIFO position.'
    $lock.Dispose();$lock=$null
    Wait-ForFile "$lab\state\jobs\$after\result.json"
    $batches=@((Receive-Receipt $one 0 batch),(Receive-Receipt $two 0 batch))
    $winner=@($batches|Where-Object reminderClaimed)
    Require ($winner.Count -eq 1 -and $winner[0].count -eq 2 -and $winner[0].items.Count -eq 2 -and
        $winner[0].items.id -contains $x -and $winner[0].items.id -contains $y -and
        $winner[0].items.project -contains 'other' -and $winner[0].items.project -contains 'demo') 'Split or repeated handoff.'
    foreach ($item in $winner[0].items) {
        $expected=if ($item.id -ceq $y) { 'Sample '+[char]0x4E2D+[char]0x6587 } else { 'Blank test app' }
        Require ($item.offerId -cne $item.originalOfferId -and $item.description -ceq $expected -and
            !$item.jobDirectory -and !$item.userSid -and !(Test-Path "$inbox\$($item.offerId).json") -and
            !(Test-Path "$inbox\$($item.offerId).turn.json") -and
            ([DateTimeOffset]::Parse($item.claimedAt).UtcDateTime-[IO.File]::GetCreationTimeUtc("$lab\state\jobs\$after\result.json")).TotalSeconds -ge 2.9) 'Bad notice or premature dispatch.'
    }
    foreach ($client in $one,$two) {
        Require ([IO.File]::ReadAllText("$($client.base).out") -cnotmatch '[^\x00-\x7F]') 'Recovery receipt depends on the local code page.'
    }
    'PASS redirected recovery preserves non-ASCII purpose across console code pages'
    foreach ($claimed in $winner[0].items) {
        $null=Invoke-TestCli @('delivered',$claimed.id,'--offer',$claimed.offerId)
    }
    $item=$winner[0].items[0]
    $kept=Invoke-TestCli @('review',$item.id,'--offer',$item.offerId,'--choice','keep')
    $noMore=Invoke-TestCli @('recover','--wait','4')
    $direct=Invoke-TestCli @('remind',$winner[0].items[1].id,'--wait','1')
    Require ($kept.exitReview.state -ceq 'kept' -and !$noMore.reminderClaimed -and !$noMore.pendingCount -and
        !$direct.reminderClaimed -and !$direct.reviewPending) 'Kept or unanswered items reissued.'
    'PASS two chats yield one cross-project batch after FIFO, distinct choices and no replay on silence'

    $key=New-TestOffer
    $batchId=[guid]::NewGuid().ToString('N')
    $original=Read-RdpJson "$inbox\$key.choice.json"
    $original | Add-Member NoteProperty batchId $batchId
    Write-RdpJson "$inbox\$key.choice.json" $original -Replace
    $path="$lab\state\jobs\$key\result.json"
    $job=Read-RdpJson $path
    $members=@(foreach ($number in 321,456) {
        [pscustomobject]@{pid=$number;created="134426520970845$number";image='Sample.exe';state='present'}
    })
    $job.activity.externalProcesses=$members
    $job.exitReview.PSObject.Properties.Remove('pid')
    $job.exitReview.PSObject.Properties.Remove('created')
    $job.exitReview | Add-Member NoteProperty batchId $batchId
    $job.exitReview | Add-Member NoteProperty instances $members
    Write-RdpJson $path $job -Replace
    $batch=Invoke-TestCli @('recover','--wait','12')
    $item=$batch.items[0]
    Require ($batch.reminderClaimed -and $item.batchId -ceq $batchId -and
        ($item.instances.pid -join ',') -ceq '321,456' -and !$item.pid) 'Recovery silently selected one target.'
    $null=Invoke-TestCli @('delivered',$key,'--offer',$item.offerId)
    $args2=@('review',$key,'--offer',$item.offerId,'--choice','showUac')
    $null=Invoke-TestCli $args2 1 '*exact batch*'
    $null=Invoke-TestCli ($args2+@('--batch',$key)) 1 '*exact batch*'
    Require (!(Test-Path "$inbox\$key.reply.json") -and !(Test-Path "$inbox\$($item.offerId).json")) 'Mismatched batch dispatched.'
    $null=Invoke-TestCli ($args2+@('--batch',$key,'--retry-after-approval-timeout')) 1 '*No retry*'
    $resolved=Invoke-TestCli ($args2+@('--batch',$batchId,'--retry-after-approval-timeout'))
    Require ($resolved.exitDelivery.codexApproval -ceq 'timeoutReported' -and
        $resolved.exitDelivery.offerId -ceq $item.offerId) 'Retry lost the delivered batch binding.'
    Require ($resolved.exitReview.state -ceq 'declined' -and $resolved.exitReview.reviewJobId -ceq $item.offerId) 'Batch did not dispatch exactly one review.'
    'PASS explicit batch identity required for the complete recovered set, no implicit single-instance escalation'

    $key=New-TestOffer
    $choiceFile="$inbox\$key.choice.json"
    $c=Read-RdpJson $choiceFile
    $b=[guid]::NewGuid().ToString('N')
    $c|Add-Member NoteProperty batchId $b
    Write-RdpJson $choiceFile $c -Replace
    $path="$lab\state\jobs\$key\result.json"
    $failed=Read-RdpJson $path
    $failed.state='testFailed'
    $failed.exitCode=19
    $failed|Add-Member -NotePropertyMembers @{reason='processExit';stage='test';processExitCode=19}
    $failed.activity|Add-Member -NotePropertyMembers @{rootExitCode=19;rootExitedAt=$failed.exitReview.offeredAt
        rootTerminationRequested=$false;exitSource='processExit'}
    $pair=@($members[0],([pscustomobject]@{image='Other.exe';pid=456;created=$members[1].created;state='present'}))
    $failed.activity.externalProcesses=$pair+@(@{image='svchost.exe';pid=820;state='present';created='134426520970845820'})
    $failed.exitReview.PSObject.Properties.Remove('pid')
    $failed.exitReview.PSObject.Properties.Remove('created')
    $failed.exitReview.image=$null
    $failed.exitReview|Add-Member -NotePropertyMembers @{batchId=$b;instances=$pair}
    $failed.confirmCleanup.image=$null
    $targets=@(foreach ($x in $pair){@{image=$x.image;path=(Join-Path $lab $x.image);sha256=('A'*64)}})
    $failed.confirmCleanup|Add-Member NoteProperty targets $targets
    $source=Read-RdpJson "$inbox\$key.json"
    $source.confirmCleanup=$failed.confirmCleanup
    Write-RdpJson "$inbox\$key.json" $source -Replace
    Write-RdpJson $path $failed -Replace
    $item=(Invoke-TestCli @('recover','--wait','12')).items[0]
    Require ($item.id -ceq $key -and $item.testState -ceq 'testFailed' -and $item.testExitCode -eq 19 -and
        ($item.instances.image -join ',') -ceq 'Sample.exe,Other.exe') 'Failed mixed-image reminder missing or too broad.'
    $null=Invoke-TestCli @('delivered',$key,'--offer',$item.offerId)
    $source.confirmCleanup.targets[1].sha256='B'*64
    Write-RdpJson "$inbox\$key.json" $source -Replace
    $replyArgs=@('review',$key,'--offer',$item.offerId,'--choice','showUac','--batch',$b)
    $null=Invoke-TestCli $replyArgs 1 '*mismatched*'
    $source.confirmCleanup.targets[1].sha256='A'*64
    Write-RdpJson "$inbox\$key.json" $source -Replace
    $resolved=Invoke-TestCli $replyArgs
    Require ($resolved.state -ceq 'testFailed' -and $resolved.exitCode -eq 19 -and
        $resolved.exitReview.state -ceq 'declined') 'Review masked the test failure.'
    'PASS failed suite can recover one mixed-image question without losing its original exit code or accepting drift'

    $key=New-TestOffer
    [IO.File]::WriteAllText("$lab\gone",$key)
    $gone=Invoke-TestCli @('remind',$key,'--wait','15')
    Require (!$gone.reminderClaimed -and !$gone.reminderPending -and $gone.exitReview.state -ceq 'unavailable') 'Stale target received a prompt.'
    $key=New-TestOffer
    $note=Read-RdpJson "$inbox\$key.choice.json"
    $note.remind=$false
    Write-RdpJson "$inbox\$key.choice.json" $note -Replace
    $legacy=Invoke-TestCli @('remind',$key,'--wait','2')
    Require (!$legacy.reminderClaimed -and !$legacy.reminderPending -and !(Test-Path "$inbox\$key.reminder.json")) 'Old busy history replayed.'
    $note.remind=$true
    $note.chosenAt=[DateTime]::UtcNow.AddHours(-3).ToString('o')
    $past=Read-RdpJson "$lab\state\jobs\$key\result.json"
    $past.exitReview.offeredAt=$note.chosenAt
    Write-RdpJson "$lab\state\jobs\$key\result.json" $past -Replace
    Write-RdpJson "$inbox\$key.choice.json" $note -Replace
    $stale=Invoke-TestCli @('remind',$key,'--wait','5')
    Require ($stale.exitReview.state -ceq 'expired' -and !$stale.reminderClaimed) 'Expired reminder revived.'
    'PASS missing instance, legacy busy and expired reminders stay silent'

    # Simulate a late exit observed after an unanswered reminder expired.
    $key=New-TestOffer
    $initial=Read-RdpJson "$inbox\$key.choice.json"
    $secondId=[guid]::NewGuid().ToString('N')
    Write-RdpJson "$inbox\$key.reminder.json" @{state='issued';id=$key;original=$initial.offerId;offerId=$secondId
        busyAt=$initial.chosenAt;offeredAt=[datetime]::UtcNow.AddMinutes(-6).ToString('o')}
    [IO.File]::AppendAllText("$lab\Queue.ps1",[Environment]::NewLine+@'
function Get-RdpCleanup($Status,$Request,$Identity,$Inbox,[switch]$Stop) {
    $app=$Status.exitReview
    return @{remaining=0;apps=@(@{pid=$app.pid;created=$app.created;exitObservedAt=[datetime]::UtcNow.ToString('o')})}
}
'@)
    $late=Invoke-TestCli @('status',$key)
    Require ($late.exitReview.state -ceq 'expired' -and $late.cleanup.apps[0].exitObservedAt -and !$late.reviewPending) 'Late exit erased reminder expiry.'
    'PASS the original expired choice and a later program exit remain separate'

    & {
        function Initialize-RdpActivity {}
        function Get-RdpAppState { 'unknown' }
        $self=[Diagnostics.Process]::GetCurrentProcess()
        try {
            $app=[pscustomobject]@{pid=$self.Id;created=$self.StartTime.ToFileTimeUtc().ToString();state='unknown';session=$self.SessionId}
            Require ((Get-RdpGuardState $app $self.SessionId) -ceq 'present') 'Live PID lost when the initial handle was denied.'
            Require ((Get-RdpGuardState $app ($self.SessionId+1)) -ceq 'replaced') 'Cross-session PID reuse held the queue.'
            $app.created='1000'
            Require ((Get-RdpGuardState $app $self.SessionId) -ceq 'replaced') 'Same-session PID reuse held the queue.'
            $app.pid=[int]::MaxValue
            Require ((Get-RdpGuardState $app $self.SessionId) -ceq 'exited') 'Absent PID with a stale handle held the queue.'
        } finally { $self.Dispose() }
    }
    'PASS live PID fallback differentiates cross-session access denial, replacement and exit'

    # Exercise the actual reminder predicate independently of foreground UI.
    # Simulate access denied on the submitting session, then vary one binding.
    & {
        function Get-RdpLogonTime { 1234567 }
        function Select-IsolatedTestSession { [pscustomobject]@{Account='lab\test'} }
        function Get-RdpLiveHost { return $null }
        function Get-RdpAppState { return 'unknown' }
        function Resolve-RdpSuite { return $bound }
        function Get-CimInstance { return $observed }
        $source=Read-RdpJson "$inbox\$busyId.json"
        $job=Read-RdpJson "$lab\state\jobs\$busyId\result.json"
        $target=$job.exitReview
        $bound=@{Snapshot=$job.snapshot;CleanupTarget=@{image=$target.image;registration=$source.confirmCleanup.registration
            path="$lab\RdpCleanup.exe";sha256=(Get-FileHash "$lab\RdpCleanup.exe").Hash}}
        $observed=@{SessionId=3;Name=$target.image;CreationDate=[datetime]::FromFileTimeUtc([long]$target.created-6)}
        Require (Test-RdpReminderTarget $null $identity $job $source) 'CIM microsecond truncation rejected.'
        $observed.CreationDate=$observed.CreationDate.AddSeconds(1)
        Require (!(Test-RdpReminderTarget $null $identity $job $source)) 'PID reuse accepted.'
        $observed.CreationDate=[datetime]::FromFileTimeUtc([long]$target.created)
        $observed.SessionId=4
        Require (!(Test-RdpReminderTarget $null $identity $job $source)) 'A different session received a reminder.'
        $observed.SessionId=3
        $bound.CleanupTarget.sha256='A'*64
        Require (!(Test-RdpReminderTarget $null $identity $job $source)) 'Changed companion accepted.'
        $bound.CleanupTarget.sha256=(Get-FileHash "$lab\RdpCleanup.exe").Hash
        $target.logon='1234568'
        Require (!(Test-RdpReminderTarget $null $identity $job $source)) 'A new logon reused the offer.'
    }
    'PASS reminder target identity, timestamp precision, file drift, PID reuse and logon changes'

} finally {
    if ($lock) { $lock.Dispose() }
    $canClean=$true
    foreach ($child in $observers) {
        if (!$child.HasExited -and !$child.WaitForExit(23000)) { $canClean=$false }
        $child.Dispose()
    }
    if ($owner) {
        $process=Get-Process -Id $owner.pid -ErrorAction SilentlyContinue
        if ($process -and $process.StartTime.ToUniversalTime().Ticks -eq $owner.start) { if (!$process.WaitForExit(4000)) { $canClean=$false } }
    }
    # Never mask the failed assertion by deleting a live observer's files.
    if (!$canClean) { Write-Warning "A test client is still running. Preserved $lab." }
    elseif (Test-Path -LiteralPath $lab) {
        $resolved=(Get-Item -LiteralPath $lab).FullName
        if ([IO.Path]::GetDirectoryName($resolved) -ieq $parent -and [IO.Path]::GetFileName($resolved) -ceq $leaf) {
            # A final coordinator may still have its working directory open
            # while the client unwinds. Preserve the primary assertion.
            try { Remove-Item -LiteralPath $resolved -Recurse -Force }
            catch [IO.IOException] {
                if (($_.Exception.GetBaseException().HResult -band 65535) -notin 32,33) { throw }
                Write-Warning "Queue fixture still in use. Preserved $resolved."
            }
        }
    }
}
