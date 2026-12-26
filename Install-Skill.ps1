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
foreach ($path in 'SKILL.md','agents\openai.yaml','references\setup.md','scripts\Invoke-RdpTest.ps1') {
    $files[$path] = (Get-Item -LiteralPath "$PSScriptRoot\skills\$name\$path").FullName
}
foreach ($path in 'Install-Runner.ps1','Update-Runner.ps1','Common.ps1','Session.ps1','AutoDesktop.ps1','DesktopHost.cs','HostMain.cs','Set-ConsoleStartup.ps1','Set-AutoApproval.ps1','Restore-ConsoleStartup.cmd','Worker.ps1','WorkerSupport.ps1','JobProcess.cs','ProcessActivity.cs','Launch.cs','ExitReview.cs',
                  'Queue.ps1','rdp-test.ps1','Register-Project.ps1','Remove-RunnerTask.ps1','probe\Test-Desktop.ps1') {
    $files["scripts\runner\$path"] = (Get-Item -LiteralPath "$PSScriptRoot\$path").FullName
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
