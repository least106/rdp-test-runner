#requires -Version 7.6
# Pure policy. Availability never substitutes for a permission or an explicit target.
function Select-TestLane($Request,$Context) {
    $mode=$Request.Channel
    $guest=$Context.Eligible -and $Context.SandboxAvailable -and !$Request.RequiresHost -and
        !$Request.SessionId -and $Request.Network -ne 'required' -and $Request.PeakMiB -le 1280
    $rdp=$Request.Network -ne 'offline' -and $Request.Repeat -eq 1
    $target='none'
    $reason='noCompatibleLane'
    if($mode -eq 'sandbox'){
        if($guest){$target='sandbox';$reason='explicitChannel'}else{$reason='incompatibleSandbox'}
    }elseif($mode -eq 'rdp' -or $Request.SessionId){
        if($rdp){
            $target='rdp'
            $reason=if($Request.SessionId){'explicitSession'}else{'explicitChannel'}
        }else{$reason='incompatibleRdp'}
    }elseif($mode -eq 'auto'){
        # A portable declaration applies to this reviewed request only.
        $guest=$guest -and $Request.Portable
        $rdp=$rdp -and $Context.RdpAvailable
        if($guest -and $rdp){
            if(!$Context.RdpBusy -and ($Context.Warm -or $Context.SandboxBusy -or
                ($Context.PSObject.Properties['PreferRdp'] -and $Context.PreferRdp))){
                $target='rdp'
                $reason=if($Context.Warm){'reuseManaged'}elseif($Context.SandboxBusy){'sandboxBusy'}else{'memoryBudget'}
            }else{
                $target='sandbox'
                $reason=if($Context.RdpBusy){'rdpBusy'}else{'portableOffline'}
            }
        }elseif($guest){
            $target='sandbox'
            $reason=if($Request.Network -eq 'offline'){'offlineRequired'}elseif($Request.Repeat -gt 1){'repeatBatch'}else{'rdpUnavailable'}
        }elseif($rdp){
            $target='rdp'
            $reason=if($Request.Network -eq 'required'){'networkRequired'}elseif($Request.RequiresHost){'hostRequired'}elseif($Request.PeakMiB -gt 1280){'guestMemoryLimit'}else{'rdpOnly'}
        }elseif($Request.Network -eq 'offline'){$reason='offlineUnavailable'}
    }
    [pscustomobject]@{channel=$target;reason=$reason}
}

function Get-StartBudget([ValidateSet('sandbox','rdp')][string]$Channel,
    [ValidateSet('light','normal','heavy')][string]$Load,[int]$PeakMiB,$Sample,
    [ValidateSet('idle','light','active','unknown')][string]$Peer) {
    # Admission thresholds, not hard limits. Allow for the host viewer and a second cold start.
    $estimate=if($PeakMiB){$PeakMiB}else{@{light=768;normal=1536;heavy=4096}[$Load]}
    if($Load -eq 'heavy'){$estimate=[math]::Max(4096,[int]$estimate)}
    $cost=if($Channel -eq 'sandbox'){2048+768}else{1024+$estimate}
    $need=[long](1536+$cost)
    if($Peer -eq 'light'){$need+=2816}
    $reason=if($Peer -ne 'idle' -and ($Peer -ne 'light' -or $Load -ne 'light')){'peerBusy'}
        elseif($null -eq $Sample -or $null -eq $Sample.CpuPercent -or $Sample.CpuPercent -lt 0 -or $Sample.CpuPercent -gt 100){'sampleUnavailable'}
        elseif($Sample.FreeMiB -lt $need){'physicalMemory'}
        elseif($Sample.CommitFreeMiB -lt $need){'commitMemory'}
        elseif($Sample.CpuPercent -ge 85){'cpuBusy'}
        else{'ready'}
    [pscustomobject]@{allowed=($reason -eq 'ready');reason=$reason;requiredMiB=$need;peer=$Peer;sample=$Sample}
}
