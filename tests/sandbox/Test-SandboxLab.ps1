#requires -Version 7.6
# Offline checks only. Neither the viewer nor the test executables are started.
$ErrorActionPreference='Stop'
$source=Join-Path $PSScriptRoot '..\..\src'
$fixtures=Join-Path $PSScriptRoot '..\..\prototypes\sandbox\fixtures'
. "$source\core\Common.ps1"
. "$source\sandbox\Sandbox.ps1"
. "$source\sandbox\Recovery.ps1"
$script:checks=0
function Assert-Lab([bool]$Ok,[string]$Description) {
    if (!$Ok) {throw $Description}
    $script:checks++
}
function Assert-Refused([scriptblock]$Action,[string]$Reason) {
    try { $null=& $Action } catch {
        if ($_.Exception.Message -notlike "*$Reason*") {throw}
        $script:checks++
        return
    }
    throw "Missing refusal: $Reason"
}

[xml]$xml=New-LabConfig 'D:\A & B\input' 'D:\A & B\output' 2048
$config=$xml.Configuration
foreach($key in 'Networking','VGpu','AudioInput','VideoInput','ClipboardRedirection','PrinterRedirection') {
    Assert-Lab ($config.$key -ceq 'Disable') $key
}
$maps=$config.MappedFolders.MappedFolder
Assert-Lab ($maps.Count -eq 2 -and $maps[0].HostFolder -ceq 'D:\A & B\input' -and $maps[0].ReadOnly -ceq 'true') 'input'
Assert-Lab ($maps[1].HostFolder -ceq 'D:\A & B\output' -and $maps[1].ReadOnly -ceq 'false') 'output'
Assert-Lab ($config.MemoryInMB -eq '2048' -and $config.LogonCommand.Command -ceq 'C:\LabInput\SandboxGuest.exe') 'config'

$id=[guid]::NewGuid()
$mine=@{Id=$id.ToString('D')}
$other=@{Id=[guid]::NewGuid().ToString('D')}
Assert-Lab (Test-LabOwner @($mine) $id) 'owner'
Assert-Lab (!(Test-LabOwner @() $id)) 'absent'
Assert-Lab (!(Test-LabOwner @($mine,$other) $id)) 'ambiguous'
Assert-Lab (!(Test-LabOwner @($other) $id)) 'foreign'
$script:stops=0
$script:list=@($other)
function Invoke-Wsb($Arguments,$Timeout) {
    if ($Arguments[0] -eq 'list') {return @{WindowsSandboxEnvironments=$script:list}}
    if (($Arguments -join ' ') -cne "stop --id $($mine.Id)") {throw 'Unexpected command'}
    $script:stops++
    $script:list=@()
}
Assert-Refused { Stop-LabInstance $id $null } 'identity changed'
Assert-Lab ($script:stops -eq 0) 'foreign instance stopped'
$script:list=@($mine)
Stop-LabInstance $id $null
Stop-LabInstance $id $null
Assert-Lab ($script:stops -eq 1) 'single stop'
$script:list=@($mine)
Assert-Refused { Stop-LabInstance $id $null -Verify { $script:list=@($other) } } 'identity changed before stop'
Assert-Lab ($script:stops -eq 1) 'changed instance during stop intent'
$script:reads=0
function Invoke-Wsb($Arguments,$Timeout){
    if($Arguments[0] -ne 'list'){throw 'Unexpected write command.'}
    if(++$script:reads -eq 1){throw [OperationCanceledException]::new('Server was restarting.')}
    @{WindowsSandboxEnvironments=$script:list}
}
Assert-Lab ((Test-LabOwner @(Get-LabInstances) ([guid]$other.Id)) -and $script:reads -eq 2) 'read-only retry'
$script:list=@(@{Id=''})
Assert-Refused { Get-LabInstances } 'Unexpected'
$good=@{admin=$false;integrity='S-1-16-8192';session=1;desktop='Default';restricted=$true;offline=$true}
Confirm-LabReady $good
foreach($key in $good.Keys) {
    $bad=$good.Clone()
    $bad.Remove($key)
    Assert-Refused { Confirm-LabReady $bad } 'preflight'
}

