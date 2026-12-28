#requires -Version 5.1
# Synthetic WTS, launcher and task objects. No credentials, connections or scheduled tasks.
$ErrorActionPreference = 'Stop'
$root = & "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$root\Common.ps1"
. "$root\Session.ps1"
. "$root\AutoDesktop.ps1"
function Require($ok,[string]$why) { if (!$ok) { throw $why } }
function Reject([scriptblock]$action,[string]$reason) {
    try { $null = & $action } catch { if ($_.Exception.Message -like $reason) { return }; throw }
    throw "Expected rejection: $reason"
}
$sid = 'S-1-5-21-100-200-300-1001'
$other = 'S-1-5-21-100-200-300-1002'
$caller = [pscustomobject]@{Session=1;UserSid=$sid;Elevated=$false}
$config = [pscustomobject]@{targetSid=$sid;submitterSids=@($sid);stateRoot=(Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')))}
function Row([int]$Number, [int]$Protocol=2, [string]$User=$sid) {
    [pscustomobject]@{Id=$Number;State=0;Protocol=$Protocol;UserSid=$User;UserName='Test';Account='PC\Test';Error=''}
}
function Get-IsolatedTestSessions { $script:rows }
function Get-IsolatedConsoleSessionId { 1 }
$console = Row 1 0
$rows = @($console)
Require (Test-RdpAutoOrigin $config $caller) 'Valid source refused.'
foreach ($bad in @(@{Session=0;UserSid=$sid},@{Session=2;UserSid=$sid},@{Session=1;UserSid=$other},
                   @{Session=1;UserSid=$sid;Elevated=$true})) {
    Require (!(Test-RdpAutoOrigin $config $bad)) 'Unsafe source accepted.'
}
$rows = @((Row 1 0 $other))
Require (!(Test-RdpAutoOrigin $config $caller)) 'Another console owner was accepted.'
$rows = @((Row 1 2))
Require (!(Test-RdpAutoOrigin $config $caller)) 'Nested RDP was accepted.'
'PASS automatic startup requires an active matching non-elevated console identity'

# Use an isolated installation. No viewer, Task Scheduler or system setting is involved.
$site = $config.stateRoot
$null = [IO.Directory]::CreateDirectory($site)
$sources = 'Common.ps1','AutoDesktop.ps1','DesktopHost.cs','Set-DesktopIdle.ps1'
$policy = "$site\desktop-idle.json"
$tool = "$site\Set-DesktopIdle.ps1"
try {
    foreach ($name in $sources) { [IO.File]::Copy("$root\$name","$site\$name") }
    Write-RdpJson "$site\runner.json" @{version=1;stateRoot="$site\state"}
    $original = [IO.File]::ReadAllText("$site\runner.json")
    $show = & $tool | ConvertFrom-Json
    Require ($show.configuredIdleSeconds -eq 60 -and ![IO.File]::Exists($policy)) 'Read changed the default.'
    foreach ($seconds in 15,3600,30) {
        $answer = & $tool -Seconds $seconds | ConvertFrom-Json
        Require ($answer.configuredIdleSeconds -eq $seconds -and $answer.appliesTo -ceq 'nextManagedDesktop') 'Policy write failed.'
    }
    foreach ($bad in '0','14','3601','-20','30.2','+60','60s') {
        Reject { & $tool -Seconds $bad } '*'
        Require ([RdpTest.DesktopIdle]::Read($site) -eq 30) 'Rejected input changed the policy.'
    }
    Require ($original -ceq [IO.File]::ReadAllText("$site\runner.json")) 'Installation settings changed.'
    'PASS idle policy defaults to 60, updates within bounds and leaves runner.json intact'
    foreach ($raw in '{}','{"idleSeconds":14}','{"idleSeconds":3601}','{"idleSeconds":"15"}',
        '{"idleSeconds":1.5}','{"idleSeconds":15,"idleSeconds":60}','{"idleSeconds":15,"extra":0}',(' '*257)) {
        [IO.File]::WriteAllText($policy,$raw)
        Reject { [RdpTest.DesktopIdle]::Read($site) } '*desktop-idle.json*'
    }
    $null = & $tool -Seconds 60
    Require ([RdpTest.DesktopIdle]::Read($site) -eq 60) 'Could not repair a malformed policy.'
    'PASS malformed, duplicate, oversized and out-of-range policy files cannot shorten a lease'
} finally {
    foreach ($name in $sources + @('runner.json','desktop-idle.json')) { [IO.File]::Delete("$site\$name") }
    [IO.Directory]::Delete($site)
}

$action = @{Type=0;Path='"C:\Example Apps\FanControl.exe"'}
$trigger = @{Type=9;Enabled=$true;UserId=''}
$definition = @{Principal=@{LogonType=3};Triggers=@($trigger);Actions=@($action)}
$job = @{Enabled=$true;Definition=$definition}
$running = @{FanControl=$true}
Require ((Get-RdpLogonProgram $job $sid $running) -eq 'FanControl') 'Missed an all-users interactive logon task.'
Require (!(Get-RdpLogonProgram $job $sid @{})) 'Reported an absent console app.'
$definition.Settings = @{MultipleInstances=2}
$job.State = 4
$job.InstanceCount = 1
$job | Add-Member ScriptMethod GetInstances { [pscustomobject]@{Count=$this.InstanceCount} }
Require (!(Get-RdpLogonProgram $job $sid $running)) 'IgnoreNew with a live task was blocked.'
$job.State = 3
Require ((Get-RdpLogonProgram $job $sid $running) -eq 'FanControl') 'Detached launcher was trusted.'
$job.State = 4
$job.InstanceCount = 0
Require ((Get-RdpLogonProgram $job $sid $running) -eq 'FanControl') 'Stale Running state was trusted.'
$job.InstanceCount = 1
foreach ($policy in 0,1,3) {
    $definition.Settings.MultipleInstances = $policy
    Require ((Get-RdpLogonProgram $job $sid $running) -eq 'FanControl') 'Parallel, queue or restart was treated as IgnoreNew.'
}
$trigger.Type = 0
Require (!(Get-RdpLogonProgram $job $sid $running)) 'Console event trigger treated as a logon trigger.'
$trigger.Type = 9
'PASS only a currently running IgnoreNew task can suppress a duplicate launch warning'
$trigger.UserId = $other
Require (!(Get-RdpLogonProgram $job $sid $running)) 'Reported a different target account.'
$trigger.UserId = $sid
Require ((Get-RdpLogonProgram $job $sid $running) -eq 'FanControl') 'Missed a same-user task.'
$definition.Principal.LogonType = 5
Require (!(Get-RdpLogonProgram $job $sid $running)) 'Service task blocked a login.'
$definition.Principal.LogonType = 3
$trigger.Enabled = $false
Require (!(Get-RdpLogonProgram $job $sid $running)) 'Disabled trigger blocked a login.'
$trigger.Enabled = $true
$trigger.Type = 1
Require (!(Get-RdpLogonProgram $job $sid $running)) 'Timer blocked a login.'
'PASS logon checks use active interactive triggers, target SID and console apps'

$silent = '"C:\Example Apps\wallpaper64.exe" -silent'
Require ((Get-RdpWallpaperConflict $silent @{wallpaper64=$true}) -eq 'wallpaper64') 'Missed 64-bit wallpaper startup.'
Require ((Get-RdpWallpaperConflict 'C:\Apps\wallpaper32.exe -silent' @{wallpaper32=$true}) -eq 'wallpaper32') 'Missed 32-bit startup.'
Require (!(Get-RdpWallpaperConflict $silent @{})) 'Wallpapers on another desktop affected this login.'
Require (!(Get-RdpWallpaperConflict 'C:\Apps\wallpaper64.exe.other' @{wallpaper64=$true})) 'Unrelated file blocked.'
Require (!(Get-RdpWallpaperConflict '' @{wallpaper64=$true})) 'Missing startup value blocked a login.'
'PASS wallpaper conflicts need both an autorun and a running console instance'

$attempts = 0
$allowed = $true
$actualDesktopInfo = (Get-Command Get-RdpDesktopInfo).ScriptBlock
function Get-RdpDesktopInfo {
    [pscustomobject]@{canCreate=($allowed -and !$script:risks.Count);logonConflicts=$script:risks;enabled=$allowed;childSessionId=$(if ($script:managed) { 9 } else { -1 });managed=$script:managed}
}
function Start-RdpPrivateViewer {
    $script:attempts++
    $script:managed = !$script:lost
    $script:rows = @($console,(Row 9 2 $afterLogin))
    [pscustomobject]@{session=9}
}
function Submit([int]$Id=-1,[bool]$Existing=$false,[switch]$ManagedOnly) {
    $filter = @{SessionId=$Id;OriginSessionId=1;ConsoleSessionId=1}
    Get-RdpSubmissionTarget $config $caller $filter $Existing $ManagedOnly.IsPresent
}
$rows = @($console,(Row 7))
Require ((Submit).Id -eq 7) 'Existing session not reused.'
$rows += Row 8
Reject { Submit } '*Several*'
Require ((Submit 8).Id -eq 8) 'Explicit selection lost.'
$rows = @($console)
Reject { Submit 7 } '*No eligible*'
Reject { Submit -Existing $true } '*No eligible*'
$config.targetSid = $other
Reject { Submit } '*No eligible*'
$config.targetSid = $sid
$allowed = $false
Reject { Submit } '*No safe automatic*'
$allowed = $true
$badRow = Row 9
$badRow.Error = 'WTS failure'
$rows = @($console,$badRow)
Reject { Submit } '*No eligible*'
Require (!$attempts) 'Unexpected launch on manual or unsafe selection.'
'PASS reuse, ambiguity, explicit selection, existing-only, other account and blocked startup'

$rows = @($console)
$afterLogin = $other
Reject { Submit } '*No eligible*'
$rows = @($console)
$afterLogin = $sid
Require ((Submit).Id -eq 9 -and (Submit).Id -eq 9 -and $attempts -eq 2) 'Login validation or reuse failed.'
'PASS new child identity is rechecked and subsequent runs reuse it'

$managed = $false
$rows = @($console,(Row 7))
Reject { Submit -ManagedOnly } '*untouched*'
try { Submit -ManagedOnly; throw 'An external desktop was accepted.' }
catch { $blocked=$_.Exception.Data['desktopBlocker'] }
Require ($blocked.session -eq 7 -and $blocked.protocol -ceq 'rdp' -and $blocked.state -ceq 'active' -and
    $blocked.ownership -ceq 'external' -and $blocked.nextAction -ceq 'waitForSignOut') 'Lost active external RDP evidence.'
$rows+=Row 12
$outside=@{childSessionId=12;lifecycle='external';managed=$false}
$blocked=Get-RdpDesktopBlocker $config $caller $outside
Require ($blocked.session -eq 12 -and ($blocked|ConvertTo-Json -Compress) -notmatch 'Test|PC|S-1-') 'Unrelated RDP, account or SID leaked.'
$ambiguous=Get-RdpDesktopBlocker $config $caller @{childSessionId=-1}
Require ($null -eq $ambiguous.session -and $ambiguous.nextAction -ceq 'checkDesktop') 'Guessed one of several users.'
$rows[2].State=4
$blocked=Get-RdpDesktopBlocker $config $caller $outside
Require ($blocked.session -eq 12 -and $blocked.state -ceq 'disconnected' -and $blocked.nextAction -ceq 'waitForSignOut') 'Disconnected desktop treated as released.'
$rows[2].State=1
$blocked=Get-RdpDesktopBlocker $config $caller $outside
Require ($blocked.state -ceq 'unknown' -and $blocked.nextAction -ceq 'checkDesktop') 'Unknown WTS state treated as an active connection.'
$rows[2].State=0
$owned=Get-RdpDesktopBlocker $config $caller @{childSessionId=12;managed=$true;lifecycle='managed'}
Require ($owned.ownership -ceq 'managed' -and $owned.nextAction -ceq 'checkDesktop') 'Live managed host treated as external.'
$badRow=Row 12
$badRow.Error='Example private WTS error'
foreach ($bad in @((Row 12 2 $other),(Row 12 0),$badRow,$null)) {
    $rows=@($console,(Row 7))
    if ($bad) { $rows+=$bad }
    $masked=Get-RdpDesktopBlocker $config $caller $outside
    Require ($null -eq $masked.session -and $masked.protocol -ceq 'unknown' -and $masked.ownership -ceq 'unknown' -and
        $masked.state -ceq 'unknown' -and $masked.nextAction -ceq 'checkDesktop') 'Unverified or foreign desktop identified.'
}
$rows=@((Row 1),(Row 7))
Require ($null -eq (Get-RdpDesktopBlocker $config $caller @{childSessionId=1}).session) 'Console exposed as blocker.'
$rows=@([pscustomobject]@{Id=12})
$unknownBlock=Get-RdpDesktopBlocker $config $caller $outside
Require ($unknownBlock.nextAction -ceq 'checkDesktop' -and $null -eq $unknownBlock.session) 'Broken WTS rows leaked or masked the refusal.'
$rows=@($console,(Row 7))
'PASS desktop diagnosis verifies exact child, external and managed ownership, WTS state and identity without exposing other accounts'
Reject { Submit -ManagedOnly -Id 7 } '*Invalid managed*'
Require ($attempts -eq 2) 'Launched over an existing user session.'
$rows = @($console)
$risks = @('FanControl')
Reject { Submit -ManagedOnly } '*blocked*FanControl*'
Reject { Submit } '*blocked*FanControl*'
Require ($attempts -eq 2) 'Connected on a logon conflict.'
$risks = @()
$lost = $true
Reject { Submit -ManagedOnly } '*ownership changed*'
$rows = @($console)
$lost = $false
Require ((Submit -ManagedOnly).Id -eq 9) 'Managed creation failed.'
$rows += Row 7
$risks = @('FanControl')
Require ((Submit -ManagedOnly).Id -eq 9 -and $attempts -eq 4) 'Managed reuse selected a foreign session.'
$rows = @($console,(Row 7))
Reject { Submit -ManagedOnly } '*No eligible*'
'PASS managed-only dispatch refuses external, vanished or replaced child sessions'

$nonce = [guid]::NewGuid().ToString('N')
$path = Join-Path ([IO.Path]::GetTempPath()) "$nonce.test.json"
function Get-RdpHostPath { $path }
$stubTask = [pscustomobject]@{State=4}
$stop = $null
try {
    Write-RdpJson $path @{state='ready';session=9;token=$nonce}
    # A reader can race an atomic replace. Never retry dispatch or accept a stale receipt.
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Threading;
public static class ReceiptLock {
    public static Thread Hold(string path) {
        var handle = File.Open(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
        var thread = new Thread(new ThreadStart(delegate { Thread.Sleep(80); handle.Dispose(); }));
        thread.Start();
        return thread;
    }
}
'@
    $lockThread = [ReceiptLock]::Hold($path)
    try {
        $read = Read-RdpHostReceipt $path
        Require ($read.token -ceq $nonce -and $read.state -ceq 'ready') 'Transient receipt lock lost a valid host.'
    } finally { $lockThread.Join() }
    $lockHandle = [IO.File]::Open($path,'Open','ReadWrite','None')
    try {
        $refused = $false
        try { $null = Read-RdpHostReceipt $path }
        catch { $refused = ($_.Exception.GetBaseException().HResult -band 65535) -eq 32 }
        Require $refused 'A persistent lock did not preserve the Windows sharing error.'
    } finally { $lockHandle.Dispose() }
    'PASS viewer receipt tolerates a transient lock and reports a persistent one'

    $answer = Stop-RdpManagedDesktop $config $caller $stubTask
    Require (!$answer.released -and $answer.reason -eq 'unmanaged') 'Stale receipt authorized release.'
    $stop = [Threading.EventWaitHandle]::new($false,'ManualReset',"Local\RdpTestRunner.Stop.$nonce")
    $managed = $false
    Reject { Stop-RdpManagedDesktop $config $caller $stubTask } '*ownership changed*'
    $managed = $true
    Reject { Stop-RdpManagedDesktop $config $caller $stubTask } '*busy*'
    Require (!$stop.WaitOne(0)) 'Signalled a busy or replaced desktop.'
    'PASS stale, replaced and busy desktops cannot be released'

    # Observe the same ID across active, disconnected, replaced and absent WTS
    # rows. Keep a live Stop signal throughout to detect accidental second requests.
    function Get-RdpChildSnapshot { $script:child }
    function Get-RdpChildLogonStamp([int]$Session) {
        if ($script:unknown -or $Session -ne 9) { throw 'Unobservable login' }
        $script:stamp
    }
    function Get-RdpLogonConflicts {}
    $child = @{enabled=$true;id=9;reserved=$false}
    $stamp = [long]133000000000000001
    $rows = @($console,(Row 9))
    $accepted = @{state='ready';session=9;token=$nonce;logonFileTime=$stamp;idleSeconds=60}
    Write-RdpJson $path $accepted -Replace
    Require ((Get-RdpLiveHost $path).session -eq 9) 'Matching viewer was lost.'
    $info = & $actualDesktopInfo $config $caller
    Require ($info.lifecycle -ceq 'managed' -and $null -eq $info.cleanup) 'Live viewer reported old cleanup.'
    $stamp++
    Require (!(Get-RdpLiveHost $path)) 'A recycled session inherited the live event.'
    $stamp--
    $accepted.state = 'releasePending'
    $accepted.releaseRequestedUtc = [datetime]::UtcNow.AddSeconds(-130).ToString('o')
    Write-RdpJson $path $accepted -Replace
    $pending = [IO.File]::ReadAllText($path)
    $info = & $actualDesktopInfo $config $caller
    Require (!$info.managed -and !$info.canCreate -and $info.release.state -ceq 'pending' -and $info.release.rechecked) 'Active release reused.'
    Require ($info.lifecycle -ceq 'releasing' -and $null -eq $info.cleanup) 'Pending release misreported.'
    $blocked=Get-RdpDesktopBlocker $config $caller $info
    Require ($blocked.session -eq 9 -and $blocked.ownership -ceq 'managed' -and $blocked.state -ceq 'loggingOff' -and
        $blocked.nextAction -ceq 'waitForRelease') 'Suggested manual intervention during logoff.'
    Reject { Submit 9 } '*logging off*'
    $rows[1].State = 4
    $rows[1].Protocol = 0
    $result = Stop-RdpManagedDesktop $config $caller $stubTask
    Require (!$result.released -and $result.reason -ceq 'releasePending' -and !$stop.WaitOne(0)) 'Disconnected counted as gone or signalled twice.'
    $child.id = -1
    $info = & $actualDesktopInfo $config $caller
    Require (!$info.canCreate -and $info.release.state -ceq 'pending') 'Missing child pointer alone confirmed logoff.'
    $child.id = 9
    $rows = @($console)
    Require ((& $actualDesktopInfo $config $caller).release.state -ceq 'pending') 'Missing WTS row alone confirmed logoff.'
    $rows = @($console,(Row 9),(Row 7))
    $unknown = $true
    Require ((& $actualDesktopInfo $config $caller).release.state -ceq 'unknown') 'Logon query failure inferred success.'
    Reject { Submit 9 } '*logging off*'
    Require ((Submit 7).Id -eq 7) 'Unrelated manual desktop blocked.'
    $unknown = $false
    $stamp++
    $result = Stop-RdpManagedDesktop $config $caller $stubTask
    Require (!$result.released -and $result.reason -ceq 'sessionChanged' -and $result.release.state -ceq 'replaced' -and !$stop.WaitOne(0)) 'Recycled session inherited old request.'
    Require ((Submit 9).Id -eq 9) 'Replaced login blocked for manual selection.'
    $rows = @($console)
    $child.id = -1
    $info = & $actualDesktopInfo $config $caller
    Require ($info.canCreate -and !$info.managed -and $info.release.state -ceq 'released' -and $info.release.rechecked) 'Late logoff not recognized.'
    Require ($pending -ceq [IO.File]::ReadAllText($path)) 'A status read wrote to the shared receipt.'
    Require (!$stop.WaitOne(0)) 'Release was repeated.'
    'PASS pending logoff is read-only, never repeated and verified against the exact login without blocking other desktops'
    Write-RdpJson $path @{state='error';session=9;releaseFailed=$true} -Replace
    Require ((& $actualDesktopInfo $config $caller).release.state -ceq 'error') 'Rejected request classified as pending.'
    Write-RdpJson $path @{state='error';session=9} -Replace
    Require (!(& $actualDesktopInfo $config $caller).release) 'Unrelated viewer error classified as logoff.'
    Write-RdpJson $path @{state='released';session=9} -Replace
    $info = & $actualDesktopInfo $config $caller
    Require ($info.release.state -ceq 'released' -and !$info.release.rechecked) 'Legacy successful release misread.'
    Require ($info.lifecycle -ceq 'unknown' -and $null -eq $info.cleanup.verified) 'Legacy release supplied no viewer identity.'
    'PASS rejected requests, unrelated errors and legacy releases remain distinct'

    # No actual process inspection or session changes. The released number is
    # allowed to grow or be reused without treating a new login as a leftover.
    function Get-Process {
        if ($script:failProcesses) { throw 'process query failed' }
        $script:processes
    }
    $accepted.state = 'released'
    $accepted.viewerPid = 72
    Write-RdpJson $path $accepted -Replace
    $released = [IO.File]::ReadAllText($path)
    $original = [pscustomobject]@{Id=1;SessionId=1;ProcessName='explorer'}
    $processes = @($original)
    $info = & $actualDesktopInfo $config $caller
    Require ($info.lifecycle -ceq 'released' -and $info.cleanup.verified -and $info.cleanup.session -eq 9 -and
        $info.cleanup.sessionMissing -and $info.cleanup.viewerGone -and $info.cleanup.remainingProcesses -eq 0 -and
        $info.canCreate) 'Clean historical desktop misreported.'
    $processes += [pscustomobject]@{Id=73;SessionId=9;ProcessName='TestApp'}
    $info = & $actualDesktopInfo $config $caller
    Require ($info.cleanup.verified -eq $false -and $info.cleanup.remainingProcesses -eq 1 -and
        $info.release.state -ceq 'released' -and $info.canCreate) 'Residual diagnostics changed dispatch or missed a process.'
    $viewer = [pscustomobject]@{Id=72;SessionId=1;ProcessName='RdpDesktop';StartTime=[datetime]::UtcNow.AddHours(-1)}
    $processes = @($original,$viewer)
    $info = & $actualDesktopInfo $config $caller
    Require ($info.lifecycle -ceq 'releasing' -and !$info.cleanup.viewerGone -and $info.cleanup.verified -eq $false) 'Original viewer is still running.'
    $viewer.StartTime = [datetime]::UtcNow
    Require ((& $actualDesktopInfo $config $caller).cleanup.verified) 'Recycled viewer PID counted as a leftover.'
    $failProcesses = $true
    $info = & $actualDesktopInfo $config $caller
    Require ($info.lifecycle -ceq 'unknown' -and $null -eq $info.cleanup.verified -and $null -eq $info.cleanup.remainingProcesses) 'Failed process snapshot reported zero.'
    $failProcesses = $false
    $child.id = 9
    $rows = @($console,(Row 9))
    $processes += [pscustomobject]@{Id=74;SessionId=9;ProcessName='AnotherUserApp'}
    $info = & $actualDesktopInfo $config $caller
    Require ($info.lifecycle -ceq 'external' -and !$info.managed -and $null -eq $info.cleanup.verified -and
        $null -eq $info.cleanup.remainingProcesses) 'A new login inherited the old session number.'
    $unknown = $true
    Require ($null -eq (& $actualDesktopInfo $config $caller).cleanup.verified) 'Unverified login reported clean.'
    $unknown = $false
    $child.id = 19
    $rows = @($console,(Row 19))
    $processes = @($original)
    $info = & $actualDesktopInfo $config $caller
    Require ($info.lifecycle -ceq 'external' -and $info.cleanup.verified -and !$info.managed) 'External desktop obscured the previous release.'
    Require ($released -ceq [IO.File]::ReadAllText($path) -and !$stop.WaitOne(0)) 'Diagnostics changed the receipt or signalled a stop.'
    [IO.File]::Delete($path)
    $child.id = -1
    $rows = @($console)
    $info = & $actualDesktopInfo $config $caller
    Require ($info.lifecycle -ceq 'idle' -and $null -eq $info.cleanup) 'No history should not count as a verified logoff.'
    'PASS desktop lifecycle reports historical cleanup without acting on stale, missing or recycled identities'
} finally {
    if ($stop) { $stop.Dispose() }
    if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
}
