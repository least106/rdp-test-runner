#requires -Version 5.1
# No WTS, task registration, or interaction. The C# tests use a deterministic clock.
$ErrorActionPreference='Stop'
$runner=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$runner\Session.ps1"
. "$runner\AutoDesktop.ps1"
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf='rdp-core-'+[guid]::NewGuid().ToString('N')
$lab=Join-Path $parent $leaf
[void][IO.Directory]::CreateDirectory($lab)
try {
    $sources=@(Get-RdpCoreSources)+@([IO.File]::ReadAllText("$PSScriptRoot\CoreTests.cs"))
    New-RdpFrameworkImage -Destination "$lab\Tests.exe" -Sources $sources -Target exe
    Push-Location -LiteralPath $lab
    try {
        & "$lab\Tests.exe"
        if ($LASTEXITCODE) { throw "Core regression failed with $LASTEXITCODE" }
    } finally { Pop-Location }
} finally {
    $resolved=(Get-Item -LiteralPath $lab).FullName
    if ([IO.Path]::GetDirectoryName($resolved) -ieq $parent -and [IO.Path]::GetFileName($resolved) -ceq $leaf) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
