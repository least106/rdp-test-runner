#requires -Version 7.6
# Black-box the packaged stdio entry with an isolated fake CLI. No desktop or system task.
$ErrorActionPreference = 'Stop'
$source = & "$PSScriptRoot\..\Get-TestRunner.ps1"
$repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. "$source\Common.ps1"
. "$source\Session.ps1"
. "$source\AutoDesktop.ps1"
. "$PSScriptRoot\..\McpTestClient.ps1"

function Assert-Mcp($Ok, $Detail) { if (!$Ok) { throw $Detail } }
function Get-ComparisonId([string]$Case) { 'ce' + $Case + ('a' * 28) }
function Get-GroupId([string]$Case) { 'cd' + $Case + ('a' * 28) }
function Get-RunId([string]$Case) { 'cb' + $Case + ('a' * 28) }
function Get-StageId([string]$Case) { 'ca' + $Case + ('a' * 28) }
function Get-ExternalId([string]$Case) { 'cc' + $Case + ('b' * 28) }
function Get-ManagedId([string]$Case) { 'dc' + $Case + ('a' * 28) }
function Assert-ComparisonPrivacy($Reply) {
    Assert-Mcp (($Reply | ConvertTo-Json -Depth 12) -notmatch 'private-|manifestHash|originSessionId|"snapshot"|4{32}|5{32}') 'Leaked comparison inputs or private runner data.'
}
function Send-Call($Id, $Tool, $Arguments) {
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/call';id=$Id;params=@{name=$Tool;arguments=$Arguments}}
}
function Assert-ProtocolError([string]$Line, [int]$Code) {
    $server.Process.StandardInput.WriteLine($Line)
    $reply = Read-McpTestReply $server
    Assert-Mcp ($reply.error.code -eq $Code) "Expected protocol error $Code, got $($reply.error.code)."
}
function Assert-Ping([string]$Key) {
    Send-McpTestMessage $server @{jsonrpc='2.0';method='ping';id=$Key}
    $reply = Read-McpTestReply $server
    Assert-Mcp ($reply.id -ceq $Key -and $null -ne $reply.result) 'Unexpected reply, diagnostic or blocked ping.'
}

