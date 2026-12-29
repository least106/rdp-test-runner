#requires -Version 7.6
# Real queue, gates, receipts and status queries. Synthetic peers and capacity.
param([ValidateRange(0,3600)][int]$Seconds=0)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\..\..\src\queue\SandboxPump.ps1"
$scratch=[IO.Directory]::CreateTempSubdirectory('sandbox-stability-')
$labBase=$sandboxDir=$scratch.FullName
$store=[SandboxLab.LaneStore]::new($labBase,$identity.UserSid)
$ledger="$labBase\queue\$($identity.UserSid)"
function Get-RdpLogonTime {$fixture.logon}
function Invoke-RdpLaneCli {throw 'Unexpected native command.'}
function Get-LabPackage {if(!$fixture.missing){@{InstallLocation=$labBase}}}
function Invoke-Wsb($Tokens){
    if($Tokens[0] -cne 'list'){throw 'Unexpected sandbox command.'}
    @{WindowsSandboxEnvironments=@()}
}
function Get-RdpLaneQueue {$fixture.peer}
function Get-HostSample {
    @{FreeMiB=$fixture.free;CommitFreeMiB=$fixture.commit;CpuPercent=$fixture.cpu}
}
function New-Ticket($Channel,$Sequence){
    $ticket=[SandboxLab.Ticket]@{Id=[guid]::NewGuid().ToString('N');Channel=$Channel;Project='fixture';Suite='test'
        Origin=$identity.Session;OriginLogon=123;Repeat=1;Snapshot='b'*64;Sequence=$Sequence;QueuedAt=[datetimeoffset]::UtcNow
        State=if($Channel -eq 'rdp'){'reserved'}else{'queued'};EffectiveLoad='light';Requested=$Channel;Load='light'}
    $ticket.Intent=Get-TicketIntent $ticket
    $store.Admit($ticket)
    $ticket
}
function Start-Sleep($Seconds){
    # Model elapsed time only in the claimed controller. No queue or
    # native gate may be held while a blocked controller waits.
    if(!$state -or $Seconds -ne 1 -or ++$fixture.wait -gt 40){throw 'Unexpected wait.'}
    $state.epochMs-=1000
    $turn=$store.TryStart()
    if(!$turn){throw 'Start gate retained during backoff.'}
    $turn.Dispose()
    $gate=$store.Admission(100)
    try{
        if($fixture.wait -eq 1){$store.Cancel($batch[1])}
        if($store.Pending()[0].ClaimedAt -ne $head.ClaimedAt){throw 'Changed claim.'}
    }finally{$gate.Dispose()}
}
function Complete-Guest($Claim,$Check){
    $root=[IO.Directory]::CreateDirectory("$labBase\$($head.Id)").FullName
    [IO.File]::WriteAllText("$root\watch.ready",'fixture')
    $state=@{epochMs=[Environment]::TickCount64}
    & $Claim
    if(!$seen.Add($head.Id)){throw 'Replayed a claim.'}
    if($head.Id -ceq $batch[0].Id){
        $fixture.missing=$true
        if((Get-SandboxPeer $head) -cne 'unknown'){throw 'Claim lost when package disappeared.'}
        $fixture.missing=$false
        $native=[IO.File]::Open("$ledger\native.lock",'Open','ReadWrite','None')
        try{if((& $Check) -cne 'startBusy'){throw 'Pending RDP submission ignored.'}}finally{$native.Dispose()}
        $fixture.blocks.Clear()
        Confirm-LabStartSlot -CheckBudget {
            $fixture.peer=$running
            $fixture.cpu=if($fixture.wait -ge 2){5}else{90}
            $fixture.free=if($fixture.wait -ge 6){9000}else{6000}
            $fixture.commit=if($fixture.wait -ge 14){9000}else{4000}
            if($fixture.wait -lt 2){$fixture.peer=$paused}
            if($fixture.wait -eq 14){$fixture.cpu=88}
            $reason=& $Check
            if($reason){$fixture.blocks.Add($reason)}
            $reason
        }
        if($fixture.blocks -join ',' -cne 'peerBusy,physicalMemory,commitMemory,cpuBusy' -or $fixture.wait -ne 30){
            throw "Unexpected rechecks $($fixture.blocks) at $($fixture.wait)."
        }
    }else{Confirm-LabStartSlot -CheckBudget $Check}
    $order.Add($head.Id)
    $id=[guid]::NewGuid().ToString('N')
    $guest=@{id=$id;active=$true;offline=$true;exitCode=0;timedOut=$false}
    Write-RdpJson "$root\result.json" @{schema=1;lab=$head.Id;backend='sandbox';ownerSid=$identity.UserSid;queueMember=$true
        console=$head.Origin;logon=$head.OriginLogon;project=$head.Project;suite=$head.Suite;snapshot=$head.Snapshot
        jobs=@($id);phase='finished';memoryMiB=2048;state='completed';stagedMs=5;stopVerified=$true;inputRemoved=$true
        results=@(@{id=$id;guest=$guest})}
}
function Measure-Client {
    $self=[Diagnostics.Process]::GetCurrentProcess()
    try{[pscustomobject]@{cycle=$cycle;handles=$self.HandleCount;privateMiB=[math]::Round($self.PrivateMemorySize64/1MB,1)}}
    finally{$self.Dispose()}
}
try{
    [IO.File]::WriteAllText("$sandboxDir\Invoke-SandboxLab.ps1",
        'param([scriptblock]$OnPrepared,[scriptblock]$BeforeCreate) Complete-Guest $OnPrepared $BeforeCreate')
    $idle=@{count=0;items=@()}
    $paused=@{count=1;paused=$true}
    $fixture=@{peer=$idle;logon=123;free=9000;commit=9000;cpu=1;blocks=[Collections.Generic.List[string]]::new()}
    $peerTicket=New-Ticket rdp 1
    $running=@{count=1;items=@(@{id=$peerTicket.Id;project='fixture';suite='test';state='running'})}
    if((Get-RdpPeer $running) -ne 'unknown'){throw 'Unclaimed peer accepted.'}
    $store.MarkRdpDispatch($peerTicket,7000)
    $fixture.logon=124
    if((Get-RdpPeer $running) -ne 'unknown'){throw 'Recycled logon accepted.'}
    $fixture.logon=123
    if((Get-RdpPeer $running) -ne 'light'){throw 'Confirmed light peer rejected.'}
    $order=[Collections.Generic.List[string]]::new()
    $seen=[Collections.Generic.HashSet[string]]::new()
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $cycle=0
    do{
        $cycle++
        $fixture.wait=0
        $fixture.peer=$idle
        $order.Clear()
        $batch=@(1..3|ForEach-Object {New-Ticket sandbox (3*$cycle+$_)})
        Invoke-SandboxPump ($store.TryPump())
        if($store.Pending().Length -or $order -join ',' -cne ($batch[0].Id+','+$batch[2].Id) -or
           (Read-ChannelStatus $batch[1].Id).state -ne 'cancelled'){throw "Invalid handoff on cycle $cycle."}
        foreach($id in $order){
            $view=Read-ChannelStatus $id
            if($view.state -cne 'completed' -or $view.items.Count -ne 1 -or
               [IO.File]::ReadAllText("$labBase\$id\handoff.done") -cne $id){throw 'Missing receipt or wake-up.'}
        }
        foreach($name in 'native','pump','start','admit'){
            [IO.File]::Open("$ledger\$name.lock",'Open','ReadWrite','None').Dispose()
        }
        if($cycle -eq 5 -or $cycle%100 -eq 0){Measure-Client}
        if($Seconds){Microsoft.PowerShell.Utility\Start-Sleep -Milliseconds 250}
    }while($clock.Elapsed.TotalSeconds -lt $Seconds)
    Measure-Client
    "PASS $cycle FIFO batches, $($seen.Count) distinct claims, $cycle cancellations, $($clock.ElapsedMilliseconds) ms"
}finally{
    if($scratch.Parent.FullName -eq [IO.Path]::GetTempPath().TrimEnd('\') -and $scratch.Name.StartsWith('sandbox-stability-')){
        $scratch.Delete($true)
    }
}
