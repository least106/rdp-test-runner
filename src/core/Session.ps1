# Shared WTS bindings. Only the installer builds and deploys the core library.
function Get-RdpRunnerVersion { [version]'0.4.4.0' }

function Get-IsolatedTestSessionSource {
    [IO.File]::ReadAllText("$PSScriptRoot\Session.cs")
}

function Get-RdpCoreSources {
    foreach ($file in 'Session.cs','Queue.cs','Dispatch.cs','ReviewFingerprints.cs') { [IO.File]::ReadAllText("$PSScriptRoot\$file") }
}

function Initialize-IsolatedTestSessionApi {
    if ('RdpTest.QueueStore' -as [type]) { return }
    $dll = "$PSScriptRoot\RdpCore.dll"
    if ([IO.File]::Exists($dll)) {
        # A new submitter can read this script between the two atomic file
        # replacements, before it has loaded the lifecycle mutex implementation.
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while ($true) {
            if ([IO.File]::GetAttributes($dll) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked RdpCore.dll.' }
            if ([Reflection.AssemblyName]::GetAssemblyName($dll).Version -eq (Get-RdpRunnerVersion)) { break }
            if ($clock.ElapsedMilliseconds -ge 1500) { throw 'Unexpected RdpCore.dll. Check the installed runner.' }
            Start-Sleep -Milliseconds 50
        }
        # Avoid holding an installation file open in a long-lived legacy shell.
        $null = [Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dll))
    } else {
        # Source checkouts and isolated fixtures have no compiled binaries.
        Add-Type -TypeDefinition ((Get-RdpCoreSources) -join [Environment]::NewLine) -ErrorAction Stop
    }
    if (!('RdpTest.QueueStore' -as [type])) { throw 'Unable to load the runner core.' }
}

function ConvertTo-RdpSessionRows([object[]]$Rows) {
    Initialize-IsolatedTestSessionApi
    foreach ($row in $Rows) {
        if ($row -is [RdpTest.TestSessionInfo]) { $row; continue }
        # Preserve strict shape checks for callers supplying external WTS rows.
        if ($null -eq $row -or !(Test-IsolatedInteger $row.Id) -or !(Test-IsolatedInteger $row.State) -or
            !(Test-IsolatedInteger $row.Protocol) -or $row.Error -isnot [string] -or
            $row.Account -isnot [string] -or $row.UserName -isnot [string] -or $row.UserSid -isnot [string]) {
            throw 'Invalid WTS row. No tests were started.'
        }
        [RdpTest.TestSessionInfo]@{Id=$row.Id;State=$row.State;Protocol=$row.Protocol;Error=$row.Error
            UserSid=$row.UserSid;UserName=$row.UserName;Account=$row.Account;StationName=$row.StationName;Domain=$row.Domain}
    }
}

function Get-IsolatedTestSessions {
    Initialize-IsolatedTestSessionApi
    [RdpTest.TestSessionApi]::Sessions()
}

function Get-RdpLogonTime([int]$Session) {
    Initialize-IsolatedTestSessionApi
    [RdpTest.TestSessionApi]::LogonTime($Session)
}

function Get-IsolatedConsoleSessionId {
    Initialize-IsolatedTestSessionApi
    [RdpTest.TestSessionApi]::ConsoleSessionId()
}

