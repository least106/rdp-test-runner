# Background UI Runner

Run Windows GUI tests in the background. Routine tests run on a separate desktop on the same PC. They can click, drag and switch windows without moving your pointer or taking focus away from your work.

[Download and checksum](https://github.com/least106/windows-background-ui-runner/releases/latest) · [Upgrade](docs/installation.en.md#upgrade) · [中文](README.md) · [MIT](LICENSE)

**v0.4.2** · Up to three consecutive tests from the same trusted suite can opt in to sharing an offline sandbox. Each job still gets a fresh sandbox by default. MCP uses less memory across repeated submissions and idle cycles. [Two-lane execution](docs/mcp.en.md#two-lane-execution)

## Use with Codex

After registering a project, call `$rdp-test-runner` in Codex.

> Use $rdp-test-runner to run smoke for this project on the isolated desktop. Queue it if busy. Report the job ID, result and location of any failure screenshots.

On supported machines the runner can create a desktop on demand, reuse it across jobs and sign out after [a configurable idle period](docs/installation.en.md#idle-timeout) (60 seconds by default). You can also use an existing dedicated Remote Desktop (RDP) connection. The runner leaves that connection open.

RDP tests from all projects and runner upgrades share one queue. [Group related tests](docs/usage.en.md#compare-runs) to run them back to back. [Open a read-only viewer](docs/usage.en.md#watch-a-running-job) to check progress. Closing it leaves the test running.

## Get started

Use 64-bit PowerShell on Windows. We recommend PowerShell 7.6 or later in the 7.x series. Windows PowerShell 5.1 is optional. Setup uses the built-in .NET Framework compiler. No SDK or always-on service is required.

1. **Once per PC**, [verify the download, install the worker and probe the desktop](docs/installation.en.md). Look for `passed` and exit code 0.
2. **Register a snapshot.** Put the test program, dependencies and `desktop-tests.json` in a [dedicated directory](docs/usage.en.md#register-your-own-suite). Registration copies the whole directory. Exclude secrets and private files.
3. **Run a suite.** Use the Codex example or the command below. A project name selects its registered snapshot. Update that snapshot after rebuilding.

## Run from PowerShell

Replace `my-app` and `smoke` with your registered project and suite.

~~~powershell
$codex = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $HOME '.codex' }
$entry = Join-Path $codex 'skills\rdp-test-runner\scripts\Invoke-RdpTest.ps1'
& $entry -Action projects
& $entry -Action run -Project my-app -Suite smoke -WaitSeconds 120
~~~

A wait timeout leaves the job active. Keep its ID and [check the original job](docs/usage.en.md#retrieve-results) before retrying.

## Limits

Run only trusted, silent tests. Sessions under one account share file permissions and use the same GPU and audio devices. You must approve administrator operations yourself through Windows User Account Control (UAC). If you choose to show the prompt on your work desktop, it briefly interrupts your input.

| Task | Guide |
| --- | --- |
| Create or reuse a desktop | [Connection options](docs/installation.en.md#automatic-desktops) |
| Review observed startup apps, memory and restrictions, then choose which to skip | [Startup manager and recovery](docs/installation.en.md#startup-manager) |
| Try the sample or inspect a result | [Usage](docs/usage.en.md) |
| Run preapproved suites, inspect windows and request screenshots from Codex | [Local MCP](docs/mcp.en.md) |
| Route jobs to RDP or offline Sandbox and check resource limits | [Two-lane execution](docs/mcp.en.md#two-lane-execution) · [CLI guide in Chinese](docs/channels.md) |
| Share a desktop or handle a fullscreen app | [Queue and handoff](docs/usage.en.md#share-one-desktop-across-projects) |
| Approve a suite, launch or clean up apps | [Permissions and consent](docs/security.en.md) |
| Build or test the runner | [Development](docs/development.md) |
