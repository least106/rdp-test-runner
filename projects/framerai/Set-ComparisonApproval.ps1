#requires -Version 7.6
# Operator-only. Never exposed through the dispatcher, worker or MCP.
[CmdletBinding(PositionalBinding=$false)]
param(
    [Parameter(Mandatory)][string]$PrebuiltSnapshot,
    [Parameter(Mandatory)][string]$OnDemandSnapshot,
    [Parameter(Mandatory,ParameterSetName='Grant')][ValidateRange(30,1800)][int]$MaxBudgetSeconds,
    [Parameter(Mandatory,ParameterSetName='Revoke')][switch]$Revoke,
    [string]$InstallRoot=(Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RdpTestRunner')
)
$ErrorActionPreference='Stop'
if (![Environment]::Is64BitProcess -or $PSVersionTable.PSVersion.Major -ne 7 -or
    [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Use the ordinary submitting account in 64-bit PowerShell 7.6 or later in 7.x.'
}
if (($PSCmdlet.ParameterSetName -ceq 'Revoke' -and !$Revoke) -or $PrebuiltSnapshot -ceq $OnDemandSnapshot -or
    $PrebuiltSnapshot -cnotmatch '\A(?!0{32})[a-f0-9]{32}\z' -or $OnDemandSnapshot -cnotmatch '\A(?!0{32})[a-f0-9]{32}\z') {
    throw 'Specify the two distinct, exact comparison snapshot IDs and either a budget or -Revoke.'
}

function Assert-ApprovalPath([string]$Path) {
    if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Approval paths cannot be links.'
    }
}

function Assert-ApprovalRecord($Record) {
    if ($Record -isnot [pscustomobject] -or !(Test-IsolatedInteger $Record.version) -or
        $Record.version -ne 1 -or $Record.userSid -isnot [string] -or $Record.userSid -cne $identity.UserSid -or
        $Record.grantId -isnot [string] -or $Record.grantId -cnotmatch '\A(?!0{32})[0-9a-f]{32}\z' -or
        $Record.binding -isnot [string] -or $Record.binding -cnotmatch '\A[A-Fa-f0-9]{64}\z' -or
        !(Test-IsolatedInteger $Record.maxBudgetSeconds) -or
        $Record.maxBudgetSeconds -lt 30 -or $Record.maxBudgetSeconds -gt 1800) {
        throw 'Invalid comparison approval or submitting identity.'
    }
    if ($Record.prebuilt -isnot [string] -or $Record.ondemand -isnot [string] -or
        $Record.prebuilt -cne $PrebuiltSnapshot -or $Record.ondemand -cne $OnDemandSnapshot) {
        throw 'Snapshot pair differs. Revoke the original pair first.'
    }
}

if ($InstallRoot -notmatch '\A[A-Z]:[\\/]') { throw 'Specify an absolute local installation directory.' }
$root=[IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($InstallRoot))
Assert-ApprovalPath $root
$modules=@('Common','Session','AutoDesktop','Queue')
if (!$Revoke) { $modules+='LegacyGroup' }
foreach ($module in $modules) {
    Assert-ApprovalPath "$root\$module.ps1"
    . "$root\$module.ps1"
}
$identity=Get-RdpExecutionIdentity
if ($identity.Elevated -or $identity.Session -le 0 -or
    $identity.UserSid -cne [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) {
    throw 'Expected the ordinary submitting account.'
}

# Serialize with dispatch and revocation. Do not acquire a desktop or enqueue a job.
$gate=Enter-RdpLifecycle -QueueOnly
try {
    Assert-ApprovalPath "$root\runner.json"
    $config=Get-RdpConfiguration
    if ($config.targetSid -cne $identity.UserSid -or $config.submitterSids -notcontains $identity.UserSid -or
        $config.stateRoot -ine "$root\state") { throw 'Installation does not belong to this submitter.' }
    $inbox="$root\state\inbox\$($identity.UserSid)"
    foreach ($folder in "$root\state","$root\state\inbox",$inbox) { Assert-ApprovalPath $folder }
    $path="$inbox\framerai-comparison.approval.json"
    $grant=$null
    if ([IO.Path]::Exists($path)) {
        Assert-ApprovalPath $path
        $grant=ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($path)) -DateKind String -NoEnumerate
        Assert-ApprovalRecord $grant
    }
    if ($Revoke) {
        # Revocation only needs the stored pair. The adapter and snapshots may be gone.
        if ($grant) { [IO.File]::Delete($path) }
        $grant=$null
    } else {
        $candidate=New-RdpComparisonApproval $config $identity $PrebuiltSnapshot $OnDemandSnapshot $MaxBudgetSeconds
        Assert-ApprovalRecord $candidate
        if ($candidate.maxBudgetSeconds -ne $MaxBudgetSeconds) { throw 'Unexpected approval budget.' }
        if ($grant) {
            if ($grant.maxBudgetSeconds -ne $MaxBudgetSeconds -or $grant.binding -cne $candidate.binding) {
                throw 'Deployment, snapshot or budget changed. Revoke the existing approval first.'
            }
        } else {
            Write-RdpJson $path $candidate
            $grant=$candidate
        }
    }
} finally { Exit-RdpLifecycle $gate }
[pscustomobject]@{granted=[bool]$grant;grantId=$grant.grantId;prebuilt=$PrebuiltSnapshot
    ondemand=$OnDemandSnapshot;maxBudgetSeconds=$grant.maxBudgetSeconds} | ConvertTo-Json -Compress
