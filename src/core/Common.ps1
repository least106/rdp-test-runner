# Shared by the installed dispatcher and worker. PowerShell 7.6+ or Windows PowerShell 5.1.
# One allowlist for fresh installs, audited upgrades and portable packaging.
# Only deploy source files. Worker state, registrations and logs stay on the PC.
function Get-RdpRunnerFiles {
    'Common.ps1','Session.ps1','Session.cs','Queue.cs','Dispatch.cs','ReviewFingerprints.cs','HostBudget.cs','AutoDesktop.ps1','DesktopHost.cs','Viewer.cs','HostMain.cs',
    'Set-ConsoleStartup.ps1','Set-AutoApproval.ps1','Set-DesktopIdle.ps1','Restore-ConsoleStartup.cmd',
    'StartupManager.cs','StartupFilter.cs','StartupStore.cs','StartupPolicy.cs','StartupObservation.cs','Restore-Startup.cmd',
    'Set-PicPickStartup.ps1','PicPickStartup.cs','Restore-PicPickStartup.cmd','Get-StartupDiagnostics.ps1',
    'Worker.ps1','WorkerSupport.ps1','JobProcess.cs','Observation.cs','JobView.cs','ViewClient.cs','Group.ps1','LegacyGroup.ps1',
    'ProcessActivity.cs','Launch.cs','ExitReview.cs',
    'Admission.ps1','Channels.ps1','Invoke-BackgroundTest.ps1','Invoke-NativeHandoff.ps1','LaneStore.cs','RdpLane.ps1','Routing.ps1','SandboxPump.ps1','SandboxReuse.ps1',
    'Archive.ps1','GuestToken.cs','Invoke-SandboxLab.ps1','LabWatch.cs','PrivateDisplay.cs','Recovery.ps1','Sandbox.ps1','SandboxGuest.cs','Set-SandboxApproval.ps1',
    'Queue.ps1','External.ps1','ExitChoices.ps1','rdp-test.ps1','Invoke-ConsoleTest.ps1','Register-Project.ps1','Remove-RunnerTask.ps1','probe\Test-Desktop.ps1'
}

function Invoke-RdpReceiptIO([scriptblock]$Operation,[switch]$OpenGroup) {
    # ReplaceFile can briefly unlink an existing group receipt before
    # publishing its next generation. Only that read may retry FILE_NOT_FOUND.
    # Initial creation, parsing and dispatch always stay outside this loop.
    for ($attempt=0;;$attempt++) {
        try { return & $Operation }
        catch [IO.IOException] {
            $win32=$_.Exception.GetBaseException().HResult -band 0xffff
            if ($attempt -ge 8 -or ($win32 -notin 32,33,1175 -and !($OpenGroup -and $win32 -eq 2))) { throw }
            Start-Sleep -Milliseconds ([Math]::Min(80,10 * ($attempt+1)))
        }
    }
}

