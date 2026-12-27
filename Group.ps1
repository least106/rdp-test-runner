#requires -Version 7.0
# One synchronous FIFO ticket. Children use the normal request, worker and
# result bindings. The summary is never an authorization or a restart log.

function Complete-RdpGroup($Group,$State,$Code,$Reason) {
    $Group.state=$State
    $Group.exitCode=$Code
    $Group.reason=$Reason
    $Group.finished=[DateTimeOffset]::UtcNow.ToString('o')
    foreach ($child in $Group.items) {
        if ($child.state -ceq 'pending') {
            $child.state='skipped'
            $child.reason=$Reason
        }
    }
}

function Get-RdpGroupStatus($Config,$Identity,$Inbox,[string]$Id,[string]$Intent) {
    if (![RdpTest.QueueStore]::ValidId($Id) -or $Config.submitterSids -notcontains $Identity.UserSid) {
        throw 'Invalid group identity.'
    }
    # Allow atomic replacement while another CLI reads this generation.
    $file=[IO.File]::Open("$Inbox\$Id.group.json",'Open','Read',([IO.FileShare]::Read -bor [IO.FileShare]::Delete))
    try {
        $reader=[IO.StreamReader]::new($file)
        try { $group=ConvertFrom-RdpJson ($reader.ReadToEnd()) } finally { $reader.Dispose() }
    } finally { $file.Dispose() }
    if ($group.mode -cne 'group' -or $group.id -cne $Id -or $group.originSessionId -ne $Identity.Session -or
        ($Intent -and $group.intent -cne $Intent)) { throw 'Request ID belongs to another submission.' }
    if ($null -eq $group.exitCode -and ![RdpTest.QueueStore]::Alive($group.owner.pid,$group.owner.start)) {
        # No second coordinator. A previously dispatched child may still be
        # finishing. Its own protected result remains authoritative.
        foreach ($child in $group.items) {
            if ($child.state -cin 'pending','queued','running' -and [RdpTest.QueueStore]::ValidId($child.id) -and
                ([IO.File]::Exists("$Inbox\$($child.id).json") -or ($group.legacy -and $child.dispatched))) {
                $child.dispatched=$true
                $child.state='unknown'
            }
        }
        Complete-RdpGroup $group 'environmentFailed' 1 'coordinatorStopped'
    }
    $group.PSObject.Properties.Remove('owner')
    $group.PSObject.Properties.Remove('intent')
    $group
}

function Set-RdpGroupFailure($Group,$Reason,$Exception,$Config,$Identity) {
    Complete-RdpGroup $Group 'environmentFailed' 1 $Reason
    if ($Reason -ceq 'desktopUnavailable' -and !$Exception.Data['desktopBlocker']) {
        Set-RdpDesktopBlocker $Exception $Config $Identity
    }
    $blocker=$Exception.Data['desktopBlocker']
    if ($blocker -and $Reason -in 'desktopUnavailable','dispatchRejected') {
        $Group | Add-Member NoteProperty desktopBlocker $blocker
    } else {
        [Console]::Error.WriteLine($Exception.Message)
    }
}

function Get-RdpGroupTarget($Config,$Identity,$Lease) {
    $select=@{OriginSessionId=$Identity.Session;ConsoleSessionId=(Get-IsolatedConsoleSessionId);SessionId=-1}
    $target=Get-RdpSubmissionTarget $Config $Identity $select $false $true $Lease
    $live=Get-RdpLiveHost (Get-RdpHostPath $Config $Identity)
    if ($target.UserSid -ne $Config.targetSid -or !$live -or $live.session -ne $target.Id -or !$live.token) {
        throw 'Managed desktop unavailable.'
    }
    $stop=[Threading.EventWaitHandle]::OpenExisting("Local\RdpTestRunner.Stop.$($live.token)")
    try { if ($stop.WaitOne(0)) { throw 'The desktop is being released.' } } finally { $stop.Dispose() }
    $refresh=[Threading.EventWaitHandle]::OpenExisting("Local\RdpTestRunner.Refresh.$($live.token)")
    try { $null=$refresh.Set() } finally { $refresh.Dispose() }
    [pscustomobject]@{session=$target.Id;account=$target.Account;token=$live.token}
}

