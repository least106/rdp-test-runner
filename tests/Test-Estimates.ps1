# Offline timing fixtures. Never contact the scheduler or touch a real inbox.
$ErrorActionPreference='Stop'
$runner=Split-Path $PSScriptRoot -Parent
. "$runner\Common.ps1"
. "$runner\Queue.ps1"
function Require($Condition,[string]$Message) { if (!$Condition) { throw $Message } }
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$lab=Join-Path $parent ('rdp-estimate-'+[guid]::NewGuid().ToString('N'))
$sid='S-1-5-21-10-20-30-1000'
$cfg=@{stateRoot=$lab;targetSid=$sid}
$inbox="$lab\inbox\$sid"
$now=[DateTimeOffset]::UtcNow
function New-Request([string]$Project='editor',[string]$Snapshot=('a'*64)) {
    [pscustomobject]@{id=[guid]::NewGuid().ToString('N');mode='run';project=$Project;suite='controls';snapshot=$Snapshot
        originSessionId=1;targetSessionId=3;targetAccount='test';targetUserSid=$sid;managed=$false;interactive=$false
        requestedAt=$now.AddMinutes(-9).ToString('o')}
}
function New-TimingRecord($Request,[int]$Seconds) {
    $r=$Request
    [ordered]@{id=$r.id;mode=$r.mode;project=$r.project;suite=$r.suite;snapshot=$r.snapshot;originSessionId=1
        session=3;account='test';submitterSid=$sid;userSid=$sid;managed=$r.managed;interactive=$r.interactive
        requestedAt=$r.requestedAt;state='passed';exitCode=0;started=$now.AddSeconds(-120-$Seconds).UtcDateTime.ToString('o')
        finished=$now.AddSeconds(-120).UtcDateTime.ToString('o')}
}
function Save-Receipt($Request,$Receipt,[switch]$Running) {
    $dir="$lab\jobs\$($Request.id)"
    [void][IO.Directory]::CreateDirectory($dir)
    Write-RdpJson "$inbox\$($Request.id).json" $Request
    if ($Running) { Write-RdpJson "$dir\started.json" $Receipt }
    else { Write-RdpJson "$dir\result.json" $Receipt }
}
function New-TimingTurn($Request,[string]$State='queued') {
    [pscustomobject]@{id=$Request.id;kind=$Request.mode;project=$Request.project;suite=$Request.suite
        request=$Request;queueTicket=@{State=$State};queuedAt=$now.AddHours(-1).ToString('o')}
}
function Get-TestView([object[]]$Turns,[bool]$Paused=$false) {
    $items=@(Get-RdpQueueView $inbox $Turns)
    Add-RdpQueueEstimates $cfg $inbox $sid $Turns $items $Paused
    $items
}
try {
    [void][IO.Directory]::CreateDirectory($inbox)
    foreach ($n in 30,50,70,90,110) {
        $r=New-Request
        Save-Receipt $r (New-TimingRecord $r $n)
    }
    foreach ($defect in 'submitter','id','snapshot','session','future','exit','failed','badDate','badFlag','mode','oversized','broken') {
        $r=New-Request
        if ($defect -eq 'mode') { $r.managed=$true }
        $o=New-TimingRecord $r 220
        switch ($defect) {
            'submitter' { $o.submitterSid='other' }
            'id' { $o.id=[guid]::NewGuid().ToString('N') }
            'snapshot' { $o.snapshot='b'*64 }
            'session' { $o.session=4 }
            'future' { $o.finished=$now.AddMinutes(1).ToString('o') }
            'exit' { $o.exitCode=1 }
            'failed' { $o.state='failed' }
            'badFlag' { $o.interactive='false' }
            'badDate' { $o.started='yesterday' }
            'oversized' { $o.log='x'*65536 }
        }
        Save-Receipt $r $o
        if ($defect -eq 'broken') { [IO.File]::WriteAllText("$lab\jobs\$($r.id)\result.json",'{') }
    }
    $head=New-Request
    $start=New-TimingRecord $head 15
    $start.started=$now.AddSeconds(-40).ToString('o');$start.state='running';$start.finished=$null;$start.exitCode=$null
    Save-Receipt $head $start -Running
    $a=New-TimingTurn $head running
    $b=New-TimingTurn (New-Request -Snapshot ('c'*64))
    $c=New-TimingTurn (New-Request)
    # Queue age includes time spent behind other projects. It cannot replace worker elapsed time.
    $rows=Get-TestView @($a,$b,$c)
    $timing=$rows[0].estimate
    Require ($timing.execution.samples -eq 4 -and $timing.execution.scope -ceq 'snapshot' -and
        $timing.execution.medianSeconds -in (36..40) -and $timing.execution.p80Seconds -in (66..70) -and
        $timing.elapsedSeconds -in (40..44)) "Wrong remaining distribution: $($timing|ConvertTo-Json -Compress -Depth 5)"
    Require ($rows[1].estimate.execution.samples -eq 5 -and $rows[1].estimate.execution.scope -ceq 'suite' -and
        $rows[1].estimate.execution.medianSeconds -eq 70 -and $rows[1].estimate.execution.p80Seconds -eq 90) 'Snapshot fallback'
    Require ($rows[2].estimate.wait.typicalSeconds -eq ($timing.execution.medianSeconds+70) -and
        $rows[2].estimate.wait.slowSeconds -eq ($timing.execution.p80Seconds+90) -and $rows[2].estimate.ahead -eq 2) 'FIFO sum'
    'PASS bound history only, running time excludes queue age, fallback and cumulative remaining time'
    $single=[pscustomobject]@{id=$head.id;state='running';exitCode=$null}
    Add-RdpStatusEstimate $cfg $inbox $sid $single $null $head
    $serial=$single|ConvertTo-Json -Depth 8
    Require ($single.estimate.execution.samples -eq 4 -and $serial -notmatch 'targetAccount|submitterSid|test|snapshotRoot|requestedAt') 'Status exposed timing inputs'
    $queued=[pscustomobject]@{id=$b.id;state='queued';exitCode=$null}
    Add-RdpStatusEstimate $cfg $inbox $sid $queued @($a,$b) $null
    Require ($queued.estimate.ahead -eq 1 -and $queued.estimate.wait.typicalSeconds -in (36..40)) 'Queued projection'
    $deadline=[RdpTest.TimingContext]::new('',$now.AddSeconds(116).ToString('o'))
    $priority=[pscustomobject]@{id=$b.id;state='queued';exitCode=$null}
    Add-RdpStatusEstimate $cfg $inbox $sid $priority @($a,$b) $null $deadline
    Require ($priority.estimate.urgency.reason -ceq 'deadlineAtRisk' -and $priority.estimate.urgency.slackSeconds -gt 0 -and
        $priority.estimate.urgency.slowSlackSeconds -lt 0 -and $queued.estimate.urgency.reason -ceq 'noContext') 'Budget projection'
    'PASS deadline prediction considers the running project and this job without polluting another reply'
    $RdpWaitingForReceipt=$true
    $silent=[pscustomobject]@{id=$head.id;state='running';exitCode=$null}
    Add-RdpStatusEstimate $cfg $inbox $sid $silent $null $head
    Require (!$silent.estimate) 'Receipt wait triggered a history scan'
    $RdpWaitingForReceipt=$false
    $finished=[pscustomobject]@{id=$b.id;state='passed';exitCode=0}
    Add-RdpStatusEstimate $cfg $inbox $sid $finished @($a,$b) $null
    Require (!$finished.estimate -and !$b.estimate -and !$b.request.estimate) 'Receipt or ticket mutated'
    'PASS status and queue agree without leaking historical IDs or changing terminal results'
    $paused=Get-TestView @($a,$b,$c) $true
    Require ($paused[1].estimate.wait.reason -ceq 'paused' -and $null -eq $paused[2].estimate.wait.slowSeconds) 'Paused'
    foreach($condition in 'blockedByApps','awaitingExitChoice','interactive','unsupported','insufficientHistory','invalidTiming'){
        $other=New-TimingTurn (New-Request) dispatched
        $reason=$condition
        switch($condition) {
            'blockedByApps' { $other.queueTicket.State=$condition;$reason='handoffBlocked' }
            'awaitingExitChoice' { $other.queueTicket.State=$condition;$reason='awaitingUser' }
            'interactive' { $other.request.interactive=$true }
            'unsupported' { $other.kind='refresh';$other.request=$null }
            'insufficientHistory' { $other=New-TimingTurn (New-Request 'another') dispatched }
            'invalidTiming' { $other.queueTicket.State='running' }
        }
        $rows=Get-TestView @($other,$b,$c)
        Require ($rows[2].estimate.wait.reason -ceq $reason -and $null -eq $rows[2].estimate.wait.typicalSeconds -and
            $rows[2].estimate.execution.medianSeconds -eq 70) "Partial sum for $condition"
    }
    'PASS paused queue, handoff, manual steps, unknown jobs and missing timings suppress partial ETAs'
} finally {
    $absolute=[IO.Path]::GetFullPath($lab)
    if([IO.Path]::GetDirectoryName($absolute) -ieq $parent -and [IO.Path]::GetFileName($absolute) -cmatch '^rdp-estimate-[0-9a-f]{32}$'){
        Remove-Item -LiteralPath $absolute -Recurse -Force
    }
}
