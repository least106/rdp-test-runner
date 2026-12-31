# Run tests

[Home](../README.en.md) · [Installation](installation.en.md) · [中文](usage.md)

Set these variables in a fresh PowerShell session. Adjust the paths if needed.

~~~powershell
$codex = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
$kit = Join-Path $codex 'skills\rdp-test-runner'
$entry = Join-Path $kit 'scripts\Invoke-RdpTest.ps1'
$runner = if ($env:RDP_TEST_RUNNER_HOME) { $env:RDP_TEST_RUNNER_HOME } else { Join-Path $env:LOCALAPPDATA 'RdpTestRunner' }
$user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
~~~

## Try the sample

The [Win32 sample](../projects/desktop-sample/desktop-tests.json) needs a source checkout, Visual C++ Build Tools and the Windows SDK. Run this in the repository root after provisioning the worker.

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

## Run once on the work desktop

Only use this local entry when the user explicitly asks to run this specific test on the console. It may interrupt input. The registered manifest must already contain `"allowConsole": true`. The old `allowCurrent` flag is insufficient. Verify the project, suite and snapshot with `inspect`. Only noninteractive standard-user tests without a desktop probe qualify. Scripts also need [exact snapshot approval](security.en.md#review-a-powershell-script).

~~~powershell
$newId = [guid]::NewGuid().ToString('N')
& "$runner\Invoke-ConsoleTest.ps1" -ConfirmConsole -Project $project -Suite $suite -Snapshot $snapshot -RequestId $newId
~~~

To transfer a pending single test, append `-QueuedJobId $oldId` to this command. The runner verifies that the matching job is still queued before cancelling its original ticket. Keep both IDs. Check the new result under `state\console\<new ID>`. Dispatched jobs and groups cannot transfer. MCP cannot trigger this operation.

## A managed connection dropped

If `desktop` reports `lifecycle=disconnected` and `canReconnect=true`, the next automatic submission can reconnect to the original login. The runner checks that the previous viewer is gone, then verifies the parent and child sessions, account, both logon timestamps and last connection time. It rechecks identity after connecting, rotates the connection token and increments `recoveries`. This requires the default system shell and a complete managed receipt.

External sessions, existing-only requests, pending logoffs and uncertain ownership are excluded. Restoring a connection does not replay tests. [Check the original ID](mcp.en.md#if-a-client-stops) after dispatch.

## Compare runs

Use PowerShell 7.6 or a newer 7.x release. Register and preapprove the unattended suites first. Replace the sample names below with your project and suites.

~~~powershell
$id = [guid]::NewGuid().ToString('N')
& $entry -Action group -Project demo -Suites '@probe,prebuilt,ondemand' -BudgetSeconds 180 -RequestId $id
& $entry -Action status -JobId $id
~~~

For asynchronous submission use [MCP `rdp_group`](mcp.en.md) or switch to `-Action submitGroup` (v0.3.16+). For the synchronous example above, keep the submitting process running. The group holds one queue position until it finishes. From a second terminal, query the group ID for progress and each `items[].id` for its own result and artifacts. Repeating the original ID and arguments returns the existing summary. After an interruption, check the original IDs before starting a new run.

- List 2–8 entries separated by commas. Repeats are allowed. An optional leading `@probe` counts as one entry. Each suite must use the same snapshot and managed desktop. The runner rechecks authorization before dispatch. Registered projects use `-Suites` via the CLI or Skill without an adapter.
- The 5–1800 second budget starts at admission and includes desktop setup and handoffs. Individual timeouts still apply. At the deadline the worker stops the active step and the group skips remaining steps. Cleanup and result reporting can take a few extra seconds.
- A test failure allows the comparison to continue. The group returns the first failing test's exit code. An environment failure, authorization change, queue pause or timeout stops further dispatch. Unstarted items are marked `skipped`. Other jobs cannot interleave, though machine load and cache state can still change.

### Compare projects or versions

Use [MCP `rdp_compare`](mcp.en.md) with an ordered list of 2 to 7 approved runs. Specify each registered project, suite and snapshot. Register versions separately, for example as `reader-a` and `reader-b`. A single probe precedes the runs. Repetitions are allowed. Retrieve artifacts by `items[].id` and use the project's own tests to measure accuracy or other application metrics.

### FrameRai ReimportMonitor

For FrameRai's legacy entry point, [install the adapter once](installation.en.md#framerai-reimportmonitor). Prepare two trusted dynamic scaling snapshots with the same build, media, dependencies and arguments. Add `-PrepareScale` only to the prebuilt variant. Both require scaler reuse, the helper thread, fast seek and pressure sampling. Leave fixed zoom and queue stall injection off. If your staging command changes the global manifest, wait until other tests finish before staging.

Use the two distinct directory names under `.deps\reimport-monitor-snapshots` in the test root. Each ID must be nonzero and contain 32 lowercase hex digits. With [separate approval for this pair](installation.en.md#optional-mcp-comparison-approval), you can [submit and wait through MCP](mcp.en.md#framerai-reimportmonitor). The synchronous commands below leave the global selection alone.

~~~powershell
$prebuilt = Read-Host 'Prebuilt snapshot ID'
$onDemand = Read-Host 'On-demand snapshot ID'
$id = [guid]::NewGuid().ToString('N')
& $entry -Action group -Project framerai -PrebuiltSnapshot $prebuilt -OnDemandSnapshot $onDemand -BudgetSeconds 1200 -RequestId $id
& $entry -Action status -JobId $id
~~~

Keep the submitting process running. The probe, prebuilt run and on-demand run share one queue position and one managed desktop, in that order. The 30–1800 second budget starts at admission. A test failure can still allow the comparison to proceed. A failed probe, environment change or pause stops dispatch. Insufficient time skips the remaining steps and returns 124. An active legacy worker can continue past the deadline. Handoff waits for it to stop and release the shared lock.

Query the group ID to find `items[].role` and `items[].id`. Each dispatched step writes `.jobs\<child ID>\result.json` under the test root. In that child's directory, look for `probe.json` or `.deps\reimport-monitor-results\<child ID>\job.json`. If a step is `unknown`, check its original receipt and scheduled task before retrying.

## Watch a running job

Run `& $entry -Action view -JobId $job.id` on demand. For a group use the active child ID. The viewer opens without activating on the submitting desktop. It displays the client area of the managed job's foreground window about once a second, or a waiting message if none qualifies. It forwards no input and saves no images. Close it with × at any time. It also closes when the job finishes. See [MCP](mcp.en.md) for access restrictions.

## Check interactive exits

Query the original job with `status` and read `exitReceipt`. Check `windowsRequest`, then each entry in `apps` by PID, creation time, state and `nextAction`. An `attempted` request reached the Windows API. This does not prove that a prompt appeared or was accepted. A value of `notAttempted` means no call was made. For `unknown` check the job again before taking action. Never replay a request on uncertainty. An indirectly launched app may appear with `inOffer=false`. The original offer cannot close it. Verify its instance and path before manual cleanup.

From v0.3.16, restricted queries trigger a second check of the PID, session and creation time. Both `exited` and `replaced` confirm the original instance is gone. A reused PID gives no authority over its new owner. `observedAt` records first confirmation. The actual exit may have happened earlier. Inconclusive results remain `unknown`. Require `allExited=true` before reporting that all recorded instances have exited.

`exitReceipt.allOfferedExited=true` confirms all original instances on the exit offer are gone. Additional observations can keep `allExited=false`. An empty offer, missing target or incomplete observation cannot give a positive result. This field changes neither consent nor handoff rules.

An interactive external RDP job with tracked exit offers and a handoff guard can keep its limited worker idle for up to 120 seconds after releasing its locks. Only the first console consent request for that same job can reuse it. If the guard clears during the exit grace period, the queue head can start a separate review once the runner verifies its sole standby instance. The choice deadline and Windows confirmation requirements stay the same.

If the dispatch record is locked, the runner briefly waits outside the queue lock. When the standby cannot be verified and the scheduler remains busy, the first choice records `busy` and keeps one idle reminder. Wait for a new question. Do not resend the original choice. The console helper retains the original deadline on a pre-read conflict and repeats all checks after the ready signal.

Check `workerTiming.reused` on the review job. `exitReview.dispatchMs` covers both choice-to-request and request-to-claim time. For cold starts, `requestToShellMs`, `shellBootMs` and `scriptToClaimMs` measure successive intervals ending at PowerShell process creation, worker script entry and the job claim.

The worker and consent helper independently open every file, read to EOF and compare the full SHA-256 each time. If at least two files reach 32 MiB and the runtime has at least four logical processors, up to two readers start with the largest files. A batch with large files uses 512 KiB per reader, otherwise 128 KiB. The checks leave process priority and CPU affinity unchanged.

Look up the review job's local `exitReview` receipt. Durations are in milliseconds.

- `targetMs` covers the worker's entire batch. In registration order, `targetTiming.files` gives byte counts, path, version and open times, the start offset `startMs` and elapsed `wallMs`. Both `readMs` and `hashMs` include waiting. `reads` counts nonempty reads. `maxReadMs` and `maxHashMs` show the longest calls. `slowReads` and `slowHashes` count calls taking about 16 ms or more. Thread `cpuMs` is approximate or null. Parallel intervals overlap. Time off CPU also includes I/O waits.
- `helperCheckMs` runs from the helper claim to the request to Windows. For console consent, ordered markers give three optional `helperTiming` intervals. `rdpMs` covers RDP helper startup and independent checks, `guardMs` covers guard setup through readiness publication, and `consoleMs` includes notification latency and the final console checks. Timings never establish that a prompt was displayed.
- When available, `helperTiming.rdp` breaks `rdpMs` down into session checks, job discovery, authorization binding, full file fingerprints, window and digest checks, and final authorization. `otherMs` is the unmeasured remainder and can include startup, runtime initialization and scheduling delays. Missing timings do not imply skipped checks.
- `catalogMs` includes reading the current review request and checking instance ownership. Each pass reads activity for the current logon and loads historical start records only for possible overlaps. A running job can block confirmation before its first observation. The manual picker still lists all eligible instances.

## Share one desktop across projects

Use the same installation and Windows submitting account for all projects. The queue admits probes, runs, resumed tests, refreshes and integrated legacy dispatchers in FIFO order. Check `& $entry -Action queue` for position, project, suite and age. The first item may be waiting for an external lock. [Runner upgrades](installation.en.md#upgrade) wait in their own process. After legacy handoff the worker waits up to two seconds for transient file sharing conflicts on the same dispatch. The receipt records `sharedLockWaitMs` when contention occurs. A persistent conflict returns `busy`. Separate installations or accounts retain mutual exclusion without shared ordering.

For a new probe or run, generate a fresh `$key = [guid]::NewGuid().ToString('N')`, save it and pass `-RequestId $key -WaitSeconds 0`. If the client loses the reply, use `-Action wait -JobId $key` to follow that same ID. Repeating the same request with this ID does not dispatch again. The native CLI accepts `queue` and `--request-id`. A queued request can still run after a client timeout. Use `-Action cancel -JobId $key` to cancel your own queued job.

Only contention starts a temporary hidden PowerShell coordinator. It exits after handoff. Waiting is limited to two hours, independent of test runtime. The dispatcher rechecks session ownership, snapshot and grant at the head. Lost coordinators fail pending requests without replay. The legacy submitter and refresh run synchronously in their original processes. A shared lock alone protects mutual exclusion. To join FIFO, legacy callers must [reserve their own turn](../skills/rdp-test-runner/references/setup.md#接入已有调度器) before taking the shared lock.

### Prioritize a waiting test

Only on explicit user instruction, run `& $entry -Action prioritize -JobId $id` from the original submitting session for a queued test, probe or entire group. It runs next after active work and handoff guards clear. Other tests keep their relative order. Pauses and timeouts still apply. Check `position` and `prioritized`. The original `sequence` stays unchanged. Repeating the command for the same ID has no further effect. If an older dispatcher is still waiting, let it drain first.

### Quiet time estimates

Queue entries and active submission or status replies may include `estimate`. Long waits never trigger a prompt, reorder jobs or move a test to your work desktop.

- As of v0.3.9, `wait.typicalSeconds` and `wait.slowSeconds` estimate the remaining time until this job starts. They sum the medians and P80s of the remaining stages, respectively. Desktop creation before admission is excluded.
- `handoff` covers the previous job finishing to this job being dispatched. `startup` covers the remaining time from dispatch to worker start. Both are already included in the wait. `startupElapsedSeconds` shows how long a dispatched job has waited for its worker.
- `confidence.level` rates the timing estimate as high, medium, low or unknown. Treat low-confidence numbers as rough guidance. If a worker takes longer to start than the history can predict, `startupOverdue` replaces the wait times for that job and its followers. After an unusually slow start, `slowStartup` withholds the remaining execution time and downstream waits.
- `execution` reports `samples`, `scope`, `medianSeconds` and `p80Seconds` for this job. For a running test only samples longer than `elapsedSeconds` contribute to the remaining time.
- Comparisons use the same project, suite and execution mode. With fewer than three matching snapshots, the estimate can include other builds (`scope=suite`). Legacy entries start collecting slot occupancy times after upgrade.
- Fewer than three comparable samples, manual steps or a blocked handoff can leave values empty. Check `reason`. Estimates never change timeouts or approval deadlines.

### Estimate urgency

Use `-UserUrgency urgent` or `-UserUrgency normal` only when the user specifies urgency for this job. The instruction takes precedence over predictions and returns `high/userUrgent` or `normal/userNormal`. It applies to `run`, `probe`, `resume`, `status` and `wait` for start or completion. Repeat it on later queries for the same ID. Use `--user-urgency` in the native CLI.

When a release depends on this test and has a known deadline, include both hints on submission or lookup.

~~~powershell
& $entry -Action status -JobId $id -Impact blocking -NeededBy '2030-05-01T16:00:00+08:00'
~~~

`run`, `probe`, `resume` and `status` accept either hint. Use `-Impact background` for independent routine work. Specify seconds and a time zone for the deadline. Native CLI equivalents are `--impact` and `--needed-by`. Hints apply only to this reply. They stay out of tickets and test arguments.

`estimate.urgency` provides a `level` and `reason`. An elapsed deadline or no typical margin yields `high`. A slow scenario at risk, a possible queue timeout or a blocked next step yields `elevated`. A sufficient margin yields `normal`, routine background work `low` and missing evidence `unknown`. `slackSeconds` and `slowSlackSeconds` report the two margins. No level triggers prompts, changes FIFO order, grants permissions or modifies timeouts.

### Protect the next test

If an interactive test lists a high-load app as a cleanup target, the worker also checks for a process that started during the run but has no visible window yet. It checks the test session, full path and creation time. A match can hold the queue without granting permission to close the app.

When an interactive run ends, the worker checks external processes first observed with a visible window during that run in the dedicated RDP. A non-minimized window that covers its monitor holds the handoff. For workloads that can stay busy in the background, set `"highLoadApps": ["Render.exe"]` on a suite with `"requiresInteraction": true`, or pass `-HighLoadApps 'Render.exe|Viewer.exe'` to an interactive run or resume with a dedicated session ID. The two lists are combined. Each accepts up to 16 distinct EXE names without paths or wildcards. A name can delay handoff but grants no exit rights.

- `-Action queue` reports `paused`, `handoffBlocked` and `blockingApps`. An original job marked `blockedByApps` already has a result. Other tests wait even if you keep the app, ignore the question or decline UAC. Once all blocking instances have exited or been replaced, the queue advances in order unless paused. Unknown identity keeps the hold.
- If a queued job reports `waitingClientAction=waitForHandoff`, silently wait on its original ID or command. The previous job may still be preparing the exit request. Leave cleanup to the client handling it.
- `-Action pause` stops new dispatches for this installation and submitting account. Running work finishes. The pause survives a new chat. No new desktop is created during a pause. `-Action resumeQueue` clears only that pause. The two-hour queue limit still applies.
- `-Action resources` samples working set, busiest GPU engine percentage and dedicated GPU bytes for blocking instances on demand. Missing counters can be null. Pausing does not reclaim memory. Apps running before the test or without observable windows may be missed.
- Close the apps on the test desktop or use the explicit exit review. Only with the operator's informed choice to keep the apps despite possible interference, use `-Action allowHandoff -JobId $originalId` from the original submitting session. This records one override, leaves the apps running and preserves a manual pause.

## Retrieve results

If another session blocks the managed desktop, read `desktopBlocker` for the verified same-account session ID (otherwise null), protocol, ownership and state at failure. For `waitForSignOut`, let the owner save work and sign out of the external test session when finished. Disconnecting may leave it in place. For `waitForRelease`, wait for the managed desktop to close. For `checkDesktop`, inspect `desktop` and `sessions` without taking over a connection. This historical receipt does not authorize a retry.

The Skill can wait for a job while Codex continues other work. Hosts with background notifications can deliver the result to the active turn. A finished turn stays closed. With PowerShell, the command returns the receipt directly.

For one-time exit review, `& $entry -Action wait -JobId $id -Until review` now returns the original test's terminal result. Only ask about a fresh result with `reviewPending=true`. Bind either choice to its original ID and `exitReview.offerId`. An explicit keep choice uses `-Choice keep`. After requesting UAC, wait for `exitReview.reviewJobId`, then check `exitReview.state` and `cleanup.apps` on the original ID. A passing test alone cannot confirm an exit.

~~~powershell
& $entry -Action wait -JobId $job.id
~~~

- Add `-Until started` to receive a verified `running` state or an earlier terminal result. For `running`, wait again without that option for the final result.
- The waiter listens for file events and rechecks every 15 seconds if no event arrives. A worker holding its job file can keep the job pending even when the observer lacks Task Scheduler access. Recovery still checks the scheduler before declaring a lost instance. Keep the same ID if the result cannot be verified.
- Waiting defaults to 24 hours. A local deadline returns code 3 with `waitExpired=true`. The job can still run. Use `-Action status` for a single lookup or `-Action cancel` to request cancellation. Operator requests return immediately with code 4.

Only `passed` with exit code 0 indicates success. Check `result.json`, the snapshot, `stdout.txt`, `stderr.txt` and `output` under `jobDirectory`. A suite timeout returns 124 and cancellation returns 125. Check `reason` and `error` for environment failures. Keep raw logs and screenshots out of public issues.

For PowerShell without Codex, use `.\Install-Runner.ps1` from source and call `& "$runner\rdp-test.ps1" sessions`, `projects`, `probe` or `run --project desktop-sample --suite smoke`. The CLI and worker reject the caller session even for older manifests with `allowCurrent`. The default is `--desktop managed`. Use `--desktop existing` for an existing dedicated connection. Explicit `--desktop auto` keeps the earlier preference for an eligible external session.
