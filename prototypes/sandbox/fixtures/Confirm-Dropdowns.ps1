#requires -Version 7.6
# Verify FrameRai artifacts against sandbox receipts. No RDP worker identity is assumed.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Directory,
    [Parameter(Mandatory)][ValidatePattern('\A[0-9a-f]{64}\z')][string]$Snapshot,
    [switch]$BeforeInstanceLoss
)
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
Add-Type -AssemblyName System.Drawing

function Get-EvidencePath([string]$Path,[switch]$Folder) {
    $item=Get-Item -LiteralPath $Path -Force
    if ($item.PSIsContainer -ne $Folder.IsPresent -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint -or
        (!$Folder -and (!$item.Length -or $item.Length -gt 16MB))) { throw "Unexpected evidence file: $Path" }
    $item.FullName
}
function Read-EvidenceJson([string]$Path) {
    [IO.File]::ReadAllText((Get-EvidencePath $Path)) | ConvertFrom-Json -DateKind String -Depth 12 -NoEnumerate
}
function Test-PositiveInteger($Value) {
    ($Value -is [int] -or $Value -is [long]) -and $Value -gt 0
}
function Confirm-Png([string]$Path,[switch]$Sheet) {
    $image=[Drawing.Bitmap]::new((Get-EvidencePath $Path))
    try {
        if ($image.RawFormat.Guid -ne [Drawing.Imaging.ImageFormat]::Png.Guid -or
            $image.Width -le 100 -or $image.Height -le 100 -or
            ($Sheet -and ($image.Width -ne 1500 -or $image.Height -ne 1120))) { throw "Invalid PNG: $Path" }
    } finally { $image.Dispose() }
}

$root=Get-EvidencePath $Directory -Folder
$lab=Read-EvidenceJson "$root\result.json"
if ($lab.lab -cnotmatch '\A[0-9a-f]{32}\z' -or $lab.lab -cne [IO.Path]::GetFileName($root) -or
    $lab.backend -cne 'sandbox' -or $lab.project -cne 'framerai' -or $lab.suite -cne 'dropdowns' -or
    $lab.snapshot -cne $Snapshot -or ![object]::Equals($lab.stopVerified,$true) -or
    !(Test-PositiveInteger $lab.desktopChecks) -or $lab.jobs -isnot [array] -or $lab.results -isnot [array] -or
    $lab.jobs.Count -notin 1..10) { throw 'Incomplete or unrelated sandbox run.' }
if($BeforeInstanceLoss){
    if($lab.schema -ne 1 -or $lab.state -cne 'failed' -or $lab.reason -cne 'sandboxLost' -or
       $lab.releaseEvidence -cne 'verifiedVacant' -or $lab.results.Count -ne 1 -or $lab.jobs.Count -ne 3 -or
       $lab.inFlight.id -cne $lab.jobs[1]){throw 'Expected the second of three jobs to be interrupted.'}
}elseif($lab.state -cne 'completed' -or $lab.jobs.Count -ne $lab.results.Count){throw 'Incomplete sandbox run.'}

$output=Get-EvidencePath "$root\output" -Folder
$ready=Read-EvidenceJson "$output\ready.json"
foreach ($guest in $ready,$lab.guest) {
    if (!(Test-PositiveInteger $guest.session) -or $guest.session -ne $ready.session -or
        ![object]::Equals($guest.admin,$false) -or ![object]::Equals($guest.restricted,$true) -or
        ![object]::Equals($guest.offline,$true) -or $guest.integrity -cne 'S-1-16-8192' -or
        $guest.desktop -cne 'Default') { throw 'Expected an offline, restricted medium-integrity guest.' }
}

$hasLedger=$null -ne $lab.PSObject.Properties['schema']
if ($hasLedger) {
    if ($lab.schema -ne 1 -or $lab.phase -cne 'finished' -or ![object]::Equals($lab.inputRemoved,$true) -or
        $ready.boot -cnotmatch '\A[a-f0-9]{32}\z' -or $ready.boot -cne $lab.guest.boot) {throw 'Invalid recovery identity.'}
    foreach ($suffix in 'accepted','started','result') {
        $count=$lab.results.Count+[int]($BeforeInstanceLoss -and $suffix -ne 'result')
        if (@(Get-ChildItem -LiteralPath $output -Force -Filter "*.$suffix.json").Count -ne $count) {
            throw "Wrong number of $suffix receipts."
        }
    }
}
$names='previewQuality','sourceAudio','insertPlacement','audioTarget','rangeScope','targetTrack','effectChoice',
    'monitorColorMode','exportFormat','exportCodec','exportQuality'
