#requires -Version 5.1
# Upgrade stock releases using the data shipped with this updater. Registration changes require an explicit selection.
param([Parameter(Mandatory)][string]$InstallRoot,
    [ValidateSet('Keep','Windowless','Legacy')][string]$WorkerHost='Keep',
    [switch]$NoWait,
    [ValidateRange(1,7200)][int]$QueueTimeoutSeconds=7200)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\Session.ps1"
. "$PSScriptRoot\AutoDesktop.ps1"
$root = (Get-Item -LiteralPath $InstallRoot).FullName
if ($root -notmatch '^[a-zA-Z]:\\' -or (Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) {
    throw 'Expected a trusted local runner directory.'
}
$configHash=(Get-FileHash -LiteralPath "$root\runner.json" -Algorithm SHA256).Hash
$config = Read-RdpJson "$root\runner.json"
if ($config.version -ne 1 -or $config.stateRoot -ine "$root\state") { throw 'Unexpected installation.' }
. "$PSScriptRoot\UpgradeHistory.ps1"
$currentVersion=Get-RdpRunnerVersion
$coreVersions=@($currentVersion,[version]'0.4.4.0',[version]'0.4.3.0',[version]'0.4.2.0',[version]'0.4.1.0',[version]'0.4.0.0') + @(0..22 | ForEach-Object { [version]"0.3.$_.0" })
$history=Read-RdpUpgradeHistory "$PSScriptRoot\UpgradeHistory.json"
$old=$history.sources
function Get-NormalizedHash([string]$Path) {
    Get-RdpSourceDigest ([IO.File]::ReadAllText($Path))
}
function Test-StockBinaryVersion([version]$Version,[int]$MinimumBuild) {
    if ($Version -in $coreVersions) { return $true }
    $Version.Major -eq 0 -and $Version.Minor -eq 2 -and $Version.Build -ge $MinimumBuild -and
        $Version.Revision -eq 0 -and $Version -le [version]'0.2.21.0'
}
function Set-WorkerHost {
    if ($WorkerHost -eq 'Keep') { return }
    $current = Get-RdpTask $config $root
    if (Test-RdpTaskBusy $current) { throw 'The worker became busy. Retry the action switch when idle.' }
    $definition = $current.Definition
    $action = $definition.Actions.Item(1)
    $path = if ($WorkerHost -eq 'Windowless') { Join-Path $root 'RdpDesktop.exe' } else { Get-RdpLegacyPowerShell }
    if ($action.Path -ieq $path) { return }
    $rights = $current.GetSecurityDescriptor(4)
    $action.Path = $path
    $action.Arguments = if ($WorkerHost -eq 'Windowless') { '--worker "$(Arg0)"' } else { Get-RdpActionArguments $root }
    # TASK_UPDATE | TASK_DONT_ADD_PRINCIPAL_ACE | TASK_IGNORE_REGISTRATION_TRIGGERS
    $null = $service.GetFolder('\').RegisterTaskDefinition($config.taskName,$definition,52,$config.targetSid,$null,3,$rights)
    $verified = Get-RdpTask $config $root
    if ($verified.Definition.Actions.Item(1).Path -ine $path -or $verified.GetSecurityDescriptor(4) -cne $rights) {
        throw 'Check the scheduled action and permissions after updating.'
    }
    [Console]::Error.WriteLine("Worker host: $WorkerHost")
}
# The update process runs from the new package, never from a queued command
# line or the files it replaces. No background service or extra worker task.
function Get-UpdateHash([string]$Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash
}

function Assert-UpdateDirectory([string]$Path) {
    [void][IO.Directory]::CreateDirectory($Path)
    if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) {
        throw "Linked update directory: $Path"
    }
}

function Test-UpdatedRunner {
    foreach ($name in $old.Keys) {
        if ((Get-NormalizedHash "$root\$name") -cne (Get-NormalizedHash "$PSScriptRoot\$name")) {
            throw "Self-check source mismatch: $name"
        }
    }
    foreach ($name in $images) {
        $assembly=[Reflection.AssemblyName]::GetAssemblyName("$root\$name")
        if ($assembly.Version -ne $currentVersion -or
            $assembly.Name -cne [IO.Path]::GetFileNameWithoutExtension($name)) {
            throw "Self-check assembly mismatch: $name"
        }
    }
    if ((Get-UpdateHash "$root\runner.json") -cne $configHash) { throw 'Installation settings changed.' }
    # Load the installed scripts and DLL in a fresh process. The updater has
    # its own in-memory copy of the queue types and cannot validate a reload.
    $json=& (Get-RdpPowerShell) -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$root\rdp-test.ps1" selfcheck
    if ($LASTEXITCODE -ne 0) { throw 'Installed CLI failed its offline self-check.' }
    $check=ConvertFrom-RdpJson ($json -join ' ')
    if ($check.state -cne 'verified' -or $check.version -cne $currentVersion.ToString()) {
        throw 'Installed CLI reported a different core version.'
    }
    $result.selfCheck=$true
}

function Save-UpdateBackup {
    $hashes=[ordered]@{}
    Assert-UpdateDirectory $saved
    Assert-UpdateDirectory "$saved\probe"
    foreach ($name in @($old.Keys)+$images) {
        $path=Join-Path $root $name
        $hashes[$name]=$null
        if (![IO.File]::Exists($path)) { continue }
        if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw "Linked file: $name" }
        $hashes[$name]=Get-UpdateHash $path
        [IO.File]::Copy($path,"$saved\$name")
        if ((Get-UpdateHash "$saved\$name") -cne $hashes[$name]) { throw "Backup mismatch: $name" }
    }
    Write-RdpJson "$directory\backup.json" @{id=$result.id;files=$hashes;configuration=$configHash}
    $result.backup=$saved
    return $hashes
}

