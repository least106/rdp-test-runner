#requires -Version 7.6
# One transient pump per non-empty sandbox FIFO, no process per waiting ticket.
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Channels.ps1"
function Save-Head($Ticket,[string]$State,[string]$Reason,[bool]$Retire){
    if($State -eq 'queued' -and !$Ticket.BlockedAt){
        $Ticket.BlockedAt=[datetimeoffset]::UtcNow
        $Ticket.FirstBlock=$Reason
    }
    $Ticket.State=$State
    $Ticket.Reason=$Reason
    for($n=0;;$n++){
        $gate=$store.Admission()
        try{
            if($State -ceq 'running'){
                $Ticket.ClaimedAt=[datetimeoffset]::UtcNow
                $store.SetHead($Ticket,$false,$Ticket.QueuedAt+[RdpTest.QueueStore]::Timeout)
            }else{$store.SetHead($Ticket,$Retire)}
            break
        }catch{
            # An external reader can also veto retirement. Let other queue
            # clients in between bounded retries, without rerunning the job.
            if(!$Retire -or $n -ge 4 -or ($_.Exception.GetBaseException().HResult -band 65535) -notin 5,32,33){throw}
        }finally{$gate.Dispose()}
        Start-Sleep -Milliseconds 200
    }
    if($Retire -and ($Ticket.ClaimedAt -or [IO.File]::Exists("$labBase\$($Ticket.Id)\watch.ready"))){$retired.Add($Ticket.Id)}
}
function Complete-SandboxHandoff {
    # Keep the witness until a successor has its own watcher or the FIFO
    # is empty. A crash during archive must still wake the next ticket.
    foreach($id in $retired){
        $dir=Join-Path $labBase $id
        try{
            if([IO.File]::Exists("$dir\watch.ready")){
                $stream=[IO.File]::Open("$dir\handoff.done",'CreateNew','Write','None')
                try{$stream.Write([Text.Encoding]::ASCII.GetBytes($id))}finally{$stream.Dispose()}
            }
        }catch [IO.IOException],[UnauthorizedAccessException]{[Console]::Error.WriteLine("No handoff marker for $id. $_")}
    }
    $retired.Clear()
}
function Confirm-SandboxClaim($Ticket){
    if($Ticket.State -cne 'preparing' -or $Ticket.ClaimedAt){throw 'Unexpected sandbox claim.'}
    try{Save-Head $Ticket 'running' '' $false}
    catch{$Ticket.ClaimedAt=$null;$Ticket.State='preparing';throw}
    Complete-SandboxHandoff
}
function Confirm-Final($Ticket){
    if(Test-Path -LiteralPath "$labBase\owner.json"){return $false}
    $path="$labBase\$($Ticket.Id)\result.json"
    if(![IO.File]::Exists($path)){return $false}
    $end=Read-RdpJson $path
    if($end.schema -ne 1 -or $end.lab -cne $Ticket.Id -or $end.backend -cne 'sandbox' -or
       $end.ownerSid -ne $identity.UserSid -or $end.console -ne $Ticket.Origin -or
       $end.project -cne $Ticket.Project -or $end.suite -cne $Ticket.Suite -or $end.snapshot -cne $Ticket.Snapshot -or
       $end.jobs.Count -ne $Ticket.Repeat -or $end.phase -cne 'finished' -or $end.memoryMiB -ne 2048 -or
       [string]$end.sandboxApproval -cne [string]$Ticket.SandboxApproval -or $end.logon -ne $Ticket.OriginLogon -or
       ($Ticket.TraceQtShortcuts -and ![object]::Equals($end.traceQtShortcuts,$true)) -or
       $end.state -cnotin 'completed','failed','cancelled' -or
       ($end.stagedMs -and ![object]::Equals($end.stopVerified,$true)) -or
       ($end.state -ceq 'completed' -and (!$end.stopVerified -or $end.results.Count -ne $Ticket.Repeat))){
        throw 'Sandbox completion or release not verified. Retaining head.'
    }
    if($end.reason -ceq 'sandboxLost'){
        Assert-InterruptedItem $end
        $null=Get-SandboxItems $end $false
    }
    Save-Head $Ticket $end.state $end.reason $true
    $true
}

