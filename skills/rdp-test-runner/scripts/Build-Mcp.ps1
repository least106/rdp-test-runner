#requires -Version 7.6
# One short-lived PowerShell compiler. Its only output is the local MCP assembly.
# Use the compiler and reference set shipped with this PowerShell, without a
# persistent binary cache, SDK, temp DLL or a second protocol endpoint.
using namespace Microsoft.CodeAnalysis
using namespace Microsoft.CodeAnalysis.CSharp
[CmdletBinding()]
param([Parameter(Mandatory)][string]$InstallRoot)
$ErrorActionPreference = 'Stop'
if (![Console]::IsOutputRedirected) { throw 'The MCP compiler requires a pipe.' }

# pwsh can replay one non-interactive startup profile across processes. End
# recording in this short-lived compiler before it touches Roslyn, so the
# next unrelated shell need not preload compiler assemblies on our account.
[Runtime.ProfileOptimization]::StartProfile([NullString]::Value)

$trees = [Collections.Generic.List[SyntaxTree]]::new()
foreach ($file in 'McpServer.cs','McpTools.cs','McpAdmission.cs') {
    $trees.Add([CSharpSyntaxTree]::ParseText([IO.File]::ReadAllText("$PSScriptRoot\$file")))
}

# Pin the exact bytes used here, including across an upgrade between startup
# and the first request. Old runners need only the stdio transport.
$helpers = [Collections.Generic.List[SyntaxTree]]::new()
try {
    foreach ($file in 'LaneStore.cs','HostBudget.cs','JobProcess.cs') {
        $bytes = [IO.File]::ReadAllBytes((Join-Path $InstallRoot $file))
        $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
        $helpers.Add([CSharpSyntaxTree]::ParseText([Text.Encoding]::UTF8.GetString($bytes).TrimStart([char]0xfeff)))
        $helpers.Add([CSharpSyntaxTree]::ParseText(('[assembly:System.Reflection.AssemblyMetadata("{0}","{1}")]' -f $file,$digest)))
    }
} catch [IO.IOException],[UnauthorizedAccessException] { $helpers.Clear() }
$refs = [Collections.Generic.List[MetadataReference]]::new()
foreach ($path in [IO.Directory]::EnumerateFiles("$PSHOME\ref",'*.dll')) {
    $refs.Add([MetadataReference]::CreateFromFile($path))
}
$refs.Add([MetadataReference]::CreateFromFile([PowerShell].Assembly.Location))
$options = [CSharpCompilationOptions]::new([OutputKind]::DynamicallyLinkedLibrary).WithOptimizationLevel([OptimizationLevel]::Release)
$build = [CSharpCompilation]::Create('RdpTest.Mcp', $trees, $refs, $options)
$output = [IO.MemoryStream]::new()
try {
    # An older or partially updated runner must not disable status and wait.
    if ($helpers.Count) { $result = $build.AddSyntaxTrees($helpers).Emit($output) }
    if (!$helpers.Count -or !$result.Success) {
        $output.SetLength(0)
        $result = $build.Emit($output)
    }
    if (!$result.Success) { throw ($result.Diagnostics -join [Environment]::NewLine) }
    $output.WriteTo([Console]::OpenStandardOutput())
} finally { $output.Dispose() }
