# Called by Worker.ps1 after loading the installed configuration.
function Find-RdpSubmission {
    param($Config, [string]$JobId)
    if ($JobId -cnotmatch '\A[0-9a-f]{32}\z' -or $JobId -eq [guid]::Empty.ToString('N')) {
        throw 'Expected a non-empty job nonce in canonical form.'
    }
    $matchesFound = @(foreach ($sid in $Config.submitterSids) {
        if (!(Test-IsolatedSessionSid $sid)) { throw 'Invalid submitter SID in the installation.' }
        $directory = Join-Path $Config.stateRoot "inbox\$sid"
        $path = Join-Path $directory "$JobId.json"
        if ([IO.File]::Exists($path)) {
            foreach ($item in @($directory, $path)) {
                if ([IO.File]::GetAttributes($item) -band [IO.FileAttributes]::ReparsePoint) {
                    throw 'Submission inboxes and requests must be ordinary local paths.'
                }
            }
            [pscustomobject]@{Sid=$sid; Path=$path; Cancel=(Join-Path $directory "$JobId.cancel")}
        }
    })
    if ($matchesFound.Count -ne 1) { throw "Expected one registered submission for $JobId, found $($matchesFound.Count)." }
    return $matchesFound[0]
}

function Read-RdpSubmission {
    param([string]$Path)
    $stream = [IO.File]::Open($Path, 'Open', 'Read', 'Read')
    try {
        if ($stream.Length -gt 1048576) { throw 'Job request exceeds 1 MiB.' }
        $reader = [IO.StreamReader]::new($stream, [Text.UTF8Encoding]::new($false,$true), $true)
        try { return (ConvertFrom-RdpJson $reader.ReadToEnd()) }
        catch { throw 'Request body must be a valid UTF-8 JSON object.' }
        finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
}

function Enter-RdpDesktop {
    param([string]$StateRoot, [int]$SessionId)
    # Local coordinates with older workers. Global also protects the parent-side idle release.
    $created = $false
    $globalGuard = $null
    $guard = [Threading.EventWaitHandle]::new($false, 'ManualReset', "Local\RdpTestRunner.Desktop.$SessionId", [ref]$created)
    try {
        if (!$created) { return $null }
        $globalGuard = [Threading.EventWaitHandle]::new($false, 'ManualReset', "Global\RdpTestRunner.Desktop.$SessionId", [ref]$created)
        if (!$created) { return $null }
        # Retain the per-installation lease file for overlap history and recovery.
        $path = Join-Path $StateRoot "desktops\$SessionId.lock"
        try { $stream = [IO.File]::Open($path, 'OpenOrCreate', 'ReadWrite', 'None') }
        catch [IO.IOException] {
            if (($_.Exception.HResult -band 65535) -in @(32,33)) { return $null }
            throw
        }
        $lease = [pscustomobject]@{Stream=$stream; Guard=$guard; GlobalGuard=$globalGuard}
        $lease | Add-Member -MemberType ScriptMethod -Name Dispose -Value {
            try { $this.Stream.Dispose() } finally { $this.Guard.Dispose(); $this.GlobalGuard.Dispose() }
        }
        $guard = $globalGuard = $null
        return $lease
    } finally {
        if ($guard) { $guard.Dispose() }
        if ($globalGuard) { $globalGuard.Dispose() }
    }
}

function ConvertTo-RdpTime($Value) {
    if ($Value -is [DateTimeOffset]) { return $Value }
    if ($Value -is [DateTime]) { return [DateTimeOffset]$Value }
    $time = [DateTimeOffset]::MinValue
    if ($Value -isnot [string] -or ![DateTimeOffset]::TryParseExact($Value, 'o',
        [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref]$time)) {
        throw 'Expected a round-trip timestamp in the job record.'
    }
    return $time
}

function Get-RdpDesktopOccupant($Lock) {
    if ($Lock.Length -ne 32) { return }
    $bytes = [byte[]]::new(32)
    $Lock.Position = 0
    if ($Lock.Read($bytes,0,32) -ne 32) { return }
    $previous = [Text.Encoding]::ASCII.GetString($bytes)
    if ($previous -cmatch '\A[0-9a-f]{32}\z') { return $previous }
}

function Test-RdpDesktopOverlap($Lock, $Config, $Identity, [DateTimeOffset]$RequestedAt) {
    $previous = Get-RdpDesktopOccupant $Lock
    if (!$previous) { return $false }
    $dir = Join-Path $Config.stateRoot "jobs\$previous"
    $path = Join-Path $dir 'result.json'
    $startPath = Join-Path $dir 'started.json'
    if (![IO.File]::Exists($path) -and [IO.File]::Exists($startPath)) {
        # Holding the desktop lock proves that the previous owner has released it.
        # Rebuild from the protected start, never from a submitter's recovered receipt.
        try {
            $started = Read-RdpJson $startPath
            $submission = Find-RdpSubmission $Config $previous
            $request = Read-RdpSubmission $submission.Path
            Assert-RdpBinding $request $previous $Identity $submission.Sid
            Assert-RdpRecordBinding $started $request $submission.Sid
            if ($started.state -cne 'running' -or $null -ne $started.exitCode) { throw 'Invalid start record.' }
            if (Test-RdpClaimReleased $dir) {
                $observed = New-RdpObservedFailure $started $dir 'worker-lock' $null
                $null = Publish-RdpObservation $path $observed
            }
        } catch {
            Write-Warning "Could not reconcile previous job $previous on this idle desktop: $($_.Exception.Message)"
        }
    }
    if (![IO.File]::Exists($path)) { return $false }
    $result = Read-RdpJson $path
    if ($result.id -cne $previous -or $result.session -ne $Identity.Session) { throw 'Previous desktop receipt has a different identity.' }
    if ($result.finishTimeSource -ceq 'observation') { return $false }
    $finished = ConvertTo-RdpTime $result.finished
    $started = ConvertTo-RdpTime $result.started
    # A wall clock adjustment must not reserve a presently idle desktop into the future.
    return ($started -le $finished -and $finished -le [DateTimeOffset]::UtcNow -and $RequestedAt -lt $finished)
}

function Set-RdpDesktopOccupant($Lock, [string]$JobId) {
    $bytes = [Text.Encoding]::ASCII.GetBytes($JobId)
    $Lock.SetLength(0)
    $Lock.Position = 0
    $Lock.Write($bytes,0,$bytes.Length)
    $Lock.Flush($true)
}

function Initialize-RdpGroupDeadline($Context) {
    $r=$Context.Request
    if (!$r.PSObject.Properties['groupId'] -and !$r.PSObject.Properties['groupDeadlineUtc']) { return }
    if ($r.groupId -isnot [string] -or $r.groupId -cnotmatch '\A[0-9a-f]{32}\z' -or
        $r.groupId -ceq $r.id -or $r.groupId -ceq ('0'*32) -or $r.mode -cnotin 'run','probe' -or
        $r.managed -isnot [bool] -or !$r.managed -or $r.interactive -or $r.allowCurrent -or
        ($r.mode -ceq 'run' -and !$r.requireAutoApproval)) { throw 'Invalid group binding.' }
    $deadline=ConvertTo-RdpTime $r.groupDeadlineUtc
    $elapsed=[Diagnostics.Stopwatch]::StartNew()
    $limit=($deadline-[DateTimeOffset]::UtcNow).TotalSeconds
    if ($limit -gt 1800) { throw 'Invalid group budget.' }
    $Context.Result.groupId=$r.groupId
    $Context.Result.groupDeadlineUtc=$deadline.ToString('o')
    # A suite's own timer restarts after preflight. The group clock must not.
    $Context | Add-Member NoteProperty GroupBudget @{deadline=$deadline;limit=$limit;clock=$elapsed}
}

function Assert-RdpRunPending {
    param($Context)
    if ([IO.File]::Exists($Context.Cancel)) {
        $Context.Result.state = 'cancelled'
        $Context.Result.exitCode = 125
        $Context.Result.reason = 'userCancelled'
        throw 'Cancellation requested.'
    }
    if ($Context.GroupBudget -and ($Context.GroupBudget.clock.Elapsed.TotalSeconds -ge $Context.GroupBudget.limit -or
        [DateTimeOffset]::UtcNow -ge $Context.GroupBudget.deadline)) {
        $Context.Result.state = 'timedOut'
        $Context.Result.exitCode = 124
        $Context.Result.reason = 'groupTimeout'
        throw 'The group reached its execution deadline.'
    }
    if ($Context.Clock.Elapsed.TotalSeconds -ge $Context.Seconds) {
        $Context.Result.state = 'timedOut'
        $Context.Result.exitCode = 124
        $Context.Result.reason = 'runtimeTimeout'
        throw "Job exceeded its $($Context.Seconds) second runtime limit."
    }
}

function Wait-RdpInitialDesktop($Context) {
    # Windows can report an authenticated Active session before opening Default.
    # Wait only before the first launch. Binding and WTS checks still run before
    # each child and throughout execution.
    if ($Context.Request.managed -isnot [bool] -or !$Context.Request.managed) { return }
    do {
        Assert-RdpRunPending $Context
        try {
            if ((Get-RdpInputDesktop) -ieq 'Default') { return }
        } catch {
            if ($_.Exception.GetBaseException() -isnot [ComponentModel.Win32Exception]) { throw }
        }
        if ($Context.Clock.Elapsed.TotalSeconds -ge 12) {
            $Context.Result.reason = 'inputDesktopUnavailable'
            throw 'Managed input desktop did not become ready within 12 seconds.'
        }
        Start-Sleep -Milliseconds 150
    } while ($true)
}

function Assert-RdpRunReady($Context) {
    Assert-RdpRunPending $Context
    try { $live = Assert-RdpLiveDesktop $Context.Request $Context.JobId $Context.Identity $Context.SubmitterSid }
    catch {
        $Context.Result.reason = if ($_.Exception.Data['rdpReason']) { $_.Exception.Data['rdpReason'] }
            elseif ($Context.Request.PSObject.Properties['externalLogon']) { 'externalSessionChanged' } else { 'sessionUnavailable' }
        throw
    }
    if ($Context.Request.managed) {
        $Context.Result.reason = 'viewerUnavailable'
        $token = $Context.Request.ownerToken
        $owner = $null
        $name = "Global\RdpTestRunner.Managed.$($Context.Identity.Session).$token"
        if ($token -isnot [string] -or $token -cnotmatch '^[0-9a-f]{32}$' -or
            ![Threading.EventWaitHandle]::TryOpenExisting($name,[ref]$owner)) { throw 'Managed viewer is no longer live.' }
        try { if (!$owner.WaitOne(0)) { throw 'Managed viewer is no longer live.' } }
        finally { $owner.Dispose() }
        $Context.Result.reason = $null
    }
    # WTS and account lookups can outlast the remaining budget.
    Assert-RdpRunPending $Context
    return $live
}

# Only failures of CreateProcess carry this classification. Application exit
# codes (including 740 or 1223) belong to the suite, never to Windows.
function Set-RdpLaunchFailure($Result, [int]$Code) {
    $Result.stage = 'launch'
    $Result.nativeErrorCode = $Code
    $Result.reason = switch ($Code) {
        740  { 'elevationRequired' }
        1223 { 'userCancelled' }
        5    { 'accessDenied' }
        193  { 'invalidExecutable' }
        default { 'launchFailed' }
    }
    if ($Code -eq 1223) { $Result.state = 'cancelled'; $Result.exitCode = 125 }
    if ($Code -eq 740) { $Result.nextAction = 'Separate manual setup from the limited test. Do not retry elevated.' }
}

function Get-RdpVisibleApps($Process, [int]$Session, [long]$Since) {
    foreach ($number in [RdpTest.Activity]::Visible()) {
        if ($number -eq $PID -or $number -eq $Process.RootProcessId) { continue }
        $info = [RdpTest.Activity]::Inspect($number,$Session)
        if ($info[0] -ne 'present' -or [long]$info[1] -lt $Since -or !$Process.IsOutsideJob($number,[long]$info[1])) { continue }
        if (!$info[2] -or $info[2] -in 'conhost.exe','OpenConsole.exe','WindowsTerminal.exe','explorer.exe','RdpCleanup.exe') { continue }
        [pscustomobject]@{pid=$number;created=$info[1];image=$info[2];state='present'
            observedAt=[DateTime]::UtcNow.ToString('o');exitObservedAt=$null}
    }
}

function Update-RdpActivity($Context,$Process,[switch]$Publish,[switch]$Scan) {
    $a = $Context.Result.activity
    if (!$a) { return }
    $changed = $Publish.IsPresent
    try {
        if (!$a.rootExitedAt -and $Process.get_RootExited()) {
            $a.rootExitedAt = $Process.RootTime($true)
            $a.rootExitCode = $Process.get_ExitCode()
            $a.exitSource = if ($a.rootTerminationRequested) { 'runnerTerminationRequested' }
                elseif ($a.rootExitCode -eq -1073741510) { 'controlExitCode' } else { 'processExit' }
            $changed = $true
        }
        if ($Scan -and $a.interactive) {
            foreach ($app in Get-RdpVisibleApps $Process $a.session $Context.Since) {
                if ($a.externalProcesses.created -contains $app.created -and
                    @($a.externalProcesses | Where-Object { $_.pid -eq $app.pid -and $_.created -eq $app.created }).Count) { continue }
                if ($a.externalProcesses.Count -ge 64) { $a.observationError='applicationLimit'; break }
                $a.externalProcesses += $app
                $changed = $true
            }
            foreach ($app in $a.externalProcesses) {
                if ($app.exitObservedAt) { continue }
                $state = Get-RdpAppState $app $a.session
                if ($state -ne $app.state) {
                    $app.state = $state
                    if ($state -in 'exited','replaced') { $app.exitObservedAt = [DateTime]::UtcNow.ToString('o') }
                    $changed = $true
                }
            }
        }
        if ($changed) {
            $a.observedAt = [DateTime]::UtcNow.ToString('o')
            Write-RdpJson $Context.ActivityPath $a -Replace:([IO.File]::Exists($Context.ActivityPath))
            if ($Context.Request.promptForCleanup -and !$Context.Result.cleanupNotice -and
                @($a.externalProcesses | Where-Object state -eq 'present').Count) {
                $Context.Result.cleanupNotice='manualReview'
            }
        }
    } catch {
        # A lost diagnostic must never strand a job or turn a nonzero process exit into success.
        $a.observationError = $_.Exception.GetBaseException().Message
    }
}

function Invoke-RdpObservation($Channel,$Context,$Process,[int]$Command) {
    # This runs only on demand, between the usual live checks. Do not let a
    # disconnected reader or a failed screen query change the job's result.
    $copy = $Context.PSObject.Copy()
    $copy.Result = @{}
    try {
        Assert-RdpAutoApproval $copy
        $null = Assert-RdpRunReady $copy
        if ($Process.get_RootExited()) { throw 'Test ended.' }
        $stamp = [DateTime]::UtcNow.ToString('o')
        $view = $Process.Observe($Command -eq 1)
        $null = Assert-RdpRunReady $copy
        Assert-RdpAutoApproval $copy
        if ($Process.get_RootExited()) { throw 'Test ended.' }
        $Channel.Reply('{"capturedAt":"' + $stamp + '","view":' + $view + '}')
    } catch {
        $Channel.Reply('{}')
    }
}

function Invoke-RdpJobProcess {
    param($Context, [string]$Program, [string[]]$Arguments, [string]$WorkingDirectory,
        [hashtable]$Environment, [string]$Output, [string]$LogDirectory, [string]$ExitCodeField)
    $childEnvironment = $Environment.Clone()
    foreach ($key in $Environment.Keys) {
        $childEnvironment[$key] = $Environment[$key].Replace('{output}', $Output)
    }
    $childEnvironment['RDP_TEST_OUTPUT'] = $Output
    $childEnvironment['RDP_TEST_JOB_ID'] = $Context.JobId
    $childEnvironment['RDP_TEST_SESSION_ID'] = [string]$Context.Identity.Session
    [string[]]$childArguments = @(foreach ($argument in $Arguments) { $argument.Replace('{output}', $Output) })
    if (!('RdpTest.JobProcess' -as [type])) { Add-Type -Path "$PSScriptRoot\JobProcess.cs" -ErrorAction Stop }
    $isTest = $ExitCodeField -eq 'processExitCode'
    if ($isTest -and $Context.Result.interactive) { Initialize-RdpActivity }
    $null = Assert-RdpRunReady $Context
    if ($Context.Request.requireAutoApproval) {
        # Recheck grant revocation immediately before each child, including the desktop probe.
        Assert-RdpAutoApproval $Context
    } elseif ($Context.Request.PSObject.Properties['externalScriptReview']) {
        Assert-RdpWorkerScript $Context $Context.Bound
    }
    if ($isTest -and ($Context.Request.requireAutoApproval -or $Context.Request.externalScriptReview) -and $Context.Bound.IsScript) {
        if (($Context.Request.requireAutoApproval -and $Context.Result.approvalScope -cne 'scriptSnapshot') -or
            $Program -cne $Context.Bound.Executable -or $WorkingDirectory -cne $Context.Bound.WorkingDirectory) {
            throw 'Unbound script invocation.'
        }
        [string[]]$childArguments=@(foreach ($v in (Get-RdpReviewedArguments $Context.Bound)) { $v.Replace('{output}', $Output) })
        # Do not inherit a process-local bootstrap execution policy.
        $childEnvironment['PSExecutionPolicyPreference']=''
    }
    $Context.Result.stage = 'launch'
    try {
        $process = [RdpTest.JobProcess]::Start($Program, $childArguments, $WorkingDirectory, $childEnvironment,
            (Join-Path $LogDirectory 'stdout.txt'), (Join-Path $LogDirectory 'stderr.txt'))
    } catch {
        $failure = $_.Exception.GetBaseException()
        if ($failure.GetType().FullName -ceq 'RdpTest.ProcessLaunchException') {
            Set-RdpLaunchFailure $Context.Result $failure.NativeErrorCode
        } else { $Context.Result.reason = 'processSetupFailed' }
        throw
    }
    $launchGate=$observer=$null
    $Context.Result.stage = if ($ExitCodeField -eq 'probeExitCode') { 'probe' } else { 'test' }
    try {
        if ($isTest) {
            $Context.Result.activity = [ordered]@{
                id=$Context.JobId; session=$Context.Identity.Session; workerPid=$PID; interactive=$Context.Result.interactive
                rootPid=$process.RootProcessId; rootStartedAt=$process.RootTime($false); rootExitedAt=$null
                rootExitCode=$null; exitSource=$null; treeTerminationReason=$null; rootTerminationRequested=$false
                externalProcesses=@(); observationError=$null
            }
            $Context.Since = [DateTime]::Parse($Context.Result.activity.rootStartedAt).ToFileTimeUtc()
            if ($Context.Result.interactive -and $Context.Request.confirmCleanup.targets) {
                $launchGate=Join-Path ([IO.Path]::GetDirectoryName($Context.ActivityPath)) 'launch.open'
                [IO.File]::Open($launchGate,'CreateNew','Write','None').Dispose()
            }
            Update-RdpActivity $Context $process -Publish
            if (Test-RdpObservationScope $Context.Request $Context.Result $Context.Identity.UserSid $Context.Request.originSessionId) {
                try {
                    Initialize-RdpObservation
                    $observer = [RdpTest.Observation]::new($Context.JobId,$Context.Request.originSessionId)
                } catch { $Context.Result.activity.observationError='observationUnavailable' }
            }
        }
        $nextScan = 0
        $unavailable = $null
        # Calling the getter as a method preserves native failures in Windows PowerShell 5.1.
        while ($process.get_ActiveProcesses() -gt 0) {
            try {
                $null = Assert-RdpRunReady $Context
                if ($null -ne $unavailable) {
                    $unavailable = $null
                    $Context.Result.reason = $null
                }
            } catch {
                # A human may briefly switch away from Default. Only tolerate this after
                # launch, on an otherwise valid interactive RDP, within the runtime budget.
                if (!$isTest -or !$Context.Result.interactive -or $Context.Result.reason -ne 'inputDesktopUnavailable') { throw }
                if ($null -eq $unavailable) { $unavailable = $Context.Clock.ElapsedMilliseconds }
                if ($Context.Clock.ElapsedMilliseconds - $unavailable -ge 60000) { throw }
                Start-Sleep -Milliseconds 150
                continue
            }
            if ($isTest) {
                $scan = $Context.Clock.ElapsedMilliseconds -ge $nextScan
                Update-RdpActivity $Context $process -Scan:$scan
                if ($scan) { $nextScan = $Context.Clock.ElapsedMilliseconds + 750 }
                if ($observer) {
                    try {
                        $command = $observer.Poll()
                        if ($command -ge 0) { Invoke-RdpObservation $observer $Context $process $command }
                    } catch {
                        $Context.Result.activity.observationError='observationUnavailable'
                        $observer.Dispose()
                        $observer=$null
                    }
                }
            }
            $remaining = ($Context.Seconds * 1000) - $Context.Clock.ElapsedMilliseconds
            Start-Sleep -Milliseconds ([Math]::Max(1L, [Math]::Min(150L, $remaining)))
        }
        # The last child may have exited between polls.
        Assert-RdpRunPending $Context
    } finally {
        try {
            if ($process.get_ActiveProcesses() -gt 0) {
                if ($isTest -and $Context.Result.activity) {
                    $Context.Result.activity.treeTerminationReason = $Context.Result.reason
                    $Context.Result.activity.rootTerminationRequested = !$process.get_RootExited()
                }
                $process.TerminateAndWait([uint32]$Context.Result.exitCode)
            }
            $Context.Result[$ExitCodeField] = $process.get_ExitCode()
            if ($isTest -and $launchGate) {
                try { Close-RdpLaunchGate $launchGate }
                catch { $Context.Result.activity.observationError='launchGateUnavailable' }
            }
            if ($isTest) { Update-RdpActivity $Context $process -Publish -Scan }
        } finally {
            try { if ($observer) { $observer.Dispose() } }
            finally { $process.Dispose() }
        }
    }
}

function Assert-RdpAutoApproval($Context) {
    $request = $Context.Request
    $Context.Result.autoApproved = $false
    $Context.Result.approvalScope = $null
    if ($request.PSObject.Properties['deploymentId']) {
        $Context.Result.deploymentVerified=$false
        $Context.Result.reason='deploymentChanged'
        Assert-RdpDeploymentBinding $Context.Config $request $Context.Bound
    }
    $Context.Result.reason = 'approvalRequired'
    if ($request.requireAutoApproval -isnot [bool] -or !$request.requireAutoApproval -or
        $request.approvalId -isnot [string] -or $request.approvalId -cnotmatch '\A[0-9a-f]{32}\z' -or
        $request.managed -isnot [bool] -or !$request.managed -or
        $request.interactive -isnot [bool] -or $request.interactive) { throw 'Invalid auto-approval binding.' }
    $check = Get-RdpAutoApproval $Context.Config $request.project $request.suite $Context.SubmitterSid $Context.Bound $Context.Requirements $request.overrides
    if (!$check.approved -or $check.grantId -cne $request.approvalId) { throw 'Auto-approval unavailable, revoked or changed.' }
    $Context.Result.reason = $null
    $Context.Result.autoApproved = $true
    $Context.Result.approvalScope = $check.scope
    if ($request.PSObject.Properties['deploymentId']) { $Context.Result.deploymentVerified=$true }
}

function Assert-RdpWorkerScript($Context,$Suite) {
    try { Assert-RdpExternalScript $Context.Config $Context.Request $Context.SubmitterSid $Suite }
    catch { $Context.Result.scriptReviewed=$false; $Context.Result.reason='scriptReviewChanged'; throw }
    if ($Context.Request.externalScriptReview) {
        $Context.Bound=$Suite
        $Context.Result.scriptReviewed=$true
    }
}

function Resolve-RdpBoundSuite {
    param($Context, $Config)
    $request = $Context.Request
    $staged=$request.PSObject.Properties['deploymentId']
    if ($staged) {
        # A probe may have run between checks. Re-establish the full binding.
        $Context.Result.deploymentVerified=$false
        $Context.Result.reason='deploymentChanged'
    }
    $suite = Resolve-RdpSuite -Config $Config -Project $request.project -Suite $request.suite -SubmitterSid $Context.SubmitterSid -Overrides $request.overrides
    if ($request.PSObject.Properties['externalLogon'] -and !(Test-RdpExternalRegistration $request $suite)) {
        $Context.Result.reason='externalRegistrationChanged'
        throw 'The external test registration changed before execution.'
    }
    if ($suite.Snapshot -cne $request.snapshot) { throw 'The installed snapshot differs from the submitted snapshot. Submit a new job.' }
    Assert-RdpWorkerScript $Context $suite
    $requirements = Get-RdpRequirements $suite
    if ($requirements.requiresAdministrator) {
        $Context.Result.reason = 'elevationRequired'
        throw 'The registered test needs administrator privileges. The worker never elevates.'
    }
    if (($requirements.requiresInteraction -or $request.interactive) -and
        ($request.managed -isnot [bool] -or $request.managed -or $request.interactive -isnot [bool] -or !$request.interactive)) {
        $Context.Result.reason = 'interactiveRequired'
        throw 'The test requires a dedicated external interactive session.'
    }
    if ($request.PSObject.Properties['highLoadApps']) {
        Assert-RdpHighLoadApps $request.highLoadApps
        if (!$Context.Result.interactive) { throw 'High-load handoff requires an interactive run.' }
    }
    $Context.Result.highLoadApps=@(@($suite.HighLoadApps)+@($request.highLoadApps) | Where-Object { $_ } | Sort-Object -Unique)
    if ($request.requireAutoApproval -or $null -ne $request.approvalId) {
        $Context.Bound = $suite
        $Context.Requirements = $requirements
        Assert-RdpAutoApproval $Context
    }
    if ($request.confirmCleanup) {
        $companion=$suite.CleanupTarget
        if ($request.confirmCleanup.PSObject.Properties['targets']) {
            Assert-RdpRunTargets $suite $request.confirmCleanup
        } elseif (!$requirements.requiresInteraction -or !$companion -or
            $companion.image -cne $request.confirmCleanup.image -or
            $companion.registration -cne $request.confirmCleanup.registration) {
            throw 'Companion registration has changed. Use manual review.'
        }
        $Context.Bound=$suite
        $Context.Result.confirmCleanup=$request.confirmCleanup
    }
    return $suite
}

function Close-RdpLaunchGate([string]$Path) {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while ($true) {
        try { [IO.File]::Delete($Path); return }
        catch [IO.IOException] {
            if (($_.Exception.HResult -band 65535) -notin 32,33 -or $clock.ElapsedMilliseconds -ge 3000) { throw }
            Start-Sleep -Milliseconds 50
        }
    }
}

# A large app can still be loading without a visible window at test exit.
# Track it only for handoff, never as an inferred cleanup grant.
function Get-RdpLaunchingApps($Result,$Targets,[long]$Until) {
    $since=([DateTimeOffset]::Parse($Result.activity.rootStartedAt)).ToFileTime()
    foreach ($item in $Targets) {
        foreach ($p in [Diagnostics.Process]::GetProcessesByName([IO.Path]::GetFileNameWithoutExtension($item.image))) {
            try {
                if ($p.SessionId -ne $Result.session) { continue }
                $info=[RdpTest.Activity]::Inspect($p.Id,$Result.session)
                if ($info[0] -eq 'unknown') { throw 'Unknown launch instance.' }
                if ($info[0] -ne 'present' -or [long]$info[1] -lt $since -or [long]$info[1] -gt $Until -or
                    ![RdpTest.Activity]::MatchesImage($p.Id,$Result.session,$info[1],$item.path)) { continue }
                [pscustomobject]@{pid=$p.Id;created=$info[1];image=$item.image;state='present'}
            } finally { $p.Dispose() }
        }
    }
}

function Get-RdpFullscreenPids { [RdpTest.Activity]::Fullscreen() }

# No authority to stop anything. Limit this to external instances observed
# since this interactive run began, even on cancellation or test failure.
function Set-RdpHandoffGuard($Result,[switch]$LaunchAttempted) {
    $a=$Result.activity
    if (!$a.interactive -or $a.id -cne $Result.id -or $a.session -ne $Result.session) { return }
    $live=@($a.externalProcesses | Where-Object state -notin 'replaced','exited')
    # An external launcher can start a heavy child just before the suite
    # exits. The window scan can miss it. Require an exact declared path,
    # the test session and a creation time within this run. Do not add
    # these guard-only matches to the activity or exit offer.
    $targets=$Result.confirmCleanup.targets
    $until=[long]::MaxValue
    if (!$LaunchAttempted -and $targets) {
        $targets=@($targets | Where-Object { $_.image -in $Result.highLoadApps })
        if ($targets.Count -and $a.rootExitedAt) { $until=([DateTimeOffset]::Parse($a.rootExitedAt)).ToFileTime() }
    }
    if ($targets) {
        foreach ($app in Get-RdpLaunchingApps $Result $targets $until) {
            if (!@($live | Where-Object { $_.pid -eq $app.pid -and $_.created -ceq $app.created }).Count) { $live+=$app }
        }
    }
    if (!$live.Count -and !$a.observationError) { return }
    $full=@(Get-RdpFullscreenPids)
    $rows=@(foreach ($app in $live) {
        $heavy=$app.image -in $Result.highLoadApps
        $covers=$app.pid -in $full
        if (!$heavy -and !$covers) { continue }
        $row=[ordered]@{pid=$app.pid;created=$app.created;image=$app.image;fullscreen=$covers;highLoad=$heavy}
        $p=$null
        try {
            $p=[Diagnostics.Process]::GetProcessById($app.pid)
            if ($p.SessionId -eq $a.session -and $p.StartTime.ToFileTimeUtc().ToString() -ceq $app.created) {
                $row.workingSetBytes=$p.WorkingSet64
                $row.cpuSeconds=[math]::Round($p.TotalProcessorTime.TotalSeconds,2)
            }
        } catch { $row.sampleUnavailable=$true }
        finally { if ($p) { $p.Dispose() } }
        [pscustomobject]$row
    })
    if ($rows.Count -or $a.observationError) {
        $Result.handoffGuard=[ordered]@{instances=$rows;observationError=$a.observationError}
    }
}

function New-RdpExitOffer($Context) {
    # Return a choice on the test result without starting a helper or prompting.
    $result=$Context.Result
    $a=$result.activity
    $review=[ordered]@{state='manualReview';image=$result.confirmCleanup.image}
    if (!(Test-RdpReviewableResult $result)) { $review.state='skipped'; return $review }
    if (!$a -or $a.observationError -or !$a.rootExitedAt -or $a.rootTerminationRequested -or
        $a.treeTerminationReason -or $a.rootExitCode -ne $result.processExitCode) { return $review }
    $live=@($a.externalProcesses | Where-Object state -notin 'exited','replaced')
    $targets=$result.confirmCleanup.targets
    if ($targets) {
        # Ignore other applications; never drop an ambiguous member of a selected image.
        $live=@($live | Where-Object image -in $targets.image)
    } else { $targets=@($Context.Bound.CleanupTarget) }
    if (!$live.Count) { $review.state='nothingToClose'; return $review }
    if ($live.Count -gt 16 -or @($live | Where-Object { $_.state -cne 'present' -or $_.image -cnotin $targets.image }).Count -or
        @($targets | Where-Object { $_.image -cnotin $live.image }).Count -or
        @($a.externalProcesses | Where-Object image -in $targets.image).Count -ne $live.Count) { return $review }
    if (!$result.interactive -or $result.managed -or $Context.Identity.Elevated -or
        $Context.Identity.Session -ne [Diagnostics.Process]::GetCurrentProcess().SessionId -or
        $Context.SubmitterSid -ne $Context.Identity.UserSid) { return $review }
    $null=Assert-RdpLiveDesktop $Context.Request $Context.JobId $Context.Identity $Context.SubmitterSid
    foreach ($target in $targets) {
        if (!$target.path -or (Get-RdpFileDigest $target.path) -cne $target.sha256) { return $review }
    }
    $visible=[RdpTest.Activity]::Visible()
    $last=4
    $instances=@()
    foreach ($app in $live | Sort-Object pid) {
        $target=$targets | Where-Object image -ceq $app.image
        if (!$target -or !$app.observedAt -or [DateTimeOffset]::Parse($app.observedAt) -gt [DateTimeOffset]::Parse($a.rootExitedAt) -or
            $app.pid -le $last -or $visible -notcontains $app.pid -or
            ![RdpTest.Activity]::MatchesImage($app.pid,$a.session,$app.created,$target.path) -or
            [RdpTest.Activity]::Approved($a.id,$a.session,$app.pid,$app.created)) { return $review }
        $last=$app.pid
        $instances+=[pscustomobject]@{pid=$app.pid;created=$app.created;image=$app.image;state='present'}
    }
    if ($instances.Count -eq 1) {
        $review.pid=$instances[0].pid
        $review.created=$instances[0].created
    } else {
        $review.instances=$instances
        $review.batchId=[guid]::NewGuid().ToString('N')
    }
    $review.state='awaitingChoice'
    if ($Context.Request.trackDelivery) { $review.trackDelivery=$true }
    $review.offerId=[guid]::NewGuid().ToString('N')
    $review.logon=[string][RdpTest.TestSessionApi]::LogonTime($a.session)
    $review.offeredAt=[DateTime]::UtcNow.ToString('o')
    $review.uacRequested=$false
    return $review
}

function Get-RdpReviewOutcome([int]$Code,[TimeSpan]$Age) {
    switch ($Code) {
        0 { 'exited' }
        1223 { 'declined' }
        3 { 'expired' }
        4 { 'unconfirmed' }
        6 { 'expired' }
        7 { 'unavailable' }
        5 {
            # Consent may return after the helper's 60-second claim expired.
            # Never suggest another attempt for the same late selection.
            if ($Age.TotalSeconds -ge 60) { 'expired' } else { 'manualReview' }
        }
        default { 'unavailable' }
    }
}

# The elevated helper returns zero on full success or a tagged 16-bit
# completion mask on partial failure. No elevated file output or IPC service.
function Set-RdpInstanceOutcomes($Review,$Offer,[int]$Session) {
    $instances=@(Get-RdpExitInstances $Offer)
    $bits=0
    if ($Review.state -eq 'exited') { $bits=(1 -shl $instances.Count)-1 }
    elseif ($instances.Count -gt 1 -and $Review.helperExitCode -gt 65536 -and
        $Review.helperExitCode -lt (65536+(1 -shl $instances.Count)-1)) {
        $bits=$Review.helperExitCode -band 65535
        $Review.state='partial'
    }
    $confirmed=0
    $outcomes=@(for ($i=0;$i -lt $instances.Count;$i++) {
        $x=$instances[$i]
        $state=$Review.state
        if ($bits -band (1 -shl $i)) {
            $state='unconfirmed'
            if ((Get-RdpAppState $x $Session) -in 'exited','replaced') { $state='exited';$confirmed++ }
        } elseif ($state -eq 'partial') { $state='unconfirmed' }
        [pscustomobject]@{pid=$x.pid;created=$x.created;image=$x.image;state=$state}
    })
    if ($bits -and $confirmed -ne $instances.Count) {
        $Review.state=if ($confirmed) { 'partial' } else { 'unconfirmed' }
    }
    if ($instances.Count -gt 1) {
        $Review.batchId=$Offer.batchId
        $Review.instances=$outcomes
    }
}

# An optional, fixed-size payload on the existing exclusive guard.
# Consume only after the ordinary helper exits. A missing/old/damaged
# diagnostic cannot change the Windows evidence or permit a retry.
function Read-RdpHelperIntervals([string]$Directory,[double]$ElapsedMs) {
    $file=Join-Path $Directory 'console.guard'
    try {
        if (![IO.File]::Exists($file) -or ([IO.File]::GetAttributes($file) -band [IO.FileAttributes]::ReparsePoint)) {return}
        $stream=[IO.File]::Open($file,'Open','Read','Read')
        try {
            if ($stream.Length -ne 28) {return}
            $bytes=[byte[]]::new(28)
            if ($stream.Read($bytes,0,28) -ne 28 -or [BitConverter]::ToInt32($bytes,0) -ne 1) {return}
        } finally { $stream.Dispose() }
        $parts=[ordered]@{}
        $offset=4
        $total=0.0
        foreach ($name in 'sessionMs','catalogMs','bindingMs','fingerprintMs','windowChecksMs','authorityMs') {
            $us=[BitConverter]::ToInt32($bytes,$offset)
            if ($us -lt 0 -or $us -gt 60000000) {return}
            $total+=$us/1000.0
            $parts[$name]=$us/1000.0
            $offset+=4
        }
        if ($total -gt $ElapsedMs -or $total -le 0) {return}
        $parts.otherMs=[math]::Round($ElapsedMs-$total,3)
        return $parts
    } catch [IO.IOException],[UnauthorizedAccessException] { return }
}

function Set-RdpConsentEvidence($Review,[string]$Directory) {
    $marker=Join-Path $Directory 'uac.request'
    $Review.uacRequested=[IO.File]::Exists($marker)
    if ($Review.uacRequested) {
        $at=[IO.File]::GetCreationTimeUtc($marker)
        $Review.uacRequestedAt=$at.ToString('o')
        $issued=[IO.File]::GetCreationTimeUtc((Join-Path $Directory 'finish.claim'))
        $Review.helperCheckMs=[long]($at-$issued).TotalMilliseconds
        $Review.stage='windows'
        # These optional intervals describe existing markers only. Never
        # infer authority, success or eligibility to retry from these times.
        if ($Review.consentDesktop -ceq 'console') {
            try {
                $guard=[IO.File]::GetCreationTimeUtc((Join-Path $Directory 'console.guard'))
                $ready=[IO.File]::GetCreationTimeUtc((Join-Path $Directory 'console.ready'))
                if ($guard -ge $issued -and $ready -ge $guard -and $at -ge $ready) {
                    $Review.helperTiming=[ordered]@{
                        rdpMs=[math]::Round(($guard-$issued).TotalMilliseconds,3)
                        guardMs=[math]::Round(($ready-$guard).TotalMilliseconds,3)
                        consoleMs=[math]::Round(($at-$ready).TotalMilliseconds,3)
                    }
                    $parts=Read-RdpHelperIntervals $Directory $Review.helperTiming.rdpMs
                    if ($parts) { $Review.helperTiming.rdp=$parts }
                }
            } catch [IO.IOException],[UnauthorizedAccessException] {
                # Keep the original Windows marker evidence if metadata is unavailable.
            }
        }
    }
    # Only an attempt is observable. Do not infer that Windows showed a prompt.
    $Review.reason=switch ($Review.state) {
        'expired' { if ($Review.uacRequested) { 'consentTimeout' } else { 'preparationTimeout' } }
        'declined' { 'consentDeclined' }
        'cancelled' { 'cancelled' }
        'unavailable' { if ($Review.helperExitCode -eq 7) { 'windowsRequestFailed' } else { 'helperUnavailable' } }
        'manualReview' { if ($Review.uacRequested) { 'confirmationFailed' } else { 'helperValidationFailed' } }
        'unconfirmed' { 'exitUnconfirmed' }
        'partial' { 'partialExit' }
    }
}

function Invoke-RdpExitConfirmation($Context) {
    $review=[ordered]@{state='unavailable';reviewJobId=$Context.JobId;stage='binding';uacRequested=$false}
    try { Start-RdpExitReview $Context $review }
    catch {
        $review.state='unavailable'
        $review.reason=$review.stage+'Failed'
        $review.error=$_.Exception.GetBaseException().Message
    }
    $review.finished=[DateTime]::UtcNow.ToString('o')
    return $review
}

# A choice must be timely when recorded. Startup and all subsequent
# validation consume the same 60 seconds, including a slow PowerShell launch.
# Mirror ExitConfirmation.Timely in the independently checking helper.
function Set-RdpReviewDispatchTiming($Review,[datetime]$Offered,[datetime]$Chosen,[datetime]$Requested,[datetime]$Accepted) {
    $Review.dispatchMs=[long]($Accepted-$Chosen).TotalMilliseconds
    if ($Chosen -lt $Offered -or ($Chosen-$Offered).TotalSeconds -ge 300) {
        throw 'Exit choice outside the original offer window.'
    }
    if ($Requested -lt $Chosen -or $Accepted -lt $Requested) {
        throw 'Inconsistent review dispatch timestamps.'
    }
    $Review.choiceToRequestMs=[long]($Requested-$Chosen).TotalMilliseconds
    $Review.requestToClaimMs=[long]($Accepted-$Requested).TotalMilliseconds
    if (($Accepted-$Chosen).TotalSeconds -ge 60) {
        $Review.state='expired'
        $Review.reason='dispatchTimeout'
    }
}

function Start-RdpExitReview($Context,$Review) {
    $request=$Context.Request
    $inbox=Join-Path $Context.Config.stateRoot "inbox\$($Context.SubmitterSid)"
    $original=$request.reviewOf
    $source=Read-RdpJson "$inbox\$original.json"
    if ($source.id -cne $original) { throw 'Mismatched original request.' }
    $job=Get-RdpStatus $Context.Config $source $inbox $Context.SubmitterSid
    $decision=Read-RdpExitChoice $job $inbox
    $dir=[IO.Path]::GetDirectoryName($Context.ActivityPath)
    if ([string]$decision.consoleLogon -cne [string]$request.consoleLogon) { throw 'Consent desktop mismatch.' }
    $review.consentDesktop=if ($request.consoleLogon) { 'console' } else { 'rdp' }
    $review.workerTiming=$Context.Result.workerTiming
    if ($request.consoleLogon -and ($request.originSessionId -ne (Get-IsolatedConsoleSessionId) -or
        $request.consoleLogon -cne [string][RdpTest.TestSessionApi]::LogonTime($request.originSessionId))) {
        throw 'The original console login changed.'
    }
    if (!(Test-RdpExitBinding $job $source $Context.SubmitterSid $request.originSessionId $Context.JobId) -or
        $decision.id -cne $original -or $decision.offerId -cne $Context.JobId -or $decision.choice -cne 'showUac' -or
        [IO.File]::Exists("$inbox\$original.cancel") -or
        $job.project -cne $request.project -or $job.suite -cne $request.suite -or $job.snapshot -cne $request.snapshot -or
        $job.session -ne $Context.Identity.Session -or $job.exitReview.logon -cne [string][RdpTest.TestSessionApi]::LogonTime($job.session)) {
        throw 'Expired or mismatched review. No Windows confirmation requested.'
    }
    $offered=(ConvertTo-RdpTime $job.exitReview.offeredAt).UtcDateTime
    $chosen=(ConvertTo-RdpTime $decision.chosenAt).UtcDateTime
    $requested=(ConvertTo-RdpTime $request.requestedAt).UtcDateTime
    $accepted=[IO.File]::GetCreationTimeUtc((Join-Path $dir 'claimed'))
    Set-RdpReviewDispatchTiming $review $offered $chosen $requested $accepted
    if ($review.state -ceq 'expired') { return }
    $deadline=$chosen.AddSeconds(60)
    if ([datetime]::UtcNow -ge $deadline) {
        $review.state='expired'; $review.reason='preparationTimeout'; return
    }
    $review.image=$job.exitReview.image
    $review.pid=$job.exitReview.pid
    $review.created=$job.exitReview.created
    $review.stage='snapshot'
    $timer=[Diagnostics.Stopwatch]::StartNew()
    try {
        $suite=Resolve-RdpSuite $Context.Config $job.project $job.suite $Context.SubmitterSid $source.overrides
        if ($suite.Snapshot -cne $job.snapshot) { throw 'The test snapshot changed.' }
    } finally { $review.snapshotMs=$timer.ElapsedMilliseconds }
    if ([datetime]::UtcNow -ge $deadline) {
        $review.state='expired'; $review.reason='preparationTimeout'; return
    }
    $review.stage='targets'
    $timer.Restart()
    try {
        if ($job.confirmCleanup.targets) {
            Assert-RdpRunTargets $suite $job.confirmCleanup $review
        } elseif ($suite.CleanupTarget.registration -cne $job.confirmCleanup.registration -or
            $suite.CleanupTarget.image -cne $job.exitReview.image) { throw 'The registered companion changed.' }
    } finally { $review.targetMs=$timer.ElapsedMilliseconds }
    $review.stage='desktop'
    $review.preparationMs=[long]([datetime]::UtcNow-$accepted).TotalMilliseconds
    if ([datetime]::UtcNow -ge $deadline) {
        $review.state='expired'; $review.reason='preparationTimeout'; return
    }
    Initialize-RdpActivity
    $null=Assert-RdpRunReady $Context
    $start=[Diagnostics.ProcessStartInfo]::new()
    $start.FileName=Join-Path $PSScriptRoot 'RdpCleanup.exe'
    if ([Reflection.AssemblyName]::GetAssemblyName($start.FileName).Version -lt [version]'0.2.20.0') {
        throw 'Update the exit helper before requesting review.'
    }
    $start.WorkingDirectory=$PSScriptRoot
    $start.Arguments='--finish'
    $start.EnvironmentVariables['RDP_TEST_FINISH_JOB']=$Context.JobId
    $start.UseShellExecute=$false
    $start.CreateNoWindow=$true
    $review.stage='helper'
    $path=Join-Path $dir 'finish.claim'
    $lease=[IO.File]::Open($path,'CreateNew','Write','None')
    try {
        $issued=[IO.File]::GetCreationTimeUtc($path)
        $review.preparationMs=[long]($issued-$accepted).TotalMilliseconds
        if ($issued -lt $accepted -or $issued -ge $deadline) {
            $review.state='expired'; $review.reason='preparationTimeout'; return
        }
        $review.requestedAt=$issued.ToString('o')
        $child=[Diagnostics.Process]::Start($start)
        $Context.ReviewHelper=$child
        $timer=[Diagnostics.Stopwatch]::StartNew()
        while (!$child.WaitForExit(250)) {
            if ([IO.File]::Exists($Context.Cancel)) { $review.state='cancelled';break }
            if ($timer.Elapsed.TotalSeconds -ge 65) { $review.state='expired';break }
        }
        if ($review.state -notin 'expired','cancelled') {
            $age=$child.ExitTime.ToUniversalTime()-[IO.File]::GetCreationTimeUtc($path)
            $review.helperExitCode=$child.ExitCode
            $review.claimAgeMs=[long]$age.TotalMilliseconds
            $review.state=Get-RdpReviewOutcome $child.ExitCode $age
        }
        Set-RdpInstanceOutcomes $review $job.exitReview $job.session
    } finally {
        $lease.Dispose()
        if ($Context.ReviewHelper) { Set-RdpConsentEvidence $review $dir }
    }
}

function Wait-RdpReviewDesktop($Context) {
    # The lease is closed. UAC can still be visible even when the input
    # desktop is Default. Wait only on this job's original helper handle.
    $timer=[Diagnostics.Stopwatch]::StartNew()
    $review=$Context.Result.exitReview
    do {
        try {
            $null=Assert-RdpLiveDesktop $Context.Request $Context.JobId $Context.Identity $Context.SubmitterSid
            if (!$Context.ReviewHelper -or $Context.ReviewHelper.HasExited) {
                $review.handoff='ready'
                break
            }
        } catch {
            if ($_.Exception.Data['rdpReason'] -ne 'inputDesktopUnavailable') {
                $review.handoff='sessionUnavailable'
                break
            }
        }
        if ($timer.Elapsed.TotalSeconds -ge 90) {
            $review.handoff='desktopUnavailable'
            break
        }
        Start-Sleep -Milliseconds 300
    } while ($true)
    $review.handoffWaitMs=$timer.ElapsedMilliseconds
}

function Assert-RdpDispatchOpen($Submission,[DateTimeOffset]$RequestedAt) {
    # A delayed task must never start after status closed an abandoned request.
    if ([IO.File]::Exists([IO.Path]::ChangeExtension($Submission.Path, 'not-started.json')) -or
        (([DateTimeOffset]::UtcNow - $RequestedAt).TotalSeconds -ge 15 -and
         ![IO.File]::Exists([IO.Path]::ChangeExtension($Submission.Path, 'dispatch.json')))) {
        throw 'Dispatch ended before this worker claimed the request.'
    }
}

function Enter-RdpSharedLock($Context,$Submission,[DateTimeOffset]$RequestedAt) {
    # The scheduler's availability probe cannot reserve a handle for the worker.
    # Keep this same claim and desktop lease while a legacy handle drains.
    $limitMs = 2000
    $wait = $null
    try {
        while ($true) {
            Assert-RdpRunPending $Context
            if ($wait) {
                Assert-RdpDispatchOpen $Submission $RequestedAt
                if ($wait.ElapsedMilliseconds -ge $limitMs) {
                    $Context.Result.reason = 'busy'
                    throw 'Another dispatcher holds the shared desktop lock.'
                }
            }
            try { return [IO.File]::Open($Context.Config.sharedLockFile, 'Open', 'Read', 'None') }
            catch [IO.IOException] {
                if (($_.Exception.HResult -band 65535) -notin @(32,33)) { throw }
                if (!$wait) { $wait = [Diagnostics.Stopwatch]::StartNew() }
                $remaining = $limitMs - $wait.ElapsedMilliseconds
                if ($remaining -gt 0) { Start-Sleep -Milliseconds ([Math]::Min(50L,$remaining)) }
            }
        }
    } finally {
        if ($wait) { $Context.Result.sharedLockWaitMs = $wait.ElapsedMilliseconds }
    }
}

# Only the original, same-account foreground-consent review may continue
# in this instance. It still needs its own published request, claim and
# desktop checks. Neither an idle marker nor a notification can start work.
function Get-RdpContinuation($Config,$Standby) {
    $id=$Standby.id
    $box=$Standby.inbox
    if (![IO.File]::Exists("$box\$id.choice.json") -or [IO.File]::Exists("$box\$id.cancel") -or
        [IO.File]::Exists("$box\$id.allow.json")) { return }
    $source=Read-RdpJson "$box\$id.json"
    $job=Get-RdpStatus $Config $source $box $Standby.sid
    $decision=Read-RdpExitChoice $job $box
    $key=$decision.offerId
    if ($source.id -cne $id -or $job.workerPid -ne $PID -or !$decision.consoleLogon -or
        $decision.choice -cne 'showUac' -or $job.exitReview.initialId -cne $Standby.originalOffer -or
        !(Test-RdpExitBinding $job $source $Standby.sid $Standby.origin $key)) { return }
    $receipt=Invoke-RdpReceiptIO { Read-RdpJson "$box\$key.dispatch.json" }
    $first=Invoke-RdpReceiptIO { Read-RdpJson "$box\$id.dispatch.json" }
    if ([IO.File]::Exists("$box\$id.cancel") -or [IO.File]::Exists("$box\$id.allow.json")) { return }
    if ($receipt.error -or $first.error -or !$first.instance -or $receipt.instance -cne $first.instance -or
        $receipt.continuedFrom -cne $id -or $receipt.workerPid -ne $PID) { return }
    return $key
}

function Wait-RdpContinuation($Config,$Standby) {
    $lease=[RdpTest.ReviewStandby]::Enter($Standby.directory)
    try {
        [RdpTest.ReviewStandby]::Wait($Standby.inbox,$Standby.id,120000)
        # Retiring the lease and selecting this worker are serialized. A
        # choice racing the timeout either belongs to us or takes the cold path.
        $gate=[RdpTest.LifecycleGate]::Acquire($Standby.sid,$true,50000)
        try { $lease.Dispose() } finally { $gate.Dispose() }
    } finally { $lease.Dispose() }
    Get-RdpContinuation $Config $Standby
}

function Assert-RdpContinuation($Request,$Standby,$Sid) {
    if ($Request.mode -cne 'review' -or $Request.reviewOf -cne $Standby.id -or
        !$Request.consoleLogon -or $Sid -cne $Standby.sid -or
        $Request.originSessionId -ne $Standby.origin -or $Request.targetSessionId -ne $Standby.session -or
        $Request.project -cne $Standby.project -or $Request.suite -cne $Standby.suite -or
        $Request.snapshot -cne $Standby.snapshot) { throw 'Expected only the original console exit review.' }
}

function Invoke-RdpWorker {
    param($Config, [string]$JobId, $Standby, $Continuation, $EntryUtc)
    $submission = Find-RdpSubmission $Config $JobId
    $identity = Get-RdpExecutionIdentity
    if ($identity.Elevated -or $identity.UserSid -ne $Config.targetSid) {
        throw 'The scheduled task must run as the configured limited test account.'
    }
    if ($Continuation) {
        # Do not claim an unrelated job, even if a damaged receipt points to one.
        $candidate = Read-RdpSubmission $submission.Path
        Assert-RdpBinding $candidate $JobId $identity $submission.Sid
        Assert-RdpContinuation $candidate $Continuation $submission.Sid
    }
    $jobDirectory = Join-Path $Config.stateRoot "jobs\$JobId"
    [void][IO.Directory]::CreateDirectory($jobDirectory)
    # Only the successful claimer may publish a final result, even on validation failure.
    $claim = [IO.File]::Open((Join-Path $jobDirectory 'claimed'), 'CreateNew', 'Write', 'None')
    $result = [ordered]@{
        id=$JobId; state='environmentFailed'; exitCode=1; reason=$null; error=$null
        autoApproved=$false; approvalId=$null; approvalScope=$null
        stage='binding'; nativeErrorCode=$null; nextAction=$null; dispatched=$true
        session=$identity.Session; userSid=$identity.UserSid; account=$identity.Account; submitterSid=$submission.Sid
        project=$null; suite=$null; snapshot=$null; mode=$null; originSessionId=$null; managed=$false
        requestedAt=$null; started=[DateTime]::UtcNow.ToString('o'); finished=$null; inputDesktop=$null; protocol=$null; station=$null
        processExitCode=$null; probeExitCode=$null; artifacts=@(); workerPid=$PID; interactive=$false; activity=$null
        workerEdition=$PSEdition; workerPowerShell=$PSVersionTable.PSVersion.ToString()
    }
    $desktopLock = $null
    $sharedLock = $null
    $deploymentLocks = @()
    $suite = $null
    $output = Join-Path $jobDirectory 'output'
    try {
        $request = Read-RdpSubmission $submission.Path
        Assert-RdpBinding $request $JobId $identity $submission.Sid
        if ($Continuation) { Assert-RdpContinuation $request $Continuation $submission.Sid }
        if ($request.mode -ceq 'review') {
            $result.reviewOf=$request.reviewOf
            if ($request.PSObject.Properties['consoleLogon']) {
                if ($request.consoleLogon -isnot [string] -or $request.consoleLogon -cnotmatch '\A[1-9][0-9]{0,18}\z') {
                    throw 'Invalid console choice.'
                }
                $result.consoleLogon=$request.consoleLogon
            }
        }
        $result.approvalId = $request.approvalId
        $result.queuedAt = $request.queuedAt
        $result.sequence = $request.sequence
        if (($request.PSObject.Properties['requireAutoApproval'] -and $request.requireAutoApproval -isnot [bool]) -or
            ($request.mode -ne 'run' -and ($request.requireAutoApproval -or $null -ne $request.approvalId))) {
            $result.reason = 'approvalRequired'
            throw 'Invalid approval request.'
        }
        if ($request.allowCurrent -or $request.originSessionId -eq $identity.Session) {
            throw 'Tests require a separate dispatching session.'
        }
        $result.managed = $request.managed -is [bool] -and $request.managed
        $result.interactive = $request.interactive -is [bool] -and $request.interactive -and !$result.managed
        if ($request.PSObject.Properties['promptForCleanup'] -and
            ($request.promptForCleanup -isnot [bool] -or !$request.promptForCleanup -or
             $request.mode -cne 'run' -or !$result.interactive -or $request.managed -isnot [bool] -or
             $identity.UserSid -ne $submission.Sid -or $request.requireAutoApproval)) {
            throw 'Cleanup notices require a dedicated same-account interactive test.'
        }
        if ($request.PSObject.Properties['trackDelivery'] -and
            ($request.trackDelivery -isnot [bool] -or !$request.trackDelivery -or !$request.confirmCleanup)) {
            throw 'Tracking requires explicit interactive cleanup.'
        }
        if ($request.PSObject.Properties['confirmCleanup']) {
            $c=$request.confirmCleanup
            if ($c -isnot [pscustomobject] -or $request.PSObject.Properties['promptForCleanup'] -or
                (!$c.PSObject.Properties['targets'] -and $c.image -isnot [string]) -or $c.registration -isnot [string] -or
                $c.registration -cnotmatch '\A[a-f0-9]{32}\z' -or !(Test-RdpCleanupDescription $c.description) -or
                $request.mode -cne 'run' -or !$result.interactive -or $request.managed -isnot [bool] -or
                $identity.UserSid -ne $submission.Sid -or $request.requireAutoApproval -or $request.approvalId) {
                throw 'Invalid interactive exit confirmation.'
            }
        }
        foreach ($field in @('mode','originSessionId','project','suite','snapshot')) { $result[$field] = $request.$field }
        if (Test-RdpDeploymentRequest $request) {
            # stage is the worker's diagnostic step. The plan's label stays separate.
            $result.stageName=$request.stage
            $result.deploymentId=$request.deploymentId
            $result.deploymentManifest=$request.deploymentManifest
            $result.deploymentVerified=$false
        }
        if ($request.PSObject.Properties['externalLogon'] -or $request.PSObject.Properties['externalRegistration']) {
            $result.reason='externalSessionChanged'
            Assert-RdpExternalBinding $request $submission.Sid
            $result.externalLogon=$request.externalLogon
            $result.reason=$null
        }
        $requestedAt = ConvertTo-RdpTime $request.requestedAt
        $result.requestedAt = $requestedAt.ToString('o')
        # Diagnostics only. The immutable claim, not these timestamps, controls deadlines.
        $claimed=[IO.File]::GetCreationTimeUtc("$jobDirectory\claimed")
        $result.workerTiming=[ordered]@{reused=[bool]$Continuation;claimedAt=$claimed.ToString('o')}
        if ($EntryUtc -and !$Continuation) {
            $shellUtc=$null
            try {
                $self=[Diagnostics.Process]::GetCurrentProcess()
                try { $shellUtc=$self.StartTime.ToUniversalTime() } finally { $self.Dispose() }
            } catch { } # Optional diagnostics cannot invalidate a dispatch.
            if ($shellUtc -and $requestedAt.UtcDateTime -le $shellUtc -and $shellUtc -le $EntryUtc -and $EntryUtc -le $claimed) {
                $result.workerTiming.requestToShellMs=[long]($shellUtc-$requestedAt.UtcDateTime).TotalMilliseconds
                $result.workerTiming.shellBootMs=[long]($EntryUtc-$shellUtc).TotalMilliseconds
                $result.workerTiming.scriptToClaimMs=[long]($claimed-$EntryUtc).TotalMilliseconds
            }
        }
        Assert-RdpDispatchOpen $submission $requestedAt
        $desktopLock = Enter-RdpDesktop $Config.stateRoot $identity.Session
        if ($null -eq $desktopLock -or (Test-RdpDesktopOverlap $desktopLock.Stream $Config $identity $requestedAt)) {
            $result.reason = 'busy'
            throw "Desktop $($identity.Session) was occupied during this submission."
        }
        $context = [pscustomobject]@{Config=$Config; Bound=$null; Requirements=$null; Request=$request; JobId=$JobId; Identity=$identity; SubmitterSid=$submission.Sid
            Cancel=$submission.Cancel; Clock=[Diagnostics.Stopwatch]::StartNew(); Seconds=60; Result=$result
            ActivityPath="$jobDirectory\activity.json"; Since=0L; ReviewHelper=$null}
        Initialize-RdpGroupDeadline $context
        if ($context.GroupBudget) { Assert-RdpRunPending $context }
        if ($Config.sharedLockFile) {
            $sharedLock = Enter-RdpSharedLock $context $submission $requestedAt
            Assert-RdpRunPending $context
            Assert-RdpDispatchOpen $submission $requestedAt
        }
        Set-RdpDesktopOccupant $desktopLock.Stream $JobId
        $result.stage = 'desktop'
        Wait-RdpInitialDesktop $context
        $live = Assert-RdpRunReady $context
        Initialize-IsolatedTestSessionApi
        $result.workerConsole = [RdpTest.TestSessionApi]::WorkerConsole("$PSScriptRoot\Worker.ps1",$JobId,$identity.Session)
        $result.inputDesktop = 'Default'
        $result.protocol = $live.Protocol
        $result.station = $live.StationName
        if ($request.mode -eq 'run') {
            $result.stage = 'preflight'
            if ($request.PSObject.Properties['deploymentId']) {
                # The coordinator may disappear while this worker is still running.
                $result.reason='deploymentChanged'
                $deploymentLocks=@(Open-RdpDeployment $Config $request.project $request.deploymentId $request.deploymentManifest)
            }
            $suite = Resolve-RdpBoundSuite $context $Config
            $context.Seconds = $suite.TimeoutSeconds
            $context.Clock.Restart()
        }
        [void][IO.Directory]::CreateDirectory($output)
        $started = [ordered]@{}
        foreach ($key in $result.Keys) { $started[$key] = $result[$key] }
        $started.state = 'running'
        $started.exitCode = $null
        $started.declaredArtifacts = [string[]]@()
        if ($suite) { $started.declaredArtifacts = [string[]]$suite.Artifacts }
        Write-RdpJson -Path "$jobDirectory\started.json" -Value $started
        if ($null -ne $suite) {
            if ($suite.DesktopProbe) {
                $probeDirectory = Join-Path $jobDirectory 'probe'
                [void][IO.Directory]::CreateDirectory($probeDirectory)
                $shell = Get-RdpPowerShell
                $probeScript = Join-Path $PSScriptRoot 'probe\Test-Desktop.ps1'
                $probeArgs = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-STA','-File',$probeScript)
                Invoke-RdpJobProcess $context $shell $probeArgs $PSScriptRoot @{} $probeDirectory $probeDirectory 'probeExitCode'
                if ($result.probeExitCode -ne 0) { $result.reason = 'probeFailed'; throw "Desktop drawing/hit-test probe exited with $($result.probeExitCode). See probe logs." }
                $result.stage = 'preflight'
                $suite = Resolve-RdpBoundSuite $context $Config
            }
            Invoke-RdpJobProcess $context $suite.Executable $suite.Arguments $suite.WorkingDirectory $suite.Environment $output $jobDirectory 'processExitCode'
            if ($result.processExitCode -ne 0) {
                $result.state = 'testFailed'
                $result.reason = 'processExit'
                $result.exitCode = $result.processExitCode
                throw "Suite process exited with $($result.processExitCode)."
            }
        }
        $null = Assert-RdpRunReady $context
        $result.stage = 'complete'
        $result.state = 'passed'
        $result.exitCode = 0
    } catch { $result.error = $_.Exception.Message }
    try {
        if ($suite -and [IO.Directory]::Exists($output)) {
            try {
                $result.artifacts = @(Get-RdpJobArtifacts $output $suite.Artifacts)
                $missing = @($result.artifacts | Where-Object { !$_.present })
                if ($result.state -eq 'passed' -and $missing.Count) {
                    $result.state = 'testFailed'
                    $result.exitCode = 1
                    $result.stage = 'artifacts'
                    $result.reason = 'missingArtifacts'
                    $result.error = 'Missing declared artifacts: ' + (($missing | ForEach-Object { $_.path }) -join ', ')
                }
            } catch {
                $result.error = "$($result.error) Artifact verification: $($_.Exception.Message)".Trim()
                if ($result.state -eq 'passed') {
                    $result.state = 'environmentFailed'; $result.exitCode = 1
                    $result.stage = 'artifacts'; $result.reason = 'artifactCheckFailed'
                }
            }
        }
        if ($result.interactive -and $result.mode -eq 'run' -and $result.activity) {
            try {
                $attempt=$result.confirmCleanup.targets -and [IO.File]::Exists([IO.Path]::ChangeExtension($submission.Cancel,'launch.claim'))
                Set-RdpHandoffGuard $result -LaunchAttempted:$attempt
            }
            catch { $result.handoffGuard=@{instances=@();observationError='handoffCheckFailed'} }
        }
        if ($result.confirmCleanup) {
            try {
                $offer=New-RdpExitOffer $context
                if ($offer.trackDelivery) {
                    # Index only opted-in offers. An interrupted write without
                    # a matching terminal result is never a valid notification.
                    Write-RdpJson ([IO.Path]::ChangeExtension($submission.Path,'notice.json')) @{
                        id=$JobId;offerId=$offer.offerId;offeredAt=$offer.offeredAt
                    }
                }
                $result.exitReview=$offer
            }
            catch { $result.exitReview=@{state='unavailable';error=$_.Exception.GetBaseException().Message} }
        }
        if ($result.mode -eq 'review' -and $result.state -eq 'passed') {
            try {
                try { $result.exitReview=Invoke-RdpExitConfirmation $context }
                catch { $result.exitReview=@{state='unavailable';error=$_.Exception.GetBaseException().Message} }
                if ($result.exitReview.state -in 'expired','cancelled','declined','unavailable') {
                    Wait-RdpReviewDesktop $context
                }
            } finally {
                if ($context.ReviewHelper) { $context.ReviewHelper.Dispose() }
            }
        }
        $result.finished = [DateTime]::UtcNow.ToString('o')
        Write-RdpJson -Path "$jobDirectory\result.json" -Value $result
    } finally {
        foreach ($lock in $deploymentLocks) { $lock.Dispose() }
        if ($sharedLock) { $sharedLock.Dispose() }
        $claim.Dispose()
        if ($desktopLock) { $desktopLock.Dispose() }
    }
    # The result is durable and all three locks are released. Do not keep
    # ordinary, unguarded, manual, untracked or managed jobs alive.
    if ($null -ne $Standby -and $result.mode -ceq 'run' -and $result.interactive -and
        !$result.managed -and $result.exitReview.trackDelivery -and
        $result.exitReview.state -ceq 'awaitingChoice' -and $result.handoffGuard.instances.Count -and
        !$result.handoffGuard.observationError -and $identity.UserSid -ceq $submission.Sid -and
        $request.cleanupGraceSeconds -gt 0) {
        $Standby.id=$JobId
        $Standby.inbox=[IO.Path]::GetDirectoryName($submission.Path)
        $Standby.directory=$jobDirectory
        $Standby.sid=$submission.Sid
        $Standby.origin=$result.originSessionId
        $Standby.session=$identity.Session
        $Standby.project=$result.project
        $Standby.suite=$result.suite
        $Standby.snapshot=$result.snapshot
        $Standby.originalOffer=$result.exitReview.offerId
    }
    return $result.exitCode
}
