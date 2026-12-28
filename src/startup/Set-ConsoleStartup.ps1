#requires -Version 5.1
# Optional, operator-run provisioning. Never called by the viewer or a test job.
[CmdletBinding()]
param(
    [ValidateSet('Preview','Backup','Apply','Restore','Status')][string]$Action = 'Preview',
    [switch]$Prompt
)
$ErrorActionPreference = 'Stop'

function New-ConsoleSubscription([string]$Account) {
    if (!$Account -or $Account.Contains("'")) { throw 'Unsupported account name in the local logon filter.' }
    $label = [string][char]0x672C + [char]0x5730
    $doc = [xml]'<QueryList><Query Id="0"><Select></Select></Query></QueryList>'
    $node = $doc.SelectSingleNode('/QueryList/Query/Select')
    $node.SetAttribute('Path','Microsoft-Windows-TerminalServices-LocalSessionManager/Operational')
    $node.InnerText = "*[System[EventID=21] and UserData[EventXML[User='$Account' and (Address='$label' or Address='LOCAL')]]]"
    $doc.OuterXml
}

function Assert-ConsoleEvents([string]$Subscription) {
    $log = 'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational'
    if (!(Get-WinEvent -ListLog $log).IsEnabled) { throw 'Local session event log is disabled.' }
    $id = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $row = Get-WinEvent -FilterXml ([xml]$Subscription) -MaxEvents 1
    $boot = Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-General';Id=12} -MaxEvents 1
    if (!$row -or !$boot -or $row.TimeCreated -lt $boot.TimeCreated -or $row.Properties[1].Value -ne $id) {
        throw 'No matching local sign-in for this console since boot. Keep the original triggers.'
    }
}

function Get-ConsoleWallpaperPath([string]$Value) {
    if ($Value -notmatch '^"([a-zA-Z]:\\[^"\r\n%]+\\wallpaper(?:32|64)\.exe)" -silent$') {
        throw 'Expected a direct, quoted Wallpaper Engine Run value with only -silent.'
    }
    $Matches[1]
}

function Get-FanBase([string]$Xml) {
    $doc = [xml]$Xml
    $task = $doc.Task
    if (!$task.Triggers -or $task.Triggers.ChildNodes.Count -ne 1 -or $task.Actions.ChildNodes.Count -ne 1 -or
        !$task.Actions.Exec -or [IO.Path]::GetFileName(([string]$task.Actions.Exec.Command).Trim('"')) -ine 'FanControl.exe' -or
        $task.Actions.Exec.Arguments -or $task.Principals.Principal.LogonType -ne 'InteractiveToken') {
        throw 'FanControl is customized. No replacement of actions, credentials or unrelated triggers is allowed.'
    }
    $null = $task.RemoveChild($task.Triggers)
    $doc.DocumentElement.OuterXml
}

function Get-FanMode([string]$Xml, [string]$Subscription) {
    $null = Get-FanBase $Xml
    $node = ([xml]$Xml).Task.Triggers.FirstChild
    $other = @($node.ChildNodes | Where-Object LocalName -notin 'Delay','Subscription','Enabled')
    if ($node.Attributes.Count -or $node.Enabled -eq 'false' -or $other.Count -or $node.Delay -cne 'PT30S') {
        throw 'Only the original enabled all-user FanControl logon trigger with a 30 second delay is supported.'
    }
    if ($node.LocalName -eq 'LogonTrigger' -and !$node.Subscription) { return 'Original' }
    if ($node.LocalName -eq 'EventTrigger' -and $node.Subscription -ceq $Subscription) { return 'Console' }
    throw 'FanControl has a different trigger. Refusing to overwrite it.'
}

