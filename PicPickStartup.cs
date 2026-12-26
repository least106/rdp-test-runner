// Opt-in per-user startup for PicPick only. Built from trusted installation
// sources when the user applies the filter. No dependency on an installed DLL.
using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Security.Principal;
using System.Threading;

[assembly: System.Reflection.AssemblyVersion("0.3.2.0")]

namespace RdpTest {
    [DataContract]
    sealed class StartupOwner {
        [DataMember] public string state { get; set; }
        [DataMember] public string token { get; set; }
        [DataMember] public int session { get; set; }
        [DataMember] public int viewerPid { get; set; }
        [DataMember] public long logonFileTime { get; set; }
    }

    static class PicPickStartup {
        // Replaced with one verified absolute path, never a command or a script.
        const string Application = @"@@PICPICK_EXE@@";
        static readonly string Folder = AppDomain.CurrentDomain.BaseDirectory;
        static readonly string Root = Path.GetDirectoryName(Folder.TrimEnd('\\'));

        internal static bool Matches(StartupOwner owner, int id, int console, long logon,
                                     TestSessionInfo[] rows, string sid) {
            Guid token;
            if (owner == null || owner.state != "ready" || owner.session != id ||
                id <= 0 || console <= 0 || id == console || String.IsNullOrEmpty(sid) ||
                logon <= 0 || owner.logonFileTime != logon || owner.viewerPid <= 0 ||
                !Guid.TryParseExact(owner.token,"N",out token) || token == Guid.Empty ||
                token.ToString("N") != owner.token) return false;
            return rows.Any(r => r.Id == id && r.State == 0 && r.Protocol == 2 &&
                                  r.UserSid == sid && String.IsNullOrEmpty(r.Error)) &&
                   rows.Any(r => r.Id == console && r.State == 0 && r.Protocol == 0 &&
                                  r.UserSid == sid && String.IsNullOrEmpty(r.Error));
        }
        static StartupOwner ReadOwner(int console) {
            var file = Path.Combine(Root,"state","desktops","host-" + console + ".json");
            if (!File.Exists(file)) return null;
            using (var input = File.Open(file, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete)) {
                if (input.Length > 16384) return null;
                return (StartupOwner)new DataContractJsonSerializer(typeof(StartupOwner)).ReadObject(input);
            }
        }
        static bool Live(StartupOwner owner, int id, int console, long logon) {
            using (var account = WindowsIdentity.GetCurrent()) {
                if (!Matches(owner, id, console, logon, TestSessionApi.Sessions(), account.User.Value)) return false;
            }
            // A stale record, reused session/PID or an externally connected child
            // must never suppress normal startup. Only the owning viewer holds this signal.
            EventWaitHandle live;
            if (!EventWaitHandle.TryOpenExisting(@"Global\RdpTestRunner.Managed." + id + "." + owner.token, out live))
                return false;
            using (live)
            using (var viewer = Process.GetProcessById(owner.viewerPid)) {
                return viewer.SessionId == console && viewer.StartTime.ToFileTimeUtc() <= logon &&
                    String.Equals(viewer.MainModule.FileName, Path.Combine(Root,"RdpDesktop.exe"),
                                  StringComparison.OrdinalIgnoreCase) &&
                    TestSessionApi.ConsoleSessionId() == console && TestSessionApi.LogonTime(id) == logon &&
                    !viewer.HasExited && live.WaitOne(0);
            }
        }
        static void RecordSkip(int id, long logon) {
            string path = Path.Combine(Folder,"last-skip.json");
            string temp = Path.Combine(Folder, Guid.NewGuid().ToString("N") + ".tmp");
            try {
                File.WriteAllText(temp,"{\"session\":" + id + ",\"logonFileTime\":" + logon + "}");
                if (File.Exists(path)) File.Replace(temp,path,null);
                else File.Move(temp,path);
            } finally { if (File.Exists(temp)) File.Delete(temp); }
        }
        static bool Skip() {
            int id = Process.GetCurrentProcess().SessionId;
            int console = TestSessionApi.ConsoleSessionId();
            if (id <= 0 || console <= 0 || id == console) return false;
            long logon = TestSessionApi.LogonTime(id);
            var owner = ReadOwner(console);
            if (owner == null || !Live(owner,id,console,logon)) return false;
            RecordSkip(id,logon);
            return true;
        }
        static int Main(string[] args) {
            if (args.Length != 0) return 2;
            try { if (Skip()) return 0; }
            catch (Exception) { /* Uncertain ownership or failed diagnostics: keep normal startup. */ }
            try {
                using (var app = Process.Start(new ProcessStartInfo(Application,"/startup") {
                    UseShellExecute = false
                })) return app == null ? 1 : 0;
            } catch (Exception) { return 1; }
        }
    }
}
