#requires -Version 5.1
# Operator-only configuration. Never called by the submitter CLI or worker.
[CmdletBinding(PositionalBinding=$false)]
param(
    [Parameter(Mandatory)][ValidateSet('Grant','Revoke')][string]$Action,
    [Parameter(Mandatory)][string]$Project,
    [Parameter(Mandatory)][string]$Suite,
    [Parameter(Mandatory)][string]$Snapshot
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Common.ps1"
$config = Get-RdpConfiguration
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
if ($Snapshot -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Specify the exact inspected snapshot SHA-256.' }
$path = Get-RdpApprovalPath $config $Project $Suite $sid
if ($Action -eq 'Revoke') {
    # Revocation must still work after a snapshot was removed or replaced.
    if ([IO.File]::Exists($path)) {
        $grant = Read-RdpJson $path
        if ($grant.project -cne $Project -or $grant.suite -cne $Suite -or $grant.submitterSid -cne $sid -or
            $grant.snapshot -cne $Snapshot) { throw 'Approval identity changed. No grant revoked.' }
        [IO.File]::Delete($path)
    }
    [pscustomobject]@{project=$Project;suite=$Suite;snapshot=$Snapshot;approved=$false} | ConvertTo-Json
    return
}
$bound = Resolve-RdpSuite $config $Project $Suite $sid ([pscustomobject]@{})
if ($bound.Snapshot -cne $Snapshot) { throw 'Snapshot differs from the reviewed version. No grant written.' }
$decision = Get-RdpAutoApproval $config $Project $Suite $sid $bound (Get-RdpRequirements $bound) $null
if (!$decision.eligible) { throw "Ineligible for auto-approval: $($decision.reason)." }
if (!$decision.approved) {
    if ([IO.File]::Exists($path)) { throw 'Revoke the previous grant using its original snapshot first.' }
    $grant = [ordered]@{version=1;scope='managed-default-args';grantId=[guid]::NewGuid().ToString('N')
        project=$Project;suite=$Suite;submitterSid=$sid;targetSid=$config.targetSid;snapshot=$Snapshot
        registrationId=$bound.RegistrationId;created=[DateTimeOffset]::UtcNow.ToString('o')}
    Write-RdpJson $path $grant
}
[pscustomobject]@{project=$Project;suite=$Suite;snapshot=$Snapshot;approved=$true} | ConvertTo-Json
