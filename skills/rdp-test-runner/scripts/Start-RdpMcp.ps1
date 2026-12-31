#requires -Version 7.6
# Only a trusted host can select an installation. Tool arguments never select a path.
[CmdletBinding()]
param([string]$InstallRoot = (Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RdpTestRunner'))
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or ![Environment]::Is64BitProcess -or $PSVersionTable.PSVersion.Major -ne 7) {
    throw 'Use 64-bit PowerShell 7.6 or later in the 7.x series on Windows.'
}
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Start the MCP client without elevation.'
}
if ($InstallRoot -notmatch '\A[A-Za-z]:[\\/]') { throw 'Use an absolute local installation path.' }
$InstallRoot = [IO.Path]::GetFullPath($InstallRoot)
$entry = Join-Path $PSScriptRoot 'Invoke-RdpTest.ps1'
if (![IO.File]::Exists($entry) -or ![IO.File]::Exists("$InstallRoot\runner.json") -or
    ![IO.File]::Exists("$InstallRoot\rdp-test.ps1") -or ![IO.File]::Exists("$InstallRoot\RdpCore.dll") -or
    [Reflection.AssemblyName]::GetAssemblyName("$InstallRoot\RdpCore.dll").Version -lt [version]'0.3.9.0') {
    throw 'Install or update the configured runner to v0.3.9 or later.'
}
function Import-McpServer {
    # Keep compiler metadata out of the long-lived server, even after the first
    # plan. Nothing runs in the background or receives user input during the build.
    $start = [Diagnostics.ProcessStartInfo]::new("$PSHOME\pwsh.exe")
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $start.RedirectStandardInput = $true
    foreach ($arg in '-NoLogo','-NoProfile','-NonInteractive','-File',"$PSScriptRoot\Build-Mcp.ps1",'-InstallRoot',$InstallRoot) {
        $start.ArgumentList.Add($arg)
    }
    $image = [IO.MemoryStream]::new()
    $compiler = [Diagnostics.Process]::Start($start)
    try {
        $compiler.StandardInput.Close()
        $read = $compiler.StandardOutput.BaseStream.CopyToAsync($image)
        if (!$compiler.WaitForExit(20000)) {
            $compiler.Kill()
            throw 'MCP compilation timed out.'
        }
        $null = $read.GetAwaiter().GetResult()
        if ($compiler.ExitCode -ne 0 -or !$image.Length) { throw 'MCP compilation failed.' }
        $null = [Reflection.Assembly]::Load($image.ToArray())
    } finally {
        $image.Dispose()
        $compiler.Dispose()
    }
}
Import-McpServer
[GC]::Collect(2, [GCCollectionMode]::Aggressive, $true, $true)
[RdpTest.McpServer]::new("$PSHOME\pwsh.exe", $entry, $InstallRoot).Run()
