using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;

// This file is compiled into an ephemeral executable for the sandbox only.
internal static class SandboxGuest {
    const string Input=@"C:\LabInput\", Output=@"C:\LabOutput\";
    // The initial login process only drops privileges. Leave the serializer
    // cold until the restricted child actually needs the plan.
    static readonly Lazy<JavaScriptSerializer> Json=new Lazy<JavaScriptSerializer>();
    static int Session;
    sealed class Plan {
        public string[] ids {get;set;}
        public string executable {get;set;}
        public string cwd {get;set;}
        public string[] arguments {get;set;}
        public Dictionary<string,string> environment {get;set;}
        public int timeout {get;set;}
        public bool step {get;set;}
        public bool trace {get;set;}
        public bool isolate {get;set;}
    }
    [DllImport("user32",SetLastError=true)] static extern IntPtr OpenInputDesktop(int flags,bool inherit,int access);
    [DllImport("user32")] static extern bool CloseDesktop(IntPtr desktop);
    [DllImport("user32",CharSet=CharSet.Unicode)]
    static extern bool GetUserObjectInformation(IntPtr d,int key,StringBuilder text,int len,out int size);
    [DllImport("user32")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr w, out int pid);
    [DllImport("user32",CharSet=CharSet.Unicode)]
    static extern int GetClassName(IntPtr window,StringBuilder value,int capacity);
    [DllImport("kernel32")] static extern uint SetErrorMode(uint mode);

    static void Write(string name,object value) {
        using(var f=new FileStream(Output+name+".json",FileMode.CreateNew,FileAccess.Write,FileShare.None))
        using(var writer=new StreamWriter(f,new UTF8Encoding(false))) writer.WriteLine(Json.Value.Serialize(value));
    }
    // Constructed only inside the verified, restricted guest. Keep watching while the
    // main thread copies files or waits for the next gate, including between tests.
    sealed class ForegroundTrace : IDisposable {
        [DllImport("kernel32")] static extern ulong GetTickCount64();
        [DllImport("kernel32")] static extern Microsoft.Win32.SafeHandles.SafeFileHandle OpenProcess(int access,bool inherit,int pid);
        [DllImport("kernel32",CharSet=CharSet.Unicode)]
        static extern bool QueryFullProcessImageName(Microsoft.Win32.SafeHandles.SafeFileHandle handle,int flags,StringBuilder name,ref int size);

        readonly object sync=new object();
        readonly Stopwatch elapsed=Stopwatch.StartNew();
        readonly JavaScriptSerializer serializer=new JavaScriptSerializer();
        readonly List<object> changes=new List<object>();
        StreamWriter log;
        Stopwatch test;
        string phase="deploy",id;
        int rootPid,lastPid=-1,windowSeq,rows,legacyBytes;
        long lastSample,maxGap;
        IntPtr lastWindow;
        bool stopped,truncated;

