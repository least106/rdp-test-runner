#requires -Version 5.1
# Upgrade stock v0.1.0 through v0.2.6 files. Leave the scheduled task, ACLs and all site data in place.
param([Parameter(Mandatory)][string]$InstallRoot)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\AutoDesktop.ps1"
$root = (Get-Item -LiteralPath $InstallRoot).FullName
if ($root -notmatch '^[a-zA-Z]:\\' -or (Get-Item -LiteralPath $root).Attributes -band [IO.FileAttributes]::ReparsePoint) {
    throw 'Expected a trusted local runner directory.'
}
$config = Read-RdpJson "$root\runner.json"
if ($config.version -ne 1 -or $config.stateRoot -ine "$root\state") { throw 'Unexpected installation.' }
$old = [ordered]@{
    'Queue.ps1' = @($null)
    'Register-Project.ps1' = @('8872F03E9239E7D0A80959E3B6A289076B5985BBEB38429CA3DB9CF85E487556')
    'Set-AutoApproval.ps1' = @($null,'5D02D3B1FF0F50766BB24CA25532BDE2BB65D85980B0DF435C6801AE5A5C583A')
    'Common.ps1' = @('ECEDC8A30BDAD7865C081096CEB97D7F3B8830027D8928AF588DE8F21E5C0F5E','FC25381834E7FCE865088CDA1B7F84147328CD798AB520CB69BC513BB202348F','1679EE615C52B5D28190E246766A68BC1F91DB56153CF766C3BF45F0B481BD7B','218D964EAA24368F615EA261896CC9BA33544F644D3EC9E2D4CA1F935D775C56')
    'JobProcess.cs' = @('DC907D627A2A661278F232DB49B31A6CA66DB3BD314BB9C510C917823924F822')
    'Set-ConsoleStartup.ps1' = @($null)
    'Restore-ConsoleStartup.cmd' = @($null)
    'HostMain.cs' = @('9E8738BD432E79108736EBA40E9C0E7B7837EE8AE47FF8FA3BBD030EAF131697',$null,'7798DD656D7C9B4F411C51DA8A3C7EB29F17919777AEB4F9E7DA72861AA68E23','ED8071A70E21767D2ACFE817BE97E9F2541031F9B953991B8C26BCD78536D368','FAAF0A56405DD0A3E64CE729C0D3D94961F09A580A11AC8A61804E89BD33E4E4','4BF25C7E8D87F9F31E7AD9D546E75E9AB4CB8AFEC6A8C7CF731269E50A6E8941','08359783F5A5C1C960B3131772673A6C1E26A8CAD53D734EA14C0879058874C6')
    'DesktopHost.cs' = @($null,'194F4807F3255907C5FC20DC034A58A2CD569043D617CCF4150F2FCADD52D67E')
    'AutoDesktop.ps1' = @('718B429D74E7E4E97B7FFE480D3A448D4950543F2C8A7431EDAF21F49B99115C',$null,'E752FE2F5082151282E9C5D2D443BCF9AD3E1BDF9B747EB3CE457AACCB6259B8','E3522561C70A7A194B15A71A6D85C1DC8C35DE3BDD16B4FEBF3059883C0700A9')
    'WorkerSupport.ps1' = @('C43BFF29E8E6897EAD98D74B935E7202FF2E1A8D7164F270446CD9006546D93D','71A84CA49176E0FA83965C9610ABE423CF6102638301E71EA4C1F228773EA8E5','317A098C29118189D641BF8A2D408FE8B944552B01BD090130BB0A0ADEC44D25','749A1CEC72D5BC8AFF327ADE30BD0D6D80B1920D37BADADFB95DA57F53EC07F8','51AE273ED00F58F8C19FD65C8A78147E12B1A1A6C5DC74A7151443DE1005410C','8800513E04292B7DF7B96B9869C771B4588DEE6375663B59D1DB29CBB24E3ECB')
    'rdp-test.ps1' = @('2FC04DADD666CA54C1C86446FF9C4FC669B48E81F19BBB8FDC0C37DF6995025D','017F550A468FFB1C8835470C56276B14023A62A6BB3D6FC37D0ACFEB7AFF6826','64700B1049B7B86D3B17EE0D3244308083ED067BACDE47E4CAE6D103DD630537','EB8EEA875893FAD2B6862CB5B812F822AA98947BFC358851D1EC26D91FCC866A','319FE3DAEBAFA838BCD60E2C31CEFECFC60DCE34F7AB404E19F6F915C4606818','072CD4789F9EE900E7B3537EE9642312ED45AC98164AE483F9E1490699C26B77')
    'Session.ps1' = @('9C84C3C7145FBDA1E5CE70C41AF373A3D19B579013FADB24E7CCF2C273006F04','6F3C7578930C9777F5DE008DE024354BAF412876B643851A42F834C99A9A6F15')
}
function Get-NormalizedHash([string]$Path) {
    $text = [IO.File]::ReadAllText($Path).Replace("`r`n","`n")
    $hash = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-','') }
    finally { $hash.Dispose() }
}
$gate = Enter-RdpLifecycle
try {
    $service = New-Object -ComObject Schedule.Service
    $service.Connect()
    $task = $service.GetFolder('\').GetTask($config.taskName)
    if ($task.Definition.Actions.Item(1).WorkingDirectory -ine $root -or (Test-RdpTaskBusy $task)) {
        throw 'Check the task path and wait for active jobs before updating.'
    }
    $identity = [pscustomobject]@{Session=[Diagnostics.Process]::GetCurrentProcess().SessionId}
    $receipt = Get-RdpHostPath $config $identity
    if (Get-RdpLiveHost $receipt) { throw 'Wait for the managed desktop to release before updating.' }
    $inbox="$root\state\inbox\$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value)"
    if ([IO.Directory]::Exists($inbox) -and [IO.Directory]::GetFiles($inbox,'*.turn.json').Count) {
        . "$PSScriptRoot\Session.ps1"
        . "$PSScriptRoot\Queue.ps1"
        if (@(Get-RdpTurns $config (Get-RdpExecutionIdentity) $inbox).Count) { throw 'Wait for the queue to drain before upgrading.' }
    }
    $changes = @(foreach ($name in $old.Keys) {
        $path = Join-Path $root $name
        $expected = Get-NormalizedHash "$PSScriptRoot\$name"
        $current = $null
        if (Test-Path -LiteralPath $path) {
            if ((Get-Item -LiteralPath $path).Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Link rejected: $name" }
            $current = Get-NormalizedHash $path
            if ($current -eq $expected) { continue }
        }
        if ($old[$name] -notcontains $current) { throw "Missing or modified file: $name. No files updated." }
        $name
    })
    $binary = Join-Path $root 'RdpDesktop.exe'
    $upgrade = Test-Path -LiteralPath $binary
    if ($upgrade) {
        if ((Get-Item -LiteralPath $binary).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Linked desktop host. No files updated.'
        }
        $version = [Reflection.AssemblyName]::GetAssemblyName($binary).Version
        if (!$changes.Count -and $version -eq [version]'0.2.7.0') {
            'v0.2.7 already installed.'
            return
        }
        if ($version -notin @([version]'0.2.1.0',[version]'0.2.2.0',[version]'0.2.3.0',[version]'0.2.4.0',[version]'0.2.5.0',[version]'0.2.6.0') -or !(Test-Path -LiteralPath (Join-Path $root 'HostMain.cs'))) {
            throw 'Unexpected existing RdpDesktop.exe. Check the installation. No files updated.'
        }
    }
    $built = Join-Path $root ([guid]::NewGuid().ToString('N') + '.exe')
    try {
        New-RdpDesktopBinary $built
        foreach ($name in $changes) {
            $path = Join-Path $root $name
            $temp = Join-Path $root ([guid]::NewGuid().ToString('N') + '.tmp')
            try {
                [IO.File]::Copy("$PSScriptRoot\$name",$temp)
                if ([IO.File]::Exists($path)) { [IO.File]::Replace($temp,$path,[System.Management.Automation.Language.NullString]::Value) }
                else { [IO.File]::Move($temp,$path) }
            } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
        }
        if ($upgrade) { [IO.File]::Replace($built,$binary,[System.Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($built,$binary) }
    } finally { if ([IO.File]::Exists($built)) { [IO.File]::Delete($built) } }
    "v0.2.7 runner ready. Updated $($changes.Count) source file(s) and built the local desktop host."
} finally { Exit-RdpLifecycle $gate }
