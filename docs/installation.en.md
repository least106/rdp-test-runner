# Install or upgrade Background UI Runner

[Home](../README.en.md) · [中文](installation.md) · [Download ZIP and SHA-256](https://github.com/least106/windows-background-ui-runner/releases/latest)

## v0.4 preview

The download above is the stable version. Let any older sandbox experiment finish. From a reviewed checkout of `codex/v0.4-preview`, build a separate kit with 64-bit PowerShell 7.6 or later in the 7.x series.

~~~powershell
$kit = .\Install-Skill.ps1 -SkillsDirectory (Join-Path $env:TEMP ([guid]::NewGuid().ToString('N')))
Set-Location -LiteralPath $kit
~~~

For an existing deployment, [upgrade](#upgrade) from this directory, then update the Skill from the same kit. For a new PC, follow the provisioning steps below. Reconnect MCP and check for `rdp_plan`. The server identifies itself as `0.4.0-preview.8` and retains host assemblies at `0.3.22.0`. RDP works without Windows Sandbox. Offline runs require the tested Microsoft Windows Sandbox package 0.8.114.0 and a [separate snapshot grant](mcp.en.md#two-lane-preview).

Queue a direct upgrade from `v0.3.22` or an earlier preview. The updater waits for the active sandbox to release and leaves manual RDP sessions connected. This build includes the fix for watcher binding in `preview.6`. Upgrading preserves old results without replaying jobs. Check the original ID before submitting a new request.

## Requirements

Starting with v0.3.10, the package includes an [optional Codex MCP adapter](mcp.en.md). Configure it after installation or upgrade. Existing Skill and CLI calls work without MCP.

For [exit questions across chats](security.en.md#recovery-across-chats), update both the runner and the Skill to v0.3.7 or later. Add `-TrackDelivery` to new interactive cleanup runs. Existing manifests remain valid and previous jobs do not generate new first questions.

Use [PowerShell 7.6 or later in the 7.x series](https://learn.microsoft.com/en-us/powershell/scripting/install/install-powershell-on-windows) for Windows. Install the 64-bit version for all users in `%ProgramFiles%\PowerShell\7`. Windows PowerShell 5.1 is optional. The Windows .NET Framework compiler builds the local helpers without an SDK or package download.

The windowless worker prefers that machine-wide `pwsh.exe` and falls back to the system Windows PowerShell executable only when a compatible machine-wide 7.x installation is absent. A failed job is never retried under another shell. Script suites and the drawing probe run in the worker edition. The queue coordinator follows the submitting shell. Read `workerEdition` and `workerPowerShell` in `started.json` or `result.json` to verify the worker. Updating files preserves existing direct Windows PowerShell task actions. Use the `-WorkerHost Windowless` migration below to switch one explicitly.

The runner can create an isolated desktop on demand from the local console. Use the built-in RDP ActiveX control, an enabled [Windows child session feature](https://learn.microsoft.com/en-us/windows/win32/termserv/child-sessions) and the same Windows account for the caller and the limited, on-demand worker. No service is installed. You can also supply an existing, unlocked test RDP.

Only register trusted test programs. Sessions separate desktop input. Accounts can still share files and audio hardware, so configure silent playback in the suite and use different accounts for different trust levels.

## Install the portable Skill

Download `rdp-test-runner.zip` and `rdp-test-runner.zip.sha256` from the release linked above. The installation folder is still named `rdp-test-runner`, so existing `$rdp-test-runner` calls work without changes.

Open PowerShell in the download directory. For a new installation, run the entire block. For an existing installation, run only the first three lines to verify the download, then [upgrade](#upgrade).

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

## Idle timeout

Managed desktops sign out after 60 idle seconds by default. Choose a whole number from 15 to 3600 for the next managed connection. Existing desktops and manual RDP connections keep their current behavior.

~~~powershell
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
& "$runner\Set-DesktopIdle.ps1"             # Inspect the next connection
& "$runner\Set-DesktopIdle.ps1" -Seconds 15 # Pass 60 to restore the default
~~~

`-Action desktop` shows `configuredIdleSeconds` for the next connection and `idleSeconds` for the current managed desktop. Invalid `desktop-idle.json` blocks new logins until corrected. Run the setter again to repair it. Active jobs keep the desktop alive. Allow extra time for Windows to sign out.

Only managed connections request the minimal shell. `diagnostics.shellEvidence` reports a handshake, detected Explorer or timeout. The viewer attempts to disable persistent bitmap caching and share the local frame buffer. Client settings alone do not establish the actual graphics memory cost.

After Windows accepts sign-out, `desktop.release.state` becomes `pending`. The viewer waits up to 18 seconds and exits. Later `-Action desktop` calls recheck the original logon without signing it out again. Wait for `released` and `canCreate`. A reused session ID gives `replaced`, missing evidence gives `unknown`, and a failed request gives `error`. Leave other connections alone.

Windows can increment or reuse session IDs. Read `lifecycle` in `-Action desktop`. After sign-out, `cleanup.verified=true` confirms that the previous managed session is absent, its viewer is gone and its process count is zero. Missing evidence gives an unknown result. An external desktop can coexist with a cleanup report for the last managed desktop.

## Startup manager

Open `StartupManager.exe` in the worker installation as a normal user on your work desktop. Nothing is selected on a new installation. Check the entries to skip on automatic test desktops, review their paths and choose **Save changes**. Confirm the list. Uncheck to restore, or select rows and use the restore button.

The manager hides known disabled entries by default. Choose **Show disabled** to include them. Uncertain entries and rules that need recovery stay visible. Save any pending changes before refreshing with F5.

- Only the runner's own viewer samples startup activity for about 45 seconds after the desktop becomes ready. Review the last sample time and desktop status even after sign-out. Manual RDP and the console are excluded.
- **Sustained** means continuously observed for at least 10 seconds at the last sample. **Brief run** means the app disappeared with less than 5 seconds between its first and last sightings. **Skipped** requires a matching receipt. Short or delayed launches can escape detection.
- Working sets include shared pages and sum simultaneous instances by image path. The manager shows the latest sample for apps still present and an observed peak for those that disappeared. Name-only matches are uncertain. Samples cannot prove which entry caused a launch or predict memory savings.
- Process Lasso's GUI and session agent are listed separately. Scheduled tasks stay read-only. Hardware and argument checks still protect Razer utilities.
- The local file `state\desktops\startup.json` retains only the latest summary with session and timing information, hashed image identifiers and working sets. It contains no raw paths, titles or command lines. It never authorizes an action and can be removed after sign-out.

- Supports enabled current-user `Run` strings and ordinary personal Startup folder shortcuts. Eligible entries point directly to local desktop apps with offline-verifiable signatures, matching product metadata, ordinary privilege manifests and simple switches or no arguments. Scripts, elevated apps, system components, security tools, drivers, input services, hardware controllers and uncertain entries stay read-only. Check the publisher and path because metadata cannot establish every application's purpose.
- Original commands and shortcut bytes are backed up before replacement. One short-lived `StartupFilter.exe` handles selected entries at logon. A skip requires the matching account, session, logon time, live viewer and unchanged application. Console, manual RDP and uncertain sessions retain normal startup. Existing processes keep running.
- Updates can replace an application or its login entry. Refresh, review and restore before selecting it again if needed. Changes since the last scan are preserved. Tasks and machine registrations are read-only. Existing FanControl and Wallpaper Engine settings are independent.
- **Before moving or deleting the installation**, use **Restore all** or double-click `Restore-Startup.cmd` and confirm the list. Keep the helper and the local `startup` directory until restoration succeeds. A missing helper or two unreadable copies can prevent normal startup. Keep paths, account identifiers and original arguments in these backups private.

Upgrades retain existing PicPick selections. Restore and reselect them in the manager, or migrate a verified active legacy PicPick entry using the following command. It cannot select new applications. The original `Restore-PicPickStartup.cmd` also works for single-item recovery.

~~~powershell
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
$p = Start-Process "$runner\StartupManager.exe" -ArgumentList '--migrate-picpick' -WindowStyle Hidden -PassThru -Wait
if ($p.ExitCode) { throw 'Check the original PicPick rule and backup.' }
~~~

Use `& "$runner\Get-StartupDiagnostics.ps1" -Name picpick,explorer -Json` for read-only inspection. Name-based source matches are leads. Check `partialSources` for incomplete results. Only `scope=managed` includes instance counts and working sets (including shared pages). A true `skipRecorded` indicates at least one skipped startup for this image name in the current logon. Manual launches remain possible.

### Changes on the work desktop during sign-in

Run `& "$runner\Get-StartupDiagnostics.ps1" -Name example,editor -Json` as a standard user before testing or after automatic sign-out. Omit `-Name` to include all identified entries. This command neither signs in nor modifies startup settings.

- `packagedStartup` identifies a declared startup task. Each `packagedTasks` entry separates the manifest default (`manifestEnabled`) from the current user's locally recorded `state`, including user and policy choices. Unrecognized values remain `unknown`. Same-name declarations stay separate and read-only. If the native Appx module is missing, check `partialSources`. No compatibility process starts.
- `loginImpact` describes the last verified managed sign-in. Check `sessionId` and `sampledUtc` separately from live session data. Only names in this report can appear under `changes`. An image can appear (`started`), lose all original instances (`exited`), or gain a new instance at the same path after all original identities are gone (`replaced`). `observedMs` is relative to sampling after sign-in. A name match or timing coincidence cannot establish what launched the app.
- A null report means evidence is unavailable. `finished=false` indicates a shorter observation window. `limited=true` flags incomplete coverage, including unreadable processes. An empty list means no matching change was observed. The diagnostic never cancels work or closes applications.

## Upgrade

Run the updater from a verified release extracted into a new folder. On a stock v0.3.x installation the update joins the queue for the same Windows submitter. Other projects can keep submitting jobs. Stock v0.1.0 and v0.2.0 through v0.2.21 still require an idle runner. Open PowerShell 7 inside the new `rdp-test-runner` folder and adjust `$runner` for custom installations. Keep `UpgradeHistory.ps1` and `UpgradeHistory.json` beside `Update-Runner.ps1` so the updater can verify older sources.

~~~powershell
$runner = Join-Path $env:LOCALAPPDATA 'RdpTestRunner'
& .\scripts\runner\Update-Runner.ps1 -InstallRoot $runner
if (!$?) { throw 'Runner upgrade failed' }
$expected = & { . .\scripts\runner\Session.ps1; Get-RdpRunnerVersion }
foreach ($name in 'RdpCore.dll','RdpDesktop.exe','RdpCleanup.exe','StartupManager.exe','StartupFilter.exe') {
    $version = [Reflection.AssemblyName]::GetAssemblyName((Join-Path $runner $name)).Version
    if ($version -ne $expected) { throw "Unexpected version of $name" }
}
~~~

Keep the updater open. It waits up to 7200 seconds. Use `-QueueTimeoutSeconds` for a shorter deadline or `-NoWait` for an idle-only upgrade. Manual RDP connections stay open. If other tests need the current managed desktop, they run first so the viewer can close under its normal idle policy. Older clients may show `refresh` in the queue. Updated clients show `update`.

The terminal prints the update ID. See `state\updates\<ID>\result.json` for the result, `backup` for previous files and `backup.json` for hashes. A fresh process checks the installed CLI and core offline. When both sources and assembly versions match, only the checks run. The default upgrade preserves your scheduled task, registrations, approvals and results.

After `updated` or `unchanged` with `selfCheck=true`, back up your old Skill outside the skills directory, replace it with the extracted folder and reconnect MCP. On `rolledBack`, the updater restored the original files and removed newly added files. Keep the old Skill, check that `& "$runner\rdp-test.ps1" selfcheck` returns `verified`, and resolve the cause before queuing another upgrade. On `rollbackFailed`, preserve the backup and pause, then inspect `failedFiles`. After a forced interruption or power loss, check the receipt and backup before proceeding.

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
- Optional local setup for machines running both FanControl and Wallpaper Engine is documented in [setup](../skills/rdp-test-runner/references/setup.md#可选的启动配置). Run `Set-ConsoleStartup.ps1 -Action Preview` first. Back up with `-Action Backup`. Only the operator can use `-Action Apply` as the same administrator. It preserves the original fan action and 30-second delay and moves the wallpaper Run value to a limited task. Both use a console sign-in event filter for LOCAL or its Simplified Chinese equivalent. Manual RDP also skips them. Verify both at the next physical login. Use `Restore-ConsoleStartup.cmd` to undo the change before uninstalling.
- Installation builds a small local .NET Framework viewer on a non-input Win32 desktop. `desktop` reports its `viewerPid` and `shell`. Windows may ignore the per-connection start program. With `system`, Explorer and its startup apps may still run. Even with `minimal`, scheduled logon tasks can fire. Test programs run in a separate RDP session.
- After the last job, a managed child logs off after the configured idle period. Use `-Action release` for early cleanup. Keep unsaved work out of that desktop. Existing external sessions are left connected. Their clients control pointer synchronization.
- If single sign-on fails with error 2055 or login times out, check the local policy. If permitted, use **Control Panel → Credential Manager → Windows Credentials → Add a generic credential**. Enter `rdp-test-runner/localhost` as the address, the exact output of `whoami` as the username, and the Windows account password in that local dialog. A PIN will not work. The local child viewer uses this optional entry only for the current account. Other software running as the same user may read a generic credential. Delete the entry in Credential Manager to revoke it. Never put secrets into chats, command lines, manifests or logs.

Each worker serializes access to the test desktop across installations. To coordinate with another tool using exclusive file locking, pass its existing local `.lock` file to `-SharedLockFile` during installation. The worker opens it read-only and exclusively for the job. A missing or inaccessible file blocks execution.

### Run the worker without a console

New installations use `RdpDesktop.exe --worker` to launch PowerShell without allocating a console. Application windows remain visible on the test desktop. Older installations detach the worker from its own console after validation, so a terminal may still flash.

To switch an existing installation, wait for the queue and managed desktop to finish, close the exit review window and back up the scheduled task definition and permissions. An authorized operator can run the command below from the new kit. Restoring the original action with `-WorkerHost Legacy` requires Windows PowerShell 5.1. Check the next probe for `workerConsole=none`. A value of `detached` indicates an existing console.

~~~powershell
& "$kit\scripts\runner\Update-Runner.ps1" -InstallRoot $runner -WorkerHost Windowless
~~~

## FrameRai ReimportMonitor

Only [FrameRai's legacy comparison](usage.en.md#framerai-reimportmonitor) needs this extra installation. Registered suites can already run in groups. The synchronous CLI requires v0.3.13 or later. MCP comparisons require both the runner and Skill at v0.3.14 or later. The current account's `FrameRai-IsolatedTests` task must already share the runner queue through `.jobs\dispatch.lock` under the test root.

Run this once from the root of the [matching source checkout](../projects/framerai/). The Skill ZIP excludes this optional adapter. Use ordinary privileges and 64-bit PowerShell 7.6 or a newer 7.x release when both scheduled tasks are idle.

~~~powershell
$testRoot = Read-Host 'FrameRai deployment root containing Invoke-Tests.ps1'
$sourceRoot = Read-Host 'FrameRai source root with scripts\Test-MixedTimeline.ps1 supporting scaler preparation'
$adapter = '.\projects\framerai\Install-Comparison.ps1'
& $adapter -TestRoot $testRoot -SourceRoot $sourceRoot
# Run only to restore the original entry points
# & $adapter -TestRoot $testRoot -Restore
~~~

Under the shared lock the installer backs up the dispatcher and worker, adds group support and installs a separate copy of the test script. The regular test script, global snapshot and scheduled tasks stay unchanged. See `backup` for the original files. A failed write triggers rollback. Restore refuses to overwrite external changes. Restore before replacing project scripts or uninstalling.

### Optional MCP comparison approval

With explicit consent, the submitting account can approve one snapshot pair at a time per installation for [`rdp_compare`](mcp.en.md#framerai-reimportmonitor), with a budget cap of 30–1800 seconds. Run these commands from the same source checkout. Revoke the original pair before approving changes to the snapshots, legacy deployment or cap. Skip this step for the synchronous CLI.

~~~powershell
$approval = '.\projects\framerai\Set-ComparisonApproval.ps1'
$prebuilt = Read-Host 'Prebuilt snapshot ID'
$onDemand = Read-Host 'On-demand snapshot ID'
& $approval -PrebuiltSnapshot $prebuilt -OnDemandSnapshot $onDemand -MaxBudgetSeconds 1200
# To revoke, use the same pair of IDs
# & $approval -PrebuiltSnapshot $prebuilt -OnDemandSnapshot $onDemand -Revoke
~~~

## Uninstall

To uninstall, wait for jobs to finish and run `& "$runner\Remove-RunnerTask.ps1"`. Results, snapshots and the installation directory are retained. Remove the Skill separately. On another PC, install the portable kit again and register a local worker and local snapshots.
