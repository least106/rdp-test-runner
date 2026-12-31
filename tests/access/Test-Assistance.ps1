#requires -Version 5.1
# A temporary registry, synthetic WTS and a fake scheduler. Never launches a test.
$ErrorActionPreference = 'Stop'
$runner = & "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$runner\Common.ps1"
$parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf = 'rdp-intake-' + [guid]::NewGuid().ToString('N')
$lab = Join-Path $parent $leaf
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$inbox = "$lab\state\inbox\$sid"
$cli = "$lab\rdp-test.ps1"
$ps = Get-RdpPowerShell
function Require($Condition,[string]$Message) { if (!$Condition) { throw $Message } }
function Invoke-TestCli([string[]]$Tokens,[int]$Expected,[string]$ErrorPattern) {
    $ErrorActionPreference = 'Continue'
    $stdout = @(& $ps -NoProfile -NonInteractive -File $cli @Tokens 2> "$lab\errors.log")
    $code = $LASTEXITCODE
    $details = Get-Content -Raw -LiteralPath "$lab\errors.log"
    if ($code -ne $Expected -or ($ErrorPattern -and $details -notlike $ErrorPattern)) {
        throw "Unexpected exit $code for $Tokens. $details $stdout"
    }
    if (!$ErrorPattern) { $stdout -join ' ' | ConvertFrom-Json }
}
$null = New-Item -ItemType Directory -Path $lab
try {
    foreach ($dir in $inbox,"$lab\registry","$lab\snapshots") { [void][IO.Directory]::CreateDirectory($dir) }
    foreach ($file in 'Common.ps1','Session.ps1','Session.cs','Queue.cs','Dispatch.cs','ReviewFingerprints.cs','JobProcess.cs','ProcessActivity.cs','Register-Project.ps1','Queue.ps1','ExitChoices.ps1','rdp-test.ps1') {
        [IO.File]::Copy("$runner\$file","$lab\$file")
    }
    # The coordinator otherwise outlives the synthetic scheduler and can hold
    # its temporary working directory during teardown. Queue tests run it live.
    [IO.File]::AppendAllText("$lab\Queue.ps1",[Environment]::NewLine+
        "function Start-RdpCoordinator { Get-RdpQueueOwner (Get-Process -Id $PID) }")
    [IO.File]::WriteAllText("$lab\AutoDesktop.ps1",@'
function Get-RdpExecutionIdentity { [pscustomobject]@{Session=1;UserSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value} }
function Get-RdpTask {
    # An intake-only test has no real worker. Keep its synthetic RunEx GUID
    # visible to every CLI process, even after the 15 second start window.
    $task = [pscustomobject]@{ Marker="$PSScriptRoot\synthetic.instance" }
    $task | Add-Member ScriptMethod GetInstances {
        if ([IO.File]::Exists($this.Marker)) { [pscustomobject]@{InstanceGuid=[IO.File]::ReadAllText($this.Marker)} }
    }
    $task | Add-Member ScriptMethod RunEx {
        $instance=[guid]::NewGuid()
        [IO.File]::WriteAllText($this.Marker,$instance.ToString())
        [pscustomobject]@{InstanceGuid=$instance}
    }
    $task
}
function Test-RdpTaskBusy { return $false }
function Enter-RdpLifecycle {}
function Exit-RdpLifecycle {}
function Get-IsolatedConsoleSessionId { 1 }
function Get-IsolatedTestSessions {
    [pscustomobject]@{Id=3;UserSid=$identity.UserSid;Account='lab\test';UserName='test';Protocol=2;State=0;Error=''}
}
function Get-RdpSubmissionTarget { (Get-IsolatedTestSessions) }
function Get-RdpHostPath { "$PSScriptRoot\viewer" }
function Get-RdpLiveHost($Path) { if (Test-Path -LiteralPath $Path) { [pscustomobject]@{session=3} } }
'@)
    Write-RdpJson "$lab\runner.json" @{version=1;stateRoot="$lab\state";registryRoot="$lab\registry";snapshotRoot="$lab\snapshots"
        targetSid=$sid;submitterSids=@($sid);taskName='unused'}
    & "$PSScriptRoot\..\support\New-PermissionFixture.ps1" -Destination "$lab\fixture"
    $manifest = "$lab\fixture\desktop-tests.json"
    $null = & "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid
    $select = @('--project','permission-check-023','--suite')
    $report = Invoke-TestCli (@('inspect') + $select + 'admin') 0
    Invoke-TestCli (@('run') + $select + @('native','--cleanup','prompt')) 1 '*interactive session*'
    Invoke-TestCli (@('run') + $select + @('native','--mode','interactive','--session','3','--cleanup','wrong')) 1 '*interactive session*'
    Require ($report.requirements.executionLevel -ceq 'requireAdministrator' -and $report.recommendedMode -eq 'unsupported' -and
        !(Get-ChildItem -LiteralPath $inbox)) 'Inspection missed the manifest or wrote a job.'
    foreach ($suite in 'admin','declared') {
        $r = Invoke-TestCli (@('run') + $select + @($suite,'--mode','assisted')) 1
        Require ($r.reason -eq 'elevationRequired' -and $r.stage -eq 'preflight' -and $r.dispatched -eq $false -and
            $r.state -eq 'environmentFailed' -and !$r.jobDirectory -and !(Test-Path "$inbox\$($r.id).json")) 'Elevation admitted.'
        $status = Invoke-TestCli @('status',$r.id) 1
        Require ($status.id -eq $r.id -and $status.reason -eq $r.reason) 'Lost preflight result.'
        Invoke-TestCli @('resume',$r.id,'--session','3') 1 '*not waiting*'
    }
    'PASS embedded and declared administrator requirements win over assisted mode and cannot resume'
    $retry=[guid]::NewGuid().ToString('N')
    $intake=@('run') + $select + @('native','--mode','assisted','--request-id',$retry)
    $r = Invoke-TestCli $intake 4
    $repeated=Invoke-TestCli $intake 4
    Require ($r.id -ceq $retry -and $repeated.id -ceq $retry) 'Waiting state retry created a new ID.'
    $status = Invoke-TestCli @('status',$r.id) 4
    Require ($status.state -eq 'waitingForUser' -and $status.reason -eq 'manualPreparation' -and $null -eq $status.exitCode) 'Waiting state lost.'
    $cancel = Invoke-TestCli @('cancel',$r.id) 125
    Require ($cancel.state -eq 'cancelled' -and $cancel.reason -eq 'userCancelled' -and !(Test-Path "$inbox\$($r.id).json")) 'Cancelled job dispatched.'
    Invoke-TestCli @('resume',$r.id,'--session','3') 1 '*not waiting*'
    'PASS waiting has no worker or terminal code and cancellation prevents resume'
    $r = Invoke-TestCli (@('run') + $select + 'manual') 4
    Require ($r.reason -eq 'interactiveRequired') 'Manual requirement ignored.'
    Invoke-TestCli @('resume',$r.id) 1 '*requires a dedicated*'
    Invoke-TestCli @('resume',$r.id,'--session','1') 1 '*calling session*'
    Invoke-TestCli @('resume',$r.id,'--session','3','--set','a=b') 1 '*invalid or incomplete*'
    [IO.File]::WriteAllText("$lab\viewer",'managed')
    Invoke-TestCli @('resume',$r.id,'--session','3') 1 '*visible dedicated*'
    [IO.File]::Delete("$lab\viewer")
    $resumed = Invoke-TestCli @('resume',$r.id,'--session','3','--wait','0','--cleanup','prompt') 0
    $request = Read-RdpJson "$inbox\$($r.id).json"
    Require ($resumed.id -eq $r.id -and $resumed.state -eq 'queued' -and $request.interactive -and !$request.managed -and $request.promptForCleanup -and
        $request.targetSessionId -eq 3 -and $request.snapshot -eq $r.snapshot -and $request.mode -eq 'run') 'Resume binding changed.'
    Invoke-TestCli @('resume',$r.id,'--session','3') 1 '*not waiting*'
    $receipt=Read-RdpJson "$inbox\$($r.id).dispatch.json"
    $receipt.time=[DateTimeOffset]::UtcNow.AddMinutes(-1).ToString('o')
    Write-RdpJson "$inbox\$($r.id).dispatch.json" $receipt -Replace
    $pending=Invoke-TestCli @('status',$r.id) 0
    Require ($pending.state -eq 'queued' -and $null -eq $pending.exitCode) 'Active dispatched fixture misidentified as lost.'
    'PASS resume binds the explicit external session once and never accepts replacement parameters'
    $r = Invoke-TestCli (@('run') + $select + @('native','--mode','interactive')) 4
    [IO.File]::WriteAllText("$lab\fixture\revision.txt",'2')
    $null = & "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid -Replace
    Invoke-TestCli @('resume',$r.id,'--session','3') 1 '*snapshot changed*'
    Require (!(Test-Path "$inbox\$($r.id).json")) 'Changed snapshot was scheduled.'
    'PASS changing the registered snapshot invalidates a pending job'
    foreach ($invalid in '<!DOCTYPE a><assembly/>','<broken>') {
        $rejected = $false
        try { $null = Get-RdpExecutionLevel ([Text.Encoding]::UTF8.GetBytes($invalid)) } catch { $rejected = $true }
        Require $rejected 'Unsafe or incomplete XML accepted.'
    }
    $bad = (Read-RdpJson $manifest).suites.manual
    $bad.requiresInteraction = 'false'
    $caught = $false
    try { $null = ConvertTo-RdpSuite $bad "$lab\fixture" 'test' } catch { $caught = $_.Exception.Message -like '*Expected boolean*' }
    Require $caught 'Accepted a non-boolean declaration.'
    'PASS XML and requirement declarations fail closed'
    $args1=@('run')+$select+@('manual','--session','3','--mode','interactive','--wait','0',
        '--cleanup','confirm','--cleanup-app','RequiresAdmin.exe','--cleanup-description')
    Invoke-TestCli ($args1+'One test window') 1 '*matching registered companion*'
    $fileA="$lab\fixture\RequiresAdmin.exe"
    $fileB="$lab\Other Window.exe"
    [IO.File]::Copy($fileA,$fileB)
    $planKey=[guid]::NewGuid().ToString('N')
    $scoped=@('run')+$select+@('manual','--session','3','--mode','interactive','--wait','0',
        '--cleanup','paths','--cleanup-description','Window pair','--request-id',$planKey,'--cleanup-paths')
    foreach($bad in 'Relative.exe',"$fileA|$fileA","$fileA|","$lab\svchost.exe","$lab\..\Other.exe","$lab\*.exe",'\\host\share\ui.exe'){
        Invoke-TestCli ($scoped+$bad) 1 '*'
    }
    $null=Invoke-TestCli ($scoped+"$fileA|$fileB") 0
    $req=if (Test-Path "$inbox\$planKey.json"){Read-RdpJson "$inbox\$planKey.json"}else{(Read-RdpJson "$inbox\$planKey.turn.json").request}
    Require ($req.cleanupGraceSeconds -eq 60) 'Missing default grace period.'
    Require (!$req.trackDelivery) 'Legacy submissions must not acquire a new question.'
    Invoke-TestCli ($scoped+"$fileA|$fileB"+@('--delivery','tracked')) 1 '*different submission*'
    Invoke-TestCli ($scoped+"$fileA|$fileB"+@('--delivery','auto')) 1 '*--delivery tracked*'
    Invoke-TestCli (@('run')+$select+@('manual','--session','3','--mode','interactive','--delivery','tracked')) 1 '*--delivery tracked*'
    $null=Invoke-TestCli ($scoped+"$fileA|$fileB"+@('--cleanup-grace','60')) 0
    Invoke-TestCli ($scoped+"$fileA|$fileB"+@('--cleanup-grace','0')) 1 '*different submission*'
    foreach($bad in '301','-1','1.5','1e1'){
        Invoke-TestCli ($scoped+"$fileA|$fileB"+@('--cleanup-grace',$bad)) 1 '*--cleanup-grace*'
    }
    Invoke-TestCli (@('run')+$select+@('manual','--session','3','--mode','interactive','--cleanup-grace','1')) 1 '*--cleanup-grace*'
    'PASS default handoff time, bounds, explicit target requirement and request identity'
    $files=$req.confirmCleanup.targets
    Require ($files.Count -eq 2 -and !$req.confirmCleanup.image -and $files[0].path -ceq $fileA -and
        $files[1].image -ceq 'Other Window.exe' -and $files[1].sha256 -ceq (Get-FileHash $fileB).Hash) 'Per-run list not bound.'
    $null=Invoke-TestCli ($scoped+"$fileA|$fileB") 0
    Invoke-TestCli ($scoped+$fileA) 1 '*different submission*'
    [IO.File]::AppendAllText($fileB,'modified')
    Invoke-TestCli ($scoped+"$fileA|$fileB") 1 '*different submission*'
    $info=Invoke-TestCli (@('inspect')+$select+'manual') 0
    Require (!$info.cleanupTarget) 'Temporary paths turned into a registration.'
    'PASS per-run paths require local distinct applications and bind every path and hash without changing registration'
    $null=& "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid -Replace -CleanupSuite manual -CleanupApp RequiresAdmin.exe
    Invoke-TestCli ($scoped+$fileA) 1 '*without a registered*'
    $info=Invoke-TestCli (@('inspect')+$select+'manual') 0
    Require ($info.cleanupTarget.sha256 -ceq (Get-FileHash "$lab\fixture\RequiresAdmin.exe").Hash) 'Unexpected target hash.'
    Invoke-TestCli ($args1+'invalid/path') 1 '*short single-line*'
    $key=[guid]::NewGuid().ToString('N')
    $q=Invoke-TestCli ($args1+@('One test window','--request-id',$key,'--cleanup-grace','0','--delivery','tracked')) 0
    $req=if (Test-Path "$inbox\$key.json"){Read-RdpJson "$inbox\$key.json"}else{(Read-RdpJson "$inbox\$key.turn.json").request}
    Require ($req.trackDelivery -is [bool] -and $req.trackDelivery) 'Tracked delivery missing on interactive submission.'
    Invoke-TestCli ($args1+@('One test window','--request-id',$key,'--cleanup-grace','0')) 1 '*different submission*'
    Require ($req.cleanupGraceSeconds -eq 0 -and $null -ne $req.cleanupGraceSeconds) 'Immediate handoff was dropped.'
    Require ($req.confirmCleanup.image -ceq 'RequiresAdmin.exe' -and $req.confirmCleanup.description -ceq 'One test window' -and
        $req.confirmCleanup.registration -ceq $info.cleanupTarget.registration -and !$req.promptForCleanup) 'Confirmation lost.'
    Invoke-TestCli ($args1+@('Other window','--request-id',$key,'--cleanup-grace','0','--delivery','tracked')) 1 '*different submission*'
    'PASS exact companion registration, preflight, safe purpose and immutable request intent'
} finally {
    $resolved = (Get-Item -LiteralPath $lab).FullName
    if ([IO.Path]::GetDirectoryName($resolved) -ieq $parent -and [IO.Path]::GetFileName($resolved) -ceq $leaf) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
