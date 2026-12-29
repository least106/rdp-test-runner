#requires -Version 7.6
# Offline report. Join the host samples by UTC, never by a phase name or a reused PID.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][string]$MeterDirectory,
    [Parameter(Mandatory)][ValidateCount(1,256)][string[]]$LabId,
    [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{64}\z')][string]$Snapshot,
    [Parameter(Mandatory)][ValidateRange(1,10)][int]$Repeat
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
function Get-LocalEvidence([string]$Path,[switch]$Folder) {
    $item=Get-Item -LiteralPath $Path -Force
    if($item.PSProvider.Name -ne 'FileSystem' -or $item.PSIsContainer -ne $Folder.IsPresent -or
       $item.Attributes -band [IO.FileAttributes]::ReparsePoint -or
       (!$Folder -and (!$item.Length -or $item.Length -gt 16MB))){throw 'Invalid rotation evidence.'}
    $item.FullName
}
function Read-Utc([string]$Text){
    if(!$Text.EndsWith('Z')){throw 'Expected UTC evidence.'}
    [datetimeoffset]::Parse($Text,[cultureinfo]::InvariantCulture)
}
$root=Get-LocalEvidence $Directory -Folder
$meter=Get-LocalEvidence $MeterDirectory -Folder
$guests=[Collections.Generic.HashSet[string]]::new()
$jobs=[Collections.Generic.HashSet[string]]::new()
$previous=$null
$first=$null
$rows=@(foreach($id in $LabId){
    if($id -cnotmatch '\A[0-9a-f]{32}\z'){throw 'Invalid rotation ID.'}
    $path=Get-LocalEvidence "$root\$id" -Folder
    $record=[IO.File]::ReadAllText((Get-LocalEvidence "$path\result.json"))|ConvertFrom-Json -DateKind String -Depth 12
    $start=Read-Utc $record.started
    $end=Read-Utc $record.finished
    if(!$first){$first=$record}
    if($record.schema -ne 1 -or $record.lab -cne $id -or $record.backend -cne 'sandbox' -or
       !$record.project -or !$record.suite -or $record.project -cne $first.project -or $record.suite -cne $first.suite -or
       $record.state -cne 'completed' -or $record.phase -cne 'finished' -or $record.snapshot -cne $Snapshot -or
       $record.memoryMiB -ne 2048 -or $record.jobs.Count -ne $Repeat -or $record.results.Count -ne $Repeat -or
       $end -le $start -or ($previous -and $previous -gt $start) -or $record.beforeStopMs -lt $record.readyMs -or
       $record.elapsedMs -lt $record.beforeStopMs -or $record.guest.boot -cnotmatch '\A[a-f0-9]{32}\z' -or
       !$guests.Add($record.guest.boot) -or (Test-Path -LiteralPath "$path\input") -or
       [IO.File]::ReadAllText((Get-LocalEvidence "$path\handoff.done")) -cne $id){throw "Unverified rotation $id."}
    foreach($flag in 'queueMember','stopVerified','inputRemoved'){
        if(![object]::Equals($record.$flag,$true)){throw "Missing $flag on $id."}
    }
    for($i=0;$i -lt $Repeat;$i++){
        $job=$record.jobs[$i]
        $part=$record.results[$i]
        if($job -cnotmatch '\A[0-9a-f]{32}\z' -or !$jobs.Add($job) -or $job -cne $part.id -or
           $job -cne $part.guest.id -or $part.guest.exitCode -ne 0 -or ![object]::Equals($part.guest.active,$true) -or
           ![object]::Equals($part.guest.offline,$true) -or ![object]::Equals($part.guest.timedOut,$false)){
            throw "Duplicate or invalid job in $id."
        }
    }
    $previous=$end
    [ordered]@{lab=$id;start=$start;end=$end;readyMs=$record.readyMs;releaseMs=$record.elapsedMs-$record.beforeStopMs
        elapsedMs=$record.elapsedMs;samples=0;viewerSamples=0;drainSamples=0;firstEmptyMs=$null
        drainViewerCount=$null;drainVmmemCount=$null;drainWatcherCount=$null;drainServerCount=$null}
})
$columns=foreach($group in 'viewer','watcher','vmmem','server'){
    foreach($field in 'Count','Handles','MiB','PrivateMiB'){$group+$field}
}
$cursor=0
$last=$null
$csv=Get-LocalEvidence "$meter\meter.csv"
Import-Csv -LiteralPath $csv | ForEach-Object {
    $time=Read-Utc $_.utc
    if($last -and $time -le $last){throw 'Unordered host samples.'}
    $last=$time
    while($cursor -lt $rows.Count -and $time -gt $rows[$cursor].end){$cursor++}
    if($cursor -lt $rows.Count -and $time -ge $rows[$cursor].start){
        $row=$rows[$cursor]
        $row.samples++
        $prefix=''
        $fields=$columns
    }elseif($cursor -gt 0){
        # Allow the server to drain. Stop at the next rotation even if the
        # full observation window isn't available. Blank means unmeasured.
        $row=$rows[$cursor-1]
        $gap=($time-$row.end).TotalSeconds
        if($gap -gt 30){return}
        if($null -eq $row.firstEmptyMs -and $_.viewerCount -ceq '0' -and $_.watcherCount -ceq '0' -and
           $_.serverCount -ceq '0' -and $_.vmmemCount -ceq '0'){
            $row.firstEmptyMs=[long][math]::Round($gap*1000)
        }
        if($gap -lt 15){return}
        $row.drainSamples++
        $prefix='drain'
        $fields='ViewerCount','VmmemCount','WatcherCount','ServerCount'
    }else{return}
    foreach($column in $fields){
        $value=0.0
        if(![double]::TryParse($_.$column,[Globalization.NumberStyles]::Float,[cultureinfo]::InvariantCulture,[ref]$value) -or
            ![double]::IsFinite($value) -or $value -lt 0){throw "Invalid $column."}
        if(!$prefix -and $column -eq 'viewerCount' -and $value -gt 0){$row.viewerSamples++}
        $key=$prefix+$column
        $row[$key]=[math]::Max([double]$row[$key],$value)
    }
}
foreach($row in $rows){
    if(!$row.viewerSamples){throw "Missing live viewer samples for $($row.lab)."}
}
foreach($row in $rows){[pscustomobject]$row}
