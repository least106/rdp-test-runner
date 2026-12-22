#requires -Version 5.1
# Upgrade only stock v0.1.0 files. Leave the scheduled task, ACLs and all site data in place.
param([Parameter(Mandatory)][string]$InstallRoot)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\AutoDesktop.ps1"
$root = (Get-Item -LiteralPath $InstallRoot).FullName
if ($root -notmatch '^[a-zA-Z]:\\' -or (Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) {
    throw 'Expected a trusted local runner directory.'
}
$config = Read-RdpJson "$root\runner.json"
if ($config.version -ne 1 -or $config.stateRoot -ine "$root\state") { throw 'Unexpected installation.' }
$old = [ordered]@{
    'DesktopHost.cs' = $null
    'AutoDesktop.ps1' = $null
    'WorkerSupport.ps1' = '71A84CA49176E0FA83965C9610ABE423CF6102638301E71EA4C1F228773EA8E5'
    'rdp-test.ps1' = '017F550A468FFB1C8835470C56276B14023A62A6BB3D6FC37D0ACFEB7AFF6826'
}
function Get-NormalizedHash([string]$Path) {
    $text = [IO.File]::ReadAllText($Path).Replace("`r`n","`n")
    $hash = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-','') }
    finally { $hash.Dispose() }
}
$gate = Enter-RdpLifecycle
try {
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $task = $service.GetFolder('\').GetTask($config.taskName)
    if ($task.Definition.Actions.Item(1).WorkingDirectory -ine $root -or (Test-RdpTaskBusy $task)) {
        throw 'Check the task path and wait for active jobs before updating.'
    }
    $changes = @(foreach ($name in $old.Keys) {
        $path = Join-Path $root $name
        $expected = Get-NormalizedHash "$PSScriptRoot\$name"
        $current = $null
        if (Test-Path -LiteralPath $path) {
            if ((Get-Item -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Link rejected: $name" }
            $current = Get-NormalizedHash $path
            if ($current -eq $expected) { continue }
        }
        if ($current -ne $old[$name]) { throw "Missing or modified file: $name. No files updated." }
        $name
    })
    foreach ($name in $changes) {
        $path = Join-Path $root $name
        $temp = Join-Path $root ([guid]::NewGuid().ToString('N') + '.tmp')
        [IO.File]::Copy("$PSScriptRoot\$name",$temp)
        try {
            if ($old[$name]) { [IO.File]::Replace($temp,$path,[System.Management.Automation.Language.NullString]::Value) }
            else { [IO.File]::Move($temp,$path) }
        } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
    }
    "v0.2.0 runner ready. Updated $($changes.Count) file(s)."
} finally { Exit-RdpLifecycle $gate }
