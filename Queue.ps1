#requires -Version 5.1
# One FIFO per installed submitter inbox. Queue mutations run under the desktop
# lifecycle mutex. A turn is never executable text, a worker request or a result.
function Get-RdpIntent([object[]]$Fields) {
    $json=ConvertTo-Json -Depth 8 -Compress -InputObject $Fields
    $hash=[Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($json))).Replace('-','') }
    finally { $hash.Dispose() }
}

function Get-RdpQueueOwner([Diagnostics.Process]$Process) {
    [pscustomobject]@{pid=$Process.Id;start=$Process.StartTime.ToUniversalTime().Ticks}
}

function Test-RdpQueueOwner($Owner) {
    if ($Owner.pid -le 0) { return $false }
    try {
        $p = [Diagnostics.Process]::GetProcessById($Owner.pid)
        try { return $p.StartTime.ToUniversalTime().Ticks -eq $Owner.start }
        finally { $p.Dispose() }
    } catch [ArgumentException] { return $false }
    catch [InvalidOperationException] { return $false }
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
    $start=[DateTimeOffset]::MinValue
    if (![DateTimeOffset]::TryParse($Job.exitReview.offeredAt,[ref]$start)) { return }
    $age=([DateTimeOffset]::UtcNow-$start).TotalSeconds
    if ($age -lt 0 -or $age -ge $seconds) { return }
    $start.AddSeconds($seconds).ToString('o')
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
    return [IO.File]::Exists("$Inbox\queue.pause.json")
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
    $pause="$Inbox\queue.pause.json"
    $note=@{at=[DateTime]::UtcNow.ToString('o');originSessionId=$Identity.Session;submitterSid=$Identity.UserSid}
    if ($Command -eq 'pause') {
        if (!(Test-RdpQueuePaused $Inbox)) { Write-RdpJson $pause $note }
    } elseif ($Command -eq 'resumequeue') {
        if (Test-RdpQueuePaused $Inbox) { [IO.File]::Delete($pause) }
    } elseif ($Command -eq 'allowhandoff') {
        $current=@($Turns | Where-Object { $_.id -ceq $Id -and $_.handoffBlocked -and $_.originSessionId -eq $Identity.Session })
        if ($Id -cnotmatch '\A[0-9a-f]{32}\z' -or $current.Count -ne 1 -or
            @($Turns | Where-Object { $_.workerState -or [IO.File]::Exists("$Inbox\$($_.id).local") }).Count) {
            throw 'Specify the blocked original job from its submitting session, with no running review or test.'
        }
        $note.id=$Id
        Write-RdpJson "$Inbox\$Id.allow.json" $note
        [IO.File]::Delete("$Inbox\$Id.turn.json")
    } else { throw 'Invalid queue control.' }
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

function Get-RdpTurns($Config,$Identity,$Inbox) {
    $items = foreach ($file in [IO.Directory]::EnumerateFiles($Inbox,'*.turn.json')) {
        $name = [IO.Path]::GetFileName($file)
        if ($name -cnotmatch '\A([a-f0-9]{32})\.turn\.json\z') { continue }
        $id = $Matches[1]
        if ([IO.File]::GetAttributes($file) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked queue record.' }
        $turn = Read-RdpJson $file
        if ($turn.id -cne $id -or $turn.submitterSid -cne $Identity.UserSid -or
            $turn.kind -cnotin 'probe','run','review','legacy','refresh') { throw 'Queue identity mismatch.' }
        if ($turn.kind -in 'legacy','refresh') {
            $alive = Test-RdpQueueOwner $turn.owner
            if (!$alive -and $turn.taskName) {
                # A legacy submitter may have exited while its worker still runs.
                $service = New-Object -ComObject Schedule.Service
                $service.Connect()
                $alive = Test-RdpTaskBusy ($service.GetFolder('\').GetTask($turn.taskName))
            }
            if (!$alive) { [IO.File]::Delete($file); [IO.File]::Delete("$Inbox\$id.local"); continue }
        } elseif ([IO.File]::Exists("$Inbox\$id.json")) {
            $request = Read-RdpJson "$Inbox\$id.json"
            if ($request.id -cne $id) { throw 'Queue request identity mismatch.' }
            $status = Get-RdpStatus $Config $request $Inbox $Identity.UserSid
            if ($null -ne $status.exitCode) {
                $until=Get-RdpHandoffUntil $status $request $Inbox
                if ($turn.kind -ceq 'run' -and $status.handoffGuard -and ![IO.File]::Exists("$Inbox\$id.allow.json")) {
                    $blockers=@(Get-RdpHandoffBlockers $status)
                    if ($blockers.Count) {
                        $turn | Add-Member NoteProperty handoffBlocked $true
                        $turn | Add-Member NoteProperty blockingApps $blockers
                        if ($until) { $turn | Add-Member NoteProperty handoffUntil $until }
                        $turn
                        continue
                    }
                }
                if ($until -and $turn.kind -ceq 'run' -and $turn.originSessionId -eq $request.originSessionId -and
                    (Test-RdpExitOffer $status $request $Identity.UserSid $request.originSessionId $status.exitReview.offerId)) {
                    # Never wait for an application to exit while holding the queue mutex.
                    $seen=$null
                    if ([IO.File]::Exists("$Inbox\$id.cleanup.json")) {
                        try { $seen=Read-RdpJson "$Inbox\$id.cleanup.json" } catch { $until=$null }
                    }
                    if ($until -and !($seen -and $seen.id -ceq $id -and $seen.session -eq $status.session -and
                        (Test-RdpExitObserved $status.exitReview $seen))) {
                        $turn | Add-Member NoteProperty handoffUntil $until
                        $turn
                        continue
                    }
                }
                [IO.File]::Delete($file)
                continue
            }
            $turn | Add-Member NoteProperty workerState $status.state
        } else {
            if ([IO.File]::Exists("$Inbox\$id.queue-end.json")) { [IO.File]::Delete($file); continue }
            if ([IO.File]::Exists("$Inbox\$id.cancel")) {
                Stop-RdpTurn $Inbox $turn 'userCancelled'
                continue
            }
            if (!(Test-RdpQueueOwner $turn.owner)) {
                Stop-RdpTurn $Inbox $turn 'coordinatorStopped'
                continue
            }
            if (([DateTimeOffset]::UtcNow - [DateTimeOffset]$turn.queuedAt).TotalSeconds -gt 7200) {
                Stop-RdpTurn $Inbox $turn 'queueTimeout'
                continue
            }
        }
        $turn
    }
    $items | Sort-Object sequence,id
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

function Get-RdpQueueView($Inbox,$Turns) {
    $index=0
    foreach ($turn in $Turns) {
        $id=$turn.id
        $index++
        $state='queued'
        if ($turn.handoffBlocked) { $state='blockedByApps' }
        elseif ($turn.handoffUntil) { $state='awaitingExitChoice' }
        elseif ($turn.workerState) { $state=if ($turn.workerState -eq 'running') { 'running' } else { 'dispatched' } }
        elseif ([IO.File]::Exists("$Inbox\$id.local")) { $state='running' }
        $wait = [Math]::Max(0,[int]([DateTimeOffset]::UtcNow - [DateTimeOffset]$turn.queuedAt).TotalSeconds)
        [pscustomobject]@{id=$id;position=$index;sequence=$turn.sequence;state=$state;mode=$turn.kind
            project=$turn.project;suite=$turn.suite;queuedAt=$turn.queuedAt;ageSeconds=$wait;handoffUntil=$turn.handoffUntil}
    }
}

function New-RdpTurn($Identity,$Id,$Kind,$Project,$Suite,$Turns) {
    $now=[DateTimeOffset]::UtcNow
    $order=$now.ToUnixTimeMilliseconds()
    if ($Turns.Count) { $order=[Math]::Max($order,([long]$Turns[-1].sequence+1)) }
    [pscustomobject]@{id=$Id;kind=$Kind;project=$Project;suite=$Suite;queuedAt=$now.ToString('o');sequence=$order
        submitterSid=$Identity.UserSid;originSessionId=$Identity.Session;request=$null;taskName=$null
        owner=(Get-RdpQueueOwner ([Diagnostics.Process]::GetCurrentProcess()))}
}

function Test-RdpDispatchAvailable($Config,$Task) {
    if (Test-RdpTaskBusy $Task) { return $false }
    if ($Config.sharedLockFile) {
        try { [IO.File]::Open($Config.sharedLockFile,'Open','Read','None').Dispose() }
        catch [IO.IOException] {
            if (($_.Exception.HResult -band 65535) -in 32,33) { return $false }
            throw
        }
    }
    return $true
}

# Synchronous participants keep control of their own invocation. No queued
# manifest path, script, arguments or task name is ever executed by the pump.
function Enter-RdpLocalTurn($Config,$Identity,[string]$Id,[string]$Kind,[string]$Project,[string]$Suite,[string]$TaskName) {
    if ($Id -cnotmatch '\A[a-f0-9]{32}\z' -or $Kind -cnotin 'legacy','refresh' -or
        $Config.submitterSids -notcontains $Identity.UserSid -or $Identity.Elevated) { throw 'Invalid local queue participant.' }
    $inbox=Join-Path $Config.stateRoot "inbox\$($Identity.UserSid)"
    $path="$inbox\$Id.turn.json"
    $timer=[Diagnostics.Stopwatch]::StartNew()
    $task=Get-RdpTask $Config
    $joined=$false
    $signal=[Threading.EventWaitHandle]::new($true,'ManualReset','Local\RdpTestRunner.QueueActive')
    try {
        do {
            $gate=Enter-RdpLifecycle
            try {
                $turns=@(Get-RdpTurns $Config $Identity $inbox)
                if (!$joined) {
                    $turn=New-RdpTurn $Identity $Id $Kind $Project $Suite $turns
                    $turn.taskName=$TaskName
                    Write-RdpJson $path $turn
                    $joined=$true
                    $turns+=$turn
                    if ($turns.Count -gt 1) { [Console]::Error.WriteLine("Queued $Id at position $($turns.Count)") }
                }
                if ($turns.Count -and $turns[0].id -ceq $Id -and !(Test-RdpQueuePaused $inbox) -and (Test-RdpDispatchAvailable $Config $task)) {
                    [IO.File]::Open("$inbox\$Id.local",'CreateNew','Write','None').Dispose()
                    return [pscustomobject]@{id=$Id;inbox=$inbox;sequence=$turn.sequence;queuedAt=$turn.queuedAt;taskName=$TaskName;signal=$signal}
                }
            } finally { Exit-RdpLifecycle $gate }
            if ((Test-RdpQueuePaused $Inbox) -or $turns[0].handoffBlocked) { Start-Sleep -Milliseconds 1000 }
            else { Start-Sleep -Milliseconds 350 }
        } while ($timer.Elapsed.TotalSeconds -lt 7200)
        throw "Queue timeout before dispatch: $Id"
    } catch {
        $signal.Dispose()
        if ($joined) {
            $gate=Enter-RdpLifecycle
            try { [IO.File]::Delete($path) } finally { Exit-RdpLifecycle $gate }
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
    } finally { $Turn.signal.Dispose(); Exit-RdpLifecycle $gate }
}

function Get-RdpQueueStatus($Config,$Identity,$Inbox,$Id,[switch]$Cancel) {
    if ([IO.File]::Exists("$Inbox\$Id.json")) { return }
    $gate=Enter-RdpLifecycle
    try {
        if ([IO.File]::Exists("$Inbox\$Id.json")) { return }
        if ([IO.File]::Exists("$Inbox\$Id.turn.json")) {
            $turns=@(Get-RdpTurns $Config $Identity $Inbox)
            $current=@($turns | Where-Object id -CEQ $Id)
            if ($current.Count) {
                $turn=$current[0]
                if ($turn.kind -in 'legacy','refresh') { throw 'Use the original local command for this synchronous operation.' }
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
    if ($id -cnotmatch '\A[a-f0-9]{32}\z' -or $request.id -cne $id -or $request.mode -cne $Turn.kind -or
        $request.mode -cnotin 'probe','run','review' -or $request.originSessionId -ne $Identity.Session -or
        $request.targetUserSid -cne $Config.targetSid -or $Turn.submitterSid -cne $Identity.UserSid -or
        $request.targetSessionId -le 0 -or $request.allowCurrent -ne $false -or $request.managed -isnot [bool] -or
        $request.requireAutoApproval -isnot [bool]) { throw 'Unexpected queued identity.' }
    $target=Select-IsolatedTestSession -Sessions @(Get-IsolatedTestSessions) -OriginSessionId $Identity.Session -ConsoleSessionId (Get-IsolatedConsoleSessionId) -SessionId $request.targetSessionId -User $Config.targetSid
    if ($target.Account -ne $request.targetAccount) { throw 'The target account changed while queued.' }
    $live=Get-RdpLiveHost (Get-RdpHostPath $Config $Identity)
    $managed=$null -ne $live -and $live.session -eq $target.Id
    if ($managed -ne $request.managed -or ($managed -and ($request.interactive -or $live.token -cne $request.ownerToken))) {
        throw 'Desktop ownership changed while queued.'
    }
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
    if ([IO.File]::Exists("$Inbox\$id.cancel")) { throw 'Cancelled before dispatch.' }
    # Only the dispatch timestamp is used by the worker overlap and lost-start checks.
    $request.requestedAt=[DateTimeOffset]::UtcNow.ToString('o')
    Write-RdpJson "$Inbox\$id.json" $request
    $receipt=@{time=[DateTimeOffset]::UtcNow.ToString('o');instance=$null;error=$null}
    try {
        $instance=$Task.RunEx([string]$id,12,[int]$target.Id,[string]$target.UserSid)
        $receipt.instance=$instance.InstanceGuid
    } catch { $receipt.error=$_.Exception.Message }
    Write-RdpJson "$Inbox\$id.dispatch.json" $receipt
}

function Start-RdpCoordinator($Turns,$Identity,$Inbox) {
    foreach ($t in $Turns) {
        if ($t.kind -in 'run','probe' -and $t.originSessionId -eq $Identity.Session -and $t.background -and
            ![IO.File]::Exists("$Inbox\$($t.id).json") -and (Test-RdpQueueOwner $t.owner)) { return $t.owner }
    }
    # Fixed trusted script and verb. Job data never enters the command line.
    $argsList='-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $PSScriptRoot + '\rdp-test.ps1" drain'
    $process=Start-Process -FilePath (Get-RdpPowerShell) -ArgumentList $argsList -WindowStyle Hidden -WorkingDirectory $PSScriptRoot -PassThru
    try { Get-RdpQueueOwner $process } finally { $process.Dispose() }
}

function Add-RdpSubmission($Config,$Identity,$Inbox,$Request,$Task) {
    $turns=@(Get-RdpTurns $Config $Identity $Inbox)
    if ($Request.mode -notin 'probe','run') { throw 'Exit review requires an explicit decision.' }
    $turn=New-RdpTurn $Identity $Request.id $Request.mode $Request.project $Request.suite $turns
    $ready=!$turns.Count -and !(Test-RdpQueuePaused $Inbox) -and (Test-RdpDispatchAvailable $Config $Task)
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
    if ($ready) {
        try { Publish-RdpTurn $Config $Identity $Inbox $turn $Task }
        catch {
            if ([IO.File]::Exists("$Inbox\$($turn.id).json")) { throw }
            Stop-RdpTurn $Inbox $turn 'dispatchRejected' $_.Exception.Message
        }
    }
    [Console]::Error.WriteLine("Job $($turn.id) -> session $($Request.targetSessionId), FIFO $Position")
}

# Work outside the lifecycle lock. A reminder cannot launch an application.
function Test-RdpReminderTarget($Config,$Identity,$Job,$Source) {
    $r=$Job.exitReview
    $target=Select-IsolatedTestSession -Sessions @(Get-IsolatedTestSessions) -OriginSessionId $Identity.Session -ConsoleSessionId (Get-IsolatedConsoleSessionId) -SessionId $Job.session -User $Identity.UserSid
    $hostInfo=Get-RdpLiveHost (Get-RdpHostPath $Config $Identity)
    if ($hostInfo.session -eq $Job.session -or $target.Account -ne $Job.account -or
        [string][RdpTest.TestSessionApi]::LogonTime($Job.session) -cne $r.logon) { return $false }

    $suite=Resolve-RdpSuite $Config $Job.project $Job.suite $Identity.UserSid $Source.overrides
    if ($suite.Snapshot -cne $Job.snapshot) { return $false }
    if ($Job.confirmCleanup.targets) {
        Assert-RdpRunTargets $suite $Job.confirmCleanup
        $targets=$Job.confirmCleanup.targets
    } else {
        $app=$suite.CleanupTarget
        if (!$app -or $app.registration -cne $Job.confirmCleanup.registration -or
            $app.image -cne $r.image -or (Get-FileHash -LiteralPath $app.path).Hash -cne $app.sha256) { return $false }
        $targets=@($app)
    }

    Initialize-RdpActivity
    foreach ($instance in Get-RdpExitInstances $r) {
        $app=$targets | Where-Object image -ceq $instance.image
        if (!$app) { return $false }
        if (!(Test-RdpReminderInstance $Job $instance $app)) { return $false }
    }
    return $true
}

function Test-RdpReminderInstance($Job,$r,$app) {
    if ([RdpTest.Activity]::Approved($Job.id,$Job.session,$r.pid,$r.created)) { return $false }
    $state=Get-RdpAppState $r $Job.session
    if ($state -eq 'present') { return [RdpTest.Activity]::MatchesImage($r.pid,$Job.session,$r.created,$app.path) }
    if ($state -ne 'unknown') { return $false }
    # An elevated app in another session may deny a query handle. CIM timestamps
    # have microsecond precision. This read is only for the chat notification.
    # The RDP helper checks the exact FILETIME and pinned handle before consent.
    $proc=Get-CimInstance -ClassName Win32_Process -Filter ('ProcessId = '+[int]$r.pid) -Property ProcessId,SessionId,Name,CreationDate -OperationTimeoutSec 5
    return $proc -and $proc.SessionId -eq $Job.session -and $proc.Name -ceq $r.image -and
        $proc.CreationDate -and [Math]::Abs($proc.CreationDate.ToFileTimeUtc()-[long]$r.created) -lt 10
}

# Only live listeners own reminders. Windows releases a mutex even if the
# dispatcher is killed. This lock is never acquired by test submissions.
function Enter-RdpReminderOwner($Inbox,$Key,[int]$Milliseconds=0) {
    $name='Local\RdpTestRunner.Reminder.'+(Get-RdpIntent @($Inbox.ToUpperInvariant(),$Key))
    $mutex=[Threading.Mutex]::new($false,$name)
    try {
        try { if (!$mutex.WaitOne($Milliseconds)) { return } }
        catch [Threading.AbandonedMutexException] { } # Ownership transferred.
        $owned=$mutex
        $mutex=$null
        return $owned
    } finally { if ($mutex) { $mutex.Dispose() } }
}

function Test-RdpReminderOpen($Inbox,$Id,$BusyAt) {
    $age=([DateTimeOffset]::UtcNow-$BusyAt).TotalSeconds
    return $age -ge 0 -and $age -lt 7200 -and ![IO.File]::Exists("$Inbox\$Id.reminder.json") -and
        ![IO.File]::Exists("$Inbox\$Id.reply.json") -and ![IO.File]::Exists("$Inbox\$Id.cancel")
}

# Look only at completed jobs. Discovery cannot recover a lost worker, dispatch
# a test, or turn an unanswered offer into a new question.
function Get-RdpPendingReminder($Config,$Identity,$Inbox,$Id) {
    $path="$Inbox\$Id.choice.json"
    if ([IO.File]::Exists("$Inbox\$Id.reminder.json") -or
        ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint)) { return }
    $first=Read-RdpJson $path
    if ($first.id -cne $Id -or $first.choice -cne 'busy' -or $first.remind -isnot [bool] -or !$first.remind) { return }
    $busyAt=[DateTimeOffset]::Parse($first.chosenAt)
    if (!(Test-RdpReminderOpen $Inbox $Id $busyAt)) { return }
    $dir="$($Config.stateRoot)\jobs\$Id"
    foreach ($file in "$Inbox\$Id.json",$dir,"$dir\result.json") {
        if ([IO.File]::GetAttributes($file) -band [IO.FileAttributes]::ReparsePoint) { return }
    }
    $source=Read-RdpJson "$Inbox\$Id.json"
    if ($source.id -cne $Id -or $source.targetUserSid -cne $Identity.UserSid -or
        $source.originSessionId -ne $Identity.Session -or !$source.confirmCleanup) { return }
    $job=Get-RdpTerminalStatus (Read-RdpJson "$dir\result.json") $source $Identity.UserSid $dir
    # Validate the original response within its five-minute window, not against
    # today's clock. Only the unissued busy reminder can live for two hours.
    if (!(Test-RdpExitBinding $job $source $Identity.UserSid $Identity.Session $first.offerId) -or
        !(Test-RdpCleanupDescription $job.confirmCleanup.description) -or !$job.activity.interactive) { return }
    $decision=Read-RdpExitChoice $job $Inbox
    if ($decision.choice -cne 'busy' -or $decision.chosenAt -cne $first.chosenAt -or !$decision.remind) { return }
    [pscustomobject]@{id=$Id;source=$source;job=$job;busyAt=$busyAt;chosenAt=$first.chosenAt;valid=$false;error=$null}
}

# The in-process mutex ends as the CLI returns. A short durable claim covers
# the gap between returning to Codex and the host accepting the question.
function Read-RdpReminderClaim($Inbox,$Item) {
    $path="$Inbox\$($Item.id).reminder-claim.json"
    if (![IO.File]::Exists($path)) { return }
    if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked reminder claim.' }
    $claim=Read-RdpJson $path
    $r=$Item.job.exitReview
    $start=[DateTimeOffset]::Parse($claim.claimedAt)
    if ($claim.id -cne $Item.id -or $claim.original -cne $r.offerId -or $claim.busyAt -cne $Item.chosenAt -or
        $claim.state -cne 'claimed' -or [string]$claim.batchId -cne [string]$r.batchId -or
        $claim.offerId -cnotmatch '\A[a-f0-9]{32}\z' -or $claim.offerId -in $r.offerId,$Item.id,('0'*32) -or
        ($start-$Item.busyAt).TotalSeconds -lt 3 -or $start -gt [DateTimeOffset]::UtcNow) { throw 'Invalid reminder claim.' }
    if (([DateTimeOffset]::UtcNow-$start).TotalSeconds -lt 60) { return $claim }
}

function Confirm-RdpReminderDelivery($Config,$Identity,$Inbox,$Id,$OfferId) {
    if ($Identity.Elevated -or $Identity.UserSid -cne $Config.targetSid -or
        $Id -cnotmatch '\A[a-f0-9]{32}\z' -or $OfferId -cnotmatch '\A[a-f0-9]{32}\z') { throw 'Invalid delivery identity.' }
    $gate=Enter-RdpLifecycle
    try {
        $path="$Inbox\$Id.reminder.json"
        if ([IO.File]::Exists($path)) {
            $note=Read-RdpJson $path
            $source=Read-RdpJson "$Inbox\$Id.json"
            if ($note.id -cne $Id -or $note.state -cne 'delivered' -or $note.offerId -cne $OfferId -or
                $source.originSessionId -ne $Identity.Session -or $source.targetUserSid -cne $Identity.UserSid) {
                throw 'Not the delivered reminder.'
            }
        } else {
            $item=Get-RdpPendingReminder $Config $Identity $Inbox $Id
            if (!$item) { throw 'Reminder no longer pending.' }
            $note=Read-RdpReminderClaim $Inbox $item
            $now=[DateTimeOffset]::UtcNow
            if (!$note -or $note.offerId -cne $OfferId -or ($now-[DateTimeOffset]::Parse($note.claimedAt)).TotalSeconds -ge 60 -or
                !(Test-RdpReminderOpen $Inbox $Id $item.busyAt)) { throw 'Stale or mismatched reminder claim.' }
            $note.state='delivered'
            $note | Add-Member NoteProperty offeredAt $now.ToString('o')
            Write-RdpJson $path $note
        }
        [pscustomobject]@{id=$Id;offerId=$OfferId;delivered=$true;offeredAt=$note.offeredAt}
    } finally { Exit-RdpLifecycle $gate }
}

# Reuse one watcher and quiet interval for the whole batch. Activation, WTS,
# hash and process checks stay outside the lifecycle lock.
function Wait-RdpIdleReminders($Config,$Identity,$Inbox,$Pending,$Timer,[int]$Seconds) {
    $task=Get-RdpTask $Config
    $quiet=[Diagnostics.Stopwatch]::new()
    $events='RdpIdle.'+[guid]::NewGuid().ToString('N')
    $watch=[IO.FileSystemWatcher]::new($Inbox,'*.turn.json')
    try {
        $null=Register-ObjectEvent -InputObject $watch -EventName Renamed -SourceIdentifier $events
        $watch.EnableRaisingEvents=$true
        while ($Timer.Elapsed.TotalSeconds -lt $Seconds) {
            $pending=@($pending | Where-Object { Test-RdpReminderOpen $Inbox $_.id $_.busyAt })
            if (!$pending.Count) { return }
            $ready=$quiet.Elapsed.TotalSeconds -ge 3
            if ($ready) {
                $available=@(foreach ($item in $pending) {
                    try { if (!(Read-RdpReminderClaim $Inbox $item)) { $item } }
                    catch { continue }
                })
                foreach ($item in $available) {
                    $item.error=$null
                    try { $item.valid=Test-RdpReminderTarget $Config $Identity $item.job $item.source }
                    catch { $item.valid=$false;$item.error=$_.Exception.GetBaseException().Message }
                }
                $task=Get-RdpTask $Config
            }
            $gate=Enter-RdpLifecycle 0
            if (!$gate) { $quiet.Reset() }
            else {
                try {
                    $changed=Get-Event -SourceIdentifier $events -ErrorAction SilentlyContinue
                    if ($changed) { Remove-Event -SourceIdentifier $events }
                    if ($changed -or !(Test-RdpDispatchAvailable $Config $task) -or @(Get-RdpTurns $Config $Identity $Inbox).Count) {
                        $quiet.Reset()
                    } elseif (!$quiet.IsRunning) { $quiet.Start() }
                    elseif ($ready -and $available.Count) {
                        foreach ($item in $available) {
                            if ($Timer.Elapsed.TotalSeconds -ge $Seconds) { return }
                            $id=$item.id
                            if (!(Test-RdpReminderOpen $Inbox $id $item.busyAt)) { continue }
                            $job=$item.job
                            $r=$job.exitReview
                            $now=[DateTimeOffset]::UtcNow
                            $note=@{id=$id;original=$r.offerId;busyAt=$item.chosenAt;batchId=$r.batchId}
                            if (!$item.valid) {
                                $note.state='unavailable'
                                $note.offeredAt=$now.ToString('o')
                                if ($item.error) { $note.error=$item.error }
                                Write-RdpJson "$Inbox\$id.reminder.json" $note
                                continue
                            }
                            $note.state='claimed'
                            $note.claimedAt=$now.ToString('o')
                            $note.offerId=[guid]::NewGuid().ToString('N')
                            $path="$Inbox\$id.reminder-claim.json"
                            Write-RdpJson $path $note -Replace:([IO.File]::Exists($path))
                            $expires=$now.AddSeconds(60)
                            if ($expires -gt $item.busyAt.AddHours(2)) { $expires=$item.busyAt.AddHours(2) }
                            [pscustomobject]@{id=$id;project=$job.project;suite=$job.suite;session=$job.session
                                image=$r.image;pid=$r.pid;created=$r.created;description=$job.confirmCleanup.description
                                testState=$job.state;testExitCode=$job.exitCode
                                instances=$r.instances;batchId=$r.batchId;originalOfferId=$r.offerId;offerId=$note.offerId
                                claimedAt=$note.claimedAt;claimExpiresAt=$expires.ToString('o')}
                        }
                        return
                    }
                } finally { Exit-RdpLifecycle $gate }
            }
            $change=Wait-Event -SourceIdentifier $events -Timeout 1
            if ($change) { $quiet.Reset(); Remove-Event -SourceIdentifier $events }
        }
    } finally {
        Unregister-Event -SourceIdentifier $events -ErrorAction SilentlyContinue
        $watch.Dispose()
        Remove-Event -SourceIdentifier $events -ErrorAction SilentlyContinue
    }
}

function Receive-RdpReminders($Config,$Identity,$Inbox,[int]$Seconds,[string]$JobId) {
    $reply=[pscustomobject]@{reminderClaimed=$false;reminderIssued=$false;count=0;items=@();pendingCount=0;ownedElsewhere=0;waitExpired=$false}
    if ($Identity.Elevated -or $Identity.UserSid -cne $Config.targetSid) { return $reply }
    $timer=[Diagnostics.Stopwatch]::StartNew()
    $locks=[Collections.Generic.List[object]]::new()
    $pending=[Collections.Generic.List[object]]::new()
    try {
        # Serialize only discovery and claims, never the idle wait. Concurrent
        # scans cannot split the same set of reminders between conversations.
        $scan=$null
        if (!$JobId -and $Seconds) {
            $scan=Enter-RdpReminderOwner $Inbox 'scan'
            if (!$scan) { return $reply }
        }
        try {
            $paths=if ($JobId) { "$Inbox\$JobId.choice.json" } else { [IO.Directory]::EnumerateFiles($Inbox,'*.choice.json') }
            foreach ($path in $paths) {
                if ([IO.Path]::GetFileName($path) -cnotmatch '\A([a-f0-9]{32})\.choice\.json\z') { continue }
                $id=$Matches[1]
                try { $item=Get-RdpPendingReminder $Config $Identity $Inbox $id }
                catch { if ($JobId) { throw };continue } # A damaged record cannot block unrelated tests.
                if (!$item) { continue }
                try { $claim=Read-RdpReminderClaim $Inbox $item }
                catch { if ($JobId) { throw };continue }
                $reply.pendingCount++
                if (!$Seconds) { continue }
                $ms=if ($JobId) { [Math]::Max(0,($Seconds*1000-[int]$timer.ElapsedMilliseconds)) } else { 0 }
                $owner=Enter-RdpReminderOwner $Inbox $id $ms
                if (!$owner) {
                    if ($JobId) { $reply.waitExpired=$true } else { $reply.ownedElsewhere++ }
                    continue
                }
                $locks.Add($owner)
                if ($JobId -and (Read-RdpReminderClaim $Inbox $item)) { $reply.ownedElsewhere++;continue }
                $pending.Add($item)
            }
        } finally { if ($scan) { $scan.ReleaseMutex();$scan.Dispose() } }
        if ($pending.Count) {
            $reply.items=@(Wait-RdpIdleReminders $Config $Identity $Inbox $pending.ToArray() $timer $Seconds)
            $reply.count=$reply.items.Count
            $reply.reminderClaimed=$reply.count -gt 0
            $reply.waitExpired=!$reply.reminderClaimed -and $timer.Elapsed.TotalSeconds -ge $Seconds
        }
        return $reply
    } finally {
        foreach ($owner in $locks) { $owner.ReleaseMutex();$owner.Dispose() }
    }
}

function Submit-RdpReviewChoice($Config,$Identity,$Inbox,$Id,$OfferId,$Choice,[string]$BatchId) {
    if ($Identity.Elevated -or $Identity.UserSid -cne $Config.targetSid -or $Choice -cnotin 'keep','showUac','showConsoleUac' -or
        $Id -cnotmatch '\A[a-f0-9]{32}\z' -or $OfferId -cnotmatch '\A[a-f0-9]{32}\z') {
        throw 'Use a limited same-account dispatcher and an explicit exit choice.'
    }
    $consoleLogon=$null
    if ($Choice -ceq 'showConsoleUac') {
        if ($Identity.Session -le 0 -or $Identity.Session -ne (Get-IsolatedConsoleSessionId) -or
            [RdpTest.TestSessionApi]::InputDesktop() -cne 'Default') {
            throw 'Console consent requires the original active local console. No alternate prompt will be used.'
        }
        $consoleLogon=[string][RdpTest.TestSessionApi]::LogonTime($Identity.Session)
        $Choice='showUac'
    }
    $gate=Enter-RdpLifecycle
    try {
        $source=Read-RdpJson "$Inbox\$Id.json"
        if ($source.id -cne $Id) { throw 'Request identity mismatch.' }
        $job=Get-RdpStatus $Config $source $Inbox $Identity.UserSid
        $decision=Read-RdpExitChoice $job $Inbox
        $repeat=$job.exitReview.reminded -eq $true
        $file=if ($repeat) { "$Inbox\$Id.reply.json" } else { "$Inbox\$Id.choice.json" }
        if ($decision -or [IO.File]::Exists("$Inbox\$Id.allow.json") -or [IO.File]::Exists($file) -or [IO.File]::Exists("$Inbox\$Id.cancel") -or
            !(Test-RdpExitOffer $job $source $Identity.UserSid $Identity.Session $OfferId)) {
            throw 'Exit choice expired, mismatched or already consumed. Check the original status.'
        }
        if (($Choice -ceq 'showUac' -and [string]$job.exitReview.batchId -cne $BatchId) -or
            ($Choice -ceq 'keep' -and $BatchId)) { throw 'Confirm the exact batch ID for all listed instances.' }
        if ($Choice -ceq 'showUac') {
            $task=Get-RdpTask $Config
            $turns=@(Get-RdpTurns $Config $Identity $Inbox)
            # An explicit review can use this job's own blocked handoff, or a
            # user pause, but cannot preempt running work or another reservation.
            $taken=@($turns | Where-Object { $_.workerState -or [IO.File]::Exists("$Inbox\$($_.id).local") -or
                ($_.id -cne $Id -and ($_.handoffBlocked -or $_.handoffUntil)) }).Count
            $own=$turns.Count -and $turns[0].id -ceq $Id -and ($turns[0].handoffBlocked -or (!$repeat -and $turns[0].handoffUntil))
            $reserved=!$taken -and ($own -or ($turns.Count -and (Test-RdpQueuePaused $Inbox)))
            if (($turns.Count -and !$reserved) -or !(Test-RdpDispatchAvailable $Config $task)) {
                $Choice='busy'
            }
        }
        # Consume before dispatch, even if the desktop changes or dispatch fails.
        $decision=@{id=$Id;offerId=$OfferId;choice=$Choice;chosenAt=[DateTime]::UtcNow.ToString('o')
            batchId=$job.exitReview.batchId;remind=($Choice -ceq 'busy' -and !$repeat)}
        if ($consoleLogon -and $Choice -ceq 'showUac') { $decision.consoleLogon=$consoleLogon }
        Write-RdpJson $file $decision
        if ($Choice -cne 'showUac') { return }
        foreach ($suffix in 'json','turn.json','queue-end.json','intake.json','cancel') {
            if ([IO.File]::Exists("$Inbox\$OfferId.$suffix")) { throw 'Reserved review ID.' }
        }
        $request=[pscustomobject]@{version=1;id=$OfferId;mode='review';reviewOf=$Id;originSessionId=$Identity.Session
            targetSessionId=$job.session;targetUserSid=$Identity.UserSid;targetAccount=$job.account;allowCurrent=$false
            project=$job.project;suite=$job.suite;snapshot=$job.snapshot;requireAutoApproval=$false;approvalId=$null
            interactive=$true;managed=$false;requestedAt=$null}
        if ($consoleLogon) { $request|Add-Member NoteProperty consoleLogon $consoleLogon }
        $turn=New-RdpTurn $Identity $OfferId 'review' $job.project $job.suite @()
        if ($reserved) { $turn.sequence=[long]$turns[0].sequence - 1 }
        Write-RdpSubmission $Config $Identity $Inbox $request $task $turn $true 1
    } finally { Exit-RdpLifecycle $gate }
    # Only a new, successfully dispatched console choice reaches this point.
    # Neither status reads nor the background coordinator can raise this UI.
    if ($consoleLogon -and [IO.File]::Exists("$Inbox\$OfferId.json")) {
        $start=[Diagnostics.ProcessStartInfo]::new()
        $start.FileName=Join-Path $PSScriptRoot 'RdpCleanup.exe'
        $start.WorkingDirectory=$PSScriptRoot
        $start.Arguments="--ask-console $OfferId"
        $start.UseShellExecute=$false
        $start.CreateNoWindow=$true
        $helper=[Diagnostics.Process]::Start($start)
        try { $null=$helper.WaitForExit(125000) } finally { $helper.Dispose() }
    }
}

function Invoke-RdpCoordinator($Config,$Identity,$Inbox) {
    if ($Identity.Elevated) { throw 'Only a limited coordinator may dispatch.' }
    $task=Get-RdpTask $Config
    $signal=[Threading.EventWaitHandle]::new($true,'ManualReset','Local\RdpTestRunner.QueueActive')
    try {
        while ($true) {
            $gate=Enter-RdpLifecycle
            try {
                $turns=@(Get-RdpTurns $Config $Identity $Inbox)
                $waiting=@($turns | Where-Object { $_.background -and $_.owner.pid -eq $PID -and
                    $_.originSessionId -eq $Identity.Session -and ![IO.File]::Exists("$Inbox\$($_.id).json") })
                if (!$waiting.Count) { return }
                $head=$waiting[0]
                if ($head.id -ceq $turns[0].id -and !(Test-RdpQueuePaused $Inbox) -and (Test-RdpDispatchAvailable $Config $task)) {
                    try { Publish-RdpTurn $Config $Identity $Inbox $head $task }
                    catch {
                        if ([IO.File]::Exists("$Inbox\$($head.id).json")) { throw }
                        Stop-RdpTurn $Inbox $head 'dispatchRejected' $_.Exception.Message
                    }
                }
            } finally { Exit-RdpLifecycle $gate }
            if ((Test-RdpQueuePaused $Inbox) -or $turns[0].handoffBlocked) { Start-Sleep -Milliseconds 1000 }
            else { Start-Sleep -Milliseconds 350 }
        }
    } finally { $signal.Dispose() }
}