function Test-RecoveryLedger([string]$root,[guid]$LabId) {
    $caller=@{UserSid='test';Session=2}
    $state=@{schema=1;backend='sandbox';lab=$LabId.ToString('N');ownerSid='test';console=2
        epochMs=[Environment]::TickCount64;snapshot='d'*64;jobs=@(('a'*32),('b'*32));results=@()}
    Save-LabCheckpoint
    $state=Read-LabRecord checkpoint
    Confirm-LabProgress
    $caller.Session=3
    Assert-Refused { Read-LabRecord checkpoint } 'owner or session'
    $caller.Session=2
    $caller.UserSid='other'
    Assert-Refused { Read-LabRecord checkpoint } 'owner or session'
    $caller.UserSid='test'
    $state.jobs[1]=$state.jobs[0]
    Assert-Refused { Confirm-LabProgress } 'sequence'
    $state.jobs[1]='b'*32
    $state.inFlight=@{id=$state.jobs[1]}
    Assert-Refused { Confirm-LabProgress } 'pending dispatch'
    $inputRoot=[IO.Directory]::CreateDirectory("$root\staged").FullName
    $outputRoot=[IO.Directory]::CreateDirectory("$root\reports").FullName
    $gate="$inputRoot\gate.txt"
    [IO.File]::WriteAllText($gate,'pending')
    $state.inFlight=@{id=$state.jobs[0]}
    Save-LabCheckpoint
    # A crash between durable intent and publishing the gate must not repeat the write.
    Assert-Refused { Confirm-LabGate } 'Uncertain dispatch'
    Assert-Lab ([IO.File]::ReadAllText($gate) -ceq 'pending') 'gate was replayed'
    [IO.File]::WriteAllText($gate,$state.jobs[0])
    Confirm-LabGate
    $state.inFlight=$null
    Assert-Refused { Confirm-LabGate } 'Unexpected guest gate'
    $state.results=@(@{id=$state.jobs[0]})
    Confirm-LabGate
    [IO.File]::WriteAllText("$outputRoot\$($state.jobs[1]).accepted.json",'{}')
    Assert-Refused { Confirm-LabGate } 'Unrecorded guest dispatch'
    $script:list=@(@{Id=$LabId.ToString('D')})
    $state.guest=@{boot='c'*32;session=1}
    $display=[pscustomobject]@{}
    $display|Add-Member ScriptMethod Visible {return $true}
    $null=New-Item -ItemType File -Path "$inputRoot\challenge.txt"
    function Read-LabFile($Path){@{challenge='old';boot=$state.guest.boot;session=1}}
    Assert-Refused { Stop-LabInstance $LabId $display -Verify {Confirm-LabProof} } 'Wrong guest'
    function Read-LabFile($Path){@{challenge=[IO.File]::ReadAllText("$inputRoot\challenge.txt");boot='other';session=1}}
    Assert-Refused { Stop-LabInstance $LabId $display -Verify {Confirm-LabProof} } 'Wrong guest'
    Assert-Lab ($script:stops -eq 1) 'stop on stale proof'
    $script:list=@()
    Assert-Refused { Confirm-LabProof } 'Lost sandbox'
    Assert-Refused { [SandboxLab.PrivateDisplay]::Reopen('unknown',$LabId,1,1,'Default') } 'expected'
}

