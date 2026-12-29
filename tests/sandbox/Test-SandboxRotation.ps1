#requires -Version 7.6
# Offline, synthetic receipts. No sandbox or native queue access.
$ErrorActionPreference='Stop'
$experiment=Join-Path $PSScriptRoot '..\..\prototypes\sandbox'
$root=[IO.Directory]::CreateTempSubdirectory('lab-rotation-')
function New-Key {[guid]::NewGuid().ToString('N')}
function Write-Run($Row){
    $folder=[IO.Directory]::CreateDirectory((Join-Path $root.FullName $Row.lab)).FullName
    [IO.File]::WriteAllText("$folder\result.json",($Row|ConvertTo-Json -Depth 8))
    [IO.File]::WriteAllText("$folder\handoff.done",$Row.lab)
}
function Check-Rejected($Reason){
    try{$null=& $reader @opts}catch{
        if($_.Exception.Message -notlike "*$Reason*"){throw}
        return
    }
    throw "Expected rejection: $Reason"
}
try{
    $reader="$experiment\fixtures\Read-Rotation.ps1"
    $time=[datetime]::UtcNow
    $runs=@(foreach($i in 0,1){
        $job=New-Key
        $row=@{schema=1;backend='sandbox';queueMember=$true;lab=New-Key;snapshot='c'*64;memoryMiB=2048;project='sample';suite='test'
            started=$time.AddSeconds(20*$i).ToString('o');finished=$time.AddSeconds(20*$i+10).ToString('o')
            state='completed';phase='finished';stopVerified=$true;inputRemoved=$true;guest=@{boot=New-Key}
            readyMs=3000;elapsedMs=10000;beforeStopMs=8000;jobs=@($job)
            results=@(@{id=$job;guest=@{id=$job;active=$true;offline=$true;timedOut=$false;exitCode=0}})}
        Write-Run $row
        $row
    })
    $samples=foreach($n in 2,5,15,26,46,50,65){
        $data=[ordered]@{utc=$time.AddSeconds($n).ToString('o')}
        foreach($group in 'viewer','watcher','vmmem','server'){
            $data[$group+'Count']=if($n -eq 46 -and $group -eq 'server'){2}elseif($n -in 46,50){0}else{1}
            $data[$group+'MiB']=2.5
            $data[$group+'PrivateMiB']=1.5
            $data[$group+'Handles']=if($n -eq 15){1000}else{$n}
        }
        [pscustomobject]$data
    }
    $csv=Join-Path $root.FullName 'meter.csv'
    . "$experiment\Export-LabMeter.ps1"
    $opts=@{Directory=$root.FullName;MeterDirectory=$root.FullName;LabId=$runs.lab;Snapshot='c'*64;Repeat=1}
    $culture=[cultureinfo]::CurrentCulture
    try{
        foreach($name in 'de-DE','fr-FR','zh-CN'){
            [cultureinfo]::CurrentCulture=[cultureinfo]::GetCultureInfo($name)
            [IO.File]::Delete($csv)
            Export-LabMeter $samples $csv
            $read=@(& $reader @opts)
            if($read[0].viewerPrivateMiB -ne 1.5 -or $read[1].vmmemMiB -ne 2.5){throw "Invalid units in $name"}
        }
    }finally{[cultureinfo]::CurrentCulture=$culture}
    [IO.File]::WriteAllText($csv,[IO.File]::ReadAllText($csv).Replace('"1.5"','"1,5"'))
    Check-Rejected 'Invalid viewerPrivateMiB'
    [IO.File]::Delete($csv)
    Export-LabMeter $samples $csv
    if($read.Count -ne 2 -or $read[0].viewerHandles -ne 5 -or $read[1].watcherHandles -ne 26 -or
       $read[0].samples -ne 2 -or $read[1].samples -ne 1 -or $read[1].vmmemPrivateMiB -ne 1.5){throw 'Wrong window.'}
    if($read[0].drainSamples -ne 0 -or $null -ne $read[0].drainVmmemCount -or $read[1].drainSamples -ne 2 -or
       $read[1].drainServerCount -ne 2 -or $read[1].drainVmmemCount -ne 0){throw 'Missing samples were treated as idle.'}
    if($null -ne $read[0].firstEmptyMs -or $read[1].firstEmptyMs -ne 20000){throw 'Wrong drain timing.'}
    $runs[1].guest.boot=$runs[0].guest.boot
    Write-Run $runs[1]
    Check-Rejected 'Unverified rotation'
    $runs[1].guest.boot=New-Key
    $runs[1].inputRemoved=$false
    Write-Run $runs[1]
    Check-Rejected 'inputRemoved'
    $runs[1].inputRemoved=$true
    Write-Run $runs[1]
    [IO.File]::Delete($csv)
    Export-LabMeter $samples[0..2] $csv
    Check-Rejected 'Missing live viewer'
    $runs[1].results=$runs[0].results
    $runs[1].jobs=$runs[0].jobs
    Write-Run $runs[1]
    Check-Rejected 'Duplicate or invalid job'
    'PASS rotation windows, release evidence, duplicate guests and jobs, missing live samples'
}finally{
    if($root.Parent.FullName -eq [IO.Path]::GetTempPath().TrimEnd('\') -and $root.Name.StartsWith('lab-rotation-')){
        $root.Delete($true)
    }
}
