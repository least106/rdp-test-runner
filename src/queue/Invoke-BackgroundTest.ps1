#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Plan','Submit','Status','Queue','Wait','Resume','Cancel','CheckSandbox','ArchiveSandbox')][string]$Action,
    [string]$RequestId,
    [ValidateSet('Sandbox','Rdp','Auto')][string]$Channel,
    [switch]$Portable,[switch]$RequiresHost,
    [ValidateSet('any','offline','required')][string]$Network='any',
    [ValidateSet('light','normal','heavy')][string]$Load='normal',
    [ValidateRange(0,1048576)][int]$PeakMiB=0,
    [string]$Project,[string]$Suite,[string]$Snapshot,
    [ValidateRange(1,2147483647)][int]$SessionId,
    [ValidateRange(1,10)][int]$Repeat=1,
    [string]$ReuseGroup,
    [switch]$EndReuse,
    [string]$VcRuntime,
    [switch]$TraceQtShortcuts,
    [switch]$ApprovedOnly,
    [ValidateRange(0,600)][int]$BudgetWaitSeconds=0,
    [ValidateSet('urgent','normal')][string]$UserUrgency,
    [ValidateSet('blocking','background')][string]$Impact,
    [ValidateNotNullOrEmpty()][string]$NeededBy,
    [ValidateSet('started','tested','finished')][string]$Until='finished',
    [ValidateRange(1,86400)][int]$WaitSeconds=30
)
$ErrorActionPreference='Stop'
$submissionTimer=$null
if($Action -eq 'Submit' -and $Channel -in 'Sandbox','Auto'){
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $entered=[datetime]::UtcNow
    $parts=[Collections.Generic.Dictionary[string,long]]::new()
    # Do not count an existing terminal's lifetime as PowerShell startup.
    $argv=[Environment]::GetCommandLineArgs()
    $file=[array]::IndexOf($argv,'-File')
    if($file -gt 0 -and $argv[$file+1] -ieq $PSCommandPath){
        $self=[Diagnostics.Process]::GetCurrentProcess()
        try{$parts['process']=[math]::Max(0L,[long]($entered-$self.StartTime.ToUniversalTime()).TotalMilliseconds)}
        finally{$self.Dispose()}
    }
    $submissionTimer=@{clock=$clock;parts=$parts;last=0L}
}
. "$PSScriptRoot\Channels.ps1" -QueueReadOnly:($Action -eq 'Queue') -Timing $submissionTimer
$hints=@()
if($Until -eq 'tested' -and $Action -ne 'Wait'){throw 'Use tested with a sandbox wait.'}
if(($UserUrgency -and $Action -notin 'Status','Wait') -or (($Impact -or $NeededBy) -and $Action -ne 'Status')){
    throw 'Timing hints are only valid for a status query.'
}
if($UserUrgency){$hints+=@('--user-urgency',$UserUrgency.ToLowerInvariant())}
if($Impact){$hints+=@('--impact',$Impact.ToLowerInvariant())}
if($NeededBy){$hints+=@('--needed-by',$NeededBy)}
if($ApprovedOnly -and ($VcRuntime -or $TraceQtShortcuts)){throw 'Runtime and diagnostics are local-only options.'}
if($PSBoundParameters.ContainsKey('ReuseGroup') -or $EndReuse){
    if($Action -notin 'Plan','Submit' -or $Channel -ne 'Sandbox' -or $Network -ne 'offline' -or
       $Load -ne 'light' -or $Repeat -ne 1 -or $TraceQtShortcuts -or $RequiresHost -or
       ![RdpTest.QueueStore]::ValidId($ReuseGroup)){
        throw 'Reuse requires a fresh group ID (32 lowercase hex), explicit offline light Sandbox and one test per submission.'
    }
}
if($Action -eq 'Plan' -and !$RequestId){$RequestId=[guid]::NewGuid().ToString('N')}
if($TraceQtShortcuts -and ($Action -notin 'Plan','Submit' -or $Channel -ne 'Sandbox')){
    throw 'Use -TraceQtShortcuts only with an explicit sandbox plan or submission.'
}
if($Action -ne 'Queue' -and ($Action -ne 'CheckSandbox' -or $RequestId) -and
   ![RdpTest.QueueStore]::ValidId($RequestId)){throw 'Supply a nonzero 32-digit lowercase request ID.'}
