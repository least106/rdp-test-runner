// Test fixture for a real person in a dedicated, visible RDP session.
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Windows.Forms;

internal static class ManualCheck {
    [DllImport("kernel32.dll")] static extern uint WTSGetActiveConsoleSessionId();
    [DllImport("wtsapi32.dll", CharSet=CharSet.Unicode)]
    static extern bool WTSQuerySessionInformation(IntPtr host, int id, int field, out IntPtr value, out int size);
    [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr value);

    static int Query(int session, int field, int width) {
        IntPtr data;
        int size;
        if (!WTSQuerySessionInformation(IntPtr.Zero,session,field,out data,out size)) return -1;
        try {
            if (data == IntPtr.Zero || size < width) return -1;
            return width == 2 ? Marshal.ReadInt16(data) : Marshal.ReadInt32(data);
        } finally { WTSFreeMemory(data); }
    }

    // The runner also binds the job to the submitting and target identities and runs its desktop probe.
    static bool ActiveRdp(int id) {
        return id > 0 && id != WTSGetActiveConsoleSessionId() &&
            Query(id,8,4) == 0 && Query(id,16,2) == 2; // WTSActive, WTSClientProtocolType
    }

    [STAThread]
    static int Main() {
        var id=Process.GetCurrentProcess().SessionId;
        var job=Environment.GetEnvironmentVariable("RDP_TEST_JOB_ID");
        var output=Environment.GetEnvironmentVariable("RDP_TEST_OUTPUT");
        Guid parsed;
        if (!Guid.TryParseExact(job,"N",out parsed) || parsed == Guid.Empty ||
            Environment.GetEnvironmentVariable("RDP_TEST_SESSION_ID") != id.ToString() ||
            !Directory.Exists(output) || !ActiveRdp(id) ||
            new WindowsPrincipal(WindowsIdentity.GetCurrent()).IsInRole(WindowsBuiltInRole.Administrator)) return 2;

        Application.EnableVisualStyles();
        using (var form = new Form { Text="RDP  " + id + "  ·  并行输入验证", ClientSize=new Size(536,284),
            StartPosition=FormStartPosition.CenterScreen, FormBorderStyle=FormBorderStyle.FixedDialog, MaximizeBox=false })
        using (var font=new Font("Microsoft YaHei UI",12))
        using (var bold=new Font("Microsoft YaHei UI",17,FontStyle.Bold))
        using (var clock=new Timer { Interval=300 })
        using (var log=new StreamWriter(Path.Combine(output,"heartbeat.jsonl"),false,new UTF8Encoding(false))) {
            log.AutoFlush=true;
            var random=new Random();
            var code=random.Next(1000,10000).ToString(System.Globalization.CultureInfo.InvariantCulture);
            form.Font=font;
            var title=new Label { Text="请等 Codex 提示后再确认", Font=bold, Bounds=new Rectangle(24,20,490,45) };
            var hint=new Label { Text="在下方输入本次短码，无需发到聊天里。", Bounds=new Rectangle(24,76,490,34) };
            var challenge=new Label { Text=code, Font=bold, Bounds=new Rectangle(24,133,105,40) };
            var field=new TextBox { Font=bold, Bounds=new Rectangle(134,130,178,45), MaxLength=4,
                ImeMode=ImeMode.Disable, ShortcutsEnabled=false };
            var confirm=new Button { Text="确认", Enabled=false, Bounds=new Rectangle(334,126,165,50) };
            var footer=new Label { Text="关闭窗口可取消。不会记录输入内容。", Bounds=new Rectangle(24,215,490,38) };
            form.Controls.AddRange(new Control[]{title,hint,challenge,field,confirm,footer});
            var elapsed=new Stopwatch();
            var state="waiting";
            int sequence=0;
            long closeAt=225000;
            Func<string> record=()=>String.Format(System.Globalization.CultureInfo.InvariantCulture,
                "{{\"jobId\":\"{0}\",\"session\":{1},\"utc\":\"{2:o}\",\"sequence\":{3},\"state\":\"{4}\",\"elapsedMs\":{5}}}",
                job,id,DateTime.UtcNow,++sequence,state,elapsed.ElapsedMilliseconds);
            Action<string> finish=reason=>{
                if (state!="waiting") return;
                state=reason;
                var row=record();
                File.WriteAllText(Path.Combine(output,"manual.json"),row,new UTF8Encoding(false));
                log.WriteLine(row);
            };
            field.TextChanged+=delegate { confirm.Enabled=code==field.Text; };
            confirm.Click+=delegate {
                if (state!="waiting" || code!=field.Text || !ActiveRdp(id)) return;
                finish("confirmed");
                closeAt=elapsed.ElapsedMilliseconds+30000;
                title.Text="已确认，窗口将在 30 秒后关闭";
                hint.Text="无需进一步操作。请保持 RDP 连接。";
                field.Enabled=challenge.Visible=confirm.Enabled=false;
                footer.Text="";
            };
            clock.Tick+=delegate {
                if (elapsed.ElapsedMilliseconds>=closeAt || !ActiveRdp(id)) {
                    finish(elapsed.ElapsedMilliseconds>=closeAt ? "timeout" : "disconnected");
                    form.Close();
                } else log.WriteLine(record());
            };
            form.Shown+=delegate { elapsed.Start(); log.WriteLine(record()); field.Focus(); clock.Start(); };
            form.FormClosing+=delegate { clock.Stop(); finish("cancelled"); };
            Application.Run(form);
            return state=="confirmed" ? 0 : 1;
        }
    }
}