function Write-RdpJson {
    param([string]$Path, $Value, [switch]$Replace)
    $temp = Join-Path ([IO.Path]::GetDirectoryName($Path)) ([guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($temp, (ConvertTo-Json -InputObject $Value -Depth 12), [Text.UTF8Encoding]::new($false))
        if ($Replace) { Invoke-RdpReceiptIO { [IO.File]::Replace($temp, $Path, [System.Management.Automation.Language.NullString]::Value) } }
        else { [IO.File]::Move($temp, $Path) }
    } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function ConvertFrom-RdpJson([string]$Text) {
    # Timestamps, command arguments and plan IDs are protocol strings. On 7.5+
    # ConvertFrom-Json otherwise rewrites ISO values into local DateTime objects.
    if ($PSVersionTable.PSVersion -ge [version]'7.5') {
        ConvertFrom-Json -InputObject $Text -DateKind String -ErrorAction Stop
    } else { ConvertFrom-Json -InputObject $Text -ErrorAction Stop }
}

function Read-RdpJson([string]$Path) {
    ConvertFrom-RdpJson ([IO.File]::ReadAllText($Path,[Text.Encoding]::UTF8))
}

function Get-RdpConfiguration {
    $config = Read-RdpJson (Join-Path $PSScriptRoot 'runner.json')
    if ($config.version -ne 1) { throw 'Unsupported installation format.' }
    $config
}

function Assert-RdpName([string]$Name) {
    if ($Name -cnotmatch '^[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}$' -or
        $Name -match '^(CON|AUX|PRN|NUL|COM[0-9]|LPT[0-9])$') { throw "Invalid project or suite name: '$Name'." }
}

function Assert-RdpRelativePath([string]$Path) {
    if ([string]::IsNullOrWhiteSpace($Path)) { throw 'Empty snapshot or artifact path.' }
    foreach ($part in ($Path -split '[/\\]')) {
        if (-not $part -or $part.EndsWith('.') -or $part.EndsWith(' ') -or
            $part.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0 -or
            $part -match '^(CON|AUX|PRN|NUL|COM[0-9]|LPT[0-9])(\.|$)') {
            throw "Expected a plain relative path: '$Path'."
        }
    }
}

function Get-RdpSnapshotFiles([string]$Root, [switch]$IncludeDirectories) {
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($Root)
    while ($pending.Count) {
        $dir = $pending.Pop()
        if ([IO.File]::GetAttributes($dir) -band [IO.FileAttributes]::ReparsePoint) { throw "Snapshot contains a link: $dir" }
        foreach ($path in [IO.Directory]::EnumerateFileSystemEntries($dir)) {
            $attrs = [IO.File]::GetAttributes($path)
            if ($attrs -band [IO.FileAttributes]::ReparsePoint) { throw "Snapshot contains a link: $path" }
            if ($attrs -band [IO.FileAttributes]::Directory) {
                $pending.Push($path)
                if ($IncludeDirectories) { $path.Substring($Root.Length + 1) + '\' }
            }
            else { $path.Substring($Root.Length + 1) }
        }
    }
}

# Windows PowerShell 5.1. Read every byte, using a buffered stream instead of
# going through the PowerShell file provider for every snapshot member.
function Get-RdpFileDigest([string]$Path) {
    $sha=[Security.Cryptography.SHA256CryptoServiceProvider]::new()
    try {
        $stream=[IO.FileStream]::new($Path,'Open','Read','Read',131072,'SequentialScan')
        try { [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-','') }
        finally { $stream.Dispose() }
    } finally { $sha.Dispose() }
}

function Get-RdpSnapshotId([string]$Root, [string]$RebuiltExe) {
    [string[]]$files = @(Get-RdpSnapshotFiles $Root -IncludeDirectories)
    [Array]::Sort($files, [StringComparer]::Ordinal)
    $index = [Text.StringBuilder]::new()
    # One read buffer per verification. A large FileStream buffer per member
    # causes repeated full collections on deployments with many small files.
    # Never reuse file digests across files, calls or approval checks.
    $buffer = [byte[]]::new(131072)
    $sha = [Security.Cryptography.IncrementalHash]::CreateHash([Security.Cryptography.HashAlgorithmName]::SHA256)
    try {
        foreach ($file in $files) {
            if ($file.EndsWith('\')) { $hash = 'directory' }
            elseif ($RebuiltExe -and [string]::Equals($file,$RebuiltExe,[StringComparison]::Ordinal)) { $hash = 'rebuilt-exe' }
            else {
                $stream = [IO.FileStream]::new([IO.Path]::Combine($Root,$file),'Open','Read','Read',1,'SequentialScan')
                try {
                    while (($n = $stream.Read($buffer,0,$buffer.Length)) -gt 0) {
                        $sha.AppendData($buffer,0,$n)
                    }
                } finally { $stream.Dispose() }
                $hash = [BitConverter]::ToString($sha.GetHashAndReset()).Replace('-','')
            }
            $null = $index.Append($hash).Append(' ').Append($file).Append([char]10)
        }
        $sha.AppendData([Text.Encoding]::UTF8.GetBytes($index.ToString()))
        [BitConverter]::ToString($sha.GetHashAndReset()).Replace('-','').ToLowerInvariant()
    } finally { $sha.Dispose() }
}

function ConvertTo-RdpSuite {
    param($Definition, [string]$Root, [string]$Snapshot, $Overrides)
    $fields = @('executable','arguments','workingDirectory','environment','timeoutSeconds','artifacts','desktopProbe','allowCurrent','allowConsole','argumentOverrides','fingerprints','requiresAdministrator','requiresInteraction','highLoadApps')
    foreach ($key in $Definition.PSObject.Properties.Name) {
        if ($key -notin $fields) { throw "Unknown suite field: $key" }
    }
    if ($Definition.executable -isnot [string]) { throw 'Expected executable.' }
    Assert-RdpRelativePath $Definition.executable
    $exe = Join-Path $Root $Definition.executable
    if (-not [IO.File]::Exists($exe) -or [IO.Path]::GetExtension($exe) -notin '.ps1','.exe') { throw "Expected an existing EXE or PowerShell script: $exe" }
    if ($Definition.PSObject.Properties['highLoadApps']) {
        Assert-RdpHighLoadApps $Definition.highLoadApps
        if (!$Definition.requiresInteraction) { throw 'highLoadApps requires an interactive suite.' }
    }
    $cwd = $Root
    if ($Definition.workingDirectory -ne '.') {
        Assert-RdpRelativePath $Definition.workingDirectory
        $cwd = Join-Path $Root $Definition.workingDirectory
    }
    if (-not [IO.Directory]::Exists($cwd)) { throw "Missing working directory: $cwd" }
    if ($Definition.timeoutSeconds -isnot [int] -and $Definition.timeoutSeconds -isnot [long] -or
        $Definition.timeoutSeconds -lt 1 -or $Definition.timeoutSeconds -gt 86400) { throw 'timeoutSeconds must be an integer from 1 to 86400.' }
    foreach ($flag in 'desktopProbe','allowCurrent','allowConsole','requiresAdministrator','requiresInteraction') {
        if ($Definition.PSObject.Properties[$flag] -and $Definition.$flag -isnot [bool]) { throw "Expected boolean: $flag" }
    }
    foreach ($field in 'arguments','artifacts','fingerprints') {
        if ($Definition.PSObject.Properties[$field] -and $Definition.$field -isnot [array]) { throw "Expected array: $field" }
        foreach ($item in $Definition.$field) {
            if ($item -isnot [string] -or $item.Contains([char]0)) { throw "Invalid string in $field." }
            if ($field -ne 'arguments') { Assert-RdpRelativePath $item }
            if ($field -eq 'fingerprints' -and -not [IO.File]::Exists((Join-Path $Root $item))) { throw "Missing fingerprinted file: $item" }
        }
    }
    $argv = [Collections.Generic.List[string]]::new()
    foreach ($arg in $Definition.arguments) { $argv.Add($arg) }
    foreach ($mapName in 'argumentOverrides','environment') {
        if ($Definition.PSObject.Properties[$mapName] -and $Definition.$mapName -isnot [pscustomobject]) { throw "Expected object: $mapName" }
    }
    $indices = @{}
    foreach ($rule in $Definition.argumentOverrides.PSObject.Properties) {
        Assert-RdpName $rule.Name
        $index = $rule.Value.index
        if (($index -isnot [int] -and $index -isnot [long]) -or $index -lt 0 -or $index -ge $argv.Count -or $indices.ContainsKey([int]$index)) { throw "Invalid override index: $($rule.Name)" }
        $indices[[int]$index] = $true
        if ($rule.Value.values -isnot [array] -or $rule.Value.values.Count -eq 0) { throw 'An argument override needs allowed values.' }
        foreach ($value in $rule.Value.values) {
            if ($value -isnot [string] -or $value.Contains([char]0)) { throw 'Expected literal argument values.' }
        }
    }
    if ($null -ne $Overrides -and $Overrides -isnot [pscustomobject]) { throw 'Expected overrides object.' }
    foreach ($option in $Overrides.PSObject.Properties) {
        $rule = $Definition.argumentOverrides.PSObject.Properties[$option.Name]
        if (-not $rule -or $option.Value -isnot [string] -or $rule.Value.values -cnotcontains $option.Value) { throw "Unregistered override or value: $($option.Name)" }
        $argv[[int]$rule.Value.index] = $option.Value
    }
    $environment = @{}
    foreach ($entry in $Definition.environment.PSObject.Properties) {
        if ($entry.Name -notmatch '^[a-zA-Z_][a-zA-Z_0-9]*$' -or $entry.Name -like 'RDP_TEST_*' -or
            $entry.Value -isnot [string] -or $entry.Value.Contains([char]0)) { throw "Invalid environment entry: $($entry.Name)" }
        $environment[$entry.Name] = $entry.Value.Replace('{snapshot}', $Root)
    }
    $isScript = [IO.Path]::GetExtension($exe) -eq '.ps1'
    if ($isScript) {
        $argv.InsertRange(0, [string[]]@('-NoProfile','-NonInteractive','-ExecutionPolicy','Bypass','-File',$exe))
        $exe = Get-RdpPowerShell
    }
    [pscustomobject]@{Executable=$exe; Arguments=$argv.ToArray(); WorkingDirectory=$cwd; Environment=$environment
        HighLoadApps=[string[]]$Definition.highLoadApps
        IsScript=$isScript; RequiresAdministrator=[bool]$Definition.requiresAdministrator; RequiresInteraction=[bool]$Definition.requiresInteraction
        TimeoutSeconds=[int]$Definition.timeoutSeconds; Artifacts=[string[]]$Definition.artifacts
        Snapshot=$Snapshot; AllowCurrent=[bool]$Definition.allowCurrent; AllowConsole=[bool]$Definition.allowConsole; DesktopProbe=[bool]$Definition.desktopProbe}
}

# These names can delay a handoff. They never select an application for exit.
function Assert-RdpHighLoadApps($Names) {
    if ($Names -isnot [array] -or !$Names.Count -or $Names.Count -gt 16) { throw 'Expected 1 to 16 high-load EXE names.' }
    $seen=@{}
    foreach ($name in $Names) {
        if ($name -isnot [string] -or $name -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_. -]{0,90}\.exe\z' -or $seen.ContainsKey($name)) {
            throw 'Expected distinct high-load EXE names, without paths or wildcards.'
        }
        $seen[$name]=$true
    }
}

function Get-RdpExecutionLevel([byte[]]$Bytes, [ref]$UiAccess) {
    if (!$Bytes) { return 'unspecified' }
    $settings = [Xml.XmlReaderSettings]::new()
    $settings.DtdProcessing = 'Prohibit'
    $settings.XmlResolver = $null
    $settings.MaxCharactersInDocument = 1048576
    $stream = [IO.MemoryStream]::new($Bytes,$false)
    $reader = [Xml.XmlReader]::Create($stream,$settings)
    try {
        $doc = [Xml.XmlDocument]::new()
        $doc.XmlResolver = $null
        $doc.Load($reader)
        $nodes = $doc.SelectNodes("/*[local-name()='assembly']/*[local-name()='trustInfo']/*[local-name()='security']/*[local-name()='requestedPrivileges']/*[local-name()='requestedExecutionLevel']")
        if (!$nodes.Count) { return 'unspecified' }
        if ($nodes.Count -ne 1 -or $nodes[0].GetAttribute('level') -cnotin 'asInvoker','highestAvailable','requireAdministrator') {
            throw 'Ambiguous or unsupported requestedExecutionLevel.'
        }
        if ($UiAccess) {
            $UiAccess.Value = $nodes[0].GetAttribute('uiAccess') -cnotin '','false','0'
        }
        $nodes[0].GetAttribute('level')
    } finally { $reader.Dispose(); $stream.Dispose() }
}

function Get-RdpRequirements($Suite) {
    $level = 'unknown'
    $ui = $false
    if (!$Suite.IsScript -and $Suite.Executable -ne (Get-RdpPowerShell)) {
        if (!('RdpTest.JobProcess' -as [type])) { Add-Type -Path "$PSScriptRoot\JobProcess.cs" -ErrorAction Stop }
        $level = Get-RdpExecutionLevel ([RdpTest.JobProcess]::ReadManifest($Suite.Executable)) ([ref]$ui)
    }
    [pscustomobject]@{executionLevel=$level;uiAccess=$ui;requiresAdministrator=($Suite.RequiresAdministrator -or $level -ceq 'requireAdministrator')
        requiresInteraction=[bool]$Suite.RequiresInteraction;script=[bool]$Suite.IsScript}
}

function Resolve-RdpSuite {
    param($Config, [string]$Project, [string]$Suite, [string]$SubmitterSid, $Overrides, [IO.FileInfo]$ManifestFile)
    Assert-RdpName $Project
    Assert-RdpName $Suite
    $record = Read-RdpJson (Join-Path $Config.registryRoot "$Project.json")
    if ($record.project -cne $Project -or $record.submitterSids -notcontains $SubmitterSid) { throw "Project '$Project' is not registered for this submitter." }
    if ($ManifestFile -and ($ManifestFile.Name -cne $record.manifest -or
        (Get-RdpSnapshotId $ManifestFile.DirectoryName) -cne $record.snapshot)) {
        throw 'Supplied snapshot differs from the registered copy. Register this snapshot before running it.'
    }
    $root = $record.snapshotRoot
    $snapshot = Get-RdpSnapshotId $root
    if ($snapshot -cne $record.snapshot) { throw "Registered snapshot changed on disk: $Project" }
    $manifest = Read-RdpJson (Join-Path $root $record.manifest)
    $entry = $manifest.suites.PSObject.Properties[$Suite]
    if ($manifest.version -ne 1 -or $manifest.project -cne $Project -or -not $entry -or $entry.Name -cne $Suite) { throw "Unknown project version or suite: $Project/$Suite" }
    $bound = ConvertTo-RdpSuite -Definition $entry.Value -Root $root -Snapshot $snapshot -Overrides $Overrides
    # A new registration has a fresh installation-local directory even for identical bytes.
    Set-RdpRegistrationBinding $bound $record
    if ($record.cleanupTarget -and $record.cleanupTarget.suite -ceq $Suite) {
        $target=$record.cleanupTarget
        if (!$bound.RequiresInteraction -or $bound.RequiresAdministrator -or $target.image -isnot [string] -or
            $target.image -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_-]{0,62}\.exe\z' -or
            $target.sha256 -cnotmatch '\A[A-F0-9]{64}\z' -or !$record.sourceRoot) { throw 'Invalid companion registration.' }
        $bound | Add-Member NoteProperty CleanupTarget ([pscustomobject]@{
            image=$target.image;sha256=$target.sha256;path=(Join-Path $record.sourceRoot $target.image)
            registration=$bound.RegistrationId
        })
    }
    return $bound
}

# These files are only compared with observed instances. They are never launched
# or copied into the project. Rebuild the list outside the FIFO lock.
function New-RdpRunTargets([string]$Paths,$Review) {
    $pathsList=$Paths.Split('|')
    if ($pathsList.Count -gt 16) { throw 'At most 16 distinct cleanup executables per run.' }
    Initialize-RdpActivity
    $seen=@{}
    # Only the review worker has an elapsed-time receipt. Keep admission,
    # older hosts and source fixtures on the original full verification path.
    $batch=if ($null -ne $Review -and ('RdpTest.ReviewFingerprints' -as [type])) {
        [RdpTest.ReviewFingerprints]::new()
    }
    try {
        $items=@(foreach ($path in $pathsList) {
            $begin=[Diagnostics.Stopwatch]::GetTimestamp()
            if ($path.Length -gt 259 -or $path -cnotmatch '\A[A-Za-z]:\\[^/:*?"<>|]+\z' -or
                ![RdpTest.Activity]::AllowedPath($path,$null,$null)) { throw 'Expected an unprotected local absolute EXE path.' }
            Assert-RdpRelativePath $path.Substring(3)
            $name=[IO.Path]::GetFileName($path)
            if ($name -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_. -]{0,90}\.exe\z' -or $seen.ContainsKey($name)) {
                throw 'Use distinct, unambiguous executable names for this run.'
            }
            $seen[$name]=$true
            if ((Get-RdpLocalPath $path) -cne $path) { throw 'Use a canonical EXE path.' }
            $versionStart=[Diagnostics.Stopwatch]::GetTimestamp()
            $info=[Diagnostics.FileVersionInfo]::GetVersionInfo($path)
            if (![RdpTest.Activity]::AllowedPath($path,$info.OriginalFilename,$info.CompanyName)) { throw 'Protected cleanup application.' }
            $digest=if ($batch) {
                $batch.Add($path,($versionStart-$begin),([Diagnostics.Stopwatch]::GetTimestamp()-$versionStart))
            } else { Get-RdpFileDigest $path }
            [pscustomobject]@{image=$name;path=$path;sha256=$digest}
        })
        if ($batch) {
            $hashes=$batch.Compute()
            for ($i=0;$i -lt $items.Count;$i++) { $items[$i].sha256=$hashes[$i] }
        }
        $items
    } finally {
        if ($batch) {
            $batch.Dispose()
            $Review.targetTiming=[ordered]@{parallel=$batch.ParallelRead;files=$batch.Timings}
        }
    }
}

function Test-RdpTargetList($Items,$Expected) {
    if ($Items -isnot [array] -or $Expected -isnot [array] -or $Items.Count -lt 1 -or
        $Items.Count -gt 16 -or $Items.Count -ne $Expected.Count) { return $false }
    $seen=@{}
    for ($i=0;$i -lt $Items.Count;$i++) {
        $t=$Items[$i]
        if ($t.image -isnot [string] -or $t.path -isnot [string] -or $t.sha256 -isnot [string] -or
            $t.sha256 -cnotmatch '\A[A-F0-9]{64}\z' -or $t.image -cne [IO.Path]::GetFileName($t.path) -or
            $seen.ContainsKey($t.image) -or $t.image -cne $Expected[$i].image -or
            $t.path -cne $Expected[$i].path -or $t.sha256 -cne $Expected[$i].sha256) { return $false }
        $seen[$t.image]=$true
    }
    return $true
}

function Assert-RdpRunTargets($Suite,$Plan,$Review) {
    if ($Suite.CleanupTarget -or !$Suite.RequiresInteraction -or $Suite.RequiresAdministrator -or
        $Suite.RegistrationId -cne $Plan.registration -or $Plan.targets -isnot [array] -or
        ($Plan.targets.Count -eq 1 -and $Plan.image -cne $Plan.targets[0].image) -or
        ($Plan.targets.Count -ne 1 -and $null -ne $Plan.image)) { throw 'Invalid per-run cleanup scope.' }
    $actual=@(New-RdpRunTargets ($Plan.targets.path -join '|') $Review)
    if (!(Test-RdpTargetList $Plan.targets $actual)) { throw 'Per-run cleanup files changed.' }
}

# Only the test verdict can fail. Never turn lost sessions, cancellations,
# interrupted processes, timeouts or missing execution evidence into offers.
function Test-RdpReviewableResult($Job) {
    if ($Job.state -ceq 'passed') { return $Job.exitCode -eq 0 }
    $a=$Job.activity
    if ($Job.state -cne 'testFailed' -or !$a.rootExitedAt -or $a.observationError -or
        $a.exitSource -cne 'processExit' -or $a.rootTerminationRequested -isnot [bool] -or
        $a.rootTerminationRequested -or $a.treeTerminationReason -or !(Test-IsolatedInteger $a.rootExitCode) -or
        !(Test-IsolatedInteger $Job.processExitCode) -or $a.rootExitCode -ne $Job.processExitCode) { return $false }
    return ($Job.stage -ceq 'test' -and $Job.reason -ceq 'processExit' -and
            $Job.exitCode -gt 0 -and $Job.exitCode -eq $a.rootExitCode) -or
           ($Job.stage -ceq 'artifacts' -and $Job.reason -ceq 'missingArtifacts' -and
            $Job.exitCode -eq 1 -and $a.rootExitCode -eq 0)
}

function Test-RdpCleanupDescription($Text) {
    # Display only. No control characters, bidi overrides, paths or extra lines.
    return ($Text -is [string] -and $Text.Length -ge 4 -and $Text.Length -le 80 -and
        $Text.Trim() -ceq $Text -and $Text -cmatch '\A[\p{L}\p{N}][\p{L}\p{N} ,._()\uff0c\u3002\u3001\uff08\uff09-]+\z')
}

# Only the deployment operator writes the registry. The inbox, test manifest
# and portable kit must never be sources of authorization.
function Get-RdpApprovalPath($Config,[string]$Project,[string]$Suite,[string]$Sid) {
    Assert-RdpName $Project
    Assert-RdpName $Suite
    if ($Sid -cnotmatch '\AS-1-[0-9]+(-[0-9]+)+\z' -or $Config.submitterSids -notcontains $Sid) { throw 'Unknown approval owner.' }
    $path = Join-Path $Config.registryRoot "$Project.$Suite.$Sid.approval"
    foreach ($item in $Config.registryRoot,$path) {
        if ((Test-Path -LiteralPath $item) -and ([IO.File]::GetAttributes($item) -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Approval storage must not contain links.'
        }
    }
    return $path
}

function Set-RdpRegistrationBinding($Bound,$Record) {
    $Bound | Add-Member NoteProperty RegistrationId ([IO.Path]::GetFileName($Record.snapshotRoot))
    $Bound | Add-Member NoteProperty SnapshotRoot $Record.snapshotRoot
    $Bound | Add-Member NoteProperty ManifestName $Record.manifest
    $Bound | Add-Member NoteProperty SourceRoot $Record.sourceRoot
}

# A build is trusted only at the reviewed local paths. Never follow a junction
# or infer provenance from the project name in a supplied manifest.
function Get-RdpLocalPath([string]$Path,[switch]$Directory) {
    if ($Path -notmatch '^[A-Za-z]:[\\/]') { throw 'Expected an absolute local project path.' }
    $full = [IO.Path]::GetFullPath($Path).TrimEnd('\')
    if ($full.Length -le 3 -or [IO.DriveInfo]::new($full.Substring(0,3)).DriveType -ne 'Fixed') { throw 'Expected a fixed local drive and a subdirectory.' }
    if ($Directory) {
        if (![IO.Directory]::Exists($full)) { throw 'Project directory missing.' }
    } elseif (![IO.File]::Exists($full)) { throw 'Project input missing.' }
    for ($cursor=$full; $cursor.Length -gt 3; $cursor=[IO.Path]::GetDirectoryName($cursor)) {
        if ([IO.File]::GetAttributes($cursor) -band [IO.FileAttributes]::ReparsePoint) { throw 'Project paths cannot contain links.' }
    }
    $full
}

function Assert-RdpDeploymentName($Project,$DeploymentId,$DeploymentManifest) {
    if ($Project -isnot [string] -or $Project -match '\s' -or $DeploymentId -isnot [string] -or
        $DeploymentId -cnotmatch '\A[a-f0-9]{32}\z' -or $DeploymentId -ceq ('0'*32) -or
        $DeploymentManifest -isnot [string] -or [IO.Path]::GetFileName($DeploymentManifest) -cne $DeploymentManifest) {
        throw 'Invalid deployment identity.'
    }
    Assert-RdpName $Project
    Assert-RdpRelativePath $DeploymentManifest
}

# Lock only this registration and its manifest, not the approvals. Another
# project can be updated and an operator can still revoke a queued run.
function Open-RdpDeployment($Config,$Project,$DeploymentId,$DeploymentManifest) {
    Assert-RdpDeploymentName $Project $DeploymentId $DeploymentManifest
    $registration=Get-RdpLocalPath ([IO.Path]::Combine($Config.registryRoot,"$Project.json"))
    $entry=$null
    $record=[IO.File]::Open($registration,'Open','Read','Read')
    try {
        $binding=Read-RdpJson $registration
        $root=Get-RdpLocalPath ([IO.Path]::Combine($Config.snapshotRoot,$DeploymentId)) -Directory
        if ($binding.project -isnot [string] -or $binding.project -cne $Project -or
            $binding.snapshotRoot -isnot [string] -or $binding.snapshotRoot -ine $root -or
            $binding.snapshot -isnot [string] -or $binding.snapshot -cnotmatch '\A[a-f0-9]{64}\z' -or
            $binding.manifest -isnot [string] -or $binding.manifest -cne $DeploymentManifest -or
            $binding.submitterSids -isnot [array] -or $binding.submitterSids -cnotcontains $Config.targetSid) {
            throw 'The registered deployment changed.'
        }
        $path=Get-RdpLocalPath ([IO.Path]::Combine($root,$DeploymentManifest))
        $entry=[IO.File]::Open($path,'Open','Read','Read')
        $manifest=Read-RdpJson $path
        if (($manifest.version -isnot [int] -and $manifest.version -isnot [long]) -or $manifest.version -ne 1 -or
            $manifest.project -isnot [string] -or
            $manifest.project -cne $Project -or $manifest.suites -isnot [pscustomobject]) {
            throw 'Invalid deployment manifest.'
        }
    } catch {
        try { if ($entry) { $entry.Dispose() } }
        finally { $record.Dispose() }
        throw
    }
    $record
    $entry
}

function Test-RdpDeploymentRequest($Request) {
    if (!$Request.PSObject.Properties['deploymentId'] -and !$Request.PSObject.Properties['deploymentManifest'] -and
        !$Request.PSObject.Properties['stage']) { return $false }
    Assert-RdpDeploymentName $Request.project $Request.deploymentId $Request.deploymentManifest
    if ($Request.stage -isnot [string] -or $Request.stage -match '\s' -or $Request.mode -cne 'run' -or
        $Request.groupId -isnot [string] -or $Request.groupId -cnotmatch '\A[a-f0-9]{32}\z' -or
        $Request.groupId -ceq ('0'*32) -or $Request.groupId -ceq $Request.id -or !$Request.groupDeadlineUtc -or
        $Request.managed -isnot [bool] -or !$Request.managed -or $Request.interactive -isnot [bool] -or
        $Request.interactive -or $Request.allowCurrent -or $Request.requireAutoApproval -isnot [bool] -or
        !$Request.requireAutoApproval) { throw 'Invalid staged test request.' }
    Assert-RdpName $Request.stage
    return $true
}

function Assert-RdpDeploymentBinding($Config,$Request,$Suite) {
    if ($Suite.RegistrationId -isnot [string] -or $Suite.RegistrationId -cne $Request.deploymentId -or
        $Suite.ManifestName -isnot [string] -or $Suite.ManifestName -cne $Request.deploymentManifest -or
        $Suite.SnapshotRoot -isnot [string] -or $Suite.SnapshotRoot -ine [IO.Path]::Combine($Config.snapshotRoot,$Request.deploymentId)) {
        throw 'The staged deployment changed.'
    }
}

function Get-RdpBuildIdentity([string]$Root,[string]$Entry,[string]$Output) {
    $root = Get-RdpLocalPath $Root -Directory
    Assert-RdpRelativePath $Entry
    Assert-RdpRelativePath $Output
    $recipe = Get-RdpLocalPath ([IO.Path]::Combine($root,$Entry))
    $exe = Get-RdpLocalPath ([IO.Path]::Combine($root,$Output))
    if ($recipe -ieq $exe -or [IO.Path]::GetExtension($exe) -ine '.exe') { throw 'Expected separate build definition and EXE output.' }
    [pscustomobject]@{root=$root;entryHash=(Get-FileHash -LiteralPath $recipe -Algorithm SHA256).Hash
        exeHash=(Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash}
}

function Get-RdpProjectMismatch($Grant,$Bound) {
    try {
        $build = Get-RdpBuildIdentity $Grant.projectRoot $Grant.buildEntry $Grant.buildOutput
        if ($Grant.entryHash -isnot [string] -or $build.entryHash -cne $Grant.entryHash) { return 'buildEntryChanged' }
        if ($Bound.RegistrationId -cne $Grant.registrationId) {
            if (!$Bound.SourceRoot -or !$Bound.SourceRoot.StartsWith($build.root + '\',[StringComparison]::OrdinalIgnoreCase)) { return 'untrustedSource' }
        } elseif ($Bound.Snapshot -cne $Grant.snapshot) { return 'approvalMismatch' }
        $relative = $Bound.Executable.Substring($Bound.SnapshotRoot.Length+1)
        if ($Grant.executable -isnot [string] -or $relative -cne $Grant.executable -or
            $Grant.manifest -isnot [string] -or $Bound.ManifestName -cne $Grant.manifest) { return 'entryPointChanged' }
        if ($Grant.templateHash -isnot [string] -or (Get-RdpSnapshotId $Bound.SnapshotRoot $relative) -cne $Grant.templateHash) { return 'snapshotLayoutChanged' }
        if ((Get-FileHash -LiteralPath $Bound.Executable -Algorithm SHA256).Hash -cne $build.exeHash) { return 'buildOutputChanged' }
    } catch { return 'buildUnavailable' }
}

# A review describes one invocation, never a class of scripts. All project
# files, including dependencies, have already been hashed by Resolve-RdpSuite.
function Get-RdpReviewedArguments($Bound) {
    $argv=$Bound.Arguments
    if (!$Bound.IsScript -or $argv.Count -lt 6 -or
        ($argv[0..4] -join ' ') -cne '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File' -or
        $argv[5].Contains('{output}') -or [IO.Path]::GetExtension($argv[5]) -ine '.ps1') {
        throw 'Unexpected PowerShell entry point.'
    }
    # Use the machine's normal execution policy for reviewed test scripts.
    '-NoProfile','-NonInteractive','-File'
    $argv[5..($argv.Count-1)]
}

function Assert-RdpStandardScript([string]$File) {
    $errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($File,[ref]$null,[ref]$errors)
    if ($errors.Count -or $ast.ScriptRequirements.IsElevationRequired) {
        throw 'Script syntax errors or an explicit administrator requirement prevent review.'
    }
}

function Get-RdpScriptReview($Config,$Project,$Suite,$Sid,$Bound,[string[]]$Dependencies) {
    $shell=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PowerShell\7\pwsh.exe'
    if ($Sid -cne $Config.targetSid -or $Sid -cne [Security.Principal.WindowsIdentity]::GetCurrent().User.Value -or
        !$Bound.IsScript -or $Bound.RequiresAdministrator -or $Bound.RequiresInteraction -or
        $Bound.RegistrationId -cnotmatch '\A[a-f0-9]{32}\z' -or $Bound.Snapshot -cnotmatch '\A[a-f0-9]{64}\z' -or
        $PSEdition -ne 'Core' -or $PSVersionTable.PSVersion.Major -ne 7 -or $PSVersionTable.PSVersion.Minor -lt 6 -or
        ![Environment]::Is64BitProcess -or $Bound.Executable -ine $shell -or (Get-RdpPowerShell) -ine $shell) {
        throw 'Expected a same-account, non-interactive standard script and the machine installation of PowerShell 7.6+.'
    }
    $root=Get-RdpLocalPath $Bound.SnapshotRoot -Directory
    if ($root -ine [IO.Path]::Combine($Config.snapshotRoot,$Bound.RegistrationId)) { throw 'Unexpected registration directory.' }
    Assert-RdpRelativePath $Bound.ManifestName
    [string[]]$argv=@(Get-RdpReviewedArguments $Bound)
    $file=Get-RdpLocalPath $argv[3]
    $cwd=Get-RdpLocalPath $Bound.WorkingDirectory -Directory
    if (!$file.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase) -or
        ($cwd -ine $root -and !$cwd.StartsWith($root+'\',[StringComparison]::OrdinalIgnoreCase))) {
        throw 'Script entry and working directory must be in this snapshot.'
    }
    Assert-RdpStandardScript $file
    $envMap=[ordered]@{}
    [string[]]$keys=@($Bound.Environment.Keys)
    [array]::Sort($keys,[StringComparer]::Ordinal)
    foreach ($key in $keys) {
        if ($key -ieq 'PSExecutionPolicyPreference') { throw 'A reviewed script cannot override execution policy.' }
        $envMap[$key]=$Bound.Environment[$key]
    }
    if ($Dependencies.Count -gt 16) { throw 'Specify at most 16 additional local files.' }
    $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $extra=@(foreach ($path in $Dependencies) {
        if (!$path -or $path.Substring(2).Contains(':')) { throw 'Expected a local dependency file.' }
        $path=Get-RdpLocalPath $path
        if (!$seen.Add($path)) { throw 'Duplicate local dependency.' }
        [ordered]@{path=$path;sha256=(Get-RdpFileDigest $path)}
    })
    $runtime=@(foreach ($name in 'pwsh.exe','pwsh.dll','System.Management.Automation.dll') {
        $path=Get-RdpLocalPath (Join-Path $PSHOME $name)
        [ordered]@{path=$path;sha256=(Get-RdpFileDigest $path)}
    })
    $details=[ordered]@{version=1;project=$Project;suite=$Suite;sid=$Sid;registration=$Bound.RegistrationId
        snapshot=$Bound.Snapshot;manifest=$Bound.ManifestName;entry=$file;entrySha256=(Get-RdpFileDigest $file)
        workingDirectory=$cwd;arguments=$argv;environment=$envMap;desktopProbe=$Bound.DesktopProbe;allowConsole=$Bound.AllowConsole
        timeoutSeconds=$Bound.TimeoutSeconds;powerShell=$PSVersionTable.PSVersion.ToString();runtime=$runtime;dependencies=$extra}
    $bytes=[Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $details -Depth 6 -Compress))
    $details.reviewHash=[Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    [pscustomobject]$details
}

function Get-RdpScriptMismatch($Config,$Project,$Suite,$Sid,$Bound,$Grant) {
    if ($Grant.reviewHash -isnot [string] -or $Grant.reviewHash -cnotmatch '\A[a-f0-9]{64}\z' -or
        $Grant.dependencies -isnot [array] -or $Grant.dependencies.Count -gt 16) { return 'approvalMismatch' }
    foreach ($item in $Grant.dependencies) { if ($item -isnot [string]) { return 'approvalMismatch' } }
    try {
        $current=Get-RdpScriptReview $Config $Project $Suite $Sid $Bound $Grant.dependencies
        if ($current.reviewHash -cne $Grant.reviewHash) { return 'scriptReviewChanged' }
    } catch { return 'scriptReviewUnavailable' }
}

# External permits and managed grants share the invocation digest, never the authority.
function Assert-RdpExternalScript($Config,$Request,$Sid,$Bound) {
    $required=$Request.PSObject.Properties['externalLogon'] -and $Bound.IsScript -and !$Bound.RequiresInteraction
    if (!$required -and !$Request.PSObject.Properties['externalScriptReview']) { return }
    if ($required -and !$Request.confirmCleanup -and !$Request.promptForCleanup -and
        !@($Request.overrides.PSObject.Properties).Count -and
        !(Get-RdpScriptMismatch $Config $Request.project $Request.suite $Sid $Bound $Request.externalScriptReview)) {
        Assert-RdpExternalBinding $Request $Sid
        return
    }
    $failure=[InvalidOperationException]::new('External script review missing or changed. Review the exact invocation again.')
    $failure.Data['rdpReason']='scriptReviewChanged'
    throw $failure
}

function Get-RdpAutoApproval($Config,$Project,$Suite,$Sid,$Bound,$Requirements,$Overrides) {
    $scriptEntry=$Requirements.script -or $Bound.IsScript
    $decision = [ordered]@{eligible=$false;approved=$false;reason=$null;grantId=$null;scope=$null}
    $decision.reason = if ($Requirements.requiresAdministrator) { 'elevationRequired' }
        elseif ($Requirements.requiresInteraction) { 'interactiveRequired' }
        elseif ($Requirements.uiAccess -or (!$scriptEntry -and $Requirements.executionLevel -cne 'asInvoker') -or
            ($scriptEntry -and (!$Bound.IsScript -or !$Requirements.script -or $Requirements.executionLevel -cne 'unknown'))) { 'unverifiedPermissions' }
        elseif ($Sid -ne $Config.targetSid) { 'differentAccount' }
        elseif ($null -ne $Overrides -and @($Overrides.PSObject.Properties).Count) { 'argumentsChanged' }
        elseif ($Bound.RegistrationId -cnotmatch '\A[0-9a-f]{32}\z') { 'unknownRegistration' }
    if ($decision.reason) { return [pscustomobject]$decision }
    $decision.eligible = !$scriptEntry
    $path = Get-RdpApprovalPath $Config $Project $Suite $Sid
    $decision.reason = if ($scriptEntry) { 'unverifiedPermissions' } else { 'approvalRequired' }
    if ([IO.File]::Exists($path)) {
        $grant = Read-RdpJson $path
        if ($grant -isnot [pscustomobject] -or $grant.version -isnot [int] -and $grant.version -isnot [long] -or
            $grant.version -ne 1 -or $grant.grantId -isnot [string] -or $grant.grantId -cnotmatch '\A[0-9a-f]{32}\z' -or
            $grant.scope -isnot [string] -or $grant.scope -cnotin 'managed-default-args','project','script-snapshot' -or
            $scriptEntry -ne ($grant.scope -ceq 'script-snapshot') -or
            $grant.project -isnot [string] -or $grant.project -cne $Project -or $grant.suite -isnot [string] -or $grant.suite -cne $Suite -or
            $grant.submitterSid -isnot [string] -or $grant.submitterSid -cne $Sid -or
            $grant.targetSid -isnot [string] -or $grant.targetSid -cne $Config.targetSid -or
            $grant.snapshot -isnot [string] -or $grant.snapshot -cnotmatch '\A[0-9a-f]{64}\z' -or
            $grant.registrationId -isnot [string] -or $grant.registrationId -cnotmatch '\A[0-9a-f]{32}\z') {
            $decision.reason = 'approvalMismatch'
            return [pscustomobject]$decision
        }
        $decision.scope = if ($scriptEntry) { 'scriptSnapshot' } elseif ($grant.scope -ceq 'project') { 'project' } else { 'snapshot' }
        $decision.reason = if ($grant.PSObject.Properties['paused'] -and ($grant.paused -isnot [bool] -or $grant.paused)) { 'approvalPaused' }
            elseif ($decision.scope -eq 'project') { Get-RdpProjectMismatch $grant $Bound }
            elseif ($grant.snapshot -cne $Bound.Snapshot -or $grant.registrationId -cne $Bound.RegistrationId) { 'approvalMismatch' }
            elseif ($scriptEntry) { Get-RdpScriptMismatch $Config $Project $Suite $Sid $Bound $grant }
        if (!$decision.reason) {
            $decision.eligible = $true
            $decision.approved = $true
            $decision.grantId = $grant.grantId
            $decision.reason = 'approved'
        }
    }
    [pscustomobject]$decision
}

function Get-RdpSid([string]$User) {
    if ($User -like 'S-1-*') { return [Security.Principal.SecurityIdentifier]::new($User).Value }
    ([Security.Principal.NTAccount]::new($User)).Translate([Security.Principal.SecurityIdentifier]).Value
}

function Get-RdpLegacyPowerShell { Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe' }

function Get-RdpPowerShell {
    # Child scripts must use the calling edition. Never search PATH or a project directory.
    if ($PSEdition -eq 'Core') { return (Join-Path $PSHOME 'pwsh.exe') }
    Get-RdpLegacyPowerShell
}

function Get-RdpActionArguments([string]$InstallRoot) {
    '-NoProfile -WindowStyle Hidden -NonInteractive -ExecutionPolicy Bypass -File "' + (Join-Path $InstallRoot 'Worker.ps1') + '" -JobId "$(Arg0)"'
}

function Test-RdpWorkerAction($Action,[string]$Root) {
    if ($Action.Type -ne 0 -or $Action.WorkingDirectory -ine $Root) { return $false }
    if ($Action.Path -ieq (Join-Path $Root 'RdpDesktop.exe')) {
        return $Action.Arguments -ceq '--worker "$(Arg0)"'
    }
    # Existing registrations stay valid until the operator switches the action.
    return $Action.Path -ieq (Get-RdpLegacyPowerShell) -and $Action.Arguments -ceq (Get-RdpActionArguments $Root)
}

function Initialize-RdpActivity {
    if (!('RdpTest.Activity' -as [type])) { Add-Type -Path "$PSScriptRoot\ProcessActivity.cs" -ErrorAction Stop }
}

function Get-RdpAppState($App,[int]$Session) {
    $info = [RdpTest.Activity]::Inspect($App.pid,$Session)
    if ($info[0] -eq 'present' -and $info[1] -cne $App.created) { return 'replaced' }
    return $info[0]
}

# The console may be denied a process handle across sessions, even when
# the PID now belongs to another app. Only use this second source for
# observation and handoff. It cannot create an offer or grant exit rights.
function Get-RdpProcessTableState($App,[int]$Session) {
    try { $p=[Diagnostics.Process]::GetProcessById([int]$App.pid) }
    catch [ArgumentException] { return 'exited' }
    catch { return 'unknown' }
    try {
        # Invoke the getters explicitly. A failed property read in PowerShell
        # can return null, which is not evidence of a different instance.
        if ($p.get_SessionId() -ne $Session) { return 'replaced' }
        $stamp=$p.get_StartTime().ToFileTimeUtc().ToString([Globalization.CultureInfo]::InvariantCulture)
        if ($stamp -cne $App.created) { return 'replaced' }
        return 'present'
    } catch { return 'unknown' }
    finally { $p.Dispose() }
}

function Get-RdpObservedAppState($App,[int]$Session) {
    $state=Get-RdpAppState $App $Session
    if ($state -ne 'unknown' -or $Session -le 0 -or [int]$App.pid -le 4 -or
        $App.created -isnot [string] -or $App.created -cnotmatch '\A[1-9][0-9]{0,17}\z') { return $state }
    Get-RdpProcessTableState $App $Session
}

function Read-RdpActivity($Started,[string]$Dir) {
    $path = Join-Path $Dir 'activity.json'
    if (!$Started.workerPid -or ![IO.File]::Exists($path)) { return }
    try {
        # The worker may be atomically replacing this file during a status call.
        $stream = [IO.File]::Open($path,'Open','Read','ReadWrite,Delete')
        try {
            $reader = [IO.StreamReader]::new($stream)
            try { $a = ConvertFrom-RdpJson $reader.ReadToEnd() }
            finally { $reader.Dispose() }
        } finally { $stream.Dispose() }
        if ($a.id -ceq $Started.id -and $a.session -eq $Started.session -and
            $a.workerPid -eq $Started.workerPid -and $a.interactive -eq $Started.interactive) { return $a }
    } catch { return }
}

# These status observations never change the suite outcome or grant exit rights.
function Get-RdpCleanup($Status,$Request,$Identity,[string]$Inbox,[switch]$Stop) {
    # Concurrent wait and status calls must not overwrite a stop acknowledgement.
    $mutex=[Threading.Mutex]::new($false,"Local\RdpTestRunner.Observation.$($Identity.UserSid).$($Request.id)")
    try {
        try { $taken=$mutex.WaitOne(5000) } catch [Threading.AbandonedMutexException] { $taken=$true }
        if (!$taken) { throw 'Exit observation is busy.' }
        try { Read-RdpCleanup $Status $Request $Identity $Inbox -Stop:$Stop }
        finally { $mutex.ReleaseMutex() }
    } finally { $mutex.Dispose() }
}

function Read-RdpCleanup($Status,$Request,$Identity,[string]$Inbox,[switch]$Stop) {
    $a = $Status.activity
    $id = $Request.id
    if (!$a -or $a.id -cne $id -or $a.session -ne $Request.targetSessionId -or
        $a.interactive -isnot [bool] -or !$a.interactive -or
        $Request.interactive -isnot [bool] -or !$Request.interactive -or
        $Request.managed -isnot [bool] -or $Request.managed -or $Request.mode -cne 'run') {
        if ($Stop) { throw 'Exit review requires an observed interactive test in a dedicated RDP.' }
        return
    }
    if ($Stop) {
        if ($Identity.Elevated -or $Request.originSessionId -ne $Identity.Session -or
            $Request.targetUserSid -ne $Identity.UserSid -or $Identity.Session -eq $a.session -or
            $a.session -eq (Get-IsolatedConsoleSessionId)) { throw 'Exit review requires the original limited dispatcher and same-account RDP.' }
        $null = Select-IsolatedTestSession -Sessions @(Get-IsolatedTestSessions) -OriginSessionId $Identity.Session -ConsoleSessionId (Get-IsolatedConsoleSessionId) -SessionId $a.session -User $Identity.UserSid
    }
    $receipt = Join-Path $Inbox "$id.cleanup.json"
    $last = if ([IO.File]::Exists($receipt)) { Read-RdpJson $receipt }
    if ($last -and ($last.id -cne $id -or $last.session -ne $a.session -or $last.rootPid -ne $a.rootPid)) { throw 'Unbound exit observation.' }
    $apps = @()
    $changed = $false
    $unconfirmed = 0
    if ($a.externalProcesses.Count) { Initialize-RdpActivity }
    foreach ($app in $a.externalProcesses) {
        if (!(Test-IsolatedInteger $app.pid) -or $app.pid -le 0 -or $app.created -isnot [string] -or
            $app.created -cnotmatch '\A[0-9]{1,18}\z') { throw 'Invalid observed instance.' }
        $prior = $last.apps | Where-Object {
            $_.pid -eq $app.pid -and $_.created -ceq $app.created -and $_.image -ceq $app.image
        } | Select-Object -First 1
        $row = [ordered]@{pid=$app.pid;created=$app.created;image=$app.image;state=$app.state;approved=$false
            exitObservedAt=$app.exitObservedAt;lastRequestAt=$prior.lastRequestAt;response=$prior.response}
        $review=$Status.exitReview
        $outcome=if ($review.instances) {
            $review.instances | Where-Object { $_.pid -eq $app.pid -and $_.created -ceq $app.created } | Select-Object -First 1
        } else { $review }
        if ($outcome.state -ceq 'exited' -and $outcome.pid -eq $app.pid -and $outcome.created -ceq $app.created -and
            $outcome.image -ceq $app.image -and $review.finished -and $review.requestedAt) {
            $row.lastRequestAt=$review.requestedAt
            $row.response='acknowledged'
            $row.exitObservedAt=$review.finished
            $row.state='exited'
            if (!$prior.response) { $changed=$true }
        }
        if ($prior.exitObservedAt -and $prior.state -cin 'exited','replaced') {
            $row.exitObservedAt=$prior.exitObservedAt
            $row.state=$prior.state
        }
        if ($row.state -cnotin 'exited','replaced') { $row.exitObservedAt=$null }
        if (!$row.exitObservedAt) {
            $row.state = Get-RdpObservedAppState $app $a.session
            # The worker's observation and the independently pinned permit
            # remain mandatory even if the process table reports a match.
            if ($row.state -in 'present','unknown' -and $app.state -eq 'present') {
                $row.approved = [RdpTest.Activity]::Approved($id,$a.session,$app.pid,$app.created)
                if ($Stop -and $row.approved) {
                    $row.lastRequestAt = [DateTime]::UtcNow.ToString('o')
                    $row.response = [RdpTest.Activity]::Request($id,$a.session,$app.pid,$app.created)
                    if ($row.response -ne 'acknowledged') { $unconfirmed++ }
                    $row.state = Get-RdpObservedAppState $app $a.session
                    $row.approved = $false
                    $changed = $true
                }
            }
            if ($row.state -in 'exited','replaced') { $row.exitObservedAt = [DateTime]::UtcNow.ToString('o') }
        }
        if (!$prior -or $prior.state -ne $row.state -or $prior.approved -ne $row.approved -or
            $prior.exitObservedAt -cne $row.exitObservedAt) { $changed=$true }
        $apps += [pscustomobject]$row
    }
    $cleanup = [ordered]@{id=$id;session=$a.session;rootPid=$a.rootPid;apps=$apps
        unconfirmed=$unconfirmed
        remaining=@($apps | Where-Object state -eq 'present').Count
        unknown=@($apps | Where-Object state -eq 'unknown').Count;observationError=$a.observationError}
    if ($changed) {
        try { Write-RdpJson $receipt $cleanup -Replace:([bool]$last) }
        catch { $cleanup.recordError = $_.Exception.Message }
    }
    return [pscustomobject]$cleanup
}

function Get-RdpExitInstances($Offer) {
    if ($Offer.instances) { return $Offer.instances }
    if ($Offer.pid) { return $Offer }
}

# A batch is bound to the complete, ordered set originally seen by one worker.
# Single offers retain the pre-v0.2.15 shape.
function Test-RdpExitInstances($Job) {
    $r=$Job.exitReview
    $list=$Job.confirmCleanup.targets
    if ($list) {
        $names=@($list.image)
        if ($Job.activity.observationError -or $list.Count -gt 16) { return $false }
        $live=@($Job.activity.externalProcesses | Where-Object image -in $names | Sort-Object pid)
        if (@($names | Where-Object { $_ -cnotin $live.image }).Count) { return $false }
    }
    if (!$r.PSObject.Properties['instances']) {
        if ($list -and ($live.Count -ne 1 -or $live[0].state -cne 'present' -or $live[0].image -cne $r.image -or
            $live[0].pid -ne $r.pid -or $live[0].created -cne $r.created)) { return $false }
        return !$r.batchId -and (Test-IsolatedInteger $r.pid) -and $r.pid -gt 4 -and $r.created -cmatch '\A[0-9]{16,19}\z'
    }
    if ($r.instances -isnot [array] -or $r.instances.Count -lt 2 -or $r.instances.Count -gt 16 -or
        $r.pid -or $r.created -or $r.batchId -cnotmatch '\A[a-f0-9]{32}\z' -or
        $r.batchId -in ('0'*32),$Job.id,$r.offerId -or $Job.activity.observationError) { return $false }
    if (!$list) {
        $live=@($Job.activity.externalProcesses | Where-Object state -notin 'exited','replaced' | Sort-Object pid)
        if (@($Job.activity.externalProcesses | Where-Object image -eq $r.image).Count -ne $live.Count) { return $false }
    }
    if ($live.Count -ne $r.instances.Count) { return $false }
    $last=4
    for ($i=0;$i -lt $live.Count;$i++) {
        $x=$r.instances[$i]
        if (!(Test-IsolatedInteger $x.pid) -or $x.pid -le $last -or $x.created -cnotmatch '\A[0-9]{16,19}\z' -or
            $x.pid -ne $live[$i].pid -or $x.created -cne $live[$i].created -or $live[$i].state -cne 'present' -or
            $x.image -cne $live[$i].image -or $x.state -cne 'present' -or
            (!$list -and $x.image -cne $r.image) -or ($list -and $x.image -cnotin $names)) { return $false }
        $last=$x.pid
    }
    return $true
}

# An offer is a short-lived reference to a completed test, never an exit permit.
function Test-RdpExitBinding($Job,$Source,[string]$Sid,[int]$Origin,[string]$OfferId) {
    $r=$Job.exitReview
    if ($r.trackDelivery -or $Source.trackDelivery) {
        if ($r.trackDelivery -isnot [bool] -or !$r.trackDelivery -or
            $Source.trackDelivery -isnot [bool] -or !$Source.trackDelivery) { return $false }
    }
    if ($OfferId -cnotmatch '\A[a-f0-9]{32}\z' -or $OfferId -eq ('0'*32) -or $OfferId -ceq $Job.id -or
        $r.state -cne 'awaitingChoice' -or $r.offerId -cne $OfferId -or !(Test-RdpReviewableResult $Job) -or
        $Job.mode -cne 'run' -or $Job.id -cne $Source.id -or
        !$Job.interactive -or $Job.managed -or !$Source.interactive -or $Source.managed -or
        $Job.userSid -cne $Sid -or $Job.submitterSid -cne $Sid -or $Job.originSessionId -ne $Origin -or
        $Job.session -eq $Origin -or $r.image -cne $Source.confirmCleanup.image -or
        !(Test-RdpExitInstances $Job) -or !$r.logon -or
        $Job.confirmCleanup.registration -cne $Source.confirmCleanup.registration -or
        $Job.confirmCleanup.description -cne $Source.confirmCleanup.description) { return $false }
    if ($Source.confirmCleanup.PSObject.Properties['targets'] -or $Job.confirmCleanup.PSObject.Properties['targets']) {
        if ($Job.confirmCleanup.image -cne $r.image -or
            !(Test-RdpTargetList $Job.confirmCleanup.targets $Source.confirmCleanup.targets)) { return $false }
    }
    return $true
}

function Test-RdpExitOffer($Job,$Source,[string]$Sid,[int]$Origin,[string]$OfferId) {
    if (!(Test-RdpExitBinding $Job $Source $Sid $Origin $OfferId)) { return $false }
    $age=[DateTimeOffset]::UtcNow-[DateTimeOffset]::Parse($Job.exitReview.offeredAt)
    return $age.TotalSeconds -ge 0 -and $age.TotalSeconds -lt 300
}

# Delivery records never authorize a program. Project a fresh, acknowledged
# offer onto this read only. The test and its original deadlines stay intact.
function Read-RdpInitialDelivery($Job,$Inbox) {
    $r=$Job.exitReview
    $id=$Job.id
    $path="$Inbox\$id.initial.json"
    if (![IO.File]::Exists($path)) { return }
    if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked delivery.' }
    $note=Read-RdpJson $path
    if ($note.kind -cne 'initial' -or $note.id -cne $id -or $note.original -cne $r.offerId -or
        $note.busyAt -cne $r.offeredAt -or [string]$note.batchId -cne [string]$r.batchId) { throw 'Invalid initial delivery.' }
    if ($note.state -ceq 'unavailable') { return $note }
    $start=[DateTimeOffset]::Parse($note.busyAt)
    $claimed=[DateTimeOffset]::Parse($note.claimedAt)
    $sent=[DateTimeOffset]::Parse($note.offeredAt)
    if ($note.state -cne 'delivered' -or $note.offerId -cnotmatch '\A[a-f0-9]{32}\z' -or
        $note.offerId -in $id,$r.offerId,$r.batchId,('0'*32) -or
        $claimed -lt $start -or $sent -lt $claimed -or $sent -gt [DateTimeOffset]::UtcNow -or
        ($sent-$claimed).TotalSeconds -ge 60 -or ($sent-$start).TotalSeconds -ge 7200) {
        throw 'Invalid initial claim.'
    }
    $r | Add-Member NoteProperty initialOfferedAt $r.offeredAt
    $r | Add-Member NoteProperty initialId $r.offerId
    $r.offerId=$note.offerId
    $r.offeredAt=$note.offeredAt
    return $note
}

# Only a finished, released worker that stopped before the helper was
# launched can lead to one new question. Missing evidence is not a timeout.
# Re-read the immutable records on discovery, delivery and use.
function Get-RdpPreWindowsTimeout($Job,$Inbox,$First) {
    $id=$Job.id
    $key=$First.offerId
    $r=$Job.exitReview
    if (!$r.trackDelivery -or !$r.initialId -or $First.choice -cne 'showUac' -or
        $First.remind -isnot [bool] -or $First.remind -or $key -cne $r.offerId -or
        $key -cnotmatch '\A[a-f0-9]{32}\z' -or $First.id -cne $id -or
        [string]$First.batchId -cne [string]$r.batchId) { return }
    $state=[IO.Directory]::GetParent($Inbox).Parent.FullName
    $dir="$state\jobs\$key"
    foreach ($path in "$Inbox\$key.cancel","$Inbox\$key.recovered.json","$Inbox\$key.not-started.json",
        "$Inbox\$id.cancel","$Inbox\$id.allow.json","$dir\finish.claim","$dir\uac.request") {
        if ([IO.File]::Exists($path) -or [IO.Directory]::Exists($path)) { return }
    }
    if ([IO.Directory]::GetFileSystemEntries($dir,'console.*').Length) { return }
    foreach ($path in $dir,"$dir\claimed","$dir\started.json","$dir\result.json","$Inbox\$key.json",
        "$Inbox\$key.dispatch.json","$Inbox\$key.review-attempt.json") {
        if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { return }
    }
    if (!(Test-RdpClaimReleased $dir)) { return }
    $req=Read-RdpJson "$Inbox\$key.json"
    $dispatch=Read-RdpJson "$Inbox\$key.dispatch.json"
    $attempt=Read-RdpJson "$Inbox\$key.review-attempt.json"
    $started=Read-RdpJson "$dir\started.json"
    $done=Read-RdpJson "$dir\result.json"
    $e=$done.exitReview
    $desktop=if ($First.consoleLogon) { 'console' } else { 'rdp' }
    if ($dispatch.error -or [guid]$dispatch.instance -eq [guid]::Empty -or
        $attempt.id -cne $id -or $attempt.offerId -cne $key -or $attempt.desktop -cne $desktop -or
        [string]$attempt.batchId -cne [string]$r.batchId -or $attempt.retry -isnot [bool] -or
        $req.id -cne $key -or $req.mode -cne 'review' -or $req.reviewOf -cne $id -or
        $req.targetSessionId -ne $Job.session -or $req.targetUserSid -cne $Job.userSid -or
        $req.originSessionId -ne $Job.originSessionId -or $req.project -cne $Job.project -or
        $req.suite -cne $Job.suite -or $req.snapshot -cne $Job.snapshot -or
        [string]$req.consoleLogon -cne [string]$First.consoleLogon) { return }
    foreach ($record in $started,$done) {
        Assert-RdpRecordBinding $record $req $Job.submitterSid
        if ($record.reviewOf -cne $id -or $record.workerPid -le 0 -or
            $record.interactive -isnot [bool] -or !$record.interactive -or $record.managed -isnot [bool] -or $record.managed -or
            [string]$record.consoleLogon -cne [string]$First.consoleLogon) { return }
    }
    if ($started.state -cne 'running' -or $started.workerPid -ne $done.workerPid -or $started.started -cne $done.started -or
        $done.state -cne 'passed' -or $done.stage -cne 'complete' -or !(Test-IsolatedInteger $done.exitCode) -or $done.exitCode -ne 0 -or
        $e.reviewJobId -cne $key -or $e.state -cne 'expired' -or $e.handoff -cne 'ready' -or $e.consentDesktop -cne $desktop -or
        $e.uacRequested -isnot [bool] -or $e.uacRequested -or
        !(($e.reason -ceq 'dispatchTimeout' -and $e.stage -ceq 'binding') -or
          ($e.reason -ceq 'preparationTimeout' -and $e.stage -cin 'binding','snapshot','desktop'))) { return }
    foreach ($name in 'uacRequestedAt','requestedAt','helperExitCode','helperCheckMs','helperTiming') {
        if ($e.PSObject.Properties[$name]) { return }
    }
    $chosen=[DateTimeOffset]::Parse($First.chosenAt)
    $choiceAge=($chosen-[DateTimeOffset]::Parse($r.offeredAt)).TotalSeconds
    $begin=[DateTimeOffset]::Parse($done.started)
    $end=[DateTimeOffset]::Parse($e.finished)
    $finished=[DateTimeOffset]::Parse($done.finished)
    if ($choiceAge -lt 0 -or $choiceAge -ge 300 -or [DateTimeOffset]::Parse($attempt.receivedAt) -gt $chosen -or
        $chosen -gt $begin -or $begin -gt $end -or $end -gt $finished -or $finished -gt [DateTimeOffset]::UtcNow) { return }
    return $finished
}

function Read-RdpExitChoice($Job,$Inbox) {
    $r=$Job.exitReview
    $id=$Job.id
    $path="$Inbox\$id.choice.json"
    if ($r.trackDelivery) {
        $delivery=Read-RdpInitialDelivery $Job $Inbox
        if (!$delivery) {
            if ([IO.File]::Exists($path)) { throw 'Missing initial delivery.' }
            return [pscustomobject]@{choice='pendingDelivery'}
        }
        if ($delivery.state -ceq 'unavailable') { return [pscustomobject]@{choice='unavailable'} }
    }
    if (![IO.File]::Exists($path)) { return }
    $first=Read-RdpJson $path
    if ($r.trackDelivery -and $first.choice -ceq 'showUac' -and
        ($first.remind -isnot [bool] -or $first.remind)) { throw 'Invalid initial exit choice.' }
    if ($first.id -cne $id -or $first.offerId -cne $r.offerId -or [string]$first.batchId -cne [string]$r.batchId -or
        $r.offerId -cnotmatch '\A[a-f0-9]{32}\z') { throw 'Mismatched exit decision.' }
    $notePath="$Inbox\$id.reminder.json"
    $timeout=$r.trackDelivery -and $first.choice -ceq 'showUac' -and [IO.File]::Exists($notePath)
    if (!$timeout -and ($first.choice -cne 'busy' -or $first.remind -isnot [bool] -or !$first.remind)) { return $first }

    $busyAt=[DateTimeOffset]::Parse($first.chosenAt)
    $delay=($busyAt-[DateTimeOffset]::Parse($r.offeredAt)).TotalSeconds
    if ($delay -lt 0 -or $delay -ge 300) { throw 'Invalid initial choice time.' }
    if (![IO.File]::Exists($notePath)) { return $first }
    $note=Read-RdpJson $notePath
    if ($timeout) {
        if ($note.kind -cne 'preWindowsTimeout' -or $note.state -ceq 'unavailable') { return $first }
        $finished=Get-RdpPreWindowsTimeout $Job $Inbox $first
        if (!$finished -or $note.state -cne 'delivered' -or [DateTimeOffset]::Parse($note.claimedAt) -lt $finished) {
            throw 'Prior Windows request cannot be excluded.'
        }
    } elseif ($note.kind -and $note.kind -cne 'busy') { throw 'Invalid reminder kind.' }
    $age=([DateTimeOffset]::Parse($note.offeredAt)-$busyAt).TotalSeconds
    if ($note.id -cne $id -or $note.original -cne $r.offerId -or $note.busyAt -cne $first.chosenAt -or
        $age -lt 3 -or $age -ge 7200) { throw 'Invalid reminder binding.' }
    if ($note.state -ceq 'unavailable') {
        if ($note.error) { $r | Add-Member NoteProperty error $note.error }
        return [pscustomobject]@{choice='unavailable'}
    }
    if ($note.state -ceq 'delivered') {
        $claimed=[DateTimeOffset]::Parse($note.claimedAt)
        $lease=([DateTimeOffset]::Parse($note.offeredAt)-$claimed).TotalSeconds
        if (($claimed-$busyAt).TotalSeconds -lt 3 -or $lease -lt 0 -or $lease -ge 60 -or
            [string]$note.batchId -cne [string]$r.batchId) { throw 'Invalid reminder delivery.' }
    } elseif ($note.state -cne 'issued' -or $r.trackDelivery -or $r.batchId -or $note.claimedAt) {
        throw 'Unknown reminder format.'
    }
    if ($note.offerId -cnotmatch '\A[a-f0-9]{32}\z' -or
        $note.offerId -in $id,$r.offerId,$r.initialId,$r.batchId,('0'*32)) { throw 'Invalid reminder ID.' }
    $r.offerId=$note.offerId
    $r.offeredAt=$note.offeredAt
    $r | Add-Member NoteProperty reminded $true
    if ($timeout) { $r | Add-Member NoteProperty previousReviewId $first.offerId }
    $reply="$Inbox\$id.reply.json"
    if (![IO.File]::Exists($reply)) { return }
    $decision=Read-RdpJson $reply
    if ($decision.id -cne $id -or $decision.offerId -cne $r.offerId -or $decision.remind -or
        ($r.trackDelivery -and $decision.remind -isnot [bool]) -or
        [string]$decision.batchId -cne [string]$r.batchId) {
        throw 'Mismatched reminder reply.'
    }
    return $decision
}

# Project the one-use choice and its optional second receipt onto status. Never
# rewrite the original test result or launch anything from a receipt lookup.
function Update-RdpReviewStatus($Config,$Identity,$Inbox,$Status,$Request) {
    $r=$Status.exitReview
    if ($r.state -cne 'awaitingChoice') { return }
    $Status | Add-Member NoteProperty reviewPending $false -Force
    $Status | Add-Member NoteProperty reminderPending $false -Force
    $decision=Read-RdpExitChoice $Status $Inbox
    $owner=$Status.originSessionId -eq $Identity.Session -and !$Identity.Elevated -and
        $Identity.UserSid -ceq $Status.submitterSid -and $Identity.UserSid -ceq $Status.userSid
    if ($decision.choice -ceq 'pendingDelivery') {
        $r.state='pendingDelivery'
        $age=([DateTimeOffset]::UtcNow-[DateTimeOffset]::Parse($r.offeredAt)).TotalSeconds
        if ($age -lt 0 -or $age -ge 7200) { $r.state='expired' }
        elseif ($owner) { $Status | Add-Member NoteProperty initialPending $true }
        return
    }
    if (!$decision) {
        if (!$owner) { return }
        if (!(Test-RdpExitOffer $Status $Request $Identity.UserSid $Identity.Session $r.offerId)) {
            $r.state='expired'
        } elseif (!$r.reminded -and !$r.trackDelivery) { $Status.reviewPending=$true }
        return
    }
    if ($decision.choice -ceq 'busy') {
        $r.state='busy'
        if ($owner -and $decision.remind -is [bool] -and $decision.remind -and !$r.reminded) {
            $age=([DateTimeOffset]::UtcNow-[DateTimeOffset]::Parse($decision.chosenAt)).TotalSeconds
            if ($age -lt 0 -or $age -ge 7200) { $r.state='expired' }
            elseif (![IO.File]::Exists("$Inbox\$($Status.id).cancel")) { $Status.reminderPending=$true }
        }
        return
    }
    if ($decision.choice -ceq 'keep') { $r.state='kept'; return }
    $r.state='unavailable'
    $path="$Inbox\$($r.offerId).json"
    if ($decision.choice -cne 'showUac' -or ![IO.File]::Exists($path)) { return }
    $follow=Read-RdpJson $path
    if ($follow.mode -cne 'review' -or $follow.id -cne $r.offerId -or $follow.reviewOf -cne $Status.id) {
        throw 'Mismatched exit review job.'
    }
    $next=Get-RdpStatus $Config $follow $Inbox $Identity.UserSid
    if ([string]$follow.consoleLogon -cne [string]$decision.consoleLogon) { throw 'Consent desktop mismatch.' }
    $r | Add-Member NoteProperty consentDesktop $(if ($follow.consoleLogon) { 'console' } else { 'rdp' })
    $r | Add-Member NoteProperty reviewJobId $follow.id
    if ($null -eq $next.exitCode) { $r.state='requested' }
    elseif ($next.exitReview -and $next.reviewOf -ceq $Status.id -and $next.exitReview.reviewJobId -ceq $follow.id) {
        $Status.exitReview=$next.exitReview
    } else {
        $why=if ($next.reason) { $next.reason } else { 'missingReviewResult' }
        $r | Add-Member NoteProperty reason $why -Force
    }
    # Keep the evidence of an attempt even when the worker died before
    # publishing its terminal receipt. Neither marker proves UI visibility.
    $r=$Status.exitReview
    $marker=Join-Path $next.jobDirectory 'uac.request'
    if ([IO.File]::Exists($marker)) {
        $r | Add-Member NoteProperty uacRequested $true -Force
        if (!$r.uacRequestedAt) {
            $r | Add-Member NoteProperty uacRequestedAt ([IO.File]::GetCreationTimeUtc($marker).ToString('o'))
        }
    } elseif ($null -eq $next.exitCode) { $r | Add-Member NoteProperty uacRequested $false -Force }
}

function Get-RdpJobArtifacts {
    param([string]$Output, [string[]]$Names)
    if ([IO.File]::GetAttributes($Output) -band [IO.FileAttributes]::ReparsePoint) { throw 'Artifact output directory is a reparse point.' }
    foreach ($name in $Names) {
        Assert-RdpRelativePath $name
        $path = $Output
        foreach ($segment in ($name -split '[/\\]')) {
            $path = Join-Path $path $segment
            if (![IO.Directory]::Exists($path) -and ![IO.File]::Exists($path)) { break }
            if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) {
                throw "Artifact path contains a reparse point: $name"
            }
        }
        $filePath = Join-Path $Output $name
        $file = [IO.FileInfo]::new($filePath)
        [pscustomobject]@{path=$name; present=$file.Exists; bytes=if ($file.Exists) {$file.Length} else {$null}}
    }
}

function Assert-RdpRecordBinding($Record, $Request, [string]$SubmitterSid) {
    if ($Request.id -cnotmatch '\A[0-9a-f]{32}\z' -or $Record.id -cne $Request.id -or
        !(Test-IsolatedInteger $Record.session) -or $Record.session -ne $Request.targetSessionId -or
        $Record.userSid -ne $Request.targetUserSid -or $Record.account -ne $Request.targetAccount -or
        $Record.submitterSid -ne $SubmitterSid -or $Record.mode -cne $Request.mode -or
        $Record.originSessionId -ne $Request.originSessionId -or $Record.project -cne $Request.project -or
        $Record.suite -cne $Request.suite -or $Record.snapshot -cne $Request.snapshot -or
        $Record.approvalId -cne $Request.approvalId) {
        throw "Result binding mismatch for $($Request.id)."
    }
    if ($Request.PSObject.Properties['deploymentId'] -or $Record.PSObject.Properties['deploymentVerified']) {
        if ($Record.deploymentVerified -isnot [bool] -or $Record.stageName -isnot [string] -or
            $Record.stageName -cne $Request.stage -or $Record.deploymentId -isnot [string] -or
            $Record.deploymentId -cne $Request.deploymentId -or $Record.deploymentManifest -isnot [string] -or
            $Record.deploymentManifest -cne $Request.deploymentManifest -or
            ($Record.deploymentVerified -and ($Record.groupId -cne $Request.groupId -or
                $Record.autoApproved -isnot [bool] -or !$Record.autoApproved)) -or
            ($Record.state -cin 'running','passed','testFailed' -and !$Record.deploymentVerified)) {
            throw "Deployment receipt mismatch for $($Request.id)."
        }
    }
}

function Test-RdpObservationScope($Request,$Record,[string]$Sid,[int]$Origin) {
    # Disallow probes, legacy and interactive jobs even in the same session.
    return ($PSVersionTable.PSEdition -ceq 'Core' -and $Request.mode -ceq 'run' -and
        $Request.originSessionId -eq $Origin -and $Origin -gt 0 -and
        $Request.targetSessionId -gt 0 -and $Request.targetSessionId -ne $Origin -and
        $Request.targetUserSid -ceq $Sid -and $Record.submitterSid -ceq $Sid -and
        $Request.allowCurrent -is [bool] -and !$Request.allowCurrent -and
        $Request.managed -is [bool] -and $Request.managed -and
        $Request.ownerToken -cmatch '\A[0-9a-f]{32}\z' -and
        $Request.requireAutoApproval -is [bool] -and $Request.requireAutoApproval -and
        $Request.approvalId -cmatch '\A[0-9a-f]{32}\z' -and
        $Request.interactive -is [bool] -and !$Request.interactive -and
        $Record.autoApproved -is [bool] -and $Record.autoApproved -and $Record.managed -and
        !$Record.interactive -and $Record.protocol -eq 2 -and $Record.inputDesktop -ieq 'Default')
}

function Initialize-RdpObservation {
    if (!('RdpTest.Observation' -as [type])) { Add-Type -Path "$PSScriptRoot\Observation.cs" -ErrorAction Stop }
}

function Test-RdpInstanceRunning($Config, [guid]$Instance) {
    $task = Get-RdpTask $Config
    foreach ($running in $task.GetInstances(0)) {
        if ([guid]$running.InstanceGuid -eq $Instance) { return $true }
    }
    return $false
}

function Test-RdpClaimReleased([string]$JobDirectory) {
    # The new worker holds this handle through result publication. Legacy jobs left the
    # claimed marker closed; their exact RunEx instance is checked by the dispatcher.
    try {
        $marker = [IO.File]::Open((Join-Path $JobDirectory 'claimed'),'Open','Read','Read')
        $marker.Dispose()
        return $true
    } catch [IO.IOException] {
        if (($_.Exception.HResult -band 65535) -in @(32,33)) { return $false }
        throw
    }
}

function New-RdpObservedFailure($Started, [string]$JobDirectory, [string]$Source, [string]$Instance) {
    $rows = @(Get-IsolatedTestSessions | Where-Object Id -eq $Started.session)
    $reason = 'workerStopped'
    if (!$rows.Count) { $reason = 'removed' }
    elseif ($rows.Count -eq 1 -and $rows[0].UserSid -and $rows[0].UserSid -ne $Started.userSid) { $reason = 'removed' }
    elseif ($rows.Count -eq 1 -and $rows[0].State -eq 4) { $reason = 'disconnected' }
    $record = [ordered]@{}
    foreach ($field in $Started.PSObject.Properties) { $record[$field.Name] = $field.Value }
    $record.Remove('declaredArtifacts')
    $record.activity = Read-RdpActivity $Started $JobDirectory
    $record.state = 'environmentFailed'
    $record.exitCode = 1
    $record.reason = $reason
    $record.error = "The worker stopped before reporting completion. Target session $($Started.session) observed as '$reason'."
    $record.recoverySource = $Source
    $record.dispatchInstance = $Instance
    $record.finishTimeSource = 'observation'
    $record.finished = [DateTime]::UtcNow.ToString('o')
    $record.observedWtsState = if ($rows.Count -eq 1) { $rows[0].State } else { $null }
    $record.processExitCode = $null
    $record.probeExitCode = $null
    $record.artifacts = @()
    $record.logs = @()
    $output = Join-Path $JobDirectory 'output'
    try {
        $record.logs = @(Get-RdpJobArtifacts $JobDirectory @('stdout.txt','stderr.txt'))
        if ([IO.Directory]::Exists($output)) {
            $names = if ($Started.PSObject.Properties['declaredArtifacts']) { $Started.declaredArtifacts }
                     else { Get-RdpSnapshotFiles $output }
            $record.artifacts = @(Get-RdpJobArtifacts $output @($names | Where-Object { $_ }))
        }
    } catch { $record.artifactError = $_.Exception.Message }
    return [pscustomobject]$record
}

function Publish-RdpObservation([string]$Path, $Value) {
    try { Write-RdpJson -Path $Path -Value $Value }
    catch [IO.IOException] {
        if (![IO.File]::Exists($Path)) { throw }
        # Another observer or the worker published first. The caller validates the winner.
    }
    return Read-RdpJson $Path
}

function Get-RdpTerminalStatus($Result, $Request, [string]$SubmitterSid, [string]$Dir) {
    Assert-RdpRecordBinding $Result $Request $SubmitterSid
    if ($Result.state -cnotin 'passed','testFailed','environmentFailed','timedOut','cancelled' -or
        !(Test-IsolatedInteger $Result.exitCode) -or ($Result.state -ceq 'passed') -ne ($Result.exitCode -eq 0)) {
        throw "Result binding mismatch for $($Request.id); invalid terminal state/exit code."
    }
    $Result | Add-Member -Force -Name jobDirectory -Value $Dir -MemberType NoteProperty
    return $Result
}

function Set-RdpRunningStatus($Status, $Started, $Request, [string]$SubmitterSid) {
    Assert-RdpRecordBinding $Started $Request $SubmitterSid
    if ($Started.state -cne 'running' -or $null -ne $Started.exitCode) { throw 'Invalid worker start record.' }
    $Status.state = 'running'
    $Status.workerPid = $Started.workerPid
    $Status.activity = Read-RdpActivity $Started $Status.jobDirectory

    # Report the desktop actually validated by this worker at start. Older
    # receipts without desktop evidence retain their original status shape.
    $external = $Request.PSObject.Properties['externalLogon']
    if (!$external -and !$Started.PSObject.Properties['protocol'] -and !$Started.PSObject.Properties['inputDesktop']) { return }
    Assert-RdpBinding $Request $Started.id $Started $SubmitterSid
    if (!(Test-IsolatedInteger $Started.originSessionId) -or $Request.allowCurrent -or $Started.originSessionId -eq $Started.session -or
        !(Test-IsolatedInteger $Started.protocol) -or $Started.protocol -ne 2 -or
        $Started.inputDesktop -isnot [string] -or $Started.inputDesktop -ine 'Default' -or
        ($Started.interactive -and $Started.managed)) { throw 'Invalid worker desktop binding.' }
    if ($external -or $Started.PSObject.Properties['externalLogon']) {
        # Recovery must still work after a disconnect, without consulting the
        # current occupant of the same numeric session.
        Assert-RdpExternalBinding $Request $SubmitterSid
        if ($Started.externalLogon -isnot [string] -or $Started.externalLogon -cne $Request.externalLogon -or
            $Started.managed -isnot [bool] -or $Started.interactive -isnot [bool] -or $Started.autoApproved) {
            throw 'Invalid external worker logon.'
        }
    }
    foreach ($key in 'interactive','managed') {
        if (!$Started.PSObject.Properties[$key] -or !$Request.PSObject.Properties[$key]) { continue }
        if ($Started.$key -isnot [bool] -or $Request.$key -isnot [bool] -or $Started.$key -ne $Request.$key) {
            throw 'Invalid worker interaction mode.'
        }
        $Status[$key] = $Started.$key
    }
    foreach ($key in 'mode','session','project','suite','snapshot','started','workerPowerShell',
        'stageName','deploymentId','deploymentManifest','deploymentVerified') {
        if ($Started.PSObject.Properties[$key]) { $Status[$key] = $Started.$key }
    }
    if ($Started.autoApproved -is [bool]) { $Status.autoApproved = $Started.autoApproved }
    if ($external -and $Request.externalScriptReview -and [object]::Equals($Started.scriptReviewed,$true)) { $Status.scriptReviewed=$true }
}

function Get-RdpStatus($Config, $Request, [string]$Inbox, [string]$SubmitterSid) {
    if ($Request.id -cnotmatch '\A[0-9a-f]{32}\z' -or $Request.targetUserSid -ne $Config.targetSid) { throw 'Invalid job binding.' }
    $dir = Join-Path $Config.stateRoot ('jobs\' + $Request.id)
    $resultPath = Join-Path $dir 'result.json'
    if ([IO.File]::Exists($resultPath)) {
        return Get-RdpTerminalStatus (Read-RdpJson $resultPath) $Request $SubmitterSid $dir
    }
    $startPath = Join-Path $dir 'started.json'
    $started = $null
    $status = [ordered]@{id=$Request.id;state='queued';exitCode=$null;jobDirectory=$dir}
    if ([IO.File]::Exists($startPath)) {
        $started = Read-RdpJson $startPath
        Set-RdpRunningStatus $status $started $Request $SubmitterSid
    }
    $receipt = Join-Path $Inbox ($Request.id + '.dispatch.json')
    $inboxPath = Join-Path $Inbox ($Request.id + '.recovered.json')
    $noStart = Join-Path $Inbox ($Request.id + '.not-started.json')
    $dispatch = if ([IO.File]::Exists($receipt)) { Read-RdpJson $receipt }
    if ($dispatch.error) {
        if ($started) { throw 'Dispatch failure conflicts with the worker start record.' }
        $status.stage = 'dispatch'; $status.reason = 'dispatchFailed'
        $status.state = 'environmentFailed'; $status.exitCode = 1; $status.error = $dispatch.error
        return [pscustomobject]$status
    }
    $instance = ''
    if ($dispatch) {
        $instance = ([guid]$dispatch.instance).ToString('D')
        if ([guid]$instance -eq [guid]::Empty) { throw 'Missing RunEx instance GUID.' }
    }
    # A submitter receipt can only attest failure. Do not require a still-installed
    # task to read it. Protected worker records always take precedence.
    $cached = if ($started) { [IO.File]::Exists($inboxPath) } else { [IO.File]::Exists($noStart) }
    if (!$started -and !$cached) {
        $time = if ($dispatch) { $dispatch.time } else { $Request.requestedAt }
        if (([DateTimeOffset]::UtcNow - [DateTimeOffset]::Parse($time)).TotalSeconds -lt 15) {
            return [pscustomobject]$status
        }
    }
    if (!$cached -and $instance) {
        # A bound worker keeps an exclusive claim through atomic result publication.
        # An observer may be unable to enumerate scheduled tasks. A live claim can
        # only keep the job pending; recovery still requires the scheduler check.
        if ([IO.File]::Exists((Join-Path $dir 'claimed')) -and !(Test-RdpClaimReleased $dir)) { return [pscustomobject]$status }
        if ([IO.File]::Exists($resultPath)) { return Get-RdpTerminalStatus (Read-RdpJson $resultPath) $Request $SubmitterSid $dir }
        if (Test-RdpInstanceRunning $Config $instance) { return [pscustomobject]$status }
    }
    if ([IO.File]::Exists($resultPath)) { return Get-RdpTerminalStatus (Read-RdpJson $resultPath) $Request $SubmitterSid $dir }
    if (!$started) {
        # Avoid reporting failure while the worker is still acquiring its desktop
        # or verifying a large snapshot, including after a dispatcher crash.
        if ([IO.File]::Exists((Join-Path $dir 'claimed')) -and !(Test-RdpClaimReleased $dir)) { return [pscustomobject]$status }
        if ([IO.File]::Exists($startPath) -or [IO.File]::Exists($resultPath)) { return Get-RdpStatus $Config $Request $Inbox $SubmitterSid }
        $record = if ($cached) { Read-RdpJson $noStart } else {
            Publish-RdpObservation $noStart ([ordered]@{id=$Request.id;submitterSid=$SubmitterSid;requestedAt=$Request.requestedAt;instance=$instance})
        }
        if ($record.id -cne $Request.id -or $record.submitterSid -ne $SubmitterSid -or
            $record.requestedAt -ne $Request.requestedAt -or ($record.instance -and $record.instance -cne $instance)) {
            throw 'Unbound pre-start observation.'
        }
        $status.state = 'environmentFailed'; $status.exitCode = 1
        $status.stage = 'dispatch'; $status.reason = 'workerNotStarted'
        $status.error = if ($record.instance) { 'The scheduled instance ended before publishing its execution identity.' }
                        else { 'Dispatch was interrupted before a worker start or a scheduler receipt was published.' }
        return [pscustomobject]$status
    }
    if (!(Test-RdpClaimReleased $dir)) { return [pscustomobject]$status }
    if (!$started.PSObject.Properties['declaredArtifacts']) {
        # Older workers closed the claim marker immediately after creation. Check their
        # desktop lock as well before trusting a missing RunEx instance from an old receipt.
        $legacyLock = Join-Path $Config.stateRoot "desktops\$($started.session).lock"
        if ([IO.File]::Exists($legacyLock)) {
            try {
                $handle = [IO.File]::Open($legacyLock,'Open','Read','ReadWrite')
                $handle.Dispose()
            } catch [IO.IOException] {
                if (($_.Exception.HResult -band 65535) -in @(32,33)) { return [pscustomobject]$status }
                throw
            }
        }
    }

    if (![IO.File]::Exists($inboxPath)) {
        $record = New-RdpObservedFailure $started $dir 'scheduler-status' $instance
        if ($SubmitterSid -eq $Config.targetSid) {
            try { $record = Publish-RdpObservation $resultPath $record }
            catch [UnauthorizedAccessException] { $record = Publish-RdpObservation $inboxPath $record }
        } else { $record = Publish-RdpObservation $inboxPath $record }
    }
    # A protected worker result always wins, including publication concurrent with this poll.
    if ([IO.File]::Exists($resultPath)) { return Get-RdpTerminalStatus (Read-RdpJson $resultPath) $Request $SubmitterSid $dir }
    $record = Read-RdpJson $inboxPath
    Assert-RdpRecordBinding $record $Request $SubmitterSid
    if ($record.state -cne 'environmentFailed' -or $record.exitCode -ne 1 -or $null -ne $record.processExitCode -or
        $record.recoverySource -cne 'scheduler-status' -or $record.finishTimeSource -cne 'observation' -or
        $record.reason -cnotin 'disconnected','removed','workerStopped' -or $record.started -ne $started.started -or
        [string]$record.dispatchInstance -cne $instance) { throw 'Invalid submitter recovery receipt.' }
    return Get-RdpTerminalStatus $record $Request $SubmitterSid $dir
}
