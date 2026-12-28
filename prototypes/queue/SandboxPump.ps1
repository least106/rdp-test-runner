#requires -Version 7.6
# One transient pump per non-empty sandbox FIFO, no process per waiting ticket.
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Channels.ps1"
function Save-Head($Ticket,[string]$State,[string]$Reason,[bool]$Retire){
    if($State -eq 'queued' -and !$Ticket.BlockedAt){
        $Ticket.BlockedAt=[datetimeoffset]::UtcNow
        $Ticket.FirstBlock=$Reason
    }
    $Ticket.State=$State
    $Ticket.Reason=$Reason
    $gate=$store.Admission()
    try{$store.SetHead($Ticket,$Retire)}finally{$gate.Dispose()}
}
function Confirm-Final($Ticket){
    $path="$labBase\$($Ticket.Id)\result.json"
    if(![IO.File]::Exists($path)){return $false}
    $end=Read-RdpJson $path
    if($end.schema -ne 1 -or $end.lab -cne $Ticket.Id -or $end.backend -cne 'sandbox' -or
       $end.ownerSid -ne $identity.UserSid -or $end.console -ne $Ticket.Origin -or
       $end.project -cne $Ticket.Project -or $end.suite -cne $Ticket.Suite -or $end.snapshot -cne $Ticket.Snapshot -or
       $end.jobs.Count -ne $Ticket.Repeat -or $end.phase -cne 'finished' -or $end.memoryMiB -ne 2048 -or
       $end.state -cnotin 'completed','failed','cancelled' -or
       ($end.stagedMs -and ![object]::Equals($end.stopVerified,$true)) -or
       ($end.state -ceq 'completed' -and (!$end.stopVerified -or $end.results.Count -ne $Ticket.Repeat))){
        throw 'Sandbox completion or release not verified. Retaining head.'
    }
    Save-Head $Ticket $end.state $end.reason $true
    $true
}

function Invoke-SandboxPump($pump) {
    if(!$pump){return}
    try{
        while($true){
            $gate=$store.Admission()
            try{
                $head=$store.Pending()|Select-Object -First 1
                if(!$head){
                    $pump.Dispose()
                    $pump=$null
                    return
                }
            }finally{$gate.Dispose()}
            $labPath="$labBase\$($head.Id)"
            try{
                Assert-Ticket $head
                if($head.ClaimedAt){
                    # The previous pump died. LabWatch owns the one recovery attempt. A missing PID
                    # or a briefly empty wsb list is never sufficient evidence to hand off.
                    if(Confirm-Final $head){continue}
                    Save-Head $head 'needsReview' 'Check the original lab and recover by its original ID.' $false
                    return
                }
                if($head.State -in 'failed','cancelled'){
                    Save-Head $head $head.State $head.Reason $true
                    continue
                }
                if($head.State -ne 'queued'){return}
                if(([datetimeoffset]::UtcNow-$head.QueuedAt) -gt [RdpTest.QueueStore]::Timeout){
                    Save-Head $head 'failed' 'queueTimeout' $true
                    continue
                }
                if(Test-Path -LiteralPath $labPath){throw 'Lab ID already exists.'}
                $cli=Join-Path (Get-LabPackage).InstallLocation 'wsb.exe'
                if(@(Get-LabInstances).Count){
                    if($head.Reason -ne 'sandboxOccupied'){Save-Head $head 'queued' 'sandboxOccupied' $false}
                    Start-Sleep -Seconds 3
                    continue
                }
                Assert-SandboxRequest $head
                # Admission samples can age while a ticket waits. Check again just before claiming.
                $start=$store.TryStart()
                $why='startBusy'
                if($start){
                    try{
                        try{
                            $peer=Get-RdpPeer (Get-RdpLaneQueue)
                            $budget=Get-LaneBudget $head (Get-HostSample) $peer
                            $why=if(!$budget.allowed){$budget.reason}
                        }catch{$why='sampleUnavailable'}
                        if(!$why){
                            $head.ClaimedAt=[datetimeoffset]::UtcNow
                            Save-Head $head 'running' '' $false
                        }
                    }finally{$start.Dispose()}
                }
                if($why){
                    if($head.Reason -ne $why){Save-Head $head 'queued' $why $false}
                    Start-Sleep -Seconds 5
                    continue
                }
                $plan=@{Project=$head.Project;Suite=$head.Suite;Snapshot=$head.Snapshot;Repeat=$head.Repeat;LabId=$head.Id;QueueMember=$true}
                if($head.VcRuntime){$plan.VcRuntime=$head.VcRuntime}
                $null=& "$PSScriptRoot\..\sandbox\Invoke-SandboxLab.ps1" @plan
                if(!(Confirm-Final $head)){throw 'No final receipt.'}
            }catch{
                $message=$_.Exception.GetBaseException().Message
                $uncertain=$head.ClaimedAt -and ((Test-Path -LiteralPath $labPath) -or $head.Origin -ne $identity.Session)
                if($uncertain){
                    Save-Head $head 'needsReview' $message $false
                    return
                }
                Save-Head $head 'failed' $message $true
            }
        }
    }finally{if($pump){$pump.Dispose()}}
}

if($MyInvocation.InvocationName -ne '.'){Invoke-SandboxPump ($store.TryPump())}
