#requires -Version 7.6
# Local lab helpers. No installation, task registration, or automatic fallback to a host desktop.
function Get-LabPackage([switch]$Optional) {
    try{$apps=@(Get-AppxPackage -Name MicrosoftWindows.WindowsSandbox -ErrorAction Stop)}
    catch{
        # Treat an unreadable inventory differently from a verified missing
        # or unsupported package. Only a pre-claim pump may defer this read.
        $_.Exception.Data['sandboxWait']='sandboxServiceUnavailable'
        throw
    }
    if(!$apps.Count){
        if($Optional){return}
        throw 'sandboxPackageMissing'
    }
    if ($apps.Count -ne 1 -or $apps[0].Version -ne '0.8.114.0' -or $apps[0].Status -ne 'Ok' -or $apps[0].PublisherId -ne 'cw5n1h2txyewy') {
        throw 'sandboxPackageUnsupported'
    }
    $apps[0]
}

function Invoke-Wsb([string[]]$Arguments,[int]$Timeout=40) {
    $info=[Diagnostics.ProcessStartInfo]::new($cli)
    $info.UseShellExecute=$false
    $info.CreateNoWindow=$true
    $info.RedirectStandardOutput=$info.RedirectStandardError=$true
    foreach($arg in $Arguments){$info.ArgumentList.Add($arg)}
    $info.ArgumentList.Add('--raw')
    $clock=[Diagnostics.Stopwatch]::StartNew()
    $limit=$Timeout*1000L
    $p=[Diagnostics.Process]::Start($info)
    $reads=[Threading.CancellationTokenSource]::new()
    try {
        $stdout=$p.StandardOutput.ReadToEndAsync($reads.Token)
        $stderr=$p.StandardError.ReadToEndAsync($reads.Token)
        # A descendant can inherit either pipe after the CLI exits. Give
        # both streams only the remainder of the original RPC deadline.
        $exited=$p.WaitForExit([int][math]::Max(0L,$limit-$clock.ElapsedMilliseconds))
        if (!$exited -or ![Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout,$stderr),
                [int][math]::Max(0L,$limit-$clock.ElapsedMilliseconds))) {
            $reads.Cancel()
            if(!$exited -and !$p.HasExited){$p.Kill()}
            throw [TimeoutException]::new("Timeout in wsb $($Arguments[0]). Check the sandbox ID before any further action.")
        }
        if ($p.ExitCode) {
            $message="wsb $($Arguments[0]) failed ($($p.ExitCode)). $($stderr.Result) $($stdout.Result)"
            if($p.ExitCode -eq -2146233088 -and $message.Contains('StatusCode="Cancelled"') -and
               $message.Contains('System.OperationCanceledException')){
                throw [OperationCanceledException]::new($message)
            }
            throw $message
        }
        if ($stdout.Result.Trim()) {ConvertFrom-Json -InputObject $stdout.Result}
    }finally{$reads.Dispose();$p.Dispose()}
}

function Get-LabInstances([scriptblock]$CanRetry) {
    # The server can exit while a read is connecting. Never replay start, stop or guest input.
    try {$all=Invoke-Wsb @('list') 10}
    catch [TimeoutException],[OperationCanceledException] {
        if($CanRetry -and !(& $CanRetry)){throw}
        $all=Invoke-Wsb @('list') 10
    }
    if ($all.WindowsSandboxEnvironments -isnot [array] -or @($all.WindowsSandboxEnvironments | Where-Object { $_.Id -isnot [string] -or !$_.Id }).Count) {throw 'Unexpected Windows Sandbox list response.'}
    $all.WindowsSandboxEnvironments
}

# On 0.8.114.0 the old server can still accept a connection just as it goes
# away, about ten seconds after a stop. This host-only hint grants no ownership.
function Get-LabServer {
    $path=Join-Path (Split-Path -Parent $cli) 'WindowsSandboxServer.exe'
    $servers=[Diagnostics.Process]::GetProcessesByName('WindowsSandboxServer')
    $selected=$null
    try{
        $matches=@($servers | Where-Object {$_.SessionId -eq $caller.Session -and $_.Path -ieq $path})
        if($matches.Count -eq 1){$selected=$matches[0];return $selected}
    }finally{
        foreach($server in $servers){if(![object]::ReferenceEquals($server,$selected)){$server.Dispose()}}
    }
}

