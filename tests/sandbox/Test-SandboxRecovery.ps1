#requires -Version 7.6
# Standalone offline crash tests. The lab entry and ledger run in a disposable
# tree with no installed runner, real viewer, queue, process control or wsb.
$ErrorActionPreference='Stop'
$sandboxSource=[IO.Path]::GetFullPath("$PSScriptRoot\..\..\src\sandbox")
if('SandboxLab.PrivateDisplay' -as [type]){throw 'Run Test-Recovery.ps1 in a fresh pwsh process.'}
$checks=0
function Check([bool]$Ok,[string]$Message){
    if(!$Ok){throw $Message}
    $script:checks++
}
function Refuse([scriptblock]$Action,[string]$Reason){
    try{$null=& $Action}
    catch{
        if($_.Exception.Message -notlike "*$Reason*"){throw}
        $script:checks++
        return
    }
    throw "Expected rejection: $Reason"
}

function Test-RecordContention {
    $root=[IO.Directory]::CreateDirectory("$temp\locked").FullName
    $inputRoot=$root
    $state=@{epochMs=[Environment]::TickCount64;inFlight=@{id='d'*32};results=@()}
    $display=[pscustomobject]@{}
    $display|Add-Member ScriptMethod Visible {return $true}
    # Release the conflicting handle on the first retry, without a timer race.
    function Start-Sleep($Milliseconds){$reader.Dispose()}
    Save-LabCheckpoint
    $reader=[IO.File]::OpenRead("$root\checkpoint.json")
    $state.state='running'
    try{Save-LabCheckpoint}finally{$reader.Dispose()}
    Check ((Get-Content "$root\checkpoint.json" -Raw|ConvertFrom-Json).state -eq 'running') 'Checkpoint rename missed.'
    $gate="$root\gate.txt"
    [IO.File]::WriteAllText($gate,'pending')
    $reader=[IO.File]::OpenRead($gate)
    try{Write-LabSignal gate $state.inFlight.id}finally{$reader.Dispose()}
    Check ($state.gateOpenRetries -eq 1 -and [IO.File]::ReadAllText($gate) -ceq $state.inFlight.id) 'Gate open retry.'
    Refuse {Write-LabSignal gate $state.inFlight.id} 'No replay'
    Refuse {Write-LabSignal gate ('b'*32)} 'intent'
    [IO.File]::WriteAllText("$root\cancel",'')
    Refuse {Write-LabSignal gate $state.inFlight.id} 'cancelled'
}

function Test-WatchAck {
    $dir=[IO.Directory]::CreateDirectory("$temp\ack").FullName
    $labKey=[guid]::NewGuid().ToString('N')
    $type=Add-Type -LiteralPath "$sandboxSource\LabWatch.cs" -PassThru | Where-Object Name -eq LabWatch
    $checkout=$type.GetMethod('CheckoutEntry',[Reflection.BindingFlags]'NonPublic,Static')
    Check ($checkout.Invoke($null,@("$sandboxSource\Invoke-SandboxLab.ps1"))) 'Source watcher rejected the canonical sandbox entry.'
    Check (!$checkout.Invoke($null,@("$temp\prototypes\sandbox\Invoke-SandboxLab.ps1"))) 'Watcher accepted the legacy launcher.'
    Check (!$checkout.Invoke($null,@("$temp\src\sandbox\Invoke-SandboxLab.ps1"))) 'Watcher accepted a loose sandbox script.'
    $settled=$type.GetMethod('Settled',[Reflection.BindingFlags]'NonPublic,Static')
    [IO.File]::WriteAllText("$dir\result.json",'{}')
    Check ($settled.Invoke($null,@($dir,$labKey,$false))) 'Standalone lab must finish on result.'
    Check (!$settled.Invoke($null,@($dir,$labKey,$true))) 'Queued lab lost wakeup after result.'
    [IO.File]::WriteAllText("$dir\handoff.done",'0'*32)
    Check (!$settled.Invoke($null,@($dir,$labKey,$true))) 'Wrong handoff ID.'
    [IO.File]::WriteAllText("$dir\handoff.done",$labKey)
    Check ($settled.Invoke($null,@($dir,$labKey,$true))) 'Missing handoff acknowledgement.'
}

