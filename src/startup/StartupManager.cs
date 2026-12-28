using System;
using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Linq;
using System.Threading;
using System.Windows.Forms;
using System.Windows.Forms.VisualStyles;

namespace RdpTest {
    // Only this interactive window collects a selection. Filtering at logon has no UI.
    sealed class StartupWindow : Form {
        readonly StartupStore store;
        readonly DataGridView grid = new DataGridView();
        readonly ComboBox scope = new ComboBox();
        readonly TextBox search = new TextBox();
        readonly CheckBox showDisabled = new CheckBox();
        readonly Label observation = Caption("");
        readonly TextBox path = new TextBox();
        readonly Label summary = new Label();
        readonly Button refresh, save, restore, restoreAll;
        readonly Color accent = SystemInformation.HighContrast ? SystemColors.Highlight : Color.FromArgb(0,102,110);
        readonly Color muted = SystemInformation.HighContrast ? SystemColors.WindowText : Color.FromArgb(77,94,110);
        List<StartupItem> items = new List<StartupItem>();
        // Keep edits separate from the immutable snapshot passed back for revalidation.
        readonly HashSet<StartupItem> edits = new HashSet<StartupItem>();
        bool busy;

        static string T(string zh, string en) {
            return CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh" ? zh : en;
        }
        static Label Caption(string text) {
            return new Label { Text=text, AutoSize=true, Anchor=AnchorStyles.Left, Margin=new Padding(0,4,8,4) };
        }
        static Button Command(string text) {
            return new Button { Text=text, AutoSize=true, Padding=new Padding(8,4,8,4),
                UseVisualStyleBackColor=true, Margin=new Padding(6,0,0,0) };
        }
        static TableLayoutPanel Strip(int count) {
            var panel = new TableLayoutPanel { ColumnCount=count, RowCount=1, AutoSize=true,
                Dock=DockStyle.Fill, Margin=Padding.Empty, AutoSizeMode=AutoSizeMode.GrowAndShrink };
            panel.ColumnStyles.Add(new ColumnStyle(SizeType.Percent,100));
            for (int i=1; i<count; ++i) panel.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
            return panel;
        }
        internal StartupWindow(StartupStore store) {
            this.store = store;
            SuspendLayout();
            AutoScaleDimensions = new SizeF(96,96);
            AutoScaleMode = AutoScaleMode.Dpi;
            Text = T("测试桌面自启动管理","Startup on test desktops") + "  ·  rdp-test-runner";
            Font = SystemFonts.MessageBoxFont;
            BackColor = SystemColors.Window;
            ForeColor = SystemColors.WindowText;
            ClientSize = new Size(1056,636);
            MinimumSize = new Size(760,480);
            StartPosition = FormStartPosition.CenterScreen;
            var body = new TableLayoutPanel { Dock=DockStyle.Fill, Padding=new Padding(20,16,20,16), ColumnCount=1, RowCount=7 };
            body.ColumnStyles.Add(new ColumnStyle(SizeType.Percent,100));
            for (int i=0; i<body.RowCount; ++i) body.RowStyles.Add(i==4 ? new RowStyle(SizeType.Percent,100) : new RowStyle(SizeType.AutoSize));
            var title = Caption(T("测试桌面的自启动程序","Startup apps on test desktops"));
            title.Font = new Font(Font.FontFamily,16,FontStyle.Bold);
            body.Controls.Add(title,0,0);
            var note = Caption(T("勾选后，仅在执行器自动创建的桌面跳过自启动。工作桌面和手动 RDP 照常启动。",
                "Skip checked apps only on desktops created by the runner. Your console and manual RDP sessions keep normal startup."));
            note.ForeColor = muted;
            body.Controls.Add(note,0,1);

            var tools = Strip(4);
            tools.Margin = new Padding(0,12,0,4);
            var find = Strip(2);
            find.ColumnStyles[0].SizeType = SizeType.AutoSize;
            find.ColumnStyles[1].SizeType = SizeType.Percent;
            find.ColumnStyles[1].Width = 100;
            search.Anchor = AnchorStyles.Left | AnchorStyles.Right;
            search.AccessibleName = T("搜索程序、路径、运行状态或原因","Search app, path, activity or reason");
            find.Controls.Add(Caption(T("搜索(&F)","&Find")),0,0);
            find.Controls.Add(search,1,0);
            tools.Controls.Add(find,0,0);
            scope.DropDownStyle = ComboBoxStyle.DropDownList;
            scope.AccessibleName = T("筛选启动项","Show startup items");
            scope.Width = 146;
            scope.Anchor = AnchorStyles.Left;
            scope.Items.AddRange(new object[] { T("全部类型","All types"), T("可设置","Configurable"),
                T("已设为跳过","Skip configured"), T("只读","Read only") });
            scope.SelectedIndex = 0;
            tools.Controls.Add(scope,1,0);
            showDisabled.AutoSize=true;
            showDisabled.Anchor=AnchorStyles.Left;
            showDisabled.Margin=new Padding(10,0,8,0);
            tools.Controls.Add(showDisabled,2,0);
            refresh = Command(T("刷新 (F5)","Refresh (F5)"));
            tools.Controls.Add(refresh,3,0);
            body.Controls.Add(tools,0,2);
            observation.ForeColor = muted;
            observation.UseMnemonic = false;
            observation.Anchor = AnchorStyles.Left | AnchorStyles.Right;
            observation.Margin = new Padding(0,6,0,8);
            body.Controls.Add(observation,0,3);
            ConfigureGrid();
            body.Controls.Add(grid,0,4);
            path.ReadOnly = true;
            path.BorderStyle = BorderStyle.None;
            path.BackColor = SystemColors.Window;
            path.ForeColor = muted;
            path.AccessibleName = T("所选程序的路径","Selected application path");
            path.Anchor = AnchorStyles.Left | AnchorStyles.Right;
            path.Margin = new Padding(0,8,0,0);
            body.Controls.Add(path,0,5);

            var bar = Strip(4);
            bar.Margin = new Padding(0,8,0,0);
            summary.Anchor = AnchorStyles.Left | AnchorStyles.Right;
            summary.AutoEllipsis = true;
            summary.TextAlign = System.Drawing.ContentAlignment.MiddleLeft;
            summary.ForeColor = muted;
            bar.Controls.Add(summary,0,0);
            restore = Command(T("恢复所选(&R)","&Restore selected"));
            restoreAll = Command(T("全部恢复(&A)","Restore &all"));
            save = Command(T("保存并应用(&S)","&Save changes"));
            save.FlatStyle = FlatStyle.Flat;
            save.FlatAppearance.BorderSize = 0;
            save.BackColor = SystemColors.Control;
            save.ForeColor = SystemInformation.HighContrast ? SystemColors.HighlightText : Color.White;
            bar.Controls.Add(restore,1,0);
            bar.Controls.Add(restoreAll,2,0);
            bar.Controls.Add(save,3,0);
            body.Controls.Add(bar,0,6);
            Controls.Add(body);
            ResumeLayout(true);

            search.TextChanged += delegate { ShowItems(); };
            scope.SelectedIndexChanged += delegate { ShowItems(); };
            showDisabled.CheckedChanged += delegate { ShowItems(); };
            refresh.Click += delegate { if (Discard()) Run(new StartupItem[0]); };
            save.Click += delegate { Confirm(items.Where(x => edits.Contains(x)).ToArray(),false); };
            restore.Click += delegate { Confirm(grid.SelectedRows.Cast<DataGridViewRow>()
                .Select(r => (StartupItem)r.Tag).Where(x => x.CanRestore).ToArray(),true); };
            restoreAll.Click += delegate { Confirm(items.Where(x => x.CanRestore).ToArray(),true); };
            Shown += delegate {
                if (scope.SelectedIndex<0) scope.SelectedIndex=0;
                Run(new StartupItem[0]);
            };
            FormClosing += delegate(object sender, FormClosingEventArgs e) {
                if (e.CloseReason==CloseReason.UserClosing && (busy || !Discard())) e.Cancel=true;
            };
        }

