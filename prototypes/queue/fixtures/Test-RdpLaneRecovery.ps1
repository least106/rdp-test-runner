#requires -Version 7.6
# Real serialization and native turn recovery, with a fake inbox, CLI, scheduler and session.
$ErrorActionPreference='Stop'
$queue=Split-Path $PSScriptRoot -Parent
$src=Join-Path $queue '..\..\src'
Add-Type -Path "$queue\LaneStore.cs","$src\core\Queue.cs"
. "$queue\RdpLane.ps1"
. "$queue\Routing.ps1"
. "$src\core\Common.ps1"
$script:checks=0
function Check([bool]$Ok,[string]$Why){
    if(!$Ok){throw $Why}
    $script:checks++
}
function Reserve([int]$SessionId=0,[long]$Logon=1234,[int]$AgeMinutes=0){
    $t=[SandboxLab.Ticket]@{Id=[guid]::NewGuid().ToString('N');Channel='rdp';State='reserved'
        Project='offline';Suite='check';Snapshot='a'*64;Origin=1;Repeat=1;Intent='b'*64;Sequence=42
        EffectiveLoad='light';SessionId=$SessionId;OriginLogon=$Logon;QueuedAt=[datetimeoffset]::UtcNow.AddMinutes(-$AgeMinutes)}
    $store.Admit($t)
    $t
}
$shell="$env:ProgramFiles\PowerShell\7\pwsh.exe"
$parent=[IO.Path]::GetTempPath()
$name='lane-test-'+[guid]::NewGuid().ToString('N')
$InstallRoot=(New-Item -ItemType Directory -Path (Join-Path $parent $name)).FullName
try{
    # Confirm that a timeout releases the caller but leaves a slow native submission alone.
    Set-Content -LiteralPath "$InstallRoot\rdp-test.ps1" -Value @'
if($args[0] -eq 'run'){
    [IO.File]::WriteAllText("$PSScriptRoot\entered",$args[2])
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while(!(Test-Path "$PSScriptRoot\release") -and $clock.Elapsed.TotalSeconds -lt 12){Start-Sleep -Milliseconds 30}
    [IO.File]::AppendAllText("$PSScriptRoot\completed",$args[2])
}
'{"state":"failed","exitCode":19}'
exit 19
'@
    $store=[SandboxLab.LaneStore]::new("$InstallRoot\state\background",[Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
    $late=[guid]::NewGuid().ToString('N')
    $timedOut=$false
    $lock=$store.TryStart()
    try{$null=Invoke-RdpLaneCli @('run','--request-id',$late) -TimeoutMs 200}catch [TimeoutException]{$timedOut=$true}
    finally{$lock.Dispose()}
    Check ($timedOut -and !(Test-Path "$InstallRoot\completed")) 'Submission wait was not bounded'
    $clock=[Diagnostics.Stopwatch]::StartNew()
    while(!(Test-Path "$InstallRoot\entered") -and $clock.Elapsed.TotalSeconds -lt 10){Start-Sleep -Milliseconds 50}
    Check ((Get-Content "$InstallRoot\entered" -Raw) -ceq $late -and !$store.TryStart()) 'Native CLI did not cover the pre-ticket gap.'
    [IO.File]::WriteAllText("$InstallRoot\release",'')
    do{Start-Sleep -Milliseconds 50;$lock=$store.TryStart()}while(!$lock -and $clock.Elapsed.TotalSeconds -lt 15)
    Check ($lock -and (Get-Content "$InstallRoot\completed" -Raw) -ceq $late) 'Delayed submission lost, replayed or stranded the lane.'
    # A client died before the native child opened the handle. Once a new
    # check starts, the delayed child cannot consume that stale intent.
    $store.PrepareNative($late)
    $lock.Dispose()
    $lock=$store.TryStart()
    try{
        $refused=$false
        try{& "$queue\Invoke-NativeHandoff.ps1" $InstallRoot run --request-id $late}
        catch{if($_.Exception.Message -notlike '*handoff expired*'){throw};$refused=$true}
        Check ($refused -and (Get-Content "$InstallRoot\completed" -Raw) -ceq $late) 'Late child entered a replaced handoff.'
    }finally{$lock.Dispose()}
    Check ((Invoke-RdpLaneCli @('status')).exitCode -eq 19) 'Nonzero test reply discarded'

    Copy-Item -LiteralPath "$src\queue\Queue.ps1","$src\access\ExitChoices.ps1" -Destination $InstallRoot
    . "$InstallRoot\Queue.ps1"
    $identity=[pscustomobject]@{Session=1;UserSid='S-1-5-21-100-200-300-1000';Elevated=$false}
    $config=[pscustomobject]@{stateRoot=$InstallRoot;targetSid=$identity.UserSid}
    $inbox=[IO.Directory]::CreateDirectory("$InstallRoot\inbox\$($identity.UserSid)").FullName
    $store=[SandboxLab.LaneStore]::new($InstallRoot,$identity.UserSid)
    $script:submits=0
    $script:recovered=0
    $script:grant='approved'
    $script:available=$true
    function Assert-AvailableId($Ticket){
        if(Test-Path "$inbox\$($Ticket.Id).turn.json"){throw 'ID unexpectedly occupied'}
    }
    function Get-RdpLaneManifest { 'offline.json' }
    function Get-IsolatedConsoleSessionId { 1 }
    function Get-RdpLogonTime { 1234 }
    function Get-HostSample { [pscustomobject]@{CpuPercent=5;FreeMiB=8192;CommitFreeMiB=8192} }
    function Get-SandboxHead { return }
    function Get-SandboxPeer { 'idle' }
    function Get-LaneBudget { [pscustomobject]@{allowed=$script:available;reason='cpuBusy';requiredMiB=6144} }
    function Read-ChannelStatus($Id){Read-RdpDispatch ($store.Find($Id))}
    function Enter-RdpLifecycle([switch]$QueueOnly,[int]$Milliseconds){
        if($Milliseconds -gt 5000){throw 'Unexpected lifecycle gate'}
        $script:limitedGate=$QueueOnly.IsPresent
        [IO.MemoryStream]::new()
    }
    function Exit-RdpLifecycle($Gate){$Gate.Dispose()}
    function Start-RdpCoordinator {
        if($script:limitedGate){throw 'Coordinator recovery requires the complete gate'}
        $script:recovered++
        Get-RdpQueueOwner ([Diagnostics.Process]::GetCurrentProcess())
    }
    function Invoke-RdpLaneCli([string[]]$Tokens,[int]$TimeoutMs){
        switch($Tokens[0]){
            'status' {
                if($script:readTimeout){throw [TimeoutException]::new('Late read')}
                $view=Get-RdpQueueStatus $config $identity $inbox $Tokens[1]
                if($view){return $view}
                return [pscustomobject]@{id=$Tokens[1];state='unknown'}
            }
            'preview' {return [pscustomobject]@{id=$Tokens[1];phase='authorized';managed=$false;session=8
                canSubmit=$true;expiresAt=[datetimeoffset]::UtcNow.AddMinutes(5).ToString('o')
                project='offline';suite='check';snapshot='a'*64}}
            'inspect' {return [pscustomobject]@{project='offline';suite='check';snapshot='a'*64;recommendedMode='auto'
                autoApproval=@{approved=[bool]$script:grant;grantId=$script:grant}}}
            {$_ -in 'run','submitexternal'} {
                $script:submits++
                $script:tokens=$Tokens
                $key=$Tokens[1+[array]::IndexOf($Tokens,'--request-id')]
                if($store.Find($key).State -cne 'dispatching'){throw 'Missing pre-submit marker'}
                throw [TimeoutException]::new('Lost native submit reply')
            }
            default {throw 'Unexpected command'}
        }
    }

    $expired=Resume-RdpLane (Reserve -AgeMinutes 121)
    Check (!$expired.canResume -and $expired.reason -ceq 'reservationExpired' -and !$script:submits) 'Expired reservation submitted.'
    foreach($stamp in 0,987){
        $changed=Resume-RdpLane (Reserve -Logon $stamp)
        Check (!$changed.canResume -and $changed.reason -ceq 'originLogonChanged' -and !$script:submits) 'Reused session ID submitted.'
    }
    $t=Reserve
    $stale=$store.Find($t.Id)
    $lock=$store.TryStart()
    try{Check ((Read-RdpDispatch $t).state -ceq 'preparing') 'Live admission treated as interrupted'}
    finally{$lock.Dispose()}
    Check ((Read-RdpDispatch $t).state -ceq 'notSubmitted') 'Lost reservation'
    $script:available=$false
    Check ((Resume-RdpLane $t).resumeDeferred -ceq 'cpuBusy') 'Resume bypassed capacity'
    $script:available=$true
    $script:grant=''
    Check ((Resume-RdpLane $t).state -ceq 'notSubmitted' -and !$script:submits) 'Revoked approval bypassed'
    $script:grant='approved'
    $lost=Resume-RdpLane $t
    Check ($lost.state -ceq 'dispatchUnknown' -and $lost.reason -match 'Lost native' -and
        $script:submits -eq 1 -and $script:tokens[0] -ceq 'run' -and $script:tokens -ccontains $t.Id) 'First submit failed'
    $need=$store.Find($t.Id).StartReserveMiB
    if(Get-Command Test-RdpStartCapacity -CommandType Function -ErrorAction SilentlyContinue){
        Check ($need -eq 6144 -and $script:tokens[-2] -ceq '--start-reserve-mib' -and
            $script:tokens[-1] -ceq '6144') 'Managed reserve lost the concurrent sandbox allowance'
    }
    Check ((Resume-RdpLane $t).state -ceq 'dispatchUnknown' -and $script:submits -eq 1) 'Ambiguous submit replayed'
    Check ((Resume-RdpLane $stale).state -ceq 'dispatchUnknown' -and $script:submits -eq 1) 'Stale reservation replayed'
    $script:readTimeout=$true
    $late=Read-RdpDispatch $t
    Check ($late.queryTimedOut -and $late.state -ceq 'waiting') 'Query timeout not distinguished'
    $script:readTimeout=$false

    # Populate a recoverable native turn left behind by the interrupted child.
    $key=$t.Id
    $stamp=[datetimeoffset]::UtcNow.AddSeconds(-1).ToString('o')
    $run=[pscustomobject]@{id=$key;mode='run';project='offline';suite='check';snapshot='a'*64
        managed=$true;requireAutoApproval=$true;approvalId='approved';originSessionId=1;targetUserSid=$identity.UserSid
        overrides=[pscustomobject]@{};intent='A'*64;sequence=100;queuedAt=$stamp;startReserveMiB=$need}
    $turn=[pscustomobject]@{id=$key;kind='run';submitterSid=$identity.UserSid;sequence=100;queuedAt=$stamp
        originSessionId=1;owner=@{pid=[int]::MaxValue;start=1};project='offline';suite='check';request=$run
        recovery=@{digest=Get-RdpIntent @($run);originLogon='1234';attempts=0}}
    Write-RdpJson "$inbox\$key.turn.json" $turn
    $pending=Read-RdpDispatch $t
    Check ($pending.recoveryPending -and !$script:recovered) 'Query changed recovery state'
    $pending.sequence++
    $rejected=$false
    try{Resume-RdpLaneCoordinator $t $pending}catch{if($_.Exception.Message -notmatch 'Cannot verify'){throw};$rejected=$true}
    Check ($rejected -and !$script:recovered) 'Changed native queue position recovered'
    $script:grant='changed'
    $rejected=$false
    try{$null=Resume-RdpLane $t}catch{if($_.Exception.Message -notmatch 'Cannot verify'){throw};$rejected=$true}
    Check ($rejected -and !$script:recovered) 'Changed grant recovered'
    $script:grant='approved'
    $resumed=Resume-RdpLane $t
    Check ($resumed.coordinatorRecovered -and !$resumed.recoveryPending -and $resumed.id -ceq $key) 'No coordinator recovery'
    $null=Resume-RdpLane $t
    Check ($script:recovered -eq 1 -and $script:submits -eq 1) 'Duplicate recovery or submission'

    $external=Reserve 8
    $result=Resume-RdpLane $external
    Check ($result.state -ceq 'notSubmitted' -and !$result.canResume -and $script:submits -eq 1) 'External permit consumed'
    $null=Read-RdpDispatch $external -Submit -RequiredMiB $need
    $null=Resume-RdpLane $external
    Check ($script:submits -eq 2 -and $script:tokens[0] -ceq 'submitexternal' -and
        $external.StartReserveMiB -eq $need) 'External submission replay or reserve'
    Remove-Item -LiteralPath Function:Test-RdpStartCapacity -ErrorAction SilentlyContinue
    $old=Reserve
    $null=Read-RdpDispatch $old -Submit
    Check ($script:submits -eq 3 -and $script:tokens -cnotcontains '--start-reserve-mib') 'Legacy CLI received unknown option'
    "PASS: $script:checks offline RDP lane checks"
}finally{
    if((Resolve-Path -LiteralPath $InstallRoot).Path -ine (Join-Path $parent $name) -or
        (Get-Item -LiteralPath $InstallRoot).Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Unexpected test directory.'}
    Remove-Item -LiteralPath $InstallRoot -Recurse -Force
}
