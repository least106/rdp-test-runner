#requires -Version 7.6
# Explicit live drill. Interrupt only the dispatcher started below, never a process found by name or PID.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('BeforeReady','BeforeStart','Running')][string]$Stage,
    [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{64}\z')][string]$Snapshot,
    [Parameter(Mandatory)][string]$VcRuntime
)
$ErrorActionPreference='Stop'
$lab=[guid]::NewGuid().ToString('N')
$dir=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) "RdpTestRunner\state\background\$lab"
$entry=[IO.Path]::GetFullPath("$PSScriptRoot\..\..\..\src\sandbox\Invoke-SandboxLab.ps1")
$pwsh="$env:ProgramFiles\PowerShell\7\pwsh.exe"
function Wait-Drill([scriptblock]$Condition,[int]$Seconds) {
    $clock=[Diagnostics.Stopwatch]::StartNew()
    do {
        if (& $Condition){return}
        if ($clock.Elapsed.TotalSeconds -gt $Seconds -or (Test-Path "$dir\watch.err" -PathType Leaf) -and
            (Get-Item "$dir\watch.err").Length) {
            if (Test-Path "$dir\watch.err"){Get-Content "$dir\watch.err" | Write-Warning}
            throw "Drill $lab failed waiting for $Condition"
        }
        Start-Sleep -Milliseconds 80
    }while($true)
}
function Read-Progress {
    try {Get-Content -LiteralPath "$dir\checkpoint.json" -Raw|ConvertFrom-Json -DateKind String}
    catch [IO.IOException] {return}
}
"Drill $Stage lab $lab"
$info=[Diagnostics.ProcessStartInfo]::new($pwsh)
$info.UseShellExecute=$false
$info.CreateNoWindow=$true
$info.RedirectStandardOutput=$info.RedirectStandardError=$true
foreach ($arg in '-NoProfile','-NonInteractive','-File',$entry,'-Project','framerai','-Suite','dropdowns',
    '-Snapshot',$Snapshot,'-VcRuntime',$VcRuntime,'-Repeat','3','-LabId',$lab,'-WaitForStart') {$info.ArgumentList.Add($arg)}
$child=[Diagnostics.Process]::Start($info)
$out=$child.StandardOutput.ReadToEndAsync()
$err=$child.StandardError.ReadToEndAsync()
try {
    if ($Stage -eq 'BeforeReady') {
        Wait-Drill { $child.HasExited -or (Test-Path "$dir\checkpoint.json") -and (Read-Progress).phase -eq 'viewing' } 35
    }else{
        Wait-Drill { $child.HasExited -or (Test-Path -LiteralPath "$dir\ready.json") } 85
    }
    if($child.HasExited){throw "Lab failed. $($err.Result) $($out.Result)"}
    $ready=Read-Progress
    $phase=if($Stage -eq 'BeforeReady'){'viewing'}else{'active'}
    if($ready.lab -cne $lab -or $ready.snapshot -cne $Snapshot -or $ready.phase -ne $phase -or
       !$ready.watchPid -or $ready.memoryMiB -ne 2048 -or !$ready.waitForStart){throw 'Unexpected test controller.'}
    $first=$ready.jobs[0]
    $start="$dir\output\$first.started.json"
    if($Stage -eq 'Running') {
        [IO.File]::WriteAllText("$dir\start",'')
        Wait-Drill { (Read-Progress).inFlight.firstReceiptMs -gt 0 } 22
        $startHash=(Get-FileHash $start).Hash
        $original=Read-Progress
        if($original.inFlight.id -cne $first -or (Test-Path "$dir\output\$first.result.json")){throw 'Missed running interval.'}
    }
    $child.Kill($false)
    if(!$child.WaitForExit(5000)){throw 'Original dispatcher did not exit.'}
    if($Stage -eq 'BeforeReady') { [IO.File]::WriteAllText("$dir\cancel",'') }
    if($Stage -eq 'BeforeStart') {
        Wait-Drill { (Read-Progress).recoveries -eq 1 } 25
        $denial=& $pwsh -NoProfile -NonInteractive -File $entry -Recover -LabId $lab 2>&1 | Out-String
        if($LASTEXITCODE -eq 0 -or $denial -notmatch 'holds the lock'){throw "Expected busy recovery. $denial"}
        [IO.File]::WriteAllText("$dir\cancel",'')
    }
    Wait-Drill { Test-Path -LiteralPath "$dir\result.json" } 65
} finally {
    $child.Dispose()
}
$r=Get-Content "$dir\result.json" -Raw|ConvertFrom-Json -DateKind String
if (!$r.stopVerified -or !$r.inputRemoved -or $r.recoveries -ne 1 -or $r.proofs -lt 2 -or
    $r.lab -cne $lab -or ($ready.jobs -join ',') -cne ($r.jobs -join ',') -or $r.viewerCreated -ne $ready.viewerCreated){
    throw "Invalid recovery or cleanup $lab"
}
$count=@(Get-ChildItem "$dir\output" -Filter '*.accepted.json').Count
if ($Stage -eq 'Running') {
    if($count -ne 3 -or $startHash -ne (Get-FileHash $start).Hash -or
       $r.results[0].guest.pid -ne $original.inFlight.pid -or $r.results[0].guest.started -cne $original.inFlight.started) {
        throw 'Initial process or job receipt changed.'
    }
    $tests=@(& "$PSScriptRoot\Confirm-Dropdowns.ps1" -Directory $dir -Snapshot $Snapshot)
    if($tests.Count -ne 3){throw 'Unexpected test count.'}
} elseif($r.state -ne 'cancelled' -or $r.results.Count -or $count){throw 'An unsent job ran.'}
$hashBefore=(Get-FileHash "$dir\result.json").Hash
$again=& $pwsh -NoProfile -NonInteractive -File $entry -Recover -LabId $lab | ConvertFrom-Json
if ($again.lab -cne $lab -or $again.state -cne $r.state -or $hashBefore -ne (Get-FileHash "$dir\result.json").Hash) {
    throw 'Terminal retry was not read-only.'
}
[ordered]@{lab=$lab;stage=$Stage;state=$r.state;recoveries=$r.recoveries;proofs=$r.proofs;accepted=$count
    jobs=$r.jobs;stopVerified=$r.stopVerified;inputRemoved=$r.inputRemoved;terminalReadOnly=$true}|
    ConvertTo-Json|Tee-Object -FilePath "$dir\drill.json"
