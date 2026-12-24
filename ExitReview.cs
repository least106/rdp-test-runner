// Optional operator UI. No parameters, command interpreter, auto-elevation, service or privileged file writes.
// The dispatcher cannot supply a PID. Only the handles checked by the operator remain open.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Security.AccessControl;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32.SafeHandles;

[assembly: AssemblyVersion("0.2.8.0")]
namespace RdpTest {
    [DataContract]
    sealed class Seen {
        [DataMember(IsRequired=true)] public int pid { get; set; }
        [DataMember(IsRequired=true)] public string created { get; set; }
        [DataMember(IsRequired=true)] public string state { get; set; }
    }
    [DataContract]
    sealed class Run {
        [DataMember(IsRequired=true)] public string id { get; set; }
        [DataMember(IsRequired=true)] public int session { get; set; }
        [DataMember(IsRequired=true)] public int workerPid { get; set; }
        [DataMember(IsRequired=true)] public bool interactive { get; set; }
        [DataMember] public bool? managed { get; set; }
        [DataMember] public string userSid { get; set; }
        [DataMember] public string submitterSid { get; set; }
        [DataMember] public int originSessionId { get; set; }
        [DataMember] public string mode { get; set; }
        [DataMember] public string rootStartedAt { get; set; }
        [DataMember] public string observedAt { get; set; }
        [DataMember] public int rootPid { get; set; }
        [DataMember] public Seen[] externalProcesses { get; set; }

