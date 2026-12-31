# Run from PowerShell on Windows. Each invocation prints one JSON value on stdout.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\Session.ps1"

. "$PSScriptRoot\AutoDesktop.ps1"
. "$PSScriptRoot\Queue.ps1"

function New-RdpTimingContext($Options) {
    foreach ($key in '--impact','--needed-by','--user-urgency') {
        if ($Options.ContainsKey($key) -and [string]::IsNullOrWhiteSpace($Options[$key])) { throw "Empty $key." }
    }
    [RdpTest.TimingContext]::new($Options['--impact'],$Options['--needed-by'],$Options['--user-urgency'])
}

function Write-RdpReply($Value) {
    $json=ConvertTo-Json -InputObject $Value -Depth 10
    if ($Value.reminderClaimed -or $Value.exitReview -or $Value.launchId) {
        # Windows PowerShell can redirect text through an OEM code page.
        return [regex]::Replace($json,'[^\x00-\x7F]',{ param($m) '\u{0:x4}' -f [int][char]$m.Value })
    }
    return $json
}

function Open-RdpJobView($Record) {
    # The user explicitly requested a visible, non-activating preview. The
    # viewer owns no task, queue slot or desktop lease. It closes on its own.
    $id=$Record.id
    $eventName="Local\RdpTestRunner.View.$id"
    $child=$null
    $timer=[Diagnostics.Stopwatch]::StartNew()
    $existing=$false
    try {
        do {
            $ready=$null
            if ([Threading.EventWaitHandle]::TryOpenExisting($eventName,[ref]$ready)) {
                try {
                    if ($ready.WaitOne(0)) {
                        return @{id=$id;viewing=$true;alreadyOpen=(!$child -or $child.Exited)
                            project=$Record.project;suite=$Record.suite;session=$Record.session}
                    }
                    $existing=$true
                } finally { $ready.Dispose() }
            } elseif (!$child -and !$existing) {
                $exe=Join-Path $PSScriptRoot 'RdpDesktop.exe'
                if ([Reflection.AssemblyName]::GetAssemblyName($exe).Version -lt [version]'0.3.12.0' -or
                    [IO.File]::GetAttributes($exe) -band [IO.FileAttributes]::ReparsePoint) {
                    throw 'Unexpected viewer binary.'
                }
                $child=[RdpTest.PrivateViewer]::OpenPreview($PSScriptRoot,$id)
            } elseif ($child -and $child.Exited) {
                throw 'Viewer did not open.'
            }
            Start-Sleep -Milliseconds 40
        } while ($timer.ElapsedMilliseconds -lt 4000)
        return @{id=$id;viewing=$false;reason='viewerBusy'}
    } finally { if ($child) { $child.Dispose() } }
}

function Get-RdpObservation($Config,$Identity,$Inbox,[string]$Id,[bool]$Screenshot,[switch]$View) {
    $failure = @{id=$Id;reason='notRunning'}
    if ($View) { $failure.viewing=$false } else { $failure.observed=$false }
    $dir = Join-Path $Config.stateRoot "jobs\$Id"
    # Do not call Get-RdpStatus here: it can reconcile old tickets. No queue
    # mutex, retrying dispatch or capture from a different desktop.
    try {
        if (![IO.File]::Exists("$Inbox\$Id.json") -or ![IO.File]::Exists("$dir\started.json") -or
            [IO.File]::Exists("$dir\result.json") -or (Test-RdpClaimReleased $dir)) { return $failure }
        $failure.reason = 'observationNotAllowed'
        $request = Read-RdpJson "$Inbox\$Id.json"
        $record = Read-RdpJson "$dir\started.json"
        Assert-RdpRecordBinding $record $request $Identity.UserSid
        if ($Identity.Elevated -or $request.id -cne $Id -or $Config.targetSid -cne $Identity.UserSid -or
            $record.state -cne 'running' -or !(Test-IsolatedInteger $record.workerPid) -or $record.workerPid -le 0 -or
            !(Test-RdpObservationScope $request $record $Identity.UserSid $Identity.Session)) { return $failure }
        Initialize-IsolatedTestSessionApi
        if ($record.session -eq (Get-IsolatedConsoleSessionId)) { return $failure }
        if ($View) {
            $failure.reason='viewerUnavailable'
            $opened=Open-RdpJobView $record
            if ([IO.File]::Exists("$dir\result.json") -or (Test-RdpClaimReleased $dir)) {
                $failure.reason='notRunning'
                return $failure
            }
            return $opened
        }
        Initialize-RdpObservation
        $failure.reason = 'observationUnavailable'
        $reply = ConvertFrom-RdpJson ([RdpTest.Observation]::Request($Id,$record.workerPid,$record.session,$Screenshot))
        if ([IO.File]::Exists("$dir\result.json") -or (Test-RdpClaimReleased $dir)) {
            $failure.reason='notRunning'
            return $failure
        }
        if (!$reply.view -or !$reply.capturedAt -or $reply.view.windows -isnot [array]) { return $failure }
        if ($Screenshot -and !$reply.view.screenshot) {
            $failure.reason='screenshotUnavailable'
            if ($reply.view.screenshotReason -cin 'noTaskForeground','unsafeWindow','geometryChanged',
                'redirectionUnavailable','copyFailed','imageTooLarge','foregroundChanged') {
                $failure.detail=$reply.view.screenshotReason
            }
            return $failure
        }
        $data = [ordered]@{id=$Id;observed=$true;project=$record.project;suite=$record.suite;session=$record.session
            capturedAt=$reply.capturedAt;foreground=$reply.view.foreground;windows=$reply.view.windows;screenshot=$null}
        if ($Screenshot) { $data.screenshot=$reply.view.screenshot }
        return $data
    } catch {
        if (!$View -and $_.Exception.GetBaseException() -is [TimeoutException]) { $failure.reason='observationBusy' }
        if ([IO.File]::Exists("$dir\result.json")) { $failure.reason='notRunning' }
        return $failure
    }
}