        void ConfigureGrid() {
            grid.AccessibleName = T("启动项，按空格切换跳过状态","Startup items. Press Space to toggle skipping.");
            grid.Dock = DockStyle.Fill;
            grid.Margin = Padding.Empty;
            grid.AllowUserToAddRows = grid.AllowUserToDeleteRows = grid.AllowUserToResizeRows = false;
            grid.ReadOnly = grid.StandardTab = true;
            grid.RowHeadersVisible = grid.EnableHeadersVisualStyles = false;
            grid.SelectionMode = DataGridViewSelectionMode.FullRowSelect;
            grid.BackgroundColor = SystemColors.Window;
            grid.BorderStyle = BorderStyle.FixedSingle;
            grid.CellBorderStyle = DataGridViewCellBorderStyle.SingleHorizontal;
            grid.GridColor = SystemColors.ControlLight;
            grid.ColumnHeadersBorderStyle = DataGridViewHeaderBorderStyle.None;
            grid.ColumnHeadersHeightSizeMode = DataGridViewColumnHeadersHeightSizeMode.AutoSize;
            grid.ColumnHeadersDefaultCellStyle.Padding = new Padding(4,8,4,8);
            grid.ColumnHeadersDefaultCellStyle.BackColor = SystemColors.Control;
            grid.ColumnHeadersDefaultCellStyle.ForeColor = SystemColors.ControlText;
            grid.DefaultCellStyle.Padding = new Padding(4,4,4,4);
            if (!SystemInformation.HighContrast) {
                grid.DefaultCellStyle.SelectionBackColor = Color.FromArgb(220,240,243);
                grid.DefaultCellStyle.SelectionForeColor = Color.FromArgb(13,70,79);
            }
            grid.Columns.Add(new DataGridViewCheckBoxColumn { HeaderText=T("跳过","Skip"),
                AutoSizeMode=DataGridViewAutoSizeColumnMode.ColumnHeader });
            foreach (string title in new[] {T("程序","Application"),T("来源","Source"),T("运行状态","Activity"),
                    T("工作集","Working set"),T("设置与限制原因","Rule or restriction")}) {
                grid.Columns.Add(new DataGridViewTextBoxColumn { HeaderText=title, ReadOnly=true,
                    AutoSizeMode=DataGridViewAutoSizeColumnMode.Fill, SortMode=DataGridViewColumnSortMode.NotSortable });
            }
            grid.Columns[1].FillWeight=23;
            grid.Columns[2].FillWeight=12;
            grid.Columns[3].FillWeight=14;
            grid.Columns[4].FillWeight=16;
            grid.Columns[5].FillWeight=35;
            grid.Columns[4].DefaultCellStyle.Alignment=DataGridViewContentAlignment.MiddleRight;
            grid.Columns[4].HeaderCell.Style.Alignment=DataGridViewContentAlignment.MiddleRight;
            grid.DefaultCellStyle.WrapMode=DataGridViewTriState.True;
            grid.AutoSizeRowsMode=DataGridViewAutoSizeRowsMode.DisplayedCellsExceptHeaders;
            grid.CellPainting += PaintProtected;
            grid.CellMouseClick += delegate(object sender, DataGridViewCellMouseEventArgs e) {
                if (e.Button==MouseButtons.Left && e.ColumnIndex==0 && e.RowIndex>=0) Toggle(grid.Rows[e.RowIndex]);
            };
            grid.KeyDown += delegate(object sender, KeyEventArgs e) {
                if (e.KeyData==Keys.Space && grid.CurrentRow!=null) {
                    e.SuppressKeyPress=true;
                    Toggle(grid.CurrentRow);
                }
            };
            grid.SelectionChanged += delegate { if (restore!=null) Actions(); };
        }

