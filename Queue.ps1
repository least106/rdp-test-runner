#requires -Version 5.1
# The C# core owns queue state and scheduling. These adapters preserve existing
# JSON and project callbacks, including the synchronous legacy entry points.
if (!('RdpTest.QueueStore' -as [type])) {
    if (!(Get-Command Get-RdpCoreSources -CommandType Function -ErrorAction SilentlyContinue)) {
        . "$PSScriptRoot\Session.ps1"
    }
    Initialize-IsolatedTestSessionApi
}

function Get-RdpIntent([object[]]$Fields) {
    $json=ConvertTo-Json -Depth 8 -Compress -InputObject $Fields
    $hash=[Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($json))).Replace('-','') }
    finally { $hash.Dispose() }
}

function Get-RdpQueueOwner([Diagnostics.Process]$Process) {
    [pscustomobject]@{pid=$Process.Id;start=$Process.StartTime.ToUniversalTime().Ticks}
}

# A completed test can briefly retain its original FIFO position. Derive the
# deadline from the worker's immutable offer, never from a poll or a reply.
function Get-RdpHandoffUntil($Job,$Source,$Inbox) {
    $seconds=$Source.cleanupGraceSeconds
    $id=$Job.id
    if (!$Source.confirmCleanup -or !(Test-IsolatedInteger $seconds) -or $seconds -le 0 -or $seconds -gt 300 -or
        $Job.exitReview.state -cne 'awaitingChoice' -or $Job.exitReview.reminded -or
        ![IO.File]::Exists("$Inbox\$id.turn.json") -or [IO.File]::Exists("$Inbox\$id.choice.json") -or
        [IO.File]::Exists("$Inbox\$id.cancel")) { return }
    [RdpTest.QueueStore]::Deadline([DateTimeOffset]::UtcNow,$Job.exitReview.offeredAt,$seconds)
}

function Test-RdpExitObserved($Review,$Cleanup) {
    foreach ($target in Get-RdpExitInstances $Review) {
        if (@($Cleanup.apps | Where-Object {
            $_.pid -eq $target.pid -and $_.created -ceq $target.created -and
            ($_.exitObservedAt -or $_.approved) }).Count) { return $true }
    }
    return $false
}

# A manual pause belongs to this installation and submitter. It does not
# cancel work, approve cleanup, or silently release an application guard.
function Test-RdpQueuePaused([string]$Inbox) {
    return [RdpTest.QueueStore]::Paused($Inbox)
}

function Get-RdpGuardState($App,[int]$Session) {
    Initialize-RdpActivity
    $state=Get-RdpAppState $App $Session
    if ($state -ne 'unknown' -or [int]$App.pid -le 4) { return $state }
    # A different session may be denied a process handle even after exit.
    # Check the local live process list independently. Only a missing PID or
    # an identity mismatch clears this hold. This grants no exit permission.
    try { $p=[Diagnostics.Process]::GetProcessById([int]$App.pid) }
    catch [ArgumentException] { return 'exited' }
    try {
        if ($p.SessionId -ne $Session) { return 'replaced' }
        if ($p.StartTime.ToFileTimeUtc().ToString() -cne $App.created) { return 'replaced' }
        return 'present'
    } catch { return 'unknown' }
    finally { $p.Dispose() }
}

function Get-RdpHandoffBlockers($Job) {
    $guard=$Job.handoffGuard
    if (!$guard) { return }
    if ($guard.observationError) {
        [pscustomobject]@{jobId=$Job.id;session=$Job.session;state='unknown';reason=$guard.observationError}
    }
    foreach ($app in $guard.instances) {
        # A quick process identity check only. Never wait for a user, sample
        # counters, run a suite, or infer an exit from access denied here.
        try { $state=Get-RdpGuardState $app $Job.session }
        catch { $state='unknown' }
        if ($state -in 'exited','replaced') { continue }
        [pscustomobject]@{jobId=$Job.id;session=$Job.session;state=$state;image=$app.image
            pid=$app.pid;created=$app.created;highLoad=$app.highLoad;fullscreen=$app.fullscreen}
    }
}

