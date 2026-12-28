param(
    [Parameter(Mandatory)][string]$InstallRoot,
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9_-]{1,80}$')][string]$TaskName,
    [Parameter(Mandatory)][string]$TargetUser,
    [Parameter(Mandatory)][string[]]$Submitter,
    [ValidateNotNullOrEmpty()][string]$SharedLockFile
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\tools\RunnerLayout.ps1"
Invoke-RunnerSetup -Script 'Install-Runner.ps1' -Parameters $PSBoundParameters
