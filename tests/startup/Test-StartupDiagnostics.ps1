#requires -Version 5.1
# Synthetic registrations and session samples. Never open the registry or a live desktop.
$ErrorActionPreference = 'Stop'
$root = & "$PSScriptRoot\..\Get-TestRunner.ps1"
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

# Replace the current-user registry and native inventory providers before any report.
$script:pkgState=@{
    'A_Public\First'=2
    'A_Public\Second'=1
    'A_Public\Policy'=4
    'A_Public\DisabledPolicy'=3
    'A_Public\Off'=0
    'A_Public\Future'=6
    'A_Public\Text'='2'
    'A_Public\Wrong\Key'=2
    'B_Public\First'=0
}
function Get-PackagedStartupValue($Family,$TaskId) {
    if ($TaskId -ceq 'Blocked') { throw 'Private account and path' }
    $script:pkgState["$Family\$TaskId"]
}
$script:pkgMode='empty'
function Read-PackagedStartupTasks($Index,$Packages,$Partial) {
    if ($script:pkgMode -eq 'unavailable') { throw 'Private provider error' }
    if ($script:pkgMode -ne 'fixtures') { return }
    [xml]$manifest=@'
<Package xmlns="urn:test" xmlns:uap5="urn:test5" xmlns:desktop="urn:desktop">
  <Applications>
    <Application Executable="shared\Generic.exe"><Extensions>
      <uap5:Extension Category="windows.startupTask" Executable="private/folder/Example.exe">
        <uap5:StartupTask Enabled="false" TaskId="First" DisplayName="private description"/>
      </uap5:Extension>
      <desktop:Extension Category="windows.startupTask"><desktop:StartupTask TaskId="Second" Enabled="true"/></desktop:Extension>
      <desktop:Extension Category="windows.startupTask"><desktop:StartupTask TaskId="Policy"/></desktop:Extension>
      <desktop:Extension Category="windows.startupTask"><desktop:StartupTask TaskId="DisabledPolicy"/></desktop:Extension>
      <desktop:Extension Category="windows.startupTask"><desktop:StartupTask TaskId="Off"/></desktop:Extension>
      <desktop:Extension Category="windows.other" Executable="unrelated.exe"><desktop:StartupTask TaskId="Off"/></desktop:Extension>
    </Extensions></Application>
  </Applications>
</Package>
'@
    Add-PackagedStartupTasks $Index $Packages $Partial 'A_Public' $manifest
    [xml]$other='<Extension Category="windows.startupTask" Executable="example.exe"><StartupTask TaskId="First" Enabled="true"/></Extension>'
    Add-PackagedStartupTasks $Index $Packages $Partial 'B_Public' $other
}
$partial=@{}; $packages=@{}; $index=@{}
foreach ($id in 'Missing','Future','Blocked','Text','Wrong\Key','') {
    [xml]$unknown='<Extension Category="windows.startupTask" Executable="unknown.exe"><StartupTask TaskId="'+$id+'" Enabled="true"/></Extension>'
    Add-PackagedStartupTasks $index $packages $partial A_Public $unknown
}
Require ($partial.packagedStartup -and $packages['unknown.exe'].Count -eq 6 -and
    !@($packages['unknown.exe'] | Where-Object { $_.state -ne 'unknown' -or !$_.manifestEnabled }).Count) 'Assumed current state from a declaration or malformed value.'
$partial=@{}
Add-PackagedStartupTasks $index $packages $partial A_Public '<Extension Category="windows.startupTask"><StartupTask TaskId="First"/></Extension>'
Require ($partial.packagedStartup -and $index.Count -eq 1) 'Unresolved package executable became a source.'
'PASS unknown packaged launch states do not adopt manifest defaults or invalid registry values'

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
$script:pkgMode='fixtures'
$packaged=Get-StartupReport
$example=$packaged.items | Where-Object name -eq 'example.exe'
$generic=$packaged.items | Where-Object name -eq 'generic.exe'
Require ($packaged.scope -eq 'registrationsOnly' -and !$script:reads -and $packaged.items.Count -eq 3 -and
    $packaged.partialSources -notcontains 'packagedStartup') 'Packaged tasks require an active test session or matched unrelated declarations.'
