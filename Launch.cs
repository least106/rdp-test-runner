// Compiled once, before UAC. No command line, project code, credentials,
// untrusted path list or script is interpreted by the elevated helper.
using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Threading;

[assembly: AssemblyVersion("0.2.20.0")]
[assembly: AssemblyTitle("RdpLaunch")]
namespace RdpTest {
    [DataContract]
    sealed class LaunchImage {
        [DataMember(IsRequired=true)] public string image { get; set; }
        [DataMember(IsRequired=true)] public string path { get; set; }
        [DataMember(IsRequired=true)] public string sha256 { get; set; }
    }

    [DataContract]
    sealed class LaunchPlan {
        [DataMember(IsRequired=true)] public string id { get; set; }
        [DataMember(IsRequired=true)] public string sid { get; set; }
        [DataMember(IsRequired=true)] public string folder { get; set; }
        [DataMember(IsRequired=true)] public string inbox { get; set; }
        [DataMember(IsRequired=true)] public string startHash { get; set; }
        [DataMember(IsRequired=true)] public string requestHash { get; set; }
        [DataMember(IsRequired=true)] public string registrationFile { get; set; }
        [DataMember(IsRequired=true)] public string registrationHash { get; set; }
        [DataMember(IsRequired=true)] public int origin { get; set; }
        [DataMember(IsRequired=true)] public int session { get; set; }
        [DataMember(IsRequired=true)] public int observer { get; set; }
        [DataMember(IsRequired=true)] public long originTime { get; set; }
        [DataMember(IsRequired=true)] public long sessionTime { get; set; }
        [DataMember(IsRequired=true)] public long observerTime { get; set; }
        [DataMember(IsRequired=true)] public long issued { get; set; }
        [DataMember(IsRequired=true)] public LaunchImage[] targets { get; set; }

        public bool Route(int here, int console, string account, long source, long target, long now) {
            return origin > 0 && origin == console && session > 0 && session != origin &&
                (here == origin || here == session) && sid == account && originTime == source &&
                sessionTime == target && source > 0 && target > 0 && observerTime > 0 && observer > 0 &&
                targets != null && targets.Length >= 1 && targets.Length <= 2 &&
                issued > 0 && now >= issued && now - issued < TimeSpan.TicksPerSecond * 60;
        }
    }

    static class Launch {
        const string Payload = "@@LAUNCH_PLAN@@";
        const string AdminOnly = "D:P(A;;GA;;;SY)(A;;GA;;;BA)";
        const string Helper = "RdpLaunch.exe";
        static readonly int Here = Process.GetCurrentProcess().SessionId;
        static readonly string Self = Assembly.GetExecutingAssembly().Location;
        static LaunchPlan plan;
        static string box;
        static string FileIn(string name) { return Path.Combine(box,name); }
        static void Demand(bool condition) { if (!condition) throw new InvalidOperationException(); }
        static string Digest(Stream stream) {
            using (var hash=SHA256.Create()) return BitConverter.ToString(hash.ComputeHash(stream)).Replace("-","");
        }
        static bool Matches(string file, string hash) {
            using (var stream=File.OpenRead(file)) return Digest(stream) == hash;
        }
        static bool Held(string file) {
            try { using (File.OpenRead(file)) return false; }
            catch (IOException e) { return (e.HResult & 65535)==32; }
        }
        static bool Active(TestSessionInfo s, int session, int protocol) {
            return s.Id==session && s.State==0 && s.Protocol==protocol &&
                s.UserSid==plan.sid && String.IsNullOrEmpty(s.Error);
        }
        static void Recheck() {
            if (DateTime.UtcNow.Ticks - plan.issued >= TimeSpan.TicksPerSecond*60) throw new TimeoutException();
            var rows=TestSessionApi.Sessions();
            Demand(plan.Route(Here,TestSessionApi.ConsoleSessionId(),WindowsIdentity.GetCurrent().User.Value,
                TestSessionApi.LogonTime(plan.origin),TestSessionApi.LogonTime(plan.session),DateTime.UtcNow.Ticks));
            Demand(rows.Any(s=>Active(s,plan.origin,0)) && rows.Any(s=>Active(s,plan.session,2)) &&
                TestSessionApi.InputDesktop()=="Default");
            string request=Path.Combine(plan.inbox,plan.id);
            Demand(Held(request+".launch.claim") && Held(Path.Combine(plan.folder,"claimed")) &&
                !File.Exists(request+".cancel") && !File.Exists(Path.Combine(plan.folder,"result.json")) &&
                Matches(request+".json",plan.requestHash) && Matches(Path.Combine(plan.folder,"started.json"),plan.startHash) &&
                Matches(plan.registrationFile,plan.registrationHash));
            using (var root=Process.GetProcessById(plan.observer)) {
                Demand(root.SessionId==plan.session && root.StartTime.ToUniversalTime().Ticks==plan.observerTime && !root.HasExited);
            }
        }

