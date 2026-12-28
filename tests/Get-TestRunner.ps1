# Build the same flat source tree that ships in scripts/runner. Independent
# suites may start concurrently; publish a complete tree with one rename.
$ErrorActionPreference='Stop'
$repo=Split-Path $PSScriptRoot -Parent
. "$repo\tools\RunnerLayout.ps1"
$files=Get-RunnerSourceMap
$hashes=[ordered]@{}
foreach ($name in $files.Keys) {
    $hashes[$name]=(Get-FileHash -LiteralPath $files[$name] -Algorithm SHA256).Hash
}
$sha=[Security.Cryptography.SHA256]::Create()
try {
    $bytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $hashes -Compress))
    $key=[BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-','')
} finally { $sha.Dispose() }

$parent=Join-Path $repo '.deps\test-runner'
$root=Join-Path $parent $key
if (![IO.Directory]::Exists($root)) {
    $temp=Join-Path $parent ([guid]::NewGuid().ToString('N'))
    try {
        Copy-RunnerLayout $files $temp
        try { [IO.Directory]::Move($temp,$root) }
        catch [IO.IOException] { if (![IO.Directory]::Exists($root)) { throw } }
    } finally {
        Remove-RunnerLayout $files $temp
    }
}
$items=@(Get-ChildItem -LiteralPath $root -Recurse -Force)
if (@($items | Where-Object { $_.Attributes -band [IO.FileAttributes]::ReparsePoint }).Count -or
    @($items | Where-Object { !$_.PSIsContainer }).Count -ne $files.Count) { throw "Unexpected test files in $root" }
foreach ($name in $files.Keys) {
    if ((Get-FileHash -LiteralPath "$root\$name" -Algorithm SHA256).Hash -cne $hashes[$name]) { throw "Test source mismatch: $name" }
}
$root
