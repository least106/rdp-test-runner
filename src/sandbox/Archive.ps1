#requires -Version 7.6
# Host-side reconciliation only. No path from here to a sandbox start, stop,
# guest signal, approval or deployment. The original checkpoint stays intact.
. "$PSScriptRoot\Recovery.ps1"

function Get-PreviousLogin([int]$Origin,[long]$Logon,[long]$Current) {
    if($Origin -le 0 -or $Logon -le 0 -or $Current -le 0 -or
       (Get-IsolatedConsoleSessionId) -ne $identity.Session -or
       (Get-RdpLogonTime $identity.Session) -ne $Current){throw 'loginUnverified'}
    if($Origin -eq $identity.Session -and $Logon -eq $Current){throw 'currentLogin'}
    if($Logon -ge $Current){throw 'loginUnverified'}
    # A different session number is not a logoff. In particular a disconnected
    # console can still own a live controller. Require a complete WTS enumeration.
    $rows=@(Get-IsolatedTestSessions)
    $here=@($rows|Where-Object Id -eq $identity.Session)
    if($here.Count -ne 1 -or $here[0].Error -or $here[0].State -ne 0 -or
       $here[0].Protocol -ne 0 -or $here[0].UserSid -cne $identity.UserSid){throw 'loginUnverified'}
    if($Origin -ne $identity.Session){
        $old=@($rows|Where-Object Id -eq $Origin)
        if($old.Count){
            if($old.Count -ne 1 -or $old[0].Error){throw 'loginUnverified'}
            $other=Get-RdpLogonTime $Origin
            if($other -eq $Logon){throw 'originalLoginPresent'}
            if($other -lt $Logon){throw 'loginUnverified'}
        }
    }
}

function Test-OriginalController($Record) {
    try{$process=[Diagnostics.Process]::GetProcessById($Record.controllerPid)}
    catch [ArgumentException]{return $false}
    try{
        # A recycled process ID is never a reason to operate on a process.
        $process.StartTime.ToUniversalTime().ToFileTimeUtc() -eq $Record.controllerCreated
    }finally{$process.Dispose()}
}

function Get-ArchiveServers {
    $servers=[Diagnostics.Process]::GetProcessesByName('WindowsSandboxServer')
    try{
        foreach($server in $servers){
            [pscustomobject]@{id=$server.Id;session=$server.SessionId;image=$server.MainModule.FileName
                created=$server.StartTime.ToUniversalTime().ToFileTimeUtc()}
        }
    }finally{foreach($server in $servers){$server.Dispose()}}
}

function Get-ArchiveServerStamp {
    # Listing alone can leave a server running indefinitely. It cannot be
    # processing the original create RPC if it was born in the new login.
    $seen=@(Get-ArchiveServers)
    if(!$seen.Count){return 'none'}
    $server=$seen[0]
    if($seen.Count -ne 1 -or $server.session -ne $identity.Session -or $server.created -le $current -or
       $server.image -ine (Join-Path (Split-Path -Parent $cli) 'WindowsSandboxServer.exe')){throw 'serverBusy'}
    "$($server.id)-$($server.created)"
}

# Never infer absence of a guest dispatch from the login change alone.
function Assert-BeforeCreation($Record,[switch]$Vacant) {
    if($null -ne $Record.stagedMs -or $null -ne $Record.createdMs -or $Record.guest -or $Record.stopIssued -or
       $null -ne $Record.readyMs -or $Record.viewerDesktop -or $Record.startReleased -or
       $Record.inFlight -or $Record.results -isnot [array] -or $Record.results.Count -or
       ![object]::Equals($Record.stopVerified,[bool]$Vacant)){throw 'recordMismatch'}
}

function Assert-ArchiveRecord($Record,$Ticket) {
    if($Record.console -isnot [long] -or $Record.console -le 0 -or $Record.logon -isnot [long] -or
       $Record.logon -le 0 -or $Record.controllerPid -isnot [long] -or $Record.controllerPid -le 0 -or
       $Record.controllerCreated -isnot [long] -or $Record.controllerCreated -lt $Record.logon -or
       $Record.queueMember -isnot [bool] -or $Record.queueMember -ne [bool]$Ticket -or
       $Record.started -isnot [string] -or $Record.epochMs -isnot [long] -or
       $Record.phase -cnotin 'preparing','creating','viewing','active','closing','finished'){throw 'recordMismatch'}
    $when=[datetimeoffset]::ParseExact($Record.started,'o',[Globalization.CultureInfo]::InvariantCulture).ToFileTime()
    if($when -lt $Record.controllerCreated -or $when -ge $current){throw 'recordMismatch'}
    if($Record.Contains('startReleased') -and (![object]::Equals($Record.waitForStart,$true) -or
       ![object]::Equals($Record.startReleased,$true) -or $Record.phase -cnotin 'active','closing','finished')){
        throw 'recordMismatch'
    }
    Assert-RdpName $Record.project
    Assert-RdpName $Record.suite
    $state=$Record
    Confirm-LabProgress -Historical
    $null=Get-SandboxItems $Record ($Record.phase -ceq 'finished' -and $Record.state -ceq 'completed')
    if($Record.phase -ceq 'preparing'){Assert-BeforeCreation $Record}
    if($Ticket -and ($Record.project -cne $Ticket.Project -or $Record.suite -cne $Ticket.Suite -or
       $Record.snapshot -cne $Ticket.Snapshot -or $Record.console -ne $Ticket.Origin -or
       $Record.logon -ne $Ticket.OriginLogon -or $Record.jobs.Count -ne $Ticket.Repeat -or
       $Record.memoryMiB -ne 2048 -or [string]$Record.sandboxApproval -cne [string]$Ticket.SandboxApproval -or
       [bool]$Record.traceQtShortcuts -ne $Ticket.TraceQtShortcuts)){throw 'recordMismatch'}
}

