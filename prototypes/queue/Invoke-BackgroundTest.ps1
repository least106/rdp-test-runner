#requires -Version 7.6
# Forward only explicitly bound options. Test-RunnerLayout checks the public signature.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Plan','Submit','Status','Queue','Wait','Resume','Cancel','CheckSandbox','ArchiveSandbox')][string]$Action,
    [string]$RequestId,
    [ValidateSet('Sandbox','Rdp','Auto')][string]$Channel,
    [switch]$Portable,[switch]$RequiresHost,
    [ValidateSet('any','offline','required')][string]$Network='any',
    [ValidateSet('light','normal','heavy')][string]$Load='normal',
    [ValidateRange(0,1048576)][int]$PeakMiB=0,
    [string]$Project,[string]$Suite,[string]$Snapshot,
    [ValidateRange(1,2147483647)][int]$SessionId,
    [ValidateRange(1,10)][int]$Repeat=1,
    [string]$ReuseGroup,
    [switch]$EndReuse,
    [string]$VcRuntime,
    [switch]$TraceQtShortcuts,
    [switch]$ApprovedOnly,
    [ValidateRange(0,600)][int]$BudgetWaitSeconds=0,
    [ValidateSet('urgent','normal')][string]$UserUrgency,
    [ValidateSet('blocking','background')][string]$Impact,
    [ValidateNotNullOrEmpty()][string]$NeededBy,
    [ValidateSet('started','tested','finished')][string]$Until='finished',
    [ValidateRange(1,86400)][int]$WaitSeconds=30
)
$ErrorActionPreference='Stop'
& "$PSScriptRoot\..\..\src\queue\Invoke-BackgroundTest.ps1" @PSBoundParameters
if (!$?) { exit $LASTEXITCODE }
