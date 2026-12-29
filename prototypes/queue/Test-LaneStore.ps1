#requires -Version 7.6
# Compatibility path for the original standalone check.
& "$PSScriptRoot\..\..\tests\queue\Test-LaneStore.ps1" @args
if (!$?) { exit $LASTEXITCODE }
