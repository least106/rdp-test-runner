#requires -Version 7.6
# Local lab helpers. No installation, task registration, or automatic fallback to a host desktop.
function Get-LabPackage([switch]$Optional) {
    $apps=@(Get-AppxPackage -Name MicrosoftWindows.WindowsSandbox)
    if($Optional -and !$apps.Count){return}
    if ($apps.Count -ne 1 -or $apps[0].Version -ne '0.8.114.0' -or $apps[0].Status -ne 'Ok' -or $apps[0].PublisherId -ne 'cw5n1h2txyewy') {
        throw 'Prototype requires the tested Microsoft Windows Sandbox 0.8.114.0 viewer.'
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
    $p=[Diagnostics.Process]::Start($info)
    try {
        $stdout=$p.StandardOutput.ReadToEndAsync()
        $stderr=$p.StandardError.ReadToEndAsync()
        if (!$p.WaitForExit($Timeout*1000)) {
            $p.Kill()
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
    }finally{$p.Dispose()}
}

function Get-LabInstances {
    # The server can exit while a read is connecting. Never replay start, stop or guest input.
    try {$all=Invoke-Wsb @('list') 10}
    catch [TimeoutException],[OperationCanceledException] {
        $all=Invoke-Wsb @('list') 10
    }
    if ($all.WindowsSandboxEnvironments -isnot [array] -or @($all.WindowsSandboxEnvironments | Where-Object { $_.Id -isnot [string] -or !$_.Id }).Count) {throw 'Unexpected Windows Sandbox list response.'}
    $all.WindowsSandboxEnvironments
}

# On 0.8.114.0 the old server can still accept a connection just as it goes
# away, about ten seconds after a stop. This host-only hint grants no ownership.
function Get-LabServer {
    $path=Join-Path (Split-Path -Parent $cli) 'WindowsSandboxServer.exe'
    $servers=@(Get-Process -Name WindowsSandboxServer -ErrorAction SilentlyContinue |
        Where-Object {$_.SessionId -eq $caller.Session -and $_.Path -ieq $path})
    if($servers.Count -eq 1){return $servers[0]}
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

# Check path components before creating anything under a potentially redirected directory.
function Initialize-LabRoot([string]$Repo,[guid]$Id) {
    if ($Id -eq [guid]::Empty) {throw 'Missing lab ID.'}
    $dir=[IO.Path]::GetFullPath($Repo)
    foreach ($name in '.deps','sandbox040',$Id.ToString('N')) {
        $dir=Join-Path $dir $name
        $fresh=$name -eq $Id.ToString('N')
        if ($fresh -and (Test-Path -LiteralPath $dir)) {throw 'Lab ID already exists.'}
        if ($fresh -or !(Test-Path -LiteralPath $dir)) {
            $null=New-Item -ItemType Directory -Path $dir -ErrorAction Stop
        }
        $item=Get-Item -LiteralPath $dir -Force
        if (!$item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'Invalid or linked staging directory.'
        }
    }
    $dir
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

function Initialize-LabInput($Bound,[string[]]$Ids,[string]$InputRoot,[string]$RuntimeRoot,[switch]$Step,[switch]$TraceQtShortcuts) {
    Assert-LabSuite $Bound
    $src=$Bound.SnapshotRoot
    $copy=[IO.Directory]::CreateDirectory("$InputRoot\suite").FullName
    foreach($path in Get-RdpSnapshotFiles $src -IncludeDirectories) {
        if($path.EndsWith('\')){$null=[IO.Directory]::CreateDirectory("$copy\$path")}
        else{[IO.File]::Copy("$src\$path","$copy\$path")}
    }
    if ((Get-RdpSnapshotId $copy) -cne $Bound.Snapshot) {throw 'Staged snapshot changed.'}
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
    $plan=@{ids=$Ids;trace=[bool]$TraceQtShortcuts;step=[bool]$Step;arguments=[string[]]$Bound.Arguments;environment=$envMap
        executable=$Bound.Executable.Replace($src,$guest);cwd=$Bound.WorkingDirectory.Replace($src,$guest)
        timeout=[math]::Min(180,$Bound.TimeoutSeconds)}
    $plan | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$InputRoot\plan.json" -Encoding utf8NoBOM
    $compiler="$env:SystemRoot\Microsoft.NET\Framework64\v4.0.30319\csc.exe"
    $messages=& $compiler /nologo /target:winexe /platform:x64 /optimize+ /warnaserror+ /codepage:65001 /r:System.Drawing.dll /r:System.Windows.Forms.dll /r:System.Web.Extensions.dll "/out:$InputRoot\SandboxGuest.exe" "$PSScriptRoot\SandboxGuest.cs" "$PSScriptRoot\GuestToken.cs" "$PSScriptRoot\..\..\src\worker\JobProcess.cs"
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

function Wait-LabFile([string]$Name,[int]$Seconds,[switch]$Local,[switch]$UntilIdentified) {
    $until=[math]::Min((Get-LabMs)+$Seconds*1000,420000)
    do {
        if(!$UntilIdentified -and [IO.File]::Exists("$root\cancel")){throw 'Cancelled by caller.'}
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
    $expected=[IO.Path]::GetFullPath("$PSScriptRoot\..\..\.deps\sandbox040")
    if ($Id -eq [guid]::Empty -or $path -ine "$expected\$($Id.ToString('N'))\input") {throw 'Unexpected staging path.'}
    foreach($dir in (Split-Path $expected -Parent),$expected,(Split-Path $path -Parent),$path){
        if ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {throw 'Linked staging path.'}
    }
    if ((Resolve-Path -LiteralPath $path).Path -ine $path) {throw 'Staging path changed.'}
    $null=Get-RdpSnapshotFiles $path
    Remove-Item -LiteralPath $path -Recurse -Force
}