# This projection is advisory. Never feed it back into session selection. A
# child pointer wins over unrelated RDP rows, but it alone is not identity.
function Get-RdpDesktopBlocker($Config,$Identity,$Info) {
    $unknown = [pscustomobject]@{session=$null;protocol='unknown';ownership='unknown';state='unknown';nextAction='checkDesktop'}
    if ($Identity.UserSid -ne $Config.targetSid -or !(Test-IsolatedSessionSid $Identity.UserSid)) { return $unknown }
    try {
        if (!$Info) { $Info = Get-RdpDesktopInfo $Config $Identity }
        $console = Get-IsolatedConsoleSessionId
        $rows = @(ConvertTo-RdpSessionRows @(Get-IsolatedTestSessions))
    } catch { return $unknown }
    $child = if (!$Info.reserved -and $Info.childSessionId -gt 0) { $Info.childSessionId } else { -1 }
    $pending = $Info.release.state -ceq 'pending'
    if ($Info.release.state -ceq 'unknown') { return $unknown }
    if ($pending -and $child -lt 1) { $child = $Info.release.session }
    if ($child -gt 0) {
        $candidates = @($rows | Where-Object Id -eq $child)
    } else {
        # An ordinary active RDP may also be a blocker under managed-only
        # policy. Do not pick one arbitrary user from an ambiguous snapshot.
        $candidates = @($rows | Where-Object {
            $_.Id -gt 0 -and $_.Id -ne $Identity.Session -and $_.State -eq 0 -and
                ($_.Error -or ($_.Protocol -eq 2 -and $_.UserSid -eq $Identity.UserSid))
        })
        if (!$candidates.Count -and !$pending) { return }
    }
    $row = $candidates[0]
    if ($candidates.Count -ne 1 -or $row.Id -le 0 -or $row.Id -eq $console -or $row.Id -eq $Identity.Session -or
        $row.Error -or $row.UserSid -ne $Identity.UserSid -or $row.Protocol -ne 2) { return $unknown }
    $state = switch ($row.State) { 0 { 'active' } 4 { 'disconnected' } default { 'unknown' } }
    $owner = 'unknown'
    $next = 'checkDesktop'
    if ($pending -and $Info.release.session -eq $row.Id) {
        $owner = 'managed'
        $state = 'loggingOff'
        $next = 'waitForRelease'
    } elseif (($Info.managed -or $Info.canReconnect) -and $Info.childSessionId -eq $row.Id) {
        $owner = 'managed'
    } elseif ($Info.lifecycle -ceq 'external' -or ($child -lt 1 -and !$Info.managed)) {
        $owner = 'external'
        if ($state -ne 'unknown') { $next = 'waitForSignOut' }
    }
    [pscustomobject]@{session=$row.Id;protocol='rdp';ownership=$owner;state=$state;nextAction=$next}
}

function Set-RdpDesktopBlocker($Exception,$Config,$Identity) {
    # Read only on a failed selection. A failed recheck must never turn the
    # original refusal into a different error or create another desktop.
    $detail = Get-RdpDesktopBlocker $Config $Identity
    if ($detail) { $Exception.Data['desktopBlocker'] = $detail }
}

function Test-IsolatedSessionSid {
    param([AllowNull()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return $false }
    try { return ([Security.Principal.SecurityIdentifier]::new($Value).Value -eq $Value) }
    catch { return $false }
}

function Test-IsolatedInteger {
    param([AllowNull()]$Value)
    return ($Value -is [int] -or $Value -is [long] -or $Value -is [int16] -or $Value -is [byte])
}

function Select-IsolatedTestSession {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory=$true)][AllowEmptyCollection()][object[]]$Sessions,
        [Parameter(Mandatory=$true)][int]$OriginSessionId,
        [Parameter(Mandatory=$true)][int]$ConsoleSessionId,
        [int]$SessionId = -1,
        [string]$User = '',
        [switch]$AllowCurrent
    )
    $rows = @(ConvertTo-RdpSessionRows $Sessions)
    [RdpTest.SessionSelector]::Select($rows,$OriginSessionId,$ConsoleSessionId,$SessionId,$User,$AllowCurrent.IsPresent)
}

function Get-RdpExecutionIdentity {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        [pscustomobject]@{
            Session = [Diagnostics.Process]::GetCurrentProcess().SessionId
            UserSid = $identity.User.Value
            Account = $identity.Name
            Elevated = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        }
    } finally { $identity.Dispose() }
}