function Wait-ArchiveRetry($Review,$Attempts) {
    # Allow a short server drain without a resident monitor. An unresolved
    # record can be checked again on a later submission or explicit resume.
    if($Review.reason -notin 'controllerActive','otherInstance','clientActive','changedDuringCheck','serverBusy' -or
       $Attempts.Value -ge 3){return $false}
    $Attempts.Value++
    Start-Sleep -Seconds 5
    $true
}
function Wait-SandboxInventory($Ticket,$Reason,[ref]$Delay) {
    if(Complete-StaleSandbox $Ticket){return}
    if($Ticket.State -cne 'queued' -or $Ticket.Reason -cne $Reason){Save-Head $Ticket 'queued' $Reason $false}
    Wait-SandboxBackoff $Delay.Value $Ticket
    $Delay.Value=[math]::Min(20,$Delay.Value*2)
}
function Wait-SandboxBackoff([int]$Seconds,$Ticket) {
    for($remaining=$Seconds;$remaining -gt 0;$remaining--){
        if(!(Test-PendingSandbox $Ticket)){return}
        Start-Sleep -Seconds 1
    }
}
function Test-PendingSandbox($Ticket) {
    !$store.IsCancellationRequested($Ticket.Id) -and
        ([datetimeoffset]::UtcNow-$Ticket.QueuedAt) -lt [RdpTest.QueueStore]::Timeout
}
function Complete-StaleSandbox($Ticket) {
    if($store.IsCancellationRequested($Ticket.Id)){
        Save-Head $Ticket 'cancelled' 'cancelledByCaller' $true
    }elseif(([datetimeoffset]::UtcNow-$Ticket.QueuedAt) -ge [RdpTest.QueueStore]::Timeout){
        Save-Head $Ticket 'failed' 'queueTimeout' $true
    }else{return $false}
    $true
}

