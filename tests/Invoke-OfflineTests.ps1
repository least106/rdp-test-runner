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
# Bind names to reviewed paths. Keep the longest suites first and never dispatch live fixtures.
$catalog=@(
    'queue\Queue','mcp\Mcp','install\Skill','mcp\McpQueue','access\Assistance','access\ReviewDelivery',
    'core\Worker','access\ReviewRecovery','install\Upgrade','install\QueuedUpgrade','install\UpgradeHistory',
    'access\ExitReview','access\AutoApproval','queue\Group','projects\LegacyGroup','access\ConsoleTest',
    'desktop\AutoDesktop','projects\ComparisonAdapter','projects\ComparisonApproval','startup\ConsoleStartup',
    'core\Core','desktop\DesktopHost','queue\Estimates','core\JobProcess','desktop\JobView','access\Launch',
    'projects\LegacyTiming','desktop\Observation','startup\PicPickStartup','install\Registration',
    'startup\StartupDiagnostics','startup\StartupManagerUI','startup\StartupObservation','startup\StartupPolicy',
    'startup\StartupStore','core\StatusRecovery','desktop\WindowCapture','mcp\Background',
    'live\DesktopLoss','live\InputIsolation','live\Recovery'
)
if (Test-Path -LiteralPath "$PSScriptRoot\desktop\Test-DesktopResult.ps1" -PathType Leaf) { $catalog+='desktop\DesktopResult' }
$paths=@{}
$offline=@(foreach ($entry in $catalog) {
    $category,$name=$entry.Split('\')
    if ($paths.ContainsKey($name)) { throw "Duplicate suite name: $name" }
    $paths[$name]="$PSScriptRoot\$category\Test-$name.ps1"
    if ($category -ne 'live') { $name }
})
# recovery is a separate project registered in the test desktop, not a suite directory.
$found=@(Get-ChildItem -LiteralPath $PSScriptRoot -Recurse -File -Force -Filter 'Test-*.ps1' |
    Where-Object { !$_.FullName.StartsWith("$PSScriptRoot\recovery\",[StringComparison]::OrdinalIgnoreCase) } |
    ForEach-Object { $_.FullName })
$drift=Compare-Object @($paths.Values) $found -CaseSensitive
if ($drift) { throw "Check the suite list and desktop requirements: $($drift.InputObject -join ', ')" }
# Only these dual-lane fixtures run without a registered runner. Never auto-discover
# adjacent drills that start a real sandbox or deliberately interrupt a dispatcher.
$laneChecks=[ordered]@{
    LaneStore='queue\Test-LaneStore.ps1'
    Routing='queue\Test-Routing.ps1'
    RdpLaneRecovery='queue\fixtures\Test-RdpLaneRecovery.ps1'
    SandboxLab='sandbox\Test-Lab.ps1'
    SandboxRecovery='sandbox\Test-Recovery.ps1'
    SandboxRotation='sandbox\fixtures\Test-Rotation.ps1'
    SandboxCommandTimeout='sandbox\fixtures\Test-CommandTimeout.ps1'
}
foreach ($name in $laneChecks.Keys) {
    $file=Join-Path "$PSScriptRoot\..\prototypes" $laneChecks[$name]
    if ($paths.ContainsKey($name) -or ![IO.File]::Exists($file)) { throw "Check offline fixture: $name" }
    $paths[$name]=$file
    $offline+=$name
}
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

$folder=Join-Path (Split-Path $PSScriptRoot -Parent) ('.deps\offline\'+[guid]::NewGuid().ToString('N'))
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
        $path=($using:paths)[$name]
        & $using:shell -NoLogo -NoProfile -NonInteractive -File $path *> $log
        $code=$LASTEXITCODE
        $checks=@(Select-String -LiteralPath $log -Pattern '^PASS\b').Count
        if ($name -eq 'DesktopResult') {
            $summary=Select-String -LiteralPath $log -Pattern '^(\d+) desktop evidence checks passed\.$'
            if ($summary) { $checks=[int]$summary.Matches[0].Groups[1].Value }
        }
        if ($checks -eq 1 -and $name -in 'LaneStore','Routing','RdpLaneRecovery','SandboxLab','SandboxRecovery') {
            $summary=Select-String -LiteralPath $log -Pattern '^PASS: (\d+) offline .*checks$'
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
