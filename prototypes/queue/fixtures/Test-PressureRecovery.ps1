#requires -Version 7.6
# Live drill, run in a separate installed x64 pwsh process. Tighten only this new ticket's
# observations. Never allocate pressure, relax a measurement or alter the production sampler.
[CmdletBinding()]
param([Parameter(Mandatory)][ValidatePattern('\A[a-f0-9]{64}\z')][string]$Snapshot,
      [Parameter(Mandatory)][string]$VcRuntime)
$ErrorActionPreference='Stop'
$queue=[IO.Path]::GetFullPath("$PSScriptRoot\..\..\..\src\queue")
. "$queue\SandboxPump.ps1"
$drillId=[guid]::NewGuid().ToString('N')
$instance="$labBase\$drillId"
$native=Get-RdpLaneQueue
if($native.count -or $native.paused -or $native.handoffBlocked){throw 'RDP lane busy.'}
$cli=Join-Path (Get-LabPackage).InstallLocation 'wsb.exe'
if(@(Get-LabInstances).Count){throw 'A sandbox already exists.'}
$gate=$store.Admission()
try {
    if($store.Pending().Length){throw 'Sandbox lane busy.'}
    $owner=$store.TryPump()
    if(!$owner){throw 'Sandbox pump busy.'}
}finally{$gate.Dispose()}
$observed=[Collections.Generic.List[object]]::new()
$originalBudget=(Get-Command Get-LaneBudget -CommandType Function).ScriptBlock
function Get-LaneBudget($Ticket,$Sample,[string]$Peer) {
    if($Ticket.Id -cne $drillId){return & $originalBudget $Ticket $Sample $Peer}
    $index=$observed.Count
    $sampled=[pscustomobject]@{FreeMiB=$Sample.FreeMiB;CommitFreeMiB=$Sample.CommitFreeMiB;CpuPercent=$Sample.CpuPercent}
    switch($index) {
        0 {$sampled.FreeMiB=0}
        1 {$sampled.CommitFreeMiB=0}
        2 {$sampled.CpuPercent=100}
    }
    $answer=& $originalBudget $Ticket $sampled $Peer
    if($index -lt 4 -or $answer.allowed){
        $observed.Add([pscustomobject]@{utc=[datetimeoffset]::UtcNow;state=$Ticket.State;previous=$Ticket.Reason
            sequence=$Ticket.Sequence;claimed=[bool]$Ticket.ClaimedAt;created=(Test-Path -LiteralPath $instance)
            real=$Sample;applied=$sampled;reason=$answer.reason;allowed=$answer.allowed})
    }
    $answer
}
try{
    # The normal submitter sees this process holding the sole pump lock and only enqueues.
    $ticket=& $shell -NoProfile -NonInteractive -File "$queue\Invoke-BackgroundTest.ps1" -Action Submit -Channel Auto -Portable -Network offline -Project framerai -Suite dropdowns -RequestId $drillId -Snapshot $Snapshot -VcRuntime $VcRuntime |ConvertFrom-Json
    if($LASTEXITCODE -or $ticket.id -cne $drillId -or $ticket.position -ne 1 -or $ticket.channel -cne 'sandbox' -or
        $ticket.state -cne 'queued'){throw "Unexpected drill admission. Check $drillId."}
    "Testing $drillId"
    Invoke-SandboxPump $owner
}finally{$owner.Dispose()}
$final=Read-ChannelStatus $drillId
$observed|ConvertTo-Json -Depth 6|Set-Content -LiteralPath "$instance\pressure.json"
if($observed.Count -lt 4 -or !$observed[-1].allowed -or $observed[-1].reason -ne 'ready' -or
    $observed[-1].real.FreeMiB -ne $observed[-1].applied.FreeMiB -or
    $final.state -cne 'completed' -or $final.routing.firstBlock -cne 'physicalMemory' -or $final.routing.budgetWaitMs -lt 15000){
    throw "Incomplete recovery. Check $drillId."
}
$causes='physicalMemory','commitMemory','cpuBusy'
for($i=0;$i -lt 3;$i++){
    if($observed[$i].reason -cne $causes[$i] -or $observed[$i].allowed -or
        $observed[$i+1].previous -cne $causes[$i]){throw "Unexpected wait at $i."}
}
foreach($point in $observed){
    if($point.state -cne 'queued' -or $point.claimed -or $point.created -or
        $point.sequence -ne $ticket.sequence){throw 'Changed queue identity or dispatched while blocked.'}
}
$report=@(& "$PSScriptRoot\..\..\sandbox\fixtures\Confirm-Dropdowns.ps1" -Directory $instance -Snapshot $Snapshot)
if($report.Count -ne 1 -or $report[0].checks -ne 55){throw 'Expected a single complete job.'}
[pscustomobject]@{id=$drillId;state=$final.state;waitMs=$final.routing.budgetWaitMs
    decision=$observed.reason -join ' -> ';checks=$report[0].checks}