function Save-LabRelease {
    $server=$null
    try {
        $tick=[Environment]::TickCount64
        $server=Get-LabServer
        if(!$server){return}
        $path=Join-Path $base 'last-release.json'
        Write-RdpJson $path ([ordered]@{
            tick=$tick;serverPid=$server.Id;created=$server.StartTime.ToUniversalTime().ToFileTimeUtc()
        }) -Replace:([IO.File]::Exists($path))
    }catch{
        # A disappearing server or an unavailable hint must not undo a verified stop.
        $state.releaseHintUnavailable=$true
    }finally{if($server){$server.Dispose()}}
}

function Wait-LabServerHandoff {
    if($state.startGuard){return}
    $server=$null
    try {
        $file=[IO.FileInfo]::new((Join-Path $base 'last-release.json'))
        if(!$file.Exists -or $file.Length -gt 1024 -or ($file.Attributes -band [IO.FileAttributes]::ReparsePoint)){return}
        $hint=[IO.File]::ReadAllText($file.FullName)|ConvertFrom-Json -Depth 3 -ErrorAction Stop
        $age=[Environment]::TickCount64-[long]$hint.tick
        if($age -lt 8000 -or $age -ge 11000){return}
        $server=Get-LabServer
        if(!$server -or $server.Id -ne $hint.serverPid -or
           $server.StartTime.ToUniversalTime().ToFileTimeUtc() -ne $hint.created){return}
        $watch=[Diagnostics.Stopwatch]::StartNew()
        $exited=$server.WaitForExit([int](11000-$age))
        $state.startGuard=[ordered]@{ageMs=$age;waitMs=$watch.ElapsedMilliseconds;exited=$exited}
    }catch{
        $state.releaseHintUnavailable=$true
    }finally{if($server){$server.Dispose()}}
    # Callers must still enumerate all instances and validate the returned creation ID.
}

