#requires -Version 7.6
# Synchronous, in-process contract for a dispatcher already sharing this FIFO.
# The parent owns the only ticket. The project still creates each request,
# validates WTS, takes the dispatch lock and runs its registered worker.
function Assert-RdpLegacyBudget($Batch,[int]$Minimum=0) {
    $left=[Math]::Min(($Batch.deadline-[DateTimeOffset]::UtcNow).TotalSeconds,
        $Batch.group.budgetSeconds-$Batch.clock.Elapsed.TotalSeconds)
    if ($left -le $Minimum) { throw [TimeoutException]::new('Legacy group budget exhausted.') }
    # The old wait API accepts whole seconds only. Rounding down could
    # return "missing receipt" before the actual deadline. Dispatch and
    # completion are still checked against the precise absolute deadline.
    [int][Math]::Ceiling($left)
}

function Assert-RdpLegacyTicket($Batch) {
    $g=$Batch.group
    $inbox=$Batch.inbox
    if ($Batch.approval) {
        # A queued grant can be revoked or replaced. Never adopt a new grant.
        try { $null=Confirm-RdpComparisonApproval $inbox $Batch.approval $g.budgetSeconds }
        catch { $Batch.failure='approvalRequired'; throw }
    }
    if (Test-RdpQueuePaused $inbox) { $Batch.failure='queuePaused'; throw 'Queue paused.' }
    $head=@(Get-RdpTurns $Batch.config $Batch.identity $inbox)[0]
    if (!$head -or $head.id -cne $g.id -or $head.kind -cne 'legacy' -or !$head.queueTicket.Local -or
        $head.taskName -cne $Batch.taskName -or $head.project -cne $g.project -or $head.suite -cne 'group' -or
        $head.sequence -ne $g.sequence -or $head.originSessionId -ne $g.originSessionId -or
        $head.owner.pid -ne $PID -or $head.owner.start -ne $g.owner.start) { throw 'Lost group reservation.' }
    if ($Batch.desktop) {
        $live=Get-RdpLiveHost (Get-RdpHostPath $Batch.config $Batch.identity)
        if (!$live -or $live.session -ne $g.session -or $live.token -cne $Batch.desktop.token -or
            $live.session -eq (Get-IsolatedConsoleSessionId)) { throw 'Managed desktop changed.' }
    }
    $null=Assert-RdpLegacyBudget $Batch
}

function Wait-RdpLegacySlot($Batch) {
    do {
        $gate=Enter-RdpLifecycle
        try {
            Assert-RdpLegacyTicket $Batch
            if (!(Test-RdpLegacyBusy $Batch.taskName) -and (Test-RdpDispatchAvailable $Batch.config $Batch.task)) {
                if (!$Batch.desktop) {
                    $Batch.desktop=Get-RdpGroupTarget $Batch.config $Batch.identity $gate
                    $Batch.group.session=$Batch.desktop.session
                    Assert-RdpLegacyTicket $Batch
                    if ($Batch.approval) { $Batch.group.managed=$true }
                }
                return
            }
        } finally { Exit-RdpLifecycle $gate }
        Start-Sleep -Milliseconds 150
    } while ($true)
}

function Enter-RdpLegacyItem($Batch,$Config,$Identity,$Id,$Project,$Suite,$TaskName) {
    $g=$Batch.group
    $item=$Batch.current
    if (!$item -or $item.id -or $item.state -cne 'pending' -or $item.mode -cne $Suite -or
        $Project -cne $g.project -or $TaskName -cne $Batch.taskName -or $Id -ceq $g.id -or
        $g.items.id -ccontains $Id -or $Identity.Session -ne $g.originSessionId -or
        $Identity.UserSid -cne $Batch.identity.UserSid -or $Config.targetSid -cne $Identity.UserSid -or
        $Config.stateRoot -ine $Batch.config.stateRoot -or $Config.sharedLockFile -ine $Batch.config.sharedLockFile) {
        throw 'Invalid legacy group child.'
    }
    $gate=Enter-RdpLifecycle
    try {
        Assert-RdpLegacyTicket $Batch
        $item.id=$Id
        $item.session=$g.session
        # The original dispatcher attaches its own selected session next.
        [pscustomobject]@{id=$Id;groupId=$g.id;queuedAt=$g.queuedAt;sequence=$g.sequence}
    } finally { Exit-RdpLifecycle $gate }
}

