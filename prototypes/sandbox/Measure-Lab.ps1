#requires -Version 7.6
# Run on the host, outside the sandbox's mapped folders. No process names or IDs are logged.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Directory,
    [ValidateRange(1,3600)][int]$Seconds = 120,
    [ValidateRange(200,10000)][int]$IntervalMs = 750,
    [ValidateRange(0,2147483647)][int]$RdpSessionId = 0,
    [switch]$SkipGpu
)
$ErrorActionPreference='Stop'
$root=Get-Item -LiteralPath $Directory
if (!$IsWindows -or !$root.PSIsContainer -or $root.PSProvider.Name -ne 'FileSystem' -or
    ($root.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw 'Expected a local host output directory.' }
$dir=$root.FullName
foreach ($file in 'ready','csv','json','stop') {
    if (Test-Path -LiteralPath "$dir\meter.$file") { throw 'Use a fresh directory for each measurement.' }
}
$cores=[Environment]::ProcessorCount
$groups=@('viewer','vmmem','rdp','watcher','server')
if ($RdpSessionId) { $groups+='session' }
$processes=[Diagnostics.PerformanceCounterCategory]::new('Process')
$processor=[Diagnostics.PerformanceCounterCategory]::new('Processor')
$memory=[Diagnostics.PerformanceCounterCategory]::new('Memory')
$script:gpuEnabled=!$SkipGpu
if($script:gpuEnabled){
    $engines=[Diagnostics.PerformanceCounterCategory]::new('GPU Engine')
    $adapters=[Diagnostics.PerformanceCounterCategory]::new('GPU Adapter Memory')
}

function Read-Phase {
    try {
        $file=Get-Item -LiteralPath "$dir\meter.phase" -ErrorAction Stop
        if ($file.Length -le 256 -and !($file.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            $name=[IO.File]::ReadAllText($file.FullName).Trim()
            if ($name -match '^[\p{L}\p{Nd}][\p{L}\p{Nd}_.-]{0,63}\z') { return $name }
        }
        'unknown'
    } catch [System.Management.Automation.ItemNotFoundException] { 'baseline' }
      catch [IO.IOException] { 'unknown' }
}

function Read-LabSample {
    $snapshot=@{phase=Read-Phase;utc=[datetime]::UtcNow.ToString('o')
        hostCpu=$processor.ReadCategory()['% processor time']['_total'].Sample
        available=$memory.ReadCategory()['available bytes'][''].Sample.RawValue}
    if ($null -eq $snapshot.hostCpu -or $null -eq $snapshot.available) { throw 'Host counters unavailable.' }
    if ($script:gpuEnabled) {
        try {
            $snapshot.gpu=$engines.ReadCategory()['utilization percentage']
            $usage=$adapters.ReadCategory()['dedicated usage']
            if (!$snapshot.gpu.Count -or !$usage.Count) { throw 'GPU unavailable' }
            $snapshot.vram=0L
            foreach ($v in $usage.Values) { $snapshot.vram+=$v.Sample.RawValue }
        } catch { $script:gpuEnabled=$false }
    }
    $pids=@{}
    if ($RdpSessionId) {
        foreach ($p in [Diagnostics.Process]::GetProcesses()) {
            try { if ($p.SessionId -eq $RdpSessionId) { $pids[$p.Id]=$true } }
            catch [InvalidOperationException] { } # The process exited between enumeration and sampling.
            finally { $p.Dispose() }
        }
    }
    foreach ($key in $groups) { $snapshot[$key]=@{ws=0L;privateBytes=0L;handles=0L;cpu=@{}} }
    $data=$processes.ReadCategory()
    $ids=$data['id process']
    if (!$ids.Count -or !$data['handle count'] -or !$data['private bytes']) { throw 'Process counters unavailable.' }
    foreach ($name in $ids.Keys) {
        $id=[int]$ids[$name].Sample.RawValue
        if ($id -le 0) { continue }
        $key=switch -Regex ($name) {
            '^windowssandbox(remotesession|client)?(#\d+)?$' { 'viewer' }
            '^windowssandboxserver(#\d+)?$' { 'server' }
            '^labwatch(#\d+)?$' { 'watcher' }
            '^vmmem(?!cmzygote|wsl|wsa)' { 'vmmem' }
            '^(rdpdesktop|mstsc|msrdc)(#\d+)?$' { 'rdp' }
        }
        $inside=$pids.ContainsKey($id)
        if (!$key -and !$inside) { continue }
        $birth=$data['elapsed time'][$name].Sample.RawValue
        foreach ($bucket in $key,$(if ($inside) { 'session' })) {
            if (!$bucket) { continue }
            $snapshot[$bucket].ws+=$data['working set'][$name].Sample.RawValue
            $snapshot[$bucket].privateBytes+=$data['private bytes'][$name].Sample.RawValue
            $snapshot[$bucket].handles+=$data['handle count'][$name].Sample.RawValue
            $snapshot[$bucket].cpu["$id/$birth"]=$data['% processor time'][$name].Sample
        }
    }
    $snapshot
}

function New-LabRow($previous,$sample) {
    $row=[ordered]@{utc=$sample.utc;phase=$sample.phase;hostCpuPct=$null
        availableMiB=[math]::Round($sample.available/1MB,1);gpuBusyPct=$null;gpuDedicatedMiB=$null}
    $same=$previous.phase -ceq $sample.phase
    if ($same) { $row.hostCpuPct=[math]::Round([Diagnostics.CounterSample]::Calculate($previous.hostCpu,$sample.hostCpu),2) }
    if ($script:gpuEnabled) {
        $row.gpuDedicatedMiB=[math]::Round($sample.vram/1MB,1)
        if ($same) {
            $totals=@{}
            foreach ($name in $sample.gpu.Keys) {
                if (!$previous.gpu.Contains($name) -or $name -notmatch '^pid_\d+_(.+)$') { continue }
                $totals[$Matches[1]]+=[Diagnostics.CounterSample]::Calculate($previous.gpu[$name].Sample,$sample.gpu[$name].Sample)
            }
            if ($totals.Count) { $row.gpuBusyPct=[math]::Round(($totals.Values|Measure-Object -Maximum).Maximum,2) }
        }
    }
    foreach ($key in $groups) {
        $item=$sample[$key]
        $old=$previous[$key].cpu
        $cpu=0.0
        $valid=$same -and $old.Count -eq $item.cpu.Count
        foreach ($identity in $item.cpu.Keys) {
            if (!$old.ContainsKey($identity)) { $valid=$false;break }
            $cpu+=[Diagnostics.CounterSample]::Calculate($old[$identity],$item.cpu[$identity])
        }
        $row[$key+'Count']=$item.cpu.Count
        $row[$key+'MiB']=[math]::Round($item.ws/1MB,1)
        $row[$key+'PrivateMiB']=[math]::Round($item.privateBytes/1MB,1)
        $row[$key+'Handles']=$item.handles
        $row[$key+'CpuPct']=if ($valid) { [math]::Round($cpu/$cores,2) }
    }
    [pscustomobject]$row
}

$previous=Read-LabSample
$rows=[Collections.Generic.List[object]]::new()
$self=[Diagnostics.Process]::GetCurrentProcess()
try{$cpuStart=$self.TotalProcessorTime}finally{$self.Dispose()}
$timer=[Diagnostics.Stopwatch]::StartNew()
[IO.File]::Open("$dir\meter.ready",'CreateNew','Write','Read').Dispose()
$next=0
do {
    $next=[math]::Min([long]($Seconds*1000),[long]($next+$IntervalMs))
    while ($timer.ElapsedMilliseconds -lt $next -and ![IO.File]::Exists("$dir\meter.stop")) {
        $remaining=$next-$timer.ElapsedMilliseconds
        if ($remaining -gt 0) { Start-Sleep -Milliseconds ([math]::Min(125L,$remaining)) }
    }
    $sample=Read-LabSample
    $rows.Add((New-LabRow $previous $sample))
    $previous=$sample
    if ($timer.ElapsedMilliseconds -gt $next+$IntervalMs) { $next=$timer.ElapsedMilliseconds }
} while ($timer.Elapsed.TotalSeconds -lt $Seconds -and ![IO.File]::Exists("$dir\meter.stop"))
$timer.Stop()
$self=[Diagnostics.Process]::GetCurrentProcess()
$meterCpu=($self.TotalProcessorTime-$cpuStart).TotalSeconds/$timer.Elapsed.TotalSeconds*100/$cores
$meterPeak=[math]::Round($self.PeakWorkingSet64/1MB,1)
$self.Dispose()
$rows|Export-Csv -LiteralPath "$dir\meter.csv" -NoTypeInformation -NoClobber
$phases=foreach ($phase in $rows | Group-Object phase -CaseSensitive | Sort-Object {$_.Group[0].utc}) {
    $summary=[ordered]@{phase=$phase.Name;samples=$phase.Count}
    foreach ($name in $rows[0].PSObject.Properties.Name) {
        if ($name -in 'phase','utc') { continue }
        $stats=$phase.Group.$name|Where-Object { $null -ne $_ }|Measure-Object -Average -Minimum -Maximum
        if ($stats.Count) {
            $summary[$name]=@{n=$stats.Count;mean=[math]::Round($stats.Average,2);min=$stats.Minimum;max=$stats.Maximum}
        }
    }
    [pscustomobject]$summary
}
[ordered]@{
    seconds=[math]::Round($timer.Elapsed.TotalSeconds,2);intervalMs=$IntervalMs;logicalCpus=$cores
    observerMeanCpuPct=[math]::Round($meterCpu,3);observerPeakMiB=$meterPeak
    samples=$rows.Count;gpuAvailable=$script:gpuEnabled;phases=@($phases)
    scope=@(
        'Host CPU and available RAM include all activity. CPU percentages use total logical CPU capacity.'
        'GPU is host-wide busiest engine from matching instances and dedicated usage across adapters.'
        'Viewer covers WindowsSandbox, Client and RemoteSession. VM candidates exclude CmZygote, WSL and WSA but can include unrelated VMs.'
        'RDP covers RdpDesktop, mstsc and msrdc. Optional session includes all processes in the selected session. Groups can overlap.'
        'Working sets can double-count shared memory. Sampling misses short peaks. Blank CPU indicates phase or process turnover.'
        'PrivateMiB is process private bytes, not resident RAM. Handles are open process handles. Server counts WindowsSandboxServer separately from the viewer and VM.'
    )
} |ConvertTo-Json -Depth 6|Out-File -LiteralPath "$dir\meter.json" -NoClobber
