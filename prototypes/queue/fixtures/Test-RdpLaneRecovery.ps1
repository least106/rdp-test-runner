#requires -Version 7.6
# Compatibility path for the original standalone check.
& "$PSScriptRoot\..\..\..\tests\queue\Test-RdpLaneRecovery.ps1" @args
if (!$?) { exit $LASTEXITCODE }
