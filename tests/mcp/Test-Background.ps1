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
if($Action -in 'plan','submit'){
    $space=[runspace]::DefaultRunspace.InstanceId
    if($global:McpTestTouched){throw 'Previous request scope survived.'}
    $global:McpTestTouched=$true
    [IO.File]::AppendAllText("$PSScriptRoot\clients.log","$PID $space $Action $RequestId"+[Environment]::NewLine)
}
'@)
    [IO.File]::AppendAllText("$lab\Sandbox.ps1",[Environment]::NewLine + @'
function Get-LabPackage {
    [IO.File]::AppendAllText("$PSScriptRoot\calls.log","P")
    if([IO.File]::Exists("$PSScriptRoot\hold.$RequestId")){
        [IO.File]::WriteAllText("$PSScriptRoot\entered",$PID)
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while([IO.File]::Exists("$PSScriptRoot\hold.$RequestId")){
            if($clock.Elapsed.TotalSeconds -gt 15){throw 'Unreleased test hold.'}
            Start-Sleep -Milliseconds 30
        }
    }
    if([IO.File]::Exists("$PSScriptRoot\package.error")){throw [IO.File]::ReadAllText("$PSScriptRoot\package.error")}
    @{InstallLocation=$PSScriptRoot}
}
function Get-LabInstances {
    if([IO.File]::Exists("$PSScriptRoot\list.error")){throw "Private inventory path $PSScriptRoot"}
    if([IO.File]::Exists("$PSScriptRoot\delay")){Start-Sleep -Milliseconds 550}
}
'@)
    . "$lab\Channels.ps1"
    $pump=$store.TryPump()
    # pwsh may preload Roslyn from its non-interactive JIT profile even for
    # an empty script. Capture the baseline before entering the real server
    # and independently verify which process compiled the kit.
    $kit="$lab\kit"
    Copy-Item -LiteralPath "$PSScriptRoot\..\..\skills\rdp-test-runner\scripts" -Destination $kit -Recurse
    [IO.File]::WriteAllText("$kit\Observed.ps1",@'
param([string]$InstallRoot)
$loaded=[AppDomain]::CurrentDomain.GetAssemblies().GetName().Name -like 'Microsoft.CodeAnalysis*'
[IO.File]::WriteAllLines("$InstallRoot\preloaded.txt",[string[]]@($loaded))
& "$PSScriptRoot\Start-RdpMcp.ps1" -InstallRoot $InstallRoot
'@)
    [IO.File]::AppendAllText("$kit\Build-Mcp.ps1",[Environment]::NewLine+'[IO.File]::WriteAllText("$InstallRoot\compiler.pid",[string]$PID)')
    $one=Start-McpTestClient -InstallRoot $lab -Entry "$kit\Observed.ps1"
    $compilerId=[int][IO.File]::ReadAllText("$lab\compiler.pid")
    Check ($compilerId -gt 0 -and $compilerId -ne $one.Process.Id -and !(Get-Process -Id $compilerId -ErrorAction SilentlyContinue)) 'Compiler did not exit before handshake.'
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
    $preview=Call $one rdp_plan $request -Reject
    Check ($decision.mcpTiming.mode -ceq 'new' -and $preview.mcpTiming.mode -ceq 'reused') "Unexpected admission modes: $($decision.mcpTiming.mode), $($preview.mcpTiming.mode)."
    $baseline=[IO.File]::ReadAllLines("$lab\preloaded.txt")
    $one.Process.Refresh()
    $added=@($one.Process.Modules | Where-Object {
        $_.ModuleName -like 'Microsoft.CodeAnalysis*.dll' -and [IO.Path]::GetFileNameWithoutExtension($_.ModuleName) -notin $baseline
    })
    Check (!$added.Count) "MCP loaded compiler assemblies: $($added.ModuleName -join ', ')."
    $recorded=@(Get-Content "$lab\clients.log")
    Check ($preview.reason -ceq 'sandboxApprovalRequired' -and $recorded.Count -eq 2 -and
        $recorded[0].StartsWith("$($one.Process.Id) ") -and
        ($recorded[0] -replace ' Submit ',' Plan ') -ieq $recorded[1]) 'Expected one server and runspace, with a fresh script scope.'
    $bad=$request.Clone()
    $bad.McpInProcess=$true
    Check ((Call $one rdp_submit $bad -Reject).reason -eq 'invalidArguments') 'Transport switch exposed to a tool.'
    'PASS repeated submissions and plans share the server runspace without retaining request variables'
    # No request has run on this client yet. An update in that gap must not
    # pair the cached types with a digest first taken after the update.
    $stale=Start-McpTestClient -InstallRoot $lab
    $originalSource=[IO.File]::ReadAllBytes("$lab\LaneStore.cs")
    try{
        [IO.File]::AppendAllText("$lab\LaneStore.cs",[Environment]::NewLine+'// Before first use.')
        $stalePlan=Call $stale rdp_plan $request -Reject
        Check ($stalePlan.reason -ceq 'sandboxApprovalRequired' -and $stalePlan.mcpTiming.mode -ceq 'cli' -and
            !(Get-Content "$lab\clients.log" -Tail 1).StartsWith("$($stale.Process.Id) ")) 'Precompiled code survived a startup upgrade.'
    }finally{
        [IO.File]::WriteAllBytes("$lab\LaneStore.cs",$originalSource)
        Stop-McpTestClient $stale
    }
    'PASS compiler exits before service and a changed helper before first use forces the CLI'
    $warm=$request.Clone()
    $warm.channel='sandbox'
    $warm.reuseGroup=[guid]::NewGuid().ToString('N')
    $warm.requestId=[guid]::NewGuid().ToString('N')
    $warm.endReuse=$true
    Check ((Call $one rdp_submit $warm -Reject).reason -ceq 'sandboxApprovalRequired') 'Reuse weakened approval.'
    foreach($delta in @(@{channel='auto'},@{load='normal'},@{repeat=2},@{network='any'},@{reuseGroup='0'*32})){
        $bad=$warm.Clone()
        foreach($k in $delta.Keys){$bad[$k]=$delta[$k]}
        Check ((Call $one rdp_submit $bad -Reject).reason -ceq 'invalidArguments') 'Ambiguous reuse parameters accepted.'
    }
    $grant=& "$lab\Set-SandboxApproval.ps1" -Action Grant -Project sample -Suite first -Snapshot $reg.snapshot
    $explicit=$request.Clone()
    $explicit.channel='sandbox'
    # Close the transport request while the installed CLI is inside admission.
    # An overlapping read must still finish. The admission must complete only once.
    $overlap=$explicit.Clone()
    $overlap.requestId=[guid]::NewGuid().ToString('N')
    $hold="$lab\hold.$($overlap.requestId)"
    [IO.File]::WriteAllText($hold,'')
    $one.Sequence++
    $rpc=$one.Sequence
    Send-McpTestMessage $one @{jsonrpc='2.0';id=$rpc;method='tools/call';params=@{name='rdp_submit';arguments=$overlap}}
    try{
        $clock=[Diagnostics.Stopwatch]::StartNew()
        while(![IO.File]::Exists("$lab\entered") -and $clock.Elapsed.TotalSeconds -lt 8){Start-Sleep -Milliseconds 40}
        Check ([IO.File]::ReadAllText("$lab\entered") -eq $one.Process.Id) 'Admission ran in an unexpected process.'
        Send-McpTestMessage $one @{jsonrpc='2.0';method='notifications/cancelled';params=@{requestId=$rpc}}
        $concurrent=Call $one rdp_plan $explicit
        Check ($concurrent.channel -eq 'sandbox' -and $concurrent.mcpTiming.mode -ceq 'cli' -and !$store.Find($overlap.requestId)) 'Overlapping plan stalled behind admission.'
    }finally{[IO.File]::Delete($hold)}
    $clock.Restart()
    while(!$store.Find($overlap.requestId) -and $clock.Elapsed.TotalSeconds -lt 8){Start-Sleep -Milliseconds 40}
    $original=$store.Find($overlap.requestId)
    $replay=Call $one rdp_submit $overlap
    Check ($original -and $replay.sequence -eq $original.Sequence -and $store.Pending().Length -eq 1 -and
        [IO.File]::ReadAllText("$lab\calls.log") -ceq 'PP') 'Cancelled transport lost or replayed the original job.'
    $original.State='cancelled'
    $store.SetHead($original,$true)
    'PASS overlapped planning, transport interruption and admission replay with one ticket'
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
    [IO.File]::WriteAllText("$lab\calls.log",'')
    [IO.File]::WriteAllText("$lab\delay",'')
    try{$admitted=Call $one rdp_submit $warm}finally{[IO.File]::Delete("$lab\delay")}
    $same=Call $two rdp_submit $warm
    $current=$store.Find($warm.requestId)
    $times=$admitted.submissionMs
    $sum=($times.PSObject.Properties|Where-Object Name -notin 'toQueue','process'|Measure-Object Value -Sum).Sum
    Check ($times.inventory -ge 500 -and $times.sample -ge 180 -and $times.toQueue -eq $sum -and
        $current.SubmissionMs['toQueue'] -eq $times.toQueue -and $same.submissionMs.toQueue -eq $times.toQueue -and
        $null -ne $admitted.ticketWriteMs -and $null -eq $same.ticketWriteMs -and
        [IO.File]::ReadAllText("$lab\calls.log") -ceq 'P') 'Lost pre-admission delay, stale sample or repeated preflight.'
    'PASS explicit sandbox latency, slow RPC resampling, single package lookup and durable replay metrics'
    $mt=$admitted.mcpTiming
    Check ($mt.mode -ceq 'reused' -and $mt.elapsedMs -ge $times.toQueue -and $mt.elapsedMs -ge $mt.prepareMs -and
        $mt.maxTimerDelayMs -le $mt.elapsedMs -and $same.mcpTiming.mode -ceq 'reused') 'Transport timing was stale or omitted.'
    foreach($part in 'dispatchMs','prepareMs','elapsedMs','processCpuMs','gcPauseMs','maxTimerDelayMs'){
        Check ($mt.$part -is [long] -and $mt.$part -ge 0) "Missing or invalid $part."
    }
    Check (!(Call $two rdp_status @{jobId=$warm.requestId}).mcpTiming) 'Per-call timing leaked into ticket status.'
    'PASS per-call latency and process counters remain separate from stored ticket timings'
    Check ($current.ReuseGroup -ceq $warm.reuseGroup -and $current.EndReuse -and $admitted.endReuse -and
        $admitted.instanceRequestId -ceq $warm.requestId -and !$admitted.reused -and
        !$admitted.reuseGroup -and $admitted.sequence -eq $same.sequence) 'Reuse intent or public projection changed.'
    $bad=$warm.Clone()
    $bad.endReuse=$false
    Check ((Call $two rdp_submit $bad -Reject).reason -eq 'requestConflict') 'End marker was not bound.'
    $current.State='running'
    $current.ClaimedAt=[datetimeoffset]::UtcNow
    $store.SetHead($current,$false)
    $interim=[IO.Directory]::CreateDirectory("$labBase\$($current.Id)").FullName
    [IO.File]::WriteAllText("$interim\tested.json",'{}')
    $tested=Call $two rdp_wait @{jobId=$current.Id;until='tested';waitSeconds=5}
    Check ($tested.tested -and $tested.state -ceq 'running' -and !$tested.waitExpired -and !$tested.stopVerified) 'Interim state mistaken for a release.'
    $current.State='cancelled'
    $store.SetHead($current,$true)
    'PASS sandbox reuse requires a grant, validates the group, binds retries and separates testing from release'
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
    $quiet=[Diagnostics.Stopwatch]::StartNew()
    $lastSpace=((Get-Content "$lab\clients.log" -Tail 1) -split ' ')[1]
    $hinted=Call $one rdp_status @{jobId=$id;impact='background'}
    Check ($hinted.channel -ceq 'sandbox' -and $hinted.id -ceq $id) 'RDP hints misrouted a sandbox query.'
    $pending=Call $two rdp_wait @{jobId=$id;waitSeconds=1;userUrgency='normal'}
    Check ($pending.waitExpired -and $pending.state -eq 'queued') 'Lost waiting job.'
    $head=$store.Find($id)
    Assert-SandboxRequest $head
    $verified=Resolve-RdpSuite $cfg sample first $sid
    $previous=Read-RdpJson "$lab\registry\sample.json"
    $moved=Read-RdpJson "$lab\registry\sample.json"
    $moved.manifest='other.json'
    Write-RdpJson "$lab\registry\sample.json" $moved -Replace
    $refused=$false
    try{Assert-SandboxRequest $head $verified}catch{$refused=$_.Exception.Message -match 'registration changed'}
    finally{Write-RdpJson "$lab\registry\sample.json" $previous -Replace}
    Check $refused 'Reused a changed registration during admission.'
    $null=& "$lab\Set-SandboxApproval.ps1" -Action Revoke -Project sample -Suite first -GrantId $grant.grantId
    $probe=$explicit.Clone()
    $probe.requestId=[guid]::NewGuid().ToString('N')
    Check ((Call $one rdp_submit $probe -Reject).reason -ceq 'sandboxApprovalRequired' -and
        !$store.Find($probe.requestId)) 'The live MCP cached an old approval.'
    # Compiled types survive a PowerShell reset. Simulate a same-version upgrade.
    $savedBudget=[IO.File]::ReadAllBytes("$lab\HostBudget.cs")
    [IO.File]::AppendAllText("$lab\HostBudget.cs",[Environment]::NewLine+'// Replaced installed source.')
    $probe.requestId=[guid]::NewGuid().ToString('N')
    $blocked=Call $one rdp_plan $probe -Reject
    $latest=Get-Content "$lab\clients.log" -Tail 1
    Check ($blocked.reason -ceq 'sandboxApprovalRequired' -and $latest.EndsWith($probe.requestId) -and
        !$latest.StartsWith("$($one.Process.Id) ")) 'Used stale loaded types after an upgrade.'
    [IO.File]::WriteAllBytes("$lab\HostBudget.cs",$savedBudget)
    'PASS permission revocation is effective immediately and installation changes retire the warm path'
    $refused=$false
    try{Assert-SandboxRequest $head}catch{if($_.Exception.Message -notmatch 'approval missing'){throw};$refused=$true}
    Check $refused 'Revoked permit remained usable.'
    $refused=$false
    try{Assert-SandboxRequest $head $verified}catch{$refused=$_.Exception.Message -match 'approval missing'}
    Check $refused 'A grant revoked during inventory survived pre-admission validation.'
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
    # Independent requests from one sandbox have one-item receipts. Status
    # and wait must both surface host failures as errors, including when
    # the guest returned success and cleanup or receipt collection failed.
    foreach($why in 'sandboxLost','receiptCollectionFailed','cleanupFailed'){
        $row=[SandboxLab.Ticket]@{Id=[guid]::NewGuid().ToString('N');Project=$lost.Project;Suite=$lost.Suite
            Snapshot=$reg.snapshot;Origin=$identity.Session;OriginLogon=123;Repeat=1;Channel='sandbox'
            Requested='sandbox';Network='offline';Load='light';EffectiveLoad='light'
            Sequence=($head.Sequence+1);QueuedAt=[datetimeoffset]::UtcNow;ClaimedAt=[datetimeoffset]::UtcNow
            ReuseGroup=[guid]::NewGuid().ToString('N');State='failed';Reason=$why}
        $slot=[guid]::NewGuid().ToString('N')
        if($why -ne 'cleanupFailed'){$row.ReuseOwner=$key;$row.ReuseJob=$slot}
        $head.Sequence++
        $row.Intent=Get-TicketIntent $row
        $store.Admit($row)
        $store.SetHead($row,$true)
        $record=$partial.Clone()
        $record.lab=$row.Id
        $record.reason=$why
        $record.reuseOwner=$row.ReuseOwner
        $record.jobs=@($slot)
        $record.stagedMs=3
        if($why -eq 'sandboxLost'){
            $record.inFlight=@{id=$slot;pid=42;started='started';firstReceiptMs=8}
            $record.results=@()
        }else{
            $record.Remove('inFlight')
            $record.Remove('releaseEvidence')
            $record.inputRemoved=$why -ne 'cleanupFailed'
            $record.results=@(@{id=$slot;guest=@{id=$slot;exitCode=0;elapsedMs=12}})
        }
        $folder=[IO.Directory]::CreateDirectory("$labBase\$($row.Id)").FullName
        [IO.File]::WriteAllText("$folder\result.json",($record|ConvertTo-Json -Depth 8))
        foreach($receipt in @((Call $one rdp_status @{jobId=$row.Id} -Reject),
                              (Call $two rdp_wait @{jobId=$row.Id;waitSeconds=1} -Reject))){
            Check ($receipt.id -ceq $row.Id -and $receipt.state -ceq 'environmentFailed' -and
                $receipt.reason -ceq $why -and $receipt.stopVerified -and !$receipt.waitExpired -and
                $receipt.reused -eq [bool]$row.ReuseOwner) "Incorrect environment status for $why"
            if($why -eq 'sandboxLost'){
                Check ($receipt.interruptedItemId -ceq $slot -and $receipt.notStarted -eq 0 -and
                    $receipt.instanceRequestId -ceq $key -and $receipt.releaseEvidence -ceq 'verifiedVacant' -and
                    $receipt.items.Count -eq 0) 'Wrong lost slot'
            }else{
                Check ($receipt.items.Count -eq 1 -and $receipt.items[0].exitCode -eq 0 -and
                    $receipt.inputRemoved -eq $record.inputRemoved) 'Host error lost guest outcome'
            }
        }
        "PASS status and wait distinguish $why from assertion failure"
    }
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
    # Status and wait on the second connection should not keep its admission
    # runspace open. The real idle deadline elapses during the checks above.
    if($quiet.ElapsedMilliseconds -lt 32000){Start-Sleep -Milliseconds (32000-$quiet.ElapsedMilliseconds)}
    $probe.requestId=[guid]::NewGuid().ToString('N')
    $wake=Call $two rdp_plan $probe -Reject
    $currentSpace=(Get-Content "$lab\clients.log" -Tail 1) -split ' '
    Check ($wake.mcpTiming.mode -ceq 'new' -and $wake.reason -ceq 'sandboxApprovalRequired' -and
        $currentSpace[0] -eq $two.Process.Id -and $currentSpace[1] -ne $lastSpace -and
        $currentSpace[3] -ceq $probe.requestId -and !$store.Find($probe.requestId)) 'Idle restart lost isolation or reused a previous grant.'
    Check ((Call $two rdp_plan $probe -Reject).mcpTiming.mode -ceq 'reused') 'Reopened runspace was not reusable.'
    'PASS idle release and reopening on the same transport preserve approval and request isolation'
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
