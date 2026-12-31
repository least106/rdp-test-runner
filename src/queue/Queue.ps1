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
    Get-RdpObservedAppState $App $Session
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
    if ($Command -eq 'prioritize') {
        $target=$Turns | Where-Object id -CEQ $Id
        $group=$target.kind -cin 'legacy','refresh' -and $target.suite -ceq 'group' -and
            [IO.File]::Exists("$Inbox\$Id.group.json")
        if ($group) {
            $summary=Read-RdpJson "$Inbox\$Id.group.json"
            if ($summary.id -cne $Id -or $summary.originSessionId -ne $Identity.Session -or
                $summary.state -cne 'queued' -or $summary.mode -cne 'group' -or $null -ne $summary.exitCode) {
                throw 'Only a complete queued group may be prioritized.'
            }
        }
        $order=[RdpTest.QueueStore]::PriorityFor(@($Turns | ForEach-Object { $_.queueTicket }),$Identity.Session,$Id,$group)
        if ($target.priorityOrder -eq $order) { return }
        # Read the undecorated ticket under the same lifecycle gate. Sequence,
        # admission time, job identity, owner and all request fields stay intact.
        $path="$Inbox\$Id.turn.json"
        $raw=Read-RdpJson $path
        if ($raw.id -cne $Id -or $raw.submitterSid -cne $Identity.UserSid -or $raw.originSessionId -ne $Identity.Session -or
            $raw.sequence -ne $target.sequence -or $raw.priorityOrder -ne 0 -or $raw.owner.pid -ne $target.owner.pid -or
            $raw.owner.start -ne $target.owner.start) { throw 'The queued test changed.' }
        $raw.priorityOrder=$order
        Write-RdpJson $path $raw -Replace
        return
    }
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
    $item.Recoverable=$record.recovery.attempts -is [int] -or $record.recovery.attempts -is [long]
    $item.Recoverable=$item.Recoverable -and $record.recovery.attempts -eq 0 -and $item.Owner -gt 0 -and $item.Started -gt 0
    if ($null -ne $record.priorityOrder) {
        if (!(Test-IsolatedInteger $record.priorityOrder) -or $record.priorityOrder -lt 0) { throw 'Invalid queue priority.' }
        $item.PriorityOrder=$record.priorityOrder
    }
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

function Stop-RdpTurn($Inbox,$Turn,$Reason,[string]$Detail,$DesktopBlocker=$null) {
    $id = $Turn.id
    if ([IO.File]::Exists("$Inbox\$id.json")) { throw 'Cannot replace a dispatched result.' }
    $state='environmentFailed'; $code=1
    if ($Reason -eq 'userCancelled') { $state='cancelled'; $code=125 }
    if ($Reason -eq 'queueTimeout') { $state='timedOut'; $code=124 }
    $result=[ordered]@{
        id=$id;state=$state;exitCode=$code;reason=$Reason;error=$Detail;stage='queue';dispatched=$false
        sequence=$Turn.sequence;queuedAt=$Turn.queuedAt;finished=[DateTimeOffset]::UtcNow.ToString('o')
        project=$Turn.project;suite=$Turn.suite;snapshot=$Turn.request.snapshot;intent=$Turn.request.intent
        autoApproved=$false;processExitCode=$null;session=$null}
    if ($Turn.recovery.attempts -eq 1) { $result.coordinatorRecovered=$true }
    if ($DesktopBlocker) {
        $result.desktopBlocker=$DesktopBlocker
        $result.error='The queued managed desktop is no longer available.'
    }
    Write-RdpJson "$Inbox\$id.queue-end.json" $result
    [IO.File]::Delete("$Inbox\$id.turn.json")
}

function Test-RdpUpdateTurn($Turn) {
    $Turn.kind -ceq 'refresh' -and $Turn.project -ceq 'rdp-test-runner' -and $Turn.suite -ceq 'update'
}

