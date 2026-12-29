# Permissions and operator consent

[Home](../README.en.md) · [Usage](usage.en.md) · [中文](security.md)

Use the [installation variables](usage.en.md) and a trusted, silent test snapshot. Desktop isolation does not separate file permissions, GPU use or audio devices. A console UAC prompt interrupts input and requires a fresh, explicit choice.

## Opt in to unattended tests

Inspect and review the registered snapshot, including all code and dependencies. The operator may choose one grant per account, project and named suite. Unattended runs require a same-account managed desktop, fixed arguments and a noninteractive, standard-user suite. Direct EXEs need an embedded `asInvoker` manifest without UIAccess. PowerShell scripts require a [separate review](#review-a-powershell-script) for each exact snapshot.

- **Snapshot** is the default. Any re-registration invalidates the grant, including an identical replacement.
- **Project** accepts a rebuilt test EXE at one reviewed path. It pins the local source root, build definition, suite and all other snapshot files. Grant this only when you trust future code on this machine. Path and hash checks cannot establish who built the executable. A limited process can still access user files.

~~~powershell
$reviewed = '<reviewed 64-character snapshot SHA-256>'
$policy = Join-Path $runner 'Set-AutoApproval.ps1'
# Choose one scope. Example for a trusted project
& $policy -Action Grant -Project $project -Suite $suite -Snapshot $reviewed -Scope Project -ProjectRoot $root -BuildEntry 'CMakeLists.txt' -BuildOutput 'build\gui-test.exe'
# For snapshot approval, omit the last four options starting with -Scope.
~~~

Rebuild outside the runner and package under the project root. Use `-Action refresh -Manifest $manifest -Suite $suite` for a project grant. Refresh updates the registered snapshot after verification and grants no permissions to other suites. Unchanged snapshots keep their original registration. A failed refresh must stop the run. Check the project, suite, snapshot, scope and same grant ID with `inspect -Manifest` before probing. For a fresh build submit with `-Manifest` and `-RequireAutoApproval`. For an existing registered version you can use `-Project`.

Use `& $policy -Action Status -Project $project -Suite $suite` to see the original snapshot ID. Use `Pause`, `Resume` or `Revoke` with the same parameters plus `-Snapshot $reviewed`. Pause and resume invalidate queued approvals.

For unattended runs require `-RequireAutoApproval` or CLI `--approval auto`. Check `autoApproved=true` and compare `approvalId` to the inspected `autoApproval.grantId`. The worker rechecks the grant before each child. An `approvalRequired` response stops the workflow. Never retry by dropping the guard. Revocation blocks future launches. Cancel a running task separately. Ordinary one-off invocations remain available when specifically authorized. These controls do not change UAC, Codex permissions or file access.

### Review a PowerShell script

Use the machine-wide installation of 64-bit PowerShell 7.6+ (7.x) as a standard user. Set the [installation variables](usage.en.md), registered project and suite names, and verified snapshot. Scripts declaring `#requires -RunAsAdministrator` are ineligible. Project grants never apply to scripts.

~~~powershell
$policy = Join-Path $runner 'Set-AutoApproval.ps1'
$reviewed = '<verified 64-character lowercase snapshot SHA-256>'
$scope = @{ Project=$project; Suite=$suite; Snapshot=$reviewed }
# For external dependencies, list 1 to 16 absolute local file paths
# $scope.ScriptDependency = @('C:\Tools\TestHost.exe')
$r = & $policy -Action ReviewScript @scope | ConvertFrom-Json
$r
~~~

`ReviewScript` returns `approved=false` and a 64-character lowercase `reviewHash`. Inspect the registered copy, everything it invokes, its inputs and its actual dependencies. Scripts can read and modify user files. Hashes cannot determine whether code is safe or cover the entire system runtime and environment. If the review is incomplete, stop.

**One run on external RDP**. After the user confirms the invocation, snapshot and dedicated session, run `& $entry -Action authorizeExternal @scope -SessionId $sessionId -RequestId $id -ScriptReview $r.reviewHash`. Preview and submit that ID using the [MCP instructions](mcp.en.md). Stop here. This one-use decision leaves `autoApproval.approved` unchanged.

**Unattended managed RDP**. Only after separate, explicit consent for unattended runs, grant access locally with the original parameters and dependency list. MCP cannot issue or renew grants.

~~~powershell
& $policy -Action Grant @scope -ScriptReview $r.reviewHash
~~~

Use `inspect` to check `autoApproval.approved=true` and `autoApproval.scope=scriptSnapshot`. An unapproved ordinary script still reports `unverifiedPermissions`. Re-registration or changes to the snapshot, fixed arguments, working directory, manifest environment, interpreter path, version, hash or listed files invalidate the match. Review new versions separately. Use `Pause`, `Resume` or `Revoke` with the original project, suite and snapshot.

For [cross-project comparisons](mcp.en.md#cross-project-comparisons), `rdp_compare(runs, budgetSeconds, requestId)` checks each run independently. A grant for one project cannot cover another.

## Check permissions and request operator assistance

Use `-Mode interactive -SessionId $session` for a designated visible session. Omit the session ID to wait for an operator. Never combine `-Mode interactive` and `-ExistingOnly`.

Use `& $entry -Action inspect -Project $project -Suite $suite` before probing. It validates the registered snapshot and reads the embedded EXE manifest without connecting. Use the optional suite booleans `requiresAdministrator` and `requiresInteraction` for additional requirements. Scripts, child processes and compatibility settings may impose requirements that static inspection cannot detect.

- `auto` selects a managed desktop only. This is the default.
- `interactive` requires an external RDP session specifically designated by the user. Without a session ID, the runner records a pending request. For a manual preparation step use `-Action run -Mode assisted` with the project and suite. Both routes can return `waitingForUser` with CLI exit 4, a null job exit code and a reusable job ID. The request holds no desktop, process or task slot.
- `unsupported` means elevation is required. A run records `environmentFailed/elevationRequired` before dispatch. A visible RDP session cannot elevate the worker. Separate privileged setup from limited tests.

After the operator confirms readiness, use `-Action probe -SessionId $session -WaitSeconds 30`. Verify the external session, then call `-Action resume -JobId $id -SessionId $session -WaitSeconds 120` from the original session. Resume rechecks the snapshot and dispatches the original arguments only once. The CLI also accepts `inspect`, `run --mode auto|interactive|assisted` and `resume ID --session N`. Do not combine `--mode` and `--desktop`.

When `dispatched=false`, use the returned JSON and `status` instead of looking for worker files. Check `stage` and `reason`. A native launch error (`nativeErrorCode`, e.g. 740 for elevation) is separate from the test's own `processExitCode`. Loss of access to the input desktop alone cannot identify a UAC prompt.

## Confirm startup and exit on the console

For a dedicated, visible RDP under the same account, start a trusted, **limited** interactive observer first. Declare all intended apps with `-HighLoadApps` or the suite's `highLoadApps`. Verify their full paths, hashes, signatures and dependencies. No application arguments, installers, scripts or interpreters. The suite must have no registered cleanup target.

From v0.3.15, register all expected apps with `-CleanupPaths` and select one or two of those paths in their original order for `-LaunchPaths`. If A opens B, submit `-CleanupPaths "$a|$b"` and set `$paths = $a` for the two steps below. The preview lists A in `targets` and B in `cleanupOnly`. The helper can only start A. Exit requires separate consent and a verified new instance of each listed app. Parentage alone grants no rights.

1. After a successful probe and a running observer, use `-Action prepareLaunch -JobId $id -LaunchPaths $paths`. Inspect the session and targets. The preview expires after five minutes and does not request elevation.
2. Only after a specific request for a console prompt, run `-Action launch -JobId $id -LaunchPaths $paths -LaunchId $preview.launchId`. Review the locally compiled, unsigned `RdpLaunch.exe` in Windows within 60 seconds. Choosing Yes permits the listed apps to run as administrator in the RDP session. The helper uses an admin-only on-demand task with no triggers, verifies its removal before starting any apps, then exits. There is no privileged service.
3. Check `status` for the launch receipt and actual instances. The helper waits up to eight seconds for the first window in a pair. A refusal, timeout or partial launch consumes this attempt. Windows can decline to activate a window. Verify foreground state independently if the test depends on it.
4. Exit requires a separate choice for the observed instances. For this run only, choose `showConsoleUac` to review `RdpCleanup.exe` on the console. Both prompts interrupt work. Individual apps may require additional interaction or prompts.

To request foreground activation, put the intended program last and pass `-ForegroundLast` to **both** `prepareLaunch` and `launch`. Check `foregroundLast=true` before asking for consent. The launcher may briefly show its own status window in the dedicated RDP. It only targets the new instance, checks ownership and verifies foreground over four consecutive samples. `launch.foreground` reports `activated` or `alreadyForeground` on success. If `launch.state` is `foregroundUnconfirmed`, inspect the existing processes and use the original job ID for cleanup. Never repeat the launch as a focus retry.

## Review external apps and request an exit

### One confirmation for test applications

Use a trusted suite with `requiresInteraction=true` in a visible, dedicated RDP session under the same account. The test entry runs with ordinary privileges. The operator handles any startup UAC separately.

**Per-run list.** For a suite without a registered cleanup target, supply `-CleanupPaths` on an interactive run or resume. Use a verified session ID and an array of absolute EXE paths from trusted configuration. Describe their actual purpose.

~~~powershell
$key = [guid]::NewGuid().ToString('N')
& $entry -Action run -Mode interactive -SessionId $session -Project $project -Suite $suite -RequestId $key -CleanupPaths ($paths -join '|') -CleanupDescription 'Two test windows for this run'
~~~

List 1–16 local EXEs with distinct filenames on a fixed drive. The runner records full paths and SHA-256 hashes for this job. Listing a path neither launches an app nor grants permission to end it. Only new, still-visible instances from this run are eligible. You cannot add paths or PIDs after the test. Missing, conflicting or ambiguous targets require manual review.

**Registered target.** You can still add `-CleanupSuite observe -CleanupApp TestWindow.exe` to `Register-Project.ps1` for a test-only EXE beside the original manifest. Check `cleanupTarget` with `inspect`. Use `-ConfirmCleanup TestWindow.exe -CleanupDescription 'Settings dialog test window'` instead of a per-run list. A project refresh never grants this permission.

**Keep the original result.** A passing suite, a normal positive failure code or a missing declared artifact can leave a review pending. Parse the JSON even when `testFailed` returns a nonzero code. Cleanup preserves the test result. Cancellation, timeout, interruption and environment failures do not qualify.

**Queue handoff.** When a test offers an exit choice and no pause or application hold applies, the runner holds its place for 60 seconds by default. Keeping the apps releases the slot immediately. Choosing to exit lets the review use the same slot. Silence releases the slot at the deadline. Check `awaitingExitChoice` and `handoffUntil` with `queue`. Pass `-CleanupGraceSeconds` (0–300) when submitting or resuming either cleanup mode above. Zero allows immediate handoff. Ordinary tests and idle reminders skip this wait.

Add `-TrackDelivery` to an interactive run or resume with `-CleanupPaths` or `-ConfirmCleanup` to make the first question recoverable. When `initialPending=true`, use `& $entry -Action claim -JobId $id` and follow the delivery steps below. For older runs only ask on a fresh `reviewPending=true` result. Codex lists the session, each filename and PID, the purpose and the risk of losing unsaved work. The RDP has no preview or countdown. Ignoring the question or choosing to keep the app leaves it running without requesting UAC. The choice expires after five minutes.

Only an explicit choice to see Windows UAC now should trigger `-Action review -JobId $id -OfferId $offer -Choice showUac`. If the desktop is busy, no consent request is queued. The runner records a pending reminder. The CLI cannot authenticate chat replies. Only use it in a trusted local environment. Windows consent for `RdpCleanup.exe` still requires the operator. Approval permits forced exit of the listed instances after rechecking the job, account, logon, path, hashes and process instance. Unsaved work may be lost. Authorization expires after 60 seconds. Choose **No** if the Windows prompt is still visible. Never retry. Startup UAC remains separate. Use manual review for ambiguous apps.

**One-time local console confirmation.** The default `-Choice showUac` asks on the visible test RDP. Only if the operator explicitly selects a prompt on the work desktop for this exact offer, substitute `-Choice showConsoleUac`. Keep the same batch ID if present. This interrupts local input. It requires the original active console login, the same user and the live test RDP. Verify `RdpCleanup.exe` in Windows. The test session rechecks the actual windows after consent. Only the fixed test instances are eligible for termination. Unsaved changes can be lost. No preference is saved or retried on a different desktop. Check `exitReview.consentDesktop` and `uacRequested` in the receipt.

### If no UAC prompt appears

Check `exitReview` with the original job ID. A state of `requested` means the review job was submitted. The helper records an attempt to call Windows with `uacRequested=true`. Only the operator can confirm the prompt was visible.

The worker checks that the choice was recorded within the five-minute offer window. Dispatch, startup and validation share one 60-second budget starting at that choice. A late worker claim reports `dispatchTimeout`. Running out of time after the claim reports `preparationTimeout`. Both leave the apps running. A file read can finish later. The separate 60-second authorization starts just before the helper launches. Never replay the choice.

Use `choiceToRequestMs` and `requestToClaimMs` to split `dispatchMs` into request preparation and the wait for a worker. The latter includes scheduling and process startup. Check `snapshotMs`, `targetMs`, `preparationMs` and `helperCheckMs` for later stages when available.

### Multiple instances in one test

One interactive test can offer a single Windows confirmation for 2–16 verified instances of a registered target or different applications on the same per-run list. List all PIDs from `exitReview.instances`, explain the risk and offer to keep all, end the listed set or select manually. Only an explicit choice for the whole set permits adding `-BatchId $job.exitReview.batchId` to the show request. No caller-supplied PID or cross-job list is accepted. The helper validates and pins every instance before acting. Critical-process safeguards and the 60-second limit apply to each handle. Check each result in `exitReview.instances` and `cleanup.apps`. A partial exit cannot be rolled back. Do not retry. Use manual selection for larger or ambiguous sets, or to end only some instances.

### One idle reminder

If the first explicit show request returns code 4, `busy` and `reminderPending=true`, use `& $entry -Action wait -JobId $id -Until reminder` in the original chat. The listener occupies no queue slot. It watches for up to two hours and checks the original instance after three quiet seconds. A winning listener receives `reminderClaimed=true` and `reminderClaim`. Confirm the application and session again, then follow the delivery steps below. Silence, keeping the app, a second conflict or an ambiguous instance ends the flow without UAC.

### Recovery across chats

On first use in a new chat the Skill calls `& $entry -Action recover` once in the background. No job ID is needed. Recovery considers undelivered first questions on tracked jobs and eligible follow-ups across projects in the same installation, account and Windows dispatcher session. An active listener retains ownership. Windows releases its lock when the process exits. The next invocation can take over within the original two hours. No service, new chat or queue slot is required.

A tracked job can have one new question if the first request was busy or timed out before Windows was contacted. The latter requires `reminderPending=true` and `reminderKind=preWindowsTimeout`. Check `reminderTarget` against the original instances. A false `uacRequested` alone is insufficient. The earlier worker must have finished and released its lock, with consistent records and no evidence of a helper launch. A refusal, ambiguous result or manual release ends recovery. The old choice is never reused.

A completed job holding the queue for its own remaining apps can receive its own follow-up after three quiet seconds. The worker and shared lock must be free. This does not resume a paused queue or delay other jobs beyond the existing hold.

Only process `items` returned with `reminderClaimed=true`. A claim expires after 60 seconds or at the original two-hour deadline. Check each original job and the complete instance list. Ask once while the claim is valid, with a separate choice per job. Immediately after the host accepts the question, run `& $entry -Action delivered -JobId $item.id -OfferId $item.offerId` for each item actually included. Verify the matching delivery receipt before handling a fresh explicit reply. The choice lasts five minutes from delivery. Delivery never requests UAC.

If the conversation stops before delivery, a later invocation can take over after the claim expires. Old claim IDs stop working. Once delivery is recorded the question will not repeat. If the host accepted the question but the client crashed before recording it, a duplicate remains possible. Use `-WaitSeconds 0` for a read-only count when asynchronous questions are unavailable.

Status lookups never send a reminder. Once Windows consent is open, subsequent tests still wait for a safe desktop handoff.

### Manual review

The worker records root process identity, start and exit times, exit codes and termination requests in `activity.json`. A control exit code alone cannot identify who closed a window. For an `interactive` test running in a dedicated external RDP, the worker also samples newly visible processes outside its job. Short-lived, pre-existing or headless apps may be absent. An observation alone does not establish ownership.

Ordinary windows outside the handoff rules do not hold the queue. After an expired or declined request the runner waits up to 90 additional seconds for its own helper to exit and the same desktop to recover. Check `exitReview.handoff` and `handoffWaitMs`. Look up the original ID with `-Action status -JobId $id` to check `cleanup.apps`. Later observations preserve the original result. The first observed disappearance can be later than the actual exit.

The legacy `-PromptForCleanup` and `--cleanup prompt` options only record manual review status. They no longer display any notice.

1. Use trusted local builds and installation directories. In the **same-account dedicated RDP**, double-click `RdpCleanup.exe` and confirm UAC if candidates are found. The window lists apps from running jobs and surviving instances from earlier jobs in the current Windows logon. No job ID is needed in the UI. Refresh after handoff. Verify each project, suite, PID and full path before selecting an app. All boxes start unchecked.
2. Grant only the selected instances. Forced termination can discard unsaved work. The window holds one permit per selected instance for up to ten minutes. Closing it revokes the permits. Replacements and unselected children receive no authority. The tool rejects critical and protected processes, system paths, other accounts, the shell and other sensitive components. Other local applications running as the same user may also request an active permit.
3. From the original limited session, use `& $entry -Action stop -JobId $id`, then check `status`. Exit code 4 indicates a remaining app, an observation error or an unconfirmed request. `acknowledged` means the review window confirmed termination. A successful cleanup is independent of the test result. Use `cancel` for the worker's own job tree.

Windows may deny the limited dispatcher's cross-session process query. The status then keeps `state=unknown`. A separate `approved=true` indicates a live permit for the original job, session, PID and creation time. The review window verifies the pinned process again. After an acknowledgement, recheck status for the observed exit. Never repeat the stop request on the basis of an unknown state.
## Exit delivery

Submit the explicit exit choice first, as a standalone command. Report a blocked command or failed delivery in chat right away. The original job's `status` exposes `exitDelivery`. The runner cannot inspect Codex approval. `notReceived` means only that no local receipt is available. `received` records a claim, `preparing` indicates dispatch, and `windowsRequested` records an attempt to call Windows. None proves a visible prompt. Check `reason`, `notify` and the remaining instances.

Only if the platform explicitly confirms a pre-execution approval timeout, says the command never ran and permits another attempt, check the same live offer and the complete target list. With `notReceived` and the original choice still valid, append `-RetryAfterApprovalTimeout` to that same review command once. Keep the same permissions, desktop, offer and batch. `codexApproval=timeoutReported` is the caller's report. An existing claim, dispatch or worker trace blocks replay. Never retry a refusal, Windows timeout, ambiguous result or missing legacy field.
