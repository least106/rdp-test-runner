#requires -Version 7.6
# Only trust a reviewed release archive and an independently verified digest.
# No extraction, execution or sampling of a local installation.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$PreviousPackage,
    [Parameter(Mandatory)][ValidatePattern('\A[0-9A-Fa-f]{64}\z')][string]$Sha256,
    [switch]$Write
)
$ErrorActionPreference='Stop'
$root=Split-Path $PSScriptRoot -Parent
if (Test-Path -LiteralPath "$root\src" -PathType Container) {
    . "$PSScriptRoot\RunnerLayout.ps1"
    $sources=Get-RunnerSourceMap
    . $sources['Common.ps1']
    . $sources['UpgradeHistory.ps1']
    $path=$sources['UpgradeHistory.json']
} else {
    # Also support a previously extracted runner tree (no repository tools).
    . "$root\Common.ps1"
    . "$root\UpgradeHistory.ps1"
    $path=Join-Path $root 'UpgradeHistory.json'
    $sources=@{}
    foreach ($name in Get-RdpRunnerFiles) { $sources[$name]=Join-Path $root $name }
}
$index=Read-RdpUpgradeHistory $path
$history=$index.sources

$archive=[IO.File]::Open((Get-Item -LiteralPath $PreviousPackage).FullName,'Open','Read','Read')
$changes=[Collections.Generic.List[string]]::new()
$zip=$null
try {
    if ([Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($archive)) -ine $Sha256) {
        throw 'Previous package SHA-256 mismatch.'
    }
    $archive.Position=0
    $zip=[IO.Compression.ZipArchive]::new($archive,'Read',$true)
    $entries=@{}
    foreach ($entry in $zip.Entries) {
        $key=$entry.FullName.Replace('\','/')
        if ($entries.ContainsKey($key)) { throw "Duplicate ZIP entry: $key" }
        $entries[$key]=$entry
    }
    foreach ($file in @(Get-RdpRunnerFiles)) {
        $entry=$entries['rdp-test-runner/scripts/runner/'+$file.Replace('\','/')]
        # Only a manually reviewed new file with [null] may be absent.
        # Never infer an absence permission from an incomplete archive.
        if (!$entry -and $history.$file.Count -eq 1 -and $null -eq $history.$file[0]) { continue }
        if (!$entry -or !$entry.Length) { throw "Missing previous source: $file. Review the file list manually." }
        $reader=[IO.StreamReader]::new($entry.Open())
        try { $digest=Get-RdpSourceDigest $reader.ReadToEnd() } finally { $reader.Dispose() }
        if ($digest -cin $history.$file -or $digest -ceq (Get-RdpSourceDigest ([IO.File]::ReadAllText($sources[$file])))) { continue }
        $history.$file=@($digest)+$history.$file
        $changes.Add($file)
    }
} finally {
    if ($zip) { $zip.Dispose() }
    $archive.Dispose()
}
if ($Write -and $changes.Count) {
    if ((Get-FileHash -LiteralPath $path).Hash -cne $index.hash) { throw 'Upgrade history changed during review.' }
    Write-RdpJson $path $history -Replace
}
[pscustomobject]@{changed=$changes.Count;written=($Write -and $changes.Count -gt 0);files=$changes.ToArray()}
