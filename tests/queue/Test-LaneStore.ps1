#requires -Version 7.6
# Standalone, offline. All simulated clients share only this run's temporary directory.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$queueSource=Join-Path $PSScriptRoot '..\..\src\queue'
Add-Type -LiteralPath "$queueSource\LaneStore.cs"
$script:checks=0
function Assert-Store([bool]$Ok,[string]$Message) {
    if (!$Ok) {throw $Message}
    $script:checks++
}
function Assert-StoreRefusal([scriptblock]$Action,[string]$Message) {
    try { $null=& $Action } catch {
        if (!$_.Exception.GetBaseException().Message.Contains($Message)) {throw}
        $script:checks++
        return
    }
    throw "Expected refusal: $Message"
}
function New-StoreTicket([string]$Channel,[long]$Sequence) {
    [SandboxLab.Ticket]@{
        Id=[guid]::NewGuid().ToString('N');Channel=$Channel;Project='offline';Suite='check'
        Snapshot='a'*64;Origin=1;Repeat=1;Intent='b'*64;Sequence=$Sequence
        QueuedAt=[datetimeoffset]::UtcNow;State='queued'
    }
}

$parent=[IO.Path]::GetFullPath("$PSScriptRoot\..\..\.deps\sandbox040")
foreach($dir in (Split-Path $parent -Parent),$parent) {
    if ([IO.Directory]::CreateDirectory($dir).Attributes -band [IO.FileAttributes]::ReparsePoint) {throw 'Linked test root.'}
}
$name=[guid]::NewGuid().ToString('N')
$root=(New-Item -ItemType Directory -Path (Join-Path $parent $name)).FullName
$sid='S-1-5-21-100-200-300-1000'
try {
    $store=[SandboxLab.LaneStore]::new($root,$sid)
    $peer=[SandboxLab.LaneStore]::new($root,$sid)
    $other=[SandboxLab.LaneStore]::new($root,'S-1-5-21-100-200-300-1001')
    Assert-StoreRefusal { $store.Find('0'*32) } 'Invalid request ID'
    Assert-StoreRefusal { $store.Find('..\bad') } 'Invalid request ID'
    Assert-StoreRefusal { $store.Find('A'*32) } 'Invalid request ID'
    $first=New-StoreTicket sandbox 10
    $second=New-StoreTicket sandbox 20
    $rdp=New-StoreTicket rdp 5
    $lock=$store.Admission()
    try {
        $blocked=$false
        try { [IO.File]::Open($lock.Name,'Open','ReadWrite','None').Dispose() }
        catch [IO.IOException] { $blocked=($_.Exception.GetBaseException().HResult -band 65535) -eq 32 }
        Assert-Store $blocked 'Admission handle is not exclusive'
        Assert-StoreRefusal { $peer.Admission(25) } 'Queue admission busy'
        $store.Admit($second)
        $store.Admit($first)
        $store.Admit($rdp)
        Assert-Store (($peer.Pending().Id -join ',') -ceq "$($first.Id),$($second.Id)") 'FIFO or RDP lane separation'
        Assert-Store ($peer.Find($rdp.Id).Matches($rdp)) 'External lane binding missing'
        Assert-StoreRefusal { $store.MarkRdpDispatch($rdp,0) } 'already consumed'
        $bound=New-StoreTicket rdp 6
        $bound.State='reserved'
        $store.Admit($bound)
        $stale=$peer.Find($bound.Id)
        $changed=$peer.Find($bound.Id)
        $changed.Snapshot='c'*64
        Assert-StoreRefusal { $peer.MarkRdpDispatch($changed,4096) } 'reservation changed'
        $store.MarkRdpDispatch($bound,4096)
        $attempt=$peer.Find($bound.Id)
        Assert-Store ($attempt.State -ceq 'dispatching' -and $attempt.ClaimedAt -and
            $attempt.StartReserveMiB -eq 4096) 'Missing durable dispatch marker'
        Assert-StoreRefusal { $peer.MarkRdpDispatch($stale,0) } 'already consumed'
        Assert-Store ($null -eq $other.Find($rdp.Id) -and !$other.Pending().Count) 'Cross-account ticket leak'
        Assert-StoreRefusal { $peer.Admit($first) } 'already bound'
        $alias=New-StoreTicket sandbox 30
        $alias.Id=$rdp.Id
        Assert-StoreRefusal { $peer.Admit($alias) } 'already bound'
        $alias.Channel='rdp'
        $alias.Id=$first.Id
        Assert-StoreRefusal { $peer.Admit($alias) } 'already bound'
        Assert-StoreRefusal { $peer.SetHead($second,$true) } 'Not the queue head'
        $changes=@{Intent='c'*64;Snapshot='d'*64;Channel='rdp';SessionId=8;Repeat=2;Origin=2
            Project='other';Suite='other';VcRuntime='other';Sequence=99}
        foreach ($key in $changes.Keys) {
            $copy=$peer.Find($first.Id)
            $copy.$key=$changes[$key]
            Assert-StoreRefusal { $peer.SetHead($copy,$true) } 'Not the queue head'
        }
        Assert-Store ($peer.Pending().Count -eq 2 -and $peer.Find($first.Id).Matches($first)) 'Rejected edit persisted'
        $first.State='running'
        $first.ClaimedAt=[datetimeoffset]::UtcNow
        $store.SetHead($first,$false)
        Assert-Store ($peer.Pending()[0].State -ceq 'running') 'Claim not visible'
        $first.State='completed'
        $store.SetHead($first,$true)
        Assert-Store ($peer.Pending().Count -eq 1 -and $peer.Pending()[0].Matches($second)) 'Wrong next head'
        Assert-Store ($peer.Find($first.Id).State -ceq 'completed') 'Completed ticket lost'
        Assert-StoreRefusal { $peer.Admit($first) } 'already bound'
        Assert-StoreRefusal { $peer.SetHead($first,$true) } 'Not the queue head'
        # The pump must wait until the client finishes replacing the ticket.
        $reader=[powershell]::Create()
        $ready=[Threading.ManualResetEventSlim]::new()
        try {
            $null=$reader.AddScript({
                param($peer,$id,$ready)
                $ErrorActionPreference='Stop'
                $ready.Set()
                $peer.IsCancellationRequested($id)
            }).AddArgument($peer).AddArgument($second.Id).AddArgument($ready)
            $reading=$reader.BeginInvoke()
            Assert-Store ($ready.Wait(5000) -and !$reading.AsyncWaitHandle.WaitOne(200)) 'Reader bypassed admission'
            $store.Cancel($second)
            $second.State='failed'
            $second.Reason='fixture'
            $store.SetHead($second,$true)
            $lock.Dispose()
            $seen=$reader.EndInvoke($reading)
            Assert-Store (!$reader.HadErrors -and $seen.Count -eq 1 -and $seen[0]) 'Cancellation or retirement was lost'
        } finally { $reader.Dispose(); $ready.Dispose() }
        Assert-Store (!$peer.Pending().Count -and $peer.Find($second.Id).Reason -ceq 'fixture') 'Failed ticket history'
    } finally {$lock.Dispose()}

    $launch=$store.TryStart()
    try {
        Assert-Store ($null -ne $launch -and $null -eq $peer.TryStart()) 'Simultaneous admission checks'
        $readLock=$peer.Admission()
        try {Assert-Store ($null -ne $readLock) 'Launch locked the store'}finally{$readLock.Dispose()}
    } finally {$launch.Dispose()}
    $pump=$store.TryPump()
    try {
        Assert-Store ($null -ne $pump -and $null -eq $peer.TryPump()) 'Two pumps acquired one lane'
        $lock=$peer.Admission()
        try { Assert-Store ($null -ne $lock) 'Running pump blocked a new admission' } finally {$lock.Dispose()}
    } finally {$pump.Dispose()}
    $pump=$peer.TryPump()
    try { Assert-Store ($null -ne $pump) 'Pump not released' } finally {$pump.Dispose()}

    # Two independent runspaces race for the same ID. Only a single ticket can survive.
    $race=New-StoreTicket sandbox 40
    $answers=@(1..2 | ForEach-Object -Parallel {
        $client=[SandboxLab.LaneStore]::new($using:root,$using:sid)
        $gate=$client.Admission()
        try {
            $client.Admit($using:race)
            'admitted'
        } catch {
            if (!$_.Exception.GetBaseException().Message.Contains('already bound')) {throw}
            'duplicate'
        } finally {$gate.Dispose()}
    } -ThrottleLimit 2)
    Assert-Store ((($answers|Sort-Object) -join ',') -ceq 'admitted,duplicate') 'Same-ID race'
    Assert-Store ($store.Pending().Count -eq 1 -and $store.Pending()[0].Matches($race)) 'Race changed the queue'
    $lock=$store.Admission()
    try {
        $tie=New-StoreTicket sandbox 40
        $tie.Id='00000000000000000000000000000001'
        $store.Admit($tie)
        Assert-Store ($peer.Pending()[0].Id -ceq $tie.Id) 'Equal sequence ordering is not deterministic'
    } finally {$lock.Dispose()}
    Assert-Store (!@(Get-ChildItem -LiteralPath $root -Recurse -Filter '*.tmp').Count) 'Uncommitted write'
} finally {
    if ((Resolve-Path -LiteralPath $root).Path -ine (Join-Path $parent $name) -or
        (Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) {throw 'Unexpected test directory.'}
    Remove-Item -LiteralPath $root -Recurse -Force
}
# Stub the installed runner. Reading a missing, mismatched or late receipt must never re-submit.
. "$queueSource\RdpLane.ps1"
$script:submits=0
function Submit-RdpLaneRequest($Request){$script:submits++;throw 'Dispatcher stopped.'}
function Get-RdpLaneStatus($Request){Read-RdpLaneReply $Request $script:fixture}
$lost=Read-RdpDispatch $rdp -Submit
Assert-Store ($lost.state -ceq 'dispatchUnknown' -and !$lost.canResubmit -and $lost.reason -match 'stopped') 'Lost submit reply'
$script:fixture=[pscustomobject]@{id=$rdp.Id;state='unknown'}
Assert-Store ((Read-RdpDispatch $rdp).state -ceq 'dispatchUnknown') 'Unknown dispatch'
$script:fixture=[pscustomobject]@{id=$first.Id;state='passed'}
Assert-Store ((Read-RdpDispatch $rdp).state -ceq 'dispatchUnknown') 'Wrong ID'
$script:fixture=[pscustomobject]@{id=$rdp.Id;state='passed';snapshot='f'*64}
Assert-Store ((Read-RdpDispatch $rdp).state -ceq 'dispatchUnknown') 'Wrong snapshot'
$script:fixture=[pscustomobject]@{id=$rdp.Id;state='failed';exitCode=19;managed=$true}
$late=Read-RdpDispatch $rdp
Assert-Store ($late.channel -ceq 'rdp' -and $late.exitCode -eq 19) 'Lost late failure'
Assert-Store ($script:submits -eq 1) 'Duplicate RDP submission'
"PASS: $script:checks offline queue checks"
