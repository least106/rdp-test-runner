#requires -Version 5.1
# No registered tasks, real prompts or launches. Only data and inactive binaries.
$ErrorActionPreference='Stop'
$source=Split-Path $PSScriptRoot -Parent
. "$source\Common.ps1"
. "$source\Session.ps1"
. "$source\Queue.ps1"
. "$source\AutoDesktop.ps1"
function Require($value,$message){ if (!$value) { throw $message } }
function Reject([scriptblock]$body){ try { $null=& $body } catch { return };throw 'Unsafe launch allowed.' }
$parent=[IO.Path]::GetTempPath().TrimEnd('\')
$leaf='rdp-launch-'+[guid]::NewGuid().ToString('N')
$lab=Join-Path $parent $leaf
$null=[IO.Directory]::CreateDirectory($lab)
try {
    $job=[guid]::NewGuid().ToString('N')
    $first=Join-Path $lab 'TestFirst.exe'
    $second=Join-Path $lab 'TestSecond.exe'
    $paths="$first|$second"
    foreach ($item in $first,$second) { [IO.File]::WriteAllText($item,'data') }
    $scope=@(New-RdpRunTargets $paths)
    $sid='S-1-5-21-1-2-3-1001'
    $client=[pscustomobject]@{UserSid=$sid;Session=11;Elevated=$false}
    $config=[pscustomobject]@{targetSid=$sid;registryRoot=$lab}
    $binding=[pscustomobject]@{registration='b'*32;targets=$scope}
    $start=[pscustomobject]@{id=$job;workerPid=78;session=22;userSid=$sid;submitterSid=$sid;originSessionId=11
        protocol=2;managed=$false;interactive=$true;snapshot='s';highLoadApps=$scope.image;confirmCleanup=$binding}
    $request=[pscustomobject]@{id=$job;originSessionId=11;project='project';suite='observe';mode='run'
        managed=$false;interactive=$true;confirmCleanup=$binding}
    $testStatus=[pscustomobject]@{jobDirectory=$lab;state='running'
        activity=[pscustomobject]@{id=$job;session=22;workerPid=78;interactive=$true;rootPid=222
            externalProcesses=@();rootStartedAt='2026-01-15T09:16:20.4391900Z';rootExitedAt=$null}}
    [IO.File]::WriteAllText("$lab\launch.open",'')
    Write-RdpJson "$lab\started.json" $start
    Write-RdpJson "$lab\$job.json" $request
    Write-RdpJson "$lab\project.json" @{name='project'}
    Add-Type 'namespace RdpTest {public static class TestSessionApi { public static long LogonTime(int id) { return id*100; } }}'
    function Get-IsolatedConsoleSessionId {11}
    function Get-RdpInputDesktop {'Default'}
    function Get-RdpStatus {$testStatus}
    function Get-IsolatedTestSessions {
        [pscustomobject]@{Id=11;Protocol=0;State=0;UserSid=$sid}
        [pscustomobject]@{Id=22;Protocol=2;State=0;UserSid=$sid}
    }
    function Resolve-RdpSuite { [pscustomobject]@{Snapshot='s';RequiresInteraction=$true;RegistrationId='b'*32} }
    Add-Type -AssemblyName System.Runtime.Serialization
    $script:calls=0
    function Invoke-RdpLaunchUac([string]$Helper) {
        Require ([Reflection.AssemblyName]::GetAssemblyName($Helper).Version -eq [version]'0.2.21.0') 'Missing launch helper.'
        # Inspect its embedded immutable payload and validate both routes in memory.
        $asm=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes($Helper))
        $data=$asm.GetType('RdpTest.Launch').GetField('Payload','NonPublic,Static').GetRawConstantValue()
        $bytes=[Convert]::FromBase64String($data)
        $serializer=[Runtime.Serialization.Json.DataContractJsonSerializer]::new($asm.GetType('RdpTest.LaunchPlan'))
        $bound=$serializer.ReadObject([IO.MemoryStream]::new($bytes))
        Require ($bound.targets.Count -eq 2 -and $bound.targets[1].path -ceq $second -and $bound.id -ceq $job) 'Incorrect targets.'
        Require ($bound.foregroundLast -and $bound.targets[-1].image -ceq 'TestSecond.exe') 'Lost foreground target.'
        $guard=$asm.GetType('RdpTest.LaunchFocus').GetMethod('Ready',[Reflection.BindingFlags]'Static,NonPublic')
        $stamp=[uint32]41323
        Require ($guard.Invoke($null,@(22,22,11,$stamp,$stamp,1200))) 'Valid RDP route rejected.'
        foreach($bad in @(@(11,11,11,$stamp,$stamp,1200),@(11,22,11,$stamp,$stamp,1200),
            @(22,22,0,$stamp,$stamp,1200),@(0,0,11,$stamp,$stamp,1200),@(22,22,11,$stamp,[uint32]41324,1200),
            @(22,22,11,$stamp,$stamp,999))) {
            Require (!$guard.Invoke($null,$bad)) 'Unsafe console, unrelated session or recent remote input accepted.'
        }
        $transfer=$asm.GetType('RdpTest.LaunchFocus').GetMethod('CanTransfer',[Reflection.BindingFlags]'Static,NonPublic')
        $status=[IntPtr]::new(66)
        $otherWindow=[IntPtr]::new(67)
        Require ($transfer.Invoke($null,@($status,$status,$stamp,$stamp,[long]2199))) 'Valid handoff rejected.'
        foreach($bad in @(@($status,$otherWindow,$stamp,$stamp,[long]100),
            @([IntPtr]::Zero,[IntPtr]::Zero,$stamp,$stamp,[long]100),
            @($status,$status,$stamp,[uint32]41324,[long]100),
            @($status,$status,$stamp,$stamp,[long]2200))) {
            Require (!$transfer.Invoke($null,$bad)) 'Lost foreground, user input or deadline ignored.'
        }
        $at=$bound.issued
        Require ($bound.Route(11,11,$sid,1100,2200,$at) -and $bound.Route(22,11,$sid,1100,2200,$at+599999999)) 'Missing route.'
        Require (!$bound.Route(22,22,$sid,1100,2200,$at) -and !$bound.Route(22,11,$sid,1100,2201,$at) -and
            !$bound.Route(22,11,$sid,1100,2200,$at+600000000) -and !$bound.Route(33,11,$sid,1100,2200,$at) -and
            !$bound.Route(11,11,'other',1100,2200,$at) -and !$bound.Route(22,11,$sid,1101,2200,$at)) 'Invalid route.'
        $wait=$asm.GetType('RdpTest.Launch').GetMethod('WaitForFirstWindow',[Reflection.BindingFlags]'Static,NonPublic')
        $still=[Func[int,bool]]{param($ms) return $false}
        $gone=[Func[int,bool]]{param($ms) return $true}
        $none=[Func[IntPtr]]{[IntPtr]::Zero}
        $shows=[Func[IntPtr]]{[IntPtr]::new(45)}
        Require (!$wait.Invoke($null,@($still,$none)) -and !$wait.Invoke($null,@($gone,$shows)) -and
            $wait.Invoke($null,@($still,$shows))) 'Launch ordering ignored readiness or process exit.'
        $script:calls++
        return 1223
    }
    function Try-Plan([string]$List=$paths,[string]$Key,[switch]$Focus) {
        Invoke-RdpLaunch $config $client $lab $job $List $Key -ForegroundLast:$Focus
    }
    $client.Elevated=$true
    Reject { Try-Plan }
    $client.Elevated=$false
    $testStatus.state='queued'
    Reject { Try-Plan }
    $testStatus.state='running'
    $testStatus.activity.rootExitedAt='finished'
    Reject { Try-Plan }
    $testStatus.activity.rootExitedAt=$null
    Reject { Try-Plan "$second|$first" }
    Reject { Try-Plan "$first|$first" }
    Reject { Try-Plan "$paths|$first" }
    Reject { Try-Plan "$env:SystemRoot\System32\cmd.exe" }
    'PASS elevated caller, wrong job phase, unrelated targets, duplicates, shells and oversize lists blocked'
    $choice=Try-Plan
    Require ($choice.state -ceq 'awaitingLaunchChoice' -and $script:calls -eq 0) 'Preview invoked consent.'
    $key=$choice.launchId
    Reject { Try-Plan $paths ('F'*64) }
    [IO.File]::WriteAllText($second,'change')
    Reject { Try-Plan $paths $key }
    [IO.File]::WriteAllText($second,'data')
    [IO.File]::WriteAllText("$lab\$job.cancel",'')
    Reject { Try-Plan $paths $key }
    [IO.File]::Delete("$lab\$job.cancel")
    $ticket=Read-RdpJson "$lab\$job.launch.$key.json"
    $ticket.expires=[DateTime]::UtcNow.AddSeconds(-1).Ticks
    Write-RdpJson "$lab\$job.launch.$key.json" $ticket -Replace
    Reject { Try-Plan $paths $key }
    Require (!$script:calls) 'Consent invoked despite changed scope.'
    'PASS preview, stale answer, changed files, cancellation and replay are inert'
    $plain=Try-Plan
    $choice=Try-Plan -Focus
    Require (!$plain.foregroundLast -and $choice.foregroundLast) 'A default launch was opted into activation.'
    Reject { Try-Plan $paths $plain.launchId -Focus }
    Reject { Try-Plan $paths $choice.launchId }
    Reject { Try-Plan "$second|$first" $choice.launchId -Focus }
    Require (!$script:calls -and (Get-RdpFocusResult 10) -eq 'alreadyForeground' -and
        (Get-RdpFocusResult 11) -eq 'activated' -and (Get-RdpFocusResult 50) -eq 'notConfirmed' -and
        (Get-RdpFocusResult 52) -eq 'providerTimeout') 'Changed focus binding or bad receipt.'
    'PASS exact foreground selection, no implicit activation, reordered targets and changed choices rejected'
    $other=Try-Plan
    $reply=Try-Plan $paths $choice.launchId -Focus
    Require ($reply.state -ceq 'declined' -and $reply.code -eq 1223) 'Wrong decline receipt.'
    Reject { Try-Plan $paths $choice.launchId -Focus }
    Reject { Try-Plan $paths $other.launchId }
    Require ($script:calls -eq 1 -and !@(Get-ChildItem -LiteralPath $lab -Directory).Count) 'Retry or leftover.'
    Require ((Get-RdpLaunchCode 43) -ceq 'partialOrEarlyExit' -and (Get-RdpLaunchCode 48) -ceq 'expired') 'Wrong outcome.'
    'PASS real compiler, frozen pair, logon and expiry gates, one claim across clients, no retry after decline'
} finally {
    $full=(Get-Item -LiteralPath $lab).FullName
    if ([IO.Path]::GetDirectoryName($full) -ieq $parent -and [IO.Path]::GetFileName($full) -ceq $leaf) {
        Remove-Item -LiteralPath $full -Recurse -Force
    }
}