function Invoke-RdpGroup($Config,$Identity,$Inbox,[string]$Project,[string]$Suites,[int]$BudgetSeconds,[string]$Id) {
    $names=$Suites.Split(',')
    if (![RdpTest.QueueStore]::ValidId($Id) -or $Identity.Elevated -or $Identity.Session -le 0 -or
        $Identity.UserSid -ne $Config.targetSid -or $Config.submitterSids -notcontains $Identity.UserSid -or
        $names.Count -lt 2 -or $names.Count -gt 8 -or $BudgetSeconds -lt 5 -or $BudgetSeconds -gt 1800 -or
        $Project -match '\s' -or $Suites -match '\s') { throw 'Invalid group submission.' }
    Assert-RdpName $Project
    $items=for ($i=0;$i -lt $names.Count;$i++) {
        $mode='run'
        $name=$names[$i]
        if ($i -eq 0 -and $name -ceq '@probe') { $mode='probe'; $name=$null }
        else { Assert-RdpName $name }
        [pscustomobject]@{id=[guid]::NewGuid().ToString('N');mode=$mode;suite=$name;state='pending';reason=$null
            exitCode=$null;dispatched=$false;session=$null;started=$null;finished=$null;autoApproved=$false}
    }
    $path="$Inbox\$Id.group.json"
    $intent=Get-RdpIntent @($Identity.Session,'group',$Project,$Suites,$BudgetSeconds)
    $gate=Enter-RdpLifecycle
    try {
        if ([IO.File]::Exists($path)) { return Get-RdpGroupStatus $Config $Identity $Inbox $Id $intent }
        foreach ($suffix in 'json','turn.json','intake.json','queue-end.json','cancel','local') {
            if ([IO.File]::Exists("$Inbox\$Id.$suffix")) { throw 'Reserved request ID.' }
        }
        $group=[pscustomobject]@{id=$Id;mode='group';project=$Project;snapshot=$null;state='queued';reason=$null
            exitCode=$null;budgetSeconds=$BudgetSeconds;queuedAt=[DateTimeOffset]::UtcNow.ToString('o')
            started=$null;deadlineUtc=$null;finished=$null;session=$null;items=$items;originSessionId=$Identity.Session
            intent=$intent;owner=(Get-RdpQueueOwner ([Diagnostics.Process]::GetCurrentProcess()))}
        Write-RdpJson $path $group
    } finally { Exit-RdpLifecycle $gate }

    $turn=$null
    $deadline=$null
    $stage='approvalRequired'
    try {
        # Freeze the expected snapshot and grants before queuing, then let
        # Publish-RdpTurn revalidate them independently for every child.
        $grants=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
        $empty=[pscustomobject]@{}
        foreach ($item in $items) {
            if ($item.mode -ceq 'probe' -or $grants.ContainsKey($item.suite)) { continue }
            $suite=Resolve-RdpSuite $Config $Project $item.suite $Identity.UserSid $empty
            $needs=Get-RdpRequirements $suite
            $check=Get-RdpAutoApproval $Config $Project $item.suite $Identity.UserSid $suite $needs $empty
            if (!$check.approved -or !$check.grantId -or $needs.requiresAdministrator -or $needs.requiresInteraction -or
                !$suite.Snapshot -or ($group.snapshot -and $group.snapshot -cne $suite.Snapshot)) {
                throw 'Groups require preapproved noninteractive suites in one snapshot.'
            }
            $group.snapshot=$suite.Snapshot
            $grants.Add($item.suite,$check.grantId)
        }
        $stage='queueFailed'
        $turn=Enter-RdpLocalTurn $Config $Identity $Id 'refresh' $Project 'group'
        $start=[DateTimeOffset]::UtcNow
        $deadline=$start.AddSeconds($BudgetSeconds)
        $group.queuedAt=$turn.queuedAt
        $group.started=$start.ToString('o')
        $group.deadlineUtc=$deadline.ToString('o')
        $group.state='running'
        Write-RdpJson $path $group -Replace
        $task=Get-RdpTask $Config
        $desktop=$null
        $firstFailure=$null
        foreach ($item in $items) {
            $stage='dispatchRejected'
            $child=New-RdpTurn $Identity $item.id $item.mode $Project $item.suite @()
            while ($true) {
                $left=($deadline-[DateTimeOffset]::UtcNow).TotalMilliseconds
                if ($left -le 0) { throw [TimeoutException]::new('Group budget expired.') }
                $gate=Enter-RdpLifecycle ([Math]::Clamp([int]$left,1,50000))
                try {
                    if (Test-RdpQueuePaused $Inbox) { $stage='queuePaused'; throw 'Queue paused.' }
                    $queue=@(Get-RdpTurns $Config $Identity $Inbox)
                    if (!$queue.Count -or $queue[0].id -cne $Id -or !$queue[0].queueTicket.Local) { throw 'Group lost its queue slot.' }
                    if ([DateTimeOffset]::UtcNow -ge $deadline) { throw [TimeoutException]::new('Group budget expired.') }
                    if (!$desktop) {
                        $stage='desktopUnavailable'
                        $desktop=Get-RdpGroupTarget $Config $Identity $gate
                        $group.session=$desktop.session
                        $stage='dispatchRejected'
                        if (Test-RdpQueuePaused $Inbox) { $stage='queuePaused'; throw 'Queue paused.' }
                    }
                    if (Test-RdpDispatchAvailable $Config $task) {
                        $run=$item.mode -ceq 'run'
                        $child.request=[pscustomobject]@{version=1;id=$item.id;mode=$item.mode;originSessionId=$Identity.Session
                            targetSessionId=$desktop.session;targetUserSid=$Config.targetSid;targetAccount=$desktop.account
                            allowCurrent=$false;project=$(if ($run) { $Project });suite=$item.suite
                            snapshot=$(if ($run) { $group.snapshot });requireAutoApproval=$run
                            approvalId=$(if ($run) { $grants[$item.suite] });interactive=$false;managed=$true
                            ownerToken=$desktop.token;overrides=$empty;intent=$null;requestedAt=$null
                            queuedAt=$child.queuedAt;sequence=$turn.sequence;groupId=$Id;groupDeadlineUtc=$group.deadlineUtc}
                        Publish-RdpTurn $Config $Identity $Inbox $child $task
                        $item.dispatched=$true
                        $item.session=$desktop.session
                        $item.state='queued'
                        break
                    }
                } finally { Exit-RdpLifecycle $gate }
                Start-Sleep -Milliseconds 150
            }
            $stage='childStatusFailed'
            Write-RdpJson $path $group -Replace
            do {
                $status=Get-RdpStatus $Config $child.request $Inbox $Identity.UserSid
                if ($null -ne $status.exitCode) { break }
                if ($item.state -cne $status.state) {
                    $item.state=$status.state
                    Write-RdpJson $path $group -Replace
                }
                # Allow the worker to publish its own timeout and close its job.
                # A lost worker cannot keep the whole FIFO reserved indefinitely.
                if ([DateTimeOffset]::UtcNow -ge $deadline.AddSeconds(5)) { throw [TimeoutException]::new('Worker receipt pending.') }
                Start-Sleep -Milliseconds 150
            } while ($true)
            if ($status.state -cin 'passed','testFailed' -and ($status.groupId -cne $Id -or
                $status.groupDeadlineUtc -cne $group.deadlineUtc -or ($run -and $status.autoApproved -isnot [bool]) -or
                ($run -and !$status.autoApproved))) { throw 'Unbound group result.' }
            $item.state=$status.state
            $item.reason=$status.reason
            $item.exitCode=$status.exitCode
            $item.started=$status.started
            $item.finished=$status.finished
            $item.autoApproved=[bool]$status.autoApproved
            if ($run -and $status.state -ceq 'testFailed') {
                # Preserve both sides of an A/B comparison. Only assertions
                # may fail without making the next dispatch unsafe.
                if (!$firstFailure) { $firstFailure=$item }
            } elseif ($status.exitCode -ne 0) {
                Complete-RdpGroup $group $status.state $status.exitCode ($status.reason ?? 'childFailed')
                break
            }
            # Charge completion to the worker timestamp. Polling a finished
            # final child just after the deadline must not turn a pass into a
            # timeout. The next dispatch still checks the live clock.
            if ([DateTimeOffset]::Parse($status.finished) -gt $deadline) {
                Complete-RdpGroup $group 'timedOut' 124 'groupTimeout'
                break
            }
            Write-RdpJson $path $group -Replace
        }
        if ($null -eq $group.exitCode) {
            if ($firstFailure) { Complete-RdpGroup $group 'testFailed' $firstFailure.exitCode ($firstFailure.reason ?? 'childFailed') }
            else { Complete-RdpGroup $group 'passed' 0 $null }
        }
    } catch {
        if ($item -and $item.state -cin 'pending','queued','running' -and [IO.File]::Exists("$Inbox\$($item.id).json")) {
            $item.dispatched=$true
            $item.state='unknown'
        }
        if ($deadline -and [DateTimeOffset]::UtcNow -ge $deadline) { Complete-RdpGroup $group 'timedOut' 124 'groupTimeout' }
        elseif ($stage -ceq 'queuePaused') { Complete-RdpGroup $group 'cancelled' 125 $stage }
        else { Set-RdpGroupFailure $group $stage $_.Exception $Config $Identity }
    } finally {
        try { Write-RdpJson $path $group -Replace }
        finally { Exit-RdpLocalTurn $turn }
    }
    Get-RdpGroupStatus $Config $Identity $Inbox $Id
}
