#requires -Version 5.1
# CLI and provisioning helpers. The private viewer runs in a separate .NET process.
# Both PowerShell editions build the same .NET Framework executables. No SDK,
# package restore, shell string, PATH search or second PowerShell is involved.
function Get-RdpFrameworkDirectory {
    $fx = if ([Environment]::Is64BitProcess) { 'Framework64' } else { 'Framework' }
    Join-Path ([Environment]::GetFolderPath('Windows')) "Microsoft.NET\$fx\v4.0.30319"
}

function New-RdpFrameworkImage {
    param([string]$Destination,[string[]]$Sources,
          [ValidateSet('winexe','exe','library')][string]$Target='winexe',[switch]$Automation,[switch]$ComBinding,[switch]$RunnerImage)
    $targetPath = [IO.Path]::GetFullPath($Destination)
    if ([IO.File]::Exists($targetPath)) { throw "Refusing to overwrite $targetPath" }
    if ($RunnerImage) {
        . "$PSScriptRoot\Session.ps1"
        $stamp='[assembly:System.Reflection.AssemblyVersion("{0}")]' -f (Get-RdpRunnerVersion)
        $Sources=@($stamp)+$Sources
    }
    $runtime = Get-RdpFrameworkDirectory
    $compiler = Join-Path $runtime 'csc.exe'
    if (![IO.File]::Exists($compiler)) { throw "Windows .NET Framework compiler missing: $compiler" }
    $refs = @('mscorlib','System','System.Core','System.Drawing','System.Windows.Forms','System.Runtime.Serialization','System.Xml')
    if ($Automation) { $refs += 'Microsoft.CSharp','WPF\UIAutomationClient','WPF\UIAutomationTypes','WPF\WindowsBase' }
    elseif ($ComBinding) { $refs += 'Microsoft.CSharp' }
    $build = Join-Path ([IO.Path]::GetDirectoryName($targetPath)) ('compile-'+[guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory($build)
    $image = Join-Path $build ([IO.Path]::GetFileName($targetPath))
    $files = @()
    $proc = [Diagnostics.Process]::new()
    try {
        $options = @('/nologo','/noconfig','/nostdlib+','/utf8output','/optimize+','/warnaserror+',"/target:$Target",('/out:"'+$image+'"'))
        foreach ($ref in $refs) { $options += '/reference:"'+$runtime+'\'+$ref+'.dll"' }
        foreach ($source in $Sources) {
            $file = Join-Path $build ("source$($files.Count).cs")
            $files += $file
            [IO.File]::WriteAllText($file,$source,[Text.UTF8Encoding]::new($true))
            $options += '"'+$file+'"'
        }
        $proc.StartInfo = [Diagnostics.ProcessStartInfo]@{
            FileName=$compiler; Arguments=($options -join ' '); WorkingDirectory=$runtime
            UseShellExecute=$false; CreateNoWindow=$true; RedirectStandardOutput=$true; RedirectStandardError=$true
            StandardOutputEncoding=[Text.Encoding]::UTF8; StandardErrorEncoding=[Text.Encoding]::UTF8
        }
        if (!$proc.Start()) { throw 'Compiler did not start.' }
        $stdout = $proc.StandardOutput.ReadToEndAsync()
        $stderr = $proc.StandardError.ReadToEndAsync()
        if (!$proc.WaitForExit(30000)) { $proc.Kill(); $proc.WaitForExit(); throw 'Framework compilation timed out.' }
        if ($proc.ExitCode) { throw "Framework compiler failed ($($proc.ExitCode)): $($stdout.Result) $($stderr.Result)" }
        [IO.File]::Move($image,$targetPath)
    } finally {
        $proc.Dispose()
        foreach ($file in $files+@($image)) { [IO.File]::Delete($file) }
        [IO.Directory]::Delete($build,$false)
    }
}

function New-RdpStartupTools([string]$Destination) {
    $shared=[IO.File]::ReadAllText("$PSScriptRoot\StartupFilter.cs")
    $identity=[IO.File]::ReadAllText("$PSScriptRoot\PicPickStartup.cs")
    New-RdpFrameworkImage -RunnerImage "$Destination\StartupFilter.exe" @(
        [IO.File]::ReadAllText("$PSScriptRoot\Session.cs")
        ("#define GENERIC"+[Environment]::NewLine+$identity)
        $shared
    )
    New-RdpFrameworkImage -RunnerImage "$Destination\StartupManager.exe" @(
        ("#define STARTUP_MANAGER"+[Environment]::NewLine+$shared)
        [IO.File]::ReadAllText("$PSScriptRoot\StartupStore.cs")
        ("#define OBSERVER_UI"+[Environment]::NewLine+[IO.File]::ReadAllText("$PSScriptRoot\StartupObservation.cs"))
        [IO.File]::ReadAllText("$PSScriptRoot\StartupPolicy.cs")
        [IO.File]::ReadAllText("$PSScriptRoot\StartupManager.cs")
    ) -ComBinding
}

function New-RdpCoreBinary([string]$Destination) {
    . "$PSScriptRoot\Session.ps1"
    # Both dispatch and the worker inspect the executable. Compile this once,
    # outside the queue lock, rather than invoking Add-Type for each job.
    $extra = foreach ($file in 'DesktopHost.cs','JobProcess.cs','Observation.cs','ProcessActivity.cs') {
        [IO.File]::ReadAllText("$PSScriptRoot\$file")
    }
    New-RdpFrameworkImage -RunnerImage -Destination $Destination -Sources (@(Get-RdpCoreSources) + @($extra)) -Target library
}

function New-RdpDesktopBinary([string]$Destination,[switch]$ExitReview,[string]$LaunchPlan) {
    . "$PSScriptRoot\Session.ps1"
    if ($LaunchPlan -and ($ExitReview -or $LaunchPlan -cnotmatch '\A[A-Za-z0-9+/]+=*\z')) { throw 'Invalid launch payload.' }
    $files = if ($LaunchPlan) { 'ProcessActivity.cs','Launch.cs' } elseif ($ExitReview) { 'ProcessActivity.cs','ReviewFingerprints.cs','ExitReview.cs' } else {
        'DesktopHost.cs','Viewer.cs','StartupObservation.cs','HostMain.cs','JobView.cs','ViewClient.cs'
    }
    $sources = [string[]]@((Get-IsolatedTestSessionSource); foreach ($file in $files) { [IO.File]::ReadAllText("$PSScriptRoot\$file").Replace('@@LAUNCH_PLAN@@',$LaunchPlan) })
    if (!$ExitReview -and !$LaunchPlan) {
        $sources += "#define VIEW_CLIENT"+[Environment]::NewLine+[IO.File]::ReadAllText("$PSScriptRoot\Observation.cs")
    }
    New-RdpFrameworkImage -RunnerImage $Destination $sources -Automation:([bool]$LaunchPlan)
}

function Get-RdpCoreReferences {
    # Core replaces its default reference set when extra desktop assemblies are requested.
    @([IO.Directory]::GetFiles("$PSHOME\ref",'*.dll')) + @('System.Drawing.Common','System.Windows.Forms','System.Windows.Forms.Primitives','System.Private.Windows.Core','System.Threading.AccessControl')
}

# The launch plan is separate from cleanup. Neither submission, inspection
# nor auto-approval can enter this path. Freeze both paths and logon stamps
# when the operator reviews the plan, then rebuild it before requesting UAC.
function Get-RdpLaunchPlan($Config,$Identity,$Inbox,[string]$Id,[string]$Paths) {
    $sid=$Identity.UserSid
    $origin=$Identity.Session
    if ($Id -cnotmatch '\A[a-f0-9]{32}\z' -or $Id -ceq ('0'*32) -or !$Paths -or $Paths.Split('|').Count -gt 2 -or
        $Identity.Elevated -or $origin -lt 1 -or $origin -ne (Get-IsolatedConsoleSessionId) -or $Config.targetSid -ne $sid) {
        throw 'Expected a limited console caller and one or two explicit launch paths.'
    }
    $prefix=Join-Path $Inbox $Id
    $request=Read-RdpJson "$prefix.json"
    $status=Get-RdpStatus $Config $request $Inbox $sid
    $activity=$status.activity
    if ($request.id -cne $Id -or $request.originSessionId -ne $origin -or $request.mode -cne 'run' -or
        $request.managed -ne $false -or !$request.interactive -or $request.allowCurrent -or $request.requireAutoApproval -or
        $request.approvalId -or !$request.confirmCleanup.targets -or $status.state -cne 'running' -or
        !$activity.interactive -or !$activity.rootPid -or $activity.rootExitedAt -or $activity.observationError -or
        [IO.File]::Exists("$prefix.cancel") -or [IO.File]::Exists("$prefix.launch.claim")) {
        throw 'Launch requires a live, unclaimed interactive job with per-run targets.'
    }
    $folder=Get-RdpLocalPath $status.jobDirectory -Directory
    if (![IO.File]::Exists("$folder\launch.open")) { throw 'The observer is no longer accepting launches.' }
    $started=Read-RdpJson "$folder\started.json"
    $session=$started.session
    if ($started.managed -ne $false -or !$started.interactive -or $started.protocol -ne 2 -or
        $started.userSid -ne $sid -or $started.submitterSid -ne $sid -or $started.originSessionId -ne $origin -or
        $session -eq $origin -or $session -lt 1 -or $activity.session -ne $session -or
        $request.targetSessionId -ne $session -or $request.targetUserSid -cne $sid -or
        $request.snapshot -cne $started.snapshot -or
        $activity.id -cne $Id -or $started.id -cne $Id -or $started.workerPid -ne $activity.workerPid) {
        throw 'Unexpected RDP observer binding.'
    }
    $rows=@(Get-IsolatedTestSessions | Where-Object { !$_.Error -and $_.State -eq 0 -and $_.UserSid -eq $sid })
    if (@($rows | Where-Object { $_.Id -eq $session -and $_.Protocol -eq 2 }).Count -ne 1 -or
        @($rows | Where-Object { $_.Id -eq $origin -and $_.Protocol -eq 0 }).Count -ne 1 -or
        (Get-RdpInputDesktop) -cne 'Default') { throw 'The original console and visible RDP must both be active.' }
    $bound=Resolve-RdpSuite $Config $request.project $request.suite $sid $request.overrides
    $cleanup=$started.confirmCleanup.targets
    if ($bound.Snapshot -cne $started.snapshot -or $bound.CleanupTarget -or !$bound.RequiresInteraction -or
        $bound.RequiresAdministrator -or $bound.RegistrationId -cne $started.confirmCleanup.registration -or
        $bound.RegistrationId -cne $request.confirmCleanup.registration -or
        !(Test-RdpTargetList $request.confirmCleanup.targets $cleanup)) { throw 'Cleanup list or snapshot changed.' }

    # Rebuild the complete per-run list, including apps the launcher will not
    # start. Select only explicitly requested paths in their original order.
    $all=@(New-RdpRunTargets ($cleanup.path -join '|'))
    if (!(Test-RdpTargetList $cleanup $all)) { throw 'A registered cleanup executable changed.' }
    $selected=$Paths.Split('|')
    $targets=@($all | Where-Object { $_.path -cin $selected })
    if (!$targets.Count -or ($targets.path -join '|') -cne $Paths) {
        throw 'Launch paths must be an ordered subset of this run''s cleanup paths.'
    }
    foreach ($item in $all) {
        if ($item.image -notin $started.highLoadApps -or $item.image -in $activity.externalProcesses.image) {
            throw 'All launch and cleanup targets need handoff protection and must be new to this job.'
        }
        foreach ($p in [Diagnostics.Process]::GetProcessesByName([IO.Path]::GetFileNameWithoutExtension($item.image))) {
            try { if ($p.SessionId -eq $session) { throw 'A target already exists on the RDP desktop.' } }
            finally { $p.Dispose() }
        }
    }
    $registration=Join-Path $Config.registryRoot ($request.project+'.json')
    $plan=[ordered]@{
        id=$Id;sid=$sid;origin=$origin;session=$session;observer=$activity.rootPid
        originTime=(Get-RdpLogonTime $origin);sessionTime=(Get-RdpLogonTime $session)
        observerTime=([DateTimeOffset]::Parse($activity.rootStartedAt)).UtcTicks
        folder=$folder;inbox=(Get-RdpLocalPath $Inbox -Directory);startHash=(Get-RdpFileDigest "$folder\started.json")
        requestHash=(Get-RdpFileDigest "$prefix.json");registrationFile=$registration;registrationHash=(Get-RdpFileDigest $registration)
        targets=$targets;cleanupTargets=$all
    }
    return [pscustomobject]$plan
}

function Get-RdpLaunchCode([int]$Code) {
    switch ($Code) {
        0 {'started'} 1223 {'declined'} 40 {'wrongContext'} 41 {'bindingLost'} 42 {'targetRejected'}
        43 {'partialOrEarlyExit'} 44 {'sessionNotReady'} 45 {'taskNotRemoved'} 46 {'unconfirmed'}
        47 {'cleanupIncomplete'} 48 {'expired'} default {'launchFailed'}
    }
}

function Invoke-RdpLaunchUac([string]$Helper) {
    $policy='HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    if ([Microsoft.Win32.Registry]::GetValue($policy,'EnableLUA',0) -ne 1 -or
        [Microsoft.Win32.Registry]::GetValue($policy,'ConsentPromptBehaviorAdmin',0) -notin 1,2,3,4,5) {
        throw 'Windows UAC confirmation is required.'
    }
    $start=[Diagnostics.ProcessStartInfo]::new()
    $start.FileName=$Helper
    $start.WorkingDirectory=[IO.Path]::GetDirectoryName($Helper)
    $start.UseShellExecute=$true
    $start.Verb='runas'
    try { $p=[Diagnostics.Process]::Start($start) }
    catch {
        $cause=$_.Exception.GetBaseException()
        if ($cause -is [ComponentModel.Win32Exception] -and $cause.NativeErrorCode -eq 1223) { return 1223 }
        throw
    }
    try {
        if (!$p -or !$p.WaitForExit(65000)) { return 46 }
        return $p.ExitCode
    } finally { if ($p) { $p.Dispose() } }
}

function Get-RdpFocusResult([int]$Code) {
    switch ($Code) {
        10 {'alreadyForeground'} 11 {'activated'} 49 {'windowNotReady'} 50 {'notConfirmed'}
        51 {'contextChanged'} 52 {'providerTimeout'} 53 {'providerUnavailable'} default {'notAttempted'}
    }
}

function Invoke-RdpLaunch($Config,$Identity,$Inbox,[string]$Id,[string]$Paths,[string]$LaunchId,[switch]$ForegroundLast) {
    $plan=Get-RdpLaunchPlan $Config $Identity $Inbox $Id $Paths
    $plan | Add-Member NoteProperty foregroundLast $ForegroundLast.IsPresent
    $exitOnly=@($plan.cleanupTargets | Where-Object { $_.path -cnotin $plan.targets.path })
    $prefix=Join-Path $Inbox "$Id.launch"
    if (!$LaunchId) {
        $ticket=[pscustomobject]@{plan=$plan;expires=[DateTime]::UtcNow.AddMinutes(5).Ticks}
        $key=Get-RdpIntent @($ticket)
        Write-RdpJson "$prefix.$key.json" $ticket
        return [pscustomobject]@{id=$Id;state='awaitingLaunchChoice';session=$plan.session;targets=$plan.targets;cleanupOnly=$exitOnly;foregroundLast=$plan.foregroundLast
            launchId=$key;expiresAt=[DateTime]::new($ticket.expires,[DateTimeKind]::Utc).ToString('o')}
    }
    if ($LaunchId -cnotmatch '\A[0-9A-F]{64}\z') { throw 'Invalid launch digest.' }
    $ticket=Read-RdpJson "$prefix.$LaunchId.json"
    $now=[DateTime]::UtcNow.Ticks
    if ($ticket.expires -le $now -or $ticket.expires -gt ($now+3000000000L) -or
        (Get-RdpIntent @([pscustomobject]@{plan=$plan;expires=$ticket.expires})) -cne $LaunchId) {
        throw 'Launch choice expired or its binding changed.'
    }
    # A failed, declined or timed out attempt consumes the job as well.
    $claim=[IO.File]::Open("$prefix.claim",'CreateNew','ReadWrite','None')
    $dir=Join-Path $Inbox ('launch-'+[guid]::NewGuid().ToString('N'))
    $helper=Join-Path $dir 'RdpLaunch.exe'
    $record=[pscustomobject]@{id=$Id;launchId=$LaunchId;session=$plan.session;state='launchFailed';code=$null
        launchImages=@($plan.targets.image);cleanupOnlyImages=@($exitOnly.image)}
    try {
        [void][IO.Directory]::CreateDirectory($dir)
        $plan | Add-Member NoteProperty issued ([DateTime]::UtcNow.Ticks)
        $payload=[Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($plan|ConvertTo-Json -Depth 6 -Compress)))
        New-RdpDesktopBinary $helper -LaunchPlan $payload
        $pin=[IO.File]::Open($helper,'Open','Read','Read')
        try {
            if ([IO.File]::Exists("$Inbox\$Id.cancel") -or [IO.File]::Exists("$($plan.folder)\result.json") -or
                [DateTime]::UtcNow.Ticks -ge $ticket.expires) { throw 'Launch request no longer active.' }
            $record.code=Invoke-RdpLaunchUac $helper
            $record.state=Get-RdpLaunchCode $record.code
            if ($plan.foregroundLast) {
                $record | Add-Member NoteProperty foreground (Get-RdpFocusResult $record.code)
                $record | Add-Member NoteProperty foregroundImage $plan.targets[-1].image
                if ($record.code -in 10,11) { $record.state='started'; $record.code=0 }
                elseif ($record.code -in 49,50,51,52,53) { $record.state='foregroundUnconfirmed' }
            }
        } finally { $pin.Dispose() }
    } finally {
        $claim.Dispose()
        Write-RdpJson "$prefix.result.json" $record
        if ([IO.File]::Exists($helper)) { [IO.File]::Delete($helper) }
        if ([IO.Directory]::Exists($dir)) { [IO.Directory]::Delete($dir,$false) }
    }
    return $record
}

function Get-RdpTask($Config,[string]$Root=$PSScriptRoot) {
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
        !(Test-RdpWorkerAction $action $Root)) {
        throw 'Registered task does not match the installed least-privilege worker.'
    }
    return $task
}

