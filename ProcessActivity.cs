// Read-only app observations. A PID, title, file name or log is never authority to terminate.
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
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
        public static bool Approved(string id, int session, int pid, string stamp) {
            EventWaitHandle ready;
            if (!EventWaitHandle.TryOpenExisting(Signal(id,session,pid,stamp), EventWaitHandleRights.Synchronize, out ready))
                return false;
            using (ready) return ready.WaitOne(0);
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
