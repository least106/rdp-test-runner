#requires -Version 7.6
# Check the source boundary and old launch paths without loading the local queue.
$ErrorActionPreference='Stop'
$repo=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. "$repo\tools\RunnerLayout.ps1"
$sources=Get-RunnerSourceMap
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf='runner-layout-'+[guid]::NewGuid().ToString('N')
$root=Join-Path $parent $leaf
function Check-Layout($Condition,$Message) {
    if (!$Condition) { throw $Message }
}
function Read-Signature($Path) {
    $errors=$null
    $ast=[Management.Automation.Language.Parser]::ParseFile($Path,[ref]$null,[ref]$errors)
    Check-Layout (!$errors.Count -and $ast.ParamBlock) "Missing parameter block in $Path"
    ($ast.ParamBlock.Attributes.Extent.Text -join ' ') + [char]10 +
        $ast.ParamBlock.Extent.Text.Replace([string][char]13,'')
}
function Require-Rejection($Name) {
    try { $null=Get-RunnerSourceMap }
    catch {
        if ($_.Exception.Message -like "*under src/<module> for $Name.*") { return }
        throw
    }
    throw "Ambiguous or missing source accepted: $Name"
}
try {
    $null=New-Item -ItemType Directory -Path $root
    # Copy only package sources, so tests and experiments cannot hide a missing module.
    foreach ($file in @($sources.Values)+@("$repo\tools\RunnerLayout.ps1")) {
        $dest=Join-Path $root ([IO.Path]::GetRelativePath($repo,$file))
        Check-Layout ($dest.StartsWith("$root\src\") -or $dest -ceq "$root\tools\RunnerLayout.ps1") "Non-production source: $file"
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dest))
        [IO.File]::Copy($file,$dest)
    }
    . "$root\tools\RunnerLayout.ps1"
    $clean=Get-RunnerSourceMap
    Check-Layout (!(Compare-Object @($sources.Keys) @($clean.Keys) -CaseSensitive)) 'Flat package changed without experiments.'
    'PASS all installed paths resolve from production modules alone'

    foreach ($entry in 'queue\Invoke-BackgroundTest.ps1','sandbox\Invoke-SandboxLab.ps1','sandbox\Set-SandboxApproval.ps1') {
        $legacy="$root\prototypes\$entry"
        $target="$root\src\$entry"
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($legacy))
        [IO.File]::Copy("$repo\prototypes\$entry",$legacy)
        $header=Read-Signature $target
        Check-Layout ((Read-Signature $legacy) -ceq $header) "Legacy options drifted: $entry"
        # Replace only the disposable target. Echo bound keys to catch a proxy
        # injecting defaults (including Repeat, recovery and approval switches).
        [IO.File]::WriteAllText($target,$header+[char]10+@'
if ($PSBoundParameters['Recover']) { exit 9 }
$PSBoundParameters
'@)
    }
    $files=Get-RunnerSourceMap
    Check-Layout ($files['Invoke-BackgroundTest.ps1'] -ceq "$root\src\queue\Invoke-BackgroundTest.ps1") 'Legacy launcher shadowed source.'
    $cli="$root\prototypes\queue\Invoke-BackgroundTest.ps1"
    $opts=@{Action='Plan';Channel='Auto';Portable=$true;RequiresHost=$false}
    $row=& $cli @opts
    Check-Layout ($row.Count -eq 4 -and $row.Portable -and $row.ContainsKey('RequiresHost') -and !$row.RequiresHost -and $row.Channel -ceq 'Auto') 'Switch or default drift.'
    $grant=& "$root\prototypes\sandbox\Set-SandboxApproval.ps1" -Action Show -Project sample -Suite example
    Check-Layout ($grant.Count -eq 3 -and $grant.Action -ceq 'Show') 'Approval parameters changed.'
    $sandbox="$root\prototypes\sandbox\Invoke-SandboxLab.ps1"
    $null=& "$PSHOME\pwsh.exe" -NoProfile -NonInteractive -File $sandbox -Recover -LabId ([guid]::NewGuid().ToString('N'))
    Check-Layout ($LASTEXITCODE -eq 9) 'Recovery failure was swallowed by the launcher.'
    'PASS legacy entry signatures, switches, omitted parameters and recovery exit code'

    $name='Invoke-BackgroundTest.ps1'
    $path=$files[$name]
    [IO.File]::Delete($path)
    Require-Rejection $name
    [IO.File]::Copy($cli,$path)
    [IO.File]::Copy($cli,"$root\src\sandbox\$name")
    Require-Rejection $name
    'PASS missing and duplicate production sources fail even with a matching legacy path'
} finally {
    if (Test-Path -LiteralPath $root) {
        if ((Resolve-Path -LiteralPath $root).Path -ine (Join-Path $parent $leaf) -or
            $leaf -cnotmatch '^runner-layout-[0-9a-f]{32}$' -or
            (Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected fixture directory.' }
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
