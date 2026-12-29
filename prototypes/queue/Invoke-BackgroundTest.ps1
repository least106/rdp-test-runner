#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Plan','Submit','Status','Queue','Wait','Resume','Cancel')][string]$Action,
    [string]$RequestId,
    [ValidateSet('Sandbox','Rdp','Auto')][string]$Channel,
    [switch]$Portable,[switch]$RequiresHost,
    [ValidateSet('any','offline','required')][string]$Network='any',
    [ValidateSet('light','normal','heavy')][string]$Load='normal',
    [ValidateRange(0,1048576)][int]$PeakMiB=0,
    [string]$Project,[string]$Suite,[string]$Snapshot,
    [ValidateRange(1,2147483647)][int]$SessionId,
    [ValidateRange(1,10)][int]$Repeat=1,
    [string]$VcRuntime,
    [switch]$TraceQtShortcuts,
    [switch]$ApprovedOnly,
    [ValidateRange(0,600)][int]$BudgetWaitSeconds=0,
    [ValidateSet('started','finished')][string]$Until='finished',
    [ValidateRange(1,86400)][int]$WaitSeconds=30
)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Channels.ps1"
if($ApprovedOnly -and ($VcRuntime -or $TraceQtShortcuts)){throw 'Runtime and diagnostics are local-only options.'}
if($Action -eq 'Plan' -and !$RequestId){$RequestId=[guid]::NewGuid().ToString('N')}
if($TraceQtShortcuts -and ($Action -notin 'Plan','Submit' -or $Channel -ne 'Sandbox')){
    throw 'Use -TraceQtShortcuts only with an explicit sandbox plan or submission.'
}
if($Action -ne 'Queue' -and ![RdpTest.QueueStore]::ValidId($RequestId)){throw 'Supply a nonzero 32-digit lowercase request ID.'}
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
        $ticket.TraceQtShortcuts=$TraceQtShortcuts.IsPresent
        $ticket.Portable=$Portable.IsPresent
        $ticket.RequiresHost=$RequiresHost.IsPresent
        $ticket.Network=$Network.ToLowerInvariant()
        $ticket.Load=$Load.ToLowerInvariant()
        $ticket.PeakMiB=$PeakMiB
        Assert-RdpName $Project
        Assert-RdpName $Suite
        Submit-ChannelRequest $ticket -BudgetWaitSeconds $BudgetWaitSeconds -PlanOnly:($Action -eq 'Plan')
    }
    'Queue' {
        $gate=$store.Admission()
        try{
            $n=0
            $items=@(foreach($t in $store.Pending()){Get-SandboxTicketView $t (++$n)})
        }finally{$gate.Dispose()}
        [ordered]@{sandbox=@{count=$items.Count;items=$items};rdp=Get-RdpLaneQueue}
    }
    'Resume' {
        # Wake the FIFO after loss of the pump. It can never create a second lab for an existing claim.
        $gate=$store.Admission()
        try{
            $t=$store.Find($RequestId)
            Assert-Ticket $t
            if($t.Channel -eq 'sandbox'){Start-QueuePump}
        }finally{$gate.Dispose()}
        if($t.Channel -eq 'rdp'){Resume-RdpLane $t}else{Read-ChannelStatus $RequestId}
    }
    'Status' {Read-ChannelStatus $RequestId}
    'Cancel' {Request-ChannelCancellation $RequestId}
    'Wait' {
        $clock=[Diagnostics.Stopwatch]::StartNew()
        $reply=$null
        $done=$false
        do{
            $left=$WaitSeconds*1000-$clock.ElapsedMilliseconds
            if($left -le 0 -and $reply){break}
            $latest=Read-ChannelStatus $RequestId -TimeoutMs ([int][Math]::Clamp($left,1L,15000L))
            if($latest.queryTimedOut -and $reply){
                $reply|Add-Member NoteProperty queryTimedOut $true -Force
                break
            }
            $reply=$latest
            if($reply.queryTimedOut){break}
            $done=$reply.state -in 'completed','cancelled','failed','needsReview','dispatchUnknown','notSubmitted' -or
                ($Until -eq 'started' -and $reply.state -eq 'running' -and ($reply.channel -eq 'sandbox' -or $reply.session -gt 0)) -or
                $reply.recoveryPending -or
                ($reply.channel -eq 'rdp' -and $null -ne $reply.exitCode)
            $left=$WaitSeconds*1000-$clock.ElapsedMilliseconds
            if($done -or $left -le 0){break}
            Start-Sleep -Milliseconds ([int][Math]::Min(450L,$left))
        }while($true)
        $reply|Add-Member NoteProperty waitExpired (!$done -or $reply.queryTimedOut) -Force
        $reply
    }
}
$answer|ConvertTo-Json -Depth 12
