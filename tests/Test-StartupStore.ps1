#requires -Version 5.1
# A private shortcut folder, in-memory Run values and synthetic applications.
# No real login items are written or launched. The policy has a separate suite.
$ErrorActionPreference='Stop'
$source=Split-Path -Parent $PSScriptRoot
. "$source\AutoDesktop.ps1"
$parent=[IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
$leaf='rdp-startup-'+[guid]::NewGuid().ToString('N')
$lab=Join-Path $parent $leaf
$null=[IO.Directory]::CreateDirectory($lab)
$fixture=@'
using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Windows.Forms;
using RdpTest;
namespace RdpTest {
    class StartupWindow : Form { public StartupWindow(StartupStore s){} }
    static class StartupPolicy {
        public static string BlockReason(string name,string exe,string args) {
            return name=="Protected" || !File.Exists(exe) ? "protected" : null;
        }
    }
    class FakeSources : StartupSources {
        public string folder;
        public bool enabled=true;
        public Dictionary<string,string> values=new Dictionary<string,string>();
        public override string Folder { get {return folder;} }
        public override bool Approved(string source,string name) { return enabled; }
        public override Dictionary<string,string> Run() {return values;}
        public override void Inventory(List<StartupItem> rows) {rows.Add(StartupStore.Locked("driver","protected"));}
        public override void Change(string name,string expected,string command) {
            if (values[name]!=expected) throw new Exception("Stale value");
            values[name]=command;
        }
    }
}
class Checks {
    static void Need(bool ok,string message) {if (!ok) throw new Exception(message);}
    static void Reject(Action action) {
        try {action();} catch {return;}
        throw new Exception("Expected refusal");
    }
    [STAThread]
    static int Main() {
        try {
            var temp=AppDomain.CurrentDomain.BaseDirectory;
            string root=Directory.CreateDirectory(Path.Combine(temp,"tool")).FullName;
            string app=Path.Combine(temp,"Sample app.exe");
            File.WriteAllText(app,"sample");
            File.WriteAllText(Path.Combine(root,"StartupFilter.exe"),"fixture");
            var provider=new FakeSources{folder=Directory.CreateDirectory(Path.Combine(temp,"shortcuts")).FullName};
            string original="\""+app+"\" /startup";
            provider.values.Add("Example",original);
            provider.values.Add("Protected",original);
            provider.values.Add("Empty",null);
            var store=new StartupStore(root,provider);
            Func<string,StartupItem> pick=name=>store.List().Single(x=>x.Name==name);
            Need(!pick("Empty").CanFilter && !pick("driver").CanFilter && !pick("Protected").CanFilter,"Unprotected");
            Reject(()=>store.Apply(pick("driver")));
            Reject(()=>store.Apply(pick("Protected")));
            Reject(()=>store.MigratePicPick());
            var sample=pick("Example");
            Need(sample.CanFilter && !sample.Enabled,"Cannot select fixture");
            provider.enabled=false;
            Reject(()=>store.Apply(sample));
            provider.enabled=true;
            provider.values["Example"]=original+" -different";
            Reject(()=>store.Apply(sample));
            provider.values["Example"]=original;
            Console.WriteLine("PASS locked, disabled, unselected and externally edited entries cannot be applied");
            store.Apply(sample);
            var active=pick("Example");
            string managed=provider.values["Example"];
            Need(active.Enabled && active.CanRestore && !active.CanFilter && managed!=original,"Activation");
            Need(provider.values["Protected"]==original,"Unrelated change");
            var folder=Path.Combine(root,"startup");
            var saved=StartupRecord.Load(folder,active.RecordId,StartupRecord.User());
            Need(saved.Command==original && saved.Image==app && saved.Arguments=="/startup","Backup");
            Reject(()=>StartupRecord.Load(folder,active.RecordId,"different-account"));
            Reject(()=>StartupRecord.Load(folder,"../other",StartupRecord.User()));
            using (File.Open(Path.Combine(folder,active.RecordId+".json"),FileMode.Open,FileAccess.Read,FileShare.None))
                Need(StartupRecord.Load(folder,active.RecordId,StartupRecord.User()).Command==original,"Locked primary copy");
            provider.values["Example"]="external";
            Reject(()=>store.Restore(active));
            Need(provider.values["Example"]=="external","Overwrote unrelated change");
            provider.values["Example"]=managed;
            File.WriteAllText(Path.Combine(folder,active.RecordId+".json"),"invalid");
            string backup=Path.Combine(folder,active.RecordId+".backup.json");
            using (File.Open(backup,FileMode.Open,FileAccess.Read,FileShare.None))
                Need(pick("Example").Unresolved && !pick("Example").CanRestore,"Broken backup not detected");
            store.Restore(active);
            Need(provider.values["Example"]==original,"Cannot recover from backup");
            Console.WriteLine("PASS immutable original, exact Run restore, fallback copy and account checks");

            string path=Path.Combine(provider.folder,"Sample.lnk");
            dynamic shell=Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell",true));
            dynamic link=shell.CreateShortcut(path);
            link.TargetPath=app; link.Arguments="-minimized"; link.WorkingDirectory=temp.TrimEnd('\\');
            link.Description="restore this byte-for-byte";
            link.Save();
            byte[] before=File.ReadAllBytes(path);
            var shortcut=pick("Sample.lnk");
            Need(shortcut.CanFilter && shortcut.Entry.Directory==temp.TrimEnd('\\'),"Unsupported plain link: "+shortcut.Reason);
            store.Apply(shortcut);
            var wrapped=pick("Sample.lnk");
            Need(wrapped.Enabled && wrapped.CanRestore && wrapped.Entry.Arguments=="-minimized","Shortcut not managed");
            Need(shell.CreateShortcut(path).WorkingDirectory==temp.TrimEnd('\\'),"Working directory changed");
            byte[] valid=File.ReadAllBytes(path);
            File.WriteAllBytes(path,before);
            Reject(()=>store.Restore(wrapped));
            File.WriteAllBytes(path,valid);
            store.Restore(wrapped);
            Need(before.SequenceEqual(File.ReadAllBytes(path)),"Shortcut not fully restored");
            store.Apply(pick("Sample.lnk"));
            store.Restore(pick("Sample.lnk"));
            Need(before.SequenceEqual(File.ReadAllBytes(path)),"Second restore");
            dynamic plain=shell.CreateShortcut(path);
            plain.WorkingDirectory="";
            plain.Save();
            store.Apply(pick("Sample.lnk"));
            Need(String.IsNullOrEmpty(shell.CreateShortcut(path).WorkingDirectory),"Inherited directory overridden");
            store.Restore(pick("Sample.lnk"));
            before[21]|=0x20;
            File.WriteAllBytes(path,before);
            Need(!pick("Sample.lnk").CanFilter,"Elevated link accepted");
            Console.WriteLine("PASS link arguments, working directory, external edits, exact repeated restore and run-as protection");
            return 0;
        } catch (Exception e) {Console.Error.WriteLine(e);return 1;}
    }
}
'@
try {
    $shared=[IO.File]::ReadAllText("$source\StartupFilter.cs")
    $store=[IO.File]::ReadAllText("$source\StartupStore.cs").Replace('static int Main(','static int Unused(')
    New-RdpFrameworkImage "$lab\Test.exe" @(("#define STARTUP_MANAGER"+[Environment]::NewLine+$shared),$store,$fixture) -Target exe -ComBinding
    & "$lab\Test.exe"
    if($LASTEXITCODE){throw 'Startup store tests failed.'}
} finally {
    if ([IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($lab)) -ieq $parent -and
        [IO.Path]::GetFileName($lab) -ceq $leaf -and !((Get-Item -LiteralPath $lab -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        [IO.Directory]::Delete($lab,$true)
    }
}