Require (($example.sources -join ',') -eq 'machineRun,packagedStartup,userRun' -and
    ($example.packagedTasks.state -join ',') -ceq 'enabled,disabled' -and
    $false -eq $example.packagedTasks[0].manifestEnabled -and $true -eq $example.packagedTasks[1].manifestEnabled) 'Current-user states conflated across packages or replaced by defaults.'
Require (($generic.packagedTasks.state -join ',') -ceq 'disabledByUser,enabledByPolicy,disabledByPolicy,disabled' -and
    $null -eq $generic.packagedTasks[1].manifestEnabled -and
    !@($generic.packagedTasks | Where-Object { !$_.protected }).Count) 'Inherited image, policy state or read-only protection was lost.'
Require (($packaged | ConvertTo-Json -Depth 5) -notmatch 'private|Public|First|Second|\\') 'Packaged source disclosed an identifier or path.'
Require ((Get-StartupReport 'Generic').items.Count -eq 1) 'Name filter failed for packages.'
$script:pkgMode='unavailable'
$noPackages=Get-StartupReport
Require ($noPackages.partialSources -contains 'packagedStartup' -and $noPackages.items.Count -eq 2 -and
    ($noPackages | ConvertTo-Json -Depth 5) -notmatch 'private') 'Unavailable packaged inventory should degrade without exposing exceptions.'
$script:pkgMode='empty'
'PASS packaged tasks with extension and application images, same-name collisions, policy states, filters and missing provider'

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

$stamp=[datetime]::UtcNow.AddMinutes(-1).ToFileTimeUtc()
$anchor=@{token='a'*32;session=6;logonFileTime=$stamp}
$change=@{kind='replaced';nameKey=Get-StartupNameKey 'Example.EXE';observedMs=2500}
$data=@{origin=1;session=6;logonFileTime=$stamp;sampledUtc=$stamp+450000000L;elapsed=45000
    loginImpact=@{ownerKey=Get-StartupNameKey $anchor.token;comparisons=20;finished=$true;limited=$false;unreadable=1;changes=@(
        $change,@{kind='started';nameKey=Get-StartupNameKey 'Sensitive.exe';observedMs=2000})}}
$items=@([pscustomobject]@{name='example.exe'})
$impact=Convert-LoginImpact $data $anchor 1 $items
Require ($impact.sessionId -eq 6 -and $impact.finished -and $impact.limited -and $impact.changes.Count -eq 1 -and
    $impact.changes[0].name -ceq 'example.exe' -and $impact.changes[0].kind -ceq 'replaced' -and
    ($impact | ConvertTo-Json -Depth 6) -notmatch 'ownerKey|nameKey|Sensitive|token|logonFileTime') 'Unfiltered login evidence'
$reconnected=$anchor.Clone()
$reconnected.recoveries=1; $reconnected.loginOwnerKey=Get-StartupNameKey $anchor.token
$reconnected.token='c'*32
Require ((Convert-LoginImpact $data $reconnected 1 $items).changes.Count -eq 1) 'Reconnection lost original login diagnostics.'
$reconnected.loginOwnerKey='bad'
$invalid=$false
try { $null=Convert-LoginImpact $data $reconnected 1 $items } catch { $invalid=$true }
Require $invalid 'Reconnection accepted unbound sample.'
'PASS a reconnected viewer can read only the original login sample'
Require ($null -eq (Convert-LoginImpact @{} $anchor 1 $items)) 'Old sample implies no interference'
'PASS last managed login changes filtered by image without disclosing other names or identity'
foreach ($case in 'origin','token','array','time','session','kind','offset','finished','count','hash') {
    $copy=$data | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    switch ($case) {
        origin { $copy.origin=2 }
        token { $copy.loginImpact.ownerKey=Get-StartupNameKey ('b'*32) }
        array { $copy.loginImpact.ownerKey=@() }
        time { $copy.logonFileTime++ }
        session { $copy.session++ }
        kind { $copy.loginImpact.changes[0].kind='stop' }
        offset { $copy.loginImpact.changes[0].observedMs=46000 }
        finished { $copy.elapsed=30000 }
        count { $copy.loginImpact.changes=$copy.loginImpact.changes * 65 }
        hash { $copy.loginImpact.changes[1].nameKey='unexpected' }
    }
    $rejected=$false
    try { $null=Convert-LoginImpact $copy $anchor 1 $items } catch { $rejected=$true }
    Require $rejected "Untrusted $case accepted."
}
'PASS changed login, mismatched owner, invalid timing and malformed changes rejected'