        static bool Editable(StartupItem x) { return x.Enabled ? x.CanRestore : !x.Disabled && x.CanFilter; }
        // Recovery must stay discoverable even if Windows disabled the original login item.
        static bool HiddenByDefault(StartupItem x) { return x.Disabled && !x.Enabled && !x.CanRestore && !x.Unresolved; }
        static string SourceName(StartupItem x) {
            if (x.Source=="Startup") return T("启动文件夹","Startup folder");
            if (x.Source=="Run") return T("用户登录项","User Run");
            return x.Source=="Protected" ? T("只读","Read only") : x.Source;
        }
        void PaintProtected(object sender, DataGridViewCellPaintingEventArgs e) {
            if (e.ColumnIndex!=0 || e.RowIndex<0) return;
            var item = grid.Rows[e.RowIndex].Tag as StartupItem;
            if (item==null || Editable(item)) return;
            e.Paint(e.ClipBounds,DataGridViewPaintParts.All & ~DataGridViewPaintParts.ContentForeground);
            var state = item.Enabled ? CheckBoxState.CheckedDisabled : CheckBoxState.UncheckedDisabled;
            Size sz = CheckBoxRenderer.GetGlyphSize(e.Graphics,state);
            CheckBoxRenderer.DrawCheckBox(e.Graphics,new Point(e.CellBounds.Left+(e.CellBounds.Width-sz.Width)/2,
                e.CellBounds.Top+(e.CellBounds.Height-sz.Height)/2),state);
            e.Handled=true;
        }
        void Describe(DataGridViewRow row) {
            var x=(StartupItem)row.Tag;
            bool changed=edits.Contains(x);
            row.Cells[0].Value = changed != x.Enabled;
            string text = changed ? (x.Enabled ? T("待恢复","Will restore") : T("待跳过","Will skip")) :
                x.Enabled ? T("已设为跳过","Skip configured") : Editable(x) ? T("正常启动","Normal startup") : "";
            if (!String.IsNullOrEmpty(x.Reason)) text+=(text.Length==0 ? "" : " · ")+x.Reason;
            if (text.Length==0) text=x.Disabled ? T("已禁用","Disabled") : T("只读","Read only");
            row.Cells[5].Value=row.Cells[5].ToolTipText=text;
            row.Cells[5].Style.ForeColor = changed || x.Enabled ? accent : muted;
        }
        void Toggle(DataGridViewRow row) {
            var x=(StartupItem)row.Tag;
            if (busy || !Editable(x)) return;
            if (!edits.Add(x)) edits.Remove(x);
            Describe(row);
            Actions();
        }
        void ShowItems() {
            string term=search.Text.Trim();
            grid.SuspendLayout();
            try {
                grid.Rows.Clear();
                foreach (var x in items) {
                    if (!showDisabled.Checked && HiddenByDefault(x)) continue;
                    if ((scope.SelectedIndex==1 && !Editable(x)) || (scope.SelectedIndex==2 && !x.Enabled) ||
                        (scope.SelectedIndex==3 && Editable(x))) continue;
                    if ((x.Name+"\n"+x.Path+"\n"+x.Reason+"\n"+SourceName(x)+"\n"+x.Activity).IndexOf(term,StringComparison.CurrentCultureIgnoreCase)<0) continue;
                    var row = grid.Rows[grid.Rows.Add(x.Enabled,x.Name,SourceName(x),
                        String.IsNullOrEmpty(x.Activity) ? "—" : x.Activity,String.IsNullOrEmpty(x.Memory) ? "—" : x.Memory,"")];
                    row.Cells[1].ToolTipText=String.IsNullOrEmpty(x.Path) ? x.Name : x.Name+Environment.NewLine+x.Path;
                    row.Tag=x;
                    Describe(row);
                }
                grid.ClearSelection();
            } finally { grid.ResumeLayout(); }
            Actions();
        }
        void Actions() {
            var selected=grid.SelectedRows.Count==1 ? grid.SelectedRows[0].Tag as StartupItem : null;
            path.Text=selected==null ? T("选中一项查看程序路径","Select an entry to see its path") :
                String.IsNullOrEmpty(selected.Path) ? T("未能确认程序路径","Path unavailable") : selected.Path;
            save.Enabled = !busy && edits.Count>0;
            save.BackColor = save.Enabled ? accent : SystemColors.Control;
            bool canRestore=!busy && edits.Count==0;
            restoreAll.Enabled = canRestore && !items.Any(x=>x.Unresolved) && items.Any(x => x.CanRestore);
            restore.Enabled = canRestore && grid.SelectedRows.Cast<DataGridViewRow>().Any(r => r.Tag is StartupItem && ((StartupItem)r.Tag).CanRestore);
            if (!busy) summary.Text = string.Format(T("显示 {0}/{1}  ·  待保存 {2}","Showing {0}/{1}  ·  {2} pending"),
                grid.Rows.Count,items.Count,edits.Count);
        }
        bool Discard() {
            return edits.Count==0 || MessageBox.Show(this,T("放弃所有未保存的更改？","Discard all unsaved changes?"),
                Text,MessageBoxButtons.YesNo,MessageBoxIcon.Question,MessageBoxDefaultButton.Button2)==DialogResult.Yes;
        }
        protected override bool ProcessCmdKey(ref Message msg, Keys key) {
            if (key==(Keys.Control|Keys.F)) { search.Focus(); search.SelectAll(); return true; }
            if (key==Keys.F5) { refresh.PerformClick(); return true; }
            if (key==(Keys.Control|Keys.S)) { save.PerformClick(); return true; }
            return base.ProcessCmdKey(ref msg,key);
        }