function Initialize-RdpHost {
    if (!('RdpTest.ChildSession' -as [type])) {
        # Installed commands share the precompiled session code. Only the viewer loads ActiveX.
        if ([IO.File]::Exists("$PSScriptRoot\RdpCore.dll")) {
            . "$PSScriptRoot\Session.ps1"
            Initialize-IsolatedTestSessionApi
            if (!('RdpTest.ChildSession' -as [type])) { throw 'Update the installed core in a new process.' }
        } else {
            Add-Type -Path "$PSScriptRoot\DesktopHost.cs" -ErrorAction Stop
        }
    }
}

function Enter-RdpLifecycle([int]$Milliseconds = 50000,[switch]$QueueOnly) {
    if (!('RdpTest.LifecycleGate' -as [type])) {
        . "$PSScriptRoot\Session.ps1"
        Initialize-IsolatedTestSessionApi
    }
    $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    [RdpTest.LifecycleGate]::Acquire($sid,$QueueOnly.IsPresent,$Milliseconds)
}

function Exit-RdpLifecycle($Gate) {
    if ($Gate) { $Gate.Dispose() }
}

function Get-RdpHostPath($Config, $Identity) {
    Join-Path $Config.stateRoot "desktops\host-$($Identity.Session).json"
}

function Read-RdpHostReceipt([string]$Path) {
    Initialize-RdpHost
    ConvertFrom-RdpJson ([RdpTest.HostReceipt]::Read($Path))
}

