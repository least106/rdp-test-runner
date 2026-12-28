// Built locally with the inbox .NET Framework. No extra service, tray app or installer.
using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Security.Principal;
using System.Threading;
using System.Windows.Forms;


namespace RdpTest {
    [DataContract]
    sealed class HostConfig {
        [DataMember(IsRequired=true)] public int version {get;set;}
        [DataMember(IsRequired=true)] public string taskName {get;set;}
        [DataMember(IsRequired=true)] public string targetSid {get;set;}
        [DataMember(IsRequired=true)] public string[] submitterSids {get;set;}
        [DataMember(IsRequired=true)] public string stateRoot {get;set;}
        [DataMember] public string sharedLockFile {get;set;}
    }

    [DataContract]
    sealed class Receipt {
        [DataMember] public string token {get;set;}
        [DataMember] public string state {get;set;}
        [DataMember] public string error {get;set;}
        [DataMember] public int session = -1;
        [DataMember] public int viewerPid = Process.GetCurrentProcess().Id;
        [DataMember] public int idleSeconds = DesktopIdle.DefaultSeconds;
        [DataMember] public string shell = "pending";
        [DataMember] public string shellEvidence, initialProgram;
        [DataMember] public bool shellRequested;
        [DataMember] public bool? persistentCacheBefore, persistentCache, frameBufferRequested;
        [DataMember] public long loginMs, shellWaitMs;
        [DataMember] public long logonFileTime;
        [DataMember] public string releaseRequestedUtc;
        [DataMember] public bool releaseFailed;

        public void Publish(string path, string status) {
            state = status;
            string temp = Path.Combine(Path.GetDirectoryName(path), Guid.NewGuid().ToString("N") + ".tmp");
            try {
                using (var writer = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                    new DataContractJsonSerializer(typeof(Receipt)).WriteObject(writer, this);
                HostReceipt.Publish(temp, path);
            } finally { if (File.Exists(temp)) File.Delete(temp); }
        }
    }