function Test-WatchBinding {
    # Exercise the actual PowerShell binding and finally block. The stub
    # installation has no sandbox, queue or recovery action.
    $install=[IO.Directory]::CreateDirectory("$temp\watch").FullName
    foreach($file in 'LabWatch.cs','Recovery.ps1'){
        [IO.File]::Copy("$sandboxSource\$file","$install\$file")
    }
    [IO.File]::WriteAllText("$install\runner.json",'{}')
    [IO.File]::WriteAllText("$install\Invoke-SandboxLab.ps1","throw 'Unexpected recovery.'")
    . "$install\Recovery.ps1"
    $key=[guid]::NewGuid().ToString('N')
    $root=[IO.Directory]::CreateDirectory("$install\state\background\$key").FullName
    $self=[Diagnostics.Process]::GetCurrentProcess()
    try{$created=$self.StartTime.ToUniversalTime().ToFileTimeUtc()}finally{$self.Dispose()}
    $state=@{lab=$key;controllerPid=$PID;controllerCreated=$created;queueMember=$true}
    $watcher=$null
    try{
        Start-LabWatch
        $watcher=[Diagnostics.Process]::GetProcessById($state.watchPid)
        Check (!$watcher.HasExited -and $watcher.Path -ieq "$root\LabWatch.exe") 'Incorrect watcher binding.'
    }finally{
        if(!$watcher -and $state.watchPid){$watcher=[Diagnostics.Process]::GetProcessById($state.watchPid)}
        if($watcher){$null=$watcher.Handle}
        [IO.File]::WriteAllText("$root\handoff.done",$key)
        if($watcher){
            try{
                Check ($watcher.WaitForExit(5000)) 'Watcher did not release after handoff.'
                Check ($watcher.ExitCode -eq 0) "Unexpected watcher exit code $($watcher.ExitCode)."
            }
            finally{$watcher.Dispose()}
        }
    }
}

function Test-InventoryBudget {
    $root=$temp
    $clock=@{now=10L;tries=0}
    $trace=[Collections.Generic.List[string]]::new()
    function Get-LabMs { $clock.now }
    function Start-Sleep($Seconds){$clock.now+=$Seconds*1000}
    function Get-LabInstances { $trace.Add('inventory');$clock.now+=260L }
    $state=@{startupMs=@{budgetMs=0L;backoffMs=0L}}
    $begin={
        $clock.tries++
        $trace.Add("begin$($clock.tries)")
        if($clock.tries -eq 3){throw 'Sampler unavailable'}
        $clock.tries
    }
    $check={
        param($sample)
        $trace.Add("check$sample")
        if($clock.tries -lt 3){return 'cpuBusy'}
    }
    Confirm-LabStartSlot -BeforeClaim -BeginBudget $begin
    Check (($trace -join ',') -ceq 'inventory') 'Preclaim must not take the final CPU sample.'
    $trace.Clear()
    Confirm-LabStartSlot -BeginBudget $begin -CheckBudget $check
    Check (($trace -join ',') -ceq 'begin1,inventory,check1,begin2,inventory,check2,begin3,inventory,check') 'CPU window was stale, sampled late or skipped a capacity check.'
    Check ($state.startupMs.backoffMs -eq 6000 -and $state.lastBudgetBlock -ceq 'cpuBusy') 'Overlap changed backoff under pressure.'
}

