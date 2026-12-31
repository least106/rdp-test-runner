#requires -Version 7.6
# Only invoked inside Test-QueuedUpgrade's disposable installation.
if(!$StablePackage -or !$CandidateRoot -or !$lab -or $leaf -cnotmatch '^rdp-queued-update-[0-9a-f]{32}$' -or
   $lab -ine (Join-Path $parent $leaf) -or $parent -ine [IO.Path]::GetTempPath().TrimEnd('\')){
    throw 'Use the queued upgrade fixture.'
}
$candidate=(Get-Item -LiteralPath $CandidateRoot).FullName
. "$source\UpgradeHistory.ps1"
function Confirm-MigrationSources($Directory,$Names){
    foreach($name in $Names){
        Require ((Get-RdpSourceDigest ([IO.File]::ReadAllText("$Directory\$name"))) -ceq
            (Get-RdpSourceDigest ([IO.File]::ReadAllText("$source\$name")))) "Unexpected source: $name"
    }
}
Confirm-MigrationSources $candidate ($files+@('Update-Runner.ps1','UpgradeHistory.json','UpgradeHistory.ps1'))
# Keep one read handle from verification through extraction.
$zip=[IO.File]::Open((Get-Item -LiteralPath $StablePackage).FullName,'Open','Read','Read')
try{
    $releases=@(
        'D23F329FE77BFE1B9B908C983C54256CD7D5E903FFAE882E348B6F0C70B78872' # v0.3.22
        'DFC35E62930440C9B4AA3683B801A0319E7151B65A2A1F652B3A5B40ADC516C8' # v0.4.0
        '99C5E2930A094145CDEB63739E3C2B62F28EE83E083C9B822B7813014BDE7BC2' # v0.4.1
        '471ED488D94F7FB1210601834C61889D6120F0CE6DB8B2E8ACC4CEE15787EDE1' # v0.4.2
        '2E5951FC733D1CEA597747E895B7E4EF75C88C7B04FB042CFBBCB59707DE38E9' # v0.4.3
        'C8EF52F60F6CB6AC895B50AF425C5134467851840609F62C40F7727B4EA7E934' # v0.4.4
    )
    Require ((Get-FileHash -InputStream $zip).Hash -cin $releases) 'Expected a published v0.3.22, v0.4.0, v0.4.1, v0.4.2, v0.4.3 or v0.4.4 ZIP.'
    $zip.Position=0
    [IO.Compression.ZipFile]::ExtractToDirectory($zip,"$lab\stable")
}finally{$zip.Dispose()}
$old="$lab\stable\rdp-test-runner\scripts\runner"
$previous=@(& { . "$old\Common.ps1"; Get-RdpRunnerFiles })
foreach($name in $previous){
    Require ($name -cin $files) "Unmanaged source: $name"
    [IO.File]::Copy("$old\$name","$lab\$name")
}
& {
    . "$lab\AutoDesktop.ps1"
    New-RdpCoreBinary "$lab\RdpCore.dll"
    New-RdpDesktopBinary "$lab\RdpDesktop.exe"
    New-RdpDesktopBinary "$lab\RdpCleanup.exe" -ExitReview
    New-RdpStartupTools $lab
}
function Test-MigrationCli {
    $reply=& "$PSHOME\pwsh.exe" -NoProfile -NonInteractive -File "$lab\rdp-test.ps1" selfcheck
    Require ($LASTEXITCODE -eq 0 -and ($reply|ConvertFrom-Json).state -ceq 'verified') 'CLI self-check failed.'
}
function Get-MigrationHash($Path){
    if([IO.File]::Exists($Path)){(Get-FileHash -LiteralPath $Path).Hash}
}
function Confirm-MigrationBackup($Result){
    $manifest=Read-RdpJson "$lab\state\updates\$($Result.id)\backup.json"
    Require ($Result.sequence -gt 0 -and $manifest.id -ceq $Result.id -and
        $manifest.configuration -ceq $configHash -and $Result.backup -ieq "$lab\state\updates\$($Result.id)\backup") 'Backup identity changed.'
    foreach($name in $original.Keys){
        Require ($manifest.files.$name -ceq $original[$name] -and
            (Get-MigrationHash "$($Result.backup)\$name") -ceq $original[$name]) "Backup mismatch: $name"
    }
}
$configHash=Get-MigrationHash "$lab\runner.json"
$original=@{}
foreach($name in $files+@('RdpCore.dll','RdpDesktop.exe','RdpCleanup.exe','StartupFilter.exe','StartupManager.exe')){
    $original[$name]=Get-MigrationHash "$lab\$name"
}
Test-MigrationCli
# Deny replacement of the last image after all new modules have been activated.
$lock=[IO.File]::Open("$lab\StartupManager.exe",'Open','Read','Read')
try{
    $item=Start-FixtureUpdate -Path $candidate
    Receive-Update $item -Failure
}finally{$lock.Dispose()}
$outcomes=@(Get-ChildItem "$lab\state\updates\*\result.json"|ForEach-Object { Read-RdpJson $_.FullName })
$result=$outcomes[0]
Require ($outcomes.Count -eq 1 -and $result.rolledBack -and $result.state -ceq 'rolledBack' -and
    $result.error -like '*StartupManager.exe*' -and !$result.selfCheck -and $result.exitCode -ne 0) "Expected file conflict: $($item.failure)"
Confirm-MigrationBackup $result
foreach($name in $original.Keys){
    Require ((Get-MigrationHash "$lab\$name") -ceq $original[$name]) "Rollback mismatch: $name"
}
Require (!(Test-Path "$inbox\*.turn.json") -and !(Test-RdpQueuePaused $inbox) -and
    !(Test-Path "$lab\upgrade-*") -and (Get-MigrationHash "$lab\runner.json") -ceq $configHash) 'Rollback left a blocker.'
Test-MigrationCli
"PASS rolledBack $($result.id) checked $($original.Count) paths, including $($files.Count-$previous.Count) absent sources"
$updated=Receive-Update (Start-FixtureUpdate -Path $candidate)
Require ($updated.state -ceq 'updated' -and $updated.selfCheck -and $updated.id -cne $result.id) 'Upgrade after rollback failed.'
Confirm-MigrationBackup $updated
Confirm-MigrationSources $lab $files
$again=Receive-Update (Start-FixtureUpdate -Path $candidate)
Require ($again.state -ceq 'unchanged' -and $again.selfCheck -and !$again.backup -and
    $again.sequence -gt 0 -and (Get-MigrationHash "$lab\runner.json") -ceq $configHash -and
    !(Test-Path "$inbox\*.turn.json")) 'Idempotency or handoff failed.'
"PASS updated $($updated.id) unchanged $($again.id) selfCheck=true"
