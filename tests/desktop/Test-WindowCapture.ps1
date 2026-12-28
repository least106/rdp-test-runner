#requires -Version 7.6
# Offline only. Synthetic pixels, private Job Objects, silent console fixtures.
# No window is shown, enumerated or captured on the caller's desktop.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$root=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$root\AutoDesktop.ps1"
$lab=[IO.Directory]::CreateTempSubdirectory('rdp-window-').FullName
$code=[IO.File]::ReadAllText("$root\JobProcess.cs")
function Require($value,$message) { if (!$value) { throw $message } }
function Start-Child([string]$name) {
    $dir=[IO.Directory]::CreateDirectory("$lab\$name").FullName
    [RdpTest.JobProcess]::Start("$lab\fixture.exe",[string[]]@('child'),$dir,@{},"$dir\out","$dir\err")
}
try {
    Add-Type -TypeDefinition $code
    New-RdpFrameworkImage "$lab\compiled.dll" @($code) -Target library
    $compiled=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes("$lab\compiled.dll"))
    $flags=[Reflection.BindingFlags]'NonPublic,Static'
    foreach ($type in [RdpTest.JobProcess],$compiled.GetType('RdpTest.JobProcess')) {
        $window=$type.GetNestedType('Window','NonPublic')
        $rect=$window.GetNestedType('Rect','NonPublic')
        $bounds=[Activator]::CreateInstance($rect)
        $values=@{Left=-18;Top=22;Right=622;Bottom=382}
        foreach ($key in $values.Keys) { $rect.GetField($key,'NonPublic,Instance').SetValue($bounds,$values[$key]) }
        $title='T "é" \ 窗口'+[char]10+[char]0x202e+[char]0xd800
        $entry=$window.GetMethod('Describe',$flags).Invoke($null,@(91,$title,$bounds))|ConvertFrom-Json
        Require ($entry.pid -eq 91 -and $entry.x -eq -18 -and $entry.width -eq 640 -and
            $entry.y -eq 22 -and $entry.height -eq 360 -and $entry.title -ceq 'T "é" \ 窗口   ') 'Unsafe window metadata'
        Require (!$window.GetMethod('Capturable',$flags).Invoke($null,@([IntPtr]::Zero,91))) 'Accepted a desktop capture'

        # Exercise both crop offsets, resize and PNG encoding on a memory DC.
        $source=[Drawing.Bitmap]::new(240,128)
        try {
            $g=[Drawing.Graphics]::FromImage($source)
            try {
                $g.Clear([Drawing.Color]::Red)
                $g.FillRectangle([Drawing.Brushes]::Blue,40,24,160,80)
            } finally { $g.Dispose() }
            # A GDI+ Graphics.GetHdc() temporary surface is write-only. Select a
            # real HBITMAP into the memory DC before reading from it.
            $pixels=$source.GetHbitmap()
            $dc=$window.GetMethod('CreateCompatibleDC',$flags).Invoke($null,@([IntPtr]::Zero))
            try {
                $select=$window.GetMethod('SelectObject',$flags)
                $previous=$select.Invoke($null,@($dc,$pixels))
                Require ($previous -ne [IntPtr]::Zero) 'Failed to select synthetic source'
                try {
                    $bitmap=$window.GetMethod('Scale',$flags).Invoke($null,@($dc,40,24,160,80,80,40))
                } finally { $null=$select.Invoke($null,@($dc,$previous)) }
            } finally {
                $null=$window.GetMethod('DeleteDC',$flags).Invoke($null,@($dc))
                $null=$window.GetMethod('DeleteObject',$flags).Invoke($null,@($pixels))
            }
            Require ($bitmap -ne [IntPtr]::Zero) 'Offscreen scale failed'
            try {
                $png=$window.GetMethod('EncodePng',$flags).Invoke($null,@($bitmap))
            } finally { Require ($window.GetMethod('DeleteObject',$flags).Invoke($null,@($bitmap))) 'GDI bitmap leak' }
            $bytes=[IO.MemoryStream]::new($png)
            try {
                $image=[Drawing.Bitmap]::new($bytes)
                try {
                    Require ($image.Width -eq 80 -and $image.Height -eq 40 -and
                        $image.RawFormat.Guid -eq [Drawing.Imaging.ImageFormat]::Png.Guid -and
                        $image.GetPixel(0,0).B -gt 240 -and $image.GetPixel(79,39).B -gt 240) 'Wrong PNG or bounds'
                } finally { $image.Dispose() }
            } finally { $bytes.Dispose() }
        } finally { $source.Dispose() }
    }
    'PASS metadata sanitization and bounded client-area PNG encoding in both builds'

    Add-Type -TypeDefinition @'
