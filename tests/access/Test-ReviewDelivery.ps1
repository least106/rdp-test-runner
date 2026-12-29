# No Windows consent, scheduler or live application access. A synthetic task
# lookup fails immediately after the durable claim, before dispatch is possible.
$ErrorActionPreference='Stop'
$root=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$root\Common.ps1"
. "$root\Session.ps1"
. "$root\Queue.ps1"
function Require($Test,$Message) { if (!$Test) { throw $Message } }
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf='review-delivery-'+[guid]::NewGuid().ToString('N')
$lab=Join-Path $parent $leaf
$inbox="$lab\inbox"
$config=@{stateRoot=$lab;targetSid='lab'}
$id='1'*32
$offer='2'*32
$clients=@()
try {
    [void][IO.Directory]::CreateDirectory($inbox)
    [void][IO.Directory]::CreateDirectory("$lab\jobs\$id")
    $target=@{image='Blank.exe';registration='local';description='Test'}
    $review=@{state='awaitingChoice';offerId=$offer;logon='456';offeredAt=[DateTime]::UtcNow.ToString('o')
        image=$target.image;pid=33;created='134426074999756776';uacRequested=$false}
    $job=@{id=$id;session=3;originSessionId=1;mode='run';exitCode=0;state='passed';interactive=$true;managed=$false
        userSid='lab';submitterSid='lab';confirmCleanup=$target;exitReview=$review;reviewPending=$true}
    $result="$lab\jobs\$id\result.json"
    Write-RdpJson $result $job
    Write-RdpJson "$inbox\$id.json" $job
    $hash=(Get-FileHash $result).Hash
    function Get-Delivery {
        $s=Read-RdpJson $result
        Add-RdpReviewDelivery $config $inbox $s
        $s.exitDelivery
    }
    $initial=Get-Delivery
    Require ($initial.stage -ceq 'notReceived' -and $initial.codexApproval -ceq 'notObservable') 'False claim of approval.'
    foreach ($trace in "$offer.dispatch.json","$offer.turn.json","$offer.recovered.json","$offer.not-started.json",
        "$offer.review-attempt.json","$id.reply.json","$id.cancel","$id.allow.json","$id.cleanup.json") {
        $file="$inbox\$trace"
        [IO.File]::WriteAllText($file,'{')
        $d=Get-Delivery
        Require ($d.stage -ceq 'failed' -and $d.notify) "Uncertain trace accepted $trace"
        [IO.File]::Delete($file)
    }
    $dir="$lab\jobs\$offer"
    [void][IO.Directory]::CreateDirectory($dir)
    [IO.File]::WriteAllText("$dir\uac.request",'')
    Require ((Get-Delivery).stage -ceq 'failed') 'Orphan Windows marker ignored.'
    [IO.File]::Delete("$dir\uac.request")
    [IO.Directory]::Delete($dir)
    Write-RdpJson "$inbox\$id.cleanup.json" @{id=$id;session=3;apps=@(@{pid=33;created=$review.created;exitObservedAt='seen'})}
    Require ((Get-Delivery).stage -ceq 'failed') 'Already closed instance accepted.'
    [IO.File]::Delete("$inbox\$id.cleanup.json")
    'PASS orphaned dispatch, worker output, conflicting replies and observed exits fail closed'

    # Run the two real submission paths together. Replace the machine-wide
    # lock with a shared process-local monitor, leaving all claim logic intact.
    $race={
        param($Root,$Lab,$JobId,$OfferId,$Gate,$Retry)
        $ErrorActionPreference='Stop'
        . "$Root\Common.ps1"
        . "$Root\Session.ps1"
        . "$Root\Queue.ps1"
        function Enter-RdpLifecycle { [Threading.Monitor]::Enter($Gate); return $Gate }
        function Exit-RdpLifecycle($Lock) { [Threading.Monitor]::Exit($Lock) }
        function Test-RdpReminderTarget { return $true }
        function Get-RdpStatus { Read-RdpJson "$Lab\jobs\$JobId\result.json" }
        function Get-RdpTask { throw 'reachedScheduler' }
        $cfg=@{stateRoot=$Lab;targetSid='lab'}
        $user=@{Session=1;UserSid='lab';Elevated=$false}
        try {
            Submit-RdpReviewChoice $cfg $user "$Lab\inbox" $JobId $OfferId 'showUac' '' -RetryAfterApprovalTimeout:$Retry
            throw 'unexpected success'
        } catch { $_.Exception.Message }
    }
    $gate=[object]::new()
    foreach ($retry in $false,$true) {
        $ps=[PowerShell]::Create()
        $null=$ps.AddScript($race.ToString()).AddArgument($root).AddArgument($lab).AddArgument($id).AddArgument($offer).AddArgument($gate).AddArgument($retry)
        $clients+=@{ps=$ps;ticket=$ps.BeginInvoke()}
    }
    $replies=@(foreach ($client in $clients) { $client.ps.EndInvoke($client.ticket) })
    Require (@($replies -ceq 'reachedScheduler').Count -eq 1 -and @($replies -like '*already consumed*').Count -eq 1) "Race failed $replies"
    $received=Get-Delivery
    Require ($received.stage -ceq 'received' -and $received.notify -and !$received.windowsRequestAttempted) 'Lost interrupted decision.'
    Require (!(Test-Path "$inbox\$offer.json") -and (Get-FileHash $result).Hash -ceq $hash) 'Original result changed.'
    'PASS concurrent original and retry consume one offer even if the scheduler call fails'

    Write-RdpJson "$inbox\$id.choice.json" @{id=$id;offerId=$offer;choice='showUac'}
    Write-RdpJson "$inbox\$offer.json" @{id=$offer;mode='review';reviewOf=$id}
    [void][IO.Directory]::CreateDirectory($dir)
    & {
        function Get-RdpStatus {
            [pscustomobject]@{exitCode=0;jobDirectory=$dir;reviewOf=$id;exitReview=[pscustomobject]@{
                state='expired';stage='binding';reason='dispatchTimeout';reviewJobId=$offer
                dispatchMs=60000;uacRequested=$false}}
        }
        $s=Read-RdpJson $result
        Update-RdpReviewStatus $config @{} $inbox $s $s
        Add-RdpReviewDelivery $config $inbox $s
        Require ($s.exitDelivery.stage -ceq 'expired' -and $s.exitDelivery.reason -ceq 'dispatchTimeout' -and
            $s.exitDelivery.windowsRequestAttempted -is [bool] -and !$s.exitDelivery.windowsRequestAttempted -and
            $s.exitDelivery.notify -and $s.exitCode -eq 0) 'Expired worker claim lost or marked undelivered.'
        foreach ($retry in $false,$true) {
            $reply=& $race $root $lab $id $offer $gate $retry
            Require ($reply -like '*already consumed*') 'A late dispatch with no Windows prompt could be replayed.'
        }
        Require (!(Test-Path "$dir\uac.request") -and (Get-FileHash $result).Hash -ceq $hash) 'Timeout changed the test result or requested Windows.'
    }
    'PASS expired dispatch notifies without replaying an already delivered choice'
    [IO.File]::WriteAllText("$dir\uac.request",'')
    function Get-RdpStatus { [pscustomobject]@{exitCode=1;jobDirectory=$dir;reason='workerLost'} }
    $s=Read-RdpJson $result
    Update-RdpReviewStatus $config @{} $inbox $s $s
    Add-RdpReviewDelivery $config $inbox $s
    Require ($s.exitDelivery.windowsRequestAttempted -and $s.exitDelivery.reason -ceq 'workerLost' -and
        $s.exitDelivery.notify -and $s.exitCode -eq 0) 'Lost Windows evidence after worker failure.'
    $s.exitReview=[pscustomobject]@{state='declined';reviewJobId=$offer}
    Add-RdpReviewDelivery $config $inbox $s
    Require ($null -eq $s.exitDelivery.windowsRequestAttempted) 'Guessed Windows state for an old receipt.'
    Require ($s.exitReceipt.windowsRequest -ceq 'unknown') 'An old receipt cannot establish Windows delivery.'
    'PASS worker loss retains Windows attempt and older receipts preserve unknown state'

    $s=Read-RdpJson $result
    $original=$s.exitReview
    $when=[DateTime]::UtcNow.ToString('o')
    $first=[pscustomobject]@{pid=33;image='Blank.exe';created=$original.created;state='exited';exitObservedAt=$when}
    $second=[pscustomobject]@{pid=34;image='Companion.exe';created='134426074999756777';state='present';exitObservedAt=$when}
    $s | Add-Member NoteProperty cleanup ([pscustomobject]@{apps=@($first,$second)})
    $s.exitReview=[pscustomobject]@{state='exited';reviewJobId=$offer;uacRequested=$true}
    Add-RdpReviewDelivery $config $inbox $s $original
    $summary=$s.exitReceipt
    Require ($summary.windowsRequest -ceq 'attempted' -and $summary.stage -ceq 'completed' -and
        $summary.desktop -ceq 'rdp' -and $summary.remaining -eq 1 -and !$summary.allExited -and $summary.allOfferedExited -and
        $summary.apps.Count -eq 2 -and $summary.apps[0].inOffer -and $summary.apps[0].nextAction -ceq 'none' -and
        !$summary.apps[1].inOffer -and $summary.apps[1].nextAction -ceq 'manualReview' -and
        $summary.nextAction -ceq 'manualReview') 'An exited target hid a second application or granted it rights.'
    Require ($summary.apps[0].observedAt -ceq $when -and !$summary.apps[1].observedAt) 'Exit time was lost or applied to a live application.'
    $second.state='replaced'
    $batch=[pscustomobject]@{offerId=$original.offerId;instances=@($first,$second)}
    $extra=[pscustomobject]@{pid=35;image='svchost.exe';created='134426074999756778';state='unknown'}
    $s.cleanup.apps=@($first,$second,$extra)
    Add-RdpReviewDelivery $config $inbox $s $batch
    Require ($s.exitReceipt.allOfferedExited -and !$s.exitReceipt.allExited -and
        !$s.exitReceipt.apps[2].inOffer -and $s.exitReceipt.unknown -eq 1) 'An unrelated observation changed the batch verdict.'
    $s.cleanup.apps=@($first,$extra)
    Add-RdpReviewDelivery $config $inbox $s $batch
    Require (!$s.exitReceipt.allOfferedExited) 'Missing target counted as gone.'
    $s.cleanup.apps=@($first,$second)
    Add-RdpReviewDelivery $config $inbox $s $original
    Require ($s.exitReceipt.allExited -and $s.exitReceipt.nextAction -ceq 'none' -and
        $s.exitReceipt.apps[1].state -ceq 'replaced' -and $s.exitReceipt.apps[1].observedAt -ceq $when) 'Reused PID counted as a live original process.'
    $second.exitObservedAt='unverified field'
    Add-RdpReviewDelivery $config $inbox $s $original
    Require (!$s.exitReceipt.apps[1].observedAt) 'Invalid observation projected.'
    'PASS completed consent and unlisted companion have separate outcomes and next actions'

    $first.state='present'
    $second.state='unknown'
    $s.exitReview=[pscustomobject]@{state='expired';reason='dispatchTimeout';reviewJobId=$offer;uacRequested=$false}
    $s | Add-Member NoteProperty reminderPending $true
    Add-RdpReviewDelivery $config $inbox $s $original
    $summary=$s.exitReceipt
    Require ($summary.windowsRequest -ceq 'notAttempted' -and $summary.reason -ceq 'dispatchTimeout' -and
        $summary.nextAction -ceq 'awaitReminder' -and $summary.apps[0].inOffer -and
        $summary.apps[0].nextAction -ceq 'awaitReminder' -and $summary.apps[1].nextAction -ceq 'checkStatus' -and
        $summary.unknown -eq 1 -and !$summary.allExited -and !$summary.allOfferedExited) 'Timeout lost the original offer or widened the reminder.'
    $s.reminderPending=$false
    $s.exitReview=[pscustomobject]@{state='unavailable';reason='workerLost';offerId=$offer;reviewJobId=$offer;uacRequested=$false}
    Add-RdpReviewDelivery $config $inbox $s $original
    Require ($s.exitReceipt.windowsRequest -ceq 'unknown' -and !$s.exitReceipt.allOfferedExited) 'An original offer was treated as a worker receipt.'
    $first.created=$second.created
    $s.exitReview=[pscustomobject]@{state='requested';reviewJobId=$offer;uacRequested=$true}
    Add-RdpReviewDelivery $config $inbox $s $original
    Require ($s.exitReceipt.nextAction -ceq 'waitForReview' -and !$s.exitReceipt.apps[0].inOffer) 'PID reuse assigned a new process to the original offer.'
    'PASS missing worker evidence remains unknown and timeouts preserve only the original targets'

    $s.exitReview=$null
    $s.PSObject.Properties.Remove('exitDelivery')
    $s.cleanup.apps=@()
    $s | Add-Member NoteProperty blockingApps @($first)
    $s | Add-Member NoteProperty activity ([pscustomobject]@{externalProcesses=@($first,$second)})
    Add-RdpReviewDelivery $config $inbox $s
    $summary=$s.exitReceipt
    Require ($summary.stage -ceq 'notOffered' -and $summary.apps.Count -eq 2 -and
        $summary.remaining -eq 1 -and $summary.unknown -eq 1 -and !$summary.apps[0].inOffer) 'Guard-only application misclassified.'
    $s | Add-Member NoteProperty cleanupError 'Private diagnostic'
    $s.blockingApps=@()
    $s.cleanup=$null
    Add-RdpReviewDelivery $config $inbox $s
    Require ($s.exitReceipt.observationIncomplete -and $s.exitReceipt.nextAction -ceq 'checkStatus' -and
        $s.exitReceipt.unknown -eq 2 -and !$s.exitReceipt.allExited -and
        ($s.exitReceipt|ConvertTo-Json -Depth 5) -notlike '*Private diagnostic*') 'Lost observations were trusted or raw errors copied.'
    Require ((Get-FileHash $result).Hash -ceq $hash) 'Observation changed the original test result.'
    'PASS guard-only, unknown and incomplete observations never imply successful cleanup'
} finally {
    foreach ($client in $clients) { $client.ps.Dispose() }
    if ([IO.Path]::GetDirectoryName($lab) -eq $parent -and [IO.Path]::GetFileName($lab) -ceq $leaf -and
        [IO.Directory]::Exists($lab)) { [IO.Directory]::Delete($lab,$true) }
}
