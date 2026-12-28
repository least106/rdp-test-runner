using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows.Forms;
using Microsoft.Win32;

namespace RdpTest {
    sealed class StartupItem {
        public string Id, Name, Source, Path, Reason;
        public string Activity=null, Memory=null;
        public bool Enabled, CanFilter, CanRestore, Disabled;
        internal StartupRecord Entry;
        internal string Current, RecordId, ShortcutPath;
        internal bool Legacy, Unresolved;
    }

    enum StartupState { Allowed, Disabled, Unknown }

    // Only existing, direct HKCU Run values and ordinary current-user shortcuts
    // are writable. Machine and task inventory is deliberately separate.
    class StartupSources {
        public virtual string Folder { get { return Environment.GetFolderPath(Environment.SpecialFolder.Startup); } }
        public virtual Dictionary<string,string> Run() {
            var result=new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
            using (var key=Registry.CurrentUser.OpenSubKey(StartupRecord.RunKey)) {
                if (key!=null) foreach (var name in key.GetValueNames())
                    result[name]=key.GetValueKind(name)==RegistryValueKind.String ? key.GetValue(name) as string : null;
            }
            return result;
        }
        internal static StartupState Decode(object data) {
            // Recognize only the known disabled format. Never hide a malformed or
            // policy-managed value, and never treat it as permission to filter.
            if (data==null) return StartupState.Allowed;
            var bytes=data as byte[];
            if (bytes==null || bytes.Length<4) return StartupState.Unknown;
            uint flag=BitConverter.ToUInt32(bytes,0);
            if (flag==2) return StartupState.Allowed;
            if (flag==3 && bytes.Length==12) return StartupState.Disabled;
            return StartupState.Unknown;
        }
        static StartupState ReadState(RegistryKey hive,string source,string name) {
            try {
                string path=@"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\"+
                    (source=="Run" ? "Run" : "StartupFolder");
                using (var key=hive.OpenSubKey(path)) return Decode(key==null ? null : key.GetValue(name));
            } catch (Exception) { return StartupState.Unknown; }
        }
        public virtual StartupState State(string source,string name) {
            return ReadState(Registry.CurrentUser,source,name);
        }
        public virtual void ReplaceShortcut(string temp,string path) {
            File.Replace(temp,path,null);
        }
        public virtual void Change(string name,string expected,string command) {
            using (var key=Registry.CurrentUser.OpenSubKey(StartupRecord.RunKey,true)) {
                if (key==null || String.IsNullOrEmpty(expected) || key.GetValue(name) as string!=expected ||
                    key.GetValueKind(name)!=RegistryValueKind.String) throw StartupStore.Changed();
                key.SetValue(name,command,RegistryValueKind.String);
                if (key.GetValue(name) as string!=command) throw StartupStore.Changed();
            }
        }
        public virtual void Inventory(List<StartupItem> rows) {
            using (var machine=Registry.LocalMachine.OpenSubKey(StartupRecord.RunKey)) {
                if (machine!=null) foreach (string name in machine.GetValueNames()) {
                    string image="";
                    try { image=StartupStore.ReadOnlyImage(machine.GetValue(name) as string); }
                    catch (Exception) { /* Preserve an unverified row without assigning processes. */ }
                    rows.Add(StartupStore.Locked(name,StartupStore.Text("计算机登录项","Machine Run"),
                        image,ReadState(Registry.LocalMachine,"Run",name)));
                }
            }
            string common=Environment.GetFolderPath(Environment.SpecialFolder.CommonStartup);
            if (!String.IsNullOrEmpty(common) && StartupRecord.Local(common))
                foreach (var link in Directory.GetFiles(common,"*.lnk")) {
                    string name=Path.GetFileName(link);
                    rows.Add(StartupStore.Locked(name,StartupStore.Text("公共启动文件夹","Common startup"),
                        StartupStore.ReadOnlyShortcut(link),ReadState(Registry.LocalMachine,"Startup",name)));
                }
            dynamic scheduler=Activator.CreateInstance(Type.GetTypeFromProgID("Schedule.Service",true));
            try {
                scheduler.Connect();
                var folders=new Stack<object>();
                folders.Push(scheduler.GetFolder(@"\"));
                while (folders.Count!=0) {
                    dynamic folder=folders.Pop();
                    foreach (dynamic sub in folder.GetFolders(0))
                        if (!String.Equals(sub.Path,@"\Microsoft",StringComparison.OrdinalIgnoreCase)) folders.Push(sub);
                    foreach (dynamic task in folder.GetTasks(1)) {
                        if (!task.Enabled) continue;
                        dynamic definition=task.Definition;
                        foreach (dynamic trigger in definition.Triggers)
                            if (trigger.Type==9 && trigger.Enabled) {
                                string image="";
                                string reason=StartupStore.Text("登录任务","Logon task");
                                try {
                                    reason+=definition.Principal.RunLevel==1 ?
                                        StartupStore.Text(" · 最高权限"," · Highest privileges") :
                                        StartupStore.Text(" · 普通权限"," · Least privileges");
                                    dynamic actions=definition.Actions;
                                    if (actions.Count==1) foreach (dynamic action in actions) {
                                        if (action.Type==0) {
                                            string path=Environment.ExpandEnvironmentVariables((string)action.Path);
                                            image=StartupStore.DirectImage(path.Trim('"'));
                                        }
                                    }
                                    if (image.Length==0) reason+=StartupStore.Text(" · 目标未核实"," · Unverified target");
                                } catch (Exception) { reason+=StartupStore.Text(" · 无法核实动作"," · Unverified action"); }
                                rows.Add(StartupStore.Locked((string)task.Name,reason,image));
                                break;
                            }
                    }
                }
            } finally { Marshal.ReleaseComObject(scheduler); }
        }
    }

    [DataContract]
    sealed class LegacyBackup {
        [DataMember] public int version {get;set;}
        [DataMember] public string sid {get;set;}
        [DataMember] public string name {get;set;}
        [DataMember] public string kind {get;set;}
        [DataMember] public string command {get;set;}
        [DataMember] public string imageHash {get;set;}
        [DataMember] public string digest {get;set;}
    }

    sealed class StartupStore {
        readonly string root, folder, filter, sid;
        readonly StartupSources entries;
        public string ObservationNote { get; set; }
        public StartupStore() : this(AppDomain.CurrentDomain.BaseDirectory,new StartupSources()) {}
        internal StartupStore(string baseDirectory,StartupSources sources) {
            root=baseDirectory.TrimEnd('\\');
            folder=Path.Combine(root,"startup");
            filter=Path.Combine(root,"StartupFilter.exe");
            sid=StartupRecord.User();
            entries=sources;
        }
        internal static string Text(string zh,string en) {
            return CultureInfo.CurrentUICulture.TwoLetterISOLanguageName=="zh" ? zh : en;
        }
        internal static Exception Changed() {
            return new InvalidOperationException(Text("启动项已变化，请刷新。","Startup item changed. Refresh and review."));
        }
        static string Hash(string text) { return StartupRecord.Digest(Encoding.UTF8.GetBytes(text)); }
        static string StateReason(StartupState state) {
            if (state==StartupState.Disabled) return Text("已禁用","Disabled");
            if (state==StartupState.Unknown) return Text("状态未知或由策略管理","Unknown or managed by policy");
            return null;
        }
        internal static StartupItem Locked(string name,string reason,string image="",StartupState state=StartupState.Allowed) {
            string category=StartupPolicy.Category(name+" "+Path.GetFileName(image));
            string prefix=StateReason(state);
            return new StartupItem {Id=Hash(reason+"|"+name),Name=name,Source="Protected",Path=image,
                Disabled=state==StartupState.Disabled,
                Reason=(prefix==null ? "" : prefix+" · ")+reason+(category==null ? "" : " · "+category)};
        }
        // These display-only parsers never supply a command for writing or execution.
        internal static string DirectImage(string image) {
            try {
                if (String.IsNullOrEmpty(image) || !image.EndsWith(".exe",StringComparison.OrdinalIgnoreCase) ||
                    !StartupRecord.Local(image) || !File.Exists(image) ||
                    StartupPolicy.CommandHost.IsMatch(Path.GetFileName(image))) return "";
                return image;
            } catch (Exception) { return ""; }
        }
        internal static string ReadOnlyImage(string command) {
            string args;
            string image=Direct(command,out args);
            if (image!=null) return DirectImage(image);
            // A path containing spaces may lack quotes. Only display a single
            // existing local candidate with no competing executable prefix.
            var match=Regex.Match(command??"", @"\A([a-z]:\\[^""\r\n]+?\.exe)(?:[ \t]+[^\r\n]+)?\z",
                                  RegexOptions.IgnoreCase|RegexOptions.CultureInvariant);
            if (!match.Success) return "";
            image=DirectImage(match.Groups[1].Value);
            for (int i=0;i<image.Length;i++) if (Char.IsWhiteSpace(image[i])) {
                string prefix=image.Substring(0,i);
                if (File.Exists(prefix) || File.Exists(prefix+".exe")) return "";
            }
            return image;
        }
        internal static string ReadOnlyShortcut(string file) {
            try {
                var entry=new StartupRecord();
                InspectLink(file,StartupRecord.Read(file),entry);
                return DirectImage(entry.Image);
            } catch (Exception) { return ""; }
        }
        static string Direct(string command,out string arguments) {
            arguments="";
            var match=Regex.Match(command??"", @"\A(?:""([^""\r\n]+\.exe)""|([^\s""]+\.exe))(?:[ \t]+([^\r\n]+))?\z",
                                  RegexOptions.IgnoreCase|RegexOptions.CultureInvariant);
            if (!match.Success) return null;
            arguments=match.Groups[3].Value;
            return match.Groups[1].Success ? match.Groups[1].Value : match.Groups[2].Value;
        }
        string Legacy(string name) {
            string old=Path.Combine(root,@"picpick\PicPickStartup.exe");
            var data=StartupRecord.Read(Path.Combine(root,@"picpick\original.json"));
            using (var stream=new MemoryStream(data)) {
                var saved=(LegacyBackup)new DataContractJsonSerializer(typeof(LegacyBackup)).ReadObject(stream);
                if (saved.version!=1 || saved.kind!="String" || saved.sid!=sid || saved.name!=name ||
                    !Regex.IsMatch(saved.command,@"\A""[a-zA-Z]:\\[^""%\r\n]+\\(?i:picpick\.exe)"" /startup\z") ||
                    Hash(sid+"|"+saved.imageHash+"|"+saved.command).ToUpperInvariant()!=saved.digest ||
                    !StartupRecord.Local(old) || StartupRecord.FileHash(old).ToUpperInvariant()!=saved.imageHash)
                    throw Changed();
                return saved.command;
            }
        }
        static void Link(string file,Action<dynamic> use) {
            dynamic shell=Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell",true));
            try {
                dynamic shortcut=shell.CreateShortcut(file);
                try { use(shortcut); } finally { Marshal.ReleaseComObject(shortcut); }
            } finally { Marshal.ReleaseComObject(shell); }
        }
        static void InspectLink(string path,byte[] bytes,StartupRecord entry) {
            // Plain shell links only. Reject run-as, MSI, environment-based,
            // alternate-user and shell namespace targets. Restore uses the original bytes.
            if (bytes.Length<76 || bytes.Length>262144 || BitConverter.ToUInt32(bytes,0)!=76 ||
                new Guid(bytes.Skip(4).Take(16).ToArray())!=new Guid("00021401-0000-0000-c000-000000000046") ||
                (BitConverter.ToUInt32(bytes,20)&0x00003f00)!=0 || BitConverter.ToUInt16(bytes,64)!=0 ||
                BitConverter.ToUInt32(bytes,60)!=1) throw Changed();
            Link(path,delegate(dynamic link) {
                entry.Image=link.TargetPath;
                entry.Arguments=link.Arguments??"";
                entry.Directory=link.WorkingDirectory??"";
            });
            if (StartupRecord.Digest(StartupRecord.Read(path))!=StartupRecord.Digest(bytes)) throw Changed();
            entry.OriginalLink=Convert.ToBase64String(bytes);
        }
        string LinkPath(string name) {
            string directory=entries.Folder;
            if (!StartupRecord.Local(directory) || Path.GetFileName(name)!=name ||
                !String.Equals(Path.GetExtension(name),".lnk",StringComparison.OrdinalIgnoreCase)) throw Changed();
            return Path.Combine(directory,name);
        }
        string Policy(StartupRecord e,StartupState state) {
            if (state!=StartupState.Allowed) return StateReason(state);
            if (String.IsNullOrWhiteSpace(e.Name) || e.Name.Length>255 || e.Name.Any(Char.IsControl) ||
                String.IsNullOrEmpty(e.Image) || e.Image.StartsWith(root+"\\",StringComparison.OrdinalIgnoreCase))
                return Text("非标准登录项","Unsupported login entry");
            if (!String.IsNullOrEmpty(e.Directory) && (!StartupRecord.Local(e.Directory) || !Directory.Exists(e.Directory)))
                return Text("工作目录不可确认","Unverified working directory");
            if (e.Source=="Run" && StartupRecord.RunCommand(root,new string('0',64)).Length>259)
                return Text("安装路径过长","Installation path too long");
            return StartupPolicy.BlockReason(e.Name,e.Image,e.Arguments);
        }
        StartupItem Inspect(string source,string name,string command) {
            var row=new StartupItem {Id=Hash(source+"|"+name),Name=name,Source=source,Path=""};
            try {
                var state=entries.State(source,name);
                row.Disabled=state==StartupState.Disabled;
                var e=new StartupRecord {Version=1,Sid=sid,Source=source,Name=name,Directory=""};
                if (source=="Run") {
                    row.Current=command;
                    row.Legacy=name=="PicPick Start" && command=="\""+Path.Combine(root,@"picpick\PicPickStartup.exe")+"\"";
                    e.Command=row.Legacy ? Legacy(name) : command;
                    string args;
                    e.Image=Direct(e.Command,out args);
                    e.Arguments=args;
                } else {
                    string file=row.ShortcutPath=LinkPath(name);
                    byte[] raw=StartupRecord.Read(file);
                    row.Current=StartupRecord.Digest(raw);
                    InspectLink(file,raw,e);
                }
                if (String.Equals(e.Image,filter,StringComparison.OrdinalIgnoreCase)) {
                    row.Unresolved=true;
                    var saved=StartupRecord.Load(folder,e.Arguments,sid);
                    if (saved.Source!=source || saved.Name!=name) throw Changed();
                    if (source=="Run" ? command!=StartupRecord.RunCommand(root,e.Arguments) :
                        row.Current!=StartupRecord.Digest(StartupRecord.Read(Path.Combine(folder,e.Arguments+".lnk"))))
                        throw Changed();
                    row.RecordId=e.Arguments;
                    row.Path=saved.Image;
                    row.Entry=saved;
                    row.Enabled=row.CanRestore=true;
                    row.Unresolved=false;
                    row.Reason=StateReason(state);
                    if (!File.Exists(saved.Image) || !StartupRecord.Local(saved.Image) ||
                        saved.ImageHash!=StartupRecord.FileHash(saved.Image))
                        row.Reason=Text("应用已变化，恢复后重新选择","App changed. Restore and review.");
                    return row;
                }
                row.Entry=e;
                row.Path=source=="Run" && e.Image==null ? ReadOnlyImage(e.Command) : DirectImage(e.Image);
                row.Reason=Policy(e,state);
                row.Enabled=row.CanRestore=row.Legacy;
                row.CanFilter=!row.Legacy && String.IsNullOrEmpty(row.Reason);
                if (row.Legacy) row.Reason=Text("旧版 PicPick 规则","Legacy PicPick rule");
            } catch (Exception) {
                row.Unresolved=!row.CanRestore && (row.Unresolved || row.Legacy ||
                    (source=="Run" && (command??"").IndexOf(filter,StringComparison.OrdinalIgnoreCase)>=0));
                row.Reason=row.Unresolved ? Text("备份或入口异常，请保留安装目录","Backup or entry unavailable. Keep installation.") :
                    Text("无法核实，保留原状","Unverified. Left unchanged.");
                row.CanFilter=false;
            }
            return row;
        }
        public List<StartupItem> List() {
            var rows=new List<StartupItem>();
            foreach (var item in entries.Run()) rows.Add(Inspect("Run",item.Key,item.Value));
            var place=entries.Folder;
            if (Directory.Exists(place) && StartupRecord.Local(place))
                foreach (string file in Directory.GetFiles(place,"*.lnk"))
                    rows.Add(Inspect("Startup",Path.GetFileName(file),null));
            try { entries.Inventory(rows); }
            catch (Exception) { rows.Add(Locked(Text("只读来源","Read-only inventory"),Text("部分条目不可用","Some entries unavailable"))); }
            try { ObservationNote=StartupObservation.Describe(root,rows); }
            catch (Exception) { ObservationNote=Text("采样不可用","Observation unavailable"); }
            return rows.OrderByDescending(r=>r.Enabled).ThenByDescending(r=>r.CanFilter).ThenBy(r=>r.Name).ToList();
        }

        // Keep both recovery copies immutable. Registry and shortcut changes
        // always happen after the persisted original has been read back.
        static void Save(string path,byte[] bytes) {
            if (!File.Exists(path)) {
                string temp=path+"."+Guid.NewGuid().ToString("N")+".tmp";
                try {
                    using (var output=new FileStream(temp,FileMode.CreateNew,FileAccess.Write,FileShare.None)) {
                        output.Write(bytes,0,bytes.Length);
                        output.Flush(true);
                    }
                    File.Move(temp,path);
                } finally { if (File.Exists(temp)) File.Delete(temp); }
            }
            if (!StartupRecord.Read(path).SequenceEqual(bytes)) throw Changed();
        }
        byte[] FilterLink(string id,string directory) {
            string file=Path.Combine(folder,id+".lnk");
            if (!File.Exists(file)) {
                string temp=Path.Combine(folder,Guid.NewGuid().ToString("N")+".lnk");
                try {
                    Link(temp,delegate(dynamic link) {
                        link.TargetPath=filter;
                        link.Arguments=id;
                        link.WorkingDirectory=directory;
                        link.Save();
                    });
                    File.Move(temp,file);
                } finally { if (File.Exists(temp)) File.Delete(temp); }
            }
            var bytes=StartupRecord.Read(file);
            var check=new StartupRecord();
            InspectLink(file,bytes,check);
            if (check.Image!=filter || check.Arguments!=id || check.Directory!=directory) throw Changed();
            return bytes;
        }
        void ReplaceLink(StartupItem row,byte[] replacement) {
            string path=row.ShortcutPath;
            if (LinkPath(row.Name)!=path) throw Changed();
            // Create only our own non-executable sibling. Never copy over a live
            // shortcut or delete the destination as a fallback for ReplaceFile.
            string temp=Path.Combine(Path.GetDirectoryName(path),Guid.NewGuid().ToString("N")+".tmp");
            bool created=false, committed=false;
            try {
                using (var output=new FileStream(temp,FileMode.CreateNew,FileAccess.Write,FileShare.None)) {
                    created=true;
                    output.Write(replacement,0,replacement.Length);
                    output.Flush(true);
                }
                for (int attempt=1;;attempt++) {
                    try {
                        if (LinkPath(row.Name)!=path) throw Changed();
                        if (!committed) {
                            if ((!row.Enabled && entries.State(row.Source,row.Name)!=StartupState.Allowed) ||
                                !StartupRecord.Read(temp).SequenceEqual(replacement) || !StartupRecord.Local(path)) throw Changed();
                            // Allow the rename, but prevent in-place edits between
                            // comparing the reviewed bytes and replacing the link.
                            using (File.Open(path,FileMode.Open,FileAccess.Read,FileShare.Read|FileShare.Delete)) {
                                if (StartupRecord.Digest(StartupRecord.Read(path))!=row.Current) throw Changed();
                                entries.ReplaceShortcut(temp,path);
                                committed=true;
                            }
                        }
                        // A busy read-back must never trigger a second replacement.
                        if (!StartupRecord.Read(path).SequenceEqual(replacement)) throw Changed();
                        return;
                    } catch (IOException error) {
                        int code=error.HResult & 0xffff;
                        if (((uint)error.HResult >> 16)!=0x8007 || (code!=32 && code!=33 && code!=1175)) throw;
                        if (attempt>=6) {
                            string stage=committed ? Text("核对快捷方式","Shortcut verification") : Text("替换快捷方式","Shortcut replacement");
                            throw new IOException(stage+String.Format(Text("失败（Win32 {0}，共 {1} 次）。请刷新后核对。",
                                " failed (Win32 {0}, {1} attempts). Refresh and review."),code,attempt),error);
                        }
                        Thread.Sleep(20*attempt);
                    }
                }
            } catch (Exception error) {
                // Another program may have replaced the staged file. Do not
                // remove its data, even if it reused our temporary name.
                if (!created || committed || !File.Exists(temp)) throw;
                try {
                    if (!StartupRecord.Read(temp).SequenceEqual(replacement)) throw Changed();
                    File.Delete(temp);
                } catch (Exception cleanup) {
                    throw new IOException(error.Message+" "+Text("请检查临时文件 ","Review the temporary file ")+
                        Path.GetFileName(temp),new AggregateException(error,cleanup));
                }
                throw;
            }
        }
        StartupItem Recheck(StartupItem previous) {
            string command=null;
            if (previous.Source=="Run") {
                if (!entries.Run().TryGetValue(previous.Name,out command)) throw Changed();
            } else if (previous.Source!="Startup") throw Changed();
            var row=Inspect(previous.Source,previous.Name,command);
            if (row.Id!=previous.Id || row.Current!=previous.Current || row.ShortcutPath!=previous.ShortcutPath || row.Enabled!=previous.Enabled ||
                row.Legacy!=previous.Legacy || row.Path!=previous.Path || row.RecordId!=previous.RecordId) throw Changed();
            return row;
        }
        void Write(StartupItem previous,bool restore,bool migrate) {
            using (var gate=new Mutex(false,@"Global\RdpTestRunner.PicPick."+sid)) {
                try { if (!gate.WaitOne(3000)) throw Changed(); } catch (AbandonedMutexException) {}
                try {
                    var row=Recheck(previous);
                    var e=row.Entry;
                    if (restore) {
                        if (!row.CanRestore || !row.Enabled) throw Changed();
                        if (row.Source=="Run") entries.Change(row.Name,row.Current,e.Command);
                        else ReplaceLink(row,Convert.FromBase64String(e.OriginalLink));
                        return;
                    }
                    if (migrate ? !row.Legacy : !row.CanFilter) throw Changed();
                    if (!StartupRecord.Local(filter) || !File.Exists(filter)) throw Changed();
                    Directory.CreateDirectory(folder);
                    if (!StartupRecord.Local(folder)) throw Changed();
                    using (var pin=File.OpenRead(e.Image)) {
                        if (!String.IsNullOrEmpty(Policy(e,entries.State(e.Source,e.Name)))) throw Changed();
                        e.ImageHash=StartupRecord.FileHash(e.Image);
                        byte[] bytes=e.Bytes();
                        string id=StartupRecord.Digest(bytes);
                        Save(Path.Combine(folder,id+".backup.json"),bytes);
                        Save(Path.Combine(folder,id+".json"),bytes);
                        StartupRecord.Load(folder,id,sid);
                        if (entries.State(row.Source,row.Name)!=StartupState.Allowed) throw Changed();
                        if (row.Source=="Run") entries.Change(row.Name,row.Current,StartupRecord.RunCommand(root,id));
                        else ReplaceLink(row,FilterLink(id,e.Directory));
                    }
                } finally { gate.ReleaseMutex(); }
            }
        }
        public void Apply(StartupItem item) { Write(item,false,false); }
        public void Restore(StartupItem item) { Write(item,true,false); }
        internal void MigratePicPick() {
            // This operation cannot add a selection. Require the exact v0.3.2
            // registration and its original command, image and account.
            const string name="PicPick Start";
            string value;
            if (!entries.Run().TryGetValue(name,out value)) throw Changed();
            StartupItem old=Inspect("Run",name,value);
            if (!old.Legacy || !old.CanRestore) throw Changed();
            Write(old,false,true);
        }
    }

    static class StartupProgram {
        [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
        [STAThread]
        static int Main(string[] args) {
            bool migrate=args.Length==1 && args[0]=="--migrate-picpick";
            bool all=args.Length==1 && args[0]=="--restore-all";
            bool one=args.Length==1 && args[0]=="--restore-picpick";
            if (!all && !one && !migrate && args.Length!=0) return 2;
            SetProcessDPIAware();
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            try {
                using (var user=WindowsIdentity.GetCurrent())
                    if (new WindowsPrincipal(user).IsInRole(WindowsBuiltInRole.Administrator))
                        throw new InvalidOperationException(StartupStore.Text("请使用普通权限打开。","Run without elevation."));
                var store=new StartupStore();
                if (migrate) { store.MigratePicPick(); return 0; }
                if (all || one) {
                    var items=store.List();
                    if (all && items.Any(x=>x.Unresolved)) throw new IOException(StartupStore.Text(
                        "部分启动项的备份或入口异常。请保留安装目录，并在管理器中检查。",
                        "Unresolved login entries. Keep this installation and check Startup Manager."));
                    var rows=items.Where(x=>x.CanRestore && (all ||
                        (x.Source=="Run" && x.Name=="PicPick Start"))).ToList();
                    if (rows.Count==0) return one ? 2 : 0;
                    if (all && MessageBox.Show(StartupStore.Text("恢复以下启动项？","Restore these startup items?")+
                        "\n\n"+String.Join("\n",rows.Select(x=>x.Name)),"RDP Test Runner",
                        MessageBoxButtons.OKCancel,MessageBoxIcon.Question,MessageBoxDefaultButton.Button2)!=DialogResult.OK) return 1;
                    var failures=new List<string>();
                    foreach (var row in rows) {
                        try { store.Restore(row); } catch (Exception error) { failures.Add(row.Name+" · "+error.Message); }
                    }
                    if (failures.Count>0) throw new IOException(String.Join("\n",failures));
                } else Application.Run(new StartupWindow(store));
                return 0;
            } catch (Exception error) {
                if (!migrate && !one) MessageBox.Show(error.Message,"RDP Test Runner",MessageBoxButtons.OK,MessageBoxIcon.Warning);
                return 1;
            }
        }
    }
}