# Called by the linked dispatcher after its normal checks under its own file
# lock. Check the parent again just before it publishes the child request.
function Set-RdpLegacyGroupRequest($Turn,$Request) {
    $b=$RdpLegacyBatch
    $g=$b.group
    $item=$b.current
    if (!$item.id -or $item.dispatched -or $Turn.id -cne $item.id -or $Turn.groupId -cne $g.id -or
        $Request.id -cne $item.id -or $Request.mode -cne $item.mode -or $Request.sequence -ne $g.sequence -or
        $Request.originSessionId -ne $g.originSessionId -or $Request.targetSessionId -ne $g.session -or
        $Request.targetUserSid -cne $b.identity.UserSid -or $Turn.session -ne $g.session) {
        throw 'Legacy child binding changed.'
    }
    $gate=Enter-RdpLifecycle
    try {
        Assert-RdpLegacyTicket $b
        if ($b.approval) { Assert-RdpComparisonFiles $b.adapter $item }
        $Request | Add-Member NoteProperty groupId $g.id
        $Request | Add-Member NoteProperty groupDeadlineUtc $g.deadlineUtc
        $Request | Add-Member NoteProperty groupRole $item.role
        if ($item.snapshot) {
            $Request | Add-Member NoteProperty groupSnapshot $item.snapshot
            $Request | Add-Member NoteProperty groupManifestHash $item.manifestHash
        }
        $item.dispatched=$true
        $item.state='running'
        Write-RdpJson $b.path $g -Replace
        $null=Assert-RdpLegacyBudget $b
    } finally { Exit-RdpLifecycle $gate }
}

function Read-RdpLegacyResult($Batch,$Item,$ExitCode) {
    $g=$Batch.group
    $dir=Join-Path $Batch.root ".jobs\$($Item.id)"
    $req=Read-RdpJson "$dir\request.json"
    $start=Read-RdpJson "$dir\started.json"
    $result=Read-RdpJson "$dir\result.json"
    if (!$Item.dispatched -or $req.groupId -cne $g.id -or $req.groupDeadlineUtc -cne $g.deadlineUtc -or
        $req.sequence -ne $g.sequence -or $req.groupRole -cne $Item.role -or
        $req.targetUserSid -cne $Batch.identity.UserSid -or $req.targetSessionId -ne $g.session -or
        $req.originSessionId -ne $g.originSessionId -or $start.originSessionId -ne $g.originSessionId -or
        $start.protocol -ne 2 -or $start.adminToken -isnot [bool] -or $start.adminToken -or
        !(Test-IsolatedInteger $result.exitCode) -or $null -eq $ExitCode -or $result.exitCode -ne $ExitCode -or
        $start.workerPowerShell -cne $result.workerPowerShell -or $req.mode -cne $Item.mode -or $req.id -cne $Item.id) {
        throw 'Legacy result binding mismatch.'
    }
    foreach ($r in $start,$result) {
        if ($r.id -cne $Item.id -or $r.mode -cne $Item.mode -or $r.session -ne $g.session -or
            $r.userSid -cne $Batch.identity.UserSid -or $r.workerShell -ine $Batch.shell -or
            ([version]$r.workerPowerShell).Major -ne 7) { throw 'Wrong legacy worker.' }
    }
    if ($Item.snapshot -and ($req.groupManifestHash -cne $Item.manifestHash -or $req.groupSnapshot -cne $Item.snapshot)) {
        throw 'Legacy snapshot changed.'
    }
    $Item.started=$start.started
    $Item.finished=$result.finished
    $Item.exitCode=$result.exitCode
    $Item.workerPowerShell=$result.workerPowerShell
    & $Batch.verify $Batch $dir $Item
    $Item.state=if ($result.exitCode -eq 0) { 'passed' } else { 'testFailed' }
}

