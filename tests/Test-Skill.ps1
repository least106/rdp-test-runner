#requires -Version 5.1
# No task registration, live dispatch or desktop input. Only a synthetic CLI receives test arguments.
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
$installer = Join-Path $source 'Install-Skill.ps1'
$shell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf = 'rdp-skill-' + [guid]::NewGuid().ToString('N')
$root = Join-Path $temp $leaf
$runner = Join-Path $root 'mock runner'
$previous = $env:RDP_TEST_RUNNER_HOME
function Require($Condition, [string]$Message) { if (!$Condition) { throw $Message } }
function Call-Entry([string[]]$Tokens, [int]$Expected) {
    $ErrorActionPreference = 'Continue'
    $lines = @(& $shell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $entry @Tokens 2>&1)
    $code = $LASTEXITCODE
    $content = ($lines | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
    if ($code -ne $Expected) { throw "Expected $Expected, got $code for $Tokens. $content" }
    return $content
}
$null = New-Item -ItemType Directory -Path $root
try {
    $installed = & $installer -SkillsDirectory "$root\local skills"
    $zip = Join-Path $root 'runner.zip'
    $null = & $installer -PackagePath $zip
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, "$root\portable")
    $kit = "$root\portable\rdp-test-runner"
    $entry = "$kit\scripts\Invoke-RdpTest.ps1"
    $all = @(Get-ChildItem -LiteralPath "$root\portable" -Recurse -File -Force)
    Require ($all.Count -eq 25 -and (Test-Path -LiteralPath "$kit\scripts\runner\Queue.ps1") -and (Test-Path -LiteralPath "$kit\scripts\runner\Set-AutoApproval.ps1") -and (Test-Path -LiteralPath "$kit\scripts\runner\Install-Runner.ps1") -and (Test-Path -LiteralPath "$kit\scripts\runner\ExitReview.cs") -and (Test-Path -LiteralPath "$kit\scripts\runner\ProcessActivity.cs")) 'Unexpected kit contents.'
    foreach ($file in $all) {
        $relative = $file.FullName.Substring($kit.Length + 1)
        Require (($relative -ceq 'LICENSE' -or $relative -ceq 'scripts\runner\Restore-ConsoleStartup.cmd' -or $file.Extension -in '.md','.yaml','.ps1','.cs') -and
            (Get-FileHash -LiteralPath $file.FullName).Hash -eq (Get-FileHash -LiteralPath "$installed\$relative").Hash) "Unexpected file: $relative"
    }
    Require ((Get-FileHash -LiteralPath "$kit\LICENSE").Hash -ceq (Get-FileHash -LiteralPath "$source\LICENSE").Hash) 'License missing or changed.'
    $blocked = $false
    try { $null = & $installer -SkillsDirectory "$root\local skills" }
    catch { $blocked = $_.Exception.Message -like '*already exists*' }
    Require $blocked 'A second installation should preserve local edits.'
    Write-Output 'PASS portable zip matches the local installation and existing files are protected'

    $null = New-Item -ItemType Directory -Path $runner
    $env:RDP_TEST_RUNNER_HOME = $runner
    $errorText = Call-Entry @('-Action','projects') 1
    Require ($errorText -like '*No configured local runner*') 'Missing configuration should stop here.'
    [IO.File]::WriteAllText("$runner\runner.json",'{}')
    [IO.File]::WriteAllText("$runner\rdp-test.ps1",@'
[IO.File]::WriteAllText("$PSScriptRoot\called",'yes')
ConvertTo-Json -InputObject @{tokens=$args} -Compress
if ($args[0] -eq 'status') { exit 17 }
if ($args[0] -eq 'probe') { exit 3 }
exit 0
'@)
    $here = [Diagnostics.Process]::GetCurrentProcess().SessionId
    $run = @('-Action','run','-Project','example','-Suite','smoke')
    foreach ($tokens in @(
        ($run + @('-SessionId',"$here")),
        @('-Action','probe','-SessionId',"$here"),
        ($run + @('-SessionId','0')),
        ($run + @('-Manifest',"$runner\runner.json")),
        @('-Action','run','-Project','..\fake','-Suite','smoke'),
        @('-Action','run','-Suite','smoke'),
        @('-Action','cancel','-JobId','..\other'),
        @('-Action','stop','-JobId','..\other'),
        @('-Action','stop','-JobId',('a'*32),'-SessionId','7'),
        @('-Action','stop','-JobId',('a'*32),'-Pid','24'),
        @('-Action','status'),
        @('-Action','wait'),
        @('-Action','wait','-JobId','..\other'),
        @('-Action','wait','-JobId',('A'*32)),
        @('-Action','wait','-JobId',('a'*32),'-SessionId','7'),
        @('-Action','wait','-JobId',('a'*32),'-ExistingOnly'),
        @('-Action','wait','-JobId',('a'*32),'-RequestId',('b'*32)),
        @('-Action','wait','-JobId',('a'*32),'-Until','queued'),
        @('-Action','status','-JobId',('a'*32),'-Until','started'),
        @('-Action','projects','-WaitSeconds','2'),
        @('-Action','release','-ExistingOnly'),
        @('-Action','desktop','-SessionId','7'),
        ($run + @('-Mode','auto','-SessionId',"$($here+1)")),
        ($run + @('-Mode','interactive','-ExistingOnly')),
        ($run + @('-RequireAutoApproval','-Mode','assisted')),
        ($run + @('-RequireAutoApproval','-SessionId',"$($here+1)")),
        ($run + @('-RequireAutoApproval','-ExistingOnly')),
        @('-Action','probe','-RequireAutoApproval'),
        @('-Action','probe','-PromptForCleanup'),
        @('-Action','probe','-ConfirmCleanup','Sample.exe','-CleanupDescription','My test window'),
        ($run + @('-Mode','interactive','-SessionId',"$remote",'-ConfirmCleanup','Sample.exe')),
        ($run + @('-Mode','interactive','-SessionId',"$remote",'-ConfirmCleanup','Sample.exe','-CleanupDescription','My test window','-PromptForCleanup')),
        ($run + @('-PromptForCleanup')),
        ($run + @('-Mode','interactive','-PromptForCleanup')),
        ($run + @('-Mode','auto','-PromptForCleanup')),
        @('-Action','refresh','-Project','test','-Suite','normal'),
        @('-Action','refresh','-Manifest',"$runner\runner.json",'-Suite','normal','-Mode','interactive'),
        @('-Action','refresh','-Manifest',"$runner\runner.json",'-Suite','normal','-SessionId','7'),
        @('-Action','inspect','-Project','sample','-Suite','smoke','-SessionId','7'),
        @('-Action','resume','-JobId',('a'*32)),
        @('-Action','resume','-JobId',('a'*32),'-SessionId',"$here"),
        @('-Action','probe','-Mode','assisted'),
        ($run + @('-Command','unused'))
    )) {
        $null = Call-Entry $tokens 1
        Require (![IO.File]::Exists("$runner\called")) "Unsafe arguments forwarded: $tokens"
    }
    $detail = Call-Entry ($run + @('-Mode','interactive','-ExistingOnly','-SessionId',"$($here+1)")) 1
    Require ($detail -like '*-Mode interactive*-ExistingOnly*-Mode interactive -SessionId*alone to wait*' -and
        ![IO.File]::Exists("$runner\called")) 'Missing corrective guidance, or an unsafe call was forwarded.'
    Write-Output 'PASS no dispatch on missing configuration, caller session or invalid arguments'

    $reply = Call-Entry $run 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq 'run --project example --suite smoke --desktop managed --wait 0') 'Unexpected default arguments.'
    $reply = Call-Entry ($run + @('-RequireAutoApproval')) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq 'run --project example --suite smoke --approval auto --desktop managed --wait 0') 'Lost the approval guard.'
    $reply = Call-Entry ($run + @('-Mode','interactive','-SessionId',"$($here+1)")) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "run --project example --suite smoke --mode interactive --session $($here+1) --wait 0") 'Bad interactive guidance.'
    $key=[guid]::NewGuid().ToString('N')
    $reply=Call-Entry ($run + @('-RequestId',$key,'-WaitSeconds','2')) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "run --project example --suite smoke --request-id $key --desktop managed --wait 2") 'Idempotency key lost.'
    $null=Call-Entry @('-Action','queue','-RequestId',$key) 1
    $null=Call-Entry ($run + @('-RequestId',('0'*32))) 1
    foreach ($action in 'desktop','release','queue') {
        $reply = Call-Entry @('-Action',$action) 0 | ConvertFrom-Json
        Require (($reply.tokens -join ' ') -ceq $action) 'Unexpected lifecycle parameters.'
    }
    $reply = Call-Entry ($run + @('-ExistingOnly')) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq 'run --project example --suite smoke --desktop existing --wait 0') 'Lost existing-only selection.'
    $manifest = "$runner\runner.json"
    $reply = Call-Entry @('-Action','refresh','-Manifest',$manifest,'-Suite','smoke') 0 | ConvertFrom-Json
    Require ($reply.tokens.Count -eq 5 -and ($reply.tokens -join ' ') -ceq "refresh --project $manifest --suite smoke") 'Refresh changed the selected manifest or added dispatch options.'
    $reply = Call-Entry @('-Action','run','-Manifest',$manifest,'-Suite','smoke','-WaitSeconds','12') 0 | ConvertFrom-Json
    Require ($reply.tokens.Count -eq 9 -and $reply.tokens[2] -ceq $manifest -and $reply.tokens[-1] -eq '12') 'Manifest path was split or lost.'
    $id = [guid]::NewGuid().ToString('N')
    $reply = Call-Entry @('-Action','status','-JobId',$id) 17 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "status $id") 'Status ID changed.'
    $invalid = Call-Entry @('-Action','wait','-JobId',$id) 1
    Require ($invalid -like '*Unexpected status ID*') 'An unbound reply was treated as a notification.'
    $reply = Call-Entry @('-Action','stop','-JobId',$id) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "stop $id") 'Stop must only forward the job ID.'
    $reply = Call-Entry @('-Action','cancel','-JobId',$id) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "cancel $id") 'Cancellation ID changed.'
    $remote = $here + 1
    $reply = Call-Entry @('-Action','inspect','-Project','example','-Suite','smoke') 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq 'inspect --project example --suite smoke') 'Inspect changed selectors.'
    foreach ($mode in 'auto','interactive','assisted') {
        $reply = Call-Entry ($run + @('-Mode',$mode)) 0 | ConvertFrom-Json
        Require (($reply.tokens -join ' ') -ceq "run --project example --suite smoke --mode $mode --wait 0") 'Incorrect mode selection.'
    }
    $reply = Call-Entry @('-Action','resume','-JobId',$id,'-SessionId',"$remote",'-WaitSeconds','12') 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "resume $id --session $remote --wait 12") 'Resume selection changed.'
    $reply = Call-Entry ($run + @('-Mode','interactive','-SessionId',"$remote",'-PromptForCleanup')) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "run --project example --suite smoke --mode interactive --cleanup prompt --session $remote --wait 0") 'Missing opt-in notice.'
    $reply = Call-Entry @('-Action','resume','-JobId',$id,'-SessionId',"$remote",'-PromptForCleanup') 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "resume $id --cleanup prompt --session $remote --wait 0") 'Resume dropped the notice.'
    $confirmArgs=$run+@('-Mode','interactive','-SessionId',"$remote",'-ConfirmCleanup','Sample.exe','-CleanupDescription','My test window')
    $detail=Call-Entry $confirmArgs 1
    Require ($detail -like '*Update the runner to v0.2.11*') 'Missing helper accepted.'
    $helper="$runner\RdpCleanup.exe"
    Add-Type -TypeDefinition '[assembly:System.Reflection.AssemblyVersion("0.2.10.0")] public class OldReview { public static void Main() {} }' -OutputAssembly $helper -OutputType WindowsApplication
    $detail=Call-Entry $confirmArgs 1
    Require ($detail -like '*Update the runner to v0.2.11*') 'A helper with automatic consent prompts was accepted.'
    [IO.File]::Delete($helper)
    . "$kit\scripts\runner\AutoDesktop.ps1"
    New-RdpDesktopBinary $helper -ExitReview
    $reply=Call-Entry $confirmArgs 0|ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "run --project example --suite smoke --mode interactive --cleanup confirm --cleanup-app Sample.exe --cleanup-description My test window --session $remote --wait 0") 'Confirmation fields dropped.'
    'PASS inspection, mode and resume select a closed action and forward no unrelated flags'
    $reply = Call-Entry @('-Action','probe','-SessionId',"$remote",'-WaitSeconds','4','-InstallRoot',$runner) 3 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "probe --session $remote --wait 4") 'Probe options changed.'
    Write-Output 'PASS argument boundaries, job IDs, JSON and nonzero exit codes survive the wrapper'

    [IO.File]::WriteAllText("$runner\rdp-test.ps1",@'
if ($args.Count -ne 2 -or $args[0] -cne 'status') { throw 'Wait can only request an existing status.' }
ConvertTo-Json -InputObject @{id=$args[1];state='waitingForUser';exitCode=$null;dispatched=$false}
exit 4
'@)
    $reply = Call-Entry @('-Action','wait','-JobId',$id,'-Until','started','-WaitSeconds','1') 4 | ConvertFrom-Json
    Require ($reply.id -ceq $id -and $reply.state -ceq 'waitingForUser' -and !$reply.waitExpired) 'Unexpected wait for operator.'
    'PASS waiting for a receipt stops at a human decision without resuming the job'
    $reviewRoot="$runner\review"
    [void][IO.Directory]::CreateDirectory($reviewRoot)
    [IO.File]::WriteAllText("$runner\rdp-test.ps1",@'
if ($args.Count -ne 2 -or $args[0] -cne 'status') { throw 'Unexpected dispatch.' }
$requested=[DateTime]::UtcNow
if ([IO.File]::Exists("$PSScriptRoot\review\expired")) { $requested=$requested.AddSeconds(-21) }
ConvertTo-Json -Depth 6 -InputObject @{id=$args[1];state='running';jobDirectory="$PSScriptRoot\review";exitCode=$null
    activity=@{id=$args[1];interactive=$true;rootExitCode=0;rootExitedAt=$requested.AddSeconds(-1).ToString('o');reviewRequestedAt=$requested.ToString('o')}}
exit 0
'@)
    $marker=[IO.File]::Open("$reviewRoot\finish.claim",'CreateNew','Write','None')
    $reviewArgs=@('-Action','wait','-Until','review','-JobId',$id,'-WaitSeconds','0')
    try {
        $reply=Call-Entry $reviewArgs 0|ConvertFrom-Json
        Require ($reply.reviewPending -and $reply.state -eq 'running' -and $reply.id -ceq $id) 'Live prompt notification lost.'
        $normal=Call-Entry @('-Action','wait','-JobId',$id,'-WaitSeconds','0') 0|ConvertFrom-Json
        Require (!$normal.reviewPending -and $normal.state -eq 'running') 'Ordinary wait changed behavior.'
        [IO.File]::WriteAllText("$reviewRoot\expired",'')
        $stale=Call-Entry $reviewArgs 0|ConvertFrom-Json
        Require (!$stale.reviewPending -and $stale.state -eq 'running') 'Expired review still signalled despite its deadline.'
        [IO.File]::Delete("$reviewRoot\expired")
    } finally { $marker.Dispose() }
    $reply=Call-Entry $reviewArgs 0|ConvertFrom-Json
    Require (!$reply.reviewPending -and $reply.state -eq 'running') 'Closed review produced a stale notification.'
    'PASS review wait observes the live lease without acting on UAC or replaying a closed prompt'
} finally {
    $env:RDP_TEST_RUNNER_HOME = $previous
    $resolved = (Get-Item -LiteralPath $root).FullName
    if ([IO.Path]::GetDirectoryName($resolved) -ieq $temp -and [IO.Path]::GetFileName($resolved) -ceq $leaf) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
