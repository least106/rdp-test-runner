#requires -Version 7.6
# Two clients, a real flat install and a pinned FIFO. No live desktop, VM or native task.
$ErrorActionPreference='Stop'
$source=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$source\Common.ps1"
. "$source\AutoDesktop.ps1"
. "$PSScriptRoot\..\McpTestClient.ps1"
$lab=[IO.Directory]::CreateTempSubdirectory('mcp-lanes-').FullName
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$one=$two=$pump=$null
function Check($Condition,$Message){if(!$Condition){throw $Message}}
function Call($Server,$Name,$Fields=@{},[switch]$Reject){
    $result=Invoke-McpTestTool $Server $Name $Fields
    if([bool]$result.isError -ne $Reject.IsPresent){throw "Unexpected $Name result: $($result.structuredContent|ConvertTo-Json -Compress -Depth 6)"}
    $result.structuredContent
}
function Check-SkillWait($Ticket) {
    $entry="$PSScriptRoot\..\..\skills\rdp-test-runner\scripts\Invoke-RdpTest.ps1"
    $info=[Diagnostics.ProcessStartInfo]::new($shell)
    $info.CreateNoWindow=$true
    $info.UseShellExecute=$false
    $info.RedirectStandardOutput=$info.RedirectStandardError=$true
    foreach($arg in '-NoProfile','-NonInteractive','-File',$entry,'-InstallRoot',$lab,'-Action','wait','-JobId',$Ticket.Id){
        $info.ArgumentList.Add($arg)
    }
    $child=[Diagnostics.Process]::Start($info)
    try{
        $read=$child.StandardOutput.ReadToEndAsync()
        $peek=& $shell @($info.ArgumentList) -WaitSeconds 0|ConvertFrom-Json
        Check (!$LASTEXITCODE -and $peek.state -ceq 'queued' -and !$peek.waitExpired) 'Explicit zero failed.'
        $short=& $shell @($info.ArgumentList) -WaitSeconds 1|ConvertFrom-Json
        Check ($LASTEXITCODE -eq 3 -and $short.waitExpired -and !$child.HasExited) 'Omitted wait returned immediately.'
        $Ticket.State='failed'
        $Ticket.Reason='queueTimeout'
        $store.SetHead($Ticket,$false)
        Check ($child.WaitForExit(10000) -and $child.ExitCode -eq 1 -and ($read.Result|ConvertFrom-Json).state -eq 'environmentFailed') 'Queue expiry reported a test run.'
    }finally{
        if(!$child.HasExited){$child.Kill()}
        $child.Dispose()
    }
}
try{
    foreach($file in Get-RdpRunnerFiles){
        if($file -like 'probe\*'){continue}
        [IO.File]::Copy("$source\$file","$lab\$file")
    }
    foreach($dir in 'registry','snapshots','fixture',"state\inbox\$sid",'state\jobs'){
        [void][IO.Directory]::CreateDirectory("$lab\$dir")
    }
    New-RdpCoreBinary "$lab\RdpCore.dll"
    New-RdpFrameworkImage "$lab\fixture\Sample.exe" @('class Sample { static int Main() { return 99; } }')
    $cfg=@{version=1;stateRoot="$lab\state";registryRoot="$lab\registry";snapshotRoot="$lab\snapshots";targetSid=$sid;submitterSids=@($sid)}
    Write-RdpJson "$lab\runner.json" $cfg
    Write-RdpJson "$lab\fixture\desktop-tests.json" @{version=1;project='sample';suites=@{first=@{executable='Sample.exe';workingDirectory='.';timeoutSeconds=5}}}
    $reg=& "$lab\Register-Project.ps1" -Manifest "$lab\fixture\desktop-tests.json" -Submitter $sid | ConvertFrom-Json
    [IO.File]::WriteAllText("$lab\AutoDesktop.ps1",@'
function Enter-RdpLifecycle {[IO.MemoryStream]::new()}
function Exit-RdpLifecycle($gate){$gate.Dispose()}
'@)
    [IO.File]::WriteAllText("$lab\rdp-test.ps1",@'
$ErrorActionPreference='Stop'
if($args[0] -eq 'status'){
    [IO.File]::AppendAllLines("$PSScriptRoot\reads.log",[string[]]@("$PID $args"))
    $phase=[IO.File]::ReadAllText("$PSScriptRoot\phase")
    if($phase -eq 'slow'){
        if((Get-Content "$PSScriptRoot\reads.log" | Measure-Object).Count -gt 1){Start-Sleep -Seconds 3}
        $phase='queued'
    }
    @{id=$args[1];state=$phase;position=1}|ConvertTo-Json
    exit 0
}
if($args[0] -ne 'queue'){throw 'Unexpected native dispatch.'}
'{"count":0,"items":[],"paused":false,"handoffBlocked":false}'
'@)
    [IO.File]::WriteAllText("$lab\SandboxPump.ps1","throw 'No pump in offline test.'")
    [IO.File]::AppendAllText("$lab\Session.ps1",[Environment]::NewLine + @'
function Get-RdpLogonTime {123}
function Get-IsolatedConsoleSessionId {[Diagnostics.Process]::GetCurrentProcess().SessionId}
'@)
    [IO.File]::AppendAllText("$lab\Sandbox.ps1",[Environment]::NewLine + @'
function Get-LabPackage {
    if([IO.File]::Exists("$PSScriptRoot\package.error")){throw [IO.File]::ReadAllText("$PSScriptRoot\package.error")}
    @{InstallLocation=$PSScriptRoot}
}
function Get-LabInstances {
    if([IO.File]::Exists("$PSScriptRoot\list.error")){throw "Private inventory path $PSScriptRoot"}
}
'@)
    . "$lab\Channels.ps1"
    $pump=$store.TryPump()
    $one=Start-McpTestClient -InstallRoot $lab
    $two=Start-McpTestClient -InstallRoot $lab
    $id=[guid]::NewGuid().ToString('N')
    $request=@{project='sample';suite='first';channel='auto';portable=$true;network='offline';snapshot=$reg.snapshot;requestId=$id;load='light'}
    foreach($option in @(@{channel='console'},@{sessionId=2},@{vcRuntime='untrusted'},@{repeat=11},@{peakMiB=-1},@{portable='true'},@{impact='blocking'})){
        $bad=$request.Clone()
        foreach($k in $option.Keys){$bad[$k]=$option[$k]}
        Check ((Call $one rdp_submit $bad -Reject).reason -eq 'invalidArguments') 'Unsafe route argument'
    }
    $decision=Call $one rdp_submit $request -Reject
    Check ($decision.reason -ceq 'sandboxApprovalRequired' -and !$store.Find($id)) 'Unapproved sandbox entered the queue.'
    $grant=& "$lab\Set-SandboxApproval.ps1" -Action Grant -Project sample -Suite first -Snapshot $reg.snapshot
    $explicit=$request.Clone()
    $explicit.channel='sandbox'
    foreach($reason in 'sandboxPackageMissing','sandboxPackageUnsupported','sandboxServiceUnavailable'){
        $fault=if($reason -eq 'sandboxServiceUnavailable'){"$lab\list.error"}else{"$lab\package.error"}
        [IO.File]::WriteAllText($fault,$reason)
        try{
            $blocked=Call $two rdp_plan $explicit -Reject
            $rejected=Call $one rdp_submit $request -Reject
            foreach($row in $blocked,$rejected){
                Check ($row.reason -ceq $reason -and $row.state -ceq 'blocked' -and $row.channel -ceq 'none' -and
                    $row.admitted -eq $false -and $row.id -ceq $id -and !$store.Find($id) -and
                    ($row|ConvertTo-Json -Compress) -notmatch 'Private inventory|mcp-lanes-') 'Unclear or unsafe sandbox refusal.'
            }
        }finally{[IO.File]::Delete($fault)}
    }
    'PASS sandbox preflight distinguishes missing packages, unsupported versions and unavailable inventory before admission'
    $plan=Call $two rdp_plan $request
    Check ($plan.channel -ceq 'sandbox' -and $plan.budget.requiredMiB -eq 4352 -and !$store.Find($id)) 'Plan reserved or misrouted.'
    $first=Call $one rdp_submit $request
    $again=Call $two rdp_submit $request
    $q=Call $one rdp_queue
    Check ($first.position -eq 1 -and $first.id -ceq $id -and $again.sequence -eq $first.sequence -and
        !$q.count -and $q.sandbox.count -eq 1 -and $q.sandbox.items[0].id -ceq $id) 'Duplicate or missing sandbox admission.'
    $changed=$request.Clone()
    $changed.repeat=2
    Check ((Call $two rdp_submit $changed -Reject).reason -eq 'requestConflict') 'Different request reused an ID.'
    $hinted=Call $one rdp_status @{jobId=$id;impact='background'}
    Check ($hinted.channel -ceq 'sandbox' -and $hinted.id -ceq $id) 'RDP hints misrouted a sandbox query.'
    $pending=Call $two rdp_wait @{jobId=$id;waitSeconds=1;userUrgency='normal'}
    Check ($pending.waitExpired -and $pending.state -eq 'queued') 'Lost waiting job.'
    $head=$store.Find($id)
    Assert-SandboxRequest $head
    $null=& "$lab\Set-SandboxApproval.ps1" -Action Revoke -Project sample -Suite first -GrantId $grant.grantId
    $refused=$false
    try{Assert-SandboxRequest $head}catch{if($_.Exception.Message -notmatch 'approval missing'){throw};$refused=$true}
    Check $refused 'Revoked permit remained usable.'
    $cancel=Call $two rdp_cancel @{jobId=$id}
    Check ($cancel.cancellationRequested -and $store.Find($id).CancelRequested) 'Cancellation lost.'
    $rejected=$false
    try{$head.State='preparing';$store.SetHead($head,$false)}catch [OperationCanceledException]{$rejected=$true}
    Check $rejected 'Stale pump could claim after cancellation.'
    $head.State='cancelled'
    $store.SetHead($head,$true)
    $end=Call $one rdp_status @{jobId=$id}
    Check ($end.state -ceq 'cancelled' -and $end.exitCode -ne 0 -and !$store.Pending().Length) 'Missing cancelled receipt.'
    # Model a second, completed ticket. Revocation prevents new work, but it
    # must not hide an existing outcome or let an unrelated result stand in.
    $key=[guid]::NewGuid().ToString('N')
    $job=[guid]::NewGuid().ToString('N')
    $head.Id=$key
    $head.Sequence++
    $head.CancelRequested=$false
    $head.ClaimedAt=[datetimeoffset]::UtcNow
    $head.State='running'
    $head.Intent=Get-TicketIntent $head
    $store.Admit($head)
    $head.State='completed'
    $store.SetHead($head,$true)
    $dir=[IO.Directory]::CreateDirectory("$labBase\$key").FullName
    $outcome=@{lab=$key;backend='sandbox';phase='finished';state='completed';snapshot=$reg.snapshot
        ownerSid=$sid;console=$head.Origin;logon=$head.OriginLogon;project='sample';suite='first'
        sandboxApproval=$head.SandboxApproval;queueMember=$true;stopVerified=$true;inputRemoved=$true
        memoryMiB=2048;jobs=@($job);results=@(@{id=$job;guest=@{id=$job;active=$true;offline=$true
        timedOut=$false;elapsedMs=111;exitCode=0}})}
    foreach($change in @(@{lab=$id},@{logon=0},@{sandboxApproval=$id},@{stopVerified=$false},@{inputRemoved=$false})){
        $other=$outcome.Clone()
        foreach($name in $change.Keys){$other[$name]=$change[$name]}
        [IO.File]::WriteAllText("$dir\result.json",($other|ConvertTo-Json -Depth 8))
        $invalid=Call $two rdp_status @{jobId=$key} -Reject
        Check ($invalid.state -ne 'passed') 'Mismatched result looked successful.'
    }
    [IO.File]::WriteAllText("$dir\result.json",($outcome|ConvertTo-Json -Depth 8))
    $done=Call $one rdp_status @{jobId=$key;userUrgency='normal'}
    Check ($done.state -ceq 'passed' -and $done.items.Count -eq 1 -and $done.items[0].id -ceq $job -and
        $done.inputRemoved -and $done.stopVerified) 'Valid archived result unavailable.'
    # An interrupted test from an older sign-in remains a failure. It can be
    # read by another client after release, including via wait with the same ID.
    $head.Id=[guid]::NewGuid().ToString('N')
    $head.Origin+=100
    $head.Sequence++
    $head.Intent=Get-TicketIntent $head
    $head.State='failed'
    $head.Reason='previousLogin'
    $store.Admit($head)
    $store.SetHead($head,$true)
    $outcome.lab=$head.Id
    $outcome.console=$head.Origin
    $outcome.archivedAt=[datetime]::UtcNow.ToString('o')
    $outcome.releaseEvidence='verifiedVacant'
    $outcome.inputRemoved=$false
    $outcome.state='failed'
    $outcome.reason=$head.Reason
    $outcome.results=@()
    $dir=[IO.Directory]::CreateDirectory("$labBase\$($head.Id)").FullName
    [IO.File]::WriteAllText("$dir\result.json",($outcome|ConvertTo-Json -Depth 8))
    $archived=Call $two rdp_status @{jobId=$head.Id}
    $waited=Call $one rdp_wait @{jobId=$head.Id;waitSeconds=1}
    foreach($receipt in $archived,$waited){
        Check ($receipt.archived -and $receipt.reason -ceq 'previousLogin' -and $receipt.state -ceq 'testFailed' -and
            $receipt.releaseEvidence -ceq 'verifiedVacant' -and !$receipt.inputRemoved -and !$receipt.waitExpired) 'Lost interrupted outcome.'
    }
    Check ((@($plan,$first,$q,$pending,$end,$done,$archived,$waited)|ConvertTo-Json -Depth 10) -notmatch 'mcp-lanes-|S-1-5-|grantId|approvalId|sandboxApproval') 'Private fields returned.'
    'PASS dual-lane schemas, local approval, plan, shared queue, replay, wait, revocation, cancellation and archive'
    # A different login can archive an unclaimed request or an initial
    # checkpoint. Neither is a failed guest test. Query both clients by ID.
    foreach($case in 'previousLogin','previousBoot','staleBeforeStart','sandboxServiceUnavailable',
                      'sandboxPackageMissing','sandboxPackageUnsupported','reserved'){
        $reserved=$case -ceq 'reserved'
        $why=if($reserved){'previousLogin'}else{$case}
        $packageFailed=$why -clike 'sandboxPackage*'
        $head.Sequence++
        $early=[SandboxLab.Ticket]@{Id=[guid]::NewGuid().ToString('N');Project=$head.Project;Suite=$head.Suite
            Snapshot=$reg.snapshot;Origin=$head.Origin;OriginLogon=$head.OriginLogon;Repeat=1;Channel='sandbox'
            Sequence=$head.Sequence;QueuedAt=[datetimeoffset]::UtcNow;State='failed';Reason=$why
            CancelRequested=($why -ceq 'sandboxServiceUnavailable')}
        $early.Intent=Get-TicketIntent $early
        $store.Admit($early)
        $store.SetHead($early,$true)
        $stale=$why -ceq 'staleBeforeStart'
        $preserved=$why -ceq 'sandboxServiceUnavailable'
        if(!$stale -and !$packageFailed){
            $record=$outcome.Clone()
            $record.lab=$early.Id
            $record.Remove('sandboxApproval')
            $record.stopVerified=$false
            $record.reason=$why
            $record.releaseEvidence='beforeCreation'
            if($preserved){$record.Remove('archivedAt');$record.Remove('releaseEvidence')}
            $folder=[IO.Directory]::CreateDirectory("$labBase\$($early.Id)").FullName
            if($reserved){
                $proof=$record.Clone()
                $proof.phase='preparing'
                Write-RdpJson "$folder\checkpoint.json" $proof
                $record.beforeCreation=$true
                $record.releaseEvidence='verifiedVacant'
                $record.stopVerified=$true
            }
            Write-RdpJson "$folder\result.json" $record
        }
        foreach($receipt in @((Call $one rdp_status @{jobId=$early.Id} -Reject),
                              (Call $two rdp_wait @{jobId=$early.Id;waitSeconds=1} -Reject))){
            Check ($receipt.id -ceq $early.Id -and $receipt.state -ceq 'environmentFailed' -and
                $receipt.reason -ceq $why -and $receipt.beforeCreation -and !$receipt.waitExpired -and
                [bool]$receipt.archived -eq (!$preserved -and !$packageFailed) -and [bool]$receipt.cancellationRequested -eq $preserved -and
                !$receipt.items.Count -and [bool]$receipt.stopVerified -eq $reserved -and
                ($stale -or $preserved -or $packageFailed -or
                 $receipt.releaseEvidence -ceq $(if($reserved){'verifiedVacant'}else{'beforeCreation'}))) "Unexpected pre-creation result for $case"
        }
    }
    'PASS pre-creation archives and original preflight failures via status and wait'
    # A live guest disappeared after accepting item two. Preserve item one
    # and distinguish this from a failed assertion or a previous login.
    $lost=[SandboxLab.Ticket]@{Id=[guid]::NewGuid().ToString('N');Project=$head.Project;Suite=$head.Suite
        Snapshot=$reg.snapshot;Origin=$identity.Session;OriginLogon=123;Repeat=3;Channel='sandbox'
        Sequence=$head.Sequence+1;QueuedAt=[datetimeoffset]::UtcNow;ClaimedAt=[datetimeoffset]::UtcNow
        State='failed';Reason='sandboxLost'}
    $lost.Intent=Get-TicketIntent $lost
    $store.Admit($lost)
    $store.SetHead($lost,$true)
    $lostDir=[IO.Directory]::CreateDirectory("$labBase\$($lost.Id)").FullName
    $partial=$outcome.Clone()
    $partial.Remove('archivedAt')
    $partial.Remove('sandboxApproval')
    $partial.lab=$lost.Id
    $partial.console=$identity.Session
    $partial.reason=$lost.Reason
    $partial.inputRemoved=$true
    $partial.jobs=@(1..3|ForEach-Object {[guid]::NewGuid().ToString('N')})
    $partial.epochMs=1
    $partial.results=@(@{id=$partial.jobs[0];guest=@{id=$partial.jobs[0];exitCode=0;elapsedMs=12}})
    $partial.inFlight=@{id=$partial.jobs[1];pid=22;started=[datetime]::UtcNow.ToString('o');firstReceiptMs=28}
    [IO.File]::WriteAllText("$lostDir\result.json",($partial|ConvertTo-Json -Depth 8))
    foreach($receipt in @((Call $one rdp_status @{jobId=$lost.Id} -Reject),
                          (Call $two rdp_wait @{jobId=$lost.Id;waitSeconds=1} -Reject))){
        Check ($receipt.state -ceq 'environmentFailed' -and $receipt.reason -ceq 'sandboxLost' -and
            $receipt.releaseEvidence -ceq 'verifiedVacant' -and $receipt.stopVerified -and $receipt.inputRemoved -and
            $receipt.items.Count -eq 1 -and $receipt.items[0].id -ceq $partial.jobs[0] -and
            $receipt.interruptedItemId -ceq $partial.jobs[1] -and $receipt.notStarted -eq 1 -and
            !$receipt.archived -and !$receipt.waitExpired) 'Wrong interrupted item or lost completed work'
    }
    $partial.inFlight.id=$partial.jobs[0]
    [IO.File]::WriteAllText("$lostDir\result.json",($partial|ConvertTo-Json -Depth 8))
    $broken=Call $one rdp_status @{jobId=$lost.Id} -Reject
    Check (!$broken.interruptedItemId -and $broken.reason -ne 'sandboxLost') 'Mismatched interrupted ID accepted'
    'PASS sandbox loss preserves the completed prefix and rejects a duplicate interrupted ID'
    $head.Origin=$identity.Session
    $head.Id=[guid]::NewGuid().ToString('N')
    $head.Sequence++
    $head.Intent=Get-TicketIntent $head
    $head.State='queued'
    $head.ClaimedAt=$null
    $store.Admit($head)
    Check-SkillWait $head
    $interrupted=Call $one rdp_queue
    Check (!$interrupted.count -and $interrupted.sandbox.items[0].state -eq 'environmentFailed') 'Partial archive broke the queue.'
    $store.SetHead($head,$true)
    $head.Id=[guid]::NewGuid().ToString('N')
    $head.Sequence++
    $head.ClaimedAt=[datetimeoffset]::UtcNow
    $head.Reason='sandboxServiceUnavailable'
    $head.Intent=Get-TicketIntent $head
    $store.Admit($head)
    $store.SetHead($head,$true)
    $early=Get-Content "$labBase\$key\result.json" -Raw|ConvertFrom-Json -DateKind String
    $early.lab=$head.Id
    $early.state='failed'
    $early.results=@()
    $early.stopVerified=$false
    $early.PSObject.Properties.Remove('stagedMs')
    $dir=[IO.Directory]::CreateDirectory("$labBase\$($head.Id)").FullName
    [IO.File]::WriteAllText("$dir\result.json",($early|ConvertTo-Json -Depth 8))
    $unavailable=Call $one rdp_status @{jobId=$head.Id} -Reject
    Check ($unavailable.state -ceq 'environmentFailed' -and $unavailable.beforeCreation -and
        $unavailable.reason -ceq 'sandboxServiceUnavailable' -and !$unavailable.items) 'Service outage reported a failed guest test.'
    $head.Id=[guid]::NewGuid().ToString('N')
    $head.Sequence++
    $head.ClaimedAt=[datetimeoffset]::UtcNow
    $head.State='completed'
    $head.Reason=''
    $head.Intent=Get-TicketIntent $head
    $store.Admit($head)
    $complete=Get-Content "$labBase\$key\result.json" -Raw|ConvertFrom-Json -DateKind String
    $complete.lab=$head.Id
    $dir=[IO.Directory]::CreateDirectory("$labBase\$($head.Id)").FullName
    [IO.File]::WriteAllText("$dir\result.json",($complete|ConvertTo-Json -Depth 8))
    $interrupted=Call $two rdp_queue
    Check ($interrupted.sandbox.items[0].state -ceq 'passed' -and $interrupted.sandbox.items[0].items.Count -eq 1) 'Verified completion unreadable before rename.'
    $store.SetHead($head,$true)
    'PASS explicit zero, bounded and default Skill wait, both interrupted terminal queue states'
    $rdp=[SandboxLab.Ticket]@{Id=[guid]::NewGuid().ToString('N');Channel='rdp';Requested='rdp';Project='sample';Suite='first'
        Origin=$identity.Session;OriginLogon=123;Repeat=1;Snapshot=$reg.snapshot;Sequence=100;State='reserved';QueuedAt=[datetimeoffset]::UtcNow}
    $rdp.Intent=Get-TicketIntent $rdp
    $store.Admit($rdp)
    $plain=@{jobId=$rdp.Id}
    $hint=@{jobId=$rdp.Id;impact='background';userUrgency='normal';neededBy='2031-01-01T00:00:00Z'}
    foreach($arg in $plain,$hint){
        $view=Call $one rdp_status $arg
        Check ($view.channel -ceq 'rdp' -and $view.state -eq 'notSubmitted' -and $view.canResume) 'Hint hid a reservation.'
    }
    $view=Call $two rdp_wait @{jobId=$rdp.Id;userUrgency='normal';waitSeconds=3}
    Check ($view.canResume -and !(Test-Path "$lab\reads.log")) 'Reservation wait queried native status.'
    $store.MarkRdpDispatch($rdp,0)
    foreach($phase in 'unknown','queued'){
        [IO.File]::WriteAllText("$lab\phase",$phase)
        foreach($arg in $plain,$hint){
            $view=Call $one rdp_status $arg -Reject:($phase -eq 'unknown')
            Check ($view.channel -ceq 'rdp' -and $view.id -ceq $rdp.Id -and $view.routing.selected -ceq 'rdp') 'Lost routing with hints.'
            if($phase -eq 'unknown'){Check ($view.state -ceq 'dispatchUnknown' -and $view.canResubmit -eq $false) 'Allowed replay.'}
            else{Check ($view.state -eq 'queued') 'Lost queued state.'}
        }
    }
    Check ((Get-Content "$lab\reads.log" -Last 1) -like '*--user-urgency normal*--impact background*--needed-by 2031*') 'Timing hints lost at native boundary.'
    [IO.File]::WriteAllText("$lab\phase",'slow')
    [IO.File]::WriteAllText("$lab\reads.log",'')
    $wait=Call $two rdp_wait @{jobId=$rdp.Id;userUrgency='normal';waitSeconds=6}
    $queries=@(Get-Content "$lab\reads.log").Count
    Check ($wait.state -eq 'queued' -and $wait.waitExpired -and $wait.queryTimedOut -and $queries -eq 2) 'Final query timeout lost or excessive polls.'
    [IO.File]::AppendAllText("$lab\Session.ps1",[Environment]::NewLine+'function Get-IsolatedConsoleSessionId {0}')
    $q=Call $one rdp_queue
    Check ($q.count -eq 0 -and $q.sandbox.available -eq $false -and $q.sandbox.reason -ceq 'consoleRequired') 'Remote query lost native queue.'
    'PASS hinted reservations, dispatch and wait, two native reads per six-second quiet wait, remote RDP queue'
}finally{
    if($pump){$pump.Dispose()}
    try{Stop-McpTestClient $one}finally{Stop-McpTestClient $two}
    $item=Get-Item -LiteralPath $lab -Force
    if($item.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
        $item.Name -like 'mcp-lanes-*' -and !($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){
        Remove-Item -LiteralPath $item.FullName -Recurse -Force
    }
}
