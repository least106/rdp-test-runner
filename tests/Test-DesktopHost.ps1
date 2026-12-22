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
$result = Start-RdpPrivateViewer -Check
if ($result.state -ne 'checked' -or [RdpTest.ChildSession]::Id() -ne $before) { throw 'Viewer self-check failed.' }
"PASS private viewer, no connection, previous child=$before"