# Older submitters only see the native FIFO. After a real conflict, borrow
# one synchronous position in that FIFO, never a session or a worker. A
# refresh record is understood even by v0.4.0. Its PID + creation time let
# the native scheduler retire it if this pump disappears.
function Test-SandboxTurnCandidate($Native) {
    if(![object]::Equals($Native.paused,$false) -or ![object]::Equals($Native.handoffBlocked,$false) -or
       $Native.count -lt 1 -or $Native.count -ne $Native.items.Count){return $false}
    $first=$Native.items[0]
    $first.mode -cin 'legacy','group','run','probe' -and $first.state -cin 'running','dispatched','queued' -and
        [RdpTest.QueueStore]::ValidId($first.id)
}
function Test-SandboxTurnOwner($Record,$Turn) {
    $Record.id -ceq $Turn.id -and $Record.kind -ceq 'refresh' -and
        $Record.project -ceq 'rdp-test-runner' -and $Record.suite -ceq 'sandbox' -and
        $Record.sequence -eq $Turn.sequence -and $Record.submitterSid -ceq $identity.UserSid -and
        $Record.originSessionId -eq $identity.Session -and $Record.owner.pid -eq $Turn.owner.pid -and
        $Record.owner.start -eq $Turn.owner.start
}
function Exit-SandboxTurn($Turn) {
    if(!$Turn.joined){return}
    $gate=Enter-RdpLifecycle
    try{
        $row=Read-RdpJson "$($Turn.inbox)\$($Turn.id).turn.json"
        if(Test-SandboxTurnOwner $row $Turn){
            [RdpTest.QueueStore]::Retire($Turn.inbox,$Turn.id,$true)
        }
        $Turn.active=$false
        $Turn.joined=$false
    }finally{Exit-RdpLifecycle $gate}
}
# Only a negative hint. The scheduler cannot acquire our slot while a
# different, active ticket is first. Never reuse a view that can start work.
# Reconcile on queue changes, owner exit, result publication or at least
# every five seconds, even when directory notifications are lost.
function Test-SandboxTurnBusy($Turn) {
    $busy=$Turn.busy
    if(!$busy -or [Environment]::TickCount64 -ge $busy.until -or
       [IO.Directory]::GetLastWriteTimeUtc($Turn.inbox) -ne $busy.stamp -or
       ![IO.File]::Exists("$($Turn.inbox)\$($Turn.id).turn.json")){return $false}
    $first=$busy.tickets[0]
    if($first.Id -ceq $Turn.id -or ![IO.File]::Exists("$($busy.prefix).turn.json")){return $false}
    if($first.Local -and $first.Synchronous){
        return [IO.File]::Exists("$($busy.prefix).local") -and [RdpTest.QueueStore]::Alive($first.Owner,$first.Started)
    }
    $first.Published -and !$first.Completed -and $first.WorkerState -ceq 'running' -and
        [IO.File]::Exists("$($busy.prefix).json") -and ![IO.File]::Exists($busy.result)
}
function Update-SandboxWaitMemory($Wait) {
    # Only this transient pwsh process. Never compact under the admission,
    # start or lifecycle gates. Skip short waits and stable heaps.
    $now=[Environment]::TickCount64
    if(!$Wait.checkAt){$Wait.checkAt=$now+5000;return}
    if($now -lt $Wait.checkAt){return}
    $Wait.checkAt=$now+60000
    # A young collection can leave few occupied bytes but most of the
    # expanded segments still committed after processing an exit receipt.
    if([GC]::GetTotalMemory($false) -lt ($Wait.live+16MB) -and
       (!$Wait.committed -or [GC]::GetGCMemoryInfo().TotalCommittedBytes -lt ($Wait.committed+16MB))){return}
    [GC]::Collect(2,[GCCollectionMode]::Aggressive,$true,$true)
    $Wait.live=[GC]::GetTotalMemory($false)
    $Wait.committed=[GC]::GetGCMemoryInfo().TotalCommittedBytes
}
function Enter-SandboxTurn($Ticket,$Turn,[scriptblock]$Pending) {
    if($identity.Elevated -or $config.submitterSids -notcontains $identity.UserSid -or
       $Ticket.Origin -ne $identity.Session -or $Ticket.State -cne 'queued' -or $Ticket.ClaimedAt){
        throw 'Invalid sandbox queue participant.'
    }
    $task=Get-RdpTask $config $InstallRoot
    $inbox=Join-Path $config.stateRoot "inbox\$($identity.UserSid)"
    $Turn.inbox=$inbox
    $Turn.id=[guid]::NewGuid().ToString('N')
    $Turn.sandbox=$Ticket.Id
    $Turn.busy=$null
    if(!$Turn.memory){$Turn.memory=@{live=0L}}
    # Use the native event-driven wait. Check the original cancellation and
    # deadline outside the lifecycle gate, never under the lane start lock.
    [RdpTest.Scheduler]::Pump($inbox,$identity.Session,$Turn.id,
        {
            if(!(& $Pending)){throw [OperationCanceledException]::new('Sandbox wait ended.')}
            Assert-SandboxLogin $Ticket
            # Pauses and handoff guards also allocate during reconciliation
            # even though they never qualify for the busy shortcut.
            if($Turn.joined){Update-SandboxWaitMemory $Turn.memory}
            $Turn.skip=Test-SandboxTurnBusy $Turn
            if(!$Turn.skip){$Turn.gate=Enter-RdpLifecycle}
        },
        {if(!$Turn.skip){Exit-RdpLifecycle $Turn.gate}},
        {
            # This two-ticket view always fails Scheduler.CanStart. Only a
            # full scan under the lifecycle gate can produce a positive result.
            if($Turn.skip){return ,$Turn.busy.tickets}
            $Turn.busy=$null
            $rows=@(Get-RdpTurns $config $identity $inbox)
            if(!$Turn.joined){
                $row=New-RdpTurn $identity $Turn.id refresh rdp-test-runner sandbox $rows
                $Turn.sequence=$row.sequence
                $Turn.owner=$row.owner
                Write-RdpJson "$inbox\$($Turn.id).turn.json" $row
                $Turn.joined=$true
                $rows=@(Get-RdpTurns $config $identity $inbox)
            }
            if(($rows.queueTicket | Where-Object RecoveryPending) -and
               (Resume-RdpCoordinator $config $identity $inbox $rows -RunnerRoot $InstallRoot)){
                $rows=@(Get-RdpTurns $config $identity $inbox)
            }
            $own=$rows | Where-Object id -CEQ $Turn.id
            if(!(Test-SandboxTurnOwner $own $Turn)){throw 'Sandbox turn changed.'}
            $first=$rows[0].queueTicket
            if($first.Id -cne $Turn.id -and (($first.Local -and $first.Synchronous) -or
               ($first.Published -and !$first.Completed -and $first.WorkerState -ceq 'running'))){
                $Turn.busy=@{tickets=[RdpTest.Ticket[]]@($first,$own.queueTicket);until=[Environment]::TickCount64+5000
                    stamp=[IO.Directory]::GetLastWriteTimeUtc($inbox);prefix="$inbox\$($first.Id)"
                    result="$($config.stateRoot)\jobs\$($first.Id)\result.json"}
            }
            return ,([RdpTest.Ticket[]]$rows.queueTicket)
        },
        {Test-RdpDispatchAvailable $config $task},
        {throw 'A sandbox turn cannot dispatch to RDP.'},(Join-Path $config.stateRoot 'jobs'))
    $Turn.active=$true
}
function Test-SandboxTurnActive($Native,$Ticket,$Turn) {
    if(!$Turn.joined -or !$Turn.active -or $Turn.sandbox -cne $Ticket.Id -or
       ![object]::Equals($Native.paused,$false) -or ![object]::Equals($Native.handoffBlocked,$false) -or
       $Native.count -lt 1 -or $Native.count -ne $Native.items.Count){return $false}
    $first=$Native.items[0]
    if($first.id -cne $Turn.id -or $first.sequence -ne $Turn.sequence -or $first.state -cne 'running' -or
       $first.mode -cne 'refresh' -or $first.project -cne 'rdp-test-runner' -or $first.suite -cne 'sandbox'){return $false}
    foreach($other in $Native.items | Select-Object -Skip 1){
        if($other.state -cne 'queued'){return $false}
    }
    Test-SandboxTurnOwner (Read-RdpJson "$($Turn.inbox)\$($Turn.id).turn.json") $Turn
}

