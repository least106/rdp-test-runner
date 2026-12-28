// Windows PowerShell / PowerShell 7 and the .NET Framework viewer. No installed COM wrappers are needed.
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace RdpTest {
    // A Win32 desktop protects the *viewer*. Tests still require a different WTS session.
    // Start the entire process here so even ActiveX-created threads inherit this desktop.
    public sealed class PrivateViewer : IDisposable {
        [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
        struct Startup {
            public int Size;
            public string Reserved, Desktop, Title;
            public int X, Y, Width, Height, Columns, Rows, Color, Flags;
            public short Show, ReservedSize;
            public IntPtr ReservedData, Input, Output, Error;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct ProcessInfo {
            public IntPtr Process, Thread;
            public int Id, ThreadId;
        }
        [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern IntPtr CreateDesktop(string name, IntPtr device, IntPtr mode, int flags, uint access, IntPtr security);
        [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr desktop);
        [DllImport("user32.dll", SetLastError=true)] static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
        [DllImport("user32.dll")] static extern IntPtr GetThreadDesktop(uint thread);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
        [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern bool GetUserObjectInformation(IntPtr handle, int key, StringBuilder value, int size, out int length);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern bool CreateProcess(string program, StringBuilder command, IntPtr pa, IntPtr ta, bool inherit,
            uint flags, IntPtr env, string dir, ref Startup startup, out ProcessInfo process);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
        [DllImport("kernel32.dll", SetLastError=true)] static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

        IntPtr desktop, process;
        public bool Exited { get { return WaitForSingleObject(process, 0) == 0; } }
        PrivateViewer() {}

        // The on-demand preview lives on the calling desktop. Do not inherit
        // the MCP client's stdout/stderr handles: it needs EOF as soon as the
        // CLI has acknowledged the window, even if the preview stays open.
        public static PrivateViewer OpenPreview(string directory, string jobId) {
            Guid id;
            if (!Guid.TryParseExact(jobId, "N", out id) || id == Guid.Empty || id.ToString("N") != jobId)
                throw new ArgumentException("Invalid job ID.");
            string shell = Path.Combine(Path.GetFullPath(directory), "RdpDesktop.exe");
            if (!File.Exists(shell) || shell.Contains("\"")) throw new InvalidOperationException("Missing viewer.");
            var command = new StringBuilder("\"" + shell + "\" --view " + jobId);
            var startup = new Startup { Size=Marshal.SizeOf(typeof(Startup)), Flags=1, Show=4 }; // SW_SHOWNOACTIVATE
            ProcessInfo info;
            if (!CreateProcess(shell, command, IntPtr.Zero, IntPtr.Zero, false, 0x08000000, IntPtr.Zero,
                directory, ref startup, out info)) throw new Win32Exception();
            CloseHandle(info.Thread);
            return new PrivateViewer { process=info.Process };
        }
        static string Name(IntPtr desktop) {
            var value = new StringBuilder(256);
            int length;
            if (!GetUserObjectInformation(desktop, 2, value, value.Capacity * 2, out length)) throw new Win32Exception();
            return value.ToString();
        }
        public static void Check(string token) {
            var expected = "RdpTest-" + Guid.ParseExact(token, "N").ToString("N");
            if (Name(GetThreadDesktop(GetCurrentThreadId())) != expected)
                throw new InvalidOperationException("Viewer is not on its private desktop.");
            IntPtr input = OpenInputDesktop(0, false, 1);
            if (input == IntPtr.Zero) throw new Win32Exception();
            try {
                if (String.Equals(Name(input), expected, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidOperationException("Refusing to use the input desktop.");
            } finally { CloseDesktop(input); }
        }
        public PrivateViewer(string directory, string token, bool checkOnly)
            : this(directory,token,checkOnly,null) {}
        public PrivateViewer(string directory, string token, bool checkOnly, string predecessor) {
            var name = "RdpTest-" + Guid.ParseExact(token, "N").ToString("N");
            string shell = Path.Combine(Path.GetFullPath(directory), "RdpDesktop.exe");
            if (!File.Exists(shell) || shell.Contains("\"")) throw new InvalidOperationException("Install or update the local desktop host first.");
            var args = new StringBuilder("\"" + shell + "\" " + (checkOnly ? "--check " : "--host ") + token);
            // READOBJECTS | CREATEWINDOW | CREATEMENU | WRITEOBJECTS. No switch requested.
            if (predecessor!=null) {
                Guid prior;
                if (checkOnly || !Guid.TryParseExact(predecessor,"N",out prior) || prior==Guid.Empty ||
                    prior.ToString("N")!=predecessor || token==predecessor)
                    throw new ArgumentException("Invalid previous connection.");
                args.Append(" ").Append(predecessor);
            }
            desktop = CreateDesktop(name, IntPtr.Zero, IntPtr.Zero, 0, 0x87, IntPtr.Zero);
            if (desktop == IntPtr.Zero) throw new Win32Exception();
            try {
                var startup = new Startup { Size=Marshal.SizeOf(typeof(Startup)), Desktop=@"WinSta0\" + name, Flags=1, Show=0 };
                ProcessInfo info;
                if (!CreateProcess(shell, args, IntPtr.Zero, IntPtr.Zero, false, 0x08000000, IntPtr.Zero,
                    directory, ref startup, out info)) throw new Win32Exception();
                process = info.Process;
                CloseHandle(info.Thread);
            } catch { Dispose(); throw; }
        }
        public void Dispose() {
            if (process != IntPtr.Zero) CloseHandle(process);
            if (desktop != IntPtr.Zero) CloseDesktop(desktop);
            process = desktop = IntPtr.Zero;
        }
    }

    public static class ChildSession {
        [DllImport("wtsapi32.dll", SetLastError=true)] static extern bool WTSIsChildSessionsEnabled(out bool enabled);
        [DllImport("wtsapi32.dll", SetLastError=true)] static extern bool WTSGetChildSessionId(out uint id);
        [DllImport("wtsapi32.dll", SetLastError=true)] static extern bool WTSLogoffSession(IntPtr server, int id, bool wait);
        [DllImport("wtsapi32.dll", SetLastError=true)]
        static extern bool WTSQuerySessionInformationW(IntPtr server, int id, int kind, out IntPtr data, out int size);
        [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr data);
        [DllImport("kernel32.dll")] static extern uint WTSGetActiveConsoleSessionId();
        public static bool Enabled() {
            bool enabled;
            if (!WTSIsChildSessionsEnabled(out enabled)) throw new Win32Exception();
            return enabled;
        }
        public static int Id() {
            uint id;
            if (!WTSGetChildSessionId(out id)) {
                int error = Marshal.GetLastWin32Error();
                if (error == 1168) return -1; // ERROR_NOT_FOUND on a console without a child.
                throw new Win32Exception(error);
            }
            return id == UInt32.MaxValue ? -1 : checked((int)id);
        }
        // Windows may reserve a number after a failed sign-in. Never reuse an actual
        // session, including a disconnected one. The caller also checks WTS enumeration.
        public static bool Reserved(int id) {
            if (id <= 0) return false;
            try { Logon(id); return false; }
            catch (Win32Exception ex) { if (ex.NativeErrorCode == 2) return true; throw; }
        }
        // WTSINFOW ends with five LARGE_INTEGER times. Bind to this logon, not just an ID.
        public static long Logon(int id) { return Link(id).Logon; }

        // A different client can attach to the same login. ConnectTime changes
        // on that transition, even if the session ID and LogonTime survive.
        public sealed class LinkInfo {
            public int State;
            public long Connected, Disconnected, Logon;
            public bool MatchesDisconnect(long logon,long connection) {
                return State==4 && logon>0 && connection>0 && Logon==logon &&
                    Connected==connection && Disconnected>=Connected && Disconnected>=Logon;
            }
        }
        public static LinkInfo Link(int id) {
            IntPtr data; int size;
            if (!WTSQuerySessionInformationW(IntPtr.Zero, id, 24, out data, out size)) throw new Win32Exception();
            try {
                if (data == IntPtr.Zero || size != 216 || Marshal.ReadInt32(data, 4) != id)
                    throw new InvalidOperationException("Unexpected WTSINFOW identity or layout.");
                return new LinkInfo { State=Marshal.ReadInt32(data), Connected=Marshal.ReadInt64(data,size-40),
                    Disconnected=Marshal.ReadInt64(data,size-32), Logon=Marshal.ReadInt64(data,size-16) };
            } finally { WTSFreeMemory(data); }
        }
        // A disconnected row is still a session. A different logon using the
        // same ID belongs to someone else and must never inherit the old request.
        public static string ReleaseState(int id, long original, int child, bool listed, long current) {
            if (id <= 0 || original <= 0) return "unknown";
            if (!listed) return child == id ? "pending" : "released";
            if (current <= 0) return "unknown";
            return original == current ? "pending" : "replaced";
        }
        // Never publish an initial program, its arguments or a connection token.
        internal static string InitialProgram(int id, string expected) {
            IntPtr data; int size;
            if (!WTSQuerySessionInformationW(IntPtr.Zero, id, 0, out data, out size)) return "unknown";
            try {
                if (size == 0) return "empty";
                if (data == IntPtr.Zero || size < 2 || (size & 1) != 0 || size > 65536) return "unknown";
                var value = Marshal.PtrToStringUni(data, size / 2).TrimEnd('\0');
                return value.Length == 0 ? "empty" : value == expected ? "matched" : "different";
            } finally { if (data != IntPtr.Zero) WTSFreeMemory(data); }
        }
        internal static void End(int id, long logon, long connected) {
            var row=Link(id);
            if (id <= 0 || id == Process.GetCurrentProcess().SessionId || id == WTSGetActiveConsoleSessionId() ||
                id != Id() || logon <= 0 || row.Logon != logon || row.State != 0 || row.Connected != connected) throw new InvalidOperationException("Child session changed.");
            if (!WTSLogoffSession(IntPtr.Zero, id, false)) throw new Win32Exception();
        }
    }

    // The viewer replaces a complete receipt. Readers must not pin the old name.
    // On Windows even a new open can briefly race ReplaceFile's exclusive handles.
    public static class HostReceipt {
        static void WithSharingRetry(Action operation) {
            for (int attempt = 0; ; ++attempt) {
                try { operation(); return; }
                catch (IOException error) {
                    int code = error.HResult & 65535;
                    if (attempt >= 8 || (code != 32 && code != 33)) throw;
                    System.Threading.Thread.Sleep(25);
                }
            }
        }
        public static string Read(string path) {
            string text = null;
            WithSharingRetry(delegate {
                using (var input = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete))
                using (var reader = new StreamReader(input, new UTF8Encoding(false, true))) text = reader.ReadToEnd();
            });
            return text;
        }
        internal static void Publish(string temp, string path) {
            if (!File.Exists(path)) File.Move(temp, path);
            else WithSharingRetry(delegate { File.Replace(temp, path, null); });
        }
    }


    // One installation, one next-login policy. A live viewer retains its own lease.
    public static class DesktopIdle {
        public const string FileName = "desktop-idle.json";
        public const int DefaultSeconds = 60;

        public static int Read(string directory) {
            string path = Path.Combine(directory, FileName);
            try {
                if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0)
                    throw new IOException("Linked desktop-idle.json is not allowed.");
                using (var stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete))
                using (var reader = new StreamReader(stream, new UTF8Encoding(false, true), false)) {
                    if (stream.Length > 256) throw new InvalidDataException("Oversized desktop-idle.json.");
                    // Constrain this one-field JSON document equally on .NET Framework and PowerShell.
                    var match = System.Text.RegularExpressions.Regex.Match(reader.ReadToEnd(),
                        @"\A[ \t\r\n]*\{[ \t\r\n]*""idleSeconds""[ \t\r\n]*:[ \t\r\n]*([1-9][0-9]{1,3})[ \t\r\n]*\}[ \t\r\n]*\z");
                    int seconds;
                    if (match.Success && Int32.TryParse(match.Groups[1].Value, out seconds) && seconds >= 15 && seconds <= 3600)
                        return seconds;
                    throw new InvalidDataException("Expected idleSeconds from 15 to 3600 in desktop-idle.json.");
                }
            } catch (FileNotFoundException) { return DefaultSeconds; }
        }
    }
}
