#requires -Version 7.6
# Interactive submissions use a one-use local decision. Neither an MCP
# argument, a job in the inbox nor a managed grant can mint that decision.
function Get-RdpExternalSession($Config,$Identity,[int]$Session) {
    try {
        if ($Identity.Elevated -or $Identity.Session -le 0 -or $Identity.UserSid -cne $Config.targetSid -or
            $Config.submitterSids -notcontains $Identity.UserSid -or $Session -le 0) { throw 'Caller' }
        $select=@{OriginSessionId=$Identity.Session;ConsoleSessionId=(Get-IsolatedConsoleSessionId);SessionId=$Session}
        $target=Select-IsolatedTestSession -Sessions @(Get-IsolatedTestSessions) -User $Identity.UserSid @select
        $info=Get-RdpDesktopInfo $Config $Identity
        if ($target.Id -ne $Session -or $target.UserSid -cne $Identity.UserSid -or
            ($info.childSessionId -eq $Session -and ($info.managed -or $info.lifecycle -cne 'external'))) { throw 'Ownership' }
        $live=Get-RdpLiveHost (Get-RdpHostPath $Config $Identity)
        if ($live -and $live.session -eq $Session) { throw 'Managed' }
        $logon=Get-RdpLogonTime $Session
        $origin=Get-RdpLogonTime $Identity.Session
        if ($logon -le 0 -or $origin -le 0) { throw 'Missing logon' }
        return [pscustomobject]@{target=$target;logon=[string]$logon;origin=[string]$origin}
    } catch { throw 'External session unavailable.' }
}

function Get-RdpExternalSuite($Config,$Identity,$Project,$Suite,$Binding=$null,$Needs=$null,[string[]]$Dependencies=@()) {
    Assert-RdpName $Project
    Assert-RdpName $Suite
    if (!$Binding) { $Binding=Resolve-RdpSuite $Config $Project $Suite $Identity.UserSid ([pscustomobject]@{}) }
    if (!$Needs) { $Needs=Get-RdpRequirements $Binding }
    if ($Needs.requiresAdministrator -or $Needs.uiAccess -or $Needs.script -ne $Binding.IsScript -or
        ($Needs.script -and $Needs.executionLevel -cne 'unknown') -or
        (!$Needs.script -and $Needs.executionLevel -cne 'asInvoker')) {
        throw 'External suite unsupported.'
    }
    $review=$null
    if ($Needs.script) {
        try {
            if ($Needs.requiresInteraction) {
                Assert-RdpStandardScript $Binding.Arguments[5]
            } else {
                $review=Get-RdpScriptReview $Config $Project $Suite $Identity.UserSid $Binding $Dependencies
            }
        } catch { throw 'External suite unsupported.' }
    }
    [pscustomobject]@{bound=$Binding;requirements=$Needs;review=$review}
}

