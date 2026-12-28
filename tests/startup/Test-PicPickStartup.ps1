#requires -Version 5.1
# No real Run entries, tray windows or interactive applications.
$ErrorActionPreference='Stop'
$source=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$source\Set-PicPickStartup.ps1"
function Require($ok,$message) { if (!$ok) { throw $message } }
function Reject([scriptblock]$Test,$Pattern) {
    try { $null=& $Test } catch { if ($_.Exception.Message -like $Pattern) {return}; throw }
    throw "Expected rejection $Pattern"
}
$lab=Join-Path ([IO.Path]::GetTempPath()) ('rdp-pick-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory("$lab\demo app")
try {
    $app="$lab\demo app\PicPick.exe"
    $sid='fixture-user'
    $original='"'+$app+'" /startup'
    $key=[pscustomobject]@{value=$original;kind='String';writes=0}
    $key|Add-Member ScriptMethod GetValueNames { @('PicPick Start') }
    $key|Add-Member ScriptMethod GetValueKind { $this.kind }
    $key|Add-Member ScriptMethod GetValue { $this.value }
    $key|Add-Member ScriptMethod SetValue {
        if ($args[0] -cne 'PicPick Start' -or $args[2] -ne [Microsoft.Win32.RegistryValueKind]::String) {throw 'Wrong key'}
        $this.writes++
        $this.value=$args[1]
    }
    foreach ($v in 'C:\picpick.exe /startup','"C:\Apps\other.exe" /startup','"\\pc\folder\picpick.exe" /startup',
        '"C:\a\..\Apps\picpick.exe" /startup',($original+' /other'),($original+' & extra')) {
        Reject { Get-PicPickPath $v } '*PicPick*'
    }
    $key.kind='ExpandString'
    Reject { Invoke-PicPickChange $key $lab $sid Apply } '*REG_SZ*'
    $key.kind='String'
    Require ($key.writes -eq 0) 'Invalid entry modified.'
    'PASS accepts only the supported direct local REG_SZ startup'
    foreach($name in 'Session.cs','PicPickStartup.cs'){[IO.File]::Copy("$source\$name","$lab\$name")}
    $fake=@'
using System;
using System.IO;
[assembly:System.Reflection.AssemblyProduct("PicPick")]
static class Fixture {
    static int Main(string[] args) {
        if(args.Length!=1 || args[0]!="/startup") return 1;
        File.WriteAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"received"),"ok");
        return 0;
    }
}
'@
    New-RdpFrameworkImage $app @($fake)
    $r=Invoke-PicPickChange $key $lab $sid Apply
    Require ($r.status -ceq 'filtered' -and (Test-Path -LiteralPath $r.backup)) 'No backup or filter.'
    $hash=(Get-FileHash $r.backup).Hash
    $filtered=$key.value
    $null=Invoke-PicPickChange $key $lab $sid Apply
    Require ($key.writes -eq 1 -and (Get-FileHash $r.backup).Hash -eq $hash) 'Repeated Apply replaced the backup.'
    Reject { Invoke-PicPickChange $key $lab 'another' Restore } '*different user*'
    $key.value='other'
    Reject { Invoke-PicPickChange $key $lab $sid Restore } '*startup changed*'
    Reject { Invoke-PicPickChange $key $lab $sid Apply } '*startup changed*'
    Require ($key.value -ceq 'other') 'External entry overwritten.'
    $key.value=$filtered
    'PASS verified backup, idempotent Apply, other users and modified entries protected'

    $helper="$lab\picpick\PicPickStartup.exe"
    $proc=[Diagnostics.Process]::Start([Diagnostics.ProcessStartInfo]@{
        FileName=$helper;UseShellExecute=$false;CreateNoWindow=$true
    })
    try { Require ($proc.WaitForExit(8000) -and $proc.ExitCode -eq 0) 'Default routing failed.' }
    finally { $proc.Dispose() }
    for($i=0;$i -lt 80 -and ![IO.File]::Exists("$lab\demo app\received");$i++){Start-Sleep -Milliseconds 50}
    Require ([IO.File]::Exists("$lab\demo app\received")) 'Normal /startup invocation missing.'
    'PASS standalone fallback launches only the windowless synthetic fixture with /startup'

    [IO.File]::Delete($helper)
    $r=Invoke-PicPickChange $key $lab $sid Restore
    $null=Invoke-PicPickChange $key $lab $sid Restore
    Require ($key.value -ceq $original -and $key.writes -eq 2 -and $r.status -ceq 'original') 'Restore did not round-trip.'
    $data=Read-RdpJson $r.backup
    $data.command='"C:\Other\picpick.exe" /startup'
    Write-RdpJson $r.backup $data -Replace
    Reject { Invoke-PicPickChange $key $lab $sid Restore } '*Invalid PicPick backup*'
    'PASS recovery without helper, repeat Restore and corrupted backup rejection'

    # Exercise the real predicates with an in-memory WTS snapshot; no live viewer.
    $session=[IO.File]::ReadAllText("$source\Session.cs")
    $code=[IO.File]::ReadAllText("$source\PicPickStartup.cs").Replace('static int Main(','static int Unused(')
    $tests=@'
using RdpTest;
class Tests {
    static int Main() {
        var o=new StartupOwner {session=3,logonFileTime=41,state="ready",token=System.Guid.NewGuid().ToString("N"),viewerPid=2};
        var rows=new [] {new TestSessionInfo { Id=1, UserSid="u", State=0, Protocol=0 },
                         new TestSessionInfo { Id=3, UserSid="u", State=0, Protocol=2 }};
        if (!StartupIdentity.Matches(o,3,1,41,rows,"u")) return 1;
        if (StartupIdentity.Matches(null,3,1,41,rows,"u")) return 2;
        if (StartupIdentity.Matches(o,1,1,41,rows,"u")) return 3;
        if (StartupIdentity.Matches(o,3,1,42,rows,"u")) return 4;
        if (StartupIdentity.Matches(o,4,1,41,rows,"u")) return 5;
        if (StartupIdentity.Matches(o,3,1,41,rows,"b")) return 6;
        rows[1].State=4;
        if (StartupIdentity.Matches(o,3,1,41,rows,"u")) return 7;
        rows[1].State=0;
        o.state="released";
        if (StartupIdentity.Matches(o,3,1,41,rows,"u")) return 8;
        return 0;
    }
}
'@
    New-RdpFrameworkImage "$lab\checks.exe" @($session,$code,$tests) -Target exe
    & "$lab\checks.exe"
    Require ($LASTEXITCODE -eq 0) "Ownership rule failure $LASTEXITCODE"
    'PASS manual, console, reused ID, changed SID, disconnected and released sessions do not match'
} finally {
    if ([IO.Directory]::Exists($lab) -and [IO.Path]::GetFileName($lab) -match '^rdp-pick-[a-f0-9]{32}$' -and
        [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($lab)) -eq [IO.Path]::GetTempPath().TrimEnd('\')) {
        [IO.Directory]::Delete($lab,$true)
    }
}
