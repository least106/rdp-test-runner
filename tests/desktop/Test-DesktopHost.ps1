# Manual integration test. Opens the local RDP control on a non-input desktop without connecting.
$ErrorActionPreference = 'Stop'
$runner = & "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$runner\Common.ps1"
. "$runner\Session.ps1"
. "$runner\AutoDesktop.ps1"
Initialize-RdpHost
$before = [RdpTest.ChildSession]::Id()
$rejected = $false
try { [RdpTest.PrivateViewer]::Check([guid]::NewGuid().ToString('N')) } catch { $rejected = $true }
if (!$rejected) { throw 'Caller desktop was accepted.' }
$temp = Join-Path ([IO.Path]::GetTempPath()) ('rdp-host-' + [guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($temp)
$file = Join-Path $temp 'RdpDesktop.exe'
try {
    New-RdpDesktopBinary $file
    $worker = Join-Path $temp 'Worker.ps1'
    $nonce = [guid]::NewGuid().ToString('N')
    [IO.File]::WriteAllText($worker,@'
param([string]$JobId)
$ErrorActionPreference='Stop'
Add-Type -Name TestWindow -Namespace Fixture -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll")]public static extern System.IntPtr GetConsoleWindow();'
if ([Fixture.TestWindow]::GetConsoleWindow() -ne [IntPtr]::Zero) { exit 16 }
if ($args.Count -or $JobId -cne 'JOB_NONCE') { exit 17 }
$core=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PowerShell\7\pwsh.exe'
if ([IO.File]::Exists($core) -and (Get-Item $core).VersionInfo.FileMinorPart -ge 6) {
    if ($PSEdition -ne 'Core' -or $PSHOME -ine (Split-Path $core)) { exit 18 }
} elseif ($PSEdition -ne 'Desktop') { exit 19 }
exit 23
'@.Replace('JOB_NONCE',$nonce))
    foreach ($value in $nonce,('0'*32),"$nonce extra",'invalid') {
        $test = Start-Process -FilePath $file -WindowStyle Hidden -Wait -PassThru -ArgumentList @('--worker',$value)
        try {
            $expected = if ($value -ceq $nonce) { 23 } else { 1 }
            if ($test.ExitCode -ne $expected) { throw "Windowless host failed with exit $($test.ExitCode)." }
        } finally { $test.Dispose() }
    }
    'PASS worker has no console, returns exact exit code and rejects extra arguments and invalid IDs'
    Write-RdpJson "$temp\desktop-idle.json" @{idleSeconds=15}
    $result = Start-RdpPrivateViewer -Check -CheckRoot $temp
    if (!$result.shellRequested -or $result.shell -cne 'pending' -or $result.shellEvidence) {
        throw 'The child shell request must be retained without claiming an active shell.'
    }
    if ($null -ne $result.persistentCache -and $result.persistentCache -ne $false) { throw 'Persistent cache still enabled.' }
    "PASS child shell requested, persistent cache $($result.persistentCacheBefore) -> $($result.persistentCache), shared buffer requested $($result.frameBufferRequested)"
    Write-RdpJson "$temp\desktop-idle.json" @{idleSeconds=30} -Replace
    if ($result.idleSeconds -ne 15 -or [RdpTest.DesktopIdle]::Read($temp) -ne 30) { throw 'Viewer idle setting mismatch.' }
    'PASS compiled viewer reads its own configured idle period at startup'
} finally {
    [IO.File]::Delete("$temp\desktop-idle.json")
    if ([IO.File]::Exists("$temp\Worker.ps1")) { [IO.File]::Delete("$temp\Worker.ps1") }
    if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
    [IO.Directory]::Delete($temp)
}
if ($result.state -ne 'checked' -or [RdpTest.ChildSession]::Id() -ne $before) { throw 'Viewer self-check failed.' }
"PASS private viewer, no connection, previous child=$before"
