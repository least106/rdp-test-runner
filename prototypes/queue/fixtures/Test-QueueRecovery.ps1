#requires -Version 7.6
# Live opt-in drill. Only interrupt the controller pinned to these two new sandbox tickets.
[CmdletBinding()]
param([Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{64}\z')][string]$Snapshot,
      [Parameter(Mandatory)][string]$VcRuntime)
$ErrorActionPreference='Stop'
$queue=Split-Path $PSScriptRoot -Parent
. "$queue\Channels.ps1"
$cli=@('-NoProfile','-NonInteractive','-File',"$queue\Invoke-BackgroundTest.ps1")
$plan=@('-Action','Submit','-Project','framerai','-Suite','dropdowns','-Snapshot',$Snapshot,
    '-Channel','sandbox','-VcRuntime',$VcRuntime)
$first=[guid]::NewGuid().ToString('N')
$next=[guid]::NewGuid().ToString('N')
$startTime=[datetime]::UtcNow.ToFileTimeUtc()
if($store.Pending().Length){throw 'Sandbox lane in use.'}
foreach($key in $first,$next){
    $count=if($key -ceq $first){3}else{1}
    $receipt=& $shell @cli @plan -Repeat $count -RequestId $key|ConvertFrom-Json
    if($LASTEXITCODE -or $receipt.id -cne $key -or $receipt.channel -cne 'sandbox'){throw 'Submission failed.'}
}
$root="$labBase\$first"
"Sandbox recovery drill $first -> $next"
$watch=[Diagnostics.Stopwatch]::StartNew()
do{
    Start-Sleep -Milliseconds 90
    if($watch.Elapsed.TotalSeconds -gt 65 -or (Test-Path "$root\result.json")){throw 'Missed running interval.'}
    if(!(Test-Path "$root\checkpoint.json")){continue}
    try{$record=Read-RdpJson "$root\checkpoint.json"}catch [IO.IOException]{continue}
}until($record.inFlight.firstReceiptMs)
$original=$record.jobs[0]
if($record.lab -cne $first -or !$record.queueMember -or $record.controllerCreated -lt $startTime -or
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
        $controller.Kill($false)
        if(!$controller.WaitForExit(5000)){throw 'Controller did not exit.'}
    }finally{$gate.Dispose()}
}finally{$controller.Dispose()}
# No Resume or new submission. The watcher must finish the first job and wake the FIFO.
$last=& $shell @cli -Action Wait -RequestId $next -WaitSeconds 105|ConvertFrom-Json
if($last.waitExpired -or $last.state -cne 'completed'){throw "Handoff incomplete. Check $first and $next."}
$done=Read-RdpJson "$root\result.json"
if($done.recoveries -ne 1 -or $done.jobs[0] -cne $original -or (Get-FileHash -LiteralPath $file).Hash -cne $digest -or
    [datetimeoffset]$last.claimedAt -lt [datetimeoffset]$done.finished){throw 'Recovery or handoff evidence mismatch.'}
foreach($key in $first,$next){
    $report=@(& "$queue\..\sandbox\fixtures\Confirm-Dropdowns.ps1" -Directory "$labBase\$key" -Snapshot $Snapshot)
    [pscustomobject]@{lab=$key;tests=$report.Count;checks=($report|Measure-Object checks -Sum).Sum}
}