function Test-InventoryDeadline {
    . "$sandboxSource\Sandbox.ps1"
    function Get-LabMs { $clock.now }
    function Invoke-Wsb($Tokens){
        if($Tokens[0] -cne 'list'){throw 'Unexpected sandbox mutation.'}
        $clock.calls++
        if($clock.calls -eq 1){
            if($case -eq 'cancel'){[IO.File]::WriteAllText("$root\cancel",'')}
            if($case -in 'late','timeout'){$clock.now+=10000}
            if($case -eq 'timeout'){throw [TimeoutException]::new()}
            if($case -ne 'late'){throw [OperationCanceledException]::new()}
        }
        @{WindowsSandboxEnvironments=@()}
    }
    $root=[IO.Directory]::CreateDirectory("$temp\inventory").FullName
    foreach($case in 'retry','late','timeout','cancel'){
        $clock=@{now=419000L;calls=0}
        switch($case){
            retry {Confirm-LabStartSlot}
            late {Refuse {Confirm-LabStartSlot} 'sandboxPreparationTimeout'}
            timeout {Refuse {Confirm-LabStartSlot} 'sandboxServiceUnavailable'}
            cancel {Refuse {Confirm-LabStartSlot} 'Cancelled by caller.'}
        }
        Check ($clock.calls -eq (1+[int]($case -eq 'retry'))) "Unexpected list retry in $case."
    }
}