function Invoke-RdpLegacyGroup($Config,$Identity,$Inbox,$Adapter,$Items,[int]$BudgetSeconds,$Id,$Intent) {
    $path="$Inbox\$Id.group.json"
    $gate=Enter-RdpLifecycle
    try {
        if ([IO.File]::Exists($path)) { return Get-RdpGroupStatus $Config $Identity $Inbox $Id $Intent }
        foreach ($suffix in 'json','turn.json','intake.json','queue-end.json','cancel','local') {
            if ([IO.File]::Exists("$Inbox\$Id.$suffix")) { throw 'Reserved request ID.' }
        }
        $group=[pscustomobject]@{id=$Id;mode='group';legacy=$true;project=$Adapter.project;sequence=$null
            state='queued';reason=$null;exitCode=$null;budgetSeconds=$BudgetSeconds;queuedAt=[DateTimeOffset]::UtcNow.ToString('o')
            started=$null;deadlineUtc=$null;finished=$null;session=$null;items=$Items;originSessionId=$Identity.Session
            intent=$Intent;owner=(Get-RdpQueueOwner ([Diagnostics.Process]::GetCurrentProcess()))}
        if ($Adapter.approval) {
            $null=Confirm-RdpComparisonApproval $Inbox $Adapter.approval $BudgetSeconds
            $group|Add-Member NoteProperty autoApproved $true
            $group|Add-Member NoteProperty managed $false
        }
        Write-RdpJson $path $group
    } finally { Exit-RdpLifecycle $gate }
    $turn=$null
    $RdpLegacyBatch=$null
    $batch=@{config=$Config;identity=$Identity;group=$group;inbox=$Inbox;path=$path
        approval=$Adapter.approval;adapter=$Adapter
        taskName=$Adapter.taskName;root=$Adapter.root;shell=$Adapter.shell;verify=$Adapter.verify;failure='queueFailed'}
    try {
        $turn=Enter-RdpLocalTurn $Config $Identity $Id 'legacy' $Adapter.project 'group' $Adapter.taskName
        $turn | Add-Member NoteProperty groupOrigin $Identity.Session
        $batch.clock=[Diagnostics.Stopwatch]::StartNew()
        $start=[DateTimeOffset]::UtcNow
        $batch.deadline=$start.AddSeconds($BudgetSeconds)
        $group.sequence=$turn.sequence
        $group.queuedAt=$turn.queuedAt
        $group.state='running'
        $group.started=$start.ToString('o')
        $group.deadlineUtc=$batch.deadline.ToString('o')
        Write-RdpJson $path $group -Replace
        $batch.task=Get-RdpTask $Config
        $failure=$null
        foreach ($item in $Items) {
            $batch.failure='desktopUnavailable'
            Wait-RdpLegacySlot $batch
            $batch.failure='dispatchRejected'
            & $Adapter.check $Adapter $item
            $remaining=Assert-RdpLegacyBudget $batch 10
            $batch.current=$item
            # Dynamic scope only, bounded to one synchronous script invocation.
            $RdpLegacyBatch=$batch
            try {
                $global:LASTEXITCODE=$null
                & $Adapter.entry -Mode $item.mode -SessionId $group.session -TimeoutSeconds $remaining *> $null
                $code=$LASTEXITCODE
            } finally { $RdpLegacyBatch=$null }
            if (!$item.dispatched) { throw 'Legacy dispatcher did not accept the group binding.' }
            $batch.failure='invalidReceipt'
            Read-RdpLegacyResult $batch $item $code
            Write-RdpJson $path $group -Replace
            if ([DateTimeOffset]::Parse($item.finished) -gt $batch.deadline) { throw [TimeoutException]::new('Finished late.') }
            if ($item.exitCode -ne 0) {
                if (!$failure) { $failure=$item }
                if ($item.mode -ceq 'Probe') { break }
            }
        }
        if ($failure) { Complete-RdpGroup $group 'testFailed' $failure.exitCode 'childFailed' }
        else { Complete-RdpGroup $group 'passed' 0 $null }
    } catch {
        $expired=$_.Exception -is [TimeoutException] -or ($batch.clock -and
            ($batch.clock.Elapsed.TotalSeconds -ge $BudgetSeconds -or [DateTimeOffset]::UtcNow -ge $batch.deadline))
        if ($item.dispatched -and $item.state -ceq 'running') {
            $item.state='unknown'
            $item.reason=$batch.failure
        }
        if ($expired) { Complete-RdpGroup $group 'timedOut' 124 'groupTimeout' }
        elseif ($batch.failure -ceq 'queuePaused') { Complete-RdpGroup $group 'cancelled' 125 'queuePaused' }
        else {
            Complete-RdpGroup $group 'environmentFailed' 1 $batch.failure
            [Console]::Error.WriteLine($_.Exception.Message)
        }
    } finally {
        try { Write-RdpJson $path $group -Replace }
        finally { Exit-RdpLocalTurn $turn }
    }
    Get-RdpGroupStatus $Config $Identity $Inbox $Id
}