function Request-SandboxStart($Ticket,$Turn,[scriptblock]$Pending) {
    if(Test-Path -LiteralPath "$labBase\owner.json"){return 'sandboxOccupied'}
    $cli=Join-Path (Get-LabPackage).InstallLocation 'wsb.exe'
    # Start only the CPU clock here. Inspect the peer and current memory
    # under the start lock after the list RPC, as on the final recheck.
    try{$window=Get-HostSample -Begin}catch{return 'sampleUnavailable'}
    # A cancelled list RPC is not a user cancellation. Retry only this
    # read, without consuming a claim or keeping the RDP slot.
    try{if(@(Get-LabInstances -CanRetry $Pending).Count){return 'sandboxOccupied'}}
    catch{return 'sandboxServiceUnavailable'}
    Reserve-SandboxStart $Ticket -Turn $Turn -Window $window
}

function Invoke-SandboxPump($pump) {
    if(!$pump){return}
    $retired=[Collections.Generic.List[string]]::new()
    $attempts=0
    $delay=2
    $waitingId=$null
    $memory=@{live=0L}
    try{
        while($true){
            $gate=$store.Admission()
            try{
                $head=$store.Pending()|Select-Object -First 1
                if(!$head){
                    $pump.Dispose()
                    $pump=$null
                    Complete-SandboxHandoff
                    return
                }
            }finally{$gate.Dispose()}
            $labPath="$labBase\$($head.Id)"
            if($head.Id -cne $waitingId){$waitingId=$head.Id;$delay=2;$attempts=0}
            Assert-Ticket $head -Historical
            if($head.ReuseGroup){
                . "$PSScriptRoot\SandboxReuse.ps1"
                if($head.ReuseOwner){
                    try{Complete-SandboxMember $head}
                    catch{
                        # An unreadable parent or an ambiguous receipt cannot
                        # turn a member into a new cold start on resume.
                        [Console]::Error.WriteLine("Cannot reconcile sandbox member $($head.Id). $_")
                        Save-Head $head 'needsReview' 'reuseUnverified' $false
                        return
                    }
                    continue
                }
            }
            # Reconciliation is not an attempt to claim the ticket. A late
            # cancellation must never override a previous controller's receipt.
            if($head.Origin -ne $identity.Session -or
               ($head.OriginLogon -gt 0 -and $head.OriginLogon -ne (Get-RdpLogonTime $identity.Session))){
                $review=Invoke-SandboxArchive $head.Id -Commit
                if($review.archived){continue}
                if(Wait-ArchiveRetry $review ([ref]$attempts)){continue}
                # Leave unclaimed and already terminal tickets untouched. In
                # particular, writing 'preparing' again would re-run the claim guard.
                if($head.ClaimedAt -and $head.State -cin 'running','needsReview'){
                    Save-Head $head 'needsReview' $review.reason $false
                }
                return
            }
            $fair=@{memory=$memory}
            try{
                if($head.State -ceq 'preparing' -and !$head.ClaimedAt){
                    # The pump is exclusive. A previous owner could not issue a
                    # start before durably switching this ticket to running.
                    if(!(Confirm-Final $head)){Save-Head $head 'failed' 'interruptedBeforeClaim' $true}
                    continue
                }
                if($head.ClaimedAt){
                    # The previous pump died. LabWatch owns the one recovery attempt. A missing PID
                    # or a briefly empty wsb list is never sufficient evidence to hand off.
                    if(Confirm-Final $head){continue}
                    Save-Head $head 'needsReview' 'Check the original lab and recover by its original ID.' $false
                    return
                }
                if($head.State -in 'failed','cancelled'){
                    Save-Head $head $head.State $head.Reason $true
                    continue
                }
                if($head.State -ne 'queued'){return}
                if($head.CancelRequested){Save-Head $head 'cancelled' 'cancelledByCaller' $true;continue}
                Assert-SandboxLogin $head
                if(([datetimeoffset]::UtcNow-$head.QueuedAt) -ge [RdpTest.QueueStore]::Timeout){
                    Save-Head $head 'failed' 'queueTimeout' $true
                    continue
                }
                if(Test-Path -LiteralPath $labPath){throw 'Lab ID already exists.'}
                if($head.Channel -cne 'sandbox' -or $head.SessionId -or $head.Repeat -notin 1..10){throw 'Invalid sandbox ticket.'}
                if($head.VcRuntime){$null=Get-RdpLocalPath $head.VcRuntime -Directory}
                if(Test-Path -LiteralPath "$labBase\owner.json"){
                    # A standalone lab can predate the first queued job.
                    $base=$labBase
                    try{$owner=Read-LabOwner}
                    catch{
                        if(!(Test-Path -LiteralPath "$labBase\owner.json")){continue}
                        Save-Head $head 'queued' 'evidenceUnverified' $false
                        return
                    }
                    if($owner.ownerSid -ceq $identity.UserSid -and [object]::Equals($owner.queueMember,$false) -and
                       ($owner.console -ne $identity.Session -or $owner.logon -ne $head.OriginLogon)){
                        $review=Invoke-SandboxArchive $owner.lab -Commit
                        if($review.archived){$attempts=0;continue}
                        if(Wait-ArchiveRetry $review ([ref]$attempts)){continue}
                        Save-Head $head 'queued' $review.reason $false
                        return
                    }
                    if($owner.ownerSid -cne $identity.UserSid -or ![object]::Equals($owner.queueMember,$false)){
                        Save-Head $head 'queued' 'ownerMismatch' $false
                        return
                    }
                }
                $pendingCheck={Test-PendingSandbox $head}
                # Don't read the whole snapshot on every blocked poll. The
                # sandbox entry revalidates its exact digest before staging.
                $why=Request-SandboxStart $head $fair $pendingCheck
                if(Complete-StaleSandbox $head){continue}
                if($why -ceq 'peerBusy' -and $fair.wait){
                    if($head.Reason -ne $why){Save-Head $head 'queued' $why $false}
                    Enter-SandboxTurn $head $fair $pendingCheck
                    if(!(& $pendingCheck)){continue}
                    # A potentially long wait invalidates the inventory and budget.
                    $why=Request-SandboxStart $head $fair $pendingCheck
                    if(Complete-StaleSandbox $head){continue}
                }
                if($why){
                    Exit-SandboxTurn $fair
                    Update-SandboxWaitMemory $memory
                    if($why -ceq 'sandboxServiceUnavailable'){
                        Wait-SandboxInventory $head $why ([ref]$delay)
                        continue
                    }
                    if($head.Reason -ne $why){Save-Head $head 'queued' $why $false}
                    Wait-SandboxBackoff ($why -ceq 'sandboxOccupied' ? 3 : 5) $head
                    continue
                }
                $plan=@{Project=$head.Project;Suite=$head.Suite;Snapshot=$head.Snapshot;Repeat=$head.Repeat;LabId=$head.Id
                    QueueMember=$true;OnPrepared={Confirm-SandboxClaim $head};Pending=$pendingCheck
                    BeginBudget={Get-HostSample -Begin}
                    BeforeCreate={param($window) Reserve-SandboxStart $head -Recheck -Turn $fair -Window $window}}
                if($head.VcRuntime){$plan.VcRuntime=$head.VcRuntime}
                if($head.SandboxApproval){$plan.SandboxApproval=$head.SandboxApproval}
                if($head.TraceQtShortcuts){$plan.TraceQtShortcuts=$true}
                if($head.ReuseGroup){
                    $plan.ReuseGroup=$head.ReuseGroup
                    $plan.OnReuse={Invoke-SandboxReuse $head $fair}
                }
                $null=& "$sandboxDir\Invoke-SandboxLab.ps1" @plan -InstallRoot $InstallRoot
                if(!(Confirm-Final $head)){throw 'No final receipt.'}
            }catch{
                Exit-SandboxTurn $fair
                if(!$head.ClaimedAt -and $_.Exception.GetBaseException() -is [OperationCanceledException] -and
                   ([datetimeoffset]::UtcNow-$head.QueuedAt) -ge [RdpTest.QueueStore]::Timeout){
                    Save-Head $head 'failed' 'queueTimeout' $true
                    continue
                }
                if($head.State -cin 'completed','failed','cancelled'){throw}
                $wait=$_.Exception.Data['sandboxWait']
                if($wait -cin 'sandboxServiceUnavailable','sandboxOccupied' -and !$head.ClaimedAt -and
                   $head.State -cin 'queued','preparing' -and !(Test-Path -LiteralPath $labPath)){
                    Update-SandboxWaitMemory $memory
                    Wait-SandboxInventory $head $wait ([ref]$delay)
                    continue
                }
                $message=$_.Exception.GetBaseException().Message
                if(!$head.ClaimedAt -and $_.Exception.GetBaseException() -is [OperationCanceledException] -and
                   $store.IsCancellationRequested($head.Id)){
                    Save-Head $head 'cancelled' 'cancelledByCaller' $true
                    continue
                }
                $uncertain=$head.ClaimedAt -or $head.Origin -ne $identity.Session
                if($uncertain){
                    Save-Head $head 'needsReview' $message $false
                    return
                }
                Save-Head $head 'failed' $message $true
            }finally{Exit-SandboxTurn $fair}
        }
    }finally{if($pump){$pump.Dispose()}}
}

