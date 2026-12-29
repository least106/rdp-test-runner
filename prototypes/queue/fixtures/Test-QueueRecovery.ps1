#requires -Version 7.6
# Live opt-in drill. Each run creates two sandbox tickets in its own queue.
[CmdletBinding()]
param([Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{64}\z')][string]$Snapshot,
      [Parameter(Mandatory)][string]$VcRuntime,
      [ValidateSet('Controller','Instance','Combined')][string]$Fault='Controller')
$ErrorActionPreference='Stop'
$first=[guid]::NewGuid().ToString('N')
$next=[guid]::NewGuid().ToString('N')
$loss=$Fault -ne 'Controller'
$interrupt=$Fault -ne 'Instance'
$queue=& "$PSScriptRoot\New-RecoveryRunner.ps1" -Snapshot $Snapshot -First $first -Next $next -Fault $Fault
"Drill $Fault $first -> $next in $queue"
. "$queue\Channels.ps1"
$production=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RdpTestRunner\state\background'
$pending="$production\queue\$($identity.UserSid)\pending"
$native=Get-RdpLaneQueue
$cli=Join-Path (Get-LabPackage).InstallLocation 'wsb.exe'
if($null -eq $native.count -or $native.count -or $native.paused -or $native.handoffBlocked -or
    (Test-Path "$production\owner.json") -or ((Test-Path $pending) -and (Get-ChildItem $pending -File -Filter '*.json')) -or
    @(Get-LabInstances).Count){throw 'A production lane or sandbox is in use.'}
$cli=@('-NoProfile','-NonInteractive','-File',"$queue\Invoke-BackgroundTest.ps1")
$plan=@('-Action','Submit','-Project','framerai','-Suite','dropdowns','-Snapshot',$Snapshot,
    '-Channel','sandbox','-Network','offline','-Portable','-VcRuntime',$VcRuntime)
$startTime=[datetime]::UtcNow.ToFileTimeUtc()
if($store.Pending().Length){throw 'Sandbox lane in use.'}
$hold=$store.TryPump()
if(!$hold){throw 'Private coordinator already running.'}
try{
    foreach($key in $first,$next){
        $count=if($key -ceq $first){3}else{1}
        $receipt=& $shell @cli @plan -Repeat $count -RequestId $key|ConvertFrom-Json
        if($LASTEXITCODE -or $receipt.id -cne $key -or $receipt.channel -cne 'sandbox' -or
            $receipt.position -ne $(if($count -eq 3){1}else{2})){throw 'Submission failed.'}
    }
}finally{$hold.Dispose()}
$store.Wake($queue)
$root="$labBase\$first"
function Interrupt-DrillController {
    $watch=[Diagnostics.Stopwatch]::StartNew()
    $record=$null
    do{
        Start-Sleep -Milliseconds 90
        if($watch.Elapsed.TotalSeconds -gt 65 -or (Test-Path "$root\result.json")){throw 'Missed running interval.'}
        if(!(Test-Path "$root\checkpoint.json") -or ($loss -and !(Test-Path "$root\lost.json"))){continue}
        try{$record=Read-RdpJson "$root\checkpoint.json"}catch [IO.IOException]{continue}
    }until($record.inFlight.firstReceiptMs)
    $original=$record.jobs[[int]$loss]
    if($record.lab -cne $first -or !$record.queueMember -or $record.controllerCreated -lt $startTime -or $record.phase -cne 'active' -or
       $record.ownerSid -cne $identity.UserSid -or $record.console -ne $identity.Session -or
       $record.snapshot -cne $Snapshot -or $record.inFlight.id -cne $original -or !$record.watchPid -or
       $record.controllerPid -le 0 -or $record.controllerPid -eq $PID){throw 'Unexpected lab or owner.'}
    $file="$root\output\$original.started.json"
    $digest=(Get-FileHash -LiteralPath $file).Hash
    $controller=[Diagnostics.Process]::GetProcessById($record.controllerPid)
    try{
        $null=$controller.Handle
        $cmd=(Get-CimInstance Win32_Process -Filter "ProcessId=$($controller.Id)" -Property CommandLine).CommandLine
        $expected='"'+$shell+'" -NoProfile -NonInteractive -File "'+$queue+'\SandboxPump.ps1"'
        if($controller.StartTime.ToUniversalTime().ToFileTimeUtc() -ne $record.controllerCreated -or
            $controller.SessionId -ne $identity.Session -or $controller.Path -ine $shell -or
            $cmd -ine $expected){throw 'Not the new pump for this drill.'}
        $gate=$store.Admission()
        try{
            $tickets=$store.Pending()
            if($tickets.Length -ne 2 -or $tickets[0].Id -cne $first -or $tickets[1].Id -cne $next -or
                $tickets[0].State -cne 'running' -or $tickets[1].State -cne 'queued' -or
                (Test-Path "$root\output\$original.result.json")){throw 'Queue changed. Leaving pump intact.'}
            $event=if($loss){'interrupt'}else{'injection'}
            Write-LabRecord $event @{lab=$first;item=$original;boot=$record.guest.boot;pid=$record.inFlight.pid
                at=[datetime]::UtcNow.ToString('o');started=$digest} -CreateOnly
            $controller.Kill($false)
            if(!$controller.WaitForExit(5000)){throw 'Controller did not exit.'}
        }finally{$gate.Dispose()}
    }finally{$controller.Dispose()}
}
if($interrupt){Interrupt-DrillController}
# No Resume or new submission. The original FIFO must advance by itself.
$last=& $shell @cli -Action Wait -RequestId $next -WaitSeconds 240|ConvertFrom-Json -DateKind String
if($last.waitExpired -or $last.state -cne 'completed'){throw "Handoff incomplete. Check $first and $next."}
$done=Read-RdpJson "$root\result.json"
$mark=Read-RdpJson "$root\injection.json"
$index=[int]$loss
$item=$done.jobs[$index]
$start=Read-RdpJson "$root\output\$item.started.json"
$accepted=Read-RdpJson "$root\output\$item.accepted.json"
$successor=Read-RdpJson "$labBase\$next\result.json"
if($done.recoveries -ne [int]$interrupt -or $mark.lab -cne $first -or $mark.item -cne $item -or $mark.boot -cne $done.guest.boot -or
    $accepted.id -cne $item -or $accepted.boot -cne $mark.boot -or $start.pid -ne $mark.pid -or
    (Get-FileHash "$root\output\$item.started.json").Hash -cne $mark.started -or
    $successor.guest.boot -ceq $mark.boot -or $store.Pending().Length -or (Test-Path "$labBase\owner.json") -or
    [datetimeoffset]$last.claimedAt -lt [datetimeoffset]$done.finished -or
    [datetimeoffset]$successor.started -lt [datetimeoffset]$done.finished){throw 'Recovery or handoff evidence mismatch.'}
if($loss){
    $interrupted=Read-ChannelStatus $first
    if($interrupted.state -cne 'failed' -or $interrupted.reason -cne 'sandboxLost' -or $done.stopIssued -or
       $interrupted.interruptedItemId -cne $item -or $interrupted.notStarted -ne 1 -or
       $done.inFlight.pid -ne $start.pid -or (Test-Path "$root\output\$($done.jobs[2]).*")){
        throw 'Interrupted request was replayed or not accounted for.'
    }
    if($interrupt){
        $stop=Read-RdpJson "$root\lost.json"
        $crash=Read-RdpJson "$root\interrupt.json"
        if($stop.item -cne $item -or $crash.item -cne $item -or $crash.started -cne $mark.started -or
           [datetimeoffset]$crash.at -lt [datetimeoffset]$stop.at){throw 'Unexpected interruption order.'}
    }
}elseif($done.results[0].guest.pid -ne $start.pid -or $done.proofs -lt 2){
    throw 'Original guest test was not recovered.'
}
foreach($key in $first,$next){
    if([IO.File]::ReadAllText("$labBase\$key\handoff.done") -cne $key){throw 'Missing handoff marker.'}
    $report=@(& "$PSScriptRoot\..\..\sandbox\fixtures\Confirm-Dropdowns.ps1" -Directory "$labBase\$key" -Snapshot $Snapshot -BeforeInstanceLoss:($loss -and $key -ceq $first))
    [pscustomobject]@{lab=$key;state=$store.Find($key).State;tests=$report.Count;checks=($report|Measure-Object checks -Sum).Sum}
}