        public static Run Read(string id, string leaf) {
            string path = AppDomain.CurrentDomain.BaseDirectory;
            foreach (string part in new [] {"state","jobs",Guid.ParseExact(id,"N").ToString("N"),leaf}) {
                path = Path.Combine(path,part);
                if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0) throw new InvalidDataException();
            }
            using (var stream = new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.ReadWrite | FileShare.Delete)) {
                if (stream.Length > 131072) throw new InvalidDataException();
                return (Run)new DataContractJsonSerializer(typeof(Run)).ReadObject(stream);
            }
        }
        public bool Matches(Run start, string key, string sid, int current) {
            return session == current && id == key && workerPid > 0 && interactive && rootPid > 0 &&
                start.session == current && start.id == key && start.workerPid == workerPid &&
                start.userSid == sid && start.submitterSid == sid && start.mode == "run" &&
                start.originSessionId > 0 && start.originSessionId != current &&
                start.interactive && start.managed == false && externalProcesses != null && externalProcesses.Length <= 64;
        }
    }

    sealed class ExitPermit : IDisposable {
        [DllImport("kernel32.dll")] static extern bool IsProcessCritical(SafeFileHandle process, out bool critical);
        [DllImport("kernel32.dll")] static extern bool GetProcessInformation(SafeFileHandle process, int type, out uint value, int size);
        [DllImport("kernel32.dll")] static extern bool TerminateProcess(SafeFileHandle process, uint exitCode);
        [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(SafeFileHandle process, uint milliseconds);
        [DllImport("advapi32.dll")] static extern bool OpenProcessToken(SafeFileHandle process, int access, out SafeFileHandle token);
        [DllImport("kernel32.dll",CharSet=CharSet.Unicode)]
        static extern uint GetFinalPathNameByHandle(SafeFileHandle file, StringBuilder path, int length, int flags);

        static readonly string[] Excluded = {
            "system","registry","secure system","smss","csrss","wininit","services","lsass","lsaiso","svchost",
            "winlogon","logonui","consent","dwm","fontdrvhost","sihost","taskhostw","explorer","userinit",
            "shellexperiencehost","startmenuexperiencehost","runtimebroker","searchhost","ctfmon","textinputhost",
            "rdpclip","mstsc","msrdc","cmd","powershell","powershell_ise","pwsh","conhost","openconsole",
            "windowsterminal","wt","rundll32","taskmgr","mmc","msiexec","wscript","cscript","dllhost","mshta",
            "rdpdesktop","rdpcleanup","fancontrol","msmpeng","securityhealthservice","securityhealthsystray"
        };
        static bool BlockedName(string name) {
            string key = Path.GetFileNameWithoutExtension(name).Trim().ToLowerInvariant();
            return key.Length == 0 || Excluded.Contains(key) || key.StartsWith("fancontrol") || key.StartsWith("wallpaper");
        }
        internal static bool AllowedPath(string path, string original, string company) {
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
        internal static bool SafeFlags(bool criticalKnown, bool critical, bool levelKnown, uint protection) {
            return criticalKnown && !critical && levelKnown && protection == 0xfffffffe; // PROTECTION_LEVEL_NONE
        }
        readonly int session, pid;
        readonly string sid, signal;
        readonly long stamp;
        SafeFileHandle handle;
        EventWaitHandle ready;
        public string Image { get; private set; }
        public override string ToString() { return "PID " + pid + "    " + Image; }

        public ExitPermit(Run job, Seen app, string account) {
            session = job.session; pid = app.pid; sid = account;
            stamp = Int64.Parse(app.created, NumberStyles.None, CultureInfo.InvariantCulture);
            signal = Activity.Signal(job.id,session,pid,app.created);
            if (pid <= 4 || pid == job.workerPid || pid == job.rootPid || pid == Process.GetCurrentProcess().Id ||
                app.state != "present" || stamp < DateTimeOffset.Parse(job.rootStartedAt).UtcDateTime.ToFileTimeUtc() ||
                stamp > DateTimeOffset.Parse(job.observedAt).UtcDateTime.ToFileTimeUtc()) throw new InvalidDataException();
            using (var query = Activity.OpenProcess(0x1000,false,pid)) Image = Verify(query);
        }
        string Verify(SafeFileHandle target) {
            bool critical;
            uint protection;
            SafeFileHandle token;
            if (target.IsInvalid || !Activity.SameSession(pid,session) || Activity.Start(target) != stamp ||
                !SafeFlags(IsProcessCritical(target,out critical),critical,
                    GetProcessInformation(target,7,out protection,4),protection) ||
                !OpenProcessToken(target,8,out token)) throw new UnauthorizedAccessException();
            using (token)
            using (var owner = new WindowsIdentity(token.DangerousGetHandle())) {
                if (owner.IsSystem || owner.User.Value != sid ||
                    owner.Groups.Any(group => group.Value == "S-1-5-6")) throw new UnauthorizedAccessException();
            }
            string path = Activity.Image(target);
            if (!AllowedPath(path,null,null) || new DriveInfo(path.Substring(0,1)).DriveType != DriveType.Fixed)
                throw new UnauthorizedAccessException();
            using (var file = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read)) {
                var final = new StringBuilder(32768);
                uint size = GetFinalPathNameByHandle(file.SafeFileHandle,final,final.Capacity,0);
                if (size == 0 || size >= final.Capacity || !String.Equals(final.ToString(),@"\\?\"+path,StringComparison.OrdinalIgnoreCase))
                    throw new UnauthorizedAccessException();
                var version = FileVersionInfo.GetVersionInfo(path);
                if (!AllowedPath(path,version.OriginalFilename,version.CompanyName)) throw new UnauthorizedAccessException();
            }
            return path;
        }
        public void Arm() {
            // Never open a terminate handle until the operator checked this exact instance.
            handle = Activity.OpenProcess(0x1000 | 0x100000 | 1,false,pid);
            if (Verify(handle) != Image) throw new UnauthorizedAccessException();
            bool created;
            // Explicitly let the filtered token of this account read the high-integrity indicator.
            var access = new EventWaitHandleSecurity();
            access.AddAccessRule(new EventWaitHandleAccessRule(new SecurityIdentifier(sid),
                EventWaitHandleRights.Synchronize,AccessControlType.Allow));
            ready = new EventWaitHandle(false,EventResetMode.ManualReset,signal,out created,access);
            if (!created) { ready.Dispose(); ready=null; throw new InvalidOperationException(); }
            EventWaitHandle stale;
            if (EventWaitHandle.TryOpenExisting(signal+".request",EventWaitHandleRights.Synchronize,out stale)) {
                stale.Dispose();
                throw new InvalidOperationException();
            }
            ready.Set();
        }
        public bool Finished(Func<bool> valid) {
            if (WaitForSingleObject(handle,0) != 258) return true;
            EventWaitHandle request;
            if (!EventWaitHandle.TryOpenExisting(signal+".request",
                EventWaitHandleRights.Modify | EventWaitHandleRights.ReadPermissions,out request)) return false;
            using (request) {
                ready.Reset();
                if (request.GetAccessControl().GetOwner(typeof(SecurityIdentifier)).Value != sid ||
                    Verify(handle) != Image || !valid()) return true;
                // Only this pinned kernel object. No look-up by PID, process tree or window message here.
                if (TerminateProcess(handle,125) && WaitForSingleObject(handle,1500) == 0) request.Set();
                return true;
            }
        }
        public void Dispose() {
            if (ready != null) { ready.Reset(); ready.Dispose(); ready=null; }
            if (handle != null) { handle.Dispose(); handle=null; }
        }
    }

    sealed class Review : Form {
        readonly int session = Process.GetCurrentProcess().SessionId;
        readonly string sid = WindowsIdentity.GetCurrent().User.Value;
        readonly TextBox key = new TextBox { Width=300, MaxLength=64, AccessibleName="任务 ID" };
        readonly Button load = new Button { Text="读取任务", Width=100, Enabled=false };
        readonly Button allow = new Button { Text="授权结束所选程序（10 分钟）", Width=235, Enabled=false };
        const string Hint = "请先在左上方粘贴本次交互测试的 32 位任务 ID，再点击「读取任务」。";
        readonly Label note = new Label { AutoSize=true, Text=Hint };
        readonly CheckedListBox apps = new CheckedListBox { Dock=DockStyle.Fill, CheckOnClick=true, HorizontalScrollbar=true };
        readonly List<ExitPermit> pinned = new List<ExitPermit>();
        readonly System.Windows.Forms.Timer tick = new System.Windows.Forms.Timer { Interval=300 };
        readonly Stopwatch age = new Stopwatch();
        DateTime deadline;

        bool Active() {
            return session > 0 && session != TestSessionApi.ConsoleSessionId() &&
                TestSessionApi.Sessions().Any(s => s.Id == session && s.UserSid == sid && s.Protocol == 2 &&
                    s.State == 0 && String.IsNullOrEmpty(s.Error)) && TestSessionApi.InputDesktop() == "Default";
        }
        internal static bool Within(TimeSpan elapsed, DateTime now, DateTime end) {
            return elapsed.TotalMinutes < 10 && now < end;
        }
        bool Valid() { return Active() && Within(age.Elapsed,DateTime.UtcNow,deadline); }
        void Revoke() {
            tick.Stop();
            foreach (var permit in pinned) permit.Dispose();
            pinned.Clear();
        }
        internal static bool ValidKey(string value) {
            Guid id;
            return Guid.TryParseExact(value,"N",out id) && id != Guid.Empty && id.ToString("N") == value;
        }
        void ReadApps() {
            apps.Items.Clear();
            allow.Enabled=false;
            try {
                if (!ValidKey(key.Text)) { note.Text=Hint; return; }
                if (!Active()) throw new InvalidDataException();
                var start = Run.Read(key.Text,"started.json");
                var job = Run.Read(key.Text,"activity.json");
                if (!job.Matches(start,key.Text,sid,session)) throw new InvalidDataException();
                foreach (var app in job.externalProcesses) {
                    try { apps.Items.Add(new ExitPermit(job,app,sid),false); }
                    catch { /* Unknown, protected, exited or inaccessible instances are never selectable. */ }
                }
                note.Text = "可选 " + apps.Items.Count + " 个。已退出、受保护或身份不明的程序不可选。";
                allow.Enabled = apps.Items.Count > 0;
            } catch (FileNotFoundException) { note.Text="未找到任务记录。请核对 ID，并确认测试程序已经启动。"; }
            catch (DirectoryNotFoundException) { note.Text="找不到这个任务 ID 对应的目录。请核对 ID 和安装位置。"; }
            catch { note.Text="无法核实任务、账号或测试会话。未授权。"; }
        }
        void ArmChecked() {
            if (apps.CheckedItems.Count == 0) { note.Text="请先核对完整路径并勾选本次允许结束的程序。"; return; }
            try {
                if (!Active()) throw new InvalidOperationException();
                foreach (ExitPermit permit in apps.CheckedItems) {
                    pinned.Add(permit);
                    permit.Arm();
                }
                key.Enabled=load.Enabled=allow.Enabled=apps.Enabled=false;
                deadline=DateTime.UtcNow.AddMinutes(10);
                age.Start();
                note.Text="仅对已勾选实例有效，" + deadline.ToLocalTime().ToString("HH:mm:ss") + " 到期。关闭此窗口立即撤销。";
                tick.Start();
            } catch { Revoke(); note.Text="实例已变更或无法确认权限。请重新读取。"; }
        }
        void Poll() {
            try {
                if (!Valid()) { Close(); return; }
                for (int i=pinned.Count-1; i>=0; i--) {
                    if (!pinned[i].Finished(Valid)) continue;
                    pinned[i].Dispose();
                    pinned.RemoveAt(i);
                }
                if (pinned.Count == 0) Close();
            } catch { Close(); }
        }
        Review() {
            Text="RDP 测试 · 本次退出授权";
            Width=840; Height=390; MinimumSize=new System.Drawing.Size(760,320);
            var top = new FlowLayoutPanel { Dock=DockStyle.Top, AutoSize=true, Padding=new Padding(3) };
            var label = new Label { Text="任务 ID", Width=57, Height=23, TextAlign=System.Drawing.ContentAlignment.MiddleLeft };
            top.Controls.AddRange(new Control[] { label, key, load, allow, note });
            top.SetFlowBreak(allow,true);
            AcceptButton=load;
            var warn = new Label { Dock=DockStyle.Bottom, Height=40,
                Text="仅勾选本次测试启动的程序。此账号可在有效期内请求强制结束所选实例，可能丢失未保存的内容。\r\n不会结束同名的新进程或自动包含子进程。授权期间请保持本窗口打开。" };
            Controls.AddRange(new Control[] {apps,top,warn});
            key.TextChanged += delegate {
                apps.Items.Clear();
                allow.Enabled=false;
                load.Enabled=ValidKey(key.Text);
                note.Text=load.Enabled ? "点击「读取任务」核对本次测试的程序路径和 PID。" : Hint;
            };
            load.Click += delegate { ReadApps(); };
            allow.Click += delegate { ArmChecked(); };
            tick.Tick += delegate { Poll(); };
            FormClosed += delegate { Revoke(); };
        }
        [STAThread]
        static int Main(string[] args) {
            if (args.Length != 0 || !new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator))
                return 1;
            try {
                Application.SetUnhandledExceptionMode(UnhandledExceptionMode.ThrowException);
                using (var form = new Review()) {
                    if (!form.Active()) return 1;
                    try { Application.Run(form); }
                    finally { form.Revoke(); form.tick.Dispose(); }
                }
                return 0;
            } catch { return 1; }
        }
    }
}