function Get-RdpExternalPath($Config,[string]$Id) {
    if (![RdpTest.QueueStore]::ValidId($Id)) { throw 'Invalid request ID.' }
    $path=Join-Path $Config.registryRoot "external.$Id.permit"
    foreach ($item in $Config.registryRoot,$path,"$path.used") {
        if ((Test-Path -LiteralPath $item) -and ([IO.File]::GetAttributes($item) -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'External approval required.'
        }
    }
    $path
}

function Get-RdpExternalPreview($Permit,[string]$Phase) {
    $images=@()
    if ($Permit.cleanup.targets) { $images=@($Permit.cleanup.targets.image) }
    elseif ($Permit.cleanup.image) { $images=@($Permit.cleanup.image) }
    [pscustomobject]@{id=$Permit.id;project=$Permit.project;suite=$Permit.suite;snapshot=$Permit.snapshot
        session=$Permit.session;managed=$false;interactive=$true;phase=$Phase;expiresAt=$Permit.expiresAt
        canSubmit=($Phase -ceq 'authorized');cleanupApps=$images;uacRequested=$false
        scriptReviewed=[bool]$Permit.scriptReview}
}

function Assert-RdpExternalIdFree($Config,$Inbox,$Id) {
    foreach ($suffix in 'json','turn.json','intake.json','queue-end.json','group.json','cancel','local') {
        if ([IO.File]::Exists("$Inbox\$Id.$suffix")) { throw 'Reserved request ID.' }
    }
    if ([IO.Directory]::Exists("$($Config.stateRoot)\jobs\$Id")) { throw 'Reserved request ID.' }
}

function New-RdpExternalPermit($Config,$Identity,$Inbox,$Options) {
    $id=$Options['--request-id']
    $path=Get-RdpExternalPath $Config $id
    $session=[int]$Options['--session']
    $wts=Get-RdpExternalSession $Config $Identity $session
    [string[]]$dependencies=@()
    if ($Options.ContainsKey('--script-dependencies')) { $dependencies=$Options['--script-dependencies'].Split('|') }
    $spec=Get-RdpExternalSuite $Config $Identity $Options['--project'] $Options['--suite'] -Dependencies $dependencies
    $bound=$spec.bound
    if ($bound.Snapshot -cne $Options['--snapshot']) { throw 'External binding changed.' }
    if ($spec.review) {
        if ($spec.review.reviewHash -cne $Options['--script-review']) {
            throw 'Review the exact script invocation with ReviewScript and provide its matching -ScriptReview hash.'
        }
    } elseif ($Options.ContainsKey('--script-review') -or $dependencies.Count) {
        throw 'Only standard non-interactive scripts accept a review hash.'
    }
    $cleanup=$null
    if ($Options.ContainsKey('--cleanup-description') -or $Options.ContainsKey('--cleanup-paths')) {
        $description=$Options['--cleanup-description']
        if (!$spec.requirements.requiresInteraction -or !(Test-RdpCleanupDescription $description)) {
            throw 'A registered interactive suite and a short cleanup purpose are required.'
        }
        if ($Options.ContainsKey('--cleanup-paths')) {
            if ($bound.CleanupTarget) { throw 'Use the registered companion.' }
            $targets=@(New-RdpRunTargets $Options['--cleanup-paths'])
            $cleanup=[pscustomobject]@{targets=$targets;image=$null;registration=$bound.RegistrationId;description=$description}
            if ($targets.Count -eq 1) { $cleanup.image=$targets[0].image }
        } elseif ($bound.CleanupTarget) {
            $cleanup=[pscustomobject]@{image=$bound.CleanupTarget.image;registration=$bound.RegistrationId;description=$description}
        } else { throw 'Missing cleanup paths.' }
    }
    $gate=Enter-RdpLifecycle
    try {
        Assert-RdpExternalIdFree $Config $Inbox $id
        if ([IO.File]::Exists("$path.used") -or [IO.File]::Exists($path)) { throw 'Reserved request ID.' }
        $now=[DateTimeOffset]::UtcNow
        $permit=[pscustomobject]@{version=1;id=$id;project=$Options['--project'];suite=$Options['--suite']
            snapshot=$bound.Snapshot;registration=$bound.RegistrationId;sid=$Identity.UserSid
            origin=$Identity.Session;originLogon=$wts.origin;session=$session;logon=$wts.logon
            issuedAt=$now.ToString('o');expiresAt=$now.AddMinutes(5).ToString('o');cleanup=$cleanup}
        if ($spec.review) {
            $permit | Add-Member NoteProperty scriptReview ([pscustomobject]@{
                reviewHash=$spec.review.reviewHash;dependencies=@(foreach ($d in $spec.review.dependencies) { $d.path })})
        }
        Write-RdpJson $path $permit
    } finally { Exit-RdpLifecycle $gate }
    Get-RdpExternalPreview $permit 'authorized'
}

function Read-RdpExternalPermit($Identity,$Path,$Id) {
    if (![IO.File]::Exists($Path)) { throw 'External approval required.' }
    $p=Read-RdpJson $Path
    if ($p.version -ne 1 -or $p.id -cne $Id -or $p.sid -cne $Identity.UserSid -or $p.origin -ne $Identity.Session -or
        $p.originLogon -cne [string](Get-RdpLogonTime $Identity.Session) -or $p.logon -cnotmatch '\A[1-9][0-9]{0,18}\z' -or
        $p.snapshot -cnotmatch '\A[a-f0-9]{64}\z' -or $p.registration -cnotmatch '\A[a-f0-9]{32}\z' -or
        $p.session -le 0 -or [DateTimeOffset]::Parse($p.issuedAt) -gt [DateTimeOffset]::UtcNow -or
        [DateTimeOffset]::Parse($p.issuedAt).AddMinutes(5) -ne [DateTimeOffset]::Parse($p.expiresAt)) {
        throw 'External approval required.'
    }
    Assert-RdpName $p.project
    Assert-RdpName $p.suite
    $p
}

function Test-RdpExternalScope($Config,$Identity,$Permit) {
    $p=$Permit
    if ([DateTimeOffset]::UtcNow -ge [DateTimeOffset]::Parse($p.expiresAt)) { return 'expired' }
    try { $wts=Get-RdpExternalSession $Config $Identity $p.session }
    catch { return 'unavailable' }
    if ($wts.logon -cne $p.logon -or $wts.origin -cne $p.originLogon) { return 'changed' }
    try {
        if ($p.scriptReview -and ($p.scriptReview.dependencies -isnot [array] -or $p.scriptReview.reviewHash -isnot [string])) { return 'changed' }
        $spec=Get-RdpExternalSuite $Config $Identity $p.project $p.suite -Dependencies $p.scriptReview.dependencies
        if ($spec.bound.Snapshot -cne $p.snapshot -or $spec.bound.RegistrationId -cne $p.registration) { return 'changed' }
        if ([bool]$spec.review -ne [bool]$p.scriptReview -or
            ($spec.review -and $spec.review.reviewHash -cne $p.scriptReview.reviewHash)) { return 'changed' }
        if ($p.cleanup) {
            $c=$p.cleanup
            if (!$spec.requirements.requiresInteraction -or $c.registration -cne $p.registration -or
                !(Test-RdpCleanupDescription $c.description)) { return 'changed' }
            if ($c.targets) {
                Assert-RdpRunTargets $spec.bound $c
            } elseif (!$spec.bound.CleanupTarget -or $c.image -cne $spec.bound.CleanupTarget.image) { return 'changed' }
        }
    } catch { return 'changed' }
    if ([DateTimeOffset]::UtcNow -ge [DateTimeOffset]::Parse($p.expiresAt)) { return 'expired' }
    'authorized'
}

function Invoke-RdpExternalSubmission($Config,$Identity,$Inbox,$Options,[switch]$Preview) {
    if ($Identity.Elevated -or $Identity.UserSid -cne $Config.targetSid) { throw 'External session unavailable.' }
    $id=$Options['--request-id']
    $path=Get-RdpExternalPath $Config $id
    $used=[IO.File]::Exists("$path.used")
    $permitPath=if ($used) { "$path.used" } else { $path }
    try { $p=Read-RdpExternalPermit $Identity $permitPath $id }
    catch {
        # Another client can consume the permit between the existence check and read.
        if ($used -or ![IO.File]::Exists("$path.used")) { throw }
        $p=Read-RdpExternalPermit $Identity "$path.used" $id
        $used=$true
    }
    if (!$Preview -and ($p.project -cne $Options['--project'] -or $p.suite -cne $Options['--suite'] -or
        $p.snapshot -cne $Options['--snapshot'] -or $p.session -ne [int]$Options['--session'])) {
        throw 'Request ID belongs to another submission.'
    }
    $phase=if ($used) { 'submitted' } else { Test-RdpExternalScope $Config $Identity $p }
    if ($Preview) {
        if ([IO.File]::Exists("$path.used")) { $phase='submitted' }
        return Get-RdpExternalPreview $p $phase
    }
    $permitIntent=Get-RdpIntent @('external-v1',$p)
    $intent=$permitIntent
    $reserve=Get-RdpStartReserve $Options
    if ($reserve) { $intent=Get-RdpIntent @($intent,'start-reserve-mib',$reserve) }
    $gate=Enter-RdpLifecycle
    try {
        if ([IO.File]::Exists("$path.used")) {
            $known=if ([IO.File]::Exists("$Inbox\$id.json")) { Read-RdpJson "$Inbox\$id.json" }
                elseif ([IO.File]::Exists("$Inbox\$id.turn.json")) { (Read-RdpJson "$Inbox\$id.turn.json").request }
                elseif ([IO.File]::Exists("$Inbox\$id.queue-end.json")) { Read-RdpJson "$Inbox\$id.queue-end.json" }
            if (!$known -or $known.intent -cne $intent) { throw 'Request ID belongs to another submission.' }
            return
        }
        if ($phase -ceq 'expired') { throw 'External authorization expired.' }
        if ($phase -ceq 'unavailable') { throw 'External session unavailable.' }
        if ($phase -cne 'authorized' -or $permitIntent -cne (Get-RdpIntent @('external-v1',(Read-RdpExternalPermit $Identity $path $id)))) {
            throw 'External binding changed.'
        }
        Assert-RdpExternalIdFree $Config $Inbox $id
        $task=Get-RdpTask $Config
        $wts=Get-RdpExternalSession $Config $Identity $p.session
        $request=[pscustomobject]@{version=1;id=$id;mode='run';originSessionId=$Identity.Session
            targetSessionId=$p.session;targetUserSid=$p.sid;targetAccount=$wts.target.Account
            allowCurrent=$false;project=$p.project;suite=$p.suite;snapshot=$p.snapshot
            requireAutoApproval=$false;approvalId=$null;interactive=$true;managed=$false;ownerToken=$null
            externalLogon=$p.logon;externalRegistration=$p.registration
            overrides=[pscustomobject]@{};intent=$intent;requestedAt=$null}
        if ($p.scriptReview) { $request | Add-Member NoteProperty externalScriptReview $p.scriptReview }
        if ($p.cleanup) {
            $request | Add-Member NoteProperty confirmCleanup $p.cleanup
            $request | Add-Member NoteProperty cleanupGraceSeconds 60
            $request | Add-Member NoteProperty trackDelivery $true
        }
        Assert-RdpExternalLogon $request $Identity.UserSid
        if ([DateTimeOffset]::UtcNow -ge [DateTimeOffset]::Parse($p.expiresAt)) { throw 'External authorization expired.' }
        # Consume before dispatch. A crash can require a fresh decision but
        # cannot cause the same permission to start a second program.
        if ($reserve) { $request | Add-Member NoteProperty startReserveMiB $reserve }
        [IO.File]::Move($path,"$path.used")
        Add-RdpSubmission $Config $Identity $Inbox $request $task
    } finally { Exit-RdpLifecycle $gate }
}

function Invoke-RdpExternalCommand($Config,$Identity,$Inbox,[string[]]$Tokens) {
    $action=$Tokens[0]
    if ($action -eq 'preview') {
        if ($Tokens.Count -ne 2) { throw 'Expected preview ID.' }
        return Invoke-RdpExternalSubmission $Config $Identity $Inbox @{'--request-id'=$Tokens[1]} -Preview
    }
    $allowed=@('--project','--suite','--session')
    if ($action -ne 'preflight') { $allowed+=@('--snapshot','--request-id') }
    if ($action -eq 'authorizeexternal') { $allowed+=@('--cleanup-paths','--cleanup-description','--script-review','--script-dependencies') }
    if ($action -eq 'submitexternal') { $allowed+='--start-reserve-mib' }
    $options=@{}
    for ($n=1;$n -lt $Tokens.Count;$n+=2) {
        $key=$Tokens[$n]
        if ($key -cnotin $allowed -or $options.ContainsKey($key) -or !$Tokens[$n+1]) { throw 'Invalid external arguments.' }
        $options[$key]=$Tokens[$n+1]
    }
    $project=$options['--project']
    $suite=$options['--suite']
    Assert-RdpName $project
    Assert-RdpName $suite
    if ($options['--session'] -cnotmatch '\A[1-9][0-9]{0,9}\z') { throw 'Invalid session ID.' }
    if ($action -eq 'preflight') {
        $session=[int]$options['--session']
        $null=Get-RdpExternalSession $Config $Identity $session
        $spec=Get-RdpExternalSuite $Config $Identity $project $suite
        return [pscustomobject]@{project=$project;suite=$suite;snapshot=$spec.bound.Snapshot;session=$session
            managed=$false;interactive=$true;recommendedMode='interactive';requirements=$spec.requirements
            authorizationRequired=$true;scriptReviewRequired=[bool]$spec.review;cleanupApp=$spec.bound.CleanupTarget.image}
    }
    if ($options['--snapshot'] -cnotmatch '\A[a-f0-9]{64}\z' -or
        ![RdpTest.QueueStore]::ValidId($options['--request-id'])) { throw 'Provide the exact snapshot and request ID.' }
    if ($action -eq 'authorizeexternal') { return New-RdpExternalPermit $Config $Identity $Inbox $options }
    if ($action -ne 'submitexternal') { throw 'Unexpected external operation.' }
    Invoke-RdpExternalSubmission $Config $Identity $Inbox $options
    $options['--request-id']
}
