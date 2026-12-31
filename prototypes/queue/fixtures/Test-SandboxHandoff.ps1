#requires -Version 7.6
# Exercise the real pump against a disposable ledger. Never run wsb or the native CLI.
$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\..\..\src\queue\SandboxPump.ps1"
$sandbox=[IO.Directory]::CreateTempSubdirectory('sandbox-handoff-')
$labBase=$sandbox.FullName
$store=[SandboxLab.LaneStore]::new($labBase,$identity.UserSid)
function Invoke-RdpLaneCli {throw 'Unexpected RDP request.'}
function Get-LabPackage {throw 'Unexpected sandbox launch.'}
function Get-RdpLaneQueue {
    if($peerQueue){return $peerQueue}
    [pscustomobject]@{count=0;paused=$false;handoffBlocked=$false}
}
function Get-HostSample { [pscustomobject]@{FreeMiB=$script:free;CommitFreeMiB=9999;CpuPercent=0} }
function Resolve-RdpSuite {throw 'Polling attempted to rehash a deployment.'}
function New-Head([long]$Sequence,[string]$State,[int]$Repeat=1){
    $row=[SandboxLab.Ticket]@{Id=[guid]::NewGuid().ToString('N');Channel='sandbox';Project='demo';Suite='smoke'
        Origin=$identity.Session;OriginLogon=123;Repeat=$Repeat;Snapshot='a'*64;Sequence=$Sequence;State=$State;QueuedAt=[datetimeoffset]::UtcNow}
    $row.Intent=Get-TicketIntent $row
    $store.Admit($row)
    $row
}
function Add-VerifiedReceipt($Ticket){
    $key=$Ticket.Id
    $null=[IO.Directory]::CreateDirectory("$labBase\$key")
    [IO.File]::WriteAllText("$labBase\$key\watch.ready",'test')
    $record=@{schema=1;lab=$key;backend='sandbox';ownerSid=$identity.UserSid;console=$Ticket.Origin;logon=$Ticket.OriginLogon
        project=$Ticket.Project;suite=$Ticket.Suite;snapshot=$Ticket.Snapshot;jobs=@('b'*32);phase='finished'
        memoryMiB=2048;state='completed';stagedMs=5;stopVerified=$true;results=@(@{ok=$true})}
    Write-RdpJson "$labBase\$key\result.json" $record
}
function Get-RdpLogonTime {123}
try{
    $first=New-Head 1 queued
    $trace=[SandboxLab.Ticket]@{Channel='sandbox';Requested='sandbox';TraceQtShortcuts=$true}
    $enabled=Get-TicketIntent $trace
    $trace.TraceQtShortcuts=$false
    if($enabled -ceq (Get-TicketIntent $trace)){throw 'Tracing was not part of the request identity.'}
    $script:free=1
    if((Reserve-SandboxStart $first) -cne 'physicalMemory' -or $store.Find($first.Id).State -cne 'queued'){
        throw 'Capacity wait consumed a claim.'
    }
    $script:free=9999
    $native=[IO.File]::Open("$labBase\queue\$($identity.UserSid)\native.lock",'Open','ReadWrite','None')
    try {
        if((Reserve-SandboxStart $first) -cne 'startBusy' -or $store.Find($first.Id).State -cne 'queued'){
            throw 'Sandbox started during a pending native submission.'
        }
    }finally{$native.Dispose()}
    if((Reserve-SandboxStart $first) -or $store.Find($first.Id).State -cne 'preparing'){throw 'Missing reservation.'}
    $retired=[Collections.Generic.List[string]]::new()
    # Simulate a pump dying before checkpoint creation, a completed test whose
    # controller died before archive, and a death between terminal write and rename.
    Invoke-SandboxPump ($store.TryPump())
    if($store.Find($first.Id).Reason -cne 'interruptedBeforeClaim' -or $store.Pending().Length){
        throw 'Unclaimed reservation retained.'
    }
    $second=New-Head 3 preparing
    Confirm-SandboxClaim $second
    $update=@{id='1'*32;mode='update';project='rdp-test-runner';suite='update';state='queued'}
    $peerQueue=@{count=1;items=@($update);paused=$false;handoffBlocked=$false}
    if((Get-RdpPeer $peerQueue) -eq 'idle'){throw 'New sandbox skipped a queued update.'}
    if(Reserve-SandboxStart $second -Recheck){throw 'Claim and update waited on each other.'}
    $script:free=1
    if((Reserve-SandboxStart $second -Recheck) -cne 'physicalMemory'){throw 'Lost budget while update waited.'}
    $script:free=9999
    foreach($field in 'paused','handoffBlocked'){
        $peerQueue[$field]=$true
        if((Reserve-SandboxStart $second -Recheck) -cne 'peerBusy'){throw "Ignored $field during upgrade."}
        $peerQueue[$field]=$false
    }
    $peerQueue.count=2
    $peerQueue.items+=@{id='2'*32;mode='legacy';state='queued'}
    if((Reserve-SandboxStart $second -Recheck) -cne 'peerBusy'){throw 'Ignored a pending project.'}
    $peerQueue=$null
    Add-VerifiedReceipt $second
    # Reopen with a second client after the lab wrote its receipt.
    $store=[SandboxLab.LaneStore]::new($labBase,$identity.UserSid)
    Invoke-SandboxPump ($store.TryPump())
    if($store.Find($second.Id).State -cne 'completed' -or
        [IO.File]::ReadAllText("$labBase\$($second.Id)\handoff.done") -cne $second.Id){throw 'Missing archive acknowledgment.'}
    $third=New-Head 4 preparing
    Confirm-SandboxClaim $third
    Add-VerifiedReceipt $third
    Save-Head $third 'completed' '' $false
    Invoke-SandboxPump ($store.TryPump())
    if($store.Pending().Length -or $store.Find($third.Id).State -cne 'completed'){throw 'Interrupted archive not repaired.'}
    $last=New-Head 5 preparing
    Confirm-SandboxClaim $last
    Invoke-SandboxPump ($store.TryPump())
    if($store.Pending().Length -ne 1 -or $store.Find($last.Id).State -cne 'needsReview'){throw 'Unproven release advanced.'}
    Add-VerifiedReceipt $last
    Invoke-SandboxPump ($store.TryPump())
    if($store.Pending().Length -or $store.Find($last.Id).State -cne 'completed'){throw 'Verified release did not advance.'}
    'PASS sandbox budget, pre-claim interruption, final receipt, archive interruption, unresolved and verified release'
    # Keep the second ticket blocked until the failed head proves both
    # the release and which prefix ran. Neither condition grants a replay.
    $lost=New-Head 5 preparing 3
    Confirm-SandboxClaim $lost
    $tail=New-Head 6 queued
    $jobs=@(('1'*32),('2'*32),('3'*32))
    $root=[IO.Directory]::CreateDirectory("$labBase\$($lost.Id)").FullName
    $partial=@{schema=1;lab=$lost.Id;backend='sandbox';ownerSid=$identity.UserSid;console=$lost.Origin;logon=$lost.OriginLogon
        project=$lost.Project;suite=$lost.Suite;snapshot=$lost.Snapshot;queueMember=$true;jobs=$jobs;phase='finished'
        memoryMiB=2048;state='failed';reason='sandboxLost';stagedMs=4;epochMs=1;stopVerified=$true;inputRemoved=$true
        releaseEvidence='verifiedVacant';results=@(@{id=$jobs[0];guest=@{id=$jobs[0];exitCode=0;elapsedMs=1}})
        inFlight=@{id=$jobs[1];pid=99;started='original';firstReceiptMs=23}}
    foreach($bad in @(@{stopVerified=$false},@{releaseEvidence='missing'},@{stopIssued=$true},@{inFlight=$null},
            @{inFlight=@{id=$jobs[2];pid=99;started='changed';firstReceiptMs=23}})){
        $record=$partial.Clone()
        foreach($field in $bad.Keys){$record[$field]=$bad[$field]}
        [IO.File]::WriteAllText("$root\result.json",($record|ConvertTo-Json -Depth 6))
        Invoke-SandboxPump ($store.TryPump())
        if($store.Pending().Length -ne 2 -or $store.Find($lost.Id).State -cne 'needsReview' -or
           $store.Find($tail.Id).ClaimedAt){throw 'Unverified loss consumed a claim.'}
    }
    [IO.File]::WriteAllText("$root\result.json",($partial|ConvertTo-Json -Depth 6))
    $store.Cancel($tail)
    Invoke-SandboxPump ($store.TryPump())
    $receipt=Read-ChannelStatus $lost.Id
    if($receipt.interruptedItemId -cne $jobs[1] -or $receipt.notStarted -ne 1 -or $receipt.items.Count -ne 1 -or
       $store.Pending().Length -or $store.Find($tail.Id).State -ne 'cancelled'){throw 'Partial outcome or handoff mismatch.'}
    'PASS loss blocks unverified handoff and preserves the completed prefix, interrupted ID and unsent tail'
    $requests=@(6..8|ForEach-Object {New-Head $_ queued})
    $script:rpc=0
    $script:backoff=@()
    $order=[Collections.Generic.List[string]]::new()
    function Get-LabPackage {@{InstallLocation=$labBase}}
    function Invoke-Wsb($Tokens){
        if($Tokens[0] -cne 'list' -or ++$script:rpc -gt 8){throw 'Unexpected sandbox call.'}
        if($script:rpc -le 6){throw [OperationCanceledException]::new('Simulated server cancellation.')}
        @{WindowsSandboxEnvironments=@()}
    }
    function Wait-SandboxBackoff($Seconds){
        $script:backoff+=$Seconds
        $pending=$store.Pending()
        if($backoff.Count -gt 3 -or $pending.Length -ne 3 -or $pending[0].Reason -cne 'sandboxServiceUnavailable' -or
           @($pending|Where-Object {$_.ClaimedAt -or $_.CancelRequested -or $_.State -ne 'queued'}).Count){
            throw 'Service failure consumed the queue.'
        }
        if($backoff.Count -eq 3){$store.Cancel($requests[1])}
    }
    $sandboxDir=$labBase
    function Complete-FakeGuest {
        $order.Add($head.Id)
        Confirm-SandboxClaim $head
        Add-VerifiedReceipt $head
    }
    [IO.File]::WriteAllText("$sandboxDir\Invoke-SandboxLab.ps1",'Complete-FakeGuest')
    Invoke-SandboxPump ($store.TryPump())
    if($store.Pending().Length -or $backoff -join ',' -ne '2,4,8' -or $rpc -ne 8 -or
       $order -join ',' -ne ($requests[0].Id+','+$requests[2].Id) -or
       !$store.Find($requests[1].Id).CancelRequested -or $store.Find($requests[1].Id).State -ne 'cancelled' -or
       $store.Find($requests[0].Id).State -ne 'completed' -or $store.Find($requests[2].Id).State -ne 'completed'){
        $log=@($requests|ForEach-Object {$store.Find($_.Id).Reason})
        throw "Service retry, cancellation or order mismatch ($rpc, $backoff, $order, $log)."
    }
    'PASS repeated list cancellation preserves FIFO and honours only the explicit cancellation'
    # Leave the pump query healthy and cancel only the controller's reads.
    # Include the immediate list retry and two more failed inventory rounds.
    foreach($phase in 'preparing','running'){
        $requests=@(10..12|ForEach-Object {New-Head $_ queued})
        $claims=[Collections.Generic.List[string]]::new()
        $order.Clear()
        $fixture=@{faults=0;backoff=@()}

        function Invoke-Wsb($Tokens){
            if($Tokens[0] -cne 'list'){throw 'Unexpected mutation.'}
            if($head.State -ceq $phase -and $fixture.faults -lt 6){
                $fixture.faults++
                throw [OperationCanceledException]::new('Service interrupted.')
            }
            @{WindowsSandboxEnvironments=@()}
        }
        function Wait-SandboxBackoff($Seconds){Start-Sleep $Seconds}
        function Start-Sleep($Seconds){
            $fixture.backoff+=$Seconds
            $pending=$store.Pending()
            $waiting=if($phase -ceq 'preparing'){'queued'}else{'running'}
            if($fixture.backoff.Count -gt 14 -or $pending.Length -ne 3 -or $pending[0].Id -cne $requests[0].Id -or
               $pending[0].State -cne $waiting -or $pending[1].ClaimedAt -or $pending[2].ClaimedAt){
                throw "Inventory outage lost the original slot in $phase."
            }
            if($fixture.backoff.Count -eq 1){$store.Cancel($requests[1])}
        }
        function Complete-FakeGuest {
            $root=Join-Path $labBase $head.Id
            $state=@{epochMs=[Environment]::TickCount64}
            Confirm-LabStartSlot -BeforeClaim
            Confirm-SandboxClaim $head
            $claims.Add($head.Id)
            Confirm-LabStartSlot
            $order.Add($head.Id)
            Add-VerifiedReceipt $head
        }
        Invoke-SandboxPump ($store.TryPump())
        $expected=$requests[0].Id+','+$requests[2].Id
        if($store.Pending().Length -or $fixture.faults -ne 6 -or $claims -join ',' -cne $expected -or
           $order -join ',' -cne $expected -or ($fixture.backoff|Measure-Object -Sum).Sum -ne 14 -or
           $store.Find($requests[1].Id).State -cne 'cancelled'){throw "Controller retry failed in $phase."}
        "PASS $phase inventory failure preserves FIFO and one claim per admitted ticket"
    }
    # A package query can fail before the list RPC is reached. Neither
    # outage should debit the FIFO or hide a concurrent cancellation.
    $requests=@(20..22|ForEach-Object {New-Head $_ queued})
    $order.Clear()
    $outage=@{queries=0;delays=@()}
    . "$PSScriptRoot\..\..\..\src\sandbox\Sandbox.ps1"
    function Get-AppxPackage {
        $outage.queries++
        if($outage.queries -le 12){throw 'Package inventory offline.'}
        @{InstallLocation=$labBase;Version='0.8.114.0';Status='Ok';PublisherId='cw5n1h2txyewy'}
    }
    function Invoke-Wsb($Tokens){
        if($Tokens[0] -cne 'list'){throw 'Unexpected mutation.'}
        @{WindowsSandboxEnvironments=@()}
    }
    function Wait-SandboxBackoff($Seconds){
        $outage.delays+=$Seconds
        $waiting=$store.Pending()
        if($waiting.Length -ne 3 -or $waiting[0].Id -cne $requests[0].Id -or $waiting[0].ClaimedAt -or
           $waiting[0].Reason -cne 'sandboxServiceUnavailable' -or $outage.delays.Count -gt 12){
            throw 'Package outage consumed a ticket.'
        }
        if($outage.delays.Count -eq 6){$store.Cancel($requests[1])}
    }
    Invoke-SandboxPump ($store.TryPump())
    if($store.Pending().Length -or $outage.delays -join ',' -cne '2,4,8,16,20,20,20,20,20,20,20,20' -or
       $order -join ',' -cne ($requests[0].Id+','+$requests[2].Id) -or $store.Find($requests[1].Id).State -cne 'cancelled'){
        throw 'Persistent package outage drained the FIFO.'
    }
    'PASS long package outage retains all queued tickets, cancellation and FIFO under capped backoff'
    function Get-AppxPackage {
        if($scenario -eq 'missing'){return}
        @{InstallLocation=$labBase;Version='unsupported';Status='Ok';PublisherId='cw5n1h2txyewy'}
    }
    foreach($scenario in 'missing','unsupported'){
        $order.Clear()
        $batch=@(30..32|ForEach-Object {New-Head $_ queued})
        Invoke-SandboxPump ($store.TryPump())
        foreach($job in $batch){
            $view=Read-ChannelStatus $job.Id
            if($view.state -cne 'failed' -or !$view.beforeCreation -or $view.claimedAt -or $view.result -or
               $view.reason -ne "sandboxPackage$scenario" -or $order.Count){throw "Wrong package verdict: $scenario"}
        }
    }
    'PASS unavailable package classified without claims, creation or FIFO blockage'
}finally{
    if($sandbox.Parent.FullName -eq [IO.Path]::GetTempPath().TrimEnd('\') -and $sandbox.Name.StartsWith('sandbox-handoff-')){
        $sandbox.Delete($true)
    }
}
