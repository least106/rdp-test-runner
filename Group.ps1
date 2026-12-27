#requires -Version 7.0
# One FIFO ticket per coordinator. Children use the normal request, worker and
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

function Get-RdpGroupStatus($Config,$Identity,$Inbox,[string]$Id,[string]$Intent,[switch]$Recheck) {
    if (![RdpTest.QueueStore]::ValidId($Id) -or $Config.submitterSids -notcontains $Identity.UserSid) {
        throw 'Invalid group identity.'
    }
    $share=[IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
    $file=Invoke-RdpReceiptIO { [IO.File]::Open("$Inbox\$Id.group.json",'Open','Read',$share) }
    try {
        $reader=[IO.StreamReader]::new($file)
        try { $group=ConvertFrom-RdpJson ($reader.ReadToEnd()) } finally { $reader.Dispose() }
    } finally { $file.Dispose() }
    if ($group.mode -cne 'group' -or $group.id -cne $Id -or $group.originSessionId -ne $Identity.Session -or
        ($Intent -and $group.intent -cne $Intent)) { throw 'Request ID belongs to another submission.' }
    if ($null -eq $group.exitCode -and ![RdpTest.QueueStore]::Alive($group.owner.pid,$group.owner.start)) {
        # The coordinator may have committed its final receipt between the
        # atomic read and the liveness check. Reopen once after it exits.
        if (!$Recheck) { return Get-RdpGroupStatus $Config $Identity $Inbox $Id $Intent -Recheck }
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

function Start-RdpGroupCoordinator($Config,$Identity,$Inbox,$Id,$Intent,
        [ValidateSet('group-worker','compare-worker')][string]$Worker,[string[]]$Inputs) {
    # The coordinator outlives the client, owns its own ticket and never
    # inherits MCP pipes. Pass only validated data, never a script or path.
    $start=[Diagnostics.ProcessStartInfo]::new((Get-RdpPowerShell))
    $start.UseShellExecute=$true
    $start.WindowStyle='Hidden'
    $start.WorkingDirectory=$PSScriptRoot
    foreach ($arg in @('-NoLogo','-NoProfile','-NonInteractive','-WindowStyle','Hidden','-File',
        "$PSScriptRoot\rdp-test.ps1",$Worker)+$Inputs) { $start.ArgumentList.Add([string]$arg) }
    $p=[Diagnostics.Process]::Start($start)
    try { Wait-RdpGroupAdmission $Config $Identity $Inbox $Id $Intent $p $Worker }
    finally { $p.Dispose() }
}

function Wait-RdpGroupAdmission($Config,$Identity,$Inbox,$Id,$Intent,$Process,$Worker) {
    # Duplicate submits may observe the reservation before FIFO admission.
    # Never wait with the lifecycle gate held by the reader.
    $clock=[Diagnostics.Stopwatch]::StartNew()
    do {
        if ([IO.File]::Exists("$Inbox\$Id.group.json")) {
            $receipt=Get-RdpGroupStatus $Config $Identity $Inbox $Id $Intent
            if ($Worker -eq 'compare-worker' -or $receipt.sequence -or $null -ne $receipt.exitCode) { return $receipt }
        } elseif ($Process -and $Process.HasExited) {
            if ([IO.File]::Exists("$Inbox\$Id.group.json")) { continue }
            if ($Process.ExitCode -eq 6) {
                if ($Worker -eq 'compare-worker') { throw 'Comparison approval required.' }
                throw 'Group approval required.'
            }
            throw 'Group coordinator stopped before admission.'
        }
        Start-Sleep -Milliseconds 60
    } while ($clock.Elapsed.TotalSeconds -lt 45)
    throw 'Group admission still pending. Query the original request ID.'
}

function Get-RdpGroupGrantKey($Item) {
    # Keep the existing key for single-project groups. A comparison can use
    # the same suite name in multiple projects, each with its own grant.
    if ($Item.snapshot) { return "$($Item.project):$($Item.suite):$($Item.snapshot)" }
    $Item.suite
}

function Resolve-RdpGroupPlan($Config,$Identity,$Project,$Items) {
    $grants=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    $empty=[pscustomobject]@{}
    $snapshot=$null
    foreach ($item in $Items) {
        if ($item.mode -ceq 'probe') { continue }
        $key=Get-RdpGroupGrantKey $item
        if ($grants.ContainsKey($key)) { continue }
        $target=$item.project ?? $Project
        try {
            $suite=Resolve-RdpSuite $Config $target $item.suite $Identity.UserSid $empty
            $needs=Get-RdpRequirements $suite
            $check=Get-RdpAutoApproval $Config $target $item.suite $Identity.UserSid $suite $needs $empty
        } catch {
            if ($item.snapshot) { throw 'Group approval required.' }
            throw
        }
        $expected=$item.snapshot ?? $snapshot
        if (!$check.approved -or !$check.grantId -or $needs.requiresAdministrator -or $needs.requiresInteraction -or
            !$suite.Snapshot -or ($expected -and $expected -cne $suite.Snapshot)) { throw 'Group approval required.' }
        if (!$item.snapshot) { $snapshot=$suite.Snapshot }
        $grants.Add($key,$check.grantId)
    }
    [pscustomobject]@{snapshot=$snapshot;grants=$grants}
}

function Assert-RdpGroupTurn($Config,$Identity,$Inbox,$Group) {
    $head=@(Get-RdpTurns $Config $Identity $Inbox)[0]
    if (!$head -or $head.id -cne $Group.id -or !$head.queueTicket.Local -or $head.kind -cne 'refresh' -or
        $head.sequence -ne $Group.sequence -or $head.project -cne $Group.project -or $head.suite -cne 'group' -or
        $head.originSessionId -ne $Identity.Session -or $head.owner.pid -ne $PID -or
        $head.owner.start -ne $Group.owner.start) { throw 'Group lost its queue slot.' }
}

function Invoke-RdpGroup($Config,$Identity,$Inbox,[string]$Project,[string]$Suites,[int]$BudgetSeconds,[string]$Id,
        [switch]$Background,[string]$ExpectedBinding,[switch]$Comparison) {
    $names=$Suites.Split(',')
    if (![RdpTest.QueueStore]::ValidId($Id) -or $Identity.Elevated -or $Identity.Session -le 0 -or
        $Identity.UserSid -ne $Config.targetSid -or $Config.submitterSids -notcontains $Identity.UserSid -or
        $names.Count -lt 2 -or $names.Count -gt 8 -or $BudgetSeconds -lt 5 -or $BudgetSeconds -gt 1800 -or
        $Project -match '\s' -or $Suites -match '\s') { throw 'Invalid group submission.' }
    if ($Comparison) {
        if ($Project -or $names.Count -gt 7) { throw 'Invalid group submission.' }
        $names=@('@probe')+$names
    } else { Assert-RdpName $Project }
    $items=for ($i=0;$i -lt $names.Count;$i++) {
        $mode='run'
        $name=$names[$i]
        if ($i -eq 0 -and $name -ceq '@probe') { $mode='probe'; $name=$null }
        elseif ($Comparison) {
            $parts=$name.Split(':')
            if ($parts.Count -ne 3 -or $parts[2] -cnotmatch '\A[0-9a-f]{64}\z') { throw 'Invalid group submission.' }
            Assert-RdpName $parts[0]
            Assert-RdpName $parts[1]
            $name=$parts[1]
        } else { Assert-RdpName $name }
        $entry=[pscustomobject]@{id=$null;mode=$mode;suite=$name;state='pending';reason=$null
            exitCode=$null;processExitCode=$null;workerPowerShell=$null;dispatched=$false
            session=$null;started=$null;finished=$null;autoApproved=$false}
        if ($Comparison -and $mode -ceq 'run') {
            $entry | Add-Member -NotePropertyMembers @{project=$parts[0];snapshot=$parts[2]}
        }
        $entry
    }
    if ($Comparison) { $Project=$items[1].project }
    $path="$Inbox\$Id.group.json"
    $kind=if ($Comparison) { 'comparisonGroup' } elseif ($Background -or $ExpectedBinding) { 'approvedGroup' } else { 'group' }
    $intent=Get-RdpIntent @($Identity.Session,$kind,$Project,$Suites,$BudgetSeconds)
    $plan=$null
    if ($kind -cne 'group') {
        if ([IO.File]::Exists($path)) { return Wait-RdpGroupAdmission $Config $Identity $Inbox $Id $intent }
        foreach ($suffix in 'json','turn.json','intake.json','queue-end.json','cancel','local') {
            if ([IO.File]::Exists("$Inbox\$Id.$suffix")) {
                if ([IO.File]::Exists($path)) { return Wait-RdpGroupAdmission $Config $Identity $Inbox $Id $intent }
                throw 'Reserved request ID.'
            }
        }
        # Re-resolve in the child. A refresh or grant change between approval
        # and process startup cannot redirect an already reviewed request.
        $plan=Resolve-RdpGroupPlan $Config $Identity $Project $items
        $binding=Get-RdpIntent @($intent,$plan.snapshot,$plan.grants)
        if ($ExpectedBinding -and $binding -cne $ExpectedBinding) { throw 'Group approval required.' }
        if ($Background) {
            $selector=if ($Comparison) { '@compare' } else { $Project }
            return Start-RdpGroupCoordinator $Config $Identity $Inbox $Id $intent 'group-worker' @(
                $selector,$Suites,$BudgetSeconds,$Id,$binding)
        }
    }
    $gate=Enter-RdpLifecycle
    try {
        if ([IO.File]::Exists($path)) { return Get-RdpGroupStatus $Config $Identity $Inbox $Id $intent }
        foreach ($suffix in 'json','turn.json','intake.json','queue-end.json','cancel','local') {
            if ([IO.File]::Exists("$Inbox\$Id.$suffix")) { throw 'Reserved request ID.' }
        }
        $group=[pscustomobject]@{id=$Id;mode='group';project=$Project;snapshot=$plan.snapshot;state='queued';reason=$null
            sequence=$null;managed=$false;autoApproved=[bool]$plan
            exitCode=$null;budgetSeconds=$BudgetSeconds;queuedAt=[DateTimeOffset]::UtcNow.ToString('o')
            started=$null;deadlineUtc=$null;finished=$null;session=$null;items=$items;originSessionId=$Identity.Session
            intent=$intent;owner=(Get-RdpQueueOwner ([Diagnostics.Process]::GetCurrentProcess()))}
        if ($Comparison) { $group | Add-Member NoteProperty comparison $true }
        Write-RdpJson $path $group
    } finally { Exit-RdpLifecycle $gate }

    $turn=$null
    $deadline=$null
    $stage='approvalRequired'
    try {
        if (!$plan) { $plan=Resolve-RdpGroupPlan $Config $Identity $Project $items }
        $group.snapshot=$plan.snapshot
        $group.autoApproved=$true
        $grants=$plan.grants
        $empty=[pscustomobject]@{}
        $stage='queueFailed'
        $turn=Enter-RdpLocalTurn $Config $Identity $Id 'refresh' $Project 'group' -OnJoined {
            param($ticket)
            $group.sequence=$ticket.sequence
            $group.queuedAt=$ticket.queuedAt
            Write-RdpJson "$Inbox\$($ticket.id).group.json" $group -Replace
        }
        $turn | Add-Member NoteProperty groupOrigin $Identity.Session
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
            $target=$item.project ?? $Project
            $child=New-RdpTurn $Identity ([guid]::NewGuid().ToString('N')) $item.mode $target $item.suite @()
            while ($true) {
                $left=($deadline-[DateTimeOffset]::UtcNow).TotalMilliseconds
                if ($left -le 0) { throw [TimeoutException]::new('Group budget expired.') }
                $gate=Enter-RdpLifecycle ([Math]::Clamp([int]$left,1,50000))
                try {
                    if (Test-RdpQueuePaused $Inbox) { $stage='queuePaused'; throw 'Queue paused.' }
                    Assert-RdpGroupTurn $Config $Identity $Inbox $group
                    if ([DateTimeOffset]::UtcNow -ge $deadline) { throw [TimeoutException]::new('Group budget expired.') }
                    if (!$desktop) {
                        $stage='desktopUnavailable'
                        $desktop=Get-RdpGroupTarget $Config $Identity $gate
                        $group.session=$desktop.session
                        $group.managed=$true
                        $stage='dispatchRejected'
                        if (Test-RdpQueuePaused $Inbox) { $stage='queuePaused'; throw 'Queue paused.' }
                        Assert-RdpGroupTurn $Config $Identity $Inbox $group
                    }
                    if (Test-RdpDispatchAvailable $Config $task) {
                        $run=$item.mode -ceq 'run'
                        # Publish the ID under the lifecycle gate immediately
                        # before dispatch so a crash never hides a sent child.
                        $item.id=$child.id
                        Write-RdpJson $path $group -Replace
                        $child.request=[pscustomobject]@{version=1;id=$item.id;mode=$item.mode;originSessionId=$Identity.Session
                            targetSessionId=$desktop.session;targetUserSid=$Config.targetSid;targetAccount=$desktop.account
                            allowCurrent=$false;project=$(if ($run) { $target });suite=$item.suite
                            snapshot=$(if ($run) { $item.snapshot ?? $group.snapshot });requireAutoApproval=$run
                            approvalId=$(if ($run) { $grants[(Get-RdpGroupGrantKey $item)] });interactive=$false;managed=$true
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
            $item.processExitCode=$status.processExitCode
            $item.workerPowerShell=$status.workerPowerShell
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
