#requires -Version 7.6
# An opt-in lease never changes the physical owner, plan, display or watcher.
# Called inside the original lab; the guest only knows fixed, random slot IDs.
function Get-ReuseCandidate($Leader,$Previous,[long]$Deadline) {
    $nextSample=0
    while((Get-LabMs) -lt $Deadline){
        if(!$display.Visible() -or [IO.File]::Exists("$root\cancel")){$state.reuse.end='closing';return}
        $gate=$store.Admission()
        try{
            $queue=$store.Pending()
            if(!$queue.Count -or $queue[0].Id -cne $Leader.Id -or $queue[0].CancelRequested){
                $state.reuse.end='ownerChanged';return
            }
            # Completed slots keep a running ticket until the physical sandbox
            # is released. Observe late cancellation even with no next ticket.
            for($i=0;$i -lt $Previous.Count;$i++){
                $member=$queue[$i+1]
                if(!$member -or $member.Id -cne $Previous[$i] -or $member.ReuseOwner -cne $Leader.Id -or
                   $member.ReuseJob -cne $state.reuse.slots[$i] -or $member.Intent -cne $state.reuse.members[$i].intent -or
                   !$Leader.CompatibleWith($member) -or $member.State -cne 'running' -or !$member.ClaimedAt -or $member.EndReuse){
                    $state.reuse.end='queueChanged';return
                }
                if($member.CancelRequested){$state.reuse.end='memberCancelled';return}
            }
            $next=$queue[$Previous.Count+1]
        }finally{$gate.Dispose()}
        if($next){
            Assert-Ticket $next
            if(!$Leader.CompatibleWith($next) -or $next.State -cne 'queued' -or $next.CancelRequested -or
               $next.ClaimedAt -or $next.ReuseOwner -or $next.ReuseJob -or
               [datetimeoffset]::UtcNow -ge $next.QueuedAt+[RdpTest.QueueStore]::Timeout){
                $state.reuse.end='differentRequest';return
            }
            return $next
        }
        # A waiting update, pause or other native work gets the desktop back.
        $view=Get-NativeQueuePreview
        if($view.count -or $view.paused){$state.reuse.end='nativeQueue';return}
        if((Get-LabMs) -ge $nextSample){
            $budget=Get-LaneBudget $Leader (Get-HostSample) idle
            if(!$budget.allowed){$state.reuse.end=$budget.reason;return}
            $nextSample=(Get-LabMs)+2500
        }
        $left=$Deadline-(Get-LabMs)
        if($left -gt 0){Start-Sleep -Milliseconds ([math]::Min(350L,$left))}
    }
    $state.reuse.end='idleTimeout'
}

function Request-ReuseMember($Leader,$Candidate,[string[]]$Previous,[string]$Job,[long]$Deadline) {
    Assert-SandboxLogin $Candidate
    $fresh=Resolve-RdpSuite (Get-RdpConfiguration) $Candidate.Project $Candidate.Suite $identity.UserSid
    if(!$fresh.RegistrationId -or $fresh.RegistrationId -cne $state.reuse.registration -or
       $fresh.Snapshot -cne $Candidate.Snapshot -or (Get-LabInputStamp $fresh.Snapshot) -cne $state.stamp){
        throw 'Deployment changed.'
    }
    Assert-LabSuite $fresh
    foreach($dll in $state.runtime.Keys){
        if((Get-FileHash -LiteralPath (Join-Path $Candidate.VcRuntime $dll)).Hash -cne $state.runtime[$dll]){
            throw 'Runtime changed.'
        }
    }
    Confirm-LabOwner $state
    Confirm-LabProof
    if([IO.Directory]::Exists("$outputRoot\$Job") -or [IO.File]::Exists("$outputRoot\$Job.accepted.json") -or
       [IO.File]::Exists("$outputRoot\$Job.started.json") -or [IO.File]::Exists("$outputRoot\$Job.result.json")){
        throw 'Unexpected previous slot evidence.'
    }
    $startLock=$store.TryStart()
    if(!$startLock){$state.reuse.end='startBusy';return $false}
    try{
        $view=Get-RdpLaneQueue -ForBudget
        if((Get-RdpPeer $view) -cne 'idle'){$state.reuse.end='nativeQueue';return $false}
        $budget=Get-LaneBudget $Candidate (Get-HostSample) idle
        if(!$budget.allowed){$state.reuse.end=$budget.reason;return $false}
        Assert-SandboxLogin $Candidate
        Assert-LabApproval $Candidate $fresh $identity.UserSid
        Assert-LabRegistration $Candidate $fresh $identity.UserSid
        $gate=$store.Admission()
        try{
            if((Get-LabMs) -ge $Deadline){$state.reuse.end='idleTimeout';return $false}
            if(Test-Path -LiteralPath "$base\$($Candidate.Id)"){throw 'Member directory already exists.'}
            if(!$store.ClaimMember($Leader,$Candidate,$Previous,$Job,[RdpTest.QueueStore]::Timeout)){
                $state.reuse.end='queueChanged';return $false
            }
            # After ClaimMember a crash is an interrupted member, never permission to launch it cold.
            $null=Initialize-LabRoot $base $Candidate.Id
        }finally{$gate.Dispose()}
    }finally{$startLock.Dispose()}
    $true
}

