// Operator UI and single-use review of observed test companions.
// The elevated entry point accepts no PID, executable path or command.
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
#if RDP_CORE
using EventAccess = System.Threading.EventWaitHandleAcl;
#else
using EventAccess = System.Threading.EventWaitHandle;
#endif

namespace RdpTest {
    [DataContract]
    sealed class Seen {
        public string Instance { get { return pid.ToString(CultureInfo.InvariantCulture)+"."+created; } }
        [DataMember(IsRequired=true)] public int pid { get; set; }
        [DataMember(IsRequired=true)] public string created { get; set; }
        [DataMember(IsRequired=true)] public string state { get; set; }
        [DataMember] public string observedAt { get; set; }
        [DataMember] public string image { get; set; }
    }
    [DataContract]
    sealed class RunTarget {
        [DataMember] public string image { get; set; }
        [DataMember] public string path { get; set; }
        [DataMember] public string sha256 { get; set; }
    }
    [DataContract]
    sealed class Submitted {
        [DataMember] public Companion confirmCleanup { get; set; }
        [DataMember] public object trackDelivery { get; set; }
        [DataMember] public string id { get; set; }
        [DataMember] public string reviewOf { get; set; }
        [DataMember] public string mode { get; set; }
        [DataMember] public int targetSessionId { get; set; }
        [DataMember] public int originSessionId { get; set; }
        [DataMember] public string targetUserSid { get; set; }
        [DataMember] public string targetAccount { get; set; }
        [DataMember] public string consoleLogon { get; set; }
        [DataMember] public string project { get; set; }
        [DataMember] public string suite { get; set; }
        [DataMember] public string snapshot { get; set; }
        [DataMember] public string approvalId { get; set; }
    }
    [DataContract]
    sealed class ReviewAttempt {
        [DataMember] public string id { get; set; }
        [DataMember] public string offerId { get; set; }
        [DataMember] public string batchId { get; set; }
        [DataMember] public string desktop { get; set; }
        [DataMember] public object retry { get; set; }
        [DataMember] public string receivedAt { get; set; }
    }
    [DataContract]
    sealed class ReviewDispatch {
        [DataMember] public string instance { get; set; }
        [DataMember] public string error { get; set; }
    }
    [DataContract]
    sealed class Companion {
        [DataMember] public RunTarget[] targets { get; set; }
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
    sealed class ExitChoice {
        [DataMember] public string consoleLogon { get; set; }
        [DataMember] public string id { get; set; }
        [DataMember] public string offerId { get; set; }
        [DataMember] public string choice { get; set; }
        [DataMember] public string chosenAt { get; set; }
        [DataMember] public object remind { get; set; }
        [DataMember] public string batchId { get; set; }
    }
    [DataContract]
    sealed class IdleReminder {
        [DataMember] public string kind { get; set; }
        [DataMember] public string id { get; set; }
        [DataMember] public string state { get; set; }
        [DataMember] public string original { get; set; }
        [DataMember] public string busyAt { get; set; }
        [DataMember] public string claimedAt { get; set; }
        [DataMember] public string batchId { get; set; }
        [DataMember] public string offerId { get; set; }
        [DataMember] public string offeredAt { get; set; }
    }
    [DataContract]
    sealed class ExitOffer {
        [DataMember] public object trackDelivery { get; set; }
        [DataMember] public string reviewJobId { get; set; }
        [DataMember] public string stage { get; set; }
        [DataMember] public string reason { get; set; }
        [DataMember] public string handoff { get; set; }
        [DataMember] public string consentDesktop { get; set; }
        [DataMember] public string finished { get; set; }
        [DataMember] public object uacRequested { get; set; }
        // A pre-Windows receipt omits these fields entirely. Even a null
        // value is ambiguous and must rule out another prompt.
        internal bool HasHelperEvidence { get; private set; }
        [DataMember] object requestedAt { get { return null; } set { HasHelperEvidence=true; } }
        [DataMember] object uacRequestedAt { get { return null; } set { HasHelperEvidence=true; } }
        [DataMember] object helperExitCode { get { return null; } set { HasHelperEvidence=true; } }
        [DataMember] object helperCheckMs { get { return null; } set { HasHelperEvidence=true; } }
        [DataMember] object helperTiming { get { return null; } set { HasHelperEvidence=true; } }
        [DataMember] public string state { get; set; }
        [DataMember] public string offerId { get; set; }
        [DataMember] public string offeredAt { get; set; }
        [DataMember] public string logon { get; set; }
        [DataMember] public string batchId { get; set; }
        [DataMember] public Seen[] instances { get; set; }
        [DataMember] public string created { get; set; }
        [DataMember] public string image { get; set; }
        // A batch timeout can explicitly serialize a null scalar PID.
        // Each Seen entry still requires its own verified process identity.
        [DataMember] public int? pid { get; set; }
    }
    [DataContract]
    sealed class Run {
        [DataMember] public string state { get; set; }
        [DataMember] public string reviewOf { get; set; }
        [DataMember] public int? exitCode { get; set; }
        [DataMember] public ExitOffer exitReview { get; set; }
        [DataMember(IsRequired=true)] public string id { get; set; }
        [DataMember(IsRequired=true)] public int session { get; set; }
        [DataMember(IsRequired=true)] public int workerPid { get; set; }
        [DataMember(IsRequired=true)] public bool interactive { get; set; }
        [DataMember] public bool? managed { get; set; }
        [DataMember] public string userSid { get; set; }
        [DataMember] public string account { get; set; }
        [DataMember] public string approvalId { get; set; }
        [DataMember] public string submitterSid { get; set; }
        [DataMember] public int originSessionId { get; set; }
        [DataMember] public string consoleLogon { get; set; }
        [DataMember] public string mode { get; set; }
        [DataMember] public string project { get; set; }
        [DataMember] public string suite { get; set; }
        [DataMember] public string started { get; set; }
        [DataMember] public string finished { get; set; }
        [DataMember] public string rootStartedAt { get; set; }
        [DataMember] public string observedAt { get; set; }
        [DataMember] public int rootPid { get; set; }
        [DataMember] public string snapshot { get; set; }
        [DataMember] public string rootExitedAt { get; set; }
        [DataMember] public string observationError { get; set; }
        [DataMember] public int? rootExitCode { get; set; }
        [DataMember] public int? processExitCode { get; set; }
        [DataMember] public bool? rootTerminationRequested { get; set; }
        [DataMember] public string exitSource { get; set; }
        [DataMember] public string treeTerminationReason { get; set; }
        [DataMember] public string stage { get; set; }
        [DataMember] public string reason { get; set; }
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
                // Deserializing directly from FileStream makes many tiny
                // reads on .NET Framework. Keep a bounded, per-read copy.
                long length=stream.Length;
                if (length > 131072) throw new InvalidDataException();
                var data=new byte[(int)length];
                for (int at=0;at<data.Length;) {
                    int read=stream.Read(data,at,data.Length-at);
                    if (read==0) throw new EndOfStreamException();
                    at+=read;
                }
                if (stream.ReadByte()!=-1) throw new InvalidDataException();
                using (var copy=new MemoryStream(data,false))
                    return (T)new DataContractJsonSerializer(typeof(T)).ReadObject(copy);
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
        public string Instance { get { return App.Instance; } }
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
        // Manual review discovers all instances. A one-use review needs only
        // the source job and conflicting owners of *any* source instance.
        // Never use the offered subset, filenames or directory timestamps
        // to rule out a conflict. Nothing is carried across checks or UAC.
        public static Catalog Scan(string root, string sid, int session, long logon, string owner=null) {
            var catalog = new Catalog();
            if (session <= 0 || logon <= 0 || String.IsNullOrEmpty(sid)) return catalog;
            var jobs = new DirectoryInfo(Run.Child(Run.Child(root,"state"),"jobs"));
            Run source=null;
            HashSet<string> instances=null;
            if (owner!=null) {
                if (!ValidKey(owner)) return catalog;
                source=Run.Read(Run.Child(jobs.FullName,owner),"activity.json");
                if (source==null || source.id!=owner || source.session!=session || !source.interactive ||
                    source.externalProcesses==null || source.externalProcesses.Length>64) return catalog;
                instances=new HashSet<string>(source.externalProcesses
                    .Where(a=>a!=null && a.state=="present").Select(a=>a.Instance),StringComparer.Ordinal);
            }
            var matches = new List<Candidate>();
            foreach (var directory in jobs.EnumerateDirectories()) {
                string key=directory.Name;
                try {
                    if ((directory.Attributes & FileAttributes.ReparsePoint) != 0 ||
                        directory.CreationTimeUtc.ToFileTimeUtc() < logon || !ValidKey(key)) continue;
                    string path=directory.FullName;
                    // Only completed jobs may skip the start record. A running
                    // job can block a review before it writes any activity.
                    Run job=null;
                    bool completed=File.Exists(Path.Combine(path,"result.json"));
                    if (completed) {
                        if (!File.Exists(Path.Combine(path,"activity.json"))) continue;
                        job=key==owner ? source : Run.Read(path,"activity.json");
                        if (job==null || job.id!=key || !job.interactive || job.session!=session ||
                            job.externalProcesses==null || job.externalProcesses.Length>64 ||
                            !job.externalProcesses.Any(a=>a!=null && a.state=="present" &&
                                (instances==null || instances.Contains(a.Instance)))) continue;
                    }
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
                    if (!completed) {
                        if (!File.Exists(Path.Combine(path,"activity.json"))) continue;
                        job=key==owner ? source : Run.Read(path,"activity.json");
                    }
                    if (job==null || !job.Matches(start,key,sid,session)) continue;
                    var launched=Utc(job.rootStartedAt);
                    var seen=Utc(job.observedAt);
                    if (launched < when || seen < launched || seen > DateTime.UtcNow) continue;
                    foreach (var app in job.externalProcesses) {
                        long stamp;
                        if (app == null || app.state != "present" || app.pid <= 4 || app.pid == job.workerPid ||
                            app.pid == job.rootPid || !Int64.TryParse(app.created,NumberStyles.None,CultureInfo.InvariantCulture,out stamp) ||
                            stamp < launched.ToFileTimeUtc() || stamp > seen.ToFileTimeUtc()) continue;
                        if (instances!=null && !instances.Contains(app.Instance)) continue;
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
                .Where(x=>owner==null || x.Job.id==owner)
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

        internal static bool AllowedPath(string path, string original, string company) {
            return Activity.AllowedPath(path,original,company);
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
        public void PinCompanion() {
            Pin();
            if (!Elevated()) throw new UnauthorizedAccessException();
        }
        public bool FinishCompanion(Func<bool> current) {
            if (Verify(handle)!=Image || !Elevated() || !current()) return false;
            return TerminateProcess(handle,125) && WaitForSingleObject(handle,1500)==0;
        }
        public void Arm() {
            // Never open a terminate handle until the operator checked this exact instance.
            Pin();
            bool created;
            // Explicitly let the filtered token of this account read the high-integrity indicator.
            var access = new EventWaitHandleSecurity();
            access.AddAccessRule(new EventWaitHandleAccessRule(new SecurityIdentifier(sid),
                EventWaitHandleRights.Synchronize,AccessControlType.Allow));
#if RDP_CORE
            ready = EventAccess.Create(false,EventResetMode.ManualReset,signal,out created,access);
#else
            ready = new EventWaitHandle(false,EventResetMode.ManualReset,signal,out created,access);
#endif
            if (!created) { ready.Dispose(); ready=null; throw new InvalidOperationException(); }
            EventWaitHandle stale;
            if (EventAccess.TryOpenExisting(signal+".request",EventWaitHandleRights.Synchronize,out stale)) {
                stale.Dispose();
                throw new InvalidOperationException();
            }
            ready.Set();
        }
        public bool Finished(Func<bool> valid) {
            if (WaitForSingleObject(handle,0) != 258) return true;
            EventWaitHandle request;
            if (!EventAccess.TryOpenExisting(signal+".request",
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

    // Local diagnostics for the first limited --finish pass only. Record
    // elapsed microseconds, never identifiers, paths, decisions or digests.
    sealed class ReviewClock {
        readonly int[] samples=new int[7];
        long last;
        int next=1;
        internal ReviewClock(long entry) { last=entry; samples[0]=1; }

        internal void Mark() {
            long now=Stopwatch.GetTimestamp();
            if (next<samples.Length)
                samples[next++]=(int)Math.Min(Int32.MaxValue,(now-last)*1000000.0/Stopwatch.Frequency);
            last=now;
        }

        internal void Save(Stream guard) {
            if (next!=samples.Length) return;
            var data=new byte[28];
            Buffer.BlockCopy(samples,0,data,0,data.Length);
            try { guard.Write(data,0,data.Length); }
            catch (IOException) {} // Recording must not affect the result.
            catch (UnauthorizedAccessException) {}
        }
    }

    static class ReviewSession {
        public static readonly int Id = Process.GetCurrentProcess().SessionId;
        public static readonly string Sid = WindowsIdentity.GetCurrent().User.Value;
        public static readonly string Root = AppDomain.CurrentDomain.BaseDirectory;
        public static long Logon { get; private set; }

        public static bool Active() {
            if (Id <= 0 || Id == TestSessionApi.ConsoleSessionId() ||
                !TestSessionApi.BoundSessions(Id).Any(s => s.Id == Id && s.UserSid == Sid && s.Protocol == 2 &&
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
        public static int RequestReview() {
            var catalog=Discover();
            if (catalog.Items.Length == 0) return 2;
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

    // A one-off console choice still needs the original live RDP worker.
    // No service, reusable grant, user-supplied command, PID or path.
    static class ConsoleConsent {
        static string DirectoryFor(string id) {
            if (!Catalog.ValidKey(id)) throw new InvalidDataException();
            return Run.Child(Run.Child(Run.Child(ReviewSession.Root,"state"),"jobs"),id);
        }
        internal static bool ValidRoute(Run r,int current,int console,string sid,long logon) {
            return current>0 && current==console && r.originSessionId==current &&
                r.session>0 && r.session!=current && r.userSid==sid && r.submitterSid==sid &&
                r.mode=="review" && r.interactive && r.managed==false && logon>0 &&
                r.consoleLogon==logon.ToString(CultureInfo.InvariantCulture);
        }
        internal static Run Check(string id) {
            var dir=DirectoryFor(id);
            var r=Run.Read(dir,"started.json");
            int here=ReviewSession.Id;
            string sid=ReviewSession.Sid;
            var sessions=TestSessionApi.BoundSessions(here,r.session);
            if (r.id!=id || !Catalog.ValidKey(r.reviewOf) ||
                !ValidRoute(r,here,TestSessionApi.ConsoleSessionId(),sid,TestSessionApi.LogonTime(here)) ||
                TestSessionApi.InputDesktop()!="Default" ||
                !sessions.Any(s=>s.Id==r.session && s.Protocol==2 && s.UserSid==sid && s.State==0 && String.IsNullOrEmpty(s.Error)) ||
                !sessions.Any(s=>s.Id==here && s.Protocol==0 && s.UserSid==sid && s.State==0 && String.IsNullOrEmpty(s.Error)) ||
                !Catalog.StillRunning(ReviewSession.Root,id) || !Catalog.Locked(dir,"finish.claim") ||
                !Catalog.Locked(dir,"console.guard")) throw new UnauthorizedAccessException();
            return r;
        }
        static string Channel(string digest) {
            return @"Global\RdpTestRunner.Console."+ReviewSession.Sid+"."+digest;
        }
        static void Publish(string dir,string name,string text) {
            string path=Path.Combine(dir,name);
            using (var file=File.Open(path+".tmp",FileMode.CreateNew,FileAccess.Write,FileShare.None)) {
                var data=Encoding.ASCII.GetBytes(text);
                file.Write(data,0,data.Length);
            }
            File.Move(path+".tmp",path);
        }
        static string Read(string dir,string name) {
            using (var file=File.Open(Run.Child(dir,name),FileMode.Open,FileAccess.Read,FileShare.Read)) {
                if (file.Length>64) throw new InvalidDataException();
                using (var reader=new StreamReader(file,Encoding.ASCII)) return reader.ReadToEnd();
            }
        }
        // Runs without elevation in the dedicated RDP. Recheck the actual
        // windows on that desktop after Windows consent and before any exit.
        internal static int Observe(string id,string digest,Func<bool> valid,Func<bool> recheck,ReviewClock clock) {
            var dir=DirectoryFor(id);
            bool first,second;
            using (var guard=new FileStream(Path.Combine(dir,"console.guard"),FileMode.CreateNew,FileAccess.Write,FileShare.None,1))
            using (var ask=new EventWaitHandle(false,EventResetMode.AutoReset,Channel(digest)+".ask",out first))
            using (var ok=new EventWaitHandle(false,EventResetMode.AutoReset,Channel(digest)+".ok",out second)) {
                if (!first || !second || !valid()) return 5;
                Publish(dir,"console.ready",digest);
                try { return AwaitResult(dir,valid,recheck,ask,ok); }
                finally { clock.Save(guard); }
            }
        }
        static int AwaitResult(string dir,Func<bool> valid,Func<bool> recheck,EventWaitHandle ask,EventWaitHandle ok) {
            bool checkedOnce=false;
            while (valid()) {
                if (File.Exists(Path.Combine(dir,"console.result"))) {
                    int result;
                    return Int32.TryParse(Read(dir,"console.result"),NumberStyles.None,CultureInfo.InvariantCulture,out result) &&
                        (checkedOnce || (result!=0 && result<65536)) ? result : 7;
                }
                if (ask.WaitOne(150)) {
                    if (checkedOnce || !recheck() || !valid()) return 5;
                    checkedOnce=true;
                    ok.Set();
                }
            }
            return 6;
        }
        // The elevated path writes no files. It cannot select a different
        // instance or complete without a fresh answer from the test session.
        internal static bool Recheck(string digest) {
            using (var ask=EventAccess.OpenExisting(Channel(digest)+".ask",EventWaitHandleRights.Modify))
            using (var ok=EventAccess.OpenExisting(Channel(digest)+".ok",EventWaitHandleRights.Synchronize)) {
                return ask.Set() && ok.WaitOne(8000);
            }
        }
        static ExitChoice Choice(Run r,string inbox,out DateTime offered) {
            var jobs=Run.Child(Run.Child(ReviewSession.Root,"state"),"jobs");
            var source=Run.Read(Run.Child(jobs,r.reviewOf),"result.json");
            string binding;
            return ExitConfirmation.Decision(inbox,jobs,source,r,out offered,out binding);
        }

        // The dispatcher already has the review id. Validate its route and
        // warm the JSON readers while the worker checks the files. The
        // result is never carried across readiness. The prompt path must
        // reopen every record, recheck both locks and bind the live choice.
        static bool AwaitReady(string id,string dir,string inbox,Stopwatch wait) {
            var ready=Path.Combine(dir,"console.ready");
            var done=Path.Combine(dir,"result.json");
            while (wait.Elapsed.TotalSeconds<60) {
                if (File.Exists(done)) return false;
                if (File.Exists(ready)) return true;
                if (!File.Exists(Path.Combine(dir,"started.json"))) { Thread.Sleep(100); continue; }
                dir=DirectoryFor(id);
                return WarmAndWaitForPublication(dir,wait,delegate(Run initial) {
                    int here=ReviewSession.Id;
                    DateTime ignored;
                    return initial.id==id && Catalog.ValidKey(initial.reviewOf) &&
                        ValidRoute(initial,here,TestSessionApi.ConsoleSessionId(),ReviewSession.Sid,TestSessionApi.LogonTime(here)) &&
                        Choice(initial,inbox,out ignored)!=null;
                });
            }
            return false;
        }

        internal static bool WarmAndWaitForPublication(string dir,Stopwatch wait,Func<Run,bool> bind) {
            try {
                if (!bind(Run.Read(dir,"started.json"))) return false;
            } catch (IOException e) {
                // Only the speculative read can lose a sharing or byte-range race.
                // Keep the original deadline. Request reopens and validates every record.
                if (e.HResult!=unchecked((int)0x80070020) && e.HResult!=unchecked((int)0x80070021)) throw;
            }
            return WaitForPublication(dir,wait);
        }

        // File.Move publishes console.ready. Notifications are optional
        // wakeups only. A lost, unrelated or premature event grants nothing.
        internal static bool WaitForPublication(string dir,Stopwatch wait) {
            FileSystemWatcher watcher=null;
            try {
                try {
                    watcher=new FileSystemWatcher(dir,"console.ready");
                    watcher.NotifyFilter=NotifyFilters.FileName;
                    watcher.EnableRaisingEvents=true;
                } catch (Exception e) {
                    if (!(e is IOException || e is UnauthorizedAccessException || e is ArgumentException ||
                          e is System.ComponentModel.Win32Exception)) throw;
                    if (watcher!=null) watcher.Dispose();
                    watcher=null;
                }
                while (wait.Elapsed.TotalSeconds<60) {
                    if (File.Exists(Path.Combine(dir,"result.json"))) return false;
                    if (File.Exists(Path.Combine(dir,"console.ready"))) return true;
                    if (watcher!=null) watcher.WaitForChanged(WatcherChangeTypes.Renamed,100);
                    else Thread.Sleep(100);
                }
                return false;
            } finally { if (watcher!=null) watcher.Dispose(); }
        }

        // Only the original limited console dispatcher starts this mode.
        internal static int Request(string id) {
            var wait=Stopwatch.StartNew();
            string dir=Path.Combine(ReviewSession.Root,"state","jobs",id);
            var inbox=Run.Child(Run.Child(Run.Child(ReviewSession.Root,"state"),"inbox"),ReviewSession.Sid);
            if (!AwaitReady(id,dir,inbox,wait)) return wait.Elapsed.TotalSeconds>=60 ? 6 : 5;
            dir=DirectoryFor(id);
            var r=Check(id);
            string digest=Read(dir,"console.ready");
            DateTime offered;
            var choice=Choice(r,inbox,out offered);
            if (choice==null) return 5;
            var chosen=Catalog.Utc(choice.chosenAt);
            var age=DateTime.UtcNow-chosen;
            if (!Regex.IsMatch(digest,@"\A[A-F0-9]{64}\z") ||
                !ExitConfirmation.Timely(offered,chosen,File.GetCreationTimeUtc(Run.Child(dir,"claimed")),
                    File.GetCreationTimeUtc(Run.Child(dir,"finish.claim"))) ||
                age<TimeSpan.Zero || age.TotalSeconds>=60 || File.Exists(Path.Combine(inbox,id+".cancel")) ||
                File.Exists(Path.Combine(inbox,r.reviewOf+".cancel"))) return 5;
            int code=ExitConfirmation.Prompt(id,digest,true);
            Publish(dir,"console.result",code.ToString(CultureInfo.InvariantCulture));
            return code;
        }
    }

    // The description is a label, never authority. For the one-confirmation
    // path, derive the target from the deployment record and original live job.
    sealed class ExitConfirmation {
        public Candidate[] Items;
        public string Purpose, Digest;
        Dictionary<string,string> Images;
        DateTime issued, chosen;
        string consoleLogon;
        static readonly StringComparison IgnoreCase=StringComparison.OrdinalIgnoreCase;
        static string Hash(Stream stream) {
#if RDP_CORE
            using (var sha=SHA256.Create())
#else
            // The managed Framework default is slow on large snapshots.
            using (var sha=new SHA256CryptoServiceProvider())
#endif
                return BitConverter.ToString(sha.ComputeHash(stream)).Replace("-","");
        }

        internal static bool SafeText(string text) {
            return text!=null && text.Length>=4 && text.Length<=80 && text.Trim()==text &&
                Regex.IsMatch(text,@"\A[\p{L}\p{N}][\p{L}\p{N} ,._()\uff0c\u3002\u3001\uff08\uff09-]+\z");
        }
        static bool Reviewable(Run source, Run job) {
            if (job.rootTerminationRequested==true || !String.IsNullOrEmpty(job.treeTerminationReason)) return false;
            if (source.state=="passed") return source.exitCode==0 && job.rootExitCode==0;
            if (source.state!="testFailed" || job.exitSource!="processExit" || job.rootTerminationRequested!=false ||
                !job.rootExitCode.HasValue || source.processExitCode!=job.rootExitCode) return false;
            return (source.stage=="test" && source.reason=="processExit" &&
                    source.exitCode>0 && source.exitCode==job.rootExitCode) ||
                   (source.stage=="artifacts" && source.reason=="missingArtifacts" &&
                    source.exitCode==1 && job.rootExitCode==0);
        }

        static bool SamePlan(Companion expected, Companion other) {
            if (other==null || other.targets==null || other.targets.Length!=expected.targets.Length ||
                other.registration!=expected.registration || other.description!=expected.description ||
                other.image!=expected.image) return false;
            for (int i=0;i<other.targets.Length;i++) {
                var a=expected.targets[i]; var b=other.targets[i];
                if (a==null || b==null || a.image!=b.image || a.path!=b.path || a.sha256!=b.sha256) return false;
            }
            return true;
        }

        // A temporary list narrows the observations of this run. Never use a
        // path from the inbox to open a file in the elevated process.
        static Dictionary<string,RunTarget> RunTargets(string inbox,string id,Companion plan,Run source) {
            var targets=new Dictionary<string,RunTarget>(StringComparer.OrdinalIgnoreCase);
            if (plan.targets.Length<1 || plan.targets.Length>16 || !SamePlan(plan,source.confirmCleanup) ||
                !SamePlan(plan,Run.ReadRecord<Submitted>(inbox,id+".json").confirmCleanup) ||
                plan.image!=(plan.targets.Length==1 ? plan.targets[0].image : null)) return null;
            foreach (var t in plan.targets) {
                if (!Regex.IsMatch(t.image??"",@"\A[A-Za-z0-9][A-Za-z0-9_. -]{0,90}\.exe\z") ||
                    !Regex.IsMatch(t.sha256??"",@"\A[A-F0-9]{64}\z") || !ExitPermit.AllowedPath(t.path,null,null) ||
                    t.path.Length>259 || Path.GetFileName(t.path)!=t.image || targets.ContainsKey(t.image)) return null;
                targets.Add(t.image,t);
            }
            return targets;
        }

        // A timely choice starts one preparation deadline. Worker startup
        // and snapshot checks share it. Only then can the finish lease begin.
        internal static bool Timely(DateTime offered,DateTime chosen,DateTime accepted,DateTime issued) {
            return offered<=chosen && (chosen-offered).TotalSeconds<300 &&
                chosen<=accepted && accepted<=issued && (issued-chosen).TotalSeconds<60;
        }

        static bool PriorReview(Run record,Submitted request,string sid) {
            return record.id==request.id && record.reviewOf==request.reviewOf && record.mode=="review" &&
                record.workerPid>0 && record.interactive && record.managed==false &&
                record.session==request.targetSessionId && record.originSessionId==request.originSessionId &&
                record.userSid==request.targetUserSid && record.account==request.targetAccount &&
                record.submitterSid==sid && record.consoleLogon==request.consoleLogon &&
                record.project==request.project && record.suite==request.suite && record.snapshot==request.snapshot &&
                record.approvalId==request.approvalId;
        }

        // A retry is a new question, never a second use of the first consent.
        // Verify the completed worker's receipt independently of the dispatcher.
        static string TimeoutBinding(string inbox,string jobs,Run source,ExitChoice first,DateTime claimed) {
            string key=first.offerId;
            foreach (string leaf in new [] {key+".cancel",key+".recovered.json",key+".not-started.json",
                source.id+".cancel",source.id+".allow.json"}) {
                string path=Path.Combine(inbox,leaf);
                if (File.Exists(path) || Directory.Exists(path)) return null;
            }
            foreach (string leaf in new [] {key+".json",key+".review-attempt.json",key+".dispatch.json"})
                if (!File.Exists(Path.Combine(inbox,leaf))) return null;
            foreach (string leaf in new [] {"claimed","started.json","result.json"})
                if (!File.Exists(Path.Combine(jobs,key,leaf))) return null;
            var dir=Run.Child(jobs,key);
            if (Catalog.Locked(dir,"claimed")) return null;
            foreach (string path in Directory.EnumerateFileSystemEntries(dir)) {
                string name=Path.GetFileName(path);
                if (name.Equals("finish.claim",IgnoreCase) || name.Equals("uac.request",IgnoreCase) ||
                    name.StartsWith("console.",IgnoreCase)) return null;
            }
            var attempt=Run.ReadRecord<ReviewAttempt>(inbox,key+".review-attempt.json");
            var dispatch=Run.ReadRecord<ReviewDispatch>(inbox,key+".dispatch.json");
            var request=Run.ReadRecord<Submitted>(inbox,key+".json");
            Guid instance;
            if (attempt.id!=source.id || attempt.offerId!=key || (attempt.batchId??"")!=(first.batchId??"") ||
                !(attempt.retry is bool) || attempt.desktop!=(first.consoleLogon==null ? "rdp" : "console") ||
                attempt.receivedAt==null || Catalog.Utc(attempt.receivedAt)>Catalog.Utc(first.chosenAt) ||
                !String.IsNullOrEmpty(dispatch.error) || !Guid.TryParse(dispatch.instance,out instance) || instance==Guid.Empty ||
                request.id!=key || request.mode!="review" || request.reviewOf!=source.id ||
                request.targetSessionId!=source.session || request.targetUserSid!=source.userSid ||
                request.originSessionId!=source.originSessionId || request.consoleLogon!=first.consoleLogon ||
                request.project!=source.project || request.suite!=source.suite || request.snapshot!=source.snapshot) return null;
            var begin=Run.Read(dir,"started.json");
            var old=Run.Read(dir,"result.json");
            var r=old.exitReview;
            if (!PriorReview(begin,request,source.submitterSid) || !PriorReview(old,request,source.submitterSid) ||
                begin.state!="running" || begin.workerPid!=old.workerPid || begin.started!=old.started ||
                old.state!="passed" || old.exitCode!=0 || old.stage!="complete" ||
                r==null || r.reviewJobId!=key || r.state!="expired" || r.handoff!="ready" ||
                !Object.Equals(r.uacRequested,false) || r.HasHelperEvidence ||
                r.consentDesktop!=attempt.desktop ||
                (first.consoleLogon!=null && !Regex.IsMatch(first.consoleLogon,@"\A[1-9][0-9]{0,18}\z"))) return null;
            if (!(r.reason=="dispatchTimeout" && r.stage=="binding") &&
                !(r.reason=="preparationTimeout" && (r.stage=="binding" || r.stage=="snapshot" || r.stage=="desktop"))) return null;
            if (old.started==null || old.finished==null || r.finished==null ||
                Catalog.Utc(old.started)<Catalog.Utc(first.chosenAt) || Catalog.Utc(r.finished)<Catalog.Utc(old.started) ||
                Catalog.Utc(old.finished)<Catalog.Utc(r.finished) || claimed<Catalog.Utc(old.finished)) return null;
            return String.Join("\n",new [] {r.reason,r.stage,r.consentDesktop,first.consoleLogon,dispatch.instance,
                attempt.receivedAt,attempt.retry.ToString(),old.workerPid.ToString(),old.started,r.finished,old.finished});
        }

        static bool Delivered(IdleReminder note,DateTime since,int quietSeconds) {
            if (note.state!="delivered" || note.claimedAt==null || note.offeredAt==null) return false;
            var claimed=Catalog.Utc(note.claimedAt);
            var offered=Catalog.Utc(note.offeredAt);
            return (claimed-since).TotalSeconds>=quietSeconds && claimed<=offered &&
                (offered-claimed).TotalSeconds<60 && (offered-since).TotalSeconds<7200;
        }

        // Both the RDP observer and the console dispatcher must resolve exactly
        // the same offer. A claim alone cannot authorize a Windows prompt.
        internal static ExitChoice Decision(string inbox,string jobs,Run source,Run review,out DateTime offered,out string binding) {
            string id=review.reviewOf;
            var offer=source.exitReview;
            offered=DateTime.MinValue;
            binding=null;
            if (source.id!=id || offer==null || !Catalog.ValidKey(offer.offerId) ||
                (offer.trackDelivery!=null && !(offer.trackDelivery is bool))) return null;
            bool tracked=Object.Equals(offer.trackDelivery,true);
            string firstId=offer.offerId;
            binding=firstId;
            offered=Catalog.Utc(offer.offeredAt);
            if (tracked) {
                if (!File.Exists(Path.Combine(inbox,id+".initial.json")) ||
                    !Object.Equals(Run.ReadRecord<Submitted>(inbox,id+".json").trackDelivery,true)) return null;
                var initial=Run.ReadRecord<IdleReminder>(inbox,id+".initial.json");
                if (initial.kind!="initial" || initial.id!=id || initial.original!=firstId ||
                    initial.batchId!=offer.batchId || initial.busyAt!=offer.offeredAt ||
                    !Catalog.ValidKey(initial.offerId) || initial.offerId==firstId || initial.offerId==id ||
                    initial.offerId==offer.batchId || review.id==firstId || !Delivered(initial,offered,0)) return null;
                firstId=initial.offerId;
                offered=Catalog.Utc(initial.offeredAt);
                binding+="\ninitial\n"+initial.busyAt+"\n"+initial.claimedAt+"\n"+initial.offeredAt+"\n"+firstId;
            }
            if (!File.Exists(Path.Combine(inbox,id+".choice.json"))) return null;
            var choice=Run.ReadRecord<ExitChoice>(inbox,id+".choice.json");
            if (choice.id!=id || choice.offerId!=firstId || choice.batchId!=offer.batchId) return null;
            if (review.id!=firstId) {
                bool busy=choice.choice=="busy" && Object.Equals(choice.remind,true);
                bool retry=tracked && choice.choice=="showUac" && Object.Equals(choice.remind,false);
                if (!busy && !retry) return null;
                var since=Catalog.Utc(choice.chosenAt);
                if (since<offered || (since-offered).TotalSeconds>=300) return null;
                if (!File.Exists(Path.Combine(inbox,id+".reminder.json")) || !File.Exists(Path.Combine(inbox,id+".reply.json"))) return null;
                var note=Run.ReadRecord<IdleReminder>(inbox,id+".reminder.json");
                if (note.id!=id || note.batchId!=offer.batchId || note.original!=firstId ||
                    note.offerId!=review.id || note.busyAt!=choice.chosenAt) return null;
                if (retry ? note.kind!="preWindowsTimeout" : (note.kind!=null && note.kind!="busy")) return null;
                offered=Catalog.Utc(note.offeredAt);
                if (note.state=="delivered") {
                    if (!Delivered(note,since,3)) return null;
                    if (retry) {
                        var prior=TimeoutBinding(inbox,jobs,source,choice,Catalog.Utc(note.claimedAt));
                        if (prior==null) return null;
                        binding+="\npreWindowsTimeout\n"+prior;
                    }
                    binding+="\n"+note.claimedAt;
                } else if (tracked || note.state!="issued" || note.claimedAt!=null || offer.batchId!=null ||
                    (offered-since).TotalSeconds<3 || (offered-since).TotalSeconds>=7200) return null;
                binding+="\n"+note.busyAt+"\n"+note.offeredAt;
                choice=Run.ReadRecord<ExitChoice>(inbox,id+".reply.json");
            }
            if (choice.id!=id || choice.offerId!=review.id || choice.batchId!=offer.batchId || choice.choice!="showUac" ||
                ((tracked || choice.remind!=null) && !Object.Equals(choice.remind,false)) ||
                review.consoleLogon!=choice.consoleLogon) return null;
            if (tracked) binding+="\n"+review.originSessionId+"\n"+review.session+"\n"+(choice.consoleLogon==null?"rdp":"console");
            return choice;
        }

        internal static ExitConfirmation Match(string root,string reviewId,string sid,int session,long logon,ReviewClock clock=null) {
            // A completed test never has authority to raise UAC. Only a separate
            // live, one-use review worker can present the exact original instance.
            if (!Catalog.ValidKey(reviewId) || !Catalog.StillRunning(root,reviewId)) return null;
            var state=Run.Child(root,"state");
            var jobs=Run.Child(state,"jobs");
            var reviewDir=Run.Child(jobs,reviewId);
            if (!Catalog.Locked(reviewDir,"finish.claim")) return null;
            var review=Run.Read(reviewDir,"started.json");
            string id=review.reviewOf;
            if (!Catalog.ValidKey(id) || id==reviewId || review.id!=reviewId || review.mode!="review" ||
                review.session!=session || review.userSid!=sid || review.submitterSid!=sid ||
                !review.interactive || review.managed!=false || review.state!="running" || review.workerPid<=0) return null;
            var catalog=Catalog.Scan(root,sid,session,logon,id);
            if (clock!=null) clock.Mark();
            if (catalog.ActiveJobs!=0 || catalog.Items.Length==0 ||
                !Catalog.StillRunning(root,reviewId) || !Catalog.Locked(reviewDir,"finish.claim")) return null;
            var dir=Run.Child(jobs,id);
            var start=Run.Read(dir,"started.json");
            var source=Run.Read(dir,"result.json");
            var offer=source.exitReview;
            var inbox=Run.Child(Run.Child(state,"inbox"),sid);
            var request=start.confirmCleanup;
            if (request==null || !Catalog.ValidKey(request.registration) || !SafeText(request.description)) return null;
            bool temporary=request.targets!=null;
            var targets=temporary ? RunTargets(inbox,id,request,source) : new Dictionary<string,RunTarget>(StringComparer.OrdinalIgnoreCase);
            if (targets==null) return null;
            Func<Seen,bool> relevant=x=>!temporary || targets.ContainsKey(x.image??"");
            var items=catalog.Items.Where(x=>x.Job.id==id && relevant(x.App)).OrderBy(x=>x.App.pid).ToArray();
            if (items.Length<1 || items.Length>16 || items.Any(x=>x.Running) || Catalog.StillRunning(root,id)) return null;
            var item=items[0];
            var job=item.Job;
            var app=item.App;
            if (!Reviewable(source,job) || source.id!=id || source.workerPid!=start.workerPid ||
                source.session!=session || source.userSid!=sid || source.submitterSid!=sid ||
                source.originSessionId!=start.originSessionId || review.originSessionId!=start.originSessionId ||
                review.snapshot!=start.snapshot || review.project!=start.project || review.suite!=start.suite ||
                source.snapshot!=start.snapshot || source.project!=start.project || source.suite!=start.suite ||
                offer==null || !Catalog.ValidKey(offer.offerId) || offer.offerId==id || offer.state!="awaitingChoice" ||
                offer.logon!=logon.ToString(CultureInfo.InvariantCulture) || offer.image!=request.image ||
                File.Exists(Path.Combine(inbox,reviewId+".cancel"))) return null;
            if (items.Length==1) {
                if (offer.instances!=null || offer.batchId!=null || offer.pid!=app.pid || offer.created!=app.created) return null;
            } else {
                if (!Catalog.ValidKey(offer.batchId) || offer.batchId==id || offer.batchId==reviewId || offer.batchId==offer.offerId ||
                    offer.pid.GetValueOrDefault()!=0 || offer.created!=null || offer.instances==null || offer.instances.Length!=items.Length) return null;
                for (int i=0;i<items.Length;i++) {
                    var expected=offer.instances[i];
                    var row=items[i];
                    if (row.Job!=job || expected==null || expected.pid!=row.App.pid || expected.created!=row.App.created ||
                        expected.image!=row.App.image || expected.state!="present" ||
                        (i>0 && row.App.pid<=items[i-1].App.pid)) return null;
                }
            }
            if (Catalog.Utc(offer.offeredAt)<Catalog.Utc(job.rootExitedAt)) return null;
            DateTime offered;
            string binding;
            var choice=Decision(inbox,jobs,source,review,out offered,out binding);
            if (choice==null) return null;
            if (review.consoleLogon!=null) {
                if (!Regex.IsMatch(review.consoleLogon,@"\A[1-9][0-9]{0,18}\z")) return null;
                binding+="\nconsole\n"+review.originSessionId+"\n"+review.consoleLogon+"\n"+session;
            }
            var chosen=Catalog.Utc(choice.chosenAt);
            var accepted=File.GetCreationTimeUtc(Run.Child(reviewDir,"claimed"));
            var issued=File.GetCreationTimeUtc(Run.Child(reviewDir,"finish.claim"));
            if (!Timely(offered,chosen,accepted,issued)) return null;
            if (!job.Matches(start,id,sid,session) || start.started==null || Catalog.Utc(start.started)!=item.Started ||
                item.Started.ToFileTimeUtc()<logon || start.project+" / "+start.suite!=item.Title ||
                String.IsNullOrEmpty(job.rootExitedAt) || !String.IsNullOrEmpty(job.observationError) ||
                job.externalProcesses.Any(x=>x==null || (relevant(x) && x.state!="exited" && x.state!="replaced" && !items.Any(row=>row.App==x))) ||
                job.externalProcesses.Count(x=>temporary ? relevant(x) : String.Equals(x.image,app.image,IgnoreCase))!=items.Length ||
                items.Any(row=>Catalog.Utc(row.App.observedAt)>Catalog.Utc(job.rootExitedAt)) ||
                File.Exists(Path.Combine(root,"state","inbox",sid,id+".cancel"))) return null;
            var elapsed=DateTime.UtcNow-issued;
            if (elapsed<TimeSpan.Zero || elapsed.TotalSeconds>=60) return null;
            var reg=Run.ReadRecord<Registration>(Run.Child(root,"registry"),start.project+".json");
            if (reg.project!=start.project || reg.submitterSids==null || reg.submitterSids.Length!=1 || reg.submitterSids[0]!=sid ||
                !Regex.IsMatch(reg.snapshot??"",@"\A[a-f0-9]{64}\z") || reg.snapshot!=start.snapshot ||
                !String.Equals(reg.snapshotRoot,Path.Combine(root,"snapshots",request.registration),IgnoreCase)) return null;
            if (temporary) {
                if (reg.cleanupTarget!=null && reg.cleanupTarget.suite==start.suite) return null;
            } else {
                var target=reg.cleanupTarget;
                if (target==null || target.suite!=start.suite || target.image!=app.image ||
                    !Regex.IsMatch(target.sha256??"",@"\A[A-F0-9]{64}\z") ||
                    !Regex.IsMatch(app.image??"", @"\A[A-Za-z0-9][A-Za-z0-9_-]{0,62}\.exe\z") ||
                    request.image!=app.image || offer.image!=app.image) return null;
                targets.Add(app.image,new RunTarget { image=app.image,path=Path.Combine(reg.sourceRoot,app.image),sha256=target.sha256 });
            }
            var images=new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
            // Independently pin all files for this check. Do not accept a
            // worker digest or reuse this calculation across the UAC boundary.
            using (var checks=new ReviewFingerprints()) {
                var expected=new List<string>();
                foreach (var row in items) {
                    RunTarget target;
                    if (!targets.TryGetValue(row.App.image,out target) || target.image!=row.App.image) return null;
                    string image;
                    using(var handle=Activity.OpenProcess(0x1000,false,row.App.pid)) {
                        if (handle.IsInvalid || Activity.Start(handle).ToString(CultureInfo.InvariantCulture)!=row.App.created ||
                            !Activity.SameSession(row.App.pid,session)) return null;
                        image=Activity.Image(handle);
                    }
                    if (!String.Equals(image,target.path,IgnoreCase)) return null;
                    if (images.ContainsKey(row.App.image)) continue;
                    if (!ExitPermit.AllowedPath(image,null,null) || new DriveInfo(image.Substring(0,1)).DriveType!=DriveType.Fixed) return null;
                    for (string part=image;part.Length>3;part=Path.GetDirectoryName(part))
                        if ((File.GetAttributes(part) & FileAttributes.ReparsePoint)!=0) return null;
                    var info=FileVersionInfo.GetVersionInfo(image);
                    if (!ExitPermit.AllowedPath(image,info.OriginalFilename,info.CompanyName)) return null;
                    checks.Add(image,0,0);
                    expected.Add(target.sha256);
                    if (!temporary) {
                        checks.Add(Run.Child(Run.Child(Run.Child(root,"snapshots"),request.registration),app.image),0,0);
                        expected.Add(target.sha256);
                    }
                    images.Add(row.App.image,image);
                }
                if (clock!=null) clock.Mark();
                if (images.Count!=targets.Count || !checks.Compute().SequenceEqual(expected,StringComparer.Ordinal)) return null;
                if (clock!=null) clock.Mark();
            }
            string files=String.Join("\n",items.Select(x=>x.Instance+"\n"+x.App.image+"\n"+images[x.App.image]+"\n"+targets[x.App.image].sha256));
            // Bind both sides of the Windows consent dialog to exactly what was shown.
            var bytes=Encoding.UTF8.GetBytes(String.Join("\n",new [] {id,reviewId,binding,choice.chosenAt,offer.batchId,
                files,item.Title,source.state,source.exitCode.ToString(),temporary.ToString(),
                start.started,start.snapshot,job.rootStartedAt,job.rootPid.ToString(),job.workerPid.ToString(),
                request.registration,request.description,accepted.Ticks.ToString(),issued.Ticks.ToString(),logon.ToString()}));
            using(var data=new MemoryStream(bytes))
                return new ExitConfirmation {Items=items,Purpose=request.description,Images=images,Digest=Hash(data),issued=issued,chosen=chosen,consoleLogon=review.consoleLogon};
        }
        static ExitConfirmation Current(string id,bool console=false,ReviewClock clock=null) {
            int target=console ? ConsoleConsent.Check(id).session : ReviewSession.Id;
            long logon=TestSessionApi.LogonTime(target);
            if (!console && (!ReviewSession.Active() || ReviewSession.Logon!=logon)) throw new UnauthorizedAccessException();
            if (clock!=null) clock.Mark();
            var match=Match(ReviewSession.Root,id,ReviewSession.Sid,target,logon,clock);
            if (match==null || match.Items.Any(row=>Activity.Approved(row.Job.id,target,row.App.pid,row.App.created)))
                throw new InvalidOperationException();
            // A console cannot enumerate RDP windows. The live RDP observer
            // performs that check both here and in response to Recheck.
            if (console) {
                if (match.consoleLogon==null) throw new UnauthorizedAccessException();
                return match;
            }
            var visible=Activity.Visible();
            var ids=new HashSet<int>(match.Items.Select(x=>x.App.pid));
            if (ids.Any(pid=>!visible.Contains(pid)) || visible.Any(pid=>!ids.Contains(pid) &&
                match.Images.ContainsKey(Activity.Inspect(pid,ReviewSession.Id).ElementAtOrDefault(2)??"")))
                throw new InvalidOperationException();
            return match;
        }
        public static int Offer(string id,long entry) {
            try {
                var clock=new ReviewClock(entry);
                var before=Current(id,false,clock);
                clock.Mark();
                if (!before.StillAuthorized(id)) return 5;
                var age=DateTime.UtcNow-before.chosen;
                if (age<TimeSpan.Zero || age.TotalSeconds>=60) return 6;
                clock.Mark();
                if (before.consoleLogon!=null)
                    return ConsoleConsent.Observe(id,before.Digest,()=>before.StillAuthorized(id),
                        ()=>Current(id).Digest==before.Digest,clock);
                return Prompt(id,before.Digest,false);
            } catch { return 5; }
        }
        internal static int Prompt(string id,string digest,bool console) {
            bool attempted=false;
            try {
                var start=new ProcessStartInfo {
                    FileName=Assembly.GetExecutingAssembly().Location,WorkingDirectory=ReviewSession.Root,
                    UseShellExecute=true,Verb="runas",Arguments=(console ? "--confirm-console " : "--confirm ")+id+" "+digest
                };
                // Diagnostic only. This marker is never a permit or a proof that
                // Windows displayed the dialog. The elevated process writes nothing.
                var dir=Run.Child(Run.Child(Run.Child(ReviewSession.Root,"state"),"jobs"),id);
                using (File.Open(Path.Combine(dir,"uac.request"),FileMode.CreateNew,FileAccess.Write,FileShare.Read)) {}
                attempted=true;
                using(var child=Process.Start(start)) {
                    if (child==null) return 7;
                    if (!child.WaitForExit(55000)) return 3;
                    return child.ExitCode;
                }
            } catch (System.ComponentModel.Win32Exception e) {
                return !attempted ? 5 : (e.NativeErrorCode==1223 ? 1223 : 7);
            } catch { return attempted ? 7 : 5; }
        }
        bool StillAuthorized(string id,bool console=false) {
            if (console) {
                var r=ConsoleConsent.Check(id);
                if (r.consoleLogon!=consoleLogon || r.session!=Items[0].Job.session) return false;
            } else if (!ReviewSession.Active()) return false;
            var state=Run.Child(ReviewSession.Root,"state");
            var inbox=Run.Child(Run.Child(state,"inbox"),ReviewSession.Sid);
            var dir=Run.Child(Run.Child(state,"jobs"),id);
            if (File.Exists(Path.Combine(inbox,id+".cancel")) || File.Exists(Path.Combine(inbox,Items[0].Job.id+".cancel")) ||
                !Catalog.StillRunning(ReviewSession.Root,id) || !Catalog.Locked(dir,"finish.claim") ||
                File.GetCreationTimeUtc(Run.Child(dir,"finish.claim"))!=issued) return false;
            var age=DateTime.UtcNow-issued;
            return age>=TimeSpan.Zero && age.TotalSeconds<60;
        }
        public static int Confirm(string id,string digest,bool console=false) {
            var permits=new List<ExitPermit>();
            int completed=0;
            try {
                var match=Current(id,console);
                if (match.Digest!=digest || console!=(match.consoleLogon!=null)) return 5;
                // Pin and check the entire frozen set before touching any member.
                // Never resolve another process once the first instance exits.
                foreach (var row in match.Items) {
                    var permit=new ExitPermit(row.Job,row.App,ReviewSession.Sid);
                    permits.Add(permit);
                    if (!String.Equals(permit.Image,match.Images[row.App.image],IgnoreCase)) return 5;
                    permit.PinCompanion();
                }
                if (Current(id,console).Digest!=digest || (console && !ConsoleConsent.Recheck(digest))) return 5;
                for (int i=0;i<permits.Count;i++) {
                    if (!permits[i].FinishCompanion(delegate { return match.StillAuthorized(id,console); }))
                        return completed==0 ? 4 : 0x10000 | completed;
                    completed|=1<<i;
                }
                return 0;
            } catch { return completed==0 ? 5 : 0x10000 | completed; }
            finally { foreach (var permit in permits) permit.Dispose(); }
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
            long entry=Stopwatch.GetTimestamp();
            bool ask=args.Length==2 && args[0]=="--ask-console" && Catalog.ValidKey(args[1]);
            bool confirm=args.Length==3 && (args[0]=="--confirm" || args[0]=="--confirm-console") && Catalog.ValidKey(args[1]) &&
                Regex.IsMatch(args[2],@"\A[A-F0-9]{64}\z");
            if ((!ask && !confirm && args.Length>1) ||
                (args.Length==1 && args[0]!="--review" && args[0]!="--finish")) return 1;
            try {
                bool elevated=new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator);
                if (ask || (confirm && args[0]=="--confirm-console")) {
                    if (ReviewSession.Id<=0 || ReviewSession.Id!=TestSessionApi.ConsoleSessionId()) return 1;
                    if (ask) return elevated ? 1 : ConsoleConsent.Request(args[1]);
                    return elevated ? ExitConfirmation.Confirm(args[1],args[2],true) : 1;
                }
                if (!ReviewSession.Active()) return 1;
                if (confirm) return elevated ? ExitConfirmation.Confirm(args[1],args[2]) : 1;
                if (args.Length==1 && args[0]=="--finish") {
                    string id=Environment.GetEnvironmentVariable("RDP_TEST_FINISH_JOB");
                    Environment.SetEnvironmentVariable("RDP_TEST_FINISH_JOB",null);
                    return elevated || !Catalog.ValidKey(id) ? 1 : ExitConfirmation.Offer(id,entry);
                }
                // Only the manual picker needs to initialize WinForms.
                Application.SetUnhandledExceptionMode(UnhandledExceptionMode.ThrowException);
                Application.EnableVisualStyles();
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
