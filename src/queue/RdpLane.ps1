#requires -Version 7.6
# Adapter for the installed runner. Only that runner owns RDP tickets and permissions.
function Invoke-RdpLaneCli([string[]]$Tokens,[int]$TimeoutMs=0) {
    if($TimeoutMs -le 0){
        $TimeoutMs=if($Tokens[0] -in 'run','submitexternal'){120000}
            elseif($Tokens[0] -in 'queue','status'){15000}else{60000}
    }
    $info=[Diagnostics.ProcessStartInfo]::new($shell)
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $info.RedirectStandardOutput=$info.RedirectStandardError=$true
    $info.StandardOutputEncoding=$info.StandardErrorEncoding=[Text.Encoding]::UTF8
    $launch=@('-NoProfile','-NonInteractive','-File')
    if($Tokens[0] -in 'run','submitexternal'){
        $slot=[array]::IndexOf($Tokens,'--request-id')
        if($slot -lt 1){throw 'Missing native request ID.'}
        $store.PrepareNative($Tokens[$slot+1])
        $launch+=@("$PSScriptRoot\Invoke-NativeHandoff.ps1",$InstallRoot)
    }else{$launch+="$InstallRoot\rdp-test.ps1"}
    foreach($token in $launch+$Tokens){
        $info.ArgumentList.Add($token)
    }
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $child=[Diagnostics.Process]::Start($info)
    try {
        $out=$child.StandardOutput.ReadToEndAsync()
        $err=$child.StandardError.ReadToEndAsync()
        # A descendant can keep the output pipe open after the CLI exits. Bound both
        # waits on the same clock. Never kill a submitted process or its descendants.
        if(!$child.WaitForExit([int][Math]::Max(0L,$TimeoutMs-$clock.ElapsedMilliseconds)) -or
           ![Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($out,$err),
                [int][Math]::Max(0L,$TimeoutMs-$clock.ElapsedMilliseconds))){
            throw [TimeoutException]::new("RDP $($Tokens[0]) exceeded ${TimeoutMs}ms.")
        }
        if([string]::IsNullOrWhiteSpace($out.Result)){
            throw "RDP $($Tokens[0]) failed ($($child.ExitCode)). $($err.Result.Trim())"
        }
        $reply=ConvertFrom-Json -InputObject $out.Result -DateKind String -NoEnumerate -ErrorAction Stop
        # A nonzero test result is still a valid status. Never turn a CLI error into a retry.
        if ($reply -isnot [pscustomobject] -or ($child.ExitCode -ne 0 -and
            (!$reply.PSObject.Properties['exitCode'] -or $reply.exitCode -ne $child.ExitCode))) {
            throw "Unexpected RDP $($Tokens[0]) response ($($child.ExitCode))."
        }
        $reply
    } finally { $child.Dispose() }
}

function Assert-RdpLaneBinding($Request) {
    if($Request.channel -cne 'rdp' -or $Request.id -isnot [string] -or ![RdpTest.QueueStore]::ValidId($Request.id) -or
       $Request.project -isnot [string] -or $Request.suite -isnot [string] -or
       $Request.snapshot -isnot [string] -or $Request.snapshot -cnotmatch '\A[a-f0-9]{64}\z' -or
       ($Request.sessionId -isnot [int] -and $Request.sessionId -isnot [long]) -or
       $Request.sessionId -lt 0 -or $Request.sessionId -gt [int]::MaxValue){throw 'Invalid RDP request binding.'}
    Assert-RdpName $Request.project
    Assert-RdpName $Request.suite
}

function Assert-RdpLaneRequest($Request) {
    Assert-RdpLaneBinding $Request
    if($Request.sessionId -gt 0){
        $check=Invoke-RdpLaneCli @('preview',$Request.id)
        if($check.id -cne $Request.id -or $check.session -ne $Request.sessionId -or
           ![object]::Equals($check.managed,$false) -or ![object]::Equals($check.canSubmit,$true) -or
           $check.phase -cne 'authorized' -or [DateTimeOffset]::Parse($check.expiresAt) -le [DateTimeOffset]::UtcNow){
            throw 'A matching, unused external RDP decision is required.'
        }
    }else{
        $check=Invoke-RdpLaneCli @('inspect','--project',$Request.project,'--suite',$Request.suite)
        if($check.recommendedMode -cne 'auto' -or ![object]::Equals($check.autoApproval.approved,$true) -or
           $check.requirements.requiresInteraction -or $check.requirements.requiresAdministrator -or $check.requirements.uiAccess){
            throw 'Managed RDP requires an approved, ordinary unattended suite.'
        }
    }
    if($check.project -cne $Request.project -or $check.suite -cne $Request.suite -or $check.snapshot -cne $Request.snapshot){
        throw 'RDP preflight binding changed.'
    }
    $check
}