# Code can live in several checkouts. State belongs to the trusted local installation.
function Get-LabBase([string]$Installation) {
    if($Installation -notmatch '\A[A-Za-z]:[\\/]'){throw 'Expected a local runner installation.'}
    $parent=[IO.Path]::GetFullPath($Installation).TrimEnd('\')
    $statePath=[IO.Path]::Combine($parent,'state')
    if((Get-RdpConfiguration).stateRoot -ine $statePath){throw 'Unexpected runner state directory.'}
    $dir=[IO.Path]::GetPathRoot($parent)
    foreach($part in $statePath.Substring($dir.Length).Split('\')){
        $dir=Join-Path $dir $part
        $info=Get-Item -LiteralPath $dir -Force -ErrorAction Stop
        if(!$info.PSIsContainer -or $info.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Linked runner state directory.'}
    }
    $folder=[IO.Directory]::CreateDirectory("$statePath\background")
    if($folder.Attributes -band [IO.FileAttributes]::ReparsePoint){throw 'Linked background state directory.'}
    $folder.FullName
}

function Initialize-LabRoot([string]$Base,[guid]$Id) {
    if ($Id -eq [guid]::Empty -or $Base -ine (Get-LabBase $InstallRoot)) {throw 'Unexpected lab root.'}
    $dir=Join-Path $Base $Id.ToString('N')
    if(Test-Path -LiteralPath $dir){throw 'Lab ID already exists.'}
    (New-Item -ItemType Directory -Path $dir -ErrorAction Stop).FullName
}

function Confirm-LabReady($Ready) {
    if (![object]::Equals($Ready.admin,$false) -or ![object]::Equals($Ready.restricted,$true) -or
        $Ready.integrity -cne 'S-1-16-8192' -or ![object]::Equals($Ready.offline,$true) -or
        $Ready.desktop -cne 'Default' -or ($Ready.session -isnot [long] -and $Ready.session -isnot [int]) -or
        $Ready.session -le 0) {
        throw 'Guest preflight failed.'
    }
}

function New-LabConfig([string]$InputRoot,[string]$OutputRoot,[int]$MemoryMiB){
    $source=[Security.SecurityElement]::Escape($InputRoot)
    $dest=[Security.SecurityElement]::Escape($OutputRoot)
    @"
<Configuration>
  <Networking>Disable</Networking>
  <VGpu>Disable</VGpu>
  <AudioInput>Disable</AudioInput>
  <VideoInput>Disable</VideoInput>
  <ClipboardRedirection>Disable</ClipboardRedirection>
  <PrinterRedirection>Disable</PrinterRedirection>
  <MemoryInMB>$MemoryMiB</MemoryInMB>
  <MappedFolders>
    <MappedFolder><HostFolder>$source</HostFolder><SandboxFolder>C:\LabInput</SandboxFolder><ReadOnly>true</ReadOnly></MappedFolder>
    <MappedFolder><HostFolder>$dest</HostFolder><SandboxFolder>C:\LabOutput</SandboxFolder><ReadOnly>false</ReadOnly></MappedFolder>
  </MappedFolders>
  <LogonCommand><Command>C:\LabInput\SandboxGuest.exe</Command></LogonCommand>
</Configuration>
"@
}
function Test-OrdinarySuiteExecutable($Bound,$Requirements) {
    !$Bound.IsScript -and $Requirements.executionLevel -ceq 'asInvoker' -and
        !$Requirements.requiresAdministrator -and !$Requirements.uiAccess
}

function Test-LabSuite($Bound,$Requirements=(Get-RdpRequirements $Bound)) {
    (Test-OrdinarySuiteExecutable $Bound $Requirements) -and
        !$Bound.HighLoadApps.Count -and !$Requirements.requiresInteraction
}

function Assert-LabSuite($Bound) {
    if (!(Test-LabSuite $Bound)) {
        throw 'Prototype requires an ordinary, unattended asInvoker executable.'
    }
}

function Get-LabApprovalPath($Config,$Project,$Suite,$Sid) {
    $path=(Get-RdpApprovalPath $Config $Project $Suite $Sid)+'.sandbox'
    if((Test-Path -LiteralPath $path) -and ([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint)){
        throw 'Linked sandbox approval.'
    }
    $path
}

function Read-LabApproval($Config,$Project,$Suite,$Sid,$Bound) {
    $path=Get-LabApprovalPath $Config $Project $Suite $Sid
    if(![IO.File]::Exists($path)){return}
    $permit=Read-RdpJson $path
    if($permit.version -ne 1 -or $permit.scope -cne 'sandbox-offline' -or
       $permit.grantId -isnot [string] -or $permit.grantId -cnotmatch '\A[a-f0-9]{32}\z' -or
       $permit.project -isnot [string] -or $permit.project -cne $Project -or
       $permit.suite -isnot [string] -or $permit.suite -cne $Suite -or
       $permit.sid -isnot [string] -or $permit.sid -cne $Sid -or $Sid -ne $Config.targetSid -or
       $permit.runtime -isnot [string] -or $permit.snapshot -isnot [string] -or
       $permit.snapshot -cne $Bound.Snapshot -or $permit.registrationId -isnot [string] -or
       $permit.registrationId -cne $Bound.RegistrationId -or !$Bound.RegistrationId){return}
    $permit
}

function Assert-LabApproval($Record,$Bound,$Sid) {
    if(!$Record.sandboxApproval){return}
    $current=Read-LabApproval (Get-RdpConfiguration) $Record.project $Record.suite $Sid $Bound
    if(!$current -or $Record.sandboxApproval -cne $current.grantId -or
       $current.runtime -cne [string]$Record.vcRuntime){throw 'Sandbox approval missing or changed.'}
}

function Assert-LabRegistration($Record,$Bound,$Sid,[switch]$ForAdmission) {
    if(!$ForAdmission -and !$Record.sandboxApproval){return}
    # Do not rehash the deployed payload on every repeat. The guest already
    # has a private, verified copy. Recheck registration and revocation only.
    $cfg=Get-RdpConfiguration
    $reg=Read-RdpJson (Get-RdpLocalPath (Join-Path $cfg.registryRoot "$($Record.project).json"))
    if($reg.project -cne $Record.project -or $reg.snapshot -cne $Record.snapshot -or
       ($ForAdmission -and ($reg.snapshotRoot -cne $Bound.SnapshotRoot -or $reg.manifest -cne $Bound.ManifestName)) -or
       [IO.Path]::GetFileName($reg.snapshotRoot) -cne $Bound.RegistrationId -or
       $reg.submitterSids -notcontains $Sid){throw 'Sandbox registration changed.'}
}

function Initialize-LabInput($Bound,[string[]]$Ids,[string]$InputRoot,[string]$RuntimeRoot,[switch]$Step,[switch]$TraceQtShortcuts,[Collections.IDictionary]$Timing,[switch]$Isolate) {
    Assert-LabSuite $Bound
    $src=$Bound.SnapshotRoot
    $copy=[IO.Directory]::CreateDirectory("$InputRoot\suite").FullName
    foreach($path in Get-RdpSnapshotFiles $src -IncludeDirectories) {
        if($path.EndsWith('\')){$null=[IO.Directory]::CreateDirectory("$copy\$path")}
        else{[IO.File]::Copy("$src\$path","$copy\$path")}
    }
    if($Timing){$Timing.copied=Get-LabMs}
    # Get-LabInputStamp checks this entire tree once all inputs have been staged.
    $runtime=[ordered]@{}
    if($RuntimeRoot) {
        $null=[IO.Directory]::CreateDirectory("$InputRoot\runtime")
        foreach($file in 'msvcp140.dll','msvcp140_1.dll','msvcp140_2.dll','vcruntime140.dll','vcruntime140_1.dll') {
            $dest="$InputRoot\runtime\$file"
            [IO.File]::Copy("$RuntimeRoot\$file",$dest)
            $sign=Get-AuthenticodeSignature -FilePath $dest
            if ($sign.Status -ne 'Valid' -or $sign.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation,') {
                throw "Unsigned or untrusted VC++ runtime $file"
            }
            $runtime[$file]=(Get-FileHash $dest).Hash
        }
    }
    if($Timing){$Timing.runtime=Get-LabMs}
    $guest='C:\LabInput\suite'
    $envMap=@{}
    foreach($pair in $Bound.Environment.GetEnumerator()) {
        if($pair.Key -in 'PATH','__COMPAT_LAYER'){throw 'Unsupported environment override in this prototype.'}
        $envMap[$pair.Key]=$pair.Value.Replace($src,$guest)
    }
    # Opt-in diagnostics in the disposable guest process only, never log host input.
    if($TraceQtShortcuts){
        $envMap['QT_LOGGING_RULES']='qt.gui.shortcutmap.debug=true'
        $envMap['QT_MESSAGE_PATTERN']='%{time process} %{category} %{message}'
    }
    $plan=@{ids=$Ids;isolate=[bool]$Isolate;trace=[bool]$TraceQtShortcuts;step=[bool]$Step;arguments=[string[]]$Bound.Arguments;environment=$envMap
        executable=$Bound.Executable.Replace($src,$guest);cwd=$Bound.WorkingDirectory.Replace($src,$guest)
        timeout=[math]::Min(180,$Bound.TimeoutSeconds)}
    $plan | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$InputRoot\plan.json" -Encoding utf8NoBOM
    $compiler="$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    $jobSource=if(Test-Path "$PSScriptRoot\JobProcess.cs"){"$PSScriptRoot\JobProcess.cs"}else{"$PSScriptRoot\..\worker\JobProcess.cs"}
    $messages=& $compiler /nologo /target:winexe /platform:x64 /optimize+ /warnaserror+ /codepage:65001 /r:System.Drawing.dll /r:System.Windows.Forms.dll /r:System.Web.Extensions.dll "/out:$InputRoot\SandboxGuest.exe" "$PSScriptRoot\SandboxGuest.cs" "$PSScriptRoot\GuestToken.cs" $jobSource
    if($LASTEXITCODE){throw "Cannot compile guest. $messages"}
    $runtime
}

function Read-LabFile([string]$Path){
    if(![IO.File]::Exists($Path)){return}
    $f=Get-Item -LiteralPath $Path -Force
    if ($f.Length -gt 16384 -or $f.Attributes -band [IO.FileAttributes]::ReparsePoint) {throw 'Unexpected guest report.'}
    # Redirected files can be seen before the writer has closed them.
    try {
        $data=[IO.File]::ReadAllText($Path)
        if($data.EndsWith([char]10)){ConvertFrom-Json -InputObject $data -DateKind String -Depth 6}
    }catch [IO.IOException]{return}
}

function Wait-LabFile([string]$Name,[int]$Seconds,[switch]$Local,[switch]$UntilIdentified,[string]$CancelRoot=$root) {
    $until=[math]::Min((Get-LabMs)+$Seconds*1000,420000)
    do {
        if(!$UntilIdentified -and [IO.File]::Exists("$cancelRoot\cancel")){throw 'Cancelled by caller.'}
        $visible=$display.Visible()
        $state.desktopChecks++
        if($state.readyMs -and !$visible){throw 'Lost the private viewer.'}
        $problem=Read-LabFile "$outputRoot\error.json"
        if ($problem){throw "Guest $($problem.kind) ($($problem.code)) $($problem.message)"}
        if($visible){
            if($Local){if([IO.File]::Exists("$root\$Name")){return}}
            else {
                $data=Read-LabFile "$outputRoot\$Name.json"
                if($data){return $data}
            }
        }
        Start-Sleep -Milliseconds 125
    }while((Get-LabMs) -lt $until)
    throw "Timed out waiting for $Name. Private viewer visible=$visible."
}

function Test-LabOwner([object[]]$Instances,[guid]$Id){
    $Id -ne [guid]::Empty -and $Instances.Count -eq 1 -and $Instances[0].Id -is [string] -and
        $Instances[0].Id -ieq $Id.ToString('D')
}

function Stop-LabInstance([guid]$Id,$Display,[scriptblock]$Verify){
    $listed=@(Get-LabInstances)
    if(!$listed.Count -and $Verify){
        Confirm-LabDisappearance $Display
        return
    }
    if($listed.Count) {
        if(!(Test-LabOwner $listed $Id)){throw 'Sandbox identity changed. Left it untouched.'}
        if($Verify){
            & $Verify
            # Persisting stop intent can briefly wait for a checkpoint reader.
            # Do not act on an instance list sampled before that wait.
            if(!(Test-LabOwner @(Get-LabInstances) $Id)){throw 'Sandbox identity changed before stop. No stop issued.'}
        }
        $null=Invoke-Wsb @('stop','--id',$Id.ToString('D'))
    }
    $watch=[Diagnostics.Stopwatch]::StartNew()
    do{
        if ($Id.ToString('D') -notin @(Get-LabInstances|ForEach-Object Id)) {
            if($Display){$Display.CloseAfterStop()}
            return
        }
        Start-Sleep -Milliseconds 250
    }while($watch.Elapsed.TotalSeconds -lt 12)
    throw 'Sandbox shutdown not confirmed.'
}

# Only private staged inputs are disposable. Never enumerate or delete guest output here.
function Remove-LabInput([string]$Base,[guid]$Id) {
    $path=[IO.Path]::GetFullPath((Join-Path $Base "$($Id.ToString('N'))\input"))
    if (![IO.Directory]::Exists($path)){return}
    $expected=Get-LabBase $InstallRoot
    if ($Id -eq [guid]::Empty -or $path -ine "$expected\$($Id.ToString('N'))\input") {throw 'Unexpected staging path.'}
    foreach($dir in (Split-Path $expected -Parent),$expected,(Split-Path $path -Parent),$path){
        if ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {throw 'Linked staging path.'}
    }
    if ((Resolve-Path -LiteralPath $path).Path -ine $path) {throw 'Staging path changed.'}
    $null=Get-RdpSnapshotFiles $path
    Remove-Item -LiteralPath $path -Recurse -Force
}
