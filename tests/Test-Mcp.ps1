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
    Assert-Mcp ($reply.result.serverInfo.name -ceq 'rdp-test-runner' -and $reply.result.serverInfo.version -ceq '0.3.10') 'Stale MCP package version.'
    Assert-ProtocolError '{"jsonrpc":"2.0","method":"tools/list","id":1}' -32600
    Send-McpTestMessage $server @{jsonrpc='2.0';method='notifications/initialized'}
    Send-McpTestMessage $server @{jsonrpc='2.0';method='tools/list';id=2}
    $tools = (Read-McpTestReply $server).result.tools
    Assert-Mcp ($tools.Count -eq 7 -and !($tools | Where-Object { $_.inputSchema.additionalProperties -ne $false }) -and
        ($tools | Where-Object { $_.annotations.destructiveHint }).Count -eq 2) 'Check tool schemas.'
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
