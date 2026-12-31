#requires -Version 7.6
# Host-only ledger, never in either of the guest mappings. Only the exclusive owner writes it.
function Get-LabMs { [Environment]::TickCount64-[long]$state.epochMs }

# Both the live controller and the archive path use these gates. Do not wait
# for another owner, or hold queue admission while querying Windows.
function Enter-LabLease([string]$Base) {
    $machine=[Threading.Mutex]::new($false,'Global\RdpTestRunner.Sandbox.v1')
    $acquired=$false
    try{
        try{$acquired=$machine.WaitOne(0)}catch [Threading.AbandonedMutexException]{$acquired=$true}
        if(!$acquired){throw 'Another sandbox controller is active. No action taken.'}
        $path=Join-Path $Base 'instance.lock'
        if((Test-Path -LiteralPath $path) -and ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint)){throw 'Linked sandbox lock.'}
        try{$file=[IO.File]::Open($path,'OpenOrCreate','ReadWrite','None')}
        catch [IO.IOException]{throw 'Another sandbox lab holds the lock. No action taken.'}
        [pscustomobject]@{machine=$machine;file=$file}
    }catch{
        if($acquired){$machine.ReleaseMutex()}
        $machine.Dispose()
        throw
    }
}

function Exit-LabLease($Lease) {
    if(!$Lease){return}
    try{$Lease.file.Dispose()}finally{$Lease.machine.ReleaseMutex();$Lease.machine.Dispose()}
}

function Write-LabRecord([string]$Name,$Value,[string]$Directory=$root,[switch]$CreateOnly) {
    $target=Join-Path $Directory "$Name.json"
    $temp="$target.$([guid]::NewGuid().ToString('N')).tmp"
    $bytes=[Text.Encoding]::UTF8.GetBytes(($Value|ConvertTo-Json -Depth 10)+"`n")
    $stream=[IO.File]::Open($temp,'CreateNew','Write','None')
    try { $stream.Write($bytes); $stream.Flush($true) } finally { $stream.Dispose() }
    # Atomic replacement may briefly be denied by a reader. Retry this rename only.
    try {
        for($attempt=0;;$attempt++){
            try { [IO.File]::Move($temp,$target,(!$CreateOnly -and $Name -cne 'owner')); return }
            catch [UnauthorizedAccessException],[IO.IOException] {
                $code=$_.Exception.GetBaseException().HResult -band 0xffff
                if($Name -cne 'checkpoint' -or $code -notin 5,32,33 -or $attempt -ge 12 -or
                    ![IO.File]::Exists($temp) -or ![IO.File]::Exists($target)){throw}
                Start-Sleep -Milliseconds ([math]::Min(80,10*($attempt+1)))
            }
        }
    } catch {
        [IO.File]::Delete($temp)
        throw
    }
}

# The process lock disappears on a crash. Keep the identity of an outstanding
# create until there is a verified terminal receipt. This is never a stop permit.
function Save-LabOwner($Record) {
    Write-LabRecord owner ([ordered]@{schema=1;lab=$Record.lab;ownerSid=$Record.ownerSid;console=$Record.console
        logon=$Record.logon;started=$Record.started;controllerCreated=$Record.controllerCreated
        snapshot=$Record.snapshot;queueMember=$Record.queueMember}) -Directory $base
}

function Read-LabOwner {
    $file=Get-Item -LiteralPath "$base\owner.json" -Force -ErrorAction Stop
    if($file.Attributes -band [IO.FileAttributes]::ReparsePoint -or $file.Length -gt 2048){throw 'Invalid sandbox owner record.'}
    Get-Content -LiteralPath $file.FullName -Raw|ConvertFrom-Json -AsHashtable -Depth 3 -DateKind String
}
function Confirm-LabOwner($Record) {
    $owner=Read-LabOwner
    foreach($key in 'schema','lab','ownerSid','console','logon','started','controllerCreated','snapshot','queueMember'){
        if($null -eq $Record[$key] -or ![object]::Equals($owner[$key],$Record[$key])){
            if($owner[$key] -is [long] -and $Record[$key] -is [int] -and $owner[$key] -eq $Record[$key]){continue}
            throw 'Sandbox owner mismatch. No action taken.'
        }
    }
}

