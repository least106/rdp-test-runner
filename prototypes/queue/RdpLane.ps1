#requires -Version 7.6
# Adapter for the installed runner. Only that runner owns RDP tickets and permissions.
function Invoke-RdpLaneCli([string[]]$Tokens) {
    $info=[Diagnostics.ProcessStartInfo]::new($shell)
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $info.RedirectStandardOutput=$info.RedirectStandardError=$true
    $info.StandardOutputEncoding=$info.StandardErrorEncoding=[Text.Encoding]::UTF8
    foreach($token in @('-NoProfile','-NonInteractive','-File',"$InstallRoot\rdp-test.ps1")+$Tokens){
        $info.ArgumentList.Add($token)
    }
    $child=[Diagnostics.Process]::Start($info)
    try {
        $out=$child.StandardOutput.ReadToEndAsync()
        $err=$child.StandardError.ReadToEndAsync()
        $child.WaitForExit()
        if([string]::IsNullOrWhiteSpace($out.Result)){
            throw "RDP $($Tokens[0]) failed ($($child.ExitCode)). $($err.Result.Trim())"
        }
        $reply=ConvertFrom-Json -InputObject $out.Result -DateKind String -NoEnumerate -ErrorAction Stop
        # A nonzero test result is still a valid status. Never turn a CLI error into a retry.
        if ($reply -isnot [pscustomobject] -or ($child.ExitCode -ne 0 -and
            (!$reply.PSObject.Properties['exitCode'] -or $reply.exitCode -ne $child.ExitCode))) {
            throw "Unexpected RDP $($Tokens[0]) response ($($child.ExitCode))."
        }
        $reply
    } finally { $child.Dispose() }
}

function Assert-RdpLaneBinding($Request) {
    if($Request.channel -cne 'rdp' -or $Request.id -isnot [string] -or ![RdpTest.QueueStore]::ValidId($Request.id) -or
       $Request.project -isnot [string] -or $Request.suite -isnot [string] -or
       $Request.snapshot -isnot [string] -or $Request.snapshot -cnotmatch '\A[a-f0-9]{64}\z' -or
       ($Request.sessionId -isnot [int] -and $Request.sessionId -isnot [long]) -or
       $Request.sessionId -lt 0 -or $Request.sessionId -gt [int]::MaxValue){throw 'Invalid RDP request binding.'}
    Assert-RdpName $Request.project
    Assert-RdpName $Request.suite
}

function Assert-RdpLaneRequest($Request) {
    Assert-RdpLaneBinding $Request
    if($Request.sessionId -gt 0){
        $check=Invoke-RdpLaneCli @('preview',$Request.id)
        if($check.id -cne $Request.id -or $check.session -ne $Request.sessionId -or
           ![object]::Equals($check.managed,$false) -or ![object]::Equals($check.canSubmit,$true) -or
           $check.phase -cne 'authorized' -or [DateTimeOffset]::Parse($check.expiresAt) -le [DateTimeOffset]::UtcNow){
            throw 'A matching, unused external RDP decision is required.'
        }
    }else{
        $check=Invoke-RdpLaneCli @('inspect','--project',$Request.project,'--suite',$Request.suite)
        if($check.recommendedMode -cne 'auto' -or ![object]::Equals($check.autoApproval.approved,$true) -or
           $check.requirements.requiresInteraction -or $check.requirements.requiresAdministrator -or $check.requirements.uiAccess){
            throw 'Managed RDP requires an approved, ordinary unattended suite.'
        }
    }
    if($check.project -cne $Request.project -or $check.suite -cne $Request.suite -or $check.snapshot -cne $Request.snapshot){
        throw 'RDP preflight binding changed.'
    }
    $check
}

function Get-RdpLaneManifest($Request) {
    # Registration always uses a fresh directory. Native --project FILE hashes this
    # exact directory against the registration it resolves inside the child process.
    $config=Get-RdpConfiguration
    $record=Read-RdpJson (Join-Path $config.registryRoot "$($Request.project).json")
    $root=Get-RdpLocalPath $record.snapshotRoot -Directory
    if($record.project -cne $Request.project -or $record.snapshot -cne $Request.snapshot -or
       [IO.Path]::GetDirectoryName($root) -ine [IO.Path]::GetFullPath($config.snapshotRoot).TrimEnd('\') -or
       ![RdpTest.QueueStore]::ValidId([IO.Path]::GetFileName($root)) -or
       [IO.Path]::GetFileName($record.manifest) -cne $record.manifest -or
       (Get-RdpSnapshotId $root) -cne $Request.snapshot){throw 'RDP registration changed before submission.'}
    Get-RdpLocalPath (Join-Path $root $record.manifest)
}

function Read-RdpLaneReply($Request,$Reply) {
    # There can be a short interval between dispatch and worker startup with only the ID.
    if($Reply.id -cne $Request.id -or !$Reply.state){throw 'RDP reply identity mismatch.'}
    foreach($key in 'project','suite','snapshot'){
        if($Reply.PSObject.Properties[$key] -and $Reply.$key -cne $Request.$key){throw "RDP reply $key mismatch."}
    }
    if($Reply.PSObject.Properties['managed'] -and ![object]::Equals($Reply.managed,($Request.sessionId -eq 0))){
        throw 'RDP ownership mismatch.'
    }
    if($Request.sessionId -gt 0 -and $Reply.PSObject.Properties['session'] -and $null -ne $Reply.session -and
       $Reply.session -ne $Request.sessionId){throw 'RDP session mismatch.'}
    $Reply
}

function Submit-RdpLaneRequest($Request) {
    $null=Assert-RdpLaneRequest $Request
    if($Request.sessionId -gt 0){
        $reply=Invoke-RdpLaneCli @('submitexternal','--project',$Request.project,'--suite',$Request.suite,
            '--session',[string]$Request.sessionId,'--snapshot',$Request.snapshot,'--request-id',$Request.id)
    }else{
        $manifest=Get-RdpLaneManifest $Request
        $reply=Invoke-RdpLaneCli @('run','--project',$manifest,'--suite',$Request.suite,'--approval','auto',
            '--desktop','managed','--request-id',$Request.id,'--wait','0')
    }
    Read-RdpLaneReply $Request $reply
}

function Get-RdpLaneStatus($Request) {
    Assert-RdpLaneBinding $Request
    Read-RdpLaneReply $Request (Invoke-RdpLaneCli @('status',$Request.id))
}

# A bound request can outlive a caller that never received the native submit reply.
# Query only by the original ID. A missing or ambiguous receipt never authorizes a replay.
function Read-RdpDispatch($Ticket,[switch]$Submit) {
    try {
        $answer=if($Submit){Submit-RdpLaneRequest $Ticket}else{Get-RdpLaneStatus $Ticket}
        if($answer.state -eq 'unknown'){throw 'No authoritative RDP receipt for this request.'}
        $answer|Add-Member NoteProperty channel 'rdp' -Force
        $answer
    } catch {
        [pscustomobject]@{id=$Ticket.Id;channel='rdp';state='dispatchUnknown';canResubmit=$false
            reason=$_.Exception.GetBaseException().Message;nextAction='Check Status by original ID. Do not resubmit.'}
    }
}

function Get-RdpLaneQueue {
    Invoke-RdpLaneCli @('queue')
}
