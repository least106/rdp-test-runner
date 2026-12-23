# Manual integration test. Opens the local RDP control on a non-input desktop without connecting.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\..\Common.ps1"
. "$PSScriptRoot\..\Session.ps1"
. "$PSScriptRoot\..\AutoDesktop.ps1"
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
    $result = Start-RdpPrivateViewer -Check -CheckRoot $temp
} finally {
    if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) }
    [IO.Directory]::Delete($temp)
}
if ($result.state -ne 'checked' -or [RdpTest.ChildSession]::Id() -ne $before) { throw 'Viewer self-check failed.' }
"PASS private viewer, no connection, previous child=$before"
