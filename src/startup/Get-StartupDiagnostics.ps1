#requires -Version 5.1
# Optional read-only snapshot. Registrations are name-based leads, not proof of parentage.
[CmdletBinding()]
param([string[]]$Name,[switch]$Json)
$ErrorActionPreference = 'Stop'

function Get-StartupImage([string]$Command) {
    # Read only the direct image. Do not interpret shell arguments as startup programs.
    if ($Command -match '^\s*"([^"\r\n]+\.(?:exe|sys))"(?=\s|$)' -or
        $Command -match '^\s*([^"\s]+\.(?:exe|sys))(?=\s|$)') {
        $leaf = ($Matches[1] -split '[\\/]')[-1]
        if ($leaf -match '\A[^<>:"/\\|?*\x00-\x1f]+\.(exe|sys)\z') { $leaf.ToLowerInvariant() }
    }
}

function Add-StartupSource($Index,[string]$Image,[string]$Source) {
    if (!$Image) { return }
    if (!$Index.ContainsKey($Image)) { $Index[$Image] = @() }
    if ($Source -notin $Index[$Image]) { $Index[$Image] += $Source }
}

function Add-ManagedSource($Index,$Source,$Name,$Id) {
    if ($Id -cnotmatch '^[a-f0-9]{64}$') { throw 'Invalid startup reference.' }
    $file=Get-RdpLocalPath "$PSScriptRoot\startup\$Id.json"
    if ((Get-Item -LiteralPath $file).Length -gt 1MB -or (Get-FileHash -LiteralPath $file).Hash -ne $Id) {
        throw 'Cannot verify startup backup.'
    }
    $data=Read-RdpJson $file
    if ($data.Version -ne 1 -or $data.Name -cne $Name -or $data.Source -cne $Source -or
        $data.Sid -ne (Get-RdpExecutionIdentity).UserSid) { throw 'Changed startup entry.' }
    $image=Get-StartupImage ('"'+$data.Image+'"')
    if (!$image) { throw 'Unknown startup image.' }
    Add-StartupSource $Index $image "filtered$Source"
    $managedEntries[$Id]=$image
}

function Add-RunSource($Index,$Source,$Key,$Command) {
    if ($Source -eq 'userRun' -and $Key -eq 'PicPick Start' -and
        $Command -eq ('"' + $PSScriptRoot + '\picpick\PicPickStartup.exe"')) {
        Add-StartupSource $Index 'picpick.exe' 'managedPicPickRun'
    } elseif ($Source -eq 'userRun' -and $Command -cmatch ('^'+[regex]::Escape('"'+$PSScriptRoot+'\StartupFilter.exe" ')+'([a-f0-9]{64})$')) {
        Add-ManagedSource $Index 'Run' $Key $Matches[1]
    } else {
        Add-StartupSource $Index (Get-StartupImage $Command) $Source
    }
}

function Read-StartupRun($Index,$Hive,$Path,$Source) {
    $key = $Hive.OpenSubKey($Path)
    if (!$key) { return }
    try {
        foreach ($value in $key.GetValueNames()) {
            $command = $key.GetValue($value)
            if ($command -is [string]) { Add-RunSource $Index $Source $value $command }
        }
    } finally { $key.Dispose() }
}

function Read-StartupFolder($Index,[Environment+SpecialFolder]$Folder,$Source) {
    $path = [Environment]::GetFolderPath($Folder,'DoNotVerify')
    if (!$path) { return }
    if ($path -notmatch '^[A-Z]:\\') { throw 'Non-local startup folder.' }
    if (![IO.Directory]::Exists($path)) { return }
    $shell = $null
    foreach ($file in [IO.Directory]::EnumerateFiles($path)) {
        $image = $file
        if ([IO.Path]::GetExtension($file) -eq '.lnk') {
            if (!$shell) { $shell = New-Object -ComObject WScript.Shell }
            # Open existing links for their direct target only. Never Save or execute a link.
            $link = $shell.CreateShortcut($file)
            $image = $link.TargetPath
            if ($Source -eq 'userStartup' -and $image -eq "$PSScriptRoot\StartupFilter.exe") {
                Add-ManagedSource $Index 'Startup' ([IO.Path]::GetFileName($file)) $link.Arguments
                continue
            }
        }
        Add-StartupSource $Index (Get-StartupImage ('"'+$image+'"')) $Source
    }
}

