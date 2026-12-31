#requires -Version 5.1
[CmdletBinding(DefaultParameterSetName='Install')]
param(
    [Parameter(ParameterSetName='Install')][string]$SkillsDirectory,
    [Parameter(Mandatory,ParameterSetName='Package')][string]$PackagePath
)
$ErrorActionPreference = 'Stop'
$name = 'rdp-test-runner'
# This allowlist is shared by the user installation and the portable zip.
# Never archive an installed worker, credentials, job data or project snapshots.
$files = [ordered]@{ 'LICENSE' = (Get-Item -LiteralPath "$PSScriptRoot\LICENSE").FullName }
foreach ($path in 'SKILL.md','agents\openai.yaml','references\setup.md','scripts\Invoke-RdpTest.ps1',
    'scripts\Start-RdpMcp.ps1','scripts\Build-Mcp.ps1','scripts\McpServer.cs','scripts\McpTools.cs','scripts\McpAdmission.cs') {
    $files[$path] = (Get-Item -LiteralPath "$PSScriptRoot\skills\$name\$path").FullName
}
. "$PSScriptRoot\tools\RunnerLayout.ps1"
$runnerFiles=Get-RunnerSourceMap
foreach ($path in $runnerFiles.Keys) {
    $files["scripts\runner\$path"]=$runnerFiles[$path]
}

if ($PackagePath) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($PackagePath)
    if ([IO.Path]::GetExtension($zip) -ine '.zip') { throw 'Specify a new .zip file.' }
    $archive = [IO.Compression.ZipFile]::Open($zip, 'Create')
    try {
        foreach ($file in $files.GetEnumerator()) {
            $entry = "$name/$($file.Key.Replace('\','/'))"
            $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($archive,$file.Value,$entry)
        }
    } finally { $archive.Dispose() }
    Get-FileHash -LiteralPath $zip -Algorithm SHA256
    return
}

if (!$SkillsDirectory) {
    $codex = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
    $SkillsDirectory = Join-Path $codex 'skills'
}
$parent = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SkillsDirectory)
$target = Join-Path $parent $name
if (Test-Path -LiteralPath $target) { throw "Skill directory already exists. Check it before updating: $target" }
$null = New-Item -ItemType Directory -Path $target -ErrorAction Stop
foreach ($file in $files.GetEnumerator()) {
    $destination = Join-Path $target $file.Key
    $null = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($destination))
    [IO.File]::Copy($file.Value, $destination)
}
Write-Output $target