function Clear-LabOwner($Record) {
    if($Record.phase -cne 'finished' -or ($Record.stagedMs -and ![object]::Equals($Record.stopVerified,$true))){
        throw 'Cannot release an unresolved sandbox owner.'
    }
    Confirm-LabOwner $Record
    [IO.File]::Delete("$base\owner.json")
}

function Assert-StandaloneSlot {
    $source=if([IO.File]::Exists("$PSScriptRoot\LaneStore.cs")){"$PSScriptRoot\LaneStore.cs"}else{"$PSScriptRoot\..\queue\LaneStore.cs"}
    if(!('SandboxLab.LaneStore' -as [type])){Add-Type -LiteralPath $source}
    $index=[SandboxLab.LaneStore]::new($base,$caller.UserSid)
    $start=$index.TryStart()
    if(!$start){throw 'Another request is starting.'}
    try{
        $gate=$index.Admission()
        try{
            if($index.Pending().Length -or $index.Find($LabId.ToString('N'))){
                throw 'Queued sandbox request or occupied request ID. Use the shared queue.'
            }
            $id=$LabId.ToString('N')
            if((Test-Path -LiteralPath "$InstallRoot\state\jobs\$id") -or
               (Get-ChildItem -LiteralPath "$InstallRoot\state\inbox\$($caller.UserSid)" -Filter "$id.*" -File -ErrorAction Stop) -or
               (Test-Path -LiteralPath "$InstallRoot\registry\external.$id.permit")){
                throw 'Request ID already in use.'
            }
            Initialize-LabRoot $base $LabId
        }finally{$gate.Dispose()}
    }finally{$start.Dispose()}
}

function Read-LabRecord([string]$Name,[switch]$Historical) {
    $f=Get-Item -LiteralPath "$root\$Name.json" -Force -ErrorAction Stop
    if($f.Attributes -band [IO.FileAttributes]::ReparsePoint -or $f.Length -gt 256KB){throw 'Invalid host record.'}
    $record=Get-Content -LiteralPath $f.FullName -Raw|ConvertFrom-Json -AsHashtable -DateKind String -Depth 10
    if($record.lab -cne $LabId.ToString('N') -or $record.backend -cne 'sandbox' -or $record.schema -ne 1 -or
        $record.ownerSid -cne $caller.UserSid -or (!$Historical -and $record.console -ne $caller.Session)) {throw 'Wrong lab, owner or session.'}
    $record
}