function Read-RdpSharedReceipt([string]$Path,[switch]$OpenGroup) {
    $share=[IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    $stream=Invoke-RdpReceiptIO {
        if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked queue record.' }
        [IO.File]::Open($Path,'Open','Read',$share)
    } -OpenGroup:$OpenGroup
    try {
        $reader=[IO.StreamReader]::new($stream)
        try { $text=$reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }
    ConvertFrom-RdpJson $text
}

function Test-RdpGroupReceipt($Inbox,[string]$Id) {
    $path="$Inbox\$Id.group.json"
    if ([IO.File]::Exists($path)) { return $true }
    if ([IO.File]::Exists("$Inbox\$Id.json")) { return $false }
    # ReplaceFile can hide the summary name while a group owns its slot.
    # A ticket only identifies the reader. Get-RdpGroupStatus still verifies
    # the actual receipt, origin and (on replay) original submission intent.
    $ticket="$Inbox\$Id.turn.json"
    if ([IO.File]::Exists($ticket)) {
        try {
            $turn=Read-RdpSharedReceipt $ticket
            if ($turn.id -ceq $Id -and $turn.kind -cin 'legacy','refresh' -and $turn.suite -ceq 'group') { return $true }
        } catch [IO.FileNotFoundException] { } # Concurrent retirement or priority update.
    }
    # A finished group commits its last summary before retiring its ticket.
    return [IO.File]::Exists($path)
}

function Get-RdpQueueView($Inbox,$Turns) {
    $index=0
    $handoffAhead=$false
    foreach ($turn in $Turns) {
        $id=$turn.id
        $index++
        $state=$turn.queueTicket.State
        $wait = [Math]::Max(0,[int]([DateTimeOffset]::UtcNow - [DateTimeOffset]$turn.queuedAt).TotalSeconds)
        # Keep the on-disk refresh ticket readable by pre-upgrade dispatchers.
        $mode=if (Test-RdpUpdateTurn $turn) { 'update' }
            elseif ($turn.kind -cin 'refresh','legacy' -and $turn.suite -ceq 'group' -and [IO.File]::Exists("$Inbox\$id.group.json")) { 'group' }
            else { $turn.kind }
        $row=[ordered]@{id=$id;position=$index;sequence=$turn.sequence;state=$state;mode=$mode;prioritized=($turn.priorityOrder -gt 0)
            recoveryPending=$turn.queueTicket.RecoveryPending;coordinatorRecovered=($turn.recovery.attempts -eq 1)
            project=$turn.project;suite=$turn.suite;queuedAt=$turn.queuedAt;ageSeconds=$wait;handoffUntil=$turn.handoffUntil}
        # Only advise followers. An exit choice or review says nothing about UAC delivery.
        if ($mode -ceq 'review' -or $state -cin 'blockedByApps','awaitingExitChoice') { $handoffAhead=$true }
        elseif ($handoffAhead -and $state -ceq 'queued') { $row.waitingClientAction='waitForHandoff' }
        [pscustomobject]$row
    }
}

function Get-RdpNextSequence($Turns,[DateTimeOffset]$Now) {
    $previous=0L
    foreach ($turn in $Turns) { $previous=[Math]::Max($previous,[long]$turn.sequence) }
    [RdpTest.QueueStore]::NextSequence($Now,$previous)
}

function New-RdpTurn($Identity,$Id,$Kind,$Project,$Suite,$Turns) {
    $now=[DateTimeOffset]::UtcNow
    $order=Get-RdpNextSequence $Turns $now
    [pscustomobject]@{id=$Id;kind=$Kind;project=$Project;suite=$Suite;queuedAt=$now.ToString('o');sequence=$order;priorityOrder=0L
        submitterSid=$Identity.UserSid;originSessionId=$Identity.Session;request=$null;taskName=$null
        owner=(Get-RdpQueueOwner ([Diagnostics.Process]::GetCurrentProcess()))}
}

function Get-RdpStartReserve($Options) {
    if (!$Options.ContainsKey('--start-reserve-mib')) { return 0 }
    $text=$Options['--start-reserve-mib']
    if ($PSVersionTable.PSVersion.Major -ne 7 -or $text -cnotmatch '\A[1-9][0-9]{3,6}\z' -or
        [int]$text -lt 2561 -or [int]$text -gt 1051136) { throw 'Invalid start memory reserve.' }
    [int]$text
}

function Get-RdpCapacitySample {
    if (!('SandboxLab.HostBudget' -as [type])) { Add-Type -Path "$PSScriptRoot\HostBudget.cs" }
    [SandboxLab.HostBudget]::Sample()
}

# Only dual-lane clients request a final check. An unavailable sample keeps
# the original turn pending. No sleep between retries inside the lifecycle lock.
function Test-RdpStartCapacity($Request,$Context,$Turn) {
    if (!$Request -or !$Request.PSObject.Properties['startReserveMiB']) { return $true }
    $need=$Request.startReserveMiB
    if (!(Test-IsolatedInteger $need) -or $need -lt 2561 -or $need -gt 1051136) { return $false }
    if ($Context -and $Context.blockedId -ceq $Request.id -and $Context.retry.ElapsedMilliseconds -lt 3000) { return $false }
    try {
        $sample=Get-RdpCapacitySample
        if ($null -ne $sample.CpuPercent -and $sample.CpuPercent -ge 0 -and $sample.CpuPercent -lt 85 -and
            $sample.FreeMiB -ge $need -and $sample.CommitFreeMiB -ge $need) {
            # Only keep the successful, final sample. It is published with the
            # original request, never used as a substitute for a fresh check.
            $Turn|Add-Member NoteProperty startCapacity ([ordered]@{
                sampledAt=[DateTimeOffset]::UtcNow.ToString('o');requiredMiB=$need
                freeMiB=$sample.FreeMiB;commitFreeMiB=$sample.CommitFreeMiB;cpuPercent=$sample.CpuPercent
            }) -Force
            return $true
        }
    } catch { [Console]::Error.WriteLine("Capacity sample unavailable: $($_.Exception.Message)") }
    if ($Context) { $Context.blockedId=$Request.id; $Context.retry=[Diagnostics.Stopwatch]::StartNew() }
    $false
}

function Test-RdpDispatchAvailable($Config,$Task,$Timing) {
    $busy=Test-RdpTaskBusy $Task
    $available=[RdpTest.Scheduler]::Available($busy, $Config.sharedLockFile)
    if ($Timing -and !$available) {
        if ($busy) { $Timing.taskBusyChecks++ } else { $Timing.sharedLockBusyChecks++ }
    }
    return $available
}

# The viewer used by a managed test must close on its own idle policy.
# Later callers keep that viewer alive and are already bound to its logon.
# Let those callers finish rather than closing their desktop or deadlocking.
function Test-RdpUpdateViewer($Config,$Identity) {
    $background=Join-Path $Config.stateRoot 'background'
    if([IO.File]::Exists("$background\owner.json")){return $true}
    if([IO.File]::Exists("$background\instance.lock")){
        try{[IO.File]::Open("$background\instance.lock",'Open','Read','ReadWrite').Dispose()}
        catch [IO.IOException]{return $true}
    }
    $path=Get-RdpHostPath $Config $Identity
    if (![IO.File]::Exists($path)) { return $false }
    Test-RdpHostSignal (Read-RdpHostReceipt $path)
}

function Invoke-RdpQueuePump($Config,$Identity,$Inbox,$Task,$Join) {
    $context=@{pumpAt=[DateTimeOffset]::UtcNow.ToString('o');cycle=[Diagnostics.Stopwatch]::new()}
    $localId=if ($Join) { $Join.id } else { '' }
    [RdpTest.Scheduler]::Pump($Inbox,$Identity.Session,$localId,
        {
            $context.cycle.Restart()
            $context.gate=Enter-RdpLifecycle
            $context.gateWaitMs=$context.cycle.ElapsedMilliseconds
        },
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
                if ($Join.onJoined) { & $Join.onJoined $row }
                $queue=@(Get-RdpTurns $Config $Identity $Inbox)
                if ($queue.Count -gt 1) { [Console]::Error.WriteLine("Queued $($row.id) at position $($queue.Count)") }
            }
            $context.viewer=$Join.timer -and $queue.Count -and $queue[0].id -ceq $localId -and
                (Test-RdpUpdateViewer $Config $Identity)
            if ($context.viewer -and $queue.Count -gt 1 -and
                @($queue | Where-Object { !(Test-RdpUpdateTurn $_) }).Count) {
                $path="$Inbox\$localId.turn.json"
                $row=Read-RdpJson $path
                $row.sequence=Get-RdpNextSequence $queue ([DateTimeOffset]::UtcNow)
                Write-RdpJson $path $row -Replace
                $Join.sequence=$row.sequence
                $queue=@(Get-RdpTurns $Config $Identity $Inbox)
            }
            if (Resume-RdpCoordinator $Config $Identity $Inbox $queue -Drain:(!$Join) -RunnerRoot $Join.updateRoot) {
                $queue=@(Get-RdpTurns $Config $Identity $Inbox)
            }
            $context.rows=$queue
            return ,([RdpTest.Ticket[]]@($queue | ForEach-Object { $_.queueTicket }))
        },
        {
            if ($context.viewer) { return $false }
            if ($localId) { return Test-RdpDispatchAvailable $Config $Task }
            # Only the head reaches this callback. Keep counters across retries,
            # but report the gate and scan of the actual dispatch cycle.
            if ($context.head -cne $context.rows[0].id) {
                $context.head=$context.rows[0].id
                $context.timing=[RdpTest.DispatchTiming]@{pumpAt=$context.pumpAt;headAt=[DateTimeOffset]::UtcNow.ToString('o')}
            }
            $timing=$context.timing
            $timing.gateWaitMs=$context.gateWaitMs
            $timing.scanMs=$context.cycle.ElapsedMilliseconds-$timing.gateWaitMs
            $context.cycle.Restart()
            $available=(Test-RdpDispatchAvailable $Config $Task $timing) -and
                (Test-RdpStartCapacity $context.rows[0].request $context $context.rows[0])
            $timing.availabilityMs=$context.cycle.ElapsedMilliseconds
            return $available
        },
        {
            param($key)
            $head=$context.rows[0]
            if ($key -cne $head.id) { throw 'Queue head changed.' }
            Invoke-RdpDispatch $Config $Identity $Inbox $head $Task $context.timing
        },(Join-Path $Config.stateRoot 'jobs'))
}

