#requires -Version 5.1
# Real WinForms, fake in-memory entries, only on an isolated non-input desktop.
# No login, registry, shortcut, input injection or real startup program.
$ErrorActionPreference='Stop'
$source=Split-Path -Parent $PSScriptRoot
. "$source\AutoDesktop.ps1"
Initialize-RdpHost
$mock=@'
using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Reflection;
using System.Threading;
using System.Windows.Forms;
namespace RdpTest {
    sealed class StartupItem {
        public string Id, Name, Source, Path, Reason;
        public bool Enabled, CanFilter, CanRestore;
    }
    sealed class StartupStore {
        public readonly List<string> Actions=new List<string>();
        public List<StartupItem> List() {
            return new List<StartupItem> {
                new StartupItem {Id="a", Name="Photo", Source="Run", Path="Photo.exe", Enabled=true, CanRestore=true},
                new StartupItem {Id="b", Name="Memo", Source="Startup", Path="Memo.exe", CanFilter=true},
                new StartupItem {Id="c", Name="Service", Source="Protected", Path="Service.exe", Reason="System component"}
            };
        }
        public void Apply(StartupItem x) { Actions.Add("skip "+x.Id); }
        public void Restore(StartupItem x) { Actions.Add("restore "+x.Id); }
    }
    static class TestWindow {
        const BindingFlags Private=BindingFlags.NonPublic|BindingFlags.Instance;
        static T Field<T>(StartupWindow window,string name) {
            return (T)typeof(StartupWindow).GetField(name,Private).GetValue(window);
        }
        static void Toggle(StartupWindow window, DataGridViewRow row) {
            typeof(StartupWindow).GetMethod("Toggle",Private).Invoke(window,new object[]{row});
        }
        static void Require(bool ok, string why) { if (!ok) throw new Exception(why); }
        static void WaitForList(StartupWindow window) {
            var timeout=DateTime.UtcNow.AddSeconds(6);
            do {
                Application.DoEvents();
                if (!Field<bool>(window,"busy")) return;
                Thread.Sleep(10);
            } while (DateTime.UtcNow<timeout);
            throw new TimeoutException("Startup list did not load.");
        }
        static void Review(StartupWindow window, Button command, DialogResult result, string expected) {
            // Only the review form owned by this synthetic fixture may be answered.
            bool seen=false;
            using (var timer=new System.Windows.Forms.Timer {Interval=60}) {
                timer.Tick+=delegate {
                    var dialog=window.OwnedForms.SingleOrDefault(f=>f.Modal);
                    if (dialog==null) return;
                    timer.Stop();
                    var preview=dialog.Controls.OfType<TableLayoutPanel>().Single().Controls.OfType<TextBox>().Single();
                    seen=preview.ReadOnly && preview.Text.Contains(expected) && !preview.Text.Contains("Service.exe");
                    dialog.DialogResult=seen ? result : DialogResult.Cancel;
                };
                timer.Start();
                command.PerformClick();
            }
            Require(seen,"Missing or incorrect change preview.");
            WaitForList(window);
        }
        static void Exercise(string locale) {
            Thread.CurrentThread.CurrentUICulture=CultureInfo.GetCultureInfo(locale);
            var store=new StartupStore();
            using (var window=new StartupWindow(store)) {
                window.Show();
                WaitForList(window);
                var grid=Field<DataGridView>(window,"grid");
                var save=Field<Button>(window,"save");
                var restore=Field<Button>(window,"restore");
                var search=Field<TextBox>(window,"search");
                var view=Field<ComboBox>(window,"scope");
                Require(grid.Rows.Count==3 && !save.Enabled && view.SelectedIndex==0, "Initial state.");
                Require(grid.Rows[2].Cells[3].Value.ToString().Contains("System component"),"Missing protection reason.");
                window.Size=window.MinimumSize;
                Application.DoEvents();
                Require(grid.ClientSize.Height>0 && save.Visible,"Minimum layout.");
                grid.Rows[0].Selected=true;
                Require(restore.Enabled,"Highlight should enable restore.");
                Toggle(window,grid.Rows[2]);
                Require(!save.Enabled,"Protected item changed.");
                Toggle(window,grid.Rows[1]);
                Require(save.Enabled && !restore.Enabled,"Unsaved changes mixed with restore.");
                search.Text="photo";
                Require(grid.Rows.Count==1 && save.Enabled,"Search lost hidden edits.");
                search.Text="";
                view.SelectedIndex=3;
                Require(grid.Rows.Count==1 && save.Enabled,"Protected view.");
                Review(window,save,DialogResult.Cancel,"Memo.exe");
                Require(store.Actions.Count==0 && save.Enabled,"Cancel changed the store or discarded edits.");
                Review(window,save,DialogResult.OK,"Memo.exe");
                Require(store.Actions.SequenceEqual(new[]{"skip b"}),"Wrong save selection.");
                view.SelectedIndex=0;
                grid.Rows[0].Selected=true;
                Review(window,restore,DialogResult.OK,"Photo.exe");
                Require(store.Actions.SequenceEqual(new[]{"skip b","restore a"}),"Wrong restore selection.");
                window.Close();
            }
        }
        [STAThread]
        static void Main(string[] args) {
            if (args.Length!=2 || args[0]!="--check") return;
            try {
                PrivateViewer.Check(args[1]);
                Application.EnableVisualStyles();
                Application.SetUnhandledExceptionMode(UnhandledExceptionMode.ThrowException);
                Exercise("zh-CN");
                Exercise("en-US");
                File.WriteAllText("status","ok");
            } catch(Exception e) { File.WriteAllText("status",e.ToString()); }
        }
    }
}
'@
$dir=Join-Path ([IO.Path]::GetTempPath()) ('rdp-manager-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($dir)
$viewer=$null
try {
    $ui=[IO.File]::ReadAllText("$source\StartupManager.cs")
    $api=[IO.File]::ReadAllText("$source\DesktopHost.cs")
    New-RdpFrameworkImage "$dir\RdpDesktop.exe" @($mock,$ui,$api)
    $viewer=[RdpTest.PrivateViewer]::new($dir,[guid]::NewGuid().ToString('N'),$true)
    $limit=[datetime]::UtcNow.AddSeconds(20)
    while (!$viewer.Exited -and [datetime]::UtcNow -lt $limit) { Start-Sleep -Milliseconds 80 }
    if (!$viewer.Exited) { throw 'UI fixture timed out.' }
    $status=[IO.File]::ReadAllText("$dir\status")
    if ($status -cne 'ok') { throw $status }
    'PASS isolated manager UI, both languages, protected rows, filters, confirmation and restore selection'
} finally {
    $finished=!$viewer -or $viewer.Exited
    if ($viewer) { $viewer.Dispose() }
    if ($finished) {
        [IO.File]::Delete("$dir\status")
        [IO.File]::Delete("$dir\RdpDesktop.exe")
        [IO.Directory]::Delete($dir,$false)
    }
}
