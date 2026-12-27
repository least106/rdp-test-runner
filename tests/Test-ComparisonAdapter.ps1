#requires -Version 7.6
# Synthetic FrameRai roots and an in-memory scheduler only. No registered tasks,
# project deployment, GUI windows or production credentials are used.
$ErrorActionPreference='Stop'
$adapter=Join-Path (Split-Path -Parent $PSScriptRoot) 'projects\framerai'
$lab=[IO.Directory]::CreateTempSubdirectory('rdp-comparison-').FullName
$oldLocal=$env:LOCALAPPDATA
function Assert-Adapter($Ok,[string]$Message) { if (!$Ok) { throw $Message } }
function Assert-Rejected([scriptblock]$Call,[string]$Pattern='.') {
    try { $null=& $Call } catch {
        if ($_.Exception.Message -notmatch $Pattern) { throw }
        return
    }
    throw "Expected refusal: $Pattern"
}
function Get-Digest([string]$Path) { (Get-FileHash -LiteralPath $Path).Hash }
function Get-FakeTasks {
    $scheduler=[pscustomobject]@{}
    $scheduler|Add-Member ScriptMethod Connect {}
    $scheduler|Add-Member ScriptMethod GetFolder {param($Name) $this}
    $scheduler|Add-Member ScriptMethod GetTask {
        param($Name)
        $action=if ($Name -ceq 'FrameRai-IsolatedTests') {
            @{Path="$env:ProgramFiles\PowerShell\7\pwsh.exe";WorkingDirectory=$root;Type=0
              Arguments='-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$root+'\Run-RemoteJob.ps1"'}
        } else {
            @{Path="$runner\RdpDesktop.exe";WorkingDirectory=$runner;Arguments='--worker "$(Arg0)"';Type=0}
        }
        $actions=[pscustomobject]@{Count=1;action=$action}
        $actions|Add-Member ScriptMethod Item {param($N) $this.action}
        $task=[pscustomobject]@{State=$fake.state;Definition=@{Actions=$actions;Principal=@{
            UserId=$fake.sid;LogonType=3;RunLevel=0}}}
        $task|Add-Member ScriptMethod GetInstances {param($Flag) @()}
        $task
    }
    $scheduler
}
try {
    $env:LOCALAPPDATA=$lab
    $runner="$lab\RdpTestRunner"
    $deployed="$lab\Test Root"
    $src="$lab\Project"
    $scripts="$deployed\scripts"
    $jobs="$deployed\.jobs"
    $key=[guid]::NewGuid().ToString('N')
    $manifestRoot="$deployed\.deps\reimport-monitor-snapshots\$key"
    foreach ($dir in $runner,$scripts,$jobs,"$src\scripts","$manifestRoot\fixture") { [void][IO.Directory]::CreateDirectory($dir) }
    $fake=@{state=3;sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value}
    $config=@{version=1;targetSid=$fake.sid;submitterSids=@($fake.sid);taskName='runner';sharedLockFile="$jobs\dispatch.lock"}
    $config|ConvertTo-Json|Set-Content "$runner\runner.json"
    [IO.File]::WriteAllText($config.sharedLockFile,'')
    $installer="$lab\Install-Comparison.ps1"
    $source=[IO.File]::ReadAllText("$adapter\Install-Comparison.ps1")
    $fixture=$source.Replace('New-Object -ComObject Schedule.Service','Get-FakeTasks')
    if ($fixture -ceq $source -or $fixture.Contains('Schedule.Service')) { throw 'Scheduler mock unavailable.' }
    [IO.File]::WriteAllText($installer,$fixture)
    Copy-Item -LiteralPath "$adapter\Resolve-Comparison.ps1" -Destination $lab
    '# Read-MixedManifest Assert-IsolatedTestSession LOCALCUT_SCALE_AHEAD scale_take real-compare' | Set-Content "$src\scripts\Test-MixedTimeline.ps1"
    'old mixed'|Set-Content "$scripts\Test-MixedTimeline.ps1"
    'session fixture'|Set-Content "$scripts\Test-Session.ps1"
    'unrelated configuration'|Set-Content "$deployed\.deps\reimport-monitor.json"
    $worker="$scripts\Run-IsolatedTestJob.ps1"
    $submit="$scripts\Invoke-IsolatedTests.ps1"
    '# submit fixture','  $taskRequest | Add-Member NoteProperty sequence $taskTurn.sequence'|Set-Content $submit -Encoding utf8BOM
    '    $taskArgs=@(''-NoProfile'',''-ExecutionPolicy'',''Bypass'',''-File'',"$PSScriptRoot\Test-MixedTimeline.ps1",(''-''+$taskMode),''-TestRoot'',$taskRoot)'|Set-Content $worker
    $original=@(Get-Digest $worker; Get-Digest $submit)
    $params=@{TestRoot=$deployed;SourceRoot=$src}
    $lock=[IO.File]::Open($config.sharedLockFile,'Open','Read','ReadWrite')
    try { Assert-Rejected { & $installer @params } } finally { $lock.Dispose() }
    $fake.state=4
    Assert-Rejected { & $installer @params } 'idle'
    $fake.state=3
    $fake.sid='S-1-0-0'
    Assert-Rejected { & $installer @params } 'account'
    $fake.sid=$config.targetSid
    Assert-Adapter (!(Test-Path "$jobs\RdpLinkedGroupV1.json")) 'Busy adapter created state.'
    'PASS active worker lease, busy task and account mismatch block installation'

    # Inject failure just before the last file change to test partial rollback.
    $line='Set-AdapterFile $path $before[$name] $plan[$name]'
    Assert-Adapter ($fixture.Contains($line)) 'Missing rollback point'
    [IO.File]::WriteAllText($installer,$fixture.Replace($line,'if ($name -eq $dispatcher) { throw "fixture failure" }; '+$line))
    Assert-Rejected { & $installer @params } 'fixture failure'
    Assert-Adapter ((Get-Digest $worker) -ceq $original[0] -and (Get-Digest $submit) -ceq $original[1] -and
        !(Test-Path "$scripts\Resolve-Comparison.ps1") -and !(Test-Path "$jobs\RdpLinkedGroupV1.json")) 'Partial deployment not reverted'
    'PASS a failed last write restores both original entries and absence of helpers'
    [IO.File]::WriteAllText($installer,$fixture)
    $installed=& $installer @params
    $repeat=& $installer @params
    Assert-Adapter ($installed.changed -and !$repeat.changed -and $installed.backup -ceq $repeat.backup -and
        (Get-Content $worker -Raw).Contains('RdpLinkedGroupV1') -and (Get-Content $submit -Raw).Contains('RdpLinkedGroupV1')) 'Missing adapter'
    Assert-Adapter ((Get-Digest "$($installed.backup)\Run-IsolatedTestJob.ps1") -ceq $original[0]) 'Original backup'
    'PASS installation is idempotent with verified originals'

    $resolver="$scripts\Resolve-Comparison.ps1"
    $jobId=[guid]::NewGuid().ToString('N')
    $jobRoot="$jobs\$jobId"
    [void][IO.Directory]::CreateDirectory($jobRoot)
    $plan=[ordered]@{fast=$true;pressure=$true;reuse=$true;helper=$true;prepareScale=$true;fixedZoom=$false}
    $real="$manifestRoot\fixture\real.json"
    $plan|ConvertTo-Json|Set-Content $real
    $manifest="$manifestRoot\snapshot.json"
    $record=@{snapshot=$manifestRoot;files=@{'fixture/real.json'=(Get-Digest $real)}}
    $record|ConvertTo-Json|Set-Content $manifest
    $req=[pscustomobject]@{id=$jobId;mode='ReimportMonitor';sequence=42;groupId=[guid]::NewGuid().ToString('N')
        groupSnapshot=$key;groupRole='prebuilt';groupManifestHash=(Get-Digest $manifest);groupDeadlineUtc=[DateTimeOffset]::UtcNow.AddMinutes(3).ToString('o')}
    $resolve={ & $resolver -TestRoot $deployed -JobId $jobId -Request $req }
    $deadline=$req.groupDeadlineUtc
    $req.groupDeadlineUtc=[DateTimeOffset]::UtcNow.AddMinutes(-1).ToString('o')
    Assert-Rejected $resolve 'expired'
    $req.groupDeadlineUtc=$deadline
    $req.groupRole='ondemand'
    Assert-Rejected $resolve 'variant'
    $req.groupRole='prebuilt'
    $req.groupSnapshot='..\untrusted'
    Assert-Rejected $resolve 'field'
    $req.groupSnapshot=$key
    $req.groupManifestHash='A'*64
    Assert-Rejected $resolve 'hash'
    $req.groupManifestHash=Get-Digest $manifest
    Add-Content $real ' '
    Assert-Rejected $resolve 'hash'
    $plan|ConvertTo-Json|Set-Content $real
    Assert-Adapter (!(Test-Path "$jobRoot\.deps")) 'Untrusted file staged'
    'PASS expired, wrong-role, traversal and both digest mismatches are rejected before staging'
    & $resolve
    Assert-Adapter ((Get-Digest "$jobRoot\.deps\reimport-monitor.json") -ceq $req.groupManifestHash) 'Wrong prepared manifest'
    Assert-Rejected $resolve 'already exists'
    $jobId=[guid]::NewGuid().ToString('N')
    $req.id=$jobId
    [void][IO.Directory]::CreateDirectory("$jobs\$jobId")
    $plan.Remove('prepareScale')
    $plan|ConvertTo-Json|Set-Content $real
    $record.files['fixture/real.json']=Get-Digest $real
    $record|ConvertTo-Json|Set-Content $manifest
    $req.groupManifestHash=Get-Digest $manifest
    $req.groupRole='ondemand'
    $req=$req|ConvertTo-Json|ConvertFrom-Json
    & $resolve
    Assert-Adapter ((Get-Digest "$jobs\$jobId\.deps\reimport-monitor.json") -ceq $req.groupManifestHash -and
        (Get-Content "$deployed\.deps\reimport-monitor.json") -ceq 'unrelated configuration') 'Wrong on-demand manifest'
    'PASS both job-local manifests, native DateTime, replay refusal and unchanged global selection'

    $patched=[IO.File]::ReadAllBytes($worker)
    Add-Content $worker '# external change'
    Assert-Rejected { & $installer -TestRoot $deployed -Restore } 'changed'
    Assert-Adapter ((Get-Content $worker -Raw).Contains('external change')) 'Lost external change'
    [IO.File]::WriteAllBytes($worker,$patched)
    $restored=& $installer -TestRoot $deployed -Restore
    Assert-Adapter ($restored.state -eq 'restored' -and (Get-Digest $worker) -ceq $original[0] -and
        (Get-Digest $submit) -ceq $original[1] -and !(Test-Path $resolver) -and !(Test-Path "$scripts\Group-MixedTimeline.ps1") -and
        (Get-Content "$scripts\Test-MixedTimeline.ps1") -ceq 'old mixed') 'Original deployment not restored.'
    'PASS restore protects external edits and restores original bytes and helper absence'
} finally {
    $env:LOCALAPPDATA=$oldLocal
    $full=(Resolve-Path -LiteralPath $lab).Path
    if ([IO.Path]::GetDirectoryName($full) -ine [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -or
        [IO.Path]::GetFileName($full) -notlike 'rdp-comparison-*' -or
        ([IO.File]::GetAttributes($full) -band [IO.FileAttributes]::ReparsePoint)) { throw 'Unexpected fixture path' }
    Remove-Item -LiteralPath $full -Recurse -Force
}
