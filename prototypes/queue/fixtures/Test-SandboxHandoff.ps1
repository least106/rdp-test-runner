#requires -Version 7.6
# Exercise the real pump against a disposable ledger. Never run wsb or the native CLI.
$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\SandboxPump.ps1"
$sandbox=[IO.Directory]::CreateTempSubdirectory('sandbox-handoff-')
$labBase=$sandbox.FullName
$store=[SandboxLab.LaneStore]::new($labBase,$identity.UserSid)
function Invoke-RdpLaneCli {throw 'Unexpected RDP request.'}
function Get-LabPackage {throw 'Unexpected sandbox launch.'}
function Get-RdpLaneQueue { [pscustomobject]@{count=0;paused=$false;handoffBlocked=$false} }
function Get-HostSample { [pscustomobject]@{FreeMiB=$script:free;CommitFreeMiB=9999;CpuPercent=0} }
function Resolve-RdpSuite {throw 'Polling attempted to rehash a deployment.'}
function New-Head([long]$Sequence,[string]$State){
    $row=[SandboxLab.Ticket]@{Id=[guid]::NewGuid().ToString('N');Channel='sandbox';Project='demo';Suite='smoke'
        Origin=$identity.Session;Repeat=1;Snapshot='a'*64;Sequence=$Sequence;State=$State;QueuedAt=[datetimeoffset]::UtcNow}
    $row.Intent=Get-TicketIntent $row
    $store.Admit($row)
    $row
}
function Add-VerifiedReceipt($Ticket){
    $key=$Ticket.Id
    $null=[IO.Directory]::CreateDirectory("$labBase\$key")
    [IO.File]::WriteAllText("$labBase\$key\watch.ready",'test')
    $record=@{schema=1;lab=$key;backend='sandbox';ownerSid=$identity.UserSid;console=$Ticket.Origin;logon=$Ticket.OriginLogon
        project=$Ticket.Project;suite=$Ticket.Suite;snapshot=$Ticket.Snapshot;jobs=@('b'*32);phase='finished'
        memoryMiB=2048;state='completed';stagedMs=5;stopVerified=$true;results=@(@{ok=$true})}
    Write-RdpJson "$labBase\$key\result.json" $record
}
try{
    $first=New-Head 1 queued
    $trace=[SandboxLab.Ticket]@{Channel='sandbox';Requested='sandbox';TraceQtShortcuts=$true}
    $enabled=Get-TicketIntent $trace
    $trace.TraceQtShortcuts=$false
    if($enabled -ceq (Get-TicketIntent $trace)){throw 'Tracing was not part of the request identity.'}
    $script:free=1
    if((Reserve-SandboxStart $first) -cne 'physicalMemory' -or $store.Find($first.Id).State -cne 'queued'){
        throw 'Capacity wait consumed a claim.'
    }
    $script:free=9999
    $native=[IO.File]::Open("$labBase\queue\$($identity.UserSid)\native.lock",'Open','ReadWrite','None')
    try {
        if((Reserve-SandboxStart $first) -cne 'startBusy' -or $store.Find($first.Id).State -cne 'queued'){
            throw 'Sandbox started during a pending native submission.'
        }
    }finally{$native.Dispose()}
    if((Reserve-SandboxStart $first) -or $store.Find($first.Id).State -cne 'preparing'){throw 'Missing reservation.'}
    $retired=[Collections.Generic.List[string]]::new()
    # Simulate a pump dying before checkpoint creation, a completed test whose
    # controller died before archive, and a death between terminal write and rename.
    Invoke-SandboxPump ($store.TryPump())
    if($store.Find($first.Id).Reason -cne 'interruptedBeforeClaim' -or $store.Pending().Length){
        throw 'Unclaimed reservation retained.'
    }
    $second=New-Head 3 preparing
    Confirm-SandboxClaim $second
    Add-VerifiedReceipt $second
    # Reopen with a second client after the lab wrote its receipt.
    $store=[SandboxLab.LaneStore]::new($labBase,$identity.UserSid)
    Invoke-SandboxPump ($store.TryPump())
    if($store.Find($second.Id).State -cne 'completed' -or
        [IO.File]::ReadAllText("$labBase\$($second.Id)\handoff.done") -cne $second.Id){throw 'Missing archive acknowledgment.'}
    $third=New-Head 4 preparing
    Confirm-SandboxClaim $third
    Add-VerifiedReceipt $third
    Save-Head $third 'completed' '' $false
    Invoke-SandboxPump ($store.TryPump())
    if($store.Pending().Length -or $store.Find($third.Id).State -cne 'completed'){throw 'Interrupted archive not repaired.'}
    $last=New-Head 5 preparing
    Confirm-SandboxClaim $last
    Invoke-SandboxPump ($store.TryPump())
    if($store.Pending().Length -ne 1 -or $store.Find($last.Id).State -cne 'needsReview'){throw 'Unproven release advanced.'}
    Add-VerifiedReceipt $last
    Invoke-SandboxPump ($store.TryPump())
    if($store.Pending().Length -or $store.Find($last.Id).State -cne 'completed'){throw 'Verified release did not advance.'}
    'PASS sandbox budget, pre-claim interruption, final receipt, archive interruption, unresolved and verified release'
}finally{
    if($sandbox.Parent.FullName -eq [IO.Path]::GetTempPath().TrimEnd('\') -and $sandbox.Name.StartsWith('sandbox-handoff-')){
        $sandbox.Delete($true)
    }
}