function Add-RdpGuardStatus($Status,$Inbox) {
    if (!$Status.handoffGuard) { return }
    $base="$Inbox\$($Status.id)"
    $overridden=[IO.File]::Exists("$base.allow.json")
    $live=@(if (!$overridden -and [IO.File]::Exists("$base.turn.json")) { Get-RdpHandoffBlockers $Status })
    $Status | Add-Member NoteProperty handoffBlocked ([bool]$live.Count)
    $Status | Add-Member NoteProperty blockingApps $live
    $Status | Add-Member NoteProperty handoffOverridden $overridden
}

# Called under the lifecycle gate. A release is scoped to the original
# guarded turn only. It never approves a Windows request or resumes a pause.
function Set-RdpQueueControl($Command,$Inbox,$Identity,$Turns,[string]$Id) {
    if ($Identity.Elevated) { throw 'Use a limited dispatcher for queue controls.' }
    $note=@{at=[DateTime]::UtcNow.ToString('o');originSessionId=$Identity.Session;submitterSid=$Identity.UserSid}
    if ($Command -eq 'allowhandoff') { $note.id=$Id }
    $tickets=@($Turns | ForEach-Object { $_.queueTicket })
    [RdpTest.QueueStore]::Control($Inbox,$Command.ToLowerInvariant(),$tickets,$Identity.Session,$Id,
        {param($path) Write-RdpJson $path $note})
}

function Get-RdpQueueControl($Inbox,$Turns) {
    $apps=@(foreach ($turn in $Turns) { if ($turn.handoffBlocked) { $turn.blockingApps } })
    [pscustomobject]@{paused=(Test-RdpQueuePaused $Inbox);handoffBlocked=[bool]$apps.Count;blockingApps=$apps
        count=$Turns.Count;items=@(Get-RdpQueueView $Inbox $Turns)}
}

# Explicit diagnostics only. No background sampler or performance-based kill
# policy. A missing counter is unknown, never zero or evidence of an exit.
function Add-RdpResourceSamples($View) {
    $apps=@($View.blockingApps|Where-Object { $_.pid -gt 4 })
    if (!$apps.Count) { return }
    $engines=@()
    $memory=@()
    try { $engines=@(Get-CimInstance -ClassName Win32_PerfFormattedData_GPUPerformanceCounters_GPUEngine -Property Name,UtilizationPercentage -OperationTimeoutSec 3 -ErrorAction Stop) } catch {}
    try { $memory=@(Get-CimInstance -ClassName Win32_PerfFormattedData_GPUPerformanceCounters_GPUProcessMemory -Property Name,DedicatedUsage -OperationTimeoutSec 3 -ErrorAction Stop) } catch {}
    foreach ($app in $apps) {
        $sample=[ordered]@{workingSetBytes=$null;gpuPeakEnginePercent=$null;dedicatedGpuBytes=$null;available=$false}
        $app | Add-Member NoteProperty resources $sample
        try {
            $proc=Get-CimInstance -ClassName Win32_Process -Filter "ProcessId = $([int]$app.pid)" -Property SessionId,CreationDate,WorkingSetSize -OperationTimeoutSec 3 -ErrorAction Stop
            if (!$proc -or $proc.SessionId -ne $app.session -or !$proc.CreationDate -or
                [math]::Abs($proc.CreationDate.ToFileTimeUtc()-[long]$app.created) -ge 10) { continue }
            if ($app.state -eq 'unknown') { $app.state='present' }
            $sample.workingSetBytes=[long]$proc.WorkingSetSize
            $sample.available=$true
            $pattern="pid_$($app.pid)_*"
            $gpu=@($engines | Where-Object Name -like $pattern)
            $mem=@($memory | Where-Object Name -like $pattern)
            if ($gpu.Count) { $sample.gpuPeakEnginePercent=($gpu | Measure-Object UtilizationPercentage -Maximum).Maximum }
            if ($mem.Count) { $sample.dedicatedGpuBytes=($mem | Measure-Object DedicatedUsage -Sum).Sum }
        } catch { $sample.available=$false }
    }
}

