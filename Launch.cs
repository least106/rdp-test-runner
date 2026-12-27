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
using System.Windows.Automation;

[assembly: AssemblyVersion("0.3.17.0")]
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
        [DataMember(IsRequired=true)] public bool foregroundLast { get; set; }
        [DataMember(IsRequired=true)] public LaunchImage[] targets { get; set; }
        [DataMember(IsRequired=true)] public LaunchImage[] cleanupTargets { get; set; }

        // Both lists are embedded in the one-shot helper. Cleanup-only
        // entries may be verified but can never reach Process.Start.
        internal bool ValidSelection() {
            if (targets==null || targets.Length<1 || targets.Length>2 ||
                cleanupTargets==null || cleanupTargets.Length<targets.Length || cleanupTargets.Length>16) return false;
            var seen=new System.Collections.Generic.HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int next=0;
            foreach (var item in cleanupTargets) {
                if (item==null || String.IsNullOrEmpty(item.image) || !seen.Add(item.image)) return false;
                if (next==targets.Length) continue;
                var selected=targets[next];
                if (selected==null) return false;
                if (item.image==selected.image && item.path==selected.path && item.sha256==selected.sha256) next++;
            }
            return next==targets.Length;
        }

        public bool Route(int here, int console, string account, long source, long target, long now) {
            return origin > 0 && origin == console && session > 0 && session != origin &&
                (here == origin || here == session) && sid == account && originTime == source &&
                sessionTime == target && source > 0 && target > 0 && observerTime > 0 && observer > 0 &&
                ValidSelection() &&
                issued > 0 && now >= issued && now - issued < TimeSpan.TicksPerSecond * 60;
        }
    }

    // Called only for the last Process returned by this one-shot launch.
    // A visible window or a successful API call alone is not foreground proof.
    static class LaunchFocus {
        internal const int Already=10, Activated=11, NoWindow=49, NotConfirmed=50,
            Changed=51, TimedOut=52, Unavailable=53;
        [StructLayout(LayoutKind.Sequential)] struct Input { public uint size, time; }
        [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref Input input);
        [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
        [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr window,out int pid);
        [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32.dll")] static extern bool IsIconic(IntPtr window);
        static uint LastInput() {
            var value=new Input { size=(uint)Marshal.SizeOf(typeof(Input)) };
            if (!GetLastInputInfo(ref value)) throw new InvalidOperationException();
            return value.time;
        }
        static bool Owns(Process p, IntPtr window, int session) {
            int owner;
            return window!=IntPtr.Zero && !p.HasExited && p.SessionId==session &&
                GetWindowThreadProcessId(window,out owner)!=0 && owner==p.Id &&
                IsWindowVisible(window) && !IsIconic(window);
        }
        static bool InFront(Process p, IntPtr window,int session) {
            return GetForegroundWindow()==window && Owns(p,window,session);
        }
        internal static bool Ready(int here,int target,int console,uint initial,uint current,int idle) {
            return here>0 && here==target && here!=console && console>0 && initial==current && idle>=1000;
        }
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
        static bool Quiet(int session,uint input) {
            uint now=LastInput();
            return Ready(Process.GetCurrentProcess().SessionId,session,TestSessionApi.ConsoleSessionId(),
                input,now,unchecked(Environment.TickCount-(int)now));
        }
        internal static bool CanTransfer(IntPtr status,IntPtr foreground,uint stamp,uint current,long elapsed) {
            return status!=IntPtr.Zero && foreground==status && stamp==current && elapsed>=0 && elapsed<2200;
        }

        // Native borderless applications need not expose a WindowPattern.
        // Use UI Automation only on the launcher's own RDP window, off its UI thread.
        static int Prepare(IntPtr status,Process p,IntPtr window,int session,uint input,
                           Func<IDisposable> admit,Stopwatch clock) {
            if (GetForegroundWindow()!=status) {
                var element=AutomationElement.FromHandle(status);
                object pattern;
                if (!element.TryGetCurrentPattern(WindowPattern.Pattern,out pattern)) return Unavailable;
                using (admit()) {
                    if (!Quiet(session,input) || !Owns(p,window,session) || clock.ElapsedMilliseconds>=1800 ||
                        element.Current.ProcessId!=Process.GetCurrentProcess().Id || !IsWindowVisible(status) ||
                        IsIconic(status)) return Changed;
                    if (InFront(p,window,session)) return Already;
                    ((WindowPattern)pattern).SetWindowVisualState(WindowVisualState.Normal);
                }
            } else if (!Quiet(session,input)) return Changed;
            return Activated;
        }

        static int Activate(Process p,IntPtr window,int session,uint input,Func<IDisposable> admit) {
            using (admit()) {
                if (!Owns(p,window,session) || !Quiet(session,input)) return Changed;
                if (InFront(p,window,session)) return Already;
            }
            using (var status=new System.Windows.Forms.Form())
            using (var timeout=new System.Windows.Forms.Timer { Interval=2200 }) {
                status.Text="RDP test runner";
                status.ShowIcon=false;
                status.MaximizeBox=status.MinimizeBox=false;
                status.FormBorderStyle=System.Windows.Forms.FormBorderStyle.FixedSingle;
                status.StartPosition=System.Windows.Forms.FormStartPosition.CenterScreen;
                status.ClientSize=new System.Drawing.Size(278,50);
                status.Controls.Add(new System.Windows.Forms.Label {
                    Text="Activating the test window...",Dock=System.Windows.Forms.DockStyle.Fill,
                    TextAlign=System.Drawing.ContentAlignment.MiddleCenter
                });
                int result=TimedOut;
                var clock=Stopwatch.StartNew();
                timeout.Tick+=delegate { status.Close(); };
                status.Shown+=async delegate {
                    try {
                        var handle=status.Handle;
                        await System.Threading.Tasks.Task.Delay(330);
                        if (status.IsDisposed) return;
                        int stage=await System.Threading.Tasks.Task.Run(
                            ()=>Prepare(handle,p,window,session,input,admit,clock));
                        if (stage!=Activated) { result=stage; return; }
                        // A provider can update the session's input timestamp. From
                        // here on any further input or loss of the status window cancels.
                        uint stamp=LastInput();
                        for (int n=0;n<25 && GetForegroundWindow()!=handle;n++)
                            await System.Threading.Tasks.Task.Delay(25);
                        using (admit()) {
                            if (status.IsDisposed || !Owns(p,window,session) ||
                                !CanTransfer(handle,GetForegroundWindow(),stamp,LastInput(),clock.ElapsedMilliseconds))
                                result=Changed;
                            else result=SetForegroundWindow(window) ? Activated : NotConfirmed;
                        }
                    } catch (TimeoutException) { result=48; }
                      catch (InvalidOperationException) { result=Changed; }
                      catch (Exception) { result=Unavailable; }
                    finally { if (!status.IsDisposed) status.Close(); }
                };
                using (admit()) {
                    if (!Quiet(session,input) || !Owns(p,window,session)) return Changed;
                    if (InFront(p,window,session)) return Already;
                    timeout.Start();
                    status.Show();
                }
                System.Windows.Forms.Application.Run(status);
                return result;
            }
        }

        internal static int Request(Process p,int session,Func<IDisposable> admit) {
            var clock=Stopwatch.StartNew();
            IntPtr window=IntPtr.Zero;
            int settled=0;
            uint initial=LastInput();
            while (clock.ElapsedMilliseconds<18000) {
                if (p.WaitForExit(200)) return 43;
                p.Refresh();
                IntPtr next=p.MainWindowHandle;
                settled=next==window && Owns(p,next,session) ? settled+1 : 0;
                window=next;
                if (settled>=5) break;
            }
            if (settled<5) return NoWindow;
            int result=Unavailable;
            // Providers can be unresponsive. A late provider must revalidate
            // admission and cannot keep the privileged helper alive.
            var activation=new Thread(new ThreadStart(delegate {
                try { result=Activate(p,window,session,initial,admit); }
                catch (TimeoutException) { result=48; }
                catch (InvalidOperationException) { result=Changed; }
                catch (Exception) { result=Unavailable; }
            }));
            activation.IsBackground=true;
            activation.SetApartmentState(ApartmentState.STA);
            activation.Start();
            if (!activation.Join(3200)) return TimedOut;
            if (result!=Already && result!=Activated) return result;
            int consecutive=0;
            for (int n=0;n<12;n++) {
                if (p.WaitForExit(150)) return 43;
                consecutive=InFront(p,window,session) ? consecutive+1 : 0;
                if (consecutive>=4) return result;
            }
            return NotConfirmed;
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

        static IDisposable EnterFocus() {
            var gate=File.OpenRead(Path.Combine(plan.folder,"launch.open"));
            try {
                Demand(Here==plan.session && plan.foregroundLast && Held(FileIn("live")));
                Recheck();
                return gate;
            } catch { gate.Dispose(); throw; }
        }

        // Only the reviewed, embedded images can be started. No shell or
        // arguments. Pin both lists until the requested launches complete.
        static int StartInSession() {
            int count=0;
            var handles=new FileStream[plan.cleanupTargets.Length];
            try {
                Recheck();
                Demand(Here==plan.session && Held(FileIn("live")));
                Mark("ready");
                Demand(WaitFor("removed",12000) && Held(FileIn("live")));
                Mark("spent");
                for (int i=0;i<handles.Length;i++) {
                    var app=plan.cleanupTargets[i];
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
                        if (count<plan.targets.Length) {
                            Demand(WaitForFirstWindow(p.WaitForExit,delegate {
                                p.Refresh();
                                return p.MainWindowHandle;
                            }));
                        } else if (plan.foregroundLast) {
                            return LaunchFocus.Request(p,plan.session,EnterFocus);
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
            if (!WaitFor("done",plan.foregroundLast ? 39000 : 25000)) return 46;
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