function Assert-ArchiveBinding($First,$Second,[switch]$Request) {
    foreach($key in 'schema','backend','lab','ownerSid','console','logon','started','epochMs','controllerPid',
        'controllerCreated','project','suite','snapshot','version','memoryMiB','queueMember','sandboxApproval',
        'traceQtShortcuts','vcRuntime','step'){
        if(![object]::Equals($First[$key],$Second[$key])){throw 'recordMismatch'}
    }
    # The creation request predates the checkpoint, the result follows it.
    $early,$late=if($Request){$Second,$First}else{$First,$Second}
    if(![object]::Equals($early.waitForStart,$late.waitForStart)){
        # Older standalone controllers cleared the option at the first gate.
        # Accept only that forward transition with evidence of dispatch.
        $sent=if($late.results.Count){$late.results[0].sentMs}else{$late.inFlight.sentMs}
        if($early.queueMember -or ![object]::Equals($early.waitForStart,$true) -or
           ![object]::Equals($late.waitForStart,$false) -or $early.Contains('startReleased') -or $late.Contains('startReleased') -or
           $late.phase -cnotin 'active','closing','finished' -or $late.readyMs -isnot [long] -or $late.readyMs -le 0 -or
           $sent -isnot [long] -or $sent -lt $late.readyMs){throw 'recordMismatch'}
    }
    if($early.startReleased -and !$late.startReleased){throw 'recordMismatch'}
    if($First.stagedMs){
        foreach($key in 'stagedMs','stamp','watchPid'){
            if(!$First[$key] -or ![object]::Equals($First[$key],$Second[$key])){throw 'recordMismatch'}
        }
    }
    if(($First.jobs -join ',') -cne ($Second.jobs -join ',')){throw 'recordMismatch'}
}

