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

function Test-RdpReminderOpen($Inbox,$Id,$BusyAt,$Kind='busy') {
    $age=([DateTimeOffset]::UtcNow-$BusyAt).TotalSeconds
    if ($age -lt 0 -or $age -ge 7200) { return $false }
    foreach ($suffix in 'allow.json','cancel','reply.json','reminder.json') {
        if ([IO.File]::Exists("$Inbox\$Id.$suffix")) { return $false }
    }
    return $Kind -cne 'initial' -or
        (![IO.File]::Exists("$Inbox\$Id.initial.json") -and ![IO.File]::Exists("$Inbox\$Id.choice.json"))
}

# Discover only a tracked, undelivered first question or an eligible one-time
# follow-up. An index is never sufficient evidence on its own.
function Get-RdpPendingReminder($Config,$Identity,$Inbox,$Id) {
    $choice="$Inbox\$Id.choice.json"
    $index="$Inbox\$Id.notice.json"
    $tracked=[IO.File]::Exists($index)
    $finished=$null
    if ([IO.File]::Exists($choice)) {
        if ([IO.File]::Exists("$Inbox\$Id.reminder.json") -or
            ([IO.File]::GetAttributes($choice) -band [IO.FileAttributes]::ReparsePoint)) { return }
        $first=Read-RdpJson $choice
        if ($first.id -cne $Id -or $first.remind -isnot [bool]) { return }
        if ($first.choice -ceq 'busy' -and $first.remind) { $kind='busy' }
        elseif ($tracked -and $first.choice -ceq 'showUac' -and !$first.remind) { $kind='preWindowsTimeout' }
        else { return }
        $at=$first.chosenAt
        $slot='reminder'
    } elseif ($tracked -and ![IO.File]::Exists("$Inbox\$Id.initial.json")) {
        $kind='initial'
        $slot='initial'
    } else { return }
    if ($tracked) {
        if ([IO.File]::GetAttributes($index) -band [IO.FileAttributes]::ReparsePoint) { return }
        $notice=Read-RdpJson $index
        if ($notice.id -cne $Id) { return }
        if ($kind -ceq 'initial') { $at=$notice.offeredAt }
    }
    $busyAt=[DateTimeOffset]::Parse($at)
    if (!(Test-RdpReminderOpen $Inbox $Id $busyAt $kind)) { return }
    $dir="$($Config.stateRoot)\jobs\$Id"
    foreach ($file in "$Inbox\$Id.json",$dir,"$dir\result.json") {
        if ([IO.File]::GetAttributes($file) -band [IO.FileAttributes]::ReparsePoint) { return }
    }
    $source=Read-RdpJson "$Inbox\$Id.json"
    if ($source.id -cne $Id -or $source.targetUserSid -cne $Identity.UserSid -or
        $source.originSessionId -ne $Identity.Session -or !$source.confirmCleanup -or
        [bool]$source.trackDelivery -ne $tracked) { return }
    $job=Get-RdpTerminalStatus (Read-RdpJson "$dir\result.json") $source $Identity.UserSid $dir
    $r=$job.exitReview
    if (!(Test-RdpExitBinding $job $source $Identity.UserSid $Identity.Session $r.offerId) -or
        !(Test-RdpCleanupDescription $job.confirmCleanup.description) -or !$job.activity.interactive) { return }
    if ($tracked -and ($notice.offerId -cne $r.offerId -or $notice.offeredAt -cne $r.offeredAt)) { return }
    if ([IO.File]::Exists("$Inbox\$Id.cleanup.json")) {
        $seen=Read-RdpJson "$Inbox\$Id.cleanup.json"
        if ($seen.id -cne $Id -or $seen.session -ne $job.session -or $seen.rootPid -ne $job.activity.rootPid -or
            (Test-RdpExitObserved $r $seen)) { return }
    }
    $decision=Read-RdpExitChoice $job $Inbox
    if ($kind -ceq 'initial') {
        if ($decision.choice -cne 'pendingDelivery') { return }
    } elseif ($decision.chosenAt -cne $at -or $decision.offerId -cne $first.offerId) { return }
    elseif ($kind -ceq 'busy') {
        if ($decision.choice -cne 'busy' -or !$decision.remind) { return }
    } else {
        $finished=Get-RdpPreWindowsTimeout $job $Inbox $decision
        if (!$finished) { return }
    }
    [pscustomobject]@{id=$Id;source=$source;job=$job;busyAt=$busyAt;chosenAt=$at;kind=$kind
        slot=$slot;finished=$finished;valid=$false;error=$null}
}

