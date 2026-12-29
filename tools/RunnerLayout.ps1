# Source checkout only. The package and the installed runner keep their original paths.
function Get-RunnerSourceMap {
    $src=Join-Path (Split-Path $PSScriptRoot -Parent) 'src'
    . "$src\core\Common.ps1"
    $paths=[ordered]@{}
    # The v0.4 CLI, Skill and MCP use the same reviewed modules. Only the
    # explicit runner allowlist is copied, never tests, logs or lab data.
    $folders=Get-ChildItem -LiteralPath $src,"$src\..\prototypes" -Directory
    foreach ($name in @('Install-Runner.ps1','Update-Runner.ps1','UpgradeHistory.ps1','UpgradeHistory.json') + @(Get-RdpRunnerFiles)) {
        $matchesFound=@(foreach ($folder in $folders) {
            $path=Join-Path $folder.FullName $name
            if ([IO.File]::Exists($path)) { $path }
        })
        if ($matchesFound.Count -ne 1 -or $paths.Contains($name)) {
            throw "Expected one source under src/<module> for $name."
        }
        $paths[$name]=$matchesFound[0]
    }
    $paths
}

function Copy-RunnerLayout($Files,[string]$Destination) {
    foreach ($name in $Files.Keys) {
        $path=Join-Path $Destination $name
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
        [IO.File]::Copy($Files[$name],$path)
    }
}

# Remove only files staged by Copy-RunnerLayout, including partial copies.
function Remove-RunnerLayout($Files,[string]$Directory) {
    if (![IO.Directory]::Exists($Directory)) { return }
    foreach ($name in $Files.Keys) {
        $path=Join-Path $Directory $name
        if ([IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
    if ([IO.Directory]::Exists("$Directory\probe")) { [IO.Directory]::Delete("$Directory\probe") }
    [IO.Directory]::Delete($Directory)
}

# Source installers run a private copy of the same scripts shipped in the zip.
function Invoke-RunnerSetup([ValidateSet('Install-Runner.ps1','Update-Runner.ps1')]$Script,[hashtable]$Parameters) {
    $files=Get-RunnerSourceMap
    $temp=Join-Path ([IO.Path]::GetTempPath()) ('rdp-setup-'+[guid]::NewGuid().ToString('N'))
    $null=New-Item -Path $temp -ItemType Directory -ErrorAction Stop
    try {
        Copy-RunnerLayout $files $temp
        & "$temp\$Script" @Parameters
    } finally {
        Remove-RunnerLayout $files $temp
    }
}
