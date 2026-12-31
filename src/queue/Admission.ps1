#requires -Version 7.6
# Observe native state outside the admission lock. Never open, release or choose a manual session here.
function Measure-AdmissionStep($Timing,[string]$Name) {
    if(!$Timing){return}
    $now=$Timing.clock.ElapsedMilliseconds
    $Timing.parts[$Name]=$now-$Timing.last
    $Timing.last=$now
}
function Get-HostSample([switch]$Begin,$Window) {
    if(!('SandboxLab.HostBudget' -as [type])){
        $source=if($installed){"$PSScriptRoot\HostBudget.cs"}else{"$PSScriptRoot\..\core\HostBudget.cs"}
        Add-Type -LiteralPath $source
    }
    if($Begin){return [SandboxLab.HostBudget]::BeginSample()}
    if($Window){return $Window.Finish()}
    [SandboxLab.HostBudget]::Sample()
}
function Get-RouteView($Ticket) {
    $view=[ordered]@{requested=$Ticket.Requested;selected=$Ticket.Channel;reason=$Ticket.RouteReason
        load=$Ticket.EffectiveLoad;peakMiB=$Ticket.PeakMiB;network=$Ticket.Network}
    if($Ticket.BlockedAt){
        $until=if($Ticket.Channel -eq 'rdp'){$Ticket.QueuedAt}else{$Ticket.ClaimedAt}
        $view.firstBlock=$Ticket.FirstBlock
        $view.blockedAt=$Ticket.BlockedAt
        if($until -and $until -ge $Ticket.BlockedAt){
            $view.budgetWaitMs=[long]($until-$Ticket.BlockedAt).TotalMilliseconds
        }
    }
    [pscustomobject]$view
}
function Get-SandboxHead {
    $gate=$store.Admission()
    try{$store.Pending()|Select-Object -First 1}finally{$gate.Dispose()}
}
function Get-RdpPeer($Native,[switch]$HoldingSandbox) {
    # Only a matching light request from this entry qualifies for concurrency.
    if($Native.handoffBlocked -or $Native.paused){return 'active'}
    if($Native.count -isnot [int] -and $Native.count -isnot [long]){return 'unknown'}
    if($Native.count -eq 0 -and !$Native.items){return 'idle'}
    if($Native.count -lt 1 -or !$Native.items){return 'unknown'}
    $item=$Native.items[0]
    if(!$item.id -or ![RdpTest.QueueStore]::ValidId($item.id)){return 'unknown'}
    # The queued updater must acquire instance.lock. Only the controller
    # already holding that file may finish its own pre-create check first.
    if($HoldingSandbox -and $Native.items.Count -eq $Native.count -and
       [object]::Equals($Native.paused,$false) -and [object]::Equals($Native.handoffBlocked,$false)){
        $onlyUpdates=$true
        foreach($turn in $Native.items){
            if($turn.mode -cne 'update' -or $turn.state -cne 'queued' -or
               $turn.project -cne 'rdp-test-runner' -or $turn.suite -cne 'update' -or
               ![RdpTest.QueueStore]::ValidId($turn.id)){$onlyUpdates=$false;break}
        }
        if($onlyUpdates){return 'idle'}
    }
    $gate=$store.Admission()
    try{$known=$store.Find($item.id)}finally{$gate.Dispose()}
    if(!$known -or $known.Channel -ne 'rdp' -or $known.Origin -ne $identity.Session -or
       $known.State -cne 'dispatching' -or !$known.ClaimedAt -or $known.OriginLogon -le 0 -or
       $known.OriginLogon -ne (Get-RdpLogonTime $identity.Session) -or
       $known.Project -cne $item.project -or $known.Suite -cne $item.suite -or
       $known.Intent -cne (Get-TicketIntent $known)){return 'unknown'}
    # A queued RDP turn may have sampled capacity before the other lane was
    # reserved. Let it start first, then budget the second launch against it.
    if($item.state -ceq 'running' -and $known.EffectiveLoad -eq 'light' -and $Native.count -eq 1){return 'light'}
    'active'
}
function Resolve-PreviousSandbox {
    $base=$labBase
    $head=Get-SandboxHead
    $id=$head.Id
    $logon=$head.OriginLogon
    if(!$head -and (Test-Path -LiteralPath "$base\owner.json")){
        try{$owner=Read-LabOwner}catch{return}
        if($owner.ownerSid -cne $identity.UserSid -or ![object]::Equals($owner.queueMember,$false)){return}
        $id=$owner.lab
        $logon=$owner.logon
    }
    if($id -and $logon -gt 0 -and $logon -lt (Get-RdpLogonTime $identity.Session)){
        $null=Invoke-SandboxArchiveTurn $id
    }
}
function Get-SandboxPeer($Head) {
    # A standalone lab may own the instance lock before wsb lists a VM.
    if($Head.State -eq 'needsReview'){return 'unknown'}
    if($Head.State -eq 'preparing'){return 'active'}
    try{
        if(!$Head.ClaimedAt -and (Test-Path -LiteralPath "$labBase\owner.json")){return 'unknown'}
        if(!$Head.ClaimedAt -and [IO.File]::Exists("$labBase\instance.lock")){
            [IO.File]::Open("$labBase\instance.lock",'Open','Read','ReadWrite').Dispose()
        }
        $pkg=Get-LabPackage -Optional
        if(!$pkg){
            if($Head.ClaimedAt){return 'unknown'}
            return 'idle'
        }
        $cli=Join-Path $pkg.InstallLocation 'wsb.exe'
        $instances=@(Get-LabInstances)
        if(!$Head.ClaimedAt){
            if($instances.Count){return 'unknown'}
            return 'idle'
        }
        if($Head.State -eq 'running' -and $Head.EffectiveLoad -eq 'light' -and
            $Head.OriginLogon -gt 0 -and $Head.OriginLogon -eq (Get-RdpLogonTime $identity.Session) -and
            $Head.Origin -eq $identity.Session -and $Head.Intent -ceq (Get-TicketIntent $Head) -and
            (Test-LabOwner $instances $Head.Id)){return 'light'}
        'active'
    }catch{'unknown'}
}
function Get-LaneBudget($Ticket,$Sample,[string]$Peer){
    $weight=if($Ticket.EffectiveLoad){$Ticket.EffectiveLoad}else{'normal'}
    Get-StartBudget -Channel $Ticket.Channel -Load $weight -PeakMiB $Ticket.PeakMiB -Sample $Sample -Peer $Peer
}