function Enter-RdpLocalTurn($Config,$Identity,[string]$Id,[string]$Kind,[string]$Project,[string]$Suite,[string]$TaskName,
        [string]$UpdateRoot,[ValidateRange(1,7200)][int]$TimeoutSeconds=7200,[scriptblock]$OnJoined) {
    if (![RdpTest.QueueStore]::ValidId($Id) -or $Kind -cnotin 'legacy','refresh' -or
        $Config.submitterSids -notcontains $Identity.UserSid -or $Identity.Elevated) { throw 'Invalid local queue participant.' }
    # Only the synchronous, same-process adapter can lend its active ticket.
    # No environment flag or on-disk request can turn a regular call into a child.
    if ($Kind -ceq 'legacy' -and (Get-Variable -Name RdpLegacyBatch -ValueOnly -ErrorAction SilentlyContinue)) {
        return Enter-RdpLegacyItem $RdpLegacyBatch $Config $Identity $Id $Project $Suite $TaskName
    }
    $inbox=Join-Path $Config.stateRoot "inbox\$($Identity.UserSid)"
    $join=@{id=$Id;kind=$Kind;project=$Project;suite=$Suite;taskName=$TaskName;joined=$false;onJoined=$OnJoined}
    if ($UpdateRoot) {
        if (!(Test-RdpUpdateTurn $join) -or $TaskName -or $Config.stateRoot -ine (Join-Path $UpdateRoot 'state')) {
            throw 'Invalid update reservation.'
        }
        $task=Get-RdpTask $Config $UpdateRoot
        $join.updateRoot=$UpdateRoot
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
        $clock=if ($Kind -ceq 'legacy') { [Diagnostics.Stopwatch]::StartNew() }
        return [pscustomobject]@{id=$Id;inbox=$inbox;sequence=$join.sequence;queuedAt=$join.queuedAt;taskName=$TaskName;signal=$signal
            project=$Project;suite=$Suite;occupancy=$clock}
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
    if ($Turn.PSObject.Properties['groupId']) { return }
    $gate=Enter-RdpLifecycle
    try {
        $base="$($Turn.inbox)\$($Turn.id)"
        if ($Turn.PSObject.Properties['groupOrigin']) {
            # Do not retire a replacement reservation after losing ownership.
            if (![IO.File]::Exists("$base.turn.json")) { return }
            $record=Read-RdpJson "$base.turn.json"
            $self=Get-RdpQueueOwner ([Diagnostics.Process]::GetCurrentProcess())
            if ($record.id -cne $Turn.id -or $record.sequence -ne $Turn.sequence -or
                $record.originSessionId -ne $Turn.groupOrigin -or $record.owner.pid -ne $self.pid -or
                $record.owner.start -ne $self.start -or $record.taskName -cne $Turn.taskName) { return }
        }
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
        $recordTiming=$Turn.occupancy -and $Turn.occupancy.IsRunning
        if ($recordTiming) { $Turn.occupancy.Stop() }
    } finally { if ($Turn.signal) { $Turn.signal.Dispose() }; Exit-RdpLifecycle $gate }
    if ($recordTiming) { Save-RdpLegacyDuration $Turn }
}

# Older synchronous clients do not publish worker results here. Keep a
# bounded, per-inbox history of slot occupancy only, without command data.
function Get-RdpLegacyDurations($Inbox) {
    try {
        $record=Read-RdpTimingRecord "$Inbox\legacy-durations.json"
        if (!$record -or $record.samples -isnot [array] -or $record.samples.Count -gt 64) { return }
        foreach ($s in $record.samples) {
            if ($s.project -isnot [string] -or $s.suite -isnot [string] -or
                $s.project -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z' -or
                $s.suite -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z' -or
                ($s.seconds -isnot [double] -and !(Test-IsolatedInteger $s.seconds)) -or
                $s.seconds -le 0 -or $s.seconds -gt 86400) { continue }
            $end=[DateTimeOffset]::MinValue
            if (![DateTimeOffset]::TryParseExact($s.finished,'o',[Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::None,[ref]$end)) { continue }
            [pscustomobject]@{project=$s.project;suite=$s.suite;seconds=$s.seconds;finished=$end.ToString('o')}
        }
    } catch { return }
}

function Save-RdpLegacyDuration($Turn) {
    # Best effort after handoff. A missing or locked sample never holds up
    # the queue, changes the caller's result, or triggers a retry.
    try {
        $file=[IO.FileInfo]::new("$($Turn.inbox)\legacy-durations.json")
        if ($file.Directory.Attributes -band [IO.FileAttributes]::ReparsePoint) { return }
        if ($file.Exists -and (($file.Attributes -band [IO.FileAttributes]::ReparsePoint) -or $file.Length -gt 65536)) { return }
        Assert-RdpName $Turn.project
        Assert-RdpName $Turn.suite
        $sample=[ordered]@{project=$Turn.project;suite=$Turn.suite;seconds=$Turn.occupancy.Elapsed.TotalSeconds
            finished=[DateTimeOffset]::UtcNow.ToString('o')}
        $recent=@($sample)+@(Get-RdpLegacyDurations $Turn.inbox | Select-Object -First 63)
        Write-RdpJson $file.FullName @{samples=$recent} -Replace:$file.Exists
    } catch { return }
}


# Display-only estimates. Work from the captured FIFO order after releasing
# the lifecycle lock. Never consult history in the pump or the worker.
function Get-RdpTimingMode($Request) {
    if ($Request.mode -ceq 'probe') { return 'probe' }
    if ($Request.mode -cne 'run' -or $Request.managed -isnot [bool] -or $Request.interactive -isnot [bool]) { return }
    if ($Request.interactive) { return 'interactive' }
    if ($Request.managed) { return 'managed' }
    'existing'
}

function Read-RdpTimingRecord([string]$Path) {
    $file=[IO.FileInfo]::new($Path)
    if (!$file.Exists -or $file.Length -gt 65536 -or
        (($file.Attributes -bor $file.Directory.Attributes) -band [IO.FileAttributes]::ReparsePoint)) { return }
    Read-RdpJson $Path
}

function Get-RdpDurationHistory($Config,$Inbox,$Sid,$Turns,$Now) {
    $history=[RdpTest.DurationHistory]::new()
    $wanted=@{}
    foreach ($turn in $Turns) {
        if ($turn.kind -ceq 'legacy') {
            $wanted.legacy=$true
        } elseif ($turn.kind -cin 'probe','run') {
            $wanted["$($turn.kind)/$($turn.project)/$($turn.suite)"]=$true
        }
    }
    if ($wanted.legacy) {
        foreach ($sample in Get-RdpLegacyDurations $Inbox) {
            $history.Add($sample.project,$sample.suite,'legacy','',$sample.seconds,$sample.finished)
        }
        $wanted.Remove('legacy')
    }
    if (!$wanted.Count) { return $history }

    # Use only this submitter's request names. Never open a test log, artifact
    # or snapshot. Corrupt/old receipts must not break a live status query.
    $jobs=Join-Path $Config.stateRoot 'jobs'
    if (![IO.Directory]::Exists($jobs) -or ([IO.File]::GetAttributes($jobs) -band [IO.FileAttributes]::ReparsePoint)) { return $history }
    $since=$Now.UtcDateTime.AddDays(-30)
    # PS 7 can bound the sort even with many years of data in this inbox.
    $order=@{Property='LastWriteTimeUtc';Descending=$true}
    if ($PSVersionTable.PSVersion.Major -ge 7) { $order.Top=128 }
    if ([IO.File]::GetAttributes($Inbox) -band [IO.FileAttributes]::ReparsePoint) { return $history }
    $recent=@([IO.DirectoryInfo]::new($Inbox).EnumerateFiles(('?'*32)+'.json') |
        Where-Object { $_.LastWriteTimeUtc -ge $since -and [RdpTest.QueueStore]::ValidId($_.BaseName) } |
        Sort-Object @order | Select-Object -First 128)
    # File times bound the scan, but a copied file or a tie must not move
    # a failed job out of sequence. Keep a barrier for unreadable requests.
    $culture=[Globalization.CultureInfo]::InvariantCulture
    $publications=foreach ($entry in $recent) {
        try {
            $r=Read-RdpTimingRecord $entry.FullName
            if ($r.id -isnot [string] -or $r.id -cne $entry.BaseName) { throw 'Missing timing request' }
            $dispatch=[DateTimeOffset]::ParseExact($r.requestedAt,'o',$culture)
            $sequence=if (Test-IsolatedInteger $r.sequence) { $r.sequence } else { 0L }
            [pscustomobject]@{dispatch=$dispatch;sequence=$sequence;request=$r}
        } catch {
            [pscustomobject]@{dispatch=[DateTimeOffset]$entry.LastWriteTimeUtc;sequence=0L;request=$null}
        }
    }
    $previous=$null
    foreach ($publication in $publications | Sort-Object dispatch,sequence) {
        $prior=$previous
        $previous=$null
        try {
            $r=$publication.request
            if (!$r -or $r.targetUserSid -cne $Config.targetSid -or
                $r.mode -isnot [string] -or $r.managed -isnot [bool] -or $r.interactive -isnot [bool] -or
                ($r.mode -ceq 'run' -and ($r.project -isnot [string] -or $r.suite -isnot [string] -or
                    $r.snapshot -isnot [string]))) { continue }
            $mode=Get-RdpTimingMode $r
            if (!$mode) { continue }
            $result=Read-RdpTimingRecord "$jobs\$($r.id)\result.json"
            if (!$result -or $result.state -isnot [string] -or $result.state -cne 'passed' -or
                $result.managed -isnot [bool] -or $result.interactive -isnot [bool] -or !(Test-IsolatedInteger $result.exitCode) -or
                $result.exitCode -ne 0 -or $result.managed -ne $r.managed -or $result.interactive -ne $r.interactive -or
                $result.requestedAt -cne $r.requestedAt) { continue }
            Assert-RdpRecordBinding $result $r $Sid
            $dispatch=$publication.dispatch
            $start=[DateTimeOffset]::ParseExact($result.started,'o',$culture)
            $end=[DateTimeOffset]::ParseExact($result.finished,'o',$culture)
            if ($start -lt $dispatch -or $end -le $start -or $end -gt $Now -or
                ($end-$start).TotalDays -gt 1 -or ($Now-$end).TotalDays -gt 30) { continue }
            if ($wanted["$($r.mode)/$($r.project)/$($r.suite)"]) {
                $history.Add($r.project,$r.suite,$mode,$r.snapshot,($end-$start).TotalSeconds,$end)
            }
            if ($r.interactive -or $result.handoffGuard -or $result.exitReview) { continue }
            $gap=$null
            if ((Test-IsolatedInteger $r.sequence) -and (Test-IsolatedInteger $result.sequence) -and
                $r.sequence -gt 0 -and $r.sequence -eq $result.sequence -and $r.queuedAt -is [string] -and
                $r.queuedAt -ceq $result.queuedAt) {
                $queued=[DateTimeOffset]::ParseExact($r.queuedAt,'o',$culture)
                if ($queued -gt $dispatch) { continue }
                # The successor must already be waiting when its predecessor
                # finishes. Idle time between two submissions is not a handoff.
                if ($prior -and $prior.sequence -lt $r.sequence -and $prior.queued -le $queued -and
                    $queued -le $prior.end -and $prior.end -lt $dispatch -and
                    $prior.session -eq $result.session -and $prior.origin -eq $result.originSessionId -and
                    $prior.managed -eq $r.managed) {
                    $gap=($dispatch-$prior.end).TotalSeconds
                }
                $previous=@{sequence=$r.sequence;queued=$queued;end=$end;session=$result.session
                    origin=$result.originSessionId;managed=$r.managed}
            }
            $history.AddOverhead($r.managed,($start-$dispatch).TotalSeconds,$gap,$end)
        } catch { continue }
    }
    $history
}

function Get-RdpStartupElapsed($Inbox,$Turn,$Now) {
    if ($Turn.queueTicket.State -cne 'dispatched') { return 0 }
    try {
        # The queued envelope predates publication. Only the immutable published
        # request contains the dispatch clock, including for a queue-wide view.
        $r=Read-RdpTimingRecord "$Inbox\$($Turn.id).json"
        if ($r.id -cne $Turn.id -or $r.mode -cne $Turn.kind -or $r.targetUserSid -cne $Turn.request.targetUserSid -or
            $r.project -cne $Turn.request.project -or $r.suite -cne $Turn.request.suite -or
            $r.sequence -ne $Turn.request.sequence -or $r.queuedAt -cne $Turn.request.queuedAt -or
            $r.managed -isnot [bool] -or $r.managed -ne $Turn.request.managed -or
            $r.targetSessionId -ne $Turn.request.targetSessionId -or $r.snapshot -cne $Turn.request.snapshot -or
            $r.originSessionId -ne $Turn.request.originSessionId) { return -1 }
        $stamp=[DateTimeOffset]::ParseExact($r.requestedAt,'o',[Globalization.CultureInfo]::InvariantCulture)
        if ($r.queuedAt -and $stamp -lt [DateTimeOffset]$r.queuedAt) { return -1 }
        ($Now-$stamp).TotalSeconds
    } catch { -1 }
}

function Get-RdpElapsedSeconds($Config,$Inbox,$Sid,$Turn,$Now,[ref]$StartupSeconds) {
    if ($Turn.queueTicket.State -cne 'running') { return 0 }
    try {
        if ($Turn.kind -ceq 'legacy') {
            $marker=[IO.FileInfo]::new("$Inbox\$($Turn.id).local")
            if (!$marker.Exists -or ($marker.Attributes -band [IO.FileAttributes]::ReparsePoint)) { return -1 }
            $start=[DateTimeOffset]$marker.LastWriteTimeUtc
        } else {
            $jobs=Join-Path $Config.stateRoot 'jobs'
            if ([IO.File]::GetAttributes($jobs) -band [IO.FileAttributes]::ReparsePoint) { return -1 }
            $started=Read-RdpTimingRecord "$jobs\$($Turn.id)\started.json"
            Assert-RdpRecordBinding $started $Turn.request $Sid
            if ($started.state -cne 'running' -or $started.id -cne $Turn.id) { return -1 }
            $start=[DateTimeOffset]::ParseExact($started.started,'o',[Globalization.CultureInfo]::InvariantCulture)
            if ($null -ne $StartupSeconds -and $started.requestedAt) {
                $dispatch=[DateTimeOffset]::ParseExact($started.requestedAt,'o',[Globalization.CultureInfo]::InvariantCulture)
                if ($start -lt $dispatch) { return -1 }
                $StartupSeconds.Value=($start-$dispatch).TotalSeconds
            }
        }
        ($Now-$start).TotalSeconds
    } catch { -1 }
}

function Add-RdpQueueEstimates($Config,$Inbox,$Sid,$Turns,$Items,[bool]$Paused,$Timing,
                               [DateTimeOffset]$Now=[DateTimeOffset]::UtcNow) {
    if (!$Turns.Count -or !$Items.Count) { return }
    try {
        if (!$Timing) { $Timing=[RdpTest.TimingContext]::new('','') }
        $history=Get-RdpDurationHistory $Config $Inbox $Sid $Turns $now
        $byId=@{}
        foreach ($item in $Items) { $byId[$item.id]=$item }
        $ahead=0
        $timeline=[RdpTest.QueueTimeline]::new()
        $previousMode=$null
        $previousRequest=$null
        foreach ($turn in $Turns) {
            $state=$turn.queueTicket.State
            $mode=if ($turn.kind -ceq 'legacy') { 'legacy' } else { Get-RdpTimingMode $turn.request }
            $reason=switch ($state) {
                'blockedByApps' { 'handoffBlocked' }
                'awaitingExitChoice' { 'awaitingUser' }
                default {
                    if ($turn.kind -ceq 'review') { 'awaitingUser' }
                    elseif (!$mode) { 'unsupported' }
                }
            }
            $elapsed=$null
            $execution=$null
            $startupElapsed=$null
            if (!$reason) {
                $elapsed=Get-RdpElapsedSeconds $Config $Inbox $Sid $turn $now ([ref]$startupElapsed)
                $execution=$history.Predict($turn.project,$turn.suite,$mode,$turn.request.snapshot,$elapsed,$now)
                $reason=$execution.reason
                # Preserve the measured startup anomaly after the worker claims
                # the job. Never charge elapsed startup time a second time.
                if (!$reason -and $null -ne $startupElapsed -and
                    $history.SlowStartup($turn.request.managed,$startupElapsed,$now)) {
                    $reason='slowStartup'
                    $execution=$null
                }
                if ($elapsed -lt 0) { $elapsed=$null } else { $elapsed=[Math]::Floor($elapsed) }
            }
            if ($Paused -and $state -ceq 'queued') { $timeline.Block('paused') }
            if (!$ahead -and $state -ceq 'queued') { $timeline.Block('dispatchPending') }
            $startup=$null
            $handoff=$null
            if ($ahead -and $state -ceq 'queued' -and !$timeline.Reason) {
                if ($mode -ceq 'legacy' -or $previousMode -ceq 'legacy' -or !$mode -or
                    $previousRequest.targetSessionId -ne $turn.request.targetSessionId -or
                    $previousRequest.originSessionId -ne $turn.request.originSessionId -or
                    $previousRequest.managed -ne $turn.request.managed) {
                    $timeline.Block('unknownHandoff')
                } else {
                    $handoff=$history.Handoff($turn.request.managed,$now)
                    $timeline.Add($handoff)
                }
            }
            $untilDispatch=$timeline.Slow
            if ($mode -and $mode -cne 'legacy' -and $state -cin 'queued','dispatched') {
                $startupElapsed=Get-RdpStartupElapsed $Inbox $turn $now
                $startup=$history.Startup($turn.request.managed,$startupElapsed,$now)
                $timeline.Add($startup)
                if ($startupElapsed -lt 0) { $startupElapsed=$null }
            }
            if ($null -ne $startupElapsed) { $startupElapsed=[Math]::Round([double]$startupElapsed,2) }
            $wait=[ordered]@{typicalSeconds=$timeline.Typical;slowSeconds=$timeline.Slow;reason=$timeline.Reason}
            # The test itself may have a usable estimate but its successors
            # cannot predict when a human will finish the interactive step.
            $manual=$mode -ceq 'interactive' -and $state -notin 'blockedByApps','awaitingExitChoice'
            if ($manual -and $reason) { $timeline.Block('interactive') }
            if ($execution) { $timeline.Add($execution) } else {
                $timeline.Block($reason)
                $execution=@{samples=0;scope=$null;medianSeconds=$null;p80Seconds=$null;reason=$reason}
            }
            if ($byId.ContainsKey($turn.id)) {
                # Only unpublished run/probe tickets have the built-in FIFO timeout.
                $queuedAt=if ($state -ceq 'queued' -and $turn.kind -cin 'run','probe' -and $turn.queuedAt) {
                    [DateTimeOffset]$turn.queuedAt
                }
                $urgency=$Timing.Assess($now,$wait.typicalSeconds,$wait.slowSeconds,
                    $execution.medianSeconds,$execution.p80Seconds,$queuedAt,$untilDispatch)
                $byId[$turn.id] | Add-Member NoteProperty estimate ([ordered]@{
                    urgency=$urgency
                    confidence=@{level=$timeline.Confidence;reason=$timeline.Explanation}
                    startup=$startup;startupElapsedSeconds=$startupElapsed;handoff=$handoff
                    ahead=$ahead;wait=$wait;elapsedSeconds=$elapsed;execution=$execution
                })
            }
            if ($manual) { $timeline.Block('interactive') }
            $previousMode=$mode
            $previousRequest=$turn.request
            $ahead++
        }
    } catch {
        # Optional display data must not change a submission or its exit code.
        foreach ($item in $Items) {
            $item | Add-Member NoteProperty estimate @{wait=@{reason='unavailable'};execution=@{reason='unavailable'}
                confidence=@{level='unknown';reason='unavailable'}} -Force
        }
    }
}

function Add-RdpStatusEstimate($Config,$Inbox,$Sid,$Status,$Turns,$Request,$Timing) {
    if ($Status.state -cnotin 'running','queued' -or $null -ne $Status.exitCode) { return }
    # Status for a group and the event-driven waiter do not scan timing
    # history. An explicit declaration still applies to this one reply.
    if ($Status.mode -ceq 'group' -or $ExecutionContext.SessionState.PSVariable.GetValue('RdpWaitingForReceipt', $false)) {
        if ($Timing.UserUrgency) { $Status | Add-Member NoteProperty estimate @{urgency=$Timing.UserUrgency} }
        return
    }
    if (!$Turns) {
        if ($Request.id -cne $Status.id -or $Request.mode -cnotin 'run','probe') { return }
        # Published requests have already acquired the queue slot.
        $Turns=@([pscustomobject]@{id=$Request.id;kind=$Request.mode;project=$Request.project;suite=$Request.suite
            request=$Request;queueTicket=@{State=if ($Status.state -ceq 'running') {'running'} else {'dispatched'}}})
    }
    Add-RdpQueueEstimates $Config $Inbox $Sid $Turns @($Status) ([bool]$Status.paused) $Timing
    if ($Status.estimate -and !$Status.estimate.urgency -and $Timing.UserUrgency) {
        $Status.estimate.urgency=$Timing.UserUrgency
    }
}

function Get-RdpQueueStatus($Config,$Identity,$Inbox,$Id,[switch]$Cancel,[ref]$EstimateTurns) {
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
                    if ($null -ne $EstimateTurns) { $EstimateTurns.Value=@($turns[0..($view.position-1)]) }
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

function Test-RdpDispatchDesktop($Config,$Identity,$Request,$Plan) {
    try {
        $Plan.Validate($Identity.Session,$Identity.UserSid,$Config.targetSid)
        $target=Select-IsolatedTestSession -Sessions @(Get-IsolatedTestSessions) -OriginSessionId $Identity.Session -ConsoleSessionId (Get-IsolatedConsoleSessionId) -SessionId $Request.targetSessionId -User $Config.targetSid
        $live=Get-RdpLiveHost (Get-RdpHostPath $Config $Identity)
        $managed=$null -ne $live -and $live.session -eq $target.Id
        $Plan.CheckOwner($target.Account,$Request.targetAccount,$managed,$live.token,$Request.ownerToken)
        if ($Request.PSObject.Properties['externalLogon'] -or $Request.PSObject.Properties['externalRegistration']) {
            Assert-RdpExternalLogon $Request $Identity.UserSid
        }
        $managed
    } catch {
        if ($Request.PSObject.Properties['externalLogon'] -or $Request.PSObject.Properties['externalRegistration']) {
            $_.Exception.Data['rdpReason']='externalSessionChanged'
        }
        elseif ($Request.managed) { Set-RdpDesktopBlocker $_.Exception $Config $Identity }
        throw
    }
}

function Publish-RdpTurn($Config,$Identity,$Inbox,$Turn,$Task,$Timing,$Continuation,$ReviewTiming) {
    if (!$Timing) { $Timing=[RdpTest.DispatchTiming]::new() }
    $Timing.validationAt=[DateTimeOffset]::UtcNow.ToString('o')
    $Timing.coordinatorRecovered=$Turn.recovery.attempts -eq 1
    $timer=[Diagnostics.Stopwatch]::StartNew()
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
    $managed=Test-RdpDispatchDesktop $Config $Identity $request $plan
    $Timing.sessionMs=$timer.ElapsedMilliseconds
    $staged=Test-RdpDeploymentRequest $request
    if ($request.mode -eq 'run') {
        $timer.Restart()
        $suite=Resolve-RdpSuite $Config $request.project $request.suite $Identity.UserSid $request.overrides
        $Timing.snapshotMs=$timer.ElapsedMilliseconds
        if ($staged) { Assert-RdpDeploymentBinding $Config $request $suite }
        if ($request.PSObject.Properties['externalLogon'] -and !(Test-RdpExternalRegistration $request $suite)) {
            $failure=[InvalidOperationException]::new('The external test registration changed while queued.')
            $failure.Data['rdpReason']='externalRegistrationChanged'
            throw $failure
        }
        if ($suite.Snapshot -cne $request.snapshot) { throw 'The queued snapshot changed.' }
        $timer.Restart()
        $needs=Get-RdpRequirements $suite
        $Timing.requirementsMs=$timer.ElapsedMilliseconds
        if ($needs.requiresAdministrator -or ($needs.requiresInteraction -and !$request.interactive)) { throw 'Test requirements changed.' }
        Assert-RdpExternalScript $Config $request $Identity.UserSid $suite
        if ($request.requireAutoApproval) {
            $timer.Restart()
            $check=Get-RdpAutoApproval $Config $request.project $request.suite $Identity.UserSid $suite $needs $request.overrides
            $Timing.approvalMs=$timer.ElapsedMilliseconds
            if (!$managed -or !$check.approved -or $check.grantId -cne $request.approvalId) { throw 'Queued approval is no longer valid.' }
        }
    }
    if ($Timing.coordinatorRecovered -and !(Test-RdpRecovery $Turn $Identity $Config $Inbox)) {
        throw 'The original login or queued request changed before recovered dispatch.'
    }
    if ($request.PSObject.Properties['externalLogon'] -or $Timing.coordinatorRecovered) {
        # Recheck after the snapshot read and before publishing the request.
        $timer.Restart()
        $null=Test-RdpDispatchDesktop $Config $Identity $request $plan
        $Timing.sessionMs+=$timer.ElapsedMilliseconds
    }
    $timer.Restart()
    $receipt=$plan.Publish($Inbox,{
        param($stamp)
        # Revalidation can include an expensive snapshot check. A group must
        # still have time left at the durable dispatch boundary.
        if ($request.groupDeadlineUtc -and [DateTimeOffset]::Parse($stamp) -ge [DateTimeOffset]::Parse($request.groupDeadlineUtc)) {
            throw [TimeoutException]::new('Group budget expired before dispatch.')
        }
        $request.requestedAt=$stamp
        if ($request.startReserveMiB) {
            if (!$Turn.startCapacity -or $Turn.startCapacity.requiredMiB -ne $request.startReserveMiB) {
                throw 'Missing dispatch capacity check.'
            }
            $request | Add-Member NoteProperty startCapacity $Turn.startCapacity
        }
        if ($Timing.coordinatorRecovered) { $request | Add-Member NoteProperty coordinatorRecovered $true }
        Write-RdpJson "$Inbox\$id.json" $request
    },{
        param($key,$flags,$session,$sid)
        if ($Continuation) {
            if ($request.mode -cne 'review' -or !$request.consoleLogon -or $request.reviewOf -cne $Continuation.id) {
                throw 'Only a bound console review can continue on its own worker.'
            }
            return $Continuation.instance
        }
        ($Task.RunEx($key,$flags,$session,$sid)).InstanceGuid
    })
    $Timing.publishMs=$timer.ElapsedMilliseconds
    $receipt.timing=$Timing
    if ($ReviewTiming -or $Continuation) {
        # Extended PS members on a typed DispatchReceipt can be lost during
        # serialization. Publish the complete review receipt atomically.
        $receipt=[ordered]@{time=$receipt.time;instance=$receipt.instance;error=$receipt.error;timing=$Timing;reviewTiming=$ReviewTiming}
        if ($Continuation -and !$receipt.error) {
            $receipt.continuedFrom=$Continuation.id
            $receipt.workerPid=$Continuation.pid
        }
    }
    Write-RdpJson "$Inbox\$id.dispatch.json" $receipt
}

function Invoke-RdpDispatch($Config,$Identity,$Inbox,$Turn,$Task,$Timing,$Continuation,$ReviewTiming) {
    try { Publish-RdpTurn $Config $Identity $Inbox $Turn $Task $Timing $Continuation $ReviewTiming }
    catch {
        if ([IO.File]::Exists("$Inbox\$($Turn.id).json")) { throw }
        $reason=$_.Exception.Data['rdpReason']
        if ($reason -cnotin 'externalSessionChanged','externalRegistrationChanged','scriptReviewChanged') { $reason='dispatchRejected' }
        Stop-RdpTurn $Inbox $Turn $reason $_.Exception.Message $_.Exception.Data['desktopBlocker']
    }
}

# Called only under the full lifecycle gate from a submission or queue pump.
# Transfer ownership once, in place. A read-only status call cannot launch work.
function Resume-RdpCoordinator($Config,$Identity,$Inbox,$Turns,[string]$Id,[switch]$Drain,[string]$RunnerRoot) {
    $modified=$false
    $owner=$null
    if ($Drain) {
        if (!($Turns | Where-Object { $_.queueTicket.RecoveryPending })) { return $false }
        $owner=Get-RdpQueueOwner ([Diagnostics.Process]::GetCurrentProcess())
        if (!($Turns | Where-Object { $_.queueTicket.WaitingFor($Identity.Session,$owner.pid,$owner.start) })) { return $false }
    }
    foreach ($turn in $Turns) {
        if (!$turn.queueTicket.RecoveryPending -or ($Id -and $turn.id -cne $Id)) { continue }
        $key=$turn.id
        $path="$Inbox\$key.turn.json"
        $raw=Read-RdpJson $path
        if ($raw.id -cne $key -or $raw.submitterSid -cne $Identity.UserSid -or $raw.sequence -ne $turn.sequence -or
            $raw.owner.pid -ne $turn.owner.pid -or $raw.owner.start -ne $turn.owner.start -or
            [RdpTest.QueueStore]::Alive($raw.owner.pid,$raw.owner.start)) { throw 'The queued owner changed.' }
        if ([IO.File]::Exists("$Inbox\$key.json") -or [IO.File]::Exists("$Inbox\$key.queue-end.json") -or
            [IO.File]::Exists("$Inbox\$key.cancel")) { $modified=$true; continue }
        if ($Identity.Elevated -or $Identity.Session -ne $raw.originSessionId -or
            !(Test-RdpRecovery $raw $Identity $Config $Inbox)) {
            Stop-RdpTurn $Inbox $raw 'coordinatorStopped' 'The original login or queued request could not be verified.'
        } else {
            if (!$owner) {
                $owner=Start-RdpCoordinator $Turns $Identity $Inbox $RunnerRoot
            }
            $raw.owner=$owner
            $raw.recovery.attempts=1
            $raw | Add-Member NoteProperty background $true -Force
            Write-RdpJson $path $raw -Replace
        }
        $modified=$true
    }
    $modified
}

function Test-RdpRecovery($Turn,$Identity,$Config,$Inbox) {
    $request=$Turn.request
    $key=$Turn.id
    if ($Turn.kind -cne 'run' -or $request.id -cne $key -or $request.mode -cne 'run' -or
        $request.requestedAt -or $request.originSessionId -ne $Identity.Session -or $request.targetUserSid -cne $Config.targetSid -or
        $request.sequence -ne $Turn.sequence -or $request.queuedAt -cne $Turn.queuedAt -or
        $request.project -cne $Turn.project -or $request.suite -cne $Turn.suite -or
        $request.intent -isnot [string] -or $request.intent -cnotmatch '\A[A-F0-9]{64}\z' -or
        $request.managed -isnot [bool] -or !$request.managed -or $request.interactive -or
        $request.requireAutoApproval -isnot [bool] -or !$request.requireAutoApproval -or !$request.approvalId -or
        $request.groupId -or $request.externalLogon -or $request.confirmCleanup -or $request.promptForCleanup -or
        $Turn.recovery.digest -isnot [string] -or $Turn.recovery.digest -cne (Get-RdpIntent @($request)) -or
        $Turn.recovery.originLogon -isnot [string] -or $Turn.recovery.originLogon -cnotmatch '\A[1-9][0-9]{0,18}\z' -or
        [RdpTest.QueueStore]::DispatchEvidence("$Inbox\$key") -or [IO.Directory]::Exists("$($Config.stateRoot)\jobs\$key")) { return $false }
    try {
        return $Identity.Session -eq (Get-IsolatedConsoleSessionId) -and
            $Turn.recovery.originLogon -ceq [string](Get-RdpLogonTime $Identity.Session)
    } catch { return $false }
}

function Start-RdpCoordinator($Turns,$Identity,$Inbox,[string]$RunnerRoot) {
    if (!$RunnerRoot) { $RunnerRoot=$PSScriptRoot }
    $existing=[RdpTest.Scheduler]::Coordinator(@($Turns | Where-Object { $null -ne $_.priorityOrder } | ForEach-Object { $_.queueTicket }),$Identity.Session)
    if ($existing) { return [pscustomobject]@{pid=$existing.Owner;start=$existing.Started} }
    # Use the independent Windows launch path. A child inheriting the CLI's
    # output handles can prevent the caller from receiving its queued receipt.
    # Fixed trusted script and verb. Job data never enters the command line.
    $argsList='-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $RunnerRoot + '\rdp-test.ps1" drain'
    $process=Start-Process -FilePath (Get-RdpPowerShell) -ArgumentList $argsList -WindowStyle Hidden -WorkingDirectory $RunnerRoot -PassThru
    try { Get-RdpQueueOwner $process } finally { $process.Dispose() }
}

function Add-RdpSubmission($Config,$Identity,$Inbox,$Request,$Task) {
    $turns=@(Get-RdpTurns $Config $Identity $Inbox)
    if ($Request.mode -notin 'probe','run') { throw 'Exit review requires an explicit decision.' }
    $turn=New-RdpTurn $Identity $Request.id $Request.mode $Request.project $Request.suite $turns
    $ready=[RdpTest.Scheduler]::CanStart($Inbox,@($turns | ForEach-Object { $_.queueTicket }),$Request.id,
        { (Test-RdpDispatchAvailable $Config $Task) -and (Test-RdpStartCapacity $Request $null $turn) })
    if (!$ready) {
        $turn.owner=Start-RdpCoordinator $turns $Identity $Inbox
        $turn | Add-Member NoteProperty background $true
    }
    Write-RdpSubmission $Config $Identity $Inbox $Request $Task $turn $ready ($turns.Count+1)
}

# Both callers already own the lifecycle gate. Reviews are always immediate.
function Write-RdpSubmission($Config,$Identity,$Inbox,$Request,$Task,$Turn,[bool]$Ready,[int]$Position,$Continuation,$ReviewTiming) {
    $turn.request=$Request
    $Request | Add-Member NoteProperty queuedAt $turn.queuedAt
    $Request | Add-Member NoteProperty sequence $turn.sequence
    if ($Request.mode -ceq 'run' -and $Request.intent -and $Request.managed -and $Request.requireAutoApproval -and
        !$Request.interactive -and !$Request.groupId -and !$Request.confirmCleanup -and !$Request.promptForCleanup) {
        $stamp=try { Get-RdpLogonTime $Identity.Session } catch { 0 }
        if ($stamp -gt 0) {
            $turn | Add-Member NoteProperty recovery @{originLogon=[string]$stamp;attempts=0;digest=Get-RdpIntent @($Request)}
        }
    }
    Write-RdpJson "$Inbox\$($turn.id).turn.json" $turn
    if ($ready) { Invoke-RdpDispatch $Config $Identity $Inbox $turn $Task -Continuation $Continuation -ReviewTiming $ReviewTiming }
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
