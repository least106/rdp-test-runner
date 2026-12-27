#requires -Version 7.6
# Called only in FrameRai's session-checked worker. Bind the manifest to the
# current job without publishing a new project-wide active configuration.
param(
    [Parameter(Mandatory)][string]$TestRoot,
    [Parameter(Mandatory)][string]$JobId,
    [Parameter(Mandatory)]$Request
)
$ErrorActionPreference='Stop'

function Assert-ComparisonPath([string]$Path) {
    if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Comparison paths must not be links.'
    }
}

function Read-ComparisonFile([string]$Path,[string]$Digest) {
    Assert-ComparisonPath $Path
    $bytes=[IO.File]::ReadAllBytes($Path)
    if ($Digest -cnotmatch '\A[A-F0-9]{64}\z' -or [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)) -cne $Digest) {
        throw 'Comparison file hash mismatch.'
    }
    $record=[Text.UTF8Encoding]::new($false,$true).GetString($bytes).TrimStart([char]0xfeff) |
        ConvertFrom-Json -AsHashtable -DateKind String -NoEnumerate
    if ($record -isnot [Collections.IDictionary]) { throw 'Invalid comparison JSON.' }
    [pscustomobject]@{bytes=$bytes;data=$record}
}

foreach ($key in 'id','groupId','groupSnapshot') {
    if ($Request.$key -isnot [string] -or $Request.$key -cnotmatch '\A[a-f0-9]{32}\z' -or $Request.$key -ceq ('0'*32)) {
        throw "Invalid comparison field: $key"
    }
}
if ($Request.id -cne $JobId -or $Request.id -ceq $Request.groupId -or $Request.mode -cne 'ReimportMonitor' -or
    $Request.groupManifestHash -isnot [string] -or $Request.groupRole -isnot [string] -or
    $Request.groupRole -cnotin 'prebuilt','ondemand' -or !$Request.sequence) {
    throw 'Invalid comparison request.'
}
# The legacy worker's ConvertFrom-Json may materialize an ISO value as DateTime.
$deadline=$Request.groupDeadlineUtc
if ($deadline -is [string] -and $deadline -cmatch '\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,7})?(?:Z|\+00:00)\z') {
    $deadline=[DateTimeOffset]::Parse($deadline,[Globalization.CultureInfo]::InvariantCulture)
} elseif ($deadline -is [datetime] -and $deadline.Kind -ne 'Unspecified') {
    $deadline=[DateTimeOffset]$deadline
} else { throw 'Invalid group deadline.' }
if ($deadline -le [DateTimeOffset]::UtcNow) { throw 'Group budget expired before snapshot binding.' }

$root=[IO.Path]::GetFullPath($TestRoot)
$base="$root\.deps\reimport-monitor-snapshots"
$dir="$base\$($Request.groupSnapshot)"
$job="$root\.jobs\$JobId"
foreach ($path in $root,"$root\.deps",$base,$dir,"$dir\fixture","$root\.jobs",$job) { Assert-ComparisonPath $path }
$manifest=Read-ComparisonFile "$dir\snapshot.json" $Request.groupManifestHash
if ($manifest.data.snapshot -isnot [string] -or $manifest.data.snapshot -ine $dir -or
    $manifest.data.files -isnot [Collections.IDictionary] -or $manifest.data.files['fixture/real.json'] -isnot [string]) {
    throw 'Snapshot is not bound to the selected directory and real fixture.'
}
$plan=(Read-ComparisonFile "$dir\fixture\real.json" $manifest.data.files['fixture/real.json']).data
if (($plan.Contains('prepareScale') -and $plan.prepareScale -isnot [bool]) -or
    [bool]$plan.prepareScale -ne ($Request.groupRole -ceq 'prebuilt') -or
    $plan.queueStall -or $plan.fixedZoom -or !$plan.helper -or !$plan.reuse -or !$plan.fast -or !$plan.pressure) {
    throw 'Unexpected dynamic scaling comparison variant.'
}

# CreateNew also rejects stale or replayed job-local configurations.
$destination="$job\.deps"
if ([IO.Path]::Exists($destination)) { throw 'Comparison directory already exists.' }
[void][IO.Directory]::CreateDirectory($destination)
Assert-ComparisonPath $destination
$file=[IO.File]::Open("$destination\reimport-monitor.json",'CreateNew','Write','None')
try { $file.Write($manifest.bytes,0,$manifest.bytes.Length) } finally { $file.Dispose() }
if ($deadline -le [DateTimeOffset]::UtcNow) { throw 'Group budget expired while binding the snapshot.' }
