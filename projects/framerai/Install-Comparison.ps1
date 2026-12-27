#requires -Version 7.6
# Only the legacy dispatcher and worker need integration. Leave the ordinary
# mixed-timeline script, project-wide snapshot and scheduled tasks untouched.
[CmdletBinding(DefaultParameterSetName='Install')]
param(
    [Parameter(Mandatory)][string]$TestRoot,
    [Parameter(Mandatory,ParameterSetName='Install')][string]$SourceRoot,
    [Parameter(Mandatory,ParameterSetName='Restore')][switch]$Restore
)
$ErrorActionPreference='Stop'
$identity=[Security.Principal.WindowsIdentity]::GetCurrent()
$admin=[Security.Principal.WindowsPrincipal]::new($identity).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($admin -or ![Environment]::Is64BitProcess -or $PSVersionTable.PSVersion.Major -ne 7) {
    throw 'Run as the ordinary test account in 64-bit PowerShell 7.6 or later in 7.x.'
}
$root=[IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath($TestRoot))
$runner=Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
$jobs="$root\.jobs"
$lock="$jobs\dispatch.lock"
$marker="$jobs\RdpLinkedGroupV1.json"
$dispatcher='Invoke-IsolatedTests.ps1'
$worker='Run-IsolatedTestJob.ps1'
$resolver='Resolve-Comparison.ps1'
$groupTest='Group-MixedTimeline.ps1'
$files=@($resolver,$groupTest,$worker,$dispatcher)

function Assert-PlainPath([string]$Path) {
    if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) { throw "Link not allowed: $Path" }
}

function Read-AdapterBytes([string]$Path) {
    Assert-PlainPath $Path
    return ,([IO.File]::ReadAllBytes($Path))
}

function Get-AdapterDigest([byte[]]$Bytes) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($Bytes))
}

