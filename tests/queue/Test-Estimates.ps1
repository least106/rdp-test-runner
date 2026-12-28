# Offline timing fixtures. Never contact the scheduler or touch a real inbox.
$ErrorActionPreference='Stop'
$runner=& "$PSScriptRoot\..\Get-TestRunner.ps1"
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
        requestedAt=$now.AddMinutes(-12).ToString('o')}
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
    Add-RdpQueueEstimates $cfg $inbox $sid $Turns $items $Paused $null $now
    $items
}
function Save-HandoffSample([int]$Sequence,[int]$Queued,[int]$Dispatched,[string]$Defect='') {
    $r=New-Request 'another-project'
    $r.requestedAt=$now.AddSeconds($Dispatched).ToString('o')
    $r|Add-Member NoteProperty queuedAt ($now.AddSeconds($Queued).ToString('o'))
    $r|Add-Member NoteProperty sequence $Sequence
    $o=New-TimingRecord $r 5
    $o.sequence=$Sequence
    $o.queuedAt=$r.queuedAt
    $o.started=$now.AddSeconds($Dispatched+1).UtcDateTime.ToString('o')
    $o.finished=$now.AddSeconds($Dispatched+6).UtcDateTime.ToString('o')
    switch ($Defect) {
        'sequence' { $o.sequence++ }
        'failed' { $o.state='testFailed';$o.exitCode=1 }
        'guard' { $o.handoffGuard=@{observationError=$true} }
        'session' { $r.targetSessionId=4;$o.session=4 }
    }
    Save-Receipt $r $o
    # Restore/copy can give distinct requests identical file times.
    [IO.File]::SetLastWriteTimeUtc("$inbox\$($r.id).json",$now.UtcDateTime)
}
try {
    [void][IO.Directory]::CreateDirectory($inbox)
    # A continuously waiting queue. Each worker starts 1s after dispatch,
    # and each successor is dispatched 2s after the previous test ends.
    $dispatch=$now.AddMinutes(-10)
    $sequence=0
    foreach ($n in 30,50,70,90,110) {
        $r=New-Request
        $r.requestedAt=$dispatch.ToString('o')
        $r|Add-Member NoteProperty queuedAt ($dispatch.AddSeconds(-5).ToString('o'))
        $r|Add-Member NoteProperty sequence (++$sequence)
        $record=New-TimingRecord $r $n
        $record.queuedAt=$r.queuedAt
        $record.sequence=$r.sequence
        $record.started=$dispatch.AddSeconds(1).UtcDateTime.ToString('o')
        $record.finished=$dispatch.AddSeconds(1+$n).UtcDateTime.ToString('o')
        Save-Receipt $r $record
        [IO.File]::SetLastWriteTimeUtc("$inbox\$($r.id).json",$dispatch.UtcDateTime)
        $dispatch=$dispatch.AddSeconds(3+$n)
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
    $head.requestedAt=$now.AddSeconds(-41).ToString('o')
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
    Require ($rows[2].estimate.wait.typicalSeconds -eq ($timing.execution.medianSeconds+70+6) -and
        $rows[2].estimate.wait.slowSeconds -eq ($timing.execution.p80Seconds+90+6) -and $rows[2].estimate.ahead -eq 2) 'FIFO sum'
    Require ($timing.wait.typicalSeconds -eq 0 -and !$timing.startup -and !$timing.handoff -and
        $rows[1].estimate.handoff.samples -eq 4 -and $rows[1].estimate.handoff.medianSeconds -eq 2 -and
        $rows[1].estimate.startup.samples -eq 5 -and $rows[1].estimate.startup.medianSeconds -eq 1 -and
        $rows[1].estimate.confidence.level -ceq 'low') 'Handoff and startup attribution'
    'PASS running time excludes queue age, each boundary and pending startup is counted once'
    $single=[pscustomobject]@{id=$head.id;state='running';exitCode=$null}
    Add-RdpStatusEstimate $cfg $inbox $sid $single $null $head
    $serial=$single|ConvertTo-Json -Depth 8
    Require ($single.estimate.execution.samples -eq 4 -and $serial -notmatch 'targetAccount|submitterSid|test|snapshotRoot|requestedAt') 'Status exposed timing inputs'
    $queued=[pscustomobject]@{id=$b.id;state='queued';exitCode=$null}
    Add-RdpStatusEstimate $cfg $inbox $sid $queued @($a,$b) $null
    Require ($queued.estimate.ahead -eq 1 -and $queued.estimate.wait.typicalSeconds -in (39..43)) 'Queued projection'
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
    $manual=[RdpTest.TimingContext]::new('background','','urgent')
    Add-RdpStatusEstimate $cfg $inbox $sid $silent $null $head $manual
    Require ($silent.estimate.urgency.reason -ceq 'userUrgent' -and !$silent.estimate.execution) 'Wait ignored the instruction or scanned history'
    $RdpWaitingForReceipt=$false
    $group=[pscustomobject]@{id=$b.id;state='queued';mode='group';exitCode=$null}
    Add-RdpStatusEstimate $cfg $inbox $sid $group $null $null $manual
    Require ($group.estimate.urgency.reason -ceq 'userUrgent' -and !$group.estimate.ahead) 'No ETA should be invented for a group'
    $finished=[pscustomobject]@{id=$b.id;state='passed';exitCode=0}
    Add-RdpStatusEstimate $cfg $inbox $sid $finished @($a,$b) $null $manual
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
        if ($other.request) {
            $other.request.requestedAt=$now.ToString('o')
            Write-RdpJson "$inbox\$($other.id).json" $other.request
        }
        $rows=Get-TestView @($other,$b,$c)
        Require ($rows[2].estimate.wait.reason -ceq $reason -and $null -eq $rows[2].estimate.wait.typicalSeconds -and
            $rows[2].estimate.execution.medianSeconds -eq 70) "Partial sum for $condition"
    }
    'PASS paused queue, handoff, manual steps, unknown jobs and missing timings suppress partial ETAs'

    $first=New-Request
    $first.requestedAt=$now.AddSeconds(-12).ToString('o')
    Write-RdpJson "$inbox\$($first.id).json" $first
    $first.requestedAt=$null # What the original .turn.json contains
    $delayed=New-TimingTurn $first dispatched
    $rows=Get-TestView @($delayed,$b)
    Require ($rows[0].estimate.startupElapsedSeconds -ge 12 -and
        $rows[0].estimate.startup.reason -ceq 'startupOverdue' -and $rows[1].estimate.wait.reason -ceq 'startupOverdue' -and
        $rows[1].estimate.confidence.level -ceq 'low' -and $null -eq $rows[1].estimate.wait.typicalSeconds -and
        $null -eq $rows[1].estimate.wait.slowSeconds -and $rows[1].estimate.execution.medianSeconds -eq 70) 'Overdue worker'
    'PASS delayed dispatch uses published time, drops the stale wait for every follower and keeps execution independent'
    $lateStart=New-TimingRecord $first 5
    $lateStart.requestedAt=$now.AddSeconds(-12).ToString('o')
    $lateStart.started=$now.AddSeconds(-1).ToString('o')
    $lateStart.state='running';$lateStart.finished=$null;$lateStart.exitCode=$null
    [void][IO.Directory]::CreateDirectory("$lab\jobs\$($first.id)")
    Write-RdpJson "$lab\jobs\$($first.id)\started.json" $lateStart
    $rows=Get-TestView @((New-TimingTurn $first running),$b)
    Require ($rows[0].estimate.wait.typicalSeconds -eq 0 -and $rows[0].estimate.startupElapsedSeconds -eq 11 -and
        $rows[0].estimate.execution.reason -ceq 'slowStartup' -and $rows[1].estimate.wait.reason -ceq 'slowStartup' -and
        $null -eq $rows[1].estimate.wait.slowSeconds -and $rows[1].estimate.confidence.level -ceq 'low') 'Stale ETA after claim'
    'PASS abnormal startup remains visible after the claim and suppresses an optimistic handoff time'
    $delayed.request.suite='mismatch'
    $rows=Get-TestView @($delayed,$b)
    Require ($rows[1].estimate.wait.reason -ceq 'invalidTiming' -and !$rows[1].estimate.wait.typicalSeconds) 'Dispatch mismatch'
    $different=New-TimingTurn (New-Request)
    $different.request.originSessionId=7
    $rows=Get-TestView @($a,$different)
    Require ($rows[1].estimate.wait.reason -ceq 'unknownHandoff' -and !$rows[1].estimate.handoff) 'Compared incompatible origins'
    'PASS an unrelated dispatch clock or different session cannot supply an ETA'

    Save-HandoffSample 10 -101 -100
    Save-HandoffSample 11 -99 -92 'failed'
    Save-HandoffSample 12 -98 -84
    Save-HandoffSample 13 -83 -76 'sequence'
    Save-HandoffSample 14 -82 -68
    Save-HandoffSample 15 -67 -60 'guard'
    Save-HandoffSample 16 -66 -52
    Save-HandoffSample 17 -51 -44 'session'
    Save-HandoffSample 18 -50 -36
    Save-HandoffSample 19 -29 -28 # arrived after job 18 finished
    $rows=Get-TestView @($a,$b)
    Require ($rows[1].estimate.handoff.samples -eq 4) 'Invalid pair bridged a barrier or counted idle time'
    Save-HandoffSample 20 -27 -20
    $rows=Get-TestView @($a,$b)
    Require ($rows[1].estimate.handoff.samples -eq 5 -and $rows[1].estimate.execution.samples -eq 5) 'Valid pair or suite filtering lost'
    'PASS shared handoff samples ignore timestamp ties, idle gaps, failures, mismatches and guarded jobs'
} finally {
    $absolute=[IO.Path]::GetFullPath($lab)
    if([IO.Path]::GetDirectoryName($absolute) -ieq $parent -and [IO.Path]::GetFileName($absolute) -cmatch '^rdp-estimate-[0-9a-f]{32}$'){
        Remove-Item -LiteralPath $absolute -Recurse -Force
    }
}
