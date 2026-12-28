#requires -Version 5.1
# Operator-only configuration. Never called by the submitter CLI or worker.
[CmdletBinding(PositionalBinding=$false)]
param(
    [Parameter(Mandatory)][ValidateSet('ReviewScript','Grant','Status','Pause','Resume','Revoke')][string]$Action,
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$Suite,
    [string]$Snapshot,
    [ValidateSet('Snapshot','Project')][string]$Scope='Snapshot',
    [string]$ProjectRoot,
    [string]$BuildEntry,
    [string]$BuildOutput,
    [string]$ScriptReview,
    [string[]]$ScriptDependency
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Common.ps1"
$config = Get-RdpConfiguration
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$path = Get-RdpApprovalPath $config $Project $Suite $sid
$grant = if ([IO.File]::Exists($path)) { Read-RdpJson $path }
if ($grant -and ($grant.project -cne $Project -or $grant.suite -cne $Suite -or $grant.submitterSid -cne $sid)) {
    throw 'Approval identity mismatch.'
}
$scriptOptions=$PSBoundParameters.ContainsKey('ScriptReview') -or $PSBoundParameters.ContainsKey('ScriptDependency')
if (($scriptOptions -or $Action -eq 'ReviewScript') -and
    ($Action -notin 'ReviewScript','Grant' -or $Scope -ne 'Snapshot' -or $ProjectRoot -or $BuildEntry -or $BuildOutput)) {
    throw 'Script reviews apply only to one exact snapshot.'
}
if ($Action -eq 'ReviewScript') {
    if ($PSBoundParameters.ContainsKey('ScriptReview')) { throw 'Only Grant accepts a script review hash.' }
    $bound=Resolve-RdpSuite $config $Project $Suite $sid ([pscustomobject]@{})
    if ($Snapshot -cne $bound.Snapshot) { throw 'Review the exact registered snapshot.' }
    $details=Get-RdpScriptReview $config $Project $Suite $sid $bound $ScriptDependency
    $details | Add-Member NoteProperty approved $false
    $details | ConvertTo-Json -Depth 7
    return
}
if ($Action -ne 'Status') {
    if ($Snapshot -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Specify the exact originally inspected snapshot SHA-256.' }
    if ($grant -and $grant.snapshot -cne $Snapshot) { throw 'Snapshot differs from the original approval. Check Status.' }
}
if ($Action -ne 'Grant' -and ($PSBoundParameters.ContainsKey('Scope') -or $ProjectRoot -or $BuildEntry -or $BuildOutput)) {
    throw 'Only Grant accepts scope and build options.'
}
if ($Action -eq 'Revoke') {
    # Revocation must work even if the build, registration or project disappeared.
    if ($grant) { [IO.File]::Delete($path); $grant=$null }
} elseif ($Action -in 'Pause','Resume') {
    if (!$grant) { throw 'No grant to change.' }
    $paused = $Action -eq 'Pause'
    if ($paused -ne [bool]$grant.paused) {
        $grant | Add-Member NoteProperty paused $paused -Force
        # An old queued request must not revive when an operator resumes a grant.
        $grant.grantId = [guid]::NewGuid().ToString('N')
        Write-RdpJson $path $grant -Replace
    }
} elseif ($Action -eq 'Grant') {
    if ($Scope -eq 'Snapshot' -and ($ProjectRoot -or $BuildEntry -or $BuildOutput)) { throw 'Build options require -Scope Project.' }
    $bound = Resolve-RdpSuite $config $Project $Suite $sid ([pscustomobject]@{})
    if ($bound.Snapshot -cne $Snapshot) { throw 'Snapshot differs from the reviewed version. No grant written.' }
    $decision = Get-RdpAutoApproval $config $Project $Suite $sid $bound (Get-RdpRequirements $bound) $null
    if ($bound.IsScript) {
        if ($Scope -ne 'Snapshot' -or $ScriptReview -cnotmatch '\A[a-f0-9]{64}\z') {
            throw 'Ineligible for auto-approval: use ReviewScript and explicitly bind the reviewed hash to an exact snapshot.'
        }
        $details=Get-RdpScriptReview $config $Project $Suite $sid $bound $ScriptDependency
        if ($details.reviewHash -cne $ScriptReview) { throw 'Script review changed. No grant written.' }
    } elseif ($scriptOptions) { throw 'Only PowerShell scripts accept a script review.' }
    elseif (!$decision.eligible) { throw "Ineligible for auto-approval: $($decision.reason)." }
    if ($grant) {
        $expectedScope=if ($bound.IsScript) { 'scriptSnapshot' } else { $Scope }
        if (!$decision.approved -or $decision.scope -ine $expectedScope -or
            ($bound.IsScript -and $grant.reviewHash -cne $ScriptReview) -or ($Scope -eq 'Project' -and
            ($grant.projectRoot -ine $ProjectRoot -or $grant.buildEntry -cne $BuildEntry -or $grant.buildOutput -cne $BuildOutput))) {
            throw 'Revoke the previous grant before changing its scope.'
        }
    } else {
        $grant = [ordered]@{version=1;scope='managed-default-args';grantId=[guid]::NewGuid().ToString('N')
            project=$Project;suite=$Suite;submitterSid=$sid;targetSid=$config.targetSid;snapshot=$Snapshot;paused=$false
            registrationId=$bound.RegistrationId;created=[DateTimeOffset]::UtcNow.ToString('o')}
        if ($bound.IsScript) {
            $grant.scope='script-snapshot'
            $grant.reviewHash=$details.reviewHash
            $grant.dependencies=@($details.dependencies | ForEach-Object { $_.path })
        } elseif ($Scope -eq 'Project') {
            $build = Get-RdpBuildIdentity $ProjectRoot $BuildEntry $BuildOutput
            if ((Get-FileHash -LiteralPath $bound.Executable -Algorithm SHA256).Hash -cne $build.exeHash) {
                throw 'Build output differs from the reviewed executable. No grant written.'
            }
            $grant.scope='project'
            $grant.projectRoot=$build.root
            $grant.buildEntry=$BuildEntry
            $grant.buildOutput=$BuildOutput
            $grant.entryHash=$build.entryHash
            $grant.manifest=$bound.ManifestName
            $grant.executable=$bound.Executable.Substring($bound.SnapshotRoot.Length+1)
            $grant.templateHash=Get-RdpSnapshotId $bound.SnapshotRoot $grant.executable
        }
        Write-RdpJson $path $grant
    }
}
# Status separates a stored grant from permission to run the current build.
$approved = $false
$reason = $null
if ($grant) {
    try {
        $bound = Resolve-RdpSuite $config $Project $Suite $sid ([pscustomobject]@{})
        $state = Get-RdpAutoApproval $config $Project $Suite $sid $bound (Get-RdpRequirements $bound) $null
        $approved = $state.approved
        $reason = $state.reason
    } catch { $reason = 'registrationUnavailable' }
}
$scopeName = if ($grant) { if ($grant.scope -ceq 'project') { 'project' } elseif ($grant.scope -ceq 'script-snapshot') { 'scriptSnapshot' } else { 'snapshot' } }
[pscustomobject]@{project=$Project;suite=$Suite;scope=$scopeName;snapshot=$grant.snapshot;grantId=$grant.grantId
    granted=[bool]$grant;paused=[bool]$grant.paused;approved=$approved;reason=$reason
    projectRoot=$grant.projectRoot;buildEntry=$grant.buildEntry;buildOutput=$grant.buildOutput} | ConvertTo-Json
