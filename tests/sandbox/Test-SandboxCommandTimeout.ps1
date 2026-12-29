#requires -Version 7.6
# A real redirected pipe without a sandbox. The stub exits before its child.
$ErrorActionPreference='Stop'
. "$PSScriptRoot\..\..\src\sandbox\Sandbox.ps1"
$cli=Join-Path $PSHOME 'pwsh.exe'
$lab=[IO.Directory]::CreateTempSubdirectory('sandbox-pipe-')
try{
    $stub=Join-Path $lab.FullName 'stub.ps1'
    $done=Join-Path $lab.FullName 'done'
    [IO.File]::WriteAllText($stub,@'
$ErrorActionPreference='Stop'
if($args[0] -eq 'child'){
    Start-Sleep -Seconds 4
    [IO.File]::WriteAllText("$PSScriptRoot\done",'ok')
    return
}
if($args[0] -eq 'hold'){
    $info=[Diagnostics.ProcessStartInfo]::new("$PSHOME\pwsh.exe")
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $info.RedirectStandardInput=$true
    foreach($token in '-NoProfile','-NonInteractive','-File',$PSCommandPath,'child'){$info.ArgumentList.Add($token)}
    [Diagnostics.Process]::Start($info).Dispose()
}
'{"WindowsSandboxEnvironments":[]}'
'@)
    $tokens=@('-NoProfile','-NonInteractive','-File',$stub)
    $healthy=Invoke-Wsb ($tokens+'ok') 10
    if($healthy.WindowsSandboxEnvironments -isnot [array]){throw 'Healthy CLI failed.'}
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $timeout=$false
    try{$null=Invoke-Wsb ($tokens+'hold') 2}catch [TimeoutException]{$timeout=$true}
    $elapsed=$clock.ElapsedMilliseconds
    while(![IO.File]::Exists($done) -and $clock.ElapsedMilliseconds -lt 10000){Start-Sleep -Milliseconds 100}
    if(!$timeout -or $elapsed -ge 4000 -or ![IO.File]::Exists($done)){
        throw "Expected a bounded stream timeout and an untouched child. timeout=$timeout elapsedMs=$elapsed"
    }
    "PASS healthy CLI and held pipe timeout in $elapsed ms, descendant completed normally"
}finally{
    if($lab.Parent.FullName -eq [IO.Path]::GetTempPath().TrimEnd('\') -and $lab.Name.StartsWith('sandbox-pipe-')){
        $lab.Delete($true)
    }
}