        void Confirm(StartupItem[] plan, bool restoring) {
            if (busy || plan.Length==0 || (restoring && edits.Count!=0)) return;
            // Include entries hidden by the current search in the review. No implicit acceptance on Enter.
            using (var dialog=new Form { Font=Font, Text=T("确认自启动更改","Review startup changes"),
                StartPosition=FormStartPosition.CenterParent, ShowInTaskbar=false, MinimizeBox=false,
                ClientSize=new Size(Math.Min(ClientSize.Width,Font.Height*44),Math.Min(ClientSize.Height,Font.Height*24)),
                MinimumSize=new Size(460,240) }) {
                var body=new TableLayoutPanel { Dock=DockStyle.Fill, Padding=new Padding(14), ColumnCount=1, RowCount=3 };
                body.ColumnStyles.Add(new ColumnStyle(SizeType.Percent,100));
                body.RowStyles.Add(new RowStyle(SizeType.AutoSize));
                body.RowStyles.Add(new RowStyle(SizeType.Percent,100));
                body.RowStyles.Add(new RowStyle(SizeType.AutoSize));
                var prompt=Caption(string.Format(T("将更改 {0} 个登录项，下次登录生效。现有进程保持运行。",
                    "Change {0} startup entries for future logons? Running apps stay open."),plan.Length));
                body.Controls.Add(prompt,0,0);
                string[] lines=plan.Select(x => ((restoring || x.Enabled) ? T("恢复","Restore") : T("跳过","Skip"))+
                    "  ·  "+x.Name+"  ·  "+SourceName(x)+Environment.NewLine+x.Path).ToArray();
                var preview=new TextBox { Multiline=true, ReadOnly=true, Dock=DockStyle.Fill, BackColor=SystemColors.Window,
                    ScrollBars=ScrollBars.Vertical, Margin=new Padding(0,8,0,12), Text=String.Join(Environment.NewLine+Environment.NewLine,lines) };
                body.Controls.Add(preview,0,1);
                var buttons=Strip(3);
                var cancel=Command(T("取消","Cancel"));
                cancel.DialogResult=DialogResult.Cancel;
                var ok=Command(T("确认更改","Apply changes"));
                ok.DialogResult=DialogResult.OK;
                buttons.Controls.Add(cancel,1,0);
                buttons.Controls.Add(ok,2,0);
                body.Controls.Add(buttons,0,2);
                dialog.Controls.Add(body);
                dialog.CancelButton=cancel;
                dialog.ActiveControl=cancel;
                if (dialog.ShowDialog(this)!=DialogResult.OK) return;
            }
            Run(plan,restoring);
        }
        void Run(StartupItem[] plan, bool restoring = false) {
            busy=true;
            refresh.Enabled=scope.Enabled=grid.Enabled=search.Enabled=showDisabled.Enabled=false;
            summary.Text=plan.Length==0 ? T("正在读取启动项…","Reading startup entries…") : T("正在应用更改…","Applying changes…");
            Actions();
            // Shortcut handling needs STA. Read back the effective state even after a partial failure.
            var worker = new Thread(delegate() {
                var failures = new List<string>();
                foreach (var x in plan) {
                    try {
                        if (restoring || x.Enabled) store.Restore(x);
                        else store.Apply(x);
                    } catch (Exception err) { failures.Add(x.Name+" · "+err.Message); }
                }
                var rows = new List<StartupItem>();
                string note=null;
                try {
                    rows=store.List().OrderByDescending(x => x.Enabled).ThenByDescending(Editable)
                        .ThenBy(x => x.Name,StringComparer.CurrentCultureIgnoreCase).ToList();
                    note=store.ObservationNote;
                } catch (Exception err) { failures.Add(err.Message); }
                if (!IsHandleCreated || IsDisposed) return;
                try {
                    BeginInvoke((MethodInvoker)delegate {
                        items=rows;
                        edits.Clear();
                        busy=false;
                        int hidden=items.Count(HiddenByDefault);
                        showDisabled.Text=String.Format(T("显示已禁用(&D) ({0})","Show &disabled ({0})"),hidden);
                        observation.Text=String.IsNullOrEmpty(note) ?
                            T("暂无自动测试桌面采样。破折号表示没有可用数据。","No test desktop sample. Dashes indicate missing data.") : note;
                        if (items.Any(x=>x.Unresolved))
                            observation.Text+=Environment.NewLine+T("部分备份或入口异常。请保留安装目录，逐项恢复可用的启动项。",
                                "Some backups or entries are unavailable. Keep the installation and restore valid entries individually.");
                        refresh.Enabled=scope.Enabled=grid.Enabled=search.Enabled=showDisabled.Enabled=true;
                        ShowItems();
                        if (failures.Count>0) MessageBox.Show(this,String.Join(Environment.NewLine, failures.Take(8)),
                            T("部分操作未完成，请核对当前状态","Some operations failed. Check the current state."),
                            MessageBoxButtons.OK,MessageBoxIcon.Warning);
                    });
                } catch (InvalidOperationException) { /* Window closed during session shutdown. */ }
            });
            worker.IsBackground=true;
            worker.SetApartmentState(ApartmentState.STA);
            worker.Start();
        }
    }
}
