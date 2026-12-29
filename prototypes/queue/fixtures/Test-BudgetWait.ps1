#requires -Version 7.6
# Needs the installed runner for common types. No real queue locks, session creation or native calls.
$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\..\..\src\queue\Channels.ps1"
$store=[pscustomobject]@{attempts=0;handles=[Collections.Generic.List[IO.MemoryStream]]::new()}
$store | Add-Member ScriptMethod TryStart {
    $this.attempts++
    if(!$script:busy){
        $h=[IO.MemoryStream]::new()
        $this.handles.Add($h)
        return $h
    }
}
function Find-BoundReply {return}
function Resolve-ChannelPlan($Ticket) {
    [pscustomobject]@{id=$Ticket.Id;channel='rdp';state='planned';admitted=$false;budget=$null;reason='rdpOnly'}
}
function Assert-RdpLaneRequest {return}
function Get-HostSample {[pscustomobject]@{CpuPercent=100;FreeMiB=65536;CommitFreeMiB=65536}}
function Get-SandboxHead {return}
function Resolve-PreviousSandbox {return}
function Get-SandboxPeer {return 'idle'}
function Invoke-RdpLaneCli {throw 'Unexpected native invocation.'}
function Submit-Blocked([int]$Session,[int]$Seconds) {
    $ticket=[SandboxLab.Ticket]@{Id=[guid]::NewGuid().ToString('N');Channel='rdp';EffectiveLoad='normal';SessionId=$Session}
    $result=Submit-ChannelRequest $ticket -BudgetWaitSeconds $Seconds
    if($result.state -cne 'deferred' -or $result.admitted -or $result.id -cne $ticket.Id -or
        $ticket.FirstBlock -cne $result.reason -or @($store.handles|Where-Object CanRead).Count){
        throw 'Unexpected admission, reason or leaked lock.'
    }
    $result
}
$script:busy=$false
$immediate=Submit-Blocked 0 0
if($store.attempts -ne 1 -or $immediate.reason -cne 'cpuBusy'){throw 'Zero wait must not retry.'}
$external=Submit-Blocked 3 10
if($store.attempts -ne 2 -or $external.reason -cne 'cpuBusy'){throw 'External decision was parked.'}
$timeout=Submit-Blocked 0 1
if($timeout.budgetWaitMs -lt 1000 -or $timeout.reason -cne 'cpuBusy'){throw 'Missing budget deadline.'}
$script:busy=$true
$contended=Submit-Blocked 0 0
if($contended.reason -cne 'startBusy'){throw 'Missing launch contention.'}
'PASS: admission timeout, zero wait, external decision and start contention'