public static class TestRender {
    public static readonly System.Threading.ManualResetEvent Gate = new System.Threading.ManualResetEvent(false);
    public static readonly System.Func<byte[]> Blocked = () => { Gate.WaitOne(4000); return new byte[]{1}; };
    public static readonly System.Func<byte[]> Ready = () => new byte[]{2};
}
'@
    $render=$window.GetMethod('BoundedRender',$flags)
    try {
        $clock=[Diagnostics.Stopwatch]::StartNew()
        Require ($null -eq $render.Invoke($null,@([TestRender]::Blocked))) 'Returned late image'
        Require ($clock.ElapsedMilliseconds -lt 2000) 'Stuck waiting for an unresponsive window'
        Require ($null -eq $render.Invoke($null,@([TestRender]::Ready))) 'Started a second blocked render'
    } finally { $null=[TestRender]::Gate.Set() }
    do {
        Start-Sleep -Milliseconds 20
        $next=$render.Invoke($null,@([TestRender]::Ready))
    } while (!$next -and $clock.ElapsedMilliseconds -lt 3000)
    Require ($next -and $next[0] -eq 2) 'Replayed an expired image'
    'PASS unresponsive window is bounded, late pixels discarded and next request independent'

    New-RdpFrameworkImage "$lab\fixture.exe" @([IO.File]::ReadAllText("$PSScriptRoot\..\support\JobFixture.cs")) -Target exe
    $job=$other=$owner=$sibling=$null
    try {
        $job=Start-Child 'one'
        $other=Start-Child 'two'
        $method=[RdpTest.JobProcess].GetMethod('OwnsLiving',[Reflection.BindingFlags]'NonPublic,Instance')
        $open=[RdpTest.JobProcess].GetMethod('OpenProcess',$flags)
        $owner=$open.Invoke($null,@([uint32]0x101000,$false,$job.RootProcessId))
        $sibling=$open.Invoke($null,@([uint32]0x101000,$false,$other.RootProcessId))
        Require ($method.Invoke($job,@($owner))) 'Rejected the live job member'
        Require (!$method.Invoke($job,@($sibling))) 'Exposed another job in the same session'
        $job.TerminateAndWait(125)
        Require (!$method.Invoke($job,@($owner))) 'Accepted an exited instance'
        foreach ($capture in $false,$true) {
            $empty=$job.Observe($capture)|ConvertFrom-Json
            Require (!$empty.foreground -and !$empty.screenshot -and !$empty.windows.Count -and
                [bool]$empty.screenshotReason -eq $capture) 'Returned stale metadata or pixels after exit'
        }
        Require ($method.Invoke($other,@($sibling))) 'Interfered with the other job'
        $other.TerminateAndWait(125)
        'PASS only live members of the exact job qualify and closed jobs retain no pixels'
    } finally {
        foreach ($handle in $owner,$sibling,$job,$other) { if ($handle) { $handle.Dispose() } }
    }
} finally {
    if ([IO.Path]::GetDirectoryName($lab) -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
        [IO.Path]::GetFileName($lab) -like 'rdp-window-*') {
        [IO.Directory]::Delete($lab,$true)
    }
}
