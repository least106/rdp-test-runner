# Shared stdio test client. Runs the real server with a caller-selected installation.
function Send-McpTestMessage($Server, $Message) {
    $line = ConvertTo-Json -InputObject $Message -Compress -Depth 15
    $Server.Process.StandardInput.WriteLine($line)
}

function Read-McpTestReply($Server, [int]$TimeoutSeconds=25) {
    $read = $Server.Process.StandardOutput.ReadLineAsync()
    if (!$read.Wait($TimeoutSeconds * 1000)) { throw 'MCP response timed out.' }
    $line = $read.GetAwaiter().GetResult()
    if (!$line) {
        if ($Server.Errors.Wait(2000)) { throw "MCP exited early. $($Server.Errors.Result)" }
        throw 'Server ended without a reply.'
    }
    $response = $line | ConvertFrom-Json -DateKind String
    if ($response.jsonrpc -cne '2.0') { throw 'Unexpected output on the protocol channel.' }
    $response
}

function Stop-McpTestClient($Server) {
    if (!$Server) { return }
    $client = $Server.Process
    try {
        $client.StandardInput.Close()
        if (!$client.WaitForExit(8000)) {
            $client.Kill()
            throw 'Server did not stop at EOF.'
        }
        if ($client.ExitCode -or $Server.Errors.Result) { throw "MCP error. $($Server.Errors.Result)" }
    } finally { $client.Dispose() }
}

function Start-McpTestClient {
    param(
        [Parameter(Mandatory)][string]$InstallRoot,
        [string]$Entry = "$PSScriptRoot\..\skills\rdp-test-runner\scripts\Start-RdpMcp.ps1",
        [switch]$NoHandshake
    )
    $info = [Diagnostics.ProcessStartInfo]::new("$PSHOME\pwsh.exe")
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $info.RedirectStandardInput = $info.RedirectStandardOutput = $info.RedirectStandardError = $true
    $info.StandardInputEncoding = $info.StandardOutputEncoding = $info.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($arg in '-NoLogo','-NoProfile','-NonInteractive','-File',$Entry,'-InstallRoot',$InstallRoot) {
        $info.ArgumentList.Add($arg)
    }
    $client = [Diagnostics.Process]::Start($info)
    $server = [pscustomobject]@{Process=$client;Errors=$client.StandardError.ReadToEndAsync();Sequence=0}
    try {
        if (!$NoHandshake) {
            Send-McpTestMessage $server @{jsonrpc='2.0';id=0;method='initialize';params=@{
                protocolVersion='2025-11-25';capabilities=@{};clientInfo=@{name='test';version='1.0'}
            }}
            $hello = Read-McpTestReply $server
            if ($hello.id -ne 0 -or $hello.result.protocolVersion -cne '2025-11-25' -or !$hello.result.capabilities.tools) {
                throw 'MCP handshake failed.'
            }
            Send-McpTestMessage $server @{jsonrpc='2.0';method='notifications/initialized'}
        }
        $server
    } catch { Stop-McpTestClient $server; throw }
}

function Invoke-McpTestTool($Server, [string]$Name, [hashtable]$Arguments=@{}) {
    $Server.Sequence++
    Send-McpTestMessage $Server @{jsonrpc='2.0';id=$Server.Sequence;method='tools/call';params=@{name=$Name;arguments=$Arguments}}
    $response=Read-McpTestReply $Server 65
    if ($response.id -ne $Server.Sequence -or $response.error -or !$response.result) {
        throw "Invalid MCP tool response for $Name. $($response.error.message)"
    }
    $response.result
}