function Read-RdpTicket($Path,$Records) {
    $record=Read-RdpJson $Path
    $item=[RdpTest.Ticket]::new($record.id,$record.kind,$record.sequence,$record.queuedAt)
    $item.Submitter=$record.submitterSid
    $item.Origin=$record.originSessionId
    $item.Owner=$record.owner.pid
    $item.Started=$record.owner.start
    $item.Background=$record.background -is [bool] -and $record.background
    $item.TaskName=$record.taskName
    $Records[$item.Id]=$record
    return $item
}

function Set-RdpTicketEvidence($Item,$Record,$Config,$Identity,$Inbox) {
    $id=$Item.Id
    $request=Read-RdpJson "$Inbox\$id.json"
    if ($request.id -cne $id) { throw 'Queue request identity mismatch.' }
    $status=Get-RdpStatus $Config $request $Inbox $Identity.UserSid
    $Item.Completed=$null -ne $status.exitCode
    if (!$Item.Completed) { $Item.WorkerState=$status.state; return }
    if ($Record.kind -cne 'run') { return }
    $until=Get-RdpHandoffUntil $status $request $Inbox
    if ($status.handoffGuard -and ![IO.File]::Exists("$Inbox\$id.allow.json")) {
        $blockers=@(Get-RdpHandoffBlockers $status)
        if ($blockers.Count) {
            $Item.Blocked=$true
            $Item.HoldUntil=$until
            $Record | Add-Member NoteProperty blockingApps $blockers
            return
        }
    }
    if (!$until -or $Record.originSessionId -ne $request.originSessionId -or
        !(Test-RdpExitOffer $status $request $Identity.UserSid $request.originSessionId $status.exitReview.offerId)) { return }
    if ([IO.File]::Exists("$Inbox\$id.cleanup.json")) {
        try { $seen=Read-RdpJson "$Inbox\$id.cleanup.json" } catch { return }
        if ($seen.id -ceq $id -and $seen.session -eq $status.session -and
            (Test-RdpExitObserved $status.exitReview $seen)) { return }
    }
    $Item.HoldUntil=$until
}

