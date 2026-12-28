#requires -Version 7.6
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Destination)
$ErrorActionPreference='Stop'
if (![IO.Path]::IsPathFullyQualified($Destination) -or (Test-Path -LiteralPath $Destination)) {
    throw 'Supply a new, absolute destination directory.'
}
$compiler=Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
if (!(Test-Path -LiteralPath $compiler -PathType Leaf)) { throw "Missing compiler: $compiler" }
$root=(New-Item -ItemType Directory -Path $Destination).FullName
& $compiler /nologo /target:winexe /platform:x64 /optimize+ /warnaserror+ /codepage:65001 /utf8output "/out:$root\ManualCheck.exe" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll "$PSScriptRoot\ManualCheck.cs"
if ($LASTEXITCODE -ne 0) { throw 'Manual fixture compilation failed.' }
$manifest=Join-Path $root 'desktop-tests.json'
@{
    version=1;project='sandbox-manual'
    suites=@{confirm=@{
        executable='ManualCheck.exe';arguments=@();workingDirectory='.'
        timeoutSeconds=240;desktopProbe=$true;requiresInteraction=$true
        artifacts=@('heartbeat.jsonl','manual.json')
    }}
}|ConvertTo-Json -Depth 6|Set-Content -LiteralPath $manifest -Encoding utf8NoBOM
$manifest
