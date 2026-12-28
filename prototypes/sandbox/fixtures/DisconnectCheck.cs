// Passive fixture for a dedicated RDP. The worker can stop us before the last tick.
using System;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;
using System.Windows.Forms;

internal sealed class DisconnectCheck : Form {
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

    static string SessionState(int id) {
        if (id <= 0 || id == WTSGetActiveConsoleSessionId()) return "unavailable";
        int state=Query(id,8,4);
        if (state == 4) return "disconnected"; // Protocol can change on disconnect.
        return state == 0 && Query(id,16,2) == 2 ? "waiting" : "unavailable";
    }

    protected override bool ShowWithoutActivation { get { return true; } }
    protected override CreateParams CreateParams {
        get {
            var p=base.CreateParams;
            p.ExStyle |= 0x08000000; // WS_EX_NOACTIVATE
            return p;
        }
    }

    [STAThread]
    static int Main() {
        int id=Process.GetCurrentProcess().SessionId;
        string job=Environment.GetEnvironmentVariable("RDP_TEST_JOB_ID");
        string output=Environment.GetEnvironmentVariable("RDP_TEST_OUTPUT");
        Guid parsed;
        if (!Guid.TryParseExact(job,"N",out parsed) || parsed == Guid.Empty ||
            Environment.GetEnvironmentVariable("RDP_TEST_SESSION_ID") != id.ToString(CultureInfo.InvariantCulture) ||
            !Directory.Exists(output) || SessionState(id) != "waiting") return 2;
        using (var identity=WindowsIdentity.GetCurrent()) {
            if (identity.IsSystem || new WindowsPrincipal(identity).IsInRole(WindowsBuiltInRole.Administrator)) return 2;
        }
        Application.EnableVisualStyles();
        using (var form=new DisconnectCheck { Text="RDP " + id + " · 断线验证", ClientSize=new Size(520,130),
            StartPosition=FormStartPosition.CenterScreen, FormBorderStyle=FormBorderStyle.FixedDialog,
            ControlBox=false, MaximizeBox=false, MinimizeBox=false, ShowInTaskbar=false })
        using (var font=new Font("Microsoft YaHei UI",14))
        using (var clock=new Timer { Interval=300 })
        using (var stream=new FileStream(Path.Combine(output,"heartbeat.jsonl"),FileMode.CreateNew,FileAccess.Write,FileShare.Read))
        using (var log=new StreamWriter(stream,new UTF8Encoding(false))) {
            form.Controls.Add(new Label { Text="等 Codex 提示后仅断开连接，请勿注销", Dock=DockStyle.Fill,
                TextAlign=ContentAlignment.MiddleCenter, Font=font });
            log.AutoFlush=true;
            int sequence=0;
            var elapsed=new Stopwatch();
            string state="waiting";
            Action record=()=>log.WriteLine(String.Format(CultureInfo.InvariantCulture,
                "{{\"jobId\":\"{0}\",\"session\":{1},\"utc\":\"{2:o}\",\"sequence\":{3},\"state\":\"{4}\"}}",
                job,id,DateTime.UtcNow,++sequence,state));
            clock.Tick+=delegate {
                state=elapsed.ElapsedMilliseconds >= 150000 ? "timeout" : SessionState(id);
                record();
                if (state!="waiting") form.Close();
            };
            form.Shown+=delegate { elapsed.Start(); record(); clock.Start(); };
            form.FormClosing+=delegate {
                clock.Stop();
                if (state=="waiting") { state="cancelled"; record(); }
            };
            Application.Run(form);
            return state=="disconnected" ? 0 : 1;
        }
    }
}