function Add-StartupTask($Index,$Task,$Accounts) {
    if (!$Task.Enabled) { return }
    $def = $Task.Definition
    foreach ($trigger in $def.Triggers) {
        if ($trigger.Type -ne 9 -or !$trigger.Enabled -or
            ($trigger.UserId -and $trigger.UserId -notin $Accounts)) { continue }
        foreach ($action in $def.Actions) {
            if ($action.Type -ne 0 -or !$action.Path) { continue }
            $exe = [Environment]::ExpandEnvironmentVariables($action.Path).Trim().Trim('"')
            Add-StartupSource $Index (Get-StartupImage ('"'+$exe+'"')) 'logonTask'
        }
        break
    }
}

function Read-StartupTasks($Index) {
    $identity = Get-RdpExecutionIdentity
    $accounts = @($identity.UserSid,$identity.Account,[Environment]::UserName)
    $schedule = New-Object -ComObject Schedule.Service
    $schedule.Connect()
    $stack = [Collections.Stack]::new()
    $stack.Push($schedule.GetFolder('\'))
    while ($stack.Count) {
        $folder = $stack.Pop()
        foreach ($task in $folder.GetTasks(1)) { Add-StartupTask $Index $task $accounts }
        foreach ($sub in $folder.GetFolders(0)) { $stack.Push($sub) }
    }
}

# Current-user state is a diagnostic hint, never a policy or launch decision.
# The manifest Enabled attribute is only a declaration, not the user's choice.
function Get-PackagedStartupValue([string]$Family,[string]$TaskId) {
    $base='Software\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\SystemAppData'
    $key=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey("$base\$Family\$TaskId")
    if (!$key) { return }
    try {
        if ($key.GetValueKind('State') -eq [Microsoft.Win32.RegistryValueKind]::DWord) {
            $key.GetValue('State',$null,[Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
        }
    } finally { $key.Dispose() }
}

function Add-PackagedStartupTasks($Index,$Packages,$Partial,[string]$Family,[xml]$Manifest) {
    # Both desktop: and uap5: declarations use windows.startupTask.
    $xpath="//*[local-name()='Extension' and @Category='windows.startupTask']/*[local-name()='StartupTask']"
    foreach ($task in $Manifest.SelectNodes($xpath)) {
        $ext=$task.ParentNode
        $exe=$ext.GetAttribute('Executable')
        if (!$exe) {
            $app=$ext.SelectSingleNode("ancestor::*[local-name()='Application'][1]")
            if ($app) { $exe=$app.GetAttribute('Executable') }
        }
        $image=Get-StartupImage ('"'+$exe+'"')
        if (!$image) { $Partial.packagedStartup=$true; continue }
        $declared=switch ($task.GetAttribute('Enabled')) {
            { $_ -in 'true','1' } { $true }
            { $_ -in 'false','0' } { $false }
        }
        $id=$task.GetAttribute('TaskId')
        $state='unknown'
        if ($Family -match '\A[^\\/\x00-\x1f]{1,255}\z' -and $id -match '\A[^\\/\x00-\x1f]{1,255}\z') {
            try {
                $raw=Get-PackagedStartupValue $Family $id
                if ($raw -is [int] -and $raw -ge 0 -and $raw -le 4) {
                    $state=@('disabled','disabledByUser','enabled','disabledByPolicy','enabledByPolicy')[$raw]
                }
            } catch { $state='unknown' }
        }
        if ($state -eq 'unknown') { $Partial.packagedStartup=$true }
        Add-StartupSource $Index $image 'packagedStartup'
        if (!$Packages.ContainsKey($image)) { $Packages[$image]=@() }
        $Packages[$image]+=[pscustomobject]@{state=$state;manifestEnabled=$declared;protected=$true}
    }
}

function Read-PackagedStartupTasks($Index,$Packages,$Partial) {
    # Use the native system binary in this process. No module search or compatibility host.
    $dll=Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\Modules\Appx\Microsoft.Windows.Appx.PackageManager.Commands.Core.dll'
    if ($PSEdition -ne 'Core' -or ![IO.File]::Exists($dll)) { $Partial.packagedStartup=$true; return }
    $module=Import-Module -Name $dll -Scope Local -PassThru -Cmdlet Get-AppxPackage,Get-AppxPackageManifest -ErrorAction Stop
    $list=$module.ExportedCmdlets['Get-AppxPackage']
    $read=$module.ExportedCmdlets['Get-AppxPackageManifest']
    foreach ($package in (& $list -PackageTypeFilter Main,Optional -ErrorAction Stop)) {
        try {
            $manifest=& $read -Package $package.PackageFullName -ErrorAction Stop
            Add-PackagedStartupTasks $Index $Packages $Partial $package.PackageFamilyName $manifest
        } catch { $Partial.packagedStartup=$true }
    }
}

function Add-StartupService($Index,$ImagePath,$Type) {
    $image = Get-StartupImage $ImagePath
    if (!$image -or !$Index.ContainsKey($image)) { return }
    if ($Type -band 3) { Add-StartupSource $Index $image 'driver' }
    elseif ($Type -band 48) { Add-StartupSource $Index $image 'service' }
}

function Read-StartupServices($Index,$Partial) {
    # Restrict machine-wide service and driver hints to images already of interest.
    $services = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Services')
    try {
        foreach ($key in $services.GetSubKeyNames()) {
            $entry = $null
            try {
                $entry = $services.OpenSubKey($key)
                if (!$entry -or $entry.GetValue('Start') -notin 0,1,2) { continue }
                Add-StartupService $Index $entry.GetValue('ImagePath') $entry.GetValue('Type')
            } catch { $Partial.services = $true }
            finally { if ($entry) { $entry.Dispose() } }
        }
    } finally { $services.Dispose() }
}

function Get-StartupOwner {
    if (![IO.File]::Exists("$PSScriptRoot\runner.json")) { return }
    $config = Get-RdpConfiguration
    $identity = Get-RdpExecutionIdentity
    if ($config.stateRoot -ne "$PSScriptRoot\state" -or !(Test-RdpAutoOrigin $config $identity)) { return }
    $live = Get-RdpLiveHost (Get-RdpHostPath $config $identity)
    if (!$live -or $live.session -le 0 -or $live.session -eq $identity.Session -or
        $live.session -ne [RdpTest.ChildSession]::Id() -or $live.logonFileTime -le 0) { return }
    $valid = @(Get-IsolatedTestSessions | Where-Object {
        $_.Id -eq $live.session -and !$_.Error -and $_.State -eq 0 -and $_.Protocol -eq 2 -and
        $_.UserSid -eq $identity.UserSid
    })
    if ($valid.Count -ne 1 -or (Get-RdpLogonTime $live.session) -ne $live.logonFileTime) { return }
    $signal = $null
    if ([Threading.EventWaitHandle]::TryOpenExisting("Global\RdpTestRunner.Managed.$($live.session).$($live.token)",[ref]$signal)) {
        try { if ($signal.WaitOne(0)) { $live } } finally { $signal.Dispose() }
    }
}

function Read-StartupProcesses($Session,$Partial) {
    foreach ($proc in [Diagnostics.Process]::GetProcesses()) {
        try {
            if ($proc.SessionId -ne $Session) { continue }
            $image = Get-StartupImage ('"'+$proc.ProcessName+'.exe"')
            if (!$image) { continue }
            $path = $null
            try { $path = $proc.MainModule.FileName } catch [ComponentModel.Win32Exception] { }
            [pscustomobject]@{ image=$image; bytes=$proc.WorkingSet64
                system=($path -and ($path -eq "$env:windir\explorer.exe" -or
                         $path.StartsWith("$env:windir\System32\",[StringComparison]::OrdinalIgnoreCase) -or
                         $path.StartsWith("$env:windir\SystemApps\",[StringComparison]::OrdinalIgnoreCase))) }
        } catch { $Partial.processes = $true }
        finally { $proc.Dispose() }
    }
}

function Read-StartupSkip {
    $path = "$PSScriptRoot\picpick\last-skip.json"
    if (![IO.File]::Exists($path)) { return }
    $file = Get-RdpLocalPath $path
    if ([IO.FileInfo]::new($file).Length -gt 256) { throw 'Oversize skip receipt.' }
    Read-RdpJson $file
}

function Get-StartupSample($Partial) {
    $before = Get-StartupOwner
    if (!$before) { return }
    # The helper reports a skipped startup attempt. A later manual start can
    # still appear in the same snapshot. Never treat a missing PID as proof.
    $skip = $false
    try {
        $receipt = Read-StartupSkip
        if ($null -ne $receipt) {
            if (!(Test-IsolatedInteger $receipt.session) -or !(Test-IsolatedInteger $receipt.logonFileTime)) {
                throw 'Malformed skip receipt.'
            }
            $skip = $receipt.session -eq $before.session -and $receipt.logonFileTime -eq $before.logonFileTime
        }
    } catch { $partial.picPickSkip = $true; $skip = $null }
    $skips=@{}
    foreach ($key in $managedEntries.Keys) {
        $name=$managedEntries[$key]
        $file="$PSScriptRoot\startup\$key.skip.json"
        try {
            $recorded=$false
            if ([IO.File]::Exists($file)) {
                $safe=Get-RdpLocalPath $file
                if ([IO.FileInfo]::new($safe).Length -gt 256) { throw 'Oversize skip receipt.' }
                $r=Read-RdpJson $safe
                if (!(Test-IsolatedInteger $r.session) -or !(Test-IsolatedInteger $r.logonFileTime)) { throw 'Invalid skip receipt.' }
                $recorded=$r.session -eq $before.session -and $r.logonFileTime -eq $before.logonFileTime
            }
            if (!$skips.ContainsKey($name) -or $recorded) { $skips[$name]=$recorded }
        } catch { $Partial.startupSkip=$true; if (!$skips[$name]) { $skips[$name]=$null } }
    }
    $rows = @(Read-StartupProcesses $before.session $Partial)
    $after = Get-StartupOwner
    if (!$after -or $after.session -ne $before.session -or $after.token -cne $before.token -or
        $after.logonFileTime -ne $before.logonFileTime) {
        $Partial.desktopChanged = $true
        return
    }
    [pscustomobject]@{ session=$before.session; rows=$rows; picPickSkipped=$skip; skips=$skips }
}

# Last managed login, independent of the live child-process snapshot.
# Look up only names already in the report, never enumerate console apps here.
function Get-StartupNameKey([string]$Image) {
    $hash=[Security.Cryptography.SHA256]::Create()
    try { [Convert]::ToBase64String($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($Image.ToUpperInvariant()))) }
    finally { $hash.Dispose() }
}

function Convert-LoginImpact($Data,$Receipt,[int]$Origin,$Items) {
    $report=$Data.loginImpact
    if (!$report) { return }
    # Reconnection rotates the viewer token, but does not create a new startup sample.
    $ownerKey=Get-StartupNameKey $Receipt.token
    if ($Receipt.recoveries -gt 0) {
        if ($Receipt.loginOwnerKey -isnot [string] -or $Receipt.loginOwnerKey -cnotmatch '\A[A-Za-z0-9+/]{43}=\z') { throw 'Invalid original login.' }
        $ownerKey=$Receipt.loginOwnerKey
    }
    foreach ($number in $Data.origin,$Data.session,$Data.logonFileTime,$Data.sampledUtc,$Data.elapsed,
        $report.comparisons,$report.unreadable,$Receipt.session,$Receipt.logonFileTime) {
        if (!(Test-IsolatedInteger $number) -or $number -lt 0) { throw 'Invalid login observation.' }
    }
    if ($Origin -le 0 -or $Data.origin -ne $Origin -or $Data.session -eq $Origin -or $Data.session -le 0 -or
        $Data.session -ne $Receipt.session -or $Data.logonFileTime -le 0 -or $Data.logonFileTime -ne $Receipt.logonFileTime -or
        $Receipt.token -isnot [string] -or $Receipt.token -cnotmatch '\A[a-f0-9]{32}\z' -or $report.ownerKey -isnot [string] -or $report.ownerKey -cne $ownerKey -or
        $Data.sampledUtc -lt $Data.logonFileTime -or $Data.sampledUtc -gt [DateTime]::UtcNow.AddMinutes(1).ToFileTimeUtc() -or
        $report.comparisons -lt 1 -or $report.comparisons -gt 128 -or $report.changes -isnot [array] -or
        $report.changes.Count -gt 128 -or $report.limited -isnot [bool] -or $report.finished -isnot [bool] -or
        ($report.finished -and $Data.elapsed -lt 45000)) { throw 'Unbound login observation.' }
    $names=[Collections.Generic.Dictionary[string,string]]::new([StringComparer]::Ordinal)
    foreach ($item in $Items) { $names[(Get-StartupNameKey $item.name)]=$item.name }
    $matched=@(foreach ($change in $report.changes) {
        if ($change.nameKey -isnot [string] -or $change.nameKey -cnotmatch '\A[A-Za-z0-9+/]{43}=\z' -or
            $change.kind -isnot [string] -or $change.kind -cnotin 'started','exited','replaced' -or
            !(Test-IsolatedInteger $change.observedMs) -or $change.observedMs -lt 0 -or $change.observedMs -gt $Data.elapsed) {
            throw 'Invalid login change.'
        }
        if ($names.ContainsKey($change.nameKey)) {
            [pscustomobject]@{name=$names[$change.nameKey];kind=$change.kind;observedMs=$change.observedMs}
        }
    })
    [pscustomobject]@{ scope='lastManagedLogin'; sessionId=$Data.session
        sampledUtc=[datetime]::FromFileTimeUtc($Data.sampledUtc).ToString('o')
        elapsedMs=$Data.elapsed; comparisons=$report.comparisons; finished=$report.finished
        limited=($report.limited -or $report.unreadable -gt 0); unreadablePeak=$report.unreadable
        changes=$matched }
}

function Read-LoginImpact($Items) {
    if (![IO.File]::Exists("$PSScriptRoot\runner.json")) { return }
    $config=Get-RdpConfiguration
    $identity=Get-RdpExecutionIdentity
    if ($config.stateRoot -ne "$PSScriptRoot\state" -or !(Test-RdpAutoOrigin $config $identity)) { return }
    $path=Get-RdpHostPath $config $identity
    $file="$PSScriptRoot\state\desktops\startup.json"
    if (![IO.File]::Exists($path) -or ![IO.File]::Exists($file)) { return }
    $safe=Get-RdpLocalPath $file
    # Let the viewer publish a newer generation while reading this one.
    $inputFile=[IO.File]::Open($safe,'Open','Read',([IO.FileShare]::Read -bor [IO.FileShare]::Delete))
    try {
        if ($inputFile.Length -gt 262144) { throw 'Oversize startup sample.' }
        $reader=[IO.StreamReader]::new($inputFile)
        try { $data=ConvertFrom-RdpJson $reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $inputFile.Dispose() }
    $receipt=Read-RdpHostReceipt (Get-RdpLocalPath $path)
    Convert-LoginImpact $data $receipt $identity.Session $Items
}

function Get-StartupReport([string[]]$Names) {
    $managedEntries = @{}
    $index = @{}
    $partial = @{}
    # -File passes comma-separated values as one string.
    $selected = foreach ($leaf in $(if ($Names) { $Names -split ',' })) {
        $leaf = $leaf.Trim()
        if ($leaf -notmatch '\A[^<>:"/\\|?*\x00-\x1f]{1,255}\z') { throw 'Expected image names only.' }
        if ($leaf -notmatch '\.(exe|sys)$') { $leaf += '.exe' }
        $leaf.ToLowerInvariant()
    }
    $run = 'Software\Microsoft\Windows\CurrentVersion\Run'
    try { Read-StartupRun $index ([Microsoft.Win32.Registry]::CurrentUser) $run 'userRun' }
    catch { $partial.userRun = $true }
    foreach ($path in $run,$run.Replace('Software\', 'Software\WOW6432Node\')) {
        try { Read-StartupRun $index ([Microsoft.Win32.Registry]::LocalMachine) $path 'machineRun' }
        catch { $partial.machineRun = $true }
    }
    try { Read-StartupFolder $index Startup 'userStartup' } catch { $partial.userStartup = $true }
    try { Read-StartupFolder $index CommonStartup 'commonStartup' } catch { $partial.commonStartup = $true }
    try { Read-StartupTasks $index } catch { $partial.logonTask = $true }
    $packages = @{}
    try { Read-PackagedStartupTasks $index $packages $partial } catch { $partial.packagedStartup = $true }
    $sample = $null
    try { $sample = Get-StartupSample $partial } catch { $partial.desktop = $true }
    foreach ($row in $sample.rows) {
        if (!$index.ContainsKey($row.image)) { $index[$row.image] = @() }
        if ($row.system) { Add-StartupSource $index $row.image 'systemComponent' }
    }
    foreach ($key in $selected) { if (!$index.ContainsKey($key)) { $index[$key] = @() } }
    try { Read-StartupServices $index $partial } catch { $partial.services = $true }
    $items = foreach ($image in $index.Keys | Sort-Object) {
        if ($selected -and $image -notin $selected) { continue }
        $rows = @($sample.rows | Where-Object image -eq $image)
        [pscustomobject]@{ name=$image
            sources=@(if ($index[$image].Count) { $index[$image] | Sort-Object } else { 'unknown' })
            packagedTasks=@(if ($packages.ContainsKey($image)) { $packages[$image] })
            instances=$(if ($sample) { $rows.Count })
            skipRecorded=$(if ($sample -and $sample.skips.ContainsKey($image)) { $sample.skips[$image] }
                           elseif ($image -eq 'picpick.exe' -and $sample) { $sample.picPickSkipped })
            workingSetBytes=$(if ($sample) { [long]($rows.bytes | Measure-Object -Sum).Sum })
        }
    }
    $impact=$null
    try { $impact=Read-LoginImpact $items } catch { $partial.loginImpact=$true }
    [pscustomobject]@{ loginImpact=$impact; scope=$(if ($sample) { 'managed' } else { 'registrationsOnly' })
        sessionId=$sample.session; partialSources=@($partial.Keys | Sort-Object); items=@($items) }
}

if ($MyInvocation.InvocationName -eq '.') { return }
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\Session.ps1"
. "$PSScriptRoot\AutoDesktop.ps1"
$result = Get-StartupReport $Name
if ($Json) { $result | ConvertTo-Json -Depth 5 } else { $result }