function Assert-LabDirectory([string]$Path) {
    $item=Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if(!$item.PSIsContainer -or $item.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Invalid lab directory.'}
}

function Get-LabInputStamp([string]$ExpectedSnapshot) {
    # The host's two mutable control files must never be links.
    foreach($file in 'gate.txt','challenge.txt','SandboxGuest.exe','plan.json') {
        if([IO.File]::GetAttributes("$inputRoot\$file") -band [IO.FileAttributes]::ReparsePoint){throw 'Linked input.'}
    }
    $files=@(Get-ChildItem -LiteralPath $inputRoot -Force)
    if(@($files|Where-Object Name -NotIn 'gate.txt','challenge.txt','SandboxGuest.exe','plan.json','suite','runtime').Count) {
        throw 'Unexpected lab input.'
    }
    # Use the very same read for admission and recovery. Never bless a copy
    # that changed between the original verification and the final stamp.
    $staged=Get-RdpSnapshotId "$inputRoot\suite"
    if($staged -cne $ExpectedSnapshot){throw 'Staged snapshot changed.'}
    $runtime=if(Test-Path -LiteralPath "$inputRoot\runtime"){Get-RdpSnapshotId "$inputRoot\runtime"}else{'none'}
    $staged,(Get-RdpFileDigest "$inputRoot\SandboxGuest.exe"),
        (Get-RdpFileDigest "$inputRoot\plan.json"),$runtime -join '/'
}

function Save-LabCheckpoint { Write-LabRecord checkpoint $state }

# Only the list operation is retryable. Before a queued claim the pump
# still owns the wait. Afterwards this controller must retain the claim.
function Confirm-LabStartSlot([switch]$BeforeClaim,[scriptblock]$CheckBudget,[scriptblock]$Pending,[scriptblock]$BeginBudget) {
    $deadline=[math]::Min(420000L,(Get-LabMs)+60000L)
    $delay=2
    $reason='sandboxServiceUnavailable'
    while($true){
        if(!$BeforeClaim -and [IO.File]::Exists("$root\cancel")){throw 'Cancelled by caller.'}
        if((Get-LabMs) -ge $deadline){throw $reason}
        $available=$false
        # No capacity decision survives staging or a backoff. If the optional
        # early read fails, CheckBudget still takes a full, fresh sample.
        $window=$null
        if($CheckBudget -and $BeginBudget){
            try{$window=& $BeginBudget}catch{$window=$null}
        }
        try{
            $busy=@(Get-LabInstances -CanRetry {
                (!$Pending -or (& $Pending)) -and ($BeforeClaim -or ![IO.File]::Exists("$root\cancel")) -and
                    (Get-LabMs) -lt $deadline
            }).Count -gt 0
            $available=$true
        }
        catch{
            if($BeforeClaim){
                $failure=[InvalidOperationException]::new('Sandbox inventory unavailable before claim.')
                $failure.Data['sandboxWait']='sandboxServiceUnavailable'
                throw $failure
            }
        }
        if(!$BeforeClaim -and [IO.File]::Exists("$root\cancel")){throw 'Cancelled by caller.'}
        if((Get-LabMs) -ge $deadline){
            if($available){throw 'sandboxPreparationTimeout'}
            throw 'sandboxServiceUnavailable'
        }
        if($available -and $busy){
            $failure=[InvalidOperationException]::new('sandboxOccupied')
            if($BeforeClaim){$failure.Data['sandboxWait']='sandboxOccupied'}
            throw $failure
        }
        if($available){
            if(!$CheckBudget){return}
            # Staging and the list RPC may outlive the original sample.
            # Recheck both lanes, then release the start gate before sleeping.
            $budgetStart=Get-LabMs
            try{$reason=& $CheckBudget $window}
            finally{
                if($state.startupMs){$state.startupMs.budgetMs+=(Get-LabMs)-$budgetStart}
            }
            if([IO.File]::Exists("$root\cancel")){throw 'Cancelled by caller.'}
            if((Get-LabMs) -ge $deadline){throw 'sandboxPreparationTimeout'}
            if(!$reason){return}
            $state.lastBudgetBlock=$reason
        }else{
            $reason='sandboxServiceUnavailable'
            if(!$CheckBudget -and $delay -gt 8){throw $reason}
            $state.listRetries=1+[int]$state.listRetries
        }
        for($left=$delay;$left -gt 0;$left--){
            if((Get-LabMs) -ge $deadline){throw $reason}
            $sleepStart=Get-LabMs
            Start-Sleep -Seconds 1
            if($state.startupMs){$state.startupMs.backoffMs+=(Get-LabMs)-$sleepStart}
            if([IO.File]::Exists("$root\cancel")){throw 'Cancelled by caller.'}
        }
        $delay=[math]::Min(20,$delay*2)
    }
}

function Resume-LabQueue($Record) {
    # The queue validates the original ticket and release record. A lost wakeup
    # can be repaired by reading the same terminal record again, even post-rename.
    if([object]::Equals($Record.queueMember,$true)){
        $entry=if([IO.File]::Exists("$PSScriptRoot\Invoke-BackgroundTest.ps1")){"$PSScriptRoot\Invoke-BackgroundTest.ps1"}
            else{"$PSScriptRoot\..\queue\Invoke-BackgroundTest.ps1"}
        $null=& $entry -Action Resume -RequestId $Record.lab
    }
}

function Test-LabProcess([string]$Name) {
    $processes=[Diagnostics.Process]::GetProcessesByName($Name)
    try { return $processes.Length -gt 0 }
    finally {foreach($process in $processes){$process.Dispose()}}
}

# Only after a confirmed creation and a first empty inventory, while holding
# the original lease. Never issue a stop or resend a gate on this path.
function Confirm-LabDisappearance($Display) {
    if($state.phase -cnotin 'viewing','active','closing' -or !$state.stagedMs -or
       $state.logon -ne (Get-RdpLogonTime $caller.Session)){throw 'Unverified sandbox login or creation.'}
    Confirm-LabOwner $state
    if(Test-LabProcess wsb){throw 'Sandbox client active. No action taken.'}
    Start-Sleep -Milliseconds 500
    if(@(Get-LabInstances).Count -or (Test-LabProcess wsb) -or
       $state.logon -ne (Get-RdpLogonTime $caller.Session)){throw 'Sandbox release uncertain. No action taken.'}
    Confirm-LabOwner $state
    if($Display){$Display.CloseAfterStop()}
    $state.releaseEvidence='verifiedVacant'
    Set-LabInterruptedOutcome
}

# Both a live shutdown and -Recover reach this point only after the same
# vacancy proof. A reused sandbox has at most one unfinished slot. Its
# request is distinct from the physical owner, even on the same desktop.
function Set-LabInterruptedOutcome {
    if($state.stopIssued -or ($state.phase -cne 'active' -and
        ![object]::Equals($state.stopIssued,$false))){return}
    $work=$state
    $directory=$root
    if($state.reuse.members.Count){
        $index=$state.reuse.members.Count-1
        $work=$state.reuse.members[$index]
        $prior=if($index){$state.reuse.slots[$index-1]}else{$state.jobs[0]}
        if($state.state -cne 'completed' -or $state.inFlight -or $index -gt 1 -or
           $work.id -cnotmatch '\A[0-9a-f]{32}\z' -or $work.id -ceq $state.lab -or
           $work.jobs.Count -ne 1 -or $work.jobs[0] -cne $state.reuse.slots[$index] -or
           $work.previous -cne $prior -or $work.results.Count){return}
        $directory=Join-Path $base $work.id
    }
    $pending=$work.inFlight
    if(!$pending -or $work.state -cnotin 'running','failed' -or
       $pending.id -cne $work.jobs[$work.results.Count]){return}
    if([IO.File]::Exists("$directory\cancel")){
        $work.state='cancelled'
        $work.reason='Cancelled by caller.'
    }elseif(($pending.firstReceiptMs -is [int] -or $pending.firstReceiptMs -is [long]) -and
             $pending.firstReceiptMs -gt 0 -and ($pending.pid -is [int] -or $pending.pid -is [long]) -and
             $pending.pid -gt 0 -and $pending.started){
        $work.state='failed'
        $work.reason='sandboxLost'
    }else{return}
    if($state.reuse.members.Count){
        if(!$work.Contains('endMs')){$work.endMs=Get-LabMs}
        $state.reuse.end='memberFailed'
    }
}

function Confirm-LabVacant([switch]$Archive) {
    # A single empty list cannot exclude a queued create. Same-login manual
    # closure requires a full drain. For an independent, later login only,
    # the verified replacement server may remain between empty reads.
    $live=@(Get-LabInstances)
    if($live.Count){
        if($Archive){
            if(Test-LabOwner $live $labId){throw 'instancePresent'}
            throw 'otherInstance'
        }
        throw 'A sandbox is still listed. No action taken.'
    }
    if($Archive){
        if((Test-LabProcess wsb) -or (Test-LabProcess WindowsSandboxRemoteSession)){throw 'clientActive'}
        $stamp=Get-ArchiveServerStamp
        Start-Sleep -Milliseconds 500
        if(@(Get-LabInstances).Count -or (Test-LabProcess wsb) -or (Test-LabProcess WindowsSandboxRemoteSession) -or
           $stamp -cne (Get-ArchiveServerStamp)){throw 'changedDuringCheck'}
        return
    }
    $clock=[Diagnostics.Stopwatch]::StartNew()
    do {
        if((Test-LabProcess wsb) -or (Test-LabProcess WindowsSandboxRemoteSession)){
            throw 'Sandbox client or viewer still active. No action taken.'
        }
        if(!(Test-LabProcess WindowsSandboxServer)){break}
        if($clock.Elapsed.TotalSeconds -ge 25){
            throw 'Sandbox server still active. Cannot confirm idle.'
        }
        Start-Sleep -Milliseconds 250
    }while($true)
    Start-Sleep -Milliseconds 500
    if((Test-LabProcess WindowsSandboxServer) -or @(Get-LabInstances).Count -or
        (Test-LabProcess wsb) -or (Test-LabProcess WindowsSandboxRemoteSession)){
        throw 'Sandbox state changed during review. No action taken.'
    }
}

function Confirm-LabManualClose {
    if($state.phase -cnotin 'creating','viewing','active','closing' -or !$state.stagedMs) {
        throw 'Manual reconciliation requires the original pending lab.'
    }
    if(Test-Path -LiteralPath "$root\requested.json"){
        $request=Read-LabRecord requested
        if($request.phase -cne 'creating' -or $request.snapshot -cne $state.snapshot -or
            $request.project -cne $state.project -or $request.suite -cne $state.suite -or
            $request.started -cne $state.started -or $request.stagedMs -ne $state.stagedMs -or
            ($request.jobs -join ',') -cne ($state.jobs -join ',')){
            throw 'Original sandbox request does not match the checkpoint.'
        }
    }elseif($state.phase -cne 'creating' -or $state.state -cne 'starting' -or $state.inFlight -or
        $state.results.Count -or !$state.controllerCreated -or !$state.watchPid){
        # Older builds wrote creating before requested. Only the original,
        # untouched pre-start checkpoint is admissible without that second file.
        throw 'Missing original sandbox request.'
    }
    Confirm-LabVacant
    $state.reviewedAt=[datetime]::UtcNow.ToString('o')
    $state.releaseEvidence='operatorConfirmedVacant'
    $state.stopVerified=$true
    $state.state='failed'
    $state.reason='Operator verified the sandbox was gone. No stop or test replayed.'
}

function Start-LabWatch {
    $exe="$root\LabWatch.exe"
    $compiler="$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    $messages=& $compiler /nologo /target:winexe /platform:x64 /optimize+ /warnaserror+ /codepage:65001 "/out:$exe" "$PSScriptRoot\LabWatch.cs"
    if($LASTEXITCODE){throw "Cannot compile lab watcher. $messages"}
    $p=[Diagnostics.ProcessStartInfo]::new($exe)
    $p.UseShellExecute=$false
    $p.CreateNoWindow=$true
    $p.WorkingDirectory=$root
    $mode=if($state.queueMember){'queue'}else{'lab'}
    foreach ($arg in $state.controllerPid,$state.controllerCreated,"$PSScriptRoot\Invoke-SandboxLab.ps1",$state.lab,$mode) {
        $p.ArgumentList.Add([string]$arg)
    }
    $watch=[Diagnostics.Process]::Start($p)
    try {
        for($i=0;$i -lt 100;$i++){
            if($watch.HasExited){throw "Recovery watcher failed to bind ($($watch.ExitCode)). Use installed x64 PowerShell 7."}
            try {
                if([IO.File]::ReadAllText("$root\watch.ready").Trim() -eq [string]$watch.Id){
                    $state.watchPid=$watch.Id
                    return
                }
            } catch [IO.IOException] { # File may not yet exist or may still be open for writing.
            }
            Start-Sleep -Milliseconds 50
        }
        throw 'Recovery watcher timeout.'
    } finally {$watch.Dispose()}
}

function Confirm-LabProgress([switch]$Historical) {
    if($state.jobs -isnot [array] -or $state.jobs.Count -notin 1..10 -or $state.results -isnot [array] -or
       $state.results.Count -gt $state.jobs.Count -or $state.snapshot -cnotmatch '\A[0-9a-f]{64}\z' -or
       $state.epochMs -le 0 -or (!$Historical -and (Get-LabMs) -lt 0)) {throw 'Invalid lab checkpoint.'}
    $seen=[Collections.Generic.HashSet[string]]::new()
    for($i=0;$i -lt $state.jobs.Count;$i++) {
        $key=$state.jobs[$i]
        if($key -cnotmatch '\A[0-9a-f]{32}\z' -or !$seen.Add($key) -or $key -ceq ('0'*32) -or
            ($i -lt $state.results.Count -and $state.results[$i].id -cne $key)) {throw 'Invalid job sequence.'}
    }
    if($state.inFlight -and ($state.results.Count -ge $state.jobs.Count -or
       $state.inFlight.id -cne $state.jobs[$state.results.Count])){throw 'Unexpected pending dispatch.'}
}

# A guest reader may briefly deny write access. Retry opening the file only.
# A write or flush failure is an ambiguous publication and must never replay.
function Write-LabSignal([ValidateSet('gate','challenge')][string]$Name,[string]$Value,$Work=$state,[string]$CancelRoot=$root) {
    if($Value -cnotmatch '\A[0-9a-f]{32}\z' -or $Value -ceq ('0'*32)){throw 'Invalid lab signal.'}
    $path="$inputRoot\$Name.txt"
    $clock=[Diagnostics.Stopwatch]::StartNew()
    for($attempt=0;;$attempt++){
        if($Name -eq 'gate'){
            if($Value -cne $Work.inFlight.id){throw 'Missing dispatch intent.'}
            if([IO.File]::Exists("$cancelRoot\cancel")){throw 'Cancelled by caller.'}
            if(!$display.Visible() -or (Get-LabMs) -ge 420000){throw 'Expired or lost desktop before dispatch.'}
        }
        if([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint){throw 'Linked lab signal.'}
        try {
            $stream=[IO.File]::Open($path,'Open','ReadWrite','None')
            break
        }catch [IO.IOException]{
            $code=$_.Exception.GetBaseException().HResult -band 0xffff
            if($code -notin 32,33 -or $clock.ElapsedMilliseconds -ge 1500){throw}
            Start-Sleep -Milliseconds ([math]::Min(75,12+11*$attempt))
        }
    }
    try {
        if($Name -eq 'gate'){
            $previous=if($Work.results.Count){$Work.results[-1].id}elseif($Work.previous){$Work.previous}else{'pending'}
            $old=[byte[]]::new($previous.Length)
            if($stream.Length -ne $old.Length -or $stream.Read($old,0,$old.Length) -ne $old.Length -or
                [Text.Encoding]::ASCII.GetString($old) -cne $previous){throw 'Unexpected guest gate. No replay.'}
            $stream.Position=0
        }
        $bytes=[Text.Encoding]::ASCII.GetBytes($Value)
        $stream.Write($bytes,0,$bytes.Length)
        $stream.SetLength($bytes.Length)
        $stream.Flush($true)
    }finally{$stream.Dispose()}
    if($attempt){$state["$($Name)OpenRetries"]+=$attempt}
}

function Confirm-LabProof {
    if(!(Test-LabOwner @(Get-LabInstances) $LabId) -or !$display.Visible()){throw 'Lost sandbox or viewer identity.'}
    $challenge=[guid]::NewGuid().ToString('N')
    $path="$outputRoot\proof-$challenge.json"
    if([IO.File]::Exists($path)){throw 'Stale challenge.'}
    Write-LabSignal challenge $challenge
    $clock=[Diagnostics.Stopwatch]::StartNew()
    do {
        $proof=Read-LabFile $path
        if ($proof) {
            if ($proof.challenge -cne $challenge -or $proof.boot -cne $state.guest.boot -or
                $proof.session -ne $state.guest.session) {throw 'Wrong guest challenge response.'}
            if(!$display.Visible() -or !(Test-LabOwner @(Get-LabInstances) $LabId)){throw 'Sandbox changed during challenge.'}
            $state.proofs++
            return
        }
        Start-Sleep -Milliseconds 100
    }while($clock.Elapsed.TotalSeconds -lt 7)
    throw 'No fresh response from the recorded sandbox. Left it untouched.'
}

function Confirm-LabGate {
    $previous=if($state.results.Count){$state.results[-1].id}else{'pending'}
    $gate=[IO.File]::ReadAllText("$inputRoot\gate.txt")
    if($state.inFlight){
        if($gate -cne $state.inFlight.id){throw 'Uncertain dispatch. Never reissuing a gate.'}
    }elseif($gate -cne $previous){throw 'Unexpected guest gate. No replay.'}
    for($n=$state.results.Count+[int][bool]$state.inFlight;$n -lt $state.jobs.Count;$n++) {
        foreach($suffix in 'accepted','started','result'){
            if(Test-Path -LiteralPath "$outputRoot\$($state.jobs[$n]).$suffix.json"){throw 'Unrecorded guest dispatch. No replay.'}
        }
    }
}