function Get-RdpLaneManifest($Request) {
    # Registration always uses a fresh directory. Native --project FILE hashes this
    # exact directory against the registration it resolves inside the child process.
    $config=Get-RdpConfiguration
    $record=Read-RdpJson (Join-Path $config.registryRoot "$($Request.project).json")
    $root=Get-RdpLocalPath $record.snapshotRoot -Directory
    if($record.project -cne $Request.project -or $record.snapshot -cne $Request.snapshot -or
       [IO.Path]::GetDirectoryName($root) -ine [IO.Path]::GetFullPath($config.snapshotRoot).TrimEnd('\') -or
       ![RdpTest.QueueStore]::ValidId([IO.Path]::GetFileName($root)) -or
       [IO.Path]::GetFileName($record.manifest) -cne $record.manifest -or
       (Get-RdpSnapshotId $root) -cne $Request.snapshot){throw 'RDP registration changed before submission.'}
    Get-RdpLocalPath (Join-Path $root $record.manifest)
}

function Read-RdpLaneReply($Request,$Reply) {
    # There can be a short interval between dispatch and worker startup with only the ID.
    if($Reply.id -cne $Request.id -or !$Reply.state){throw 'RDP reply identity mismatch.'}
    foreach($key in 'project','suite','snapshot'){
        if($Reply.PSObject.Properties[$key] -and $Reply.$key -cne $Request.$key){throw "RDP reply $key mismatch."}
    }
    if($Reply.PSObject.Properties['managed'] -and ![object]::Equals($Reply.managed,($Request.sessionId -eq 0))){
        throw 'RDP ownership mismatch.'
    }
    if($Request.sessionId -gt 0 -and $Reply.PSObject.Properties['session'] -and $null -ne $Reply.session -and
       $Reply.session -ne $Request.sessionId){throw 'RDP session mismatch.'}
    $Reply
}

function Submit-RdpLaneRequest($Request,[int]$RequiredMiB) {
    $null=Assert-RdpLaneRequest $Request
    if($Request.sessionId -gt 0){
        $tokens=@('submitexternal','--project',$Request.project,'--suite',$Request.suite,
            '--session',[string]$Request.sessionId,'--snapshot',$Request.snapshot,'--request-id',$Request.id)
    }else{
        $manifest=Get-RdpLaneManifest $Request
        $tokens=@('run','--project',$manifest,'--suite',$Request.suite,'--approval','auto',
            '--desktop','managed','--request-id',$Request.id,'--wait','0')
    }
    $reserve=0
    if($Request.EffectiveLoad -and (Get-Command Test-RdpStartCapacity -CommandType Function -ErrorAction SilentlyContinue)){
        # Preserve the admitted peer allowance through native queueing.
        $reserve=$RequiredMiB
        if($reserve -lt 2561){throw 'Missing dispatch reserve.'}
        $tokens+=@('--start-reserve-mib',[string]$reserve)
    }
    $gate=$store.Admission()
    try{
        Assert-AvailableId $Request
        $store.MarkRdpDispatch($Request,$reserve)
    }finally{$gate.Dispose()}
    Read-RdpLaneReply $Request (Invoke-RdpLaneCli $tokens)
}

function Wait-RdpLaneChange([string]$Id,[long]$Left) {
    # Notification is only a wake-up hint. Cap the sleep even if a rename
    # raced the subscription, and leave time for a final bounded status read.
    $ms=[int][math]::Min(5000L,[math]::Max(1L,$Left-1200L))
    if($Left -le 1200){Start-Sleep -Milliseconds ([int]$Left);return}
    $dir=Join-Path $config.stateRoot "jobs\$Id"
    $filter='*.json'
    if(![IO.Directory]::Exists($dir)){
        $dir=Join-Path $config.stateRoot "inbox\$($identity.UserSid)"
        $filter="$Id.*"
    }
    $watch=$null
    try{
        $watch=[IO.FileSystemWatcher]::new($dir,$filter)
        $null=$watch.WaitForChanged([IO.WatcherChangeTypes]'Renamed,Created,Deleted',$ms)
    }catch [IO.IOException],[ArgumentException],[UnauthorizedAccessException]{
        Start-Sleep -Milliseconds ([math]::Min(500,$ms))
    }finally{if($watch){$watch.Dispose()}}
}

function Get-RdpLaneStatus($Request,[int]$TimeoutMs=0,[string[]]$Hints=@()) {
    Assert-RdpLaneBinding $Request
    Read-RdpLaneReply $Request (Invoke-RdpLaneCli (@('status',$Request.id)+$Hints) -TimeoutMs $TimeoutMs)
}

function Read-RdpReservation($Ticket,[string]$Reason='submissionInterrupted',[int]$TimeoutMs=0) {
    # Only the caller owning the start lock can claim an unconsumed reservation.
    $gate=if($TimeoutMs){$store.Admission([Math]::Min(5000,$TimeoutMs))}else{$store.Admission()}
    try{$saved=$store.Find($Ticket.Id)}finally{$gate.Dispose()}
    if(!$Ticket.Matches($saved) -or $saved.Sequence -ne $Ticket.Sequence){throw 'RDP binding changed.'}
    if($saved.State -cne 'reserved' -or $saved.ClaimedAt){return}
    Assert-AvailableId $saved
    $managed=$saved.SessionId -eq 0
    $canResume=$false
    if($managed){
        $age=[datetimeoffset]::UtcNow-$saved.QueuedAt
        $logon=try{Get-RdpLogonTime $identity.Session}catch{0}
        if($age -lt [timespan]::Zero -or $age -ge [RdpTest.QueueStore]::Timeout){$Reason='reservationExpired'}
        elseif($saved.Origin -ne $identity.Session -or $saved.OriginLogon -le 0 -or
            $saved.OriginLogon -ne $logon){$Reason='originLogonChanged'}
        else{$canResume=$true}
    }
    [pscustomobject]@{id=$saved.Id;channel='rdp';state='notSubmitted';dispatched=$false;admitted=$false
        reason=$Reason;canResubmit=$false;canResume=$canResume
        nextAction=if($canResume){'Resume the original ID to complete admission.'}
            elseif($managed){'Review the project and submit a new request if still needed.'}
            else{'Obtain a fresh external decision with a new ID.'}}
}

# A bound request can outlive a caller that never received the native submit reply.
# Only a durable, unconsumed reservation proves that submission never began.
function Read-RdpDispatch($Ticket,[switch]$Submit,[int]$TimeoutMs=0,[int]$RequiredMiB=0,[string[]]$Hints=@()) {
    try {
        if(!$Submit -and $Ticket.State -ceq 'reserved'){
            $start=$store.TryStart()
            if(!$start){return [pscustomobject]@{id=$Ticket.Id;channel='rdp';state='preparing';canResubmit=$false}}
            try{$reservation=Read-RdpReservation $Ticket -TimeoutMs $TimeoutMs}finally{$start.Dispose()}
            if($reservation){return $reservation}
        }
        if($Submit){
            try{$answer=Submit-RdpLaneRequest $Ticket -RequiredMiB $RequiredMiB}
            catch{
                if($Ticket.State -ceq 'reserved'){
                    $reservation=Read-RdpReservation $Ticket $_.Exception.GetBaseException().Message
                    if($reservation){return $reservation}
                }
                throw
            }
        }else{$answer=Get-RdpLaneStatus $Ticket -TimeoutMs $TimeoutMs -Hints $Hints}
        if($answer.state -eq 'unknown'){throw 'No authoritative RDP receipt for this request.'}
        $answer|Add-Member NoteProperty channel 'rdp' -Force
        $answer
    } catch {
        $expired=!$Submit -and $_.Exception.GetBaseException() -is [TimeoutException]
        [pscustomobject]@{id=$Ticket.Id;channel='rdp';state=$(if($expired){'waiting'}else{'dispatchUnknown'});canResubmit=$false
            queryTimedOut=$expired
            reason=$_.Exception.GetBaseException().Message;nextAction='Check Status by original ID. Do not resubmit.'}
    }
}

function Get-RdpLaneQueue([switch]$ForBudget) {
    if(!$ForBudget){return Invoke-RdpLaneCli @('queue')}
    # Admission only consumes the live control view. Use the native reader
    # already loaded by Channels, never estimates or a cached preflight.
    $current=Get-RdpConfiguration
    if($current.stateRoot -ine $config.stateRoot -or $current.submitterSids -notcontains $identity.UserSid){
        throw 'Runner inbox changed.'
    }
    $inbox=Join-Path $current.stateRoot "inbox\$($identity.UserSid)"
    $gate=Enter-RdpLifecycle -QueueOnly -Milliseconds 3000
    try{
        $turns=@(Get-RdpTurns $current $identity $inbox)
        Get-RdpQueueControl $inbox $turns
    }finally{Exit-RdpLifecycle $gate}
}

function Resume-RdpLaneCoordinator($Ticket,$Status) {
    # Never call run to recover a queued job. Recheck the original native turn while
    # holding its lifecycle gate so retirement cannot turn a retry into a new run.
    $check=Assert-RdpLaneRequest $Ticket
    $inbox=Join-Path $config.stateRoot "inbox\$($identity.UserSid)"
    $gate=Enter-RdpLifecycle -Milliseconds 5000
    try{
        $turns=@(Get-RdpTurns $config $identity $inbox)
        $current=@($turns | Where-Object id -CEQ $Ticket.Id)
        if(!$current.Count -or !$current[0].queueTicket.RecoveryPending){return}
        $turn=$current[0]
        $run=$turn.request
        if($current.Count -ne 1 -or $turn.sequence -ne $Status.sequence -or $turn.kind -cne 'run' -or
           $turn.originSessionId -ne $identity.Session -or $turn.submitterSid -cne $identity.UserSid -or
           $run.project -cne $Ticket.Project -or $run.suite -cne $Ticket.Suite -or $run.snapshot -cne $Ticket.Snapshot -or
           $run.approvalId -cne $check.autoApproval.grantId -or $run.allowCurrent -or
           [int]$run.startReserveMiB -ne $Ticket.StartReserveMiB -or @($run.overrides.psobject.Properties).Count -or
           !(Test-RdpRecovery $turn $identity $config $inbox)){throw 'Cannot verify the original managed RDP turn.'}
        $null=Resume-RdpCoordinator $config $identity $inbox $turns -Id $Ticket.Id
    }finally{Exit-RdpLifecycle $gate}
}

function Resume-RdpLane($Ticket) {
    $status=Read-RdpDispatch $Ticket
    if($Ticket.SessionId){return $status}
    $new=$status.state -ceq 'notSubmitted' -and $status.canResume -and $Ticket.State -ceq 'reserved'
    if(!$new -and !($status.state -ceq 'queued' -and $status.mode -ceq 'run' -and
        [object]::Equals($status.recoveryPending,$true) -and [object]::Equals($status.dispatched,$false) -and
        $status.project -ceq $Ticket.Project -and $status.suite -ceq $Ticket.Suite -and
        $status.snapshot -ceq $Ticket.Snapshot -and $status.sequence -gt 0)){return $status}

    $start=$store.TryStart()
    if(!$start){$status|Add-Member NoteProperty resumeDeferred 'startBusy';return $status}
    try{
        $budget=Get-LaneBudget $Ticket (Get-HostSample) (Get-SandboxPeer (Get-SandboxHead))
        if(!$budget.allowed){$status|Add-Member NoteProperty resumeDeferred $budget.reason;return $status}
        if($new){
            $reservation=Read-RdpReservation $Ticket
            if($reservation.canResume){return Read-RdpDispatch $Ticket -Submit -RequiredMiB $budget.requiredMiB}
            if($reservation){return $reservation}
        }else{Resume-RdpLaneCoordinator $Ticket $status}
    }finally{$start.Dispose()}
    Read-ChannelStatus $Ticket.Id
}
