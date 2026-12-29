#requires -Version 7.6
# Read-only guest evidence. traceMs is monotonic from deployment, ms is relative to
# job creation. Neither clock starts at the first Qt log line or the host's launch.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Directory)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest

function Get-TraceItem([string]$Path,[switch]$Folder,[long]$Limit=16KB) {
    $item=Get-Item -LiteralPath $Path -Force
    if($item.PSProvider.Name -ne 'FileSystem' -or $item.PSIsContainer -ne $Folder.IsPresent -or
       ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or (!$Folder -and $item.Length -gt $Limit)){
        throw "Unexpected trace item $Path"
    }
    $item.FullName
}
function Read-TraceJson([string]$Path) {
    [IO.File]::ReadAllText((Get-TraceItem $Path)) | ConvertFrom-Json -AsHashtable -DateKind String -Depth 8
}
$root=Get-TraceItem $Directory -Folder
$output=Get-TraceItem "$root\output" -Folder
$lab=Read-TraceJson "$root\ready.json"
if($lab.backend -cne 'sandbox' -or $lab.lab -cne [IO.Path]::GetFileName($root) -or
   $lab.guest.boot -cnotmatch '\A[0-9a-f]{32}\z' -or $lab.jobs -isnot [array] -or $lab.jobs.Count -notin 1..10){
    throw 'Unrecognized sandbox lab.'
}
$steps=@{}
foreach($id in $lab.jobs){
    if($id -cnotmatch '\A[0-9a-f]{32}\z' -or $steps.ContainsKey($id)){throw 'Invalid job ID.'}
    $steps[$id]=$steps.Count+1
}
$timeline="$output\foreground.jsonl"
if(Test-Path -LiteralPath $timeline){
    $path=Get-TraceItem $timeline -Limit 2MB
    # The guest keeps a writer open. Read only the prefix present at open,
    # allowing more events to arrive without holding up the application.
    $stream=[IO.File]::Open($path,'Open','Read','ReadWrite')
    try{
        $length=$stream.Length
        if($length -gt 2MB){throw 'Guest trace exceeds size limit.'}
        $bytes=[byte[]]::new($length)
        $stream.ReadExactly($bytes,0,$bytes.Length)
        $text=[Text.Encoding]::UTF8.GetString($bytes)
    }finally{$stream.Dispose()}
    # A live or interrupted guest can leave the last line incomplete.
    if(!$text.EndsWith([char]10)){
        Write-Warning 'Ignoring an incomplete guest trace line.'
        $text=$text.Substring(0,$text.LastIndexOf([char]10)+1)
    }
    $last=-1
    $count=0
    foreach($line in $text.Split([char]10,[StringSplitOptions]::RemoveEmptyEntries)){
        $row=ConvertFrom-Json -InputObject $line -DateKind String -AsHashtable -Depth 3
        if(++$count -gt 1025 -or $row.boot -cne $lab.guest.boot -or $row.traceMs -lt $last){
            throw 'Guest identity or trace order mismatch.'
        }
        if($row['truncated']){Write-Warning 'Guest trace reached its event limit.';return}
        $last=$row.traceMs
        $id=[string]$row.id
        if($row.phase -cnotin 'deploy','waiting','running','finished','between' -or
           ($row.phase -ceq 'deploy' ? $id.Length -ne 0 : !$steps.ContainsKey($id))){
            throw 'Guest event outside this plan.'
        }
        [pscustomobject]@{step=$steps[$id]; phase=$row.phase; traceMs=$last; uptimeMs=$row.uptimeMs; utc=$row.utc
            ms=$row.ms; maxGapMs=$row.maxGapMs; own=$row.own; pid=$row.pid; processName=$row.processName
            windowClass=$row.windowClass; windowSeq=$row.windowSeq; rootPid=$row.rootPid; id=$row.id}
    }
    if(!$count){throw 'No complete guest events.'}
    return
}

# Old traces have no inter-job clock, and may not include window classes.
foreach($id in $lab.jobs){
    $report=Read-TraceJson "$output\$id.foreground.json"
    $start=Read-TraceJson "$output\$id.started.json"
    if($report.id -cne $id -or $start.id -cne $id -or $start.session -ne $lab.guest.session -or
       $report.changes -isnot [array] -or $report.changes.Count -gt 96){throw 'Mismatched legacy trace.'}
    if($report['truncated']){Write-Warning "Incomplete trace for $id"}
    foreach($row in $report.changes){
        [pscustomobject]@{step=$steps[$id]; phase='legacy'; traceMs=$null; uptimeMs=$null; utc=$null
            ms=$row.ms; maxGapMs=$null; own=$row.own; pid=$row['pid']; processName=$row['processName']
            windowClass=$row['windowClass']; windowSeq=$row['windowSeq']; rootPid=$start.pid; id=$id}
    }
}
