#requires -Version 5.1
# A temporary registry, no session access and a scheduler that always throws. Never launches a test.
$ErrorActionPreference = 'Stop'
$runner = & "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$runner\Common.ps1"
$parent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf = 'rdp-approval-' + [guid]::NewGuid().ToString('N')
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
    foreach ($file in 'Common.ps1','Session.ps1','Session.cs','Queue.cs','Dispatch.cs','ReviewFingerprints.cs','JobProcess.cs','Register-Project.ps1','Queue.ps1','ExitChoices.ps1','rdp-test.ps1','Set-AutoApproval.ps1','WorkerSupport.ps1') {
        [IO.File]::Copy("$runner\$file","$lab\$file")
    }
    [IO.File]::WriteAllText("$lab\AutoDesktop.ps1",@'
function Get-RdpExecutionIdentity { [pscustomobject]@{Session=1;UserSid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value} }
function Get-RdpTask { if ($command -ne 'refresh') { throw 'Reached scheduling.' }; return 'synthetic' }
function Test-RdpTaskBusy { return $false }
function Enter-RdpLifecycle {}
function Exit-RdpLifecycle {}
'@)
    Write-RdpJson "$lab\runner.json" @{version=1;stateRoot="$lab\state";registryRoot="$lab\registry";snapshotRoot="$lab\snapshots"
        targetSid=$sid;submitterSids=@($sid);taskName='unused'}
    $cfg = Read-RdpJson "$lab\runner.json"
    . "$lab\WorkerSupport.ps1"
    & "$PSScriptRoot\..\support\New-PermissionFixture.ps1" -Destination "$lab\fixture"
    $dir = "$lab\fixture"
    $manifest = "$dir\desktop-tests.json"
    $xml = [IO.File]::ReadAllText("$dir\Sample.manifest").Replace('requireAdministrator','asInvoker')
    [IO.File]::WriteAllText("$dir\TestApp.manifest",$xml)
    . "$runner\AutoDesktop.ps1"
    $compiler = Join-Path (Get-RdpFrameworkDirectory) 'csc.exe'
    & $compiler /nologo /target:winexe "/win32manifest:$dir\TestApp.manifest" "/out:$dir\TestApp.exe" "$dir\Sample.cs"
    if ($LASTEXITCODE) { throw 'Compilation failed.' }
    $suite = @{executable='TestApp.exe';workingDirectory='.';timeoutSeconds=5;arguments=@('default')
        argumentOverrides=@{label=@{index=0;values=@('default','alternative')}}}
    $doc = Read-RdpJson $manifest
    $doc.project = 'approval-test'
    $doc.suites | Add-Member NoteProperty normal $suite
    $doc.suites | Add-Member NoteProperty other $suite
    Write-RdpJson $manifest $doc -Replace
    $registered = & "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid | ConvertFrom-Json
    $hash = $registered.snapshot
    $tool = "$lab\Set-AutoApproval.ps1"
    $scope = @{Project='approval-test';Suite='normal';Snapshot=$hash}
    $select = @('--project','approval-test','--suite','normal')
    $run = @('run') + $select + @('--approval','auto')
    function Assert-Denied([string[]]$Tokens,[string]$Reason) {
        $denied = Invoke-TestCli $Tokens 1
        Require ($denied.state -eq 'environmentFailed' -and $denied.autoApproval.reason -ceq $Reason -and !$denied.dispatched -and
            !$denied.autoApproved -and ![IO.File]::Exists("$inbox\$($denied.id).json")) "Unexpected approval: $Reason"
        return $denied.id
    }
    $id = Assert-Denied $run 'approvalRequired'
    $blocked = Invoke-TestCli @('status',$id) 1
    Require ($blocked.reason -eq 'approvalRequired' -and $blocked.stage -eq 'preflight') 'Approval failure not queryable.'
    Invoke-TestCli @('resume',$id,'--session','3') 1 '*not waiting*'
    foreach ($case in 'native','admin','manual','declared') {
        $failed = $false
        try { $null = & $tool -Action Grant -Snapshot $hash -Project approval-test -Suite $case }
        catch { $failed = $_.Exception.Message -like 'Ineligible*' }
        Require $failed "Granted $case."
    }
    foreach ($value in $xml.Replace('false','true'),$xml.Replace('asInvoker','highestAvailable')) {
        $ui = $false
        $level = Get-RdpExecutionLevel ([Text.Encoding]::UTF8.GetBytes($value)) ([ref]$ui)
        $decision = Get-RdpAutoApproval $cfg 'approval-test' 'normal' $sid @{} @{executionLevel=$level;uiAccess=$ui} $null
        Require ($decision.reason -eq 'unverifiedPermissions') 'UI access or highestAvailable admitted.'
    }
    'PASS no implicit grants for scripts, UI access, elevation, interaction or unspecified consent'
    $null = & $tool -Action Grant @scope
    $report = Invoke-TestCli (@('inspect') + $select) 0
    $grant = $report.autoApproval.grantId
    Require ($report.autoApproval.approved -and $grant) 'Grant not found.'
    Invoke-TestCli $run 1 '*Reached scheduling*'
    $null = Assert-Denied (@('run','--project','approval-test','--suite','other','--approval','auto')) 'approvalRequired'
    $null = Assert-Denied ($run + @('--set','label=alternative')) 'argumentsChanged'
    Invoke-TestCli ($run + @('--session','3')) 1 '*requires managed*'
    Invoke-TestCli ($run + @('--mode','assisted')) 1 '*requires managed*'
    Invoke-TestCli ($run + @('--desktop','existing')) 1 '*requires managed*'
    Invoke-TestCli (@('run') + $select + @('--mode','interactive','--desktop','existing')) 1 '*--mode interactive --session*alone to wait*'
    'PASS explicit grant binds the specific suite and rejects overrides and external sessions before scheduling'
    $request = [pscustomobject]@{project='approval-test';suite='normal';snapshot=$hash;overrides=[pscustomobject]@{}
        managed=$true;interactive=$false;requireAutoApproval=$true;approvalId=$grant}
    $context = [pscustomobject]@{Config=$cfg;Bound=$null;Requirements=$null;SubmitterSid=$sid;Request=$request;Result=@{}}
    $null = Resolve-RdpBoundSuite $context $cfg
    Require $context.Result.autoApproved 'Worker did not check approval.'
    function Reject-Worker {
        $refused = $false
        try { Assert-RdpAutoApproval $context } catch { $refused = $true }
        Require ($refused -and !$context.Result.autoApproved -and $context.Result.reason -eq 'approvalRequired') 'Worker accepted a changed grant.'
    }
    $request.managed=$false; Reject-Worker; $request.managed=$true
    $request.overrides=[pscustomobject]@{label='alternative'}; Reject-Worker; $request.overrides=[pscustomobject]@{}
    $context.SubmitterSid='S-1-5-18'; Reject-Worker; $context.SubmitterSid=$sid
    $null = & $tool -Action Revoke @scope
    Reject-Worker
    $null = & $tool -Action Grant @scope
    Reject-Worker
    'PASS worker rechecks execution scope, identities, revocation and reissued grants before launch'
    $null = & "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid -Replace
    $null = Assert-Denied $run 'approvalMismatch'
    $null = & $tool -Action Revoke @scope
    [IO.File]::WriteAllText("$dir\revision.txt",'changed')
    $null = & "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid -Replace
    $failed = $false
    try { $null = & $tool -Action Grant @scope } catch { $failed = $_.Exception.Message -like 'Snapshot differs*' }
    Require $failed 'Stale snapshot approved.'
    'PASS even identical re-registration invalidates consent and a changed snapshot needs review'

    $projectRoot = "$lab\workspace"
    $null = [IO.Directory]::CreateDirectory("$projectRoot\build")
    $candidate = "$projectRoot\candidate"
    Copy-Item -LiteralPath $dir -Destination $candidate -Recurse
    $nextManifest = "$candidate\desktop-tests.json"
    $entry = "$projectRoot\build\recipe.txt"
    $output = "$projectRoot\build\TestApp.exe"
    [IO.File]::WriteAllText($entry,'recipe')
    [IO.File]::Copy("$dir\TestApp.exe",$output)
    $original = Read-RdpJson "$lab\registry\approval-test.json"
    $scope.Snapshot = $original.snapshot
    $build = @{Scope='Project';ProjectRoot=$projectRoot;BuildEntry='build\recipe.txt';BuildOutput='build\TestApp.exe'}
    $projectGrant = & $tool -Action Grant @scope @build | ConvertFrom-Json
    Require ($projectGrant.approved -and $projectGrant.scope -eq 'project') 'Missing project grant.'
    $refresh = @('refresh','--project',$nextManifest,'--suite','normal')
    $null = Assert-Denied @('run','--project','approval-test','--suite','other','--approval','auto') 'approvalRequired'
    $null = Assert-Denied ($run + @('--set','label=alternative')) 'argumentsChanged'
    $mismatch = $false
    try { $null = & $tool -Action Grant @scope } catch { $mismatch = $_.Exception.Message -like '*scope*' }
    Require $mismatch 'Overwrote a project grant with a snapshot grant.'
    'PASS project authorization stays scoped to one case, command template and explicit policy'
    [IO.File]::WriteAllText("$projectRoot\Sample.cs",'class Rebuilt { static int Main() { return 87; } }')
    & $compiler /nologo /target:winexe "/win32manifest:$dir\TestApp.manifest" "/out:$output" "$projectRoot\Sample.cs"
    if ($LASTEXITCODE) { throw 'Rebuild failed.' }
    $null = Assert-Denied $run 'buildOutputChanged'
    Invoke-TestCli $refresh 1 '*buildOutputChanged*'
    [IO.File]::Copy($output,"$candidate\TestApp.exe",$true)
    $refreshed = Invoke-TestCli $refresh 0
    $new = Invoke-TestCli (@('inspect') + $select) 0
    Require ($refreshed.refreshed -and !$refreshed.dispatched -and $new.snapshot -ne $original.snapshot -and
        $new.snapshot -eq $refreshed.snapshot -and $new.autoApproval.approved -and $new.autoApproval.scope -eq 'project' -and
        $new.autoApproval.grantId -ceq $projectGrant.grantId) 'New build did not inherit the exact grant.'
    $request.approvalId = $projectGrant.grantId
    $request.snapshot = $new.snapshot
    $null = Resolve-RdpBoundSuite $context $cfg
    Require ($context.Result.autoApproved -and $context.Result.approvalScope -eq 'project') 'Worker rejected approved refresh.'
    'PASS a recompiled EXE produces a different immutable snapshot under the same project grant'

    $before = Get-FileHash "$lab\registry\approval-test.json"
    $unchanged = Invoke-TestCli $refresh 0
    Require (!$unchanged.refreshed -and $unchanged.snapshot -eq $refreshed.snapshot -and
        (Get-FileHash $before.Path).Hash -eq $before.Hash) 'Identical refresh replaced the registration.'
    'PASS unchanged builds preserve the current registration and do not duplicate the snapshot'
    $dirs = @([IO.Directory]::EnumerateDirectories($cfg.snapshotRoot)).Count
    [IO.File]::WriteAllText($entry,'changed')
    Invoke-TestCli $refresh 1 '*buildEntryChanged*'
    Reject-Worker
    [IO.File]::WriteAllText($entry,'recipe')
    Invoke-TestCli @('refresh','--project',$manifest,'--suite','normal') 1 '*approved project root*'
    foreach ($field in 'arguments','executable','environment','timeoutSeconds','requiresInteraction','requiresAdministrator') {
        $copy = Read-RdpJson $manifest
        $def = $copy.suites.normal
        $message = '*snapshotLayoutChanged*'
        switch ($field) {
            arguments { $def.arguments=@('alternative') }
            executable { $def.executable='RequiresAdmin.exe'; $message='*elevationRequired*' }
            environment { $def | Add-Member NoteProperty environment @{FLAG='1'} }
            timeoutSeconds { $def.timeoutSeconds=22 }
            requiresInteraction { $def | Add-Member NoteProperty requiresInteraction $true; $message='*interactiveRequired*' }
            requiresAdministrator { $def | Add-Member NoteProperty requiresAdministrator $true; $message='*elevationRequired*' }
        }
        Write-RdpJson $nextManifest $copy -Replace
        Invoke-TestCli $refresh 1 $message
    }
    [IO.File]::Copy($manifest,$nextManifest,$true)
    [IO.File]::WriteAllText("$candidate\unexpected.dll",'foreign')
    Invoke-TestCli $refresh 1 '*snapshotLayoutChanged*'
    [IO.File]::Delete("$candidate\unexpected.dll")
    [IO.File]::Copy("$dir\RequiresAdmin.exe","$candidate\TestApp.exe",$true)
    Invoke-TestCli $refresh 1 '*elevationRequired*'
    [IO.File]::Copy($output,"$candidate\TestApp.exe",$true)
    Require ((Get-FileHash $before.Path).Hash -eq $before.Hash -and @([IO.Directory]::EnumerateDirectories($cfg.snapshotRoot)).Count -eq $dirs) 'Rejected refresh changed the registration or leaked staging files.'
    'PASS origin, recipe, elevation, interaction, manifest and dependency drift fail before publication'

    $paused = & $tool -Action Pause @scope | ConvertFrom-Json
    Require ($paused.paused -and !$paused.approved) 'Pause failed.'
    $null = Assert-Denied $run 'approvalPaused'
    Reject-Worker
    & {
        . "$lab\Queue.ps1"
        function Get-IsolatedTestSessions { @() }
        function Get-IsolatedConsoleSessionId { 1 }
        function Select-IsolatedTestSession { [pscustomobject]@{Id=3;Account='queue-test'} }
        function Get-RdpHostPath { 'mock' }
        function Get-RdpLiveHost { [pscustomobject]@{session=3;token='owner'} }
        $id=[guid]::NewGuid().ToString('N')
        $queued=[pscustomobject]@{id=$id;mode='run';targetAccount='queue-test';targetSessionId=3;targetUserSid=$sid
            originSessionId=1;allowCurrent=$false;project=$request.project;suite=$request.suite;snapshot=$request.snapshot
            managed=$true;ownerToken='owner';interactive=$false;requireAutoApproval=$true;approvalId=$request.approvalId;overrides=[pscustomobject]@{}}
        $turn=[pscustomobject]@{request=$queued;kind='run';id=$id;submitterSid=$sid}
        $rejected=$false
        try { Publish-RdpTurn $cfg ([pscustomobject]@{UserSid=$sid;Session=1}) $inbox $turn $null }
        catch { $rejected=$_.Exception.Message -like '*approval is no longer valid*' }
        Require ($rejected -and !(Test-Path "$inbox\$id.json")) 'Paused approval passed the queue head.'
        'PASS pending grant is rechecked before publishing to the scheduler'
    }
    Invoke-TestCli $refresh 1 '*active project approval*'
    $resume = & $tool -Action Resume @scope | ConvertFrom-Json
    Require ($resume.approved -and $resume.grantId -cne $request.approvalId) 'Resume failed to rotate identity.'
    Reject-Worker
    $request.approvalId = $resume.grantId
    Assert-RdpAutoApproval $context
    $null = & $tool -Action Revoke @scope
    Reject-Worker
    $null = Assert-Denied $run 'approvalRequired'
    'PASS pause, resume and revoke stop stale workers and block refresh while paused'

    # The review is local and read-only. Even a reviewed script stays an unknown
    # execution level and cannot inherit an EXE grant or a project refresh.
    if ($PSEdition -eq 'Core' -and $PSVersionTable.PSVersion -ge [version]'7.6') {
        $source = "$lab\script source"
        [void][IO.Directory]::CreateDirectory("$source\work")
        $manifest = "$source\desktop-tests.json"
        $dep = "$lab\external input.txt"
        $copyDep = "$lab\same bytes.txt"
        [IO.File]::WriteAllText($dep,'reviewed')
        [IO.File]::Copy($dep,$copyDep)
        [IO.File]::WriteAllText("$source\Test.ps1",'param([string]$Label) throw "Review must not execute the test"')
        [IO.File]::WriteAllText("$source\Admin.ps1","#requires -RunAsAdministrator" + [Environment]::NewLine + 'exit 0')
        [IO.File]::WriteAllText("$source\work\input.txt",'fixture')
        [IO.File]::Copy("$dir\TestApp.exe","$source\TestApp.exe")
        $definition = @{executable='Test.ps1';workingDirectory='work';arguments=@('fixed');timeoutSeconds=10}
        Write-RdpJson $manifest @{version=1;project='script-test';suites=@{
            check=$definition; other=$definition
            declared=($definition + @{requiresAdministrator=$true})
            manual=($definition + @{requiresInteraction=$true})
            admin=@{executable='Admin.ps1';workingDirectory='.';timeoutSeconds=10}
            exe=@{executable='TestApp.exe';workingDirectory='.';timeoutSeconds=10}
        }}
        $reg = & "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid | ConvertFrom-Json
        $scope = @{Project='script-test';Suite='check';Snapshot=$reg.snapshot}
        $select = @('--project','script-test','--suite','check')
        $run = @('run') + $select + @('--approval','auto')
        $path = Get-RdpApprovalPath $cfg $scope.Project $scope.Suite $sid
        function Assert-ScriptRefused($Selection,$Options,[string]$Action='Grant') {
            $refused = $false
            try { $null = & $tool -Action $Action @Selection @Options } catch { $refused = $true }
            $file = Get-RdpApprovalPath $cfg $Selection.Project $Selection.Suite $sid
            Require ($refused -and ![IO.File]::Exists($file)) "Unexpected $Action for $($Selection.Suite)."
        }
        $null = Assert-Denied $run 'unverifiedPermissions'
        $review = & $tool -Action ReviewScript @scope -ScriptDependency $dep | ConvertFrom-Json
        Require ($review.reviewHash -cmatch '\A[a-f0-9]{64}\z' -and $review.approved -eq $false -and
            ![IO.File]::Exists($path)) 'Review created a grant or omitted its exact digest.'
        Require (($review.arguments -join '|') -ceq "-NoProfile|-NonInteractive|-File|$($reg.snapshotRoot)\Test.ps1|fixed" -and
            $review.workingDirectory -ceq "$($reg.snapshotRoot)\work" -and $review.runtime[0].path -ieq $ps -and
            $review.dependencies.Count -eq 1 -and $review.dependencies[0].path -ceq $dep -and
            $review.dependencies[0].sha256 -ceq (Get-FileHash -LiteralPath $dep).Hash) 'Reviewed invocation does not match the script or its dependencies.'
        $consent = @{ScriptReview=$review.reviewHash;ScriptDependency=$dep}
        foreach ($name in 'manual','admin','declared','exe') {
            $invalid=$scope.Clone()
            $invalid.Suite=$name
            Assert-ScriptRefused $invalid @{} ReviewScript
            Assert-ScriptRefused $invalid $consent
        }
        $other=$scope.Clone()
        $other.Suite='other'
        Assert-ScriptRefused $other $consent
        Assert-ScriptRefused $scope @{}
        Assert-ScriptRefused $scope ($consent + $build)
        Assert-ScriptRefused $scope @{ScriptReview=('9'*64);ScriptDependency=$dep}
        Assert-ScriptRefused $scope @{ScriptReview=$review.reviewHash}
        Assert-ScriptRefused $scope @{ScriptReview=$review.reviewHash;ScriptDependency=$copyDep}
        [IO.File]::WriteAllText($dep,'modified')
        Assert-ScriptRefused $scope $consent
        [IO.File]::WriteAllText($dep,'reviewed')
        'PASS script review binds a specific ordinary suite and exact dependency paths and bytes without granting access'

        $signed = & $tool -Action Grant @scope @consent | ConvertFrom-Json
        $report = Invoke-TestCli (@('inspect') + $select) 0
        Require ($signed.approved -and $signed.scope -ceq 'scriptSnapshot' -and $report.autoApproval.approved -and
            $signed.grantId -ceq $report.autoApproval.grantId -and $report.autoApproval.scope -ceq 'scriptSnapshot' -and
            $report.requirements.script -and $report.requirements.executionLevel -ceq 'unknown') 'Script approval changed permission evidence.'
        Invoke-TestCli $run 1 '*Reached scheduling*'
        $request.project=$scope.Project
        $request.suite=$scope.Suite
        $request.snapshot=$scope.Snapshot
        $request.approvalId=$signed.grantId
        $null = Resolve-RdpBoundSuite $context $cfg
        Require ($context.Result.autoApproved -and $context.Result.approvalScope -ceq 'scriptSnapshot') 'Worker rejected reviewed script.'
        $request.overrides=[pscustomobject]@{label='alternative'}
        Reject-Worker
        $request.overrides=[pscustomobject]@{}
        $context.Bound.Arguments[-1]='alternative'
        Reject-Worker
        $context.Bound.Arguments[-1]='fixed'
        $context.Bound.WorkingDirectory=$reg.snapshotRoot
        Reject-Worker
        $context.Bound.WorkingDirectory=$review.workingDirectory
        $context.Bound.Executable="$dir\TestApp.exe"
        Reject-Worker
        $context.Bound.Executable=$ps
        $stored=Read-RdpJson $path
        $legacy=[ordered]@{}
        foreach ($key in 'version','grantId','project','suite','submitterSid','targetSid','snapshot','paused','registrationId','created') {
            $legacy[$key]=$stored.$key
        }
        $legacy.version=1
        $legacy.scope='managed-default-args'
        Write-RdpJson $path $legacy -Replace
        Reject-Worker
        Write-RdpJson $path $stored -Replace
        Assert-RdpAutoApproval $context
        'PASS reviewed PowerShell grants work with fixed arguments and reject overrides and legacy executable grants'

        [IO.File]::WriteAllText($dep,'modified')
        Reject-Worker
        $state = & $tool -Action Status @scope | ConvertFrom-Json
        Require ($state.granted -and !$state.approved) 'External dependency drift did not invalidate consent.'
        [IO.File]::WriteAllText($dep,'reviewed')
        $fixture="$($reg.snapshotRoot)\work\input.txt"
        [IO.File]::WriteAllText($fixture,'drifted')
        $state = & $tool -Action Status @scope | ConvertFrom-Json
        Require ($state.granted -and !$state.approved) 'A modified snapshot dependency was accepted.'
        [IO.File]::WriteAllText($fixture,'fixture')
        Assert-RdpAutoApproval $context
        'PASS worker and status reject external dependency drift and changed snapshot contents'

        $paused = & $tool -Action Pause @scope | ConvertFrom-Json
        Require ($paused.paused -and !$paused.approved) 'Script grant stayed active after pause.'
        Reject-Worker
        $resumed = & $tool -Action Resume @scope | ConvertFrom-Json
        Require ($resumed.approved -and $resumed.grantId -cne $signed.grantId) 'Script resume failed to rotate identity.'
        Reject-Worker
        $request.approvalId=$resumed.grantId
        Assert-RdpAutoApproval $context
        $null = & $tool -Action Revoke @scope
        Reject-Worker
        $null = Assert-Denied $run 'unverifiedPermissions'
        $null = & $tool -Action Grant @scope @consent
        $again = & "$lab\Register-Project.ps1" -Manifest $manifest -Submitter $sid -Replace | ConvertFrom-Json
        $state = & $tool -Action Status @scope | ConvertFrom-Json
        Require ($again.snapshot -ceq $reg.snapshot -and $state.granted -and !$state.approved) 'Re-registration carried script permission forward.'
        $null = & $tool -Action Revoke @scope
        Assert-ScriptRefused $scope $consent
        $standalone = & $tool -Action ReviewScript @scope | ConvertFrom-Json
        $updated = & $tool -Action Grant @scope -ScriptReview $standalone.reviewHash | ConvertFrom-Json
        Require ($updated.approved -and $updated.scope -ceq 'scriptSnapshot' -and $standalone.dependencies.Count -eq 0) 'Fresh self-contained script review did not work.'
        $null = & $tool -Action Revoke @scope
        'PASS pause, resume, revoke and identical re-registration invalidate old script decisions'
    }
} finally {
    $resolved = (Get-Item -LiteralPath $lab).FullName
    if ([IO.Path]::GetDirectoryName($resolved) -ieq $parent -and [IO.Path]::GetFileName($resolved) -ceq $leaf) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
