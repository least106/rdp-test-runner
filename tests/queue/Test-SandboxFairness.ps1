#requires -Version 7.6
# Run both real FIFO implementations over a private inbox. No scheduled task,
# WTS query, user queue, application or Windows Sandbox is involved.
$ErrorActionPreference='Stop'
$src=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$src\Common.ps1"
. "$src\Session.ps1"
. "$src\Queue.ps1"
. "$src\RdpLane.ps1"
. "$src\Routing.ps1"
. "$src\Admission.ps1"
Add-Type -Path "$src\LaneStore.cs"
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf='rdp-fair-'+[guid]::NewGuid().ToString('N')
$root=Join-Path $parent $leaf
$identity=[pscustomobject]@{UserSid='S-1-5-21-19';Session=1;Elevated=$false}
$InstallRoot=$root
$config=@{stateRoot="$root\state";submitterSids=@($identity.UserSid)}
$inbox="$root\state\inbox\$($identity.UserSid)"
$labBase="$root\state\background"
$sandboxDir=$root
$retired=[Collections.Generic.List[string]]::new()
$sim=@{cpu=10;free=9000;commit=9000;gates=0;logon=123}
function Expect($Test,[string]$Message) {
    if(!$Test){throw $Message}
    "PASS $Message"
}
function Get-RdpTask { 'fake' }
function Assert-SandboxLogin($Ticket) { if($Ticket.OriginLogon -ne $sim.logon){throw 'Session changed'} }
function Test-RdpTaskBusy { $false }
function Get-HostSample([switch]$Begin,$Window) {
    if($Begin){$sim.sampling=$true;return 'first counter'}
    if($Window){$sim.finished=($sim.listed -and $Window -ceq 'first counter')}
    @{FreeMiB=$sim.free;CommitFreeMiB=$sim.commit;CpuPercent=$sim.cpu}
}
function Get-LabPackage { @{InstallLocation=$root} }
function Get-LabInstances([scriptblock]$CanRetry) {
    $sim.listed=$sim.sampling
    # Capacity can disappear during the inventory RPC.
    $sim.free=4351
}
function Get-RdpConfiguration {
    if($sim.changedConfig){return $sim.changedConfig}
    $config
}
function Invoke-RdpLaneCli($Tokens) {
    if($Tokens[0] -ne 'queue'){throw 'Unexpected native command'}
    $sim.cliReads++
    Get-RdpQueueControl $inbox @(Get-RdpTurns $config $identity $inbox)
}
function Enter-RdpLifecycle {
    param([switch]$QueueOnly,[int]$Milliseconds)
    if($sim.gates){throw 'Nested lifecycle lock'}
    if($QueueOnly){$sim.budgetReads++}
    $sim.enters++
    $sim.gates++
}
function Exit-RdpLifecycle { $sim.gates-- }
function New-LegacyTurn([string]$Name) {
    $r=New-RdpTurn $identity ([guid]::NewGuid().ToString('N')) legacy arbitrary $Name @(Get-RdpTurns $config $identity $inbox)
    Write-RdpJson "$inbox\$($r.id).turn.json" $r
    $r.id
}
function New-Head {
    $t=[SandboxLab.Ticket]@{Id=[guid]::NewGuid().ToString('N');Channel='sandbox';State='queued';Project='test'
        Suite='sample';Origin=1;OriginLogon=123;Repeat=1;QueuedAt=[datetimeoffset]::UtcNow;Sequence=1
        Intent='c'*64;Snapshot='b'*64;EffectiveLoad='light';Requested='sandbox';Network='offline'}
    $store.Admit($t)
    $t
}
try{
    [void][IO.Directory]::CreateDirectory($inbox)
    $store=[SandboxLab.LaneStore]::new($labBase,$identity.UserSid)
    Copy-Item -LiteralPath "$src\SandboxPump.ps1" -Destination $root
    [IO.File]::WriteAllText("$root\Channels.ps1",'# Use the private state and test doubles above.')
    . "$root\SandboxPump.ps1"
    $sim.cliReads=$sim.budgetReads=0
    # The fast wait is a veto only. A published worker result is outside
    # the inbox and must invalidate it even without a directory notification.
    $hintDir=[IO.Directory]::CreateDirectory("$root\hint").FullName
    $start=[datetimeoffset]::UtcNow
    $worker=[RdpTest.Ticket]::new(('a'*32),'run',1,$start)
    $worker.Published=$true
    $worker.WorkerState='running'
    $local=[RdpTest.Ticket]::new(('b'*32),'refresh',2,$start)
    $prefix="$hintDir\$($worker.Id)"
    foreach($path in "$prefix.turn.json","$prefix.json","$hintDir\$($local.Id).turn.json"){
        [IO.File]::WriteAllText($path,'{}')
    }
    $hint=@{id=$local.Id;inbox=$hintDir;busy=@{tickets=@($worker,$local);prefix=$prefix;result="$root\result.json"
        until=[Environment]::TickCount64+5000;stamp=[IO.Directory]::GetLastWriteTimeUtc($hintDir)}}
    Expect (Test-SandboxTurnBusy $hint) 'published running peer vetoes launch while unchanged'
    $hint.busy.tickets=@($local,$worker)
    Expect (!(Test-SandboxTurnBusy $hint)) 'our own head is never a busy hint'
    $hint.busy.tickets=@($worker,$local)
    $hint.busy.stamp=$hint.busy.stamp.AddSeconds(-1)
    Expect (!(Test-SandboxTurnBusy $hint)) 'inbox change requires a fresh reconciliation'
    $hint.busy.stamp=[IO.Directory]::GetLastWriteTimeUtc($hintDir)
    [IO.File]::WriteAllText($hint.busy.result,'{}')
    Expect (!(Test-SandboxTurnBusy $hint)) 'a published result immediately invalidates the busy hint'
    $idle=@{live=0L}
    Update-SandboxWaitMemory $idle
    Expect ($idle.checkAt -gt [Environment]::TickCount64 -and !$idle.live) 'no collection for a short queue wait'
    $idle.live=1GB
    $idle.checkAt=[Environment]::TickCount64-1
    Update-SandboxWaitMemory $idle
    Expect ($idle.checkAt -gt [Environment]::TickCount64+50000 -and $idle.live -eq 1GB) 'stable heap skips compaction and throttles subsequent checks'
    # Simulate a committed heap at least 16 MiB above its last compacted size
    # without making fixture results depend on the machine's current heap.
    $idle.committed=[GC]::GetGCMemoryInfo().TotalCommittedBytes-17MB
    if(!$idle.committed){$idle.committed=-1L}
    $idle.checkAt=[Environment]::TickCount64-1
    Update-SandboxWaitMemory $idle
    Expect ($idle.live -lt 1GB -and $idle.committed -gt 0) 'unused committed space is included after a young collection'
    Expect ((Get-RdpLaneQueue -ForBudget).count -eq 0 -and !$sim.gates) 'empty admission reads the native queue under a short gate'
    [IO.File]::WriteAllText("$inbox\queue.pause.json",'{}')
    Expect ((Get-RdpLaneQueue -ForBudget).paused -and !$sim.gates) 'new pause is visible without an estimate query'
    [IO.File]::Delete("$inbox\queue.pause.json")
    $head=New-Head
    Expect ((Request-SandboxStart $head @{} {$true}) -ceq 'physicalMemory' -and
            $sim.finished -and !$head.ClaimedAt) 'inventory overlaps CPU measurement and admission still observes new memory pressure'
    $sim.free=9000
    $first=New-LegacyTurn first
    [IO.File]::WriteAllText("$inbox\$first.local",'')
    $fair=@{}
    Expect ((Reserve-SandboxStart $head -Turn $fair) -ceq 'peerBusy' -and $fair.wait) 'a busy legacy turn requests a FIFO position'
    Expect ($sim.cliReads -eq 0 -and $sim.budgetReads -eq 4 -and !$sim.gates) 'budget checks do not launch the CLI'
    foreach($changed in @(@{stateRoot="$root\other";submitterSids=$config.submitterSids},
                         @{stateRoot=$config.stateRoot;submitterSids=@()})){
        $sim.changedConfig=$changed
        Expect ((Reserve-SandboxStart $head -Turn @{}) -ceq 'sampleUnavailable' -and !$sim.gates) 'admission refuses an inbox change or a revoked submitter'
    }
    $sim.changedConfig=$null
    $brief=Get-RdpLaneQueue -ForBudget
    $full=Get-RdpLaneQueue
    Expect ($sim.cliReads -eq 1 -and $brief.items[0].id -ceq $full.items[0].id -and
        $brief.items[0].state -ceq $full.items[0].state) 'user queries keep the full queue entry point'
    foreach($field in 'paused','handoffBlocked'){
        $view=Get-RdpLaneQueue
        $view.$field=$true
        Expect (!(Test-SandboxTurnCandidate $view)) "$field prevents a new reservation"
    }
    $view=Get-RdpLaneQueue
    $view.items[0].mode='update'
    Expect (!(Test-SandboxTurnCandidate $view)) 'updates alone do not trigger a sandbox turn'
    $view.items[0].mode='run'
    $view.items[0].state='awaitingExitChoice'
    Expect (!(Test-SandboxTurnCandidate $view)) 'pending user choices keep their original window'
    $sim.cpu=85
    $blocked=@{}
    Expect ((Reserve-SandboxStart $head -Turn $blocked) -ceq 'peerBusy' -and !$blocked.wait) 'host pressure cannot reserve the other channel'
    $sim.cpu=10
    $sim.timer=[Diagnostics.Stopwatch]::StartNew()
    Enter-SandboxTurn $head $fair {
        if($sim.gates -or $sim.timer.Elapsed.TotalSeconds -gt 6){throw 'Deadlock or duplicate wait'}
        if($fair.joined -and !$sim.next){
            if(!$sim.initialGates){
                $sim.initialGates=$sim.enters
                return $true
            }
            if(!$fair.skip -or $sim.enters -ne $sim.initialGates -or $fair.busy.tickets.Count -ne 2){
                throw 'Unchanged local owner triggered another lifecycle gate or complete scan'
            }
            $sim.negative=$true
            $old=$fair.busy.until
            $fair.busy.until=[Environment]::TickCount64
            if(Test-SandboxTurnBusy $fair){throw 'Stale wait hint'}
            $fair.busy.until=$old
            $owner=$fair.busy.tickets[0]
            $owner.Started++
            if(Test-SandboxTurnBusy $fair){throw 'Dead or reused owner'}
            $owner.Started--
            $start=$store.TryStart()
            if(!$start){throw 'Held the launch lock while waiting'}
            $start.Dispose()
            $sim.next=New-LegacyTurn next
            $view=Get-RdpLaneQueue
            if(($view.items.id -join ',') -cne "$first,$($fair.id),$($sim.next)" -or $view.items[0].state -ne 'running'){
                throw 'Reordered running or queued jobs'
            }
            # A later, explicitly prioritized group can move ahead of waiting
            # jobs. Neither the active legacy task nor a claimed slot moves.
            $urgent=New-LegacyTurn group
            $path="$inbox\$urgent.turn.json"
            $group=Read-RdpJson $path
            $tickets=@(Get-RdpTurns $config $identity $inbox).queueTicket
            $group.priorityOrder=[RdpTest.QueueStore]::PriorityFor($tickets,1,$urgent,$true)
            Write-RdpJson $path $group -Replace
            $view=Get-RdpLaneQueue
            if(($view.items.id -join ',') -cne "$first,$urgent,$($fair.id),$($sim.next)"){
                throw 'Did not respect explicit priority'
            }
            $sim.priority=$true
            [RdpTest.QueueStore]::Retire($inbox,$urgent,$true)
            [RdpTest.QueueStore]::Retire($inbox,$first,$true)
        }
        $true
    }
    $native=Get-RdpLaneQueue
    Expect ($sim.negative -and !$fair.skip -and !$fair.busy) 'unchanged waits skip the gate but never grant a slot from a cached view'
    Expect $sim.priority 'explicit priority moves only waiting turns'
    Expect ($fair.active -and $native.items[0].id -ceq $fair.id -and $native.items[1].id -ceq $sim.next) 'one turn between continuous legacy submissions'
    Expect (!(Test-Path "$inbox\$($fair.id).json") -and !$sim.gates) 'a slot dispatches no RDP worker and holds no lifecycle lock'
    $copy=$fair.Clone()
    $copy.sequence++
    Expect (!(Test-SandboxTurnActive $native $head $copy)) 'wrong sequence is never a permit'
    $native.items[1].state='running'
    Expect (!(Test-SandboxTurnActive $native $head $fair)) 'another running owner is not ignored'
    $native=Get-RdpLaneQueue
    $native.paused=$true
    Expect (!(Test-SandboxTurnActive $native $head $fair)) 'a pause during the wait blocks admission'
    $native.paused=$false
    $native.count++
    Expect (!(Test-SandboxTurnActive $native $head $fair)) 'a partial view cannot prove exclusive ownership'
    $sim.free=4351
    Expect ((Reserve-SandboxStart $head -Turn $fair) -ceq 'physicalMemory' -and !$head.ClaimedAt) 'post-wait physical memory check'
    $sim.free=9000
    Expect (!(Reserve-SandboxStart $head -Turn $fair) -and $head.State -ceq 'preparing') 'verified turn admits only the original sandbox'
    $head.ClaimedAt=[datetimeoffset]::UtcNow
    Save-Head $head running '' $false
    $sim.commit=4351
    Expect ((Reserve-SandboxStart $head -Turn $fair -Recheck) -ceq 'commitMemory') 'final create checks commit headroom'
    $sim.commit=9000
    $sim.cpu=85
    Expect ((Reserve-SandboxStart $head -Turn $fair -Recheck) -ceq 'cpuBusy') 'final create checks CPU'
    $sim.cpu=10
    Expect (!(Reserve-SandboxStart $head -Turn $fair -Recheck)) 'the same claim can proceed once pressure clears'
    Exit-SandboxTurn $copy
    Expect (Test-Path "$inbox\$($fair.id).local") 'unrelated cleanup cannot retire a reservation'
    Exit-SandboxTurn $fair
    Exit-SandboxTurn $fair
    $view=Get-RdpLaneQueue
    Expect ($view.count -eq 1 -and $view.items[0].id -ceq $sim.next -and !(Test-Path "$inbox\$($fair.id).local")) 'handoff returns the original next turn'
    Save-Head $head failed 'synthetic' $true
    $head=New-Head
    $fair=@{}
    $caught=$false
    $sim.timer.Restart()
    [IO.File]::WriteAllText("$inbox\$($sim.next).local",'')
    try{
        Enter-SandboxTurn $head $fair {
            if($sim.timer.Elapsed.TotalSeconds -gt 6){throw 'Missing fast wait'}
            if($fair.skip){$store.Cancel($head)}
            if($fair.joined -and !$fair.busy){throw 'No active blocker'}
            !$store.IsCancellationRequested($head.Id)
        }
    }catch{$caught=$_.Exception.GetBaseException() -is [OperationCanceledException]}
    finally{Exit-SandboxTurn $fair}
    Expect ($caught -and (Get-RdpLaneQueue).count -eq 1 -and !$store.Find($head.Id).ClaimedAt) 'a cancelled wait releases its turn without a sandbox claim'
    [IO.File]::Delete("$inbox\$($sim.next).local")
    Save-Head $head cancelled 'cancelledByCaller' $true
    $head=New-Head
    $fair=@{}
    $lost=$false
    [IO.File]::WriteAllText("$inbox\queue.pause.json",'{}')
    $sim.timer.Restart()
    try{
        Enter-SandboxTurn $head $fair {
            if($sim.timer.Elapsed.TotalSeconds -gt 6){throw 'Missing pause recheck'}
            if($fair.joined -and $fair.memory.checkAt){
                if($fair.skip -or $fair.busy -or $sim.gates){throw 'Reused an unclaimed turn'}
                $sim.logon++
            }
            $true
        }
    }catch{$lost=$_.Exception.GetBaseException().Message -match 'Session changed'}
    finally{
        Exit-SandboxTurn $fair
        [IO.File]::Delete("$inbox\queue.pause.json")
    }
    Expect ($lost -and (Get-RdpLaneQueue).count -eq 1 -and !$sim.gates) 'changing logon releases the turn without using a replacement desktop'
    $dead=New-RdpTurn $identity ([guid]::NewGuid().ToString('N')) refresh rdp-test-runner sandbox @(Get-RdpTurns $config $identity $inbox)
    $dead.owner.start++
    Write-RdpJson "$inbox\$($dead.id).turn.json" $dead
    [IO.File]::WriteAllText("$inbox\$($dead.id).local",'')
    Expect ((Get-RdpLaneQueue).count -eq 1 -and !(Test-Path "$inbox\$($dead.id).local")) 'PID reuse retires a dead reservation without dispatch'
}finally{
    if((Test-Path -LiteralPath $root) -and (Resolve-Path -LiteralPath $root).Path -ceq (Join-Path $parent $leaf) -and
        $leaf -cmatch '^rdp-fair-[a-f0-9]{32}$' -and !((Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint)){
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
