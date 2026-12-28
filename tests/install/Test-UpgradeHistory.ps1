#requires -Version 7.6
# Exercise the release tool in a disposable copy. Never modify tracked history.
$ErrorActionPreference='Stop'
$source=& "$PSScriptRoot\..\Get-TestRunner.ps1"
$repoRoot=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. "$source\Common.ps1"
. "$source\UpgradeHistory.ps1"
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf='rdp-history-'+[guid]::NewGuid().ToString('N')
$lab=Join-Path $parent $leaf
function Reject-Archive([string]$Pattern,[string]$Hash) {
    $before=(Get-FileHash -LiteralPath $index).Hash
    try { $null=& $tool -PreviousPackage $zip -Sha256 $Hash -Write }
    catch {
        if ($_.Exception.Message -like $Pattern -and (Get-FileHash -LiteralPath $index).Hash -ceq $before) { return }
        throw
    }
    throw "Expected rejection: $Pattern"
}
try {
    [void][IO.Directory]::CreateDirectory($lab)
    $kit=& "$repoRoot\Install-Skill.ps1" -SkillsDirectory "$lab\kit"
    $root="$kit\scripts\runner"
    $index="$root\UpgradeHistory.json"
    $tool="$root\tools\Update-UpgradeHistory.ps1"
    [void][IO.Directory]::CreateDirectory("$root\tools")
    [IO.File]::Copy("$repoRoot\tools\Update-UpgradeHistory.ps1",$tool)
    $zip="$lab\previous.zip"
    $null=& "$repoRoot\Install-Skill.ps1" -PackagePath $zip
    $name='rdp-test-runner/scripts/runner/Worker.ps1'
    $old="throw 'Never execute archived sources'`r`n"
    $archive=[IO.Compression.ZipFile]::Open($zip,'Update')
    try {
        $archive.GetEntry($name).Delete()
        $writer=[IO.StreamWriter]::new($archive.CreateEntry($name).Open(),[Text.UTF8Encoding]::new($true))
        try { $writer.Write($old) } finally { $writer.Dispose() }
    } finally { $archive.Dispose() }
    $hash=(Get-FileHash $zip).Hash
    Reject-Archive '*SHA-256 mismatch*' ('0'*64)
    'PASS wrong package digest cannot modify history'

    $before=Read-RdpUpgradeHistory $index
    $preview=& $tool -PreviousPackage $zip -Sha256 $hash
    if ($preview.written -or $preview.changed -ne 1 -or $preview.files[0] -cne 'Worker.ps1' -or
        (Get-FileHash $index).Hash -cne $before.hash) { throw 'Unexpected history preview.' }
    $applied=& $tool -PreviousPackage $zip -Sha256 $hash -Write
    $after=Read-RdpUpgradeHistory $index
    $next=& $tool -PreviousPackage $zip -Sha256 $hash -Write
    $expected=Get-RdpSourceDigest ($old.Replace("`r`n","`n"))
    if (!$applied.written -or $next.changed -ne 0 -or $next.written -or
        $after.sources.'Worker.ps1'[0] -cne $expected -or
        $after.sources.'Worker.ps1'.Count -ne ($before.sources.'Worker.ps1'.Count+1) -or
        (Get-FileHash $index).Hash -cne $after.hash) { throw 'History drift after repeated update.' }
    'PASS dry run, normalized archive digest and idempotent update'

    $archive=[IO.Compression.ZipFile]::Open($zip,'Update')
    try { $archive.GetEntry($name).Delete() } finally { $archive.Dispose() }
    Reject-Archive '*Missing previous source: Worker.ps1*' (Get-FileHash $zip).Hash
    $archive=[IO.Compression.ZipFile]::Open($zip,'Update')
    try {
        $null=$archive.CreateEntry($name)
        $null=$archive.CreateEntry($name.ToLowerInvariant())
    } finally { $archive.Dispose() }
    Reject-Archive '*Duplicate ZIP entry*' (Get-FileHash $zip).Hash
    'PASS absent or ambiguous previous sources cannot extend upgrade permissions'
} finally {
    $path=(Get-Item -LiteralPath $lab).FullName
    if ([IO.Path]::GetDirectoryName($path) -ieq $parent -and [IO.Path]::GetFileName($path) -ceq $leaf) {
        Remove-Item -LiteralPath $path -Recurse -Force
    }
}
