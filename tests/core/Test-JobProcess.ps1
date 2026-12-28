# Run with PowerShell on Windows. All fixture processes are silent and windowless.
[CmdletBinding()]
param([string] $OutputDirectory = (Join-Path $PWD '.deps/rdp-test-runner'))

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$run = [IO.Directory]::CreateDirectory((Join-Path $OutputDirectory ('job-' + [Guid]::NewGuid().ToString('N')))).FullName
$exe = Join-Path $run 'fixture with spaces.exe'
$runner = & "$PSScriptRoot\..\Get-TestRunner.ps1"
Add-Type -Path (Join-Path $runner 'JobProcess.cs')
. "$runner\AutoDesktop.ps1"
New-RdpFrameworkImage $exe @([IO.File]::ReadAllText("$PSScriptRoot\..\support\JobFixture.cs")) -Target exe

function Assert-Condition([bool] $Condition, [string] $Message) {
    if (!$Condition) { throw $Message }
}

function Start-Fixture([string] $Name, [string[]] $Arguments) {
    $work = [IO.Directory]::CreateDirectory((Join-Path $run $Name)).FullName
    [RdpTest.JobProcess]::Start($exe, $Arguments, $work, @{ RDP_TEST_JOB_FIXTURE = 'set-in-child' },
        (Join-Path $work 'out.txt'), (Join-Path $work 'err.txt'))
}

function Wait-Until([scriptblock] $Condition, [string] $Message) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while (!(& $Condition)) {
        if ($watch.Elapsed.TotalSeconds -gt 8) { throw $Message }
        Start-Sleep -Milliseconds 20
    }
}

function Wait-Orphan($Job, [string] $Name) {
    $ready = Join-Path $run "$Name/child.ready"
    # A console host can share the job with the fixture. Count the entire tree.
    Wait-Until {
        [IO.File]::Exists($ready) -and $Job.get_ActiveProcesses() -gt 0 -and $Job.get_RootExited()
    } "No surviving child in $Name"
    Assert-Condition ($Job.ExitCode -eq 37) "Root has not exited first in $Name"
    [Diagnostics.Process]::GetProcessById([int][IO.File]::ReadAllText($ready))
}

$arguments = [string[]]@('capture', '', 'two words', 'a"b', 'end\', 'a\\"b\', 'a & b', '%PATH%',
    ('unicode ' + [char]0x4e2d), ('line' + [char]10 + 'two'))
$fixture = Start-Fixture 'argv' $arguments
try {
    Wait-Until { $fixture.ActiveProcesses -eq 0 } 'Fixture did not exit'
    Assert-Condition ($fixture.ExitCode -eq 17) 'Native exit code changed'
    $lines = [IO.File]::ReadAllLines((Join-Path $run 'argv/received.txt'))
    Assert-Condition ($lines.Length -eq $arguments.Length) 'Argument count changed'
    for ($index = 0; $index -lt $lines.Count; $index++) {
        $actual = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($lines[$index]))
        Assert-Condition ($actual -ceq $arguments[$index]) "Argument at index $index changed"
    }
    Assert-Condition ((Get-Content -LiteralPath (Join-Path $run 'argv/out.txt')) -ceq 'out:set-in-child') 'Wrong stdout or environment'
    Assert-Condition ((Get-Content -LiteralPath (Join-Path $run 'argv/err.txt')) -ceq "err:$($arguments.Length)") 'Wrong stderr'
    Assert-Condition ($env:RDP_TEST_JOB_FIXTURE -cne 'set-in-child') 'Worker environment mutated'
} finally { $fixture.Dispose() }

$liveRoot = Start-Fixture 'live-root' @('child')
try {
    Wait-Until { [IO.File]::Exists((Join-Path $run 'live-root/child.ready')) } 'Root failed to start'
    Assert-Condition (!$liveRoot.get_RootExited()) 'Root reported an exit before cancellation'
    $liveRoot.TerminateAndWait(125)
    Assert-Condition ($liveRoot.get_RootExited()) 'Terminated root handle not signalled'
    Assert-Condition ($liveRoot.get_ActiveProcesses() -eq 0) 'Terminated root still appears active'
    Assert-Condition ($liveRoot.get_ExitCode() -eq 125) 'Terminated root exit code unavailable after drain'
} finally { $liveRoot.Dispose() }

# The sibling remains alive across a cancellation, a timeout and a worker handle closing.
$sibling = Start-Fixture 'sibling' @('parent')
try {
    $siblingChild = Wait-Orphan $sibling 'sibling'
    try {
        foreach ($case in @('cancel','timeout','close')) {
            $tree = Start-Fixture $case @('parent')
            try {
                $child = Wait-Orphan $tree $case
                try {
                    if ($case -eq 'close') {
                        $tree.Dispose()
                    } else {
                        $code = if ($case -eq 'cancel') { 130 } else { 124 }
                        $tree.TerminateAndWait($code)
                        Assert-Condition ($tree.ActiveProcesses -eq 0) "Active descendants after $case"
                        Assert-Condition ($tree.ExitCode -eq 37) 'Terminating descendant changed root exit code'
                    }
                    Assert-Condition ($child.WaitForExit(4000)) "Surviving child after $case"
                    Assert-Condition (!$siblingChild.HasExited) 'Unrelated job terminated'
                } finally { $child.Dispose() }
            } finally { $tree.Dispose() }
        }
        [IO.File]::WriteAllText((Join-Path $run 'sibling/release'), 'go')
        Wait-Until { $sibling.ActiveProcesses -eq 0 } 'Sibling child did not exit naturally'
        Assert-Condition ([IO.File]::Exists((Join-Path $run 'sibling/child.done'))) 'Missing descendant output'
    } finally { $siblingChild.Dispose() }
} finally { $sibling.Dispose() }

$rejected = $false
try { $unexpected = Start-Fixture 'argv' @('capture') }
catch [ComponentModel.Win32Exception] { $rejected = $true }
if (!$rejected) { $unexpected.Dispose(); throw 'Existing logs were overwritten' }
Write-Output "PASS argv, cwd, environment, stdout/stderr, root exit, late child, cancel, timeout, kill-on-close, sibling isolation, log collision. $run"
