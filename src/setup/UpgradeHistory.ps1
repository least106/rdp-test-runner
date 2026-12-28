# Helpers shared by release tooling and the updater. Never loaded by a worker.
function Get-RdpSourceDigest([string]$Text) {
    $bytes=[Text.Encoding]::UTF8.GetBytes($Text.Replace("`r`n","`n"))
    $hash=[Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($hash.ComputeHash($bytes)).Replace('-','') }
    finally { $hash.Dispose() }
}

function Read-RdpUpgradeHistory([string]$Path) {
    if ([IO.File]::GetAttributes($Path) -band [IO.FileAttributes]::ReparsePoint) { throw 'Linked upgrade history.' }
    # Hash and read through one handle. Recheck this hash after the queue and after compilation.
    $stream=[IO.File]::Open($Path,'Open','Read','Read')
    try {
        $digest=(Get-FileHash -InputStream $stream -Algorithm SHA256).Hash
        $stream.Position=0
        $reader=[IO.StreamReader]::new($stream)
        try { $raw=$reader.ReadToEnd() } finally { $reader.Dispose() }
    } finally { $stream.Dispose() }

    $history=ConvertFrom-RdpJson $raw
    $files=@(Get-RdpRunnerFiles)
    # Only a flat object is valid. Neither filenames nor digests contain colons.
    # Count separators as well since ConvertFrom-Json silently folds duplicate keys.
    if (!$raw.TrimStart().StartsWith('{') -or $history -isnot [pscustomobject] -or
        [regex]::Matches($raw,':').Count -ne $files.Count -or
        (Compare-Object $files @($history.PSObject.Properties.Name) -CaseSensitive)) {
        throw 'Upgrade history does not cover the installed file list.'
    }
    $sources=[ordered]@{}
    foreach ($name in $history.PSObject.Properties.Name) {
        $values=$history.$name
        if ($values -isnot [array] -or !$values.Count) { throw "Expected upgrade history for $name." }
        # A null permits an absent file in installations that predate it.
        $seen=[Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
        foreach ($value in $values) {
            if (($null -ne $value -and ($value -isnot [string] -or $value -cnotmatch '\A[0-9A-F]{64}\z')) -or
                !$seen.Add([string]$value)) { throw "Invalid upgrade history for $name." }
        }
        $sources[$name]=$values
    }
    [pscustomobject]@{hash=$digest;sources=$sources}
}