function Get-ArchiveEvidence {
    # Called twice under the same machine/installation lease. The host's
    # original files, never guest output, bind every decision.
    Assert-LabDirectory $root
    if(!(Test-Path -LiteralPath "$root\checkpoint.json")){
        # A legacy preflight could finish before writing a checkpoint. Only
        # accept a lone, bound failure/cancellation, never infer a release.
        $files=@(Get-ChildItem -LiteralPath $root -Force)
        if(!$ticket -or $ticket.ClaimedAt -or $ticket.State -cnotin 'preparing','failed','cancelled' -or
           (Test-Path -LiteralPath "$base\owner.json") -or $files.Count -ne 1 -or $files[0].Name -cne 'result.json'){
            throw 'recordMismatch'
        }
        $result=Read-LabRecord result -Historical
        Assert-ArchiveRecord $result $ticket
        $started=[datetimeoffset]::ParseExact($result.started,'o',[Globalization.CultureInfo]::InvariantCulture)
        $finished=[datetimeoffset]::ParseExact($result.finished,'o',[Globalization.CultureInfo]::InvariantCulture)
        if($result.phase -cne 'finished' -or $result.state -cnotin 'failed','cancelled' -or
           $started -lt $ticket.QueuedAt -or $finished -lt $started -or $finished.ToFileTime() -ge $current -or
           $result.reason -isnot [string] -or !$result.reason -or $result.results.Count -or $result.inFlight -or
           ![object]::Equals($result.stopVerified,$false) -or $result.Contains('stopIssued') -or
           $result.Contains('stagedMs') -or $result.Contains('watchPid') -or $result.Contains('createdMs') -or
           $result.Contains('guest') -or $result.Contains('stamp') -or $result.Contains('archivedAt') -or
           ($ticket.State -cne 'preparing' -and ($result.state -cne $ticket.State -or $result.reason -cne $ticket.Reason))){
            throw 'recordMismatch'
        }
        if(Test-OriginalController $result){throw 'controllerActive'}
        return [pscustomobject]@{record=$result;owner=$false;result=$result;requested=$null}
    }
    $record=Read-LabRecord checkpoint -Historical
    Assert-ArchiveRecord $record $ticket
    if(Test-OriginalController $record){throw 'controllerActive'}
    $hasOwner=Test-Path -LiteralPath "$base\owner.json"
    if($hasOwner){Confirm-LabOwner $record}
    if($record.phase -ceq 'finished'){throw 'recordMismatch'}
    $requested=$null
    if(Test-Path -LiteralPath "$root\requested.json"){
        $requested=Read-LabRecord requested -Historical
        Assert-ArchiveRecord $requested $ticket
        Assert-ArchiveBinding $record $requested -Request
        if($requested.phase -cne 'creating' -or $requested.stagedMs -isnot [long] -or $requested.stagedMs -le 0 -or
           $requested.inFlight -or $requested.results.Count){throw 'recordMismatch'}
    }
    if($record.phase -ne 'preparing' -and (!$record.stagedMs -or !$requested -or
       ($ticket -and !$ticket.ClaimedAt))){throw 'recordMismatch'}
    $result=$null
    if(Test-Path -LiteralPath "$root\result.json"){
        $result=Read-LabRecord result -Historical
        Assert-ArchiveRecord $result $ticket
        Assert-ArchiveBinding $record $result
        if($result.phase -cne 'finished' -or $result.state -cnotin 'completed','cancelled','failed' -or
           (($record.stagedMs -or $result.stagedMs) -and ![object]::Equals($result.stopVerified,$true)) -or
           ($result.state -ceq 'completed' -and (!$record.stagedMs -or ![object]::Equals($result.inputRemoved,$true) -or
            $result.results.Count -ne $result.jobs.Count))){throw 'recordMismatch'}
        if($result.archivedAt -and ($result.state -cne 'failed' -or $result.reason -cnotin 'previousLogin','previousBoot' -or
           $result.releaseEvidence -cnotin 'verifiedVacant','beforeCreation' -or
           ($result.releaseEvidence -ceq 'verifiedVacant' -and ![object]::Equals($result.stopVerified,$true)))){throw 'recordMismatch'}
        if($result.archivedAt -and $result.releaseEvidence -ceq 'beforeCreation'){
            if($hasOwner -or $requested -or $record.phase -cne 'preparing'){throw 'recordMismatch'}
            Assert-BeforeCreation $result
        }elseif($result.beforeCreation){
            if(!$result.archivedAt -or $record.phase -cne 'preparing' -or
                ![object]::Equals($result.beforeCreation,$true)){throw 'recordMismatch'}
            Assert-BeforeCreation $result -Vacant
        }
    }elseif(!$hasOwner -and ($record.stagedMs -or $requested)){throw 'ownerMissing'}
    [pscustomobject]@{record=$record;owner=$hasOwner;result=$result;requested=$requested}
}