function Add-RdpCleanupStatus($Status,$Request,[switch]$Stop) {
    if (!$Stop -and !$Status.activity.interactive) { return }
    $originalOffer=$Status.exitReview
    Update-RdpReviewStatus $config $identity $inbox $Status $Request
    Add-RdpGuardStatus $Status $inbox
    if ($Status.handoffOverridden -and $Status.exitReview.state -cin 'awaitingChoice','pendingDelivery') {
        if ($Status.initialPending) { $Status.initialPending=$false }
        $Status.exitReview.state='kept'
        $Status.reviewPending=$false
        $Status.reminderPending=$false
    }
    try {
        $cleanup = Get-RdpCleanup $Status $Request $identity $inbox -Stop:$Stop
        $Status | Add-Member -MemberType NoteProperty -Name cleanup -Value $cleanup
        # A later application exit must not erase an expired or kept choice.
        $pendingReply=($Status.exitReview.reminded -or $Status.exitReview.trackDelivery) -and $Status.exitReview.state -ceq 'awaitingChoice'
        if (($Status.reviewPending -or $Status.initialPending -or $Status.reminderPending -or $pendingReply) -and
            (Test-RdpExitObserved $Status.exitReview $cleanup)) {
            if ($Status.initialPending) { $Status.initialPending=$false }
            $Status.reviewPending=$false
            $Status.reminderPending=$false
            $Status.exitReview.state='unavailable'
        }
        if ($Request.trackDelivery -and !$identity.Elevated -and $Status.exitReview.state -ceq 'expired' -and
            $Status.exitReview.reason -cin 'dispatchTimeout','preparationTimeout') {
            $pending=Get-RdpPendingReminder $config $identity $inbox $Status.id
            if ($pending.kind -ceq 'preWindowsTimeout' -and !(Test-RdpExitObserved $pending.job.exitReview $cleanup)) {
                $Status.reminderPending=$true
                $Status | Add-Member NoteProperty reminderKind $pending.kind
                $Status | Add-Member NoteProperty reminderTarget $pending.job.exitReview
            }
        }
    } catch {
        if ($Stop) { throw }
        $Status | Add-Member -MemberType NoteProperty -Name cleanupError -Value $_.Exception.Message
    }
    if ($Status.reviewPending -or $Status.initialPending) {
        # A claim or a later delivery cannot extend the original FIFO deadline.
        $original=if ($Status.initialPending) {
            @{id=$Status.id;exitReview=@{state='awaitingChoice';offeredAt=$Status.exitReview.offeredAt}}
        } else { $Status }
        $until=Get-RdpHandoffUntil $original $Request $inbox
        if ($until) { $Status.exitReview | Add-Member NoteProperty handoffUntil $until }
    }
    Add-RdpReviewDelivery $config $inbox $Status $originalOffer
}

# Pre-dispatch records stay in the submitter inbox. They are never worker requests
# or passing results. Publishing ID.json once consumes a waiting request.
function Read-RdpIntake($Inbox,$Id,$Identity) {
    $record = Read-RdpJson (Join-Path $Inbox "$Id.intake.json")
    if ($record.id -cne $Id -or $record.submitterSid -ne $Identity.UserSid -or
        $record.reason -cnotin 'elevationRequired','interactiveRequired','manualPreparation','approvalRequired') { throw 'Invalid preflight record.' }
    return $record
}

function Write-RdpIntakeStatus($Record,$Inbox) {
    $state = 'waitingForUser'
    $code = $null
    $reason = $Record.reason
    $next = 'Prepare a visible dedicated RDP session, probe it, then resume with its explicit ID.'
    if ($reason -eq 'elevationRequired') {
        $state = 'environmentFailed'; $code = 1
        $next = 'Administrator execution is unsupported. Separate manual setup from the limited test. Changing sessions cannot elevate it.'
    } elseif ($reason -eq 'approvalRequired') {
        $state = 'environmentFailed'; $code = 1
        $next = 'No matching auto-approval. Review the snapshot and ask the operator. Do not retry without the guard.'
    } elseif ([IO.File]::Exists((Join-Path $Inbox "$($Record.id).cancel"))) {
        $state = 'cancelled'; $code = 125; $reason = 'userCancelled'; $next = $null
    }
    Write-RdpReply ([pscustomobject]@{id=$Record.id;state=$state;exitCode=$code;reason=$reason;stage='preflight'
        project=$Record.project;suite=$Record.suite;snapshot=$Record.snapshot;requirements=$Record.requirements
        dispatched=$false;autoApproval=$Record.autoApproval;autoApproved=$false;session=$null;processExitCode=$null;nextAction=$next})
    if ($null -eq $code) { exit 4 }
    exit $code
}