    // Using the per-connection start program avoids the normal Explorer startup sequence
    // when the local host supports it. Never replace a user's registered shell.
    static class TestShell {
        static string Signal(string token, int id) { return @"Global\RdpTestRunner.Shell." + token + "." + id; }
        public static string Command(string token) {
            var exe = Assembly.GetExecutingAssembly().Location;
            string cmd = "\"" + exe + "\" --shell " + Guid.ParseExact(token, "N").ToString("N") + " " + Process.GetCurrentProcess().Id;
            if (cmd.Length >= 260 || exe.IndexOfAny(new [] {'"', '%', '\r', '\n'}) >= 0)
                throw new InvalidOperationException("Use a short literal local installation path.");
            return cmd;
        }
        public static int Wait(string token, int parent) {
            int id = Process.GetCurrentProcess().SessionId;
            if (id <= 0 || id == TestSessionApi.ConsoleSessionId()) return 1;
            using (var host = Process.GetProcessById(parent)) {
                if (host.SessionId == id || host.SessionId != TestSessionApi.ConsoleSessionId() ||
                    !String.Equals(host.MainModule.FileName, Assembly.GetExecutingAssembly().Location,
                        StringComparison.OrdinalIgnoreCase)) return 1;
                using (var ready = new EventWaitHandle(true, EventResetMode.ManualReset, Signal(token, id))) {
                    host.WaitForExit();
                }
            }
            return 0;
        }
        // The connection is already owned. This signal only shortens the startup
        // wait. Never treat a process on another desktop as our shell.
        internal static bool HasExplorer(int session) {
            string expected = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.Windows), "explorer.exe");
            bool found = false;
            foreach (var p in Process.GetProcessesByName("explorer")) using (p) {
                try {
                    if (p.SessionId == session && String.Equals(p.MainModule.FileName, expected, StringComparison.OrdinalIgnoreCase))
                        found = true;
                } catch (InvalidOperationException) { } // May have exited.
                  catch (System.ComponentModel.Win32Exception) { } // No evidence. Keep waiting.
            }
            return found;
        }
        public static bool Ready(string token, int session) {
            EventWaitHandle signal;
            if (!EventWaitHandle.TryOpenExisting(Signal(token, session), out signal)) return false;
            using (signal) return signal.WaitOne(0);
        }
    }

    sealed class DesktopLifetime {
        const string Root = @"Local\RdpTestRunner.";
        readonly string directory = AppDomain.CurrentDomain.BaseDirectory;
        readonly int origin = Process.GetCurrentProcess().SessionId;
        readonly Receipt report = new Receipt();
        string path;
        HostConfig config;
        object task;
        Viewer viewer;
        EventWaitHandle stop, refresh;

        static object Invoke(object target, string name, params object[] args) {
            return target.GetType().InvokeMember(name, BindingFlags.InvokeMethod, null, target, args);
        }
        static int Number(object target, string name) {
            return Convert.ToInt32(target.GetType().InvokeMember(name, BindingFlags.GetProperty, null, target, null));
        }
        bool Busy() {
            EventWaitHandle queue;
            if (EventWaitHandle.TryOpenExisting(Root+"QueueActive", out queue)) {
                queue.Dispose();
                return true;
            }
            int state = Number(task, "State");
            if (state == 2 || state == 4) return true;
            var instances = Invoke(task, "GetInstances", 0);
            try { if (Number(instances, "Count") != 0) return true; }
            finally { Marshal.ReleaseComObject(instances); }
            return false;
        }
        void Prepare() {
            using (var f = File.OpenRead(Path.Combine(directory, "runner.json")))
                config = (HostConfig)new DataContractJsonSerializer(typeof(HostConfig)).ReadObject(f);
            using (var user = WindowsIdentity.GetCurrent()) {
                if (config.version != 1 || !String.Equals(config.stateRoot, Path.Combine(directory, "state"), StringComparison.OrdinalIgnoreCase)
                    || user.User.Value != config.targetSid || !config.submitterSids.Contains(config.targetSid)
                    || new WindowsPrincipal(user).IsInRole(WindowsBuiltInRole.Administrator))
                    throw new InvalidOperationException("Unexpected installation or desktop identity.");
            }
            var service = Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service", true));
            Invoke(service, "Connect");
            task = Invoke(Invoke(service,"GetFolder", @"\"), "GetTask", config.taskName);
        }
        bool Eligible(int id, bool console) {
            if (id <= 0 || (id == TestSessionApi.ConsoleSessionId()) != console || (id == origin) != console) return false;
            var row = TestSessionApi.Sessions().SingleOrDefault(r => r.Id == id);
            return row != null && row.State == 0 && row.Protocol == (console ? 0 : 2)
                && String.IsNullOrEmpty(row.Error) && row.UserSid == config.targetSid;
        }
        StartupObservation.OriginFrame Login() {
            int old = ChildSession.Id();
            if (!Eligible(origin, true) || (old != -1 && (!ChildSession.Reserved(old) || TestSessionApi.Sessions().Any(r => r.Id == old))))
                throw new InvalidOperationException("The console or child session is occupied.");
            var baseline = StartupObservation.BeforeLogin(origin);
            if (!Eligible(origin,true)) throw new InvalidOperationException("The console changed before sign-in.");
            var clock = Stopwatch.StartNew();
            viewer.ConnectChild(old);
            while (clock.Elapsed.TotalSeconds < 32) {
                viewer.Pump();
                if (viewer.LoggedIn) {
                    int id = ChildSession.Id();
                    if (Eligible(id, false)) {
                        report.logonFileTime = viewer.Claim(id);
                        report.session = id;
                        report.loginMs = clock.ElapsedMilliseconds;
                        report.initialProgram = ChildSession.InitialProgram(id, TestShell.Command(report.token));
                        return baseline;
                    }
                }
                Thread.Sleep(40);
            }
            throw new TimeoutException("Windows did not complete an isolated child login.");
        }
        bool TryRelease() {
            if (refresh.WaitOne(0) || Busy()) return false;
            int id = report.session;
            bool created;
            using (var guard = new EventWaitHandle(false, EventResetMode.ManualReset, @"Global\RdpTestRunner.Desktop." + id, out created)) {
                if (!created) return false;
                try {
                    string file = Path.Combine(config.stateRoot,"desktops",id+".lock");
                    using (var lease = File.Open(file, FileMode.OpenOrCreate, FileAccess.ReadWrite, FileShare.None))
                    using (var shared = String.IsNullOrEmpty(config.sharedLockFile) ? null :
                           File.Open(config.sharedLockFile, FileMode.Open, FileAccess.Read, FileShare.None)) {
                        try {
                            if (!Eligible(id, false)) throw new InvalidOperationException("Desktop identity changed. No logoff requested.");
                            viewer.ReleaseChild();
                        }
                        catch { report.releaseFailed = true; throw; }
                        // WTS accepted the request. From here on, even a sharing or
                        // observation failure must never enter the logoff path again.
                        report.releaseRequestedUtc = DateTime.UtcNow.ToString("o");
                        report.Publish(path, "releasePending");
                        var clock = Stopwatch.StartNew();
                        while (clock.Elapsed.TotalSeconds < 18) {
                            Application.DoEvents();
                            if (ChildSession.Id() != id && !TestSessionApi.Sessions().Any(r => r.Id == id)) {
                                report.Publish(path, "released");
                                return true;
                            }
                            Thread.Sleep(100);
                        }
                        // Disconnect the viewer, free both locks and let desktop
                        // queries recheck the original login without a resident poller.
                        return true;
                    }
                } catch (IOException e) {
                    if (report.releaseRequestedUtc != null || report.releaseFailed) throw;
                    if ((e.HResult & 65535) == 32 || (e.HResult & 65535) == 33) return false;
                    throw;
                }
            }
        }
        void Serve() {
            using (stop = new EventWaitHandle(false, EventResetMode.ManualReset, Root+"Stop."+report.token))
            using (refresh = new EventWaitHandle(false, EventResetMode.AutoReset, Root+"Refresh."+report.token))
            using (var gate = new Mutex(false,Root+"Lifecycle")) {
                var baseline = Login();
                bool created;
                using (var live = new EventWaitHandle(true, EventResetMode.ManualReset,
                       @"Global\RdpTestRunner.Managed." + report.session + "." + report.token, out created)) {
                    if (!created) throw new InvalidOperationException("Duplicate ownership signal.");
                    try { MonitorJobs(gate,baseline); } finally { live.Reset(); }
                }
            }
        }
        void MonitorJobs(Mutex gate,StartupObservation.OriginFrame baseline) {
            var startup = Stopwatch.StartNew();
            // A client can accept StartProgram even when Windows starts Explorer.
            // Keep the bounded fallback for a slow or unobservable shell.
            bool explorer = false;
            long checkAt = 0;
            while (!TestShell.Ready(report.token,report.session) && startup.ElapsedMilliseconds < 2500) {
                viewer.Pump();
                if (startup.ElapsedMilliseconds >= checkAt) {
                    explorer = TestShell.HasExplorer(report.session);
                    if (explorer) break;
                    checkAt = startup.ElapsedMilliseconds + 150;
                }
                Thread.Sleep(40);
            }
            bool minimal = TestShell.Ready(report.token,report.session);
            report.shell = minimal ? "minimal" : "system";
            report.shellEvidence = minimal ? "handshake" : explorer ? "explorer" : "timeout";
            report.shellWaitMs = startup.ElapsedMilliseconds;
            report.Publish(path,"ready");
            var observation = new StartupObservation(origin,report.session,report.logonFileTime,baseline,report.token);
            var idle = Stopwatch.StartNew();
            var poll = Stopwatch.StartNew();
            while (true) {
                viewer.Pump();
                Thread.Sleep(40);
                if (poll.ElapsedMilliseconds < 400) continue;
                poll.Restart();
                if (!viewer.Live(report.session)) throw new InvalidOperationException("Lost the original connection. No logoff requested.");
                observation.Poll(config.stateRoot,delegate {
                    return Eligible(report.session,false) && TestSessionApi.LogonTime(report.session)==report.logonFileTime;
                });
                if (refresh.WaitOne(0) || Busy()) idle.Restart();
                if (!stop.WaitOne(0) && idle.Elapsed.TotalSeconds < report.idleSeconds) continue;
                try { if (!gate.WaitOne(0)) continue; } catch (AbandonedMutexException) {}
                try {
                    if (TryRelease()) return;
                    idle.Restart();
                } finally { gate.ReleaseMutex(); }
            }
        }
        int Run(string token, bool checkOnly) {
            report.token = token;
            path = checkOnly ? Path.Combine(Path.GetTempPath(), token+".check") :
                Path.Combine(directory,"state","desktops","host-"+origin+".json");
            PrivateViewer.Check(token);
            try {
                if (!checkOnly) Prepare();
                report.idleSeconds = DesktopIdle.Read(directory);
                using (viewer = new Viewer(token,TestShell.Command(token))) {
                    report.shellRequested = viewer.ShellRequested;
                    report.persistentCacheBefore = viewer.PersistentCacheBefore;
                    report.persistentCache = viewer.PersistentCache;
                    report.frameBufferRequested = viewer.FrameBufferRequested;
                    if (checkOnly) report.Publish(path,"checked");
                    else Serve();
                }
                return 0;
            } catch (Exception e) {
                report.error = e.GetBaseException().Message;
                if (report.state != "released")
                    report.Publish(path,report.releaseRequestedUtc == null ? "error" : "releasePending");
                return 1;
            }
        }
        // Only machine installations, never the task's PATH or project environment.
        // Pick once. A failed worker must never replay a job in a different shell.
        internal static string WorkerShell() {
            string core = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
                                       @"PowerShell\7\pwsh.exe");
            if (File.Exists(core)) {
                var info = FileVersionInfo.GetVersionInfo(core);
                if (info.FileMajorPart==7 && info.FileMinorPart>=6) return core;
            }
            string legacy=Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            if (File.Exists(legacy)) return legacy;
            throw new FileNotFoundException("Install PowerShell 7.6+ for all users on this PC.");
        }
        // Task Scheduler must start a GUI-subsystem image. Starting a console shell
        // with -WindowStyle Hidden may already have created a Windows Terminal tab.
        static int RunWorker(string id) {
            string root = AppDomain.CurrentDomain.BaseDirectory;
            string script = Path.Combine(root, "Worker.ps1");
            var start = new ProcessStartInfo {
                FileName = WorkerShell(),
                Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File \"" + script + "\" -JobId " + id,
                WorkingDirectory = root,
                UseShellExecute = false,
                CreateNoWindow = true
            };
            using (var child = Process.Start(start)) {
                child.WaitForExit();
                return child.ExitCode;
            }
        }
        [STAThread]
        static int Main(string[] args) {
            try {
                Guid nonce;
                if (args.Length < 2 || !Guid.TryParseExact(args[1],"N",out nonce)) return 1;
                string token = nonce.ToString("N");
                if (args.Length == 2 && args[0] == "--view" && nonce != Guid.Empty && args[1] == token) {
                    Application.SetUnhandledExceptionMode(UnhandledExceptionMode.ThrowException);
                    return ViewClient.Open(token);
                }
                if (args.Length == 2 && args[0] == "--worker" && nonce != Guid.Empty && args[1] == token)
                    return RunWorker(token);
                if (args.Length == 3 && args[0] == "--shell") return TestShell.Wait(token,Int32.Parse(args[2]));
                if (args.Length != 2 || (args[0] != "--host" && args[0] != "--check")) return 1;
                Application.SetUnhandledExceptionMode(UnhandledExceptionMode.ThrowException);
                return new DesktopLifetime().Run(token,args[0] == "--check");
            } catch { return 1; }
        }
    }
}