function Assert-RdpBinding {
    param($Request, [string]$JobId, $Identity, [string]$SubmitterSid)
    if ($JobId -cnotmatch '^[0-9a-f]{32}$' -or $JobId -eq [guid]::Empty.ToString('N') -or
        $Request.id -isnot [string] -or $Request.id -cne $JobId) {
        throw 'The job ID supplied by Task Scheduler differs from the request ID.'
    }
    if (!(Test-IsolatedInteger $Request.version) -or $Request.version -ne 1 -or
        $Request.mode -isnot [string] -or $Request.mode -cnotin @('probe','run','review') -or
        !(Test-IsolatedInteger $Request.originSessionId) -or $Request.originSessionId -le 0 -or
        !(Test-IsolatedInteger $Request.targetSessionId) -or $Request.targetSessionId -le 0 -or
        $Request.targetUserSid -isnot [string] -or !(Test-IsolatedSessionSid $Request.targetUserSid) -or
        $Request.targetAccount -isnot [string] -or [string]::IsNullOrWhiteSpace($Request.targetAccount) -or
        $Request.allowCurrent -isnot [bool]) { throw 'Invalid request version, mode or desktop binding.' }
    if ($Request.mode -eq 'review' -and (
        $Request.reviewOf -isnot [string] -or $Request.reviewOf -cnotmatch '\A[a-f0-9]{32}\z' -or
        $Request.reviewOf -eq $JobId -or $Request.targetUserSid -cne $SubmitterSid -or
        $Request.interactive -isnot [bool] -or !$Request.interactive -or $Request.managed -isnot [bool] -or
        $Request.managed -or $Request.allowCurrent -or $Request.confirmCleanup -or $Request.promptForCleanup -or
        $Request.requireAutoApproval -or $Request.approvalId)) { throw 'Invalid review-only desktop binding.' }
    if ($Request.mode -in 'run','review' -and (
        $Request.project -isnot [string] -or $Request.suite -isnot [string] -or
        $Request.snapshot -isnot [string] -or [string]::IsNullOrWhiteSpace($Request.snapshot))) {
        throw 'Missing project, suite or snapshot binding.'
    }
    if ($Identity.Elevated -or $Identity.Session -ne $Request.targetSessionId -or
        $Identity.UserSid -ne $Request.targetUserSid -or $Identity.Account -ne $Request.targetAccount) {
        throw 'The execution token, account or session differs from the requested limited interactive identity.'
    }
    if ($Request.allowCurrent -and ($Request.originSessionId -ne $Request.targetSessionId -or
        $Request.targetUserSid -ne $SubmitterSid)) { throw 'The current-session option requires the same submitting and executing RDP identity.' }
}

function Assert-RdpLiveDesktop {
    param($Request, [string]$JobId, $Identity, [string]$SubmitterSid)
    Assert-RdpBinding $Request $JobId $Identity $SubmitterSid
    $rows = @(Get-IsolatedTestSessions)
    $live = Select-IsolatedTestSession -Sessions $rows -OriginSessionId $Request.originSessionId -ConsoleSessionId (Get-IsolatedConsoleSessionId) -SessionId $Request.targetSessionId -User $Request.targetUserSid -AllowCurrent:$Request.allowCurrent
    if ($live.Account -ne $Request.targetAccount) { throw 'The live RDP account differs from the request.' }
    if ($Request.PSObject.Properties['externalLogon']) { Assert-RdpExternalLogon $Request $SubmitterSid }
    try {
        $name = Get-RdpInputDesktop
        if ($name -ine 'Default') { throw "Input desktop is '$name'. The dedicated session must be on Default." }
    } catch {
        $_.Exception.Data['rdpReason'] = 'inputDesktopUnavailable'
        throw
    }
    return $live
}

function Get-RdpInputDesktop {
    Initialize-IsolatedTestSessionApi
    [RdpTest.TestSessionApi]::InputDesktop()
}

# A WTS session number can be reused, even by the same user. The logon
# stamp identifies one login, independently of the application's PID.
function Assert-RdpExternalBinding($Request,[string]$SubmitterSid) {
    if ($Request.mode -cne 'run' -or $Request.targetUserSid -isnot [string] -or $Request.targetUserSid -cne $SubmitterSid -or
        !(Test-IsolatedInteger $Request.originSessionId) -or $Request.originSessionId -le 0 -or
        !(Test-IsolatedInteger $Request.targetSessionId) -or $Request.targetSessionId -le 0 -or
        $Request.originSessionId -eq $Request.targetSessionId -or
        $Request.interactive -isnot [bool] -or !$Request.interactive -or
        $Request.managed -isnot [bool] -or $Request.managed -or $Request.ownerToken -or
        $Request.allowCurrent -isnot [bool] -or $Request.allowCurrent -or
        $Request.requireAutoApproval -isnot [bool] -or $Request.requireAutoApproval -or $null -ne $Request.approvalId -or
        $Request.externalLogon -isnot [string] -or $Request.externalLogon -cnotmatch '\A[1-9][0-9]{0,18}\z') {
        throw 'Invalid external RDP binding.'
    }
}

function Assert-RdpExternalLogon($Request,[string]$SubmitterSid) {
    Assert-RdpExternalBinding $Request $SubmitterSid
    if ($Request.externalLogon -cne [string](Get-RdpLogonTime $Request.targetSessionId)) {
        throw 'The selected external RDP logon is no longer valid.'
    }
}

function Test-RdpExternalRegistration($Request,$Suite) {
    # Re-registering identical files still changes the authorized deployment.
    return ($Request.externalRegistration -is [string] -and $Request.externalRegistration -cmatch '\A[a-f0-9]{32}\z' -and
        $Request.externalRegistration -cne ('0'*32) -and $Request.externalRegistration -ceq $Suite.RegistrationId)
}