function Test-RdpHostSignal($Record) {
    if ($Record.token -cnotmatch '^[a-f0-9]{32}$') { return $false }
    $signal = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting("Local\RdpTestRunner.Stop.$($Record.token)",[ref]$signal)) {
        $signal.Dispose()
        return $true
    }
    return $false
}

# The upgrade preflight also calls Get-RdpLiveHost without loading Session.ps1.
function Get-RdpChildLogonStamp([int]$Session) { [RdpTest.ChildSession]::Logon($Session) }

function Get-RdpLiveHost([string]$Path,$Record) {
    if (!$Record) {
        if (![IO.File]::Exists($Path)) { return }
        $Record = Read-RdpHostReceipt $Path
    }
    # Only a live ready viewer is reusable. Pending logoff is irrevocable.
    if ($Record.state -cne 'ready' -or !(Test-RdpHostSignal $Record)) { return }
    # A v0.3.3 receipt may still be live while an upgrade is waiting.
    if ($null -ne $Record.logonFileTime) {
        try {
            if ($Record.logonFileTime -le 0 -or (Get-RdpChildLogonStamp $Record.session) -ne $Record.logonFileTime) { return }
            if ($Record.connectionFileTime -gt 0) {
                $link=[RdpTest.ChildSession]::Link($Record.session)
                if ($link.State -ne 0 -or $link.Connected -ne $Record.connectionFileTime -or $link.Logon -ne $Record.logonFileTime) { return }
            }
        } catch { return }
    }
    $Record
}