if($Action -notin 'Plan','Submit' -and ($Portable -or $RequiresHost -or $PeakMiB -or $Network -ne 'any' -or $Load -ne 'normal' -or $Channel -or $Project -or $Suite -or $Snapshot -or $SessionId -or $VcRuntime -or $PSBoundParameters.ContainsKey('Repeat'))){
    throw 'Specify the channel and plan only when submitting.'
}
if($BudgetWaitSeconds -and ($Action -ne 'Submit' -or $SessionId -or $Channel -eq 'Sandbox')){
    throw 'BudgetWaitSeconds is only for managed RDP admission or Auto without an external decision.'
}
$answer=switch ($Action) {
    {$_ -in 'Plan','Submit'} {
        if(!$Channel -or $Snapshot -cnotmatch '\A[a-f0-9]{64}\z'){throw 'Specify one channel and exact snapshot.'}
        if(($Channel -eq 'Sandbox' -and $SessionId) -or
           ($Channel -eq 'Rdp' -and ($PSBoundParameters.ContainsKey('Repeat') -or $VcRuntime))){throw 'Incompatible channel parameters.'}
        $ticket=[SandboxLab.Ticket]@{Id=$RequestId;Channel=$Channel.ToLowerInvariant();Project=$Project;Suite=$Suite
            Snapshot=$Snapshot;Origin=$identity.Session;SessionId=$SessionId;Repeat=$Repeat;VcRuntime=$VcRuntime}
        $ticket.Requested=$ticket.Channel
        if($ReuseGroup){$ticket.ReuseGroup=$ReuseGroup;$ticket.EndReuse=$EndReuse.IsPresent}
        $ticket.TraceQtShortcuts=$TraceQtShortcuts.IsPresent
        $ticket.Portable=$Portable.IsPresent
        $ticket.RequiresHost=$RequiresHost.IsPresent
        $ticket.Network=$Network.ToLowerInvariant()
        $ticket.Load=$Load.ToLowerInvariant()
        $ticket.PeakMiB=$PeakMiB
        Assert-RdpName $Project
        Assert-RdpName $Suite
        Submit-ChannelRequest $ticket -BudgetWaitSeconds $BudgetWaitSeconds -PlanOnly:($Action -eq 'Plan') -Timing $submissionTimer
    }
    'Queue' {
        if(!$sandboxConsole){
            [ordered]@{sandbox=@{available=$false;reason='consoleRequired'};rdp=Get-RdpLaneQueue}
            break
        }
        $gate=$store.Admission()
        try{
            $n=0
            $items=@(foreach($t in $store.Pending()){Get-SandboxTicketView $t (++$n)})
        }finally{$gate.Dispose()}
        [ordered]@{sandbox=@{count=$items.Count;items=$items};rdp=Get-RdpLaneQueue}
    }
    'CheckSandbox' {Invoke-SandboxArchive $RequestId}
    'ArchiveSandbox' {Invoke-SandboxArchiveTurn $RequestId}
    'Resume' {
        # Wake the FIFO after loss of the pump. It can never create a second lab for an existing claim.
        $gate=$store.Admission()
        try{
            $t=$store.Find($RequestId)
            Assert-Ticket $t -Historical
            if($t.Channel -eq 'sandbox'){Start-QueuePump}
        }finally{$gate.Dispose()}
        if($t.Channel -eq 'rdp'){Resume-RdpLane $t}else{Read-ChannelStatus $RequestId}
    }
    'Status' {Read-ChannelStatus $RequestId -Hints $hints}
    'Cancel' {Request-ChannelCancellation $RequestId}
    'Wait' {
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $reply=$null
        $done=$false
        do{
            $left=$WaitSeconds*1000-$clock.ElapsedMilliseconds
            if($left -le 0 -and $reply){break}
            $latest=Read-ChannelStatus $RequestId -TimeoutMs ([int][Math]::Clamp($left,1L,15000L)) -Hints $hints
            if($latest.queryTimedOut -and $reply){
                $reply|Add-Member NoteProperty queryTimedOut $true -Force
                break
            }
            $reply=$latest
            if($reply.queryTimedOut){break}
            if($Until -eq 'tested' -and !$reply.reuseGroup){throw 'Only a sandbox reuse group has an interim result.'}
            $done=$reply.state -in 'completed','cancelled','failed','needsReview','dispatchUnknown','notSubmitted' -or
                ($Until -eq 'tested' -and $reply.channel -eq 'sandbox' -and $reply.tested) -or
                ($Until -eq 'started' -and $reply.state -eq 'running' -and ($reply.channel -eq 'sandbox' -or $reply.session -gt 0)) -or
                $reply.recoveryPending -or
                ($reply.channel -eq 'rdp' -and $null -ne $reply.exitCode)
            $left=$WaitSeconds*1000-$clock.ElapsedMilliseconds
            if($done -or $left -le 0){break}
            if($reply.channel -eq 'rdp'){
                Wait-RdpLaneChange $RequestId $left
            }else{Start-Sleep -Milliseconds ([int][Math]::Min(450L,$left))}
        }while($true)
        $reply|Add-Member NoteProperty waitExpired (!$done -or $reply.queryTimedOut) -Force
        $reply
    }
}
$answer|ConvertTo-Json -Depth 12
