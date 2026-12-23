# Run from Windows PowerShell. Each invocation prints one JSON value on stdout.
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\Session.ps1"

. "$PSScriptRoot\AutoDesktop.ps1"

function Write-RdpReply($Value) { ConvertTo-Json -InputObject $Value -Depth 10 }

try {
    $command = $args[0]
    if ($command -notin 'sessions','projects','desktop','release','probe','run','status','cancel') {
        throw 'Usage: rdp-test sessions | projects | desktop | release | probe [--session N] [--desktop managed|existing|auto] | run --project NAME|MANIFEST --suite NAME [--session N] [--wait SECONDS] [--set NAME=VALUE] | status ID | cancel ID'
    }
    $identity = Get-RdpExecutionIdentity
    if ($command -eq 'sessions') {
        if ($args.Count -ne 1) { throw 'sessions takes no arguments.' }
        $console = Get-IsolatedConsoleSessionId
        $rows = @(foreach ($row in Get-IsolatedTestSessions) {
            $eligible = $row.Id -gt 0 -and $row.Id -ne $console -and $row.Id -ne $identity.Session -and $row.State -eq 0 -and
                $row.Protocol -eq 2 -and !$row.Error -and (Test-IsolatedSessionSid $row.UserSid)
            [pscustomobject]@{id=$row.Id;account=$row.Account;userSid=$row.UserSid;state=$row.State;protocol=$row.Protocol;eligible=$eligible;error=$row.Error}
        })
        Write-RdpReply $rows
        exit 0
    }

    $config = Get-RdpConfiguration
    if ($config.submitterSids -notcontains $identity.UserSid) { throw 'No registered inbox for this account.' }
    if ($command -in 'desktop','release') {
        if ($args.Count -ne 1) { throw "$command takes no arguments." }
        if ($command -eq 'desktop') { Write-RdpReply (Get-RdpDesktopInfo $config $identity) }
        else { Write-RdpReply (Stop-RdpManagedDesktop $config $identity (Get-RdpTask $config)) }
        exit 0
    }
    if ($command -eq 'projects') {
        if ($args.Count -ne 1) { throw 'projects takes no arguments.' }
        # Discovery only. Resolve-RdpSuite verifies the complete snapshot on submission.
        $projects = @(foreach ($file in Get-ChildItem -LiteralPath $config.registryRoot -File -Filter '*.json' | Sort-Object Name) {
            $record = Read-RdpJson $file.FullName
            if ($record.submitterSids -notcontains $identity.UserSid) { continue }
            Assert-RdpName $record.project
            $manifest = Read-RdpJson (Join-Path $record.snapshotRoot $record.manifest)
            if ($record.project -cne $file.BaseName -or $manifest.project -cne $record.project -or $manifest.version -ne 1) {
                throw "Invalid registration: $($file.Name)"
            }
            [pscustomobject]@{project=$record.project; suites=@($manifest.suites.PSObject.Properties.Name); snapshot=$record.snapshot}
        })
        Write-RdpReply $projects
        exit 0
    }
    $inbox = Join-Path $config.stateRoot ('inbox\' + $identity.UserSid)
    if ($command -in 'status','cancel') {
        if ($args.Count -ne 2 -or $args[1] -cnotmatch '\A[0-9a-f]{32}\z') { throw "$command requires a canonical job ID." }
        $id = $args[1]
        $request = Read-RdpJson (Join-Path $inbox "$id.json")
        if ($request.id -cne $id) { throw 'Request identity mismatch.' }
        $status = Get-RdpStatus $config $request $inbox $identity.UserSid
        if ($command -eq 'cancel' -and $null -eq $status.exitCode) {
            $marker = [IO.File]::Open((Join-Path $inbox "$id.cancel"),'OpenOrCreate','Write','ReadWrite')
            $marker.Dispose()
            $status | Add-Member -Name cancellationRequested -Value $true -MemberType NoteProperty
        }
        Write-RdpReply $status
        exit ([int]$status.exitCode)
    }

    $options = @{}
    $overrides = @{}
    $allowed = @('--session','--wait','--desktop')
    if ($command -eq 'run') { $allowed += @('--project','--suite','--set') }
    for ($i=1; $i -lt $args.Count; $i+=2) {
        $key = $args[$i]
        if ($key -cnotin $allowed -or $i+1 -ge $args.Count) { throw "Invalid or incomplete option: $key" }
        $value = [string]$args[$i+1]
        if ($key -eq '--set') {
            $parts = $value -split '=',2
            if ($parts.Count -ne 2 -or $overrides.ContainsKey($parts[0])) { throw 'Expected a unique --set NAME=VALUE.' }
            Assert-RdpName $parts[0]
            $overrides[$parts[0]] = $parts[1]
        } else {
            if ($options.ContainsKey($key)) { throw "Duplicate option: $key" }
            $options[$key] = $value
        }
    }
    if ($options.ContainsKey('--desktop') -and $options['--desktop'] -cnotin 'managed','auto','existing') { throw 'Expected --desktop managed, auto or existing.' }
    $waitSeconds = 1800
    if ($options.ContainsKey('--wait') -and (-not [int]::TryParse($options['--wait'],[ref]$waitSeconds) -or $waitSeconds -lt 0)) { throw 'Invalid wait duration.' }
    $session = -1
    if ($options.ContainsKey('--session') -and (-not [int]::TryParse($options['--session'],[ref]$session) -or $session -le 0)) { throw 'Invalid explicit session ID.' }
    $managedOnly = $options['--desktop'] -eq 'managed' -or (!$options.ContainsKey('--desktop') -and $session -eq -1)
    if ($managedOnly -and $session -ne -1) { throw 'Cannot combine --desktop managed with --session.' }
    $project = $null
    $suite = $null
    $snapshot = $null
    $manifest = $null
    if ($session -eq $identity.Session) { throw 'The calling session cannot run a test.' }
    if ($command -eq 'run') {
        $project = $options['--project']
        $suite = $options['--suite']
        if (!$project -or !$suite) { throw 'run requires --project and --suite.' }
        if ($project -match '[\\/.]') {
            $manifest = Get-Item -LiteralPath $project -ErrorAction Stop
            $project = (Read-RdpJson $manifest.FullName).project
        }
        $bound = Resolve-RdpSuite $config $project $suite $identity.UserSid ([pscustomobject]$overrides) -ManifestFile $manifest
        $snapshot = $bound.Snapshot
    }
    $task = Get-RdpTask $config
    $gate = Enter-RdpLifecycle
    try {
        $select = @{OriginSessionId=$identity.Session;ConsoleSessionId=(Get-IsolatedConsoleSessionId);SessionId=$session}
        $target = Get-RdpSubmissionTarget $config $identity $select ($options['--desktop'] -eq 'existing') $managedOnly
        if ($target.UserSid -ne $config.targetSid) { throw "Session $($target.Id) has no registered worker in this installation." }
        $select.SessionId = $target.Id
        $select.ConsoleSessionId = Get-IsolatedConsoleSessionId
        $target = Select-IsolatedTestSession -Sessions @(Get-IsolatedTestSessions) -User $config.targetSid @select
        $live = Get-RdpLiveHost (Get-RdpHostPath $config $identity)
        $managed = $null -ne $live -and $live.session -eq $target.Id
        if ($managedOnly -and !$managed) { throw 'The managed viewer is no longer available.' }
        $ownerToken = $null
        if ($managed) {
            $ownerToken = $live.token
            $stop = [Threading.EventWaitHandle]::OpenExisting("Local\RdpTestRunner.Stop.$($live.token)")
            try { if ($stop.WaitOne(0)) { throw 'The desktop is being released.' } } finally { $stop.Dispose() }
            $refresh = [Threading.EventWaitHandle]::OpenExisting("Local\RdpTestRunner.Refresh.$($live.token)")
            try { $null = $refresh.Set() } finally { $refresh.Dispose() }
        }
        $id = [guid]::NewGuid().ToString('N')
        $request = [pscustomobject]@{version=1;id=$id;mode=$command;originSessionId=$identity.Session;targetSessionId=$target.Id
            targetUserSid=$target.UserSid;targetAccount=$target.Account;allowCurrent=$false;project=$project;suite=$suite
            snapshot=$snapshot;managed=$managed;ownerToken=$ownerToken;overrides=[pscustomobject]$overrides;requestedAt=[DateTimeOffset]::UtcNow.ToString('o')}
        Write-RdpJson (Join-Path $inbox "$id.json") $request
        [Console]::Error.WriteLine("Job $id -> session $($target.Id)")
        $receipt = @{time=[DateTimeOffset]::UtcNow.ToString('o');instance=$null;error=$null}
        try {
            $instance = $task.RunEx([string]$id,12,[int]$target.Id,[string]$target.UserSid)
            $receipt.instance = $instance.InstanceGuid
        } catch { $receipt.error = $_.Exception.Message }
        Write-RdpJson (Join-Path $inbox "$id.dispatch.json") $receipt
    } finally { Exit-RdpLifecycle $gate }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $status = Get-RdpStatus $config $request $inbox $identity.UserSid
        if ($null -ne $status.exitCode) { Write-RdpReply $status; exit ([int]$status.exitCode) }
        if ($waitSeconds -eq 0) { Write-RdpReply $status; exit 0 }
        if ($timer.Elapsed.TotalSeconds -ge $waitSeconds) {
            $status | Add-Member -Name waitExpired -Value $true -MemberType NoteProperty
            Write-RdpReply $status
            exit 3
        }
        Start-Sleep -Milliseconds 250
    } while ($true)
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