function Invoke-SandboxArchive([string]$Id,[switch]$Commit) {
    $base=$labBase
    $caller=$identity
    $lease=$null
    $answer=[ordered]@{id=$Id;state='blocked';reason='recordMismatch';archived=$false}
    try{
        $lease=Enter-LabLease $base
        $owner=if(Test-Path -LiteralPath "$base\owner.json"){Read-LabOwner}
        if($owner -and ($owner.ownerSid -cne $identity.UserSid -or
            ![RdpTest.QueueStore]::ValidId($owner.lab))){throw 'ownerMismatch'}
        $gate=$store.Admission()
        try{
            $first=$store.Pending()|Select-Object -First 1
            if(!$Id -and !$Commit){$Id=if($owner){$owner.lab}else{$first.Id}}
            if(!$Id -and !$Commit){$answer.state='empty';$answer.reason='noPendingOwner';return [pscustomobject]$answer}
            if(![RdpTest.QueueStore]::ValidId($Id)){throw 'invalidId'}
            $answer.id=$Id
            $ticket=$store.Find($Id)
            if($ticket){
                Assert-Ticket $ticket -Historical
                if($ticket.ReuseOwner){throw 'reuseMember'}
                if($ticket.Channel -cne 'sandbox'){throw 'wrongChannel'}
                if($ticket.Id -cne $first.Id){
                    if($ticket.State -cin 'completed','failed','cancelled'){
                        $answer.state='finished';$answer.reason='alreadyRetired'
                        return [pscustomobject]$answer
                    }
                    throw 'notQueueHead'
                }
            }
        }finally{$gate.Dispose()}
        $labId=[guid]::ParseExact($Id,'N')
        $root=Join-Path $base $Id
        $current=Get-RdpLogonTime $identity.Session
        if($ticket){
            Get-PreviousLogin $ticket.Origin $ticket.OriginLogon $current
            if($ticket.QueuedAt.ToFileTime() -ge $current -or $ticket.QueuedAt.ToFileTime() -lt $ticket.OriginLogon -or
               ($ticket.ClaimedAt -and ($ticket.ClaimedAt -lt $ticket.QueuedAt -or $ticket.ClaimedAt.ToFileTime() -ge $current))){
                throw 'recordMismatch'
            }
        }
        $beforeStart=$ticket -and !$ticket.ClaimedAt -and $ticket.State -cin 'queued','preparing','failed','cancelled' -and
            (!$owner -or $owner.lab -cne $Id)
        if($beforeStart -and (Test-Path -LiteralPath $root)){
            Assert-LabDirectory $root
            $beforeStart=!(Get-ChildItem -LiteralPath $root -Force|Select-Object -First 1)
        }
        if($beforeStart){
            $answer.reason=if($ticket.State -in 'failed','cancelled'){'preserveResult'}else{'staleBeforeStart'}
        }else{
            if($owner -and $owner.lab -cne $Id){throw 'ownerMismatch'}
            $evidence=Get-ArchiveEvidence
            $state=$evidence.record
            Get-PreviousLogin $state.console $state.logon $current
            if(!$ticket -and !$owner -and $evidence.result){
                $answer.state='finished';$answer.reason='alreadyRetired'
                return [pscustomobject]$answer
            }
            if(!$ticket -and !$owner -and !$evidence.result){throw 'ownerMissing'}
            $answer.reason='previousLogin'
            # The boot time is only a diagnostic. A small TickCount or a clock
            # change never proves a logoff or grants permission to reclaim.
            try{$boot=(Get-CimInstance Win32_OperatingSystem -Property LastBootUpTime -ErrorAction Stop).LastBootUpTime}
            catch{$boot=$null}
            if($boot -and $boot.ToUniversalTime() -gt [datetimeoffset]::Parse($state.started).UtcDateTime){$answer.reason='previousBoot'}
            if($evidence.owner){
                $cli=Join-Path (Get-LabPackage).InstallLocation 'wsb.exe'
                Confirm-LabVacant -Archive
                $again=Get-ArchiveEvidence
                if(!$again.owner -or ($evidence|ConvertTo-Json -Depth 12 -Compress) -cne
                    ($again|ConvertTo-Json -Depth 12 -Compress)){throw 'recordMismatch'}
            }
            Get-PreviousLogin $state.console $state.logon $current
            if($evidence.result){$answer.reason='preserveResult'}
        }
        $answer.state='eligible'
        if(!$Commit){return [pscustomobject]$answer}
        # Commit order is important. A crash can leave a durable outcome with
        # its old owner, or a pending ticket with a finished outcome. Neither
        # case is permission to rerun the job or to replace an existing result.
        if(!$beforeStart){
            $done=$evidence.result
            if(!$done){
                $done=$state
                # owner/requested are written before the creating checkpoint.
                # A verified release does not imply that creation was sent.
                if($done.phase -ceq 'preparing'){$done.beforeCreation=$true}
                $done.state='failed'
                $done.reason=$answer.reason
                $done.phase='finished'
                $done.finished=[datetime]::UtcNow.ToString('o')
                $done.archivedAt=$done.finished
                $done.releaseEvidence=if($evidence.owner){'verifiedVacant'}else{'beforeCreation'}
                $done.stopVerified=$evidence.owner
                $done.inputRemoved=!(Test-Path -LiteralPath "$root\input")
                Write-LabRecord result $done -CreateOnly
            }
            if($evidence.owner){
                Assert-LabDirectory $root
                Confirm-LabOwner $done
                [IO.File]::Move("$base\owner.json","$root\archived-owner.json")
            }
        }
        if($ticket){
            if(!$beforeStart){$ticket.State=$done.state;$ticket.Reason=$done.reason}
            elseif($answer.reason -eq 'staleBeforeStart'){$ticket.State='failed';$ticket.Reason=$answer.reason}
            $gate=$store.Admission()
            try{$store.SetHead($ticket,$true)}finally{$gate.Dispose()}
        }
        $answer.archived=$true
        $answer.state='archived'
    }catch{
        $answer.state='blocked'
        $why=$_.Exception.GetBaseException().Message
        $answer.reason=switch -Regex ($why) {
            '^(loginUnverified|currentLogin|originalLoginPresent|controllerActive|ownerMissing|ownerMismatch|notQueueHead|wrongChannel|invalidId|instancePresent|otherInstance|clientActive|serverBusy|changedDuringCheck)$' {$why;break}
            'Another sandbox|holds the lock' {'controllerActive';break}
            default {'evidenceUnverified'}
        }
    }finally{Exit-LabLease $lease}
    [pscustomobject]$answer
}
