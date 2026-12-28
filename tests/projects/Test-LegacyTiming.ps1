#requires -Version 5.1
# Exercise the legacy slot boundaries without live scheduler objects or inboxes.
$ErrorActionPreference='Stop'
$runner=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$runner\Common.ps1"
. "$runner\Session.ps1"
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$lab=Join-Path $parent ('rdp-legacy-'+[guid]::NewGuid().ToString('N'))
$cfg=@{stateRoot=$lab;submitterSids=@('test')}
$caller=@{UserSid='test';Elevated=$false}
$inbox="$lab\inbox\test"
$path="$inbox\legacy-durations.json"
function Require($Test,[string]$Message) { if (!$Test) { throw $Message } }

try {
    [void][IO.Directory]::CreateDirectory($inbox)
    # Give this isolated copy its own event so it cannot signal the real viewer.
    $source=[IO.File]::ReadAllText("$runner\Queue.ps1").Replace('Local\RdpTestRunner.QueueActive',('Local\'+[guid]::NewGuid().ToString('N')))
    [IO.File]::WriteAllText("$lab\Queue.ps1",$source)
    [IO.File]::Copy("$runner\ExitChoices.ps1","$lab\ExitChoices.ps1")
    . "$lab\Queue.ps1"
    function Get-RdpTask { 'fixture' }
    function Enter-RdpLifecycle { $script:held=$true }
    function Exit-RdpLifecycle { $script:held=$false }
    function Invoke-RdpQueuePump($Config,$Identity,$Inbox,$Task,$Join) {
        $Join.owner=@{pid=1;start=1}
        $Join.queuedAt=[DateTimeOffset]::UtcNow.AddHours(-1).ToString('o')
        Write-RdpJson "$Inbox\$($Join.id).turn.json" $Join
        [IO.File]::WriteAllText("$Inbox\$($Join.id).local",'')
    }
    function Start-FixtureTurn([string]$Kind='legacy',[string]$Task='') {
        Enter-RdpLocalTurn $cfg $caller ([guid]::NewGuid().ToString('N')) $Kind 'editor' 'preview' $Task
    }

    $turn=Start-FixtureTurn
    Require ($turn.occupancy.IsRunning -and !(Test-Path $path)) 'Sample was recorded before handoff.'
    Exit-RdpLocalTurn $turn
    $samples=@(Get-RdpLegacyDurations $inbox)
    Require (!$script:held -and !$turn.occupancy.IsRunning -and $samples.Count -eq 1 -and
        $samples[0].seconds -gt 0 -and $samples[0].seconds -lt 60 -and $samples[0].project -ceq 'editor' -and
        $samples[0].suite -ceq 'preview' -and $samples[0].seconds -eq $turn.occupancy.Elapsed.TotalSeconds) 'Queue delay leaked into slot duration.'
    Require (((Read-RdpJson $path).samples[0].PSObject.Properties.Name | Sort-Object) -join ',' -ceq 'finished,project,seconds,suite') 'Unexpected stored fields.'
    Exit-RdpLocalTurn (Start-FixtureTurn refresh)
    Require (@(Get-RdpLegacyDurations $inbox).Count -eq 1) 'Maintenance shared legacy history.'
    'PASS legacy clock starts at admission, stores only occupancy and excludes refresh'

    # Busy scheduled tasks keep their slot after a caller timeout.
    $turn=Start-FixtureTurn legacy 'fixture'
    & {
        function New-Object([string]$ComObject) {
            if ($ComObject -cne 'Schedule.Service') { throw 'Unexpected external object.' }
            $mock=[pscustomobject]@{}
            $mock | Add-Member ScriptMethod Connect {}
            $mock | Add-Member ScriptMethod GetFolder { $this }
            $mock | Add-Member ScriptMethod GetTask { 'busy' }
            $mock
        }
        function Test-RdpTaskBusy($Task) { $Task -ceq 'busy' }
        Exit-RdpLocalTurn $turn
    }
    Require (!$script:held -and (Test-Path "$inbox\$($turn.id).local") -and
        (Read-RdpJson "$inbox\$($turn.id).turn.json").owner.pid -eq 0 -and
        @(Get-RdpLegacyDurations $inbox).Count -eq 1) 'Busy slot released or recorded.'
    'PASS a timed-out caller with a busy worker does not publish a partial duration'

    $now=[DateTimeOffset]::UtcNow
    $rows=@(foreach ($n in 1..64) {
        @{project='editor';suite='preview';seconds=$n;finished=$now.AddSeconds(-$n).ToString('o')}
    })
    Write-RdpJson $path @{samples=$rows} -Replace
    Exit-RdpLocalTurn (Start-FixtureTurn)
    $samples=@(Get-RdpLegacyDurations $inbox)
    Require ($samples.Count -eq 64 -and $samples[-1].seconds -eq 63 -and
        @(Get-RdpLegacyDurations "$lab\inbox\another").Count -eq 0) 'History retention or isolation failed.'
    $record=@{id=[guid]::NewGuid().ToString('N');project='editor';suite='preview';kind='legacy';queueTicket=@{State='running'}}
    [IO.File]::WriteAllText("$inbox\$($record.id).local",'')
    [IO.File]::SetLastWriteTimeUtc("$inbox\$($record.id).local",$now.UtcDateTime.AddSeconds(-10))
    $elapsed=Get-RdpElapsedSeconds $cfg $inbox 'test' $record $now
    $history=Get-RdpDurationHistory $cfg $inbox 'test' @($record) $now.AddSeconds(1)
    $prediction=$history.Predict('editor','preview','legacy','',$elapsed,$now.AddSeconds(1))
    Require ([Math]::Abs($elapsed-10) -lt 0.01 -and $prediction.scope -ceq 'legacy' -and $prediction.samples -ge 3 -and
        $prediction.medianSeconds -gt 0) 'Running legacy turn did not use the slot marker and stored durations.'
    'PASS recent samples are bounded, isolated and consumed with elapsed slot time'

    [IO.File]::WriteAllText($path,('x'*65537))
    Exit-RdpLocalTurn (Start-FixtureTurn)
    Require ((Get-Item $path).Length -eq 65537 -and @(Get-RdpLegacyDurations $inbox).Count -eq 0) 'Oversized history was read or overwritten.'
    [IO.File]::WriteAllText($path,'invalid')
    Require (@(Get-RdpLegacyDurations $inbox).Count -eq 0) 'Malformed history accepted.'
    $turn=Start-FixtureTurn
    $file=[IO.File]::Open($path,'Open','ReadWrite','None')
    try { Exit-RdpLocalTurn $turn } finally { $file.Dispose() }
    Require (!$script:held -and !(Test-Path "$inbox\$($turn.id).local") -and !(Test-Path "$inbox\$($turn.id).turn.json") -and
        [IO.File]::ReadAllText($path) -ceq 'invalid') 'History failure blocked slot handoff.'
    'PASS invalid, oversized or locked history cannot change handoff'
} finally {
    $full=[IO.Path]::GetFullPath($lab)
    if ([IO.Path]::GetDirectoryName($full) -ieq $parent -and [IO.Path]::GetFileName($full) -cmatch '^rdp-legacy-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $full -Recurse -Force
    }
}
