#requires -Version 7.6
# No input, capture, real approval files, installed runner, or Task Scheduler.
$ErrorActionPreference='Stop'
$root=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$root\Common.ps1"
. "$root\Session.ps1"
. "$root\AutoDesktop.ps1"
. "$root\WorkerSupport.ps1"
function Require($value,$message) { if (!$value) { throw $message } }

$job=[guid]::NewGuid().ToString('N')
$here=[Diagnostics.Process]::GetCurrentProcess().SessionId
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$req=@{mode='run';originSessionId=$here;targetSessionId=$here+1;targetUserSid=$sid;allowCurrent=$false
    managed=$true;ownerToken=$job;requireAutoApproval=$true;approvalId=$job;interactive=$false}
$record=@{submitterSid=$sid;autoApproved=$true;managed=$true;interactive=$false;protocol=2;inputDesktop='Default'}
Require (Test-RdpObservationScope $req $record $sid $here) 'Missing valid scope'
foreach ($key in 'mode','originSessionId','targetSessionId','targetUserSid','allowCurrent','managed','ownerToken','requireAutoApproval','approvalId','interactive') {
    $bad=$req.Clone()
    $bad[$key]=@{mode='probe';originSessionId=0;targetSessionId=$here;targetUserSid='other';allowCurrent=$true
        managed=$false;ownerToken='';requireAutoApproval=$false;approvalId='';interactive=$true}[$key]
    Require (!(Test-RdpObservationScope $bad $record $sid $here)) "Accepted request mismatch $key"
}
foreach ($key in $record.Keys) {
    $bad=$record.Clone()
    $bad[$key]=if($key -eq 'interactive'){$true}else{$null}
    Require (!(Test-RdpObservationScope $req $bad $sid $here)) "Accepted record mismatch $key"
}
'PASS only managed approved runs on a separate Default RDP desktop qualify'

$script:revoked=$false
$script:locked=$false
function Assert-RdpAutoApproval($context) {
    if ($script:revoked) { $context.Result.reason='revoked'; throw 'Grant revoked' }
}
function Assert-RdpRunReady($context) {
    if ($script:locked) { $context.Result.reason='locked'; throw 'Unavailable' }
}
$context=[pscustomobject]@{Result=@{reason='original'}}
$mock=[pscustomobject]@{calls=0;replyText='';choice=$null}
$mock|Add-Member ScriptMethod Reply {param($value) $this.replyText=$value}
$mock|Add-Member ScriptMethod get_RootExited {return $false}
$mock|Add-Member ScriptMethod Observe {param($value)
    $this.calls++
    $this.choice=$value
    if ($this.calls -eq 2) { $script:locked=$true }
    return '{"windows":[],"foreground":null,"screenshot":null}'
}
Invoke-RdpObservation $mock $context $mock 0
Require (($mock.replyText|ConvertFrom-Json).view.windows.Count -eq 0 -and !$mock.choice) 'Unexpected capture'
Invoke-RdpObservation $mock $context $mock 1
Require ($mock.choice -and $mock.replyText -ceq '{}') 'Returned image after desktop change'
$script:revoked=$true
$script:locked=$false
Invoke-RdpObservation $mock $context $mock 1
Require ($mock.replyText -ceq '{}' -and $mock.calls -eq 2 -and $context.Result.reason -ceq 'original') 'Authorization or isolation'
'PASS observation rechecks the desktop, rejects revocation and cannot change the job outcome'

$dir=Join-Path ([IO.Path]::GetTempPath()) "rdp-observe-$job"
$null=[IO.Directory]::CreateDirectory($dir)
try {
    New-RdpCoreBinary "$dir\RdpCore.dll"
    $null=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes("$dir\RdpCore.dll"))
    Require (('RdpTest.JobProcess' -as [type]) -and ('RdpTest.Observation' -as [type])) 'Missing precompiled process support'
    $server=[RdpTest.Observation]::new($job,$here)
    try {
        foreach ($image in $false,$true) {
            $client=Start-ThreadJob -ArgumentList $job,$PID,$here,$image -ScriptBlock {
                param($id,$worker,$session,$capture)
                [RdpTest.Observation]::Request($id,$worker,$session,$capture).Length
            }
            try {
                $clock=[Diagnostics.Stopwatch]::StartNew()
                do {
                    $command=$server.Poll()
                    if ($command -ge 0) { break }
                    Start-Sleep -Milliseconds 15
                } while ($clock.ElapsedMilliseconds -lt 6000 -and $client.State -ne 'Failed')
                if ($client.State -eq 'Failed') { Receive-Job $client -ErrorAction Stop }
                Require ($command -eq [int]$image) 'Wrong command or missing peer'
                $size=if ($image) { 1400000 } else { 4096 }
                $server.Reply('a'*$size)
                Require ((Receive-Job $client -Wait -ErrorAction Stop) -eq $size) 'Incomplete response'
            } finally { Remove-Job $client -Force }
        }
        'PASS installed core serves one metadata request and one bounded large reply without disk'
        $other=[RdpTest.Observation]::new([guid]::NewGuid().ToString('N'),$here)
        $other.Dispose()
        Require ($server.Poll() -lt 0) 'Idle observer requested data'
        'PASS disconnected and idle observers require no capture'
    } finally { $server.Dispose() }
} finally {
    if ([IO.File]::Exists("$dir\RdpCore.dll")) { [IO.File]::Delete("$dir\RdpCore.dll") }
    [IO.Directory]::Delete($dir,$false)
}
