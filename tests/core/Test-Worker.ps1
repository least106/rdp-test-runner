# No GUI, audio, scheduled task or real session mutation. The only child is the silent fixture below.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$runner = & "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$runner\Common.ps1"
. "$runner\Session.ps1"
. "$runner\WorkerSupport.ps1"
function Require($Condition, [string]$Message) { if (!$Condition) { throw $Message } }
function Reject([scriptblock]$Action, [string]$Match) {
    try { $null = & $Action } catch {
        if ($_.Exception.Message -like $Match) { return }
        throw
    }
    throw "Expected a rejection matching $Match"
}
$checks = 0
function Check([string]$Name, [scriptblock]$Test) { & $Test; $script:checks++; Write-Output "PASS $Name" }
$root = Join-Path ([IO.Path]::GetTempPath()) ('rdp-worker-' + [guid]::NewGuid().ToString('N'))
$sid = 'S-1-5-21-100-200-300-1001'
$otherSid = 'S-1-5-21-100-200-300-1002'
$account = 'TESTPC\sample'
$config = [pscustomobject]@{stateRoot=$root; submitterSids=@($sid); targetSid=$sid}
$fixture = Join-Path $root 'fixture.ps1'
$clockSeconds = 12
$fixtureState = 'ok'
$allowCurrent = $false
$desktopName = 'Default'
$originId = 1
# The worker acquires real named events even with fake WTS rows. Keep both test
# identities out of the normal session range and distinct across concurrent runs.
$workerSession = 1000000000 + 2 * $PID
$otherSession = $workerSession + 1
function Get-RdpExecutionIdentity { [pscustomobject]@{Session=$workerSession; UserSid=$sid; Account=$account; Elevated=$false} }
function Row([int]$Id=$workerSession, [int]$Protocol=2, [int]$State=0) {
    [pscustomobject]@{Id=$Id; Protocol=$Protocol; State=$State; Account=$account; UserName='sample'; UserSid=$sid; Error=''}
}
function Get-IsolatedTestSessions {
    if ($blockPoll -and [IO.File]::Exists("$root\jobs\$script:job\stdout.txt")) {
        # Simulate a single slow WTS lookup while the silent fixture finishes.
        $done = "$root\jobs\$script:job\output\finishing"
        [IO.File]::WriteAllText("$root\jobs\$script:job\output\polling",'')
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while (![IO.File]::Exists($done) -and $wait.ElapsedMilliseconds -lt 6000) { Start-Sleep -Milliseconds 20 }
        Require ([IO.File]::Exists($done)) 'Child did not finish during the WTS lookup.'
        # A PID can vanish from Get-Process before the process handle signals.
        # Use the JobProcess held by Invoke-RdpJobProcess during this lookup.
        $activity=Read-RdpJson "$root\jobs\$script:job\activity.json"
        Require ($process -is [RdpTest.JobProcess] -and $process.RootProcessId -eq $activity.rootPid) 'Missing fixture handle.'
        $wait.Restart()
        while (!$process.get_RootExited() -and $wait.ElapsedMilliseconds -lt 5000) { Start-Sleep -Milliseconds 20 }
        Require ($process.get_RootExited()) 'Fixture process did not exit.'
    }
    $state = if ($script:job -and [IO.File]::Exists("$root\jobs\$script:job\output\disconnect")) { 4 } else { 0 }
    @(Row -Id 1 -Protocol 0; Row -State $state)
}
function Get-IsolatedConsoleSessionId { 1 }
function Get-RdpFullscreenPids { @() }
function Get-RdpInputDesktop {
    if ($script:warmup -gt 0) {
        $script:warmup--
        if ($script:warmup -eq 1) { throw [ComponentModel.Win32Exception]::new(5) }
        return 'Winlogon'
    }
    $desktopName
}
function Resolve-RdpSuite {
    param($Config, $Project, $Suite, $SubmitterSid, $Overrides)
    if ($Project -cne 'sample' -or $Suite -cne 'smoke' -or $SubmitterSid -ne $sid) { throw 'Unregistered test suite.' }
    [pscustomobject]@{Executable=(Get-RdpPowerShell); WorkingDirectory=$root; TimeoutSeconds=$clockSeconds
        CleanupTarget=$companionFixture
        Arguments=@('-NoProfile','-NonInteractive','-File',$fixture,$fixtureState,'{output}\test report.txt')
        Environment=@{FIXTURE_SESSION=[string]$workerSession; FIXTURE_OUT='{output}'; FIXTURE_CANCEL="$root\inbox\$sid\$script:job.cancel"}; Artifacts=@('report.txt')
        IsScript=$true; RequiresAdministrator=$adminFixture; RequiresInteraction=$interactiveFixture
        Snapshot='v1'; RegistrationId=('e'*32); AllowCurrent=$allowCurrent; DesktopProbe=$false}
}
function New-Submission([hashtable]$Change=@{}) {
    $script:job = [guid]::NewGuid().ToString('N')
    $request = @{version=1; id=$script:job; mode='run'; originSessionId=$originId; targetSessionId=$workerSession
        targetUserSid=$sid; targetAccount=$account; allowCurrent=$false; project='sample'; suite='smoke'; snapshot='v1'; overrides=@{}
        requestedAt=[DateTimeOffset]::UtcNow.ToString('o')}
    foreach ($key in $Change.Keys) { $request[$key] = $Change[$key] }
    Write-RdpJson -Path "$root\inbox\$sid\$script:job.json" -Value $request
}
function Run-Submitted([string]$State) {
    $code = Invoke-RdpWorker $config $script:job
    $result = Read-RdpJson "$root\jobs\$script:job\result.json"
    Require ($code -eq $result.exitCode -and $result.state -ceq $State) "Expected $State, got $($result | ConvertTo-Json -Compress)"
    Require ($result.id -eq $script:job -and $result.session -eq $workerSession -and $result.userSid -eq $sid) 'Result binding lost.'
    return $result
}
try {
    foreach ($dir in @("inbox\$sid", 'jobs', 'desktops')) { [void][IO.Directory]::CreateDirectory((Join-Path $root $dir)) }
    @'
param([string]$Mode,[string]$ReportPath)
$ErrorActionPreference = 'Stop'
if ($env:FIXTURE_OUT -ne $env:RDP_TEST_OUTPUT -or $env:RDP_TEST_SESSION_ID -ne $env:FIXTURE_SESSION) { exit 13 }
if ($ReportPath -ne (Join-Path $env:RDP_TEST_OUTPUT 'test report.txt')) { exit 14 }
[Console]::WriteLine("stdout $env:RDP_TEST_JOB_ID")
[Console]::Error.WriteLine("stderr $env:RDP_TEST_JOB_ID")
if ($Mode -ne 'missing') {
    [IO.File]::WriteAllText((Join-Path $env:RDP_TEST_OUTPUT 'report.txt'), $env:RDP_TEST_JOB_ID)
}
switch ($Mode) {
    shared {
        try {
            $other = [IO.File]::Open("$PSScriptRoot\dispatch.lock",'OpenOrCreate','ReadWrite','None')
            $other.Dispose()
            exit 15
        } catch [IO.IOException] { if (($_.Exception.HResult -band 65535) -notin @(32,33)) { exit 16 } }
    }
    fail { exit 19 }
    numerical { exit 740 }
    control { exit -1073741510 }
    cancel { [IO.File]::WriteAllText($env:FIXTURE_CANCEL,''); Start-Sleep 20 }
    disconnect { [IO.File]::WriteAllText((Join-Path $env:RDP_TEST_OUTPUT 'disconnect'),''); Start-Sleep 20 }
    hang { Start-Sleep 20 }
    late { Start-Sleep -Milliseconds 2150 }
    cancelling {
        # Race cancellation against this lookup, not against worker startup.
        $polling = Join-Path $env:RDP_TEST_OUTPUT 'polling'
        $wait = [Diagnostics.Stopwatch]::StartNew()
        while (![IO.File]::Exists($polling) -and $wait.ElapsedMilliseconds -lt 6000) { Start-Sleep -Milliseconds 20 }
        if (![IO.File]::Exists($polling)) { exit 16 }
        [IO.File]::WriteAllText($env:FIXTURE_CANCEL,'')
    }
}
if ($Mode -in 'late','cancelling') { [IO.File]::WriteAllText((Join-Path $env:RDP_TEST_OUTPUT 'finishing'),'') }
exit 0
'@ | Set-Content -Encoding UTF8 -LiteralPath $fixture
    Check 'selector handles several RDP sessions, same account, console, disconnected and explicit current' {
        $rows = @((Row 1 0),(Row 7),(Row 8),(Row 9 2 4),(Row 0))
        Require ((Select-IsolatedTestSession $rows 7 1).Id -eq 8) 'Wrong unique RDP desktop.'
        Reject { Select-IsolatedTestSession $rows 1 1 -User $sid } '*7*8*'
        Reject { Select-IsolatedTestSession $rows 7 1 -SessionId 7 } '*No eligible*'
        Require ((Select-IsolatedTestSession $rows 7 1 -SessionId 7 -AllowCurrent).Id -eq 7) 'Explicit RDP selection failed.'
        foreach ($bad in @(0,1,9)) { Reject { Select-IsolatedTestSession $rows 7 1 -SessionId $bad -AllowCurrent } '*No eligible*' }
    }
    Check 'invalid job nonce never affects the filesystem' { Reject { Invoke-RdpWorker $config '..\bad' } '*nonce*' }
    Check 'ID mismatch, wrong target, wrong SID, wrong origin and locked desktop refuse before launch' {
        foreach ($overrides in @(@{id='wrong'},@{targetSessionId=3},@{targetUserSid=$otherSid},@{originSessionId=$workerSession})) {
            New-Submission $overrides; $r = Run-Submitted 'environmentFailed'
            Require ($r.error -and ![IO.File]::Exists("$root\jobs\$script:job\stdout.txt")) 'Invalid request ran a suite.'
        }
        $desktopName = 'Winlogon'
        New-Submission; $r = Run-Submitted 'environmentFailed'
        Require ($r.reason -eq 'inputDesktopUnavailable' -and $r.error -like '*Winlogon*' -and ![IO.File]::Exists("$root\jobs\$script:job\started.json")) 'Wrong locked-desktop behavior.'
    }
    Check 'worker rechecks permissions even if the submitter omits the requirements' {
        $adminFixture = $true
        New-Submission; $r = Run-Submitted 'environmentFailed'
        Require ($r.reason -eq 'elevationRequired' -and !$r.processExitCode) 'Administrator suite admitted.'
        $adminFixture = $false; $interactiveFixture = $true
        New-Submission; $r = Run-Submitted 'environmentFailed'
        Require ($r.reason -eq 'interactiveRequired' -and !$r.processExitCode) 'Interactive suite admitted.'
    }
    Check 'external jobs require an exact limited same-account logon before a child starts' {
        $interactiveFixture=$true
        $external=@{interactive=$true; managed=$false; requireAutoApproval=$false; externalLogon='134407170000000001'; externalRegistration=('e'*32)}
        function Get-RdpLogonTime([int]$Session) {
            Require ($Session -eq $workerSession) 'Wrong synthetic session.'
            if ($unavailable) { throw 'Missing WTS timestamp.' }
            if ($changeOnStart -and [IO.File]::Exists("$root\jobs\$script:job\started.json")) { return 134407170000000002L }
            134407170000000001L
        }
        function Get-RdpVisibleApps {}
        foreach ($bad in @(@{externalLogon=$null},@{externalLogon=134407170000000001L},@{externalLogon='0'},
                @{externalLogon='134407170000000002'},@{interactive=$false},@{managed=$true},@{ownerToken=('a'*32)},
                @{requireAutoApproval=$true},@{approvalId=('b'*32)})) {
            $argsMap=$external.Clone()
            foreach ($key in $bad.Keys) { $argsMap[$key]=$bad[$key] }
            New-Submission $argsMap
            $r=Run-Submitted 'environmentFailed'
            Require ($r.reason -ceq 'externalSessionChanged' -and ![IO.File]::Exists("$root\jobs\$script:job\started.json")) 'Invalid external identity reached launch.'
        }
        $unavailable=$true
        New-Submission $external
        $r=Run-Submitted 'environmentFailed'
        Require ($r.reason -ceq 'externalSessionChanged' -and !$r.processExitCode) 'WTS lookup failure admitted a test.'
        $unavailable=$false
        foreach ($registration in $null,('b'*32)) {
            $mismatch=$external.Clone()
            $mismatch.externalRegistration=$registration
            New-Submission $mismatch
            $r=Run-Submitted 'environmentFailed'
            Require ($r.reason -ceq 'externalRegistrationChanged' -and ![IO.File]::Exists("$root\jobs\$script:job\started.json")) 'A different registration with the same snapshot ran.'
        }
        $changeOnStart=$true
        New-Submission $external
        $r=Run-Submitted 'environmentFailed'
        Require ($r.reason -ceq 'externalSessionChanged' -and [IO.File]::Exists("$root\jobs\$script:job\started.json") -and
            ![IO.File]::Exists("$root\jobs\$script:job\stdout.txt")) 'Logon was not rechecked at launch.'
        $changeOnStart=$false
        New-Submission $external
        $r=Run-Submitted 'passed'
        $started=Read-RdpJson "$root\jobs\$script:job\started.json"
        Require ($started.externalLogon -ceq $external.externalLogon -and $r.externalLogon -ceq $external.externalLogon -and
            $r.interactive -and !$r.autoApproved -and !$r.managed) 'External logon binding lost.'
    }
    Check 'external logon replacement during a run stops the test child' {
        $interactiveFixture=$true
        $fixtureState='hang'
        function Get-RdpVisibleApps {}
        function Get-RdpLogonTime {
            if ([IO.File]::Exists("$root\jobs\$script:job\stdout.txt")) { return 456L }
            123L
        }
        New-Submission @{interactive=$true; managed=$false; requireAutoApproval=$false; externalLogon='123'; externalRegistration=('e'*32)}
        $r=Run-Submitted 'environmentFailed'
        Require ($r.reason -ceq 'externalSessionChanged' -and $r.activity.rootTerminationRequested -and
            $r.processExitCode -eq 1) 'The worker continued after a logon change.'
    }
    Check 'external script review is required, rechecked before spawn and never becomes automatic' {
        $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $config=[pscustomobject]@{stateRoot=$root;submitterSids=@($sid);targetSid=$sid;snapshotRoot="$root\snapshots"}
        $reg='e'*32
        $dir="$root\snapshots\$reg"
        [void][IO.Directory]::CreateDirectory($dir)
        [void][IO.Directory]::CreateDirectory("$root\inbox\$sid")
        [IO.File]::WriteAllText("$dir\sample.ps1",'if ($env:PSExecutionPolicyPreference -or [Environment]::GetCommandLineArgs() -contains "-ExecutionPolicy") {exit 23}')
        [IO.File]::WriteAllText("$root\dep",'original')
        function Get-RdpVisibleApps {}
        function Get-RdpLogonTime {
            if ($drift -and [IO.File]::Exists("$root\jobs\$script:job\started.json")) { [IO.File]::WriteAllText("$root\dep",'changed') }
            123L
        }
        function Resolve-RdpSuite {
            [pscustomobject]@{Executable=(Get-RdpPowerShell);WorkingDirectory=$dir;TimeoutSeconds=15;Environment=@{}
                Arguments=@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',"$dir\sample.ps1")
                IsScript=$true;RequiresAdministrator=$false;RequiresInteraction=$false;AllowCurrent=$false;DesktopProbe=$false
                RegistrationId=$reg;SnapshotRoot=$dir;ManifestName='desktop-tests.json';Snapshot='a'*64;Artifacts=@()}
        }
        $external=@{interactive=$true;managed=$false;requireAutoApproval=$false;externalLogon='123';externalRegistration=$reg;snapshot='a'*64}
        New-Submission $external
        $r=Run-Submitted 'environmentFailed'
        Require ($r.reason -ceq 'scriptReviewChanged' -and ![IO.File]::Exists("$root\jobs\$script:job\started.json")) 'Missing review accepted.'
        $review=Get-RdpScriptReview $config sample smoke $sid (Resolve-RdpSuite) @("$root\dep")
        $external.externalScriptReview=@{reviewHash=$review.reviewHash;dependencies=@("$root\dep")}
        New-Submission $external
        $r=Run-Submitted 'passed'
        Require ($r.scriptReviewed -and !$r.autoApproved -and !$r.approvalId -and !$r.managed) 'External review became automatic.'
        $drift=$true
        New-Submission $external
        $r=Run-Submitted 'environmentFailed'
        Require ($r.reason -ceq 'scriptReviewChanged' -and [IO.File]::Exists("$root\jobs\$script:job\started.json") -and
            ![IO.File]::Exists("$root\jobs\$script:job\stdout.txt")) 'Changed dependency reached the script.'
    }
    Check 'native launch codes and application exit codes use different classifications' {
        $expected = @{740='elevationRequired';1223='userCancelled';5='accessDenied';193='invalidExecutable';2='launchFailed'}
        foreach ($code in $expected.Keys) {
            $record = @{state='environmentFailed';exitCode=1}
            Set-RdpLaunchFailure $record $code
            Require ($record.reason -eq $expected[$code] -and $record.nativeErrorCode -eq $code -and
                ($record.state -eq 'cancelled') -eq ($code -eq 1223)) "Incorrect classification of $code."
        }
        $fixtureState = 'numerical'
        New-Submission; $r = Run-Submitted 'testFailed'
        Require ($r.reason -eq 'processExit' -and $r.processExitCode -eq 740 -and $null -eq $r.nativeErrorCode) 'App exit misclassified.'
    }
    Check 'a new child waits for Default and a pending cancellation wins during startup' {
        $script:warmup = 2
        $token = [guid]::NewGuid().ToString('N')
        $viewer = [Threading.EventWaitHandle]::new($true,'ManualReset',"Global\RdpTestRunner.Managed.$workerSession.$token")
        try {
            New-Submission @{mode='probe';managed=$true;ownerToken=$token}
            $r = Run-Submitted 'passed'
        } finally { $viewer.Dispose() }

        Require ($r.managed -and $r.inputDesktop -eq 'Default' -and !$script:warmup) 'Startup race lost.'
        $script:warmup = 1
        New-Submission @{managed=$true}
        [IO.File]::WriteAllText("$root\inbox\$sid\$script:job.cancel",'')
        $r = Run-Submitted 'cancelled'
        Require ($script:warmup -eq 1 -and $null -eq $r.processExitCode) 'Ignored cancellation.'
        $script:warmup = 0
    }
    Check 'review requests cannot execute a suite or change identity' {
        $script:reviews=0
        function Invoke-RdpExitConfirmation($Context) { $script:reviews++; return @{state='declined'} }
        foreach ($mut in @(@{managed=$true},@{interactive=$false},@{reviewOf='invalid'},@{requireAutoApproval=$true},@{promptForCleanup=$true})) {
            $argsMap=@{mode='review';managed=$false;interactive=$true;reviewOf=[guid]::NewGuid().ToString('N')}
            foreach($field in $mut.Keys){ $argsMap[$field]=$mut[$field] }
            New-Submission $argsMap
            $r=Run-Submitted 'environmentFailed'
            Require ($null -eq $r.processExitCode -and !$r.exitReview -and !$script:reviews) 'Invalid review reached the worker.'
        }
        New-Submission @{mode='review';managed=$false;interactive=$true;reviewOf=[guid]::NewGuid().ToString('N')}
        $r=Run-Submitted 'passed'
        Require ($script:reviews -eq 1 -and $null -eq $r.processExitCode -and !$r.activity -and
            $r.exitReview.state -eq 'declined' -and $r.exitReview.handoff -eq 'ready') 'Review reran the test or lost a decline.'
    }
    Check 'slow review admission consumes the original preparation budget and never grants a retry' {
        $chosen=[datetime]::UtcNow
        $offered=$chosen.AddSeconds(-299)
        $request=$chosen.AddMilliseconds(510)
        foreach ($delay in 15000,29785,59999,60000,61000) {
            $r=[ordered]@{state='unavailable';stage='binding';uacRequested=$false}
            Set-RdpReviewDispatchTiming $r $offered $chosen $request $chosen.AddMilliseconds($delay)
            Require ($r.dispatchMs -eq $delay -and $r.choiceToRequestMs -eq 510 -and
                $r.requestToClaimMs -eq ($delay-510) -and !$r.uacRequested) 'Dispatch timing was misattributed.'
            if ($delay -lt 60000) {
                Require ($r.state -ceq 'unavailable' -and !$r.reason) 'Timely choice expired before validation.'
            } else {
                Require ($r.state -ceq 'expired' -and $r.reason -ceq 'dispatchTimeout') 'Expired claim could proceed.'
            }
        }
        Reject { Set-RdpReviewDispatchTiming @{} $chosen.AddSeconds(-300) $chosen $request $request } '*offer window*'
        Reject { Set-RdpReviewDispatchTiming @{} $chosen.AddTicks(1) $chosen $request $request } '*offer window*'
        Reject { Set-RdpReviewDispatchTiming @{} $offered $chosen $chosen.AddTicks(-1) $request } '*timestamps*'
        Reject { Set-RdpReviewDispatchTiming @{} $offered $chosen $request $request.AddTicks(-1) } '*timestamps*'
    }
    Check 'a late consent refusal is expired, without rewriting successful or declined outcomes' {
        $early=[timespan]::FromMilliseconds(59999)
        $edge=[timespan]::FromSeconds(60)
        $late=[timespan]::FromMilliseconds(63270)
        Require ((Get-RdpReviewOutcome 5 $early) -ceq 'manualReview' -and
            (Get-RdpReviewOutcome 5 $edge) -ceq 'expired' -and
            (Get-RdpReviewOutcome 5 $late) -ceq 'expired') 'Ambiguous or late helper outcome.'
        Require ((Get-RdpReviewOutcome 0 $late) -ceq 'exited' -and
            (Get-RdpReviewOutcome 1223 $late) -ceq 'declined' -and
            (Get-RdpReviewOutcome 4 $late) -ceq 'unconfirmed') 'A different Windows outcome was lost.'
    }
    Check 'worker distinguishes preparation failure from Windows refusal, expiry and launch failure' {
        $dir=Join-Path $root 'diagnostic'
        [void][IO.Directory]::CreateDirectory($dir)
        [IO.File]::WriteAllText("$dir\finish.claim",'')
        $early=[TimeSpan]::FromSeconds(1)
        $noPrompt=[ordered]@{state=(Get-RdpReviewOutcome 5 $early);helperExitCode=5;stage='helper'}
        Set-RdpConsentEvidence $noPrompt $dir
        Require (!$noPrompt.uacRequested -and $noPrompt.reason -ceq 'helperValidationFailed' -and
            !$noPrompt.uacRequestedAt) 'Failed preflight was reported as an attempted UAC.'
        $slow=[ordered]@{state=(Get-RdpReviewOutcome 6 $early);helperExitCode=6;stage='helper'}
        Set-RdpConsentEvidence $slow $dir
        Require ($slow.state -ceq 'expired' -and $slow.reason -ceq 'preparationTimeout' -and
            !$slow.uacRequested) 'Expired preparation counted as consent timeout.'
        [IO.File]::WriteAllText("$dir\uac.request",'')
        foreach ($code in 1223,3,5,7) {
            $expected=switch ($code) { 1223 {'consentDeclined'} 3 {'consentTimeout'} 5 {'confirmationFailed'} 7 {'windowsRequestFailed'} }
            $evidence=[ordered]@{state=(Get-RdpReviewOutcome $code $early);helperExitCode=$code;stage='helper'}
            Set-RdpConsentEvidence $evidence $dir
            Require ($evidence.uacRequested -and $evidence.stage -ceq 'windows' -and $evidence.uacRequestedAt -and
                $evidence.helperCheckMs -ge 0 -and $evidence.reason -ceq $expected) "Incorrect UAC evidence for $code."
        }
    }
    Check 'batch outcomes require an individual exit observation and a matching helper bit' {
        $targets=@(foreach ($number in 11,12,13) {
            [pscustomobject]@{pid=$number;created="1344265209708452$number";image='Demo.exe'}
        })
        $frozen=[pscustomobject]@{instances=$targets;batchId=[guid]::NewGuid().ToString('N')}
        function Get-RdpAppState($x,$s) { if ($x.pid -eq 13) { 'present' } else { 'exited' } }
        $result=[ordered]@{state='unavailable';helperExitCode=65537}
        Set-RdpInstanceOutcomes $result $frozen 3
        Require ($result.state -ceq 'partial' -and $result.batchId -ceq $frozen.batchId -and
            ($result.instances.state -join ',') -ceq 'exited,unconfirmed,unconfirmed') 'Partial acknowledgement leaked to another instance.'
        $result=[ordered]@{state='exited';helperExitCode=0}
        Set-RdpInstanceOutcomes $result $frozen 3
        Require (($result.instances.state -join ',') -ceq 'exited,exited,unconfirmed' -and $result.state -ceq 'partial') 'Live target marked exited.'
        $result=[ordered]@{state='declined';helperExitCode=1223}
        Set-RdpInstanceOutcomes $result $frozen 3
        Require (($result.instances.state -join ',') -ceq 'declined,declined,declined') 'Decline lost.'
    }
    Check 'Default is insufficient while this review helper still waits for consent' {
        $script:helperReads=0
        $script:helperDisposed=$false
        function Invoke-RdpExitConfirmation($Context) {
            $helper=[pscustomobject]@{}
            $helper | Add-Member ScriptProperty HasExited { $script:helperReads++; $script:helperReads -ge 3 }
            $helper | Add-Member ScriptMethod Dispose { $script:helperDisposed=$true }
            $Context.ReviewHelper=$helper
            return [ordered]@{state='expired';image='Owned.exe'}
        }
        New-Submission @{mode='review';managed=$false;interactive=$true;reviewOf=[guid]::NewGuid().ToString('N')}
        $first=Run-Submitted 'passed'
        Require ($first.exitReview.handoff -eq 'ready' -and $first.exitReview.state -eq 'expired' -and
            $script:helperReads -eq 3 -and $script:helperDisposed) 'Handed off before the original helper returned.'
        New-Submission @{managed=$false;interactive=$true}
        $next=Run-Submitted 'passed'
        Require (!$next.exitReview -and $script:helperReads -eq 3) 'Helper reference crossed jobs.'
    }
    Check 'late consent cannot displace the next queued interactive test' {
        $script:warmup=0
        function Invoke-RdpExitConfirmation($Context) {
            # Windows is still on its secure desktop when the handoff starts.
            # The next two desktop reads simulate Winlogon and ERROR_ACCESS_DENIED.
            $script:warmup=2
            return [ordered]@{state='expired';image='Owned.exe'}
        }
        New-Submission @{mode='review';managed=$false;interactive=$true;reviewOf=[guid]::NewGuid().ToString('N')}
        $first=Run-Submitted 'passed'
        Require ($first.exitReview.state -eq 'expired') 'Missing expiry record.'
        New-Submission @{managed=$false;interactive=$true}
        $next=Run-Submitted 'passed'
        Require ($script:warmup -eq 0 -and $next.processExitCode -eq 0 -and !$next.exitReview) 'Secure desktop reached next task.'
    }
    Check 'missing viewer and stale or cross-session ownership cannot launch a suite' {
        $token = [guid]::NewGuid().ToString('N')
        $other = [Threading.EventWaitHandle]::new($true,'ManualReset',"Global\RdpTestRunner.Managed.$otherSession.$token")
        try {
            foreach ($value in @('', 'bad', $token)) {
                New-Submission @{managed=$true;ownerToken=$value}
                $r = Run-Submitted 'environmentFailed'
                Require ($r.error -like '*no longer live*' -and $null -eq $r.processExitCode) 'Managed job ran without its viewer.'
            }
        } finally { $other.Dispose() }
    }
    Check 'parent release holds the cross-session lease' {
        $guard = [Threading.EventWaitHandle]::new($false,'ManualReset',"Global\RdpTestRunner.Desktop.$workerSession")
        try {
            New-Submission
            $r = Run-Submitted 'environmentFailed'
            Require ($r.reason -eq 'busy' -and $null -eq $r.processExitCode) 'Released desktop was admitted.'
        } finally { $guard.Dispose() }
    }
    Check 'probe and request replay' {
        New-Submission @{mode='probe';project=$null;suite=$null;snapshot=$null}
        $r = Run-Submitted 'passed'
        Require ($r.inputDesktop -eq 'Default' -and $null -eq $r.processExitCode -and
            $r.workerEdition -ceq $PSEdition -and $r.workerPowerShell -ceq $PSVersionTable.PSVersion.ToString() -and
            $r.workerConsole -eq 'unrelated') 'Bad probe result or attempted console change in a simulated RDP.'
        $original = [IO.File]::ReadAllText("$root\jobs\$script:job\result.json")
        Reject { Invoke-RdpWorker $config $script:job } '*claimed*'
        Require ($original -ceq [IO.File]::ReadAllText("$root\jobs\$script:job\result.json")) 'Replay changed a finished result.'
    }
    Check 'old snapshot and caller session are rejected even with a legacy manifest opt-in' {
        New-Submission @{snapshot='v0'}; $r = Run-Submitted 'environmentFailed'
        Require ($r.error -like '*snapshot differs*') 'Snapshot mismatch accepted.'
        New-Submission @{originSessionId=$workerSession;allowCurrent=$true}; $r = Run-Submitted 'environmentFailed'
        Require ($r.error -like '*separate dispatching*') 'Project current-session rule was ignored.'
        $allowCurrent = $true
        New-Submission @{originSessionId=$workerSession;allowCurrent=$true}; $r = Run-Submitted 'environmentFailed'
        Require ($r.error -like '*separate dispatching*' -and !$r.processExitCode) 'Legacy current session ran a suite.'
    }
    Check 'concurrent worker is busy and a subsequent submission can enter' {
        $lock = Enter-RdpDesktop $root $workerSession
        try {
            New-Submission; $r = Run-Submitted 'environmentFailed'
            Require ($r.reason -eq 'busy') 'No busy reason recorded.'
        } finally { $lock.Dispose() }
        New-Submission; $r = Run-Submitted 'passed'
    }
    Check 'a shared dispatcher lock works in both directions and fails closed if missing' {
        $path = Join-Path $root 'dispatch.lock'
        $config = $config.PSObject.Copy()
        $config | Add-Member -MemberType NoteProperty -Name sharedLockFile -Value $path
        New-Submission; $r = Run-Submitted 'environmentFailed'
        Require (!(Test-Path -LiteralPath $path) -and $null -eq $r.processExitCode -and !$r.reason) 'Missing lock was recreated or ignored.'
        [IO.File]::WriteAllText($path,'preserve')
        $other = [IO.File]::Open($path,'Open','ReadWrite','None')
        try {
            New-Submission; $r = Run-Submitted 'environmentFailed'
            Require ($r.reason -ceq 'busy' -and $null -eq $r.processExitCode -and
                ![IO.File]::Exists("$root\jobs\$script:job\started.json")) 'External dispatcher did not block startup.'
            Require ($r.sharedLockWaitMs -ge 2000 -and $r.sharedLockWaitMs -lt 5000) 'Shared lock wait was not bounded.'
        } finally { $other.Dispose() }
        $fixtureState = 'shared'
        New-Submission; $r = Run-Submitted 'passed'
        $fixtureState = 'fail'
        New-Submission; $r = Run-Submitted 'testFailed'
        Require ([IO.File]::ReadAllText($path) -ceq 'preserve') 'External lock was retained or modified.'
    }
    Check 'legacy handoff drains a short read lease and honors cancellation and closed dispatches' {
        $path = Join-Path $root 'dispatch.lock'
        $config = $config.PSObject.Copy()
        $config | Add-Member NoteProperty sharedLockFile $path
        $fixtureState = 'shared'
        foreach ($event in 'release','cancel','not-started.json') {
            New-Submission
            $jobDir = "$root\jobs\$script:job"
            $marker = "$root\inbox\$sid\$script:job.$event"
            # Mirror a legacy worker retaining its read lease after its CLI exits.
            $lease = [IO.File]::Open($path,'Open','Read','ReadWrite')
            $legacy = [PowerShell]::Create()
            try {
                $null = $legacy.AddScript({
                    param($Lease,$Dir,$EventName,$Marker)
                    $deadline = [Diagnostics.Stopwatch]::StartNew()
                    while (![IO.File]::Exists("$Dir\claimed") -and $deadline.ElapsedMilliseconds -lt 5000) {
                        Start-Sleep -Milliseconds 10
                    }
                    Start-Sleep -Milliseconds 200
                    if ($EventName -ne 'release') { [IO.File]::WriteAllText($Marker,'') }
                    $Lease.Dispose()
                }).AddArgument($lease).AddArgument($jobDir).AddArgument($event).AddArgument($marker)
                $ticket = $legacy.BeginInvoke()
                $expected = switch ($event) {
                    'release' { 'passed' }
                    'cancel' { 'cancelled' }
                    default { 'environmentFailed' }
                }
                $r = Run-Submitted $expected
                $null = $legacy.EndInvoke($ticket)
                Require (!$legacy.HadErrors -and $r.sharedLockWaitMs -gt 0) "Missing contention evidence for $event."
                if ($event -eq 'release') {
                    Require ($r.processExitCode -eq 0 -and $r.artifacts[0].present) 'Suite did not inherit the exclusive lease.'
                } else {
                    Require ($null -eq $r.processExitCode -and ![IO.File]::Exists("$jobDir\started.json")) 'Closed request launched.'
                    if ($event -eq 'cancel') { Require ($r.exitCode -eq 125 -and $r.reason -ceq 'userCancelled') 'Lost cancellation.' }
                    else { Require ($r.error -like '*Dispatch ended*') 'Lost dispatch expiry.' }
                }
            } finally { $legacy.Dispose(); $lease.Dispose() }
        }
        Require ([IO.File]::ReadAllText($path) -ceq 'preserve') 'Shared lock contents changed.'
    }
    Check 'different installations serialize the same desktop and let other sessions proceed' {
        $other = Join-Path $root 'other-install'
        $null = [IO.Directory]::CreateDirectory("$other\desktops")
        $first = Enter-RdpDesktop $root $workerSession
        try {
            $second = Enter-RdpDesktop $other $workerSession
            try { Require ($first -and !$second) 'Two installations entered one desktop.' }
            finally { if ($second) { $second.Dispose() } }
            $free = Enter-RdpDesktop $other $otherSession
            try { Require ($null -ne $free) 'An unrelated session was blocked.' } finally { if ($free) { $free.Dispose() } }
        } finally { $first.Dispose() }
        $next = Enter-RdpDesktop $other $workerSession
        Require ($null -ne $next) 'Desktop remained locked after release.'
        $next.Dispose()
    }
    Check 'an expired unacknowledged request cannot start after the dispatcher disappeared' {
        New-Submission @{requestedAt=[DateTimeOffset]::UtcNow.AddMinutes(-5).ToString('o')}
        $r = Run-Submitted 'environmentFailed'
        Require ($r.error -like '*Dispatch ended*' -and $null -eq $r.processExitCode) 'Delayed request ran without a dispatch receipt.'
    }
    Check 'delayed task actions cannot turn overlapping submissions into queued tests' {
        New-Submission; $firstId = $script:job
        New-Submission; $secondId = $script:job
        New-Submission; $thirdId = $script:job
        $script:job = $firstId
        $r = Run-Submitted 'passed'
        foreach ($delayed in @($secondId,$thirdId)) {
            $script:job = $delayed
            $r = Run-Submitted 'environmentFailed'
            Require ($r.reason -ceq 'busy' -and $null -eq $r.processExitCode -and
                ![IO.Directory]::Exists("$root\jobs\$delayed\output")) 'A delayed overlapping submission launched tests.'
            Require ([IO.File]::ReadAllText("$root\desktops\$workerSession.lock") -ceq $firstId) 'Rejected request replaced the desktop receipt.'
        }
        New-Submission; $r = Run-Submitted 'passed'
    }
    Check 'unfinished worker receipt and clock rollback allow an idle desktop to recover' {
        $lostId = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText("$root\desktops\$workerSession.lock",$lostId)
        New-Submission; $r = Run-Submitted 'passed'
        $previousPath = "$root\jobs\$script:job\result.json"
        $r.finished = [DateTimeOffset]::UtcNow.AddDays(1).ToString('o')
        [IO.File]::WriteAllText($previousPath, (ConvertTo-Json $r -Depth 8))
        New-Submission; $r = Run-Submitted 'passed'
    }
    Check 'next owner reconciles an abandoned start without treating observation time as occupancy' {
        New-Submission; $r = Run-Submitted 'passed'
        $lostId = $script:job
        $lostResult = "$root\jobs\$lostId\result.json"
        [IO.File]::Delete($lostResult)
        New-Submission; $r = Run-Submitted 'passed'
        $recovered = Read-RdpJson $lostResult
        Require ($recovered.id -ceq $lostId -and $recovered.state -ceq 'environmentFailed' -and
            $recovered.recoverySource -ceq 'worker-lock' -and $recovered.finishTimeSource -ceq 'observation' -and
            $null -eq $recovered.processExitCode -and $recovered.artifacts[0].present) 'Abandoned receipt was not reconstructed from its protected worker start.'
    }
    Check 'suite error retains code, both streams and run-owned evidence' {
        $fixtureState = 'fail'
        New-Submission; $r = Run-Submitted 'testFailed'
        Require ($r.processExitCode -eq 19 -and $r.exitCode -eq 19 -and $r.artifacts[0].present) 'Failure evidence lost.'
        foreach ($log in 'stdout','stderr') {
            Require ([IO.File]::ReadAllText("$root\jobs\$script:job\$log.txt").Contains("$log $script:job")) "Missing $log output."
        }
        Require ([IO.File]::ReadAllText("$root\jobs\$script:job\output\report.txt") -ceq $script:job) 'Wrong job artifact.'
    }
    Check 'root exit evidence survives control codes, cancellation races and normal completion' {
        $fixtureState = 'control'
        New-Submission; $r = Run-Submitted 'testFailed'
        $a = Read-RdpJson "$root\jobs\$script:job\activity.json"
        Require ($a.rootPid -gt 0 -and $a.rootPid -eq $r.activity.rootPid -and $a.id -ceq $script:job -and
            $a.rootStartedAt -and $a.rootExitedAt -and $a.workerPid -eq $PID -and $a.exitSource -eq 'controlExitCode' -and
            $a.rootExitCode -eq -1073741510 -and !$a.rootTerminationRequested -and !$a.observationError) 'Control exit was guessed or lost.'
        $fixtureState = 'ok'
        New-Submission; $r = Run-Submitted 'passed'
        Require ($r.activity.exitSource -eq 'processExit' -and !$r.activity.interactive -and
            !$r.activity.externalProcesses.Count -and !$r.activity.observationError) 'Unexpected external tracking.'
    }
    Check 'isolated handoff guard detects fullscreen and high-load survivors only' {
        function Get-RdpFullscreenPids { 900113 }
        Assert-RdpHighLoadApps @('Render.exe','Extra.exe')
        foreach ($bad in @('*.exe','..\app.exe','')) { Reject { Assert-RdpHighLoadApps @($bad) } '*distinct*' }
        Reject { Assert-RdpHighLoadApps @('Render.exe','render.exe') } '*distinct*'
        $fixture=@{id='test';session=$workerSession;highLoadApps=@('Render.exe')
            activity=@{id='test';session=$workerSession;interactive=$true;externalProcesses=@(
                @{pid=900110;image='Note.exe';state='present'}
                @{pid=900111;image='Render.exe';state='exited'}
                @{pid=900112;image='render.exe';state='unknown'}
                @{pid=900113;image='View.exe';state='present'}
            )}}
        Set-RdpHandoffGuard $fixture
        $rows=$fixture.handoffGuard.instances
        Require ($rows.Count -eq 2 -and $rows[0].highLoad -and $rows[0].pid -eq 900112 -and
            $rows[1].fullscreen -and !$rows[1].highLoad -and !$fixture.exitReview) 'Guard inferred authority or selected wrong processes.'
        $fixture.Remove('handoffGuard')
        $fixture.activity.session=$otherSession
        Set-RdpHandoffGuard $fixture
        Require (!$fixture.handoffGuard) 'Another session was blocked.'
    }
    Check 'a slow launch guards handoff without creating a cleanup authorization' {
        function Get-RdpFullscreenPids {}
        function Get-RdpLaunchingApps { [pscustomobject]@{pid=900155;created='123';image='Large.exe';state='present'} }
        $fixture=@{id='test';session=$workerSession;highLoadApps=@('Large.exe')
            activity=@{id='test';session=$workerSession;interactive=$true;externalProcesses=@()}}
        Set-RdpHandoffGuard $fixture
        Require (!$fixture.handoffGuard) 'Unrequested launch scan.'
        $fixture.confirmCleanup=@{targets=@([pscustomobject]@{image='Large.exe';path='C:\Example\Large.exe'})}
        Set-RdpHandoffGuard $fixture -LaunchAttempted
        Require ($fixture.handoffGuard.instances.Count -eq 1 -and !$fixture.activity.externalProcesses.Count -and
            !$fixture.exitReview) 'Handoff and cleanup authority were conflated.'
    }
    Check 'a declared high-load child still loading at suite exit holds only the handoff' {
        function Get-RdpFullscreenPids {}
        $end=[DateTimeOffset]::UtcNow
        function Get-RdpLaunchingApps($Result,$Targets,[long]$Until) {
            Require ($Targets.Count -eq 1 -and $Targets[0].path -ceq 'C:\Example\Render.exe' -and
                $Until -eq $end.ToFileTime()) 'Scan must be scoped to heavy targets and the original suite lifetime.'
            [pscustomobject]@{pid=900157;created=($Until-350000).ToString();image='Render.exe';state='present'}
        }
        $fixture=@{id='late';session=$workerSession;highLoadApps=@('Render.exe')
            confirmCleanup=@{targets=@([pscustomobject]@{image='Viewer.exe';path='C:\Example\Viewer.exe'})}
            activity=@{id='late';session=$workerSession;interactive=$true;rootExitedAt=$end.ToString('o');externalProcesses=@()}}
        Set-RdpHandoffGuard $fixture
        Require (!$fixture.handoffGuard) 'Unrelated targets were scanned.'
        $fixture.confirmCleanup.targets += [pscustomobject]@{image='Render.exe';path='C:\Example\Render.exe'}
        Set-RdpHandoffGuard $fixture
        Require ($fixture.handoffGuard.instances.Count -eq 1 -and $fixture.handoffGuard.instances[0].pid -eq 900157 -and
            !$fixture.activity.externalProcesses.Count -and !$fixture.exitReview) 'A loading app was missed or made eligible for cleanup.'
        $fixture.activity.externalProcesses=@($fixture.handoffGuard.instances[0])
        Set-RdpHandoffGuard $fixture
        Require ($fixture.handoffGuard.instances.Count -eq 1) 'Double-counted a visible process.'
    }
    Check 'interactive manual app observations do not hold the next job or leak into its results' {
        $script:notices=0
        function Show-RdpCleanupNotice { $script:notices++ }
        function Get-RdpVisibleApps($Process,$Session,$Since) {
            if ($Session -ne $workerSession -or $Since -le 0) { throw 'Wrong app observation scope.' }
            [pscustomobject]@{pid=5678;image='sample.exe';created='133721017654321000';state='present';exitObservedAt=$null}
        }
        function Get-RdpAppState { 'present' }
        New-Submission @{managed=$false;interactive=$true}; $r = Run-Submitted 'passed'
        Require ($r.activity.externalProcesses.Count -eq 1 -and $r.activity.externalProcesses[0].pid -eq 5678 -and
            !$r.activity.observationError -and $r.activity.externalProcesses[0].state -eq 'present') "Observation lost: $($r.activity | ConvertTo-Json -Compress)"
        Require ($script:notices -eq 0 -and !$r.handoffGuard) 'Normal windows should not block.'
        New-Submission @{managed=$false;interactive=$true;highLoadApps=@('sample.exe')}
        $r = Run-Submitted 'passed'
        Require ($r.handoffGuard.instances[0].highLoad -and !$r.confirmCleanup) 'Missing per-run high-load guard.'
        New-Submission @{managed=$false;interactive=$true;promptForCleanup=$true}
        $noticed = Run-Submitted 'passed'
        Require ($script:notices -eq 0 -and $noticed.cleanupNotice -eq 'manualReview') 'Manual review must only be reported in the receipt.'
        $interactiveFixture=$true
        $reg=[guid]::NewGuid().ToString('N')
        $pick=@{image='TestWindow.exe';registration=$reg;description='Small test window'}
        $companionFixture=@{image='TestWindow.exe';registration=$reg}
        New-Submission @{managed=$false;interactive=$true;confirmCleanup=$pick}
        $ambiguous=Run-Submitted 'passed'
        Require ($ambiguous.exitReview.state -eq 'manualReview' -and !$ambiguous.exitReview.requestedAt) 'Unrelated window escalated.'
        foreach ($bad in @(@{interactive=$false;managed=$false},@{interactive=$true;managed=$true},
            @{interactive=$true;managed=$false;promptForCleanup=$true},@{interactive=$true;managed=$false;mode='probe'})) {
            $bad.confirmCleanup=$pick
            New-Submission $bad
            $r=Run-Submitted 'environmentFailed'
            Require ($null -eq $r.processExitCode -and !$r.exitReview) 'Non-interactive confirmation admitted.'
        }
        $pick.registration=[guid]::NewGuid().ToString('N')
        New-Submission @{managed=$false;interactive=$true;confirmCleanup=$pick}
        $r=Run-Submitted 'environmentFailed'
        Require (!$r.exitReview -and $r.error -like '*registration has changed*') 'Old registration accepted.'
        $interactiveFixture=$false
        $companionFixture=$null
        foreach ($bad in @(@{managed=$true;interactive=$true},@{managed=$false;interactive=$false},@{managed=$false;interactive=$true;mode='probe'})) {
            $bad.promptForCleanup=$true
            New-Submission $bad
            $refused=Run-Submitted 'environmentFailed'
            Require (!$refused.processExitCode -and $script:notices -eq 0) 'Unexpected cleanup prompt.'
        }
        New-Submission; $next = Run-Submitted 'passed'
        Require ($next.id -ne $r.id -and !$next.activity.externalProcesses.Count) 'Observation crossed job boundaries.'
    }
    Check 'only eligible opt-in offers get a durable discovery index' {
        $interactiveFixture=$true
        $reg=[guid]::NewGuid().ToString('N')
        $pick=@{image='TestWindow.exe';registration=$reg;description='Test window'}
        $companionFixture=@{image=$pick.image;registration=$reg}
        foreach ($invalid in @(@{trackDelivery=$true},@{trackDelivery='true';confirmCleanup=$pick})) {
            New-Submission (@{managed=$false;interactive=$true}+$invalid)
            $r=Run-Submitted 'environmentFailed'
            Require (!$r.exitReview -and !(Test-Path "$root\inbox\$sid\$script:job.notice.json")) 'Invalid tracking produced an offer.'
        }
        # Stub only the live window inspection. The worker publishes both files.
        function New-RdpExitOffer($Context) {
            @{state='awaitingChoice';offerId=[guid]::NewGuid().ToString('N');offeredAt=[DateTime]::UtcNow.ToString('o')
                trackDelivery=$Context.Request.trackDelivery}
        }
        foreach ($tracked in $false,$true) {
            $change=@{managed=$false;interactive=$true;confirmCleanup=$pick}
            if ($tracked) { $change.trackDelivery=$true }
            New-Submission $change
            $r=Run-Submitted 'passed'
            $file="$root\inbox\$sid\$script:job.notice.json"
            Require ((Test-Path $file) -eq $tracked) 'Incorrect discovery index scope.'
            if ($tracked) {
                $index=Read-RdpJson $file
                Require ($index.id -ceq $r.id -and $index.offerId -ceq $r.exitReview.offerId -and
                    $index.offeredAt -ceq $r.exitReview.offeredAt) 'Index and terminal receipt diverged.'
            }
        }
    }
    Check 'ordinary nonzero test results remain failures but can offer a scoped review' {
        $fixtureState='fail'
        $interactiveFixture=$true
        $reg=[guid]::NewGuid().ToString('N')
        $companionFixture=@{image='TestWindow.exe';registration=$reg}
        $pick=@{image='TestWindow.exe';registration=$reg;description='Two test windows'}
        function Get-RdpVisibleApps {}
        New-Submission @{managed=$false;interactive=$true;confirmCleanup=$pick}
        $r=Run-Submitted 'testFailed'
        Require ($r.exitCode -eq 19 -and $r.reason -ceq 'processExit' -and
            $r.exitReview.state -ceq 'nothingToClose' -and (Test-RdpReviewableResult $r)) 'Lost failure or blocked its review.'
        $r.activity.rootTerminationRequested=$true
        Require (!(Test-RdpReviewableResult $r)) 'Forced runner shutdown offered.'
        $r.activity.rootTerminationRequested=$false
        $r.activity.exitSource='controlExitCode'
        Require (!(Test-RdpReviewableResult $r)) 'Interrupted test offered.'
        $r.activity.exitSource='processExit'
        $r.processExitCode=18
        Require (!(Test-RdpReviewableResult $r)) 'Mismatched process exit accepted.'
        $r.processExitCode=19
        foreach($bad in 'timedOut','cancelled','environmentFailed','running') {
            $r.state=$bad
            Require (!(Test-RdpReviewableResult $r)) "Unsafe test verdict $bad."
        }
    }
    Check 'missing declared artifact fails an otherwise successful process' {
        $fixtureState = 'missing'
        New-Submission; $r = Run-Submitted 'testFailed'
        Require (!$r.artifacts[0].present -and $r.processExitCode -eq 0) 'Missing artifact was ignored.'
        Require (Test-RdpReviewableResult $r) 'Missing outputs prevented review of a completed test.'
    }
    Check 'cancellation and loss of the bound desktop stop a running child' {
        $fixtureState = 'cancel'
        New-Submission; $r = Run-Submitted 'cancelled'
        Require ($r.exitCode -eq 125 -and $r.processExitCode -eq 125 -and $r.artifacts[0].present) "Running cancellation evidence lost: $($r | ConvertTo-Json -Compress)"
        Require ($r.activity.rootTerminationRequested -and $r.activity.exitSource -eq 'runnerTerminationRequested' -and
            $r.activity.treeTerminationReason -eq 'userCancelled') 'Runner cancellation not recorded.'
        $fixtureState = 'disconnect'
        New-Submission; $r = Run-Submitted 'environmentFailed'
        Require ($r.error -like '*No eligible*' -and $r.processExitCode -eq 1 -and $r.artifacts[0].present) 'Lost desktop was ignored.'
    }
    Check 'exit zero between polls cannot hide a cancellation or an expired deadline' {
        $blockPoll = $true
        $fixtureState = 'cancelling'
        New-Submission; $r = Run-Submitted 'cancelled'
        Require ($r.reason -eq 'userCancelled' -and $r.exitCode -eq 125 -and $r.processExitCode -eq 0) 'Lost cancellation or child exit code.'
        Require ($r.activity.exitSource -eq 'processExit' -and !$r.activity.rootTerminationRequested) 'Already exited app attributed to runner.'
        $fixtureState = 'late'; $clockSeconds = 2
        New-Submission; $r = Run-Submitted 'timedOut'
        Require ($r.reason -eq 'runtimeTimeout' -and $r.exitCode -eq 124 -and $r.processExitCode -eq 0) 'Lost timeout or child exit code.'
        Require ($r.activity.exitSource -eq 'processExit' -and !$r.activity.rootTerminationRequested) 'Already exited app attributed to timeout.'
    }
    Check 'group deadline survives a suite timer reset and does not relax a shorter suite limit' {
        $gid=[guid]::NewGuid().ToString('N')
        New-Submission @{mode='probe';managed=$true;groupId=$gid;groupDeadlineUtc=[DateTimeOffset]::UtcNow.AddSeconds(-2).ToString('o')}
        $r=Run-Submitted 'timedOut'
        Require ($r.exitCode -eq 124 -and $r.reason -eq 'groupTimeout' -and $r.groupId -ceq $gid -and
            ![IO.File]::Exists("$root\jobs\$script:job\started.json")) 'Expired group entered the desktop.'
        $test=[pscustomobject]@{Request=[pscustomobject]@{mode='run';managed=$true;requireAutoApproval=$true;groupId=$gid
            groupDeadlineUtc=[DateTimeOffset]::UtcNow.AddSeconds(60).ToString('o')};Clock=[Diagnostics.Stopwatch]::StartNew()
            Cancel="$root\no-cancel";Seconds=60;Result=@{}}
        Initialize-RdpGroupDeadline $test
        $test.GroupBudget.limit=0
        $test.Clock.Restart()
        Reject { Assert-RdpRunPending $test } '*group reached*'
        $test.GroupBudget.limit=60
        $test.Seconds=0
        Reject { Assert-RdpRunPending $test } '*runtime limit*'
    }
    Check 'staged child verifies a pinned registration through start, result and failure' {
        # Exercise real immutable snapshot checks. No process or real scheduler is involved.
        . "$runner\Common.ps1"
        $config=[pscustomobject]@{stateRoot=$root;submitterSids=@($sid);targetSid=$sid
            registryRoot="$root\registry";snapshotRoot="$root\snapshots"}
        $deployment=[guid]::NewGuid().ToString('N')
        $folder="$root\snapshots\$deployment"
        $registry="$root\registry\sample.json"
        $file="$folder\plan.json"
        [void][IO.Directory]::CreateDirectory($folder)
        [void][IO.Directory]::CreateDirectory($config.registryRoot)
        [IO.File]::WriteAllText("$folder\Test.ps1",'exit 0')
        Write-RdpJson $file @{version=1;project='sample';suites=@{smoke=@{executable='Test.ps1';workingDirectory='.';timeoutSeconds=15}}}
        $digest=Get-RdpSnapshotId $folder
        $record=@{project='sample';snapshotRoot=$folder;snapshot=$digest;manifest='plan.json';submitterSids=@($sid)}
        Write-RdpJson $registry $record
        $approval=[guid]::NewGuid().ToString('N')
        function Get-RdpAutoApproval { [pscustomobject]@{approved=$true;grantId=$approval;scope='scriptSnapshot'} }
        function Invoke-RdpJobProcess($Context) {
            foreach ($locked in $registry,$file) {
                try {
                    [IO.File]::Open($locked,'Open','ReadWrite','None').Dispose()
                    throw 'Deployment lock released before the child completed.'
                } catch [IO.IOException] {
                    if (($_.Exception.HResult -band 65535) -notin 32,33) { throw }
                }
            }
            $live=Get-RdpStatus $config $Context.Request "$root\inbox\$sid" $sid
            Require ($live.state -ceq 'running' -and $live.stageName -ceq 'scan' -and $live.deploymentVerified -and
                $live.deploymentId -ceq $deployment -and $live.deploymentManifest -ceq 'plan.json') 'Missing live deployment binding.'
            $Context.Result.processExitCode=0
        }
        $token=[guid]::NewGuid().ToString('N')
        $lease=[Threading.EventWaitHandle]::new($true,'ManualReset',"Global\RdpTestRunner.Managed.$workerSession.$token")
        try {
            $step=@{managed=$true;interactive=$false;ownerToken=$token;requireAutoApproval=$true;approvalId=$approval
                snapshot=$digest;stage='scan';deploymentId=$deployment;deploymentManifest='plan.json'
                groupId=[guid]::NewGuid().ToString('N');groupDeadlineUtc=[DateTimeOffset]::UtcNow.AddSeconds(60).ToString('o')}
            New-Submission $step
            $r=Run-Submitted 'passed'
            $req=Read-RdpJson "$root\inbox\$sid\$script:job.json"
            Require ($r.stage -ceq 'complete' -and $r.stageName -ceq 'scan' -and $r.deploymentVerified -and
                $r.deploymentId -ceq $deployment -and $r.deploymentManifest -ceq 'plan.json') 'Missing final deployment evidence.'
            Assert-RdpRecordBinding $r $req $sid
            foreach ($name in 'stageName','deploymentId','deploymentManifest','deploymentVerified','groupId') {
                $saved=$r.$name
                $r.$name=if ($name -eq 'deploymentVerified') { $false } else { 'wrong' }
                Reject { Assert-RdpRecordBinding $r $req $sid } '*Deployment receipt mismatch*'
                $r.$name=$saved
            }
            foreach ($locked in $registry,$file) { [IO.File]::Open($locked,'Open','ReadWrite','None').Dispose() }
            $wrong=$step.Clone()
            $wrong.approvalId=[guid]::NewGuid().ToString('N')
            New-Submission $wrong
            $r=Run-Submitted 'environmentFailed'
            $req=Read-RdpJson "$root\inbox\$sid\$script:job.json"
            Assert-RdpRecordBinding $r $req $sid
            Require ($r.reason -ceq 'approvalRequired' -and $r.deploymentVerified -eq $false) 'Revoked grant returned verified evidence.'
            $record.snapshotRoot="$root\snapshots\$([guid]::NewGuid().ToString('N'))"
            Write-RdpJson $registry $record -Replace
            New-Submission $step
            $r=Run-Submitted 'environmentFailed'
            $req=Read-RdpJson "$root\inbox\$sid\$script:job.json"
            $failure=Get-RdpStatus $config $req "$root\inbox\$sid" $sid
            Require ($failure.reason -ceq 'deploymentChanged' -and $failure.deploymentVerified -eq $false -and
                ![IO.File]::Exists("$root\jobs\$script:job\started.json")) 'Changed registration ran or lost its failure receipt.'
            [IO.File]::Open($registry,'Open','ReadWrite','None').Dispose()
            Reject { Open-RdpDeployment $config sample $deployment '..\plan.json' } '*Invalid deployment*'
        } finally { $lease.Dispose() }
    }
    Check 'runtime timeout then repeat same suite' {
        $clockSeconds = 1; $fixtureState = 'hang'
        New-Submission; $r = Run-Submitted 'timedOut'; Require ($r.exitCode -eq 124) 'Timeout code lost.'
        Require ($r.processExitCode -eq 124 -and $r.activity.rootTerminationRequested -and
            $r.activity.exitSource -eq 'runnerTerminationRequested' -and
            $r.activity.treeTerminationReason -eq 'runtimeTimeout') 'Runner timeout not recorded.'
        $clockSeconds = 12; $fixtureState = 'ok'
        New-Submission; $r = Run-Submitted 'passed'; Require ($r.artifacts[0].present) 'Retry lacked new evidence.'
    }
    Write-Output "$checks worker test groups passed."
} finally {
    $ownedPath = [IO.Path]::GetFullPath($root)
    $tempDirectory = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    if ([IO.Path]::GetDirectoryName($ownedPath) -ieq $tempDirectory -and
        [IO.Path]::GetFileName($ownedPath) -match '^rdp-worker-[0-9a-f]{32}$' -and [IO.Directory]::Exists($ownedPath)) {
        Remove-Item -LiteralPath $ownedPath -Recurse -Force
    }
}