function Get-RdpChildSnapshot {
    Initialize-RdpHost
    $enabled = [RdpTest.ChildSession]::Enabled()
    $id = if ($enabled) { [RdpTest.ChildSession]::Id() } else { -1 }
    $reserved = $id -gt 0 -and !(Get-IsolatedTestSessions | Where-Object Id -eq $id) -and [RdpTest.ChildSession]::Reserved($id)
    [pscustomobject]@{enabled=$enabled;id=$id;reserved=$reserved}
}

function Get-RdpReleaseStatus($Record,$Child) {
    if (!$Record) { return }
    $rechecked = $false
    if ($Record.state -ceq 'releasePending') {
        $rechecked = $true
        try {
            $listed = [bool]@(Get-IsolatedTestSessions | Where-Object Id -eq $Record.session).Count
            $current = if ($listed) { Get-RdpChildLogonStamp $Record.session } else { 0 }
            $id = if ($Child.reserved) { -1 } else { $Child.id }
            $state = [RdpTest.ChildSession]::ReleaseState($Record.session,$Record.logonFileTime,$id,$listed,$current)
        } catch { $state = 'unknown' }
    } elseif ($Record.state -ceq 'released') { $state = 'released' }
    elseif ($Record.state -ceq 'error' -and $Record.releaseFailed) { $state = 'error' }
    else { return }
    # Never rewrite the viewer receipt. It may already describe a new desktop.
    [pscustomobject]@{state=$state;session=$Record.session;requestedUtc=$Record.releaseRequestedUtc;rechecked=$rechecked}
}

