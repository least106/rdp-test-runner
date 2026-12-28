#requires -Version 7.6
# Passive session observation. Only release steps of this exact, already-authorized sandbox lab.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid]$LabId,
    [Parameter(Mandatory)][guid]$JobId,
    [Parameter(Mandatory)][ValidateRange(1,2147483647)][int]$SessionId,
    [ValidateSet(7,8)][int]$LastOfflineStep=7,
    [string]$InstallRoot="$env:LOCALAPPDATA\RdpTestRunner"
)
$ErrorActionPreference='Stop'
. "$InstallRoot\Common.ps1"
. "$InstallRoot\Session.ps1"
$me=Get-RdpExecutionIdentity
if($me.Elevated -or $me.Session -ne (Get-IsolatedConsoleSessionId) -or $me.Session -eq $SessionId -or
    $LabId -eq [guid]::Empty -or $JobId -eq [guid]::Empty){throw 'Expected a separate dedicated RDP and real IDs.'}
$lab=$LabId.ToString('N')
$job=$JobId.ToString('N')
$root=[IO.Path]::GetFullPath("$PSScriptRoot\..\..\..\.deps\sandbox040\$lab")
$rdp="$InstallRoot\state\jobs\$job"
$logon=Get-RdpLogonTime $SessionId
if ($logon -le 0){throw 'Missing original logon.'}
$clock=[Diagnostics.Stopwatch]::StartNew()
function Grant-Steps($First,$Last) {
    foreach ($n in $First..$Last) {
        # Re-observing a transition cannot issue another dispatch.
        [IO.File]::Open("$root\continue-$n",'OpenOrCreate','ReadWrite','None').Dispose()
    }
}
while(!(Test-Path "$root\ready.json")){
    if((Test-Path "$root\result.json") -or $clock.Elapsed.TotalSeconds -gt 80){throw 'Lab not ready.'}
    Start-Sleep -Milliseconds 150
}
$ready=Read-RdpJson "$root\ready.json"
if($ready.lab -cne $lab -or !$ready.step -or $ready.jobs.Count -ne 10 -or $ready.memoryMiB -ne 2048 -or
   $ready.ownerSid -ne $me.UserSid -or $ready.project -cne 'framerai' -or $ready.suite -cne 'dropdowns'){
    throw 'Unexpected step plan.'
}
$stream=[IO.File]::Open("$root\wts.jsonl",'CreateNew','Write','Read')
$writer=[IO.StreamWriter]::new($stream,[Text.UTF8Encoding]::new($false))
$writer.AutoFlush=$true
$phase='first'
$stable=0
if (Test-Path "$rdp\started.json"){throw 'This experiment requires a fresh RDP job after the sandbox starts.'}
try{
    while(!(Test-Path "$root\result.json") -and $clock.Elapsed.TotalSeconds -lt 440) {
        $rows=@(Get-IsolatedTestSessions|Where-Object Id -eq $SessionId)
        $current=$rows[0]
        $same=$false
        if($rows.Count -eq 1 -and $current.UserSid -eq $me.UserSid -and $SessionId -ne (Get-IsolatedConsoleSessionId)){
            try { $same=(Get-RdpLogonTime $SessionId) -eq $logon }catch{ $same=$false }
        }
        $active=$same -and !$current.Error -and $current.State -eq 0 -and $current.Protocol -eq 2
        $down=$same -and $current.State -eq 4
        $status=if($active){'active'}elseif($down){'disconnected'}else{'unknown'}
        $writer.WriteLine((@{utc=[datetime]::UtcNow.ToString('o');job=$job;session=$SessionId;lab=$lab;phase=$phase
             state=$current.State;protocol=$current.Protocol;sameLogon=$same;status=$status}|ConvertTo-Json -Compress))
        if($phase -eq 'first' -and $active -and (Test-Path "$rdp\output\heartbeat.jsonl")){
            $start=Read-RdpJson "$rdp\started.json"
            if([datetimeoffset]$start.started -le [datetimeoffset]$ready.started -or $start.id -cne $job -or $start.project -cne 'sandbox-disconnect' -or $start.suite -cne 'observe' -or
               $start.session -ne $SessionId -or $start.userSid -ne $me.UserSid -or $start.originSessionId -ne $me.Session -or
               $start.managed -or !$start.interactive -or $start.protocol -ne 2){throw 'Wrong external job.'}
            Grant-Steps 2 4
            $phase='overlap'
        }elseif($phase -eq 'overlap' -and $down){
            Grant-Steps 5 $LastOfflineStep
            $phase='offline'
        }elseif($phase -eq 'offline'){
            if($active){$stable++}else{$stable=0}
            if($stable -ge 4){
                Grant-Steps ($LastOfflineStep+1) 10
                $phase='reconnected'
            }
        }
        Start-Sleep -Milliseconds 200
    }
}finally{$writer.Dispose()}
if($phase -ne 'reconnected'){throw "Stopped during $phase."}
