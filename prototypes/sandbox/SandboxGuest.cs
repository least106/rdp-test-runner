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
using System.Web.Script.Serialization;
using System.Windows.Forms;

// This file is compiled into an ephemeral executable for the sandbox only.
internal static class SandboxGuest {
    const string Input=@"C:\LabInput\", Output=@"C:\LabOutput\";
    static readonly JavaScriptSerializer Json=new JavaScriptSerializer();
    static readonly int Session=Process.GetCurrentProcess().SessionId;
    sealed class Plan {
        public string[] ids {get;set;}
        public string executable {get;set;}
        public string cwd {get;set;}
        public string[] arguments {get;set;}
        public Dictionary<string,string> environment {get;set;}
        public int timeout {get;set;}
        public bool step {get;set;}
        public bool trace {get;set;}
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
        using(var writer=new StreamWriter(f,new UTF8Encoding(false))) writer.WriteLine(Json.Serialize(value));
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
    // The redirected drive is a transport, not the test working directory.
    // Native DLL loading and current-directory semantics differ on redirected drives.
    static void CopyTree(string source,string target) {
        Directory.CreateDirectory(target);
        foreach(var file in Directory.GetFiles(source)) File.Copy(file,Path.Combine(target,Path.GetFileName(file)));
        foreach(var dir in Directory.GetDirectories(source)) CopyTree(dir,Path.Combine(target,Path.GetFileName(dir)));
    }
    static readonly string Local=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"SandboxLab") + @"\";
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
        if(!String.Equals(Application.ExecutablePath,Input+"SandboxGuest.exe",StringComparison.OrdinalIgnoreCase)
           || !String.Equals(Environment.UserName,"WDAGUtilityAccount",StringComparison.OrdinalIgnoreCase)
           || !Environment.UserInteractive || Session<=0) return 2;
        SetErrorMode(0x8003);
        bool published=false;
        try {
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
                CopyTree(Input+"suite",Local+"suite");
                if(Directory.Exists(Input+"runtime")) CopyTree(Input+"runtime",Local+"runtime");
                var size=Screen.PrimaryScreen.Bounds;
                Write("ready",new { boot=Boot,session=Session,admin,integrity,offline=true,desktop="Default",
                    restricted=args.Length==1, width=size.Width,height=size.Height });
                published=true;
            }
            var plan=Json.Deserialize<Plan>(File.ReadAllText(Input+"plan.json"));
            foreach(string id in plan.ids) {
                WaitForGate(id,plan.step);
                if(!OnDefault() || !Offline()) throw new InvalidOperationException("Guest environment changed.");
                if(!Run(plan,id)) return 1;
            }
            return 0;
        } catch(Exception e) {
            Write("error",new {kind=e.GetType().Name,code=e.HResult,message=e.Message});
            return 4;
        } finally {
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
    static bool Run(Plan plan,string id) {
        // CreateNew before starting a process. Even a second guest entry cannot rerun this ID.
        Write(id+".accepted",new {id,boot=Boot,session=Session});
        string dir=Directory.CreateDirectory(Output+id).FullName;
        var env=new Dictionary<string,string>(StringComparer.OrdinalIgnoreCase);
        foreach(var item in plan.environment) env[item.Key]=item.Value.Replace(Input,Local).Replace("{output}",dir);
        env["RDP_TEST_OUTPUT"]=dir;
        env["RDP_TEST_JOB_ID"]=id;
        env["RDP_TEST_SESSION_ID"]=Session.ToString();
        env["SDL_AUDIODRIVER"]="dummy";
        env["PATH"]=Local+"runtime;"+Environment.GetEnvironmentVariable("PATH");
        var args=plan.arguments.Select(a=>a.Replace("{output}",dir)).ToArray();
        var clock=Stopwatch.StartNew();
        using(var test=RdpTest.JobProcess.Start(plan.executable.Replace(Input,Local),args,plan.cwd.Replace(Input,Local),env,dir+@"\stdout.txt",dir+@"\stderr.txt")) {
            int pid=test.RootProcessId, observations=0, foreground=0;
            var started=DateTime.UtcNow.ToString("o");
            Write(id+".started",new {id,pid,session=Session,started});
            bool timedOut=false;
            var changes=new List<object>();
            IntPtr previous=IntPtr.Zero;
            bool lastOwned=false;
            while(test.ActiveProcesses>0) {
                AnswerHost();
                int current;
                IntPtr window=GetForegroundWindow();
                GetWindowThreadProcessId(window,out current);
                if(plan.trace && changes.Count<96 && (observations==0 || lastOwned!=(current==pid) || (current==pid && window!=previous))) {
                    var kind=new StringBuilder(80);
                    GetClassName(window,kind,kind.Capacity);
                    changes.Add(new {ms=clock.ElapsedMilliseconds,own=current==pid,windowClass=kind.ToString()});
                    lastOwned=current==pid;
                    previous=window;
                }
                observations++;
                if(current==pid) foreground++;
                if(clock.Elapsed.TotalSeconds>plan.timeout) {
                    timedOut=true;
                    test.TerminateAndWait(124);
                    break;
                }
                Thread.Sleep(plan.trace?10:50);
            }
            int exitCode=timedOut?124:test.ExitCode;
            bool offline=Offline(), active=OnDefault();
            if(plan.trace) Write(id+".foreground",new {id,changes});
            Write(id+".result",new {id,pid,session=Session,started,finished=DateTime.UtcNow.ToString("o"),
                elapsedMs=clock.ElapsedMilliseconds,exitCode,observations,foreground,timedOut,active,offline});
            return exitCode==0 && active && offline;
        }
    }
}
