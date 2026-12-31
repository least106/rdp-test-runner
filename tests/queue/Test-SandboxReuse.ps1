#requires -Version 7.6
# Real FIFO, controller handoff and receipts in a disposable installation.
# The guest, OS inventory and login are local fixtures. No desktop is opened.
$ErrorActionPreference='Stop'
$source=& "$PSScriptRoot\..\Get-TestRunner.ps1"
$fixture=[IO.Directory]::CreateTempSubdirectory('reuse-fifo-')
$lab=$fixture.FullName
$sid='S-1-5-21-19'
function Check($ok,$text){if(!$ok){throw $text};"PASS $text"}
function New-Key {[guid]::NewGuid().ToString('N')}
function Add-Request([string]$Group,[switch]$Last,[int]$Life=7200){
    $sim.sequence++
    $row=[SandboxLab.Ticket]@{Id=New-Key;Project='sample';Suite='first';Snapshot='b'*64;Channel='sandbox'
        Requested='sandbox';Load='light';EffectiveLoad='light';Network='offline';Origin=1;OriginLogon=123;Repeat=1
        Sequence=$sim.sequence;State='queued';QueuedAt=[datetimeoffset]::UtcNow.AddSeconds($Life-7200)
        ReuseGroup=$Group;EndReuse=$Last.IsPresent}
    $row.Intent=Get-TicketIntent $row
    $store.Admit($row)
    $row
}
function Start-Leader($Row){
    Save-Head $Row 'preparing' '' $false
    Confirm-SandboxClaim $Row
    $null=Initialize-LabRoot $base $Row.Id
    $script:root=Join-Path $base $Row.Id
    $script:outputRoot=[IO.Directory]::CreateDirectory("$root\exchange").FullName
    $script:state=[ordered]@{schema=1;lab=$Row.Id;backend='sandbox';state='completed';project='sample';suite='first'
        console=1;logon=123;ownerSid=$sid;memoryMiB=2048;stopVerified=$false;inputRemoved=$false;phase='active'
        guest=@{boot=New-Key};stamp='good';runtime=@{};jobs=@(New-Key);results=@();epochMs=[Environment]::TickCount64
        queueMember=$true;snapshot=$Row.Snapshot
        reuse=@{registration='reg';group=$Row.ReuseGroup;members=@();slots=@((New-Key),(New-Key))}}
    $state.results=@(@{id=$state.jobs[0];guest=@{id=$state.jobs[0];active=$true;offline=$true;timedOut=$false;exitCode=0}})
}
function Finish-Leader($Row){
    $state.phase='finished'
    $state.finished=[datetime]::UtcNow.ToString('o')
    $state.stopVerified=$true
    $state.inputRemoved=$true
    $state.stagedMs=1
    Write-LabRecord result $state
    if(!(Confirm-Final $Row)){throw 'Release not accepted.'}
}
try{
    foreach($file in Get-ChildItem -LiteralPath $source -File){
        [IO.File]::Copy($file.FullName,"$lab\$($file.Name)")
    }
    $null=[IO.Directory]::CreateDirectory("$lab\state\inbox\$sid")
    @{version=1;submitterSids=@($sid);stateRoot="$lab\state"}|ConvertTo-Json|Set-Content "$lab\runner.json"
    [IO.File]::AppendAllText("$lab\Session.ps1",[Environment]::NewLine+@'
function Get-RdpExecutionIdentity {@{UserSid='S-1-5-21-19';Session=1;Elevated=$false}}
function Get-IsolatedConsoleSessionId {1}
function Get-RdpLogonTime {123}
'@)
    . "$lab\SandboxPump.ps1"
    . "$lab\SandboxReuse.ps1"
    $sim=@{sequence=0;dispatch=0;memory=20000;stamp='good';clock=0;paused=$false}
    $base=$labBase
    $bound=@{TimeoutSeconds=180}
    $retired=[Collections.Generic.List[string]]::new()
    $display=[pscustomobject]@{}
    $display|Add-Member ScriptMethod Visible {return $true}
    function Invoke-Wsb {throw 'Unexpected sandbox RPC.'}
    function Invoke-RdpLaneCli {throw 'Unexpected native dispatch.'}
    function Get-LabMs {$sim.clock}
    function Get-HostSample {@{FreeMiB=$sim.memory;CommitFreeMiB=12000;CpuPercent=20}}
    function Get-RdpLaneQueue {@{count=0;items=@();paused=$sim.paused;handoffBlocked=$false}}
    function Get-NativeQueuePreview {Get-RdpLaneQueue}
    function Resolve-RdpSuite {@{Snapshot='b'*64;RegistrationId='reg'}}
    function Assert-LabSuite {}
    function Get-LabInputStamp {$sim.stamp}
    function Confirm-LabOwner {}
    function Confirm-LabProof {if($sim.proofFailure){throw 'Proof failed.'}}
    function Invoke-LabJobs($Work,$WorkRoot){
        $sim.dispatch++
        if(!$store.Find($Work.id).ClaimedAt){throw 'Missing durable member claim.'}
        if($sim.fail){throw 'Guest test failed.'}
        $Work.state='completed'
        $Work.results=@(@{id=$Work.jobs[0];guest=@{id=$Work.jobs[0];active=$true;offline=$true;timedOut=$false;exitCode=0}})
        $sim.clock+=300
    }
    function Start-Sleep([int]$Seconds,[int]$Milliseconds){
        $sim.clock+=1000*$Seconds+$Milliseconds
        if($sim.cancel){$store.Cancel($sim.cancel);$sim.cancel=$null}
    }

    $group=New-Key
    $one=Add-Request $group
    $two=Add-Request $group
    foreach($change in @(@{Snapshot='a'*64},@{Project='other'},@{Suite='other'},@{ReuseGroup=New-Key},
        @{OriginLogon=321},@{Origin=2},@{SandboxApproval=New-Key},@{VcRuntime='other'},@{Network='any'},
        @{EffectiveLoad='heavy'},@{TraceQtShortcuts=$true},@{Repeat=2},@{RequiresHost=$true},@{Channel='rdp'})){
        $copy=$store.Find($two.Id)
        foreach($k in $change.Keys){$copy.$k=$change[$k]}
        if($one.CompatibleWith($copy)){throw "Accepted a changed $($change.Keys)"}
    }
    Check ($one.CompatibleWith($two)) 'exact reuse identity and 14 isolation boundaries'
    Start-Leader $one
    $three=Add-Request $group
    $four=Add-Request $group
    Check (!$store.ClaimMember($one,$three,@(),(New-Key),[timespan]::FromHours(2))) 'cannot skip the adjacent request'
    Invoke-SandboxReuse $one @{}
    Check ($state.reuse.end -ceq 'capacity' -and $sim.dispatch -eq 2 -and !$store.Find($four.Id).ClaimedAt) 'three-request bound includes owner'
    $refused=$false
    try{Complete-SandboxMember ($store.Find($two.Id))}catch{$refused=$true}
    Check ($refused -and !(Test-Path "$base\$($two.Id)\result.json")) 'no member completion before verified release'
    Finish-Leader $one
    foreach($next in $two,$three){
        Complete-SandboxMember ($store.Find($next.Id))
        $answer=Read-ChannelStatus $next.Id
        Check ($answer.state -ceq 'completed' -and $answer.stopVerified -and $answer.reused -and
            $answer.items.Count -eq 1 -and $answer.instanceRequestId -ceq $one.Id) 'independent receipt preserves original ID and instance identity'
    }
    Start-Leader $four
    $sim.clock=0
    Invoke-SandboxReuse $four @{}
    Check ($sim.clock -eq 15000 -and $state.reuse.end -eq 'idleTimeout') 'idle deadline closes without a fourth dispatch'
    Finish-Leader $four
    foreach($cause in 'different','cancel','memory','proof','stamp','pause','expired','native'){
        $a=Add-Request $group
        $b=if($cause -eq 'different'){Add-Request (New-Key)}elseif($cause -eq 'expired'){Add-Request $group -Life -1}else{Add-Request $group}
        $sim.memory=if($cause -eq 'memory'){100}else{20000}
        $sim.stamp=if($cause -eq 'stamp'){'changed'}else{'good'}
        $sim.proofFailure=$cause -eq 'proof'
        $sim.paused=$cause -eq 'pause'
        if($cause -eq 'cancel'){$store.Cancel($b)}
        Start-Leader $a
        Invoke-SandboxReuse $a @{joined=$cause -eq 'native'}
        Check (!$store.Find($b.Id).ClaimedAt -and $sim.dispatch -eq 2 -and $state.reuse.end) "release without consuming next request on $cause"
        Finish-Leader $a
        Save-Head $b 'cancelled' 'fixture' $true
    }
    $a=Add-Request $group
    $b=Add-Request $group
    Start-Leader $a
    $sim.fail=$true
    Invoke-SandboxReuse $a @{}
    Finish-Leader $a
    Invoke-SandboxPump ($store.TryPump())
    Check ($store.Find($a.Id).State -eq 'completed' -and $store.Find($b.Id).State -eq 'failed' -and
        $sim.dispatch -eq 3) 'failed member does not overwrite its owner result'
    $a=Add-Request $group
    $b=Add-Request $group
    Start-Leader $a
    $null=Initialize-LabRoot $base $b.Id
    if(!$store.ClaimMember($a,$b,@(),$state.reuse.slots[0],[timespan]::FromHours(2))){throw 'Simulated claim failed.'}
    # Crash after the durable claim, before a slot checkpoint or signal.
    Finish-Leader $a
    Invoke-SandboxPump ($store.TryPump())
    Check ($store.Find($b.Id).Reason -ceq 'reuseInterrupted' -and !$store.Pending().Length -and
        $sim.dispatch -eq 3 -and !(Read-ChannelStatus $b.Id).beforeCreation) 'no replay when the pump restarts between claim and gate'
    $a=Add-Request $group
    $b=Add-Request $group -Last
    Start-Leader $a
    $sim.clock=215001
    Invoke-SandboxReuse $a @{}
    Check (!$store.Find($b.Id).ClaimedAt -and $state.reuse.end -eq 'idleTimeout') 'reserve a full test timeout at the physical lifetime limit'
    Finish-Leader $a
    Start-Leader $b
    $sim.clock=0
    Invoke-SandboxReuse $b @{}
    Check ($state.reuse.end -eq 'explicitEnd' -and !$sim.clock) 'cold last request closes without idle wait'
    Finish-Leader $b
    $a=Add-Request $group
    $b=Add-Request $group -Last
    Start-Leader $a
    $sim.fail=$false
    Invoke-SandboxReuse $a @{}
    Finish-Leader $a
    $evidence="$root\result.json"
    [IO.File]::Move($evidence,"$evidence.held")
    Invoke-SandboxPump ($store.TryPump())
    Check ($store.Find($b.Id).State -eq 'needsReview' -and $sim.dispatch -eq 4) 'missing release evidence blocks independent dispatch'
    [IO.File]::Move("$evidence.held",$evidence)
    Invoke-SandboxPump ($store.TryPump())
    Check ($store.Find($b.Id).State -eq 'completed' -and $sim.dispatch -eq 4) 'reconcile the original member without replay'
    $a=Add-Request $group
    $sim.cancel=$a
    $sim.clock=0
    $delay=20
    Wait-SandboxInventory $a 'sandboxServiceUnavailable' ([ref]$delay)
    Check ($sim.clock -eq 1000) 'cancellation interrupts a 20 second inventory backoff'
    Wait-SandboxInventory $a 'sandboxServiceUnavailable' ([ref]$delay)
    Check ($sim.clock -eq 1000 -and $store.Find($a.Id).State -eq 'cancelled') 'no further sleep after final cancellation'
    $a=Add-Request $group -Life -1
    Save-Head $a 'preparing' '' $false
    $refused=$false
    try{Confirm-SandboxClaim $a}catch{$refused=$_.Exception.GetBaseException().Message -eq 'queueTimeout'}
    Check ($refused -and !$store.Find($a.Id).ClaimedAt) 'late preflight cannot claim after queue timeout'
    Save-Head $a 'failed' 'queueTimeout' $true
    $a=Add-Request $group
    $store.Cancel($a)
    $b=Add-Request $group
    $store.Cancel($b)
    $lock=[IO.File]::OpenRead("$base\queue\$sid\pending\$($a.Id).json")
    $worker=[powershell]::Create()
    try{
        $null=$worker.AddScript('param($reader) Start-Sleep -Milliseconds 170; $reader.Dispose()').AddArgument($lock)
        $task=$worker.BeginInvoke()
        Invoke-SandboxPump ($store.TryPump())
        $null=$worker.EndInvoke($task)
    }finally{$lock.Dispose();$worker.Dispose()}
    Check (!$store.Pending().Count -and $store.Find($a.Id).State -eq 'cancelled' -and
        $store.Find($b.Id).State -eq 'cancelled') 'transient read lock does not strand the next ticket'

    # Use the real FIFO and a physical owner with one or two claimed
    # followers. Simulate the live controller discovering an empty inventory.
    foreach($fault in 'second','third','exit3','cancel','stop','noStart','binding','cleanup','lossAndCleanup'){
        $g=New-Key
        $a=Add-Request $g
        $b=Add-Request $g -Last:($fault -ne 'third')
        $target=if($fault -eq 'third'){Add-Request $g -Last}else{$b}
        Start-Leader $a
        $sim.clock=20
        $sim.fail=$false
        $sent=$sim.dispatch
        & {
            function Invoke-LabJobs($Work,$WorkRoot){
                $sim.dispatch++
                $sim.clock+=50
                $job=$Work.jobs[0]
                if($Work.id -cne $target.Id -or $fault -in 'cleanup','exit3'){
                    $rc=if($fault -eq 'exit3'){3}else{0}
                    $Work.results=@(@{id=$job;guest=@{id=$job;active=$true;offline=$true;timedOut=$false;exitCode=$rc}})
                    if($rc){throw 'Guest test failed (3).'}
                    $Work.state='completed'
                    return
                }
                $Work.inFlight=@{id=$job;pid=97;sentMs=22;firstReceiptMs=29;started='t'}
                if($fault -eq 'noStart'){$Work.inFlight.Remove('firstReceiptMs')}
                if($fault -eq 'cancel'){throw 'Cancelled by caller.'}
                throw 'Lost the private viewer.'
            }
            Invoke-SandboxReuse $a @{}
        }
        $state.stagedMs=1
        $state.phase='closing'
        $state.stopIssued=($fault -eq 'stop')
        $caller=$identity
        function Test-LabProcess {return $false}
        function Get-LabInstances {}
        Confirm-LabDisappearance $null
        $state.phase='finished'
        $state.finished=[datetime]::UtcNow.ToString('o')
        $state.stopVerified=$true
        $state.inputRemoved=($fault -notin 'cleanup','lossAndCleanup')
        if(!$state.inputRemoved){$state.reason='cleanupFailed';$state.state='failed'}
        Write-LabRecord result $state
        if(!(Confirm-Final $a)){throw 'Missing live release'}
        if($fault -eq 'binding'){
            $corrupt=Read-RdpJson "$root\result.json"
            $corrupt.reuse.members[0].previous=New-Key
            Write-LabRecord result $corrupt
            $refused=$false
            try{Complete-SandboxMember ($store.Find($target.Id))}catch{$refused=$_.Exception.Message -eq 'Invalid slot binding.'}
            Check ($refused -and !(Test-Path "$base\$($target.Id)\result.json")) 'refuse invalid member predecessor before publishing'
            Write-LabRecord result $state
        }
        $memberHash=$null
        if($fault -eq 'second'){
            # Crash after the immutable receipt is written, before retirement.
            $path="$base\$($target.Id)\result.json"
            & {
                function Save-Head {throw 'Injected retirement interruption.'}
                try{Complete-SandboxMember ($store.Find($target.Id))}
                catch{if($_.Exception.Message -cne 'Injected retirement interruption.'){throw}}
            }
            $memberHash=(Get-FileHash $path).Hash
            $saved=[IO.File]::ReadAllText($path)
            $wrong=Read-RdpJson $path
            $wrong.inFlight.pid++
            [IO.File]::WriteAllText($path,($wrong|ConvertTo-Json -Depth 8))
            $refused=$false
            try{Complete-SandboxMember ($store.Find($target.Id))}
            catch{$refused=$_.Exception.Message -ceq 'Changed interruption evidence.'}
            Check ($refused -and $store.Find($target.Id).State -ceq 'running') 'conflicting member receipt cannot advance the queue'
            [IO.File]::WriteAllText($path,$saved)
        }
        $hash=(Get-FileHash "$root\result.json").Hash
        Invoke-SandboxPump ($store.TryPump())
        if($memberHash){Check ((Get-FileHash $path).Hash -ceq $memberHash) 'retire a recovered member without rewriting the receipt'}
        $owner=Read-ChannelStatus $a.Id
        $reply=Read-ChannelStatus $target.Id
        $expected=if($state.inputRemoved){'completed'}else{'failed'}
        Check ($owner.state -ceq $expected -and $owner.items[0].exitCode -eq 0 -and
            $reply.reused -and $reply.stopVerified -and $reply.instanceRequestId -ceq $a.Id -and !$store.Pending().Count -and
            $sim.dispatch-$sent -eq $state.reuse.members.Count -and (Get-FileHash "$root\result.json").Hash -ceq $hash) "preserve original outcome without replay on $fault"
        if($fault -in 'second','third','binding','lossAndCleanup'){
            Check ($reply.state -ceq 'failed' -and $reply.reason -ceq 'sandboxLost' -and !$reply.items.Count -and
                $reply.interruptedItemId -ceq $store.Find($target.Id).ReuseJob -and $reply.notStarted -eq 0 -and
                $reply.releaseEvidence -ceq 'verifiedVacant' -and
                ($fault -ne 'third' -or (Read-ChannelStatus $b.Id).state -ceq 'completed')) "verified loss only for the interrupted member on $fault"
        }elseif($fault -eq 'exit3'){
            Check ($reply.state -ceq 'failed' -and $reply.items[0].exitCode -eq 3 -and !$reply.interruptedItemId) 'real guest failure retained'
        }elseif($fault -eq 'cancel'){
            Check ($reply.state -ceq 'cancelled' -and !$reply.interruptedItemId) 'cancelled member retained'
        }elseif($fault -eq 'cleanup'){
            Check ($owner.reason -ceq 'cleanupFailed' -and $reply.reason -ceq 'cleanupFailed' -and
                $reply.items[0].exitCode -eq 0 -and !$reply.inputRemoved) 'consistent cleanup error on all successful requests'
        }else{
            Check (!$reply.interruptedItemId -and $reply.reason -cne 'sandboxLost') "missing interruption proof on $fault"
        }
    }

    # Cancel the already tested second item while the lease waits for a third.
    $idleGroup=New-Key
    $first=Add-Request $idleGroup
    $second=Add-Request $idleGroup
    Start-Leader $first
    $sim.clock=0
    $sim.fail=$false
    $dispatched=$sim.dispatch
    & {
        function Start-Sleep([int]$Milliseconds){
            $sim.clock+=$Milliseconds
            if(!$sim.idleCancel){
                $sim.idleCancel=Request-ChannelCancellation $second.Id
                $sim.cancelledAt=$sim.clock
            }
        }
        Invoke-SandboxReuse $first @{}
    }
    Check ($sim.idleCancel.tested -and $sim.idleCancel.cancellationRequested -and
        [IO.File]::Exists("$base\$($second.Id)\cancel") -and $sim.clock-$sim.cancelledAt -le 350 -and
        $state.reuse.end -ceq 'memberCancelled') 'cancelling a tested member releases the idle lease on the next poll'
    Finish-Leader $first
    Invoke-SandboxPump ($store.TryPump())
    $answer=Read-ChannelStatus $second.Id
    Check ($store.Find($first.Id).State -ceq 'completed' -and $answer.state -ceq 'completed' -and
        $answer.items[0].exitCode -eq 0 -and $answer.cancellationRequested -and !$store.Pending().Count -and
        $sim.dispatch -eq $dispatched+1) 'late member cancellation preserves both results without another dispatch'
}finally{
    $dir=Get-Item -LiteralPath $lab -Force
    if($dir.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
       $dir.Name -like 'reuse-fifo-*' -and !($dir.Attributes -band [IO.FileAttributes]::ReparsePoint)){
        Remove-Item -LiteralPath $dir.FullName -Recurse -Force
    }
}
