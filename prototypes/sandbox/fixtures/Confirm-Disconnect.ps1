#requires -Version 7.6
# Verify an entire single-lab run. Use host receipt times, never the guest's wall clock.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{64}\z')][string]$Snapshot,
    [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{32}\z')][string]$JobId,
    [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{64}\z')][string]$ManualSnapshot,
    [ValidateSet(7,8)][int]$LastOfflineStep=7,
    [string]$InstallRoot="$env:LOCALAPPDATA\RdpTestRunner"
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
function Read-Records([string]$Path,[switch]$Lines) {
    $file=Get-Item -LiteralPath $Path -Force
    if ($file.PSIsContainer -or !$file.Length -or $file.Length -gt 4MB -or
        ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {throw "Invalid evidence file $Path"}
    if ($Lines) {
        foreach ($line in [IO.File]::ReadLines($file.FullName)) {
            if (!$line.Trim()) {throw "Empty record in $Path"}
            ConvertFrom-Json -InputObject $line -DateKind String -Depth 6 -NoEnumerate
        }
    }else{
        ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($file.FullName)) -DateKind String -Depth 12 -NoEnumerate
    }
}
$jobs=@(& "$PSScriptRoot\Confirm-Dropdowns.ps1" -Directory $Directory -Snapshot $Snapshot)
$lab=Read-Records "$Directory\result.json"
$base="$InstallRoot\state\jobs\$JobId"
$start=Read-Records "$base\started.json"
$end=Read-Records "$base\result.json"
$probe=Read-Records "$base\probe\probe.json"
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($jobs.Count -ne 10 -or ![object]::Equals($lab.step,$true) -or $lab.memoryMiB -ne 2048 -or
    $lab.ownerSid -cne $sid -or $lab.console -ne [Diagnostics.Process]::GetCurrentProcess().SessionId) {
    throw 'Expected a single 10-step sandbox on the original console.'
}
foreach ($r in $start,$end) {
    if ($r.id -cne $JobId -or $r.snapshot -cne $ManualSnapshot -or $r.project -cne 'sandbox-disconnect' -or
        $r.suite -cne 'observe' -or $r.mode -cne 'run' -or ![object]::Equals($r.interactive,$true) -or
        ![object]::Equals($r.managed,$false) -or $r.session -le 0 -or $r.session -ne $end.session -or
        $r.originSessionId -ne $lab.console -or $r.originSessionId -eq $r.session -or $r.inputDesktop -cne 'Default' -or
        $r.protocol -ne 2 -or $r.userSid -cne $sid -or $r.submitterSid -cne $sid -or
        $r.started -cne $start.started -or $r.workerPid -ne $start.workerPid -or $r.workerPid -le 0 -or
        $r.externalLogon -cne $start.externalLogon -or [long]$r.externalLogon -le 0) {throw 'RDP identity mismatch.'}
}
if ($start.state -cne 'running' -or $end.probeExitCode -ne 0 -or $probe.jobId -cne $JobId -or
    $probe.session -ne $end.session -or !$probe.passed -or !$probe.hit -or $end.activity.id -cne $JobId -or
    $end.activity.session -ne $end.session -or $end.activity.rootPid -le 0) {throw 'Invalid RDP start, probe or process.'}

$last=[datetimeoffset]$start.started
$seq=0
$beats=@(Read-Records "$base\output\heartbeat.jsonl" -Lines)
foreach ($b in $beats) {
    if ($b.jobId -cne $JobId -or $b.session -ne $end.session -or $b.sequence -ne (++$seq) -or
        [datetimeoffset]$b.utc -le $last -or [datetimeoffset]$b.utc -gt [datetimeoffset]$end.finished -or
        ($b.state -cne 'waiting' -and !($b.state -cin 'disconnected','unavailable' -and $seq -eq $beats.Count))) {
        throw 'Invalid RDP heartbeat sequence or fixture outcome.'
    }
    $last=[datetimeoffset]$b.utc
}
$interrupted=$end.state -ceq 'environmentFailed' -and $end.reason -cin 'externalSessionChanged','sessionUnavailable' -and
    $end.exitCode -ne 0 -and $end.stage -ceq 'test'
$observed=$beats[-1].state -ceq 'disconnected'
if (!$interrupted -and !($observed -and $end.state -ceq 'passed' -and $end.exitCode -eq 0 -and $end.processExitCode -eq 0)) {
    throw "Unexpected RDP terminal outcome $($end.state) / $($end.reason)."
}

$phases='first','overlap','offline','reconnected'
$phase=0
$previous=$null
$stable=0
$origin=[datetimeoffset]$lab.started
$last=$origin
$rows=@(Read-Records "$Directory\wts.jsonl" -Lines)
foreach ($s in $rows) {
    $index=[array]::IndexOf($phases,$s.phase)
    if ($s.lab -cne $lab.lab -or $s.job -cne $JobId -or $s.session -ne $end.session -or
        [datetimeoffset]$s.utc -le $last -or $index -lt $phase -or $index -gt $phase+1 -or
        $s.status -cnotin 'active','disconnected','unknown') {throw 'Unexpected WTS identity, time or phase.'}
    if ($s.status -cne 'unknown' -and (![object]::Equals($s.sameLogon,$true) -or
        ($s.status -ceq 'active' -and ($s.state -ne 0 -or $s.protocol -ne 2)) -or
        ($s.status -ceq 'disconnected' -and ($s.state -ne 4 -or $s.protocol -notin 0,2)))) {
        throw 'WTS identity or protocol changed.'
    }
    if ($index -ne $phase) {
        if (!$previous -or ($index -eq 1 -and $previous.status -cne 'active') -or
            ($index -eq 2 -and $previous.status -cne 'disconnected') -or ($index -eq 3 -and $stable -lt 4)) {
            throw 'Missing evidence at a WTS transition.'
        }
        $phase=$index
    }
    if ($phase -eq 2 -and $s.status -ceq 'active') {$stable++} else {$stable=0}
    $previous=$s
    $last=[datetimeoffset]$s.utc
}
# WTS can lose the RDP protocol before entering WTSDisconnected. Keep the original
# heartbeat unchanged and rely on independent host WTS evidence for the disconnect.
$down=@($rows|Where-Object {$_.phase -ceq 'overlap' -and $_.status -ceq 'disconnected'})
if ($down.Count -ne 1) {throw 'Missing distinct WTS disconnect transition.'}
$downAt=[datetimeoffset]$down[0].utc
$beatAt=[datetimeoffset]$beats[-1].utc
$endedAt=[datetimeoffset]$end.finished
$transition=$beats[-1].state -ceq 'unavailable'
if ($transition) {
    # Bound the 300 ms fixture pulse and 200 ms host sample plus WTS call latency.
    $prior=@($rows|Where-Object {$_.phase -ceq 'overlap' -and $_.status -ceq 'active' -and
        [datetimeoffset]$_.utc -lt $beatAt -and ($downAt-[datetimeoffset]$_.utc).TotalMilliseconds -le 1000})
    if (!$interrupted -or !$prior.Count -or $beats.Count -lt 2 -or $beats[-2].state -cne 'waiting' -or
        ($endedAt-$beatAt).TotalMilliseconds -gt 1000 -or
        [math]::Abs(($downAt-$beatAt).TotalMilliseconds) -gt 1000 -or
        [math]::Abs(($downAt-$endedAt).TotalMilliseconds) -gt 1000) {
        throw 'Unavailable heartbeat has no correlated RDP failure and same-logon WTS disconnect.'
    }
}
if ($phase -ne 3) {throw 'Incomplete WTS sequence.'}

$last=$origin
$windows=for($n=1;$n -le 10;$n++){
    $entry=$lab.results[$n-1]
    $from=$origin.AddMilliseconds($entry.firstReceiptMs)
    $until=$origin.AddMilliseconds($entry.lastReceiptMs)
    if ($from -lt $last -or $until -le $from -or $until -gt [datetimeoffset]$lab.finished -or
        ($n -eq 1 -and $until -ge [datetimeoffset]$start.started)) {throw "Invalid host timing at step $n."}
    $last=$until
    $segment=if ($n -eq 1){'first'}elseif($n -le 4){'overlap'}elseif($n -le $LastOfflineStep){'offline'}else{'reconnected'}
    $status=if($segment -eq 'offline'){'disconnected'}else{'active'}
    $samples=@($rows|Where-Object {[datetimeoffset]$_.utc -ge $from -and [datetimeoffset]$_.utc -lt $until})
    $matched=@($samples|Where-Object {$_.phase -ceq $segment -and $_.status -ceq $status})
    if ($segment -ne 'overlap' -and ($matched.Count -lt 2 -or $samples.Count -ne $matched.Count)) {
        throw "Missing or conflicting WTS evidence at step $n."
    }
    $beatCount=0
    if ($segment -eq 'overlap' -and $matched.Count -ge 2) {
        $a=[datetimeoffset]$matched[0].utc
        $z=[datetimeoffset]$matched[-1].utc
        $beatCount=@($beats|Where-Object {$_.state -ceq 'waiting' -and [datetimeoffset]$_.utc -ge $a -and [datetimeoffset]$_.utc -le $z}).Count
    }
    [pscustomobject]@{step=$n;id=$entry.id;phase=$segment;wts=$matched.Count;heartbeats=$beatCount}
}
$parallel=@($windows|Where-Object heartbeats -ge 1)
if (!$parallel.Count) {throw 'No simultaneous RDP progress and active WTS observations within steps 2 to 4.'}
[pscustomobject]@{
    lab=$lab.lab;manual=$JobId;session=$end.session;tests=$jobs.Count;checks=($jobs.checks|Measure-Object -Sum).Sum
    rdpState=$end.state;rdpReason=$end.reason;rdpExitCode=$end.exitCode;rdpProcessExitCode=$end.processExitCode
    rdpLastHeartbeat=$beats[-1].state;rdpLastHeartbeatUtc=$beats[-1].utc;rdpFinishedUtc=$end.finished
    wtsDisconnectedUtc=$down[0].utc;wtsProtocolWhileDisconnected=$down[0].protocol
    wtsMinusLastHeartbeatMs=[math]::Round(($downAt-$beatAt).TotalMilliseconds,2)
    firstFinishedBeforeRdp=$true;overlapSteps=$parallel.Count
    heartbeats=($windows.heartbeats|Measure-Object -Sum).Sum;wtsSamples=$rows.Count
    lastOfflineStep=$LastOfflineStep;offlineSamples=($windows[4..($LastOfflineStep-1)].wts|Measure-Object -Sum).Sum
    reconnectedSamples=($windows[$LastOfflineStep..9].wts|Measure-Object -Sum).Sum;steps=$windows
}