function Test-RdpAutoOrigin($Config, $Identity) {
    if ($Identity.Elevated -or $Identity.Session -le 0 -or $Identity.Session -ne (Get-IsolatedConsoleSessionId) -or
        $Identity.UserSid -ne $Config.targetSid -or $Config.submitterSids -notcontains $Identity.UserSid) { return $false }
    $origin = @(Get-IsolatedTestSessions | Where-Object { $_.Id -eq $Identity.Session })
    return ($origin.Count -eq 1 -and !$origin[0].Error -and $origin[0].State -eq 0 -and $origin[0].Protocol -eq 0 -and
        $origin[0].UserSid -eq $Identity.UserSid)
}

# A new same-user login can launch single-instance apps on the console.
# Check only executable names. Never change tasks or forward their command lines.
function Get-RdpLogonProgram($Task, [string]$Sid, [hashtable]$Running) {
    if (!$Task.Enabled) { return }
    $def = $Task.Definition
    if ($def.Principal.LogonType -notin 3,6) { return }
    $applicable = $false
    foreach ($trigger in $def.Triggers) {
        if (!$trigger.Enabled -or $trigger.Type -ne 9) { continue }
        if (!$trigger.UserId -or (Get-RdpSid $trigger.UserId) -eq $Sid) { $applicable = $true; break }
    }
    if (!$applicable) { return }
    foreach ($action in $def.Actions) {
        if ($action.Type -ne 0 -or !$action.Path) { continue }
        $path = [Environment]::ExpandEnvironmentVariables($action.Path).Trim().Trim('"')
        $name = [IO.Path]::GetFileNameWithoutExtension($path)
        if (!$Running.ContainsKey($name)) { continue }
        # IgnoreNew protects only a live task instance. A detached application
        # can still be running after its scheduled launcher has already exited.
        if ($def.Settings.MultipleInstances -eq 2 -and $Task.State -eq 4 -and
            $Task.GetInstances(0).Count -gt 0 -and $Task.State -eq 4) { continue }
        $name
    }
}

# Wallpaper Engine normally registers a direct executable in the user's Run key.
# A per-connection start program is only a request; Explorer may still start it.
function Get-RdpWallpaperConflict([string]$Command, [hashtable]$Running) {
    if (!$Running.ContainsKey('wallpaper64') -and !$Running.ContainsKey('wallpaper32')) { return }
    if ($Command -match '^\s*"?[^"]*\\(wallpaper(?:32|64))\.exe"?(?:\s|$)') { $Matches[1] }
}