# The in-process mutex ends as the CLI returns. A short durable claim covers
# the gap between returning to Codex and the host accepting the question.
function Read-RdpReminderClaim($Inbox,$Item) {
    $path="$Inbox\$($Item.id).$($Item.slot)-claim.json"
    if (![IO.File]::Exists($path)) { return }
    if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked reminder claim.' }
    $claim=Read-RdpJson $path
    $r=$Item.job.exitReview
    $start=[DateTimeOffset]::Parse($claim.claimedAt)
    $minimum=if ($Item.kind -ceq 'initial') { 0 } else { 3 }
    if ($claim.id -cne $Item.id -or $claim.original -cne $r.offerId -or $claim.busyAt -cne $Item.chosenAt -or
        ($claim.kind -cne $Item.kind -and ($claim.kind -or $r.trackDelivery -or $Item.kind -cne 'busy')) -or
        $claim.state -cne 'claimed' -or [string]$claim.batchId -cne [string]$r.batchId -or
        $claim.offerId -cnotmatch '\A[a-f0-9]{32}\z' -or $claim.offerId -in $r.offerId,$r.initialId,$r.batchId,$Item.id,('0'*32) -or
        ($Item.finished -and $start -lt $Item.finished) -or ($start-$Item.busyAt).TotalSeconds -lt $minimum -or
        $start -gt [DateTimeOffset]::UtcNow) { throw 'Invalid reminder claim.' }
    if (([DateTimeOffset]::UtcNow-$start).TotalSeconds -lt 60) { return $claim }
}

function Confirm-RdpReminderDelivery($Config,$Identity,$Inbox,$Id,$OfferId) {
    if ($Identity.Elevated -or $Identity.UserSid -cne $Config.targetSid -or
        $Id -cnotmatch '\A[a-f0-9]{32}\z' -or $OfferId -cnotmatch '\A[a-f0-9]{32}\z') { throw 'Invalid delivery identity.' }
    $gate=Enter-RdpLifecycle
    try {
        foreach ($slot in 'initial','reminder') {
            $path="$Inbox\$Id.$slot.json"
            if (![IO.File]::Exists($path)) { continue }
            $note=Read-RdpJson $path
            if ($note.offerId -cne $OfferId) { continue }
            $source=Read-RdpJson "$Inbox\$Id.json"
            if ($note.id -cne $Id -or $note.state -cne 'delivered' -or $source.id -cne $Id -or
                $source.originSessionId -ne $Identity.Session -or $source.targetUserSid -cne $Identity.UserSid) {
                throw 'Not the delivered reminder.'
            }
            return [pscustomobject]@{id=$Id;offerId=$OfferId;delivered=$true;offeredAt=$note.offeredAt}
        }
        $item=Get-RdpPendingReminder $Config $Identity $Inbox $Id
        if (!$item) { throw 'Reminder no longer pending.' }
        $note=Read-RdpReminderClaim $Inbox $item
        $now=[DateTimeOffset]::UtcNow
        if (!$note -or $note.offerId -cne $OfferId -or ($now-[DateTimeOffset]::Parse($note.claimedAt)).TotalSeconds -ge 60 -or
            !(Test-RdpReminderOpen $Inbox $Id $item.busyAt $item.kind)) { throw 'Stale or mismatched reminder claim.' }
        $note.state='delivered'
        $note | Add-Member NoteProperty offeredAt $now.ToString('o')
        Write-RdpJson "$Inbox\$Id.$($item.slot).json" $note
        [pscustomobject]@{id=$Id;offerId=$OfferId;delivered=$true;offeredAt=$note.offeredAt}
    } finally { Exit-RdpLifecycle $gate }
}

