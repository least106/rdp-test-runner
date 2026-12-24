#requires -Version 5.1
# Synthetic WTS, launcher and task objects. No credentials, connections or scheduled tasks.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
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
    $answer = Stop-RdpManagedDesktop $config $caller $stubTask
    Require (!$answer.released -and $answer.reason -eq 'unmanaged') 'Stale receipt authorized release.'
    $stop = [Threading.EventWaitHandle]::new($false,'ManualReset',"Local\RdpTestRunner.Stop.$nonce")
    $managed = $false
    Reject { Stop-RdpManagedDesktop $config $caller $stubTask } '*ownership changed*'
    $managed = $true
    Reject { Stop-RdpManagedDesktop $config $caller $stubTask } '*busy*'
    Require (!$stop.WaitOne(0)) 'Signalled a busy or replaced desktop.'
    'PASS stale, replaced and busy desktops cannot be released'
} finally {
    if ($stop) { $stop.Dispose() }
    if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
}