function Convert-FanTrigger([string]$LiveXml, [string]$Subscription, [bool]$ConsoleOnly) {
    $from = Get-FanMode $LiveXml $Subscription
    if (($from -eq 'Console') -eq $ConsoleOnly) { return $LiveXml }
    # Only change a validated trigger in the live definition. Never execute XML from a backup.
    $doc = [xml]$LiveXml
    $triggers = $doc.Task.Triggers
    $ns = $triggers.NamespaceURI
    $name = if ($ConsoleOnly) { 'EventTrigger' } else { 'LogonTrigger' }
    $trigger = $doc.CreateElement($name,$ns)
    if ($ConsoleOnly) {
        $filter = $doc.CreateElement('Subscription',$ns)
        $filter.InnerText = $Subscription
        $null = $trigger.AppendChild($filter)
    }
    $delay = $doc.CreateElement('Delay',$ns)
    $delay.InnerText = 'PT30S'
    $null = $trigger.AppendChild($delay)
    $null = $triggers.ReplaceChild($trigger,$triggers.FirstChild)
    if ((Get-FanBase $doc.OuterXml) -cne (Get-FanBase $LiveXml)) { throw 'Unexpected XML change.' }
    $doc.OuterXml
}

function New-WallpaperDefinition($Service,[string]$Sid,[string]$Path,[string]$Subscription) {
    $def = $Service.NewTask(0)
    $def.Principal.UserId = $Sid
    $def.Principal.LogonType = 3
    $def.Principal.RunLevel = 0
    $def.RegistrationInfo.Description = 'rdp-test-runner: Wallpaper Engine at local console sign-in'
    $def.Settings.DisallowStartIfOnBatteries = $false
    $def.Settings.StopIfGoingOnBatteries = $false
    $def.Settings.ExecutionTimeLimit = 'PT0S'
    $def.Settings.MultipleInstances = 2
    $t = $def.Triggers.Create(0)
    $t.Subscription = $Subscription
    $t.Delay = 'PT5S'
    $a = $def.Actions.Create(0)
    $a.Path = $Path
    $a.WorkingDirectory = [IO.Path]::GetDirectoryName($Path)
    $a.Arguments = '-silent'
    $def
}

function Get-WallpaperTask($Site,$Backup) {
    $found = @($Site.Folder.GetTasks(1) | Where-Object Name -eq $Site.WallTask)
    if (!$found.Count) { return }
    if (!$Backup) { throw 'A wallpaper task already exists without a backup. No changes.' }
    $task = $found[0]
    $d = $task.Definition
    $a = $d.Actions.Item(1)
    $t = $d.Triggers.Item(1)
    $path = Get-ConsoleWallpaperPath $Backup.wallpaper
    if (!$task.Enabled -or $d.Actions.Count -ne 1 -or $a.Type -ne 0 -or $a.Path -ine $path -or
        $a.WorkingDirectory -ine [IO.Path]::GetDirectoryName($path) -or $a.Arguments -cne '-silent' -or
        $d.Principal.RunLevel -ne 0 -or $d.Principal.LogonType -ne 3 -or
        ([xml]$task.Xml).Task.Principals.Principal.UserId -ine $Site.Sid -or
        $d.Triggers.Count -ne 1 -or !$t.Enabled -or $t.Type -ne 0 -or $t.Subscription -cne $Site.Filter -or
        $t.Delay -ne 'PT5S' -or $d.RegistrationInfo.Description -cne 'rdp-test-runner: Wallpaper Engine at local console sign-in') {
        throw 'Unexpected wallpaper task. Refusing to use or remove it.'
    }
    $task
}

function Get-FanTask($Site,$Backup) {
    $task = $Site.Folder.GetTask('FanControl')
    if (!$task.Enabled -or ([xml]$task.Xml).Task.Principals.Principal.UserId -ine $Site.Sid -or
        $task.Definition.Principal.LogonType -ne 3 -or $task.Definition.Principal.RunLevel -ne 1) {
        throw 'FanControl must be the original interactive, highest-level task for this account.'
    }
    $null = Get-FanMode $task.Xml $Site.Filter
    if ($Backup -and ((Get-FanBase $task.Xml) -cne (Get-FanBase $Backup.fanXml) -or
        $task.GetSecurityDescriptor(4) -cne $Backup.fanDacl)) { throw 'FanControl definition or permissions changed since backup.' }
    $task
}

