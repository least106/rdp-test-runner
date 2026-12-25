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
            if ($null -ne $status.exitCode) { [IO.File]::Delete($file); continue }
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
        if ($turn.workerState) { $state=if ($turn.workerState -eq 'running') { 'running' } else { 'dispatched' } }
        elseif ([IO.File]::Exists("$Inbox\$id.local")) { $state='running' }
        $wait = [Math]::Max(0,[int]([DateTimeOffset]::UtcNow - [DateTimeOffset]$turn.queuedAt).TotalSeconds)
        [pscustomobject]@{id=$id;position=$index;sequence=$turn.sequence;state=$state;mode=$turn.kind
            project=$turn.project;suite=$turn.suite;queuedAt=$turn.queuedAt;ageSeconds=$wait}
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
                if ($turns.Count -and $turns[0].id -ceq $Id -and (Test-RdpDispatchAvailable $Config $task)) {
                    [IO.File]::Open("$inbox\$Id.local",'CreateNew','Write','None').Dispose()
                    return [pscustomobject]@{id=$Id;inbox=$inbox;sequence=$turn.sequence;queuedAt=$turn.queuedAt;taskName=$TaskName;signal=$signal}
                }
            } finally { Exit-RdpLifecycle $gate }
            Start-Sleep -Milliseconds 350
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
    $turn=New-RdpTurn $Identity $Request.id $Request.mode $Request.project $Request.suite $turns
    $turn.request=$Request
    $Request | Add-Member NoteProperty queuedAt $turn.queuedAt
    $Request | Add-Member NoteProperty sequence $turn.sequence
    $ready=!$turns.Count -and (Test-RdpDispatchAvailable $Config $Task)
    # Never put a user's request to see UAC behind somebody else's work.
    if ($Request.mode -eq 'review' -and !$ready) { throw 'Desktop busy. Exit review was not queued.' }
    if (!$ready) {
        $turn.owner=Start-RdpCoordinator $turns $Identity $Inbox
        $turn | Add-Member NoteProperty background $true
    }
    Write-RdpJson "$Inbox\$($turn.id).turn.json" $turn
    if ($ready) {
        try { Publish-RdpTurn $Config $Identity $Inbox $turn $Task }
        catch {
            if ([IO.File]::Exists("$Inbox\$($turn.id).json")) { throw }
            Stop-RdpTurn $Inbox $turn 'dispatchRejected' $_.Exception.Message
        }
    }
    [Console]::Error.WriteLine("Job $($turn.id) -> session $($Request.targetSessionId), FIFO $($turns.Count+1)")
}

