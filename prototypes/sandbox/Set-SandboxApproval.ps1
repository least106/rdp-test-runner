#requires -Version 7.6
# Forward only explicitly bound options. Test-RunnerLayout checks the public signature.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Grant','Revoke','Show')][string]$Action,
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$Suite,
    [ValidatePattern('\A[a-f0-9]{64}\z')][string]$Snapshot,
    [ValidatePattern('\A[a-f0-9]{32}\z')][string]$GrantId,
    [string]$VcRuntime
)
$ErrorActionPreference='Stop'
& "$PSScriptRoot\..\..\src\sandbox\Set-SandboxApproval.ps1" @PSBoundParameters
if (!$?) { exit $LASTEXITCODE }