        // Refuse pre-existing instances in the destination only. A namesake on
        // the console must neither be selected nor closed.
        static void Absent(LaunchImage app) {
            foreach (var p in Process.GetProcessesByName(Path.GetFileNameWithoutExtension(app.image)))
                using (p) Demand(p.SessionId!=plan.session);
        }
        static void Verify(LaunchImage app, FileStream stream) {
            Demand(Path.GetFileName(app.path)==app.image && Path.GetFullPath(app.path)==app.path &&
                new DriveInfo(Path.GetPathRoot(app.path)).DriveType==DriveType.Fixed);
            for (string p=app.path; p.Length>3; p=Path.GetDirectoryName(p))
                Demand((File.GetAttributes(p)&FileAttributes.ReparsePoint)==0);
            var info=FileVersionInfo.GetVersionInfo(app.path);
            Demand(Activity.AllowedPath(app.path,info.OriginalFilename,info.CompanyName) && Digest(stream)==app.sha256);
            Absent(app);
        }
        static bool WaitFor(string name,int ms) {
            var clock=Stopwatch.StartNew();
            while (clock.ElapsedMilliseconds<ms) {
                if (File.Exists(FileIn(name))) return true;
                Thread.Sleep(50);
            }
            return false;
        }
        static void Mark(string name) { using (File.Open(FileIn(name),FileMode.CreateNew,FileAccess.Write)) {} }

        // A short-lived stub or an app without a visible top-level window
        // must not silently advance a pair. Do not steal foreground focus.
        internal static bool WaitForFirstWindow(Func<int,bool> exited, Func<IntPtr> window) {
            IntPtr previous=IntPtr.Zero;
            for (int tick=0;tick<40;tick++) {
                if (exited(200)) return false;
                IntPtr current=window();
                if (current!=IntPtr.Zero && current==previous) return true;
                previous=current;
            }
            return false;
        }

        // Only the reviewed, embedded images can be started. No shell or
        // arguments. Keep both files locked against replacement until launch.
        static int StartInSession() {
            int count=0;
            var handles=new FileStream[plan.targets.Length];
            try {
                Recheck();
                Demand(Here==plan.session && Held(FileIn("live")));
                Mark("ready");
                Demand(WaitFor("removed",12000) && Held(FileIn("live")));
                Mark("spent");
                for (int i=0;i<handles.Length;i++) {
                    var app=plan.targets[i];
                    handles[i]=File.Open(app.path,FileMode.Open,FileAccess.Read,FileShare.Read);
                    Verify(app,handles[i]);
                }
                foreach (var app in plan.targets) {
                    Process instance;
                    // Close admission before the final handoff scan. A slow
                    // window must not hold this gate open between launches.
                    using (File.OpenRead(Path.Combine(plan.folder,"launch.open"))) {
                        Absent(app);
                        Recheck();
                        Demand(Held(FileIn("live")));
                        instance=Process.Start(new ProcessStartInfo {
                            FileName=app.path, WorkingDirectory=Path.GetDirectoryName(app.path), UseShellExecute=false
                        });
                        count++;
                    }
                    using (var p=instance) {
                        Demand(p!=null && p.SessionId==plan.session);
                        if (count<handles.Length) {
                            Demand(WaitForFirstWindow(p.WaitForExit,delegate {
                                p.Refresh();
                                return p.MainWindowHandle;
                            }));
                        } else Demand(!p.WaitForExit(700));
                    }
                }
                return 0;
            } catch { return count==0 ? 42 : 43; }
            finally { foreach (var file in handles) if (file!=null) file.Dispose(); }
        }