function Read-WallpaperValue($Site) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($Site.RunPath)
    if (!$key) { throw 'Cannot read the user Run key.' }
    try {
        $value = $key.GetValue('WallpaperEngine',$null,'DoNotExpandEnvironmentNames')
        if ($null -ne $value -and $key.GetValueKind('WallpaperEngine') -ne 'String') { throw 'Unexpected Run value type.' }
        $value
    } finally { $key.Dispose() }
}

function Set-WallpaperValue($Site,$Backup,[bool]$Restore) {
    $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($Site.RunPath,$true)
    try {
        $old = Read-WallpaperValue $Site
        if ($null -ne $old -and $old -cne $Backup.wallpaper) { throw 'Wallpaper Engine Run value changed.' }
        if ($Restore -and $null -eq $old) { $key.SetValue('WallpaperEngine',$Backup.wallpaper,'String') }
        if (!$Restore -and $null -ne $old) { $key.DeleteValue('WallpaperEngine',$true) }
    } finally { if ($key) { $key.Dispose() } }
}

function Get-StartupBackup($Site,[switch]$Create) {
    $path = $Site.File
    if ([IO.File]::Exists($path)) {
        $saved = [IO.File]::ReadAllText($path) | ConvertFrom-Json
        if ($saved.version -ne 1 -or $saved.sid -ne $Site.Sid -or $saved.machine -ine $env:COMPUTERNAME -or
            $saved.wallpaperKind -ne 'String' -or (Get-FanMode $saved.fanXml $Site.Filter) -ne 'Original') {
            throw 'Wrong backup or machine.'
        }
        $null = Get-ConsoleWallpaperPath $saved.wallpaper
        return $saved
    }
    $fan = Get-FanTask $Site $null
    if ((Get-FanMode $fan.Xml $Site.Filter) -ne 'Original') { throw 'Missing original backup.' }
    $null = Get-WallpaperTask $Site $null
    $wall = Read-WallpaperValue $Site
    $null = Get-ConsoleWallpaperPath $wall
    $saved = [pscustomobject]@{version=1;sid=$Site.Sid;machine=$env:COMPUTERNAME;utc=[datetime]::UtcNow.ToString('o')
        fanXml=$fan.Xml;fanDacl=$fan.GetSecurityDescriptor(4);fanSecurity=$fan.GetSecurityDescriptor(7)
        wallpaper=$wall;wallpaperKind='String';wallpaperTaskExisted=$false}
    if (!$Create) { return $saved }
    $parent = [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Backup path cannot be a link.' }
    $temp = Join-Path $parent.FullName ([guid]::NewGuid().ToString('N')+'.tmp')
    try {
        $json = $saved | ConvertTo-Json -Depth 4
        $writer = [IO.File]::Open($temp,'CreateNew','Write','None')
        try {
            $bytes = [Text.Encoding]::UTF8.GetBytes($json)
            $writer.Write($bytes,0,$bytes.Length)
            $writer.Flush($true)
        } finally { $writer.Dispose() }
        [IO.File]::Move($temp,$path)
        if ([IO.File]::ReadAllText($path) -cne $json) { throw 'Backup verification failed.' }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
    Get-StartupBackup $Site
}

function Get-StartupState($Site,$Backup) {
    $fan = Get-FanTask $Site $Backup
    $task = Get-WallpaperTask $Site $Backup
    $value = Read-WallpaperValue $Site
    if ($null -ne $value -and $value -cne $Backup.wallpaper) { throw 'A different Wallpaper Engine Run entry exists.' }
    [pscustomobject]@{fan=(Get-FanMode $fan.Xml $Site.Filter);wallTask=($null -ne $task);wallRun=($null -ne $value)
        hasBackup=[IO.File]::Exists($Site.File)}
}

function Set-FanTrigger($Site,$Backup,[bool]$ConsoleOnly) {
    $fan = Get-FanTask $Site $Backup
    $newXml = Convert-FanTrigger $fan.Xml $Site.Filter $ConsoleOnly
    if ($newXml -ceq $fan.Xml) { return }
    if ($fan.State -in 2,4 -or $fan.GetInstances(0).Count) { throw 'FanControl startup task is busy. No edits.' }
    # TASK_UPDATE | TASK_DONT_ADD_PRINCIPAL_ACE | TASK_IGNORE_REGISTRATION_TRIGGERS.
    $null = $Site.Folder.RegisterTask('FanControl',$newXml,0x34,$Site.Sid,$null,3)
    $after = Get-FanTask $Site $Backup
    if (((Get-FanMode $after.Xml $Site.Filter) -eq 'Console') -ne $ConsoleOnly) { throw 'FanControl read-back failed.' }
}

function Add-WallpaperTask($Site,$Backup) {
    $path = Get-ConsoleWallpaperPath $Backup.wallpaper
    $definition = New-WallpaperDefinition $Site.Service $Site.Sid $path $Site.Filter
    # TASK_CREATE only, with no elevation and no registration triggers.
    $null = $Site.Folder.RegisterTaskDefinition($Site.WallTask,$definition,0x22,$Site.Sid,$null,3)
    if (!(Get-WallpaperTask $Site $Backup)) { throw 'Could not verify the new wallpaper task.' }
}

function Remove-WallpaperTask($Site,$Backup) {
    if (Get-WallpaperTask $Site $Backup) {
        if ((Read-WallpaperValue $Site) -cne $Backup.wallpaper) { throw 'Restore the Run entry before removing the task.' }
        $Site.Folder.DeleteTask($Site.WallTask,0)
    }
}

function Restore-StartupState($Site,$Backup) {
    # Also handles interruption after creating the task but before removing the Run value.
    $null = Get-StartupState $Site $Backup
    Set-FanTrigger $Site $Backup $false
    Set-WallpaperValue $Site $Backup $true
    Remove-WallpaperTask $Site $Backup
    $s = Get-StartupState $Site $Backup
    if ($s.fan -ne 'Original' -or $s.wallTask -or !$s.wallRun) { throw 'Restore verification failed.' }
    $s
}

function Enable-ConsoleStartup($Site,$Backup) {
    $s = Get-StartupState $Site $Backup
    if (!$s.hasBackup) { throw 'A verified on-disk backup is required.' }
    if ($s.fan -eq 'Console' -and $s.wallTask -and !$s.wallRun) { return $s }
    if ($s.fan -ne 'Original' -or $s.wallTask -or !$s.wallRun) { throw 'Interrupted setup. Run Restore before applying again.' }
    try {
        Add-WallpaperTask $Site $Backup
        Set-FanTrigger $Site $Backup $true
        Set-WallpaperValue $Site $Backup $false
        $s = Get-StartupState $Site $Backup
        if ($s.fan -ne 'Console' -or !$s.wallTask -or $s.wallRun) { throw 'Console-only setup was not confirmed.' }
        $s
    } catch {
        $failure = $_.Exception.Message
        try { $null = Restore-StartupState $Site $Backup }
        catch { throw "Apply failed: $failure. Restore needs attention: $($_.Exception.Message)" }
        throw "Apply failed and original startup was restored: $failure"
    }
}

function Test-StartupDefinition($Site,$Backup) {
    Assert-ConsoleEvents $Site.Filter
    $exe = Get-ConsoleWallpaperPath $Backup.wallpaper
    if (![IO.File]::Exists($exe) -or [Diagnostics.FileVersionInfo]::GetVersionInfo($exe).ProductName -ne 'Wallpaper Engine') {
        throw 'Wallpaper Engine path or product mismatch.'
    }
    $fan = Get-FanTask $Site $Backup
    if (![IO.File]::Exists($fan.Definition.Actions.Item(1).Path.Trim('"'))) { throw 'Missing FanControl executable.' }
    $test = $Site.Service.NewTask(0)
    $test.XmlText = Convert-FanTrigger $fan.Xml $Site.Filter $true
    if ($test.Triggers.Item(1).Subscription -cne $Site.Filter -or $test.Triggers.Item(1).Delay -ne 'PT30S') {
        throw 'Event trigger did not round-trip.'
    }
    $null = New-WallpaperDefinition $Site.Service $Site.Sid $exe $Site.Filter
}

function Invoke-ConsoleSetup([string]$Operation) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $admin = [Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    $writing = $Operation -in 'Apply','Restore'
    if ($writing -and !$admin) { throw 'Run this one-time setup as administrator under the same account. No tests need elevation.' }
    if (!('RdpStartup.ConsoleSetupIdentity' -as [type])) {
        Add-Type -Name ConsoleSetupIdentity -Namespace RdpStartup -MemberDefinition '[System.Runtime.InteropServices.DllImport("kernel32.dll")] public static extern uint WTSGetActiveConsoleSessionId();'
    }
    $id = [Diagnostics.Process]::GetCurrentProcess().SessionId
    if ($id -le 0 -or $id -ne [RdpStartup.ConsoleSetupIdentity]::WTSGetActiveConsoleSessionId()) {
        throw 'Only provision startup from the local console.'
    }
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $base = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RdpTestRunner-Startup'
    $site = [pscustomobject]@{Service=$service;Folder=$service.GetFolder('\');Sid=$identity.User.Value
        File=(Join-Path $base 'original.json');WallTask=('RdpTestRunner-Wallpaper-'+$identity.User.Value)
        RunPath='Software\Microsoft\Windows\CurrentVersion\Run';Filter=(New-ConsoleSubscription $identity.Name)}
    if ($Operation -eq 'Restore' -and ![IO.File]::Exists($site.File)) { throw 'No original backup.' }
    $backup = Get-StartupBackup $site -Create:($Operation -in 'Apply','Backup')
    if ($Operation -in 'Preview','Apply') { Test-StartupDefinition $site $backup }
    switch ($Operation) {
        'Restore' { Restore-StartupState $site $backup }
        'Apply' { Enable-ConsoleStartup $site $backup }
        default { Get-StartupState $site $backup }
    }
}

if ($MyInvocation.InvocationName -eq '.') { return }
if ($Prompt -and $Action -in 'Apply','Restore') {
    # Invoked only by the operator via the separate maintenance shortcut, never by the runner.
    $path = $PSCommandPath
    if ($path -notmatch '^[A-Za-z]:\\' -or $path.Contains('"')) { throw 'Expected a trusted local script.' }
    $params = @('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',('"'+$path+'"'),'-Action',$Action)
    $shell = if ($PSEdition -eq 'Core') { Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PowerShell\7\pwsh.exe' }
             else { Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe' }
    $p = Start-Process -FilePath $shell -ArgumentList $params -Verb RunAs -WindowStyle Hidden -Wait -PassThru
    if ($p.ExitCode) { throw 'Elevated configuration failed. Use an administrator PowerShell to view details.' }
    $Action = 'Status'
}
$gate = [Threading.Mutex]::new($false,'Local\RdpTestRunner.Lifecycle')
$held = $false
try {
    try { $held = $gate.WaitOne(3000) } catch [Threading.AbandonedMutexException] { $held = $true }
    if (!$held) { throw 'Runner is busy.' }
    Invoke-ConsoleSetup $Action | ConvertTo-Json -Compress
} finally {
    if ($held) { $gate.ReleaseMutex() }
    $gate.Dispose()
}