function Get-RdpLogonConflicts($Identity) {
    $running = @{}
    foreach ($process in Get-Process) {
        if ($process.SessionId -eq $Identity.Session) { $running[$process.ProcessName] = $true }
    }
    $run = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Microsoft\Windows\CurrentVersion\Run')
    if ($run) {
        try { Get-RdpWallpaperConflict ($run.GetValue('WallpaperEngine')) $running }
        finally { $run.Dispose() }
    }
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $folders = [Collections.Stack]::new()
    $folders.Push($service.GetFolder('\'))
    while ($folders.Count) {
        $folder = $folders.Pop()
        foreach ($task in $folder.GetTasks(1)) { Get-RdpLogonProgram $task $Identity.UserSid $running }
        foreach ($sub in $folder.GetFolders(0)) {
            if ($sub.Path -ne '\Microsoft') { $folders.Push($sub) }
        }
    }
}

# Historical session numbers and PIDs can both be reused. These checks are
# informational only. They must never authorize a release or a new connection.
function Get-RdpReleasedDesktopCheck($Record,$Child,[int]$Origin) {
    $check = [pscustomobject]@{session=$Record.session;sessionMissing=$null;viewerGone=$null;remainingProcesses=$null;verified=$null}
    if ($Record.session -le 0 -or $Record.session -eq $Origin -or $Record.logonFileTime -le 0 -or
        $Record.viewerPid -le 0 -or !$Record.releaseRequestedUtc -or $Record.token -cnotmatch '^[a-f0-9]{32}$') { return $check }
    try {
        $sessions = @(Get-IsolatedTestSessions)
        if (!($sessions.Id -contains $Origin)) { return $check }
        if ($sessions.Id -contains $Record.session) {
            if ((Get-RdpChildLogonStamp $Record.session) -eq $Record.logonFileTime) {
                $check.sessionMissing = $false
                $check.verified = $false
            }
            return $check
        }
        if (!$Child.reserved -and $Child.id -eq $Record.session) { return $check }
        $check.sessionMissing = $true
        $processes = @(Get-Process -ErrorAction Stop)
        if (!$processes.Count -or $processes.SessionId -contains $null) { return $check }
        $viewer = $processes | Where-Object Id -eq $Record.viewerPid
        $gone = !$viewer -or $viewer.SessionId -ne $Origin -or $viewer.ProcessName -ine 'RdpDesktop' -or
            [datetimeoffset]$viewer.StartTime -gt [datetimeoffset]$Record.releaseRequestedUtc
        $count = @($processes | Where-Object SessionId -eq $Record.session).Count
        # Discard a possible match if another login appeared during the scan.
        if ($count -and (Get-IsolatedTestSessions).Id -contains $Record.session) {
            $check.sessionMissing = $null
            return $check
        }
        $check.viewerGone = $gone
        $check.remainingProcesses = $count
        $check.verified = $gone -and !$count
    } catch { # An unavailable snapshot is not a clean desktop.
    }
    $check
}

# A recorded login alone is insufficient. A manual client can reconnect
# and disconnect the very same session without changing its logon time.
# A disconnected child can report protocol 0. Only an active protocol-2
# session can be claimed or dispatched to, before or after reconnection.
function Test-RdpReconnectEvidence($Record,$Identity,$Row,$OriginLogon,$Link) {
    if (!$Record -or $Record.state -cnotin 'ready','error' -or $Record.releaseFailed -or
        $null -ne $Record.releaseRequestedUtc -or $Record.shell -cne 'system' -or
        $Record.token -isnot [string] -or $Record.token -cnotmatch '\A[0-9a-f]{32}\z' -or $Record.token -eq ('0'*32) -or
        $Record.loginOwnerKey -isnot [string] -or $Record.loginOwnerKey -cnotmatch '\A[A-Za-z0-9+/]{43}=\z' -or
        $Identity.Elevated -or $Identity.Session -le 0 -or $Record.origin -ne $Identity.Session -or
        $Record.session -eq $Identity.Session -or $Record.session -ne $Row.Id -or $Row.Error -or
        $Row.State -ne 4 -or !(Test-IsolatedInteger $Row.Protocol) -or $Row.Protocol -notin 0,2 -or !$Row.UserSid -or $Row.UserSid -ne $Identity.UserSid -or
        $Record.originLogon -ne $OriginLogon -or !$Link) { return $false }
    foreach ($number in $Record.origin,$Record.originLogon,$Record.session,$Record.connectionFileTime,
        $Record.logonFileTime,$Record.viewerPid) {
        if (!(Test-IsolatedInteger $number) -or $number -le 0) { return $false }
    }
    $Link.MatchesDisconnect($Record.logonFileTime,$Record.connectionFileTime)
}

function Test-RdpReconnect($Config,$Identity,$Record,$Child) {
    if (!$Record -or !$Child.enabled -or $Child.reserved -or $Child.id -le 0 -or $Child.id -ne $Record.session -or
        $Record.origin -ne $Identity.Session -or $Record.state -cnotin 'ready','error') { return $false }
    try {
        if (!(Test-RdpAutoOrigin $Config $Identity) -or (Test-RdpHostSignal $Record)) { return $false }
        $row=@(Get-IsolatedTestSessions | Where-Object Id -eq $Child.id)
        if ($row.Count -ne 1 -or $row[0].State -ne 4) { return $false }
        if (!(Test-RdpReconnectEvidence $Record $Identity $row[0] (Get-RdpLogonTime $Identity.Session) ([RdpTest.ChildSession]::Link($Child.id)))) { return $false }
        try {
            $viewer=[Diagnostics.Process]::GetProcessById($Record.viewerPid)
            $viewer.Dispose()
            return $false
        } catch [ArgumentException] { return $true }
    } catch { return $false }
}

function Get-RdpDesktopInfo($Config, $Identity) {
    $child = Get-RdpChildSnapshot
    $enabled = $child.enabled
    $id = $child.id
    $path = Get-RdpHostPath $Config $Identity
    $record = if ([IO.File]::Exists($path)) { Read-RdpHostReceipt $path }
    $live = if ($record) { Get-RdpLiveHost $path $record }
    $release = Get-RdpReleaseStatus $record $child
    $reserved = $child.reserved
    $owned = $null -ne $live -and $id -gt 0 -and $live.session -eq $id -and $Config.targetSid -eq $Identity.UserSid
    $reconnect = !$live -and (Test-RdpReconnect $Config $Identity $record $child)
    $vacant = $enabled -and ($id -eq -1 -or $reserved) -and !$live -and
        $release.state -notin 'pending','unknown' -and (Test-RdpAutoOrigin $Config $Identity)
    $conflicts = @(if ($vacant) { Get-RdpLogonConflicts $Identity | Sort-Object -Unique })
    # A broken next-login policy must not block status or release of a live desktop.
    $configured = $null
    $idleError = $null
    try { $configured = [RdpTest.DesktopIdle]::Read($PSScriptRoot) }
    catch { $idleError = $_.Exception.GetBaseException().Message }
    $cleanup = if ($release.state -ceq 'released') { Get-RdpReleasedDesktopCheck $record $child $Identity.Session }
    $lifecycle = if ($owned) { 'managed' }
        elseif ($reconnect) { 'disconnected' }
        elseif ($release.state -ceq 'pending' -and ($id -le 0 -or $reserved -or $id -eq $record.session)) { 'releasing' }
        elseif ($id -gt 0 -and !$reserved -and $release.state -cne 'unknown' -and $cleanup.sessionMissing -ne $false) { 'external' }
        elseif ($cleanup.verified) { 'released' }
        elseif ($cleanup.verified -eq $false) { 'releasing' }
        elseif (!$record) { 'idle' }
        else { 'unknown' }
    [pscustomobject]@{enabled=$enabled; originSessionId=$Identity.Session; childSessionId=$id; reserved=$reserved; managed=$owned
        lifecycle=$lifecycle; cleanup=$cleanup; canReconnect=$reconnect
        recoveries=$(if ($owned -or $reconnect) { [int]$record.recoveries })
        viewerPid=$(if ($owned) { $live.viewerPid } else { $null }); shell=$(if ($owned) { $live.shell } else { $null })
        idleSeconds=$(if ($owned) { $live.idleSeconds } else { $null }); logonConflicts=$conflicts
        configuredIdleSeconds=$configured; idleConfigError=$idleError; release=$release
        diagnostics=$(if ($owned) { $live | Select-Object shellEvidence,shellRequested,initialProgram,loginMs,shellWaitMs,persistentCacheBefore,persistentCache,frameBufferRequested } else { $null })
        canCreate=($vacant -and !$conflicts.Count -and !$idleError)}
}

function Start-RdpPrivateViewer($Config, $Identity, [switch]$Check, [string]$CheckRoot, [int]$RestoreSession=0) {
    Initialize-RdpHost
    $nonce = [guid]::NewGuid().ToString('N')
    $path = if ($Check) { Join-Path ([IO.Path]::GetTempPath()) "$nonce.check" } else { Get-RdpHostPath $Config $Identity }
    $binaryRoot = if ($Check -and $CheckRoot) { $CheckRoot } else { $PSScriptRoot }
    if ($RestoreSession) {
        $previous=Read-RdpHostReceipt $path
        if ($Check -or $previous.session -ne $RestoreSession -or
            !(Test-RdpReconnect $Config $Identity $previous (Get-RdpChildSnapshot)) -or
            (Test-RdpTaskBusy (Get-RdpTask $Config))) {
            throw 'Managed connection changed or worker busy. No recovery attempted.'
        }
        $process=[RdpTest.PrivateViewer]::new($binaryRoot,$nonce,$false,$previous.token)
    } else { $process = [RdpTest.PrivateViewer]::new($binaryRoot, $nonce, $Check.IsPresent) }
    try {
        $timer = [Diagnostics.Stopwatch]::StartNew()
        while ($timer.Elapsed.TotalSeconds -lt 45) {
            $ended = $process.Exited
            if ([IO.File]::Exists($path)) {
                $state = Read-RdpHostReceipt $path
                if ($state.token -ceq $nonce) {
                    if ($state.state -ceq 'error') { throw "Private viewer failed: $($state.error)" }
                    if ($Check -and $state.state -ceq 'checked' -and $ended) { return $state }
                    if (!$Check -and $state.state -ceq 'ready' -and !$ended) {
                        $live = Get-RdpLiveHost $path
                        if ($live -and $live.token -ceq $nonce) {
                            if ($RestoreSession -and ($live.session -ne $previous.session -or
                                $live.logonFileTime -ne $previous.logonFileTime -or $live.connectionFileTime -le $previous.connectionFileTime -or
                                $live.recoveries -ne (1+$previous.recoveries))) { throw 'Restored desktop binding changed.' }
                            return $live
                        }
                    }
                }
            }
            if ($ended -and $RestoreSession) { throw 'Could not verify original child connection. No fallback login or logoff requested.' }
            if ($ended) { throw 'Private viewer exited before connection. Check the Windows .NET Framework and RDP control.' }
            Start-Sleep -Milliseconds 150
        }
        throw 'Timeout starting the private RDP viewer. No tests were dispatched.'
    } finally {
        $process.Dispose()
        if ($Check -and [IO.File]::Exists($path)) { [IO.File]::Delete($path) }
    }
}

function Get-RdpSubmissionTarget($Config,$Identity,$Selection,[bool]$ExistingOnly,[bool]$ManagedOnly=$false,$Lease=$null) {
    $automatic = !$ExistingOnly -and $Selection.SessionId -eq -1
    try { Resolve-RdpSubmissionTarget $Config $Identity $Selection $ExistingOnly $ManagedOnly $Lease }
    catch {
        if ($automatic) { Set-RdpDesktopBlocker $_.Exception $Config $Identity }
        throw
    }
}

function Resolve-RdpSubmissionTarget($Config,$Identity,$Selection,$ExistingOnly,$ManagedOnly,$Lease) {
    $rows = @(Get-IsolatedTestSessions)
    # Never replace an ambiguous, explicitly selected or unverifiable desktop.
    $candidates = @(ConvertTo-RdpSessionRows $rows)
    $present = [RdpTest.SessionSelector]::HasDesktop($candidates, $Identity.Session, $Config.targetSid)
    $info = $null
    if ($ManagedOnly) {
        if ($ExistingOnly -or $Selection.SessionId -ne -1) { throw 'Invalid managed desktop selection.' }
        $info = Get-RdpDesktopInfo $Config $Identity
        if ($info.managed) {
            $Selection.SessionId = $info.childSessionId
        } elseif ($present -or $Identity.UserSid -ne $Config.targetSid) {
            throw 'Managed test desktop unavailable. Existing RDP sessions were left untouched.'
        }
    }
    if (!$ExistingOnly -and $Selection.SessionId -eq -1 -and !$present -and $Identity.UserSid -eq $Config.targetSid) {
        if (!$info) { $info = Get-RdpDesktopInfo $Config $Identity }
        if ($info.logonConflicts.Count) {
            throw "New login blocked to protect the console. Potential startup conflicts: $($info.logonConflicts -join ', '). Use a dedicated existing test desktop."
        }
        if ($info.idleConfigError) { throw $info.idleConfigError }
        if (!$info.canCreate -and !$info.canReconnect) {
            if ($info.release.state -in 'pending','unknown') { throw 'Windows logoff is not confirmed. Check desktop before submitting again.' }
            throw "No safe automatic desktop (enabled=$($info.enabled), child=$($info.childSessionId)). Use an active independent RDP or check child-session support and the console identity."
        }
        if ($Config.stateRoot -and [IO.File]::Exists((Join-Path $Config.stateRoot "inbox\$($Identity.UserSid)\queue.pause.json"))) {
            throw 'Queue paused. Resume the queue before creating a new test desktop.'
        }
        $restore=@{}
        if ($info.canReconnect) { $restore.RestoreSession=$info.childSessionId }
        if ($Lease) {
            $connection=@{}
            $Lease.DuringConnection({ $connection.host=Start-RdpPrivateViewer $Config $Identity @restore })
            $made=$connection.host
            if (!$made -or $made.session -le 0) { throw 'No desktop after connection.' }
        } else {
            # Older callers already hold both locks and pass no lease.
            $made=Start-RdpPrivateViewer $Config $Identity @restore
        }
        $Selection.SessionId = $made.session
        $Selection.ConsoleSessionId = Get-IsolatedConsoleSessionId
        $rows = @(Get-IsolatedTestSessions)
    }
    if ($ManagedOnly) {
        $info = Get-RdpDesktopInfo $Config $Identity
        if (!$info.managed -or $info.childSessionId -ne $Selection.SessionId) { throw 'Managed desktop ownership changed.' }
    }
    $target = Select-IsolatedTestSession -Sessions $rows -User $Config.targetSid @Selection
    # A still-active row during a slow logoff must not be used as an external desktop.
    if ($Config.stateRoot) {
        $path = Get-RdpHostPath $Config $Identity
        if ([IO.File]::Exists($path)) {
            $record = Read-RdpHostReceipt $path
            if ($record.state -ceq 'releasePending' -and $record.session -eq $target.Id -and
                (Get-RdpReleaseStatus $record @{id=$target.Id}).state -cne 'replaced') {
                throw 'The selected desktop is logging off. Check desktop before submitting again.'
            }
        }
    }
    $target
}

function Test-RdpTaskBusy($Task) {
    $Task.State -in 2,4 -or $Task.GetInstances(0).Count -ne 0
}

function Get-RdpReleaseReply($Record) {
    $release = Get-RdpReleaseStatus $Record (Get-RdpChildSnapshot)
    if ($release.state -ceq 'released') { return [pscustomobject]@{released=$true;session=$Record.session} }
    $reason = if ($release.state -ceq 'replaced') { 'sessionChanged' } else { 'releasePending' }
    [pscustomobject]@{released=$false;reason=$reason;session=$Record.session;release=$release}
}

function Stop-RdpManagedDesktop($Config,$Identity,$Task) {
    $path = Get-RdpHostPath $Config $Identity
    $gate = Enter-RdpLifecycle
    try {
        $record = if ([IO.File]::Exists($path)) { Read-RdpHostReceipt $path }
        if ($record.state -ceq 'releasePending') { return Get-RdpReleaseReply $record }
        $live = if ($record) { Get-RdpLiveHost $path $record }
        if (!$live) { return [pscustomobject]@{released=$false;reason='unmanaged'} }
        if (!(Get-RdpDesktopInfo $Config $Identity).managed) { throw 'Child ownership changed. Refusing release.' }
        $inbox=Join-Path $Config.stateRoot "inbox\$($Identity.UserSid)"
        if ((Test-RdpTaskBusy $Task) -or ([IO.Directory]::Exists($inbox) -and @(Get-RdpTurns $Config $Identity $inbox).Count)) {
            throw 'Desktop is busy. No release requested.'
        }
        $stop = [Threading.EventWaitHandle]::OpenExisting("Local\RdpTestRunner.Stop.$($live.token)")
        try { $null = $stop.Set() } finally { $stop.Dispose() }
    } finally { Exit-RdpLifecycle $gate }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        Start-Sleep -Milliseconds 200
        $last = Read-RdpHostReceipt $path
        if ($last.token -cne $live.token) { throw 'Desktop owner changed during release.' }
        if ($last.state -eq 'released') { return [pscustomobject]@{released=$true;session=$live.session} }
        if ($last.state -ceq 'releasePending' -and !(Test-RdpHostSignal $last)) { return Get-RdpReleaseReply $last }
        if ($last.state -eq 'error') { throw $last.error }
    } while ($timer.Elapsed.TotalSeconds -lt 25)
    if ($last.state -ceq 'releasePending') { return Get-RdpReleaseReply $last }
    throw 'Release not confirmed. Check desktop and sessions before retrying.'
}
