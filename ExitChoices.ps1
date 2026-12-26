#requires -Version 5.1
# Opt-in review and reminder delivery use the existing job and offer identifiers.
# Work outside the lifecycle lock. A reminder cannot launch an application.
function Test-RdpReminderTarget($Config,$Identity,$Job,$Source) {
    $r=$Job.exitReview
    $target=Select-IsolatedTestSession -Sessions @(Get-IsolatedTestSessions) -OriginSessionId $Identity.Session -ConsoleSessionId (Get-IsolatedConsoleSessionId) -SessionId $Job.session -User $Identity.UserSid
    $hostInfo=Get-RdpLiveHost (Get-RdpHostPath $Config $Identity)
    if ($hostInfo.session -eq $Job.session -or $target.Account -ne $Job.account -or
        [string](Get-RdpLogonTime $Job.session) -cne $r.logon) { return $false }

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

# A missed tool call has no local side effects. Do not infer *why* it did
# not arrive. Any trace, including a partial dispatch, closes the retry path.
function Test-RdpReviewTrace($Config,$Inbox,$Id,$OfferId,$Job) {
    foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($Inbox,"$OfferId.*")) { return $true }
    foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($Config.stateRoot+'\jobs',$OfferId)) { return $true }
    foreach ($suffix in 'reply.json','cancel','allow.json') {
        foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($Inbox,"$Id.$suffix")) { return $true }
    }
    if ([IO.File]::Exists("$Inbox\$Id.cleanup.json")) {
        $seen=Read-RdpJson "$Inbox\$Id.cleanup.json"
        if ($seen.id -cne $Id -or $seen.session -ne $Job.session -or $seen.rootPid -ne $Job.activity.rootPid -or
            (Test-RdpExitObserved $Job.exitReview $seen)) { return $true }
    }
    return $false
}

# Status is a projection. In particular neither claiming an offer nor starting
# its worker proves that the Windows prompt was displayed.
function Add-RdpReviewDelivery($Config,$Inbox,$Status) {
    $r=$Status.exitReview
    if ($Status.mode -cne 'run' -or !$r) { return }
    $offer=if ($r.reviewJobId) { $r.reviewJobId } else { $r.offerId }
    if ($offer -cnotmatch '\A[a-f0-9]{32}\z' -or !$offer) { return }
    $id=$Status.id
    $receipt=[ordered]@{offerId=$offer;stage='failed';codexApproval='notObservable'
        windowsRequestAttempted=$null;reason=$r.reason}
    if ($r.uacRequested -is [bool]) { $receipt.windowsRequestAttempted=$r.uacRequested }
    try {
        $path="$Inbox\$offer.review-attempt.json"
        if ([IO.File]::Exists($path)) {
            $a=Read-RdpJson $path
            if ($a.id -cne $id -or $a.offerId -cne $offer -or $a.desktop -cnotin 'rdp','console' -or
                $a.retry -isnot [bool]) { throw 'Invalid exit submission receipt.' }
            $receipt.receivedAt=$a.receivedAt
            $receipt.desktop=$a.desktop
            if ($a.retry) { $receipt.codexApproval='timeoutReported' }
        }
        switch -CaseSensitive ($r.state) {
            'awaitingChoice' {
                if ($receipt.receivedAt) { $receipt.stage='received'; $receipt.reason='decisionNotRecorded' }
                elseif ($Status.cleanupError -or (Test-RdpReviewTrace $Config $Inbox $id $offer $Status)) {
                    $receipt.reason='uncertainDelivery'
                } else { $receipt.stage='notReceived' }
            }
            'requested' {
                $receipt.stage=if ($receipt.windowsRequestAttempted) { 'windowsRequested' } else { 'preparing' }
            }
            'exited' { $receipt.stage='completed' }
            { $_ -cin 'busy','kept','expired','declined' } { $receipt.stage=$r.state }
            default { if (!$receipt.reason) { $receipt.reason=$r.state } }
        }
    } catch { $receipt.reason='uncertainDelivery' }
    if ($r.state -ceq 'awaitingChoice' -and $receipt.stage -cne 'notReceived') { $Status.reviewPending=$false }
    $receipt.notify=($receipt.stage -in 'busy','received','failed','declined','expired')
    $Status | Add-Member NoteProperty exitDelivery ([pscustomobject]$receipt) -Force
}

