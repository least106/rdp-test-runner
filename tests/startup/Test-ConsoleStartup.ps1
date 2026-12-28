#requires -Version 5.1
# Only synthetic XML, fake registration and a temporary backup. No Windows changes.
$ErrorActionPreference = 'Stop'
$runner = & "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$runner\Set-ConsoleStartup.ps1"
function Assert-Case($ok,[string]$errorText) { if (!$ok) { throw $errorText } }
function Expect-Failure([scriptblock]$Code,[string]$Pattern) {
    try { $null = & $Code } catch { if ($_.Exception.Message -like $Pattern) { return }; throw }
    throw "Missing rejection: $Pattern"
}
$filter = New-ConsoleSubscription 'PC\Sample'
$original = @'
<Task xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task" version="1.2">
  <Principals><Principal id="Author"><UserId>S-1-5-21-10-11-12-13</UserId><LogonType>InteractiveToken</LogonType><RunLevel>HighestAvailable</RunLevel></Principal></Principals>
  <Triggers><LogonTrigger><Delay>PT30S</Delay></LogonTrigger></Triggers>
  <Actions Context="Author"><Exec><Command>"C:\Test Site\FanControl.exe"</Command><WorkingDirectory>C:\Test Site</WorkingDirectory></Exec></Actions>
</Task>
'@
$console = Convert-FanTrigger $original $filter $true
Assert-Case ((Get-FanMode $console $filter) -eq 'Console') 'Event trigger lost.'
Assert-Case ((Get-FanBase $original) -ceq (Get-FanBase $console)) 'Action or principal changed.'
$restored = Convert-FanTrigger $console $filter $false
Assert-Case (([xml]$restored).OuterXml -ceq ([xml]$original).OuterXml) 'Restored XML differs.'
Expect-Failure { Convert-FanTrigger ($original.Replace('PT30S','PT15S')) $filter $true } '*30 second*'
Expect-Failure { Convert-FanTrigger ($original.Replace('FanControl.exe','Another.exe')) $filter $true } '*customized*'
Expect-Failure { Convert-FanTrigger ($original.Replace('</Triggers>','<BootTrigger/></Triggers>')) $filter $true } '*customized*'
Expect-Failure { Get-FanMode $console (New-ConsoleSubscription 'PC\Different') } '*different trigger*'
Expect-Failure { Get-ConsoleWallpaperPath '"C:\Apps\wallpaper64.exe" -silent -other' } '*direct*'
Expect-Failure { Get-ConsoleWallpaperPath '"\\server\apps\wallpaper64.exe" -silent' } '*direct*'
'PASS only supported local definitions change, with the exact action, delay and principal retained'

$expr = ([xml]$filter).QueryList.Query.Select.InnerText
foreach ($item in @(@('PC\Sample','LOCAL',21,$true),@('PC\Sample',([string][char]0x672C+[char]0x5730),21,$true),
                    @('PC\Sample','',21,$false),@('PC\Sample','127.0.0.1',21,$false),
                    @('PC\Other','LOCAL',21,$false),@('PC\Sample','LOCAL',25,$false))) {
    $row = [xml]"<Event><System><EventID>$($item[2])</EventID></System><UserData><EventXML><User>$($item[0])</User><Address>$($item[1])</Address></EventXML></UserData></Event>"
    Assert-Case (($null -ne $row.SelectSingleNode($expr)) -eq $item[3]) 'Incorrect logon filter.'
}
'PASS console logons only, excluding remote sessions, reconnects and other users'

$site = @{Sid='S-1-5-21-10-11-12-13';Filter=$filter;File=(Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')+'.json'))}
$wall = '"C:\Apps\wallpaper64.exe" -silent'
$fake = @{Xml=$original;Enabled=$true;State=3;Definition=@{Principal=@{RunLevel=1;LogonType=3}}}
$fake | Add-Member ScriptMethod GetSecurityDescriptor { 'fixture-dacl' }
$fake | Add-Member ScriptMethod GetInstances { [pscustomobject]@{Count=0} }
$folder = [pscustomobject]@{fan=$fake}
$folder | Add-Member ScriptMethod GetTask { return $this.fan }
$folder | Add-Member ScriptMethod RegisterTask {
    param($name,$xml,$flags,$sid,$password,$type)
    if ($name -ne 'FanControl' -or $flags -ne 0x34 -or $password -or $type -ne 3) { throw 'Unsafe update request.' }
    $this.fan.Xml = $xml
}
$site.Folder = $folder
$script:wallValue = $wall
$script:wallTask = $false
function Read-WallpaperValue($Site) { $script:wallValue }
function Get-WallpaperTask($Site,$Backup) { if ($script:wallTask) { return 'owned' } }
function Add-WallpaperTask($Site,$Backup) { $script:wallTask = $true }
function Remove-WallpaperTask($Site,$Backup) { $script:wallTask = $false }
function Set-WallpaperValue($Site,$Backup,[bool]$Restore) {
    if ($Restore) { $script:wallValue = $Backup.wallpaper }
    elseif ($script:deny) { throw 'Synthetic write failure.' }
    else { $script:wallValue = $null }
}
try {
    $draft = Get-StartupBackup $site
    Expect-Failure { Enable-ConsoleStartup $site $draft } '*on-disk*'
    $saved = Get-StartupBackup $site -Create
    $hash = (Get-FileHash $site.File).Hash
    $script:deny = $true
    Expect-Failure { Enable-ConsoleStartup $site $saved } '*original startup was restored*'
    Assert-Case (!$script:wallTask -and $script:wallValue -ceq $wall -and (Get-FanMode $fake.Xml $filter) -eq 'Original') 'Partial change left behind.'
    $script:deny = $false
    $fake.State = 4
    Expect-Failure { Enable-ConsoleStartup $site $saved } '*busy*'
    $fake.State = 3
    'PASS missing backup, busy task and interrupted configuration'
    foreach ($i in 1,2) {
        $state = Enable-ConsoleStartup $site (Get-StartupBackup $site -Create)
        Assert-Case ($state.fan -eq 'Console' -and $state.wallTask -and !$state.wallRun) 'Apply was not idempotent.'
    }
    $script:wallValue = 'changed by owner'
    Expect-Failure { Restore-StartupState $site $saved } '*different Wallpaper*'
    $script:wallValue = $null
    $changed = $fake.Xml
    $fake.Xml = $changed.Replace('Test Site','User Edit')
    Expect-Failure { Restore-StartupState $site $saved } '*changed since backup*'
    $fake.Xml = $changed
    foreach ($i in 1,2) {
        $state = Restore-StartupState $site $saved
        Assert-Case ($state.fan -eq 'Original' -and !$state.wallTask -and $state.wallRun) 'Restore was not idempotent.'
    }
    Assert-Case ((Get-FileHash $site.File).Hash -eq $hash) 'Backup overwritten.'
    'PASS repeat apply, repeat restore, original backup retention and refusal on unrelated edits'
} finally { if ([IO.File]::Exists($site.File)) { [IO.File]::Delete($site.File) } }