        // The on-demand task is inaccessible to a filtered user. Its sole
        // action points into the new admin-only directory. Even a surviving
        // definition cannot start an app without the live owner and deadline.
        static int Bridge(string name) {
            dynamic scheduler=Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service",true));
            scheduler.Connect();
            dynamic root=scheduler.GetFolder(@"\");
            dynamic spec=scheduler.NewTask(0);
            spec.Principal.UserId=plan.sid;
            spec.Principal.LogonType=3; // InteractiveToken, no password
            spec.Principal.RunLevel=1;
            spec.Settings.AllowDemandStart=true;
            spec.Settings.DisallowStartIfOnBatteries=false;
            spec.Settings.StopIfGoingOnBatteries=false;
            spec.Settings.ExecutionTimeLimit="PT0S";
            spec.Settings.MultipleInstances=2;
            dynamic action=spec.Actions.Create(0);
            action.Path=FileIn(Helper);
            action.WorkingDirectory=box;
            // TASK_CREATE | TASK_DONT_ADD_PRINCIPAL_ACE. Never update a task.
            dynamic task=root.RegisterTaskDefinition(name,spec,18,plan.sid,null,3,AdminOnly);
            try {
                task.RunEx(plan.id,12,plan.session,plan.sid);
                if (!WaitFor("ready",15000)) return 44;
            } finally { root.DeleteTask(name,0); }
            try { root.GetTask(name); return 45; }
            catch (Exception ex) { if (ex.HResult!=unchecked((int)0x80070002)) throw; }
            Recheck();
            Mark("removed");
            if (!WaitFor("done",25000)) return 46;
            return Int32.Parse(File.ReadAllText(FileIn("result")),CultureInfo.InvariantCulture);
        }
        static int Approve() {
            Recheck();
            string name="RdpTestRunner-Launch-"+Guid.NewGuid().ToString("N");
            box=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),name);
            var security=new DirectorySecurity();
            security.SetSecurityDescriptorSddlForm("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)");
            Demand(!Directory.Exists(box) && Path.IsPathRooted(box));
            Directory.CreateDirectory(box,security);
            int result=41;
            try {
                // Do not copy any user-controlled config, DLL, or alternate stream.
                using (var src=File.OpenRead(Self))
                using (var dst=File.Open(FileIn(Helper),FileMode.CreateNew,FileAccess.Write)) src.CopyTo(dst);
                using (var owner=File.Open(FileIn("live"),FileMode.CreateNew,FileAccess.ReadWrite,FileShare.None))
                    result=Bridge(name);
            } finally {
                for (int retry=0;retry<40;retry++) {
                    try {
                        foreach (var f in new[]{"live","ready","removed","spent","done","result",Helper})
                            File.Delete(FileIn(f));
                        Directory.Delete(box,false);
                        break;
                    } catch (IOException) { if (retry==39) result=47; else Thread.Sleep(100); }
                      catch (UnauthorizedAccessException) { if (retry==39) result=47; else Thread.Sleep(100); }
                }
            }
            return result;
        }
        static int Main(string[] args) {
            try {
                if (args.Length!=0 || !new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator)) return 40;
                using (var json=new MemoryStream(Convert.FromBase64String(Payload)))
                    plan=(LaunchPlan)new DataContractJsonSerializer(typeof(LaunchPlan)).ReadObject(json);
                if (Here==plan.origin) return Approve();
                box=Path.GetDirectoryName(Self);
                if (Here!=plan.session || Path.GetDirectoryName(box)!=Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles) ||
                    !Path.GetFileName(box).StartsWith("RdpTestRunner-Launch-",StringComparison.Ordinal)) return 40;
                int result=StartInSession();
                File.WriteAllText(FileIn("result"),result.ToString(CultureInfo.InvariantCulture));
                Mark("done");
                return result;
            } catch (TimeoutException) { return 48; }
              catch (COMException e) { return e.ErrorCode; }
              catch { return 41; }
        }
    }
}
