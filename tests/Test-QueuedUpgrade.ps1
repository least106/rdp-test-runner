# Real FIFO, real compiler and CLI, fake Task Scheduler. No desktop is created.
$ErrorActionPreference='Stop'
$source=Split-Path $PSScriptRoot -Parent
. "$source\Common.ps1"
. "$source\Session.ps1"
. "$source\AutoDesktop.ps1"
. "$source\Queue.ps1"
$identity=Get-RdpExecutionIdentity
$sid=$identity.UserSid
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf='rdp-queued-update-'+[guid]::NewGuid().ToString('N')
$lab=Join-Path $parent $leaf
$inbox="$lab\state\inbox\$sid"
$cfg=[pscustomobject]@{version=1;taskName='synthetic';targetSid=$sid;submitterSids=@($sid)
    stateRoot="$lab\state";sharedLockFile="$lab\shared.lock"}
function Require($test,$message) { if (!$test) { throw $message } }
$run={
    param($Installer,$Directory,$Sid,$Seconds)
    $ErrorActionPreference='Stop'
    $fixture=[pscustomobject]@{State=3;Enabled=$true;Type=0;WorkingDirectory=$Directory;Definition=$null;Count=1
        Path="$Directory\RdpDesktop.exe";Arguments='--worker "$(Arg0)"'}
    $fixture.Definition=[pscustomobject]@{Actions=$fixture;Settings=@{AllowDemandStart=$true;MultipleInstances=0}
        Principal=@{RunLevel=0;LogonType=3};Triggers=@()
        XmlText="<Task><Principals><Principal><UserId>$Sid</UserId></Principal></Principals></Task>"}
    $fixture|Add-Member ScriptMethod Connect {}
    foreach($method in 'GetFolder','GetTask','Item') { $fixture|Add-Member ScriptMethod $method { return $this } }
    $fixture|Add-Member ScriptMethod GetInstances { [pscustomobject]@{Count=0} }
    function New-Object([string]$ComObject) {
        if ($ComObject -ne 'Schedule.Service') { throw 'Unexpected COM request.' }
        return $fixture
    }
    & $Installer -InstallRoot $Directory -QueueTimeoutSeconds $Seconds
}
function Start-FixtureUpdate($Path=$source,$Seconds=25) {
    $ps=[PowerShell]::Create()
    $null=$ps.AddScript($run.ToString()).AddArgument("$Path\Update-Runner.ps1").AddArgument($lab).AddArgument($sid).AddArgument($Seconds)
    $item=@{ps=$ps;work=$ps.BeginInvoke()}
    $clients.Add($item)
    $item
}
function Receive-Update($item,[switch]$Failure) {
    Require ($item.work.AsyncWaitHandle.WaitOne(40000)) 'Test updater did not finish.'
    try { $lines=$item.ps.EndInvoke($item.work) }
    catch { if ($Failure) { $item.failure=$_.Exception.Message; return }; throw }
    if ($Failure) { throw "Unexpected success: $lines" }
    if ($item.ps.HadErrors) { throw ($item.ps.Streams.Error -join ' ') }
    ConvertFrom-RdpJson ($lines -join ' ')
}
function Get-TurnId($item) {
    $watch=[Diagnostics.Stopwatch]::StartNew()
    do {
        $gate=Enter-RdpLifecycle -QueueOnly
        try {
            $rows=@(Get-RdpTurns $cfg $identity $inbox)
            $turn=@($rows|Where-Object { Test-RdpUpdateTurn $_ })
            if ($turn.Count -eq 1) {
                $view=Get-RdpQueueView $inbox $rows|Where-Object id -ceq $turn[0].id
                Require ($view.mode -ceq 'update' -and $view.position -eq 2) 'Wrong FIFO position.'
                return $turn[0].id
            }
        } finally { Exit-RdpLifecycle $gate }
        if ($item.work.IsCompleted) { Receive-Update $item; throw 'Update bypassed the active project.' }
        Start-Sleep -Milliseconds 50
    } while ($watch.Elapsed.TotalSeconds -lt 10)
    throw 'Missing update ticket.'
}
function New-LocalTicket($Project) {
    $gate=Enter-RdpLifecycle
    try {
        $turn=New-RdpTurn $identity ([guid]::NewGuid().ToString('N')) legacy $Project smoke @(Get-RdpTurns $cfg $identity $inbox)
        Write-RdpJson "$inbox\$($turn.id).turn.json" $turn
        return $turn.id
    } finally { Exit-RdpLifecycle $gate }
}
function Remove-LocalTicket($Id) {
    $gate=Enter-RdpLifecycle
    try { [RdpTest.QueueStore]::Retire($inbox,$Id,$true) } finally { Exit-RdpLifecycle $gate }
}
$clients=[Collections.Generic.List[object]]::new()
$lease=$null
try {
    [void][IO.Directory]::CreateDirectory($inbox)
    [void][IO.Directory]::CreateDirectory("$lab\probe")
    Write-RdpJson "$lab\runner.json" $cfg
    [IO.File]::WriteAllText($cfg.sharedLockFile,'marker')
    $files=@(Get-RdpRunnerFiles)
    foreach ($f in $files) { [IO.File]::Copy("$source\$f","$lab\$f") }
    # Pre-core installs are idle-only. Provision the test binaries there.
    $seed=Receive-Update (Start-FixtureUpdate)
    Require ($seed.state -ceq 'updated' -and $seed.selfCheck) 'Fixture installation failed.'
    $first=New-LocalTicket before
    [void][IO.Directory]::CreateDirectory("$lab\state\desktops")
    $hostFile=Get-RdpHostPath $cfg $identity
    $token=[guid]::NewGuid().ToString('N')
    $signal=[Threading.EventWaitHandle]::new($false,'ManualReset',"Local\RdpTestRunner.Stop.$token")
    try {
        Write-RdpJson $hostFile @{token=$token;state='ready'}
        $item=Start-FixtureUpdate
        $id=Get-TurnId $item
        $waiting=New-LocalTicket bound
        Remove-LocalTicket $first
        $timer=[Diagnostics.Stopwatch]::StartNew()
        do {
            Start-Sleep -Milliseconds 100
            # Like the CLI, hold the queue gate while the updater can replace its ticket.
            $gate=Enter-RdpLifecycle -QueueOnly
            try { $rows=@(Get-RdpTurns $cfg $identity $inbox) }
            finally { Exit-RdpLifecycle $gate }
        } while ($rows[0].id -ne $waiting -and $timer.Elapsed.TotalSeconds -lt 5)
        Require ($rows.Count -eq 2 -and $rows[0].id -ceq $waiting -and $rows[1].id -ceq $id -and
            !$signal.WaitOne(0)) 'Update blocked a bound viewer user or requested logoff.'
        Remove-LocalTicket $waiting
    } finally { $signal.Dispose() }
    $idle=Receive-Update $item
    Require ($idle.id -ceq $id -and $idle.selfCheck) 'Idle viewer did not release the update.'
    'PASS a live viewer keeps its bound callers, with no forced logoff or new update ID'
    $first=New-LocalTicket before
    $item=Start-FixtureUpdate -Seconds 2
    $id=Get-TurnId $item
    Receive-Update $item -Failure
    $expired=Get-RdpQueueStatus $cfg $identity $inbox $id
    Require ($expired.state -ceq 'timedOut' -and $expired.exitCode -eq 124 -and
        !(Test-Path "$inbox\$id.turn.json") -and (Test-Path "$inbox\$first.turn.json")) 'Queue timeout lost another ticket.'
    'PASS queue timeout retires only the updater, with no application changes'

    [IO.File]::Delete("$lab\ExitChoices.ps1")
    $lease=[IO.File]::Open($cfg.sharedLockFile,'Open','ReadWrite','Read')
    $item=Start-FixtureUpdate
    $id=Get-TurnId $item
    $last=New-LocalTicket after
    Write-RdpJson "$inbox\queue.pause.json" @{test=$true}
    Remove-LocalTicket $first
    Start-Sleep -Milliseconds 500
    Require (!(Test-Path "$inbox\$id.local")) 'Update ignored queue pause.'
    [IO.File]::Delete("$inbox\queue.pause.json")
    Start-Sleep -Milliseconds 550
    Require (!(Test-Path "$inbox\$id.local") -and !(Test-Path "$lab\ExitChoices.ps1")) 'Update ignored shared lock.'
    $lease.Dispose()
    $lease=$null
    $ok=Receive-Update $item
    $rows=@(Get-RdpTurns $cfg $identity $inbox)
    $manifest=Read-RdpJson "$lab\state\updates\$id\backup.json"
    Require ($ok.id -ceq $id -and $ok.state -ceq 'updated' -and $ok.selfCheck -and !$ok.rolledBack -and
        $rows.Count -eq 1 -and $rows[0].id -ceq $last -and $manifest.id -ceq $id -and !$manifest.files.'ExitChoices.ps1' -and
        $manifest.files.'RdpCore.dll' -ceq (Get-FileHash "$($ok.backup)\RdpCore.dll").Hash) 'Backup or handoff mismatch.'
    Remove-LocalTicket $last
    'PASS update respects FIFO, pause and the file lock, verifies a backup and hands off to the next project'

    # Inject a failing child self-check in an isolated copy of the installer.
    $copy="$lab\package"
    [void][IO.Directory]::CreateDirectory("$copy\probe")
    foreach ($name in $files) { [IO.File]::Copy("$source\$name","$copy\$name") }
    $script=[IO.File]::ReadAllText("$source\Update-Runner.ps1")
    [IO.File]::WriteAllText("$copy\Update-Runner.ps1",$script.Replace('rdp-test.ps1" selfcheck','rdp-test.ps1" selfcheck extra'))
    [IO.File]::Delete("$lab\ExitChoices.ps1")
    $originals=@{}
    foreach ($name in $files+@('runner.json','RdpDesktop.exe','RdpCleanup.exe','RdpCore.dll','StartupManager.exe','StartupFilter.exe')) {
        if ($name -ne 'ExitChoices.ps1') { $originals[$name]=(Get-FileHash "$lab\$name").Hash }
    }
    $broken=Start-FixtureUpdate $copy
    Receive-Update $broken -Failure
    $rolled=@(Get-ChildItem "$lab\state\updates\*\result.json"|ForEach-Object { Read-RdpJson $_.FullName }|Where-Object state -ceq 'rolledBack')
    Require ($rolled.Count -eq 1 -and $rolled[0].rolledBack -and !$rolled[0].selfCheck -and
        $rolled[0].error -ceq 'Installed CLI failed its offline self-check.' -and
        !(Test-Path "$lab\ExitChoices.ps1") -and !(Test-Path "$inbox\*.turn.json") -and !(Test-RdpQueuePaused $inbox)) "Unexpected rollback result. $($broken.failure)"
    foreach ($name in $originals.Keys) {
        Require ((Get-FileHash "$lab\$name").Hash -ceq $originals[$name]) "Rollback changed $name"
    }
    $again=Receive-Update (Start-FixtureUpdate)
    $noop=Receive-Update (Start-FixtureUpdate)
    Require ($again.selfCheck -and $noop.selfCheck -and $noop.state -ceq 'unchanged' -and !$noop.backup) 'Re-run was not idempotent.'
    'PASS failing post-install self-check restores every original hash and absence, and a later update succeeds'
} finally {
    if ($lease) { $lease.Dispose() }
    foreach ($client in $clients) { $client.ps.Dispose() }
    $path=(Get-Item -LiteralPath $lab).FullName
    if ([IO.Path]::GetDirectoryName($path) -ieq $parent -and [IO.Path]::GetFileName($path) -ceq $leaf) {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
