#requires -Version 7.6
# Synthetic WTS rows and a private queue. The only children are silent, inert test fixtures.
$ErrorActionPreference='Stop'
$root=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$root\Common.ps1"
. "$root\AutoDesktop.ps1"
function Require($Condition,$Text) { if (!$Condition) { throw $Text } }
function New-Id { [guid]::NewGuid().ToString('N') }
$leaf='rdp-local-'+(New-Id)
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$lab=Join-Path $parent $leaf
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$inbox="$lab\state\inbox\$sid"
$command="$lab\Invoke-ConsoleTest.ps1"
function Refuse($Options,$pattern) {
    $errorText=$null
    try { $null=& $command @Options } catch { $errorText=$_.Exception.Message }
    Require ($errorText -like "*$pattern*" -and !(Test-Path "$lab\state\console\$($Options.RequestId)")) "Unexpected console admission for $pattern. $errorText"
}
function New-Options([string]$Name='ok') {
    @{Project='local-test';Suite=$Name;Snapshot=$registered.snapshot;RequestId=(New-Id);ConfirmConsole=$true}
}
function New-Ticket($Options) {
    $id=New-Id
    $stamp=[DateTimeOffset]::UtcNow.ToString('o')
    $options.QueuedJobId=$id
    @{id=$id;kind='run';sequence=80;queuedAt=$stamp;project='local-test';suite='ok';submitterSid=$sid;originSessionId=41
      background=$true;owner=@{pid=$PID;start=[Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().Ticks}
      request=@{version=1;id=$id;mode='run';requestedAt=$null;sequence=80;queuedAt=$stamp;project='local-test';suite='ok'
        snapshot=$registered.snapshot;originSessionId=41;targetSessionId=42;targetUserSid=$sid;allowCurrent=$false
        requireAutoApproval=$false;managed=$true;ownerToken=('f'*32);interactive=$false;overrides=@{};intent='bound'}}
}
[void][IO.Directory]::CreateDirectory($lab)
try {
    foreach($name in 'Common.ps1','Session.ps1','Session.cs','Queue.cs','Queue.ps1','Dispatch.cs','ReviewFingerprints.cs','JobProcess.cs',
                     'Register-Project.ps1','Set-AutoApproval.ps1','ExitChoices.ps1') {
        [IO.File]::Copy("$root\$name","$lab\$name")
    }
    [IO.File]::WriteAllText($command,[IO.File]::ReadAllText("$root\Invoke-ConsoleTest.ps1").Replace('Local\RdpTestRunner.Console.',"Local\$leaf."))
    [IO.File]::WriteAllText("$lab\AutoDesktop.ps1",@'
function Get-RdpExecutionIdentity {
    [pscustomobject]@{Session=41;UserSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        Account='fixture\caller';Elevated=($fault -eq 'admin')}
}
function Get-IsolatedConsoleSessionId { if ($fault -eq 'other') { 42 } else { 41 } }
function Get-RdpLogonTime { if ($fault -eq 'changed' -and $reserved) { 234 } else { 123 } }
function Get-RdpInputDesktop { if ($fault -eq 'locked') { 'Winlogon' } else { 'Default' } }
function Get-IsolatedTestSessions {
    [pscustomobject]@{Id=41;Protocol=$(if ($fault -eq 'remote') {2} else {0});Error=''
        State=$(if ($fault -eq 'offline') {4} else {0});Account='fixture\caller'
        UserSid=$(if ($fault -eq 'third') {'S-1-5-18'} else {$identity.UserSid})}
}
function Enter-RdpLifecycle { $script:entered=$true; 1 }
function Exit-RdpLifecycle { $script:entered=$false }
'@)
    foreach ($dir in $inbox,"$lab\registry","$lab\snapshots","$lab\fixture") { [void][IO.Directory]::CreateDirectory($dir) }
    Write-RdpJson "$lab\runner.json" @{version=1;stateRoot="$lab\state";registryRoot="$lab\registry";snapshotRoot="$lab\snapshots"
        targetSid=$sid;submitterSids=@($sid)}
    $code=@'
using System;
using System.IO;
class Inert {
    public static int Main(string[] args) {
        if (Environment.GetEnvironmentVariable("RDP_TEST_CONSOLE") != "1" ||
            !String.IsNullOrEmpty(Environment.GetEnvironmentVariable("RDP_TEST_SESSION_ID"))) return 31;
        if (args[0]=="slow") System.Threading.Thread.Sleep(10000);
        if (args[0]=="fail") return 14;
        File.WriteAllText(args[1],Environment.GetEnvironmentVariable("RDP_TEST_JOB_ID"));
        return 0;
    }
}
'@
    New-RdpFrameworkImage "$lab\fixture\Test.exe" @($code) -Target exe
    [IO.File]::WriteAllText("$lab\fixture\Test.ps1",@'
if ($env:RDP_TEST_SESSION_ID -or $env:RDP_TEST_CONSOLE -ne '1' -or
    [Environment]::GetCommandLineArgs() -contains '-ExecutionPolicy') { exit 15 }
[IO.File]::WriteAllText("$env:RDP_TEST_OUTPUT\scope.txt",$env:RDP_TEST_JOB_ID)
'@)
    $ok=@{executable='Test.exe';allowConsole=$true;arguments=@('ok','{output}\scope.txt')
        workingDirectory='.';timeoutSeconds=8;artifacts=@('scope.txt')}
    $suites=@{ok=$ok}
    foreach ($name in 'legacy','probe','interactive','admin','load','slow','fail','script','missing') { $suites[$name]=$ok.Clone() }
    $suites.legacy.Remove('allowConsole'); $suites.legacy.allowCurrent=$true
    $suites.probe.desktopProbe=$true
    $suites.interactive.requiresInteraction=$true
    $suites.admin.requiresAdministrator=$true
    $suites.load.requiresInteraction=$true; $suites.load.highLoadApps=@('App.exe')
    $suites.slow.timeoutSeconds=1; $suites.slow.arguments=@('slow','{output}\scope.txt')
    $suites.fail.arguments=@('fail')
    $suites.missing.artifacts=@('absent.txt')
    $suites.script.executable='Test.ps1';$suites.script.arguments=@()
    $manifest="$lab\fixture\desktop-tests.json"
    Write-RdpJson $manifest @{version=1;project='local-test';suites=$suites}
    $registered=& "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid|ConvertFrom-Json
    $p=New-Options; $p.Remove('ConfirmConsole'); Refuse $p 'ConfirmConsole'
    foreach ($fault in 'other','admin','remote','third','locked','offline') { Refuse (New-Options) 'active local console' }
    $fault=''
    foreach ($name in 'legacy','probe','interactive','admin','load') { Refuse (New-Options $name) 'not eligible' }
    $p=New-Options;$p.Snapshot='0'*64;Refuse $p 'not eligible'
    'PASS console opt-in and current local limited identity are mandatory'
    $p=New-Options
    $ticket=New-Ticket $p
    $file="$inbox\$($p.QueuedJobId).turn.json"
    Write-RdpJson $file $ticket
    Write-RdpJson "$inbox\queue.pause.json" @{}
    Refuse $p 'paused'; [IO.File]::Delete("$inbox\queue.pause.json")
    Write-RdpJson "$inbox\$($p.QueuedJobId).json" @{}
    Refuse $p 'not transferable'; [IO.File]::Delete("$inbox\$($p.QueuedJobId).json")
    foreach ($change in 'mode','originSessionId','suite','managed','interactive','highLoadApps','overrides','requireAutoApproval') {
        $bad=New-Ticket $p
        $bad.request[$change]=@{mode='probe';originSessionId=12;suite='other';managed=$false;interactive=$true
            highLoadApps=@('App.exe');overrides=@{x=1};requireAutoApproval=$true}[$change]
        Write-RdpJson "$inbox\$($bad.id).turn.json" $bad
        Refuse $p 'unchanged single'
        Require (Test-Path "$inbox\$($bad.id).turn.json") 'Ineligible work lost its queue position.'
    }
    $abandoned=New-Ticket $p
    $abandoned.owner.start--
    Write-RdpJson "$inbox\$($abandoned.id).turn.json" $abandoned
    Refuse $p 'unchanged single'
    $fault='changed'
    $probe=New-Options
    $stale=& $command @probe|ConvertFrom-Json
    Require ($stale.state -ceq 'environmentFailed' -and !$stale.started -and !$stale.moved) 'A login change did not block launch.'
    $fault=''
    'PASS original owner lifetime and active console logon rechecked before launch'
    $p.QueuedJobId=$ticket.id
    $receipt=& $command @p|ConvertFrom-Json
    $old=Read-RdpJson "$inbox\$($ticket.id).queue-end.json"
    $dir="$lab\state\console\$($p.RequestId)"
    Require ($receipt.moved -and $receipt.state -ceq 'passed' -and $receipt.session -eq 41 -and
        $old.id -ceq $ticket.id -and $old.exitCode -eq 125 -and !$old.dispatched -and !(Test-Path $file) -and
        (Read-RdpJson "$dir\result.json").id -ceq $p.RequestId -and [IO.File]::ReadAllText("$dir\output\scope.txt") -ceq $p.RequestId) 'Transfer failed.'
    $p.Remove('QueuedJobId')
    try {$null=& $command @p; throw 'Replayed'} catch { if($_.Exception.Message -notlike '*fresh console*'){throw} }
    $again=New-Options
    $again.QueuedJobId=$ticket.id
    Refuse $again 'not transferable'
    'PASS transferred once, old queued receipt retained and ineligible transfers left untouched'
    foreach ($name in 'fail','missing','slow') {
        $p=New-Options $name
        $receipt=& $command @p|ConvertFrom-Json
        Require ($receipt.exitCode -eq @{fail=14;missing=1;slow=124}[$name]) "Unexpected $name outcome."
    }
    'PASS nonzero exit, missing artifact and timeout'
    $p=New-Options script
    Refuse $p 'exact script review'
    $scope=@{Project=$p.Project;Suite='script';Snapshot=$p.Snapshot}
    $review=& "$lab\Set-AutoApproval.ps1" -Action ReviewScript @scope|ConvertFrom-Json
    $null=& "$lab\Set-AutoApproval.ps1" -Action Grant @scope -ScriptReview $review.reviewHash
    $receipt=& $command @p|ConvertFrom-Json
    Require ($receipt.state -ceq 'passed' -and !$receipt.autoApproved -and !$receipt.managed -and !$receipt.moved) 'Reviewed script failed.'
    $null=& "$lab\Set-AutoApproval.ps1" -Action Pause @scope
    Refuse (New-Options script) 'exact script review'
    'PASS reviewed script also needs explicit console choice, exact grant and normal PowerShell policy'
} finally {
    if ((Resolve-Path -LiteralPath $lab).Path -ieq [IO.Path]::Combine($parent,$leaf) -and $leaf -cmatch '^rdp-local-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $lab -Recurse -Force
    }
}