# The linked root comes exclusively from runner.json. No arbitrary task
# names, scripts or command lines are taken from the CLI or a manifest.
function Assert-RdpComparisonFiles($Adapter,$Item) {
    $root=$Adapter.root
    foreach ($name in $Adapter.files.Keys) {
        $path="$root\$name"
        if (([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) -or
            (Get-FileHash -LiteralPath $path).Hash -cne $Adapter.files[$name]) { throw 'Linked dispatcher or deployment changed.' }
    }
    if ($Item.snapshot -and (Get-FileHash -LiteralPath "$root\.deps\reimport-monitor-snapshots\$($Item.snapshot)\snapshot.json").Hash -cne $Item.manifestHash) {
        throw 'Selected comparison snapshot changed.'
    }
}

function Confirm-RdpComparisonResult($Batch,$Directory,$Item) {
    if ($Item.mode -ceq 'Probe') {
        if ($Item.exitCode) { return }
        $p=Read-RdpJson "$Directory\probe.json"
        if ($p.id -cne $Item.id -or $p.session -ne $Item.session -or $p.userSid -cne $Batch.identity.UserSid -or
            $p.protocol -ne 2 -or $p.inputDesktop -cne 'Default' -or !$p.testRootWritable) { throw 'Invalid input desktop probe.' }
        return
    }
    $report=Read-RdpJson "$Directory\.deps\reimport-monitor-results\$($Item.id)\job.json"
    $expected="$($Batch.root)\.deps\reimport-monitor-snapshots\$($Item.snapshot)"
    if ($report.job -cne $Item.id -or $report.session -ne $Item.session -or $report.sid -cne $Batch.identity.UserSid -or
        $report.protocol -ne 2 -or $report.snapshot -ine $expected -or $report.manifestHash -cne $Item.manifestHash -or
        $report.status -cnotin 'passed','failed' -or ($report.status -ceq 'passed') -ne ($Item.exitCode -eq 0) -or
        ($Item.exitCode -eq 0 -and (!$report.steps.Count -or ($report.steps|Where-Object exitCode -ne 0)))) {
        throw 'Unbound or inconsistent ReimportMonitor result.'
    }
    $Item.checks=$report.steps.Count
}

function Get-RdpComparisonAdapter($Config) {
    $lock=$Config.sharedLockFile
    if ($lock -notmatch '\A[A-Za-z]:\\.+\\\.jobs\\dispatch\.lock\z') { throw 'FrameRai must already share the queue lock.' }
    $root=Split-Path -Parent (Split-Path -Parent $lock)
    $shell=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PowerShell\7\pwsh.exe'
    $name='FrameRai-IsolatedTests'
    $service=New-Object -ComObject Schedule.Service
    $service.Connect()
    $t=$service.GetFolder('\').GetTask($name)
    $def=$t.Definition
    $action=$def.Actions.Item(1)
    if (!$t.Enabled -or !$def.Settings.AllowDemandStart -or $def.Actions.Count -ne 1 -or
        $def.Principal.LogonType -ne 3 -or $def.Principal.RunLevel -ne 0 -or $action.Type -ne 0 -or
        $action.Path -ine $shell -or $action.WorkingDirectory.TrimEnd('\') -ine $root -or
        $action.Arguments -ine ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$root+'\Run-RemoteJob.ps1"')) {
        throw 'The configured lock does not match the limited FrameRai dispatcher.'
    }
    foreach ($path in $root,"$root\.jobs","$root\scripts","$root\.deps","$root\.deps\reimport-monitor-snapshots",$lock) {
        if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked directories are unsupported.' }
    }
    $marker="$root\.jobs\RdpLinkedGroupV1.json"
    if (![IO.File]::Exists($marker)) { throw 'Install the optional FrameRai comparison adapter first.' }
    $record=Read-RdpJson $marker
    if ($record.version -ne 1) { throw 'Unexpected comparison adapter version.' }
    $files=@{}
    foreach ($script in 'Invoke-IsolatedTests.ps1','Run-IsolatedTestJob.ps1','Group-MixedTimeline.ps1','Resolve-Comparison.ps1') {
        $files["scripts\$script"]=$record.installed.$script
    }
    foreach ($script in 'Invoke-Tests.ps1','Run-RemoteJob.ps1','scripts\Test-Session.ps1','.jobs\RdpLinkedGroupV1.json') {
        $files[$script]=(Get-FileHash -LiteralPath "$root\$script").Hash
    }
    $adapter=@{root=$root;entry="$root\Invoke-Tests.ps1";taskName=$name;project='framerai';shell=$shell
        files=$files;check={param($a,$i) Assert-RdpComparisonFiles $a $i}
        verify={param($b,$d,$i) Confirm-RdpComparisonResult $b $d $i}}
    Assert-RdpComparisonFiles $adapter $null
    $adapter
}

function Get-RdpComparisonSnapshot($Root,$Id,$Prebuilt) {
    $path="$Root\.deps\reimport-monitor-snapshots\$Id"
    $manifest="$path\snapshot.json"
    $settings="$path\fixture\real.json"
    foreach ($part in $path,$manifest,"$path\fixture",$settings) {
        if ([IO.File]::GetAttributes($part) -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected snapshot link.' }
    }
    $hash=(Get-FileHash -LiteralPath $manifest).Hash
    $m=Read-RdpJson $manifest
    $s=Read-RdpJson $settings
    if ($m.snapshot -ine $path -or !$m.git -or $m.files.'fixture/real.json' -cne (Get-FileHash -LiteralPath $settings).Hash -or
        $hash -cne (Get-FileHash -LiteralPath $manifest).Hash -or $s.fixedZoom -or $s.queueStall -or
        !$s.helper -or !$s.reuse -or !$s.fast -or !$s.pressure -or
        ($s.PSObject.Properties['prepareScale'] -and $s.prepareScale -isnot [bool]) -or [bool]$s.prepareScale -ne $Prebuilt) {
        throw 'Expected a bound dynamic scaling snapshot with the requested preparation mode.'
    }
    # Ignore only the selected directory and the single experimental switch.
    $s.PSObject.Properties.Remove('prepareScale')
    $m.PSObject.Properties.Remove('snapshot')
    $m.files.PSObject.Properties.Remove('fixture/real.json')
    $files=$m.files
    $m.PSObject.Properties.Remove('files')
    $parts=foreach ($record in $s,$files,$m) {
        $ordered=[ordered]@{}
        foreach ($key in ($record.PSObject.Properties.Name|Sort-Object -CaseSensitive)) { $ordered[$key]=$record.$key }
        $ordered
    }
    @{hash=$hash;binding=Get-RdpIntent $parts}
}

function New-RdpComparisonPlan($Config,$Identity,$Prebuilt,$OnDemand,[int]$BudgetSeconds) {
    if ($Identity.Elevated -or $Identity.Session -le 0 -or $Identity.UserSid -cne $Config.targetSid -or
        $Config.submitterSids -notcontains $Identity.UserSid -or $BudgetSeconds -lt 30 -or $BudgetSeconds -gt 1800 -or
        $Prebuilt -ceq $OnDemand -or ![RdpTest.QueueStore]::ValidId($Prebuilt) -or
        ![RdpTest.QueueStore]::ValidId($OnDemand)) { throw 'Invalid comparison request.' }
    $adapter=Get-RdpComparisonAdapter $Config
    $plans=@{prebuilt=Get-RdpComparisonSnapshot $adapter.root $Prebuilt $true
        ondemand=Get-RdpComparisonSnapshot $adapter.root $OnDemand $false}
    if ($plans.prebuilt.binding -cne $plans.ondemand.binding) { throw 'Comparison inputs differ beyond the preparation switch.' }
    $items=foreach ($role in 'probe','prebuilt','ondemand') {
        [pscustomobject]@{id=$null;role=$role;state='pending';reason=$null;exitCode=$null;dispatched=$false
            mode=$(if ($role -eq 'probe') { 'Probe' } else { 'ReimportMonitor' })
            snapshot=$(if ($role -eq 'prebuilt') { $Prebuilt } elseif ($role -eq 'ondemand') { $OnDemand })
            manifestHash=$plans[$role].hash;session=$null;started=$null;finished=$null;workerPowerShell=$null;checks=$null}
    }
    $files=[ordered]@{}
    foreach ($n in ($adapter.files.Keys|Sort-Object -CaseSensitive)) { $files[$n]=$adapter.files[$n] }
    $binding=Get-RdpIntent @('FrameRai-V1',$Identity.UserSid,$adapter.root,$adapter.taskName,$adapter.shell,
        $files,$Prebuilt,$plans.prebuilt.hash,$OnDemand,$plans.ondemand.hash)
    @{adapter=$adapter;items=$items;binding=$binding;userSid=$Identity.UserSid;prebuilt=$Prebuilt;ondemand=$OnDemand}
}

# Only the local, interactive setup script writes this record. The MCP
# protocol has no tool to mint, modify, enumerate or revoke permissions.
function New-RdpComparisonApproval($Config,$Identity,$Prebuilt,$OnDemand,[int]$MaxBudgetSeconds) {
    $plan=New-RdpComparisonPlan $Config $Identity $Prebuilt $OnDemand $MaxBudgetSeconds
    [pscustomobject]@{version=1;grantId=[guid]::NewGuid().ToString('N');userSid=$Identity.UserSid
        prebuilt=$Prebuilt;ondemand=$OnDemand;maxBudgetSeconds=$MaxBudgetSeconds
        binding=(Get-RdpIntent @($plan.binding,$MaxBudgetSeconds))}
}

function Confirm-RdpComparisonApproval($Inbox,$Expected,[int]$BudgetSeconds) {
    $path="$Inbox\framerai-comparison.approval.json"
    try {
        if ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint) { throw 'Link' }
        $grant=ConvertFrom-Json -InputObject ([IO.File]::ReadAllText($path)) -DateKind String -NoEnumerate
        if ($grant -isnot [pscustomobject] -or !(Test-IsolatedInteger $grant.maxBudgetSeconds)) { throw 'Invalid record' }
        $binding=if ($Expected.grantId) { $Expected.binding } else { Get-RdpIntent @($Expected.binding,$grant.maxBudgetSeconds) }
        if ($grant.version -eq 1 -and (Test-IsolatedInteger $grant.version) -and
            (Test-IsolatedInteger $grant.maxBudgetSeconds) -and $grant.maxBudgetSeconds -ge $BudgetSeconds -and
            $grant.maxBudgetSeconds -le 1800 -and $grant.grantId -is [string] -and [RdpTest.QueueStore]::ValidId($grant.grantId) -and
            (!$Expected.grantId -or ($Expected.grantId -ceq $grant.grantId -and $Expected.maxBudgetSeconds -eq $grant.maxBudgetSeconds)) -and
            $grant.userSid -is [string] -and $grant.prebuilt -is [string] -and $grant.ondemand -is [string] -and
            $grant.binding -is [string] -and $Expected.userSid -ceq $grant.userSid -and $Expected.prebuilt -ceq $grant.prebuilt -and
            $Expected.ondemand -ceq $grant.ondemand -and $binding -ceq $grant.binding) { return $grant }
    } catch { }
    throw 'Comparison approval required.'
}

function Start-RdpComparisonCoordinator($Inbox,$Prebuilt,$OnDemand,$BudgetSeconds,$Id,$Intent,$GrantId,$Config,$Identity) {
    # Use the same short-lived, hidden PowerShell host as the FIFO drainer.
    # No dependency on the lifetime of the chat, MCP pipes or wait calls.
    $start=[Diagnostics.ProcessStartInfo]::new((Get-RdpPowerShell))
    $start.UseShellExecute=$true
    $start.WindowStyle='Hidden'
    $start.WorkingDirectory=$PSScriptRoot
    foreach ($arg in '-NoLogo','-NoProfile','-NonInteractive','-WindowStyle','Hidden','-File',
        "$PSScriptRoot\rdp-test.ps1",'compare-worker',$Prebuilt,$OnDemand,$BudgetSeconds,$Id,$GrantId) {
        $start.ArgumentList.Add([string]$arg)
    }
    $p=[Diagnostics.Process]::Start($start)
    try {
        $clock=[Diagnostics.Stopwatch]::StartNew()
        do {
            if ([IO.File]::Exists("$Inbox\$Id.group.json")) {
                return Get-RdpGroupStatus $Config $Identity $Inbox $Id $Intent
            }
            if ($p.WaitForExit(60) -and ![IO.File]::Exists("$Inbox\$Id.group.json")) {
                if ($p.ExitCode -eq 6) { throw 'Comparison approval required.' }
                throw 'Comparison coordinator stopped before admission.'
            }
        } while ($clock.Elapsed.TotalSeconds -lt 45)
        throw 'Comparison admission still pending. Query the original request ID.'
    } finally { $p.Dispose() }
}

function Invoke-RdpFrameComparison($Config,$Identity,$Inbox,$Prebuilt,$OnDemand,[int]$BudgetSeconds,$Id,
        [switch]$Background,[string]$ExpectedGrant) {
    if (![RdpTest.QueueStore]::ValidId($Id) -or $Identity.Elevated -or $Identity.Session -le 0 -or
        $Identity.UserSid -cne $Config.targetSid -or $Config.submitterSids -notcontains $Identity.UserSid) { throw 'Invalid comparison request.' }
    $kind=if ($Background -or $ExpectedGrant) { 'approvedComparison' } else { 'legacyComparison' }
    $intent=Get-RdpIntent @($Identity.Session,$kind,'framerai',$Prebuilt,$OnDemand,$BudgetSeconds)
    if ([IO.File]::Exists("$Inbox\$Id.group.json")) { return Get-RdpGroupStatus $Config $Identity $Inbox $Id $intent }
    $plan=New-RdpComparisonPlan $Config $Identity $Prebuilt $OnDemand $BudgetSeconds
    if ($Background -or $ExpectedGrant) {
        $grant=Confirm-RdpComparisonApproval $Inbox $plan $BudgetSeconds
        if ($ExpectedGrant -and $ExpectedGrant -cne $grant.grantId) { throw 'Comparison approval required.' }
        if ($Background) {
            foreach ($suffix in 'json','turn.json','intake.json','queue-end.json','cancel','local') {
                if ([IO.File]::Exists("$Inbox\$Id.$suffix")) {
                    if ([IO.File]::Exists("$Inbox\$Id.group.json")) { return Get-RdpGroupStatus $Config $Identity $Inbox $Id $intent }
                    throw 'Reserved request ID.'
                }
            }
            return Start-RdpComparisonCoordinator $Inbox $Prebuilt $OnDemand $BudgetSeconds $Id $intent $grant.grantId $Config $Identity
        }
        $plan.adapter.approval=$grant
    }
    Invoke-RdpLegacyGroup $Config $Identity $Inbox $plan.adapter $plan.items $BudgetSeconds $Id $intent
}