# Called under the lifecycle gate, after checking the live targets outside it.
function New-RdpReminderClaim($Config,$Identity,$Inbox,$Item) {
    $id=$Item.id
    $fresh=Get-RdpPendingReminder $Config $Identity $Inbox $id
    if (!$fresh -or $fresh.kind -cne $Item.kind -or $fresh.chosenAt -cne $Item.chosenAt -or
        $fresh.job.exitReview.offerId -cne $Item.job.exitReview.offerId -or
        (Read-RdpReminderClaim $Inbox $fresh)) { return }
    $job=$Item.job
    $r=$job.exitReview
    $now=[DateTimeOffset]::UtcNow
    $note=@{id=$id;kind=$Item.kind;original=$r.offerId;busyAt=$Item.chosenAt;batchId=$r.batchId}
    if (!$Item.valid) {
        $note.state='unavailable'
        $note.offeredAt=$now.ToString('o')
        if ($Item.error) { $note.error=$Item.error }
        Write-RdpJson "$Inbox\$id.$($Item.slot).json" $note
        return
    }
    $note.state='claimed'
    $note.claimedAt=$now.ToString('o')
    $note.offerId=[guid]::NewGuid().ToString('N')
    $path="$Inbox\$id.$($Item.slot)-claim.json"
    Write-RdpJson $path $note -Replace:([IO.File]::Exists($path))
    $expires=$now.AddSeconds(60)
    if ($expires -gt $Item.busyAt.AddHours(2)) { $expires=$Item.busyAt.AddHours(2) }
    [pscustomobject]@{id=$id;kind=$Item.kind;project=$job.project;suite=$job.suite;session=$job.session
        image=$r.image;pid=$r.pid;created=$r.created;description=$job.confirmCleanup.description
        testState=$job.state;testExitCode=$job.exitCode
        instances=$r.instances;batchId=$r.batchId;originalOfferId=$r.offerId;offerId=$note.offerId
        claimedAt=$note.claimedAt;claimExpiresAt=$expires.ToString('o')}
}

# A guarded run cannot wait for its own ticket to disappear. Only that
# completed run may be reminded while it holds the queue. Never use the
# manual pause exception to let a different reminder overtake queued work.
function Get-RdpReminderScope($Turns,[int]$Origin) {
    if (!$Turns.Count) { return 'idle' }
    $head=$Turns[0].queueTicket
    if (!$head.Blocked -or !$head.Published -or !$head.Completed -or $head.Origin -ne $Origin) { return }
    $tickets=@($Turns | ForEach-Object { $_.queueTicket })
    if ([RdpTest.QueueStore]::Review($tickets,$head.Id,$true,$false) -eq [RdpTest.ReviewSlot]::Reserved) {
        return $head.Id
    }
}

# A first question never needs a queue slot. This also applies when a lease
# expires while another client is already waiting for recovery.
function Receive-RdpInitialClaims($Config,$Identity,$Inbox,$Pending) {
    foreach ($item in $Pending) {
        if ($item.kind -cne 'initial' -or (Read-RdpReminderClaim $Inbox $item)) { continue }
        try { $item.valid=Test-RdpReminderTarget $Config $Identity $item.job $item.source }
        catch { $item.valid=$false;$item.error=$_.Exception.GetBaseException().Message }
        $gate=Enter-RdpLifecycle
        try { New-RdpReminderClaim $Config $Identity $Inbox $item }
        finally { Exit-RdpLifecycle $gate }
    }
}

