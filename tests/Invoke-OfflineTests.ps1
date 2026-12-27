#requires -Version 7.6
# Run only reviewed, offline fixtures. A newly added Test-* script must be
# classified before it can run here, even when explicitly named.
[CmdletBinding()]
param(
    [string[]]$Suite,
    [ValidateRange(1,6)][int]$Parallelism=2,
    [switch]$List
)
$ErrorActionPreference='Stop'
$desktopOnly='DesktopLoss','InputIsolation','Recovery'
# Start the longest suites early. Each suite gets its own pwsh process.
$offline=@(
    'Queue','Mcp','Skill','McpQueue','Assistance','ReviewDelivery','Worker','ReviewRecovery',
    'Upgrade','QueuedUpgrade','UpgradeHistory','ExitReview','AutoApproval','Group','LegacyGroup','ConsoleTest',
    'AutoDesktop','ComparisonAdapter','ComparisonApproval','ConsoleStartup','Core','DesktopHost',
    'Estimates','JobProcess','JobView','Launch','LegacyTiming','Observation','PicPickStartup',
    'Registration','StartupDiagnostics','StartupManagerUI','StartupObservation','StartupPolicy',
    'StartupStore','StatusRecovery','WindowCapture'
)
if (Test-Path -LiteralPath "$PSScriptRoot\Test-DesktopResult.ps1" -PathType Leaf) { $offline+='DesktopResult' }
$found=@(Get-ChildItem -LiteralPath $PSScriptRoot -File -Filter 'Test-*.ps1' | ForEach-Object { $_.BaseName.Substring(5) })
$drift=Compare-Object ($offline+$desktopOnly) $found -CaseSensitive
if ($drift) { throw "Check the suite list and desktop requirements: $($drift.InputObject -join ', ')" }
if ($PSBoundParameters.ContainsKey('Suite')) {
    if (!$Suite.Count -or @($Suite | Sort-Object -Unique).Count -ne $Suite.Count) { throw 'Expected distinct offline suite names.' }
    foreach ($name in $Suite) {
        if ($name -notin $offline) { throw "Not an offline suite: $name" }
    }
    $offline=@($offline | Where-Object { $_ -in $Suite })
}
if ($List) { $offline; return }

$shell=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PowerShell\7\pwsh.exe'
if (![Environment]::Is64BitProcess -or $PSVersionTable.PSVersion.Major -ne 7 -or
    !(Test-Path -LiteralPath $shell -PathType Leaf) -or
    (Get-Item -LiteralPath $shell).VersionInfo.FileMajorPart -ne 7 -or
    (Get-Item -LiteralPath $shell).VersionInfo.FileMinorPart -lt 6) {
    throw 'Use the machine installation of 64-bit PowerShell 7.6+ (7.x).'
}
$principal=[Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Run these tests without elevation.' }

$tests=$PSScriptRoot
$folder=Join-Path (Split-Path $tests -Parent) ('.deps\offline\'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($folder)
Write-Host "Offline regression logs: $folder"
$results=@($offline | ForEach-Object -Parallel {
    $ErrorActionPreference='Stop'
    $name=$_
    $log="$using:folder\$name.log"
    $timer=[Diagnostics.Stopwatch]::StartNew()
    $code=-1
    $checks=0
    try {
        $PSNativeCommandUseErrorActionPreference=$false
        & $using:shell -NoLogo -NoProfile -NonInteractive -File "$using:tests\Test-$name.ps1" *> $log
        $code=$LASTEXITCODE
        $checks=@(Select-String -LiteralPath $log -Pattern '^PASS\b').Count
        if ($name -eq 'DesktopResult') {
            $summary=Select-String -LiteralPath $log -Pattern '^(\d+) desktop evidence checks passed\.$'
            if ($summary) { $checks=[int]$summary.Matches[0].Groups[1].Value }
        }
    } catch {
        $_ | Out-String | Add-Content -LiteralPath $log
        $code=-1
    }
    $ok=$code -eq 0 -and $checks -gt 0
    $state=if ($ok) { 'PASS' } else { 'FAIL' }
    Write-Host "$state $name ($checks checks, exit $code)"
    [pscustomobject]@{suite=$name;passed=$ok;checks=$checks;exitCode=$code
        seconds=[Math]::Round($timer.Elapsed.TotalSeconds,2);log="$name.log"}
} -ThrottleLimit $Parallelism | Sort-Object suite)
$failed=@($results | Where-Object { !$_.passed })
$summary=[ordered]@{suites=$results.Count;checks=[int]($results | Measure-Object checks -Sum).Sum
    passed=(!$failed.Count -and $results.Count -eq $offline.Count);results=$results}
$summary | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath "$folder\summary.json" -Encoding utf8
if (!$summary.passed) { throw "Offline regression incomplete or failed: $($failed.suite -join ', '). See $folder\summary.json" }
Write-Host "Passed $($summary.suites) suites with $($summary.checks) checks."