function Invoke-SandboxReuse($Leader,$Turn) {
    $batch=$state.reuse
    $prior=$Leader
    $lastJob=$state.jobs[0]
    $previous=@()
    try {
        while($true){
            Write-LabRecord tested @{id=$prior.Id;job=$lastJob} -Directory "$base\$($prior.Id)" -CreateOnly
            if($prior.EndReuse){$batch.end='explicitEnd';break}
            if($Turn.joined){$batch.end='nativeTurn';break}
            if($previous.Count -ge $batch.slots.Count){$batch.end='capacity';break}
            # Reserve the full guest deadline, dispatch wait and receipt
            # grace period before letting a new submission use this VM.
            $latest=420000L-([math]::Min(180,[int]$bound.TimeoutSeconds)+25)*1000L
            $deadline=[math]::Min($latest,(Get-LabMs)+15000L)
            $next=Get-ReuseCandidate $Leader $previous $deadline
            if(!$next){break}
            $job=$batch.slots[$previous.Count]
            if(!(Request-ReuseMember $Leader $next $previous $job $deadline)){break}
            $part=[ordered]@{id=$next.Id;intent=$next.Intent;previous=$lastJob;state='running'
                jobs=@($job);results=@();startMs=Get-LabMs}
            $batch.members+=@($part)
            Save-LabCheckpoint
            try{Invoke-LabJobs -Work $part -WorkRoot "$base\$($next.Id)"}
            catch{
                $part.reason=$_.Exception.GetBaseException().Message
                $part.state=if($part.reason -ceq 'Cancelled by caller.'){'cancelled'}else{'failed'}
            }
            $part.endMs=Get-LabMs
            Save-LabCheckpoint
            if($part.state -cne 'completed'){$batch.end='memberFailed';break}
            $previous+=$next.Id
            $prior=$next
            $lastJob=$job
        }
    }catch{
        # Never replace an already verified owner outcome with an idle or
        # follower error. Return to the original controller's normal stop proof.
        $batch.end='reuseUnavailable'
        $batch.error=$_.Exception.GetBaseException().Message
    }
}