function Submit-RdpReviewChoice($Config,$Identity,$Inbox,$Id,$OfferId,$Choice,[string]$BatchId,[switch]$RetryAfterApprovalTimeout) {
    if ($Identity.Elevated -or $Identity.UserSid -cne $Config.targetSid -or $Choice -cnotin 'keep','showUac','showConsoleUac' -or
        $Id -cnotmatch '\A[a-f0-9]{32}\z' -or $OfferId -cnotmatch '\A[a-f0-9]{32}\z') {
        throw 'Use a limited same-account dispatcher and an explicit exit choice.'
    }
    if ($RetryAfterApprovalTimeout) {
        # The caller can report a pre-execution timeout. This grants nothing.
        # Recheck expensive live bindings outside the shared queue lock.
        $original=Read-RdpJson "$Inbox\$Id.json"
        if ($original.id -cne $Id -or $Choice -ceq 'keep') { throw 'Retry requires the original exit UAC choice.' }
        $prior=Get-RdpStatus $Config $original $Inbox $Identity.UserSid
        if ((Read-RdpExitChoice $prior $Inbox) -or
            !(Test-RdpExitOffer $prior $original $Identity.UserSid $Identity.Session $OfferId) -or
            [string]$prior.exitReview.batchId -cne $BatchId -or
            (Test-RdpReviewTrace $Config $Inbox $Id $OfferId $prior) -or
            !(Test-RdpReminderTarget $Config $Identity $prior $original)) {
            throw 'Exit choice expired, mismatched or already consumed. No retry.'
        }
    }
    $consoleLogon=$null
    if ($Choice -ceq 'showConsoleUac') {
        if ($Identity.Session -le 0 -or $Identity.Session -ne (Get-IsolatedConsoleSessionId) -or
            [RdpTest.TestSessionApi]::InputDesktop() -cne 'Default') {
            throw 'Console consent requires the original active local console. No alternate prompt will be used.'
        }
        $consoleLogon=[string](Get-RdpLogonTime $Identity.Session)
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
            if (Test-RdpReviewTrace $Config $Inbox $Id $OfferId $job) {
                throw 'Exit choice already consumed or delivery uncertain. Check the original status.'
            }
            # First writer wins against a delayed original, a retry or a crash.
            $desktop=if ($consoleLogon) { 'console' } else { 'rdp' }
            Write-RdpJson "$Inbox\$OfferId.review-attempt.json" @{
                id=$Id;offerId=$OfferId;batchId=$BatchId;desktop=$desktop
                retry=[bool]$RetryAfterApprovalTimeout;receivedAt=[DateTime]::UtcNow.ToString('o')
            }
            $task=Get-RdpTask $Config
            $turns=@(Get-RdpTurns $Config $Identity $Inbox)
            $slot=[RdpTest.QueueStore]::Review(@($turns | ForEach-Object { $_.queueTicket }),$Id,$repeat,(Test-RdpQueuePaused $Inbox))
            $reserved=$slot -eq [RdpTest.ReviewSlot]::Reserved
            if ($slot -eq [RdpTest.ReviewSlot]::Busy -or !(Test-RdpDispatchAvailable $Config $task)) {
                $Choice='busy'
            }
        }
        # Consume before dispatch, even if the desktop changes or dispatch fails.
        $decision=@{id=$Id;offerId=$OfferId;choice=$Choice;chosenAt=[DateTime]::UtcNow.ToString('o')
            batchId=$job.exitReview.batchId;remind=($Choice -ceq 'busy' -and !$repeat)}
        if ($consoleLogon -and $Choice -ceq 'showUac') { $decision.consoleLogon=$consoleLogon }
        Write-RdpJson $file $decision
        if ($Choice -cne 'showUac') { return }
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
