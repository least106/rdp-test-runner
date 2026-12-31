#requires -Version 7.6
# Real host file moves, sharing conflicts, gate and checkpoint. No VM, queue or display.
$ErrorActionPreference='Stop'
$source=[IO.Path]::GetFullPath("$PSScriptRoot\..\..\src\sandbox")
. "$source\Sandbox.ps1"
. "$source\Recovery.ps1"
# Import only the job loop and collector, never the controller entry point.
$errors=$null
$ast=[Management.Automation.Language.Parser]::ParseFile("$source\Invoke-SandboxLab.ps1",[ref]$null,[ref]$errors)
if($errors.Count){throw $errors[0]}
foreach($fn in $ast.EndBlock.Statements){
    if($fn -is [Management.Automation.Language.FunctionDefinitionAst] -and $fn.Name -cin 'Invoke-LabJobs','Move-LabExchangeItem'){
        . ([scriptblock]::Create($fn.Extent.Text))
    }
}
function Assert-LabApproval {}
function Assert-LabRegistration {}
function New-Key {[guid]::NewGuid().ToString('N')}
function Test-Collection([int]$Slot,[string]$Case,[string]$Suffix='accepted'){
    $root=[IO.Directory]::CreateDirectory("$temp\$(New-Key)").FullName
    $inputRoot=[IO.Directory]::CreateDirectory("$root\input").FullName
    $outputRoot=[IO.Directory]::CreateDirectory("$root\exchange").FullName
    $bound=@{TimeoutSeconds=120;Artifacts=@('report.json')}
    $display=[pscustomobject]@{}
    $display|Add-Member ScriptMethod Visible {return $true}
    $id=New-Key
    $boot=New-Key
    $state=@{guest=@{boot=$boot;session=1};epochMs=[Environment]::TickCount64-100;reuse=@{members=@()};jobs=@($id);results=@()}
    $work=$state
    $workRoot=$root
    $prior='pending'
    if($Slot -gt 1){
        $state.jobs=@(New-Key)
        $state.results=@(@{id=$state.jobs[0]})
        $state.state='completed'
        $prior=$state.jobs[0]
        if($Slot -eq 3){
            $prior=New-Key
            $state.reuse.members+=@(@{state='completed';jobs=@($prior);results=@(@{id=$prior})})
        }
        $work=@{id=New-Key;previous=$prior;state='running';jobs=@($id);results=@();startMs=1}
        $state.reuse.members+=@($work)
        $workRoot=[IO.Directory]::CreateDirectory("$temp\$($work.id)").FullName
    }
    [IO.File]::WriteAllText("$inputRoot\gate.txt",$prior)
    $null=[IO.Directory]::CreateDirectory("$outputRoot\$id")
    [IO.File]::WriteAllText("$outputRoot\$id\report.json",'ok')
    $rc=if($Case -eq 'testFailure'){3}else{0}
    Write-LabRecord "$id.accepted" @{id=$id;session=1;boot=$boot} -Directory $outputRoot
    Write-LabRecord "$id.started" @{id=$id;session=1;pid=42;started='t'} -Directory $outputRoot
    Write-LabRecord "$id.result" @{id=$id;session=1;pid=42;started='t';exitCode=$rc;offline=$true;active=$true;timedOut=$false} -Directory $outputRoot
    $name="$id.$Suffix.json"
    $out="$workRoot\output"
    if($Case -eq 'collision'){
        $null=[IO.Directory]::CreateDirectory($out)
        [IO.File]::WriteAllText("$out\$name",'original')
    }
    $clock=@{ms=0}
    $sharing=[IO.FileShare]::Read
    if($Case -eq 'shared'){$sharing=$sharing -bor [IO.FileShare]::Delete}
    $reader=[IO.File]::Open("$outputRoot\$name",'Open','Read',$sharing)
    # Hold a real Windows read handle. Advance only the retry delay deterministically.
    function Start-Sleep($Milliseconds){
        if(!$clock.ms){
            # This is the durable checkpoint a replacement controller gets
            # when the first blocked rename is the final live operation.
            $pending=Get-Content "$root\checkpoint.json" -Raw|ConvertFrom-Json
            $checkpoint=if($Slot -eq 1){$pending}else{$pending.reuse.members[-1]}
            $reason=if($rc){"Guest test failed ($rc)."}else{'receiptCollectionFailed'}
            $clock.valid=$checkpoint.state -ceq 'failed' -and $checkpoint.reason -ceq $reason -and
                !$checkpoint.inFlight -and $checkpoint.results.Count -eq 1 -and
                $checkpoint.results[0].guest.exitCode -eq $rc -and ($Slot -eq 1 -or $checkpoint.endMs)
        }
        $clock.ms+=$Milliseconds
        if($clock.ms -gt 1800){throw 'Excessive collection wait.'}
        if($Case -eq 'cancel'){[IO.File]::WriteAllText("$workRoot\cancel",'')}
        if($Case -eq 'brief' -and $clock.ms -ge 250){$reader.Dispose()}
    }
    $failure=$null
    try{Invoke-LabJobs -Work $work -WorkRoot $workRoot}
    catch{$failure=$_.Exception.GetBaseException().Message}
    finally{$reader.Dispose()}
    if([IO.File]::ReadAllText("$inputRoot\gate.txt") -cne $id -or $work.inFlight -or
       $work.results.Count -ne 1 -or $work.results[0].guest.exitCode -ne $rc -or
       [IO.File]::ReadAllText("$out\$id\report.json") -cne 'ok'){throw "Missing job outcome or artifacts. $failure"}
    if($clock.ms -and !$clock.valid){throw 'Receipt collection lost the guest outcome at the first blocked move.'}
    if($Case -in 'brief','shared'){
        if($failure -or $work.state -cne 'completed' -or ($Case -eq 'brief' -and $clock.ms -lt 250) -or
           ($Case -eq 'shared' -and $clock.ms) -or (Get-ChildItem $outputRoot -Force) -or
           @(Get-ChildItem "$out\$id.*.json").Count -ne 3){throw "Receipt move failed in slot $Slot. $failure"}
    }else{
        $expected=switch($Case){testFailure {'Guest test failed (3).'} cancel {'Cancelled by caller.'} default {'receiptCollectionFailed'}}
        $saved=Get-Content "$root\checkpoint.json" -Raw|ConvertFrom-Json
        $entry=if($Slot -eq 1){$saved}else{$saved.reuse.members[-1]}
        $outcome=if($Case -eq 'cancel'){'cancelled'}else{'failed'}
        if($failure -cne $expected -or $entry.reason -cne $expected -or $entry.inFlight -or
           $entry.state -cne $outcome -or $entry.collectionError.name -cne $name -or
           ($Case -eq 'exhausted' -and ($clock.ms -lt 250 -or ($entry.collectionError.hresult -band 0xffff) -ne 32)) -or
           $entry.results.Count -ne 1 -or $entry.results[0].guest.exitCode -ne $rc -or
           ($Slot -gt 1 -and ($saved.state -cne 'completed' -or !$entry.endMs)) -or
           ![IO.File]::Exists("$outputRoot\$name") -or $clock.ms -gt 1500){throw "Incorrect durable outcome for $Case. $failure"}
        if($Case -eq 'collision' -and ($clock.ms -or [IO.File]::ReadAllText("$out\$name") -cne 'original')){throw 'Retried or replaced existing destination.'}
    }
    "PASS receipt collection $Case slot $Slot $Suffix"
}
$temp=[IO.Directory]::CreateTempSubdirectory('sandbox-collection-').FullName
try{
    foreach($slot in 1..3){Test-Collection $slot brief}
    Test-Collection 3 brief result
    Test-Collection 2 shared
    Test-Collection 1 exhausted
    Test-Collection 3 exhausted result
    Test-Collection 2 testFailure
    Test-Collection 3 cancel
    Test-Collection 2 collision started
}finally{
    if([IO.Path]::GetDirectoryName($temp) -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
       [IO.Path]::GetFileName($temp) -like 'sandbox-collection-*'){Remove-Item -LiteralPath $temp -Recurse -Force}
}