        static string ImageName(int pid) {
            if(pid<=0) return null;
            using(var process=OpenProcess(0x1000,false,pid)) { // PROCESS_QUERY_LIMITED_INFORMATION
                if(process.IsInvalid) return null;
                var path=new StringBuilder(1024);
                int size=path.Capacity;
                if(!QueryFullProcessImageName(process,0,path,ref size)) return null;
                string full=path.ToString();
                string name=full.Substring(full.LastIndexOf('\\')+1);
                return name.Length<=80?name:name.Substring(0,80);
            }
        }
        public ForegroundTrace() {
            try {
                log=new StreamWriter(new FileStream(Output+"foreground.jsonl",FileMode.CreateNew,FileAccess.Write,FileShare.Read),
                                     new UTF8Encoding(false)) {AutoFlush=true};
                Sample(true);
                new Thread(Watch) {IsBackground=true}.Start();
            } catch(IOException) { Dispose(); }
              catch(UnauthorizedAccessException) { Dispose(); }
        }
        void Watch() {
            while(true) {
                Thread.Sleep(10);
                lock(sync) {
                    if(stopped) return;
                    Sample(false);
                }
            }
        }
        void Sample(bool boundary) {
            if(stopped) return;
            long now=elapsed.ElapsedMilliseconds;
            maxGap=Math.Max(maxGap,now-lastSample);
            lastSample=now;
            int pid;
            var window=GetForegroundWindow();
            if(GetWindowThreadProcessId(window,out pid)==0) pid=0;
            bool changed=window!=lastWindow || pid!=lastPid;
            if(changed) {
                lastWindow=window;
                lastPid=pid;
                windowSeq++;
            } else if(!boundary) return;
            // No titles, keys, command lines, paths or native handles. Resolve the
            // image immediately; a transient owner may exit before the test does.
            long? ms=test==null?(long?)null:test.ElapsedMilliseconds;
            var utc=DateTime.UtcNow.ToString("o");
            ulong uptimeMs=GetTickCount64();
            var kind=new StringBuilder(80);
            GetClassName(window,kind,kind.Capacity);
            var windowClass=kind.ToString();
            var processName=ImageName(pid);
            bool own=rootPid!=0 && pid==rootPid;
            try {
                if(rows++<1024) {
                    log.WriteLine(serializer.Serialize(new {boot=Boot,id,phase,traceMs=now,uptimeMs,utc,ms,maxGapMs=maxGap,
                        rootPid,own,pid,processName,windowClass,windowSeq}));
                } else {
                    log.WriteLine(serializer.Serialize(new {boot=Boot,traceMs=now,truncated=true}));
                    Dispose();
                    return;
                }
            } catch(IOException) { Dispose(); return; }
              catch(UnauthorizedAccessException) { Dispose(); return; }
            maxGap=0;
            if(test!=null && !truncated && (changed || changes.Count==0)) {
                var change=new {ms,own,windowClass,pid,processName,windowSeq};
                legacyBytes+=Encoding.UTF8.GetByteCount(serializer.Serialize(change))+1;
                if(changes.Count<96 && legacyBytes<=16000) changes.Add(change);
                else truncated=true;
            }
        }
        public void Wait(string job) {
            lock(sync) {
                id=job;
                phase="waiting";
                Sample(true);
            }
        }
        public void Start(int pid,Stopwatch clock) {
            lock(sync) {
                phase="running";
                changes.Clear();
                legacyBytes=0;
                truncated=false;
                rootPid=pid;
                test=clock;
                Sample(true);
            }
        }
        public void Finish() {
            lock(sync) {
                phase="finished";
                Sample(true);
                test=null;
                rootPid=0;
                phase="between";
                // Keep the original per-test shape and the 16 KiB report budget.
                try { Write(id+".foreground",new {id,changes,truncated=truncated || stopped}); }
                catch(IOException) { /* Diagnostics are not a job receipt. */ }
                catch(UnauthorizedAccessException) { }
            }
        }
        public void Dispose() {
            lock(sync) {
                if(stopped) return;
                stopped=true;
                try { if(log!=null) log.Dispose(); }
                catch(IOException) { }
                catch(UnauthorizedAccessException) { }
            }
        }
    }
    static bool Offline() {
        return !NetworkInterface.GetAllNetworkInterfaces().Any(n =>
            n.NetworkInterfaceType!=NetworkInterfaceType.Loopback && n.OperationalStatus==OperationalStatus.Up);
    }
    static bool OnDefault() {
        var desktop=OpenInputDesktop(0,false,1);
        if(desktop==IntPtr.Zero) return false;
        try {
            var name=new StringBuilder(256);
            int size;
            return GetUserObjectInformation(desktop,2,name,512,out size) && name.ToString()=="Default";
        } finally { CloseDesktop(desktop); }
    }
    static string Prepare(bool subsequent) {
        return GuestFiles.Prepare(Input,Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),subsequent);
    }
    // A fresh challenge in the read-only mapping proves that this guest still sees the
    // original host input. An old ready.json or a reused sandbox GUID cannot answer it.
    static readonly string Boot=Guid.NewGuid().ToString("N");
    static readonly Stopwatch Pulse=Stopwatch.StartNew();
    static string answered;
    static void AnswerHost() {
        if(Pulse.ElapsedMilliseconds<300) return;
        Pulse.Restart();
        string text;
        try { text=File.ReadAllText(Input+"challenge.txt"); }
        catch(IOException) { return; }
        Guid challenge;
        if(text==answered || !Guid.TryParseExact(text,"N",out challenge) || challenge==Guid.Empty) return;
        Write("proof-"+text,new {boot=Boot,challenge=text,session=Session});
        answered=text;
    }
    static void WaitForGate(string name,bool step) {
        var watch=Stopwatch.StartNew();
        // Reopen an existing file. Mapped drives can cache a negative File.Exists for seconds.
        while(true) {
            try {
                AnswerHost();
                if(File.ReadAllText(Input+"gate.txt")==name) return;
            } catch(IOException) { /* Host is publishing a new ID. */ }
            if(watch.ElapsedMilliseconds>(step?195000:90000)) throw new TimeoutException("Missing host gate");
            Thread.Sleep(100);
        }
    }
    static int Main(string[] args) {
        var startup=Stopwatch.StartNew();
        var entered=DateTime.UtcNow.ToString("o");
        using(var self=Process.GetCurrentProcess()) Session=self.SessionId;
        if(!String.Equals(Application.ExecutablePath,Input+"SandboxGuest.exe",StringComparison.OrdinalIgnoreCase)
           || !String.Equals(Environment.UserName,"WDAGUtilityAccount",StringComparison.OrdinalIgnoreCase)
           || !Environment.UserInteractive || Session<=0) return 2;
        SetErrorMode(0x8003);
        bool published=false;
        ForegroundTrace trace=null;
        try {
            Plan plan;
            string work;
            using(var user=WindowsIdentity.GetCurrent()) {
                if(user.IsSystem) return 3;
                bool admin=new WindowsPrincipal(user).IsInRole(WindowsBuiltInRole.Administrator);
                string integrity=GuestToken.Integrity(user);
                if(args.Length==0 && admin) {
                    GuestToken.StartLimited(user);
                    return 0;
                }
                if(admin || integrity!="S-1-16-8192" || !OnDefault() || !Offline())
                    throw new InvalidOperationException("Expected a medium-integrity offline interactive desktop.");
                // Both inputs are read-only. Only fixed paths are copied, never
                // a path from the plan. Join even on an invalid plan. No job or
                // ready receipt may escape before both operations succeed.
                long checkedMs=startup.ElapsedMilliseconds,copyStart=0,copyEnd=0;
                var copy=Task.Run(() => {
                    copyStart=startup.ElapsedMilliseconds;
                    string dir=Prepare(false);
                    copyEnd=startup.ElapsedMilliseconds;
                    return dir;
                });
                long preflightMs;
                try {
                    plan=Json.Value.Deserialize<Plan>(File.ReadAllText(Input+"plan.json"));
                    if(plan.trace) trace=new ForegroundTrace();
                    preflightMs=startup.ElapsedMilliseconds;
                } finally { work=copy.GetAwaiter().GetResult(); }
                long copyMs=copyEnd-copyStart;
                long overlapMs=Math.Max(0,Math.Min(copyEnd,preflightMs)-copyStart);
                var size=Screen.PrimaryScreen.Bounds;
                Write("ready",new { boot=Boot,session=Session,admin,integrity,offline=true,desktop="Default",
                    entered,checkedMs,preflightMs,copyMs,overlapMs,preparedMs=startup.ElapsedMilliseconds,
                    restricted=args.Length==1, width=size.Width,height=size.Height });
                published=true;
            }
            foreach(string id in plan.ids) {
                if(trace!=null) trace.Wait(id);
                WaitForGate(id,plan.step);
                if(!OnDefault() || !Offline()) throw new InvalidOperationException("Guest environment changed.");
                if(plan.isolate && id!=plan.ids[0]) work=Prepare(true);
                if(!Run(plan,id,trace,work)) return 1;
            }
            return 0;
        } catch(Exception e) {
            Write("error",new {kind=e.GetType().Name,code=e.HResult,message=e.Message});
            return 4;
        } finally {
            if(trace!=null) trace.Dispose();
            // Stay available until normal shutdown, even if the last receipt preceded a host crash.
            if(published) {
                var end=Stopwatch.StartNew();
                while(end.Elapsed.TotalMinutes<10) {
                    try { AnswerHost(); } catch(IOException) { break; }
                    Thread.Sleep(250);
                }
            }
        }
    }
    static bool Run(Plan plan,string id,ForegroundTrace trace,string work) {
        // CreateNew before starting a process. Even a second guest entry cannot rerun this ID.
        Write(id+".accepted",new {id,boot=Boot,session=Session});
        string dir=Directory.CreateDirectory(Output+id).FullName;
        var env=new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
        foreach(var item in plan.environment) env[item.Key]=item.Value.Replace(Input,work).Replace("{output}",dir);
        if(plan.isolate) {
            foreach(string key in new[]{"TEMP","LOCALAPPDATA","APPDATA","USERPROFILE"})
                env[key]=Directory.CreateDirectory(work+key).FullName;
            env["TMP"]=env["TEMP"];
        }
        env["RDP_TEST_OUTPUT"]=dir;
        env["RDP_TEST_JOB_ID"]=id;
        env["RDP_TEST_SESSION_ID"]=Session.ToString();
        env["SDL_AUDIODRIVER"]="dummy";
        env["PATH"]=work+"runtime;"+Environment.GetEnvironmentVariable("PATH");
        var args=plan.arguments.Select(a=>a.Replace("{output}",dir)).ToArray();
        var clock=Stopwatch.StartNew();
        using(var test=RdpTest.JobProcess.Start(plan.executable.Replace(Input,work),args,plan.cwd.Replace(Input,work),env,dir+@"\stdout.txt",dir+@"\stderr.txt")) {
            int pid=test.RootProcessId, observations=0, foreground=0;
            var started=DateTime.UtcNow.ToString("o");
            if(trace!=null) trace.Start(pid,clock);
            bool timedOut=false;
            try {
                Write(id+".started",new {id,pid,session=Session,started});
                while(test.ActiveProcesses>0) {
                    AnswerHost();
                    int current;
                    IntPtr window=GetForegroundWindow();
                    GetWindowThreadProcessId(window,out current);
                    observations++;
                    if(current==pid) foreground++;
                    if(clock.Elapsed.TotalSeconds>plan.timeout) {
                        timedOut=true;
                        test.TerminateAndWait(124);
                        break;
                    }
                    Thread.Sleep(plan.trace?10:50);
                }
            } finally { if(trace!=null) trace.Finish(); }
            int exitCode=timedOut?124:test.ExitCode;
            bool offline=Offline(), active=OnDefault();
            Write(id+".result",new {id,pid,session=Session,started,finished=DateTime.UtcNow.ToString("o"),
                elapsedMs=clock.ElapsedMilliseconds,exitCode,observations,foreground,timedOut,active,offline});
            return exitCode==0 && active && offline;
        }
    }
}

// Stage redirected files locally for native DLL loading and cwd semantics.
internal static class GuestFiles {
    static void CopyTree(string source,string target) {
        Directory.CreateDirectory(target);
        foreach(var entry in new DirectoryInfo(source).GetFileSystemInfos()) {
            var path=Path.Combine(target,entry.Name);
            if(entry is DirectoryInfo) CopyTree(entry.FullName,path);
            else File.Copy(entry.FullName,path);
        }
    }
    public static string Prepare(string source,string parent,bool subsequent) {
        // The first tree is fresh regardless of the plan. Later submissions
        // use unpredictable siblings, never a child of the previous tree.
        string leaf=subsequent ? "SandboxLab-"+Guid.NewGuid().ToString("N") : "SandboxLab";
        string dir=Path.Combine(parent,leaf);
        if(Directory.Exists(dir) || File.Exists(dir)) throw new IOException("Reused work directory.");
        CopyTree(Path.Combine(source,"suite"),Path.Combine(dir,"suite"));
        string runtime=Path.Combine(source,"runtime");
        if(Directory.Exists(runtime)) CopyTree(runtime,Path.Combine(dir,"runtime"));
        return dir+@"\";
    }
}
