#requires -Version 5.1
[CmdletBinding(PositionalBinding=$false)]
param(
    [Parameter(Mandatory)][ValidateSet('plan','submit','resumeBackground','checkSandbox','archiveSandbox','sessions','projects','desktop','release','probe','inspect','preflight','preview','authorizeExternal','submitExternal','refresh','queue','resources','pause','resumeQueue','allowHandoff','prioritize','run','group','submitGroup','compare','compareSuites','stages','resume','status','observe','view','wait','cancel','stop','review','claim','recover','delivered','prepareLaunch','launch')][string]$Action,
    [ValidateSet('auto','sandbox','rdp')][string]$Channel,
    [ValidateSet('light','normal','heavy')][string]$Load,
    [ValidateSet('any','offline','required')][string]$Network,
    [ValidateRange(0,1048576)][int]$PeakMiB,
    [ValidateRange(1,10)][int]$Repeat,
    [string]$ReuseGroup,
    [switch]$EndReuse,
    [switch]$Portable,
    [switch]$RequiresHost,
    [string]$InstallRoot = $env:RDP_TEST_RUNNER_HOME,
    [Parameter(DontShow)][switch]$McpInProcess,
    [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z')][string]$Project,
    [ValidateNotNullOrEmpty()][string]$Manifest,
    [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z')][string]$Suite,
    [ValidateNotNullOrEmpty()][string]$Suites,
    [ValidateNotNullOrEmpty()][string]$Runs,
    [ValidateNotNullOrEmpty()][string]$Stages,
    [ValidateNotNullOrEmpty()][string]$Snapshot,
    [ValidateNotNullOrEmpty()][string]$PrebuiltSnapshot,
    [ValidateNotNullOrEmpty()][string]$OnDemandSnapshot,
    [ValidateRange(5,1800)][int]$BudgetSeconds,
    [ValidateSet('auto','interactive','assisted')][string]$Mode,
    [ValidateSet('blocking','background')][string]$Impact,
    [ValidateSet('urgent','normal')][string]$UserUrgency,
    [ValidateNotNullOrEmpty()][string]$NeededBy,
    [switch]$ExistingOnly,
    [switch]$RequireAutoApproval,
    [switch]$Screenshot,
    [ValidateNotNullOrEmpty()][string]$HighLoadApps,
    [switch]$PromptForCleanup,
    [string]$ConfirmCleanup,
    [ValidateNotNullOrEmpty()][string]$CleanupPaths,
    [ValidatePattern('\A[a-f0-9]{64}\z')][string]$ScriptReview,
    [ValidateNotNullOrEmpty()][string[]]$ScriptDependency,
    [ValidateNotNullOrEmpty()][string]$LaunchPaths,
    [switch]$ForegroundLast,
    [ValidatePattern('\A[A-F0-9]{64}\z')][string]$LaunchId,
    [string]$CleanupDescription,
    [ValidateRange(0,300)][int]$CleanupGraceSeconds,
    [switch]$TrackDelivery,
    [ValidatePattern('\A[a-f0-9]{32}\z')][string]$OfferId,
    [ValidatePattern('\A[a-f0-9]{32}\z')][string]$BatchId,
    [ValidateSet('keep','showUac','showConsoleUac')][string]$Choice,
    [switch]$RetryAfterApprovalTimeout,
    [ValidateRange(1,2147483647)][int]$SessionId,
    [ValidatePattern('\A[0-9a-f]{32}\z')][string]$RequestId,
    [ValidateRange(0,86400)][int]$WaitSeconds = 0,
    [ValidateSet('started','tested','review','reminder','finished')][string]$Until = 'finished',
    [ValidatePattern('\A[0-9a-f]{32}\z')][string]$JobId
)
$ErrorActionPreference = 'Stop'

# The installed CLI remains the sole authority for binding and recovery. File
# notifications only wake this invocation. Never dispatch, resume or cancel here.
# A review offer now arrives on the terminal receipt, never a running test.
function Wait-RdpReceipt {
    # Inherited only by child script scopes in this invocation. File notifications
    # and the fallback health check should not scan history on every wake.
    $RdpWaitingForReceipt = $true
    $query = @('status',$JobId)
    if ($UserUrgency) { $query += @('--user-urgency',$UserUrgency.ToLowerInvariant()) }
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $token = 'RdpReceipt.' + [guid]::NewGuid().ToString('N')
    $watch = $null
    $parse = @{}
    if ($PSVersionTable.PSVersion -ge [version]'7.5') { $parse.DateKind='String' }
    try {
        while ($true) {
            $raw = & $cli @query
            $code = $LASTEXITCODE
            if (!$raw) { throw "No status returned for $JobId." }
            $receipt = ConvertFrom-Json -InputObject ($raw -join ' ') @parse
            if ($receipt.id -cne $JobId) { throw 'Unexpected status ID.' }
            if ($code -ne 0 -or $receipt.recoveryPending -or $receipt.state -cnotin 'queued','running' -or
                ($Until -eq 'started' -and $receipt.state -ceq 'running' -and
                    ($receipt.mode -ne 'group' -or $receipt.session -gt 0)) -or !$WaitSeconds) {
                $raw
                exit $code
            }
            $left = $WaitSeconds - $timer.Elapsed.TotalSeconds
            if ($left -le 0) {
                $receipt | Add-Member NoteProperty waitExpired $true
                ConvertTo-Json -InputObject $receipt -Depth 10
                exit 3
            }

            # Watch one directory at a time. The runner publishes JSON by atomic rename.
            if (!$watch) {
                $root = ([IO.File]::ReadAllText("$InstallRoot\runner.json") | ConvertFrom-Json).stateRoot
                $inbox = Join-Path $root ('inbox\' + [Security.Principal.WindowsIdentity]::GetCurrent().User.Value)
                $jobs = Join-Path $root 'jobs'
            }
            $path = $inbox
            $filter = "$JobId.*"
            $eventName = 'Renamed'
            if ($receipt.jobDirectory) {
                if ([IO.Directory]::Exists("$jobs\$JobId")) {
                    $path = "$jobs\$JobId"
                    $filter = '*.json'
                } elseif ([IO.File]::Exists("$inbox\$JobId.dispatch.json")) {
                    $path = $jobs
                    $filter = $JobId
                    $eventName = 'Created'
                }
            }
            if (!$watch -or $watch.Path -ine $path) {
                if ($watch) {
                    Unregister-Event -SourceIdentifier $token
                    $watch.Dispose()
                }
                $watch = [IO.FileSystemWatcher]::new($path,$filter)
                $null = Register-ObjectEvent -InputObject $watch -EventName $eventName -SourceIdentifier $token
                $watch.EnableRaisingEvents = $true
                # Re-read after subscribing so a fast handoff cannot be missed.
                continue
            }
            # A crashed coordinator/worker may never publish another file.
            $change = Wait-Event -SourceIdentifier $token -Timeout ([Math]::Min(15,[int][Math]::Ceiling($left)))
            if ($change) { Remove-Event -EventIdentifier $change.EventIdentifier }
        }
    } finally {
        if ($watch) {
            Unregister-Event -SourceIdentifier $token -ErrorAction SilentlyContinue
            $watch.Dispose()
            Remove-Event -SourceIdentifier $token -ErrorAction SilentlyContinue
        }
    }
}

function Convert-SandboxReceipt($Row) {
    if($Row.channel -ne 'sandbox' -or $Row.state -notin 'completed','failed','cancelled'){return}
    $success=$Row.state -eq 'completed'
    if($success -and (!$Row.stopVerified -or !$Row.inputRemoved -or
        !$Row.repeat -or $Row.repeat -ne $Row.items.Count)){throw 'Incomplete sandbox release receipt.'}
    $Row.state=if($success){'passed'}elseif($Row.state -eq 'cancelled'){'cancelled'}
        elseif($Row.beforeCreation -or ($Row.reason -in 'queueTimeout','interruptedBeforeClaim','sandboxServiceUnavailable','sandboxPreparationTimeout','sandboxLost','reuseInterrupted','controllerInterrupted','cleanupFailed','receiptCollectionFailed')){
            'environmentFailed'
        }else{'testFailed'}
    $Row|Add-Member NoteProperty exitCode $(if($success){0}elseif($Row.state -eq 'cancelled'){2}else{1})
}

try {
    if($McpInProcess -and $Action -notin 'plan','submit'){throw 'Only dual-lane admission can run in-process.'}
    if (($PSBoundParameters.ContainsKey('ScriptReview') -or $PSBoundParameters.ContainsKey('ScriptDependency')) -and
        ($Action -ne 'authorizeExternal' -or !$ScriptReview -or $ScriptDependency.Count -gt 16 -or ($ScriptDependency -match '\|'))) {
        throw 'Use -ScriptReview and up to 16 optional -ScriptDependency paths with authorizeExternal only.'
    }
    if($Action -eq 'wait' -and !$PSBoundParameters.ContainsKey('WaitSeconds')){$WaitSeconds=86400}
    # Route only explicit submissions and previously bound IDs. Old callers
    # keep the native CLI, including its permissions, estimates and recovery.
    $fields='Channel','Load','Network','PeakMiB','Repeat','Portable','RequiresHost','ReuseGroup','EndReuse'
    $newCall=$Action -in 'plan','submit','resumeBackground','checkSandbox','archiveSandbox'
    if($Action -notin 'plan','submit' -and @($fields|Where-Object {$PSBoundParameters.ContainsKey($_)}).Count){
        throw 'Routing parameters require plan or submit.'
    }
    if(!$InstallRoot){$InstallRoot=Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'RdpTestRunner'}
    $background=Join-Path $InstallRoot 'Invoke-BackgroundTest.ps1'
    $lanes=$PSVersionTable.PSVersion -ge [version]'7.6' -and $PSVersionTable.PSVersion.Major -eq 7 -and
        [Environment]::Is64BitProcess -and $InstallRoot -match '\A[A-Za-z]:[\\/]' -and [IO.File]::Exists($background)
    $indexed=$false
    if($lanes -and ($JobId -or $RequestId)){
        $sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $idx="$InstallRoot\state\background\queue\$sid"
        $key=if($JobId){$JobId}else{$RequestId}
        $indexed=[IO.File]::Exists("$idx\pending\$key.json") -or [IO.File]::Exists("$idx\history\$key.json")
        if($indexed -and !$newCall -and $RequestId){throw 'Request ID already bound to another submission. Use status.'}
    }
    if($Until -eq 'tested' -and (!$indexed -or $Action -ne 'wait')){throw 'Use tested only for a queued sandbox wait.'}
    if($newCall -or ($lanes -and $Action -eq 'queue') -or
       ($indexed -and $Action -in 'status','wait','cancel' -and $Until -in 'started','tested','finished')){
        if(!$lanes){throw 'The dual-lane entry requires runner v0.4.0 or later and x64 PowerShell 7.6+.'}
        $allowed=@('Action','InstallRoot','McpInProcess')
        $params=@{Action=$Action;ApprovedOnly=$true}
        if($Action -in 'plan','submit'){
            if(!$Channel -or !$Project -or !$Suite -or !$Snapshot -or ($Action -eq 'submit' -and !$RequestId)){
                throw 'Specify channel, registered project, suite, exact snapshot and a fresh submission ID.'
            }
            if($SessionId -and $Channel -ne 'rdp'){throw 'An external decision requires the RDP channel.'}
            $allowed+=$fields+@('Project','Suite','Snapshot','SessionId','RequestId')
        }elseif($Action -ne 'queue'){
            if(!$JobId -and $Action -ne 'checkSandbox'){throw 'Use the original job ID.'}
            $allowed+='JobId'
            $params.RequestId=$JobId
            if($Action -eq 'resumeBackground'){$params.Action='Resume'}
            if($Action -eq 'wait'){$allowed+=@('Until','WaitSeconds','UserUrgency');$params.WaitSeconds=$WaitSeconds}
            if($Action -eq 'status'){$allowed+=@('Impact','NeededBy','UserUrgency')}
        }
        foreach($key in $PSBoundParameters.Keys){
            if($key -notin $allowed){throw "Unsupported parameter for $Action."}
            if($key -notin 'Action','InstallRoot','JobId','McpInProcess'){$params[$key]=$PSBoundParameters[$key]}
        }
        if($Action -eq 'wait' -and !$WaitSeconds){
            $params.Action='Status'
            $params.Remove('WaitSeconds')
            $params.Remove('Until')
        }
        if(!$McpInProcess -and [Console]::IsOutputRedirected){[Console]::OutputEncoding=[Text.UTF8Encoding]::new($false)}
        $response=& $background @params | ConvertFrom-Json -DateKind String
        if(!$response){throw 'No background receipt.'}
        if($Action -eq 'queue'){
            foreach($row in $response.sandbox.items){Convert-SandboxReceipt $row}
            $response.rdp|Add-Member NoteProperty sandbox $response.sandbox
            $response=$response.rdp
        }else{Convert-SandboxReceipt $response}
        $response|ConvertTo-Json -Depth 12
        # Return the code on the private pipeline. Never exit the stdio host.
        if($McpInProcess){[int]$response.exitCode;return}
        if($response.waitExpired){exit 3}
        if($null -ne $response.exitCode){exit $response.exitCode}
        exit 0
    }
    # Forward a closed argument list. Even a suite allowing the current RDP must use another session.
    $options = @($Action.ToLowerInvariant())
    if ($Action -eq 'prioritize') {
        foreach ($key in $PSBoundParameters.Keys) {
            if ($key -notin 'Action','InstallRoot','JobId') { throw 'Prioritize accepts only an existing job or group ID.' }
        }
        if (!$JobId -or $JobId -ceq ('0'*32)) { throw 'Prioritize requires the original job ID.' }
    }
    if ($Action -in 'preflight','preview','authorizeExternal','submitExternal','compareSuites','stages') {
        if ($PSVersionTable.PSVersion -lt [version]'7.6' -or $PSVersionTable.PSVersion.Major -ne 7 -or ![Environment]::Is64BitProcess) {
            throw 'Use 64-bit PowerShell 7.6 or later in the 7.x series.'
        }
        $keys=@('Action','InstallRoot')
        if ($Action -eq 'preview') {
            $keys+='JobId'
            if (!$JobId -or $JobId -ceq ('0'*32)) { throw 'Provide a job ID.' }
            $options+=$JobId
        } elseif ($Action -eq 'stages') {
            $keys+=@('Stages','BudgetSeconds','RequestId')
            if (!$BudgetSeconds -or !$Stages -or $Stages.Length -gt 4096 -or
                $Stages -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_:@,+-]+\z' -or $Stages.Split(',').Count -notin (2..7)) {
                throw 'Specify 2 to 7 registered stages and a shared budget.'
            }
            $options+=@('--stages',$Stages,'--budget-seconds',"$BudgetSeconds")
        } elseif ($Action -eq 'compareSuites') {
            $keys+=@('Runs','BudgetSeconds','RequestId')
            $entries=$Runs.Split(',')
            if (!$BudgetSeconds -or $entries.Count -notin (2..7)) { throw 'Use 2 to 7 registered runs and a shared budget.' }
            foreach ($item in $entries) {
                if ($item -cnotmatch '\A(?:[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}:){2}[a-f0-9]{64}\z') { throw 'Invalid registered run.' }
            }
            $options+=@('--runs',$Runs,'--budget-seconds',"$BudgetSeconds")
        } else {
            $keys+=@('Project','Suite','SessionId')
            if (!$Project -or !$Suite -or !$SessionId) { throw 'Specify a registered project, suite and dedicated external RDP session.' }
            $options+=@('--project',$Project,'--suite',$Suite,'--session',"$SessionId")
            if ($Action -ne 'preflight') {
                $keys+=@('Snapshot','RequestId')
                if ($Snapshot -cnotmatch '\A[a-f0-9]{64}\z') { throw 'Use the exact snapshot from preflight.' }
                $options+=@('--snapshot',$Snapshot)
            }
            if ($Action -eq 'authorizeExternal') {
                $keys+=@('CleanupPaths','CleanupDescription','ScriptReview','ScriptDependency')
                if ($ScriptReview) { $options+=@('--script-review',$ScriptReview) }
                if ($ScriptDependency) { $options+=@('--script-dependencies',($ScriptDependency -join '|')) }
                if ($CleanupPaths) { $options+=@('--cleanup-paths',$CleanupPaths) }
                if ($CleanupDescription) { $options+=@('--cleanup-description',$CleanupDescription) }
            }
        }
        if ('RequestId' -in $keys) {
            if (!$RequestId -or $RequestId -ceq ('0'*32)) { throw 'Use a nonempty request ID.' }
            $options+=@('--request-id',$RequestId)
        }
        foreach ($key in $PSBoundParameters.Keys) {
            if ($key -notin $keys) { throw "Unsupported parameter for $Action." }
        }
        if (!$InstallRoot) { $InstallRoot=Join-Path $env:LOCALAPPDATA 'RdpTestRunner' }
        $core=Join-Path $InstallRoot 'RdpCore.dll'
        $minimum=if ($Action -eq 'stages') { '0.3.19' } else { '0.3.17' }
        if ($InstallRoot -notmatch '^[A-Za-z]:[\\/]' -or ![IO.File]::Exists("$InstallRoot\runner.json") -or
            ![IO.File]::Exists($core) -or [Reflection.AssemblyName]::GetAssemblyName($core).Version -lt [version]"$minimum.0") {
            throw "Update the runner to v$minimum or later for -Action $Action."
        }
        if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding=[Text.UTF8Encoding]::new($false) }
        & "$InstallRoot\rdp-test.ps1" @options
        exit $LASTEXITCODE
    }
    if ($Snapshot -or $Runs -or $Stages) { throw 'Unexpected submission fields.' }
    $comparison = $PSBoundParameters.ContainsKey('PrebuiltSnapshot') -or $PSBoundParameters.ContainsKey('OnDemandSnapshot')
    if ($Action -eq 'refresh' -and !$Manifest) { throw 'Refresh requires -Manifest and -Suite for an approved project.' }
    if ($Action -in 'group','submitGroup','compare') {
        if ($Action -eq 'submitGroup' -and $comparison) { throw 'SubmitGroup accepts only approved registered suites.' }
        if ($Action -eq 'compare') {
            if ($PSBoundParameters.ContainsKey('Project') -or $PSBoundParameters.ContainsKey('Suites') -or !$comparison) {
                throw 'Compare only accepts a previously authorized FrameRai snapshot pair, budget and request ID.'
            }
            $Project='framerai'
        }
        foreach ($key in $PSBoundParameters.Keys) {
            if ($key -notin 'Action','InstallRoot','Project','Suites','BudgetSeconds','RequestId','PrebuiltSnapshot','OnDemandSnapshot') {
                throw 'Group accepts only -Project, -BudgetSeconds, -RequestId and either -Suites or the two comparison snapshots.'
            }
        }
        if (!$Project -or $Project -match '\A(CON|AUX|PRN|NUL|COM[0-9]|LPT[0-9])\z' -or !$RequestId -or !$BudgetSeconds) {
            throw 'Group requires -Project, -BudgetSeconds and -RequestId.'
        }
        if ($Action -in 'group','submitGroup') { $options += @('--project',$Project) }
        if ($comparison) {
            if ($Project -cne 'framerai' -or $Suites -or $BudgetSeconds -lt 30) {
                throw 'Comparison requires -Project framerai, a budget of 30 to 1800 seconds and no -Suites.'
            }
            foreach ($snapshot in $PrebuiltSnapshot,$OnDemandSnapshot) {
                if ($snapshot -cnotmatch '\A[0-9a-f]{32}\z' -or $snapshot -ceq ('0'*32)) {
                    throw 'Specify both -PrebuiltSnapshot and -OnDemandSnapshot as nonzero IDs (32 lowercase hex digits).'
                }
            }
            if ($PrebuiltSnapshot -ceq $OnDemandSnapshot) { throw 'Comparison requires distinct snapshot IDs.' }
            $options += @('--prebuilt-snapshot',$PrebuiltSnapshot,'--on-demand-snapshot',$OnDemandSnapshot)
        } else {
            if (!$Suites) { throw 'Specify -Suites for registered test groups.' }
            $names=$Suites.Split(',')
            if ($names.Count -lt 2 -or $names.Count -gt 8) { throw 'Group requires 2 to 8 comma-separated entries.' }
            for ($index=0; $index -lt $names.Count; $index++) {
                if ($index -eq 0 -and $names[$index] -ceq '@probe') { continue }
                if ($names[$index] -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z' -or
                    $names[$index] -match '\A(CON|AUX|PRN|NUL|COM[0-9]|LPT[0-9])\z') {
                    throw 'Specify registered suite names. Only the first entry may be @probe.'
                }
            }
            $options += @('--suites',$Suites)
        }
        $options += @('--budget-seconds',"$BudgetSeconds")
    } elseif ($comparison -or $PSBoundParameters.ContainsKey('Suites') -or $PSBoundParameters.ContainsKey('BudgetSeconds')) {
        throw 'Suite groups, comparison snapshots and budgets require -Action group.'
    } elseif ($Action -in 'run','inspect','refresh') {
        if (!$Suite -or [bool]$Project -eq [bool]$Manifest) { throw 'Specify -Suite and exactly one of -Project or -Manifest.' }
        $selector = $Project
        if ($Manifest) {
            $item = Get-Item -LiteralPath $Manifest
            if ($item -isnot [IO.FileInfo] -or $item.Extension -ine '.json') { throw 'Expected a snapshot JSON manifest.' }
            $selector = $item.FullName
        }
        $options += @('--project',$selector,'--suite',$Suite)
    } elseif ($Project -or $Manifest -or $Suite) { throw 'Project and suite options require inspect, refresh or run.' }

    if ($Action -in 'status','observe','view','wait','cancel','stop','review','claim','delivered','resume','allowHandoff','prioritize','prepareLaunch','launch') {
        if ($JobId -cnotmatch '\A[0-9a-f]{32}\z') { throw 'Specify a canonical -JobId.' }
        $options += $JobId
    } elseif ($JobId) { throw 'Job ID requires status, observe, view, wait, cancel, stop, review, claim, delivered, resume, launch, prepareLaunch, prioritize or allowHandoff.' }
    if ($Action -eq 'view' -and $JobId -ceq ('0'*32)) { throw 'View requires a non-empty job ID.' }
    if ($Action -eq 'observe') {
        if ($JobId -ceq ('0'*32)) { throw 'Observe requires a non-empty job ID.' }
        if ($Screenshot) { $options += '--screenshot' }
    } elseif ($PSBoundParameters.ContainsKey('Screenshot')) { throw '-Screenshot requires -Action observe.' }
    if ($Impact -or $NeededBy) {
        if ($Action -notin 'run','probe','resume','status') { throw 'Timing hints require run, probe, resume or status.' }
        if ($Impact) { $options+=@('--impact',$Impact.ToLowerInvariant()) }
        if ($NeededBy) { $options+=@('--needed-by',$NeededBy) }
    }
    if ($UserUrgency) {
        if ($Action -in 'run','probe','resume','status') { $options+=@('--user-urgency',$UserUrgency.ToLowerInvariant()) }
        elseif ($Action -ne 'wait' -or $Until -notin 'started','finished') {
            throw 'User urgency applies to a specific test, not to queue controls or consent.'
        }
    }
    if ($Action -in 'prepareLaunch','launch') {
        if (!$LaunchPaths -or $LaunchPaths.Split('|').Count -gt 2 -or
            ($Action -eq 'launch' -and $LaunchId -cnotmatch '\A[A-F0-9]{64}\z') -or
            ($Action -eq 'prepareLaunch' -and $LaunchId)) {
            throw 'Provide -LaunchPaths and use the exact -LaunchId only after a specific launch choice.'
        }
        $options+=@('--paths',$LaunchPaths)
        if ($Action -eq 'launch') { $options+=@('--launch-id',$LaunchId) }
        if ($ForegroundLast) { $options+='--foreground-last' }
    } elseif ($LaunchPaths -or $LaunchId -or $ForegroundLast) { throw 'Launch options require prepareLaunch or launch.' }
    if ($RetryAfterApprovalTimeout -and ($Action -ne 'review' -or $Choice -cnotin 'showUac','showConsoleUac')) {
        throw 'Only an explicit exit UAC choice can be retried after a pre-execution approval timeout.'
    }
    if ($BatchId -and ($Action -ne 'review' -or $Choice -cnotin 'showUac','showConsoleUac')) { throw '-BatchId requires review and a specific UAC choice.' }
    if ($Action -eq 'delivered') {
        if (!$OfferId -or $OfferId -ceq ('0'*32) -or $OfferId -ceq $JobId -or $Choice) {
            throw 'Delivery needs a job and its current reminder claim, without a decision.'
        }
        $options+=@('--offer',$OfferId)
    } elseif ($Action -eq 'review') {
        if (!$OfferId -or $OfferId -ceq ('0'*32) -or $OfferId -ceq $JobId -or $Choice -cnotin 'keep','showUac','showConsoleUac') {
            throw 'Review requires the original -JobId, the exact -OfferId and an explicit -Choice keep, showUac or showConsoleUac.'
        }
        $options+=@('--offer',$OfferId,'--choice',$Choice)
        if ($BatchId) { $options+=@('--batch',$BatchId) }
        if ($RetryAfterApprovalTimeout) { $options+='--retry-after-approval-timeout' }
    } elseif ($Choice -or $OfferId) { throw 'Exit choices require -Action review.' }
    if ($Action -ne 'wait' -and $PSBoundParameters.ContainsKey('Until')) { throw '-Until requires -Action wait.' }
    if ($PSBoundParameters.ContainsKey('RequestId')) {
        if ($Action -notin 'probe','run','group','submitGroup','compare' -or $RequestId -cnotmatch '\A[0-9a-f]{32}\z' -or $RequestId -ceq [guid]::Empty.ToString('N')) {
            throw '-RequestId requires a canonical non-empty GUID without dashes for probe, run or group.'
        }
        $options += @('--request-id',$RequestId)
    }
    if ($Mode) {
        if ($Action -ne 'run') { throw '-Mode is only valid with -Action run.' }
        if ($ExistingOnly -and $Mode -eq 'interactive') {
            throw 'Do not combine -Mode interactive with -ExistingOnly. Use -Mode interactive -SessionId <ID> for a dedicated visible RDP, or -Mode interactive alone to wait for the operator.'
        }
        if ($ExistingOnly) { throw 'Use -ExistingOnly without -Mode to select an existing dedicated RDP.' }
        if ($SessionId -and $Mode -ne 'interactive') { throw 'Use -Mode interactive with -SessionId, or omit -SessionId.' }
        $options += @('--mode',$Mode.ToLowerInvariant())
    }
    if ($RequireAutoApproval) {
        if ($Action -ne 'run' -or $ExistingOnly -or $SessionId -or ($Mode -and $Mode -ne 'auto')) {
            throw '-RequireAutoApproval is only valid for automatic managed runs. Omit -SessionId and -ExistingOnly.'
        }
        $options += @('--approval','auto')
    }
    if ($Action -eq 'resume' -and (!$SessionId -or $ExistingOnly)) { throw 'Resume requires a specific dedicated -SessionId.' }
    if ($PSBoundParameters.ContainsKey('HighLoadApps')) {
        if (!$SessionId -or ($Action -ne 'resume' -and ($Action -ne 'run' -or $Mode -ne 'interactive'))) {
            throw '-HighLoadApps requires a visible dedicated interactive session.'
        }
        $options += @('--high-load-apps',$HighLoadApps)
    }
    if ($PSBoundParameters.ContainsKey('CleanupPaths')) {
        if (!$SessionId -or ($Action -ne 'resume' -and ($Action -ne 'run' -or $Mode -ne 'interactive')) -or
            $PromptForCleanup -or $PSBoundParameters.ContainsKey('ConfirmCleanup') -or
            [string]::IsNullOrWhiteSpace($CleanupDescription)) {
            throw 'Use -CleanupPaths with a dedicated interactive session and -CleanupDescription only.'
        }
        $options += @('--cleanup','paths','--cleanup-paths',$CleanupPaths,'--cleanup-description',$CleanupDescription)
    } elseif ($PSBoundParameters.ContainsKey('ConfirmCleanup') -or $PSBoundParameters.ContainsKey('CleanupDescription')) {
        if (!$SessionId -or ($Action -ne 'resume' -and ($Action -ne 'run' -or $Mode -ne 'interactive')) -or
            $PromptForCleanup -or $ConfirmCleanup -cnotmatch '\A[A-Za-z0-9][A-Za-z0-9_-]{0,62}\.exe\z' -or
            [string]::IsNullOrWhiteSpace($CleanupDescription)) {
            throw 'Use -ConfirmCleanup <registered.exe> -CleanupDescription <purpose> with a dedicated interactive -SessionId, without -PromptForCleanup.'
        }
        $options += @('--cleanup','confirm','--cleanup-app',$ConfirmCleanup,'--cleanup-description',$CleanupDescription)
    }
    if ($TrackDelivery) {
        if (!$CleanupPaths -and !$ConfirmCleanup) { throw '-TrackDelivery requires -CleanupPaths or -ConfirmCleanup.' }
        $options += @('--delivery','tracked')
    }
    if ($PSBoundParameters.ContainsKey('CleanupGraceSeconds')) {
        if (!$CleanupPaths -and !$ConfirmCleanup) { throw '-CleanupGraceSeconds requires -CleanupPaths or -ConfirmCleanup.' }
        $options += @('--cleanup-grace',"$CleanupGraceSeconds")
    }
    if ($PromptForCleanup) {
        if (!$SessionId -or ($Action -ne 'resume' -and ($Action -ne 'run' -or $Mode -ne 'interactive'))) {
            throw '-PromptForCleanup requires a visible -SessionId with -Action run -Mode interactive or -Action resume.'
        }
        $options += @('--cleanup','prompt')
    }
    if ($Action -in 'probe','run','resume') {
        if ($SessionId) {
            if ($SessionId -eq [Diagnostics.Process]::GetCurrentProcess().SessionId) {
                throw 'A separate RDP session is required. Refusing the calling desktop.'
            }
            $options += @('--session',"$SessionId")
        }
        if ($ExistingOnly) { $options += @('--desktop','existing') }
        elseif (!$SessionId -and !$Mode) { $options += @('--desktop','managed') }
        $options += @('--wait',"$WaitSeconds")
    } elseif ($Action -eq 'recover') {
        if (!$PSBoundParameters.ContainsKey('WaitSeconds')) { $WaitSeconds = 7200 }
        if ($ExistingOnly -or $PSBoundParameters.ContainsKey('SessionId') -or $WaitSeconds -gt 7200) {
            throw 'Recover accepts only a local wait of 0 to 7200 seconds, without a desktop selection.'
        }
        $options += @('--wait',"$WaitSeconds")
    } elseif ($Action -eq 'wait') {
        if ($ExistingOnly -or $SessionId) { throw 'Wait does not select a desktop.' }
    } elseif ($ExistingOnly -or $SessionId -or $PSBoundParameters.ContainsKey('WaitSeconds')) { throw 'Session and wait options require probe, run, resume or wait.' }

    if (!$InstallRoot) { $InstallRoot = Join-Path $env:LOCALAPPDATA 'RdpTestRunner' }
    if ($Action -eq 'sessions' -and (Test-Path -LiteralPath "$PSScriptRoot\runner\rdp-test.ps1")) {
        # The portable kit can check WTS before an operator provisions a worker.
        $InstallRoot = Join-Path $PSScriptRoot 'runner'
    } elseif ($InstallRoot -notmatch '^[A-Za-z]:[\\/]' -or ![IO.File]::Exists((Join-Path $InstallRoot 'runner.json'))) {
        throw 'No configured local runner. Check -InstallRoot or RDP_TEST_RUNNER_HOME and references/setup.md.'
    }
    if ($Action -in 'observe','view','group','submitGroup','compare') {
        $core = Join-Path $InstallRoot 'RdpCore.dll'
        $minimum=if ($Action -eq 'submitGroup') { '0.3.16' } elseif ($Action -eq 'compare') { '0.3.14' } elseif ($comparison) { '0.3.13' } elseif ($Action -eq 'observe') { '0.3.11' } else { '0.3.12' }
        if (![IO.File]::Exists($core) -or [Reflection.AssemblyName]::GetAssemblyName($core).Version -lt [version]"$minimum.0") {
            throw "Update the runner to v$minimum or later for -Action $Action."
        }
    }
    # Hidden pwsh may default to an OEM code page. Window titles and exit
    # receipts can contain localized names, even when no image is requested.
    if ($Action -in 'sessions','observe','view','group','submitGroup','compare','status','wait' -and $PSEdition -eq 'Core') {
        if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false) }
    }
    # Never direct a chat-only workflow at an installation with a desktop preview.
    if ($LaunchPaths -or $HighLoadApps -or $Action -in 'pause','resumeQueue','allowHandoff','resources' -or $CleanupPaths -or $ConfirmCleanup -or $PromptForCleanup -or $Action -in 'review','claim','recover','delivered' -or $Until -eq 'reminder') {
        $helper=Join-Path $InstallRoot 'RdpCleanup.exe'
        if (($TrackDelivery -or $Action -eq 'claim') -and
            (![IO.File]::Exists($helper) -or [Reflection.AssemblyName]::GetAssemblyName($helper).Version -lt [version]'0.3.7.0')) {
            throw 'Update the runner to v0.3.7 or later for tracked exit questions.'
        }
        if ($RetryAfterApprovalTimeout -and (![IO.File]::Exists($helper) -or [Reflection.AssemblyName]::GetAssemblyName($helper).Version -lt [version]'0.3.5.0')) {
            throw 'Update the runner to v0.3.5 or later for guarded exit retry.'
        }
        if ($ForegroundLast -and (![IO.File]::Exists($helper) -or [Reflection.AssemblyName]::GetAssemblyName($helper).Version -lt [version]'0.2.21.0')) {
            throw 'Update the runner to v0.2.21 or later for foreground verification.'
        }
        if (![IO.File]::Exists($helper) -or [Reflection.AssemblyName]::GetAssemblyName($helper).Version -lt [version]'0.2.20.0') {
            throw 'Update the runner to v0.2.20 or later for console launch, handoff protection and exit review.'
        }
    }
    $cli = Join-Path $InstallRoot 'rdp-test.ps1'
    if ($Action -eq 'wait' -and $Until -eq 'reminder') {
        & $cli remind $JobId --wait "$WaitSeconds"
        exit $LASTEXITCODE
    }
    if ($Action -eq 'wait') { Wait-RdpReceipt }
    else {
        & $cli @options
        exit $LASTEXITCODE
    }
} catch {
    if($McpInProcess){throw}
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