$states='closed','hover','focus','disabled','open'
$seen=[Collections.Generic.HashSet[string]]::new()
$verified=for ($i=0;$i -lt $lab.results.Count;$i++) {
    $id=$lab.jobs[$i]
    $item=$lab.results[$i]
    if ($id -isnot [string] -or $id -cnotmatch '\A[0-9a-f]{32}\z' -or $id -ceq ('0'*32) -or
        !$seen.Add($id) -or $item.id -cne $id) { throw "Invalid or duplicate job ID at $i." }
    if ($hasLedger) {
        $accepted=Read-EvidenceJson "$output\$id.accepted.json"
        if ($accepted.id -cne $id -or $accepted.boot -cne $ready.boot -or $accepted.session -ne $ready.session) {
            throw "Guest admission mismatch for $id."
        }
    }
    $start=Read-EvidenceJson "$output\$id.started.json"
    $done=Read-EvidenceJson "$output\$id.result.json"
    foreach ($key in 'id','pid','session','started','finished','elapsedMs','exitCode','observations','foreground','timedOut','active','offline') {
        if (![object]::Equals($item.guest.$key,$done.$key)) { throw "Guest receipt mismatch for $id ($key)." }
    }
    if ($start.id -cne $id -or $done.id -cne $id -or !(Test-PositiveInteger $done.pid) -or
        $start.pid -ne $done.pid -or $done.session -ne $ready.session -or $start.session -ne $ready.session -or
        $start.started -cne $done.started -or [datetimeoffset]$done.finished -le [datetimeoffset]$done.started -or
        !(Test-PositiveInteger $done.elapsedMs) -or !(Test-PositiveInteger $done.foreground) -or
        !(Test-PositiveInteger $done.observations) -or $done.foreground -gt $done.observations -or
        ![object]::Equals($done.timedOut,$false) -or ![object]::Equals($done.active,$true) -or
        ![object]::Equals($done.offline,$true) -or ($done.exitCode -isnot [int] -and $done.exitCode -isnot [long]) -or
        $done.exitCode -ne 0) { throw "Missing or failed test execution evidence for $id." }

    $path=Get-EvidencePath "$output\$id" -Folder
    $log=[IO.File]::ReadAllText((Get-EvidencePath "$path\qtest.txt"))
    if ($log -cnotmatch '(?m)^PASS\s+:\s+AppearanceTests::dropdownsAndTools\(\)\s*$' -or
        $log -cnotmatch '(?m)^Totals:\s+3 passed, 0 failed, 0 skipped, 0 blacklisted\b' -or
        $log -cmatch '(?m)^(FAIL!|SKIP|XFAIL)\s') { throw "Qt test failed or incomplete for $id." }
    $qt=Read-EvidenceJson "$path\controls.json"
    if ($qt.jobId -cne $id -or $qt.arrows -isnot [array] -or $qt.arrows.Count -ne $names.Count*$states.Count) {
        throw "Incomplete dropdown report for $id."
    }
    foreach ($name in $names) {
        foreach ($state in $states) {
            $rows=@($qt.arrows | Where-Object { $_.control -ceq $name -and $_.state -ceq $state })
            if ($rows.Count -ne 1) { throw "Expected one $name/$state observation for $id." }
            $row=$rows[0]
            $ratio=$row.arrowContrastRatio
            if ($row.hovered -isnot [bool] -or $row.focused -isnot [bool] -or
                ![object]::Equals($row.enabled,($state -cne 'disabled')) -or
                ![object]::Equals($row.popupVisible,($state -ceq 'open')) -or
                ($state -cne 'open' -and ($row.hovered -ne ($state -ceq 'hover') -or $row.focused -ne ($state -ceq 'focus'))) -or
                ($ratio -isnot [double] -and $ratio -isnot [long] -and $ratio -isnot [int]) -or
                !($ratio -gt 0.10 -and $ratio -le 1)) { throw "Invalid $name/$state observation for $id." }
        }
    }
    Confirm-Png "$path\controls.png" -Sheet
    Confirm-Png "$path\controls-window.png"
    [pscustomobject]@{
        lab=$lab.lab; id=$id; snapshot=$lab.snapshot; backend='sandbox'; session=$done.session; state='passed'
        exitCode=$done.exitCode; started=$done.started; finished=$done.finished; elapsedMs=$done.elapsedMs
        foreground=$done.foreground; observations=$done.observations; controls=$names.Count; checks=$qt.arrows.Count
        verifiedArtifacts=@('qtest.txt','controls.json','controls.png','controls-window.png')
    }
}
$verified
