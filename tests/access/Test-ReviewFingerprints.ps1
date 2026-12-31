# File-only fixtures. No task, login, process launch, UAC or user programs.
$ErrorActionPreference='Stop'
$source=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$source\Common.ps1"
. "$source\Session.ps1"
Initialize-IsolatedTestSessionApi
function Require($ok,$message) { if (!$ok) { throw $message } }
function Expect-Rejection([scriptblock]$operation,[string]$why) {
    try { $null=& $operation } catch { return }
    throw "Expected rejection for $why"
}

$base=[IO.Path]::GetTempPath().TrimEnd('\')
$leaf='rdp-fingerprint-'+[guid]::NewGuid().ToString('N')
$lab=Join-Path $base $leaf
[void][IO.Directory]::CreateDirectory($lab)
try {
    $suite=[pscustomobject]@{RequiresInteraction=$true;RegistrationId='lab';RequiresAdministrator=$false}
    $first=Join-Path $lab 'One.exe'
    $second=Join-Path $lab 'Two.exe'
    $last=Join-Path $lab 'Tail.exe'
    $paths="$first|$second|$last"
    # Synthetic files of varying lengths and distinct final bytes, including
    # a read boundary and a partial final block. Never execute these files.
    foreach ($size in 0,1,131071,131072,131073,400009) {
        $bytes=[byte[]]::new($size)
        if ($size) { $bytes[$size-1]=17 }
        [IO.File]::WriteAllBytes($first,$bytes)
        $r=@{}
        $actual=@(New-RdpRunTargets $first $r)
        Require ($actual.Count -eq 1 -and $actual[0].sha256 -ceq (Get-FileHash -LiteralPath $first).Hash -and
            !$r.targetTiming.parallel -and $r.targetTiming.files.Count -eq 1 -and
            $r.targetTiming.files[0].bytes -eq $size) "Partial read $size"
    }
    'PASS empty, boundary and partial file reads have the original full digest'
    $n=0
    foreach ($path in $first,$second,$last) {
        $stream=[IO.File]::Open($path,'Create','Write','None')
        try {
            $n++
            # WriteByte adds the final byte. Exercise an exact block boundary
            # followed by a stream with a one-byte tail.
            $stream.Position=@((32MB-1),(32MB+512KB),415)[$n-1]
            $stream.WriteByte($n)
        } finally { $stream.Dispose() }
    }
    $plan=[pscustomobject]@{registration='lab';image=$null;targets=@(New-RdpRunTargets $paths)}
    $receipt=@{}
    Assert-RdpRunTargets $suite $plan $receipt
    $detail=$receipt.targetTiming
    Require ($detail.files.Count -eq 3 -and $detail.parallel -eq ([Environment]::ProcessorCount -ge 4)) 'Concurrency threshold'
    foreach ($i in 0..2) {
        $stats=$detail.files[$i]
        Require ($stats.bytes -eq (Get-Item -LiteralPath $plan.targets[$i].path).Length -and
            $stats.wallMs -ge 0 -and $stats.readMs -ge 0 -and $stats.hashMs -ge 0 -and
            $stats.pathMs -ge 0 -and $stats.versionMs -ge 0 -and $stats.openMs -ge 0 -and
            $stats.wallMs+0.01 -ge ($stats.readMs+$stats.hashMs)) 'Incomplete file accounting'
    }
    Require (($detail.files.reads -join ',') -ceq '64,66,1') 'Unexpected batch read count or changed output order'
    foreach ($stats in $detail.files) {
        Require ($stats.maxReadMs -le $stats.readMs -and $stats.maxHashMs -le $stats.hashMs -and
            $stats.slowReads -le ($stats.reads+1) -and $stats.slowHashes -le $stats.reads) 'Invalid long call counters'
    }
    'PASS large streams use bounded reads, report slow operations and preserve final partial bytes'
    $json=$receipt|ConvertTo-Json -Depth 6 -Compress
    Require ($json -notmatch '(?i)\.exe|[0-9a-f]{64}|rdp-fingerprint-' -and ($json|ConvertFrom-Json).targetTiming.files.Count -eq 3) 'Private data leaked'
    'PASS bounded concurrency preserves input order and timing has no paths or digests'
    $stamp=[IO.File]::GetLastWriteTimeUtc($second)
    $stream=[IO.File]::Open($second,'Open','Write','None')
    try { $stream.Position=$stream.Length-1; $stream.WriteByte(3) } finally { $stream.Dispose() }
    [IO.File]::SetLastWriteTimeUtc($second,$stamp)
    Expect-Rejection { Assert-RdpRunTargets $suite $plan @{} } 'same length and timestamp but changed last byte'
    Expect-Rejection { Assert-RdpRunTargets $suite $plan } 'original admission path'
    'PASS a same-size last-byte change with restored timestamp is rejected'
    $pinned=[RdpTest.ReviewFingerprints]::new()
    try {
        $pinned.Add($last,0,0)
        Expect-Rejection { [IO.File]::Open($last,'Open','Write','ReadWrite').Dispose() } 'write while verifying'
        Expect-Rejection { [IO.File]::Move($last,"$last.moved") } 'replacement while verifying'
        $null=$pinned.Compute()
        Expect-Rejection { $pinned.Compute() } 'second read of an already consumed batch'
    } finally { $pinned.Dispose() }
    [IO.File]::Open($last,'Open','Write','None').Dispose()
    'PASS verified streams deny writers and renames and cannot be reused'
    $blocked=[IO.File]::Open($second,'Open','Read','None')
    $denied=@{}
    try { Expect-Rejection { Assert-RdpRunTargets $suite $plan $denied } 'unreadable target' }
    finally { $blocked.Dispose() }
    Require ($denied.targetTiming.files.Count -eq 2 -and !$denied.targetTiming.files[0].wallMs) 'Failed open must stop the batch before hashing'
    [IO.File]::Open($first,'Open','Write','None').Dispose()
    [IO.File]::Delete($second)
    Expect-Rejection { Assert-RdpRunTargets $suite $plan @{} } 'missing target'
    Expect-Rejection { New-RdpRunTargets "$first|$first" @{} } 'duplicate'
    $protected=Join-Path $lab 'svchost.exe'
    [IO.File]::Copy($last,$protected)
    Expect-Rejection { New-RdpRunTargets "$first|$protected" @{} } 'protected component'
    [IO.File]::Open($first,'Open','Write','None').Dispose()
    'PASS a later failure releases earlier handles, and protected names remain blocked'
} finally {
    if ([IO.Path]::GetDirectoryName($lab) -eq $base -and [IO.Path]::GetFileName($lab) -ceq $leaf -and
        [IO.Directory]::Exists($lab)) { [IO.Directory]::Delete($lab,$true) }
}
