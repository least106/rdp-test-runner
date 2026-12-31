using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
namespace RdpTest {
    public sealed class TestSessionInfo {
        public int Id;
        public string UserName = "";
        public string Domain = "";
        public string Account = "";
        public string UserSid = "";
        public string StationName = "";
        public int State = -1;
        public int Protocol = -1;
        public string Error = "";
    }
    public static class TestSessionApi {
        [StructLayout(LayoutKind.Sequential)]
        private struct NativeSession {
            public int Id;
            public IntPtr StationName;
            public int State;
        }
        [DllImport("wtsapi32.dll", EntryPoint="WTSEnumerateSessionsW", ExactSpelling=true, CharSet=CharSet.Unicode, SetLastError=true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool Enumerate(IntPtr server, int reserved, int version, out IntPtr data, out int count);
        [DllImport("wtsapi32.dll", EntryPoint="WTSQuerySessionInformationW", ExactSpelling=true, CharSet=CharSet.Unicode, SetLastError=true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool Query(IntPtr server, int session, int information, out IntPtr data, out int bytes);
        [DllImport("wtsapi32.dll", ExactSpelling=true)]
        private static extern void WTSFreeMemory(IntPtr data);
        [DllImport("kernel32.dll", ExactSpelling=true)]
        private static extern uint WTSGetActiveConsoleSessionId();
        [DllImport("kernel32.dll")]
        private static extern IntPtr GetConsoleWindow();
        [DllImport("kernel32.dll", SetLastError=true)]
        private static extern bool FreeConsole();
        public static string WorkerConsole(string script, string id, int session) {
            // Only detach the calling dedicated worker. Never close a console window,
            // signal a process group or alter the terminal settings of the account.
            if (session <= 0 || session == ConsoleSessionId() ||
                System.Diagnostics.Process.GetCurrentProcess().SessionId != session) return "unrelated";
            if (GetConsoleWindow() == IntPtr.Zero) return "none";
            string[] args = Environment.GetCommandLineArgs();
            string[] expected = { "-NoProfile","-WindowStyle","Hidden","-NonInteractive","-ExecutionPolicy",
                                  "Bypass","-File",script,"-JobId",id };
            if (args.Length != expected.Length + 1) return "attached";
            for (int i=0; i<expected.Length; i++)
                if (!String.Equals(args[i+1],expected[i],StringComparison.OrdinalIgnoreCase)) return "attached";
            if (!FreeConsole()) return "detachFailed";
            return GetConsoleWindow() == IntPtr.Zero ? "detached" : "attached";
        }
        [DllImport("user32.dll", SetLastError=true)]
        private static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
        [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        private static extern bool GetUserObjectInformation(IntPtr handle, int index,
            System.Text.StringBuilder value, int bytes, out int required);
        [DllImport("user32.dll")]
        private static extern bool CloseDesktop(IntPtr handle);
        public static string InputDesktop() {
            var desktop = OpenInputDesktop(0, false, 1); // DESKTOP_READOBJECTS
            if (desktop == IntPtr.Zero)
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot open the input desktop; check that the target RDP desktop is unlocked");
            try {
                var name = new System.Text.StringBuilder(256);
                int required;
                if (!GetUserObjectInformation(desktop, 2, name, name.Capacity * 2, out required))
                    throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot identify the input desktop");
                return name.ToString();
            } finally { CloseDesktop(desktop); }
        }
        private static IntPtr Read(int session, int information, out int bytes) {
            IntPtr data;
            if (!Query(IntPtr.Zero, session, information, out data, out bytes))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "WTS query failed for session " + session + ", information " + information);
            if (data == IntPtr.Zero || bytes <= 0) {
                if (data != IntPtr.Zero) WTSFreeMemory(data);
                throw new InvalidOperationException("WTS query returned an empty buffer for session " + session);
            }
            return data;
        }
        public static long LogonTime(int session) {
            int size;
            IntPtr data = Read(session, 24, out size); // WTSSessionInfo / WTSINFOW
            try {
                if (size != 216 || Marshal.ReadInt32(data,4) != session)
                    throw new InvalidOperationException("Unexpected WTS session record.");
                long stamp = Marshal.ReadInt64(data,size-16);
                if (stamp <= 0) throw new InvalidOperationException("Unknown session logon time.");
                return stamp;
            } finally { WTSFreeMemory(data); }
        }
        private static string ReadString(int session, int information) {
            int bytes; IntPtr data = Read(session, information, out bytes);
            try {
                if (bytes < 2 || bytes % 2 != 0) throw new InvalidOperationException("Invalid WTS Unicode buffer");
                return Marshal.PtrToStringUni(data, bytes / 2).TrimEnd((char)0);
            } finally { WTSFreeMemory(data); }
        }
        private static int ReadNumber(int session, int information, bool shortValue) {
            int bytes; IntPtr data = Read(session, information, out bytes);
            try {
                if (bytes < (shortValue ? 2 : 4)) throw new InvalidOperationException("Invalid WTS numeric buffer");
                return shortValue ? (int)(ushort)Marshal.ReadInt16(data) : Marshal.ReadInt32(data);
            } finally { WTSFreeMemory(data); }
        }
        public static int ConsoleSessionId() {
            uint value = WTSGetActiveConsoleSessionId();
            if (value == UInt32.MaxValue) return -1; // Windows reports no attached console.
            if (value > Int32.MaxValue) throw new InvalidOperationException("Invalid console session ID");
            return (int)value;
        }
        public static TestSessionInfo[] Sessions() {
            return ReadSessions(null,null);
        }

        // The consent helper already knows both endpoints. Enumerate afresh
        // every time, but query WTS details only for the requested sessions.
        internal static TestSessionInfo[] BoundSessions(int first,int? second=null) {
            if (first<=0 || second<=0) return new TestSessionInfo[0];
            return ReadSessions(first,second);
        }

        private static TestSessionInfo[] ReadSessions(int? first,int? second) {
            IntPtr data; int count;
            if (!Enumerate(IntPtr.Zero, 0, 1, out data, out count))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "WTSEnumerateSessionsW failed");
            try {
                if (count < 0 || (count > 0 && data == IntPtr.Zero)) throw new InvalidOperationException("Invalid WTS session list");
                var result = new List<TestSessionInfo>();
                int size = Marshal.SizeOf(typeof(NativeSession));
                for (int index = 0; index < count; ++index) {
                    var native = (NativeSession)Marshal.PtrToStructure(IntPtr.Add(data, checked(index * size)), typeof(NativeSession));
                    if (first.HasValue && native.Id!=first && native.Id!=second) continue;
                    var item = new TestSessionInfo { Id = native.Id, State = native.State,
                        StationName = Marshal.PtrToStringUni(native.StationName) ?? "" };
                    try {
                        item.UserName = ReadString(item.Id, 5); // WTSUserName
                        item.Domain = ReadString(item.Id, 7); // WTSDomainName
                        item.StationName = ReadString(item.Id, 6); // WTSWinStationName
                        item.State = ReadNumber(item.Id, 8, false); // WTSConnectState
                        item.Protocol = ReadNumber(item.Id, 16, true); // WTSClientProtocolType: 2 is RDP.
                        if (!String.IsNullOrWhiteSpace(item.UserName)) {
                            var account = String.IsNullOrWhiteSpace(item.Domain)
                                ? new NTAccount(item.UserName) : new NTAccount(item.Domain, item.UserName);
                            item.Account = account.Value;
                            item.UserSid = ((SecurityIdentifier)account.Translate(typeof(SecurityIdentifier))).Value;
                        }
                    } catch (Exception error) {
                        item.Error = error.Message; // This row cannot become a candidate.
                    }
                    result.Add(item);
                }
                return result.ToArray();
            } finally { if (data != IntPtr.Zero) WTSFreeMemory(data); }
        }
    }
    // WTS values are snapshots. Callers acquire fresh rows again at dispatch and execution.
    public static class SessionSelector {
        public static bool ValidSid(string value) {
            if (String.IsNullOrWhiteSpace(value)) return false;
            try { return String.Equals(new SecurityIdentifier(value).Value, value, StringComparison.OrdinalIgnoreCase); }
            catch (ArgumentException) { return false; }
        }

        public static bool HasDesktop(TestSessionInfo[] rows, int origin, string sid) {
            foreach (var row in rows) {
                if (row.Id > 0 && row.Id != origin && row.State == 0 &&
                    (!String.IsNullOrEmpty(row.Error) || (row.Protocol == 2 && row.UserSid == sid))) return true;
            }
            return false;
        }

        public static TestSessionInfo Select(TestSessionInfo[] rows, int origin, int console, int requested,
                                              string user, bool allowCurrent) {
            if (origin < 0 || console < -1 || requested < -1)
                throw new ArgumentException("Invalid session selection context. No tests were started.");
            string filter = (user ?? "").Trim();
            bool sid = filter.StartsWith("S-", StringComparison.OrdinalIgnoreCase);
            if (sid && !ValidSid(filter)) throw new ArgumentException("Invalid SID selector. No tests were started.");
            var matches = new List<string>();
            var seen = new List<string>();
            TestSessionInfo result = null;
            foreach (var row in rows) {
                if (row == null) continue;
                seen.Add(String.Format("id={0} state={1} protocol={2} account={3} error={4}",
                                       row.Id, row.State, row.Protocol, row.Account, row.Error));
                if (row.Id <= 0 || row.Id == console || row.State != 0 || row.Protocol != 2 ||
                    row.Error != "" || String.IsNullOrWhiteSpace(row.UserName) ||
                    String.IsNullOrWhiteSpace(row.Account) || !ValidSid(row.UserSid)) continue;
                if (row.Id == origin && !(allowCurrent && requested == origin)) continue;
                if (requested != -1 && requested != row.Id) continue;
                string value = sid ? row.UserSid : filter.Contains("\\") ? row.Account : row.UserName;
                if (filter.Length != 0 && !String.Equals(filter, value, StringComparison.OrdinalIgnoreCase)) continue;
                matches.Add(row.Id + " (" + row.Account + ")");
                result = row;
            }
            if (matches.Count > 1) throw new InvalidOperationException(
                "Several active RDP sessions match: " + String.Join(", ", matches) + ". Select a session ID.");
            if (result == null) throw new InvalidOperationException(String.Format(
                "No eligible active RDP session (origin={0} console={1} requested={2} user={3}). Observed: {4}",
                origin, console, requested, filter, String.Join(", ", seen)));
            return result;
        }
    }
}