. "$sandboxSource\Recovery.ps1"
$temp=[IO.Directory]::CreateTempSubdirectory('sandbox-recovery-').FullName
try{
    Test-RecordContention
    Test-InventoryDeadline
    Test-InventoryBudget
    Test-WatchAck
    Test-WatchBinding
    $lab=[IO.Directory]::CreateDirectory("$temp\src\sandbox").FullName
    $queue=[IO.Directory]::CreateDirectory("$temp\src\queue").FullName
    foreach($name in 'Invoke-SandboxLab.ps1','Recovery.ps1'){
        [IO.File]::Copy("$sandboxSource\$name","$lab\$name")
    }
    [IO.File]::WriteAllText("$lab\Recovery.ps1",[IO.File]::ReadAllText("$lab\Recovery.ps1").Replace(
        'Global\RdpTestRunner.Sandbox.v1',('Local\recovery-'+[guid]::NewGuid().ToString('N'))))
    $entry="$lab\Invoke-SandboxLab.ps1"
    [IO.File]::WriteAllText("$lab\Session.ps1",'')
    [IO.File]::WriteAllText("$lab\PrivateDisplay.cs",@'
namespace SandboxLab {
    public class PrivateDisplay {
        public static void RequireDefault() {}
        public static object Reopen(string exe,System.Guid id,int pid,long creation,string name) {
            return pid==23 ? new PrivateDisplay() : null;
        }
        public void CloseAfterStop() {}
        public void Dispose() {}
    }
}
'@)
    [IO.File]::WriteAllText("$queue\Invoke-BackgroundTest.ps1",@'
param($Action,$RequestId)
if($Action -cne 'Resume'){throw 'Only Resume is allowed.'}
$calls.resumes.Add($RequestId)
'@)
    [IO.File]::WriteAllText("$lab\Common.ps1",@'
function Get-RdpExecutionIdentity {@{UserSid='test';Session=1}}
function Get-IsolatedConsoleSessionId {1}
function Get-RdpConfiguration {}
function Get-RdpLogonTime { $calls.logon }
function Get-LabBase { $base }
function Assert-LabApproval {}
function Assert-LabRegistration {}
function Resolve-RdpSuite {@{Snapshot='a'*64}}
function Get-CimInstance {
    if($calls.noMemory){throw 'No memory sample.'}
    @{FreePhysicalMemory=8MB}
}
function Start-LabWatch {$state.watchPid=7;$calls.bound=$true}
function Test-LabProcess($Name){$calls.busy -eq $Name}
function Get-LabInputStamp {'stamp'}
function Confirm-LabProof {}
'@)
    [IO.File]::WriteAllText("$lab\Sandbox.ps1",@'
function Get-LabPackage {@{Version='offline';InstallLocation='offline'}}
function Test-LabOwner($Instances,$Id){$Instances.Count -eq 1 -and $Instances[0].Id -ceq $Id.ToString('D')}
function Confirm-LabReady {}
function Get-LabInstances {
    $calls.reads++
    if($calls.faultAt -and $calls.reads -ge $calls.faultAt){
        if($calls.timeout){$state.epochMs-=61000}
        throw [OperationCanceledException]::new('List failed.')
    }
    if($calls.cancelAt -eq $calls.reads){[IO.File]::WriteAllText("$root\cancel",'')}
    if($calls.appearAt -eq $calls.reads){return @{Id='foreign'}}
    $calls.instances
}
function Initialize-LabRoot {
    if(Test-Path -LiteralPath $root){throw 'Lab already exists.'}
    [IO.Directory]::CreateDirectory($root).FullName
}
function Initialize-LabInput { @{} }
function New-LabConfig {'offline'}
function Wait-LabServerHandoff {$calls.guarded=$true}
function Save-LabRelease {$calls.releases++}
function Invoke-Wsb($Arguments) {
    if($Arguments[0] -cne 'start' -or !$calls.claimed -or !$calls.guarded){throw 'Unexpected RPC.'}
    if((Read-LabRecord requested).phase -ne 'creating' -or (Read-LabRecord checkpoint).phase -ne 'creating'){
        throw 'No durable start intent.'
    }
    $calls.starts++
    throw [TimeoutException]::new('Lost creation reply')
}
function Stop-LabInstance($Id,$Display,$Verify){
    & $Verify
    if(!(Read-LabRecord checkpoint).stopIssued){throw 'Stop without durable intent.'}
    $calls.stops++
    if($calls.closeNormally){$calls.instances=@();return}
    throw 'Lost stop reply.'
}
function Remove-LabInput {$calls.removals++;if($calls.lockInput){throw 'Input in use.'}}
'@)
    $calls=@{starts=0;stops=0;removals=0;reads=0;instances=@();resumes=[Collections.Generic.List[string]]::new()}
    $caller=@{UserSid='test';Session=1}
    $LabId=[guid]::NewGuid()
    $key=$LabId.ToString('N')
    $base=[IO.Directory]::CreateDirectory("$temp\state\background").FullName
    $root="$base\$key"
    $calls.logon=123
    $argsRun=@{LabId=$LabId;Project='sample';Suite='test';Snapshot='a'*64;InstallRoot=$lab;QueueMember=$true}
    $argsRecovery=@{LabId=$LabId;Recover=$true;InstallRoot=$lab}
    Refuse {& $entry @argsRun} 'claim callback'
    $argsRun.OnPrepared={
        if(!$calls.bound -or (Read-LabRecord checkpoint).phase -ne 'preparing'){throw 'Early claim.'}
        $calls.claimed=$true
    }
    Refuse {& $entry @argsRun} 'final capacity check'
    $argsRun.BeforeCreate={
        if(!$calls.claimed){throw 'Rechecked capacity without a claim.'}
        if($calls.block){return 'commitMemory'}
    }
    Refuse {& $entry @argsRun} 'Start uncertain'
    $state=Read-LabRecord checkpoint
    Check ($state.state -ceq 'needsReview' -and $state.phase -ceq 'creating' -and $calls.starts -eq 1) 'No uncertain checkpoint.'
    Check (Test-Path "$base\owner.json") 'Uncertain start lost its owner.'
    $calls.logon=456
    Refuse {& $entry @argsRecovery} 'login changed'
    $calls.logon=123
    $bad=Read-LabRecord checkpoint
    $bad.lab='c'*32
    Refuse {Confirm-LabOwner $bad} 'owner mismatch'
    $other=$argsRun.Clone()
    $other.LabId=[guid]::NewGuid()
    Refuse {& $entry @other} 'Unresolved sandbox owner'
    Refuse {& $entry @argsRecovery} 'Start not confirmed'
    $calls.instances=@(@{Id=$LabId.ToString('D')})
    Refuse {& $entry @argsRecovery -ConfirmNoInstance} 'still listed'
    $calls.instances=@()
    $calls.busy='wsb'
    Refuse {& $entry @argsRecovery -ConfirmNoInstance} 'client or viewer'
    $calls.busy='WindowsSandboxRemoteSession'
    Refuse {& $entry @argsRecovery -ConfirmNoInstance} 'client or viewer'
    $calls.busy=''
    $calls.appearAt=$calls.reads+2
    Refuse {& $entry @argsRecovery -ConfirmNoInstance} 'state changed'
    Check (!(Test-Path "$root\result.json") -and !$calls.removals -and !$calls.resumes.Count) 'Unverified release.'

    # Legacy unverified failure must not strand the FIFO or become success.
    $old=Read-LabRecord checkpoint
    $old.phase='finished'
    $old.state='failed'
    Write-LabRecord result $old
    Refuse {& $entry @argsRecovery} 'Unverified previous'
    $done=& $entry @argsRecovery -ConfirmNoInstance | ConvertFrom-Json
    Check ($done.state -eq 'failed' -and $done.stopVerified -and $done.releaseEvidence -eq 'operatorConfirmedVacant' -and
        (Test-Path "$root\unresolved.json") -and $calls.resumes[0] -ceq $key) 'Manual failed closure.'
    $hash=(Get-FileHash "$root\result.json").Hash
    Check (!(Test-Path "$base\owner.json")) 'Verified release still holds owner.'
    Save-LabOwner $state
    $null=& $entry @argsRecovery
    Check (!(Test-Path "$base\owner.json")) 'Post-terminal crash retained owner.'
    Check ($calls.resumes.Count -eq 2 -and $calls.resumes[1] -ceq $key -and
        (Get-FileHash "$root\result.json").Hash -ceq $hash) 'Terminal read lost resume or rewrote result.'

    # A lost stop acknowledgement (including older ledgers) permits reads only.
    [IO.File]::Delete("$root\result.json")
    $state.phase='closing'
    $state.state='failed'
    Save-LabOwner $state
    $calls.instances=@(@{Id=$LabId.ToString('D')})
    Save-LabCheckpoint
    Refuse {& $entry @argsRecovery} 'Previous stop'
    $state.stopIssued=$false
    $state.viewerPid=23
    $state.guest=@{boot='c'*32}
    Save-LabCheckpoint
    Refuse {& $entry @argsRecovery} 'Lost stop reply'
    Check ($calls.stops -eq 1 -and (Read-LabRecord checkpoint).stopIssued) 'No stop intent.'
    Refuse {& $entry @argsRecovery} 'Previous stop'
    $calls.instances=@()
    $done=& $entry @argsRecovery | ConvertFrom-Json
    Check ($done.stopVerified -and $calls.releases -eq 1 -and $calls.stops -eq 1 -and $calls.starts -eq 1) 'Lost stop replay.'
    Check ($done.reason -cne 'sandboxLost') 'Lost stop reply is not a lost test.'

    # Controller and guest both disappear after the second start. A third
    # item must never be sent. Exercise the real recovery and wakeup path.
    [IO.File]::Delete("$root\result.json")
    $lost=Read-LabRecord requested
    $lost.phase='active'
    $lost.state='running'
    $lost.viewerPid=23
    $lost.guest=@{boot='c'*32;session=1}
    $lost.jobs=@(('1'*32),('2'*32),('3'*32))
    $lost.results=@(@{id=$lost.jobs[0];guest=@{id=$lost.jobs[0];exitCode=0}})
    $lost.inFlight=@{id=$lost.jobs[1];sentMs=5;firstReceiptMs=10;pid=97;started=$lost.started}
    Write-LabRecord checkpoint $lost
    Save-LabOwner $lost
    $wakes=$calls.resumes.Count
    $calls.busy='wsb'
    Refuse {& $entry @argsRecovery} 'client active'
    $calls.busy=''
    $calls.appearAt=$calls.reads+2
    Refuse {& $entry @argsRecovery} 'release uncertain'
    $calls.instances=@(@{Id='foreign'})
    Refuse {& $entry @argsRecovery} 'Foreign sandbox'
    Check ((Test-Path "$base\owner.json") -and !(Test-Path "$root\result.json") -and
        $calls.resumes.Count -eq $wakes -and $calls.stops -eq 1) 'Unverified disappearance advanced the queue.'
    $calls.instances=@()
    $done=& $entry @argsRecovery|ConvertFrom-Json
    Check ($done.state -ceq 'failed' -and $done.reason -ceq 'sandboxLost' -and $done.stopVerified -and
        $done.releaseEvidence -ceq 'verifiedVacant' -and $done.inputRemoved -and $done.results.Count -eq 1 -and
        $done.inFlight.id -ceq $lost.jobs[1] -and $done.inFlight.pid -eq 97 -and $calls.starts -eq 1 -and
        $calls.stops -eq 1 -and $calls.resumes.Count -eq $wakes+1 -and !(Test-Path "$base\owner.json")) 'Lost in-flight evidence.'
    $hash=(Get-FileHash "$root\result.json").Hash
    $null=& $entry @argsRecovery
    Check ((Get-FileHash "$root\result.json").Hash -ceq $hash -and $calls.starts -eq 1 -and $calls.stops -eq 1) 'Replayed lost test.'

    # Crash after writing requested but before creating intent.
    [IO.File]::Delete("$root\result.json")
    $state.phase='preparing'
    $state.Remove('stagedMs')
    Save-LabCheckpoint
    $done=& $entry @argsRecovery | ConvertFrom-Json
    Check ($done.state -ceq 'failed' -and $done.reason -like '*before sandbox creation*' -and
        $calls.starts -eq 1 -and $calls.stops -eq 1) 'Interrupted preflight.'

    # Legacy creation record without requested is reviewable only before any job.
    [IO.File]::Delete("$root\result.json")
    $state=Read-LabRecord requested
    Save-LabOwner $state
    [IO.File]::Delete("$root\requested.json")
    $state.inFlight=@{id=$state.jobs[0]}
    Save-LabCheckpoint
    Refuse {& $entry @argsRecovery -ConfirmNoInstance} 'Missing original'
    $state.inFlight=$null
    Save-LabCheckpoint
    $done=& $entry @argsRecovery -ConfirmNoInstance | ConvertFrom-Json
    Check ($done.stopVerified -and $done.state -eq 'failed' -and $calls.starts -eq 1 -and $calls.stops -eq 1) 'Legacy closure.'
    # A reusable VM has one controller. Even with an untouched spare slot,
    # recovery can only close this proven instance, never dispatch another ID.
    [IO.File]::Delete("$root\result.json")
    $null=[IO.Directory]::CreateDirectory("$root\exchange")
    $state.phase='active'
    $state.state='completed'
    $state.guest=@{boot='c'*32;session=1}
    $state.viewerPid=23
    $state.results=@(@{id=$state.jobs[0];guest=@{id=$state.jobs[0];exitCode=0}})
    $state.reuse=@{group='a'*32;slots=@(('1'*32),('2'*32));members=@(@{state='running';inFlight=@{id='1'*32}})}
    $calls.instances=@(@{Id=$LabId.ToString('D')})
    $calls.closeNormally=$true
    Save-LabOwner $state
    Save-LabCheckpoint
    $done=& $entry @argsRecovery | ConvertFrom-Json
    Check ($done.stopVerified -and $done.inputRemoved -and $done.reuse.end -ceq 'controllerInterrupted' -and
        $done.state -eq 'completed' -and $done.reuse.members[0].inFlight.id -ceq ('1'*32) -and
        $calls.stops -eq 2 -and $calls.starts -eq 1) 'Interrupted reuse must close the original VM without replay.'
    $null=& $entry @argsRecovery
    Check ($calls.stops -eq 2 -and $calls.starts -eq 1) 'Repeated recovery stopped the reusable VM twice.'
    # Recover an active group after losing its VM. Only the last slot was
    # still running. Reopening the terminal must not stop, dispatch or edit.
    $calls.instances=@()
    foreach($fault in 'second','third','cancel','stopped','cleanup','testFailed','collection'){
        [IO.File]::Delete("$root\result.json")
        $batch=Read-LabRecord checkpoint
        $batch.Remove('stopIssued')
        $batch.Remove('reason')
        $batch.phase='active'
        $batch.state='completed'
        $batch.guest=@{boot='c'*32;session=1}
        $batch.viewerPid=23
        $batch.results=@(@{id=$batch.jobs[0];guest=@{id=$batch.jobs[0];exitCode=0}})
        $batch.reuse=@{group='a'*32;slots=@(('1'*32),('2'*32));members=@()}
        $previous=$batch.jobs[0]
        $last=if($fault -eq 'third'){1}else{0}
        for($index=0;$index -le $last;$index++){
            $job=$batch.reuse.slots[$index]
            $member=@{id=[guid]::NewGuid().ToString('N');jobs=@($job);state='running';results=@()
                intent='e'*64;previous=$previous;startMs=1}
            if($index -lt $last -or $fault -in 'cleanup','testFailed','collection'){
                $member.state='completed'
                $member.results=@(@{id=$job;guest=@{id=$job;exitCode=0}})
                $member.endMs=3
            }else{
                $member.inFlight=@{id=$job;sentMs=2;firstReceiptMs=4;pid=97;started=$batch.started}
            }
            $batch.reuse.members+=@($member)
            $previous=$job
        }
        if($fault -eq 'cancel'){
            $null=[IO.Directory]::CreateDirectory("$base\$($member.id)")
            [IO.File]::WriteAllText("$base\$($member.id)\cancel",'')
        }
        if($fault -eq 'stopped'){$batch.phase='closing';$batch.stopIssued=$true}
        $calls.lockInput=$fault -in 'cleanup','testFailed','collection'
        if($fault -in 'testFailed','collection'){
            $batch.reuse.members=@()
            $batch.state='failed'
            $batch.reason='receiptCollectionFailed'
            if($fault -eq 'testFailed'){$batch.reason='Guest test failed (3).';$batch.results[0].guest.exitCode=3}
        }
        Save-LabOwner $batch
        Write-LabRecord checkpoint $batch
        $done=& $entry @argsRecovery|ConvertFrom-Json
        $actual=$done.reuse.members[$last]
        if($calls.lockInput){
            $expected=if($fault -eq 'cleanup'){'cleanupFailed'}else{$batch.reason}
            Check (!$done.inputRemoved -and $done.reason -ceq $expected -and $done.state -ceq 'failed' -and
                $done.cleanupError -and $done.results[0].guest.exitCode -eq $batch.results[0].guest.exitCode) "Cleanup classification $fault"
        }else{
            Check ($done.state -ceq 'completed' -and $done.results[0].guest.exitCode -eq 0 -and
                $done.stopVerified -and $done.inputRemoved -and $done.releaseEvidence -ceq 'verifiedVacant') "Lost owner outcome on $fault"
            if($fault -in 'second','third'){
                Check ($actual.state -ceq 'failed' -and $actual.reason -ceq 'sandboxLost' -and
                    $actual.endMs -ge $actual.startMs -and $actual.inFlight.id -ceq $job -and
                    (!$last -or $done.reuse.members[0].state -ceq 'completed')) "Wrong interrupted slot on $fault"
            }elseif($fault -eq 'cancel'){
                Check ($actual.state -ceq 'cancelled' -and $actual.reason -cne 'sandboxLost') 'Lost cancellation during recovery.'
            }else{Check ($actual.reason -cne 'sandboxLost') 'Stop reply mistaken for loss.'}
        }
        $hash=(Get-FileHash "$root\result.json").Hash
        $null=& $entry @argsRecovery
        Check ($calls.stops -eq 2 -and $calls.starts -eq 1 -and (Get-FileHash "$root\result.json").Hash -ceq $hash) "Replay after $fault"
    }
    $calls.lockInput=$false
    # Cancellation arriving during the last instance enumeration must not
    # create a VM or leave an ambiguous ownership record for the next ticket.
    $argsRun.LabId=[guid]::NewGuid()
    $root=Join-Path $base $argsRun.LabId.ToString('N')
    $calls.cancelAt=$calls.reads+2
    $before=$calls.starts
    $done=& $entry @argsRun |ConvertFrom-Json
    Check ($done.state -ceq 'cancelled' -and $done.phase -ceq 'finished' -and $done.inputRemoved -and
        $calls.starts -eq $before -and !(Test-Path "$root\requested.json") -and !(Test-Path "$base\owner.json")) 'Late cancellation still issued a start.'
    function Start-Sleep($Seconds){
        $calls.seconds+=$Seconds
        $state.epochMs-=1000*$Seconds
        if($calls.cancelDuringWait){[IO.File]::WriteAllText("$root\cancel",'')}
    }
    foreach($fault in 'before','memory','outage','cancel','deadline','budget','budgetCancel'){
        $argsRun.LabId=[guid]::NewGuid()
        $root=Join-Path $base $argsRun.LabId.ToString('N')
        $calls.claimed=$false
        $calls.seconds=0
        $calls.timeout=$fault -eq 'deadline'
        $calls.noMemory=$fault -eq 'memory'
        $calls.cancelDuringWait=$fault -in 'cancel','budgetCancel'
        $calls.block=$fault -in 'budget','budgetCancel'
        $calls.faultAt=if($calls.block){0}else{$calls.reads+2}
        if($fault -eq 'before'){
            $calls.faultAt--
            Refuse {& $entry @argsRun} 'inventory unavailable'
            Check (!(Test-Path $root) -and !$calls.claimed) 'Pre-claim retry left an occupied ID.'
            continue
        }
        $done=& $entry @argsRun |ConvertFrom-Json
        Check ($calls.starts -eq $before -and !(Test-Path "$root\requested.json") -and !(Test-Path "$base\owner.json") -and
            (Test-Path "$root\checkpoint.json")) "Lost checkpoint or created after $fault."
        switch($fault){
            memory {Check (!$calls.claimed -and $done.reason -eq 'No memory sample.') 'Memory check did not precede claim.'}
            outage {Check ($done.state -eq 'failed' -and $done.reason -eq 'sandboxServiceUnavailable' -and
                $calls.claimed -and $calls.seconds -eq 60) 'Unbounded retry or false cancellation.'}
            budget {
                Check ($done.state -eq 'failed' -and $done.reason -eq 'commitMemory' -and $calls.seconds -eq 60) 'Budget exhaustion lost its cause or deadline.'
                Check ($done.startupMs.backoffMs -ge 60000 -and $done.startupMs.rechecked -ge $done.startupMs.handoff+$done.startupMs.backoffMs -and
                    !$done.startupMs.startReturned) 'Admission backoff was attributed to Sandbox creation.'
            }
            {$_ -in 'cancel','budgetCancel'} {Check ($done.state -eq 'cancelled' -and $calls.seconds -eq 1) 'Ignored cancellation in backoff.'}
            deadline {Check ($done.reason -eq 'sandboxServiceUnavailable' -and !$calls.seconds) 'Ignored list deadline.'}
        }
    }
}finally{
    if($temp -and (Split-Path $temp -Leaf) -like 'sandbox-recovery-*' -and
        (Split-Path $temp -Parent) -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath())){
        Remove-Item -LiteralPath $temp -Force -Recurse
    }
}
"PASS: $checks offline recovery checks"