function Set-UpdateFile([string]$Name,[string]$Previous,[string]$Replacement) {
    $from=Join-Path $stage $Name
    $to=Join-Path $root $Name
    # Retry only a single uncommitted replacement, never the upgrade or
    # self-check. Revalidate both files after a sharing or removal conflict.
    try {
        Invoke-RdpReceiptIO {
            if (([IO.File]::GetAttributes($from) -band [IO.FileAttributes]::ReparsePoint) -or
                ([IO.File]::GetAttributes($to) -band [IO.FileAttributes]::ReparsePoint) -or
                (Get-UpdateHash $to) -cne $Previous -or (Get-UpdateHash $from) -cne $Replacement) {
                throw "Changed during upgrade: $Name"
            }
            [IO.File]::Replace($from,$to,[System.Management.Automation.Language.NullString]::Value)
        }
    } catch [IO.IOException] {
        $errorCode=$_.Exception.GetBaseException().HResult -band 0xffff
        throw "Cannot replace $Name (Win32 $errorCode). $($_.Exception.Message)"
    }
}

function Restore-UpdateBackup($Installed,$Hashes,$Prepared) {
    $failed=@()
    for ($i=$Installed.Count-1; $i -ge 0; $i--) {
        $name=$Installed[$i]
        try {
            if ($Hashes[$name]) {
                $copy="$stage\$name"
                [IO.File]::Copy("$saved\$name",$copy)
                Set-UpdateFile $name $Prepared[$name] $Hashes[$name]
                if ((Get-UpdateHash "$root\$name") -cne $Hashes[$name]) { throw 'Verification failed.' }
            } else {
                if ((Get-UpdateHash "$root\$name") -cne $Prepared[$name]) { throw "Changed during rollback: $name" }
                [IO.File]::Delete("$root\$name")
            }
        } catch { $failed+=$name }
    }
    if ($failed.Count) {
        $result.state='rollbackFailed'
        $result.failedFiles=$failed
        if ([IO.Directory]::Exists($inbox) -and !(Test-RdpQueuePaused $inbox)) {
            Write-RdpJson "$inbox\queue.pause.json" @{id=$result.id;reason='rollbackFailed'}
        }
        throw "Incomplete rollback: $failed. Check $saved before resuming."
    }
    $result.state='rolledBack'
    $result.rolledBack=$true
}

function Enter-UpdateLease([string]$Path) {
    $watch=[Diagnostics.Stopwatch]::StartNew()
    do {
        try { return [IO.File]::Open($Path,'Open','Read','None') }
        catch [IO.IOException] {
            if (($_.Exception.HResult -band 65535) -notin 32,33 -or $NoWait) { throw }
            Start-Sleep -Milliseconds 50
        }
    } while ($watch.ElapsedMilliseconds -lt 2000)
    throw 'Another dispatcher still holds the shared desktop lock.'
}