# The physical owner must have a terminal, released receipt before the FIFO
# can publish any derived receipt. Works after a restart between retirements.
function Complete-SandboxMember($Ticket) {
    if(![RdpTest.QueueStore]::ValidId($Ticket.ReuseOwner) -or ![RdpTest.QueueStore]::ValidId($Ticket.ReuseJob) -or
       !$Ticket.ClaimedAt -or $Ticket.State -cnotin 'running','needsReview','completed','cancelled','failed'){
        throw 'Invalid sandbox member.'
    }
    $gate=$store.Admission()
    try{$leader=$store.Find($Ticket.ReuseOwner)}finally{$gate.Dispose()}
    Assert-Ticket $leader -Historical
    if(!$leader.CompatibleWith($Ticket) -or !$leader.ClaimedAt -or $leader.ReuseOwner -or
       $leader.State -cnotin 'completed','cancelled','failed'){throw 'Release pending for original sandbox.'}
    $receipt=Read-RdpJson (Get-RdpLocalPath "$labBase\$($leader.Id)\result.json")
    if($receipt.lab -cne $leader.Id -or $receipt.phase -cne 'finished' -or $receipt.state -cne $leader.State -or
       $receipt.backend -cne 'sandbox' -or $receipt.schema -ne 1 -or !$receipt.queueMember -or
       [string]$receipt.sandboxApproval -cne [string]$Ticket.SandboxApproval -or
       $receipt.ownerSid -cne $identity.UserSid -or $receipt.logon -ne $Ticket.OriginLogon -or
       $receipt.console -ne $Ticket.Origin -or $receipt.project -cne $Ticket.Project -or
       $receipt.suite -cne $Ticket.Suite -or $receipt.snapshot -cne $Ticket.Snapshot -or
       $receipt.reuse.group -cne $Ticket.ReuseGroup -or $receipt.reuse.slots -cnotcontains $Ticket.ReuseJob -or
       ![object]::Equals($receipt.stopVerified,$true) -or $receipt.memoryMiB -ne 2048){
        throw 'Unverified sandbox owner release.'
    }
    # Bind the claimed slot to its position as well as the request. A crash
    # between claim and first checkpoint can leave only the final slot absent.
    $slots=$receipt.reuse.slots
    $members=$receipt.reuse.members
    $index=[array]::IndexOf([string[]]$slots,$Ticket.ReuseJob)
    $prior=if($index -eq 0){$receipt.jobs[0]}else{$slots[0]}
    $part=$members[$index]
    if($slots.Count -ne 2 -or $slots[0] -ceq $slots[1] -or $slots -ccontains $receipt.jobs[0] -or
       $index -lt 0 -or $members.Count -gt 2 -or $index -gt $members.Count -or
       ($index -lt $members.Count -and (!$part -or $part.id -cne $Ticket.Id -or $part.intent -cne $Ticket.Intent -or
        $part.previous -cne $prior -or $part.jobs.Count -ne 1 -or $part.jobs[0] -cne $Ticket.ReuseJob)) -or
       @($members|Where-Object id -CEQ $Ticket.Id).Count -ne [int][bool]$part){throw 'Invalid slot binding.'}
    $outcome='failed'
    $why='reuseInterrupted'
    $results=@()
    if($part -and $part.state -cin 'completed','cancelled','failed' -and
       (Test-IsolatedInteger $part.startMs) -and (Test-IsolatedInteger $part.endMs) -and $part.endMs -ge $part.startMs){
        $results=@($part.results)
        $outcome=$part.state
        $why=$part.reason
        $null=Get-SandboxItems $part ($outcome -ceq 'completed')
        if($outcome -ceq 'completed' -and $results.Count -ne 1){throw 'Incomplete member receipt.'}
    }
    if($outcome -ceq 'completed' -and ![object]::Equals($receipt.inputRemoved,$true)){
        $outcome='failed';$why='cleanupFailed'
    }
    $record=[ordered]@{schema=1;backend='sandbox';lab=$Ticket.Id;reuseOwner=$leader.Id
        phase='finished';state=$outcome;reason=$why;project=$Ticket.Project;suite=$Ticket.Suite
        snapshot=$Ticket.Snapshot;ownerSid=$identity.UserSid;console=$Ticket.Origin;logon=$Ticket.OriginLogon
        queueMember=$true;sandboxApproval=$Ticket.SandboxApproval;memoryMiB=2048;guest=$receipt.guest
        started=$Ticket.ClaimedAt.ToString('o');finished=$receipt.finished;elapsedMs=if($part.endMs){$part.endMs-$part.startMs}
        jobs=@($Ticket.ReuseJob);results=$results;stopVerified=$true;inputRemoved=$receipt.inputRemoved}
    if($part.collectionError){$record.collectionError=$part.collectionError}
    if($why -ceq 'sandboxLost'){
        if($index -ne $members.Count-1 -or $receipt.archivedAt -or !$receipt.stagedMs -or
           $receipt.inFlight -or $receipt.results.Count -ne 1 -or $results.Count -ne 0){
            throw 'Unexpected interrupted member.'
        }
        $record.epochMs=$receipt.epochMs
        $record.stopIssued=$receipt.stopIssued
        $record.releaseEvidence=$receipt.releaseEvidence
        $record.inFlight=$part.inFlight
        Assert-InterruptedItem $record
    }
    $dir=Join-Path $labBase $Ticket.Id
    if(![IO.Directory]::Exists($dir)){$null=Initialize-LabRoot $labBase $Ticket.Id}
    Assert-LabDirectory $dir
    if([IO.File]::Exists("$dir\result.json")){
        $old=Read-RdpJson (Get-RdpLocalPath "$dir\result.json")
        if($old.lab -cne $Ticket.Id -or $old.reuseOwner -cne $leader.Id -or $old.jobs[0] -cne $Ticket.ReuseJob -or
           $old.state -cne $outcome -or $old.reason -cne $why -or $old.snapshot -cne $Ticket.Snapshot){
            throw 'Unexpected member result.'
        }
        if($why -ceq 'sandboxLost'){
            Assert-InterruptedItem $old
            foreach($key in 'id','pid','started','firstReceiptMs','sentMs'){
                if($old.inFlight.$key -cne $record.inFlight.$key){throw 'Changed interruption evidence.'}
            }
        }
    }else{Write-LabRecord result $record -Directory $dir -CreateOnly}
    Save-Head $Ticket $outcome $why $true
}
