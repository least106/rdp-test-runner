#requires -Version 5.1
# Dot-sourced by the CLI. The only other entry point is the private STA viewer.
param([ValidatePattern('^[0-9a-f]{32}$')][string]$HostToken, [switch]$CheckOnly)

function Get-RdpTask($Config) {
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $task = $service.GetFolder('\').GetTask($Config.taskName)
    $definition = $task.Definition
    $action = $definition.Actions.Item(1)
    # COM may expose a bare display name while XML retains the registered SID.
    $principalId = ([xml]$definition.XmlText).Task.Principals.Principal.UserId
    if (-not $task.Enabled -or -not $definition.Settings.AllowDemandStart -or
        $definition.Principal.RunLevel -ne 0 -or $definition.Principal.LogonType -ne 3 -or
        (Get-RdpSid $principalId) -ne $Config.targetSid -or
        $definition.Settings.MultipleInstances -ne 0 -or $definition.Triggers.Count -ne 0 -or $definition.Actions.Count -ne 1 -or
        $action.Type -ne 0 -or $action.Path -ne (Get-RdpPowerShell) -or $action.WorkingDirectory -ne $PSScriptRoot -or
        $action.Arguments -cne (Get-RdpActionArguments $PSScriptRoot)) {
        throw 'Registered task does not match the installed least-privilege worker.'
    }
    return $task
}

function Initialize-RdpHost {
    if (!('RdpTest.ChildSession' -as [type])) {
        Add-Type -Path "$PSScriptRoot\DesktopHost.cs" -ReferencedAssemblies System.Windows.Forms,System.Drawing,System.Core
    }
}

function Enter-RdpLifecycle([int]$Milliseconds = 50000) {
    $mutex = [Threading.Mutex]::new($false,'Local\RdpTestRunner.Lifecycle')
    try {
        try { $taken = $mutex.WaitOne($Milliseconds) }
        catch [Threading.AbandonedMutexException] { $taken = $true }
        if ($taken) { return $mutex }
    } catch { $mutex.Dispose(); throw }
    $mutex.Dispose()
    if ($Milliseconds) { throw 'Desktop lifecycle operation timed out.' }
}

function Exit-RdpLifecycle($Gate) {
    if ($Gate) { $Gate.ReleaseMutex(); $Gate.Dispose() }
}

function Get-RdpHostPath($Config, $Identity) {
    Join-Path $Config.stateRoot "desktops\host-$($Identity.Session).json"
}

function Get-RdpLiveHost([string]$Path) {
    if (![IO.File]::Exists($Path)) { return }
    $record = Read-RdpJson $Path
    if ($record.state -cne 'ready' -or $record.token -cnotmatch '^[a-f0-9]{32}$') { return }
    # A disk record alone is never ownership. The live viewer holds this event.
    $signal = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting("Local\RdpTestRunner.Stop.$($record.token)",[ref]$signal)) {
        $signal.Dispose()
        return $record
    }
}

function Test-RdpAutoOrigin($Config, $Identity) {
    if ($Identity.Elevated -or $Identity.Session -le 0 -or $Identity.Session -ne (Get-IsolatedConsoleSessionId) -or
        $Identity.UserSid -ne $Config.targetSid -or $Config.submitterSids -notcontains $Identity.UserSid) { return $false }
    $origin = @(Get-IsolatedTestSessions | Where-Object { $_.Id -eq $Identity.Session })
    return ($origin.Count -eq 1 -and !$origin[0].Error -and $origin[0].State -eq 0 -and $origin[0].Protocol -eq 0 -and
        $origin[0].UserSid -eq $Identity.UserSid)
}

function Get-RdpDesktopInfo($Config, $Identity) {
    Initialize-RdpHost
    $enabled = [RdpTest.ChildSession]::Enabled()
    $id = if ($enabled) { [RdpTest.ChildSession]::Id() } else { -1 }
    $live = Get-RdpLiveHost (Get-RdpHostPath $Config $Identity)
    $reserved = $id -gt 0 -and !(Get-IsolatedTestSessions | Where-Object Id -eq $id) -and [RdpTest.ChildSession]::Reserved($id)
    $owned = $null -ne $live -and $id -gt 0 -and $live.session -eq $id -and $Config.targetSid -eq $Identity.UserSid
    [pscustomobject]@{enabled=$enabled; originSessionId=$Identity.Session; childSessionId=$id; reserved=$reserved; managed=$owned
        idleSeconds=$(if ($owned) { $live.idleSeconds } else { $null }); canCreate=($enabled -and ($id -eq -1 -or $reserved) -and !$live -and
            (Test-RdpAutoOrigin $Config $Identity))}
}