function Reserve-SandboxStart($Ticket,[switch]$Recheck,$Turn,$Window){
    if($Recheck){
        if($Ticket.State -cne 'running' -or !$Ticket.ClaimedAt){throw 'Missing original sandbox claim.'}
        Assert-SandboxLogin $Ticket
    }
    $start=$store.TryStart()
    if(!$start){return 'startBusy'}
    try{
        try{
            $native=Get-RdpLaneQueue -ForBudget
            if($Turn.active){
                if(!(Test-SandboxTurnActive $native $Ticket $Turn)){return 'peerBusy'}
                $peer='idle'
            }else{$peer=Get-RdpPeer $native -HoldingSandbox:$Recheck}
            $sample=Get-HostSample -Window $Window
            $budget=Get-LaneBudget $Ticket $sample $peer
            if($Turn -and !$Recheck -and !$Turn.joined -and $budget.reason -ceq 'peerBusy' -and
               (Test-SandboxTurnCandidate $native) -and (Get-LaneBudget $Ticket $sample 'idle').allowed){
                $Turn.wait=$true
            }
        }catch{return 'sampleUnavailable'}
        if(!$budget.allowed){return $budget.reason}
        if(!$Recheck){Save-Head $Ticket 'preparing' '' $false}
    }finally{$start.Dispose()}
}

if($MyInvocation.InvocationName -ne '.'){Invoke-SandboxPump ($store.TryPump())}
