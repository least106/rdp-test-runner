# rdp-test-runner

[简体中文](README.md) · [Download the Skill](https://github.com/least106/rdp-test-runner/releases/latest/download/rdp-test-runner.zip) · [SHA-256](https://github.com/least106/rdp-test-runner/releases/latest/download/rdp-test-runner.zip.sha256) · [MIT](LICENSE)

Run Windows GUI tests in another active RDP session **on the same machine**. Keep using your work desktop while tests move the pointer, activate windows and capture screenshots in the test session. Submit a named suite from Codex or PowerShell, then inspect its result and artifacts by job ID.

> Use $rdp-test-runner to run this project's smoke suite in a separate RDP session and report the job ID and result.

## Requirements

Use [PowerShell 7.6 or later in the 7.x series](https://learn.microsoft.com/en-us/powershell/scripting/install/install-powershell-on-windows) for Windows. Install the 64-bit version for all users in `%ProgramFiles%\PowerShell\7`. Windows PowerShell 5.1 is optional. The Windows .NET Framework compiler builds the local helpers without an SDK or package download.

The windowless worker prefers that machine-wide `pwsh.exe` and falls back to the system Windows PowerShell executable only when a compatible machine-wide 7.x installation is absent. A failed job is never retried under another shell. Script suites and the drawing probe run in the worker edition. The queue coordinator follows the submitting shell. Read `workerEdition` and `workerPowerShell` in `started.json` or `result.json` to verify the worker. Updating files preserves existing direct Windows PowerShell task actions. Use the `-WorkerHost Windowless` migration below to switch one explicitly.

**v0.2.21** can create an isolated desktop on demand from the local console. Use the built-in RDP ActiveX control, an enabled [Windows child session feature](https://learn.microsoft.com/en-us/windows/win32/termserv/child-sessions) and the same Windows account for the caller and the limited, on-demand worker. No service is installed. You can also supply an existing, unlocked test RDP.

Only register trusted test programs. Sessions separate desktop input. Accounts can still share files and audio hardware, so configure silent playback in the suite and use different accounts for different trust levels.

## Install the portable Skill

Download the ZIP and checksum linked above. Open PowerShell in the download directory. For a new installation, run the entire block. For an existing installation, run only the first three lines to verify the download, then [upgrade to v0.2.21](#upgrade-to-v0221).

~~~powershell
$zip = Join-Path $PWD 'rdp-test-runner.zip'
$expected = ((Get-Content -LiteralPath "$zip.sha256" -Raw).Trim() -split '\s+')[0]
if ((Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash -ine $expected) { throw 'Checksum mismatch' }

$codex = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
$skills = Join-Path $codex 'skills'
$kit = Join-Path $skills 'rdp-test-runner'
if (Test-Path -LiteralPath $kit) { throw 'Check the existing installation before updating' }
Expand-Archive -LiteralPath $zip -DestinationPath $skills
$entry = Join-Path $kit 'scripts\Invoke-RdpTest.ps1'
& $entry -Action sessions
~~~

From a source checkout, you can instead use `$kit = .\Install-Skill.ps1`. This bundles the deployment scripts as well as the Skill. An empty session list is fine when automatic creation is available. The Skill refuses the calling desktop, the console and session 0.

### Upgrade to v0.2.21

For stock v0.1.0 or v0.2.0 through v0.2.20, wait for all jobs to finish and the managed desktop to close. Close any cleanup window and back up local settings. Extract the verified ZIP to a fresh directory. Open PowerShell inside the extracted `rdp-test-runner` folder. Set `$runner` to your existing worker directory if you used a custom path.

~~~powershell
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
& .\scripts\runner\Update-Runner.ps1 -InstallRoot $runner
if (!$?) { throw 'Runner upgrade failed' }
foreach ($name in 'RdpDesktop.exe','RdpCleanup.exe') {
    $version = [Reflection.AssemblyName]::GetAssemblyName((Join-Path $runner $name)).Version
    if ($version -ne [version]'0.2.21.0') { throw "Unexpected version of $name" }
}
~~~

After both version checks pass, move the old Skill outside the skills directory. Put the extracted `rdp-test-runner` folder in its place and open a new chat. The default upgrade keeps your scheduled task, registrations, approvals and results. Skip provisioning on machines with a working installation. Update both the worker and the Skill to use foreground handoff.

## Provision a worker once per machine

The example assumes one account with two interactive sessions. You need permission to register an on-demand task and create a fresh directory under a trusted NTFS parent. Reuse an existing worker if available.

~~~powershell
$entry = Join-Path $kit 'scripts\Invoke-RdpTest.ps1'
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
& "$kit\scripts\runner\Install-Runner.ps1" -InstallRoot $runner -TaskName RdpTestRunner-Local -TargetUser $user -Submitter $user
& $entry -Action desktop
& $entry -Action probe -WaitSeconds 30
& $entry -Action projects
~~~

Expect `passed` and exit code 0 for the probe. A new project list is empty. If several eligible sessions match, specify `-SessionId` using the current listing. For a custom worker path, set `RDP_TEST_RUNNER_HOME` or supply `-InstallRoot`.

### Automatic desktops

- `-Action desktop` reports the child session feature, ownership and startup prerequisites. It never opens a connection. Windows allows one connected child session. The runner leaves system policy and Remote Desktop settings alone.
- By default, `probe` and `run` only reuse a desktop managed by this runner or create a new 1920 × 1080 local child when eligible. An external RDP may be in active use. Supply `-SessionId` or `-ExistingOnly` only for a confirmed, dedicated test session.
- Before a new login, the runner compares console processes to visible interactive logon task actions outside the Microsoft folder and checks for Wallpaper Engine in the current user's Run key. An IgnoreNew task is exempt only while the scheduler reports a live running instance. Other matches appear under `logonConflicts` and block creation. Name matches can give false positives. Services, group tasks, indirect launches and changes after the check may be missed. Ordinary testing never changes startup settings.
- Optional local setup for machines running both FanControl and Wallpaper Engine is documented in [setup](skills/rdp-test-runner/references/setup.md#可选的启动配置). Run `Set-ConsoleStartup.ps1 -Action Preview` first. Back up with `-Action Backup`. Only the operator can use `-Action Apply` as the same administrator. It preserves the original fan action and 30-second delay and moves the wallpaper Run value to a limited task. Both use a console sign-in event filter for LOCAL or its Simplified Chinese equivalent. Manual RDP also skips them. Verify both at the next physical login. Use `Restore-ConsoleStartup.cmd` to undo the change before uninstalling.
- Installation builds a small local .NET Framework viewer on a non-input Win32 desktop. `desktop` reports its `viewerPid` and `shell`. Windows may ignore the per-connection start program. With `system`, Explorer and its startup apps may still run. Even with `minimal`, scheduled logon tasks can fire. Test programs run in a separate RDP session.
- After the last job, a managed child logs off after about 60 seconds of inactivity. Use `-Action release` for early cleanup. Keep unsaved work out of that desktop. Existing external sessions are left connected. Their clients control pointer synchronization.
- If single sign-on fails with error 2055 or login times out, check the local policy. If permitted, use **Control Panel → Credential Manager → Windows Credentials → Add a generic credential**. Enter `rdp-test-runner/localhost` as the address, the exact output of `whoami` as the username, and the Windows account password in that local dialog. A PIN will not work. The local child viewer uses this optional entry only for the current account. Other software running as the same user may read a generic credential. Delete the entry in Credential Manager to revoke it. Never put secrets into chats, command lines, manifests or logs.

Each worker serializes access to the test desktop across installations. To coordinate with another tool using exclusive file locking, pass its existing local `.lock` file to `-SharedLockFile` during installation. The worker opens it read-only and exclusively for the job. A missing or inaccessible file blocks execution.

### Run the worker without a console

New installations use `RdpDesktop.exe --worker` to launch PowerShell without allocating a console. Application windows remain visible on the test desktop. Older installations detach the worker from its own console after validation, so a terminal may still flash.

To switch an existing installation, wait for the queue and managed desktop to finish, close the exit review window and back up the scheduled task definition and permissions. An authorized operator can run the command below from the new kit. Restoring the original action with `-WorkerHost Legacy` requires Windows PowerShell 5.1. Check the next probe for `workerConsole=none`. A value of `detached` indicates an existing console.

~~~powershell
& "$kit\scripts\runner\Update-Runner.ps1" -InstallRoot $runner -WorkerHost Windowless
~~~

## Try the sample

The [Win32 sample](projects/desktop-sample/desktop-tests.json) needs a source checkout, Visual C++ Build Tools and the Windows SDK. Run this in the repository root after provisioning the worker.

~~~powershell
$dest = Join-Path $PWD ('.deps\sample-' + [guid]::NewGuid().ToString('N'))
$manifest = .\projects\desktop-sample\New-Snapshot.ps1 -Destination $dest
& "$runner\Register-Project.ps1" -Manifest $manifest -Submitter $user
$job = & $entry -Action run -Project desktop-sample -Suite smoke -WaitSeconds 60 | ConvertFrom-Json
$job | Select-Object id,state,exitCode,jobDirectory
if ($job.state -eq 'passed') { .\tests\Confirm-DesktopResult.ps1 -JobDirectory $job.jobDirectory }
~~~

The smoke test clicks a button and verifies its screenshot. The `failure-evidence` suite deliberately fails after the click.

## Register your own suite

Prepare a dedicated snapshot containing the executable, dependencies and `desktop-tests.json`. Registration copies the **entire directory**. Keep credentials, source trees and private data out of it. A minimal manifest looks like this.

~~~json
{
  "version": 1,
  "project": "my-app",
  "suites": {
    "smoke": {
      "executable": "bin/gui-test.exe",
      "workingDirectory": ".",
      "arguments": ["--smoke"],
      "timeoutSeconds": 90,
      "desktopProbe": true,
      "artifacts": ["report.json"]
    }
  }
}
~~~

Write the declared report under `RDP_TEST_OUTPUT`. Tests also receive `RDP_TEST_JOB_ID` and `RDP_TEST_SESSION_ID`. Use the same registration command as above, with `$manifest` pointing to your manifest. To verify a new build, finish pending jobs, register a fresh snapshot using `-Replace`, then submit with `-Manifest $manifest` instead of `-Project desktop-sample`. This checks the entire snapshot including binaries and dependencies.

## Opt in to unattended tests

Inspect and review the exact registered snapshot, including all code and dependencies. The operator may choose one grant per account, project and named suite. Local grants only allow a managed desktop, fixed arguments and a direct EXE with an embedded `asInvoker` manifest and no UIAccess. Scripts, elevation, interaction and overrides are excluded.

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

Use `-Mode interactive -SessionId $session` for a designated visible session. Omit the session ID to wait for an operator. Never combine `-Mode interactive` and `-ExistingOnly`.

## Check permissions and request operator assistance

Use `& $entry -Action inspect -Project $project -Suite $suite` before probing. It validates the registered snapshot and reads the embedded EXE manifest without connecting. Use the optional suite booleans `requiresAdministrator` and `requiresInteraction` for additional requirements. Scripts, child processes and compatibility settings may impose requirements that static inspection cannot detect.

- `auto` selects a managed desktop only. This is the default.
- `interactive` requires an external RDP session specifically designated by the user. Without a session ID, the runner records a pending request. For a manual preparation step use `-Action run -Mode assisted` with the project and suite. Both routes can return `waitingForUser` with CLI exit 4, a null job exit code and a reusable job ID. The request holds no desktop, process or task slot.
- `unsupported` means elevation is required. A run records `environmentFailed/elevationRequired` before dispatch. A visible RDP session cannot elevate the worker. Separate privileged setup from limited tests.

After the operator confirms readiness, use `-Action probe -SessionId $session -WaitSeconds 30`. Verify the external session, then call `-Action resume -JobId $id -SessionId $session -WaitSeconds 120` from the original session. Resume rechecks the snapshot and dispatches the original arguments only once. The CLI also accepts `inspect`, `run --mode auto|interactive|assisted` and `resume ID --session N`. Do not combine `--mode` and `--desktop`.

When `dispatched=false`, use the returned JSON and `status` instead of looking for worker files. Check `stage` and `reason`. A native launch error (`nativeErrorCode`, e.g. 740 for elevation) is separate from the test's own `processExitCode`. Loss of access to the input desktop alone cannot identify a UAC prompt.

## Confirm startup and exit on the console

For a dedicated, visible RDP under the same account, start a trusted, **limited** interactive observer first. Declare all intended apps with `-HighLoadApps` or the suite's `highLoadApps`. Use the same one or two local EXE paths for `-CleanupPaths` and `-LaunchPaths`. Verify their full paths, hashes, signatures and dependencies before proceeding. No application arguments, installers, scripts or interpreters. The suite must have no registered cleanup target.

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

Only ask about a fresh result with `reviewPending=true`. Codex lists the session, each filename and PID, the purpose and the risk of losing unsaved work. The RDP has no preview or countdown. Ignoring the question or choosing to keep the app leaves it running without requesting UAC. The choice expires after five minutes.

Only an explicit choice to see Windows UAC now should trigger `-Action review -JobId $id -OfferId $offer -Choice showUac`. If the desktop is busy, no consent request is queued. The runner records a pending reminder. The CLI cannot authenticate chat replies. Only use it in a trusted local environment. Windows consent for `RdpCleanup.exe` still requires the operator. Approval permits forced exit of the listed instances after rechecking the job, account, logon, path, hashes and process instance. Unsaved work may be lost. Authorization expires after 60 seconds. Choose **No** if the Windows prompt is still visible. Never retry. Startup UAC remains separate. Use manual review for ambiguous apps.

**One-time local console confirmation.** The default `-Choice showUac` asks on the visible test RDP. Only if the operator explicitly selects a prompt on the work desktop for this exact offer, substitute `-Choice showConsoleUac`. Keep the same batch ID if present. This interrupts local input. It requires the original active console login, the same user and the live test RDP. Verify `RdpCleanup.exe` in Windows. The test session rechecks the actual windows after consent. Only the fixed test instances are eligible for termination. Unsaved changes can be lost. No preference is saved or retried on a different desktop. Check `exitReview.consentDesktop` and `uacRequested` in the receipt.

### If no UAC prompt appears

Check `exitReview` with the original job ID. A state of `requested` means the review job was submitted. The helper records an attempt to call Windows with `uacRequested=true`. Only the operator can confirm the prompt was visible.

The worker must accept the job within 15 seconds of the choice. It can continue checking the full snapshot and target hashes, but it cannot begin a Windows request once 60 seconds have elapsed since the choice. A preparation timeout leaves the apps running and reports `expired` with `reason=preparationTimeout`. An in-progress file read can finish later. Check `dispatchMs`, `snapshotMs`, `targetMs`, `preparationMs` and `helperCheckMs` when available. Never replay the choice. The separate 60-second authorization starts just before the helper launches.

### Multiple instances in one test

One interactive test can offer a single Windows confirmation for 2–16 verified instances of a registered target or different applications on the same per-run list. List all PIDs from `exitReview.instances`, explain the risk and offer to keep all, end the listed set or select manually. Only an explicit choice for the whole set permits adding `-BatchId $job.exitReview.batchId` to the show request. No caller-supplied PID or cross-job list is accepted. The helper validates and pins every instance before acting. Critical-process safeguards and the 60-second limit apply to each handle. Check each result in `exitReview.instances` and `cleanup.apps`. A partial exit cannot be rolled back. Do not retry. Use manual selection for larger or ambiguous sets, or to end only some instances.

### One idle reminder

If the first explicit show request returns code 4, `busy` and `reminderPending=true`, use `& $entry -Action wait -JobId $id -Until reminder` in the original chat. The listener occupies no queue slot. It watches for up to two hours and checks the original instance after three quiet seconds. A winning listener receives `reminderClaimed=true` and `reminderClaim`. Confirm the application and session again, then follow the delivery steps below. Silence, keeping the app, a second conflict or an ambiguous instance ends the flow without UAC.

### Recovery across chats

On first use in a new chat the Skill calls `& $entry -Action recover` once in the background. No job ID is needed. Recovery considers pending busy reminders across projects in the same installation, account and Windows dispatcher session. An active listener retains ownership. Windows releases its lock when the process exits. The next invocation can take over within the original two hours. No service, new chat or queue slot is required.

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

## Share one desktop across projects

Use the same installation and Windows submitting account for all projects. The queue admits probes, runs, resumed tests, refreshes and integrated legacy dispatchers in FIFO order. Check `& $entry -Action queue` for position, project, suite and age. The first item may be waiting for an external lock. Separate installations or accounts retain mutual exclusion without shared ordering.

For a new probe or run, generate a fresh `$key = [guid]::NewGuid().ToString('N')`, save it and pass `-RequestId $key -WaitSeconds 0`. If the client loses the reply, use `-Action wait -JobId $key` to follow that same ID. Repeating the same request with this ID does not dispatch again. The native CLI accepts `queue` and `--request-id`. A queued request can still run after a client timeout. Use `-Action cancel -JobId $key` to cancel your own queued job.

Only contention starts a temporary hidden PowerShell coordinator. It exits after handoff. Waiting is limited to two hours, independent of test runtime. The dispatcher rechecks session ownership, snapshot and grant at the head. Lost coordinators fail pending requests without replay. The legacy submitter and refresh run synchronously in their original processes. A shared lock alone protects mutual exclusion. To join FIFO, legacy callers must [reserve their own turn](skills/rdp-test-runner/references/setup.md#接入已有调度器) before taking the shared lock.

### Protect the next test

When an interactive run ends, the worker checks external processes first observed with a visible window during that run in the dedicated RDP. A non-minimized window that covers its monitor holds the handoff. For workloads that can stay busy in the background, set `"highLoadApps": ["Render.exe"]` on a suite with `"requiresInteraction": true`, or pass `-HighLoadApps 'Render.exe|Viewer.exe'` to an interactive run or resume with a dedicated session ID. The two lists are combined. Each accepts up to 16 distinct EXE names without paths or wildcards. A name can delay handoff but grants no exit rights.

- `-Action queue` reports `paused`, `handoffBlocked` and `blockingApps`. An original job marked `blockedByApps` already has a result. Other tests wait even if you keep the app, ignore the question or decline UAC. Once all blocking instances have exited or been replaced, the queue advances in order unless paused. Unknown identity keeps the hold.
- `-Action pause` stops new dispatches for this installation and submitting account. Running work finishes. The pause survives a new chat. No new desktop is created during a pause. `-Action resumeQueue` clears only that pause. The two-hour queue limit still applies.
- `-Action resources` samples working set, busiest GPU engine percentage and dedicated GPU bytes for blocking instances on demand. Missing counters can be null. Pausing does not reclaim memory. Apps running before the test or without observable windows may be missed.
- Close the apps on the test desktop or use the explicit exit review. Only with the operator's informed choice to keep the apps despite possible interference, use `-Action allowHandoff -JobId $originalId` from the original submitting session. This records one override, leaves the apps running and preserves a manual pause.

## Retrieve results

Since v0.2.7 the Skill can wait for a job while Codex continues other work. Hosts with background notifications can deliver the result to the active turn. A finished turn stays closed. With PowerShell, the command returns the receipt directly.

For one-time exit review, `& $entry -Action wait -JobId $id -Until review` now returns the original test's terminal result. Only ask about a fresh result with `reviewPending=true`. Bind either choice to its original ID and `exitReview.offerId`. An explicit keep choice uses `-Choice keep`. After requesting UAC, wait for `exitReview.reviewJobId`, then check `exitReview.state` and `cleanup.apps` on the original ID. A passing test alone cannot confirm an exit.

~~~powershell
& $entry -Action wait -JobId $job.id
~~~

- Add `-Until started` to receive a verified `running` state or an earlier terminal result. For `running`, wait again without that option for the final result.
- The waiter listens for file events and rechecks every 15 seconds if no event arrives. A worker holding its job file can keep the job pending even when the observer lacks Task Scheduler access. Recovery still checks the scheduler before declaring a lost instance. Keep the same ID if the result cannot be verified.
- Waiting defaults to 24 hours. A local deadline returns code 3 with `waitExpired=true`. The job can still run. Use `-Action status` for a single lookup or `-Action cancel` to request cancellation. Operator requests return immediately with code 4.

Only `passed` with exit code 0 indicates success. Check `result.json`, the snapshot, `stdout.txt`, `stderr.txt` and `output` under `jobDirectory`. A suite timeout returns 124 and cancellation returns 125. Check `reason` and `error` for environment failures. Keep raw logs and screenshots out of public issues.

For PowerShell without Codex, use `.\Install-Runner.ps1` from source and call `& "$runner\rdp-test.ps1" sessions`, `projects`, `probe` or `run --project desktop-sample --suite smoke`. The CLI and worker reject the caller session even for older manifests with `allowCurrent`. The default is `--desktop managed`. Use `--desktop existing` for an existing dedicated connection. Explicit `--desktop auto` keeps the earlier preference for an eligible external session.

To uninstall, wait for jobs to finish and run `& "$runner\Remove-RunnerTask.ps1"`. Results, snapshots and the installation directory are retained. Remove the Skill separately. On another PC, install the portable kit again and register a local worker and local snapshots.
