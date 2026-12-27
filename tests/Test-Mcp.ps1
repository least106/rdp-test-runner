#requires -Version 7.6
# Black-box the packaged stdio entry with an isolated fake CLI. No desktop or system task.
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
. "$source\Common.ps1"
. "$source\AutoDesktop.ps1"
. "$PSScriptRoot\McpTestClient.ps1"

function Assert-Mcp($Ok, $Detail) { if (!$Ok) { throw $Detail } }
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
    $null = & "$source\Install-Skill.ps1" -PackagePath "$homeDir\kit.zip"
    [IO.Compression.ZipFile]::ExtractToDirectory("$homeDir\kit.zip","$homeDir\kit [test]")
    $entry = "$homeDir\kit [test]\rdp-test-runner\scripts\Start-RdpMcp.ps1"
    New-RdpCoreBinary "$lab\RdpCore.dll"
    [IO.File]::WriteAllText("$lab\runner.json",'{}')
    [IO.File]::WriteAllText("$lab\rdp-test.ps1",@'
$action=$args[0]
[IO.File]::WriteAllText("$PSScriptRoot\$action.called",'yes')
[Console]::Error.WriteLine('private-debug')
switch ($action) {
    projects { '[]'; exit 0 }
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
        if ($key.StartsWith('c')) {
            ConvertTo-Json -Compress -InputObject @{id=$key;state='passed';exitCode=0;autoApproved=$false;managed=$false}
            exit 0
        }
        ConvertTo-Json -Compress -InputObject @{id=$key;state='queued';project='demo';suite='smoke'}
        exit 0
    }
    status {
        $key=$args[1]
        if ($key.StartsWith('a')) {
            [IO.File]::WriteAllText("$PSScriptRoot\$key.waiting","$PID")
            Start-Sleep -Seconds 12
        }
        if ($key.StartsWith('c')) { $key='d'*32 }
        if ($key.StartsWith('d')) { 'x' * 1048577; exit 0 }
        if ($key.StartsWith('e')) { '{"state":"passed","id":"broken"}'; exit 0 }
        if ($key.StartsWith('f')) { exit 1 }
        ConvertTo-Json -Compress -InputObject @{id=$key;state='testFailed';exitCode=19;reason='testFailed';error='private-detail'
            submitterSid='private-sid';jobDirectory='private-path';approvalId='private-grant';exitReview=@{offerId='private-offer'}
            estimate=@{confidence=@{level='low';reason='variableHistory';extra='private-content'}}}
        exit 19
    }
    default { exit 1 }
}
'@)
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
    Assert-Mcp ($reply.result.serverInfo.name -ceq 'rdp-test-runner' -and $reply.result.serverInfo.version -ceq '0.3.11') 'Stale MCP package version.'
    Assert-ProtocolError '{"jsonrpc":"2.0","method":"tools/list","id":1}' -32600
    Send-McpTestMessage $server @{jsonrpc='2.0';method='notifications/initialized'}
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/list';id=2}
    $tools = (Read-McpTestReply $server).result.tools
    Assert-Mcp ($tools.Count -eq 8 -and !($tools | Where-Object { $_.inputSchema.additionalProperties -ne $false }) -and
        ($tools | Where-Object { $_.annotations.destructiveHint }).Count -eq 2) 'Check tool schemas.'
    $watch = $tools | Where-Object name -CEQ rdp_observe
    Assert-Mcp ($watch.annotations.readOnlyHint -and $watch.inputSchema.properties.screenshot.type -ceq 'boolean' -and
        $watch.inputSchema.properties.screenshot.default -is [bool] -and !$watch.inputSchema.properties.screenshot.default -and
        ($watch.inputSchema.required -join ' ') -ceq 'jobId') 'Unsafe observation schema.'
    'PASS framing, malformed input recovery, lifecycle, version negotiation, names and hints'

    Assert-ProtocolError '{"jsonrpc":"2.0","method":"invoke","id":4}' -32601
    Assert-ProtocolError '{"jsonrpc":"2.0","method":"tools/call","id":4,"params":{"name":"rdp_launch"}}' -32602
    $id='b'*32
    $submit=@{requestId=$id;project='demo';suite='smoke'}
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/call';params=@{name='rdp_submit';arguments=$submit}}
    Assert-Ping 'ignore notifications'
    foreach ($invalid in @(@{},@{jobId=$id},@{sessionId=1},@{installRoot='elsewhere'},@{mode='interactive'},
        @{project='..\demo'},@{suite='NUL'},@{requestId='0'*32},@{requestId='F'*32},@{impact='urgent'},
        @{neededBy='2030-01-02'},@{project=@('demo')},@{suite="smoke"+[char]10})) {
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
    Assert-Mcp (!(Get-ChildItem -LiteralPath $lab -Filter '*.called')) 'CLI ran for an invalid call or notification.'
    'PASS no path, session, mode, ID, type or approval overrides and no submission via a notification'

    $result = Invoke-McpTestTool $server rdp_projects
    Assert-Mcp ($result.structuredContent.projects -is [array] -and !$result.structuredContent.projects.Count) 'Empty projects changed shape.'
    $queued = Invoke-McpTestTool $server rdp_submit ($submit+@{impact='blocking';neededBy='2030-01-02T12:00:00Z'})
    Assert-Mcp (!$queued.isError -and $queued.structuredContent.id -ceq $id) 'Submission mapping or guard changed.'
    $submit.requestId = 'c'*32
    $unsafe = Invoke-McpTestTool $server rdp_submit ($submit+@{impact='blocking';neededBy='2030-01-02T12:00:00Z'})
    Assert-Mcp ($unsafe.isError -and $unsafe.structuredContent.reason -ceq 'invalidReceipt') 'Unguarded replay returned as success.'
    $large = Invoke-McpTestTool $server rdp_status @{jobId=('d'*32)}
    Assert-Mcp ($large.isError -and $large.structuredContent.reason -ceq 'receiptTooLarge') 'Output size limit lost.'
    $queue = Invoke-McpTestTool $server rdp_queue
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
