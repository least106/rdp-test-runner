# No live task lookup, desktop, or installed files. Exercise the installer in a temporary root.
#requires -Version 5.1
$ErrorActionPreference = 'Stop'
$source = Split-Path -Parent $PSScriptRoot
. "$source\Common.ps1"
$parent = (Get-Item -LiteralPath ([IO.Path]::GetTempPath())).FullName.TrimEnd('\')
$leaf = 'rdp-upgrade-' + [guid]::NewGuid().ToString('N')
$lab = Join-Path $parent $leaf
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$fixture = [pscustomobject]@{State=3;Enabled=$true;Type=0;WorkingDirectory=$lab;Definition=$null
    Count=1;Path=(Get-RdpPowerShell);Arguments=(Get-RdpActionArguments $lab);Updates=0}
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
    try { $null = & "$source\Update-Runner.ps1" -InstallRoot $lab }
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
    $token = [guid]::NewGuid().ToString('N')
    $signal = [Threading.EventWaitHandle]::new($false,'ManualReset',"Local\RdpTestRunner.Stop.$token")
    try {
        $origin = [Diagnostics.Process]::GetCurrentProcess().SessionId
        Write-RdpJson "$lab\state\desktops\host-$origin.json" @{token=$token;state='ready'}
        Reject-Update '*managed desktop*'
    } finally { $signal.Dispose() }
    'PASS upgrade blocks busy tasks, custom files and live viewers'
    $null = & "$source\Update-Runner.ps1" -InstallRoot $lab
    foreach ($exe in 'RdpDesktop.exe','RdpCleanup.exe') {
        if ([Reflection.AssemblyName]::GetAssemblyName("$lab\$exe").Version -ne [version]'0.2.13.0') { throw 'Incorrect version.' }
    }
    $binary = (Get-FileHash -LiteralPath "$lab\RdpDesktop.exe").Hash
    $null = & "$source\Update-Runner.ps1" -InstallRoot $lab
    if ($configHash -ne (Get-FileHash -LiteralPath "$lab\runner.json").Hash -or
        $binary -ne (Get-FileHash -LiteralPath "$lab\RdpDesktop.exe").Hash) { throw 'Configuration or installed binary changed.' }
    'PASS the local host builds once and upgrade preserves the configuration'
    if ($fixture.Updates -ne 0) { throw 'Default upgrade changed registration.' }
    $null = & "$source\Update-Runner.ps1" -InstallRoot $lab -WorkerHost Windowless
    $null = & "$source\Update-Runner.ps1" -InstallRoot $lab -WorkerHost Windowless
    if ($fixture.Updates -ne 1 -or $fixture.Path -ine "$lab\RdpDesktop.exe" -or
        $fixture.Arguments -cne '--worker "$(Arg0)"') { throw 'Worker action migration failed.' }
    $fixture.Arguments += ' unexpected'
    $denied=$false
    try { $null = & "$source\Update-Runner.ps1" -InstallRoot $lab -WorkerHost Legacy }
    catch { $denied=$_.Exception.Message -like '*least-privilege worker*' }
    if (!$denied -or $fixture.Updates -ne 1) { throw 'Unexpected worker action admitted.' }
    $fixture.Arguments = '--worker "$(Arg0)"'
    $null = & "$source\Update-Runner.ps1" -InstallRoot $lab -WorkerHost Legacy
    if ($fixture.Updates -ne 2 -or $fixture.Path -ine (Get-RdpPowerShell) -or
        $fixture.Arguments -cne (Get-RdpActionArguments $lab)) { throw 'Rollback failed.' }
    'PASS opt-in action migration and rollback preserve task identity, reject edited actions and keep permissions'
} finally {
    $resolved = (Get-Item -LiteralPath $lab).FullName
    if ([IO.Path]::GetDirectoryName($resolved) -ieq $parent -and [IO.Path]::GetFileName($resolved) -ceq $leaf) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
