#requires -Version 5.1
[CmdletBinding(PositionalBinding=$false)]
param(
    [Parameter(Mandatory)][ValidateSet('sessions','projects','desktop','release','probe','inspect','refresh','queue','run','resume','status','cancel')][string]$Action,
    [string]$InstallRoot = $env:RDP_TEST_RUNNER_HOME,
    [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z')][string]$Project,
    [ValidateNotNullOrEmpty()][string]$Manifest,
    [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z')][string]$Suite,
    [ValidateSet('auto','interactive','assisted')][string]$Mode,
    [switch]$ExistingOnly,
    [switch]$RequireAutoApproval,
    [ValidateRange(1,2147483647)][int]$SessionId,
    [ValidatePattern('\A[0-9a-f]{32}\z')][string]$RequestId,
    [ValidateRange(0,86400)][int]$WaitSeconds = 0,
    [ValidatePattern('\A[0-9a-f]{32}\z')][string]$JobId
)
$ErrorActionPreference = 'Stop'
try {
    # Forward a closed argument list. Even a suite allowing the current RDP must use another session.
    $options = @($Action.ToLowerInvariant())
    if ($Action -eq 'refresh' -and !$Manifest) { throw 'Refresh requires -Manifest and -Suite for an approved project.' }
    if ($Action -in 'run','inspect','refresh') {
        if (!$Suite -or [bool]$Project -eq [bool]$Manifest) { throw 'Specify -Suite and exactly one of -Project or -Manifest.' }
        $selector = $Project
        if ($Manifest) {
            $item = Get-Item -LiteralPath $Manifest
            if ($item -isnot [IO.FileInfo] -or $item.Extension -ine '.json') { throw 'Expected a snapshot JSON manifest.' }
            $selector = $item.FullName
        }
        $options += @('--project',$selector,'--suite',$Suite)
    } elseif ($Project -or $Manifest -or $Suite) { throw 'Project and suite options require inspect, refresh or run.' }

    if ($Action -in 'status','cancel','resume') {
        if ($JobId -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Specify a canonical -JobId.' }
        $options += $JobId
    } elseif ($JobId) { throw 'Job ID requires status, cancel or resume.' }
    if ($PSBoundParameters.ContainsKey('RequestId')) {
        if ($Action -notin 'probe','run' -or $RequestId -cnotmatch '\A[0-9a-f]{32}\z' -or $RequestId -ceq [guid]::Empty.ToString('N')) {
            throw '-RequestId requires a canonical non-empty GUID without dashes for probe or run.'
        }
        $options += @('--request-id',$RequestId)
    }
    if ($Mode) {
        if ($Action -ne 'run') { throw '-Mode is only valid with -Action run.' }
        if ($ExistingOnly -and $Mode -eq 'interactive') {
            throw 'Do not combine -Mode interactive with -ExistingOnly. Use -Mode interactive -SessionId <ID> for a dedicated visible RDP, or -Mode interactive alone to wait for the operator.'
        }
        if ($ExistingOnly) { throw 'Use -ExistingOnly without -Mode to select an existing dedicated RDP.' }
        if ($SessionId -and $Mode -ne 'interactive') { throw 'Use -Mode interactive with -SessionId, or omit -SessionId.' }
        $options += @('--mode',$Mode.ToLowerInvariant())
    }
    if ($RequireAutoApproval) {
        if ($Action -ne 'run' -or $ExistingOnly -or $SessionId -or ($Mode -and $Mode -ne 'auto')) {
            throw '-RequireAutoApproval is only valid for automatic managed runs. Omit -SessionId and -ExistingOnly.'
        }
        $options += @('--approval','auto')
    }
    if ($Action -eq 'resume' -and (!$SessionId -or $ExistingOnly)) { throw 'Resume requires a specific dedicated -SessionId.' }
    if ($Action -in 'probe','run','resume') {
        if ($SessionId) {
            if ($SessionId -eq [Diagnostics.Process]::GetCurrentProcess().SessionId) {
                throw 'A separate RDP session is required. Refusing the calling desktop.'
            }
            $options += @('--session',"$SessionId")
        }
        if ($ExistingOnly) { $options += @('--desktop','existing') }
        elseif (!$SessionId -and !$Mode) { $options += @('--desktop','managed') }
        $options += @('--wait',"$WaitSeconds")
    } elseif ($ExistingOnly -or $SessionId -or $PSBoundParameters.ContainsKey('WaitSeconds')) { throw 'Session and wait options require probe, run or resume.' }

    if (!$InstallRoot) { $InstallRoot = Join-Path $env:LOCALAPPDATA 'RdpTestRunner' }
    if ($Action -eq 'sessions' -and (Test-Path -LiteralPath "$PSScriptRoot\runner\rdp-test.ps1")) {
        # The portable kit can check WTS before an operator provisions a worker.
        $InstallRoot = Join-Path $PSScriptRoot 'runner'
    } elseif ($InstallRoot -notmatch '^[A-Za-z]:[\\/]' -or ![IO.File]::Exists((Join-Path $InstallRoot 'runner.json'))) {
        throw 'No configured local runner. Check -InstallRoot or RDP_TEST_RUNNER_HOME and references/setup.md.'
    }
    $cli = Join-Path $InstallRoot 'rdp-test.ps1'
    & $cli @options
    exit $LASTEXITCODE
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
