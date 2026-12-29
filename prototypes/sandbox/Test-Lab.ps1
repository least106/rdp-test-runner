#requires -Version 7.6
# Compatibility path for the original standalone check.
& "$PSScriptRoot\..\..\tests\sandbox\Test-SandboxLab.ps1" @args
if (!$?) { exit $LASTEXITCODE }
