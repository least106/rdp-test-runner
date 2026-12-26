// Bounded, best-effort samples in the existing viewer. No application commands,
// window titles, PIDs or raw paths are persisted. Never used for authorization.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Security.Cryptography;
using System.Text;

namespace RdpTest {
    [DataContract]
    sealed class StartupObservation {
        [DataContract]
        internal sealed class Image {
            [DataMember] public string key {get;set;}
            [DataMember] public long first {get;set;}
            [DataMember] public long last {get;set;}
            [DataMember] public long streak {get;set;}
            [DataMember] public long bytes {get;set;}
            [DataMember] public long peak {get;set;}
        }
        [DataMember] public int origin {get;set;}
        [DataMember] public int session {get;set;}
        [DataMember] public int samples {get;set;}
        [DataMember] public long logonFileTime {get;set;}
        [DataMember] public long sampledUtc {get;set;}
        [DataMember] public long elapsed {get;set;}
        [DataMember] public List<Image> images = new List<Image>();
        const int MaxImages = 256;
        const string FileName = "startup.json";

        internal static string Key(string identity) {
            using (var hash = SHA256.Create())
                return Convert.ToBase64String(hash.ComputeHash(Encoding.UTF8.GetBytes(identity.ToUpperInvariant())));
        }

#if !OBSERVER_UI || OBSERVER_TEST
        readonly Stopwatch clock = Stopwatch.StartNew();
        long next, nextSave;
        internal StartupObservation(int console,int target,long logon) {
            origin=console;
            session=target;
            logonFileTime=logon;
        }

        [DllImport("kernel32.dll")]
        static extern IntPtr OpenProcess(int access, bool inherit, int pid);
        [DllImport("kernel32.dll",CharSet=CharSet.Unicode)]
        static extern bool QueryFullProcessImageName(IntPtr handle,int flags,StringBuilder buffer,ref int size);
        [DllImport("kernel32.dll")]
        static extern bool CloseHandle(IntPtr handle);
        [DllImport("kernel32.dll")]
        static extern bool ProcessIdToSessionId(int pid,out int id);

        // QUERY_LIMITED_INFORMATION is sufficient for many elevated GUI apps.
        // Where access is restricted, keep the name-only bucket separate.
        string Identity(Process process) {
            IntPtr h = OpenProcess(0x1000,false,process.Id);
            if (h != IntPtr.Zero) {
                try {
                    int id;
                    if (!ProcessIdToSessionId(process.Id,out id) || id!=session) return null;
                    var text=new StringBuilder(1024);
                    int length=text.Capacity;
                    if (QueryFullProcessImageName(h,0,text,ref length)) return text.ToString();
                } finally { CloseHandle(h); }
            }
            return "name:"+process.ProcessName+".exe";
        }
        Dictionary<string,long> Capture() {
            var totals=new Dictionary<string,long>(StringComparer.OrdinalIgnoreCase);
            foreach (var p in Process.GetProcesses()) using (p) {
                try {
                    if (p.SessionId!=session) continue;
                    string image=Identity(p);
                    if (image==null) continue;
                    long bytes;
                    totals.TryGetValue(image,out bytes);
                    totals[image]=checked(bytes+p.WorkingSet64);
                } catch (InvalidOperationException) { } // Exited between reads.
                  catch (System.ComponentModel.Win32Exception) { }
            }
            return totals;
        }

        // Sum concurrent instances first, then compare simultaneous working sets.
        internal void Record(long ms,Dictionary<string,long> totals) {
            foreach (var entry in totals) {
                string key=Key(entry.Key);
                var app=images.FirstOrDefault(i=>i.key==key);
                if (app==null) {
                    if (images.Count>=MaxImages) throw new InvalidDataException();
                    images.Add(app=new Image {key=key,first=ms,streak=ms});
                } else if (app.last!=elapsed || ms-elapsed>4000) app.streak=ms;
                app.last=ms;
                app.bytes=entry.Value;
                app.peak=Math.Max(entry.Value,app.peak);
            }
            elapsed=ms;
            sampledUtc=DateTime.UtcNow.ToFileTimeUtc();
            samples++;
        }

        internal void Save(string stateRoot) {
            string dir=Path.Combine(stateRoot,"desktops");
            string file=Path.Combine(dir,FileName);
            string temp=Path.Combine(dir,Guid.NewGuid().ToString("N")+".tmp");
            try {
                using (var output=new FileStream(temp,FileMode.CreateNew,FileAccess.Write,FileShare.None))
                    new DataContractJsonSerializer(typeof(StartupObservation)).WriteObject(output,this);
                if (File.Exists(file)) File.Replace(temp,file,null);
                else File.Move(temp,file);
            } finally { if (File.Exists(temp)) File.Delete(temp); }
        }

