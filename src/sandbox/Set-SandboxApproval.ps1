#requires -Version 7.6
# Local operator only. No MCP command creates or broadens a sandbox grant.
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
$InstallRoot=if(Test-Path "$PSScriptRoot\runner.json"){$PSScriptRoot}else{Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RdpTestRunner'}
. "$InstallRoot\Common.ps1"
. "$InstallRoot\Session.ps1"
. "$PSScriptRoot\Sandbox.ps1"
$me=Get-RdpExecutionIdentity
if($me.Elevated -or $me.Session -le 0 -or $me.Session -ne (Get-IsolatedConsoleSessionId)){throw 'Use the ordinary local console user.'}
$config=Get-RdpConfiguration
$key=Get-LabApprovalPath $config $Project $Suite $me.UserSid
if($Action -ne 'Grant' -and ($Snapshot -or $VcRuntime)){throw 'Only a grant accepts deployment settings.'}
$approvalLock=[IO.File]::Open("$key.lock",'OpenOrCreate','ReadWrite','None')
try{
if($Action -eq 'Grant'){
    if(!$Snapshot -or $GrantId -or $config.targetSid -ne $me.UserSid){throw 'Review the exact snapshot for the current account.'}
    $bound=Resolve-RdpSuite $config $Project $Suite $me.UserSid
    Assert-LabSuite $bound
    if($bound.Snapshot -cne $Snapshot -or !$bound.RegistrationId){throw 'Registration changed.'}
    if($VcRuntime){$VcRuntime=Get-RdpLocalPath $VcRuntime -Directory}
    $permit=[ordered]@{version=1;scope='sandbox-offline';grantId=[guid]::NewGuid().ToString('N')
        project=$Project;suite=$Suite;snapshot=$Snapshot;registrationId=$bound.RegistrationId
        sid=$me.UserSid;runtime=[string]$VcRuntime}
    # Create-only. A second operator cannot replace someone else's decision.
    Write-RdpJson $key $permit
}elseif(![IO.File]::Exists($key)){
    if($Action -eq 'Revoke'){throw 'No sandbox decision found.'}
    [pscustomobject]@{project=$Project;suite=$Suite;registered=$false}
    return
}else{
    $permit=Read-RdpJson $key
    if($Action -eq 'Revoke'){
        if(!$GrantId -or $permit.grantId -cne $GrantId){throw 'Verify the original sandbox grant ID.'}
        [IO.File]::Delete($key)
    }
}
[pscustomobject]@{project=$Project;suite=$Suite;registered=($Action -ne 'Revoke');snapshot=$permit.snapshot
    grantId=$permit.grantId;runtime=$permit.runtime}
}finally{$approvalLock.Dispose()}
