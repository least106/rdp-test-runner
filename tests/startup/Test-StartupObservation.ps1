#requires -Version 5.1
# No real process enumeration, startup configuration, host or user interface.
$ErrorActionPreference='Stop'
$source=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$source\AutoDesktop.ps1"
$parent=[IO.Path]::GetTempPath().TrimEnd('\')
$leaf='rdp-observation-'+[guid]::NewGuid().ToString('N')
$lab=Join-Path $parent $leaf
$null=[IO.Directory]::CreateDirectory($lab)
try {
    $fixture=@'
using System;
using System.Collections.Generic;
using System.IO;
using System.Globalization;
using System.Threading;

namespace RdpTest {
    class StartupItem {
        public string Path,Activity,Memory,RecordId;
        public bool Enabled,Legacy;
        public StartupItem(string path) { Path=path; Legacy=false; }
    }
    static class StartupStore {
        public static string Text(string zh,string en) { return en; }
    }
    class Tests {
        const string Stable=@"C:\apps\stable.exe",Once=@"C:\apps\once.exe";
        static void Check(bool value,string msg) {
            if (!value) throw new Exception(msg);
        }
        static string Owner(int session,long login,string state) {
            return "{\"session\":"+session+",\"logonFileTime\":"+login+",\"state\":\""+state+"\"}";
        }
        static int Main() {
            try {
                Thread.CurrentThread.CurrentCulture=CultureInfo.InvariantCulture;
                string root=AppDomain.CurrentDomain.BaseDirectory;
                string dir=Path.Combine(root,"state","desktops");
                Directory.CreateDirectory(dir);
                Directory.CreateDirectory(Path.Combine(root,"startup"));
                string file=Path.Combine(dir,"startup.json");
                string host=Path.Combine(dir,"host-1.json");
                string id=new string('e',64);
                long logon=DateTime.UtcNow.AddMinutes(-3).ToFileTimeUtc();
                var items=new List<StartupItem>{new StartupItem(Stable.ToUpperInvariant()),new StartupItem(Once),
                    new StartupItem(@"D:\other\once.exe"),new StartupItem(@"C:\apps\protected.exe"),
                    new StartupItem(@"C:\apps\excluded.exe"){Enabled=true,RecordId=id},new StartupItem("")};
                const long MB=1048576;
                Func<string> load=()=>StartupObservation.Describe(root,items);
                Check(load().Contains("No sample"),"Missing history");
                var unsafeTarget=new StartupObservation(1,1,logon);
                unsafeTarget.Poll(Path.Combine(root,"state"),()=>true);
                var observed=new StartupObservation(1,7,logon);
                observed.Poll(Path.Combine(root,"state"),()=>false);
                Check(!File.Exists(file),"Source or unowned session was sampled");
                Console.WriteLine("PASS owner and source checks");
                var data=new StartupObservation(1,7,logon);
                File.WriteAllText(host,Owner(7,logon,"ready"));
                for (int index=0;index<=12;index++) {
                    var sample=new Dictionary<string,long>{{Stable,(20-index)*MB},{"name:protected.exe",17*MB}};
                    if(index==1 || index==2) sample.Add(Once,index*12*MB);
                    data.Record(index*1000,sample);
                }
                data.Save(Path.Combine(root,"state"));
                Check(!File.ReadAllText(file).Contains("stable") && !File.ReadAllText(file).Contains("apps"),"Raw name or path recorded");
                Check(load().Contains("In use at sample"),"Missing timestamp context");
                Check(items[0].Activity.Contains("Sustained") && items[0].Activity.Contains("~12 s") &&
                    items[0].Memory=="8.0 MiB","Wrong last sample or duration");
                Check(items[1].Activity=="Brief run" && items[1].Memory=="Peak 24.0 MiB","Brief run not preserved");
                Check(items[2].Activity=="Not seen","Same filename conflated");
                Check(items[3].Activity.StartsWith("Same name") && items[3].Activity.Contains("Sustained"),
                    "Unconfirmed name presented as exact or lost activity");
                Check(items[4].Activity=="Not seen" && items[5].Activity=="Unavailable","Missing image or report");
                Console.WriteLine("PASS sustained, brief, peak, ambiguous name and absent process");
                string receipt=Path.Combine(root,"startup",id+".skip.json");
                File.WriteAllText(receipt,Owner(7,logon-1,""));
                load();
                Check(items[4].Activity=="Not seen","Stale skip accepted");
                File.WriteAllText(receipt,Owner(7,logon,""));
                File.WriteAllText(host,Owner(7,logon,"released"));
                Check(load().Contains("Signed out") && items[4].Activity=="Skipped","Historical skip missing");
                data.Record(13000,new Dictionary<string,long>{{items[4].Path,MB}});
                data.Save(Path.Combine(root,"state"));
                load();
                Check(items[4].Activity=="Running" && items[0].Activity=="Exited","A later launch was hidden");
                File.WriteAllText(host,Owner(7,logon+1,"ready"));
                Check(load().Contains("Login changed") && !items[4].Memory.Contains("MiB"),"Session number reused");
                File.WriteAllText(host,Owner(7,logon,"releasePending"));
                Check(load().Contains("pending"),"Pending logoff misreported");
                File.WriteAllText(file,"{bad");
                Check(load().Contains("No sample"),"Corrupt sample accepted");
                Console.WriteLine("PASS receipt, retired/reused login, later run and corrupt snapshot");
                var baseline=new StartupObservation.OriginFrame();
                baseline.Add(Stable,101,logon);
                baseline.Add(Stable,102,logon);
                baseline.Add(Once,201,logon);
                baseline.Add(@"C:\private\blocked.exe",301,logon);
                baseline.Add(@"C:\private\old.exe",401,logon);
                var changed=new StartupObservation.OriginFrame();
                changed.Add(Stable.ToUpperInvariant(),102,logon);
                changed.Add(Stable,103,baseline.started+5);
                changed.Add(Once,201,baseline.started+6);
                changed.Add(@"D:\other\old.exe",501,baseline.started+7);
                changed.unknown.Add(301);
                string owner=new string('a',32);
                var watch=new StartupObservation(1,7,logon,baseline,owner);
                watch.Compare(changed,390);
                watch.Compare(changed,2600);
                var report=watch.loginImpact;
                Check(report.comparisons==2 && report.changes.Count==3 && report.unreadable==1,"Duplicates, helper churn or inaccessible PID");
                Check(report.changes.Exists(c=>c.kind=="replaced" && c.nameKey==StartupObservation.Key("once.exe") && c.observedMs==390),
                    "PID reused with new start time missed");
                Check(report.changes.Exists(c=>c.kind=="started" && c.nameKey==StartupObservation.Key("old.exe")) &&
                    report.changes.Exists(c=>c.kind=="exited" && c.nameKey==StartupObservation.Key("old.exe")),"Mixed different paths");
                Console.WriteLine("PASS login deltas distinguish PID reuse, helper churn, unreadable origins and same-name paths");
                watch.Compare(changed,45100);
                watch.Compare(changed,46000);
                Check(report.finished && report.comparisons==3,"Observation did not stop");
                watch.Record(45100,new Dictionary<string,long>{{Stable,MB}});
                watch.Save(Path.Combine(root,"state"));
                string raw=File.ReadAllText(file);
                Check(!raw.Contains(owner) && !raw.Contains("once.exe") && !raw.Contains("private") && !raw.Contains(".exe") &&
                    !raw.Contains(baseline.started.ToString()) && raw.Contains("replaced"),"Raw baseline in receipt");
                File.WriteAllText(host,Owner(7,logon,"released"));
                Check(load().Contains("Signed out"),"Existing startup diagnostics broken");
                Console.WriteLine("PASS bounded work-session comparisons, hashed changes and compatible startup report");
                return 0;
            } catch(Exception ex) { Console.Error.WriteLine(ex);return 1; }
        }
    }
}
'@
    $model="#define STARTUP_MANAGER"+[Environment]::NewLine+[IO.File]::ReadAllText("$source\StartupFilter.cs")
    $monitor="#define OBSERVER_TEST"+[Environment]::NewLine+[IO.File]::ReadAllText("$source\StartupObservation.cs")
    New-RdpFrameworkImage "$lab\Observation.exe" @($model,$monitor,$fixture) -Target exe
    & "$lab\Observation.exe"
    if($LASTEXITCODE){throw 'Startup observation tests failed.'}
} finally {
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($lab)) -ieq $parent -and
        [IO.Path]::GetFileName($lab) -ceq $leaf -and !((Get-Item -LiteralPath $lab -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        [IO.Directory]::Delete($lab,$true)
    }
}