# Work outside the lifecycle lock. A reminder cannot launch an application.
function Test-RdpReminderTarget($Config,$Identity,$Job,$Source) {
    $r=$Job.exitReview
    $target=Select-IsolatedTestSession -Sessions @(Get-IsolatedTestSessions) -OriginSessionId $Identity.Session -ConsoleSessionId (Get-IsolatedConsoleSessionId) -SessionId $Job.session -User $Identity.UserSid
    $hostInfo=Get-RdpLiveHost (Get-RdpHostPath $Config $Identity)
    if ($hostInfo.session -eq $Job.session -or $target.Account -ne $Job.account -or
        [string][RdpTest.TestSessionApi]::LogonTime($Job.session) -cne $r.logon) { return $false }

    $suite=Resolve-RdpSuite $Config $Job.project $Job.suite $Identity.UserSid $Source.overrides
    $app=$suite.CleanupTarget
    if (!$app -or $suite.Snapshot -cne $Job.snapshot -or $app.registration -cne $Job.confirmCleanup.registration -or
        $app.image -cne $r.image -or (Get-FileHash -LiteralPath $app.path).Hash -cne $app.sha256) { return $false }

    Initialize-RdpActivity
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

# The sole wait is owned by the calling conversation. Never add a turn, run a
# task or retain the lifecycle mutex while listening or validating the target.
function Wait-RdpReminder($Config,$Identity,$Inbox,$Source,$Job,[int]$Seconds) {
    $id=$Source.id
    $r=$Job.exitReview
    $path="$Inbox\$id.reminder.json"
    if (!$Seconds -or !$Job.reminderPending -or $Identity.Elevated -or $Identity.UserSid -cne $Config.targetSid) { return }
    $first=Read-RdpJson "$Inbox\$id.choice.json"
    $busyAt=[DateTimeOffset]::Parse($first.chosenAt)
    if ($first.id -cne $id -or $first.choice -cne 'busy' -or $first.offerId -cne $r.offerId -or
        $first.remind -isnot [bool] -or !$first.remind -or $Job.project -cne $Source.project -or
        $Job.suite -cne $Source.suite -or $Job.snapshot -cne $Source.snapshot -or
        $Job.originSessionId -ne $Identity.Session -or $Job.session -eq $Identity.Session) { return }
    $task=Get-RdpTask $Config
    $timer=[Diagnostics.Stopwatch]::StartNew()
    $quiet=[Diagnostics.Stopwatch]::new()
    $events='RdpIdle.'+[guid]::NewGuid().ToString('N')
    $watch=[IO.FileSystemWatcher]::new($Inbox,'*.turn.json')
    try {
        # Turn files are atomically renamed into place. Even a test that starts
        # and finishes between two lock checks resets the quiet interval.
        $null=Register-ObjectEvent -InputObject $watch -EventName Renamed -SourceIdentifier $events
        $watch.EnableRaisingEvents=$true
        while ($timer.Elapsed.TotalSeconds -lt $Seconds) {
            $age=([DateTimeOffset]::UtcNow-$busyAt).TotalSeconds
            if ($age -lt 0 -or $age -ge 7200 -or [IO.File]::Exists($path) -or [IO.File]::Exists("$Inbox\$id.cancel")) { return }
            $ready=$quiet.Elapsed.TotalSeconds -ge 3
            if ($ready) {
                $failure=$null
                try { $valid=Test-RdpReminderTarget $Config $Identity $Job $Source }
                catch {
                    $valid=$false
                    $failure=$_.Exception.GetBaseException().Message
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
                    elseif ($ready) {
                        $now=[DateTimeOffset]::UtcNow
                        if ([IO.File]::Exists($path) -or [IO.File]::Exists("$Inbox\$id.cancel") -or
                            $timer.Elapsed.TotalSeconds -ge $Seconds -or ($now-$busyAt).TotalSeconds -ge 7200) { return }
                        $note=@{id=$id;original=$r.offerId;busyAt=$first.chosenAt;offeredAt=$now.ToString('o');state='unavailable'}
                        if ($valid) { $note.state='issued';$note.offerId=[guid]::NewGuid().ToString('N') }
                        elseif ($failure) { $note.error=$failure }
                        Write-RdpJson $path $note
                        return $note.offerId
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

function Submit-RdpReviewChoice($Config,$Identity,$Inbox,$Id,$OfferId,$Choice) {
    if ($Identity.Elevated -or $Identity.UserSid -cne $Config.targetSid -or $Choice -cnotin 'keep','showUac' -or
        $Id -cnotmatch '\A[a-f0-9]{32}\z' -or $OfferId -cnotmatch '\A[a-f0-9]{32}\z') {
        throw 'Use a limited same-account dispatcher and an explicit exit choice.'
    }
    $gate=Enter-RdpLifecycle
    try {
        $source=Read-RdpJson "$Inbox\$Id.json"
        if ($source.id -cne $Id) { throw 'Request identity mismatch.' }
        $job=Get-RdpStatus $Config $source $Inbox $Identity.UserSid
        $decision=Read-RdpExitChoice $job $Inbox
        $repeat=$job.exitReview.reminded -eq $true
        $file=if ($repeat) { "$Inbox\$Id.reply.json" } else { "$Inbox\$Id.choice.json" }
        if ($decision -or [IO.File]::Exists($file) -or [IO.File]::Exists("$Inbox\$Id.cancel") -or
            !(Test-RdpExitOffer $job $source $Identity.UserSid $Identity.Session $OfferId)) {
            throw 'Exit choice expired, mismatched or already consumed. Check the original status.'
        }
        if ($Choice -ceq 'showUac') {
            $task=Get-RdpTask $Config
            if (@(Get-RdpTurns $Config $Identity $Inbox).Count -or !(Test-RdpDispatchAvailable $Config $task)) {
                $Choice='busy'
            }
        }
        # Consume before dispatch, even if the desktop changes or dispatch fails.
        Write-RdpJson $file @{id=$Id;offerId=$OfferId;choice=$Choice;chosenAt=[DateTime]::UtcNow.ToString('o')
            remind=($Choice -ceq 'busy' -and !$repeat)}
        if ($Choice -cne 'showUac') { return }
        foreach ($suffix in 'json','turn.json','queue-end.json','intake.json','cancel') {
            if ([IO.File]::Exists("$Inbox\$OfferId.$suffix")) { throw 'Reserved review ID.' }
        }
        $request=[pscustomobject]@{version=1;id=$OfferId;mode='review';reviewOf=$Id;originSessionId=$Identity.Session
            targetSessionId=$job.session;targetUserSid=$Identity.UserSid;targetAccount=$job.account;allowCurrent=$false
            project=$job.project;suite=$job.suite;snapshot=$job.snapshot;requireAutoApproval=$false;approvalId=$null
            interactive=$true;managed=$false;requestedAt=$null}
        Add-RdpSubmission $Config $Identity $Inbox $request $task
    } finally { Exit-RdpLifecycle $gate }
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
                if ($head.id -ceq $turns[0].id -and (Test-RdpDispatchAvailable $Config $task)) {
                    try { Publish-RdpTurn $Config $Identity $Inbox $head $task }
                    catch {
                        if ([IO.File]::Exists("$Inbox\$($head.id).json")) { throw }
                        Stop-RdpTurn $Inbox $head 'dispatchRejected' $_.Exception.Message
                    }
                }
            } finally { Exit-RdpLifecycle $gate }
            Start-Sleep -Milliseconds 350
        }
    } finally { $signal.Dispose() }
}
