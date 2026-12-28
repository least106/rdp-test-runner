#requires -Version 5.1
# A private shortcut folder, in-memory Run values and synthetic applications.
# No real login items are written or launched. The policy has a separate suite.
$ErrorActionPreference='Stop'
$source=& "$PSScriptRoot\..\Get-TestRunner.ps1"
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
        public int swaps;
        public Action<string,string> beforeSwap;
        public Action afterSwap, onState;
        public Dictionary<string,string> values=new Dictionary<string,string>();
        public override string Folder { get {return folder;} }
        public override StartupState State(string source,string name) {
            if (onState!=null) onState();
            return state;
        }
        public override void ReplaceShortcut(string temp,string path) {
            swaps++;
            if (beforeSwap!=null) beforeSwap(temp,path);
            base.ReplaceShortcut(temp,path);
            if (afterSwap!=null) afterSwap();
        }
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
    static IOException Win32(int code) {return new IOException("simulated",unchecked((int)0x80070000)|code);}
    static IOException ExpectIO(Action action,int code) {
        try {action();} catch(IOException e) {
            Need((e.GetBaseException().HResult&0xffff)==code,"Lost the original error");
            return e;
        }
        throw new Exception("Expected a shortcut IO failure");
    }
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
            Action clean=()=>Need(Directory.GetFiles(provider.folder).SequenceEqual(new[]{path}),"Unexpected temporary startup item");
            string stage=null;
            int busy=0;
            provider.beforeSwap=delegate(string candidate,string destination) {
                if (stage==null) stage=candidate;
                Need(stage==candidate && Path.GetDirectoryName(candidate)==provider.folder && Path.GetExtension(candidate)==".tmp" &&
                    destination==path && Directory.GetFiles(provider.folder,"*.lnk").Length==1,"Unsafe staging");
                if (provider.swaps==1) throw Win32(1175);
                if (provider.swaps==2) {
                    // Real Windows sharing conflict, independent of the simulated 1175.
                    using (File.Open(path,FileMode.Open,FileAccess.Read,FileShare.Read)) {
                        try {File.Replace(candidate,path,null);}
                        catch(IOException e) {busy=e.HResult&0xffff;throw;}
                        throw new Exception("Replace bypassed sharing protection");
                    }
                }
                if (provider.swaps==3) throw Win32(33);
            };
            store.Apply(shortcut);
            provider.beforeSwap=null;
            Need(provider.swaps>=4 && (busy==32 || busy==1175),"Sharing conflict not retried");
            clean();
            var wrapped=pick("Sample.lnk");
            Need(wrapped.Enabled && wrapped.CanRestore && wrapped.Entry.Arguments=="-minimized","Shortcut not managed");
            Need(shell.CreateShortcut(path).WorkingDirectory==temp.TrimEnd('\\'),"Working directory changed");
            byte[] valid=File.ReadAllBytes(path);
            provider.swaps=0;
            provider.beforeSwap=delegate {throw Win32(1175);};
            var failure=ExpectIO(()=>store.Restore(wrapped),1175);
            Need(provider.swaps==6 && failure.Message.Contains("1175") && failure.Message.Contains("6") &&
                File.ReadAllBytes(path).SequenceEqual(valid),"Missing retry limit or diagnostic");
            clean();
            provider.swaps=0;
            provider.beforeSwap=delegate {throw Win32(1176);};
            ExpectIO(()=>store.Restore(wrapped),1176);
            Need(provider.swaps==1 && File.ReadAllBytes(path).SequenceEqual(valid),"Retried an ambiguous replacement");
            clean();
            provider.beforeSwap=null;
            Console.WriteLine("PASS shortcut replacement retries only known transient conflicts, keeps the original and reports exhaustion");
            File.WriteAllBytes(path,before);
            Reject(()=>store.Restore(wrapped));
            File.WriteAllBytes(path,valid);
            FileStream held=null;
            provider.swaps=0;
            provider.afterSwap=delegate {held=File.Open(path,FileMode.Open,FileAccess.Read,FileShare.None);};
            try {
                ExpectIO(()=>store.Restore(wrapped),32);
                Need(provider.swaps==1,"Read-back conflict replayed a committed restore");
            } finally {if (held!=null) held.Dispose();provider.afterSwap=null;}
            Need(before.SequenceEqual(File.ReadAllBytes(path)),"Shortcut not fully restored");
            clean();
            Console.WriteLine("PASS post-commit verification failure never rewrites the restored shortcut");

            provider.swaps=0;
            provider.beforeSwap=delegate {
                provider.onState=delegate {provider.onState=null;File.WriteAllBytes(path,valid);};
                throw Win32(1175);
            };
            Reject(()=>store.Apply(shortcut));
            Need(provider.swaps==1 && provider.onState==null && File.ReadAllBytes(path).SequenceEqual(valid),"Overwrote an external edit");
            clean();
            File.WriteAllBytes(path,before);
            provider.swaps=0;
            provider.beforeSwap=delegate {provider.state=StartupState.Disabled;throw Win32(1175);};
            Reject(()=>store.Apply(shortcut));
            Need(provider.swaps==1 && File.ReadAllBytes(path).SequenceEqual(before),"Disabled entry changed on retry");
            provider.state=StartupState.Allowed;
            clean();
            provider.swaps=0;
            provider.beforeSwap=delegate(string candidate,string destination) {
                stage=candidate;
                File.WriteAllText(stage,"external");
                throw Win32(1175);
            };
            Reject(()=>store.Apply(shortcut));
            Need(provider.swaps==1 && File.ReadAllBytes(path).SequenceEqual(before) && File.ReadAllText(stage)=="external",
                "Published or removed another writer's temporary file");
            File.Delete(stage);
            clean();
            provider.swaps=0;
            held=null;
            provider.beforeSwap=delegate(string candidate,string destination) {
                stage=candidate;
                held=File.Open(stage,FileMode.Open,FileAccess.Read,FileShare.None);
                throw Win32(1176);
            };
            try {
                store.Apply(shortcut);
                throw new Exception("Expected a failed replacement");
            } catch(IOException error) {
                var details=error.InnerException as AggregateException;
                Need(details!=null && details.InnerExceptions.Count==2 &&
                    (details.InnerExceptions[0].HResult&0xffff)==1176 && (details.InnerExceptions[1].HResult&0xffff)==32 &&
                    error.Message.Contains(Path.GetFileName(stage)) && provider.swaps==1,"Cleanup masked the original failure");
            } finally {if (held!=null) held.Dispose();}
            Need(File.Exists(stage) && File.ReadAllBytes(path).SequenceEqual(before),"Removed an unverified temporary file");
            File.Delete(stage);
            clean();
            provider.beforeSwap=null;
            string oldFolder=provider.folder;
            provider.folder=Directory.CreateDirectory(Path.Combine(temp,"other")).FullName;
            var other=Path.Combine(provider.folder,"Sample.lnk");
            File.Copy(path,other);
            Reject(()=>store.Apply(shortcut));
            Need(before.SequenceEqual(File.ReadAllBytes(other)),"Applied selection to a new startup folder");
            provider.folder=oldFolder;
            Console.WriteLine("PASS external edits, disabled state, temporary substitution and redirected startup folder halt replacement");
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
