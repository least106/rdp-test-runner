#requires -Version 7.6
# Forward only explicitly bound options. Test-RunnerLayout checks the public signature.
[CmdletBinding(DefaultParameterSetName='Run')]
param(
    [Parameter(Mandatory,ParameterSetName='Run')][string]$Project,
    [Parameter(Mandatory,ParameterSetName='Run')][string]$Suite,
    [Parameter(Mandatory,ParameterSetName='Run')][ValidatePattern('^[0-9a-f]{64}$')][string]$Snapshot,
    [Parameter(ParameterSetName='Run')][ValidateRange(1,10)][int]$Repeat=1,
    [Parameter(ParameterSetName='Run')][ValidateRange(2048,4096)][int]$MemoryMiB=2048,
    [Parameter(ParameterSetName='Run')][string]$VcRuntime,
    [Parameter(ParameterSetName='Run')][switch]$WaitForStart,
    [Parameter(ParameterSetName='Run')][switch]$Step,
    [Parameter(ParameterSetName='Run')][switch]$TraceQtShortcuts,
    [Parameter(ParameterSetName='Run')][switch]$QueueMember,
    [Parameter(ParameterSetName='Run')][ValidatePattern('\A[a-f0-9]{32}\z')][string]$SandboxApproval,
    [Parameter(ParameterSetName='Run')][scriptblock]$OnPrepared,
    [Parameter(ParameterSetName='Run')][scriptblock]$Pending,
    [Parameter(ParameterSetName='Run')][scriptblock]$BeginBudget,
    [Parameter(ParameterSetName='Run')][scriptblock]$BeforeCreate,
    [Parameter(ParameterSetName='Run')][string]$ReuseGroup,
    [Parameter(ParameterSetName='Run')][scriptblock]$OnReuse,
    [Parameter(Mandatory,ParameterSetName='Recovery')][switch]$Recover,
    [Parameter(ParameterSetName='Recovery')][switch]$ConfirmNoInstance,
    [Parameter(ParameterSetName='Run')][Parameter(Mandatory,ParameterSetName='Recovery')][guid]$LabId=[guid]::NewGuid(),
    [string]$InstallRoot=$(if([IO.File]::Exists("$PSScriptRoot\runner.json")){$PSScriptRoot}else{Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RdpTestRunner'})
)
$ErrorActionPreference='Stop'
& "$PSScriptRoot\..\..\src\sandbox\Invoke-SandboxLab.ps1" @PSBoundParameters
if (!$?) { exit $LASTEXITCODE }
