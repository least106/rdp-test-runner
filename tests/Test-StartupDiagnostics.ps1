#requires -Version 5.1
# Synthetic registrations and session samples. Never open the registry or a live desktop.
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
. "$root\Get-StartupDiagnostics.ps1"
. "$root\Session.ps1"
function Require($Ok,[string]$Why) { if (!$Ok) { throw $Why } }

Require ((Get-StartupImage '"C:\Apps\Test Kit\APP.exe" --file "C:\secret\data.exe"') -ceq 'app.exe') 'Arguments leaked into image.'
Require ((Get-StartupImage 'C:\Tools\app.exe /startup') -ceq 'app.exe') 'Simple image missing.'
Require (!(Get-StartupImage 'script.cmd C:\secret\data.exe')) 'Argument became a direct program.'
Require (!(Get-StartupImage 'C:\Tools\app.exe.bad /startup')) 'Invalid suffix accepted.'
Require (!(Get-StartupImage '"C:\Tools\app.exe"secret')) 'Unexpected quoting accepted.'
$index = @{}
Add-RunSource $index userRun 'PicPick Start' '"C:\Unrelated\PicPickStartup.exe"'
Require (!$index.ContainsKey('picpick.exe')) 'Inferred filter from an unrelated executable.'
Add-RunSource $index userRun 'PicPick Start' ('"'+$root+'\picpick\PicPickStartup.exe"')
Require ($index['picpick.exe'][0] -eq 'managedPicPickRun') 'Exact PicPick filter not recognized.'
'PASS diagnostic image names, direct commands and local filter identification'

$task = [pscustomobject]@{ Enabled=$true; Definition=[pscustomobject]@{
    Triggers=@([pscustomobject]@{ Type=9; Enabled=$true; UserId='PC\Private' })
    Actions=@([pscustomobject]@{ Type=0; Path='C:\Test Kit\Tool.exe'; Arguments='--private' })
}}
$index = @{}
Add-StartupTask $index $task @('PC\Other')
$task.Definition.Triggers[0].Type=0
Add-StartupTask $index $task @('PC\Private')
$task.Definition.Triggers[0].Type=9
$task.Enabled=$false
Add-StartupTask $index $task @('PC\Private')
Require (!$index.Count) 'Disabled, other-account or event trigger reported as logon trigger.'
$task.Enabled=$true
Add-StartupTask $index $task @('PC\Private')
Require ($index['tool.exe'][0] -eq 'logonTask') 'Active logon trigger missing.'
'PASS logon trigger applicability'

# All IO providers are replaced before exercising the complete pipeline.
function Read-StartupRun($Index,$Hive,$Path,$Source) {
    Add-RunSource $Index $Source 'Private label' '"C:\Secret\Example.exe" /private'
}
function Read-StartupFolder($Index,$Folder,$Source) { Add-StartupSource $Index 'shortcut.exe' $Source }
function Read-StartupTasks($Index) { throw 'Private task name and arguments' }
function Read-StartupServices($Index,$Partial) {
    Add-StartupService $Index '"C:\App\Service.exe" /private' 16
    Add-StartupService $Index '\SystemRoot\system32\DRIVERS\Test.sys' 1
    Add-StartupService $Index 'unrelated.sys' 1
}
$script:owner = $null
$script:after = $null
$script:reads = 0
$script:skipReceipt = $null
function Read-StartupSkip { $script:skipReceipt }
function Get-StartupOwner { if ($script:reads) { $script:after } else { $script:owner } }
function Read-StartupProcesses($Session,$Partial) {
    $script:reads++
    Require ($Session -eq 9) 'Wrong session.'
    [pscustomobject]@{ image='example.exe'; bytes=100; system=$false }
    [pscustomobject]@{ image='example.exe'; bytes=80; system=$false }
    [pscustomobject]@{ image='explorer.exe'; bytes=1000; system=$true }
    [pscustomobject]@{ image='service.exe'; bytes=450; system=$false }
    [pscustomobject]@{ image='mystery.exe'; bytes=120; system=$false }
}
$report = Get-StartupReport
Require ($report.scope -eq 'registrationsOnly' -and !$script:reads -and !$report.sessionId) 'Inspected unowned desktop.'
Require ($report.items.Count -eq 2 -and $null -eq $report.items[0].instances -and
    $null -eq $report.items[0].workingSetBytes) 'Missing observations became zero or machine inventory leaked.'
Require (($report.items[0].sources -join ',') -eq 'machineRun,userRun') 'Run registration deduplication failed.'
Require (($report.items[1].sources -join ',') -eq 'commonStartup,userStartup') 'Startup folders missing.'
Require (($report.partialSources -join ',') -eq 'logonTask') 'Missing partial-provider indicator.'
$script:owner = @{ session=9; token='PrivateToken'; logonFileTime=785123 }
$script:after = $script:owner.Clone()
$report = Get-StartupReport @('example,service.exe','explorer','missing','test.sys','mystery')
Require ($report.scope -eq 'managed' -and $report.sessionId -eq 9 -and $report.items.Count -eq 6) 'Scope or name selection failed.'
$lookup = @{}
foreach ($row in $report.items) { $lookup[$row.name]=$row }
Require ($lookup['example.exe'].workingSetBytes -eq 180 -and $lookup['example.exe'].instances -eq 2) 'Bad aggregation.'
Require ($lookup['missing.exe'].instances -eq 0 -and $lookup['missing.exe'].workingSetBytes -eq 0) 'Missing process has bad managed count.'
Require ($lookup['test.sys'].sources[0] -eq 'driver' -and $lookup['service.exe'].sources[0] -eq 'service') 'Service and driver conflated.'
Require ($lookup['explorer.exe'].sources[0] -eq 'systemComponent' -and $lookup['mystery.exe'].sources[0] -eq 'unknown') 'Unverified image labelled as Windows.'
Require (($report | ConvertTo-Json -Depth 5) -notmatch 'Private|Secret|785123|\\|--') 'Command, path, account or token leaked.'
'PASS source-only and managed observations, aggregation, privacy and graceful missing providers'

$script:skipReceipt = @{session=9;logonFileTime=785123}
$reported = Get-StartupReport @('picpick','example')
Require ($reported.items[1].skipRecorded -eq $true -and $null -eq $reported.items[0].skipRecorded) 'Skip scope failed.'
foreach ($stale in @(@{session=7;logonFileTime=785123},@{session=9;logonFileTime=100},$null)) {
    $script:skipReceipt = $stale
    $item = (Get-StartupReport 'picpick').items[0]
    Require ($item.instances -eq 0 -and $false -eq $item.skipRecorded) 'Missing process treated as proof of skip.'
}
$script:skipReceipt = @{session='9';logonFileTime=785123}
$invalid = Get-StartupReport 'picpick'
Require ($invalid.partialSources -contains 'picPickSkip' -and $null -eq $invalid.items[0].skipRecorded) 'Malformed skip receipt accepted.'
$script:skipReceipt = @{session=9;logonFileTime=785123}
'PASS PicPick skip needs a receipt for this managed session and exact login'

foreach ($change in @(@{session=8},@{logonFileTime=999},@{token='replaced'},$null)) {
    $script:reads = 0
    $script:after = $null
    if ($change) {
        $script:after = $script:owner.Clone()
        foreach ($key in $change.Keys) { $script:after[$key]=$change[$key] }
    }
    $report = Get-StartupReport
    Require ($report.scope -eq 'registrationsOnly' -and $report.items.Count -eq 2 -and
             $report.partialSources -contains 'desktopChanged') 'Kept a sample after ownership changed.'
}
'PASS late ownership loss, different login, token and session discard process observations'
