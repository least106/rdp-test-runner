#requires -Version 7.6
# Exercise the real store, admission path and pump in disposable directories.
# No live sandbox commands, controller locks, login changes or guest calls.
$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\..\..\src\queue\SandboxPump.ps1"
$scratch=[IO.Directory]::CreateTempSubdirectory('sandbox-archive-')
$mutex='Local\archive-'+[guid]::NewGuid().ToString('N')
$copy=Join-Path $scratch.FullName 'Lease.ps1'
[IO.File]::WriteAllText($copy,[IO.File]::ReadAllText("$sandboxDir\Recovery.ps1").Replace('Global\RdpTestRunner.Sandbox.v1',$mutex))
. $copy
$script:checks=0
$caller=$identity
function Check($Ok,$Message){
    if(!$Ok){throw $Message}
    $script:checks++
}
function Get-IsolatedConsoleSessionId {$identity.Session}
function Get-RdpLogonTime($Number) {
    if($Number -eq $identity.Session){return $script:fixture.login}
    $script:fixture.other
}
function Get-IsolatedTestSessions {
    @{Id=$identity.Session;UserSid=$identity.UserSid;State=0;Protocol=0}
    if($script:fixture.other){@{Id=99;State=4;Protocol=2;UserSid=$identity.UserSid}}
}
function Get-CimInstance {$script:fixture.os}
function Start-Sleep($Seconds){if($Seconds -eq 5){$script:fixture.retries++}}
function Get-LabPackage {@{InstallLocation=$scratch.FullName}}
function Get-LabInstances {
    $script:fixture.reads++
    if($script:fixture.onRead){& $script:fixture.onRead}
    if($script:fixture.live){@{Id=$script:fixture.live}}
}
function Test-LabProcess($Name){$Name -eq $script:fixture.active}
function Get-ArchiveServers {if($script:fixture.server){$script:fixture.server}}
function Invoke-Wsb {$script:unexpected++;throw 'Unexpected sandbox command.'}
function Stop-LabInstance {$script:unexpected++;throw 'Unexpected stop.'}
function Reserve-SandboxStart {$script:unexpected++;throw 'Unexpected dispatch.'}
function Invoke-RdpLaneCli {$script:unexpected++;throw 'Unexpected RDP call.'}
function New-History([int]$Origin=$identity.Session,[switch]$Standalone,[switch]$Queued){
    $script:fixture=@{login=[datetime]::UtcNow.AddMinutes(-10).ToFileTimeUtc();other=0L;reads=0
        os=@{LastBootUpTime=[datetime]::UtcNow.AddMinutes(-15)}}
    $script:labId=[guid]::NewGuid()
    $script:id=$labId.ToString('N')
    $script:labBase=$script:base=[IO.Directory]::CreateDirectory("$($scratch.FullName)\case-$id").FullName
    $script:root=Join-Path $base $id
    $script:store=[SandboxLab.LaneStore]::new($labBase,$identity.UserSid)
    $oldStamp=[datetime]::UtcNow.AddHours(-3).ToFileTimeUtc()
    $script:t=[SandboxLab.Ticket]@{Id=$id;Sequence=1;Project='demo';Suite='smoke';Channel='sandbox'
        Snapshot='a'*64;Repeat=1;Origin=$Origin;OriginLogon=$oldStamp;QueuedAt=[datetimeoffset]::UtcNow.AddHours(-2);State='queued'}
    $t.Intent=Get-TicketIntent $t
    if(!$Queued){$t.ClaimedAt=$t.QueuedAt.AddSeconds(1);$t.State='running'}
    if(!$Standalone){$store.Admit($t)}
    if($Queued){return}
    $null=[IO.Directory]::CreateDirectory("$root\input")
    $script:r=[ordered]@{schema=1;lab=$id;ownerSid=$identity.UserSid;console=$Origin;logon=$oldStamp;backend='sandbox'
        project=$t.Project;suite=$t.Suite;snapshot=$t.Snapshot;memoryMiB=2048;queueMember=!$Standalone
        started=[datetime]::UtcNow.AddMinutes(-75).ToString('o');controllerCreated=$t.ClaimedAt.ToFileTime()
        controllerPid=2147483647;watchPid=123;epochMs=[Environment]::TickCount64+100000;stagedMs=42;stamp='c'*64
        version='demo';phase='creating';state='starting';jobs=@('b'*32);results=@();stopVerified=$false}
    Write-LabRecord requested $r
    Save-LabOwner $r
    $r.phase='active'
    $r.inFlight=@{id=$r.jobs[0]}
    Write-LabRecord checkpoint $r
}
function Expect-Blocked([string]$Why) {
    $answer=Invoke-SandboxArchive $id -Commit
    Check ($answer.state -eq 'blocked' -and $answer.reason -eq $Why -and !$answer.archived) "Expected $Why, got $($answer|ConvertTo-Json -Compress)"
    Check (![IO.File]::Exists("$root\result.json") -and $store.Pending().Length -eq 1) 'Refusal modified queue or receipt.'
}
function Add-Successor {
    $next=[SandboxLab.Ticket]@{Id=[guid]::NewGuid().ToString('N');Sequence=2;Project='another';Suite='suite'
        Channel='sandbox';Snapshot='e'*64;Repeat=1;Origin=$identity.Session;OriginLogon=$fixture.login
        QueuedAt=[datetimeoffset]::UtcNow;State='queued';CancelRequested=$true}
    $next.Intent=Get-TicketIntent $next
    $store.Admit($next)
    $next
}
function New-EarlyResult([switch]$Checkpoint,[switch]$Interrupted) {
    New-History -Queued
    $t.State='preparing'
    $store.SetHead($t,$false)
    $null=[IO.Directory]::CreateDirectory($root)
    $script:r=[ordered]@{schema=1;lab=$id;ownerSid=$identity.UserSid;console=$t.Origin;logon=$t.OriginLogon;backend='sandbox'
        project=$t.Project;suite=$t.Suite;snapshot=$t.Snapshot;memoryMiB=2048;queueMember=$true
        started=[datetime]::UtcNow.AddMinutes(-75).ToString('o');controllerCreated=$t.QueuedAt.ToFileTime()
        controllerPid=2147483647;epochMs=123;phase='finished';state='failed';reason='sandboxServiceUnavailable'
        jobs=@('b'*32);results=@();stopVerified=$false;finished=[datetime]::UtcNow.AddMinutes(-74).ToString('o')}
    if($Checkpoint){
        $early=$r + @{}
        $early.phase='preparing'
        $early.state='preflight'
        $early.Remove('reason')
        $early.Remove('finished')
        Write-LabRecord checkpoint $early
    }
    if(!$Interrupted){Write-LabRecord result $r}
}
try{
    $script:unexpected=0
    New-History
    $hash=(Get-FileHash "$root\checkpoint.json").Hash
    $plan=Invoke-SandboxArchive
    Check ($plan.id -eq $id -and $plan.state -eq 'eligible' -and $plan.reason -eq 'previousBoot' -and
        !$plan.archived -and $fixture.reads -eq 2) "Wrong plan $($plan|ConvertTo-Json -Compress) $($Error[0]) $($Error[0].ScriptStackTrace)"
    Check ((Test-Path "$base\owner.json") -and !(Test-Path "$root\result.json")) 'Review took ownership.'
    $next=Add-Successor
    Check ((Invoke-SandboxArchive $next.Id -Commit).reason -eq 'notQueueHead') 'Non-head was accepted.'
    Invoke-SandboxPump ($store.TryPump())
    $outcome=Read-ChannelStatus $id
    Check ($outcome.archived -and $outcome.state -eq 'failed' -and $outcome.stopVerified -and !$outcome.inputRemoved -and
        $outcome.releaseEvidence -eq 'verifiedVacant' -and (Test-Path "$root\archived-owner.json") -and
        !(Test-Path "$base\owner.json") -and (Get-FileHash "$root\checkpoint.json").Hash -eq $hash) 'Unsafe reboot archive.'
    Check (!$store.Pending().Length -and (Read-ChannelStatus $next.Id).state -eq 'cancelled') 'FIFO did not progress.'
    Check ((Invoke-SandboxArchive $id -Commit).state -eq 'finished') 'Duplicate archive.'
    New-History 99
    $fixture.os.LastBootUpTime=[datetime]::UtcNow.AddDays(-1)
    $fixture.other=$t.OriginLogon
    Expect-Blocked originalLoginPresent
    $fixture.other=$fixture.login+10
    $result=Invoke-SandboxArchive $id -Commit
    Check ($result.archived -and $result.reason -eq 'previousLogin') 'Recycled session number did not reconcile.'
    Check ((Read-ChannelStatus $id).archived) 'Historical result unavailable.'
    New-History
    $fixture.login=$t.OriginLogon
    Expect-Blocked currentLogin
    $fixture.login=0L
    Expect-Blocked loginUnverified
    New-History
    $fixture.live=$labId.ToString('D')
    Expect-Blocked instancePresent
    $fixture.live=[guid]::NewGuid().ToString('D')
    Expect-Blocked otherInstance
    $fixture.live=$null
    $fixture.active='wsb'
    Expect-Blocked clientActive
    $fixture.active=$null
    $fixture.server=@{id=4;session=$identity.Session;image="$($scratch.FullName)\WindowsSandboxServer.exe";created=$fixture.login-5}
    Expect-Blocked serverBusy
    $fixture.server.created=$fixture.login+5
    Check ((Invoke-SandboxArchive $id).state -eq 'eligible') 'A new listing server was treated as a previous creator.'
    $fixture.reads=0
    $fixture.onRead={if($fixture.reads -eq 2){$fixture.server.created++}}
    Expect-Blocked changedDuringCheck
    $fixture.reads=0
    $fixture.onRead={if($fixture.reads -eq 2){$fixture.live=[guid]::NewGuid().ToString('D')}}
    Expect-Blocked changedDuringCheck
    New-History
    $lease=Enter-LabLease $base
    try{Expect-Blocked controllerActive}finally{Exit-LabLease $lease}
    $fixture.onRead={$r.jobs=@('e'*32);Write-LabRecord checkpoint $r}
    Expect-Blocked evidenceUnverified
    New-History
    $r.ownerSid='S-1-0-0'
    Write-LabRecord checkpoint $r
    Expect-Blocked evidenceUnverified
    New-History
    $r.watchPid++
    Write-LabRecord checkpoint $r
    Expect-Blocked evidenceUnverified
    New-History
    [IO.File]::Delete("$base\owner.json")
    Expect-Blocked ownerMissing
    New-History -Queued
    Invoke-SandboxPump ($store.TryPump())
    $stale=Read-ChannelStatus $id
    Check ($stale.reason -ceq 'staleBeforeStart' -and $stale.archived -and $stale.beforeCreation -and
        !$stale.stopVerified -and !$stale.claimedAt -and !(Test-Path $root)) 'Started an old unclaimed request.'
    foreach($reason in 'previousLogin','previousBoot'){
        New-EarlyResult -Checkpoint -Interrupted
        if($reason -ceq 'previousLogin'){$fixture.os.LastBootUpTime=[datetime]::UtcNow.AddDays(-1)}
        $digest=(Get-FileHash "$root\checkpoint.json").Hash
        Invoke-SandboxPump ($store.TryPump())
        $early=Read-ChannelStatus $id
        Check ($early.archived -and $early.reason -ceq $reason -and $early.releaseEvidence -ceq 'beforeCreation' -and
            $early.beforeCreation -and !$early.stopVerified -and !$early.items.Count -and !$fixture.reads -and
            !$store.Pending().Length -and (Get-FileHash "$root\checkpoint.json").Hash -ceq $digest) "Lost $reason preflight."
        $invalid=Read-LabRecord result -Historical
        $invalid.inFlight=@{id=$invalid.jobs[0]}
        Write-LabRecord result $invalid
        $rejected=$false
        try{$null=Read-ChannelStatus $id}catch{$rejected=$true}
        Check $rejected 'An in-flight job was reported as never dispatched.'
    }
    foreach($hasRequest in $false,$true){
        New-History
        if(!$hasRequest){[IO.File]::Delete("$root\requested.json")}
        foreach($name in 'inFlight','stamp','watchPid','stagedMs'){$r.Remove($name)}
        $r.phase='preparing'
        $r.state='preflight'
        Write-LabRecord checkpoint $r
        Invoke-SandboxPump ($store.TryPump())
        $early=Read-ChannelStatus $id
        Check ($early.archived -and $early.releaseEvidence -ceq 'verifiedVacant' -and
            $early.beforeCreation -and $early.stopVerified -and !$early.items.Count -and $fixture.reads -eq 2 -and
            !$store.Pending().Length -and (Test-Path "$root\archived-owner.json")) 'Owner was treated as creation.'
        $r.phase='creating'
        Write-LabRecord checkpoint $r
        $rejected=$false
        try{$null=Read-ChannelStatus $id}catch{$rejected=$true}
        Check $rejected 'Creating was treated as preparing.'
    }
    foreach($contradiction in 'guest','inFlight','stopVerified'){
        New-EarlyResult -Checkpoint
        $r.archivedAt=$r.finished
        $r.reason='previousLogin'
        $r.releaseEvidence='beforeCreation'
        $r[$contradiction]=if($contradiction -eq 'stopVerified'){$true}else{@{id=$r.jobs[0]}}
        Write-LabRecord result $r
        $answer=Invoke-SandboxArchive $id -Commit
        Check (!$answer.archived -and $answer.reason -ceq 'evidenceUnverified' -and
            $store.Pending().Length -eq 1) "Accepted contradictory beforeCreation evidence: $contradiction"
    }
    New-History -Queued
    $t.State='cancelled'
    $t.Reason='cancelledByCaller'
    $store.SetHead($t,$false)
    Resolve-PreviousSandbox
    Check ((Read-ChannelStatus $id).state -ceq 'cancelled' -and !$store.Pending().Length) 'Reclassified an interrupted cancellation.'
    New-History
    Resolve-PreviousSandbox
    Check ((Read-ChannelStatus $id).archived -and !$store.Pending().Length) 'Stale sandbox blocked an RDP submission.'
    New-History -Standalone
    $answer=Invoke-SandboxArchive $id -Commit
    Check ($answer.archived -and !$store.Pending().Length -and (Test-Path "$root\archived-owner.json")) 'Lost standalone owner.'
    foreach($legacy in $true,$false){
        New-History -Standalone
        $request=Read-LabRecord requested -Historical
        $request.waitForStart=$true
        Write-LabRecord requested $request
        $r.waitForStart=!$legacy
        if(!$legacy){$r.startReleased=$true}
        $r.readyMs=72
        $r.inFlight.sentMs=100
        Write-LabRecord checkpoint $r
        $answer=Invoke-SandboxArchive $id -Commit
        Check ($answer.archived -and $fixture.reads -eq 2 -and !(Test-Path "$base\owner.json")) 'Released gate blocked a standalone archive.'
    }
    foreach($initial in $false,$true){
        New-History -Standalone
        $request=Read-LabRecord requested -Historical
        $request.waitForStart=$initial
        Write-LabRecord requested $request
        $r.waitForStart=!$initial
        $r.readyMs=72
        if(!$initial){$r.inFlight.sentMs=100}else{$r.inFlight=$null}
        Write-LabRecord checkpoint $r
        $answer=Invoke-SandboxArchive $id -Commit
        Check (!$answer.archived -and $fixture.reads -eq 0 -and (Test-Path "$base\owner.json")) 'Unproven gate transition accepted.'
    }
    # Cancel after the original controller wrote a failure but before the
    # pump retired it. Keep a real exclusive lock through all archive retries.
    foreach($checkpoint in $false,$true){
        New-EarlyResult -Checkpoint:$checkpoint
        $digest=(Get-FileHash "$root\result.json").Hash
        $next=Add-Successor
        $login=$fixture.login
        $fixture.login=$t.OriginLogon
        $pump=$store.TryPump()
        if(!$pump){throw 'Expected an exclusive fixture pump.'}
        try{
            $null=Request-ChannelCancellation $id
        }finally{$pump.Dispose()}
        $fixture.login=$login
        Check ((Invoke-SandboxArchive $id).reason -ceq 'preserveResult') 'Expected a verified preflight failure.'
        $hold=[IO.File]::Open("$base\instance.lock",'OpenOrCreate','ReadWrite','None')
        try{Invoke-SandboxPump ($store.TryPump())}finally{$hold.Dispose()}
        $pending=$store.Pending()
        Check ($fixture.retries -eq 3 -and $pending.Length -eq 2 -and $pending[0].Id -ceq $id -and
            $pending[0].State -ceq 'preparing' -and $pending[0].CancelRequested -and !$pending[0].ClaimedAt -and
            $pending[1].Id -ceq $next.Id -and !$pending[1].ClaimedAt) "Lock plus cancellation rewrote the head (checkpoint=$checkpoint)."
        Invoke-SandboxPump ($store.TryPump())
        $end=Read-ChannelStatus $id
        Check ($end.state -ceq 'failed' -and $end.reason -ceq $r.reason -and $end.beforeCreation -and
            $store.Find($id).CancelRequested -and (Get-FileHash "$root\result.json").Hash -ceq $digest -and
            !$store.Pending().Length -and $store.Find($next.Id).State -ceq 'cancelled') 'Original failure or successor lost.'
    }
    foreach($terminal in 'failed','cancelled'){
        New-EarlyResult
        $r.state=$terminal
        Write-LabRecord result $r
        $digest=(Get-FileHash "$root\result.json").Hash
        $next=Add-Successor
        Invoke-SandboxPump ($store.TryPump())
        Check (!$store.Pending().Length -and !$fixture.reads -and $store.Find($id).State -ceq $terminal -and
            (Get-FileHash "$root\result.json").Hash -ceq $digest -and $store.Find($next.Id).State -ceq 'cancelled') 'Early terminal receipt lost.'
        New-History -Queued
        $t.State=$terminal
        $t.Reason=if($terminal -eq 'failed'){'queueTimeout'}else{'cancelledByCaller'}
        $store.SetHead($t,$false)
        $next=Add-Successor
        $hold=[IO.File]::Open("$base\instance.lock",'OpenOrCreate','ReadWrite','None')
        try{Invoke-SandboxPump ($store.TryPump())}finally{$hold.Dispose()}
        Check ($store.Pending().Length -eq 2 -and $store.Find($id).State -ceq $terminal -and
            $store.Find($id).Reason -ceq $t.Reason) 'Lock conflict rewrote a terminal ticket.'
        Invoke-SandboxPump ($store.TryPump())
        Check (!$store.Pending().Length -and $store.Find($id).Reason -ceq $t.Reason -and
            $store.Find($next.Id).State -ceq 'cancelled') 'Lock release did not unblock FIFO.'
    }
    foreach($fault in 'stagedMs','inFlight','snapshot','claimed','owner','requested','completed'){
        New-EarlyResult
        switch($fault){
            stagedMs {$r.stagedMs=1}
            inFlight {$r.inFlight=@{id=$r.jobs[0]}}
            snapshot {$r.snapshot='0'*64}
            claimed {$t.ClaimedAt=$t.QueuedAt.AddSeconds(1);$store.SetHead($t,$false)}
            owner {Save-LabOwner $r}
            requested {Write-LabRecord requested $r}
            completed {$r.state='completed'}
        }
        Write-LabRecord result $r
        $answer=Invoke-SandboxArchive $id -Commit
        Check (!$answer.archived -and !$fixture.reads -and $store.Pending().Length -eq 1) "Unsafe result-only archive: $fault"
    }
    foreach($released in $false,$true){
        New-History
        $r.state='completed';$r.phase='finished';$r.stopVerified=$true;$r.inputRemoved=$true;$r.inFlight=$null
        $r.results=@(@{id=$r.jobs[0];guest=@{id=$r.jobs[0];exitCode=0;active=$true;offline=$true;timedOut=$false}})
        Write-LabRecord result $r
        $hash=(Get-FileHash "$root\result.json").Hash
        if($released){[IO.File]::Move("$base\owner.json","$root\archived-owner.json")}
        Invoke-SandboxPump ($store.TryPump())
        Check ((Read-ChannelStatus $id).state -eq 'completed' -and
            (Get-FileHash "$root\result.json").Hash -eq $hash -and !$store.Pending().Length) 'Overwrote a committed outcome.'
    }
    Check (!$script:unexpected) 'Attempted a live operation.'
    "PASS $script:checks sandbox archive checks"
}finally{
    $folder=Get-Item -LiteralPath $scratch.FullName -Force
    if($folder.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
       $folder.Name -like 'sandbox-archive-*' -and !($folder.Attributes -band [IO.FileAttributes]::ReparsePoint)){
        Remove-Item -LiteralPath $folder.FullName -Recurse -Force
    }
}
