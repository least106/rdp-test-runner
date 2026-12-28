#requires -Version 7.6
# Standalone WinForms fixture. Its UI only runs on a fresh, non-input Win32 desktop.
# All pixels come from a generated bitmap. No RDP connection, task or real screenshots.
$ErrorActionPreference='Stop'
$source=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$source\AutoDesktop.ps1"
Initialize-RdpHost
$test=@'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Pipes;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace RdpTest {
    static class TestPreview {
        [DllImport("user32")] static extern int GetWindowLongW(IntPtr hwnd, int index);
        [DllImport("user32")] static extern IntPtr GetActiveWindow();
        [DllImport("user32")] static extern IntPtr SendMessageW(IntPtr hwnd, int msg, IntPtr w, IntPtr l);
        const BindingFlags Private = BindingFlags.Instance | BindingFlags.NonPublic;
        static readonly string id = Guid.NewGuid().ToString("N");
        static JobView view;
        static int ready;
        static void Require(bool ok, string text) { if (!ok) throw new Exception(text); }

        static void Ready(IntPtr hwnd) {
            ready++;
            view = (JobView)Control.FromHandle(hwnd);
            Require(view.Visible && !view.TopMost && !view.ShowInTaskbar && view.Text.Contains(id), "Unexpected window");
            Require(Screen.PrimaryScreen.WorkingArea.Contains(view.Bounds), "Preview outside work area");
            int style = GetWindowLongW(hwnd, -20);
            Require((style & 0x08000080) == 0x08000080 && (style & 0x28) == 0, "Activation, overlay or click-through risk");
            Require((int)SendMessageW(hwnd, 0x21, IntPtr.Zero, IntPtr.Zero) == 3, "Bad WM_MOUSEACTIVATE");
            Require(GetActiveWindow() != hwnd, "Preview took focus");
        }

        static void Exercise(byte[] pixels) {
            int calls = 0, paints = 0;
            bool cleared = false;
            using (var check = new Timer { Interval = 30 }) {
                check.Tick += delegate {
                    if (view == null || view.IsDisposed) return;
                    Require(GetActiveWindow() != view.Handle, "Activated after update");
                    if (paints > 0 && typeof(JobView).GetField("frame", Private).GetValue(view) == null)
                        cleared = true;
                };
                check.Start();
                JobView.Run(id, "sample", "view", 7, delegate {
                    switch (++calls) {
                        case 1: return Task.FromResult(new ViewFrame { Png = pixels });
                        case 2: return Task.FromResult(new ViewFrame { Png = new byte[1048577] });
                        default: return Task.FromResult(new ViewFrame { Ended = true });
                    }
                }, Ready, delegate(int n) {
                    Require(n == ++paints, "Wrong frame count");
                    view.BeginInvoke((Action)delegate {
                        view.ClientSize = new Size(450, 255);
                        using (var shown = new Bitmap(view.Width, view.Height)) {
                            view.DrawToBitmap(shown, view.ClientRectangle);
                            Require(shown.GetPixel(225,127).B > 200, "Preview image missing");
                            Require(shown.GetPixel(32,127).B < 100, "Image was stretched");
                        }
                    });
                }, () => true);
            }
            Require(calls == 3 && ready == 1 && paints == 1 && cleared && view.IsDisposed,
                "Expected one painted image, invalid frame cleared, automatic exit");
        }

        static void CloseDuringRead() {
            int reads = 0;
            var blocked = new TaskCompletionSource<ViewFrame>();
            using (var timer = new Timer { Interval = 1250 }) {
                timer.Tick += delegate {
                    timer.Stop();
                    var click = new MouseEventArgs(MouseButtons.Left, 1, view.ClientSize.Width - 15, 15, 0);
                    typeof(JobView).GetMethod("OnMouseClick", Private).Invoke(view, new object[]{ click });
                };
                timer.Start();
                JobView.Run(id, "sample", "slow", 7, delegate {
                    System.Threading.Interlocked.Increment(ref reads);
                    return blocked.Task;
                }, Ready, delegate { throw new Exception("Unexpected stale pixels"); }, () => true);
            }
            Require(ready == 2 && reads == 1 && view.IsDisposed && !blocked.Task.IsCompleted, "Overlapping or blocking read");
            Require(blocked.TrySetResult(new ViewFrame { Ended = true }), "Closing viewer affected source");
        }

        static void HiddenLease(byte[] pixels) {
            int reads = 0, checks = 0;
            JobView.Run(id, "sample", "hidden", 7, delegate {
                reads++;
                return Task.FromResult(new ViewFrame { Png = pixels });
            }, Ready, delegate(int n) {
                view.BeginInvoke((Action)view.Hide);
            }, () => ++checks < 2);
            Require(ready == 3 && reads == 1 && checks == 2 && view.IsDisposed,
                "Hidden preview must monitor completion without capturing new images");
        }

        static void LateFirstFrame(byte[] pixels) {
            int reads = 0, paints = 0;
            JobView.Run(id, "sample", "connecting", 7, delegate {
                if (++reads > 1) return Task.FromResult(new ViewFrame { Ended = true });
                return Task.Delay(2650).ContinueWith(t => new ViewFrame { Png = pixels });
            }, Ready, delegate { paints++; }, () => true);
            Require(paints == 1 && reads == 2, "Connection time discarded a fresh frame");
        }

        static void DetachedReader() {
            // An inherited write handle would block the client's EOF until
            // the viewer closes. Keep this fake preview alive across the read.
            using (var done = new System.Threading.EventWaitHandle(false,
                        System.Threading.EventResetMode.ManualReset, @"Local\previewTest." + id))
            using (var pipe = new AnonymousPipeServerStream(PipeDirection.In, HandleInheritability.Inheritable))
            using (var child = PrivateViewer.OpenPreview(Environment.CurrentDirectory, id)) {
                try {
                    pipe.DisposeLocalCopyOfClientHandle();
                    var eof = pipe.ReadAsync(new byte[1], 0, 1);
                    Require(eof.Wait(2000) && eof.Result == 0 && !child.Exited, "Preview retained the CLI pipe");
                } finally {
                    done.Set();
                    for (int n = 0; n < 200 && !child.Exited; n++) System.Threading.Thread.Sleep(10);
                }
                Require(child.Exited && File.ReadAllText("view-id") == id, "Unexpected launch arguments");
            }
        }

        [STAThread]
        static void Main(string[] args) {
            if (args.Length == 2 && args[0] == "--view") {
                using (var done = System.Threading.EventWaitHandle.OpenExisting(@"Local\previewTest." + args[1])) {
                    File.WriteAllText("view-id", args[1]);
                    done.WaitOne(5000);
                }
                return;
            }
            if (args.Length != 2 || args[0] != "--check") return;
            try {
                PrivateViewer.Check(args[1]);
                DetachedReader();
                Application.SetUnhandledExceptionMode(UnhandledExceptionMode.ThrowException);
                using (var timer = new Timer { Interval=15000 }) {
                    timer.Tick += delegate { throw new TimeoutException("Window did not close"); };
                    timer.Start();
                    using (var b = new Bitmap(64,64))
                    using (var buffer = new MemoryStream()) {
                        using (var graphics = Graphics.FromImage(b)) graphics.Clear(Color.Blue);
                        b.Save(buffer, ImageFormat.Png);
                        Exercise(buffer.ToArray());
                        CloseDuringRead();
                        HiddenLease(buffer.ToArray());
                        LateFirstFrame(buffer.ToArray());
                    }
                }
                File.WriteAllText("status","ok");
            } catch (Exception e) { File.WriteAllText("status", e.ToString()); }
        }
    }
}
'@
$dir=[IO.Directory]::CreateTempSubdirectory('rdp-view-test-').FullName
$viewer=$null
try {
    New-RdpFrameworkImage "$dir\RdpDesktop.exe" @($test,[IO.File]::ReadAllText("$source\JobView.cs"),[IO.File]::ReadAllText("$source\DesktopHost.cs"))
    $viewer=[RdpTest.PrivateViewer]::new($dir,[guid]::NewGuid().ToString('N'),$true)
    $watch=[Diagnostics.Stopwatch]::StartNew()
    while (!$viewer.Exited -and $watch.ElapsedMilliseconds -lt 20000) { Start-Sleep -Milliseconds 80 }
    if (!$viewer.Exited) { throw 'Preview fixture timed out' }
    $status=[IO.File]::ReadAllText("$dir\status")
    if ($status -cne 'ok') { throw $status }
    'PASS private desktop, visible non-activating preview, aspect ratio and valid frame counting'
    'PASS invalid image cleared, terminal auto-close, no overlapping fetch or waiting on close'
    'PASS hidden preview stops requesting pixels and exits on task completion'
    'PASS a slow initial connection still displays a fresh frame'
    'PASS client gets EOF while preview is still running'
} finally {
    $finished=!$viewer -or $viewer.Exited
    if ($viewer) { $viewer.Dispose() }
    if ($finished) {
        [IO.File]::Delete("$dir\status")
        [IO.File]::Delete("$dir\view-id")
        [IO.File]::Delete("$dir\RdpDesktop.exe")
        [IO.Directory]::Delete($dir,$false)
    }
}
