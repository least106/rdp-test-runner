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
    static class StartupObservation {
        public static string Describe(string root,List<StartupItem> rows) {return "";}
    }
    static class StartupPolicy {
        public static readonly System.Text.RegularExpressions.Regex CommandHost=new System.Text.RegularExpressions.Regex(@"^cmd\.exe$");
        public static string Category(string identity) {return identity.Contains("driver") ? "hardware" : null;}
        public static string BlockReason(string name,string exe,string args) {
            return name=="Protected" || !File.Exists(exe) ? "protected" : null;
        }
    }
    class FakeSources : StartupSources {
        public string folder;
        public StartupState state=StartupState.Allowed;
        public Dictionary<string,string> values=new Dictionary<string,string>();
        public override string Folder { get {return folder;} }
        public override StartupState State(string source,string name) { return state; }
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
            var disabled=new byte[12]; disabled[0]=3;
            Need(StartupSources.Decode(disabled)==StartupState.Disabled && StartupSources.Decode(null)==StartupState.Allowed,"Approval flags");
            disabled[0]=2;
            Need(StartupSources.Decode(disabled)==StartupState.Allowed,"Approval");
            disabled[0]=7;
            foreach (object raw in new object[]{"3",disabled,new byte[1],new byte[]{3,0,0,0}})
                Need(StartupSources.Decode(raw)==StartupState.Unknown,"Unknown state hidden");
            var machine=StartupStore.Locked("driver","Machine Run",app,StartupState.Disabled);
            Need(machine.Disabled && !machine.CanFilter && machine.Path==app && machine.Reason.Contains("hardware"),"Machine state");
            provider.values["Unquoted"]=app+" /onboot";
            provider.state=StartupState.Disabled;
            Reject(()=>store.Apply(sample));
            var off=pick("Unquoted");
            Need(off.Disabled && !off.CanFilter && off.Path==app && off.Reason==pick("Example").Reason,"Disabled priority");
            provider.state=StartupState.Unknown;
            Need(!pick("Example").Disabled && !pick("Example").CanFilter,"Policy state must stay visible");
            Reject(()=>store.Apply(sample));
            provider.state=StartupState.Allowed;
            Need(!pick("Unquoted").CanFilter && !pick("Unquoted").Disabled,"Guessed path admitted");
            Reject(()=>store.Apply(pick("Unquoted")));
            File.WriteAllText(Path.Combine(temp,"Sample.exe"),"competing image");
            Need(pick("Unquoted").Path=="","Ambiguous path associated");
            var host=Path.Combine(temp,"cmd.exe");
            File.WriteAllText(host,"shell");
            Need(StartupStore.ReadOnlyImage("\""+host+"\" /c \""+app+"\"")=="" &&
                 StartupStore.ReadOnlyImage(@"relative.exe")=="" &&
                 StartupStore.ReadOnlyImage(@"\\remote\share\tool.exe")=="","Indirect association");
            Console.WriteLine("PASS disabled and unknown approvals, read-only paths and ambiguous targets");
            provider.values["Example"]=original+" -different";
            Reject(()=>store.Apply(sample));
            provider.values["Example"]=original;
            Console.WriteLine("PASS locked, disabled, unselected and externally edited entries cannot be applied");
            store.Apply(sample);
            var active=pick("Example");
            string managed=provider.values["Example"];
            Need(active.Enabled && active.CanRestore && !active.CanFilter && managed!=original,"Activation");
            provider.state=StartupState.Disabled;
            Need(pick("Example").Disabled && pick("Example").CanRestore,"Disabled filter lost restore path");
            provider.state=StartupState.Allowed;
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
            Need(StartupStore.ReadOnlyShortcut(path)==app,"Plain shortcut path");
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
            Need(StartupStore.ReadOnlyShortcut(path)=="","Complex shortcut matched");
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
