# An isolated runner with a new queue for each live drill. Only the immutable
# deployment is shared. Never modify the real runner, its FIFO or permissions.
param([string]$Snapshot,[string]$First,[string]$Next,
    [ValidateSet('Controller','Instance','Combined')][string]$Fault='Controller')
$ErrorActionPreference='Stop'
$repo=[IO.Path]::GetFullPath("$PSScriptRoot\..\..\..")
$live=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RdpTestRunner'
$source=& "$repo\tests\Get-TestRunner.ps1"
. "$source\Common.ps1"
. "$source\AutoDesktop.ps1"
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$registered=Read-RdpJson "$live\registry\framerai.json"
if($registered.project -cne 'framerai' -or $registered.snapshot -cne $Snapshot -or
   $registered.submitterSids -notcontains $sid){throw 'Check the original registration.'}
$runner=Join-Path $repo ('.deps\recovery-'+[guid]::NewGuid().ToString('N'))
$null=New-Item -ItemType Directory -Path $runner
foreach($file in Get-RdpRunnerFiles){
    if($file -like 'probe\*'){continue}
    [IO.File]::Copy("$source\$file","$runner\$file")
}
foreach($dir in 'registry','state\jobs',"state\inbox\$sid"){
    $null=[IO.Directory]::CreateDirectory("$runner\$dir")
}
New-RdpCoreBinary "$runner\RdpCore.dll"
Write-RdpJson "$runner\runner.json" @{version=1;stateRoot="$runner\state";registryRoot="$runner\registry"
    snapshotRoot="$live\snapshots";targetSid=$sid;submitterSids=@($sid)}
Write-RdpJson "$runner\registry\framerai.json" $registered
$loss=$Fault -ne 'Controller'
Write-RdpJson "$runner\drill.json" @{first=$First;next=$Next;loss=$loss;combined=($Fault -eq 'Combined');snapshot=$Snapshot}
# Retain the real host budget and observe the production lane on every
# dispatch. This copy is never allowed to start any native job.
[IO.File]::WriteAllText("$runner\rdp-test.ps1",@'
$ErrorActionPreference='Stop'
if($args.Count -ne 1 -or $args[0] -cne 'queue'){throw 'Read-only production queue.'}
$live=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RdpTestRunner'
& "$live\rdp-test.ps1" queue
'@)
if($loss){
    # Install a single checkpoint hook in this disposable copy only. The
    # actual controller observes an external loss while awaiting a receipt.
    [IO.File]::AppendAllText("$runner\Recovery.ps1",[Environment]::NewLine+@'
$saveOriginal=(Get-Command Save-LabCheckpoint -CommandType Function).ScriptBlock
function Save-LabCheckpoint {
    & $saveOriginal
    if($state.phase -cne 'active' -or $state.results.Count -ne 1 -or !$state.inFlight.firstReceiptMs){return}
    $plan=Read-RdpJson "$PSScriptRoot\drill.json"
    if($state.lab -cne $plan.first -or !$plan.loss){return}
    $itemId=$state.jobs[1]
    if($state.jobs.Count -ne 3 -or $state.inFlight.id -cne $itemId -or $state.snapshot -cne $plan.snapshot -or
       !$state.queueMember -or $state.controllerPid -ne $PID -or $state.recoveries -or !$state.guest.offline){
        throw 'Unexpected drill state.'
    }
    # Leave the private viewer for normal recovery. Pass the pinned handle
    # only to the proof, not to the simulated instance shutdown.
    $originalView=$display
    Stop-LabInstance $LabId $null -Verify {
        $display=$originalView
        Confirm-LabOwner $state
        Confirm-LabProof
        $tickets=$store.Pending()
        if($state.logon -ne (Get-RdpLogonTime $caller.Session) -or $tickets.Length -ne 2 -or
           $tickets[0].Id -cne $plan.first -or $tickets[0].State -cne 'running' -or
           $tickets[1].Id -cne $plan.next -or $tickets[1].ClaimedAt -or
           (Test-Path "$outputRoot\$itemId.result.json")){throw 'Missed the interruption point.'}
        Write-LabRecord injection @{lab=$state.lab;item=$itemId;boot=$state.guest.boot;pid=$state.inFlight.pid
            at=[datetime]::UtcNow.ToString('o');started=(Get-FileHash "$outputRoot\$itemId.started.json").Hash} -CreateOnly
    }
    if($plan.combined){
        # Park only the disposable pump between loss and its first observation.
        # If the driver dies, the normal controller resumes on its own.
        Write-LabRecord lost @{lab=$state.lab;item=$itemId;at=[datetime]::UtcNow.ToString('o')} -CreateOnly
        Start-Sleep -Seconds 8
    }
}
'@)
}
$runner