# Reuse one watcher and quiet interval for the whole batch. Activation, WTS,
# hash and process checks stay outside the lifecycle lock.
function Wait-RdpIdleReminders($Config,$Identity,$Inbox,$Pending,$Timer,[int]$Seconds) {
    $task=Get-RdpTask $Config
    $quiet=[Diagnostics.Stopwatch]::new()
    $scope=$null
    $events='RdpIdle.'+[guid]::NewGuid().ToString('N')
    $watch=[IO.FileSystemWatcher]::new($Inbox,'*.turn.json')
    try {
        $null=Register-ObjectEvent -InputObject $watch -EventName Renamed -SourceIdentifier $events
        $watch.EnableRaisingEvents=$true
        while ($Timer.Elapsed.TotalSeconds -lt $Seconds) {
            $pending=@($pending | Where-Object { Test-RdpReminderOpen $Inbox $_.id $_.busyAt $_.kind })
            if (!$pending.Count) { return }
            if ($pending.kind -ccontains 'initial') {
                $initial=@(Receive-RdpInitialClaims $Config $Identity $Inbox $pending)
                if ($initial.Count) { return $initial }
            }
            $ready=$quiet.Elapsed.TotalSeconds -ge 3
            if ($ready) {
                $available=@(foreach ($item in $pending) {
                    if ($item.kind -ceq 'initial') { continue }
                    if ($scope -cne 'idle' -and $scope -cne $item.id) { continue }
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
                    $nextScope=if (!$changed -and (Test-RdpDispatchAvailable $Config $task)) {
                        Get-RdpReminderScope @(Get-RdpTurns $Config $Identity $Inbox) $Identity.Session
                    }
                    # Recheck under the gate after validating targets. A new
                    # owner or a transition to idle needs its own quiet period.
                    if (!$nextScope) { $quiet.Reset() }
                    elseif (!$quiet.IsRunning -or $scope -cne $nextScope) {
                        $scope=$nextScope
                        $quiet.Restart()
                    }
                    elseif ($ready -and $available.Count) {
                        foreach ($item in $available) {
                            if ($Timer.Elapsed.TotalSeconds -ge $Seconds) { return }
                            New-RdpReminderClaim $Config $Identity $Inbox $item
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

function Receive-RdpReminders($Config,$Identity,$Inbox,[int]$Seconds,[string]$JobId,[switch]$InitialOnly) {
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
            $ids=if ($JobId) { $JobId } else {
                $seen=[Collections.Generic.HashSet[string]]::new()
                foreach ($suffix in 'choice','notice') {
                    foreach ($path in [IO.Directory]::EnumerateFiles($Inbox,"*.$suffix.json")) {
                        $name=[IO.Path]::GetFileName($path)
                        if ($name -cmatch '\A([a-f0-9]{32})\.(choice|notice)\.json\z' -and $seen.Add($Matches[1])) { $Matches[1] }
                    }
                }
            }
            foreach ($id in $ids) {
                try { $item=Get-RdpPendingReminder $Config $Identity $Inbox $id }
                catch { if ($JobId) { throw };continue } # A damaged record cannot block unrelated tests.
                if (!$item -or ($InitialOnly -and $item.kind -cne 'initial')) { continue }
                try { $null=Read-RdpReminderClaim $Inbox $item }
                catch { if ($JobId) { throw };continue }
                $reply.pendingCount++
                if (!$Seconds) { continue }
                $ms=if ($JobId -and !$InitialOnly) { [Math]::Max(0,($Seconds*1000-[int]$timer.ElapsedMilliseconds)) } else { 0 }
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
            if ($InitialOnly) {
                $reply.items=@(Receive-RdpInitialClaims $Config $Identity $Inbox $pending)
            } else {
                $reply.items=@(Wait-RdpIdleReminders $Config $Identity $Inbox $pending.ToArray() $timer $Seconds)
            }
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
function Add-RdpDeliveryEvidence($Config,$Inbox,$Status) {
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
            'pendingDelivery' { $receipt.stage='pendingDelivery' }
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

function Add-RdpReviewDelivery($Config,$Inbox,$Status,$OriginalOffer=$Status.exitReview) {
    Add-RdpDeliveryEvidence $Config $Inbox $Status
    if ($Status.mode -cne 'run' -or !$Status.interactive -or $Status.managed) { return }

    # Project only existing evidence. No process access, new decisions or
    # implied permission to close a program just because it was seen.
    $delivery=$Status.exitDelivery
    $review=$Status.exitReview
    $stage=if ($delivery) { $delivery.stage } else { 'notOffered' }
    $reason=if ($delivery) { $delivery.reason } else { $review.state }
    $windows='unknown'
    if ($delivery.windowsRequestAttempted -eq $true) { $windows='attempted' }
    elseif ($delivery.windowsRequestAttempted -is [bool] -and $reason -cne 'uncertainDelivery' -and
        !($review.reviewJobId -and $review.offerId -and $review.state -ceq 'unavailable')) {
        # When a worker result goes missing, the original offer's placeholder
        # false cannot tell us whether the helper reached Windows.
        $windows='notAttempted'
    }
    $cleanup=$Status.cleanup
    $incomplete=[bool](!$cleanup -or $Status.cleanupError -or $cleanup.recordError -or
        $cleanup.observationError -or $Status.activity.observationError -or $Status.handoffGuard.observationError)
    $running=$null -eq $Status.exitCode
    $choice=if ($stage -cin 'preparing','windowsRequested') { 'waitForReview' }
        elseif ($stage -cin 'declined','kept') { 'keep' }
        elseif ($stage -ceq 'received' -or $reason -ceq 'uncertainDelivery') { 'checkStatus' }
        elseif ($Status.reminderPending) { 'awaitReminder' }
        elseif ($stage -cin 'pendingDelivery','notReceived') { 'awaitChoice' }
        else { 'manualReview' }

    # Match the original offer even when a timeout before target binding
    # replaced it with a review receipt that has no PID list. A guard may
    # observe another application, but it never extends this set.
    $targets=@{}
    $offered=0
    if ($OriginalOffer.offerId -cmatch '\A[0-9a-f]{32}\z') {
        foreach ($app in Get-RdpExitInstances $OriginalOffer) {
            $offered++
            $targets["$($app.pid)/$($app.created)"]=$app.image
        }
    }
    $rows=[ordered]@{}
    foreach ($source in 'cleanup','guard','activity') {
        $items=switch ($source) {
            cleanup { $cleanup.apps }
            guard { $Status.blockingApps }
            activity { $Status.activity.externalProcesses }
        }
        foreach ($app in $items) {
            if (!(Test-IsolatedInteger $app.pid) -or $app.pid -le 0 -or $app.created -cnotmatch '\A[0-9]{1,18}\z' -or
                $app.image -isnot [string] -or $app.image -cnotmatch '\A[^\\/:*?"<>|\p{C}]{1,255}\z') {
                $incomplete=$true
                continue
            }
            $key="$($app.pid)/$($app.created)"
            if ($rows.Contains($key)) { continue }
            # Historical activity alone is not a live process check.
            $state=if ($source -ne 'activity' -and $app.state -cin 'present','exited','replaced') { $app.state } else { 'unknown' }
            $listed=$targets[$key] -ceq $app.image
            $action=if ($state -cin 'exited','replaced') { 'none' }
                elseif ($running) { 'waitForTest' }
                elseif (!$listed) { if ($state -ceq 'present') { 'manualReview' } else { 'checkStatus' } }
                elseif ($state -ceq 'unknown' -and $choice -ceq 'manualReview') { 'checkStatus' }
                else { $choice }
            $rows[$key]=[pscustomobject]@{image=$app.image;pid=$app.pid;created=$app.created
                state=$state;inOffer=$listed;nextAction=$action}
            # This records when the original instance was confirmed gone.
            # Never substitute the first window sighting or a UAC timestamp.
            $observed=[DateTimeOffset]::MinValue
            if ($source -eq 'cleanup' -and $state -cin 'exited','replaced' -and
                $app.exitObservedAt -is [string] -and
                [DateTimeOffset]::TryParseExact($app.exitObservedAt,'o',[Globalization.CultureInfo]::InvariantCulture,
                    [Globalization.DateTimeStyles]::None,[ref]$observed)) {
                $rows[$key] | Add-Member NoteProperty observedAt $observed.UtcDateTime.ToString('o')
            }
        }
    }
    $apps=@($rows.Values)
    $remaining=@($apps | Where-Object state -ceq 'present').Count
    $unknown=@($apps | Where-Object state -ceq 'unknown').Count
    # Account for every original target, including those absent from the
    # observation list. Extra processes do not enlarge the offer.
    $gone=@($apps | Where-Object {$_.inOffer -and $_.state -cin 'exited','replaced'}).Count
    $next=if ($running) { 'waitForTest' }
        elseif ($choice -ceq 'waitForReview') { $choice }
        elseif ($incomplete) { 'checkStatus' }
        elseif (!$remaining -and !$unknown) { 'none' }
        elseif ($choice -in $apps.nextAction) { $choice }
        elseif ('manualReview' -in $apps.nextAction) { 'manualReview' }
        else { 'checkStatus' }
    $receipt=[pscustomobject]@{
        stage=$stage;reason=$reason;windowsRequest=$windows;desktop=$delivery.desktop
        codexApproval=$(if ($delivery) { $delivery.codexApproval } else { 'notObservable' })
        apps=$apps;remaining=$remaining;unknown=$unknown;observationIncomplete=$incomplete
        allOfferedExited=(!$running -and !$incomplete -and $offered -gt 0 -and $gone -eq $offered)
        allExited=(!$running -and !$incomplete -and $apps.Count -gt 0 -and !$remaining -and !$unknown)
        nextAction=$next
    }
    $Status | Add-Member NoteProperty exitReceipt $receipt -Force
}

# The original task may still be idle after publishing a protected result.
# A different task, a second instance, a stale PID or an unreserved head
# never qualifies. The caller holds the same queue gate as lease retirement.
function Get-RdpReviewHost($Task,$Inbox,$Job,$Head) {
    # A paused queue also returns Reserved. Only an actual reservation on
    # our own head can exclude the one live standby from the busy count.
    if (!$Head -or $Head.id -cne $Job.id -or !$Head.queueTicket.Reserved -or
        !$Job.exitReview.trackDelivery -or !$Job.exitReview.initialId -or
        $Job.exitReview.reminded -or !$Job.workerPid -or !$Job.jobDirectory -or
        $Task.State -ne 4 -or !('RdpTest.ReviewStandby' -as [type])) { return }
    if (![RdpTest.ReviewStandby]::Active($Job.jobDirectory,$Job.workerPid,$Job.session)) { return }
    $running=@(foreach ($instance in $Task.GetInstances(0)) { [guid]$instance.InstanceGuid })
    if ($running.Count -ne 1 -or $running[0] -eq [guid]::Empty) { return }
    # Recheck under the gate. Missing, unreadable or ambiguous evidence
    # cannot identify our standby. Count the scheduler as usual (busy).
    try { $dispatch=Read-RdpJson "$Inbox\$($Job.id).dispatch.json" } catch { return }
    $bound=[guid]::Empty
    if ($dispatch.error -or $dispatch.instance -isnot [string] -or
        ![guid]::TryParse($dispatch.instance,[ref]$bound) -or $bound -ne $running[0]) { return }
    [pscustomobject]@{id=$Job.id;pid=$Job.workerPid;instance=$dispatch.instance;canContinue=$Head.queueTicket.Blocked}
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
    # Wait for transient sharing conflicts before taking the lifecycle
    # lock or consuming the choice. This probe grants no routing authority.
    if ($Choice -ceq 'showUac' -and [IO.File]::Exists("$($Config.stateRoot)\jobs\$Id\review.idle")) {
        try { Invoke-RdpReceiptIO { [void][IO.File]::ReadAllText("$Inbox\$Id.dispatch.json") } }
        catch [IO.IOException] { } # Fresh verification below decides availability.
        catch [UnauthorizedAccessException] { }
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
            $watch=[Diagnostics.Stopwatch]::StartNew()
            Write-RdpJson "$Inbox\$OfferId.review-attempt.json" @{
                id=$Id;offerId=$OfferId;batchId=$BatchId;desktop=$desktop
                retry=[bool]$RetryAfterApprovalTimeout;receivedAt=[DateTime]::UtcNow.ToString('o')
            }
            $saveMs=$watch.ElapsedMilliseconds
            $task=Get-RdpTask $Config
            $taskMs=$watch.ElapsedMilliseconds-$saveMs
            $turns=@(Get-RdpTurns $Config $Identity $Inbox)
            $scanMs=$watch.ElapsedMilliseconds-$saveMs-$taskMs
            $slot=[RdpTest.QueueStore]::Review(@($turns | ForEach-Object { $_.queueTicket }),$Id,$repeat,(Test-RdpQueuePaused $Inbox))
            $reserved=$slot -eq [RdpTest.ReviewSlot]::Reserved
            $idle=if ($reserved -and !$repeat) { Get-RdpReviewHost $task $Inbox $job $turns[0] }
            if ($slot -eq [RdpTest.ReviewSlot]::Busy) { $Choice='busy' }
            elseif ($idle) {
                # Exclude only this task's own standby from the busy count.
                if (![RdpTest.Scheduler]::Available($false,$Config.sharedLockFile)) { $Choice='busy' }
            } elseif (!(Test-RdpDispatchAvailable $Config $task)) { $Choice='busy' }
            $checkMs=$watch.ElapsedMilliseconds-$saveMs-$taskMs-$scanMs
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
        # Never persist a routing hint in a turn or accept one from a caller.
        # An RDP-local prompt always gets its own RunEx invocation.
        # A grace-only reservation permits a new dispatch, never a continuation.
        $continuation=if ($consoleLogon -and $idle.canContinue) { $idle }
        $cost=[ordered]@{receiptMs=$saveMs;taskMs=$taskMs;turnsMs=$scanMs;availabilityMs=$checkMs}
        Write-RdpSubmission $Config $Identity $Inbox $request $task $turn $true 1 -Continuation $continuation -ReviewTiming $cost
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
