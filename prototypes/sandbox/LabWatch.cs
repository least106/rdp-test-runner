using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Threading.Tasks;

// Per-run witness. It never reads guest output, authorizes dispatch or stops a process.
internal static class LabWatch {
    [DllImport("kernel32")] static extern IntPtr OpenProcess(uint rights,bool inherit,uint pid);
    [DllImport("kernel32")] static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32")] static extern bool GetProcessTimes(IntPtr process,out long created,out long exit,out long kernel,out long user);
    [DllImport("kernel32")] static extern bool ProcessIdToSessionId(uint pid,out uint session);
    [DllImport("kernel32",CharSet=CharSet.Unicode)]
    static extern bool QueryFullProcessImageName(IntPtr process,uint flags,StringBuilder path,ref uint length);
    [DllImport("kernel32")] static extern uint WaitForSingleObject(IntPtr handle,uint ms);

    static readonly string Shell=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
        @"PowerShell\7\pwsh.exe");
    static bool Same(string a,string b) { return String.Equals(a,b,StringComparison.OrdinalIgnoreCase); }
    static bool ExpectedFiles(string root,string script,string id) {
        var repo=new DirectoryInfo(root).Parent.Parent.Parent.FullName;
        var entry=Path.Combine(repo,@"prototypes\sandbox\Invoke-SandboxLab.ps1");
        if (!Same(root,Path.Combine(repo,@".deps\sandbox040",id))) return false;
        if (!Same(script,entry) || !Same(Assembly.GetExecutingAssembly().Location,Path.Combine(root,"LabWatch.exe")))
            return false;
        foreach (string file in new[]{entry,Assembly.GetExecutingAssembly().Location}) {
            for (string path=file; ; path=Path.GetDirectoryName(path)) {
                if ((File.GetAttributes(path)&FileAttributes.ReparsePoint)!=0) return false;
                if (Same(path,repo)) break;
            }
        }
        return true;
    }
    static int Recover(string root,string script,string id) {
        var info=new ProcessStartInfo(Shell,"-NoProfile -NonInteractive -File \""+script+"\" -Recover -LabId "+id) {
            WorkingDirectory=Path.GetDirectoryName(script), UseShellExecute=false, CreateNoWindow=true,
            RedirectStandardOutput=true, RedirectStandardError=true
        };
        using(var output=File.Open(Path.Combine(root,"watch.out"),FileMode.CreateNew,FileAccess.Write,FileShare.Read))
        using(var error=File.Open(Path.Combine(root,"watch.err"),FileMode.CreateNew,FileAccess.Write,FileShare.Read))
        using(var child=Process.Start(info)) {
            var stdout=child.StandardOutput.BaseStream.CopyToAsync(output);
            var stderr=child.StandardError.BaseStream.CopyToAsync(error);
            child.WaitForExit();
            Task.WaitAll(stdout,stderr);
            return child.ExitCode;
        }
    }
    static int Main(string[] args) {
        try {
            uint pid;
            long creation;
            Guid lab;
            if (args.Length!=4 || !UInt32.TryParse(args[0],NumberStyles.None,CultureInfo.InvariantCulture,out pid) ||
                pid==0 || !Int64.TryParse(args[1],NumberStyles.None,CultureInfo.InvariantCulture,out creation) ||
                creation<=0 || !Guid.TryParseExact(args[3],"N",out lab) || lab==Guid.Empty ||
                lab.ToString("N")!=args[3]) return 2;
            string root=Path.GetDirectoryName(Assembly.GetExecutingAssembly().Location), script=args[2], id=args[3];
            if (!ExpectedFiles(root,script,id)) return 2;
            using(var user=WindowsIdentity.GetCurrent())
                if (user.IsSystem || new WindowsPrincipal(user).IsInRole(WindowsBuiltInRole.Administrator)) return 2;

            // SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION. Pin before checking identity.
            IntPtr owner=OpenProcess(0x101000,false,pid);
            if (owner==IntPtr.Zero) return 3;
            try {
                uint session;
                long created,exit,kernel,time;
                var path=new StringBuilder(32768);
                uint size=(uint)path.Capacity;
                using(var self=Process.GetCurrentProcess()) {
                    if (!ProcessIdToSessionId(pid,out session) || session==0 || session!=self.SessionId ||
                        !GetProcessTimes(owner,out created,out exit,out kernel,out time) || created!=creation ||
                        !QueryFullProcessImageName(owner,0,path,ref size) || !Same(path.ToString(),Shell) ||
                        WaitForSingleObject(owner,0)!=258) return 3;
                    using(var ready=new FileStream(Path.Combine(root,"watch.ready"),FileMode.CreateNew,FileAccess.Write))
                    using(var writer=new StreamWriter(ready,Encoding.ASCII))
                        writer.WriteLine(self.Id.ToString(CultureInfo.InvariantCulture));
                }
                string result=Path.Combine(root,"result.json");
                var clock=Stopwatch.StartNew();
                while (clock.Elapsed.TotalMinutes<12) {
                    if (File.Exists(result)) return 0;
                    uint state=WaitForSingleObject(owner,1000);
                    if (state==258) continue;
                    if (state!=0) return 3;
                    if (!ExpectedFiles(root,script,id)) return 2;
                    return File.Exists(result) ? 0 : Recover(root,script,id);
                }
                return 4;
            } finally { CloseHandle(owner); }
        } catch (Exception) { return 5; }
    }
}
