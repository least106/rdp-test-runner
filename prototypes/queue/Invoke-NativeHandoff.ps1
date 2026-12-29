#requires -Version 7.6
# Same process as the native submission. Keep the lease even if the parent
# stops reading stdout, times out, or exits before the first ticket is visible.
$ErrorActionPreference='Stop'
$root=$args[0]
$command=[string[]]$args[1..($args.Length-1)]
$slot=[array]::IndexOf($command,'--request-id')
if($command[0] -cnotin 'run','submitexternal' -or $slot -lt 1 -or
   $command[$slot+1] -cnotmatch '\A[a-f0-9]{32}\z'){throw 'Invalid native handoff.'}
$sid=[Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$path=Join-Path $root "state\background\queue\$sid\native.lock"
if([IO.File]::GetAttributes($path) -band [IO.FileAttributes]::ReparsePoint){throw 'Linked handoff file.'}
$nativeLease=[IO.File]::Open($path,'Open','ReadWrite','None')
try{
    $data=[byte[]]::new(32)
    if($nativeLease.Length -ne 32 -or $nativeLease.Read($data,0,32) -ne 32 -or
        [Text.Encoding]::ASCII.GetString($data) -cne $command[$slot+1]){throw 'Native handoff expired.'}
    $nativeLease.SetLength(0)
    & "$root\rdp-test.ps1" @command
    exit $LASTEXITCODE
}finally{$nativeLease.Dispose()}