try {
    $command = $args[0]
    if ($command -ceq 'selfcheck' -and $args.Count -eq 1) {
        # Fresh process: load the installed core, exercise queue serialization
        # without entering the live queue or contacting a scheduled task.
        $id=[guid]::NewGuid().ToString('N')
        $item=[RdpTest.Ticket]::new($id,'refresh',1,[DateTimeOffset]::UtcNow)
        if (!$item.Synchronous -or $item.State -cne 'queued') { throw 'Queue self-check failed.' }
        $checkedLanes=$PSVersionTable.PSVersion -ge [version]'7.6'
        if ($checkedLanes) {
            # Validate the optional lane without opening a queue, starting a
            # viewer or requiring Windows Sandbox on an RDP-only machine.
            foreach ($name in Get-RdpRunnerFiles) {
                if ($name -notlike '*.ps1') { continue }
                $errors=$null
                $null=[Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot\$name",[ref]$null,[ref]$errors)
                if ($errors.Count) { throw "Installed script failed to parse: $name" }
            }
            Add-Type -LiteralPath "$PSScriptRoot\LaneStore.cs","$PSScriptRoot\HostBudget.cs","$PSScriptRoot\PrivateDisplay.cs"
            . "$PSScriptRoot\Routing.ps1"
            $request=@{Channel='auto';Network='offline';Portable=$true;Repeat=1}
            $route=Select-TestLane $request @{Eligible=$true;SandboxAvailable=$true;RdpAvailable=$true}
            $missing=Select-TestLane $request @{Eligible=$true;SandboxAvailable=$false;RdpAvailable=$true}
            if ($route.channel -cne 'sandbox' -or $missing.channel -cne 'none' -or
                (Get-StartBudget sandbox light 0 $null idle).allowed) {
                throw 'Offline routing self-check failed.'
            }
        }
        Write-RdpReply @{state='verified';version=[RdpTest.QueueStore].Assembly.GetName().Version.ToString();dualLane=$checkedLanes}
        exit 0
    }
    if ($command -notin 'sessions','projects','desktop','release','probe','inspect','preflight','preview','authorizeexternal','submitexternal','comparesuites','stages','refresh','queue','resources','pause','resumequeue','allowhandoff','prioritize','run','resume','status','observe','view','group','submitgroup','group-worker','compare','compare-worker','cancel','stop','review','remind','claim','recover','delivered','drain','preparelaunch','launch') {
        throw 'Usage: rdp-test sessions | preflight --project NAME --suite NAME --session N | authorizeexternal|submitexternal --project NAME --suite NAME --session N --snapshot HASH --request-id ID | preview ID | stages --stages PLAN --budget-seconds N --request-id ID | comparesuites --runs CSV --budget-seconds N --request-id ID | projects | desktop | queue | resources | pause | resumeQueue | prioritize ID | allowHandoff ID | release | probe [--session N] [--desktop managed|existing|auto] [--request-id ID] | refresh --project MANIFEST --suite NAME | inspect|run --project NAME|MANIFEST --suite NAME [--mode auto|interactive|assisted] [--approval auto] [--high-load-apps NAMES] [--cleanup prompt|confirm|paths [--cleanup-app NAME | --cleanup-paths PATHS] --cleanup-description PURPOSE [--cleanup-grace 0-300] [--delivery tracked]] [--session N] [--wait SECONDS] [--set NAME=VALUE] | resume ID --session N [--high-load-apps NAMES] [--cleanup prompt|confirm|paths [--cleanup-app NAME | --cleanup-paths PATHS] --cleanup-description PURPOSE [--cleanup-grace 0-300] [--delivery tracked]] | prepareLaunch ID --paths PATHS [--foreground-last] | launch ID --paths PATHS --launch-id DIGEST [--foreground-last] | group|submitgroup --project NAME --suites CSV --budget-seconds N --request-id ID | view ID | observe ID [--screenshot] | status ID [--user-urgency urgent|normal] [--impact blocking|background] [--needed-by ISO8601] | cancel ID | stop ID | claim ID | remind ID --wait SECONDS | recover --wait SECONDS | delivered ID --offer ID | review ID --offer ID --choice keep|showUac|showConsoleUac [--batch ID]'
    }
    $identity = Get-RdpExecutionIdentity
    if ($command -eq 'sessions') {
        if ($args.Count -ne 1) { throw 'sessions takes no arguments.' }
        $console = Get-IsolatedConsoleSessionId
        $rows = @(foreach ($row in Get-IsolatedTestSessions) {
            $eligible = $row.Id -gt 0 -and $row.Id -ne $console -and $row.Id -ne $identity.Session -and $row.State -eq 0 -and
                $row.Protocol -eq 2 -and !$row.Error -and (Test-IsolatedSessionSid $row.UserSid)
            [pscustomobject]@{id=$row.Id;account=$row.Account;userSid=$row.UserSid;state=$row.State;protocol=$row.Protocol;eligible=$eligible;error=$row.Error}
        })
        Write-RdpReply $rows
        exit 0
    }

    $config = Get-RdpConfiguration
    if ($config.submitterSids -notcontains $identity.UserSid) { throw 'No registered inbox for this account.' }
    if ($command -in 'desktop','release') {
        if ($args.Count -ne 1) { throw "$command takes no arguments." }
        if ($command -eq 'desktop') { Write-RdpReply (Get-RdpDesktopInfo $config $identity) }
        else { Write-RdpReply (Stop-RdpManagedDesktop $config $identity (Get-RdpTask $config)) }
        exit 0
    }
    if ($command -eq 'projects') {
        if ($args.Count -ne 1) { throw 'projects takes no arguments.' }
        # Discovery only. Resolve-RdpSuite verifies the complete snapshot on submission.
        $projects = @(foreach ($file in Get-ChildItem -LiteralPath $config.registryRoot -File -Filter '*.json' | Sort-Object Name) {
            $record = Read-RdpJson $file.FullName
            if ($record.submitterSids -notcontains $identity.UserSid) { continue }
            Assert-RdpName $record.project
            $manifest = Read-RdpJson (Join-Path $record.snapshotRoot $record.manifest)
            if ($record.project -cne $file.BaseName -or $manifest.project -cne $record.project -or $manifest.version -ne 1) {
                throw "Invalid registration: $($file.Name)"
            }
            [pscustomobject]@{project=$record.project; suites=@($manifest.suites.PSObject.Properties.Name); snapshot=$record.snapshot}
        })
        Write-RdpReply $projects
        exit 0
    }
    $inbox = Join-Path $config.stateRoot ('inbox\' + $identity.UserSid)
    if ($command -in 'preflight','preview','authorizeexternal','submitexternal') {
        . "$PSScriptRoot\External.ps1"
        $reply=Invoke-RdpExternalCommand $config $identity $inbox $args
        if ($command -ne 'submitexternal') { Write-RdpReply $reply; exit 0 }
        # Submit and replay both return through the regular status checks.
        $command='status'
        $args=@('status',$reply)
    }
    if ($command -in 'compare','compare-worker') {
        . "$PSScriptRoot\Group.ps1"
        . "$PSScriptRoot\LegacyGroup.ps1"
        try {
            if ($command -eq 'compare-worker') {
                if ($args.Count -ne 6 -or ![RdpTest.QueueStore]::ValidId($args[5])) { throw 'Invalid comparison worker arguments.' }
                $null=Invoke-RdpFrameComparison $config $identity $inbox $args[1] $args[2] ([int]$args[3]) $args[4] -ExpectedGrant $args[5]
                exit 0
            }
            if ($args.Count -ne 9 -or $args[1] -cne '--prebuilt-snapshot' -or $args[3] -cne '--on-demand-snapshot' -or
                $args[5] -cne '--budget-seconds' -or $args[6] -cnotmatch '\A[1-9][0-9]{0,3}\z' -or $args[7] -cne '--request-id') {
                throw 'Expected compare --prebuilt-snapshot ID --on-demand-snapshot ID --budget-seconds N --request-id ID'
            }
            $reply=Invoke-RdpFrameComparison $config $identity $inbox $args[2] $args[4] ([int]$args[6]) $args[8] -Background
            Write-RdpReply $reply
            exit ([int]$reply.exitCode)
        } catch {
            if ($_.Exception.Message -cne 'Comparison approval required.') { throw }
            [Console]::Error.WriteLine('Comparison approval required.')
            exit 6
        }
    }
    if ($command -in 'group','submitgroup','group-worker','comparesuites','stages') {
        if ($command -eq 'group' -and $args.Count -eq 11 -and $args[1] -ceq '--project' -and $args[2] -ceq 'framerai' -and
            $args[3] -ceq '--prebuilt-snapshot' -and $args[5] -ceq '--on-demand-snapshot' -and
            $args[7] -ceq '--budget-seconds' -and $args[8] -cmatch '\A[1-9][0-9]{0,3}\z' -and $args[9] -ceq '--request-id') {
            . "$PSScriptRoot\Group.ps1"
            . "$PSScriptRoot\LegacyGroup.ps1"
            $reply=Invoke-RdpFrameComparison $config $identity $inbox $args[4] $args[6] ([int]$args[8]) $args[10]
            Write-RdpReply $reply
            exit ([int]$reply.exitCode)
        }
        . "$PSScriptRoot\Group.ps1"
        try {
            if ($command -in 'comparesuites','stages') {
                $staged=$command -eq 'stages'
                $field=if ($staged) { '--stages' } else { '--runs' }
                if ($args.Count -ne 7 -or $args[1] -cne $field -or $args[3] -cne '--budget-seconds' -or
                    $args[4] -cnotmatch '\A[1-9][0-9]{0,3}\z' -or $args[5] -cne '--request-id') { throw 'Invalid comparison arguments.' }
                $reply=Invoke-RdpGroup $config $identity $inbox $null $args[2] ([int]$args[4]) $args[6] -Comparison -Staged:$staged -Background
                Write-RdpReply $reply
                exit ([int]$reply.exitCode)
            }
            if ($command -eq 'group-worker') {
                if ($args.Count -ne 6 -or $args[3] -cnotmatch '\A[1-9][0-9]{0,3}\z' -or
                    $args[5] -cnotmatch '\A[A-F0-9]{64}\z') { throw 'Invalid group worker arguments.' }
                $staged=$args[1] -ceq '@stages'
                $compare=$staged -or $args[1] -ceq '@compare'
                $name=if (!$compare) { $args[1] }
                $null=Invoke-RdpGroup $config $identity $inbox $name $args[2] ([int]$args[3]) $args[4] -Comparison:$compare -Staged:$staged -ExpectedBinding $args[5]
                exit 0
            }
            if ($args.Count -ne 9 -or $args[1] -cne '--project' -or $args[3] -cne '--suites' -or
                $args[5] -cne '--budget-seconds' -or $args[6] -cnotmatch '\A[1-9][0-9]{0,3}\z' -or
                $args[7] -cne '--request-id' -or ![RdpTest.QueueStore]::ValidId($args[8])) {
                throw 'Expected group or submitgroup --project NAME --suites CSV --budget-seconds N --request-id ID'
            }
            $reply=Invoke-RdpGroup $config $identity $inbox $args[2] $args[4] ([int]$args[6]) $args[8] -Background:($command -eq 'submitgroup')
        } catch {
            if ($_.Exception.Message -cne 'Group approval required.') { throw }
            [Console]::Error.WriteLine('Group approval required.')
            exit 6
        }
        Write-RdpReply $reply
        exit ([int]$reply.exitCode)
    }
    if ($command -in 'observe','view') {
        $capture = $command -eq 'observe' -and $args.Count -eq 3 -and $args[2] -ceq '--screenshot'
        if (($args.Count -ne 2 -and !$capture) -or $args[1] -cnotmatch '\A[0-9a-f]{32}\z' -or $args[1] -ceq ('0'*32)) {
            throw 'Usage: observe JOB_ID [--screenshot] | view JOB_ID'
        }
        $reply = Get-RdpObservation $config $identity $inbox $args[1] $capture -View:($command -eq 'view')
        Write-RdpReply $reply
        if (!$reply.observed -and !$reply.viewing) { exit 4 }
        exit 0
    }
    if ($command -in 'preparelaunch','launch') {
        $prepare=$command -eq 'preparelaunch'
        $expected=if ($prepare) {4} else {6}
        $focus=$args.Count -eq ($expected+1) -and $args[-1] -ceq '--foreground-last'
        if ($args[1] -cnotmatch '\A[a-f0-9]{32}\z' -or $args[2] -cne '--paths' -or !$args[3] -or
            (!$focus -and $args.Count -ne $expected) -or (!$prepare -and (
            $args[4] -cne '--launch-id' -or $args[5] -cnotmatch '\A[A-F0-9]{64}\z'))) {
            throw 'Use prepareLaunch with the job and paths, then launch only for that exact choice.'
        }
        $reply=Invoke-RdpLaunch $config $identity $inbox $args[1] $args[3] $args[5] -ForegroundLast:$focus
        Write-RdpReply $reply
        if ($reply.state -notin 'awaitingLaunchChoice','started') { exit 4 }
        exit 0
    }
    if ($command -in 'queue','resources','pause','resumequeue','allowhandoff','prioritize') {
        $guardId=$null
        if ($command -in 'allowhandoff','prioritize') {
            if ($args.Count -ne 2 -or ![RdpTest.QueueStore]::ValidId($args[1])) { throw 'Specify the original job ID.' }
            $guardId=$args[1]
        } elseif ($args.Count -ne 1) { throw "$command takes no arguments." }
        $gate=Enter-RdpLifecycle -QueueOnly
        try {
            $turns=@(Get-RdpTurns $config $identity $inbox)
            if ($command -notin 'queue','resources') {
                Set-RdpQueueControl $command $inbox $identity $turns $guardId
                $turns=@(Get-RdpTurns $config $identity $inbox)
            }
            $view=Get-RdpQueueControl $inbox $turns
        } finally { Exit-RdpLifecycle $gate }
        if ($command -eq 'queue') { Add-RdpQueueEstimates $config $inbox $identity.UserSid $turns $view.items $view.paused }
        if ($command -eq 'resources') { Add-RdpResourceSamples $view }
        Write-RdpReply $view
        exit 0
    }
    if ($command -eq 'drain') {
        if ($args.Count -ne 1) { throw 'Unexpected coordinator arguments.' }
        Invoke-RdpCoordinator $config $identity $inbox
        exit 0
    }
    if ($command -eq 'claim') {
        if ($args.Count -ne 2 -or $args[1] -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Expected claim ID.' }
        Write-RdpReply (Receive-RdpReminders $config $identity $inbox 1 $args[1] -InitialOnly)
        exit 0
    }
    if ($command -eq 'recover') {
        if ($args.Count -ne 3 -or $args[1] -cne '--wait' -or $args[2] -cnotmatch '\A[0-9]{1,4}\z' -or
            [int]$args[2] -gt 7200) { throw 'Expected recover --wait SECONDS (0-7200).' }
        $batch=Receive-RdpReminders $config $identity $inbox ([int]$args[2])
        Write-RdpReply $batch
        if ($batch.waitExpired) { exit 3 }
        exit 0
    }
    if ($command -eq 'delivered') {
        if ($args.Count -ne 4 -or $args[2] -cne '--offer') { throw 'Expected delivered ID --offer ID.' }
        Write-RdpReply (Confirm-RdpReminderDelivery $config $identity $inbox $args[1] $args[3])
        exit 0
    }
    if ($command -eq 'remind') {
        if ($args.Count -ne 4 -or $args[1] -cnotmatch '\A[0-9a-f]{32}\z' -or $args[2] -cne '--wait' -or
            $args[3] -cnotmatch '\A[0-9]{1,5}\z' -or [int]$args[3] -gt 86400) { throw 'Expected remind ID --wait SECONDS' }
        $id=$args[1]
        $request=Read-RdpJson "$inbox\$id.json"
        if ($request.id -cne $id -or $identity.Elevated -or $request.originSessionId -ne $identity.Session -or
            $request.targetUserSid -cne $identity.UserSid -or !$request.confirmCleanup) { throw 'Use the original limited dispatcher and test ID.' }
        $status=Get-RdpStatus $config $request $inbox $identity.UserSid
        Add-RdpCleanupStatus $status $request
        if (!$status.PSObject.Properties['reviewPending']) { throw 'The test has no completed exit offer.' }
        $batch=$null
        if ($status.reminderPending -and [int]$args[3]) {
            $batch=Receive-RdpReminders $config $identity $inbox ([int]$args[3]) $id
        }
        $status=Get-RdpStatus $config $request $inbox $identity.UserSid
        Add-RdpCleanupStatus $status $request
        $status.reviewPending=$false
        $status | Add-Member NoteProperty reminderIssued $false
        $claimed=[bool]($batch.reminderClaimed -and $status.reminderPending)
        $status | Add-Member NoteProperty reminderClaimed $claimed
        if ($claimed) { $status | Add-Member NoteProperty reminderClaim $batch.items[0] }
        if (!$claimed -and $status.reminderPending -and [int]$args[3] -and !$batch.ownedElsewhere) {
            $status | Add-Member NoteProperty waitExpired $true
            Write-RdpReply $status
            exit 3
        }
        Write-RdpReply $status
        exit 0
    }
    if ($command -eq 'review') {
        $retry=$args.Count -in 7,9 -and $args[-1] -ceq '--retry-after-approval-timeout'
        $argc=$args.Count-[int]$retry
        if ($argc -notin 6,8 -or $args[2] -cne '--offer' -or $args[4] -cne '--choice' -or
            ($argc -eq 8 -and ($args[6] -cne '--batch' -or $args[7] -cnotmatch '\A[a-f0-9]{32}\z'))) {
            throw 'Expected review ID --offer ID --choice keep|showUac|showConsoleUac [--batch ID] [--retry-after-approval-timeout]'
        }
        $id=$args[1]
        $batch=if ($argc -eq 8) { $args[7] } else { '' }
        Submit-RdpReviewChoice $config $identity $inbox $id $args[3] $args[5] $batch -RetryAfterApprovalTimeout:$retry
        $request=Read-RdpJson "$inbox\$id.json"
        $status=Get-RdpStatus $config $request $inbox $identity.UserSid
        Add-RdpCleanupStatus $status $request
        Write-RdpReply $status
        if ($status.exitReview.state -in 'busy','unavailable') { exit 4 }
        exit 0
    }
    if ($command -in 'status','cancel','stop') {
        if ($args.Count -lt 2 -or $args[1] -cnotmatch '\A[0-9a-f]{32}\z') { throw "$command requires a canonical job ID." }
        $hints=@{}
        for ($i=2; $i -lt $args.Count; $i+=2) {
            $key=$args[$i]
            if ($command -ne 'status' -or $key -cnotin '--impact','--needed-by','--user-urgency' -or $i+1 -ge $args.Count -or $hints.ContainsKey($key)) {
                throw "Unexpected $command option."
            }
            $hints[$key]=[string]$args[$i+1]
        }
        if ($command -eq 'status') { $timing=New-RdpTimingContext $hints }
        $id = $args[1]
        if (Test-RdpGroupReceipt $inbox $id) {
            if ($command -ne 'status') { throw 'A group summary is read-only. Target the active child by ID.' }
            . "$PSScriptRoot\Group.ps1"
            $summary=Get-RdpGroupStatus $config $identity $inbox $id
            if ($summary.state -ceq 'queued' -and [IO.File]::Exists("$inbox\$id.turn.json")) {
                $gate=Enter-RdpLifecycle -QueueOnly
                try {
                    $turns=@(Get-RdpTurns $config $identity $inbox)
                    $item=Get-RdpQueueView $inbox $turns | Where-Object id -CEQ $id
                    if ($item.state -ceq 'queued' -and $item.mode -ceq 'group') {
                        $summary | Add-Member NoteProperty position $item.position
                        $summary | Add-Member NoteProperty prioritized $item.prioritized
                        if ($item.waitingClientAction) { $summary | Add-Member NoteProperty waitingClientAction $item.waitingClientAction }
                    }
                } finally { Exit-RdpLifecycle $gate }
            }
            Add-RdpStatusEstimate $config $inbox $identity.UserSid $summary $null $null $timing
            Write-RdpReply $summary
            exit ([int]$summary.exitCode)
        }
        if ($command -eq 'stop' -and ![IO.File]::Exists((Join-Path $inbox "$id.json"))) { throw 'Job has not been dispatched.' }
        $estimateTurns=$null
        $queued=Get-RdpQueueStatus $config $identity $inbox $id -EstimateTurns ([ref]$estimateTurns) -Cancel:($command -eq 'cancel')
        if ($queued -and $command -eq 'stop') { throw 'Job has no observed application.' }
        if ($queued) {
            if ($command -eq 'status') { Add-RdpStatusEstimate $config $inbox $identity.UserSid $queued $estimateTurns $null $timing }
            Write-RdpReply $queued
            exit ([int]$queued.exitCode)
        }
        if (![IO.File]::Exists((Join-Path $inbox "$id.json")) -and [IO.File]::Exists((Join-Path $inbox "$id.intake.json"))) {
            $record = Read-RdpIntake $inbox $id $identity
            if ($command -eq 'cancel' -and $record.reason -in 'interactiveRequired','manualPreparation') {
                $marker = [IO.File]::Open((Join-Path $inbox "$id.cancel"),'OpenOrCreate','Write','ReadWrite')
                $marker.Dispose()
            }
            # Resume may have published the request since our first lookup.
            if (![IO.File]::Exists((Join-Path $inbox "$id.json"))) { Write-RdpIntakeStatus $record $inbox }
        }
        $request = Read-RdpJson (Join-Path $inbox "$id.json")
        if ($request.id -cne $id) { throw 'Request identity mismatch.' }
        $status = Get-RdpStatus $config $request $inbox $identity.UserSid
        if ($request.coordinatorRecovered) { $status | Add-Member NoteProperty coordinatorRecovered $true -Force }
        if ([IO.File]::Exists("$inbox\$id.launch.claim")) {
            $launch=[pscustomobject]@{state='unconfirmed'}
            try {
                $saved=Read-RdpJson "$inbox\$id.launch.result.json"
                if ($saved.id -ceq $id -and $saved.session -eq $request.targetSessionId) { $launch=$saved }
            } catch { }
            $status | Add-Member NoteProperty launch $launch
        }
        if ($command -eq 'status') { Add-RdpStatusEstimate $config $inbox $identity.UserSid $status $null $request $timing }
        Add-RdpCleanupStatus $status $request -Stop:($command -eq 'stop')
        if ($command -eq 'stop') {
            Write-RdpReply $status
            $cleanup = $status.cleanup
            if ($cleanup -and !$cleanup.remaining -and !$cleanup.unknown -and !$cleanup.unconfirmed -and
                !$cleanup.recordError -and !$cleanup.observationError) { exit 0 }
            exit 4
        }
        if ($command -eq 'cancel' -and $null -eq $status.exitCode) {
            $marker = [IO.File]::Open((Join-Path $inbox "$id.cancel"),'OpenOrCreate','Write','ReadWrite')
            $marker.Dispose()
            $status | Add-Member -Name cancellationRequested -Value $true -MemberType NoteProperty
        }
        Write-RdpReply $status
        exit ([int]$status.exitCode)
    }

    $options = @{}
    $overrides = @{}
    $pending = $null
    $first = 1
    $allowed = @('--session','--wait','--desktop','--request-id')
    if ($command -eq 'run') { $allowed += @('--project','--suite','--set','--mode','--approval','--cleanup','--cleanup-app','--cleanup-paths','--cleanup-description','--cleanup-grace','--delivery','--high-load-apps') }
    if ($command -eq 'run') { $allowed += '--start-reserve-mib' }
    if ($command -eq 'refresh') { $allowed = @('--project','--suite') }
    if ($command -eq 'inspect') { $allowed = @('--project','--suite','--set') }
    if ($command -eq 'resume') {
        if ($args.Count -lt 2 -or $args[1] -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Resume requires a canonical waiting job ID.' }
        $id = $args[1]
        $pending = Read-RdpIntake $inbox $id $identity
        if ($pending.reason -notin 'interactiveRequired','manualPreparation' -or $pending.originSessionId -ne $identity.Session -or
            [IO.File]::Exists("$inbox\$id.json") -or [IO.File]::Exists("$inbox\$id.cancel") -or
            [IO.File]::Exists("$inbox\$id.turn.json") -or [IO.File]::Exists("$inbox\$id.queue-end.json")) {
            throw 'Job is not waiting in this origin session.'
        }
        $first = 2
        $allowed = @('--session','--wait','--cleanup','--cleanup-app','--cleanup-paths','--cleanup-description','--cleanup-grace','--delivery','--high-load-apps')
    }
    if ($command -in 'run','resume','probe') { $allowed+=@('--impact','--needed-by','--user-urgency') }
    for ($i=$first; $i -lt $args.Count; $i+=2) {
        $key = $args[$i]
        if ($key -cnotin $allowed -or $i+1 -ge $args.Count) { throw "Invalid or incomplete option: $key" }
        $value = [string]$args[$i+1]
        if ($key -eq '--set') {
            $parts = $value -split '=',2
            if ($parts.Count -ne 2 -or $overrides.ContainsKey($parts[0])) { throw 'Expected a unique --set NAME=VALUE.' }
            Assert-RdpName $parts[0]
            $overrides[$parts[0]] = $parts[1]
        } else {
            if ($options.ContainsKey($key)) { throw "Duplicate option: $key" }
            $options[$key] = $value
        }
    }
    $startReserve=Get-RdpStartReserve $options
    if ($command -eq 'refresh') {
        if ($identity.Elevated -or !$options['--project'] -or !$options['--suite']) { throw 'Refresh requires a limited caller, a snapshot manifest and a suite.' }
        $file = Get-Item -LiteralPath $options['--project']
        if ($file -isnot [IO.FileInfo] -or $file.Extension -ine '.json') { throw 'Refresh requires a snapshot JSON manifest.' }
        $suite = $options['--suite']
        Assert-RdpName $suite
        $refreshTurn=Enter-RdpLocalTurn $config $identity ([guid]::NewGuid().ToString('N')) 'refresh' (Read-RdpJson $file.FullName).project $suite
        try {
            $record = & "$PSScriptRoot\Register-Project.ps1" -Manifest $file.FullName -Submitter $identity.UserSid -Replace -RefreshSuite $suite | ConvertFrom-Json
        } finally { Exit-RdpLocalTurn $refreshTurn }
        Write-RdpReply ([pscustomobject]@{project=$record.project;suite=$suite;snapshot=$record.snapshot;refreshed=(!$record.unchanged);dispatched=$false})
        exit 0
    }
    # Planning hints apply only to the reply. Do not bind them to the
    # dispatch intent, the test command, approvals or a persisted request.
    $timing=New-RdpTimingContext $options
    $options.Remove('--impact')
    $options.Remove('--needed-by')
    $options.Remove('--user-urgency')
    if ($options.ContainsKey('--desktop') -and $options['--desktop'] -cnotin 'managed','auto','existing') { throw 'Expected --desktop managed, auto or existing.' }
    $keyId=$options['--request-id']
    if ($options.ContainsKey('--request-id') -and ($keyId -cnotmatch '\A[a-f0-9]{32}\z' -or $keyId -ceq [guid]::Empty.ToString('N'))) {
        throw 'Expected a canonical non-empty request ID.'
    }
    $waitSeconds = 1800
    if ($options.ContainsKey('--wait') -and (-not [int]::TryParse($options['--wait'],[ref]$waitSeconds) -or $waitSeconds -lt 0)) { throw 'Invalid wait duration.' }
    $session = -1
    if ($options.ContainsKey('--session') -and (-not [int]::TryParse($options['--session'],[ref]$session) -or $session -le 0)) { throw 'Invalid explicit session ID.' }
    $mode = $options['--mode']
    if ($mode -and $mode -cnotin 'auto','interactive','assisted') { throw 'Expected --mode auto, interactive or assisted.' }
    if ($mode -eq 'interactive' -and $options['--desktop'] -eq 'existing') {
        throw 'Do not combine --mode interactive with --desktop existing. Use --mode interactive --session <ID> for a dedicated visible RDP, or --mode interactive alone to wait.'
    }
    $guarded = $options.ContainsKey('--approval')
    $approvalId = $null
    if ($guarded -and ($options['--approval'] -cne 'auto' -or ($mode -and $mode -ne 'auto') -or
        $session -ne -1 -or ($options.ContainsKey('--desktop') -and $options['--desktop'] -ne 'managed'))) {
        throw '--approval auto requires managed automatic execution without an explicit session.'
    }
    if ($options.ContainsKey('--mode') -and (!$mode -or $options.ContainsKey('--desktop') -or
        ($session -ne -1 -and $mode -ne 'interactive'))) { throw 'Conflicting mode or desktop selection.' }
    if ($pending) {
        if ($session -le 0) { throw 'Resume requires a dedicated existing --session.' }
        $mode = 'interactive'
        $command = 'run'
    }
    $heavyNames=$null
    if ($options.ContainsKey('--high-load-apps')) {
        if ($command -ne 'run' -or $mode -ne 'interactive' -or $session -le 0) {
            throw '--high-load-apps requires a dedicated interactive session.'
        }
        $heavyNames=[string[]]$options['--high-load-apps'].Split('|')
        Assert-RdpHighLoadApps $heavyNames
    }
    $promptForCleanup=$options['--cleanup'] -ceq 'prompt'
    $perRun=$options['--cleanup'] -ceq 'paths'
    $confirmCleanup=$perRun -or $options['--cleanup'] -ceq 'confirm'
    $tracked=$options.ContainsKey('--delivery')
    if ($tracked -and (!$confirmCleanup -or $options['--delivery'] -cne 'tracked')) {
        throw '--delivery tracked requires --cleanup confirm or paths.'
    }
    $grace=60
    if ($options.ContainsKey('--cleanup-grace')) {
        if (!$confirmCleanup -or $options['--cleanup-grace'] -cnotmatch '\A(?:0|[1-9][0-9]{0,2})\z' -or
            [int]$options['--cleanup-grace'] -gt 300) {
            throw '--cleanup-grace requires confirm or paths and an integer from 0 to 300 seconds.'
        }
        $grace=[int]$options['--cleanup-grace']
    }
    if ($options.ContainsKey('--cleanup') -and ((!$promptForCleanup -and !$confirmCleanup) -or $session -le 0 -or
        $mode -cne 'interactive' -or $identity.UserSid -ne $config.targetSid)) {
        throw '--cleanup requires an explicit same-account interactive session and prompt, confirm or paths.'
    }
    if ($options.ContainsKey('--cleanup-paths') -ne $perRun -or ($perRun -and $options.ContainsKey('--cleanup-app'))) {
        throw 'Per-run paths and a registered companion are mutually exclusive.'
    }
    if ($perRun) {
        if ($identity.Elevated -or !(Test-RdpCleanupDescription $options['--cleanup-description'])) {
            throw 'Per-run paths need a limited dispatcher and a short purpose.'
        }
    } elseif ($confirmCleanup) {
        if ($options['--cleanup-app'] -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_-]{0,62}\.exe\z' -or
            !(Test-RdpCleanupDescription $options['--cleanup-description'])) {
            throw 'Expected --cleanup-app and a short single-line --cleanup-description (4-80 characters).'
        }
    } elseif ($options.ContainsKey('--cleanup-app') -or $options.ContainsKey('--cleanup-description')) {
        throw 'Companion options require --cleanup confirm.'
    }
    $managedOnly = $options['--desktop'] -eq 'managed' -or (!$options.ContainsKey('--desktop') -and $session -eq -1)
    if ($managedOnly -and $session -ne -1) { throw 'Cannot combine --desktop managed with --session.' }
    $project = $null
    $suite = $null
    $snapshot = $null
    $manifest = $null
    if ($session -eq $identity.Session) { throw 'The calling session cannot run a test.' }
    $intent=$null
    $interactive = $mode -eq 'interactive'
    if ($command -in 'run','inspect') {
        if ($pending) {
            $project = $pending.project
            $suite = $pending.suite
            Assert-RdpName $project
            Assert-RdpName $suite
            $overrides = $pending.overrides
        } else {
            $project = $options['--project']
            $suite = $options['--suite']
        }
        if (!$project -or !$suite) { throw 'Specify --project and --suite.' }
        if ($project -match '[\\/.]') {
            $manifest = Get-Item -LiteralPath $project -ErrorAction Stop
            $project = (Read-RdpJson $manifest.FullName).project
        }
        $bound = Resolve-RdpSuite $config $project $suite $identity.UserSid ([pscustomobject]$overrides) -ManifestFile $manifest
        $snapshot = $bound.Snapshot
        if ($pending -and $snapshot -cne $pending.snapshot) { throw 'The waiting snapshot changed. Cancel and submit a new job.' }
        $requirements = Get-RdpRequirements $bound
        if ($perRun) {
            if ($bound.CleanupTarget -or !$requirements.requiresInteraction -or $requirements.requiresAdministrator) {
                throw 'Use per-run paths only for interactive suites without a registered companion.'
            }
            $targets=@(New-RdpRunTargets $options['--cleanup-paths'])
            $plan=[pscustomobject]@{targets=$targets;image=$null;registration=$bound.RegistrationId;description=$options['--cleanup-description']}
            if ($targets.Count -eq 1) { $plan.image=$targets[0].image }
        } elseif ($confirmCleanup -and (!$bound.CleanupTarget -or $bound.CleanupTarget.image -cne $options['--cleanup-app'] -or
            !$requirements.requiresInteraction -or $requirements.requiresAdministrator)) {
            throw 'No matching registered companion. Use manual exit review with --cleanup prompt.'
        }
        $approval = Get-RdpAutoApproval $config $project $suite $identity.UserSid $bound $requirements ([pscustomobject]$overrides)
        if ($guarded -and $identity.Elevated) { throw 'Auto-approval requires a limited caller.' }
        if ($command -eq 'inspect') {
            Write-RdpReply ([pscustomobject]@{project=$project;suite=$suite;snapshot=$snapshot;requirements=$requirements
                autoApproval=$approval;cleanupTarget=$bound.CleanupTarget;highLoadApps=$bound.HighLoadApps
                allowConsole=[bool]$bound.AllowConsole;desktopProbe=[bool]$bound.DesktopProbe
                recommendedMode=$(if ($requirements.requiresAdministrator) {'unsupported'} elseif ($requirements.requiresInteraction) {'interactive'} else {'auto'})})
            exit 0
        }
        $interactive = $interactive -or $requirements.requiresInteraction
        $block = if ($requirements.requiresAdministrator) { 'elevationRequired' }
                 elseif ($guarded -and !$approval.approved) { 'approvalRequired' }
                 elseif ($mode -eq 'assisted') { 'manualPreparation' }
                 elseif ($interactive -and $session -lt 1) { 'interactiveRequired' }
        if ($block) {
            if ($pending) { throw 'Requirements changed while waiting. Cancel and resubmit.' }
            $id=if ($keyId) { $keyId } else { [guid]::NewGuid().ToString('N') }
            if ($keyId) { $intent=Get-RdpIntent @($identity.Session,$command,$project,$suite,$snapshot,$mode,$session,$options['--desktop'],$guarded,$block,([pscustomobject]$overrides)) }
            if ($keyId -and $promptForCleanup) { $intent=Get-RdpIntent @($intent,'cleanup-prompt') }
            $record = [ordered]@{id=$id;intent=$intent;reason=$block;autoApproval=$approval;project=$project;suite=$suite;snapshot=$snapshot;requirements=$requirements
                submitterSid=$identity.UserSid;originSessionId=$identity.Session;overrides=[pscustomobject]$overrides;created=[DateTime]::UtcNow.ToString('o')}
            $gate=Enter-RdpLifecycle
            try {
                if ([IO.File]::Exists("$inbox\$id.group.json") -or [IO.File]::Exists("$inbox\$id.json") -or [IO.File]::Exists("$inbox\$id.turn.json") -or
                    [IO.File]::Exists("$inbox\$id.queue-end.json")) { throw 'Request already submitted. Check status with the original ID.' }
                if ([IO.File]::Exists("$inbox\$id.intake.json")) {
                    $record=Read-RdpIntake $inbox $id $identity
                    if (!$intent -or $record.intent -cne $intent) { throw 'Request ID already used for a different submission.' }
                } else { Write-RdpJson (Join-Path $inbox "$id.intake.json") $record }
            } finally { Exit-RdpLifecycle $gate }
            Write-RdpIntakeStatus $record $inbox
        }
        if ($guarded) { $approvalId = $approval.grantId }
    }
    if ($identity.Elevated) { throw 'Submit from a limited session.' }
    $task = Get-RdpTask $config
    $gate = Enter-RdpLifecycle
    try {
        $duplicate=$false
        if (!$pending) { $id=if ($keyId) { $keyId } else { [guid]::NewGuid().ToString('N') } }
        if ($keyId) {
            if ([IO.File]::Exists("$inbox\$id.group.json")) { throw 'Reserved request ID.' }
            $intent=Get-RdpIntent @($identity.Session,$command,$project,$suite,$snapshot,$mode,
                $session,$options['--desktop'],$approvalId,$guarded,([pscustomobject]$overrides))
            if ($promptForCleanup) { $intent=Get-RdpIntent @($intent,'cleanup-prompt') }
            if ($perRun) { $intent=Get-RdpIntent @($intent,'cleanup-paths',$plan) }
            elseif ($confirmCleanup) { $intent=Get-RdpIntent @($intent,'cleanup-confirm',$bound.CleanupTarget,$options['--cleanup-description']) }
            if ($confirmCleanup) { $intent=Get-RdpIntent @($intent,'cleanup-grace',$grace) }
            if ($tracked) { $intent=Get-RdpIntent @($intent,'tracked-delivery') }
            if ($heavyNames) { $intent=Get-RdpIntent @($intent,'high-load',$options['--high-load-apps']) }
            if ($startReserve) { $intent=Get-RdpIntent @($intent,'start-reserve-mib',$startReserve) }
            $known=if ([IO.File]::Exists("$inbox\$id.json")) { Read-RdpJson "$inbox\$id.json" }
                elseif ([IO.File]::Exists("$inbox\$id.turn.json")) { (Read-RdpJson "$inbox\$id.turn.json").request }
                elseif ([IO.File]::Exists("$inbox\$id.queue-end.json")) { Read-RdpJson "$inbox\$id.queue-end.json" }
            if ($known) {
                if ($known.intent -cne $intent) { throw 'Request ID already used for a different submission.' }
                $duplicate=$true
                if ($guarded -and $known.managed -and [IO.File]::Exists("$inbox\$id.turn.json") -and
                    ![IO.File]::Exists("$inbox\$id.json")) {
                    $null=Resume-RdpCoordinator $config $identity $inbox @(Get-RdpTurns $config $identity $inbox) -Id $id
                }
            } elseif ([IO.File]::Exists("$inbox\$id.intake.json") -or [IO.File]::Exists("$inbox\$id.turn.json") -or
                [RdpTest.QueueStore]::DispatchEvidence("$inbox\$id") -or [IO.Directory]::Exists("$($config.stateRoot)\jobs\$id")) {
                throw 'Reserved request ID.'
            }
        }
        if (!$duplicate) {
            $select = @{OriginSessionId=$identity.Session;ConsoleSessionId=(Get-IsolatedConsoleSessionId);SessionId=$session}
            try { $target = Get-RdpSubmissionTarget $config $identity $select ($options['--desktop'] -eq 'existing') $managedOnly $gate }
            catch {
                $blocker=$_.Exception.Data['desktopBlocker']
                if (!$blocker -or $pending) { throw }
                # There is no FIFO turn or target yet. Keep a terminal receipt
                # so reconnecting clients cannot accidentally start a new job.
                $rejected=[ordered]@{id=$id;mode=$command;intent=$intent;project=$project;suite=$suite;snapshot=$snapshot
                    state='environmentFailed';stage='desktop';reason='desktopUnavailable';exitCode=1
                    dispatched=$false;autoApproved=$false;processExitCode=$null;session=$null
                    finished=[DateTimeOffset]::UtcNow.ToString('o');desktopBlocker=$blocker}
                Write-RdpJson "$inbox\$id.queue-end.json" $rejected
                Write-RdpReply $rejected
                exit 1
            }
            if ($target.UserSid -ne $config.targetSid) { throw "Session $($target.Id) has no registered worker in this installation." }
            $select.SessionId = $target.Id
            $select.ConsoleSessionId = Get-IsolatedConsoleSessionId
            $target = Select-IsolatedTestSession -Sessions @(Get-IsolatedTestSessions) -User $config.targetSid @select
            $live = Get-RdpLiveHost (Get-RdpHostPath $config $identity)
            $managed = $null -ne $live -and $live.session -eq $target.Id
            if ($interactive -and $managed) { throw 'Interactive work needs a visible dedicated RDP, not a managed viewer.' }
            if ($managedOnly -and !$managed) { throw 'The managed viewer is no longer available.' }
            $ownerToken = $null
            if ($managed) {
                $ownerToken = $live.token
                $stop = [Threading.EventWaitHandle]::OpenExisting("Local\RdpTestRunner.Stop.$($live.token)")
                try { if ($stop.WaitOne(0)) { throw 'The desktop is being released.' } } finally { $stop.Dispose() }
                $refresh = [Threading.EventWaitHandle]::OpenExisting("Local\RdpTestRunner.Refresh.$($live.token)")
                try { $null = $refresh.Set() } finally { $refresh.Dispose() }
            }
            if ($pending) {
                if ([IO.File]::Exists("$inbox\$id.json") -or [IO.File]::Exists("$inbox\$id.cancel") -or
                    [IO.File]::Exists("$inbox\$id.turn.json") -or [IO.File]::Exists("$inbox\$id.queue-end.json")) { throw 'Waiting request was consumed or cancelled.' }
            }
            $request = [pscustomobject]@{version=1;id=$id;mode=$command;originSessionId=$identity.Session;targetSessionId=$target.Id
                targetUserSid=$target.UserSid;targetAccount=$target.Account;allowCurrent=$false;project=$project;suite=$suite
                snapshot=$snapshot;requireAutoApproval=$guarded;approvalId=$approvalId;interactive=$interactive;managed=$managed;ownerToken=$ownerToken;overrides=[pscustomobject]$overrides;intent=$intent;requestedAt=$null}
            if ($heavyNames) { $request | Add-Member NoteProperty highLoadApps $heavyNames }
            if ($promptForCleanup) { $request | Add-Member NoteProperty promptForCleanup $true }
            if ($confirmCleanup) { $request | Add-Member NoteProperty cleanupGraceSeconds $grace }
            if ($tracked) { $request | Add-Member NoteProperty trackDelivery $true }
            if ($perRun) { $request | Add-Member NoteProperty confirmCleanup $plan }
            elseif ($confirmCleanup) {
                $request | Add-Member NoteProperty confirmCleanup ([pscustomobject]@{
                    image=$bound.CleanupTarget.image;registration=$bound.RegistrationId;description=$options['--cleanup-description']
                })
            }
            if ($startReserve) { $request | Add-Member NoteProperty startReserveMiB $startReserve }
            Add-RdpSubmission $config $identity $inbox $request $task
        }
    } finally { Exit-RdpLifecycle $gate }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $estimateTurns=$null
        $status=Get-RdpQueueStatus $config $identity $inbox $id -EstimateTurns ([ref]$estimateTurns)
        if (!$status) {
            $request=Read-RdpJson "$inbox\$id.json"
            $status=Get-RdpStatus $config $request $inbox $identity.UserSid
            if ($request.coordinatorRecovered) { $status | Add-Member NoteProperty coordinatorRecovered $true -Force }
            if ($null -ne $status.exitCode -or $timer.Elapsed.TotalSeconds -ge $waitSeconds) {
                Add-RdpCleanupStatus $status $request
            }
        }
        if ($null -ne $status.exitCode) { Write-RdpReply $status; exit ([int]$status.exitCode) }
        if ($timer.Elapsed.TotalSeconds -ge $waitSeconds) {
            Add-RdpStatusEstimate $config $inbox $identity.UserSid $status $estimateTurns $request $timing
            if ($waitSeconds -eq 0) { Write-RdpReply $status; exit 0 }
            $status | Add-Member -Name waitExpired -Value $true -MemberType NoteProperty
            Write-RdpReply $status
            exit 3
        }
        Start-Sleep -Milliseconds 250
    } while ($true)
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