function Start-RdpPrivateViewer($Config, $Identity, [switch]$Check) {
    Initialize-RdpHost
    $nonce = [guid]::NewGuid().ToString('N')
    $path = if ($Check) { Join-Path ([IO.Path]::GetTempPath()) "$nonce.check" } else { Get-RdpHostPath $Config $Identity }
    $process = [RdpTest.PrivateViewer]::new($PSScriptRoot, $nonce, $Check.IsPresent)
    try {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while ($timer.Elapsed.TotalSeconds -lt 45) {
            $ended = $process.Exited
            if ([IO.File]::Exists($path)) {
                $state = Read-RdpJson $path
                if ($state.token -ceq $nonce) {
                    if ($state.state -ceq 'error') { throw "Private viewer failed: $($state.error)" }
                    if ($Check -and $state.state -ceq 'checked' -and $ended) { return $state }
                    if (!$Check -and $state.state -ceq 'ready' -and !$ended -and (Get-RdpLiveHost $path)) { return $state }
                }
            }
            if ($ended) { throw 'Private viewer exited before connection. Check Windows PowerShell 5.1 and the RDP control.' }
            Start-Sleep -Milliseconds 150
        }
        throw 'Timeout starting the private RDP viewer. No tests were dispatched.'
    } finally {
        $process.Dispose()
        if ($Check -and [IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
}

function Get-RdpSubmissionTarget($Config,$Identity,$Selection,[bool]$ExistingOnly) {
    $rows = @(Get-IsolatedTestSessions)
    # Never replace an ambiguous, explicitly selected or unverifiable desktop.
    $present = @($rows | Where-Object { $_.Id -gt 0 -and $_.Id -ne $Identity.Session -and
        $_.State -eq 0 -and ($_.Error -or ($_.Protocol -eq 2 -and $_.UserSid -eq $Config.targetSid)) })
    if (!$ExistingOnly -and $Selection.SessionId -eq -1 -and !$present.Count -and $Identity.UserSid -eq $Config.targetSid) {
        $info = Get-RdpDesktopInfo $Config $Identity
        if (!$info.canCreate) {
            throw "No safe automatic desktop (enabled=$($info.enabled), child=$($info.childSessionId)). Use an active independent RDP or check child-session support and the console identity."
        }
        $made = Start-RdpPrivateViewer $Config $Identity
        $Selection.SessionId = $made.session
        $Selection.ConsoleSessionId = Get-IsolatedConsoleSessionId
        $rows = @(Get-IsolatedTestSessions)
    }
    Select-IsolatedTestSession -Sessions $rows -User $Config.targetSid @Selection
}

function Test-RdpTaskBusy($Task) {
    $Task.State -in 2,4 -or $Task.GetInstances(0).Count -ne 0
}

function Stop-RdpManagedDesktop($Config,$Identity,$Task) {
    $path = Get-RdpHostPath $Config $Identity
    $gate = Enter-RdpLifecycle
    try {
        $live = Get-RdpLiveHost $path
        if (!$live) { return [pscustomobject]@{released=$false;reason='unmanaged'} }
        if (!(Get-RdpDesktopInfo $Config $Identity).managed) { throw 'Child ownership changed. Refusing release.' }
        if (Test-RdpTaskBusy $Task) { throw 'Desktop is busy. No release requested.' }
        $stop = [Threading.EventWaitHandle]::OpenExisting("Local\RdpTestRunner.Stop.$($live.token)")
        try { $null = $stop.Set() } finally { $stop.Dispose() }
    } finally { Exit-RdpLifecycle $gate }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Milliseconds 200
        $last = Read-RdpJson $path
        if ($last.token -cne $live.token) { throw 'Desktop owner changed during release.' }
        if ($last.state -eq 'released') { return [pscustomobject]@{released=$true;session=$live.session} }
        if ($last.state -eq 'error') { throw $last.error }
    } while ($timer.Elapsed.TotalSeconds -lt 25)
    throw 'Release not confirmed. Check desktop and sessions before retrying.'
}

function Invoke-RdpHostLoop($Viewer,$Config,$Identity,$Task,$Stop,$Refresh,$Record,$Path) {
    $info = Get-RdpDesktopInfo $Config $Identity
    if (!$info.canCreate) { throw 'Child session unavailable at connect time.' }
    $viewer.ConnectChild($info.childSessionId)
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt 32) {
        $viewer.Pump()
        if ($viewer.LoggedIn) {
            $child = [RdpTest.ChildSession]::Id()
            $rows = @(Get-IsolatedTestSessions)
            if ($child -gt 0 -and ($rows | Where-Object { $_.Id -eq $child -and $_.State -eq 0 -and $_.UserSid })) {
                $target = Select-IsolatedTestSession -Sessions $rows -User $Config.targetSid -SessionId $child -OriginSessionId $Identity.Session -ConsoleSessionId (Get-IsolatedConsoleSessionId)
                $viewer.Claim($target.Id)
                $Record.session = $child
                $Record.state = 'ready'
                Write-RdpJson $Path $Record -Replace:([IO.File]::Exists($Path))
                break
            }
        }
        Start-Sleep -Milliseconds 40
    }
    if ($Record.state -ne 'ready') { throw 'Windows did not complete an isolated child login in 32 seconds.' }
    $clock.Restart()
    $poll = [Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        $viewer.Pump()
        Start-Sleep -Milliseconds 40
        if ($poll.ElapsedMilliseconds -lt 400) { continue }
        $poll.Restart()
        if (!$viewer.Live($child)) { throw 'Lost the original RDP connection. No logoff requested.' }
        if ($Refresh.WaitOne(0) -or (Test-RdpTaskBusy $Task)) { $clock.Restart() }
        if (!$Stop.WaitOne(0) -and $clock.Elapsed.TotalSeconds -lt $Record.idleSeconds) { continue }
        $gate = Enter-RdpLifecycle 0
        if (!$gate) { continue }
        $guard = $lock = $shared = $null
        try {
            # Serialize idle expiry with submission and acquire the same leases as the worker.
            if ($Refresh.WaitOne(0) -or (Test-RdpTaskBusy $Task)) { $clock.Restart(); continue }
            $created = $false
            $guard = [Threading.EventWaitHandle]::new($false,'ManualReset',"Global\RdpTestRunner.Desktop.$child",[ref]$created)
            if (!$created) { $clock.Restart(); continue }
            try {
                $lock = [IO.File]::Open((Join-Path $Config.stateRoot "desktops\$child.lock"),'OpenOrCreate','ReadWrite','None')
                if ($Config.sharedLockFile) { $shared = [IO.File]::Open($Config.sharedLockFile,'Open','Read','None') }
            } catch [IO.IOException] {
                if (($_.Exception.HResult -band 65535) -notin 32,33) { throw }
                $clock.Restart()
                continue
            }
            $null = Select-IsolatedTestSession -Sessions @(Get-IsolatedTestSessions) -User $Config.targetSid -SessionId $child -OriginSessionId $Identity.Session -ConsoleSessionId (Get-IsolatedConsoleSessionId)
            $viewer.ReleaseChild()
            $clock.Restart()
            do {
                [Windows.Forms.Application]::DoEvents()
                Start-Sleep -Milliseconds 100
                if ([RdpTest.ChildSession]::Id() -ne $child -and !(Get-IsolatedTestSessions | Where-Object Id -eq $child)) {
                    $Record.state = 'released'
                    Write-RdpJson $Path $Record -Replace
                    return
                }
            } while ($clock.Elapsed.TotalSeconds -lt 18)
            throw 'Windows did not confirm child logoff.'
        } finally {
            if ($shared) { $shared.Dispose() }
            if ($lock) { $lock.Dispose() }
            if ($guard) { $guard.Dispose() }
            Exit-RdpLifecycle $gate
        }
    }
}

if ($HostToken) {
    $ErrorActionPreference = 'Stop'
    . "$PSScriptRoot\Common.ps1"
    . "$PSScriptRoot\Session.ps1"
    $record = [ordered]@{token=$HostToken;state='starting';session=-1;idleSeconds=60;error=$null}
    $path = Join-Path ([IO.Path]::GetTempPath()) "$HostToken.check"
    $viewer = $stop = $refresh = $null
    try {
        if (!$CheckOnly) {
            $config = Get-RdpConfiguration
            $identity = Get-RdpExecutionIdentity
            $path = Get-RdpHostPath $config $identity
            $task = Get-RdpTask $config
        }
        Initialize-RdpHost
        [RdpTest.PrivateViewer]::Check($HostToken)
        $viewer = [RdpTest.Viewer]::new($HostToken)
        if ($CheckOnly) {
            $record.state = 'checked'
            Write-RdpJson $path $record
        } else {
            $stop = [Threading.EventWaitHandle]::new($false,'ManualReset',"Local\RdpTestRunner.Stop.$HostToken")
            $refresh = [Threading.EventWaitHandle]::new($false,'AutoReset',"Local\RdpTestRunner.Refresh.$HostToken")
            Invoke-RdpHostLoop $viewer $config $identity $task $stop $refresh $record $path
        }
    } catch {
        $record.state = 'error'
        $record.error = "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
        Write-RdpJson $path $record -Replace:([IO.File]::Exists($path))
        exit 1
    } finally {
        if ($refresh) { $refresh.Dispose() }
        if ($stop) { $stop.Dispose() }
        if ($viewer) { $viewer.Dispose() }
    }
}
