#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][string]$Snapshot,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')][string]$JobId,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{64}$')][string]$ManualSnapshot,
    [string]$InstallRoot="$env:LOCALAPPDATA\RdpTestRunner"
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$jobs=@(& "$PSScriptRoot\Confirm-Dropdowns.ps1" -Directory $Directory -Snapshot $Snapshot)
$lab=Get-Content -LiteralPath "$Directory\result.json" -Raw|ConvertFrom-Json -DateKind String
$base="$InstallRoot\state\jobs\$JobId"
function Read-Manual([string]$Path) {
    Get-Content -LiteralPath "$base\$Path" -Raw |ConvertFrom-Json -DateKind String
}
$start=Read-Manual started.json
$end=Read-Manual result.json
$probe=Read-Manual 'probe\probe.json'
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
foreach ($r in $start,$end){
    if ($r.id -cne $JobId -or $r.snapshot -cne $ManualSnapshot -or $r.project -cne 'sandbox-manual' -or
        $r.suite -cne 'confirm' -or !$r.interactive -or $r.managed -or $r.protocol -ne 2 -or $r.session -le 0 -or
        $r.session -ne $end.session -or $r.originSessionId -ne [Diagnostics.Process]::GetCurrentProcess().SessionId -or
        $r.originSessionId -eq $r.session -or $r.inputDesktop -cne 'Default' -or
        $r.submitterSid -cne $sid -or $r.userSid -cne $sid) {throw 'Unexpected manual job identity.'}
}
if ($end.exitCode -ne 0 -or $end.processExitCode -ne 0 -or $end.probeExitCode -ne 0 -or $end.state -cne 'passed' -or
    $probe.jobId -cne $JobId -or $probe.session -ne $end.session -or !$probe.hit -or !$probe.passed) {throw 'RDP test or probe failed.'}
$click=Read-Manual 'output\manual.json'
$beats=@(Get-Content -LiteralPath "$base\output\heartbeat.jsonl"|ForEach-Object {$_|ConvertFrom-Json -DateKind String})
$last=[datetimeoffset]::MinValue
$seq=0
foreach ($b in $beats){
    if($b.jobId -cne $JobId -or $b.session -ne $end.session -or $b.sequence -ne (++$seq) -or
       [datetimeoffset]$b.utc -le $last) {throw 'Invalid RDP heartbeat.'}
    $last=[datetimeoffset]$b.utc
}
if($click.jobId -cne $JobId -or $click.state -cne 'confirmed' -or $click.session -ne $end.session -or
    $click.sequence -lt 1 -or $click.sequence -gt $seq -or $beats[$click.sequence-1].utc -cne $click.utc -or
    $beats[$click.sequence-1].state -cne 'confirmed'){throw 'Manual confirmation not found.'}
# Compare host observations only. Guest wall clocks and host session numbers are unrelated.
$origin=[datetimeoffset]$lab.started
$windows=foreach ($entry in $lab.results) {
    $from=$origin.AddMilliseconds($entry.firstReceiptMs)
    $until=$origin.AddMilliseconds($entry.lastReceiptMs)
    $active=@($beats|Where-Object { [datetimeoffset]$_.utc -ge $from -and [datetimeoffset]$_.utc -lt $until })
    if($active.Count -lt 2){throw "Insufficient simultaneous progress for $($entry.id)"}
    [pscustomobject]@{id=$entry.id;heartbeats=$active.Count;confirmed=($click.sequence -in $active.sequence)
        observedMs=($entry.lastReceiptMs-$entry.firstReceiptMs)}
}
$hit=@($windows|Where-Object confirmed)
if ($hit.Count -ne 1){throw 'The RDP confirmation was outside the observed sandbox test intervals.'}
[pscustomobject]@{lab=$lab.lab;manual=$JobId;session=$end.session;tests=$jobs.Count
    checks=($jobs.checks|Measure-Object -Sum).Sum;confirmedDuring=$hit[0].id
    heartbeats=($windows.heartbeats|Measure-Object -Sum).Sum
    observedMs=($windows.observedMs|Measure-Object -Sum).Sum}
