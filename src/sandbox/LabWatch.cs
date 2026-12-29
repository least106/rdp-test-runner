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
    // The compatibility launcher forwards to this script. Never recover
    // through a second launcher or a similarly named experimental copy.
    static bool CheckoutEntry(string entry) {
        if (!entry.EndsWith(@"\src\sandbox\Invoke-SandboxLab.ps1",StringComparison.OrdinalIgnoreCase)) return false;
        var src=Path.GetDirectoryName(Path.GetDirectoryName(entry));
        return File.Exists(Path.Combine(src,@"queue\SandboxPump.ps1")) &&
               File.Exists(Path.Combine(src,@"core\Common.ps1"));
    }
    static bool ExpectedFiles(string root,string script,string id) {
        var install=new DirectoryInfo(root).Parent.Parent.Parent.FullName;
        if (!Same(root,Path.Combine(install,@"state\background",id))) return false;
        var entry=Path.GetFullPath(script);
        if (!Same(entry,script) || !File.Exists(Path.Combine(install,"runner.json"))) return false;
        if (!Same(entry,Path.Combine(install,"Invoke-SandboxLab.ps1")) &&
            !(Same(install,Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),"RdpTestRunner")) &&
              CheckoutEntry(entry))) return false;
        if (!Same(Assembly.GetExecutingAssembly().Location,Path.Combine(root,"LabWatch.exe")))
            return false;
        foreach (string file in new[]{entry,Assembly.GetExecutingAssembly().Location}) {
            for (string path=file; path!=null; path=Path.GetDirectoryName(path)) {
                if ((File.GetAttributes(path)&FileAttributes.ReparsePoint)!=0) return false;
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
    // A lab result is not a queue handoff. If the pump dies between writing
    // result.json and archiving its ticket, recovery must still wake that ID.
    static bool Settled(string root,string id,bool queued) {
        if (!queued) return File.Exists(Path.Combine(root,"result.json"));
        try {
            var marker=new FileInfo(Path.Combine(root,"handoff.done"));
            return marker.Exists && marker.Length==32 && (marker.Attributes&FileAttributes.ReparsePoint)==0 &&
                File.ReadAllText(marker.FullName,Encoding.ASCII)==id;
        } catch (IOException) { return false; }
          catch (UnauthorizedAccessException) { return false; }
    }
    static int Main(string[] args) {
        try {
            uint pid;
            long creation;
            Guid lab;
            if (args.Length!=5 || (args[4]!="queue" && args[4]!="lab") ||
                !UInt32.TryParse(args[0],NumberStyles.None,CultureInfo.InvariantCulture,out pid) ||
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
                bool queued=args[4]=="queue";
                var clock=Stopwatch.StartNew();
                while (clock.Elapsed.TotalMinutes<12) {
                    if (Settled(root,id,queued)) return 0;
                    uint state=WaitForSingleObject(owner,1000);
                    if (state==258) continue;
                    if (state!=0) return 3;
                    if (!ExpectedFiles(root,script,id)) return 2;
                    return Settled(root,id,queued) ? 0 : Recover(root,script,id);
                }
                return 4;
            } finally { CloseHandle(owner); }
        } catch (Exception) { return 5; }
    }
}
