// Operator UI and single-use review of a registered test companion.
// No caller-supplied PID, executable path, command or elevated shell.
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
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32.SafeHandles;

[assembly: AssemblyVersion("0.2.11.0")]
namespace RdpTest {
    [DataContract]
    sealed class Seen {
        [DataMember(IsRequired=true)] public int pid { get; set; }
        [DataMember(IsRequired=true)] public string created { get; set; }
        [DataMember(IsRequired=true)] public string state { get; set; }
        [DataMember] public string observedAt { get; set; }
        [DataMember] public string image { get; set; }
    }
    [DataContract]
    sealed class Companion {
        [DataMember] public string registration { get; set; }
        [DataMember] public string image { get; set; }
        [DataMember] public string description { get; set; }
        [DataMember] public string suite { get; set; }
        [DataMember] public string sha256 { get; set; }
    }
    [DataContract]
    sealed class Registration {
        [DataMember] public string project { get; set; }
        [DataMember] public string sourceRoot { get; set; }
        [DataMember] public string snapshot { get; set; }
        [DataMember] public string snapshotRoot { get; set; }
        [DataMember] public string[] submitterSids { get; set; }
        [DataMember] public Companion cleanupTarget { get; set; }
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
        [DataMember] public string project { get; set; }
        [DataMember] public string suite { get; set; }
        [DataMember] public string started { get; set; }
        [DataMember] public string rootStartedAt { get; set; }
        [DataMember] public string observedAt { get; set; }
        [DataMember] public int rootPid { get; set; }
        [DataMember] public string snapshot { get; set; }
        [DataMember] public string rootExitedAt { get; set; }
        [DataMember] public string observationError { get; set; }
        [DataMember] public int? rootExitCode { get; set; }
        [DataMember] public Companion confirmCleanup { get; set; }
        [DataMember] public Seen[] externalProcesses { get; set; }

