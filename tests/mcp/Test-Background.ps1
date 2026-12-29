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
if($args[0] -ne 'queue'){throw 'Unexpected native dispatch.'}
'{"count":0,"items":[],"paused":false,"handoffBlocked":false}'
'@)
    [IO.File]::WriteAllText("$lab\SandboxPump.ps1","throw 'No pump in offline test.'")
    [IO.File]::AppendAllText("$lab\Session.ps1",[Environment]::NewLine + @'
function Get-RdpLogonTime {123}
function Get-IsolatedConsoleSessionId {[Diagnostics.Process]::GetCurrentProcess().SessionId}
'@)
    [IO.File]::AppendAllText("$lab\Sandbox.ps1",[Environment]::NewLine + @'
function Get-LabPackage {@{InstallLocation=$PSScriptRoot}}
function Get-LabInstances {}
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
    Check ((@($plan,$first,$q,$pending,$end,$done)|ConvertTo-Json -Depth 10) -notmatch 'mcp-lanes-|S-1-5-|grantId|approvalId|sandboxApproval') 'Private fields returned.'
    'PASS dual-lane schemas, local approval, plan, shared queue, replay, wait, revocation and cancellation'
}finally{
    if($pump){$pump.Dispose()}
    try{Stop-McpTestClient $one}finally{Stop-McpTestClient $two}
    $item=Get-Item -LiteralPath $lab -Force
    if($item.Parent.FullName -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
        $item.Name -like 'mcp-lanes-*' -and !($item.Attributes -band [IO.FileAttributes]::ReparsePoint)){
        Remove-Item -LiteralPath $item.FullName -Recurse -Force
    }
}
