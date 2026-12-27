#requires -Version 5.1
# No task registration, live dispatch or desktop input. Only a synthetic CLI receives test arguments.
$ErrorActionPreference = 'Stop'
$source = Split-Path $PSScriptRoot -Parent
$installer = Join-Path $source 'Install-Skill.ps1'
. "$PSScriptRoot\..\Common.ps1"
$shell = Get-RdpPowerShell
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
    Require ($all.Count -eq 52 -and (Test-Path "$kit\scripts\runner\External.ps1") -and
        (Test-Path "$kit\scripts\runner\Invoke-ConsoleTest.ps1")) 'Unexpected kit size.'
    foreach ($file in 'StartupObservation.cs','StartupManager.cs','StartupFilter.cs','Set-PicPickStartup.ps1',
        'Restore-PicPickStartup.cmd','PicPickStartup.cs','Get-StartupDiagnostics.ps1','Viewer.cs','Set-DesktopIdle.ps1',
        'Dispatch.cs','Launch.cs','Queue.ps1','Set-AutoApproval.ps1','Install-Runner.ps1','ExitReview.cs',
        'ProcessActivity.cs','Observation.cs','JobView.cs','ViewClient.cs','Group.ps1','LegacyGroup.ps1') {
        Require (Test-Path -LiteralPath "$kit\scripts\runner\$file" -PathType Leaf) "Missing runner file $file."
    }
    foreach ($script in 'Start-RdpMcp.ps1','McpServer.cs','McpTools.cs') {
        Require (Test-Path -LiteralPath "$kit\scripts\$script" -PathType Leaf) "Missing MCP file $script."
    }
    foreach ($file in $all) {
        $relative = $file.FullName.Substring($kit.Length + 1)
        Require (($relative -cin 'LICENSE','scripts\runner\Restore-ConsoleStartup.cmd','scripts\runner\Restore-PicPickStartup.cmd','scripts\runner\Restore-Startup.cmd' -or $file.Extension -in '.md','.yaml','.ps1','.cs') -and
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
    $group = @('-Action','group','-Project','example','-RequestId',('b'*32))
    $batch = $group+@('-Suites','@probe,smoke,smoke','-BudgetSeconds','120')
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
        @('-Action','status','-JobId',('a'*32),'-Screenshot'),
        @('-Action','observe'),
        @('-Action','observe','-JobId',('0'*32)),
        @('-Action','observe','-JobId',('a'*32),'-SessionId','7'),
        @('-Action','observe','-JobId',('a'*32),'-WaitSeconds','10'),
        @('-Action','observe','-JobId',('a'*32),'-ExistingOnly'),
        @('-Action','view'),
        @('-Action','view','-JobId',('0'*32)),
        @('-Action','view','-JobId',('a'*32),'-Screenshot'),
        @('-Action','view','-JobId',('a'*32),'-SessionId','7'),
        @('-Action','view','-JobId',('a'*32),'-WaitSeconds','10'),
        ($batch + @('-SessionId','7')),
        ($batch + @('-Mode','interactive')),
        ($batch + @('-Suite','smoke')),
        ($batch + @('-Manifest',"$runner\runner.json")),
        ($batch + @('-RequireAutoApproval')),
        ($group + @('-Suites','smoke,smoke')),
        ($group + @('-BudgetSeconds','5')),
        ($group + @('-BudgetSeconds','4','-Suites','smoke,smoke')),
        ($group + @('-BudgetSeconds','1801','-Suites','smoke,smoke')),
        ($group + @('-BudgetSeconds','120','-Suites','smoke')),
        ($group + @('-BudgetSeconds','120','-Suites','a,b,c,d,e,f,g,h,i')),
        ($group + @('-BudgetSeconds','120','-Suites','a,,b')),
        ($group + @('-BudgetSeconds','120','-Suites','smoke,@probe')),
        ($group + @('-BudgetSeconds','120','-Suites','@probe,..\smoke')),
        ($group + @('-BudgetSeconds','120','-Suites','smoke,NUL')),
        @('-Action','group','-Project','example','-Suites','smoke,smoke','-BudgetSeconds','5'),
        ($run + @('-Suites','smoke,smoke')),
        ($run + @('-BudgetSeconds','5')),
        @('-Action','wait'),
        @('-Action','wait','-JobId','..\other'),
        @('-Action','wait','-JobId',('A'*32)),
        @('-Action','wait','-JobId',('a'*32),'-SessionId','7'),
        @('-Action','wait','-JobId',('a'*32),'-ExistingOnly'),
        @('-Action','wait','-JobId',('a'*32),'-RequestId',('b'*32)),
        @('-Action','wait','-JobId',('a'*32),'-Until','queued'),
        @('-Action','status','-JobId',('a'*32),'-Until','started'),
        @('-Action','projects','-WaitSeconds','2'),
        @('-Action','queue','-Impact','blocking'),
        @('-Action','queue','-UserUrgency','urgent'),
        @('-Action','prioritize','-JobId',('0'*32)),
        @('-Action','prioritize','-JobId',('a'*32),'-UserUrgency','urgent'),
        @('-Action','prioritize','-JobId',('a'*32),'-SessionId','3'),
        @('-Action','wait','-JobId',('a'*32),'-Until','reminder','-UserUrgency','urgent'),
        @('-Action','cancel','-JobId',('a'*32),'-NeededBy','2030-01-01T12:00:00Z'),
        @('-Action','review','-JobId',('a'*32),'-Impact','background'),
        @('-Action','release','-ExistingOnly'),
        @('-Action','desktop','-SessionId','7'),
        ($run + @('-Mode','auto','-SessionId',"$($here+1)")),
        ($run + @('-Mode','interactive','-ExistingOnly')),
        ($run + @('-RequireAutoApproval','-Mode','assisted')),
        ($run + @('-RequireAutoApproval','-SessionId',"$($here+1)")),
        ($run + @('-RequireAutoApproval','-ExistingOnly')),
        @('-Action','probe','-RequireAutoApproval'),
        @('-Action','probe','-PromptForCleanup'),
        @('-Action','allowHandoff'),
        @('-Action','pause','-JobId',[guid]::NewGuid().ToString('N')),
        ($run + @('-HighLoadApps','Sample.exe')),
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
    $reply=ConvertFrom-RdpJson (Call-Entry @('-Action','status','-JobId',$id,'-Impact','Blocking','-NeededBy','2030-01-01T12:00:00+08:00') 17)
    Require (($reply.tokens -join ' ') -ceq "status $id --impact blocking --needed-by 2030-01-01T12:00:00+08:00") 'Status hints'
    $reply=ConvertFrom-RdpJson (Call-Entry @('-Action','status','-JobId',$id,'-Impact','background','-UserUrgency','Urgent') 17)
    Require (($reply.tokens -join ' ') -ceq "status $id --impact background --user-urgency urgent") 'Explicit user urgency lost'
    'PASS timing hints reach a specific job but never a queue mutation or cleanup decision'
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
    $confirmArgs=$run+@('-Mode','interactive','-SessionId',"$remote",'-ConfirmCleanup','Sample.exe','-CleanupDescription','My test window')
    $detail=Call-Entry $confirmArgs 1
    Require ($detail -like '*Update the runner to v0.2.20*') 'Missing helper accepted.'
    $helper="$runner\RdpCleanup.exe"
    . "$kit\scripts\runner\AutoDesktop.ps1"
    $observe=@('-Action','observe','-JobId',$id)
    $detail=Call-Entry $observe 1
    Require ($detail -like '*Update the runner to v0.3.11*') 'Missing observation support accepted.'
    $view=@('-Action','view','-JobId',$id)
    foreach ($request in $view,$batch) {
        $detail=Call-Entry $request 1
        Require ($detail -like '*Update the runner to v0.3.12*') 'Missing viewer or group support accepted.'
    }
    $legacy=@('-Action','group','-Project','framerai','-RequestId',('d'*32))
    $prebuilt=@('-PrebuiltSnapshot',('a'*32))
    $onDemand=@('-OnDemandSnapshot',('e'*32))
    $pairArgs=$legacy+$prebuilt+$onDemand
    New-RdpFrameworkImage "$runner\RdpCore.dll" @('[assembly:System.Reflection.AssemblyVersion("0.3.12.0")] public class PriorCore {}') -Target library
    $detail=Call-Entry ($pairArgs+@('-BudgetSeconds','30')) 1
    Require ($detail -like '*Update the runner to v0.3.13*') 'A comparison reached an incompatible runner.'
    $async=@('-Action','compare','-RequestId',('d'*32),'-BudgetSeconds','30')+$prebuilt+$onDemand
    $detail=Call-Entry $async 1
    Require ($detail -like '*Update the runner to v0.3.14*') 'MCP could use a runner without pair approval checks.'
    foreach ($extra in @('-Project','framerai'),@('-SessionId','2'),@('-Suites','a,b'),@('-WaitSeconds','0')) {
        $detail=Call-Entry ($async+$extra) 1
        Require ($detail -notlike '*Update the runner*') 'Unexpected comparison options reached the runner.'
    }
    'PASS approved comparisons reject older runners and extra parameters'
    $queuedGroup=$batch.Clone()
    $queuedGroup[1]='submitGroup'
    $detail=Call-Entry $queuedGroup 1
    Require ($detail -like '*Update the runner to v0.3.16*') 'Async groups reached an incompatible runner.'
    $external=@('-Project','example','-Suite','smoke','-SessionId','3')
    $pinned=$external+@('-Snapshot',('c'*64),'-RequestId',$id)
    $detail=Call-Entry (@('-Action','submitExternal')+$pinned) 1
    Require ($detail -like '*Update the runner to v0.3.17*') 'External request reached an old runner.'
    $reply=Call-Entry $view 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "view $id") 'Viewer changed the job ID or leaked options.'
    'PASS opening the viewer forwards only the original ID to a compatible runner'
    foreach ($request in $batch,($group+@('-Suites','a,b','-BudgetSeconds','5')),($group+@('-Suites','a,b,c,d,e,f,g,h','-BudgetSeconds','1800'))) {
        $reply=Call-Entry $request 0 | ConvertFrom-Json
        Require (($reply.tokens -join ' ') -ceq "group --project example --suites $($request[7]) --budget-seconds $($request[9]) --request-id $($request[5])") 'Group identity, budget or suite order changed.'
    }
    'PASS groups retain repeated names, optional first probe, budget bounds and one request ID'
    [IO.File]::Delete("$runner\RdpCore.dll")
    New-RdpCoreBinary "$runner\RdpCore.dll"
    $reply=Call-Entry $queuedGroup 0|ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "submitgroup --project example --suites @probe,smoke,smoke --budget-seconds 120 --request-id $($batch[5])") 'Async group identity changed.'
    $null=Call-Entry ($queuedGroup+@('-SessionId','2')) 1
    $null=Call-Entry ($queuedGroup+$prebuilt+$onDemand) 1
    'PASS async groups require the current runner and exclude comparison and desktop overrides'
    $submit=@('-Action','submitExternal')+$pinned
    $reply=Call-Entry $submit 0|ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "submitexternal --project example --suite smoke --session 3 --snapshot $('c'*64) --request-id $id") 'External binding changed.'
    foreach ($extra in @('-RequireAutoApproval'),@('-CleanupPaths','scope.exe'),@('-WaitSeconds','5'),@('-Mode','auto')) {
        $null=Call-Entry ($submit+$extra) 1
    }
    $null=Call-Entry (@('-Action','preflight')+$pinned) 1
    $null=Call-Entry (@('-Action','preview','-JobId',$id,'-SessionId','3')) 1
    $null=Call-Entry ($run+@('-Snapshot',('c'*64))) 1
    'PASS external controls reject authority changes, mixed arguments and managed fallback'
    [IO.File]::Delete("$runner\called")
    $limit=@('-BudgetSeconds','1200')
    foreach ($tokens in @(
        ($legacy+$limit+$prebuilt),
        ($legacy+$limit+$onDemand),
        ($legacy+$limit+$prebuilt+@('-OnDemandSnapshot',$prebuilt[1])),
        ($legacy+$limit+$prebuilt+@('-OnDemandSnapshot',('0'*32))),
        ($legacy+$limit+$onDemand+@('-PrebuiltSnapshot',('A'*32))),
        ($legacy+$limit+$onDemand+@('-PrebuiltSnapshot','..\sample')),
        ($group+$limit+$prebuilt+$onDemand),
        ($run+$prebuilt),
        ($pairArgs+@('-BudgetSeconds','29')),
        ($pairArgs+@('-BudgetSeconds','1801')),
        ($pairArgs+$limit+@('-Suites','smoke,smoke')),
        ($pairArgs+$limit+@('-SessionId',"$remote")),
        ($pairArgs+$limit+@('-Mode','auto'))
    )) {
        $null=Call-Entry $tokens 1
        Require (![IO.File]::Exists("$runner\called")) "Invalid comparison dispatched: $tokens"
    }
    foreach ($budget in '30','1800') {
        $reply=Call-Entry ($legacy+$onDemand+$prebuilt+@('-BudgetSeconds',$budget)) 0 | ConvertFrom-Json
        Require (($reply.tokens -join ' ') -ceq "group --project framerai --prebuilt-snapshot $($prebuilt[1]) --on-demand-snapshot $($onDemand[1]) --budget-seconds $budget --request-id $($legacy[5])") 'Comparison changed snapshot roles or dispatch options.'
    }
    'PASS legacy comparisons require support, two distinct bound IDs, a shared budget and no ordinary suite options'
    $reply=Call-Entry $observe 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "observe $id") 'Default observation requested a screenshot.'
    $reply=Call-Entry ($observe+@('-Screenshot')) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "observe $id --screenshot") 'Lost explicit screenshot request.'
    'PASS observation uses only the original ID with optional screenshot and requires a compatible runner'
    New-RdpFrameworkImage $helper @('[assembly:System.Reflection.AssemblyVersion("0.2.19.0")] public class OldReview { public static void Main() {} }')
    $detail=Call-Entry $confirmArgs 1
    Require ($detail -like '*Update the runner to v0.2.20*') 'An old helper was accepted.'
    $detail=Call-Entry @('-Action','recover') 1
    Require ($detail -like '*Update the runner to v0.2.20*') 'Recovery reached an old installation.'
    [IO.File]::Delete($helper)
    New-RdpDesktopBinary $helper -ExitReview
    $paths='D:\Sample A\First.exe|D:\Sample B\Second.exe'
    $opts=@('-JobId',$id,'-LaunchPaths',$paths)
    $digest='A'*64
    $reply=Call-Entry (@('-Action','prepareLaunch')+$opts) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "preparelaunch $id --paths $paths") 'Launch preview changed.'
    $reply=Call-Entry (@('-Action','launch','-LaunchId',$digest)+$opts) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "launch $id --paths $paths --launch-id $digest") 'Launch confirmation binding changed.'
    $reply=Call-Entry (@('-Action','prepareLaunch','-ForegroundLast')+$opts) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "preparelaunch $id --paths $paths --foreground-last") 'Foreground preview changed.'
    $reply=Call-Entry (@('-Action','launch','-ForegroundLast','-LaunchId',$digest)+$opts) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "launch $id --paths $paths --launch-id $digest --foreground-last") 'Foreground selection not forwarded.'
    $null=Call-Entry ($run+@('-ForegroundLast')) 1
    $null=Call-Entry @('-Action','status','-JobId',$id,'-ForegroundLast') 1
    'PASS foreground choice only applies to the preview and matching launch'
    $null=Call-Entry (@('-Action','launch')+$opts) 1
    $null=Call-Entry (@('-Action','prepareLaunch','-LaunchId',$digest)+$opts) 1
    $null=Call-Entry ($run+@('-LaunchPaths',$paths)) 1
    $null=Call-Entry (@('-Action','launch','-LaunchId',$digest,'-SessionId',"$remote")+$opts) 1
    $reply = Call-Entry ($run + @('-Mode','interactive','-SessionId',"$remote",'-PromptForCleanup')) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "run --project example --suite smoke --mode interactive --cleanup prompt --session $remote --wait 0") 'Missing opt-in notice.'
    $reply = Call-Entry @('-Action','resume','-JobId',$id,'-SessionId',"$remote",'-PromptForCleanup') 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "resume $id --cleanup prompt --session $remote --wait 0") 'Resume dropped the notice.'
    $reply=Call-Entry $confirmArgs 0|ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "run --project example --suite smoke --mode interactive --cleanup confirm --cleanup-app Sample.exe --cleanup-description My test window --session $remote --wait 0") 'Confirmation fields dropped.'
    $offer=[guid]::NewGuid().ToString('N')
    $consoleBatch=[guid]::NewGuid().ToString('N')
    $reply=Call-Entry @('-Action','review','-JobId',$id,'-OfferId',$offer,'-Choice','showConsoleUac','-BatchId',$consoleBatch) 0|ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "review $id --offer $offer --choice showConsoleUac --batch $consoleBatch") 'Console consent lost its exact batch.'
    $null=Call-Entry @('-Action','status','-JobId',$id,'-Choice','showConsoleUac') 1
    'PASS explicit console consent belongs to review only'
    $paths=(Join-Path $root 'First.exe')+'|'+(Join-Path $root 'Other Window.exe')
    $pair=@('-CleanupPaths',$paths,'-CleanupDescription','Window pair')
    $cliPair=$run+@('-Mode','interactive','-SessionId',"$remote")+$pair
    $reply=Call-Entry $cliPair 0|ConvertFrom-Json
    Require ($reply.tokens -ccontains $paths -and $reply.tokens -ccontains 'paths') 'One run list was not preserved as one argument.'
    $reply=Call-Entry (@('-Action','resume','-JobId',$id,'-SessionId',"$remote")+$pair) 0|ConvertFrom-Json
    Require ($reply.tokens -ccontains $paths -and $reply.tokens[0] -eq 'resume') 'Lost temporary scope on resume.'
    $reply=Call-Entry ($confirmArgs+@('-CleanupGraceSeconds','0')) 0|ConvertFrom-Json
    Require (($reply.tokens -join ' ') -like '*--cleanup-grace 0 --session *') 'Lost explicit immediate handoff.'
    $reply=Call-Entry (@('-Action','resume','-JobId',$id,'-SessionId',"$remote")+$pair+@('-CleanupGraceSeconds','75')) 0|ConvertFrom-Json
    Require (($reply.tokens -join ' ') -like '*--cleanup-grace 75 --session *') 'Lost per-run handoff period.'
    $null=Call-Entry ($run+@('-CleanupGraceSeconds','1')) 1
    $null=Call-Entry ($cliPair+@('-CleanupGraceSeconds','301')) 1
    'PASS cleanup grace is bounded, optional and forwarded only with an exit target'
    foreach ($tracked in @($confirmArgs,(@('-Action','resume','-JobId',$id,'-SessionId',"$remote")+$pair))) {
        $reply=Call-Entry ($tracked+@('-TrackDelivery')) 0 | ConvertFrom-Json
        Require (($reply.tokens -join ' ') -like '*--delivery tracked*') 'Tracked delivery was dropped.'
    }
    $null=Call-Entry ($run+@('-TrackDelivery')) 1
    $reply=Call-Entry @('-Action','claim','-JobId',$id) 0 | ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "claim $id") 'Claim should not wait or dispatch.'
    $null=Call-Entry @('-Action','claim') 1
    $null=Call-Entry @('-Action','claim','-JobId',$id,'-Choice','showUac','-OfferId',$offer) 1
    'PASS opt-in delivery requires specific cleanup targets and claim carries no decision'
    $null=Call-Entry ($cliPair+@('-ConfirmCleanup','First.exe')) 1
    $null=Call-Entry ($cliPair+'-PromptForCleanup') 1
    $null=Call-Entry ($run+$pair) 1
    $null=Call-Entry (@('-Action','review','-JobId',$id,'-OfferId',$offer,'-Choice','showUac')+$pair) 1
    'PASS per-run paths only cross the interactive run or resume boundary and cannot be supplied with a review'
    $recover=@('-Action','recover')
    $reply=Call-Entry $recover 0 |ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq 'recover --wait 7200') 'Recovery default changed.'
    $reply=Call-Entry ($recover+@('-WaitSeconds','0')) 0 |ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq 'recover --wait 0') 'Read-only recovery became a wait.'
    $null=Call-Entry ($recover+@('-WaitSeconds','7201')) 1
    $null=Call-Entry ($recover+@('-JobId',$id)) 1
    $null=Call-Entry ($recover+@('-SessionId',"$remote")) 1
    $null=Call-Entry ($recover+@('-Choice','showUac','-OfferId',$offer)) 1
    $null=Call-Entry ($recover+@('-Project','demo','-Suite','check')) 1
    'PASS recovery has a bounded wait and accepts neither target selectors nor permission'
    $idle=@('-Action','wait','-JobId',$id,'-Until','reminder','-WaitSeconds','30')
    $reply=Call-Entry $idle 0 |ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "remind $id --wait 30") 'Reminder must only wait on the original ID.'
    $null=Call-Entry ($idle+@('-Choice','showUac','-OfferId',$offer)) 1
    $null=Call-Entry ($idle+@('-SessionId',"$remote")) 1
    'PASS reminder wait is separate from review and cannot pass a decision or select a desktop'
    $review=@('-Action','review','-JobId',$id,'-OfferId',$offer)
    $ack=@('-Action','delivered','-JobId',$id,'-OfferId',$offer)
    $reply=Call-Entry $ack 0|ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "delivered $id --offer $offer") 'Mismatched delivery.'
    $null=Call-Entry ($ack+@('-Choice','showUac')) 1
    $null=Call-Entry ($ack+@('-SessionId',"$remote")) 1
    $null=Call-Entry ($ack+@('-BatchId',$offer)) 1
    $null=Call-Entry @('-Action','delivered','-JobId',$id) 1
    $batch=[guid]::NewGuid().ToString('N')
    $reply=Call-Entry ($review+@('-Choice','showUac','-BatchId',$batch)) 0|ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "review $id --offer $offer --choice showUac --batch $batch") 'Batch changed.'
    $retry='-RetryAfterApprovalTimeout'
    $reply=Call-Entry ($review+@('-Choice','showConsoleUac','-BatchId',$batch,$retry)) 0|ConvertFrom-Json
    Require (($reply.tokens -join ' ') -ceq "review $id --offer $offer --choice showConsoleUac --batch $batch --retry-after-approval-timeout") 'Retry changed scope.'
    $null=Call-Entry ($review+@('-Choice','keep',$retry)) 1
    $null=Call-Entry @('-Action','status','-JobId',$id,$retry) 1
    'PASS pre-execution retry cannot change a keep decision or accompany a status read'
    $null=Call-Entry ($review+@('-Choice','keep','-BatchId',$batch)) 1
    'PASS delivery accepts only claim references while batch review requires an explicit show decision'
    $null=Call-Entry $review 1
    $null=Call-Entry ($review+@('-Choice','yes')) 1
    $null=Call-Entry ($review+@('-Choice','showUac','-SessionId',"$remote")) 1
    $null=Call-Entry ($run+@('-Choice','showUac','-OfferId',$offer)) 1
    foreach ($choice in 'keep','showUac') {
        $reply=Call-Entry ($review+@('-Choice',$choice)) 0|ConvertFrom-Json
        Require (($reply.tokens -join ' ') -ceq "review $id --offer $offer --choice $choice") 'Choice not scoped to original offer.'
    }
    'PASS review requires an explicit decision and passes no caller-supplied process, session or command'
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
    [IO.File]::WriteAllText("$runner\rdp-test.ps1",@'
if ($args.Count -ne 2 -or $args[0] -cne 'status') { throw 'Unexpected dispatch.' }
ConvertTo-Json -Depth 6 -InputObject @{id=$args[1];state='passed';exitCode=0;reviewPending=$true
    exitReview=@{state='awaitingChoice';offerId='12345678123456781234567812345678'}}
exit 0
'@)
    $reply=Call-Entry @('-Action','wait','-Until','review','-JobId',$id,'-WaitSeconds','1') 0|ConvertFrom-Json
    Require ($reply.reviewPending -and $reply.state -eq 'passed' -and $reply.id -ceq $id) 'Review must return the completed receipt.'
    'PASS review wait reads an offer without opening Windows consent'
} finally {
    $env:RDP_TEST_RUNNER_HOME = $previous
    $resolved = (Get-Item -LiteralPath $root).FullName
    if ([IO.Path]::GetDirectoryName($resolved) -ieq $temp -and [IO.Path]::GetFileName($resolved) -ceq $leaf) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
