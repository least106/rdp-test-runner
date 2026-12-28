#requires -Version 7.6
# Real operator script and JSON writer. The deployment verifier and gate use a
# temporary installation, a private mutex and no task scheduler or desktop.
$ErrorActionPreference='Stop'
$repo=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
$scriptPath="$repo\projects\framerai\Set-ComparisonApproval.ps1"
$shell=Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'PowerShell\7\pwsh.exe'
$lab=[IO.Directory]::CreateTempSubdirectory('rdp-grant-test-').FullName
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$inbox="$lab\state\inbox\$sid"
$file="$inbox\framerai-comparison.approval.json"
$pre=[guid]::NewGuid().ToString('N')
$on=[guid]::NewGuid().ToString('N')
$other=[guid]::NewGuid().ToString('N')
$pair=@{InstallRoot=$lab;PrebuiltSnapshot=$pre;OnDemandSnapshot=$on}

function Confirm-Grant($Ok,[string]$Why) { if (!$Ok) { throw $Why } }
function Confirm-Refusal([scriptblock]$Action) {
    $before=if ([IO.File]::Exists($file)) { (Get-FileHash -LiteralPath $file).Hash }
    try { $null=& $Action } catch {
        $after=if ([IO.File]::Exists($file)) { (Get-FileHash -LiteralPath $file).Hash }
        Confirm-Grant ($before -ceq $after) 'A rejected operation changed the grant.'
        return
    }
    throw 'Unexpected acceptance.'
}
function Start-GrantWriter([string]$Demand) {
    $start=[Diagnostics.ProcessStartInfo]@{FileName=$shell;CreateNoWindow=$true;UseShellExecute=$false
        RedirectStandardOutput=$true;RedirectStandardError=$true}
    foreach ($arg in '-NoProfile','-NonInteractive','-File',$scriptPath,'-InstallRoot',$lab,
            '-PrebuiltSnapshot',$pre,'-OnDemandSnapshot',$Demand,'-MaxBudgetSeconds','1200') {
        $start.ArgumentList.Add($arg)
    }
    [Diagnostics.Process]::Start($start)
}
function Save-TestJson($Path,$Value) { [IO.File]::WriteAllText($Path,($Value|ConvertTo-Json -Depth 6)) }
$writers=@()
try {
    [void][IO.Directory]::CreateDirectory($inbox)
    foreach ($f in 'Common.ps1','Session.ps1') { [IO.File]::Copy("$repo\src\core\$f","$lab\$f") }
    $config=@{version=1;targetSid=$sid;submitterSids=@($sid);stateRoot="$lab\state"}
    Save-TestJson "$lab\runner.json" $config
    [IO.File]::WriteAllText("$lab\AutoDesktop.ps1",@'
function Enter-RdpLifecycle([switch]$QueueOnly) {
    if (!$QueueOnly) { throw 'No desktop lock in a grant operation.' }
    $m=[Threading.Mutex]::new($false,'Local\'+[IO.Path]::GetFileName($PSScriptRoot))
    if (!$m.WaitOne(10000)) { throw 'Test lock timed out.' }
    return $m
}
function Exit-RdpLifecycle($Gate) { $Gate.ReleaseMutex(); $Gate.Dispose() }
'@)
    [IO.File]::WriteAllText("$lab\Queue.ps1",@'
function Get-RdpIntent { (Get-FileHash -LiteralPath "$PSScriptRoot\binding").Hash }
'@)
    [IO.File]::WriteAllText("$lab\LegacyGroup.ps1",@'
function New-RdpComparisonApproval($Config,$Identity,$Prebuilt,$OnDemand,$MaxBudgetSeconds) {
    if ($Config.targetSid -cne $Identity.UserSid) { throw 'Wrong account.' }
    Start-Sleep -Milliseconds 50
    [pscustomobject]@{version=1;grantId=[guid]::NewGuid().ToString('N');userSid=$Identity.UserSid
        prebuilt=$Prebuilt;ondemand=$OnDemand;maxBudgetSeconds=$MaxBudgetSeconds;binding=Get-RdpIntent}
}
'@)
    [IO.File]::WriteAllText("$lab\binding",'first-adapter')
    Confirm-Refusal { & $scriptPath @pair -MaxBudgetSeconds 29 }
    Confirm-Refusal { & $scriptPath @pair -MaxBudgetSeconds 1801 }
    Confirm-Refusal { & $scriptPath @pair -MaxBudgetSeconds 1200 -Revoke }
    Confirm-Refusal { & $scriptPath @pair -Revoke:$false }
    foreach ($bad in $pre,('0'*32),('A'*32),'abc','..\file') {
        Confirm-Refusal { & $scriptPath -InstallRoot $lab -PrebuiltSnapshot $pre -OnDemandSnapshot $bad -MaxBudgetSeconds 30 }
    }
    $config.targetSid='S-1-0-0'
    Save-TestJson "$lab\runner.json" $config
    Confirm-Refusal { & $scriptPath @pair -MaxBudgetSeconds 30 }
    $config.targetSid=$sid
    $config.submitterSids=@()
    Save-TestJson "$lab\runner.json" $config
    Confirm-Refusal { & $scriptPath @pair -MaxBudgetSeconds 30 }
    $config.submitterSids=@($sid)
    Save-TestJson "$lab\runner.json" $config
    'PASS comparison grant rejects malformed IDs, ambiguous actions, invalid budgets and unbound users'

    $first=& $scriptPath @pair -MaxBudgetSeconds 30 | ConvertFrom-Json
    $again=& $scriptPath @pair -MaxBudgetSeconds 30 | ConvertFrom-Json
    $stored=Get-Content -LiteralPath $file -Raw|ConvertFrom-Json
    Confirm-Grant ($first.granted -and $first.grantId -ceq $again.grantId -and $first.grantId -ceq $stored.grantId -and
        $stored.version -eq 1 -and $stored.prebuilt -ceq $pre -and $stored.ondemand -ceq $on -and
        $stored.userSid -ceq $sid -and $stored.maxBudgetSeconds -eq 30) 'Expected a single bound grant.'
    Confirm-Refusal { & $scriptPath @pair -MaxBudgetSeconds 1200 }
    Confirm-Refusal { & $scriptPath -InstallRoot $lab -PrebuiltSnapshot $pre -OnDemandSnapshot $other -MaxBudgetSeconds 30 }
    Confirm-Refusal { & $scriptPath -InstallRoot $lab -PrebuiltSnapshot $on -OnDemandSnapshot $pre -Revoke }
    [IO.File]::WriteAllText("$lab\binding",'different-adapter')
    Confirm-Refusal { & $scriptPath @pair -MaxBudgetSeconds 30 }
    'PASS same-pair replay preserves the grant ID and refuses pair, binding or budget changes'

    $stored.userSid='S-1-0-0'
    Save-TestJson $file $stored
    Confirm-Refusal { & $scriptPath @pair -Revoke }
    $stored.userSid=$sid
    $stored.maxBudgetSeconds='30'
    Save-TestJson $file $stored
    Confirm-Refusal { & $scriptPath @pair -MaxBudgetSeconds 30 }
    $stored.maxBudgetSeconds=30
    Save-TestJson $file $stored
    $null=& $scriptPath @pair -Revoke
    $renewed=& $scriptPath @pair -MaxBudgetSeconds 1800 | ConvertFrom-Json
    Confirm-Grant ($renewed.grantId -cne $first.grantId -and $renewed.maxBudgetSeconds -eq 1800) 'Grant ID was reused.'
    $null=& $scriptPath @pair -Revoke
    'PASS stored identity and field types are checked and new grants rotate the ID'

    $writers+=Start-GrantWriter $on
    $writers+=Start-GrantWriter $other
    foreach ($proc in $writers) { Confirm-Grant ($proc.WaitForExit(20000)) 'Concurrent writer timeout.' }
    $stored=Get-Content -LiteralPath $file -Raw|ConvertFrom-Json
    $winner=@($writers|Where-Object ExitCode -eq 0)
    Confirm-Grant ($winner.Count -eq 1 -and $stored.ondemand -cin $on,$other -and
        $stored.grantId -ceq ($winner[0].StandardOutput.ReadToEnd()|ConvertFrom-Json).grantId -and
        @(Get-ChildItem -LiteralPath $inbox -Force).Count -eq 1) 'Conflicting grants or orphaned temporary files.'
    'PASS concurrent operators cannot replace each other or publish unrelated files'

    [IO.File]::Delete("$lab\binding")
    [IO.File]::Delete("$lab\LegacyGroup.ps1")
    $pair.OnDemandSnapshot=$stored.ondemand
    $reply=& $scriptPath @pair -Revoke | ConvertFrom-Json
    Confirm-Grant (!$reply.granted -and ![IO.File]::Exists($file)) 'Revocation depended on the deployment.'
    'PASS revocation requires the original pair but no active adapter or snapshot'
} finally {
    foreach ($proc in $writers) { $proc.Dispose() }
    $resolved=[IO.Path]::GetFullPath($lab)
    if ([IO.Path]::GetDirectoryName($resolved) -ieq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
        [IO.Path]::GetFileName($resolved).StartsWith('rdp-grant-test-',[StringComparison]::Ordinal)) {
        [IO.Directory]::Delete($resolved,$true)
    }
}