function Get-EffectiveLoad($Ticket,$Bound,$Requirements) {
    if($Bound.HighLoadApps.Count -or $Ticket.PeakMiB -gt 1280){return 'heavy'}
    # Interaction determines where a test can run. A light external EXE still needs its one-use decision.
    if($Ticket.Load -eq 'light' -and !(Test-OrdinarySuiteExecutable $Bound $Requirements)){return 'normal'}
    $Ticket.Load
}

function Get-NativeQueuePreview {
    # Native "queue" reconciles dead and expired turns. Plan only needs to
    # know if there is a peer. Treat any outstanding turn as busy, including
    # an expired reservation whose retirement the native pump has yet to commit.
    $inbox=Join-Path $config.stateRoot "inbox\$($identity.UserSid)"
    $gate=Enter-RdpLifecycle -QueueOnly -Milliseconds 3000
    try{
        $turns=@([IO.Directory]::EnumerateFiles($inbox,'*.turn.json'))
        [pscustomobject]@{count=$turns.Count;paused=[RdpTest.QueueStore]::Paused($inbox)
            handoffBlocked=$false;items=@();preview=$true}
    }finally{Exit-RdpLifecycle $gate}
}
function Resolve-ChannelPlan($Ticket,[switch]$PreviewOnly,[hashtable]$Evidence,[hashtable]$Timing) {
    $bound=Resolve-RdpSuite $config $Ticket.Project $Ticket.Suite $identity.UserSid
    if($bound.Snapshot -cne $Ticket.Snapshot){throw 'Registered snapshot changed.'}
    Measure-AdmissionStep $Timing snapshot
    $requirements=Get-RdpRequirements $bound
    $eligible=Test-LabSuite $bound $requirements
    $Ticket.EffectiveLoad=Get-EffectiveLoad $Ticket $bound $requirements
    $grant=$null
    if($ApprovedOnly -and $eligible -and $Ticket.Requested -ne 'rdp' -and
        ($Ticket.Requested -eq 'sandbox' -or $Ticket.Portable)){
        $grant=Read-LabApproval $config $Ticket.Project $Ticket.Suite $identity.UserSid $bound
        if(!$grant){
            if($Ticket.Requested -eq 'sandbox' -or $Ticket.Network -eq 'offline' -or $Ticket.Repeat -gt 1){
                return [pscustomobject]@{id=$Ticket.Id;state='blocked';channel='none';reason='sandboxApprovalRequired';admitted=$false}
            }
            $eligible=$false
        }
    }

    Measure-AdmissionStep $Timing eligibility
    $head=Get-SandboxHead
    Measure-AdmissionStep $Timing queueRead
    $window=$null
    $context=[pscustomobject]@{Eligible=$eligible;SandboxAvailable=$false;SandboxBusy=($null -ne $head)
        RdpAvailable=$false;RdpBusy=$false;Warm=$false;PreferRdp=$false;managedState='unchecked';externalSession=$null}
    $rdpOnly=$Ticket.SessionId -or $Ticket.RequiresHost -or $Ticket.Network -eq 'required'
    if(!$rdpOnly -and $eligible -and ($Ticket.Requested -eq 'sandbox' -or
        ($Ticket.Requested -eq 'auto' -and $Ticket.Portable))){
        # Count package/inventory time toward the CPU sample, including when
        # a known pending owner already proves that the sandbox lane is busy.
        $window=Get-HostSample -Begin
        Measure-AdmissionStep $Timing sampleInit
        try{
            $cli=Join-Path (Get-LabPackage).InstallLocation 'wsb.exe'
            Measure-AdmissionStep $Timing package
            $context.SandboxBusy=$context.SandboxBusy -or @(Get-LabInstances).Count -gt 0
            Measure-AdmissionStep $Timing inventory
            $context.SandboxAvailable=$true
        }catch{
            # Only expose a fixed diagnostic. The local exception can contain
            # a path or inventory data. No ticket has been admitted yet.
            if($Ticket.Requested -eq 'sandbox' -or $Ticket.Network -eq 'offline' -or $Ticket.Repeat -gt 1){
                $why=switch -CaseSensitive ($_.Exception.Message) {
                    'sandboxPackageMissing' { 'sandboxPackageMissing' }
                    'sandboxPackageUnsupported' { 'sandboxPackageUnsupported' }
                    default { 'sandboxServiceUnavailable' }
                }
                return [pscustomobject]@{id=$Ticket.Id;state='blocked';channel='none';reason=$why;admitted=$false}
            }
        }
    }
    $native=if($PreviewOnly){Get-NativeQueuePreview}else{Get-RdpLaneQueue -ForBudget}
    $context.RdpBusy=[bool]($native.count -or $native.paused -or $native.handoffBlocked)
    Measure-AdmissionStep $Timing native
    $sample=Get-HostSample -Window $window
    Measure-AdmissionStep $Timing sample
    if($Ticket.Requested -in 'rdp','auto' -and !$Ticket.SessionId -and $Ticket.Network -ne 'offline' -and $Ticket.Repeat -eq 1){
        $inspect=Invoke-RdpLaneCli @('inspect','--project',$Ticket.Project,'--suite',$Ticket.Suite)
        $desktop=Invoke-RdpLaneCli @('desktop')
        $context.managedState=$desktop.lifecycle
        if($desktop.lifecycle -eq 'external'){$context.externalSession=$desktop.childSessionId}
        $context.Warm=[bool]($desktop.managed -and $desktop.lifecycle -eq 'managed')
        $context.RdpAvailable=[bool](($desktop.managed -or $desktop.canCreate -or $desktop.canReconnect) -and
            $inspect.project -ceq $Ticket.Project -and $inspect.suite -ceq $Ticket.Suite -and
            $inspect.snapshot -ceq $Ticket.Snapshot -and $inspect.recommendedMode -ceq 'auto' -and
            [object]::Equals($inspect.autoApproval.approved,$true))
        $sb=Get-StartBudget sandbox $Ticket.EffectiveLoad $Ticket.PeakMiB $sample idle
        $rd=Get-StartBudget rdp $Ticket.EffectiveLoad $Ticket.PeakMiB $sample idle
        $context.PreferRdp=(!$sb.allowed -and $rd.allowed)
    }
    $route=Select-TestLane $Ticket $context
    $reviewRequired=$false
    if($route.channel -eq 'rdp' -and $Ticket.SessionId){
        # A resource estimate is useful only for a destination the external
        # preflight would accept. Do not read or consume a permit during plan.
        try {
            $null=Get-RdpExternalSession $config $identity $Ticket.SessionId
            $context.managedState='external'
            $context.externalSession=$Ticket.SessionId
            $spec=Get-RdpExternalSuite $config $identity $Ticket.Project $Ticket.Suite $bound $requirements
            $reviewRequired=[bool]$spec.review
            $context.RdpAvailable=$true
        } catch {
            $route.channel='none'
            $route.reason=switch ($_.Exception.Message) {
                'External session unavailable.' { 'externalSessionUnavailable' }
                'External suite unsupported.' { 'unsupportedSuite' }
                default { throw }
            }
        }
    }
    if($route.channel -eq 'rdp' -and !$Ticket.SessionId -and !$context.RdpAvailable){
        $route.channel='none'
        $route.reason='managedRdpUnavailable'
    }
    if($route.channel -eq 'none'){
        return [pscustomobject]@{id=$Ticket.Id;state='blocked';channel='none';reason=$route.reason;context=$context;admitted=$false}
    }
    $Ticket.Channel=$route.channel
    if($Ticket.Channel -eq 'sandbox' -and $null -ne $Evidence){$Evidence.suite=$bound}
    if($ApprovedOnly -and $Ticket.Channel -eq 'sandbox'){
        if(!$grant){throw 'Sandbox approval missing or changed.'}
        $Ticket.SandboxApproval=$grant.grantId
        $Ticket.VcRuntime=$grant.runtime
    }
    $Ticket.RouteReason=$route.reason
    $Ticket.Intent=Get-TicketIntent $Ticket
    $peer=if($Ticket.Channel -eq 'rdp'){Get-SandboxPeer $head}
        elseif($PreviewOnly -and $context.RdpBusy){'active'}else{Get-RdpPeer $native}
    $budget=Get-LaneBudget $Ticket $sample $peer
    Measure-AdmissionStep $Timing routing
    $answer=[pscustomobject]@{id=$Ticket.Id;state='planned';admitted=$false;channel=$Ticket.Channel;reason=$route.reason
        routing=(Get-RouteView $Ticket);context=$context;budget=$budget;requiresExternalDecision=($Ticket.SessionId -gt 0)
        scriptReviewRequired=$reviewRequired}
    if($Ticket.PSObject.Properties['ReuseGroup'] -and $Ticket.ReuseGroup){
        $answer|Add-Member NoteProperty reuseGroup $Ticket.ReuseGroup
    }
    $answer
}

function Test-SameRequest($Ticket,$Known) {
    # Re-evaluating a duplicate could silently move it after the other lane becomes idle.
    if($Known.Channel -ceq 'sandbox'){$Ticket.Origin=$Known.Origin}
    if(!$Known.Requested){
        if($Ticket.Requested -ne $Known.Channel -or $Ticket.Network -ne 'any' -or $Ticket.Load -ne 'normal' -or
           $Ticket.Portable -or $Ticket.RequiresHost -or $Ticket.PeakMiB){return $false}
        $Ticket.Requested=$null
    }
    $Ticket.Channel=$Known.Channel
    if($ApprovedOnly -and $Known.Channel -eq 'sandbox'){
        if(!$Known.SandboxApproval){return $false}
        $Ticket.SandboxApproval=$Known.SandboxApproval
        $Ticket.VcRuntime=$Known.VcRuntime
    }
    $Ticket.EffectiveLoad=$Known.EffectiveLoad
    $Ticket.Intent=Get-TicketIntent $Ticket
    $Ticket.Matches($Known)
}
