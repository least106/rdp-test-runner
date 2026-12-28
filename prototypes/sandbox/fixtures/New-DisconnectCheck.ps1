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
& $compiler /nologo /target:winexe /platform:x64 /optimize+ /warnaserror+ /codepage:65001 /utf8output "/out:$root\DisconnectCheck.exe" /reference:System.Windows.Forms.dll /reference:System.Drawing.dll "$PSScriptRoot\DisconnectCheck.cs"
if ($LASTEXITCODE -ne 0) { throw 'Disconnect fixture compilation failed.' }
$manifest=Join-Path $root 'desktop-tests.json'
@{
    version=1;project='sandbox-disconnect'
    suites=@{observe=@{
        executable='DisconnectCheck.exe';arguments=@();workingDirectory='.'
        timeoutSeconds=180;desktopProbe=$true;requiresInteraction=$true
        artifacts=@('heartbeat.jsonl')
    }}
}|ConvertTo-Json -Depth 6|Set-Content -LiteralPath $manifest -Encoding utf8NoBOM
$manifest
