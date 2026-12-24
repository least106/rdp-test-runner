param(
    [Parameter(Mandatory)][string]$Manifest,
    [Parameter(Mandatory)][string[]]$Submitter,
    [switch]$Replace,
    [string]$RefreshSuite,
    [string]$CleanupSuite,
    [string]$CleanupApp
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Common.ps1"
$config = Get-RdpConfiguration
$enroll = $PSBoundParameters.ContainsKey('CleanupSuite') -or $PSBoundParameters.ContainsKey('CleanupApp')
if ($enroll) {
    Assert-RdpName $CleanupSuite
    if ($RefreshSuite -or $CleanupApp -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_-]{0,62}\.exe\z') {
        throw 'Specify one dedicated companion EXE and suite at registration. Refresh cannot enroll a companion.'
    }
}
$path = (Get-Item -LiteralPath $Manifest -ErrorAction Stop).FullName
$source = [IO.Path]::GetDirectoryName($path)
$name = [IO.Path]::GetFileName($path)
$inputManifest = Read-RdpJson $path
Assert-RdpName $inputManifest.project
$sourceRoot = $null
try { $sourceRoot = Get-RdpLocalPath $source -Directory }
catch { if ($RefreshSuite) { throw } } # Other registrations cannot inherit project approval from a linked source.
$recordPath = Join-Path $config.registryRoot ($inputManifest.project + '.json')
if ([IO.File]::Exists($recordPath) -ne $Replace.IsPresent) { throw 'Use -Replace only to replace an existing project registration.' }
$sids = @(foreach ($user in $Submitter) {
    $sid = Get-RdpSid $user
    if ($config.submitterSids -notcontains $sid) { throw "Submitter has no installation inbox: $sid" }
    $sid
})
if (-not $sids.Count) { throw 'Select at least one authorized submitter.' }
if ($RefreshSuite) {
    Assert-RdpName $RefreshSuite
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $previous = Read-RdpJson $recordPath
    if (!$Replace -or $sids.Count -ne 1 -or $sids[0] -cne $sid -or $sid -cne $config.targetSid -or
        $previous.project -cne $inputManifest.project -or @($previous.submitterSids).Count -ne 1 -or $previous.submitterSids[0] -cne $sid) {
        throw 'Refresh requires an existing single-account registration.'
    }
    $approvalPath = Get-RdpApprovalPath $config $previous.project $RefreshSuite $sid
    $activeGrant = Read-RdpJson $approvalPath
    if ($activeGrant.scope -cne 'project' -or $activeGrant.paused -or !$activeGrant.projectRoot -or
        !$sourceRoot.StartsWith($activeGrant.projectRoot + '\',[StringComparison]::OrdinalIgnoreCase)) {
        throw 'Refresh requires an active project approval and a snapshot under the approved project root.'
    }
    # An unchanged rebuild must not consume another full snapshot or
    # invalidate snapshot-specific approvals for other suites.
    if ($name -ceq $previous.manifest -and (Get-RdpSnapshotId $source) -ceq $previous.snapshot) {
        $current = Resolve-RdpSuite $config $previous.project $RefreshSuite $sid ([pscustomobject]@{})
        $check = Get-RdpAutoApproval $config $previous.project $RefreshSuite $sid $current (Get-RdpRequirements $current) $null
        if ($check.approved -and $check.scope -ceq 'project' -and $check.grantId -ceq $activeGrant.grantId) {
            $previous | Add-Member NoteProperty unchanged $true
            $previous | ConvertTo-Json
            return
        }
    }
}
# Copy into a fresh directory. Preserve a list of the entries created by this registration
# so a failed validation can be rolled back without traversing or deleting foreign entries.
$snapshotParent = [IO.Path]::GetFullPath($config.snapshotRoot).TrimEnd('\')
$stageId = [guid]::NewGuid().ToString('N')
$stage = [IO.Path]::GetFullPath((Join-Path $snapshotParent $stageId))
if ($stage.StartsWith($source.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Prepare the project snapshot outside its installation.' }
if (-not [IO.Directory]::Exists($snapshotParent) -or
    ([IO.File]::GetAttributes($snapshotParent) -band [IO.FileAttributes]::ReparsePoint)) { throw 'Invalid installation snapshot directory.' }
$null = New-Item -ItemType Directory -Path $stage -ErrorAction Stop
$created = [Collections.Generic.List[string]]::new()
$created.Add($stage)
try {
    foreach ($entry in Get-RdpSnapshotFiles $source -IncludeDirectories) {
        $relative = $entry.TrimEnd('\')
        Assert-RdpRelativePath $relative
        $target = Join-Path $stage $relative
        if ($entry.EndsWith('\')) {
            $null = New-Item -ItemType Directory -Path $target -ErrorAction Stop
            $created.Add($target)
        } else {
            # Reserve exclusively before streaming so even a partial copy belongs to this request.
            $destination = [IO.File]::Open($target,'CreateNew','Write','None')
            $created.Add($target)
            try {
                $inputFile = [IO.File]::OpenRead((Join-Path $source $relative))
                try { $inputFile.CopyTo($destination) } finally { $inputFile.Dispose() }
            } finally { $destination.Dispose() }
        }
    }
    $manifestCopy = Read-RdpJson (Join-Path $stage $name)
    if ($manifestCopy.version -ne 1 -or $manifestCopy.project -cne $inputManifest.project -or
        $manifestCopy.suites -isnot [pscustomobject] -or -not @($manifestCopy.suites.PSObject.Properties).Count) { throw 'Invalid version 1 project manifest.' }
    $snapshot = Get-RdpSnapshotId $stage
    foreach ($suite in $manifestCopy.suites.PSObject.Properties) {
        Assert-RdpName $suite.Name
        $null = ConvertTo-RdpSuite -Definition $suite.Value -Root $stage -Snapshot $snapshot
    }
    $record = [ordered]@{project=$manifestCopy.project; snapshot=$snapshot; snapshotRoot=$stage; manifest=$name; submitterSids=$sids}
    if ($sourceRoot) { $record.sourceRoot=$sourceRoot }
    # Enrollment is a deployment decision. A manifest, override or automatic
    # rebuild cannot add a target or carry this choice over to a new snapshot.
    if ($enroll) {
        $match = $manifestCopy.suites.PSObject.Properties[$CleanupSuite]
        if (!$sourceRoot -or !$match -or $match.Name -cne $CleanupSuite -or !$match.Value.requiresInteraction -or
            $match.Value.requiresAdministrator -or $match.Value.executable -ieq $CleanupApp -or
            $sids.Count -ne 1 -or $sids[0] -cne $config.targetSid -or
            $sids[0] -cne [Security.Principal.WindowsIdentity]::GetCurrent().User.Value) {
            throw 'Cleanup requires a separate, dedicated companion for a same-account interactive suite.'
        }
        $original = Get-RdpLocalPath (Join-Path $sourceRoot $CleanupApp)
        $copy = Get-RdpLocalPath (Join-Path $stage $CleanupApp)
        $hash = (Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash
        if ((Get-FileHash -LiteralPath $original -Algorithm SHA256).Hash -cne $hash) { throw 'Companion changed during registration.' }
        $record.cleanupTarget = [ordered]@{suite=$CleanupSuite;image=$CleanupApp;sha256=$hash}
    }
    if ($RefreshSuite) {
        # Check the copied bytes before committing. Rejection leaves the prior
        # registration and its authorized submitters untouched.
        $selected = $manifestCopy.suites.PSObject.Properties[$RefreshSuite]
        if (!$selected -or $selected.Name -cne $RefreshSuite) { throw 'Missing approved suite.' }
        $bound = ConvertTo-RdpSuite $selected.Value $stage $snapshot ([pscustomobject]@{})
        Set-RdpRegistrationBinding $bound $record
        $decision = Get-RdpAutoApproval $config $record.project $RefreshSuite $sid $bound (Get-RdpRequirements $bound) $null
        if (!$decision.approved -or $decision.scope -cne 'project' -or $decision.grantId -cne $activeGrant.grantId) {
            throw "Project refresh declined: $($decision.reason)."
        }
        if ((Read-RdpJson $recordPath).snapshotRoot -cne $previous.snapshotRoot) { throw 'Registration changed during refresh.' }
    }
    Write-RdpJson -Path $recordPath -Value $record -Replace:$Replace
} catch {
    $failure = $_
    try {
        if ([IO.Path]::GetDirectoryName($stage) -ine $snapshotParent -or [IO.Path]::GetFileName($stage) -cne $stageId -or
            ([IO.File]::GetAttributes($snapshotParent) -band [IO.FileAttributes]::ReparsePoint)) { throw 'Snapshot parent changed.' }
        for ($i = $created.Count - 1; $i -ge 0; $i--) {
            $item = [IO.Path]::GetFullPath($created[$i])
            if ($item -ine $stage -and !$item.StartsWith($stage + '\',[StringComparison]::OrdinalIgnoreCase)) {
                throw "Unexpected path in rollback: $item"
            }
            $ancestor = $item
            while ($ancestor -ine $snapshotParent) {
                if ([IO.File]::GetAttributes($ancestor) -band [IO.FileAttributes]::ReparsePoint) {
                    throw "Reparse point in rollback path: $ancestor"
                }
                $ancestor = [IO.Path]::GetDirectoryName($ancestor)
            }
            if ([IO.Directory]::Exists($item)) { [IO.Directory]::Delete($item,$false) }
            else { [IO.File]::Delete($item) }
        }
    } catch {
        Write-Warning "Failed to clean the unpublished snapshot '$stage': $($_.Exception.Message)"
    }
    throw $failure
}
$record | ConvertTo-Json
