// Read-only app observations. A PID, title, file name or log is never authority to terminate.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;
using Microsoft.Win32.SafeHandles;

namespace RdpTest {
    public static class Activity {
        [DllImport("kernel32.dll", SetLastError=true)]
        internal static extern SafeFileHandle OpenProcess(uint rights, bool inherit, int pid);
        [DllImport("kernel32.dll")]
        static extern bool GetProcessTimes(SafeFileHandle process, out long start, out long end, out long kernel, out long user);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode)]
        static extern bool QueryFullProcessImageName(SafeFileHandle process, int flags, StringBuilder name, ref int count);
        [DllImport("kernel32.dll")]
        static extern bool ProcessIdToSessionId(int pid, out int session);
        delegate bool Visit(IntPtr window, IntPtr data);
        [DllImport("user32.dll")]
        static extern bool EnumWindows(Visit callback, IntPtr data);
        [DllImport("user32.dll")]
        static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll")]
        static extern int GetWindowThreadProcessId(IntPtr window, out int pid);

        // Shared admission checks for ordinary preflight and the UAC helper.
        static readonly string[] Excluded = {
            "system","registry","secure system","smss","csrss","wininit","services","lsass","lsaiso","svchost",
            "winlogon","logonui","consent","dwm","fontdrvhost","sihost","taskhostw","explorer","userinit",
            "shellexperiencehost","startmenuexperiencehost","runtimebroker","searchhost","ctfmon","textinputhost",
            "rdpclip","mstsc","msrdc","cmd","powershell","powershell_ise","pwsh","conhost","openconsole",
            "windowsterminal","wt","rundll32","taskmgr","mmc","msiexec","wscript","cscript","dllhost","mshta",
            "rdpdesktop","rdpcleanup","rdplaunch","startupfilter","startupmanager",
            "fancontrol","msmpeng","securityhealthservice","securityhealthsystray"
        };
        static bool BlockedName(string name) {
            string key = Path.GetFileNameWithoutExtension(name).Trim().ToLowerInvariant();
            return key.Length == 0 || Excluded.Contains(key) || key.StartsWith("fancontrol") || key.StartsWith("wallpaper");
        }
        public static bool AllowedPath(string path, string original, string company) {
            if (String.IsNullOrEmpty(path) || path.Length < 4 || path[1] != ':' || path[2] != '\\' ||
                path.IndexOf(':',2) >= 0 || path.Any(c => Char.IsControl(c) || Char.GetUnicodeCategory(c) == UnicodeCategory.Format) ||
                !path.EndsWith(".exe",StringComparison.OrdinalIgnoreCase) || BlockedName(path) ||
                (!String.IsNullOrEmpty(original) && BlockedName(original)) ||
                (!String.IsNullOrEmpty(company) && company.IndexOf("Microsoft",StringComparison.OrdinalIgnoreCase) >= 0)) return false;
            foreach (string root in new [] {Environment.GetFolderPath(Environment.SpecialFolder.Windows),
                    Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
                    AppDomain.CurrentDomain.BaseDirectory}) {
                if (String.IsNullOrEmpty(root) || path.StartsWith(root.TrimEnd('\\')+"\\",StringComparison.OrdinalIgnoreCase)) return false;
            }
            return path.IndexOf(@"\WindowsApps\",StringComparison.OrdinalIgnoreCase) < 0 &&
                path.IndexOf(@"\Windows Defender\",StringComparison.OrdinalIgnoreCase) < 0;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct Rect { public int Left, Top, Right, Bottom; }
        [StructLayout(LayoutKind.Sequential)]
        struct Monitor { public int Size; public Rect Bounds, Work; public int Flags; }
        [DllImport("user32.dll")] static extern bool IsIconic(IntPtr window);
        [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr window, out Rect rect);
        [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr window, uint flags);
        [DllImport("user32.dll", CharSet=CharSet.Unicode)]
        static extern bool GetMonitorInfo(IntPtr monitor, ref Monitor info);

        // Only sample the worker's desktop at handoff. Do not activate a window,
        // inspect its contents, release mouse capture or send input.
        public static int[] Fullscreen() {
            var ids = new HashSet<int>();
            if (!EnumWindows(delegate(IntPtr window, IntPtr data) {
                int id;
                Rect r;
                var info = new Monitor { Size = Marshal.SizeOf(typeof(Monitor)) };
                if (IsWindowVisible(window) && !IsIconic(window) &&
                    GetWindowThreadProcessId(window, out id) != 0 && id > 4 &&
                    GetWindowRect(window, out r) && GetMonitorInfo(MonitorFromWindow(window, 0), ref info) &&
                    Covers(r.Left,r.Top,r.Right,r.Bottom,info.Bounds.Left,info.Bounds.Top,
                        info.Bounds.Right,info.Bounds.Bottom)) ids.Add(id);
                return true;
            }, IntPtr.Zero)) throw new InvalidOperationException("Cannot check fullscreen windows.");
            return ids.ToArray();
        }
        internal static bool Covers(int l,int t,int r,int b,int ml,int mt,int mr,int mb) {
            return mr>ml && mb>mt && l<=ml && t<=mt && r>=mr && b>=mb;
        }

        public static int[] Visible() {
            var ids = new HashSet<int>();
            if (!EnumWindows(delegate(IntPtr window, IntPtr data) {
                int id;
                if (IsWindowVisible(window) && GetWindowThreadProcessId(window, out id) != 0 && id > 0) ids.Add(id);
                return true;
            }, IntPtr.Zero)) throw new InvalidOperationException("Cannot enumerate application windows.");
            var result = new int[ids.Count];
            ids.CopyTo(result);
            return result;
        }

        internal static long Start(SafeFileHandle handle) {
            long start, end, kernel, user;
            if (!GetProcessTimes(handle, out start, out end, out kernel, out user)) return -1;
            return end == 0 ? start : 0;
        }
        internal static string Image(SafeFileHandle handle) {
            int count = 32768;
            var path = new StringBuilder(count);
            return QueryFullProcessImageName(handle, 0, path, ref count) ? path.ToString() : null;
        }
        internal static bool SameSession(int pid, int session) {
            int found;
            return session > 0 && ProcessIdToSessionId(pid, out found) && found == session;
        }
        public static bool MatchesImage(int pid, int session, string created, string path) {
            using (var handle=OpenProcess(0x1000,false,pid)) {
                return !handle.IsInvalid && SameSession(pid,session) &&
                    Start(handle).ToString(CultureInfo.InvariantCulture)==created &&
                    String.Equals(Image(handle),path,StringComparison.OrdinalIgnoreCase);
            }
        }
        public static string[] Inspect(int pid, int session) {
            using (var handle = OpenProcess(0x1000, false, pid)) {
                if (handle.IsInvalid) return new [] { Marshal.GetLastWin32Error() == 87 ? "exited" : "unknown" };
                long stamp = Start(handle);
                if (stamp == 0) return new [] { "exited" };
                if (stamp < 0 || !SameSession(pid, session)) return new [] { "unknown" };
                return new [] { "present", stamp.ToString(CultureInfo.InvariantCulture), Path.GetFileName(Image(handle)) };
            }
        }

        // The review window owns the ready signal. The limited caller can only request
        // one already pinned instance. Acknowledgement is separate from observing exit.
        internal static string Signal(string id, int session, int pid, string stamp) {
            return @"Global\RdpTestRunner.Exit." + WindowsIdentity.GetCurrent().User.Value + "." +
                session + "." + Guid.ParseExact(id,"N").ToString("N") + "." + pid + "." +
                Int64.Parse(stamp, NumberStyles.None, CultureInfo.InvariantCulture);
        }
        // The Core overload of TryOpenExisting cannot request synchronize-only
        // access. Never ask for rights to modify the elevated ready event.
        [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)]
        static extern SafeWaitHandle OpenEvent(uint rights, bool inherit, string name);
        [DllImport("kernel32.dll")]
        static extern uint WaitForSingleObject(SafeWaitHandle handle, uint milliseconds);
        public static bool Approved(string id, int session, int pid, string stamp) {
            const uint Synchronize=0x00100000;
            using (var ready=OpenEvent(Synchronize,false,Signal(id,session,pid,stamp)))
                return !ready.IsInvalid && WaitForSingleObject(ready,0)==0;
        }
        public static string Request(string id, int session, int pid, string stamp) {
            string name = Signal(id,session,pid,stamp);
            if (!Approved(id,session,pid,stamp)) return "notApproved";
            bool created;
            using (var ack = new EventWaitHandle(false, EventResetMode.ManualReset, name+".request", out created)) {
                if (!created) return "requestBusy";
                if (!Approved(id,session,pid,stamp)) return "approvalEnded";
                return ack.WaitOne(4000) ? "acknowledged" : "unconfirmed";
            }
        }
    }
}