Add-Type -LiteralPath "$source\sandbox\PrivateDisplay.cs"
$InstallRoot=[IO.Directory]::CreateTempSubdirectory('background-offline-').FullName
function Get-RdpConfiguration {@{stateRoot="$InstallRoot\state"}}
$null=[IO.Directory]::CreateDirectory("$InstallRoot\state")
$root=Initialize-LabRoot (Get-LabBase $InstallRoot) $id
$base=Split-Path $root -Parent
$inputRoot=Join-Path $root 'input'
try {
    Assert-Refused { Initialize-LabRoot $base $id } 'exist'
    Assert-Refused { Initialize-LabRoot $InstallRoot $id } 'Unexpected lab root'
    $null=New-Item -ItemType Directory -Path $inputRoot
    Test-RecoveryLedger $inputRoot $id
    # The diagnostic reader may inspect a live JSONL file shared by the guest.
    $traceId=$id.ToString('N')
    $labDir=Join-Path $inputRoot $traceId
    $null=[IO.Directory]::CreateDirectory("$labDir\output")
    $ready=@{lab=$traceId;backend='sandbox';guest=@{boot=('d'*32)};jobs=@($traceId)}
    [IO.File]::WriteAllText("$labDir\ready.json",($ready|ConvertTo-Json -Depth 4))
    $event=@{id=$traceId;boot=$ready.guest.boot;phase='running';traceMs=250;ms=100;processName='fixture.exe'
        utc=[datetime]::UtcNow.ToString('o');uptimeMs=8000;maxGapMs=12;own=$true;pid=12;rootPid=12
        windowClass='Fixture';windowSeq=1}
    $writer=[IO.File]::Open("$labDir\output\foreground.jsonl",'CreateNew','Write','Read')
    try{
        $writer.Write([Text.Encoding]::UTF8.GetBytes(($event|ConvertTo-Json -Compress)+[char]10+'{'))
        $writer.Flush()
        $events=@(& "$fixtures\Read-Foreground.ps1" -Directory $labDir -WarningAction SilentlyContinue)
        Assert-Lab ($events.Count -eq 1 -and $events[0].step -eq 1 -and $events[0].traceMs -eq 250) 'live guest event prefix'
        $writer.Write([Text.Encoding]::UTF8.GetBytes('"traceMs":251,"boot":"other"}'+[char]10))
        $writer.Flush()
        Assert-Refused { & "$fixtures\Read-Foreground.ps1" -Directory $labDir } 'identity or trace order'
    }finally{$writer.Dispose()}
    $report=Join-Path $inputRoot 'report.json'
    [IO.File]::WriteAllText($report,'{"exitCode":0}')
    Assert-Lab ($null -eq (Read-LabFile $report)) 'partial receipt'
    [IO.File]::AppendAllText($report,[Environment]::NewLine)
    Assert-Lab ((Read-LabFile $report).exitCode -eq 0) 'closed receipt'
    [IO.File]::WriteAllText($report,('x'*16385))
    Assert-Refused { Read-LabFile $report } 'Unexpected guest report'
    $src=Join-Path $inputRoot 'source'
    $null=& "$fixtures\New-ManualCheck.ps1" -Destination $src
    $null=[IO.Directory]::CreateDirectory("$src\resources\empty")
    [IO.File]::WriteAllText("$src\resources\label.txt",'before')
    Add-Type -LiteralPath "$source\worker\JobProcess.cs"
    $suite=@{SnapshotRoot=$src;Snapshot=(Get-RdpSnapshotId $src);Executable="$src\ManualCheck.exe";
        WorkingDirectory=$src;Arguments=@();Environment=@{};HighLoadApps=@();TimeoutSeconds=300;RequiresInteraction=$true}
    $ids=@($id.ToString('N'))
    Assert-Refused { Initialize-LabInput $suite $ids $inputRoot } 'unattended'
    $suite.RequiresInteraction=$false
    $suite.RequiresAdministrator=$true
    Assert-Refused { Initialize-LabInput $suite $ids $inputRoot } 'unattended'
    $suite.RequiresAdministrator=$false
    $inputRoot=[IO.Directory]::CreateDirectory("$inputRoot\pack").FullName
    $state=@{epochMs=[Environment]::TickCount64}
    $timing=[ordered]@{prepared=0}
    $null=Initialize-LabInput $suite $ids $inputRoot -Timing $timing
    Assert-Lab ($timing.Contains('copied') -and $timing.runtime -ge $timing.copied) 'copy and runtime milestones'
    $plan=Get-Content "$inputRoot\plan.json" -Raw|ConvertFrom-Json
    Assert-Lab ($plan.timeout -eq 180 -and $plan.executable -ceq 'C:\LabInput\suite\ManualCheck.exe') 'staged plan'
    # Exercise just the file copier from the actual guest build in this fixture.
    # Never invoke Main, the token helper or the suite on the host.
    $assembly=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes("$inputRoot\SandboxGuest.exe"))
    $files=$assembly.GetType('GuestFiles',$true)
    $parent=Join-Path $src 'guest'
    $initial=$files::Prepare($inputRoot,$parent,$false)
    Assert-Lab ((Get-RdpSnapshotId "$($initial)suite") -ceq $suite.Snapshot) 'initial tree includes empty directories'
    Assert-Refused {$files::Prepare($inputRoot,$parent,$false)} 'Reused work directory'
    [IO.File]::WriteAllText("$($initial)suite\resources\label.txt",'changed by first job')
    $second=$files::Prepare($inputRoot,$parent,$true)
    $third=$files::Prepare($inputRoot,$parent,$true)
    Assert-Lab ($second -ine $third -and $initial -ine $second -and $initial -ine $third) 'independent work paths'
    foreach($next in $second,$third){
        Assert-Lab ([IO.Directory]::GetParent($next.TrimEnd('\')).FullName -ieq $parent -and
            (Get-RdpSnapshotId "$($next)suite") -ceq $suite.Snapshot) 'untouched siblings on reuse'
    }
    foreach($signal in 'gate','challenge'){[IO.File]::WriteAllText("$inputRoot\$signal.txt",'pending')}
    $stamp=Get-LabInputStamp $suite.Snapshot
    Assert-Lab ($stamp -ceq (@($suite.Snapshot,(Get-RdpFileDigest "$inputRoot\SandboxGuest.exe"),
        (Get-RdpFileDigest "$inputRoot\plan.json"),'none') -join '/')) 'verified stamp keeps the recovery format'
    Assert-Refused { Get-LabInputStamp ('0'*64) } 'snapshot changed'
    [IO.File]::WriteAllText("$inputRoot\suite\resources\label.txt",'changed')
    Assert-Refused { Get-LabInputStamp $suite.Snapshot } 'snapshot changed'
    [IO.File]::WriteAllText("$inputRoot\suite\resources\label.txt",'before')
    [IO.Directory]::Delete("$inputRoot\suite\resources\empty",$false)
    Assert-Refused { Get-LabInputStamp $suite.Snapshot } 'snapshot changed'
    # The actual cleanup must surface a locked input. Release the handle
    # before the fixture's final cleanup of this private temporary tree.
    $gatePath="$root\input\gate.txt"
    [IO.File]::WriteAllText($gatePath,'pending')
    $reader=[IO.File]::OpenRead($gatePath)
    try{
        $refused=$false
        try{Remove-LabInput $base $id}catch{$refused=$true}
        Assert-Lab ($refused -and [IO.File]::Exists($gatePath)) 'locked gate prevented removal'
    }finally{$reader.Dispose()}
} finally {
    Remove-LabInput $base $id
    [IO.Directory]::Delete($root,$false)
    [IO.Directory]::Delete($base,$false)
    [IO.Directory]::Delete("$InstallRoot\state",$false)
    [IO.Directory]::Delete($InstallRoot,$false)
}
"PASS: $script:checks offline checks"
