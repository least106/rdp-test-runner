#requires -Version 5.1
# Upgrade stock releases using the data shipped with this updater. Registration changes require an explicit selection.
param([Parameter(Mandatory)][string]$InstallRoot,
    [ValidateSet('Keep','Windowless','Legacy')][string]$WorkerHost='Keep',
    [switch]$NoWait,
    [ValidateRange(1,7200)][int]$QueueTimeoutSeconds=7200)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\tools\RunnerLayout.ps1"
Invoke-RunnerSetup -Script 'Update-Runner.ps1' -Parameters $PSBoundParameters
