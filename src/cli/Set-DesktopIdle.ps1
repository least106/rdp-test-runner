#requires -Version 5.1
# Run from the worker installation. No arguments reads the next viewer's setting.
[CmdletBinding()]
param([ValidatePattern('\A[1-9][0-9]{1,3}\z')][string]$Seconds)
$ErrorActionPreference = 'Stop'
$write = $PSBoundParameters.ContainsKey('Seconds')
if ($write -and ([int]$Seconds -lt 15 -or [int]$Seconds -gt 3600)) {
    throw 'Expected 15 to 3600 whole seconds.'
}
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\AutoDesktop.ps1"
$root = Get-RdpLocalPath $PSScriptRoot -Directory
if ((Get-RdpConfiguration).stateRoot -ine "$root\state") { throw 'Unexpected installation.' }
Initialize-RdpHost
if ($write) {
    $path = Join-Path $root ([RdpTest.DesktopIdle]::FileName)
    $replace = [IO.File]::Exists($path)
    if ($replace) { $null = Get-RdpLocalPath $path }
    Write-RdpJson $path @{idleSeconds=[int]$Seconds} -Replace:$replace
}
[pscustomobject]@{configuredIdleSeconds=[RdpTest.DesktopIdle]::Read($root); appliesTo='nextManagedDesktop'} | ConvertTo-Json
