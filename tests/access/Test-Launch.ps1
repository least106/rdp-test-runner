#requires -Version 5.1
# No registered tasks, real prompts or launches. Only data and inactive binaries.
$ErrorActionPreference='Stop'
$source=& "$PSScriptRoot\..\Get-TestRunner.ps1"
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
    $request=[pscustomobject]@{id=$job;originSessionId=11;targetSessionId=22;targetUserSid=$sid;snapshot='s';project='project';suite='observe';mode='run'
        managed=$false;interactive=$true;confirmCleanup=$binding}
    $testStatus=[pscustomobject]@{jobDirectory=$lab;state='running'
        activity=[pscustomobject]@{id=$job;session=22;workerPid=78;interactive=$true;rootPid=222
            externalProcesses=@();rootStartedAt='2026-01-15T09:16:20.4391900Z';rootExitedAt=$null}}
    [IO.File]::WriteAllText("$lab\launch.open",'')
    Write-RdpJson "$lab\started.json" $start
    Write-RdpJson "$lab\$job.json" $request
    Write-RdpJson "$lab\project.json" @{name='project'}
    function Get-RdpLogonTime([int]$Number) { $Number * 100 }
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
        Require ([Reflection.AssemblyName]::GetAssemblyName($Helper).Version -eq (Get-RdpRunnerVersion)) 'Missing launch helper.'
        # Inspect its embedded immutable payload and validate both routes in memory.
        $asm=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes($Helper))
        $data=$asm.GetType('RdpTest.Launch').GetField('Payload','NonPublic,Static').GetRawConstantValue()
        $bytes=[Convert]::FromBase64String($data)
        $serializer=[Runtime.Serialization.Json.DataContractJsonSerializer]::new($asm.GetType('RdpTest.LaunchPlan'))
        $bound=$serializer.ReadObject([IO.MemoryStream]::new($bytes))
        Require ($bound.cleanupTargets.Count -eq 2 -and $bound.cleanupTargets[1].path -ceq $second) 'Missing cleanup scope.'
        if ($bound.targets.Count -eq 1) {
            Require ($bound.targets[0].path -ceq $first -and $bound.foregroundLast) 'Cleanup-only app selected for launch or focus.'
            $at=$bound.issued
            Require ($bound.Route(22,11,$sid,1100,2200,$at)) 'Linked launch rejected.'
            $bound.targets[0].sha256='0'*64
            Require (!$bound.Route(22,11,$sid,1100,2200,$at)) 'Digest mismatch accepted by helper.'
            $bound.targets[0].sha256=$bound.cleanupTargets[0].sha256
            $bound.cleanupTargets[1].image=$bound.cleanupTargets[0].image
            Require (!$bound.Route(22,11,$sid,1100,2200,$at)) 'Duplicate app accepted by helper.'
            $script:calls++
            return 1223
        }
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
    foreach ($image in 'RdpLaunch.exe','RdpCleanup.exe','StartupFilter.exe','StartupManager.exe','lsass.exe','FanControl.exe') {
        $blocked=Join-Path $lab $image
        [IO.File]::WriteAllText($blocked,'data')
        Reject { New-RdpRunTargets "$first|$blocked" }
    }
    $otherFile=Join-Path $lab 'Outside.exe'
    [IO.File]::WriteAllText($otherFile,'data')
    Reject { Try-Plan $otherFile }
    Reject { Try-Plan "$first|$otherFile" }
    $only=Try-Plan $first -Focus
    $last=Try-Plan $second
    Require ($only.targets.Count -eq 1 -and $only.targets[0].path -ceq $first -and
        $only.cleanupOnly.Count -eq 1 -and $only.cleanupOnly[0].path -ceq $second -and
        $last.targets[0].path -ceq $second -and $last.cleanupOnly[0].path -ceq $first) 'Wrong subset preview.'
    Reject { Try-Plan $paths $only.launchId -Focus }
    Reject { Try-Plan $second $only.launchId -Focus }
    Reject { Try-Plan $first $only.launchId }
    [IO.File]::WriteAllText($second,'changed after preview')
    Reject { Try-Plan $first }
    Reject { Try-Plan $first $only.launchId -Focus }
    [IO.File]::WriteAllText($second,'data')
    $start.highLoadApps=@($scope[0].image)
    Write-RdpJson "$lab\started.json" $start -Replace
    Reject { Try-Plan $first }
    $start.highLoadApps=$scope.image
    Write-RdpJson "$lab\started.json" $start -Replace
    $testStatus.activity.externalProcesses=@([pscustomobject]@{image=$scope[1].image;state='present'})
    Reject { Try-Plan $first }
    $testStatus.activity.externalProcesses=@()
    $original=$scope[1].sha256
    $scope[1].sha256='F'*64
    Write-RdpJson "$lab\$job.json" $request -Replace
    Reject { Try-Plan $first }
    $scope[1].sha256=$original
    Write-RdpJson "$lab\$job.json" $request -Replace
    Require (!$script:calls) 'Rejected plan requested elevation.'
    'PASS separate preview, no unregistered launch, protected or pre-existing companion, changed scope and cleanup digest rejected'
    $choice=Try-Plan
    Require ($choice.state -ceq 'awaitingLaunchChoice' -and $choice.cleanupOnly.Count -eq 0 -and $script:calls -eq 0) 'Preview invoked consent.'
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
    $job=[guid]::NewGuid().ToString('N')
    $request.id=$start.id=$testStatus.activity.id=$job
    Write-RdpJson "$lab\started.json" $start -Replace
    Write-RdpJson "$lab\$job.json" $request
    $choice=Try-Plan $first -Focus
    $single=Try-Plan $first $choice.launchId -Focus
    Require ($single.state -ceq 'declined' -and $single.launchImages.Count -eq 1 -and
        $single.foregroundImage -ceq $scope[0].image -and $single.launchImages[0] -ceq $scope[0].image -and
        $single.cleanupOnlyImages.Count -eq 1 -and $single.cleanupOnlyImages[0] -ceq $scope[1].image) 'Unexpected launch receipt.'
    Reject { Try-Plan $first $choice.launchId -Focus }
    Require ($script:calls -eq 2) 'Duplicate request.'
    'PASS compiled helper, exact one-app consent, two-app cleanup, launch-only focus and replay refusal'
} finally {
    $full=(Get-Item -LiteralPath $lab).FullName
    if ([IO.Path]::GetDirectoryName($full) -ieq $parent -and [IO.Path]::GetFileName($full) -ceq $leaf) {
        Remove-Item -LiteralPath $full -Recurse -Force
    }
}
