#requires -Version 5.1
# Optional, per-user installation. Never called by a worker or by the installer.
[CmdletBinding()]
param([ValidateSet('Status','Apply','Restore')][string]$Action='Status')
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\AutoDesktop.ps1"

function Get-PicPickPath([string]$Command) {
    if ($Command -notmatch '\A"([a-z]:\\[^"\r\n%:*?<>|]+\\picpick\.exe)" /startup\z') {
        throw 'Expected a quoted local PicPick.exe path and only /startup.'
    }
    $exe=$Matches[1]
    if ([IO.Path]::GetFullPath($exe) -cne $exe) { throw 'Noncanonical PicPick path.' }
    $exe
}
function Read-PicPickEntry($Key) {
    if ($Key.GetValueNames() -notcontains 'PicPick Start') { return }
    if ($Key.GetValueKind('PicPick Start') -ne [Microsoft.Win32.RegistryValueKind]::String) {
        throw 'Expected PicPick Start to be REG_SZ.'
    }
    $Key.GetValue('PicPick Start')
}
function Set-PicPickEntry($Key,[string]$Expected,[string]$New) {
    if ((Read-PicPickEntry $Key) -cne $Expected) { throw 'PicPick startup changed. Nothing overwritten.' }
    $Key.SetValue('PicPick Start',$New,[Microsoft.Win32.RegistryValueKind]::String)
    if ((Read-PicPickEntry $Key) -cne $New) { throw 'Cannot confirm PicPick startup change. Check Status.' }
}
function Get-PicPickDigest([string]$Command,[string]$Sid,[string]$Hash) {
    $sha=[Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$Sid|$Hash|$Command"))).Replace('-','') }
    finally { $sha.Dispose() }
}
function Read-PicPickBackup([string]$File,[string]$Sid) {
    $data=Read-RdpJson (Get-RdpLocalPath $File)
    if ($data.version -ne 1 -or $data.sid -cne $Sid -or $data.name -cne 'PicPick Start' -or
        $data.kind -cne 'String' -or $data.imageHash -cnotmatch '\A[A-F0-9]{64}\z' -or
        $data.digest -cne (Get-PicPickDigest $data.command $Sid $data.imageHash)) {
        throw 'Invalid PicPick backup or different user.'
    }
    $null=Get-PicPickPath $data.command
    $data
}
function New-PicPickImage([string]$Root,[string]$Target,[string]$Exe) {
    $version=[Diagnostics.FileVersionInfo]::GetVersionInfo((Get-RdpLocalPath $Exe))
    if ($version.ProductName -ine 'PicPick' -or $version.OriginalFilename -ine 'picpick.exe') {
        throw 'The startup program does not identify itself as PicPick.'
    }
    $template=[IO.File]::ReadAllText((Get-RdpLocalPath "$Root\PicPickStartup.cs"))
    $api=[IO.File]::ReadAllText((Get-RdpLocalPath "$Root\Session.cs"))
    New-RdpFrameworkImage -RunnerImage $Target @($api,$template.Replace('@@PICPICK_EXE@@',$Exe))
}
function Invoke-PicPickChange($Key,[string]$Root,[string]$Sid,[string]$Mode) {
    $folder=Join-Path $Root 'picpick'
    $image=Join-Path $folder 'PicPickStartup.exe'
    $file=Join-Path $folder 'original.json'
    $filtered='"'+$image+'"'
    $original=Read-PicPickEntry $Key
    $backup=$null
    if (Test-Path -LiteralPath $folder) { $null=Get-RdpLocalPath $folder -Directory }
    if (Test-Path -LiteralPath $file) { $backup=Read-PicPickBackup $file $Sid }
    if ($Mode -eq 'Restore') {
        # Recovery must not depend on the executable, viewer or a working scheduled task.
        if (!$backup) { throw 'No PicPick startup backup.' }
        if ($original -cne $backup.command) { Set-PicPickEntry $Key $filtered $backup.command }
    } elseif ($Mode -eq 'Apply') {
        if ($filtered.Length -gt 259 -or $filtered.Contains('%')) { throw 'Use a short, literal installation path.' }
        if (!$backup) {
            $exe=Get-PicPickPath $original
            if (Test-Path -LiteralPath $image) { throw 'Unrecognized startup helper. No changes.' }
            $null=[IO.Directory]::CreateDirectory($folder)
            $null=Get-RdpLocalPath $folder -Directory
            $temp=Join-Path $folder ([guid]::NewGuid().ToString('N')+'.exe')
            try {
                New-PicPickImage $Root $temp $exe
                $hash=(Get-FileHash -LiteralPath $temp -Algorithm SHA256).Hash
                Write-RdpJson $file @{version=1;sid=$Sid;name='PicPick Start';kind='String';command=$original
                    imageHash=$hash;digest=(Get-PicPickDigest $original $Sid $hash)}
                $backup=Read-PicPickBackup $file $Sid
                [IO.File]::Move($temp,$image)
            } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
        }
        $null=Get-RdpLocalPath (Get-PicPickPath $backup.command)
        if ((Get-FileHash -LiteralPath (Get-RdpLocalPath $image) -Algorithm SHA256).Hash -cne $backup.imageHash) {
            throw 'PicPick helper changed. Restore the original entry first.'
        }
        if ($original -cne $filtered) { Set-PicPickEntry $Key $backup.command $filtered }
    }
    $entry=Read-PicPickEntry $Key
    $state=if (!$entry) { 'absent' }
        elseif ($entry -ceq $filtered) {
            if ($backup -and [IO.File]::Exists($image) -and
                (Get-FileHash -LiteralPath (Get-RdpLocalPath $image) -Algorithm SHA256).Hash -ceq $backup.imageHash) { 'filtered' }
            else { 'repairRequired' }
        } elseif ($backup -and $entry -cne $backup.command) { 'changed' }
        else { try { $null=Get-PicPickPath $entry; 'original' } catch { 'unsupported' } }
    [pscustomobject]@{status=$state;backup=if($backup){$file};appliesTo='futureLogons'}
}

if ($MyInvocation.InvocationName -eq '.') { return }
$root=Get-RdpLocalPath $PSScriptRoot -Directory
$manager=Join-Path $root 'StartupManager.exe'
if ($Action -eq 'Apply') {
    throw 'New selections require the interactive StartupManager.exe window.'
}
$current=[Microsoft.Win32.Registry]::GetValue('HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Run','PicPick Start',$null)
if ($current -cmatch ('^'+[regex]::Escape('"'+$root+'\StartupFilter.exe" ')+'([a-f0-9]{64})$')) {
    $id=$Matches[1]
    if ($Action -eq 'Status') {
        $copy=Join-Path $root "startup\$id.backup.json"
        $ok=[IO.File]::Exists($copy) -and (Get-FileHash -LiteralPath (Get-RdpLocalPath $copy)).Hash -eq $id -and
            [IO.File]::Exists("$root\StartupFilter.exe")
        [pscustomobject]@{status=if($ok){'filtered'}else{'repairRequired'};backup=$copy;appliesTo='futureLogons'} | ConvertTo-Json -Compress
        return
    }
    $helper=Start-Process -FilePath (Get-RdpLocalPath $manager) -ArgumentList '--restore-picpick' -WindowStyle Hidden -PassThru -Wait
    if ($helper.ExitCode) { throw 'Cannot confirm the PicPick registration. Check StartupManager.exe.' }
    $Action='Status'
}
$user=[Security.Principal.WindowsIdentity]::GetCurrent()
try {
    $sid=$user.User.Value
    $gate=[Threading.Mutex]::new($false,"Global\RdpTestRunner.PicPick.$sid")
    try {
        try { $held=$gate.WaitOne(3000) } catch [Threading.AbandonedMutexException] { $held=$true }
        if (!$held) { throw 'Another PicPick configuration change is in progress.' }
        try {
            $run=[Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Software\Microsoft\Windows\CurrentVersion\Run',($Action -ne 'Status'))
            if (!$run) { throw 'Current user Run key unavailable.' }
            try { Invoke-PicPickChange $run $root $sid $Action | ConvertTo-Json -Compress }
            finally { $run.Dispose() }
        } finally { $gate.ReleaseMutex() }
    } finally { $gate.Dispose() }
} finally { $user.Dispose() }
