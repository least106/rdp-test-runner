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
            instances=$(if ($sample) { $rows.Count })
            skipRecorded=$(if ($sample -and $sample.skips.ContainsKey($image)) { $sample.skips[$image] }
                           elseif ($image -eq 'picpick.exe' -and $sample) { $sample.picPickSkipped })
            workingSetBytes=$(if ($sample) { [long]($rows.bytes | Measure-Object -Sum).Sum })
        }
    }
    [pscustomobject]@{ scope=$(if ($sample) { 'managed' } else { 'registrationsOnly' })
        sessionId=$sample.session; partialSources=@($partial.Keys | Sort-Object); items=@($items) }
}

if ($MyInvocation.InvocationName -eq '.') { return }
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\Session.ps1"
. "$PSScriptRoot\AutoDesktop.ps1"
$result = Get-StartupReport $Name
if ($Json) { $result | ConvertTo-Json -Depth 5 } else { $result }
