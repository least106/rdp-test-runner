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
$config = [pscustomobject]@{targetSid=$sid;submitterSids=@($sid)}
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

$attempts = 0
$allowed = $true
function Get-RdpDesktopInfo {
    [pscustomobject]@{canCreate=$allowed;enabled=$allowed;childSessionId=-1;managed=$script:managed}
}
function Start-RdpPrivateViewer {
    $script:attempts++
    $script:rows = @($console,(Row 9 2 $afterLogin))
    [pscustomobject]@{session=9}
}
function Submit([int]$Id=-1,[bool]$Existing=$false) {
    $filter = @{SessionId=$Id;OriginSessionId=1;ConsoleSessionId=1}
    Get-RdpSubmissionTarget $config $caller $filter $Existing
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