        public static string Child(string parent, string name) {
            string path = Path.Combine(parent,name);
            if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0) throw new InvalidDataException();
            return path;
        }
        public static Run Read(string directory, string leaf) {
            return ReadRecord<Run>(directory,leaf);
        }
        public static T ReadRecord<T>(string directory, string leaf) {
            string path = Child(directory,leaf);
            using (var stream = new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.ReadWrite | FileShare.Delete)) {
                if (stream.Length > 131072) throw new InvalidDataException();
                return (T)new DataContractJsonSerializer(typeof(T)).ReadObject(stream);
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

    // Names, times and grouping come from the bound start record. Presence is
    // always checked against the live process, even for completed jobs.
    sealed class Candidate {
        public Run Job;
        public Seen App;
        public string Title;
        public DateTime Started;
        public bool Running;
        public string Instance { get { return App.pid + "." + App.created; } }
        public string Identity { get { return Job.id + "." + Instance; } }
    }

    sealed class Catalog {
        public int ActiveJobs, Skipped;
        public Candidate[] Items = new Candidate[0];
        public bool CanNotify(string id) {
            return ValidKey(id) && Items.Any(x=>x.Running && x.Job.id == id);
        }
        static bool Name(string text) {
            return !String.IsNullOrEmpty(text) && text.Length <= 64 && text.All(c =>
                (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                (c >= '0' && c <= '9') || c == '-' || c == '_');
        }
        internal static bool ValidKey(string value) {
            Guid id;
            return Guid.TryParseExact(value,"N",out id) && id != Guid.Empty && id.ToString("N") == value;
        }
        static bool Running(string path) {
            if (File.Exists(Path.Combine(path,"result.json"))) return false;
            return Locked(path,"claimed");
        }
        internal static bool Locked(string path,string leaf) {
            try {
                using (File.Open(Run.Child(path,leaf), FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                    return false; // An abandoned worker no longer owns its claim.
            } catch (IOException e) {
                if ((e.HResult & 65535) == 32) return true;
                throw;
            }
        }
        public static bool StillRunning(string root, string id) {
            if (!ValidKey(id)) return false;
            try { return Running(Run.Child(Run.Child(Run.Child(root,"state"),"jobs"),id)); }
            catch (IOException) { return false; }
            catch (UnauthorizedAccessException) { return false; }
        }
        internal static DateTime Utc(string text) {
            return DateTimeOffset.ParseExact(text,"o",CultureInfo.InvariantCulture,DateTimeStyles.None).UtcDateTime;
        }
        public static Catalog Scan(string root, string sid, int session, long logon) {
            var catalog = new Catalog();
            if (session <= 0 || logon <= 0 || String.IsNullOrEmpty(sid)) return catalog;
            var jobs = new DirectoryInfo(Run.Child(Run.Child(root,"state"),"jobs"));
            var matches = new List<Candidate>();
            foreach (var directory in jobs.EnumerateDirectories()) {
                string key=directory.Name;
                if (!ValidKey(key)) continue;
                try {
                    if ((directory.Attributes & FileAttributes.ReparsePoint) != 0 ||
                        directory.CreationTimeUtc.ToFileTimeUtc() < logon) continue;
                    string path=directory.FullName;
                    if (!File.Exists(Path.Combine(path,"started.json"))) continue;
                    var start=Run.Read(path,"started.json");
                    if (!start.interactive || start.managed != false || start.id != key || start.mode != "run" ||
                        start.session != session || start.submitterSid != sid || start.userSid != sid ||
                        start.originSessionId <= 0 || start.originSessionId == session ||
                        !Name(start.project) || !Name(start.suite)) continue;
                    DateTime when=Utc(start.started);
                    if (when.ToFileTimeUtc() < logon || when > DateTime.UtcNow) continue;
                    bool running=Running(path);
                    if (running) catalog.ActiveJobs++;
                    if (!File.Exists(Path.Combine(path,"activity.json"))) continue;
                    var job=Run.Read(path,"activity.json");
                    if (!job.Matches(start,key,sid,session)) continue;
                    var launched=Utc(job.rootStartedAt);
                    var seen=Utc(job.observedAt);
                    if (launched < when || seen < launched || seen > DateTime.UtcNow) continue;
                    foreach (var app in job.externalProcesses) {
                        long stamp;
                        if (app == null || app.state != "present" || app.pid <= 4 || app.pid == job.workerPid ||
                            app.pid == job.rootPid || !Int64.TryParse(app.created,NumberStyles.None,CultureInfo.InvariantCulture,out stamp) ||
                            stamp < launched.ToFileTimeUtc() || stamp > seen.ToFileTimeUtc()) continue;
                        string[] live=Activity.Inspect(app.pid,session);
                        if (live[0] != "present" || live[1] != app.created || String.IsNullOrEmpty(live[2])) continue;
                        matches.Add(new Candidate { Job=job, App=app, Title=start.project+" / "+start.suite,
                            Running=running, Started=when });
                    }
                } catch (Exception e) {
                    // One unreadable or obsolete job cannot prevent review of the others.
                    if (!(e is IOException || e is UnauthorizedAccessException || e is SerializationException ||
                        e is FormatException || e is InvalidDataException || e is ArgumentException ||
                        e is System.Xml.XmlException)) throw;
                    catalog.Skipped++;
                }
            }
            // Ambiguous provenance cannot confer a second permit on another job.
            catalog.Items=matches.GroupBy(x=>x.Instance).Where(g=>g.Count()==1).Select(g=>g.First())
                .OrderByDescending(x=>x.Running).ThenByDescending(x=>x.Started).ThenBy(x=>x.App.pid).ToArray();
            return catalog;
        }
    }

    sealed class ExitPermit : IDisposable {
        [DllImport("kernel32.dll")] static extern bool IsProcessCritical(SafeFileHandle process, out bool critical);
        [DllImport("kernel32.dll")] static extern bool GetProcessInformation(SafeFileHandle process, int type, out uint value, int size);
        [DllImport("kernel32.dll")] static extern bool TerminateProcess(SafeFileHandle process, uint exitCode);
        [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(SafeFileHandle process, uint milliseconds);
        [DllImport("advapi32.dll")] static extern bool OpenProcessToken(SafeFileHandle process, int access, out SafeFileHandle token);
        [DllImport("advapi32.dll")] static extern bool GetTokenInformation(SafeFileHandle token,int type,out int value,int size,out int returned);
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
        public bool Elevated() {
            SafeFileHandle token;
            int elevated, length;
            if (!OpenProcessToken(handle,8,out token)) return false;
            using (token) return GetTokenInformation(token,20,out elevated,4,out length) && length==4 && elevated!=0;
        }
        void Pin() {
            handle = Activity.OpenProcess(0x1000 | 0x100000 | 1,false,pid);
            if (Verify(handle) != Image) throw new UnauthorizedAccessException();
        }
        public int FinishCompanion(Func<bool> current) {
            Pin();
            if (!Elevated() || !current() || Verify(handle)!=Image) return 5;
            return TerminateProcess(handle,125) && WaitForSingleObject(handle,1500)==0 ? 0 : 4;
        }
        public void Arm() {
            // Never open a terminate handle until the operator checked this exact instance.
            Pin();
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

    static class ReviewSession {
        public static readonly int Id = Process.GetCurrentProcess().SessionId;
        public static readonly string Sid = WindowsIdentity.GetCurrent().User.Value;
        public static readonly string Root = AppDomain.CurrentDomain.BaseDirectory;
        public static long Logon { get; private set; }

        public static bool Active() {
            if (Id <= 0 || Id == TestSessionApi.ConsoleSessionId() ||
                !TestSessionApi.Sessions().Any(s => s.Id == Id && s.UserSid == Sid && s.Protocol == 2 &&
                    s.State == 0 && String.IsNullOrEmpty(s.Error)) || TestSessionApi.InputDesktop() != "Default")
                return false;
            long current=TestSessionApi.LogonTime(Id);
            if (Logon == 0) Logon=current;
            return current == Logon;
        }
        public static Catalog Discover() {
            if (!Active()) throw new UnauthorizedAccessException();
            return Catalog.Scan(Root,Sid,Id,Logon);
        }
        // No job, path or program is supplied by a caller. The elevated window
        // discovers its own candidates again and requires explicit selection.
        public static int RequestReview(string noticeJob=null) {
            var catalog=Discover();
            if (catalog.Items.Length == 0 || (noticeJob != null && !catalog.CanNotify(noticeJob))) return 2;
            try {
                var start=new ProcessStartInfo {
                    FileName=Assembly.GetExecutingAssembly().Location, WorkingDirectory=Root,
                    UseShellExecute=true, Verb="runas", Arguments="--review"
                };
                using (var review=Process.Start(start)) return review == null ? 1 : 0;
            } catch (System.ComponentModel.Win32Exception e) {
                if (e.NativeErrorCode == 1223) return 1223;
                throw;
            }
        }
    }

    // Never open Windows consent on a timer. Check both clocks on a click
    // as well, since a queued click may be delivered before the timer tick.
    sealed class ExitPreview {
        public enum Choice { Waiting, Keep, OpenUac, Expired }
        public const int NoResponse = 1460; // ERROR_TIMEOUT, before ShellExecute
        const int Seconds = 20;
        readonly DateTime issued;
        public Choice Result { get; private set; }
        public ExitPreview(DateTime issued) { this.issued=issued; }
        public int Remaining(DateTime now,TimeSpan elapsed) {
            if (now<issued || elapsed<TimeSpan.Zero) return 0;
            double age=Math.Max((now-issued).TotalSeconds,elapsed.TotalSeconds);
            return age>=Seconds ? 0 : Seconds-(int)age;
        }
        public void Update(Choice action,DateTime now,TimeSpan elapsed) {
            if (Result!=Choice.Waiting) return;
            Result=Remaining(now,elapsed)==0 ? Choice.Expired : action;
        }
    }

    // The description is a label, never authority. For the one-confirmation
    // path, derive the target from the deployment record and original live job.
    sealed class ExitConfirmation {
        public Candidate Item;
        public string Purpose, Image, Digest;
        public DateTime Issued;
        static readonly StringComparison IgnoreCase=StringComparison.OrdinalIgnoreCase;
        static string Hash(Stream stream) {
            using (var sha=SHA256.Create()) return BitConverter.ToString(sha.ComputeHash(stream)).Replace("-","");
        }
        static string FileHash(string path) {
            using (var file=File.Open(path,FileMode.Open,FileAccess.Read,FileShare.Read)) return Hash(file);
        }
        internal static bool SafeText(string text) {
            return text!=null && text.Length>=4 && text.Length<=80 && text.Trim()==text &&
                Regex.IsMatch(text,@"\A[\p{L}\p{N}][\p{L}\p{N} ,._()\uff0c\u3002\u3001\uff08\uff09-]+\z");
        }
        internal static ExitConfirmation Match(string root,string id,string sid,int session,long logon,Catalog catalog) {
            if (!Catalog.ValidKey(id) || catalog.ActiveJobs!=1 || !catalog.CanNotify(id)) return null;
            var jobs=Run.Child(Run.Child(root,"state"),"jobs");
            var dir=Run.Child(jobs,id);
            var item=catalog.Items.Where(x=>x.Job.id==id).SingleOrDefault();
            if (item==null || !item.Running || !Catalog.StillRunning(root,id) || !Catalog.Locked(dir,"finish.claim")) return null;
            var start=Run.Read(dir,"started.json");
            var request=start.confirmCleanup;
            var job=item.Job;
            var app=item.App;
            if (request==null || !Catalog.ValidKey(request.registration) || !SafeText(request.description) ||
                !job.Matches(start,id,sid,session) || start.started==null || Catalog.Utc(start.started)!=item.Started ||
                item.Started.ToFileTimeUtc()<logon || start.project+" / "+start.suite!=item.Title ||
                job.rootExitCode!=0 || String.IsNullOrEmpty(job.rootExitedAt) || !String.IsNullOrEmpty(job.observationError) ||
                job.externalProcesses.Any(x=>x==null || (x.state!="exited" && x.state!="replaced" && x!=app)) ||
                job.externalProcesses.Count(x=>String.Equals(x.image,app.image,IgnoreCase))!=1 ||
                !Regex.IsMatch(app.image??"", @"\A[A-Za-z0-9][A-Za-z0-9_-]{0,62}\.exe\z") || request.image!=app.image ||
                Catalog.Utc(app.observedAt)>Catalog.Utc(job.rootExitedAt) ||
                File.Exists(Path.Combine(root,"state","inbox",sid,id+".cancel"))) return null;
            var claim=Run.Child(dir,"finish.claim");
            var issued=File.GetCreationTimeUtc(claim);
            var elapsed=DateTime.UtcNow-issued;
            if (elapsed<TimeSpan.Zero || elapsed.TotalSeconds>=60 || issued<Catalog.Utc(job.rootExitedAt)) return null;
            var reg=Run.ReadRecord<Registration>(Run.Child(root,"registry"),start.project+".json");
            var target=reg.cleanupTarget;
            if (reg.project!=start.project || target==null || target.suite!=start.suite || target.image!=app.image ||
                reg.submitterSids==null || reg.submitterSids.Length!=1 || reg.submitterSids[0]!=sid ||
                !Regex.IsMatch(reg.snapshot??"",@"\A[a-f0-9]{64}\z") || reg.snapshot!=start.snapshot ||
                !Regex.IsMatch(target.sha256??"",@"\A[A-F0-9]{64}\z") ||
                !String.Equals(reg.snapshotRoot,Path.Combine(root,"snapshots",request.registration),IgnoreCase)) return null;
            string image;
            using(var handle=Activity.OpenProcess(0x1000,false,app.pid)) {
                if (handle.IsInvalid || Activity.Start(handle).ToString(CultureInfo.InvariantCulture)!=app.created ||
                    !Activity.SameSession(app.pid,session)) return null;
                image=Activity.Image(handle);
            }
            if (!ExitPermit.AllowedPath(image,null,null) ||
                !String.Equals(image,Path.Combine(reg.sourceRoot,app.image),IgnoreCase) ||
                new DriveInfo(image.Substring(0,1)).DriveType!=DriveType.Fixed) return null;
            var info=FileVersionInfo.GetVersionInfo(image);
            if (!ExitPermit.AllowedPath(image,info.OriginalFilename,info.CompanyName) ||
                FileHash(Run.Child(reg.sourceRoot,app.image))!=target.sha256 ||
                FileHash(Run.Child(Run.Child(Run.Child(root,"snapshots"),request.registration),app.image))!=target.sha256) return null;
            // Bind both sides of the Windows consent dialog to exactly what was shown.
            var bytes=Encoding.UTF8.GetBytes(String.Join("\n",new [] {id,item.Instance,item.Title,image,
                start.started,start.snapshot,job.rootStartedAt,job.rootPid.ToString(),job.workerPid.ToString(),
                request.registration,request.description,target.sha256,issued.Ticks.ToString(),logon.ToString()}));
            using(var data=new MemoryStream(bytes))
                return new ExitConfirmation {Item=item,Purpose=request.description,Image=image,Digest=Hash(data),Issued=issued};
        }
        static ExitConfirmation Current(string id) {
            var catalog=ReviewSession.Discover();
            var match=Match(ReviewSession.Root,id,ReviewSession.Sid,ReviewSession.Id,ReviewSession.Logon,catalog);
            if (match==null || Activity.Approved(id,ReviewSession.Id,match.Item.App.pid,match.Item.App.created))
                throw new InvalidOperationException();
            var visible=Activity.Visible();
            if (!visible.Contains(match.Item.App.pid) || visible.Any(pid=>pid!=match.Item.App.pid &&
                String.Equals(Activity.Inspect(pid,ReviewSession.Id).ElementAtOrDefault(2),match.Item.App.image,IgnoreCase)))
                throw new InvalidOperationException();
            return match;
        }
        public static int Offer(string id) {
            try {
                var clock=Stopwatch.StartNew();
                var before=Current(id);
                var preview=new ExitPreview(before.Issued);
                using (var notice=new Notice(before,preview,clock)) {
                    Application.Run(notice);
                }
                if (preview.Result==ExitPreview.Choice.Expired) return ExitPreview.NoResponse;
                if (preview.Result!=ExitPreview.Choice.OpenUac) return 1223;
                if (Current(id).Digest!=before.Digest) return 5;
                if (preview.Remaining(DateTime.UtcNow,clock.Elapsed)==0) return ExitPreview.NoResponse;
                var start=new ProcessStartInfo {
                    FileName=Assembly.GetExecutingAssembly().Location,WorkingDirectory=ReviewSession.Root,
                    UseShellExecute=true,Verb="runas",Arguments="--confirm "+id+" "+before.Digest
                };
                using(var child=Process.Start(start)) {
                    if (child==null || !child.WaitForExit(55000)) return 3;
                    return child.ExitCode;
                }
            } catch (System.ComponentModel.Win32Exception e) {
                return e.NativeErrorCode==1223 ? 1223 : 5;
            } catch { return 5; }
        }
        public static int Confirm(string id,string digest) {
            try {
                var match=Current(id);
                if (match.Digest!=digest) return 5;
                using(var permit=new ExitPermit(match.Item.Job,match.Item.App,ReviewSession.Sid)) {
                    if (permit.Image!=match.Image) return 5;
                    return permit.FinishCompanion(delegate {
                        return Current(id).Digest==digest && ReviewSession.Active();
                    });
                }
            } catch { return 5; }
        }
    }

    // An opt-in notice is limited to a visible, interactive test. Merely showing
    // or ignoring it cannot bring up a UAC prompt or authorize a process.
    sealed class Notice : Form {
        readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer { Interval=1000 };
        readonly Stopwatch age = Stopwatch.StartNew();
        protected override bool ShowWithoutActivation { get { return true; } }
        protected override CreateParams CreateParams {
            get {
                var p=base.CreateParams;
                p.ExStyle |= 0x08000000 | 0x80; // WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW
                return p;
            }
        }
        public Notice(ExitConfirmation plan,ExitPreview preview,Stopwatch clock) {
            Text="RDP 测试 · 本次退出确认";
            FormBorderStyle=FormBorderStyle.FixedToolWindow;
            ShowInTaskbar=false;
            StartPosition=FormStartPosition.Manual;
            ClientSize=new System.Drawing.Size(540,228);
            var text=new Label {Left=14, Top=12, Width=510, Height=108, UseMnemonic=false,AutoEllipsis=true,
                Text=plan.Item.Title+"    "+plan.Item.App.image+"    PID "+plan.Item.App.pid+
                  "\r\nAI 提供的用途："+plan.Purpose+"\r\n路径："+plan.Image};
            var warning=new Label {Left=14,Top=123,Width=510,Height=53,
                Text="确认 RdpCleanup.exe 的 UAC 将强制结束以上实例一次。"+
                     "\r\n未保存内容可能丢失。拒绝可保留程序。"};
            var countdown=new Label {Left=14,Top=187,Width=267,Height=26};
            var cancel=new Button {Text="保留程序",Left=286,Top=179,Width=110,Height=34};
            var open=new Button {Text="打开 UAC",Left=404,Top=179,Width=119,Height=34};
            Controls.AddRange(new Control[] {text,warning,countdown,cancel,open});
            var area=Screen.PrimaryScreen.WorkingArea;
            Location=new System.Drawing.Point(area.Right-Width-12,area.Bottom-Height-12);
            TopMost=true;
            CancelButton=cancel;
            Action<ExitPreview.Choice> update=delegate(ExitPreview.Choice action) {
                try {
                    if (!ReviewSession.Active() || !Catalog.StillRunning(ReviewSession.Root,plan.Item.Job.id))
                        action=ExitPreview.Choice.Keep;
                } catch { action=ExitPreview.Choice.Keep; }
                DateTime now=DateTime.UtcNow;
                TimeSpan elapsed=clock.Elapsed;
                preview.Update(action,now,elapsed);
                if (preview.Result!=ExitPreview.Choice.Waiting) { timer.Stop(); Close(); return; }
                countdown.Text=preview.Remaining(now,elapsed)+" 秒后自动拒绝，保留程序";
            };
            cancel.Click+=delegate {update(ExitPreview.Choice.Keep);};
            open.Click+=delegate {update(ExitPreview.Choice.OpenUac);};
            timer.Interval=250;
            timer.Tick+=delegate {update(ExitPreview.Choice.Waiting);};
            Shown+=delegate {timer.Start(); update(ExitPreview.Choice.Waiting);};
            FormClosed+=delegate {timer.Dispose();};
        }
        public Notice(string job) {
            Text="RDP 测试";
            FormBorderStyle=FormBorderStyle.FixedToolWindow;
            ShowInTaskbar=false;
            StartPosition=FormStartPosition.Manual;
            ClientSize=new System.Drawing.Size(380,114);
            var title=new Label {Text="测试桌面检测到新打开的应用", AutoSize=true, Left=14, Top=12};
            var hint=new Label {Text="如需允许测试结束这些程序，请核对后逐项勾选。", AutoSize=true, Left=14, Top=37};
            var open=new Button {Text="查看并授权…", Width=134, Height=30, Left=226, Top=70};
            var dismiss=new Button {Text="忽略", Width=78, Height=30, Left=138, Top=70};
            Controls.AddRange(new Control[] {title,hint,open,dismiss});
            var area=Screen.PrimaryScreen.WorkingArea;
            Location=new System.Drawing.Point(area.Right-Width-12,area.Bottom-Height-12);
            TopMost=true;
            open.Click += delegate {
                timer.Stop();
                Close();
                ReviewSession.RequestReview(job);
            };
            dismiss.Click += delegate { Close(); };
            timer.Tick += delegate {
                if (age.Elapsed.TotalSeconds >= 25 || !Catalog.StillRunning(ReviewSession.Root,job) ||
                    !ReviewSession.Active()) Close();
            };
            Shown += delegate { timer.Start(); };
            FormClosed += delegate { timer.Dispose(); };
        }
    }

    sealed class Review : Form {
        readonly Button reload = new Button {Text="刷新",Width=76,Height=30};
        readonly Button allow = new Button {Text="授权结束所选程序",Width=180,Height=30,Enabled=false};
        readonly Label note = new Label {Dock=DockStyle.Fill, TextAlign=System.Drawing.ContentAlignment.MiddleLeft};
        readonly Label detail = new Label {Dock=DockStyle.Top,Height=44, AutoEllipsis=true};
        readonly ListView apps = new ListView {Dock=DockStyle.Fill,View=View.Details,CheckBoxes=true,
            FullRowSelect=true,MultiSelect=false,HideSelection=false,ShowItemToolTips=true,HeaderStyle=ColumnHeaderStyle.Nonclickable};
        readonly List<ExitPermit> pinned = new List<ExitPermit>();
        readonly System.Windows.Forms.Timer tick = new System.Windows.Forms.Timer { Interval=300 };
        readonly Stopwatch age = new Stopwatch();
        DateTime deadline;

        internal static bool Within(TimeSpan elapsed, DateTime now, DateTime end) {
            return elapsed.TotalMinutes < 10 && now < end;
        }
        bool Valid() { return ReviewSession.Active() && Within(age.Elapsed,DateTime.UtcNow,deadline); }
        void Revoke() {
            tick.Stop();
            foreach (var permit in pinned) permit.Dispose();
            pinned.Clear();
        }
        static string Context(Candidate item) {
            return item.Title+"   ·   "+item.Started.ToLocalTime().ToString("MM-dd HH:mm:ss")+"   ·   "+item.Job.id;
        }
        void UpdateButtons() {
            int count=apps.CheckedItems.Count;
            allow.Enabled=count > 0;
            allow.Text=count > 0 ? "授权结束所选程序 ("+count+")" : "授权结束所选程序";
            reload.Enabled=count == 0;
        }
        void LoadApps() {
            apps.BeginUpdate();
            try {
                apps.Items.Clear();
                detail.Text="选中一行查看完整路径和来源。只勾选本次测试启动的程序。";
                var catalog=ReviewSession.Discover();
                int active=0, leftover=0;
                foreach (var item in catalog.Items) {
                    try {
                        using (var verified=new ExitPermit(item.Job,item.App,ReviewSession.Sid)) {
                            var row=new ListViewItem(new [] {Path.GetFileName(verified.Image),item.App.pid.ToString(),
                                item.Running ? "运行中" : "历史残留",item.Title,
                                item.Started.ToLocalTime().ToString("MM-dd HH:mm"), verified.Image});
                            row.Tag=item;
                            row.ToolTipText=verified.Image+"\r\n"+Context(item);
                            apps.Items.Add(row);
                            if (item.Running) active++; else leftover++;
                        }
                    } catch { /* Never display unverified process instances. */ }
                }
                note.Text="当前任务 "+catalog.ActiveJobs+"    可选程序 "+active+"    历史残留 "+leftover+
                    (catalog.Skipped>0 ? "    跳过异常记录 "+catalog.Skipped : "");
                if (apps.Items.Count == 0) detail.Text="暂无可授权的应用。程序启动后点「刷新」。已退出、受保护或身份不明的实例不会列出。";
            } catch {
                apps.Items.Clear();
                note.Text="无法读取本次登录的任务。请核对当前测试会话。";
            } finally { apps.EndUpdate(); UpdateButtons(); }
        }
        void ArmChecked() {
            if (apps.CheckedItems.Count == 0) return;
            try {
                var current=ReviewSession.Discover().Items.ToDictionary(x=>x.Identity);
                foreach (ListViewItem row in apps.CheckedItems) {
                    var shown=(Candidate)row.Tag;
                    Candidate match;
                    if (!current.TryGetValue(shown.Identity,out match) || match.Title != shown.Title ||
                        match.Started != shown.Started || match.Job.workerPid != shown.Job.workerPid ||
                        match.Job.rootPid != shown.Job.rootPid || match.Job.rootStartedAt != shown.Job.rootStartedAt)
                        throw new InvalidOperationException();
                    var permit=new ExitPermit(match.Job,match.App,ReviewSession.Sid);
                    pinned.Add(permit);
                    if (permit.Image != row.SubItems[5].Text) throw new InvalidOperationException();
                }
                if (!ReviewSession.Active()) throw new InvalidOperationException();
                foreach (var permit in pinned) permit.Arm();
                reload.Enabled=allow.Enabled=apps.Enabled=false;
                deadline=DateTime.UtcNow.AddMinutes(10);
                age.Start();
                note.Text="已授权 "+pinned.Count+" 个实例    "+deadline.ToLocalTime().ToString("HH:mm:ss")+" 到期    关闭窗口立即撤销";
                tick.Start();
            } catch {
                Revoke();
                LoadApps();
                note.Text="程序或任务已变化，或权限不足。请重新核对。";
            }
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
            Text="RDP 测试 · 退出授权    会话 "+ReviewSession.Id;
            Width=1020; Height=460; MinimumSize=new System.Drawing.Size(820,365);
            StartPosition=FormStartPosition.CenterScreen;
            Padding=new Padding(12);
            var head=new Panel {Dock=DockStyle.Top,Height=46};
            var actions=new FlowLayoutPanel {Dock=DockStyle.Right,Width=274};
            actions.Controls.AddRange(new Control[] {reload,allow});
            head.Controls.AddRange(new Control[] {note,actions});
            var bottom=new Panel {Dock=DockStyle.Bottom,Height=110,Padding=new Padding(0,10,0,0)};
            var warn = new Label {Dock=DockStyle.Bottom,Height=49,
                Text="授权后，同账号程序可在 10 分钟内按原任务请求强制结束已选实例，可能丢失未保存的数据。\r\n每个实例仅限一次，不含同名新程序或未选中的子进程。关闭本窗口即撤销。"};
            bottom.Controls.AddRange(new Control[] {detail,warn});
            apps.Columns.Add("应用",170);
            apps.Columns.Add("PID",70);
            apps.Columns.Add("任务状态",88);
            apps.Columns.Add("项目 / 用例",214);
            apps.Columns.Add("任务开始",110);
            apps.Columns.Add("完整路径",480);
            apps.SelectedIndexChanged += delegate {
                if (apps.SelectedItems.Count == 0) return;
                var row=apps.SelectedItems[0];
                detail.Text=row.SubItems[5].Text+"\r\n"+Context((Candidate)row.Tag);
            };
            apps.ItemChecked += delegate { if (!age.IsRunning) UpdateButtons(); };
            Controls.AddRange(new Control[] {apps,head,bottom});
            Shown += delegate { LoadApps(); };
            reload.Click += delegate { LoadApps(); };
            allow.Click += delegate { ArmChecked(); };
            tick.Tick += delegate { Poll(); };
            FormClosed += delegate { Revoke(); };
        }
        [STAThread]
        static int Main(string[] args) {
            bool confirm=args.Length==3 && args[0]=="--confirm" && Catalog.ValidKey(args[1]) &&
                Regex.IsMatch(args[2],@"\A[A-F0-9]{64}\z");
            if ((!confirm && args.Length>1) ||
                (args.Length==1 && args[0]!="--notice" && args[0]!="--review" && args[0]!="--finish")) return 1;
            try {
                if (!ReviewSession.Active()) return 1;
                bool elevated=new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator);
                Application.SetUnhandledExceptionMode(UnhandledExceptionMode.ThrowException);
                Application.EnableVisualStyles();
                if (confirm) return elevated ? ExitConfirmation.Confirm(args[1],args[2]) : 1;
                if (args.Length==1 && args[0]=="--finish") {
                    string id=Environment.GetEnvironmentVariable("RDP_TEST_FINISH_JOB");
                    Environment.SetEnvironmentVariable("RDP_TEST_FINISH_JOB",null);
                    return elevated || !Catalog.ValidKey(id) ? 1 : ExitConfirmation.Offer(id);
                }
                if (args.Length==1 && args[0]=="--notice") {
                    // Only narrows the notice lifetime. No selection or authority
                    // is carried over into the separate elevated process.
                    string job=Environment.GetEnvironmentVariable("RDP_TEST_NOTICE_JOB");
                    Environment.SetEnvironmentVariable("RDP_TEST_NOTICE_JOB",null);
                    if (elevated || !ReviewSession.Discover().CanNotify(job)) return 1;
                    using (var prompt=new Notice(job)) Application.Run(prompt);
                    return 0;
                }
                if (!elevated) {
                    if (args.Length != 0) return 1;
                    if (ReviewSession.Discover().Items.Length == 0) {
                        MessageBox.Show("当前测试桌面没有检测到仍在运行的外部应用。","RDP 测试");
                        return 0;
                    }
                    return ReviewSession.RequestReview();
                }
                using (var form = new Review()) {
                    try { Application.Run(form); }
                    finally { form.Revoke(); form.tick.Dispose(); }
                }
                return 0;
            } catch { return 1; }
        }
    }
}
