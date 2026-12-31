# Build only. The EXE has no UI or side effects, and is never executed here.
#requires -Version 5.1
param([Parameter(Mandatory)][string]$Destination)
$ErrorActionPreference = 'Stop'
$root = (New-Item -ItemType Directory -Path $Destination).FullName
$runner = & "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$runner\Common.ps1"
. "$runner\AutoDesktop.ps1"
$compiler = Join-Path (Get-RdpFrameworkDirectory) 'csc.exe'
[IO.File]::WriteAllText("$root\Sample.cs",'class Sample { static int Main() { return 97; } }')
[IO.File]::WriteAllText("$root\Sample.manifest",@'
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <assemblyIdentity name="RdpTest.PermissionFixture" type="win32" version="1.0.0.0" processorArchitecture="*"/>
  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
    <security><requestedPrivileges>
      <requestedExecutionLevel level="requireAdministrator" uiAccess="false"/>
    </requestedPrivileges></security>
  </trustInfo>
</assembly>
'@)
& $compiler /nologo /target:winexe "/win32manifest:$root\Sample.manifest" "/out:$root\RequiresAdmin.exe" "$root\Sample.cs"
if ($LASTEXITCODE) { throw 'Unable to build administrator test executable.' }
foreach ($file in 'JobProcess.cs','WorkerSupport.ps1','Session.ps1','Session.cs','Queue.cs','Dispatch.cs','ReviewFingerprints.cs') {
    [IO.File]::Copy("$runner\$file","$root\$file")
}
# Negative integration test. Use the exact limited CreateProcess path and
# error classifier from the runner. No shell verb, no elevation request.
[IO.File]::WriteAllText("$root\CheckDenial.ps1",@'
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Session.ps1"
. "$PSScriptRoot\WorkerSupport.ps1"
$identity = Get-RdpExecutionIdentity
$session = $identity.Session
if ($identity.Elevated -or $session -le 0 -or $session -eq (Get-IsolatedConsoleSessionId) -or
    $session -ne [int]$env:RDP_TEST_SESSION_ID -or $env:RDP_TEST_JOB_ID -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Expected a limited independent test worker.' }
$live = @(Get-IsolatedTestSessions | Where-Object { $_.Id -eq $session -and $_.Protocol -eq 2 -and
    $_.State -eq 0 -and !$_.Error -and $_.UserSid -eq $identity.UserSid })
if ($live.Count -ne 1 -or (Get-RdpInputDesktop) -ine 'Default') { throw 'Expected an active RDP desktop.' }
Add-Type -Path "$PSScriptRoot\JobProcess.cs"
$out = $env:RDP_TEST_OUTPUT
$child = $null
$record = [ordered]@{id=$env:RDP_TEST_JOB_ID;session=$session;elevated=$false;started=$false}
try {
    $child = [RdpTest.JobProcess]::Start("$PSScriptRoot\RequiresAdmin.exe",[string[]]@(),$PSScriptRoot,@{},
        "$out\child.stdout.txt","$out\child.stderr.txt")
    $record.started = $true
} catch {
    $errorInfo = $_.Exception.GetBaseException()
    if ($errorInfo.GetType().FullName -cne 'RdpTest.ProcessLaunchException') { throw }
    Set-RdpLaunchFailure $record $errorInfo.NativeErrorCode
} finally { if ($child) { $child.Dispose() } }
[IO.File]::WriteAllText("$out\native.json",($record | ConvertTo-Json))
if ($record.started -or $record.reason -cne 'elevationRequired' -or $record.nativeErrorCode -ne 740) {
    throw 'Expected Windows to refuse creation with ERROR_ELEVATION_REQUIRED.'
}
'@)
Write-RdpJson "$root\desktop-tests.json" @{version=1;project='permission-check-023';suites=@{
    admin=@{executable='RequiresAdmin.exe';workingDirectory='.';timeoutSeconds=15;requiresAdministrator=$false}
    native=@{executable='CheckDenial.ps1';workingDirectory='.';timeoutSeconds=30;artifacts=@('native.json')}
    manual=@{executable='CheckDenial.ps1';workingDirectory='.';timeoutSeconds=30;requiresInteraction=$true}
    declared=@{executable='CheckDenial.ps1';workingDirectory='.';timeoutSeconds=30;requiresAdministrator=$true}
}}