$base = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf = 'rdp-mcp-test-' + [guid]::NewGuid().ToString('N')
$homeDir = Join-Path $base $leaf
$lab = "$homeDir\mock runner"
$server = $null
[void][IO.Directory]::CreateDirectory($lab)
try {
    $null = & "$repoRoot\Install-Skill.ps1" -PackagePath "$homeDir\kit.zip"
    [IO.Compression.ZipFile]::ExtractToDirectory("$homeDir\kit.zip","$homeDir\kit [test]")
    $entry = "$homeDir\kit [test]\rdp-test-runner\scripts\Start-RdpMcp.ps1"
    New-RdpCoreBinary "$lab\RdpCore.dll"
    [IO.File]::WriteAllText("$lab\runner.json",(@{stateRoot=$lab} | ConvertTo-Json))
    [void][IO.Directory]::CreateDirectory("$lab\inbox\$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)")
    [IO.File]::WriteAllText("$lab\rdp-test.ps1",@'
$action=$args[0]
if ($action -eq 'cancel' -and $args[1].StartsWith('ce')) { [Console]::Error.WriteLine('A group summary is read-only'); exit 1 }
[IO.File]::WriteAllText("$PSScriptRoot\$action.called",'yes')
[Console]::Error.WriteLine('private-debug')
function New-ExternalBlocker {
    @{session=12;protocol='rdp';ownership='external';state='active';nextAction='waitForSignOut'
      account='private-account';sid='private-sid';message='private-command'}
}
function Write-Group($Key, $Budget) {
    $case=$Key.Substring(2,2)
    $items=foreach ($i in 0..2) {
        @{id=([string]($i+1))*32;mode=$(if ($i) {'run'} else {'probe'});suite=$(if ($i) {'load'})
          state='passed';dispatched=$true;session=4;exitCode=0;processExitCode=0;autoApproved=[bool]$i
          workerPowerShell='7.6.11';reason='private-text';approvalId='private-grant';path='private-path'}
    }
    $g=@{id=$Key;mode='group';project='demo';snapshot='a'*64;sequence=2;state='passed';exitCode=0;session=4
        autoApproved=$true;managed=$true;budgetSeconds=$Budget;items=$items;originSessionId=1;intent='private-intent'
        owner=@{pid=42};submitterSid='private-sid';binding='private-binding'}
    if ($Key.StartsWith('ca')) {
        $g.comparison=$g.staged=$true
        $g.snapshot=$null
        $items+=@($items[1].Clone(),$items[1].Clone())
        $g.items=$items
        foreach ($i in 1..4) {
            $item=$items[$i]
            $item.id=([string]($i+1))*32
            $item.stage=('cold','cold','other','warm')[$i-1]
            $item.onFailure=if ($i -le 2) {'stop'} else {'continue'}
            $item.reuse=if ($i -eq 4) {'cold'}
            $item.project=if ($i -eq 3) {'second'} else {'demo'}
            $item.snapshot=if ($i -eq 3) {'b'*64} else {'a'*64}
            $item.suite=if ($i -eq 2) {'smoke'} else {'load'}
            $item.deploymentVerified=($case -ne '00')
            $item.deploymentPath='private-source'
        }
        switch ($case) {
            '02' {
                # A failed suite finishes its own stage. Later stages do not dispatch.
                $g.reason='stageFailed'
                foreach ($item in $items[3..4]) {
                    $item.state='skipped'; $item.reason='stageFailed'
                    $item.dispatched=$item.autoApproved=$item.deploymentVerified=$false
                    foreach ($name in 'id','exitCode','processExitCode','session','workerPowerShell') { $item[$name]=$null }
                }
            }
            '05' { $items[3].state=$g.state='testFailed'; $items[3].exitCode=$items[3].processExitCode=$g.exitCode=19 }
            '06' { $g.state='environmentFailed';$g.reason='deploymentChanged';$g.exitCode=1
                $items[4].state='skipped';$items[4].dispatched=$items[4].deploymentVerified=$false }
            '10' { $items[4].stage='elsewhere' }
            '11' { $items[3].snapshot='c'*64 }
            '12' { $items[4].reuse='Cold' }
            '13' { $items[4].deploymentVerified=$false }
            '14' { $items[2].Remove('deploymentVerified') }
            '15' { $items[1].deploymentVerified='true' }
            '16' { $items[2].onFailure='continue' }
            '17' { $items[0].stage='cold' }
            '18' { $g.Remove('staged') }
            '19' { $g.comparison=$false }
            '20' { $items[4].snapshot='b'*64 }
            '21' { $items[3].onFailure='private-parameter' }
            '22' { $items[3].stage='COLD' }
            '23' { $items[4].reuse='private-source' }
            '24' { $items[1].state=$g.state='testFailed';$items[1].exitCode=$g.exitCode=19 }
            '25' { $items[3].project='demo'; $items[3].snapshot='a'*64; $items[3].reuse='cold'; $items[4].reuse='other' }
            '26' { $items[4].stage='..\private-path' }
            '27' { $items[3].project='Demo'; $items[3].snapshot='a'*64 }
            '28' { $items[4].Remove('reuse') }
        }
        if ([int]$case -ge 5) { $case='01' }
    }
    if ($Key.StartsWith('cb')) {
        $g.comparison=$true
        $g.snapshot=$null
        $items[1].project='demo'
        $items[1].snapshot='a'*64
        $items[2].project='other'
        $items[2].suite='smoke'
        $items[2].snapshot='b'*64
        switch ($case) {
            '10' { $items[1].project='other' }
            '11' { $items[2].project='demo' }
            '12' { $items[2].snapshot='a'*64 }
            '13' { $items[2].suite='load' }
            '14' { $g.comparison=$false }
            '15' { $g.snapshot='a'*64 }
            '16' { $items[0].mode='run';$items[0].suite='smoke' }
            '17' { $items[2].project='../private-path' }
            '18' { $items[2].snapshot='private-hash' }
            '19' { $g.legacy=$true }
            '20' { $g.items=@($items[0],$items[1],$items[2],$items[1]) }
            '21' { $g.autoApproved=$false }
        }
        if ([int]$case -ge 10) { $case='01' }
    }
    switch ($case) {
        { $_ -in '00','06' } { $g.state='queued';$g.managed=$false;$g.session=$g.exitCode=$null
            $g.waitingClientAction='waitForHandoff'
            foreach ($item in $items) {
                $item.state='pending';$item.dispatched=$item.autoApproved=$false
                foreach ($name in 'id','exitCode','processExitCode','session','workerPowerShell') { $item[$name]=$null }
            }
        }
        '02' { $items[1].exitCode=$items[1].processExitCode=$g.exitCode=19; $items[1].state=$g.state='testFailed' }
        '03' { [Console]::Error.WriteLine('Group approval required.'); exit 6 }
        '04' { [Console]::Error.WriteLine('Reserved request ID.'); exit 1 }
        '05' { $g.Remove('autoApproved'); $g.Remove('managed') }
        '06' { $g.autoApproved=$false; $g.state='environmentFailed'; $g.reason='approvalRequired'; $g.exitCode=1
            $g.snapshot=$null; foreach ($item in $items) { $item.state='skipped' } }
        '10' { $g.project='other' }
        '11' { $g.snapshot='private-path' }
        '12' { $g.items=$items[1..2] }
        '13' { $g.managed=$false }
        '14' { $items[2].id=$items[1].id }
        '15' { $items[2].mode='probe'; $items[2].suite=$null }
        '16' { $items[1].suite='other' }
        '17' { $items[2].autoApproved=$false }
        '18' { $items[0].session=3 }
        '19' { $items[1].snapshot='b'*64 }
        '20' { $items[2].dispatched=$false }
        '21' { $items[2].processExitCode='private-result' }
        '22' { $items[2].id=$null }
        '23' { $g.budgetSeconds++ }
        '24' { $items[1].processExitCode=19 }
        '25' { $g.state='testFailed'; $g.exitCode=19 }
        '26' { $items[1].state=$g.state='testFailed'; $items[1].exitCode=19 }
        '27' { $g.state='queued'; $g.exitCode=$null }
        '28' { $items[1].state=$g.state='testFailed'; $items[1].exitCode=$g.exitCode=19; $items[1].autoApproved=$false }
    }
    ConvertTo-Json -InputObject $g -Depth 6 -Compress
    exit ([int]$g.exitCode)
}
function Write-Comparison($Key, $Budget) {
    # Model one atomic group summary per request. The case code selects its current generation.
    $case=$Key.Substring(2,2)
    $start=[DateTimeOffset]::Parse('2030-01-02T12:00:00Z')
    $items=foreach ($i in 0..2) {
        $probe=$i -eq 0
        @{id=([string]($i+1))*32;role=('probe','prebuilt','ondemand')[$i];mode=$(if ($probe) {'Probe'} else {'ReimportMonitor'})
            snapshot=($null,('4'*32),('5'*32))[$i];manifestHash=$(if (!$probe) {'a'*64});path='private-path'
            state='passed';reason=$null;dispatched=$true;exitCode=0;session=4;checks=$(if (!$probe) {16})
            started=$start.AddSeconds(2*$i).ToString('o');finished=$start.AddSeconds(2*$i+1).ToString('o');workerPowerShell='7.6.11'}
    }
    $g=@{id=$Key;mode='group';legacy=$true;project='framerai';sequence=1;state='passed';exitCode=0;reason=$null
        budgetSeconds=$Budget;queuedAt=$start.AddSeconds(-1).ToString('o');started=$start.ToString('o')
        deadlineUtc=$start.AddSeconds($Budget).ToString('o');finished=$start.AddSeconds(6).ToString('o')
        autoApproved=$true;managed=$true;session=4;originSessionId=1;intent='private-intent';approvalId='private-grant';items=$items}
    if ($case -in '00','01','03','08','09') {
        foreach ($item in $items) {
            if ($case -notin '00','09' -and $item.role -ne 'ondemand') { continue }
            $item.state='pending';$item.dispatched=$false
            foreach ($name in 'id','exitCode','session','started','finished','checks','workerPowerShell') { $item[$name]=$null }
        }
    }
    switch ($case) {
        '00' { $g.state='queued'; $g.managed=$false
            foreach ($name in 'sequence','started','deadlineUtc','finished','session','exitCode') { $g[$name]=$null } }
        {$_ -in '01','08'} {
            $g.state='running'; $g.finished=$g.exitCode=$null
            $items[1].state='running'
            foreach ($name in 'exitCode','started','finished','checks','workerPowerShell') { $items[1][$name]=$null }
        }
        '03' { $g.state='timedOut'; $g.exitCode=124; $g.finished=$g.deadlineUtc
            $items[2].state='skipped'; $items[2].reason=$g.reason='groupTimeout' }
        '04' { $g.state=$items[1].state='testFailed'; $items[1].exitCode=$g.exitCode=19; $g.reason='childFailed' }
        '05' { [Console]::Error.WriteLine('Comparison approval required.'); exit 1 }
        '06' { $g.Remove('autoApproved'); $g.Remove('managed') }
        '07' { [Console]::Error.WriteLine('Reserved request ID.'); exit 1 }
        '08' { $g.state='environmentFailed'; $g.exitCode=1; $g.reason='coordinatorStopped'; $g.finished=$start.AddSeconds(3).ToString('o')
            $items[1].state='unknown'; $items[1].reason='private-error'; $items[2].state='skipped'; $items[2].reason=$g.reason }
        '09' { $g.state='environmentFailed'; $g.exitCode=1; $g.reason='desktopUnavailable'; $g.session=$null; $g.managed=$false
            $g.desktopBlocker=New-ExternalBlocker
            foreach ($item in $items) { $item.state='skipped'; $item.reason=$g.reason } }
        '10' { $g.autoApproved=$false }
        '11' { $g.managed=$false }
        '12' { $g.id='f'*32 }
        '13' { $items[1].role='ondemand' }
        '14' { $items[0].mode='ReimportMonitor' }
        '15' { $items[2].snapshot='6'*32 }
        '16' { $items[2].id=$items[1].id }
        '17' { $items[1].checks=0 }
        '18' { $items[2].dispatched=$false }
        '19' { $g.budgetSeconds++ }
        '20' { $g.items=$items[0..1] }
        '21' { $g.legacy=$false }
        '22' { $g.project='another' }
        '23' { $items[0].started='private-time' }
        '24' { $items[1].workerPowerShell='private-version' }
        '25' { $items[0].session=2 }
        '26' { $items[1].snapshot='6'*32 }
        '27' { $items[1].state=$g.state='testFailed'; $g.exitCode=19 }
        '28' { $g.state='running'; $g.exitCode=0 }
    }
    ConvertTo-Json -InputObject $g -Depth 6 -Compress
    exit ([int]$g.exitCode)
}
function Write-Managed($Key) {
    $receipt=@{id=$Key;state='passed';mode='run';exitCode=0;session=4;project='demo';suite='smoke'
        snapshot='a'*64;managed=$true;interactive=$false;autoApproved=$true;grantId='private-grant'}
    switch ($Key.Substring(2,2)) {
        '00' { $receipt.handoffBlocked=$true; $receipt.waitingClientAction='waitForHandoff' }
        '01' { $receipt.state='testFailed'; $receipt.exitCode=19 }
        # No worker report exists at this point. Do not synthesize any binding.
        '02' { $receipt=@{id=$Key;state='queued';exitCode=$null;handoffBlocked=$true;blockedByJob='private-owner'} }
        '03' { $receipt.state='running'; $receipt.exitCode=$null }
        '10' { $receipt.Remove('project') }
        '11' { $receipt.Remove('suite') }
        '12' { $receipt.session=0 }
        '13' { $receipt.snapshot='private-path' }
        '14' { $receipt.state='testFailed'; $receipt.exitCode=19; $receipt.managed=$false }
        '15' { $receipt.state='testFailed'; $receipt.exitCode=19; $receipt.autoApproved=$false }
        '16' { $receipt.mode='probe' }
        '17' { $receipt.interactive=$true }
        '18' { $receipt.state='testFailed' }
        '19' { $receipt.state='running' }
        '20' { $receipt.state='running'; $receipt.exitCode=$null; $receipt.autoApproved=$false }
    }
    ConvertTo-Json -InputObject $receipt -Compress
    exit ([int]$receipt.exitCode)
}
function Write-External($Action,$Key,$Session) {
    $case=if ($Key) { $Key.Substring(2,2) } else { '00' }
    $reply=@{project='demo';suite='manual';snapshot='a'*64;session=$Session;interactive=$true;managed=$false
        approvalId='private-grant';offerId='private-offer';grant='private-grant';externalLogon='private-logon'
        submitterSid='private-sid';userSid='private-user';path='private-path';description='private-description'}
    if ($Action -eq 'preflight') {
        $reply.requirements=@{script=$true;requiresAdministrator=$false;requiresInteraction=$true;uiAccess=$false
            executionLevel='unknown';command='private-command'}
        $reply.authorizationRequired=$true
        $reply.recommendedMode='interactive'
        $reply.cleanupApp='Sample.exe'
        switch ($Session) {
            5  { $reply.requirements.executionLevel='asInvoker'; $reply.requirements.script=$reply.requirements.requiresInteraction=$false
                $reply.cleanupApp=$null }
            11 { [Console]::Error.WriteLine('External session unavailable.'); exit 1 }
            12 { [Console]::Error.WriteLine('External suite unsupported.'); exit 1 }
            13 { $reply.session=14 }
            14 { $reply.authorizationRequired=$false }
            15 { $reply.cleanupApp='C:\private-path.exe' }
            16 { $reply.requirements.requiresAdministrator=$true }
            17 { $reply.requirements.requiresInteraction=$false }
            18 { $reply.requirements.script=$false }
            19 { $reply.requirements.executionLevel='highestAvailable'; $reply.requirements.script=$false }
            20 { $reply.requirements.uiAccess=$true }
            21 { $reply.scriptReviewRequired='true' }
            22 { $reply.scriptReviewRequired=$true }
            23 { $reply.requirements.requiresInteraction=$false; $reply.scriptReviewRequired=$true }
            24 { $reply.requirements.requiresInteraction=$false; $reply.cleanupApp=$null; $reply.scriptReviewRequired=$false }
            25 { $reply.requirements.requiresInteraction=$false; $reply.cleanupApp=$null; $reply.scriptReviewRequired=$true
                $reply.reviewHash='private-digest'; $reply.dependencies=@('private-path') }
        }
    } elseif ($Action -eq 'preview') {
        $reply.id=$Key
        $reply.phase='authorized'
        $reply.canSubmit=$true
        $reply.cleanupApps=@('Sample.exe','Client.exe')
        $reply.expiresAt='2030-01-02T12:00:00Z'
        $reply.uacRequested=$false
        switch ($case) {
            '01' { $reply.phase='submitted'; $reply.canSubmit=$false }
            '02' { $reply.phase='expired'; $reply.canSubmit=$false }
            '03' { [Console]::Error.WriteLine('No external authorization.'); exit 1 }
            '04' { $reply.uacRequested=$true }
            '05' { $reply.cleanupApps=@('C:\private-path.exe') }
            '06' { $reply.phase='expired' }
            '07' { $reply.id='e'*32 }
            '08' { $reply.session=0 }
            '09' { $reply.expiresAt='private-time' }
        }
    } else {
        $reply.id=$Key
        $reply.state='running'
        $reply.mode='run'
        $reply.workerPowerShell='7.6.11'
        $reply.autoApproved=$false
        switch ($case) {
            '01' { $reply.state='queued'; $reply.session=$null }
            '02' { $reply.state='passed'; $reply.exitCode=0 }
            '03' { [Console]::Error.WriteLine('External approval required.'); exit 1 }
            '04' { [Console]::Error.WriteLine('External authorization expired.'); exit 1 }
            '05' { [Console]::Error.WriteLine('External binding changed.'); exit 1 }
            '06' { $reply.snapshot='b'*64 }
            '07' { $reply.managed=$true }
            '08' { $reply.project='other' }
            '09' { $reply.session=5 }
            '10' { $reply.interactive=$false }
            '11' { $reply.autoApproved=$true }
            '12' { $reply.state='environmentFailed'; $reply.exitCode=1; $reply.reason='externalSessionChanged' }
            '13' { $reply.state='environmentFailed'; $reply.exitCode=1; $reply.reason='externalRegistrationChanged' }
        }
    }
    ConvertTo-Json -InputObject $reply -Depth 5 -Compress
    exit 0
}
switch ($action) {
    sessions {
        if ($args.Count -ne 1) { exit 1 }
        $row=@{id=4;state=0;protocol=2;eligible=$true;account='private-account';userSid='private-user'}
        $items=@($row,$row.Clone())
        foreach ($variation in @(@{id=0},@{id=3;eligible=$false},@{id=5;state=4},@{id=6;protocol=0},
            @{id=7;error='private-error'},@{id='9'},@{id=8;eligible='true'})) {
            $bad=$row.Clone()
            foreach ($field in $variation.Keys) { $bad[$field]=$variation[$field] }
            $items+=$bad
        }
        ConvertTo-Json -InputObject $items -Compress
        exit 0
    }
    preflight {
        $session=[int]$args[6]
        if (($args -join ' ') -cne "preflight --project demo --suite manual --session $session") { exit 1 }
        Write-External $action $null $session
    }
    preview {
        if ($args.Count -ne 2) { exit 1 }
        Write-External $action $args[1] 4
    }
    submitexternal {
        $key=$args[10]
        if (($args -join ' ') -cne "submitexternal --project demo --suite manual --session 4 --snapshot $('a'*64) --request-id $key") { exit 1 }
        Write-External $action $key 4
    }
    projects {
        if ([IO.File]::Exists("$PSScriptRoot\bad-snapshot")) {
            '[{"project":"demo","suites":["smoke"],"snapshot":"private-path"}]'
        } else { '[]' }
        exit 0
    }
    inspect {
        ConvertTo-Json -InputObject @{project='demo';suite=$args[4];snapshot='private-path';recommendedMode='auto'} -Compress
        exit 0
    }
    view {
        $key=$args[1]
        if (($args -join ' ') -cne "view $key") { exit 1 }
        $code=0
        $reply=@{id=$key;viewing=$true;session=4;project='demo';suite='smoke';alreadyOpen=$false
            viewerPid=8554;screen='private-image';path='private-path'}
        switch ($key[0].ToString()) {
            '1' { $reply.id='b'*32 }
            '2' { $reply.alreadyOpen=$true }
            '3' { $reply.alreadyOpen='no' }
            '4' { $reply.viewing=$false; $reply.reason='observationNotAllowed'; $code=4 }
            '5' { $reply.viewing=$false; $reply.reason='private-failure'; $code=4 }
            '6' { $reply.session=0 }
            '7' { $reply.project='../outside' }
        }
        ConvertTo-Json -InputObject $reply -Compress
        exit $code
    }
    observe {
        $key=$args[1]
        $shot=($args -join ' ') -ceq "observe $key --screenshot"
        if (!$shot -and ($args -join ' ') -cne "observe $key") { exit 1 }
        $window=@{pid=321;title='示例';x=-10;y=20;width=50;height=80;path='private-path'}
        $o=@{id=$key;observed=$true;session=4;project='demo';suite='smoke';capturedAt='2030-01-01T01:02:03.1234567Z'
            foreground=$window;windows=@($window);screenshot=$null;worker='private-worker'}
        if ($shot -or $key.StartsWith('3')) {
            $o.screenshot=@{mimeType='image/png';width=1;height=1;path='private-image'
                data='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='}
        }
        switch ($key[0].ToString()) {
            '1' { $o.id='c'*32 }
            '2' { $o.foreground=$null; $o.windows=@() }
            '4' { $o.foreground=$window.Clone(); $o.foreground.pid=444 }
            '5' { $o.screenshot.width=2 }
            '6' { $o.screenshot.data='junk!!' }
            '7' { $o.observed=$false; $o.reason='notRunning' }
            '8' { $o.screenshot.data=[Convert]::ToBase64String([byte[]]::new(1048577)) }
            '9' { $o.screenshot.data='A'*128 }
            'a' { $o.screenshot=$null }
            'c' { $o.screenshot.mimeType='image/jpeg' }
            'd' { $o.windows=@($window)*33 }
            'e' { $window.title='x'*161 }
            'f' { $o.session=0 }
        }
        ConvertTo-Json -InputObject $o -Compress -Depth 6
        if (!$o.observed) { exit 2 }
        exit 0
    }
    queue {
        '{"count":1,"paused":false,"blockingApps":["private-app"],"items":[{"mode":"review","position":1,"id":"private-offer","project":"private-project","state":"running"}]}'
        exit 0
    }
    run {
        $key=$args[10]
        if (($args -join ' ') -cne "run --project demo --suite smoke --impact blocking --needed-by 2030-01-02T12:00:00Z --request-id $key --approval auto --desktop managed --wait 0") { exit 1 }
        if ($key.StartsWith('dc')) { Write-Managed $key }
        if ($key.StartsWith('c')) {
            ConvertTo-Json -Compress -InputObject @{id=$key;state='passed';exitCode=0;autoApproved=$false;managed=$false}
            exit 0
        }
        ConvertTo-Json -Compress -InputObject @{id=$key;state='queued';project='demo';suite='smoke';waitingClientAction='private-command'}
        exit 0
    }
    submitgroup {
        $key=$args[8];$budget=[int]$args[6]
        if (($args -join ' ') -cne "submitgroup --project demo --suites @probe,load,load --budget-seconds $budget --request-id $key") { exit 1 }
        Write-Group $key $budget
    }
    comparesuites {
        $key=$args[6];$budget=[int]$args[4]
        if (($args -join ' ') -cne "comparesuites --runs demo:load:$('a'*64),other:smoke:$('b'*64) --budget-seconds $budget --request-id $key") {exit 1}
        Write-Group $key $budget
    }
    stages {
        $key=$args[6];$budget=[int]$args[4]
        $plan="cold:demo:$('a'*64):load+smoke:stop,other:second:$('b'*64):load:continue,warm:@cold:load:continue"
        if (($args -join ' ') -cne "stages --stages $plan --budget-seconds $budget --request-id $key") {exit 1}
        Write-Group $key $budget
    }
    compare {
        $key=$args[8];$budget=[int]$args[6]
        if (($args -join ' ') -cne "compare --prebuilt-snapshot $('4'*32) --on-demand-snapshot $('5'*32) --budget-seconds $budget --request-id $key") { exit 1 }
        Write-Comparison $key $budget
    }
    status {
        $key=$args[1]
        if ($key.StartsWith('dc')) { Write-Managed $key }
        if ($key.StartsWith('ca')) { Write-Group $key 120 }
        if ($key.StartsWith('cb')) { Write-Group $key 120 }
        if ($key -cmatch '^cc[0-9]{2}b{28}$') { Write-External $action $key 4 }
        if ($key.StartsWith('ce')) { Write-Comparison $key 120 }
        if ($key.StartsWith('cd')) { Write-Group $key 120 }
        if ($key.StartsWith('9')) {
            $block=New-ExternalBlocker
            $reply=@{id=$key;state='environmentFailed';exitCode=1;reason='desktopUnavailable';stage='desktop'
                session=$null;dispatched=$false;originSessionId=1;error='private-error';desktopBlocker=$block}
            switch ($key.Substring(0,2)) {
                '90' { $block.state='disconnected'; $reply.stage='queue'; $reply.reason='dispatchRejected' }
                '91' { $block.ownership='managed'; $block.state='loggingOff'; $block.nextAction='waitForRelease' }
                '92' { $block.session=$null; $block.ownership=$block.protocol=$block.state='unknown'; $block.nextAction='checkDesktop' }
                '93' { $block.session='12' }
                '94' { $block.session=0 }
                '95' { $block.session=1 }
                '96' { $block.protocol='private-protocol' }
                '97' { $block.ownership='private-owner' }
                '98' { $block.state='private-state' }
                '99' { $block.nextAction='private-command' }
                '9a' { $block.session=$null }
                '9b' { $block.nextAction='waitForRelease' }
                '9c' { $reply.reason='approvalRequired' }
                '9d' { $reply.dispatched=$true }
                '9e' { $block.Remove('session') }
                '9f' { $block.protocol='unknown'; $block.nextAction='checkDesktop' }
            }
            ConvertTo-Json -Compress -Depth 4 -InputObject $reply
            exit 1
        }
        if ($key.StartsWith('a')) {
            [IO.File]::WriteAllText("$PSScriptRoot\$key.waiting","$PID")
            Start-Sleep -Seconds 12
        }
        if ($key.StartsWith('c')) { $key='d'*32 }
        if ($key.StartsWith('d')) { 'x' * 1048577; exit 0 }
        if ($key.StartsWith('e')) { '{"state":"passed","id":"broken"}'; exit 0 }
        if ($key.StartsWith('f')) { exit 1 }
        $exits=@{stage='completed';windowsRequest='attempted';desktop='console';codexApproval='notObservable'
            remaining=1;unknown=0;allExited=$false;allOfferedExited=$true;observationIncomplete=$false;nextAction='manualReview'
            offerId='private-offer';reason='private-failure';apps=@(
                @{image='Primary.exe';pid=102;created='120';state='exited';observedAt='2030-01-02T12:00:00.1234567Z';inOffer=$true;nextAction='none';path='private-path'},
                @{image='关联.exe';pid=103;created='121';state='present';observedAt='2030-01-02T12:00:01Z';inOffer=$false;nextAction='manualReview'}
            )}
        switch ($key[0].ToString()) {
            '1' { $exits.apps[0].image='C:\private-secret.exe' }
            '2' { $exits.apps[0].image='..\private-secret.exe' }
            '3' { $exits.allExited=$true }
            '4' { $exits.unknown=3 }
            '5' { $exits.apps[1]=$exits.apps[0]; $exits.remaining=0 }
            '6' { $exits.nextAction='private-command' }
            '7' { $exits.windowsRequest='confirmed' }
            '8' { $exits.reason='dispatchTimeout'; $exits.stage='expired'; $exits.windowsRequest='notAttempted'
                $exits.apps[0].observedAt='private-time'
                $exits.observationIncomplete=$true; $exits.nextAction='checkStatus'
                $exits.unknown=1; $exits.remaining=0; $exits.apps[1].state='unknown'; $exits.apps[1].nextAction='checkStatus' }
        }
        ConvertTo-Json -Compress -Depth 6 -InputObject @{id=$key;state='testFailed';exitCode=19;reason='testFailed';error='private-detail'
            exitReceipt=$exits;mode='run';managed=$false;interactive=$true
            submitterSid='private-sid';jobDirectory='private-path';approvalId='private-grant';exitReview=@{offerId='private-offer'}
            estimate=@{confidence=@{level='low';reason='variableHistory';extra='private-content'}}}
        exit 19
    }
    default { exit 1 }
}
'@)
    # The portable sessions action normally invokes the bundled CLI. Keep it
    # pointed at this fixture so this test never enumerates real sessions.
    [IO.File]::Copy("$lab\rdp-test.ps1",(Join-Path (Split-Path $entry -Parent) 'runner\rdp-test.ps1'),$true)
    $server = Start-McpTestClient -InstallRoot $lab -Entry $entry -NoHandshake
    Assert-ProtocolError '{"jsonrpc":"2.0","method":"tools/list","id":0}' -32600
    foreach ($line in '{','{"jsonrpc":"2.0","method":"\ud800","id":1}',
        '{"jsonrpc":"2.0","method":"ping","id":"\udfff"}',
        '{"jsonrpc":"2.0","method":"ping","id":1,"\ud800":true}',
        '{"jsonrpc":"2.0","method":"ping","id":1,"params":{"x":1,"x":2}}') {
        Assert-ProtocolError $line -32700
    }
    Assert-ProtocolError ('z' * 66000) -32600
    Assert-ProtocolError '[]' -32600
    Assert-ProtocolError '{"jsonrpc":"2.0","id":null,"method":"ping"}' -32600
    Assert-Ping '空闲检查'
    $init = @{jsonrpc='2.0';id=3;method='initialize';params=@{
        protocolVersion='unsupported';clientInfo=@{name='fixture';version='1'};capabilities=@{}
    }}
    Send-McpTestMessage $server $init
    $reply = Read-McpTestReply $server
    Assert-Mcp ($reply.result.protocolVersion -ceq '2025-11-25') 'Failed version negotiation.'
    Assert-Mcp ($reply.result.serverInfo.name -ceq 'rdp-test-runner' -and
        $reply.result.serverInfo.version -ceq '0.4.5') 'Stale MCP package version.'
    Assert-ProtocolError '{"jsonrpc":"2.0","method":"tools/list","id":1}' -32600
    Send-McpTestMessage $server @{jsonrpc='2.0';method='notifications/initialized'}
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/list';id=2}
    $tools = (Read-McpTestReply $server).result.tools
    Assert-Mcp ($tools.Count -eq 16 -and !($tools | Where-Object { $_.inputSchema.additionalProperties -ne $false }) -and
        ($tools | Where-Object { $_.annotations.destructiveHint }).Count -eq 5) 'Check tool schemas.'
    $external=$tools|Where-Object name -CEQ rdp_submit_external
    Assert-Mcp ($external.annotations.destructiveHint -and !$external.annotations.readOnlyHint -and
        ($external.inputSchema.required -join ' ') -ceq 'project suite sessionId snapshot requestId' -and
        $external.inputSchema.properties.sessionId.minimum -eq 1 -and
        ($tools | Where-Object {$_.name -in 'rdp_sessions','rdp_preflight','rdp_preview' -and $_.annotations.readOnlyHint}).Count -eq 3) 'Unsafe external schema.'
    $tool=$tools | Where-Object name -CEQ rdp_group
    $schema=$tool.inputSchema
    $fields='budgetSeconds project requestId suites'
    Assert-Mcp ($tool.annotations.destructiveHint -and !$tool.annotations.readOnlyHint -and $tool.annotations.idempotentHint -and
        ($schema.required | Sort-Object) -join ' ' -ceq $fields -and
        ($schema.properties.PSObject.Properties.Name | Sort-Object) -join ' ' -ceq $fields -and
        $schema.properties.suites.type -ceq 'array' -and $schema.properties.suites.items.type -ceq 'string' -and
        $schema.properties.suites.minItems -eq 2 -and $schema.properties.suites.maxItems -eq 8 -and
        $schema.properties.budgetSeconds.minimum -eq 5 -and $schema.properties.budgetSeconds.maximum -eq 1800) 'Unsafe group schema.'
    $comparison=$tools | Where-Object name -CEQ rdp_compare
    $schema=$comparison.inputSchema
    $fields='budgetSeconds onDemandSnapshot prebuiltSnapshot requestId runs stages'
    Assert-Mcp ($comparison.annotations.destructiveHint -and !$comparison.annotations.readOnlyHint -and $comparison.annotations.idempotentHint -and
        ($schema.required | Sort-Object) -join ' ' -ceq 'budgetSeconds requestId' -and
        ($schema.properties.PSObject.Properties.Name | Sort-Object) -join ' ' -ceq $fields -and
        $schema.properties.budgetSeconds.type -ceq 'integer' -and $schema.properties.budgetSeconds.minimum -eq 5 -and
        $schema.properties.budgetSeconds.maximum -eq 1800) 'Unsafe comparison schema.'
    Assert-Mcp ($schema.properties.runs.items.additionalProperties -eq $false -and $schema.properties.runs.minItems -eq 2 -and
        $schema.properties.runs.maxItems -eq 7 -and ($schema.properties.runs.items.required -join ' ') -ceq 'project suite snapshot') 'Unsafe run schema.'
    $stages=$schema.properties.stages
    Assert-Mcp ($stages.items.additionalProperties -eq $false -and $stages.minItems -eq 2 -and $stages.maxItems -eq 7 -and
        ($stages.items.required -join ' ') -ceq 'name suites' -and $stages.items.oneOf.Count -eq 2 -and
        ($stages.items.properties.PSObject.Properties.Name|Sort-Object) -join ' ' -ceq 'name onFailure project reuse snapshot suites' -and
        $stages.items.properties.onFailure.default -ceq 'continue') 'Unsafe staged comparison schema.'
    $watch = $tools | Where-Object name -CEQ rdp_observe
    Assert-Mcp ($watch.annotations.readOnlyHint -and $watch.inputSchema.properties.screenshot.type -ceq 'boolean' -and
        $watch.inputSchema.properties.screenshot.default -is [bool] -and !$watch.inputSchema.properties.screenshot.default -and
        ($watch.inputSchema.required -join ' ') -ceq 'jobId') 'Unsafe observation schema.'
    $viewer = $tools | Where-Object name -CEQ rdp_view
    Assert-Mcp ($viewer.annotations.readOnlyHint -eq $false -and $viewer.annotations.idempotentHint -and
        !$viewer.annotations.destructiveHint -and ($viewer.inputSchema.properties.PSObject.Properties.Name -join ' ') -ceq 'jobId' -and
        ($viewer.inputSchema.required -join ' ') -ceq 'jobId') 'Unsafe viewer schema.'
    'PASS framing, malformed input recovery, lifecycle, version negotiation, names and hints'

    Assert-ProtocolError '{"jsonrpc":"2.0","method":"invoke","id":4}' -32601
    Assert-ProtocolError '{"jsonrpc":"2.0","method":"tools/call","id":4,"params":{"name":"rdp_launch"}}' -32602
    $id='b'*32
    $submit=@{requestId=$id;project='demo';suite='smoke'}
    $group=@{requestId=(Get-GroupId '00');project='demo';suites=@('@probe','load','load');budgetSeconds=120}
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/call';params=@{name='rdp_group';arguments=$group}}
    foreach ($field in $group.Keys) {
        $bad=$group.Clone(); $bad.Remove($field)
        $r=Invoke-McpTestTool $server rdp_group $bad
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') "Missing group field $field accepted."
    }
    foreach ($invalid in @(@{budgetSeconds=4},@{budgetSeconds=1801},@{budgetSeconds='5'},@{budgetSeconds=10.1},
        @{suites='load,load'},@{suites=@('load')},@{suites=@('load')*9},@{suites=@('load','@probe')},@{suites=@('@probe','@probe')},
        @{suites=@('load','load,load')},@{suites=@(1,'load')},@{suites=@('load',$null)},@{suites=@('load','nul')},
        @{suites=@(@{suite='load'},'load')},@{suites=@('load','../other')},@{project='.'},@{requestId='0'*32},
        @{approvalId='grant'},@{managed=$false},@{sessionId=4},@{snapshot='0'*64},@{onDemandSnapshot='5'*32})) {
        $bad=$group.Clone(); foreach ($key in $invalid.Keys) { $bad[$key]=$invalid[$key] }
        $r=Invoke-McpTestTool $server rdp_group $bad
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') 'Invalid group request accepted.'
    }
    $compare=@{prebuiltSnapshot='4'*32;onDemandSnapshot='5'*32;budgetSeconds=120;requestId=(Get-ComparisonId '00')}
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/call';params=@{name='rdp_compare';arguments=$compare}}
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/call';params=@{name='rdp_submit';arguments=$submit}}
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/call';params=@{name='rdp_view';arguments=@{jobId=$id}}}
    Assert-Ping 'ignore notifications'
    foreach ($field in $compare.Keys) {
        $bad=$compare.Clone(); $bad.Remove($field)
        $r=Invoke-McpTestTool $server rdp_compare $bad
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') "Missing comparison field $field accepted."
    }
    foreach ($invalid in @(@{budgetSeconds=29},@{budgetSeconds=1801},@{budgetSeconds='120'},@{budgetSeconds=31.5},@{budgetSeconds=$true},
        @{prebuiltSnapshot=$compare.onDemandSnapshot},@{prebuiltSnapshot='0'*32},@{prebuiltSnapshot='A'*32},@{prebuiltSnapshot=@($id)},
        @{onDemandSnapshot='..\snapshot'},@{onDemandSnapshot='0'*32},@{onDemandSnapshot='A'*32},@{onDemandSnapshot=$id+[char]10},
        @{requestId='0'*32},@{requestId='A'*32},@{project='framerai'},@{sessionId=4},@{mode='group'},@{installRoot='elsewhere'},
        @{approvalId='grant'},@{requireAutoApproval=$false},@{managed=$false},@{suites='smoke'})) {
        $bad=$compare.Clone()
        foreach ($field in $invalid.Keys) { $bad[$field]=$invalid[$field] }
        $r=Invoke-McpTestTool $server rdp_compare $bad
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') "Unsafe comparison parameter $($invalid.Keys) accepted."
    }
    foreach ($invalid in @(@{},@{jobId=$id},@{sessionId=1},@{installRoot='elsewhere'},@{mode='interactive'},
        @{project='..\demo'},@{suite='NUL'},@{requestId='0'*32},@{requestId='F'*32},@{impact='urgent'},
        @{userUrgency='foreground'},@{userUrgency=$true},@{neededBy='2030-01-02'},@{project=@('demo')},@{suite="smoke"+[char]10})) {
        $bad = $submit.Clone()
        foreach ($field in $invalid.Keys) { $bad[$field] = $invalid[$field] }
        if (!$invalid.Count) { $bad.Remove('requestId') }
        $r=Invoke-McpTestTool $server rdp_submit $bad
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') 'Unsafe or incomplete submission accepted.'
    }
    foreach ($n in $null,0,46,'1',1.5,$true) {
        $r=Invoke-McpTestTool $server rdp_wait @{jobId=$id;waitSeconds=$n}
        Assert-Mcp $r.isError 'Invalid wait accepted.'
    }
    foreach ($bad in @(@{},@{jobId='0'*32},@{jobId=$id;session=7},@{jobId=$id;pid=1},@{jobId=$id;path='capture.png'},
        @{jobId=$id;screenshot='false'},@{jobId=$id;screenshot=1},@{jobId=$id;screenshot=$null})) {
        $r=Invoke-McpTestTool $server rdp_observe $bad
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') 'Invalid observation accepted.'
    }
    foreach ($bad in @(@{},@{jobId='0'*32},@{jobId='A'*32},@{jobId=$id;session=7},@{jobId=$id;pid=1},
        @{jobId=$id;screenshot=$true},@{jobId=$id;path='program.exe'},@{jobId=$id;command='run'})) {
        $r=Invoke-McpTestTool $server rdp_view $bad
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') 'Invalid viewer request accepted.'
    }
    Assert-ProtocolError '{"jsonrpc":"2.0","method":"tools/call","id":4,"params":{"name":"rdp_authorize_external"}}' -32602
    $pf=@{project='demo';suite='manual';sessionId=4}
    $externalArgs=$pf+@{snapshot='a'*64;requestId=(Get-ExternalId '00')}
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/call';params=@{name='rdp_submit_external';arguments=$externalArgs}}
    foreach ($key in $externalArgs.Keys) {
        $bad=$externalArgs.Clone(); $bad.Remove($key)
        $r=Invoke-McpTestTool $server rdp_submit_external $bad
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') "External submit accepted missing $key."
    }
    foreach ($invalid in @(@{sessionId=0},@{sessionId=-1},@{sessionId='4'},@{sessionId=1.5},@{sessionId=$true},
        @{snapshot='A'*64},@{snapshot='0'*64},@{snapshot='a'*32},@{project='../other'},@{suite='NUL'},
        @{mode='interactive'},@{approvalId='grant'},@{canSubmit=$true},@{command='app.exe'},@{cleanupPaths=@('app.exe')})) {
        $bad=$externalArgs.Clone(); foreach ($key in $invalid.Keys) { $bad[$key]=$invalid[$key] }
        $r=Invoke-McpTestTool $server rdp_submit_external $bad
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') "Unsafe external parameter $($invalid.Keys) accepted."
    }
    foreach ($call in @(
        @{name='rdp_sessions';params=@{user='test'}},
        @{name='rdp_preflight';params=($pf+@{path='app.exe'})},
        @{name='rdp_preflight';params=@{project='demo';suite='manual'}},
        @{name='rdp_preview';params=@{jobId=$id;authorize=$true}},
        @{name='rdp_preview';params=@{jobId=$id;uacRequested=$true}})) {
        $r=Invoke-McpTestTool $server $call.name $call.params
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') "Unsafe $($call.name) request accepted."
    }
    $runs=@(@{project='demo';suite='load';snapshot='a'*64},@{project='other';suite='smoke';snapshot='b'*64})
    $pair=@{runs=$runs;budgetSeconds=5;requestId=(Get-RunId '01')}
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/call';params=@{name='rdp_compare';arguments=$pair}}
    foreach ($invalid in @(@{runs=@($runs[0])},@{runs=$runs*4},@{runs='demo:load'},@{runs=@($runs[0],$null)},
        @{runs=@($runs[0],($runs[1]+@{command='app.exe'}))},@{runs=@($runs[0],@{project='demo';suite='smoke'})},
        @{runs=@($runs[0],@{project='demo';suite='@probe';snapshot='a'*64})},
        @{runs=@($runs[0],@{project='other:smoke';suite='load';snapshot='a'*64})},
        @{runs=@($runs[0],@{project='other';suite='load';snapshot='A'*64})},
        @{runs=@($runs[0],@{project='other';suite='load';snapshot='0'*64})},
        @{prebuiltSnapshot=$null},@{onDemandSnapshot='5'*32},@{sessionId=4},@{budgetSeconds=4})) {
        $bad=$pair.Clone(); foreach ($key in $invalid.Keys) { $bad[$key]=$invalid[$key] }
        $r=Invoke-McpTestTool $server rdp_compare $bad
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') "Unsafe comparison runs accepted ($($invalid.Keys))."
    }
    $cold=@{name='cold';project='demo';snapshot='a'*64;suites=@('load','smoke');onFailure='stop'}
    $other=@{name='other';project='second';snapshot='b'*64;suites=@('load')}
    $warm=@{name='warm';reuse='cold';suites=@('load')}
    $stagePlan=@{stages=@($cold,$other,$warm);requestId=(Get-StageId '00');budgetSeconds=120}
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/call';params=@{name='rdp_compare';arguments=$stagePlan}}
    foreach ($invalid in @(
        @{runs=$runs},@{runs=$null},@{prebuiltSnapshot='4'*32;onDemandSnapshot='5'*32},@{command='app.exe'},
        @{stages=$null},@{stages=@($cold)},@{stages=@($cold,$null)},@{stages=@($cold,$cold,$other)},
        @{stages=@($warm,$cold)},@{stages=@($cold,$warm,@{name='last';reuse='warm';suites=@('load')})},
        @{stages=@($cold,@{name='COLD';reuse='cold';suites=@('load')})},
        @{stages=@($cold,@{name='last';reuse='Cold';suites=@('load')})},
        @{stages=@($cold,@{name='last';project='demo';snapshot='b'*64;suites=@('load')})},
        @{stages=@($cold,@{name='last';project='Demo';snapshot='a'*64;suites=@('load')})},
        @{stages=@($cold,($warm+@{project='demo'}))},@{stages=@($cold,($warm+@{snapshot=$null}))},
        @{stages=@($cold,($warm+@{onFailure='Stop'}))},@{stages=@($cold,($warm+@{onFailure=$null}))},
        @{stages=@($cold,($other+@{reuse='cold'}))},@{stages=@($cold,($other+@{path='D:\private'}))},
        @{stages=@($cold,@{name='aux';reuse='cold';suites=@('load')})},
        @{stages=@($cold,@{name='later';reuse='cold';suites=@('load')*6})},
        @{stages=@($cold,@{name='later';reuse='cold';suites=@()})},
        @{stages=@($cold,@{name='later';reuse='cold';suites=@('@probe')})},
        @{stages=@($cold,@{name='later';reuse='cold';suites=@('load+smoke')})}
    )) {
        $bad=$stagePlan.Clone(); foreach ($key in $invalid.Keys) { $bad[$key]=$invalid[$key] }
        $r=Invoke-McpTestTool $server rdp_compare $bad
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidArguments') "Unsafe stage plan accepted ($($invalid|ConvertTo-Json -Compress -Depth 5))."
    }
    Assert-Mcp (!(Get-ChildItem -LiteralPath $lab -Filter '*.called')) 'CLI ran for an invalid call or notification.'
    'PASS no path, session, mode, ID, type or approval overrides and no submission via a notification'

    $guarded=$submit+@{impact='blocking';neededBy='2030-01-02T12:00:00Z'}
    foreach ($num in @(0..3)+@(10..20)) {
        $guarded.requestId=Get-ManagedId ('{0:D2}' -f $num)
        $r=Invoke-McpTestTool $server rdp_submit $guarded
        $v=$r.structuredContent
        Assert-Mcp (($r|ConvertTo-Json -Depth 10) -notmatch 'private-') "Managed receipt $num leaked a private field."
        if ($num -le 3) {
            Assert-Mcp (!$r.isError -and $v.id -ceq $guarded.requestId -and
                $v.state -ceq ('passed','testFailed','queued','running')[$num]) "Managed receipt lost its state $num."
            if ($num -eq 2) { Assert-Mcp (!$v.project -and !$v.managed -and !$v.session) 'A queued job acquired synthetic evidence.' }
            Assert-Mcp (($v.waitingClientAction -ceq 'waitForHandoff') -eq ($num -eq 2)) 'Wait advice should apply to the waiting job only.'
        } else {
            Assert-Mcp ($r.isError -and $v.reason -ceq 'invalidReceipt') "Invalid managed receipt $num accepted."
        }
    }
    foreach ($r in @((Invoke-McpTestTool $server rdp_status @{jobId=(Get-ManagedId '02')}),
                      (Invoke-McpTestTool $server rdp_wait @{jobId=(Get-ManagedId '02');waitSeconds=1}))) {
        Assert-Mcp (!$r.isError -and $r.structuredContent.waitingClientAction -ceq 'waitForHandoff' -and
            ($r|ConvertTo-Json -Depth 10) -notmatch 'private-') 'Status or wait lost the guard or exposed the owner.'
    }
    Assert-Mcp $r.structuredContent.waitExpired 'Expiring a client wait must not clear handoff advice.'
    [IO.File]::WriteAllText("$lab\bad-snapshot",'yes')
    foreach ($r in @((Invoke-McpTestTool $server rdp_projects),
        (Invoke-McpTestTool $server rdp_inspect @{project='demo';suite='smoke'}),
        (Invoke-McpTestTool $server rdp_status @{jobId=(Get-ManagedId '13')}),
        (Invoke-McpTestTool $server rdp_wait @{jobId=(Get-ManagedId '18')}))) {
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidReceipt' -and
            ($r|ConvertTo-Json -Depth 10) -notmatch 'private-') 'Invalid snapshot or inconsistent outcome exposed.'
    }
    [IO.File]::Delete("$lab\bad-snapshot")
    'PASS managed replay identity, snapshot filtering and consistent terminal states'

    $r=Invoke-McpTestTool $server rdp_sessions
    Assert-Mcp (!$r.isError -and $r.structuredContent.sessions.Count -eq 1 -and
        $r.structuredContent.sessions[0].sessionId -eq 4 -and ($r|ConvertTo-Json -Depth 12) -notmatch 'private-') 'Session filtering failed.'
    $r=Invoke-McpTestTool $server rdp_preflight $pf
    $v=$r.structuredContent
    Assert-Mcp (!$r.isError -and $v.session -eq 4 -and $v.requirements.script -and $v.requirements.requiresInteraction -and
        $v.authorizationRequired -and $v.cleanupApp -ceq 'Sample.exe' -and $v.snapshot -ceq ('a'*64) -and
        ($r|ConvertTo-Json -Depth 12) -notmatch 'private-') 'Unsafe or incomplete preflight.'
    $exe=$pf.Clone(); $exe.sessionId=5
    $r=Invoke-McpTestTool $server rdp_preflight $exe
    $v=$r.structuredContent
    Assert-Mcp (!$r.isError -and !$v.requirements.script -and !$v.requirements.requiresInteraction -and $v.interactive -and
        $null -eq $v.cleanupApp -and $v.requirements.executionLevel -ceq 'asInvoker') 'Ordinary EXE preflight failed.'
    $scriptCheck=$pf.Clone();$scriptCheck.sessionId=25
    $r=Invoke-McpTestTool $server rdp_preflight $scriptCheck
    Assert-Mcp (!$r.isError -and $r.structuredContent.scriptReviewRequired -and
        ($r|ConvertTo-Json -Depth 12) -notmatch 'private-') 'External script review metadata escaped the client.'
    foreach ($num in 11..24) {
        $bad=$pf.Clone(); $bad.sessionId=$num
        $r=Invoke-McpTestTool $server rdp_preflight $bad
        $reason=switch ($num) { 11 {'externalSessionUnavailable'} 12 {'unsupportedSuite'} default {'invalidReceipt'} }
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq $reason -and
            ($r|ConvertTo-Json -Depth 12) -notmatch 'private-') "Unexpected preflight result for $num."
    }
    foreach ($num in 0..9) {
        $key=Get-ExternalId ('{0:D2}' -f $num)
        $r=Invoke-McpTestTool $server rdp_preview @{jobId=$key}
        $v=$r.structuredContent
        if ($num -lt 3) {
            Assert-Mcp (!$r.isError -and $v.id -ceq $key -and $v.phase -ceq ('authorized','submitted','expired')[$num] -and
                $v.canSubmit -eq ($num -eq 0) -and $v.uacRequested -eq $false -and
                ($v.cleanupApps -join ',') -ceq 'Sample.exe,Client.exe') "Wrong authorization preview $num."
        } else {
            $reason=if ($num -eq 3) {'approvalRequired'} else {'invalidReceipt'}
            Assert-Mcp ($r.isError -and $v.reason -ceq $reason) "Unexpected preview result for $num."
        }
        Assert-Mcp (($r|ConvertTo-Json -Depth 12) -notmatch 'private-') "Preview $num leaked a private field."
    }
    foreach ($num in 0..13) {
        $request=$externalArgs.Clone(); $request.requestId=Get-ExternalId ('{0:D2}' -f $num)
        $r=Invoke-McpTestTool $server rdp_submit_external $request
        $v=$r.structuredContent
        if ($num -lt 3) {
            Assert-Mcp (!$r.isError -and $v.id -ceq $request.requestId -and $v.state -ceq ('running','queued','passed')[$num] -and
                !$v.managed -and $v.interactive -and !$v.autoApproved -and ($num -ne 1 -or $null -eq $v.session)) "Wrong external receipt $num."
        } else {
            $reason=switch ($num) {
                3 {'approvalRequired'} 4 {'approvalExpired'} 5 {'bindingChanged'}
                12 {'externalSessionChanged'} 13 {'externalRegistrationChanged'} default {'invalidReceipt'}
            }
            Assert-Mcp ($r.isError -and $v.reason -ceq $reason) "Unexpected external receipt for $num."
        }
        Assert-Mcp (($r|ConvertTo-Json -Depth 12) -notmatch 'private-') "External submit $num leaked a private field."
    }
    $r=Invoke-McpTestTool $server rdp_wait @{jobId=$externalArgs.requestId;until='started';waitSeconds=1}
    $v=$r.structuredContent
    Assert-Mcp (!$r.isError -and $v.state -ceq 'running' -and $v.session -eq 4 -and $v.project -ceq 'demo' -and
        $v.suite -ceq 'manual' -and $v.snapshot -ceq ('a'*64) -and $v.interactive -and !$v.managed -and
        $v.workerPowerShell -ceq '7.6.11' -and ($r|ConvertTo-Json -Depth 12) -notmatch 'private-') 'Missing or unsafe external start metadata.'
    'PASS external candidates, preflight, read-only authorization preview, bound submission and start metadata'

    foreach ($num in @(0..4)+@(10..21)) {
        $request=$pair.Clone(); $request.requestId=Get-RunId ('{0:D2}' -f $num)
        $r=Invoke-McpTestTool $server rdp_compare $request
        $v=$r.structuredContent
        if ($num -lt 3) {
            Assert-Mcp (!$r.isError -and $v.id -ceq $request.requestId -and $v.state -ceq ('queued','passed','testFailed')[$num] -and
                $v.comparison -and !$v.legacy -and $null -eq $v.snapshot -and $v.items.Count -eq 3 -and
                $v.items[0].mode -ceq 'probe' -and $v.items[1].project -ceq 'demo' -and $v.items[1].snapshot -ceq ('a'*64) -and
                $v.items[2].project -ceq 'other' -and $v.items[2].snapshot -ceq ('b'*64)) "Wrong comparison receipt $num."
        } else {
            $reason=switch ($num) { 3 {'approvalRequired'} 4 {'requestConflict'} default {'invalidReceipt'} }
            Assert-Mcp ($r.isError -and $v.reason -ceq $reason) "Unexpected comparison receipt for $num."
        }
        Assert-Mcp (($r|ConvertTo-Json -Depth 12) -notmatch 'private-') "Comparison $num leaked a private field."
    }
    $r=Invoke-McpTestTool $server rdp_wait @{jobId=(Get-RunId '02');waitSeconds=1}
    $v=$r.structuredContent
    Assert-Mcp (!$r.isError -and $v.comparison -and $v.state -ceq 'testFailed' -and
        $v.items[1].exitCode -eq 19 -and $v.items[2].state -ceq 'passed') 'Comparison wait lost child results.'
    'PASS registered comparisons with one implicit probe, pinned projects and snapshots and separate child results'

    foreach ($num in @(0..6)+@(10..19)+@(28)) {
        $request=$stagePlan.Clone(); $request.requestId=Get-StageId ('{0:D2}' -f $num)
        $r=Invoke-McpTestTool $server rdp_compare $request
        $v=$r.structuredContent
        Assert-Mcp (($r|ConvertTo-Json -Depth 12) -notmatch 'private-') "Staged comparison $num exposed private fields."
        if ($num -in 0,1,2,5,6) {
            Assert-Mcp ($r.isError -eq ($num -eq 6) -and $v.id -ceq $request.requestId -and $v.staged -and $v.comparison -and
                $v.items.Count -eq 5 -and $v.items[0].mode -ceq 'probe' -and $null -eq $v.items[0].stage -and
                $v.items[1].stage -ceq 'cold' -and $v.items[2].stage -ceq 'cold' -and $v.items[2].suite -ceq 'smoke' -and
                $v.items[3].project -ceq 'second' -and $v.items[3].onFailure -ceq 'continue' -and
                $v.items[4].reuse -ceq 'cold' -and $v.items[4].snapshot -ceq ('a'*64)) "Wrong stage binding $num."
            switch ($num) {
                0 { Assert-Mcp ($v.state -ceq 'queued' -and !$v.items[1].deploymentVerified) 'Premature verification.' }
                1 { Assert-Mcp ($v.state -ceq 'passed' -and $v.items[4].deploymentVerified) 'Lost verification.' }
                2 { Assert-Mcp ($v.state -ceq 'testFailed' -and $v.items[2].state -ceq 'passed' -and $v.items[3].state -ceq 'skipped' -and
                    $v.items[3].reason -ceq 'stageFailed' -and !$v.items[4].dispatched) 'Stage stop boundary lost.' }
                5 { Assert-Mcp ($v.state -ceq 'testFailed' -and $v.items[4].state -ceq 'passed') 'Default continue lost.' }
                6 { Assert-Mcp ($v.reason -ceq 'deploymentChanged') 'Missing reason for deployment change.' }
            }
        } else {
            $reason=switch ($num) { 3 {'approvalRequired'} 4 {'requestConflict'} default {'invalidReceipt'} }
            Assert-Mcp ($r.isError -and $v.reason -ceq $reason) "Unsafe stage submission receipt $num."
        }
    }
    foreach ($num in 20..27) {
        $r=Invoke-McpTestTool $server rdp_status @{jobId=(Get-StageId "$num")}
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidReceipt' -and
            ($r|ConvertTo-Json -Depth 12) -notmatch 'private-') "Unsafe stage status receipt $num."
    }
    $r=Invoke-McpTestTool $server rdp_wait @{jobId=(Get-StageId '02');waitSeconds=1}
    Assert-Mcp (!$r.isError -and $r.structuredContent.staged -and $r.structuredContent.items[1].exitCode -eq 19 -and
        $r.structuredContent.items[4].state -ceq 'skipped') 'Wait lost stage boundaries.'
    'PASS staged comparisons, deployment reuse, failure boundaries, receipt binding and privacy'

    $result = Invoke-McpTestTool $server rdp_projects
    Assert-Mcp ($result.structuredContent.projects -is [array] -and !$result.structuredContent.projects.Count) 'Empty projects changed shape.'
    $queued = Invoke-McpTestTool $server rdp_submit ($submit+@{impact='blocking';neededBy='2030-01-02T12:00:00Z'})
    Assert-Mcp (!$queued.isError -and $queued.structuredContent.id -ceq $id) 'Submission mapping or guard changed.'
    Assert-Mcp (!$queued.structuredContent.waitingClientAction) 'Arbitrary action passed through the queue projection.'
    $submit.requestId = 'c'*32
    $unsafe = Invoke-McpTestTool $server rdp_submit ($submit+@{impact='blocking';neededBy='2030-01-02T12:00:00Z'})
    Assert-Mcp ($unsafe.isError -and $unsafe.structuredContent.reason -ceq 'invalidReceipt') 'Unguarded replay returned as success.'
    $large = Invoke-McpTestTool $server rdp_status @{jobId=('d'*32)}
    Assert-Mcp ($large.isError -and $large.structuredContent.reason -ceq 'receiptTooLarge') 'Output size limit lost.'
    $queue = Invoke-McpTestTool $server rdp_queue
    Assert-Mcp ($queue.structuredContent.waitingClientAction -ceq 'waitForHandoff' -and
        !$queue.structuredContent.items[0].waitingClientAction) 'Review task should advise only waiting clients.'
    Assert-Mcp ($queue.structuredContent.items[0].mode -ceq 'review' -and ($queue|ConvertTo-Json -Depth 10) -notmatch 'private-') 'Leaked review or app data.'
    $failure = Invoke-McpTestTool $server rdp_status @{jobId=$id}
    $content = $failure.content[0].text | ConvertFrom-Json
    Assert-Mcp (!$failure.isError -and $failure.structuredContent.exitCode -eq 19 -and $content.exitCode -eq 19 -and
        $content.estimate.confidence.level -ceq 'low' -and ($failure|ConvertTo-Json -Depth 10) -notmatch 'private-') 'Receipt lost or private field leaked.'
    foreach ($different in ('c'*32),('e'*32),('f'*32)) {
        $r=Invoke-McpTestTool $server rdp_status @{jobId=$different}
        Assert-Mcp ($r.isError -and ($r|ConvertTo-Json -Depth 10) -notmatch 'private-') 'Invalid receipt or raw CLI error exposed.'
    }
    'PASS guarded runner arguments, redaction, arrays, nonzero job outcomes and receipt identity'

    foreach ($budget in 5,1800) {
        $group.budgetSeconds=$budget
        $r=Invoke-McpTestTool $server rdp_group $group
        $g=$r.structuredContent
        Assert-Mcp (!$r.isError -and $g.id -ceq $group.requestId -and $g.state -ceq 'queued' -and
            $g.waitingClientAction -ceq 'waitForHandoff' -and
            $g.items.Count -eq 3 -and !$g.items[0].id -and $g.budgetSeconds -eq $budget -and $g.sequence -eq 2 -and
            ($r|ConvertTo-Json -Depth 12) -notmatch 'private-|originSessionId|owner') 'Queued group mapping or redaction changed.'
    }
    $group.budgetSeconds=120
    $group.requestId=Get-GroupId '01'
    $old=Invoke-McpTestTool $server rdp_status @{jobId=(Get-GroupId '06')}
    Assert-Mcp (!$old.isError -and $old.structuredContent.reason -ceq 'approvalRequired' -and
        $old.structuredContent.items[0].state -ceq 'skipped') 'Lost a synchronous group refusal before snapshot binding.'
    foreach ($r in @((Invoke-McpTestTool $server rdp_group $group),
        (Invoke-McpTestTool $server rdp_status @{jobId=(Get-GroupId '05')}))) {
        $g=$r.structuredContent
        Assert-Mcp (!$r.isError -and $g.state -ceq 'passed' -and $g.items[0].mode -ceq 'probe' -and
            ($g.items[1..2].suite -join ',') -ceq 'load,load' -and $g.items[1].id -cne $g.items[2].id -and
            $g.items[2].workerPowerShell -ceq '7.6.11' -and $g.items[1].project -ceq 'demo' -and $g.items[1].snapshot -ceq ('a'*64) -and
            ($r|ConvertTo-Json -Depth 12) -notmatch 'private-|originSessionId|owner') 'Lost group binding or leaked private data.'
    }
    $r=Invoke-McpTestTool $server rdp_wait @{jobId=(Get-GroupId '02')}
    Assert-Mcp (!$r.isError -and $r.structuredContent.state -ceq 'testFailed' -and
        $r.structuredContent.items[1].processExitCode -eq 19 -and $r.structuredContent.items[2].state -ceq 'passed') 'Lost later receipt after a failure.'
    foreach ($case in @('03','04','05')+(10..28)) {
        $group.requestId=Get-GroupId $case
        $r=Invoke-McpTestTool $server rdp_group $group
        $reason=switch ($case) { '03' {'approvalRequired'} '04' {'requestConflict'} default {'invalidReceipt'} }
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq $reason -and
            ($r|ConvertTo-Json -Depth 12) -notmatch 'private-') "Unexpected group rejection for $case."
    }
    'PASS bounded group inputs, ordered per-item receipts, historical status, snapshot binding and private data filtering'

    foreach ($budget in 30,1800) {
        $request=$compare.Clone(); $request.budgetSeconds=$budget
        if ($budget -eq 1800) { $request.requestId=$request.requestId.Replace('a','b') }
        $r=Invoke-McpTestTool $server rdp_compare $request
        $group=$r.structuredContent
        Assert-Mcp (!$r.isError -and $group.id -ceq $request.requestId -and $group.mode -ceq 'group' -and $group.legacy -and
            $group.project -ceq 'framerai' -and $group.budgetSeconds -eq $budget -and $group.state -ceq 'queued' -and
            $group.autoApproved -and $group.managed -eq $false -and ($group.items.role -join ' ') -ceq 'probe prebuilt ondemand' -and
            !($group.items | Where-Object { $_.id -or $_.dispatched -or $_.state -cne 'pending' })) "Bad queued comparison at $budget seconds."
        Assert-ComparisonPrivacy $r
    }
    foreach ($case in '05','07') {
        $request=$compare.Clone(); $request.requestId=Get-ComparisonId $case
        $r=Invoke-McpTestTool $server rdp_compare $request
        $reason=if ($case -eq '05') { 'approvalRequired' } else { 'requestConflict' }
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq $reason -and $r.structuredContent.id -ceq $request.requestId) "Expected $reason."
        Assert-ComparisonPrivacy $r
    }
    $running=Get-ComparisonId '01'
    $r=Invoke-McpTestTool $server rdp_wait @{jobId=$running;until='started';waitSeconds=2}
    Assert-Mcp (!$r.isError -and $r.structuredContent.state -ceq 'running' -and !$r.structuredContent.waitExpired -and
        ($r.structuredContent.items.state -join ' ') -ceq 'passed running pending') 'Lost comparison progress on wait for start.'
    Assert-ComparisonPrivacy $r
    $r=Invoke-McpTestTool $server rdp_wait @{jobId=$running;waitSeconds=1}
    Assert-Mcp (!$r.isError -and $r.structuredContent.waitExpired -and $r.structuredContent.state -ceq 'running' -and
        $r.structuredContent.items[1].dispatched) 'Local wait expiry changed the group outcome.'
    Assert-ComparisonPrivacy $r
    $r=Invoke-McpTestTool $server rdp_cancel @{jobId=$running}
    Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'groupReadOnly') 'Group cancellation appeared successful.'
    Assert-ComparisonPrivacy $r
    'PASS guarded comparison submission, approval and conflict refusal, start, wait expiry and read-only group cancellation'

    $request=$compare.Clone(); $request.requestId=Get-ComparisonId '02'
    foreach ($r in @((Invoke-McpTestTool $server rdp_compare $request),(Invoke-McpTestTool $server rdp_wait @{jobId=$request.requestId}))) {
        $group=$r.structuredContent
        Assert-Mcp (!$r.isError -and $group.state -ceq 'passed' -and $group.exitCode -eq 0 -and $group.managed -and $group.autoApproved -and
            ($group.items.mode -join ' ') -ceq 'Probe ReimportMonitor ReimportMonitor' -and $group.items[0].id -ceq ('1'*32) -and
            $group.items[1].checks -eq 16 -and $group.items[2].checks -eq 16 -and $group.items[2].workerPowerShell -ceq '7.6.11' -and
            ($r.content[0].text | ConvertFrom-Json).items[2].id -ceq ('3'*32)) 'Replay or wait lost verified comparison results.'
        Assert-ComparisonPrivacy $r
    }
    $r=Invoke-McpTestTool $server rdp_status @{jobId=(Get-ComparisonId '03')}
    $group=$r.structuredContent
    Assert-Mcp (!$r.isError -and $group.state -ceq 'timedOut' -and $group.reason -ceq 'groupTimeout' -and $group.exitCode -eq 124 -and
        $group.items[2].state -ceq 'skipped' -and !$group.items[2].dispatched -and !$group.items[2].id) 'Lost group timeout or skipped item.'
    Assert-ComparisonPrivacy $r
    $r=Invoke-McpTestTool $server rdp_wait @{jobId=(Get-ComparisonId '04')}
    Assert-Mcp (!$r.isError -and $r.structuredContent.exitCode -eq 19 -and $r.structuredContent.items[1].exitCode -eq 19 -and
        $r.structuredContent.items[2].state -ceq 'passed') 'Child failure obscured the next comparison result.'
    Assert-ComparisonPrivacy $r
    $r=Invoke-McpTestTool $server rdp_status @{jobId=(Get-ComparisonId '06')}
    Assert-Mcp (!$r.isError -and $r.structuredContent.items.Count -eq 3 -and
        !($r.structuredContent.PSObject.Properties.Name -match '^(autoApproved|managed)$')) 'Old group became unreadable or gained approval.'
    Assert-ComparisonPrivacy $r
    $request.requestId=Get-ComparisonId '08'
    $r=Invoke-McpTestTool $server rdp_compare $request
    Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'coordinatorStopped' -and
        ($r.structuredContent.items.state -join ' ') -ceq 'passed unknown skipped') 'Lost interrupted coordinator or ambiguous child receipt.'
    Assert-ComparisonPrivacy $r
    foreach ($case in @(6)+(10..28)) {
        $request.requestId=Get-ComparisonId $case.ToString('D2')
        $r=Invoke-McpTestTool $server rdp_compare $request
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidReceipt') "Malformed comparison $case accepted."
        Assert-ComparisonPrivacy $r
    }
    'PASS comparison replay, child results, timeout, old summaries, receipt binding and private input filtering'

    $request.requestId=Get-ComparisonId '09'
    $rejected=Invoke-McpTestTool $server rdp_compare $request
    $status=Invoke-McpTestTool $server rdp_status @{jobId=$request.requestId}
    $wait=Invoke-McpTestTool $server rdp_wait @{jobId=$request.requestId}
    Assert-Mcp ($rejected.isError -and !$status.isError -and !$wait.isError) 'Comparison refusal changed tool semantics.'
    foreach ($r in $rejected,$status,$wait) {
        $group=$r.structuredContent
        $block=$group.desktopBlocker
        Assert-Mcp ($group.reason -ceq 'desktopUnavailable' -and $null -eq $group.session -and $block.session -eq 12 -and
            $block.protocol -ceq 'rdp' -and $block.ownership -ceq 'external' -and $block.state -ceq 'active' -and
            $block.nextAction -ceq 'waitForSignOut' -and ($group.items.state -join ' ') -ceq 'skipped skipped skipped' -and
            ($r.content[0].text|ConvertFrom-Json).desktopBlocker.session -eq 12) 'Lost external session or confused it with a target.'
        Assert-ComparisonPrivacy $r
    }
    foreach ($case in 0..15) {
        $key='9'+$case.ToString('x')+('a'*30)
        $r=Invoke-McpTestTool $server rdp_wait @{jobId=$key}
        $block=$r.structuredContent.desktopBlocker
        Assert-Mcp (!$r.isError -and $r.structuredContent.exitCode -eq 1 -and $r.structuredContent.state -ceq 'environmentFailed' -and
            ($r|ConvertTo-Json -Depth 10) -notmatch 'private-') "Lost failure or leaked private details in blocker $case."
        switch ($case) {
            0 { Assert-Mcp ($block.session -eq 12 -and $block.state -ceq 'disconnected' -and $block.nextAction -ceq 'waitForSignOut') 'Queued disconnect lost.' }
            1 { Assert-Mcp ($block.ownership -ceq 'managed' -and $block.nextAction -ceq 'waitForRelease') 'Managed release lost.' }
            2 { Assert-Mcp ($null -eq $block.session -and $block.nextAction -ceq 'checkDesktop') 'Unverified desktop misidentified.' }
            default { Assert-Mcp (!$block) "Invalid blocker $case leaked or trusted." }
        }
    }
    'PASS status, wait and comparisons distinguish a desktop blocker from the target and drop unsafe diagnostics'

    $exits=$content.exitReceipt
    Assert-Mcp ($failure.content[0].text.Contains('2030-01-02T12:00:00.1234567Z') -and !$exits.apps[1].observedAt) 'Lost verified exit time or exposed an unverified time.'
    Assert-Mcp ($exits.windowsRequest -ceq 'attempted' -and $exits.stage -ceq 'completed' -and $exits.remaining -eq 1 -and
        !$exits.allExited -and $exits.allOfferedExited -and $exits.apps[0].inOffer -and $exits.apps[0].state -ceq 'exited' -and !$exits.apps[1].inOffer -and
        $exits.apps[1].image -ceq '关联.exe' -and $exits.apps[1].nextAction -ceq 'manualReview') 'Lost per-instance exit evidence.'
    $wait=Invoke-McpTestTool $server rdp_wait @{jobId=('8'*32)}
    $timeout=$wait.structuredContent.exitReceipt
    Assert-Mcp (!$timeout.apps[0].observedAt -and !$timeout.apps[1].observedAt) 'Invalid or unknown exit evidence exposed.'
    Assert-Mcp (!$wait.isError -and $timeout.windowsRequest -ceq 'notAttempted' -and $timeout.unknown -eq 1 -and
        $timeout.observationIncomplete -and $timeout.reason -ceq 'dispatchTimeout' -and !$timeout.allExited -and
        ($wait|ConvertTo-Json -Depth 10) -notmatch 'private-') 'Lost pre-Windows failure or exposed private evidence.'
    foreach ($case in '1','2','3','4','5','6','7') {
        $r=Invoke-McpTestTool $server rdp_status @{jobId=($case*32)}
        Assert-Mcp (!$r.isError -and !$r.structuredContent.exitReceipt -and $r.structuredContent.exitCode -eq 19 -and
            ($r|ConvertTo-Json -Depth 10) -notmatch 'private-') "Ambiguous cleanup receipt $case changed the result."
    }
    'PASS status and wait preserve test failure and distinguish Windows attempts, remaining apps and unknowns'

    foreach ($case in 'b','2','4') {
        $r=Invoke-McpTestTool $server rdp_view @{jobId=($case*32)}
        $shown=$r.structuredContent
        Assert-Mcp ($shown.id -ceq ($case*32) -and $r.content.Count -eq 1 -and $r.content[0].type -ceq 'text' -and
            ($r|ConvertTo-Json -Depth 10) -notmatch 'private-|viewerPid') 'Viewer leaked private data.'
        if ($case -eq '4') { Assert-Mcp ($r.isError -and !$shown.viewing -and $shown.reason -ceq 'observationNotAllowed') 'Lost viewer rejection.' }
        else { Assert-Mcp (!$r.isError -and $shown.viewing -and $shown.alreadyOpen -eq ($case -eq '2') -and $shown.session -eq 4) 'Lost open or reuse receipt.' }
    }
    foreach ($case in '1','3','5','6','7') {
        $r=Invoke-McpTestTool $server rdp_view @{jobId=($case*32)}
        Assert-Mcp ($r.isError -and $r.structuredContent.reason -ceq 'invalidReceipt' -and
            ($r|ConvertTo-Json -Depth 10) -notmatch 'private-') "Malformed viewer result $case accepted."
    }
    'PASS viewer only opens by explicit job ID and returns metadata without image content'

    foreach ($params in @(@{jobId=$id},@{jobId=$id;screenshot=$false})) {
        $meta = Invoke-McpTestTool $server rdp_observe $params
        $view = $meta.structuredContent
        Assert-Mcp (!$meta.isError -and $view.observed -and $view.id -ceq $id -and $view.foreground.title -ceq '示例' -and
            $view.windows.Count -eq 1 -and $view.windows[0].pid -eq 321 -and $view.windows[0].x -eq -10 -and
            !$view.screenshot -and $meta.content.Count -eq 1 -and ($meta|ConvertTo-Json -Depth 10) -notmatch 'private-') 'Observation exposed unrelated data.'
    }
    $none = Invoke-McpTestTool $server rdp_observe @{jobId=('2'*32)}
    Assert-Mcp (!$none.isError -and $null -eq $none.structuredContent.foreground -and
        $none.structuredContent.windows -is [array] -and !$none.structuredContent.windows.Count) 'Empty visible set changed shape.'
    $shot = Invoke-McpTestTool $server rdp_observe @{jobId=$id;screenshot=$true}
    Assert-Mcp (!$shot.isError -and $shot.content.Count -eq 2 -and $shot.content[1].type -ceq 'image' -and
        $shot.content[1].mimeType -ceq 'image/png' -and $shot.content[1].data.StartsWith('iVBOR') -and
        $shot.structuredContent.screenshot.width -eq 1 -and ($shot.content[0].text|ConvertFrom-Json).screenshot.height -eq 1 -and
        ($shot.content[0].text + ($shot.structuredContent|ConvertTo-Json -Depth 10)) -notmatch 'iVBOR|private-') 'Expected a single inline PNG with separate metadata.'
    $refused = Invoke-McpTestTool $server rdp_observe @{jobId=('7'*32);screenshot=$true}
    Assert-Mcp ($refused.isError -and $refused.structuredContent.reason -ceq 'notRunning' -and
        ($refused|ConvertTo-Json -Depth 10) -notmatch 'iVBOR|private-|foreground') 'Refusal leaked window data.'
    foreach ($case in '1','2','3','4','5','6','8','9','a','c','d','e','f') {
        $invalid = Invoke-McpTestTool $server rdp_observe @{jobId=($case*32);screenshot=($case -ne '3')}
        Assert-Mcp ($invalid.isError -and $invalid.structuredContent.reason -ceq 'invalidReceipt' -and $invalid.content.Count -eq 1 -and
            ($invalid|ConvertTo-Json -Depth 10) -notmatch 'private-|iVBOR') "Malformed observation $case accepted or exposed."
    }
    'PASS job-bound window metadata, explicit PNG, refusal redaction and rejection of unsolicited or invalid images'

    $slow='a'*32
    Send-Call 'wait' rdp_wait @{jobId=$slow;waitSeconds=30}
    $deadline=[datetime]::UtcNow.AddSeconds(8)
    while (![IO.File]::Exists("$lab\$slow.waiting") -and [datetime]::UtcNow -lt $deadline) { Start-Sleep -Milliseconds 30 }
    Assert-Mcp ([IO.File]::Exists("$lab\$slow.waiting")) 'Missing wait process.'
    Assert-Ping 'during wait'
    $concurrent = Invoke-McpTestTool $server rdp_status @{jobId=$id}
    Assert-Mcp ($concurrent.structuredContent.id -ceq $id) 'Wait starved status.'
    Send-McpTestMessage $server @{jsonrpc='2.0';method='notifications/cancelled';params=@{requestId='wait'}}
    Assert-Ping 'after transport cancellation'
    Send-Call 'disconnect' rdp_wait @{jobId=$slow;waitSeconds=30}
    Assert-Ping 'before disconnect'
    Stop-McpTestClient $server
    $server=$null
    Assert-Mcp (![IO.File]::Exists("$lab\cancel.called")) 'Transport cancellation affected a job.'
    'PASS ping and status during a wait, transport cancellation and EOF leave runner jobs untouched'
} finally {
    Stop-McpTestClient $server
    $owned = (Get-Item -LiteralPath $homeDir).FullName
    if ([IO.Path]::GetDirectoryName($owned) -ieq $base -and [IO.Path]::GetFileName($owned) -ceq $leaf) {
        Remove-Item -LiteralPath $owned -Recurse -Force
    }
}