function Assert-IdleTasks {
    $configBytes=Read-AdapterBytes "$runner\runner.json"
    $config=[Text.Encoding]::UTF8.GetString($configBytes).TrimStart([char]0xfeff) | ConvertFrom-Json
    if ($config.version -ne 1 -or $config.targetSid -ne $identity.User.Value -or
        $identity.User.Value -notin $config.submitterSids -or $config.sharedLockFile -ine $lock) {
        throw 'TestRoot is not linked to the current account and shared dispatch lock.'
    }
    $scheduler=New-Object -ComObject Schedule.Service
    $scheduler.Connect()
    $folder=$scheduler.GetFolder('\')
    foreach ($name in 'FrameRai-IsolatedTests',$config.taskName) {
        $task=$folder.GetTask($name)
        $principal=$task.Definition.Principal
        $user=$principal.UserId
        if ($user -notin $identity.Name,$identity.User.Value -and
            "$env:COMPUTERNAME\$user" -ine $identity.Name) { throw 'Unexpected scheduled task account.' }
        if ($task.State -ne 3 -or $task.GetInstances(0).Count -or $principal.LogonType -ne 3 -or
            $principal.RunLevel -ne 0 -or $task.Definition.Actions.Count -ne 1) {
            throw 'Expected idle interactive tasks at ordinary privilege. No task settings changed.'
        }
        $action=$task.Definition.Actions.Item(1)
        $legacy=$name -eq 'FrameRai-IsolatedTests'
        $directory=if ($legacy) { $root } else { $runner }
        $program=if ($legacy) { "$env:ProgramFiles\PowerShell\7\pwsh.exe" } else { "$runner\RdpDesktop.exe" }
        $arguments=if ($legacy) { '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "'+$root+'\Run-RemoteJob.ps1"' }
                   else { '--worker "$(Arg0)"' }
        if ($action.Type -ne 0 -or $action.Path -ine $program -or $action.Arguments -ine $arguments -or
            $action.WorkingDirectory.TrimEnd('\') -ine $directory) { throw 'Unexpected scheduled task action.' }
    }
}

function Add-ComparisonHook([byte[]]$Bytes,[string]$Line,[string]$Replacement) {
    $text=[Text.UTF8Encoding]::new($false,$true).GetString($Bytes)
    $needle='(?m)^'+[regex]::Escape($Line)+'(?=\r?$)'
    if ($text.Contains('RdpLinkedGroupV1') -or [regex]::Matches($text,$needle).Count -ne 1) {
        throw 'Unsupported or already modified FrameRai entry. Check the original deployment.'
    }
    $newline=if ($text.Contains([Environment]::NewLine)) { [Environment]::NewLine } else { [string][char]10 }
    $text=$text.Replace($Line,($Replacement -replace '\r?\n',$newline))
    $errors=$null
    $null=[Management.Automation.Language.Parser]::ParseInput($text,[ref]$null,[ref]$errors)
    if ($errors) { throw 'Patched FrameRai entry did not parse.' }
    return ,([Text.Encoding]::UTF8.GetBytes($text))
}

function New-ComparisonFiles {
    $mixed=[IO.Path]::GetFullPath((Join-Path $SourceRoot 'scripts\Test-MixedTimeline.ps1'))
    $plan=@{}
    $plan[$groupTest]=Read-AdapterBytes $mixed
    $source=[Text.Encoding]::UTF8.GetString($plan[$groupTest])
    foreach ($token in 'Read-MixedManifest','Assert-IsolatedTestSession','LOCALCUT_SCALE_AHEAD','scale_take','real-compare') {
        if (!$source.Contains($token)) { throw "Missing $token in FrameRai source." }
    }
    $plan[$resolver]=Read-AdapterBytes "$PSScriptRoot\$resolver"
    $anchor='  $taskRequest | Add-Member NoteProperty sequence $taskTurn.sequence'
    $submit=@'
  $taskRequest | Add-Member NoteProperty sequence $taskTurn.sequence
  # RdpLinkedGroupV1
  if ($taskTurn.groupId) { Set-RdpLegacyGroupRequest $taskTurn $taskRequest }
'@
    $plan[$dispatcher]=Add-ComparisonHook $before[$dispatcher] $anchor $submit
    $anchor='    $taskArgs=@(''-NoProfile'',''-ExecutionPolicy'',''Bypass'',''-File'',"$PSScriptRoot\Test-MixedTimeline.ps1",(''-''+$taskMode),''-TestRoot'',$taskRoot)'
    $dispatch=@'
    # RdpLinkedGroupV1
    if ($taskMode -eq 'ReimportMonitor' -and $taskRequest.PSObject.Properties['groupId']) {
     if (!$workerLease -or $taskPrincipal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) -or
         (Get-FileHash -LiteralPath "$PSScriptRoot\Resolve-Comparison.ps1").Hash -cne '@RESOLVER@' -or
         (Get-FileHash -LiteralPath "$PSScriptRoot\Group-MixedTimeline.ps1").Hash -cne '@GROUP@') {
      throw 'Invalid comparison worker context or modified adapter.'
     }
     & "$PSScriptRoot\Resolve-Comparison.ps1" -TestRoot $taskRoot -JobId $taskId -Request $taskRequest
     $taskArgs=@('-NoProfile','-ExecutionPolicy','Bypass','-File',"$PSScriptRoot\Group-MixedTimeline.ps1",'-ReimportMonitor','-TestRoot',$taskDir)
    } else {
     @ORIGINAL@
    }
'@
    $dispatch=$dispatch.Replace('@ORIGINAL@',$anchor.TrimStart()).Replace('@RESOLVER@',(Get-AdapterDigest $plan[$resolver])).Replace('@GROUP@',(Get-AdapterDigest $plan[$groupTest]))
    $plan[$worker]=Add-ComparisonHook $before[$worker] $anchor $dispatch
    $plan
}

function Set-AdapterFile([string]$Path,[byte[]]$Expected,[byte[]]$Desired) {
    $tmp="$Path.$([guid]::NewGuid().ToString('N')).tmp"
    try {
        if ($null -ne $Desired) { [IO.File]::WriteAllBytes($tmp,$Desired) }
        if ($null -eq $Expected) { [IO.File]::Move($tmp,$Path); return }
        if ((Get-AdapterDigest (Read-AdapterBytes $Path)) -cne (Get-AdapterDigest $Expected)) {
            throw "Concurrent file change: $Path"
        }
        if ($null -eq $Desired) { [IO.File]::Delete($Path) }
        else { [IO.File]::Replace($tmp,$Path,[Management.Automation.Language.NullString]::Value) }
    } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

foreach ($path in $root,$jobs,$lock,$runner,"$root\scripts","$root\scripts\Test-Session.ps1") { Assert-PlainPath $path }
# A running worker also holds a read lease after its CLI times out.
$lease=[IO.File]::Open($lock,'Open','ReadWrite','None')
try {
    Assert-IdleTasks
    $before=@{}
    foreach ($name in $files) {
        $path="$root\scripts\$name"
        if ([IO.Path]::Exists($path)) { $before[$name]=Read-AdapterBytes $path }
    }
    $metadata=$null
    if ([IO.Path]::Exists($marker)) {
        $metadata=Read-AdapterBytes $marker
        $receipt=[Text.Encoding]::UTF8.GetString($metadata) | ConvertFrom-Json -AsHashtable
        if ($receipt.version -ne 1 -or $receipt.id -cnotmatch '\A[a-f0-9]{32}\z') { throw 'Invalid comparison backup.' }
        $backup="$jobs\RdpLinkedGroupV1-$($receipt.id)"
        Assert-PlainPath $backup
        $plan=@{}
        foreach ($name in $worker,$dispatcher) {
            $plan[$name]=Read-AdapterBytes "$backup\$name"
            if ((Get-AdapterDigest $plan[$name]) -cne $receipt.original[$name]) { throw "Backup modified: $name" }
        }
        foreach ($name in $files) {
            # A crash can leave an unmodified entry. Only restore files whose
            # bytes still match either our installed copy or its known original.
            $current=if ($before.Contains($name)) { Get-AdapterDigest $before[$name] }
            if ($current -cne $receipt.installed[$name] -and !($Restore -and $current -ceq $receipt.original[$name])) {
                throw "Adapter file changed: $name. Refusing to overwrite it."
            }
        }
        if (!$Restore) { return [pscustomobject]@{state='installed';backup=$backup;changed=$false} }
        [array]::Reverse($files)
    } else {
        if ($Restore) { throw 'No installed comparison adapter to restore.' }
        if ($before.Count -ne 2 -or !$before[$dispatcher] -or !$before[$worker]) { throw 'Unexpected existing adapter files.' }
        $plan=New-ComparisonFiles
        $receipt=@{version=1;id=[guid]::NewGuid().ToString('N');original=@{};installed=@{}}
        $backup="$jobs\RdpLinkedGroupV1-$($receipt.id)"
        [void][IO.Directory]::CreateDirectory($backup)
        Assert-PlainPath $backup
        foreach ($name in $files) {
            $receipt.installed[$name]=Get-AdapterDigest $plan[$name]
            if ($before.Contains($name)) {
                Set-AdapterFile "$backup\$name" $null $before[$name]
                $receipt.original[$name]=Get-AdapterDigest $before[$name]
                if ((Get-AdapterDigest (Read-AdapterBytes "$backup\$name")) -cne $receipt.original[$name]) { throw 'Backup mismatch.' }
            }
        }
        $metadata=[Text.Encoding]::UTF8.GetBytes(($receipt|ConvertTo-Json -Depth 4))
        Set-AdapterFile $marker $null $metadata
    }
    $changed=@()
    try {
        foreach ($name in $files) {
            $path="$root\scripts\$name"
            if (!$before[$name] -and !$plan[$name]) { continue }
            Set-AdapterFile $path $before[$name] $plan[$name]
            $changed+=$name
            if ($plan[$name] -and (Get-AdapterDigest (Read-AdapterBytes $path)) -cne (Get-AdapterDigest $plan[$name])) {
                throw "Failed to verify $name"
            }
        }
        if ($Restore) { Set-AdapterFile $marker $metadata $null }
    } catch {
        [array]::Reverse($changed)
        foreach ($name in $changed) { Set-AdapterFile "$root\scripts\$name" $plan[$name] $before[$name] }
        if (!$Restore) { Set-AdapterFile $marker $metadata $null }
        throw
    }
    [pscustomobject]@{state=$(if ($Restore) { 'restored' } else { 'installed' });backup=$backup;changed=$true}
} finally { $lease.Dispose() }
