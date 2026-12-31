#requires -Version 7.6
param([switch]$QueueReadOnly,[hashtable]$Timing)
# Only the explicit v0.4 entry shares this ID index. The installed RDP inbox remains authoritative.
$installed=[IO.File]::Exists("$PSScriptRoot\runner.json")
$InstallRoot=if($installed){$PSScriptRoot}else{Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RdpTestRunner'}
$sandboxDir=if($installed){$PSScriptRoot}else{[IO.Path]::GetFullPath("$PSScriptRoot\..\sandbox")}
$shell="$env:ProgramFiles\PowerShell\7\pwsh.exe"
. "$InstallRoot\Common.ps1"
. "$InstallRoot\Session.ps1"
. "$InstallRoot\AutoDesktop.ps1"
. "$InstallRoot\Queue.ps1"
. "$PSScriptRoot\External.ps1"
. "$PSScriptRoot\RdpLane.ps1"
. "$PSScriptRoot\Routing.ps1"
. "$PSScriptRoot\Admission.ps1"
. "$sandboxDir\Sandbox.ps1"
. "$sandboxDir\Archive.ps1"
$identity=Get-RdpExecutionIdentity
$sandboxConsole=$IsWindows -and [Environment]::Is64BitProcess -and !$identity.Elevated -and
    $identity.Session -gt 0 -and $identity.Session -eq (Get-IsolatedConsoleSessionId)
if(!$sandboxConsole){
    if($QueueReadOnly){return}
    throw 'Expected an ordinary local console user.'
}
$labBase=Get-LabBase $InstallRoot
Measure-AdmissionStep $Timing imports
if(!('SandboxLab.LaneStore' -as [type])){Add-Type -Path "$PSScriptRoot\LaneStore.cs"}
$store=[SandboxLab.LaneStore]::new($labBase,$identity.UserSid)
$config=Get-RdpConfiguration
Measure-AdmissionStep $Timing queueInit

function Get-TicketIntent($Ticket) {
    $format='channels-v2'
    if($Ticket.TraceQtShortcuts){
        if($Ticket.Requested -cne 'sandbox' -or $Ticket.Channel -cne 'sandbox'){throw 'Invalid guest diagnostic request.'}
        $format='channels-v2-guest-trace'
    }
    if($Ticket.SandboxApproval){
        if($Ticket.Channel -cne 'sandbox' -or $Ticket.TraceQtShortcuts -or
           $Ticket.SandboxApproval -cnotmatch '\A[a-f0-9]{32}\z'){throw 'Invalid sandbox authorization.'}
        $format='channels-approved-'+$Ticket.SandboxApproval
    }
    if($Ticket.ReuseGroup){
        if(![RdpTest.QueueStore]::ValidId($Ticket.ReuseGroup) -or !$Ticket.CompatibleWith($Ticket)){
            throw 'Invalid sandbox reuse request.'
        }
        $format+="-reuse-v1-$($Ticket.ReuseGroup)-$([int]$Ticket.EndReuse)"
    }elseif($Ticket.EndReuse -or $Ticket.ReuseOwner -or $Ticket.ReuseJob){throw 'Missing sandbox reuse group.'}
    if($Ticket.Requested){
        return Get-RdpIntent @($format,$Ticket.Requested,$Ticket.Channel,$Ticket.Project,$Ticket.Suite,
            $Ticket.Snapshot,$Ticket.SessionId,$Ticket.Repeat,$Ticket.VcRuntime,$Ticket.Origin,$Ticket.Portable,
            $Ticket.RequiresHost,$Ticket.Network,$Ticket.Load,$Ticket.PeakMiB,$Ticket.EffectiveLoad)
    }
    Get-RdpIntent @('channels-v1',$Ticket.Channel,$Ticket.Project,$Ticket.Suite,$Ticket.Snapshot,
        $Ticket.SessionId,$Ticket.Repeat,$Ticket.VcRuntime,$Ticket.Origin)
}
function Assert-Ticket($Ticket,[switch]$Historical) {
    if(!$Ticket -or ($Ticket.Origin -ne $identity.Session -and !($Historical -and $Ticket.Channel -ceq 'sandbox')) -or
       $Ticket.Intent -cne (Get-TicketIntent $Ticket) -or
       $Ticket.Snapshot -cnotmatch '\A[0-9a-f]{64}\z' -or ![RdpTest.QueueStore]::ValidId($Ticket.Id)){
        throw 'Unknown, changed or unrelated queue request.'
    }
    Assert-RdpName $Ticket.Project
    Assert-RdpName $Ticket.Suite
}
function Assert-SandboxLogin($Ticket) {
    if($Ticket.OriginLogon -le 0 -or $Ticket.OriginLogon -ne (Get-RdpLogonTime $identity.Session)){
        throw 'Original sandbox console login no longer available.'
    }
}
function Assert-AvailableId($Ticket) {
    $id=$Ticket.Id
    $inbox=Join-Path $config.stateRoot "inbox\$($identity.UserSid)"
    if((Test-Path -LiteralPath "$labBase\$id") -or (Test-Path -LiteralPath "$($config.stateRoot)\jobs\$id") -or
        [RdpTest.QueueStore]::DispatchEvidence("$inbox\$id") -or
        (Get-ChildItem -LiteralPath $inbox -Filter "$id.*" -File -ErrorAction Stop|Select-Object -First 1) -or
        (Test-Path -LiteralPath "$($config.registryRoot)\external.$id.permit.used") -or
        (!$Ticket.SessionId -and (Test-Path -LiteralPath "$($config.registryRoot)\external.$id.permit"))){
        throw 'ID already reserved by an existing dispatch, RDP decision or sandbox.'
    }
}
function Assert-SandboxRequest($Ticket,$VerifiedSuite) {
    Assert-Ticket $Ticket
    if($Ticket.Channel -cne 'sandbox' -or $Ticket.SessionId -or $Ticket.Repeat -notin 1..10){throw 'Invalid sandbox ticket.'}
    # Reuse the plan only inside this invocation. Re-read registration
    # and permission immediately before binding the ticket.
    if($VerifiedSuite){
        $bound=$VerifiedSuite
        Assert-LabRegistration $Ticket $bound $identity.UserSid -ForAdmission
    }else{
        $bound=Resolve-RdpSuite $config $Ticket.Project $Ticket.Suite $identity.UserSid
        $null=Get-LabPackage
    }
    if($bound.Snapshot -cne $Ticket.Snapshot){throw 'Registered snapshot changed.'}
    Assert-LabSuite $bound
    Assert-LabApproval $Ticket $bound $identity.UserSid
    if($Ticket.VcRuntime){$null=Get-RdpLocalPath $Ticket.VcRuntime -Directory}
}
function Start-QueuePump {
    # Called under the short admission lock. An empty pump releases its lock under the same lock.
    $test=$store.TryPump()
    if(!$test){return}
    $test.Dispose()
    $store.Wake($PSScriptRoot)
}
function Invoke-SandboxArchiveTurn([string]$Id){
    $gate=$store.Admission()
    try{
        $last=($store.Pending()|Select-Object -Last 1).Id
        $pump=$store.TryPump()
    }finally{$gate.Dispose()}
    if(!$pump){return [pscustomobject]@{id=$Id;state='blocked';reason='pumpActive';archived=$false}}
    $review=$null
    try{$review=Invoke-SandboxArchive $Id -Commit}
    finally{
        # Close the race with a submission that saw our pump handle.
        $gate=$null
        try{
            $gate=$store.Admission()
            $pump.Dispose()
            $next=($store.Pending()|Select-Object -Last 1).Id
            if($next -and ($review.archived -or $next -cne $last)){Start-QueuePump}
        }finally{if($gate){$gate.Dispose()};$pump.Dispose()}
    }
    $review
}
function Get-SandboxItems($Record,[bool]$Completed) {
    for($i=0;$i -lt $Record.results.Count;$i++){
        $part=$Record.results[$i]
        $guest=$part.guest
        if($Record.jobs[$i] -cne $part.id -or $guest.id -cne $part.id -or
           ![RdpTest.QueueStore]::ValidId($part.id) -or !(Test-IsolatedInteger $guest.exitCode) -or
           ($Completed -and ($guest.exitCode -ne 0 -or
           ![object]::Equals($guest.active,$true) -or ![object]::Equals($guest.offline,$true) -or
           ![object]::Equals($guest.timedOut,$false)))){throw 'Invalid guest outcome.'}
        [pscustomobject]@{id=$part.id;exitCode=$guest.exitCode;elapsedMs=$guest.elapsedMs}
    }
}
function Assert-InterruptedItem($Record) {
    $state=$Record
    Confirm-LabProgress -Historical
    $pending=$Record.inFlight
    if($Record.state -cne 'failed' -or ![object]::Equals($Record.queueMember,$true) -or $Record.archivedAt -or $Record.stopIssued -or
       $Record.releaseEvidence -cne 'verifiedVacant' -or ![object]::Equals($Record.stopVerified,$true) -or
       !(Test-IsolatedInteger $pending.firstReceiptMs) -or $pending.firstReceiptMs -le 0 -or !$pending.started -or
       !(Test-IsolatedInteger $pending.pid) -or $pending.pid -le 0){
        throw 'Unverified interrupted sandbox item.'
    }
}
function Get-SandboxTicketView($Ticket,$Position) {
    $view=[ordered]@{channel='sandbox';id=$Ticket.Id;state=$Ticket.State;position=$Position
        project=$Ticket.Project;suite=$Ticket.Suite;snapshot=$Ticket.Snapshot;repeat=$Ticket.Repeat
        queuedAt=$Ticket.QueuedAt;sequence=$Ticket.Sequence;reason=$Ticket.Reason}
    if($Ticket.ClaimedAt){$view.claimedAt=$Ticket.ClaimedAt}
    if($Ticket.SubmissionMs){$view.submissionMs=$Ticket.SubmissionMs}
    if($Ticket.ReuseGroup){
        $view.reuseGroup=$Ticket.ReuseGroup
        $view.reused=[bool]$Ticket.ReuseOwner
        $view.instanceRequestId=if($Ticket.ReuseOwner){$Ticket.ReuseOwner}else{$Ticket.Id}
        $view.endReuse=$Ticket.EndReuse
        $view.tested=$Ticket.State -ceq 'completed' -or ($Ticket.State -ceq 'running' -and
            [IO.File]::Exists("$labBase\$($Ticket.Id)\tested.json"))
    }
    if($Ticket.TraceQtShortcuts){$view.traceQtShortcuts=$true}
    if($Ticket.CancelRequested){$view.cancellationRequested=$true}
    if($Ticket.SandboxApproval){$view.approvalScope='sandboxSnapshot'}
    if($Ticket.Requested){$view.routing=Get-RouteView $Ticket}
    if($Ticket.State -in 'completed','failed','cancelled'){
        $view.result="$labBase\$($Ticket.Id)\result.json"
        $hasResult=[IO.File]::Exists($view.result)
        if($Ticket.Reason -cin 'sandboxPackageMissing','sandboxPackageUnsupported'){
            if($Ticket.State -cne 'failed' -or $Ticket.ClaimedAt -or (Test-Path -LiteralPath "$labBase\$($Ticket.Id)")){
                throw 'Unexpected sandbox package failure evidence.'
            }
            $view.beforeCreation=$true
        }
        if($Ticket.State -ceq 'failed' -and $Ticket.Reason -ceq 'staleBeforeStart'){
            if($Ticket.ClaimedAt -or $hasResult){throw 'Unexpected stale ticket evidence.'}
            $view.archived=$true
            $view.beforeCreation=$true
        }
        if(!$hasResult){
            if($Ticket.State -eq 'completed' -or $Ticket.Reason -cin 'sandboxLost','previousLogin','previousBoot'){
                throw 'Missing sandbox terminal receipt.'
            }
            $view.result=$null
        }else{
            $record=Read-RdpJson (Get-RdpLocalPath $view.result)
            if($record.lab -cne $Ticket.Id -or $record.backend -cne 'sandbox' -or
               $record.phase -cne 'finished' -or $record.state -cne $Ticket.State -or
               $record.snapshot -cne $Ticket.Snapshot -or $record.ownerSid -cne $identity.UserSid -or
               $record.console -ne $Ticket.Origin -or $record.logon -ne $Ticket.OriginLogon -or
               $record.project -cne $Ticket.Project -or $record.suite -cne $Ticket.Suite -or
               [string]$record.sandboxApproval -cne [string]$Ticket.SandboxApproval -or
               $record.jobs.Count -ne $Ticket.Repeat -or !$record.queueMember){throw 'Sandbox result binding changed.'}
            $view.stopVerified=[object]::Equals($record.stopVerified,$true)
            if($Ticket.ReuseGroup){
                if($Ticket.ReuseOwner -and ($record.reuseOwner -cne $Ticket.ReuseOwner -or
                   $record.jobs[0] -cne $Ticket.ReuseJob)){throw 'Unexpected reuse binding.'}
                $view.reuseEnd=$record.reuse.end
                $view.guestBoot=$record.guest.boot
            }
            if($Ticket.Reason -ceq 'sandboxLost' -or $record.reason -ceq 'sandboxLost'){
                if($Ticket.Reason -cne $record.reason){throw 'Interrupted sandbox reason changed.'}
                Assert-InterruptedItem $record
                $view.releaseEvidence=$record.releaseEvidence
                $view.interruptedItemId=$record.inFlight.id
                $view.notStarted=$record.jobs.Count-$record.results.Count-1
            }
            if($record.archivedAt -or $Ticket.Reason -cin 'previousLogin','previousBoot'){
                if(!$record.archivedAt -or $record.state -cne 'failed' -or $record.reason -cne $Ticket.Reason -or
                    $record.reason -cnotin 'previousLogin','previousBoot' -or
                    $record.releaseEvidence -cnotin 'verifiedVacant','beforeCreation' -or
                    ($record.releaseEvidence -eq 'verifiedVacant' -and !$view.stopVerified)){throw 'Invalid archive outcome.'}
                if($record.releaseEvidence -ceq 'beforeCreation'){
                    Assert-BeforeCreation $record
                    $view.beforeCreation=$true
                }elseif($record.beforeCreation){
                    Assert-BeforeCreation $record -Vacant
                    $proof=Read-RdpJson (Get-RdpLocalPath "$labBase\$($Ticket.Id)\checkpoint.json")
                    if(![object]::Equals($record.beforeCreation,$true) -or $proof.phase -cne 'preparing' -or
                       $proof.lab -cne $Ticket.Id -or $proof.snapshot -cne $Ticket.Snapshot -or
                       $proof.logon -ne $Ticket.OriginLogon -or $proof.ownerSid -cne $identity.UserSid -or
                       ($proof.jobs -join ',') -cne ($record.jobs -join ',')){throw 'Missing pre-creation checkpoint.'}
                    Assert-BeforeCreation $proof
                    $view.beforeCreation=$true
                }
                $view.archived=$true
                $view.archivedAt=$record.archivedAt
                $view.releaseEvidence=$record.releaseEvidence
            }
            $view.inputRemoved=[object]::Equals($record.inputRemoved,$true)
            $view.elapsedMs=$record.elapsedMs
            $view.readyMs=$record.readyMs
            $view.memoryMiB=$record.memoryMiB
            $view.items=@(Get-SandboxItems $record ($Ticket.State -ceq 'completed'))
            if($Ticket.State -ceq 'failed' -and !$Ticket.ReuseOwner -and !$record.stagedMs -and !$record.inFlight -and
               !$record.results.Count -and !$record.archivedAt){$view.beforeCreation=$true}
            if($Ticket.State -ceq 'completed' -and (!$view.stopVerified -or !$view.inputRemoved -or
                $view.items.Count -ne $Ticket.Repeat)){throw 'Sandbox release or results incomplete.'}
        }
    }
    [pscustomobject]$view
}
function Request-ChannelCancellation($Id) {
    $gate=$store.Admission()
    try{
        $ticket=$store.Find($Id)
        Assert-Ticket $ticket
        if($ticket.Channel -eq 'sandbox' -and $ticket.State -in 'queued','preparing','running'){
            Assert-SandboxLogin $ticket
            $store.Cancel($ticket)
            if($ticket.ClaimedAt){
                $dir=Get-RdpLocalPath "$labBase\$Id" -Directory
                if(![IO.File]::Exists("$dir\cancel")){[IO.File]::Open("$dir\cancel",'CreateNew','Write','None').Dispose()}
            }else{Start-QueuePump}
        }
    }finally{$gate.Dispose()}
    if($ticket.Channel -eq 'rdp'){
        if($ticket.State -ne 'dispatching'){throw 'No verified native submission.'}
        return Read-RdpLaneReply $ticket (Invoke-RdpLaneCli @('cancel',$Id))
    }
    Read-ChannelStatus $Id
}
function Read-ChannelStatus([string]$Id,[int]$TimeoutMs=0,[string[]]$Hints=@()) {
    if($TimeoutMs){
        $clock=[Diagnostics.Stopwatch]::StartNew()
        try{$gate=$store.Admission([Math]::Min(5000,$TimeoutMs))}
        catch [TimeoutException]{
            return [pscustomobject]@{id=$Id;state='waiting';reason='admissionBusy';queryTimedOut=$true}
        }
    }else{$gate=$store.Admission()}
    try{
        $ticket=$store.Find($Id)
        Assert-Ticket $ticket -Historical
        if($ticket.Channel -eq 'sandbox'){
            $position=[Array]::IndexOf([string[]]@($store.Pending()|ForEach-Object Id),$Id)+1
            return Get-SandboxTicketView $ticket $position
        }
    }finally{$gate.Dispose()}
    if($TimeoutMs){$TimeoutMs=[int][Math]::Max(1L,$TimeoutMs-$clock.ElapsedMilliseconds)}
    $reply=Read-RdpDispatch $ticket -TimeoutMs $TimeoutMs -Hints $Hints
    if($ticket.Requested){$reply|Add-Member NoteProperty routing (Get-RouteView $ticket) -Force}
    $reply
}
function Find-BoundReply($Ticket,[switch]$PlanOnly) {
    $gate=$store.Admission()
    try{$known=$store.Find($Ticket.Id)}finally{$gate.Dispose()}
    if(!$known){return}
    if(!(Test-SameRequest $Ticket $known)){throw 'ID already bound to another channel or test plan.'}
    if($PlanOnly){
        Assert-Ticket $known -Historical
        return [pscustomobject]@{id=$known.Id;state='bound';channel=$known.Channel;routing=Get-RouteView $known
            nextAction='Use Status with the original ID to read the current receipt.'}
    }
    Read-ChannelStatus $Ticket.Id
}
function Submit-ChannelRequest($Ticket,[switch]$PlanOnly,[ValidateRange(0,600)][int]$BudgetWaitSeconds=0,[hashtable]$Timing) {
    # Resolve retries before polling capacity, inspecting manifests or touching single-use decisions.
    $existing=Find-BoundReply $Ticket -PlanOnly:$PlanOnly
    if($existing){return $existing}
    Measure-AdmissionStep $Timing lookup
    $evidence=@{}
    $plan=Resolve-ChannelPlan $Ticket -PreviewOnly:$PlanOnly -Evidence $evidence -Timing $Timing
    if($PlanOnly -or $plan.state -eq 'blocked'){
        $existing=Find-BoundReply $Ticket -PlanOnly:$PlanOnly
        if($existing){return $existing}
        return $plan
    }
    $start=$null
    try{
        if($Ticket.Channel -eq 'sandbox'){
            Assert-SandboxRequest $Ticket $evidence.suite
        }else{
            # Pin the chosen lane through native registration. Never park an expiring human decision.
            try{$null=Assert-RdpLaneRequest $Ticket}catch{
                # Another client may already have consumed this single-use decision.
                $existing=Find-BoundReply $Ticket
                if($existing){return $existing}
                throw
            }
            # The first real submission after logon may be RDP-only. Reconcile
            # before taking the start lock, never from plan/status or a retry.
            Resolve-PreviousSandbox
            $clock=[Diagnostics.Stopwatch]::StartNew()
            $limit=$BudgetWaitSeconds*1000
            while($true){
                if(!$Ticket.BlockedAt -or $clock.ElapsedMilliseconds -lt $limit){
                    $start=$store.TryStart()
                    $block=if(!$start){'startBusy'}else{
                        $plan.budget=Get-LaneBudget $Ticket (Get-HostSample) (Get-SandboxPeer (Get-SandboxHead))
                        if(!$plan.budget.allowed){$plan.budget.reason}
                    }
                    if(!$block){
                        if(!$Ticket.BlockedAt -or $clock.ElapsedMilliseconds -lt $limit){break}
                        $block='budgetTimeout'
                    }
                }
                if($start){$start.Dispose();$start=$null}
                if(!$Ticket.BlockedAt){
                    $Ticket.BlockedAt=[datetimeoffset]::UtcNow
                    $Ticket.FirstBlock=$block
                }
                $existing=Find-BoundReply $Ticket
                if($existing){return $existing}
                $left=$limit-$clock.ElapsedMilliseconds
                if($Ticket.SessionId -or $left -le 0){
                    $plan.state='deferred'
                    $plan.reason=$block
                    $plan|Add-Member NoteProperty budgetWaitMs $clock.ElapsedMilliseconds
                    return $plan
                }
                # No lock, reservation or native submission while sleeping. A fresh preflight
                # inside Submit-RdpLaneRequest still verifies the original snapshot and grant.
                Start-Sleep -Milliseconds ([math]::Min(3000L,$left))
            }
        }
        # Bind the submitter even for a specified external session. A recycled
        # console number cannot qualify the older RDP turn for light overlap.
        try{$Ticket.OriginLogon=Get-RdpLogonTime $Ticket.Origin}catch{$Ticket.OriginLogon=0}
        if($Ticket.Channel -ceq 'sandbox'){Assert-SandboxLogin $Ticket}
        Measure-AdmissionStep $Timing validation
        $gate=$store.Admission()
        try{
            Measure-AdmissionStep $Timing lockWait
            $known=$store.Find($Ticket.Id)
            if($known){
                if(!(Test-SameRequest $Ticket $known)){throw 'ID already bound to another channel or test plan.'}
            }else{
                Assert-AvailableId $Ticket
                $Ticket.QueuedAt=[datetimeoffset]::UtcNow
                if($Timing -and $Ticket.Channel -eq 'sandbox'){
                    Measure-AdmissionStep $Timing reservation
                    $Timing.parts['toQueue']=$Timing.last
                    $Ticket.SubmissionMs=$Timing.parts
                }
                $Ticket.Sequence=[RdpTest.QueueStore]::NextSequence($Ticket.QueuedAt, [long]($store.Pending()|Select-Object -Last 1).Sequence)
                $Ticket.State=if($Ticket.Channel -eq 'rdp'){'reserved'}else{'queued'}
                $store.Admit($Ticket)
                if($Timing){$writeMs=$Timing.clock.ElapsedMilliseconds-$Timing.last}
                if($Ticket.Channel -eq 'sandbox'){Start-QueuePump}
            }
        }finally{$gate.Dispose()}
        if(!$known -and $Ticket.Channel -eq 'rdp'){
            $reply=Read-RdpDispatch $Ticket -Submit -RequiredMiB $plan.budget.requiredMiB
            $reply|Add-Member NoteProperty routing (Get-RouteView $Ticket) -Force
        }else{$reply=Read-ChannelStatus $Ticket.Id}
        if(!$known -and $Timing -and $Ticket.Channel -eq 'sandbox'){
            $reply|Add-Member NoteProperty ticketWriteMs $writeMs
        }
        $reply|Add-Member NoteProperty budget $plan.budget -Force
        $reply
    }finally{if($start){$start.Dispose()}}
}
