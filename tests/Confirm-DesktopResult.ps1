#requires -Version 5.1
[CmdletBinding()]
param([Parameter(Mandatory)][string]$JobDirectory, [switch]$ExplicitCurrent)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
. (Join-Path (Split-Path -Parent $PSScriptRoot) 'Session.ps1')
$job = Get-Item -LiteralPath $JobDirectory
function Read-Report([string]$File) {
    Get-Content -LiteralPath (Join-Path $job.FullName $File) -Encoding UTF8 -Raw | ConvertFrom-Json
}
function Assert-Image([string]$File, [scriptblock]$Check) {
    $image = [Drawing.Bitmap]::new((Join-Path $job.FullName $File))
    try {
        if ($image.RawFormat.Guid -ne [Drawing.Imaging.ImageFormat]::Png.Guid -or !(& $Check $image)) {
            throw "PNG evidence differs from the expected desktop state: $File"
        }
    } finally { $image.Dispose() }
}
$result = Read-Report 'result.json'
if ($result.id -isnot [string] -or $result.id -cnotmatch '\A[0-9a-f]{32}\z' -or
    $result.id -eq [guid]::Empty.ToString('N') -or $result.id -cne $job.Name -or
    $result.mode -cne 'run' -or $result.snapshot -isnot [string] -or $result.snapshot -cnotmatch '\A[0-9a-f]{64}\z' -or
    $result.inputDesktop -ne 'Default' -or !(Test-IsolatedInteger $result.protocol) -or $result.protocol -ne 2 -or
    !(Test-IsolatedInteger $result.session) -or $result.session -le 0 -or
    !(Test-IsolatedInteger $result.originSessionId) -or $result.originSessionId -le 0 -or
    $result.userSid -isnot [string] -or !(Test-IsolatedSessionSid $result.userSid) -or
    $result.submitterSid -isnot [string] -or !(Test-IsolatedSessionSid $result.submitterSid)) {
    throw 'Job identity, snapshot or separate execution desktop is missing or inconsistent.'
}
if ($ExplicitCurrent) {
    if ($result.project -cne 'desktop-sample' -or $result.suite -cne 'smoke' -or $result.session -ne $result.originSessionId -or
        $result.submitterSid -ne $result.userSid) {
        throw 'Expected an explicitly local RDP run of the desktop sample.'
    }
} elseif ($result.session -eq $result.originSessionId) { throw 'Expected execution in a separate RDP session.' }
$expectedFailure = $result.project -ceq 'desktop-sample' -and $result.suite -ceq 'failure-evidence'
if ($expectedFailure) {
    if ($result.state -ne 'testFailed' -or $result.exitCode -ne 1 -or $result.processExitCode -ne 1) {
        throw 'Expected the deliberate failure to be reported by both the suite and the worker.'
    }
} elseif ($result.suite -cne 'smoke' -or $result.state -ne 'passed' -or $result.exitCode -ne 0 -or $result.processExitCode -ne 0) {
    throw 'Expected a successful suite.'
}
$required = if ($result.project -ceq 'desktop-sample') {
    $click = Read-Report 'output\result.json'
    if ($click.jobId -cne $result.id -or $click.session -ne $result.session -or $click.clicks -ne 1 -or
        !$click.buttonHit -or !$click.screenshotSaved -or $click.passed -eq $expectedFailure) {
        throw 'Sample report does not confirm the expected click, screenshot and exit status.'
    }
    if ($expectedFailure -and $click.error -ne 'Deliberate failing assertion after the observed click') {
        throw 'The sample failed for an unexpected reason.'
    }
    Assert-Image 'output\window.png' {
        param($image)
        $pixel = $image.GetPixel(40,40)
        $pixel.G -ge 235 -and $pixel.R -le 20 -and $pixel.B -le 20
    }
    'window.png', 'result.json'
} else { throw "Unexpected reference project: $($result.project)" }
foreach ($name in $required) {
    $artifact = @($result.artifacts | Where-Object path -ceq $name)
    $bytes = (Get-Item -LiteralPath (Join-Path $job.FullName "output\$name")).Length
    if ($artifact.Count -ne 1 -or !$artifact[0].present -or $artifact[0].bytes -ne $bytes -or $bytes -le 0) {
        throw "Worker artifact inventory does not match: $name"
    }
}
[pscustomobject]@{ id=$result.id; project=$result.project; suite=$result.suite; snapshot=$result.snapshot
    origin=$result.originSessionId; session=$result.session; state=$result.state; verifiedArtifacts=$required } | ConvertTo-Json
