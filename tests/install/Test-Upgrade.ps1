# No live task lookup, desktop, or installed files. Exercise the installer in a temporary root.
#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$source = & "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$source\Common.ps1"
. "$source\Session.ps1"
$parent = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName.TrimEnd('\')
$leaf = 'rdp-upgrade-' + [guid]::NewGuid().ToString('N')
$lab = Join-Path $parent $leaf
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$fixture = [pscustomobject]@{State=3;Enabled=$true;Type=0;WorkingDirectory=$lab;Definition=$null
    Count=1;Path=(Get-RdpLegacyPowerShell);Arguments=(Get-RdpActionArguments $lab);Updates=0}
$fixture.Definition = [pscustomobject]@{Actions=$fixture;Settings=@{AllowDemandStart=$true;MultipleInstances=0}
    Principal=@{RunLevel=0;LogonType=3};Triggers=@()
    XmlText="<Task><Principals><Principal><UserId>$sid</UserId></Principal></Principals></Task>"}
$fixture | Add-Member ScriptMethod GetSecurityDescriptor { 'oldDacl' }
$fixture | Add-Member ScriptMethod RegisterTaskDefinition {
    if ($args[0] -cne 'test-only' -or $args[2] -ne 52 -or $args[3] -ne $sid -or $args[4] -or $args[5] -ne 3 -or
        $args[6] -cne 'oldDacl' -or $args[1].Principal.RunLevel -ne 0) { throw 'Registration identity or permissions changed.' }
    $this.Updates++
}
$fixture | Add-Member ScriptMethod Connect {}
foreach ($method in 'GetFolder','GetTask','Item') { $fixture | Add-Member ScriptMethod $method { return $this } }
$fixture | Add-Member ScriptMethod GetInstances { [pscustomobject]@{Count=0} }
function New-Object([string]$ComObject) {
    if ($ComObject -ne 'Schedule.Service') { throw 'Unexpected COM request.' }
    return $fixture
}
function Reject-Update([string]$Pattern) {
    try { $null = & "$PSScriptRoot\..\..\Update-Runner.ps1" -InstallRoot $lab }
    catch { if ($_.Exception.Message -like $Pattern) { return }; throw }
    throw "Expected upgrade rejection: $Pattern"
}
$null = New-Item -ItemType Directory -Path $lab
try {
    $null = [IO.Directory]::CreateDirectory("$lab\state\desktops")
    Write-RdpJson "$lab\runner.json" @{version=1;stateRoot="$lab\state";taskName='test-only';targetSid=$sid}
    $configHash = (Get-FileHash -LiteralPath "$lab\runner.json").Hash
    foreach ($name in 'WorkerSupport.ps1','Session.ps1','rdp-test.ps1','Common.ps1','JobProcess.cs','Register-Project.ps1','Remove-RunnerTask.ps1') { [IO.File]::Copy("$source\$name","$lab\$name") }
    $fixture.State = 4
    Reject-Update '*wait for active jobs*'
    $fixture.State = 3
    [IO.File]::WriteAllText("$lab\DesktopHost.cs",'customized')
    Reject-Update '*modified file*'
    if ([IO.File]::Exists("$lab\HostMain.cs") -or [IO.File]::Exists("$lab\RdpDesktop.exe")) { throw 'Partial update.' }
    [IO.File]::Delete("$lab\DesktopHost.cs")
    $null=[IO.Directory]::CreateDirectory("$lab\probe")
    [IO.File]::WriteAllText("$lab\probe\Test-Desktop.ps1",'customized')
    Reject-Update '*modified file*'
    if ([IO.File]::ReadAllText("$lab\probe\Test-Desktop.ps1") -ne 'customized') { throw 'Local probe changed.' }
    [IO.File]::Delete("$lab\probe\Test-Desktop.ps1")
    $token = [guid]::NewGuid().ToString('N')
    $signal = [Threading.EventWaitHandle]::new($false,'ManualReset',"Local\RdpTestRunner.Stop.$token")
    try {
        $origin = [Diagnostics.Process]::GetCurrentProcess().SessionId
        Write-RdpJson "$lab\state\desktops\host-$origin.json" @{token=$token;state='ready'}
        Reject-Update '*managed desktop*'
    } finally { $signal.Dispose() }
    'PASS upgrade blocks busy tasks, custom files and live viewers'
    $null = & "$PSScriptRoot\..\..\Update-Runner.ps1" -InstallRoot $lab
    foreach ($exe in 'RdpDesktop.exe','RdpCleanup.exe','RdpCore.dll','StartupManager.exe','StartupFilter.exe') {
        if ([Reflection.AssemblyName]::GetAssemblyName("$lab\$exe").Version -ne (Get-RdpRunnerVersion)) { throw 'Incorrect version.' }
    }
    if ((Get-FileHash "$lab\probe\Test-Desktop.ps1").Hash -cne (Get-FileHash "$source\probe\Test-Desktop.ps1").Hash) {
        throw 'Probe was not upgraded.'
    }
    'PASS upgrade includes probe, refuses customized probe'
    # Simulate a previous release with all five assembly names in place.
    # No prior binary is run. The upgrade must recognize and replace the set.
    . "$source\AutoDesktop.ps1"
    $images='RdpDesktop.exe','RdpCleanup.exe','RdpCore.dll','StartupManager.exe','StartupFilter.exe'
    foreach ($previous in '0.3.19.0','0.3.20.0','0.3.21.0','0.3.22.0','0.4.0.0','0.4.1.0','0.4.2.0','0.4.3.0','0.4.4.0') {
        $fixtureCode='[assembly:System.Reflection.AssemblyVersion("'+$previous+'")] public class Previous { public static void Main() {} }'
        foreach ($image in $images) {
            [IO.File]::Delete("$lab\$image")
            $kind=if ($image.EndsWith('.dll')) { 'library' } else { 'winexe' }
            New-RdpFrameworkImage "$lab\$image" @($fixtureCode) $kind
        }
        $update=& "$PSScriptRoot\..\..\Update-Runner.ps1" -InstallRoot $lab | ConvertFrom-Json
        if ($update.state -cne 'updated' -or !$update.selfCheck) { throw "Migration failed: $previous" }
        foreach ($image in $images) {
            if ([Reflection.AssemblyName]::GetAssemblyName("$lab\$image").Version -ne (Get-RdpRunnerVersion)) { throw "Stale image $image" }
        }
        "PASS all five $previous assembly versions are accepted and replaced"
    }
    $core=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes("$lab\RdpCore.dll"))
    if (!$core.GetType('RdpTest.QueueTimeline') -or !$core.GetType('RdpTest.DurationHistory') -or !$core.GetType('RdpTest.PrivateViewer') -or !$core.GetType('RdpTest.DesktopIdle') -or
        $core.GetType('RdpTest.Viewer') -or $core.GetType('RdpTest.ChildLogin')) { throw 'Unexpected dispatcher components.' }
    Write-RdpJson "$lab\desktop-idle.json" @{idleSeconds=30}
    $idleHash=(Get-FileHash "$lab\desktop-idle.json").Hash
    $binary = (Get-FileHash -LiteralPath "$lab\RdpDesktop.exe").Hash
    $null = & "$PSScriptRoot\..\..\Update-Runner.ps1" -InstallRoot $lab
    if ($configHash -ne (Get-FileHash -LiteralPath "$lab\runner.json").Hash -or
        $binary -ne (Get-FileHash -LiteralPath "$lab\RdpDesktop.exe").Hash) { throw 'Configuration or installed binary changed.' }
    'PASS the local host builds once and upgrade preserves the configuration'
    # Lock the last binary. All already-replaced images and sources must be
    # restored, including an optional source absent from the original directory.
    $coreHash=(Get-FileHash "$lab\RdpCore.dll").Hash
    $reviewHash=(Get-FileHash "$lab\RdpCleanup.exe").Hash
    [IO.File]::Delete("$lab\ExitChoices.ps1")
    $locked=[IO.File]::Open("$lab\RdpDesktop.exe",'Open','Read','Read')
    try {
        $failed=$false
        try { $null=& "$PSScriptRoot\..\..\Update-Runner.ps1" -InstallRoot $lab }
        catch { $failed=$true }
        if (!$failed -or (Test-Path -LiteralPath "$lab\ExitChoices.ps1") -or
            (Get-FileHash "$lab\RdpCore.dll").Hash -cne $coreHash -or
            (Get-FileHash "$lab\RdpCleanup.exe").Hash -cne $reviewHash -or
            @(Get-ChildItem -LiteralPath $lab -Filter 'upgrade-*').Count) { throw 'Partial deployment after a locked image.' }
    } finally { $locked.Dispose() }
    $null=& "$PSScriptRoot\..\..\Update-Runner.ps1" -InstallRoot $lab
    if (![IO.File]::Exists("$lab\ExitChoices.ps1")) { throw 'Missing bridge after recovery.' }
    'PASS locked final image restores previous core and helper and allows a clean retry'
    if ($fixture.Updates -ne 0) { throw 'Default upgrade changed registration.' }
    $null = & "$PSScriptRoot\..\..\Update-Runner.ps1" -InstallRoot $lab -WorkerHost Windowless
    $null = & "$PSScriptRoot\..\..\Update-Runner.ps1" -InstallRoot $lab -WorkerHost Windowless
    if ($fixture.Updates -ne 1 -or $fixture.Path -ine "$lab\RdpDesktop.exe" -or
        $fixture.Arguments -cne '--worker "$(Arg0)"') { throw 'Worker action migration failed.' }
    $fixture.Arguments += ' unexpected'
    $denied=$false
    try { $null = & "$PSScriptRoot\..\..\Update-Runner.ps1" -InstallRoot $lab -WorkerHost Legacy }
    catch { $denied=$_.Exception.Message -like '*least-privilege worker*' }
    if (!$denied -or $fixture.Updates -ne 1) { throw 'Unexpected worker action admitted.' }
    $fixture.Arguments = '--worker "$(Arg0)"'
    $null = & "$PSScriptRoot\..\..\Update-Runner.ps1" -InstallRoot $lab -WorkerHost Legacy
    if ($fixture.Updates -ne 2 -or $fixture.Path -ine (Get-RdpLegacyPowerShell) -or
        $fixture.Arguments -cne (Get-RdpActionArguments $lab)) { throw 'Rollback failed.' }
    'PASS opt-in action migration and rollback preserve task identity, reject edited actions and keep permissions'
    # Exercise a fresh installation and its protected directories. The fake COM
    # object captures the task, so nothing is registered on the test machine.
    $fresh="$lab\fresh worker"
    $fixture | Add-Member ScriptMethod GetTasks { @() }
    $fixture | Add-Member ScriptMethod NewTask {
        $actions=[pscustomobject]@{Path='';WorkingDirectory='';Arguments=''}
        $actions | Add-Member ScriptMethod Create { return $this }
        [pscustomobject]@{Actions=$actions;RegistrationInfo=[pscustomobject]@{Description=''}
            Principal=[pscustomobject]@{UserId='';RunLevel=1;LogonType=0}
            Settings=[pscustomobject]@{AllowDemandStart=$false;MultipleInstances=1;ExecutionTimeLimit=''
                DisallowStartIfOnBatteries=$true;StopIfGoingOnBatteries=$true}}
    }
    $fixture | Add-Member -Force ScriptMethod RegisterTaskDefinition {
        $task=$args[1]
        if ($args[2] -ne 2 -or $args[3] -cne $sid -or $args[4] -or $args[5] -ne 3 -or
            $task.Principal.RunLevel -ne 0 -or $task.Principal.LogonType -ne 3 -or
            $task.Actions.Path -ine "$fresh\RdpDesktop.exe" -or $task.Actions.WorkingDirectory -ine $fresh -or
            $task.Actions.Arguments -cne '--worker "$(Arg0)"') { throw 'Wrong task definition.' }
        $this.Updates++
    }
    $freshConfig=& "$PSScriptRoot\..\..\Install-Runner.ps1" -InstallRoot $fresh -TaskName test-only -TargetUser $sid -Submitter $sid | ConvertFrom-Json
    if ($fixture.Updates -ne 3 -or $freshConfig.stateRoot -ine "$fresh\state" -or
        !(Get-Acl -LiteralPath "$fresh\state\inbox\$sid").AreAccessRulesProtected) { throw 'Fresh install or ACL failed.' }
    foreach ($name in Get-RdpRunnerFiles) {
        if ((Get-FileHash -LiteralPath "$fresh\$name").Hash -cne (Get-FileHash -LiteralPath "$source\$name").Hash) {
            throw "Missing or changed source $name"
        }
    }
    if ((Get-FileHash "$lab\desktop-idle.json").Hash -cne $idleHash -or
        [IO.File]::Exists("$fresh\desktop-idle.json")) {throw 'Upgrade changed the idle policy.'}
    'PASS precompiled session code excludes ActiveX and upgrades preserve idle policy'
    'PASS fresh install uses the full allowlist, protected inbox and limited windowless task'
} finally {
    $resolved = (Get-Item -LiteralPath $lab).FullName
    if ([IO.Path]::GetDirectoryName($resolved) -ieq $parent -and [IO.Path]::GetFileName($resolved) -ceq $leaf) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
