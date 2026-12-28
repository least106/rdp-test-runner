// Only the explicit --view entry enters this code. No RDP control is created.
namespace RdpTest {
    using System;
    using System.Diagnostics;
    using System.IO;
    using System.Linq;
    using System.Runtime.Serialization;
    using System.Runtime.Serialization.Json;
    using System.Security.Principal;
    using System.Text;
    using System.Text.RegularExpressions;
    using System.Threading;
    using System.Threading.Tasks;

    internal sealed class ViewClient {
        [DataContract] sealed class Started {
            [DataMember] public string id {get;set;}
            [DataMember] public string mode {get;set;}
            [DataMember] public string state {get;set;}
            [DataMember] public string userSid {get;set;}
            [DataMember] public string submitterSid {get;set;}
            [DataMember] public string project {get;set;}
            [DataMember] public string suite {get;set;}
            [DataMember] public string inputDesktop {get;set;}
            [DataMember] public int session {get;set;}
            [DataMember] public int originSessionId {get;set;}
            [DataMember] public int workerPid {get;set;}
            [DataMember] public int protocol {get;set;}
            [DataMember] public bool managed {get;set;}
            [DataMember] public bool autoApproved {get;set;}
            [DataMember(IsRequired=true)] public bool interactive {get;set;}
        }
        [DataContract] sealed class Reply {
            [DataMember] public Snapshot view {get;set;}
        }
        [DataContract] sealed class Snapshot {
            [DataMember] public Picture screenshot {get;set;}
            [DataMember] public string screenshotReason {get;set;}
        }
        [DataContract] sealed class Picture {
            [DataMember] public string mimeType {get;set;}
            [DataMember] public string data {get;set;}
        }

        readonly Started job;
        readonly string dir;
        ViewClient(Started record, string directory) { job = record; dir = directory; }

        static T Read<T>(string path) {
            if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0) throw new InvalidDataException();
            using (var file = File.OpenRead(path)) {
                if (file.Length > 1048576) throw new InvalidDataException();
                return (T)new DataContractJsonSerializer(typeof(T)).ReadObject(file);
            }
        }

        bool Active() {
            if (File.Exists(Path.Combine(dir, "result.json")) || job.session == TestSessionApi.ConsoleSessionId())
                return false;
            // A stale started.json alone cannot keep a preview alive.
            try {
                using (File.Open(Path.Combine(dir, "claimed"), FileMode.Open, FileAccess.Read, FileShare.Read)) {}
                return false;
            } catch (IOException ex) {
                if ((ex.HResult & 65535) != 32 && (ex.HResult & 65535) != 33) return false;
            }
            try {
                using (var worker = Process.GetProcessById(job.workerPid))
                    return worker.SessionId == job.session && !worker.HasExited;
            } catch (ArgumentException) { return false; }
              catch (InvalidOperationException) { return false; }
        }

        // The pipe is bound to this worker PID and session. Every frame goes
        // through the normal worker checks for membership, approval and WTS.
        ViewFrame ReadFrame() {
            try {
                if (!Active()) return new ViewFrame { Ended=true };
                if (TestSessionApi.InputDesktop() != "Default") return new ViewFrame();
                var json = Observation.Request(job.id, job.workerPid, job.session, true);
                if (!Active()) return new ViewFrame { Ended=true };
                if (TestSessionApi.InputDesktop() != "Default") return new ViewFrame();
                using (var data = new MemoryStream(Encoding.UTF8.GetBytes(json))) {
                    var response = (Reply)new DataContractJsonSerializer(typeof(Reply)).ReadObject(data);
                    if (response == null || response.view == null) return new ViewFrame { Ended=true };
                    var image = response.view.screenshot;
                    if (image == null) return new ViewFrame { Message = response.view.screenshotReason == "noTaskForeground"
                        ? "noTaskForeground" : "screenshotUnavailable" };
                    if (image.mimeType != "image/png" || String.IsNullOrEmpty(image.data) || image.data.Length > 1398104)
                        return new ViewFrame { Ended=true };
                    return new ViewFrame { Png=Convert.FromBase64String(image.data) };
                }
            } catch (TimeoutException) { return new ViewFrame { Message="observationBusy" }; }
              catch (IOException) { return new ViewFrame { Message="observationUnavailable" }; }
              catch (Exception) { return new ViewFrame { Ended=true }; }
        }

        internal static int Open(string id) {
            var directory = AppDomain.CurrentDomain.BaseDirectory;
            var config = Read<HostConfig>(Path.Combine(directory, "runner.json"));
            using (var user = WindowsIdentity.GetCurrent())
            using (var self = Process.GetCurrentProcess()) {
                var sid = user.User.Value;
                if (self.SessionId <= 0 || new WindowsPrincipal(user).IsInRole(WindowsBuiltInRole.Administrator) ||
                    config.version != 1 || config.targetSid != sid || !config.submitterSids.Contains(sid) ||
                    !String.Equals(config.stateRoot, Path.Combine(directory, "state"), StringComparison.OrdinalIgnoreCase))
                    return 1;
                var dir = Path.Combine(config.stateRoot, "jobs", id);
                if ((File.GetAttributes(dir) & FileAttributes.ReparsePoint) != 0) return 1;
                var job = Read<Started>(Path.Combine(dir, "started.json"));
                const string name = @"\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z";
                if (job.id != id || job.mode != "run" || job.state != "running" ||
                    job.originSessionId != self.SessionId || job.session == self.SessionId || job.session <= 0 ||
                    job.submitterSid != sid || job.userSid != sid || job.workerPid <= 0 || job.protocol != 2 ||
                    job.inputDesktop != "Default" || !job.managed || job.interactive || !job.autoApproved ||
                    !Regex.IsMatch(job.project, name) || !Regex.IsMatch(job.suite, name)) return 1;

                var client = new ViewClient(job, dir);
                if (!client.Active() || TestSessionApi.InputDesktop() != "Default") return 1;
                bool created;
                using (var ready = new EventWaitHandle(false, EventResetMode.ManualReset,
                        @"Local\RdpTestRunner.View." + id, out created)) {
                    if (!created) return 2;
                    // These process-lifetime signals convey no pixels or titles.
                    using (var frame = new EventWaitHandle(false, EventResetMode.ManualReset,
                            @"Local\RdpTestRunner.Frame." + id)) {
                        JobView.Run(id, job.project, job.suite, job.session, () => Task.Run(() => client.ReadFrame()),
                            hwnd => ready.Set(), count => frame.Set(), client.Active);
                    }
                }
            }
            return 0;
        }
    }
}