        internal void Poll(string stateRoot,Func<bool> stillOwned) {
            long ms=clock.ElapsedMilliseconds;
            if (ms<next) return;
            next=Int64.MaxValue;
            try {
                if (origin<=0 || session<=0 || origin==session || logonFileTime<=0 || !stillOwned()) return;
                var snapshot=Capture();
                if (snapshot.Count==0 || !stillOwned()) return;
                Record(ms,snapshot);
                if (ms>=nextSave || ms>=45000) {
                    Save(stateRoot);
                    nextSave=ms+4000;
                }
                // The host already polls every 400 ms. Reduce frequency after startup.
                if (ms<45000) next=ms+(ms<12000 ? 400 : Math.Min(2000,45000-ms));
            } catch (Exception) {
                // Optional diagnostics cannot delay release or fail a test. A saved
                // sample retains its own timestamp and is never reported as live.
            }
        }
#endif

#if OBSERVER_UI || OBSERVER_TEST
        [DataContract]
        sealed class Login {
            [DataMember] public int session {get;set;}
            [DataMember] public long logonFileTime {get;set;}
            [DataMember] public string state {get;set;}
        }
        static T Read<T>(string path,int limit) where T:class {
            try {
                if (!File.Exists(path) || !StartupRecord.Local(path)) return null;
                using (var input=new FileStream(path,FileMode.Open,FileAccess.Read,FileShare.Read|FileShare.Delete)) {
                    if (input.Length>limit) return null;
                    return (T)new DataContractJsonSerializer(typeof(T)).ReadObject(input);
                }
            } catch (Exception) { return null; }
        }
        bool Matches(Login login) {
            return login!=null && login.session==session && login.logonFileTime==logonFileTime;
        }
        static string T(string zh,string en) { return StartupStore.Text(zh,en); }
        bool Skipped(string root,StartupItem row) {
            if (!row.Enabled) return false;
            if (row.Legacy)
                return Matches(Read<Login>(Path.Combine(root,"picpick","last-skip.json"),4096));
            if (String.IsNullOrEmpty(row.RecordId) ||
                !System.Text.RegularExpressions.Regex.IsMatch(row.RecordId,@"\A[a-f0-9]{64}\z")) return false;
            return Matches(Read<Login>(Path.Combine(root,"startup",row.RecordId+".skip.json"),4096));
        }

        void Present(string root,StartupItem row) {
            if (String.IsNullOrEmpty(row.Path)) {
                row.Activity=T("无法匹配","Unavailable");
                return;
            }
            var exact=Key(row.Path);
            var item=images.Find(i=>i.key==exact);
            bool unverified=item==null;
            if (unverified) {
                string name=Key("name:"+Path.GetFileName(row.Path));
                item=images.Find(i=>i.key==name);
            }
            if (item==null) {
                row.Activity=Skipped(root,row) ? T("已跳过","Skipped") : T("未观察到","Not seen");
                return;
            }
            bool last=item.last==elapsed;
            string activity=last ?
                (item.last-item.streak>=10000 ? T("持续运行","Sustained") : T("采样时运行","Running")) :
                (item.last-item.first<5000 ? T("短暂运行","Brief run") : T("已退出","Exited"));
            // Limited access may reveal only the file name. Show the observation
            // without implying a verified match or a known process start time.
            string span=last && item.last-item.streak>=10000 ?
                T(" · 约 "," · ~")+((item.last-item.streak)/1000)+T(" 秒"," s") : "";
            row.Activity=(unverified ? T("同名 · ","Same name · ") : "")+activity+span;
            row.Memory=(last ? "" : T("峰 ","Peak "))+
                ((last ? item.bytes : item.peak)/1048576.0).ToString("F1",CultureInfo.CurrentCulture)+" MiB";
        }

        internal static string Describe(string root,List<StartupItem> rows) {
            foreach (var row in rows) { row.Activity="—"; row.Memory="—"; }
            string dir=Path.Combine(root,"state","desktops");
            var data=Read<StartupObservation>(Path.Combine(dir,FileName),262144);
            if (data==null || data.origin<=0 || data.session<=0 || data.session==data.origin ||
                data.samples<=0 || data.elapsed<0 || data.logonFileTime<=0 ||
                data.sampledUtc<data.logonFileTime || data.sampledUtc>DateTime.UtcNow.AddMinutes(1).ToFileTimeUtc() ||
                data.images==null || data.images.Count>MaxImages ||
                data.images.Any(i=>i==null || i.key==null || i.key.Length!=44 ||
                    i.first<0 || i.streak<i.first || i.last<i.streak || i.last>data.elapsed || i.bytes<0 || i.peak<i.bytes))
                return T("暂无可用采样。仅自动创建的测试桌面会记录。","No sample available. Only runner-created desktops are sampled.");
            var host=Read<Login>(Path.Combine(dir,"host-"+data.origin+".json"),16384);
            if (!data.Matches(host)) return T("登录已变化，等待本轮采样","Login changed. Waiting for a matching sample.");
            foreach (var row in rows) data.Present(root,row);
            string state=host.state=="released" ? T("已注销","Signed out") :
                host.state=="releasePending" ? T("注销待核实","Sign-out pending") :
                host.state=="ready" ? T("采样时使用中","In use at sample") : T("状态待核实","Unconfirmed");
            return T("自动桌面 · ","Test desktop · ")+state+T(" · 历史采样 "," · Sample ")+
                DateTime.FromFileTimeUtc(data.sampledUtc).ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss")+
                T(" · 工作集含共享页 · 会话 "," · Working set incl. shared pages · Session ")+data.session;
        }
#endif
    }
}