function Test-RdpLegacyBusy([string]$TaskName) {
    $service=New-Object -ComObject Schedule.Service
    $service.Connect()
    Test-RdpTaskBusy ($service.GetFolder('\').GetTask($TaskName))
}

function Get-RdpTurns($Config,$Identity,$Inbox) {
    $records=@{}
    $active=[RdpTest.QueueStore]::Reconcile($Inbox,$Identity.UserSid,
        { param($path) Read-RdpTicket $path $records },
        { param($item) Set-RdpTicketEvidence $item $records[$item.Id] $Config $Identity $Inbox },
        { param($name) Test-RdpLegacyBusy $name },
        { param($key,$why) Stop-RdpTurn $Inbox $records[$key] $why })
    foreach ($ticket in $active) {
        $record=$records[$ticket.Id]
        # Only decorate returned objects. Never serialize this transient projection.
        $record | Add-Member NoteProperty queueTicket $ticket
        if ($ticket.Blocked) { $record | Add-Member NoteProperty handoffBlocked $true }
        if ($ticket.HoldUntil) { $record | Add-Member NoteProperty handoffUntil $ticket.HoldUntil }
        if ($ticket.WorkerState) { $record | Add-Member NoteProperty workerState $ticket.WorkerState }
        $record
    }
}

function Stop-RdpTurn($Inbox,$Turn,$Reason,[string]$Detail) {
    $id = $Turn.id
    if ([IO.File]::Exists("$Inbox\$id.json")) { throw 'Cannot replace a dispatched result.' }
    $state='environmentFailed'; $code=1
    if ($Reason -eq 'userCancelled') { $state='cancelled'; $code=125 }
    if ($Reason -eq 'queueTimeout') { $state='timedOut'; $code=124 }
    Write-RdpJson "$Inbox\$id.queue-end.json" ([ordered]@{
        id=$id;state=$state;exitCode=$code;reason=$Reason;error=$Detail;stage='queue';dispatched=$false
        sequence=$Turn.sequence;queuedAt=$Turn.queuedAt;finished=[DateTimeOffset]::UtcNow.ToString('o')
        project=$Turn.project;suite=$Turn.suite;snapshot=$Turn.request.snapshot;intent=$Turn.request.intent
        autoApproved=$false;processExitCode=$null;session=$null})
    [IO.File]::Delete("$Inbox\$id.turn.json")
}

function Test-RdpUpdateTurn($Turn) {
    $Turn.kind -ceq 'refresh' -and $Turn.project -ceq 'rdp-test-runner' -and $Turn.suite -ceq 'update'
}

function Get-RdpQueueView($Inbox,$Turns) {
    $index=0
    foreach ($turn in $Turns) {
        $id=$turn.id
        $index++
        $state=$turn.queueTicket.State
        $wait = [Math]::Max(0,[int]([DateTimeOffset]::UtcNow - [DateTimeOffset]$turn.queuedAt).TotalSeconds)
        # Keep the on-disk refresh ticket readable by pre-upgrade dispatchers.
        $mode=if (Test-RdpUpdateTurn $turn) { 'update' } else { $turn.kind }
        [pscustomobject]@{id=$id;position=$index;sequence=$turn.sequence;state=$state;mode=$mode
            project=$turn.project;suite=$turn.suite;queuedAt=$turn.queuedAt;ageSeconds=$wait;handoffUntil=$turn.handoffUntil}
    }
}

function New-RdpTurn($Identity,$Id,$Kind,$Project,$Suite,$Turns) {
    $now=[DateTimeOffset]::UtcNow
    $previous=if ($Turns.Count) { [long]$Turns[-1].sequence } else { 0L }
    $order=[RdpTest.QueueStore]::NextSequence($now,$previous)
    [pscustomobject]@{id=$Id;kind=$Kind;project=$Project;suite=$Suite;queuedAt=$now.ToString('o');sequence=$order
        submitterSid=$Identity.UserSid;originSessionId=$Identity.Session;request=$null;taskName=$null
        owner=(Get-RdpQueueOwner ([Diagnostics.Process]::GetCurrentProcess()))}
}

function Test-RdpDispatchAvailable($Config,$Task) {
    [RdpTest.Scheduler]::Available((Test-RdpTaskBusy $Task), $Config.sharedLockFile)
}

# The viewer used by a managed test must close on its own idle policy.
# Later callers keep that viewer alive and are already bound to its logon.
# Let those callers finish rather than closing their desktop or deadlocking.
function Test-RdpUpdateViewer($Config,$Identity) {
    $path=Get-RdpHostPath $Config $Identity
    if (![IO.File]::Exists($path)) { return $false }
    Test-RdpHostSignal (Read-RdpHostReceipt $path)
}

function Invoke-RdpQueuePump($Config,$Identity,$Inbox,$Task,$Join) {
    $context=@{}
    $localId=if ($Join) { $Join.id } else { '' }
    [RdpTest.Scheduler]::Pump($Inbox,$Identity.Session,$localId,
        { $context.gate=Enter-RdpLifecycle },
        { Exit-RdpLifecycle $context.gate },
        {
            $queue=@(Get-RdpTurns $Config $Identity $Inbox)
            if ($Join.timer -and $Join.timer.Elapsed.TotalSeconds -ge $Join.timeout) {
                throw [TimeoutException]::new("Update queue timeout: $localId")
            }
            if ($Join -and !$Join.joined) {
                $row=New-RdpTurn $Identity $Join.id $Join.kind $Join.project $Join.suite $queue
                $row.taskName=$Join.taskName
                Write-RdpJson "$Inbox\$($row.id).turn.json" $row
                $Join.joined=$true
                $Join.sequence=$row.sequence
                $Join.queuedAt=$row.queuedAt
                $queue=@(Get-RdpTurns $Config $Identity $Inbox)
                if ($queue.Count -gt 1) { [Console]::Error.WriteLine("Queued $($row.id) at position $($queue.Count)") }
            }
            $context.viewer=$Join.timer -and $queue.Count -and $queue[0].id -ceq $localId -and
                (Test-RdpUpdateViewer $Config $Identity)
            if ($context.viewer -and $queue.Count -gt 1 -and
                @($queue | Where-Object { !(Test-RdpUpdateTurn $_) }).Count) {
                $path="$Inbox\$localId.turn.json"
                $row=Read-RdpJson $path
                $row.sequence=[RdpTest.QueueStore]::NextSequence([DateTimeOffset]::UtcNow,$queue[-1].sequence)
                Write-RdpJson $path $row -Replace
                $Join.sequence=$row.sequence
                $queue=@(Get-RdpTurns $Config $Identity $Inbox)
            }
            $context.rows=$queue
            return ,([RdpTest.Ticket[]]@($queue | ForEach-Object { $_.queueTicket }))
        },
        { !$context.viewer -and (Test-RdpDispatchAvailable $Config $Task) },
        {
            param($key)
            $head=$context.rows[0]
            if ($key -cne $head.id) { throw 'Queue head changed.' }
            Invoke-RdpDispatch $Config $Identity $Inbox $head $Task
        })
}

function Enter-RdpLocalTurn($Config,$Identity,[string]$Id,[string]$Kind,[string]$Project,[string]$Suite,[string]$TaskName,
        [string]$UpdateRoot,[ValidateRange(1,7200)][int]$TimeoutSeconds=7200) {
    if (![RdpTest.QueueStore]::ValidId($Id) -or $Kind -cnotin 'legacy','refresh' -or
        $Config.submitterSids -notcontains $Identity.UserSid -or $Identity.Elevated) { throw 'Invalid local queue participant.' }
    $inbox=Join-Path $Config.stateRoot "inbox\$($Identity.UserSid)"
    $join=@{id=$Id;kind=$Kind;project=$Project;suite=$Suite;taskName=$TaskName;joined=$false}
    if ($UpdateRoot) {
        if (!(Test-RdpUpdateTurn $join) -or $TaskName -or $Config.stateRoot -ine (Join-Path $UpdateRoot 'state')) {
            throw 'Invalid update reservation.'
        }
        $task=Get-RdpTask $Config $UpdateRoot
        $join.timer=[Diagnostics.Stopwatch]::StartNew()
        $join.timeout=$TimeoutSeconds
        # Maintenance must not keep an otherwise idle managed viewer alive.
        $signal=$null
    } else {
        $task=Get-RdpTask $Config
        $signal=[Threading.EventWaitHandle]::new($true,'ManualReset','Local\RdpTestRunner.QueueActive')
    }
    try {
        Invoke-RdpQueuePump $Config $Identity $inbox $task $join
        return [pscustomobject]@{id=$Id;inbox=$inbox;sequence=$join.sequence;queuedAt=$join.queuedAt;taskName=$TaskName;signal=$signal}
    } catch {
        if ($signal) { $signal.Dispose() }
        if ($join.joined) {
            $gate=Enter-RdpLifecycle
            try { [RdpTest.QueueStore]::Retire($inbox,$Id,$true) } finally { Exit-RdpLifecycle $gate }
        }
        throw
    }
}

function Exit-RdpLocalTurn($Turn) {
    if (!$Turn) { return }
    $gate=Enter-RdpLifecycle
    try {
        $base="$($Turn.inbox)\$($Turn.id)"
        if ($Turn.taskName) {
            $service=New-Object -ComObject Schedule.Service
            $service.Connect()
            if (Test-RdpTaskBusy ($service.GetFolder('\').GetTask($Turn.taskName))) {
                # Keep the slot after a timeout. Only a confirmed idle task can retire it.
                $record=Read-RdpJson "$base.turn.json"
                $record.owner=[pscustomobject]@{pid=0;start=0}
                Write-RdpJson "$base.turn.json" $record -Replace
                return
            }
        }
        [IO.File]::Delete("$base.turn.json")
        [IO.File]::Delete("$base.local")
    } finally { if ($Turn.signal) { $Turn.signal.Dispose() }; Exit-RdpLifecycle $gate }
}

function Get-RdpQueueStatus($Config,$Identity,$Inbox,$Id,[switch]$Cancel) {
    if ([IO.File]::Exists("$Inbox\$Id.json")) { return }
    $gate=Enter-RdpLifecycle -QueueOnly
    try {
        if ([IO.File]::Exists("$Inbox\$Id.json")) { return }
        $update="$($Config.stateRoot)\updates\$Id\result.json"
        if ([IO.File]::Exists($update)) {
            $result=Read-RdpJson $update
            if ($Cancel -or $result.id -cne $Id -or $result.mode -cne 'update' -or
                $result.submitterSid -cne $Identity.UserSid -or $result.exitCode -notin 0,1,124) {
                throw 'Invalid or completed update.'
            }
            return $result
        }
        if ([IO.File]::Exists("$Inbox\$Id.turn.json")) {
            $turns=@(Get-RdpTurns $Config $Identity $Inbox)
            $current=@($turns | Where-Object id -CEQ $Id)
            if ($current.Count) {
                $turn=$current[0]
                if ($turn.kind -in 'legacy','refresh' -and ($Cancel -or !(Test-RdpUpdateTurn $turn))) { throw 'Use the original local command for this synchronous operation.' }
                if ($Cancel) { Stop-RdpTurn $Inbox $turn 'userCancelled' }
                else {
                    $view=Get-RdpQueueView $Inbox $turns | Where-Object id -CEQ $Id
                    $view | Add-Member NoteProperty paused (Test-RdpQueuePaused $Inbox)
                    $view | Add-Member NoteProperty handoffBlocked ([bool]$turns[0].handoffBlocked)
                    if ($turns[0].handoffBlocked) { $view | Add-Member NoteProperty blockedByJob $turns[0].id }
                    $view | Add-Member NoteProperty exitCode $null
                    $view | Add-Member NoteProperty stage 'queue'
                    $view | Add-Member NoteProperty dispatched $false
                    $view | Add-Member NoteProperty snapshot $turn.request.snapshot
                    return $view
                }
            }
        }
        if ([IO.File]::Exists("$Inbox\$Id.queue-end.json")) {
            $result=Read-RdpJson "$Inbox\$Id.queue-end.json"
            if ($result.id -cne $Id -or $result.dispatched -ne $false -or $result.exitCode -notin 1,124,125 -or
                $result.state -cnotin 'environmentFailed','timedOut','cancelled') { throw 'Invalid queue failure.' }
            return $result
        }
    } finally { Exit-RdpLifecycle $gate }
}

function Publish-RdpTurn($Config,$Identity,$Inbox,$Turn,$Task) {
    $request=$Turn.request
    $id=$Turn.id
    if ($request.allowCurrent -isnot [bool] -or $request.managed -isnot [bool] -or
        $request.requireAutoApproval -isnot [bool] -or !(Test-IsolatedInteger $request.originSessionId) -or
        !(Test-IsolatedInteger $request.targetSessionId)) { throw 'Unexpected queued identity.' }
    $plan=[RdpTest.DispatchRequest]@{
        Id=$id;Kind=$Turn.kind;Mode=$request.mode;RequestId=$request.id;Submitter=$Turn.submitterSid
        TargetSid=$request.targetUserSid;Origin=$request.originSessionId;Target=$request.targetSessionId
        AllowCurrent=$request.allowCurrent;Interactive=[bool]$request.interactive;Managed=$request.managed
        RequireApproval=$request.requireAutoApproval
    }
    $plan.Validate($Identity.Session,$Identity.UserSid,$Config.targetSid)
    $target=Select-IsolatedTestSession -Sessions @(Get-IsolatedTestSessions) -OriginSessionId $Identity.Session -ConsoleSessionId (Get-IsolatedConsoleSessionId) -SessionId $request.targetSessionId -User $Config.targetSid
    $live=Get-RdpLiveHost (Get-RdpHostPath $Config $Identity)
    $managed=$null -ne $live -and $live.session -eq $target.Id
    $plan.CheckOwner($target.Account,$request.targetAccount,$managed,$live.token,$request.ownerToken)
    if ($request.mode -eq 'run') {
        $suite=Resolve-RdpSuite $Config $request.project $request.suite $Identity.UserSid $request.overrides
        if ($suite.Snapshot -cne $request.snapshot) { throw 'The queued snapshot changed.' }
        $needs=Get-RdpRequirements $suite
        if ($needs.requiresAdministrator -or ($needs.requiresInteraction -and !$request.interactive)) { throw 'Test requirements changed.' }
        if ($request.requireAutoApproval) {
            $check=Get-RdpAutoApproval $Config $request.project $request.suite $Identity.UserSid $suite $needs $request.overrides
            if (!$managed -or !$check.approved -or $check.grantId -cne $request.approvalId) { throw 'Queued approval is no longer valid.' }
        }
    }
    $receipt=$plan.Publish($Inbox,{
        param($stamp)
        $request.requestedAt=$stamp
        Write-RdpJson "$Inbox\$id.json" $request
    },{
        param($key,$flags,$session,$sid)
        ($Task.RunEx($key,$flags,$session,$sid)).InstanceGuid
    })
    Write-RdpJson "$Inbox\$id.dispatch.json" $receipt
}

function Invoke-RdpDispatch($Config,$Identity,$Inbox,$Turn,$Task) {
    try { Publish-RdpTurn $Config $Identity $Inbox $Turn $Task }
    catch {
        if ([IO.File]::Exists("$Inbox\$($Turn.id).json")) { throw }
        Stop-RdpTurn $Inbox $Turn 'dispatchRejected' $_.Exception.Message
    }
}

function Start-RdpCoordinator($Turns,$Identity,$Inbox) {
    $existing=[RdpTest.Scheduler]::Coordinator(@($Turns | ForEach-Object { $_.queueTicket }),$Identity.Session)
    if ($existing) { return [pscustomobject]@{pid=$existing.Owner;start=$existing.Started} }
    # Use the independent Windows launch path. A child inheriting the CLI's
    # output handles can prevent the caller from receiving its queued receipt.
    # Fixed trusted script and verb. Job data never enters the command line.
    $argsList='-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $PSScriptRoot + '\rdp-test.ps1" drain'
    $process=Start-Process -FilePath (Get-RdpPowerShell) -ArgumentList $argsList -WindowStyle Hidden -WorkingDirectory $PSScriptRoot -PassThru
    try { Get-RdpQueueOwner $process } finally { $process.Dispose() }
}

function Add-RdpSubmission($Config,$Identity,$Inbox,$Request,$Task) {
    $turns=@(Get-RdpTurns $Config $Identity $Inbox)
    if ($Request.mode -notin 'probe','run') { throw 'Exit review requires an explicit decision.' }
    $turn=New-RdpTurn $Identity $Request.id $Request.mode $Request.project $Request.suite $turns
    $ready=[RdpTest.Scheduler]::CanStart($Inbox,@($turns | ForEach-Object { $_.queueTicket }),$Request.id,
        { Test-RdpDispatchAvailable $Config $Task })
    if (!$ready) {
        $turn.owner=Start-RdpCoordinator $turns $Identity $Inbox
        $turn | Add-Member NoteProperty background $true
    }
    Write-RdpSubmission $Config $Identity $Inbox $Request $Task $turn $ready ($turns.Count+1)
}

# Both callers already own the lifecycle gate. Reviews are always immediate.
function Write-RdpSubmission($Config,$Identity,$Inbox,$Request,$Task,$Turn,[bool]$Ready,[int]$Position) {
    $turn.request=$Request
    $Request | Add-Member NoteProperty queuedAt $turn.queuedAt
    $Request | Add-Member NoteProperty sequence $turn.sequence
    Write-RdpJson "$Inbox\$($turn.id).turn.json" $turn
    if ($ready) { Invoke-RdpDispatch $Config $Identity $Inbox $turn $Task }
    [Console]::Error.WriteLine("Job $($turn.id) -> session $($Request.targetSessionId), FIFO $Position")
}

. "$PSScriptRoot\ExitChoices.ps1"

function Invoke-RdpCoordinator($Config,$Identity,$Inbox) {
    if ($Identity.Elevated) { throw 'Only a limited coordinator may dispatch.' }
    $task=Get-RdpTask $Config
    $signal=[Threading.EventWaitHandle]::new($true,'ManualReset','Local\RdpTestRunner.QueueActive')
    try { Invoke-RdpQueuePump $Config $Identity $Inbox $task $null }
    finally { $signal.Dispose() }
}
