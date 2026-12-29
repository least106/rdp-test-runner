#requires -Version 7.6
# Explicit, offline prototype. Recovery never starts another VM or recreates a test plan.
[CmdletBinding(DefaultParameterSetName='Run')]
param(
    [Parameter(Mandatory,ParameterSetName='Run')][string]$Project,
    [Parameter(Mandatory,ParameterSetName='Run')][string]$Suite,
    [Parameter(Mandatory,ParameterSetName='Run')][ValidatePattern('^[0-9a-f]{64}$')][string]$Snapshot,
    [Parameter(ParameterSetName='Run')][ValidateRange(1,10)][int]$Repeat=1,
    [Parameter(ParameterSetName='Run')][ValidateRange(2048,4096)][int]$MemoryMiB=2048,
    [Parameter(ParameterSetName='Run')][string]$VcRuntime,
    [Parameter(ParameterSetName='Run')][switch]$WaitForStart,
    [Parameter(ParameterSetName='Run')][switch]$Step,
    [Parameter(ParameterSetName='Run')][switch]$TraceQtShortcuts,
    [Parameter(ParameterSetName='Run')][switch]$QueueMember,
    [Parameter(ParameterSetName='Run')][ValidatePattern('\A[a-f0-9]{32}\z')][string]$SandboxApproval,
    [Parameter(ParameterSetName='Run')][scriptblock]$OnPrepared,
    [Parameter(Mandatory,ParameterSetName='Recovery')][switch]$Recover,
    [Parameter(ParameterSetName='Recovery')][switch]$ConfirmNoInstance,
    [Parameter(ParameterSetName='Run')][Parameter(Mandatory,ParameterSetName='Recovery')][guid]$LabId=[guid]::NewGuid(),
    [string]$InstallRoot=$(if([IO.File]::Exists("$PSScriptRoot\runner.json")){$PSScriptRoot}else{Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RdpTestRunner'})
)
$ErrorActionPreference='Stop'
if([bool]$QueueMember -ne [bool]$OnPrepared){throw 'A queued lab requires its original claim callback.'}
. "$PSScriptRoot\Sandbox.ps1"
. "$PSScriptRoot\Recovery.ps1"
. "$InstallRoot\Common.ps1"
. "$InstallRoot\Session.ps1"
$caller=Get-RdpExecutionIdentity
if (!$IsWindows -or ![Environment]::Is64BitProcess -or $caller.Elevated -or $caller.Session -le 0 -or
    $caller.Session -ne (Get-IsolatedConsoleSessionId) -or $LabId -eq [guid]::Empty) {
    throw 'Use PowerShell 7 x64 as the normal local console user.'
}

function Invoke-LabJobs {
    if ($state.waitForStart) {
        $left=[math]::Ceiling(($state.readyMs+75000-(Get-LabMs))/1000)
        if ($left -le 0) {throw 'Start deadline expired.'}
        Wait-LabFile start $left -Local
        $state.waitForStart=$false
    }
    while ($state.results.Count -lt $state.jobs.Count) {
        if([IO.File]::Exists("$root\cancel")){throw 'Cancelled by caller.'}
        if(!$display.Visible() -or (Get-LabMs) -ge 420000){throw 'Expired or lost desktop before dispatch.'}
        $id=$state.jobs[$state.results.Count]
        if (!$state.inFlight) {
            # Optional host-only gates for experiments that span external events. Never gate a replay.
            if ($state.step -and $state.results.Count) {
                $left=[math]::Ceiling(($state.results[-1].lastReceiptMs+180000-(Get-LabMs))/1000)
                if ($left -le 0) {throw 'Step deadline expired.'}
                Wait-LabFile "continue-$($state.results.Count+1)" $left -Local
            }
            # Commit the intent BEFORE exposing the ID. Never write this gate again, even after a torn write.
            Assert-LabApproval $state $bound $caller.UserSid
            Assert-LabRegistration $state $bound $caller.UserSid
            $state.state='running'
            $state.inFlight=@{id=$id;sentMs=Get-LabMs}
            Save-LabCheckpoint
            Write-LabSignal gate $id
        }
        $pending=$state.inFlight
        $start=Wait-LabFile "$id.started" ([math]::Max(0,20-[int](((Get-LabMs)-$pending.sentMs)/1000)))
        $accepted=Read-LabFile "$outputRoot\$id.accepted.json"
        if ($accepted.id -cne $id -or $accepted.boot -cne $state.guest.boot -or
            $accepted.session -ne $state.guest.session -or $start.id -cne $id -or $start.pid -le 0 -or
            $start.session -ne $state.guest.session -or !$start.started) {throw 'Guest dispatch mismatch.'}
        if (!$pending.firstReceiptMs) {
            $pending.firstReceiptMs=Get-LabMs
            $pending.pid=$start.pid
            $pending.started=$start.started
            Save-LabCheckpoint
        }
        $remaining=$pending.firstReceiptMs+[math]::Min(180,$bound.TimeoutSeconds)*1000+5000-(Get-LabMs)
        $result=Wait-LabFile "$id.result" ([math]::Max(0,[int][math]::Ceiling($remaining/1000)))
        if($result.id -cne $id -or $result.pid -ne $start.pid -or $pending.pid -ne $start.pid -or
            $result.session -ne $state.guest.session -or $start.started -cne $result.started -or
            $pending.started -cne $start.started) {throw 'Guest receipt mismatch.'}
        $state.results+=@([ordered]@{id=$id;sentMs=$pending.sentMs;firstReceiptMs=$pending.firstReceiptMs
            lastReceiptMs=Get-LabMs;guest=$result})
        $state.inFlight=$null
        if (($result.exitCode -isnot [long] -and $result.exitCode -isnot [int]) -or $result.exitCode -ne 0 -or
            ![object]::Equals($result.active,$true) -or ![object]::Equals($result.offline,$true) -or
            ![object]::Equals($result.timedOut,$false)) {throw "Guest test failed ($($result.exitCode))."}
        foreach($artifact in $bound.Artifacts){
            $itemPath=$outputRoot
            foreach ($part in @($id)+@($artifact -split '[/\\]')) {
                $itemPath=Join-Path $itemPath $part
                if([IO.File]::GetAttributes($itemPath) -band [IO.FileAttributes]::ReparsePoint){throw 'Guest artifact link.'}
            }
            $file=Get-Item -LiteralPath $itemPath -Force
            if($file.PSIsContainer -or !$file.Length) {throw 'Missing guest artifact.'}
        }
        Save-LabCheckpoint
    }
    $state.state='completed'
}

function Open-LabDisplay {
    $wait=[Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            return [SandboxLab.PrivateDisplay]::Reopen($viewer,$LabId,$state.viewerPid,$state.viewerCreated,$state.viewerDesktop)
        }catch{
            if ($state.guest -or $wait.Elapsed.TotalSeconds -gt 6){throw}
            Start-Sleep -Milliseconds 250
        }
    }while($true)
}

function Read-LabTerminal {
    if(!(Test-Path -LiteralPath "$root\result.json")){return}
    $record=Read-LabRecord result
    if($record.phase -cne 'finished' -or $record.state -cnotin 'completed','failed','cancelled'){
        throw 'Invalid terminal record.'
    }
    # Older builds could publish a failed result after losing the start reply.
    # Such a result is not a release receipt, and must never advance the FIFO.
    if($record.stagedMs -and ![object]::Equals($record.stopVerified,$true)){
        if($ConfirmNoInstance -and $record.state -cne 'completed'){return}
        throw 'Unverified previous sandbox release. Review the original ID before using -Recover -ConfirmNoInstance.'
    }
    $record
}

$base=Get-LabBase $InstallRoot
$logon=Get-RdpLogonTime $caller.Session
if($logon -le 0){throw 'Missing console login identity.'}
$root=Join-Path $base $LabId.ToString('N')
if($Recover){
    foreach($dir in (Split-Path $base -Parent),$base,$root){Assert-LabDirectory $dir}
    $done=Read-LabTerminal
    if($done -and !(Test-Path -LiteralPath "$base\owner.json")){
        Resume-LabQueue $done
        $done|ConvertTo-Json -Depth 10
        if($done.state -ne 'completed'){exit 1}
        return
    }
}else{
    $bound=Resolve-RdpSuite (Get-RdpConfiguration) $Project $Suite $caller.UserSid
    if($Snapshot -cne $bound.Snapshot){throw 'Snapshot mismatch. Recheck the registered project.'}
}
$app=Get-LabPackage
$cli="$($app.InstallLocation)\wsb.exe"
$viewer="$($app.InstallLocation)\WindowsSandboxRemoteSession.exe"
Add-Type -Path "$PSScriptRoot\PrivateDisplay.cs"
[SandboxLab.PrivateDisplay]::RequireDefault()
if(!$Recover){
    $state=[ordered]@{schema=1;lab=$LabId.ToString('N');backend='sandbox';version=$app.Version;project=$Project;suite=$Suite
        logon=$logon;sandboxApproval=$SandboxApproval;vcRuntime=[string]$VcRuntime
        ownerSid=$caller.UserSid;console=$caller.Session;snapshot=$Snapshot;waitForStart=[bool]$WaitForStart;step=[bool]$Step;traceQtShortcuts=[bool]$TraceQtShortcuts
        queueMember=[bool]$QueueMember;controllerPid=$PID;controllerCreated=[Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime().ToFileTimeUtc()
        started=[datetime]::UtcNow.ToString('o');epochMs=[Environment]::TickCount64;memoryMiB=$MemoryMiB
        state='preflight';phase='preparing';jobs=@(1..$Repeat|ForEach-Object{[guid]::NewGuid().ToString('N')})
        desktopChecks=0;proofs=0;recoveries=0;results=@();stopVerified=$false}
}
$inputRoot="$root\input"
$outputRoot="$root\output"
$display=$lock=$null
$owned=$false
$closing=$false
$canFinalize=$false
$ownsLedger=$false
$machine=$null
$acquired=$false
try{
    $machine=[Threading.Mutex]::new($false,'Global\RdpTestRunner.Sandbox.v1')
    try{$acquired=$machine.WaitOne(0)}catch [Threading.AbandonedMutexException]{$acquired=$true}
    if(!$acquired){throw 'Another sandbox controller is active. No action taken.'}
    if((Test-Path -LiteralPath "$base\instance.lock") -and
       ([IO.File]::GetAttributes("$base\instance.lock") -band [IO.FileAttributes]::ReparsePoint)){throw 'Linked sandbox lock.'}
    try {$lock=[IO.File]::Open("$base\instance.lock",'OpenOrCreate','ReadWrite','None')}
    catch [IO.IOException] {throw 'Another sandbox lab holds the lock. No action taken.'}
    if($Recover){
        # Repeat after taking the lock. A second client might have finished while Add-Type was running.
        $done=Read-LabTerminal
        if($done){
            if(Test-Path -LiteralPath "$base\owner.json"){Clear-LabOwner $done}
            $lock.Dispose()
            $lock=$null
            $machine.ReleaseMutex()
            $acquired=$false
            Resume-LabQueue $done
            $done|ConvertTo-Json -Depth 10
            if($done.state -ne 'completed'){exit 1}
            return
        }
        $state=Read-LabRecord checkpoint
        if($state.logon -ne $logon){throw 'Console login changed. No action taken.'}
        if($state.stagedMs -or (Test-Path -LiteralPath "$base\owner.json")){
            Confirm-LabOwner $state
            $ownsLedger=$true
        }
        Confirm-LabProgress
        if($state.version -ne $app.Version){throw 'Sandbox version changed. No action taken.'}
        $state.recoveries++
        if($ConfirmNoInstance){
            Confirm-LabManualClose
            if(Test-Path -LiteralPath "$root\result.json"){
                $old=Read-LabRecord result
                if($old.snapshot -cne $state.snapshot -or $old.started -cne $state.started -or
                    ($old.jobs -join ',') -cne ($state.jobs -join ',')){throw 'Previous terminal record mismatch.'}
                Write-LabRecord unresolved $old
            }
            $closing=$canFinalize=$true
        }elseif ($state.phase -eq 'preparing') {
            # No create intent was ever committed.
            $canFinalize=$true
            throw 'Interrupted before sandbox creation.'
        }elseif($state.phase -notin 'viewing','active','closing'){
            throw 'Start not confirmed. No stop or restart. Review the original ID before using -Recover -ConfirmNoInstance.'
        }
    }
    if($Recover -and !$ConfirmNoInstance){
        $closing=$state.phase -eq 'closing'
        $listed=@(Get-LabInstances)
        if ($listed.Count -and !(Test-LabOwner $listed $LabId)) {throw 'Foreign sandbox. Left it untouched.'}
        if($closing -and $listed.Count -and ![object]::Equals($state.stopIssued,$false)){
            throw 'Previous stop may still be in flight. Will not send it again. Check the original ID.'
        }
        $display=Open-LabDisplay
        if (!$listed.Count) {
            Start-Sleep -Milliseconds 500
            if(@(Get-LabInstances).Count -or (Test-LabProcess wsb)){throw 'Sandbox release uncertain. No action taken.'}
            if($display){$display.CloseAfterStop()}
            $state.stopVerified=$true
            Save-LabRelease
            $canFinalize=$true
            if(!$closing){throw 'Sandbox disappeared. No automatic replay.'}
        }else{
            if(!$display){throw 'Original viewer missing. Left sandbox untouched.'}
            Assert-LabDirectory $inputRoot
            Assert-LabDirectory $outputRoot
            if(!$state.guest){
                $state.guest=Wait-LabFile ready 60 -UntilIdentified
                $state.readyMs=Get-LabMs
            }
            Confirm-LabReady $state.guest
            if($state.guest.boot -cnotmatch '\A[a-f0-9]{32}\z'){throw 'Missing guest boot identity.'}
            Confirm-LabProof
            $owned=$canFinalize=$true
            if(!$closing){
                $bound=Resolve-RdpSuite (Get-RdpConfiguration) $state.project $state.suite $caller.UserSid
                if($bound.Snapshot -cne $state.snapshot -or (Get-LabInputStamp) -cne $state.stamp){throw 'Snapshot or staged files changed.'}
                Assert-LabApproval $state $bound $caller.UserSid
                Confirm-LabGate
                $state.phase='active'
                Save-LabCheckpoint
            }
        }
    }elseif(!$Recover){
        if(Test-Path -LiteralPath "$base\owner.json"){throw 'Unresolved sandbox owner. Check the original ID.'}
        $root=if($QueueMember){Initialize-LabRoot $base $LabId}else{Assert-StandaloneSlot}
        $canFinalize=$true
        if(@(Get-LabInstances).Count){throw 'Sandbox occupied. No action taken.'}
        if ((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory -lt ($MemoryMiB+1536)*1024) {
            throw 'Insufficient free memory for the requested sandbox and host reserve.'
        }
        Save-LabCheckpoint
        Assert-LabApproval $state $bound $caller.UserSid
        Start-LabWatch
        if($QueueMember){& $OnPrepared}
        $null=[IO.Directory]::CreateDirectory($inputRoot)
        $null=[IO.Directory]::CreateDirectory($outputRoot)
        $state.runtime=Initialize-LabInput $bound $state.jobs $inputRoot $VcRuntime -Step:$Step -TraceQtShortcuts:$TraceQtShortcuts
        [IO.File]::WriteAllText("$inputRoot\gate.txt",'pending')
        [IO.File]::WriteAllText("$inputRoot\challenge.txt",'pending')
        $state.stamp=Get-LabInputStamp
        $xml=New-LabConfig $inputRoot $outputRoot $MemoryMiB
        Wait-LabServerHandoff
        if([IO.File]::Exists("$root\cancel")){throw 'Cancelled by caller.'}
        if(@(Get-LabInstances).Count){throw 'Another sandbox is now in use.'}
        Assert-LabApproval $state $bound $caller.UserSid
        # The final list RPC and the approval read can both block. Honor a
        # cancellation received there before committing any creation intent.
        if([IO.File]::Exists("$root\cancel")){throw 'Cancelled by caller.'}
        $state.state='starting'
        $state.phase='creating'
        $state.stagedMs=[math]::Max(1L,(Get-LabMs))
        # Creating is the commit point. Even a crash between these two writes
        # leaves a preparing checkpoint, which is provably before any RPC.
        try {
            Save-LabOwner $state
            $ownsLedger=$true
            Write-LabRecord requested $state
            Save-LabCheckpoint
        }catch{
            $state.Remove('stagedMs')
            throw
        }
        # An RPC timeout is not a negative acknowledgement. Keep the original
        # checkpoint and its staged files; never turn it into a released ticket.
        $canFinalize=$false
        try {
            $created=Invoke-Wsb @('start','--id',$LabId.ToString('D'),'--config',$xml)
            if(!(Test-LabOwner @($created) $LabId)){throw 'Start did not confirm the requested ID.'}
        }catch{
            $state.state='needsReview'
            $state.reason=$_.Exception.GetBaseException().Message
            Save-LabCheckpoint
            throw "Start uncertain for $($state.lab). Review before using -Recover -ConfirmNoInstance. $($state.reason)"
        }
        $owned=$canFinalize=$true
        if(!(Test-LabOwner @(Get-LabInstances) $LabId)){throw 'Sandbox not uniquely identifiable.'}
        $state.createdMs=Get-LabMs
        $display=[SandboxLab.PrivateDisplay]::new($viewer,$LabId)
        $state.viewerPid=$display.Pid
        $state.viewerCreated=$display.CreationFileTime
        $state.viewerDesktop=$display.DesktopName
        $state.phase='viewing'
        Save-LabCheckpoint
        $ready=Wait-LabFile ready 60 -UntilIdentified
        Confirm-LabReady $ready
        if($ready.boot -cnotmatch '\A[a-f0-9]{32}\z'){throw 'Missing guest boot identity.'}
        $state.guest=$ready
        $state.readyMs=Get-LabMs
        $state.state='ready'
        $state.phase='active'
        Save-LabCheckpoint
    }
    if(!$closing){
        if(!(Test-Path -LiteralPath "$root\ready.json")){Write-LabRecord ready $state}
        Invoke-LabJobs
    }
}catch{
    if(!$canFinalize){throw}
    $state.reason=$_.Exception.GetBaseException().Message
    $state.state=if ($state.reason -cin 'Cancelled by caller.','Cancelled before claim.') {'cancelled'} else {'failed'}
}finally{
    try{
        if($canFinalize){
            if($owned){
                if($state.state -notin 'completed','failed','cancelled'){
                    $state.state='failed'
                    $state.reason='Controller interrupted before a terminal test outcome.'
                }
                if(!$closing){
                    $state.beforeStopMs=Get-LabMs
                    $state.phase='closing'
                    $state.stopIssued=$false
                    Save-LabCheckpoint
                }
                Stop-LabInstance $LabId $display -Verify {
                    Confirm-LabOwner $state
                    if($state.logon -ne (Get-RdpLogonTime $caller.Session)){throw 'Console login changed. No stop issued.'}
                    if($state.guest){Confirm-LabProof}
                    elseif(!$display -or $display.Exited){throw 'Startup identity uncertain. No stop issued.'}
                    # Commit before the stop RPC. A lost reply may only be
                    # reconciled by observation, never by another stop.
                    $state.stopIssued=$true
                    Save-LabCheckpoint
                }
                $state.stopVerified=$true
                Save-LabRelease
            }
            if ($state.stopVerified -or !$state.stagedMs) {
                try {Remove-LabInput $base $LabId; $state.inputRemoved=$true}
                catch { $state.inputRemoved=$false; $state.cleanupError=$_.Exception.Message; $state.state='failed' }
            }
            $state.elapsedMs=Get-LabMs
            $state.finished=[datetime]::UtcNow.ToString('o')
            $state.phase='finished'
            Write-LabRecord result $state
            if($ownsLedger){Clear-LabOwner $state}
        }
    }finally{
        try{
            if ($display){$display.Dispose()}
        }finally{
            if ($lock){$lock.Dispose()}
            if ($acquired){$machine.ReleaseMutex()}
            if ($machine){$machine.Dispose()}
        }
    }
}
# Only a recovered queued lab may wake its original FIFO, after releasing the instance lock.
# The pump verifies both the original claim and the terminal record before advancing.
if($Recover){Resume-LabQueue $state}
$state|ConvertTo-Json -Depth 10
if($state.state -ne 'completed'){exit 1}
