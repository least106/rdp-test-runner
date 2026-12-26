#requires -Version 5.1
# Upgrade stock v0.1.0 through v0.2.17 files. Registration changes require an explicit selection.
param([Parameter(Mandatory)][string]$InstallRoot,
    [ValidateSet('Keep','Windowless','Legacy')][string]$WorkerHost='Keep')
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
    'Remove-RunnerTask.ps1' = @('089864F2AFE8FF6E8FDD94C699EDFA6DE6FA3C61B7262D57022DB10EA9CC5737')
    'ProcessActivity.cs' = @($null,'3C4FA9E2ADEB2CC1B077CB180986BF5B71959CC1AD0EC7D3CA3B9CDDF58DC2F1','34D67BA470CBFDE252C61D2A45342D515A9F562CC7B05E5975DBE3A9596791B7')
    'ExitReview.cs' = @($null,'DD413BD0257662139E990AAC08C3F22EBBB24A3C04F731403BABBD4DC3A30A6A','4D02D4D6CA382D43E2759ACA8F1625DD8FEC5BFD81E54C529DCCD84364C77649','2336240A9F23783392730FB519F68757E23583AC491904C729B1FA1FE4D3B0F8','F03E97DBB89AA2F0EB828E86395CC89864CF4020857368341E0FF2BBE07F5EF7','C5A28E834CB0C32FF46CEDA7D5169860BF7EDCBC99CE512CC80576922DF073C4','43A7B61E5726D0FDE285ED8E5DBE2D11F88EE2261A6119C4BAD722444208FFC6','4A12F19D79620C66147C5454FB1188B79249C303A6A28B4336478A3DE32005CF','AB85A5E5942FAF1DA5B867CCB486B0BB28755DD39AFDC7B667E514CB821ADE42','02D6E8FE1C3BD0DDA70DC5B989F476E208F0419FB94672F21812887AD4CF7585','223750315B6E1769FD1AFCC112448B29E706C0EC87FC343DC3B8844E23EED4F9')
    'Queue.ps1' = @($null,'0E19A505F1F1A78CA17F24584DB19C799655C2D471B12C602420123FB7781B13','290A4801FD368831ED0507288E4464CCB6726794268C0D5B37EEF20E270036F7','D242CB62E9394F299CB5ABEF6FBE8B7805A1A5AAEB45B0D0C6B10E7B616A4769','EF93C466BDBE3574544E500EDBAEB2689D4D60948A883E226E49555075623A5D','744AF0DA18957D7A2793DDDB39E2D4E420C0C655B6962446C3B5BDC2A830871A','F3BCB5BAFC4C5410D05AE85D19C5F6722E3B315D06A6268D91BCECC48D20959B')
    'Register-Project.ps1' = @('8872F03E9239E7D0A80959E3B6A289076B5985BBEB38429CA3DB9CF85E487556','CB55A1B55BD921BA08F344173EED56C2077361EE041E267F9A9CC378A3DC4B2C')
    'Set-AutoApproval.ps1' = @($null,'5D02D3B1FF0F50766BB24CA25532BDE2BB65D85980B0DF435C6801AE5A5C583A')
    'Common.ps1' = @('ECEDC8A30BDAD7865C081096CEB97D7F3B8830027D8928AF588DE8F21E5C0F5E','FC25381834E7FCE865088CDA1B7F84147328CD798AB520CB69BC513BB202348F','1679EE615C52B5D28190E246766A68BC1F91DB56153CF766C3BF45F0B481BD7B','218D964EAA24368F615EA261896CC9BA33544F644D3EC9E2D4CA1F935D775C56','6C73D17614BA97C95E9BDDFE0AE97B2445EBC9C0DE20786C7FE0087F8427C93D','E0AECBD3B1E4E47B1F97D7E2F7F11E074B585676B068AF475EDAD772AC5FAD8D','E1163DFACD8475DCC3A2C7CF5172A1127CEEC08ACDE3F0A539AE3EA00AC4A492','0325307B5BA8C0D8A8886B84E7686CF6172095B45B516C949711452FFDAFEC3E','DD20DB91AD7A97DF1B198E7C257BB0346F641E896797C12F4DE20F23C3C41E49','24DD5CE2ED270719C96934660FC1DFAF43A6E9D9831B9471A0D4AEAB9C1B2584','D0FAC3619A14189B5B469C5FF53553D983512A43C07B78DBE9408B18146A3700','0CA03EA72FDBE71C587072C9459906189D3EBC79632FE48689DC6E7159DBC035')
    'JobProcess.cs' = @('DC907D627A2A661278F232DB49B31A6CA66DB3BD314BB9C510C917823924F822','3A66E5DF73CF9451E53B22BCAAFEAECE35D459A9A517B8FE8BC680D587E54640')
    'Set-ConsoleStartup.ps1' = @($null)
    'Restore-ConsoleStartup.cmd' = @($null)
    'HostMain.cs' = @('9E8738BD432E79108736EBA40E9C0E7B7837EE8AE47FF8FA3BBD030EAF131697',$null,'7798DD656D7C9B4F411C51DA8A3C7EB29F17919777AEB4F9E7DA72861AA68E23','ED8071A70E21767D2ACFE817BE97E9F2541031F9B953991B8C26BCD78536D368','FAAF0A56405DD0A3E64CE729C0D3D94961F09A580A11AC8A61804E89BD33E4E4','4BF25C7E8D87F9F31E7AD9D546E75E9AB4CB8AFEC6A8C7CF731269E50A6E8941','08359783F5A5C1C960B3131772673A6C1E26A8CAD53D734EA14C0879058874C6','F09D3B80F41D40772E9667BA834E8188A2148928AC3BDB7BE94B05640C942914','FB9D52799CD9431B86AD095570AF03B0F03BD315C51C01DB6E326B090E8B2124','553E9D306C60A0184D0FB994D6A62AE984F0FDEB4DBD041933A12F7CF3CDFD17','819BAA410E169541566259CFE0D53B11175A1395E7705B6B51715CBB46E50AF5','9751D0C258D1D7F198ABF03E477BF7395F671F09A2D8273409F0E3A0ABBE96BC','B8089B3A855BC40C03E9B4087BF613051BABC57A3C8E39E8A6A4CDE11F7A1662','168DD0B4CF3B8DE394D5826A7051682BD51C445743C7CDD23B251D1873B5A659','EFA8607CA2210E6410716AF2D0DAD78B4392B685668FB9D9268B679E08EEC801','BC37FB7B66849004E7411817F6FE00696947416621B84B2B0F2863CC0643CFD8','12C42F23F5198F78703D06E867ED41406ABDA8693EAF21524837B19E684E7DEB','DA5D22D165DFB5660E7D88A6DE03766B014ABC2792A337C83ED19F19AE5E7F68')
    'DesktopHost.cs' = @($null,'194F4807F3255907C5FC20DC034A58A2CD569043D617CCF4150F2FCADD52D67E')
    'AutoDesktop.ps1' = @('718B429D74E7E4E97B7FFE480D3A448D4950543F2C8A7431EDAF21F49B99115C',$null,'E752FE2F5082151282E9C5D2D443BCF9AD3E1BDF9B747EB3CE457AACCB6259B8','E3522561C70A7A194B15A71A6D85C1DC8C35DE3BDD16B4FEBF3059883C0700A9','E31AA48EAFA94C43383FF920077EFF0E846C92D7B8D8315836235E59D8498212')
    'WorkerSupport.ps1' = @('C43BFF29E8E6897EAD98D74B935E7202FF2E1A8D7164F270446CD9006546D93D','71A84CA49176E0FA83965C9610ABE423CF6102638301E71EA4C1F228773EA8E5','317A098C29118189D641BF8A2D408FE8B944552B01BD090130BB0A0ADEC44D25','749A1CEC72D5BC8AFF327ADE30BD0D6D80B1920D37BADADFB95DA57F53EC07F8','51AE273ED00F58F8C19FD65C8A78147E12B1A1A6C5DC74A7151443DE1005410C','8800513E04292B7DF7B96B9869C771B4588DEE6375663B59D1DB29CBB24E3ECB','1887DB39A0ACA0BA7327BD3935578AA45B9D8E4AA49ED6B5088228B7DDA31C85','8E0CB5EE7995AD726FCFF095E66A51A007E5904CF896690F445CBEA643A087E4','EBF86A4FF79462D1C053192371E965B694C19D380C64D1C4B49463A43BEB59DF','E5E8473AC1E5873C15973E574FC227928957E05801016D355563A2B3C280D9B4','BD43E10FF2566680EA9124B0F4511AD91319E8330927800F2B48C4699FB1A4C5','8FD431061CD2240FE41BB85A5D888D8E78F6706A389F02C2FC4E9D36AA752D34','5FAC5A0BE8F61BFBCC0567509C4943D8BE8DA6E3C5A22AD29BFC9A346628B2F8','A3F37F357EF9BC546DB92B6B8C62D6DF6C30D4BA64B3B75AE28A3263FB88F5DF','9CB70BDC3D1534E172C0F4D9DEC0C678703E9C9E16D1109D11DD8287A42E2882','B2C15146E22663F3ADE6C74D4744A41F3917259FDD8BC603884D1BD9B56750E1','B94E72D289163AE37CD15B86F60E6456EDD58D13E2F7F300E452048B3903BAB2','EF36B2E151C4FB8B825450737568B2FB29710D4C9FADAB968FC496B2E0868DD0')
    'rdp-test.ps1' = @('2FC04DADD666CA54C1C86446FF9C4FC669B48E81F19BBB8FDC0C37DF6995025D','017F550A468FFB1C8835470C56276B14023A62A6BB3D6FC37D0ACFEB7AFF6826','64700B1049B7B86D3B17EE0D3244308083ED067BACDE47E4CAE6D103DD630537','EB8EEA875893FAD2B6862CB5B812F822AA98947BFC358851D1EC26D91FCC866A','319FE3DAEBAFA838BCD60E2C31CEFECFC60DCE34F7AB404E19F6F915C4606818','072CD4789F9EE900E7B3537EE9642312ED45AC98164AE483F9E1490699C26B77','19ED4CBD995CA03F78081D533D8530DE7FC7EE725B1400890A4208B891DE38AC','9CA71E804DC9D550F2EB5F56E06F39D304CBF2D3564FD86C97577C244FCC2CD7','AAAFEDE6B6A2B778D26A7D858B9923898BE2531BBCF259EE099CA3F6C3B785A9','D6B3DFD56983F97C639CC251D30E7325F984C0558710BDA35F5214174AEDBF7C','A982E8123A7EDFD4D3530EB112F07A3CA04D30BF04DBF2C8FCAB41A65AC94381','59C799867927FBBA1E5ED809CCA189315C9BF24DDA3598CAB38AD54C3EA7E16C','8673D5A07A6B36E4D084BD629B4AEF1541837421B3D5A3E9F0256F15481D4652','233C983024208A4BF5C6A59656FDFADBC6C71AC49171E0BF8E05B24BFF2A1BD1','D9F568C40D1C003EDF9C37ED5BD9AFC46253D0388EC3F291658FE369F45A4756')
    'Session.ps1' = @('9C84C3C7145FBDA1E5CE70C41AF373A3D19B579013FADB24E7CCF2C273006F04','6F3C7578930C9777F5DE008DE024354BAF412876B643851A42F834C99A9A6F15','F6E8243909F591EB799EC94A4BA7F379A7D0D0800325D9C00AEA9DFEA2BE5231','B77BCE23FAA2FAA48E9F161A247C6A5418885F0EA1BEEB93E03BA19B2D1718E2','F896E176E811B4C5ED344E145669C139A8BC96A8DD5D87AAA301F8C6D383EBE6')
}
function Get-NormalizedHash([string]$Path) {
    $text = [IO.File]::ReadAllText($Path).Replace("`r`n","`n")
    $hash = [Security.Cryptography.SHA256]::Create()
    try { [BitConverter]::ToString($hash.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-','') }
    finally { $hash.Dispose() }
}
function Set-WorkerHost {
    if ($WorkerHost -eq 'Keep') { return }
    $current = Get-RdpTask $config $root
    if (Test-RdpTaskBusy $current) { throw 'The worker became busy. Retry the action switch when idle.' }
    $definition = $current.Definition
    $action = $definition.Actions.Item(1)
    $path = if ($WorkerHost -eq 'Windowless') { Join-Path $root 'RdpDesktop.exe' } else { Get-RdpPowerShell }
    if ($action.Path -ieq $path) { return }
    $rights = $current.GetSecurityDescriptor(4)
    $action.Path = $path
    $action.Arguments = if ($WorkerHost -eq 'Windowless') { '--worker "$(Arg0)"' } else { Get-RdpActionArguments $root }
    # TASK_UPDATE | TASK_DONT_ADD_PRINCIPAL_ACE | TASK_IGNORE_REGISTRATION_TRIGGERS
    $null = $service.GetFolder('\').RegisterTaskDefinition($config.taskName,$definition,52,$config.targetSid,$null,3,$rights)
    $verified = Get-RdpTask $config $root
    if ($verified.Definition.Actions.Item(1).Path -ine $path -or $verified.GetSecurityDescriptor(4) -cne $rights) {
        throw 'Check the scheduled action and permissions after updating.'
    }
    "Worker host: $WorkerHost"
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
    if ($WorkerHost -ne 'Keep') { $null = Get-RdpTask $config $root }
    $binary = Join-Path $root 'RdpDesktop.exe'
    $review = Join-Path $root 'RdpCleanup.exe'
    if (Test-Path -LiteralPath $review) {
        if (((Get-Item -LiteralPath $review).Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            [Reflection.AssemblyName]::GetAssemblyName($review).Version -notin @([version]'0.2.8.0',[version]'0.2.9.0',[version]'0.2.10.0',[version]'0.2.11.0',[version]'0.2.12.0',[version]'0.2.13.0',[version]'0.2.14.0',[version]'0.2.15.0',[version]'0.2.16.0',[version]'0.2.17.0',[version]'0.2.18.0') -or
            ![IO.File]::Exists("$root\ExitReview.cs")) { throw 'Unexpected exit review helper. No files updated.' }
    }
    $upgrade = Test-Path -LiteralPath $binary
    if ($upgrade) {
        if ((Get-Item -LiteralPath $binary).Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw 'Linked desktop host. No files updated.'
        }
        $version = [Reflection.AssemblyName]::GetAssemblyName($binary).Version
        if (!$changes.Count -and $version -eq [version]'0.2.18.0' -and [IO.File]::Exists($review) -and
            [Reflection.AssemblyName]::GetAssemblyName($review).Version -eq [version]'0.2.18.0') {
            Set-WorkerHost
            'v0.2.18 already installed.'
            return
        }
        if ($version -notin @([version]'0.2.1.0',[version]'0.2.2.0',[version]'0.2.3.0',[version]'0.2.4.0',[version]'0.2.5.0',[version]'0.2.6.0',[version]'0.2.7.0',[version]'0.2.8.0',[version]'0.2.9.0',[version]'0.2.10.0',[version]'0.2.11.0',[version]'0.2.12.0',[version]'0.2.13.0',[version]'0.2.14.0',[version]'0.2.15.0',[version]'0.2.16.0',[version]'0.2.17.0',[version]'0.2.18.0') -or !(Test-Path -LiteralPath (Join-Path $root 'HostMain.cs'))) {
            throw 'Unexpected existing RdpDesktop.exe. Check the installation. No files updated.'
        }
    }
    $built = Join-Path $root ([guid]::NewGuid().ToString('N') + '.exe')
    $helper = Join-Path $root ([guid]::NewGuid().ToString('N') + '.exe')
    try {
        New-RdpDesktopBinary $built
        New-RdpDesktopBinary $helper -ExitReview
        foreach ($name in $changes) {
            $path = Join-Path $root $name
            $temp = Join-Path $root ([guid]::NewGuid().ToString('N') + '.tmp')
            try {
                [IO.File]::Copy("$PSScriptRoot\$name",$temp)
                if ([IO.File]::Exists($path)) { [IO.File]::Replace($temp,$path,[System.Management.Automation.Language.NullString]::Value) }
                else { [IO.File]::Move($temp,$path) }
            } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
        }
        if ([IO.File]::Exists($review)) { [IO.File]::Replace($helper,$review,[System.Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($helper,$review) }
        if ($upgrade) { [IO.File]::Replace($built,$binary,[System.Management.Automation.Language.NullString]::Value) }
        else { [IO.File]::Move($built,$binary) }
    } finally {
        foreach ($temp in $built,$helper) { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
    }
    Set-WorkerHost
    "v0.2.18 runner ready. Updated $($changes.Count) source file(s) and built the desktop host and optional exit review."
} finally { Exit-RdpLifecycle $gate }
