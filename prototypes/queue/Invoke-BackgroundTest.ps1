#requires -Version 7.6
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Plan','Submit','Status','Queue','Wait','Resume')][string]$Action,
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
    [ValidateRange(0,600)][int]$BudgetWaitSeconds=0,
    [ValidateRange(1,600)][int]$WaitSeconds=30
)
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Channels.ps1"
if($Action -eq 'Plan' -and !$RequestId){$RequestId=[guid]::NewGuid().ToString('N')}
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
            if($t.Channel -ne 'sandbox'){throw 'Use the existing RDP recovery command for RDP jobs.'}
            if($t.State -notin 'completed','failed','cancelled'){Start-QueuePump}
        }finally{$gate.Dispose()}
        Read-ChannelStatus $RequestId
    }
    'Status' {Read-ChannelStatus $RequestId}
    'Wait' {
        $clock=[Diagnostics.Stopwatch]::StartNew()
        do{
            $reply=Read-ChannelStatus $RequestId
            $done=$reply.state -in 'completed','cancelled','failed','needsReview','dispatchUnknown' -or
                ($reply.channel -eq 'rdp' -and $null -ne $reply.exitCode)
            if($done -or $clock.Elapsed.TotalSeconds -ge $WaitSeconds){break}
            Start-Sleep -Milliseconds 450
        }while($true)
        $reply|Add-Member NoteProperty waitExpired (!$done) -Force
        $reply
    }
}
$answer|ConvertTo-Json -Depth 12