function Invoke-RunnerUpdate {
    $gate=Enter-RdpLifecycle
    $lease=$null
    $sandboxLease=$null
    try {
        if ((Get-UpdateHash "$root\runner.json") -cne $configHash) { throw 'Configuration changed while waiting.' }

        $service = New-Object -ComObject Schedule.Service
        $service.Connect()
        $task = $service.GetFolder('\').GetTask($config.taskName)
        if ($task.Definition.Actions.Item(1).WorkingDirectory -ine $root -or (Test-RdpTaskBusy $task)) {
            throw 'Check the task path and wait for active jobs before updating.'
        }
        if (Test-RdpUpdateViewer $config $identity) { throw 'Wait for the managed desktop to release before updating.' }
        if ($slot) {
            $task=Get-RdpTask $config $root
            $turns=@(Get-RdpTurns $config $identity $inbox)
            if (!$turns.Count -or $turns[0].id -cne $slot.id -or !$turns[0].queueTicket.Local -or
                !(Test-RdpUpdateTurn $turns[0]) -or (Test-RdpQueuePaused $inbox)) {
                throw 'Update no longer owns the queue head.'
            }
        } elseif ([IO.Directory]::Exists($inbox) -and
            ((Test-RdpQueuePaused $inbox) -or @(Get-RdpTurns $config $identity $inbox).Count)) {
            throw 'Wait for the queue to drain before upgrading.'
        }
        # The queue probe is advisory. Hold the real shared file exclusively
        # across backup, activation, self-check and any rollback.
        if ($config.sharedLockFile) {
            $lease=Enter-UpdateLease $config.sharedLockFile
        }
        $background=Join-Path $config.stateRoot 'background'
        if([IO.Directory]::Exists($background)){
            Assert-UpdateDirectory $background
            $file=Join-Path $background 'instance.lock'
            if([IO.File]::Exists($file) -and ([IO.File]::GetAttributes($file) -band [IO.FileAttributes]::ReparsePoint)){
                throw 'Linked sandbox lock.'
            }
            $sandboxLease=[IO.File]::Open($file,'OpenOrCreate','ReadWrite','None')
            if([IO.File]::Exists("$background\owner.json")){throw 'Wait for the original sandbox release.'}
        }
        $probeDir=Join-Path $root 'probe'
        if ((Test-Path -LiteralPath $probeDir) -and (![IO.Directory]::Exists($probeDir) -or
            ((Get-Item -LiteralPath $probeDir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint))) {
            throw 'Expected an unlinked probe directory.'
        }
        # Remember the exact preflight contents, including absence. The five
        # compilations below can outlive an edit to a local installation.
        $original=@{}
        foreach ($name in @($old.Keys)+$images) {
            $path=Join-Path $root $name
            $original[$name]=$null
            if (![IO.File]::Exists($path)) { continue }
            if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw "Link rejected: $name" }
            $original[$name]=Get-UpdateHash $path
        }
        $changes = @(foreach ($name in $old.Keys) {
            $path = Join-Path $root $name
            $expected = Get-NormalizedHash "$PSScriptRoot\$name"
            $current = $null
            if (Test-Path -LiteralPath $path) {
                if ((Get-Item -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Link rejected: $name" }
                $current = Get-NormalizedHash $path
                if ($current -eq $expected) { continue }
            }
            if ($old[$name] -notcontains $current) { throw "Missing or modified file: $name. No files updated." }
            $name
        })
        if ($WorkerHost -ne 'Keep') { $null = Get-RdpTask $config $root }
        $binary = Join-Path $root 'RdpDesktop.exe'
        $review = Join-Path $root 'RdpCleanup.exe'
        if (Test-Path -LiteralPath $review) {
            if (((Get-Item -LiteralPath $review).Attributes -band [IO.FileAttributes]::ReparsePoint) -or

                !(Test-StockBinaryVersion ([Reflection.AssemblyName]::GetAssemblyName($review).Version) 8) -or
                ![IO.File]::Exists("$root\ExitReview.cs")) { throw 'Unexpected exit review helper. No files updated.' }
        }
        $core = Join-Path $root 'RdpCore.dll'
        $hasCore = Test-Path -LiteralPath $core
        if ($hasCore -and (((Get-Item -LiteralPath $core -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            [Reflection.AssemblyName]::GetAssemblyName($core).Version -notin $coreVersions -or
            [Reflection.AssemblyName]::GetAssemblyName($core).Name -cne 'RdpCore')) {
            throw 'Unexpected existing RdpCore.dll. No files updated.'
        }
        $upgrade = Test-Path -LiteralPath $binary
        $startupCurrent=$true
        $startupVersions=@($coreVersions | Where-Object { $_ -ge [version]'0.3.3.0' })
        foreach ($tool in 'StartupManager','StartupFilter') {
            $file=Join-Path $root "$tool.exe"
            if (![IO.File]::Exists($file)) { $startupCurrent=$false; continue }
            if ((Get-Item -LiteralPath $file -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw "Unexpected link for $tool."
            }
            $assembly=[Reflection.AssemblyName]::GetAssemblyName($file)
            if ($assembly.Version -ne $currentVersion) { $startupCurrent=$false }
            if ($assembly.Name -cne $tool -or $assembly.Version -notin $startupVersions -or
                ![IO.File]::Exists("$root\$tool.cs")) { throw "Unexpected existing $tool.exe." }
        }
        if ($upgrade) {
            if ((Get-Item -LiteralPath $binary).Attributes -band [IO.FileAttributes]::ReparsePoint) {
                throw 'Linked desktop host. No files updated.'
            }
            $version = [Reflection.AssemblyName]::GetAssemblyName($binary).Version
            if ($startupCurrent -and $hasCore -and [Reflection.AssemblyName]::GetAssemblyName($core).Version -eq $currentVersion -and !$changes.Count -and $version -eq $currentVersion -and [IO.File]::Exists($review) -and
                [Reflection.AssemblyName]::GetAssemblyName($review).Version -eq $currentVersion) {
                Test-UpdatedRunner
                $result.state='unchanged'
                return
            }
            if (!(Test-StockBinaryVersion $version 1) -or !(Test-Path -LiteralPath (Join-Path $root 'HostMain.cs'))) {
                throw 'Unexpected existing RdpDesktop.exe. Check the installation. No files updated.'
            }
        }
        # Stage every file in the protected installation directory. A locked image
        # or failed copy must not leave a mixed set of scripts and assemblies.
        $stage=Join-Path $root ('upgrade-'+[guid]::NewGuid().ToString('N'))
        $saved=Join-Path $directory 'backup'
        $installed=[Collections.Generic.List[string]]::new()
        # Switch the version-checking loader directly before its matching DLL.
        $files=@($changes | Where-Object { $_ -ne 'Session.ps1' })
        if ($changes -contains 'Session.ps1') { $files+='Session.ps1' }
        $files+=$images
        try {
            Assert-UpdateDirectory "$stage\probe"
            New-RdpCoreBinary "$stage\RdpCore.dll"
            New-RdpDesktopBinary "$stage\RdpDesktop.exe"
            New-RdpDesktopBinary "$stage\RdpCleanup.exe" -ExitReview
            New-RdpStartupTools $stage
            foreach ($name in $changes) { [IO.File]::Copy("$PSScriptRoot\$name","$stage\$name") }
            foreach ($name in $package.Keys) {
                if ($package[$name] -cne (Get-UpdateHash "$PSScriptRoot\$name")) { throw "Package changed while staging: $name" }
            }
            $prepared=@{}
            foreach ($name in $files) {
                $prepared[$name]=Get-UpdateHash "$stage\$name"
                if ($package.ContainsKey($name) -and $prepared[$name] -cne $package[$name]) { throw "Staged file changed: $name" }
            }
            $hashes=Save-UpdateBackup
            foreach ($name in $original.Keys) {
                if ($hashes[$name] -cne $original[$name]) { throw "Changed during upgrade: $name" }
            }
            if (![IO.Directory]::Exists($probeDir)) { $null=[IO.Directory]::CreateDirectory($probeDir) }
            if (Test-RdpTaskBusy $task) { throw 'Worker became busy before upgrade.' }
            foreach ($name in $files) {
                $path=Join-Path $root $name
                if ($hashes[$name]) {
                    Set-UpdateFile $name $hashes[$name] $prepared[$name]
                } else { [IO.File]::Move("$stage\$name",$path) }
                $installed.Add($name)
            }
            Test-UpdatedRunner
            $result.state='updated'
            $result.changed=$changes.Count
        } catch {
            $cause=$_.Exception.Message
            if ($installed.Count) {
                try { Restore-UpdateBackup $installed $hashes $prepared }
                catch { throw "Upgrade failed ($cause). $($_.Exception.Message)" }
            }
            throw
        } finally {
            foreach ($name in $files) {
                if ([IO.File]::Exists("$stage\$name")) { [IO.File]::Delete("$stage\$name") }
            }
            if ([IO.Directory]::Exists("$stage\probe")) { [IO.Directory]::Delete("$stage\probe") }
            if ([IO.Directory]::Exists($stage)) { [IO.Directory]::Delete($stage) }
        }
    } finally {
        if ($sandboxLease) { $sandboxLease.Dispose() }
        if ($lease) { $lease.Dispose() }
        Exit-RdpLifecycle $gate
    }
}


. "$PSScriptRoot\Queue.ps1"
$images=@('RdpCore.dll','RdpCleanup.exe','RdpDesktop.exe','StartupFilter.exe','StartupManager.exe')
$identity=Get-RdpExecutionIdentity
$inbox="$root\state\inbox\$($identity.UserSid)"
$slot=$null
$id=[guid]::NewGuid().ToString('N')
$directory="$root\state\updates\$id"
foreach ($folder in "$root\state","$root\state\updates",$directory) { Assert-UpdateDirectory $folder }
$result=[ordered]@{id=$id;mode='update';version=$currentVersion.ToString(3);submitterSid=$identity.UserSid
    state='failed';exitCode=1;queuedAt=[DateTimeOffset]::UtcNow.ToString('o');startedAt=$null;finishedAt=$null
    selfCheck=$false;rolledBack=$false;backup=$null}
[Console]::Error.WriteLine("Update $id -> $directory")
try {
    $package=@{'UpgradeHistory.json'=$history.hash}
    foreach ($name in $old.Keys) { $package[$name]=Get-UpdateHash "$PSScriptRoot\$name" }
    # Only installations with a shared FIFO and a registered, limited
    # submitter can queue. Older installations retain the idle-only checks.
    if (!$NoWait -and $config.submitterSids -contains $identity.UserSid -and
        [IO.Directory]::Exists($inbox) -and [IO.File]::Exists("$root\RdpCore.dll")) {
        $slot=Enter-RdpLocalTurn $config $identity $id refresh rdp-test-runner update -UpdateRoot $root -TimeoutSeconds $QueueTimeoutSeconds
        $result.queuedAt=$slot.queuedAt
        $result.sequence=$slot.sequence
    }
    $result.startedAt=[DateTimeOffset]::UtcNow.ToString('o')
    foreach ($name in $package.Keys) {
        if ($package[$name] -cne (Get-UpdateHash "$PSScriptRoot\$name")) {
            throw "Package changed while queued: $name"
        }
    }
    Invoke-RunnerUpdate
    # Registration is a separate, explicit operation. Never undo a verified
    # installation if an operator-requested action change cannot be verified.
    if ($WorkerHost -ne 'Keep') {
        $actionGate=Enter-RdpLifecycle
        try {
            $service = New-Object -ComObject Schedule.Service
            $service.Connect()
            Set-WorkerHost
        } catch { $result.state='hostChangeFailed'; throw }
        finally { Exit-RdpLifecycle $actionGate }
    }
    $result.exitCode=0
} catch {
    $result.error=$_.Exception.Message
    if ($result.state -ceq 'failed' -and $_.Exception.GetBaseException() -is [TimeoutException]) { $result.exitCode=124; $result.state='timedOut' }
    throw
} finally {
    $result.finishedAt=[DateTimeOffset]::UtcNow.ToString('o')
    try { Write-RdpJson "$directory\result.json" $result }
    finally { if ($slot) { Exit-RdpLocalTurn $slot } }
}
ConvertTo-Json -InputObject $result -Depth 4
