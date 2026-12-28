// Disposable local preview. Only the supplied, job-bound reader can produce pixels.
// There is no RDP control, input forwarding, clipboard or desktop lifetime handle.
namespace RdpTest {
    using System;
    using System.Diagnostics;
    using System.Drawing;
    using System.Globalization;
    using System.IO;
    using System.Runtime.InteropServices;
    using System.Threading.Tasks;
    using System.Windows.Forms;

    public sealed class ViewFrame {
        // Time spent connecting before capture does not age the returned image.
        internal readonly Stopwatch received = Stopwatch.StartNew();
        public byte[] Png;
        public string Message;
        public bool Ended;
    }

    public sealed class JobView : Form {
        readonly Func<Task<ViewFrame>> fetch;
        readonly Func<bool> active;
        readonly Action<IntPtr> ready;
        readonly Action<int> rendered;
        readonly Timer timer = new Timer();
        readonly Stopwatch clock = Stopwatch.StartNew();
        readonly int bar, foot;
        readonly string label, identity;
        Task<ViewFrame> pending;
        long requested;
        int count;
        Bitmap frame;
        bool fresh, hover;
        string message = T("等待测试窗口", "Waiting for test window");

        static string T(string zh, string en) {
            return CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh" ? zh : en;
        }

        public static void Run(string jobId, string project, string suite, int session,
                               Func<Task<ViewFrame>> fetch, Action<IntPtr> ready, Action<int> rendered, Func<bool> active) {
            using (var form = new JobView(jobId, project, suite, session, fetch, ready, rendered, active))
                Application.Run(form);
        }

        JobView(string jobId, string project, string suite, int session,
                Func<Task<ViewFrame>> fetch, Action<IntPtr> ready, Action<int> rendered, Func<bool> active) {
            this.fetch = fetch;
            this.active = active;
            this.ready = ready;
            this.rendered = rendered;
            label = project + "  /  " + suite;
            identity = "RDP " + session + "   ·   " + jobId.Substring(0, 8);
            Text = "Background UI Runner  ·  " + label + "  " + jobId;
            FormBorderStyle = FormBorderStyle.None;
            ShowInTaskbar = ShowIcon = ControlBox = false;
            SetStyle(ControlStyles.Selectable, false);
            DoubleBuffered = ResizeRedraw = true;
            BackColor = Color.FromArgb(14, 17, 22);
            Font = SystemFonts.MessageBoxFont;
            bar = Math.Max(34, Font.Height + 16);
            foot = Math.Max(27, Font.Height + 10);
            StartPosition = FormStartPosition.Manual;
            Rectangle area = Screen.PrimaryScreen.WorkingArea;
            int width = Math.Min(area.Width - 32, Math.Max(480, Font.Height * 29));
            int height = Math.Min(area.Height - 32, width * 9 / 16 + bar + foot);
            MinimumSize = new Size(Math.Min(width, 330), Math.Min(height, 150 + bar + foot));
            Bounds = new Rectangle(area.Right - width - 16, area.Bottom - height - 16, width, height);
            timer.Tick += Poll;
        }

        protected override bool ShowWithoutActivation { get { return true; } }
        protected override CreateParams CreateParams {
            get {
                var p = base.CreateParams;
                p.ExStyle |= 0x08000000 | 0x80; // WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW
                return p;
            }
        }

        Rectangle CloseArea { get { return new Rectangle(ClientSize.Width - bar, 0, bar, bar); } }

        protected override void WndProc(ref Message m) {
            if (m.Msg == 0x21) { m.Result = (IntPtr)3; return; } // MA_NOACTIVATE, consume clicks locally
            base.WndProc(ref m);
            if (m.Msg != 0x84 || m.Result != (IntPtr)1) return; // WM_NCHITTEST, HTCLIENT
            Point p = PointToClient(new Point(unchecked((int)m.LParam.ToInt64())));
            if (p.Y < bar && !CloseArea.Contains(p)) m.Result = (IntPtr)2; // drag caption
            else if (p.X >= ClientSize.Width - 18 && p.Y >= ClientSize.Height - 18)
                m.Result = (IntPtr)17; // resize from lower right
        }

        protected override void OnMouseMove(MouseEventArgs e) {
            base.OnMouseMove(e);
            if (hover != CloseArea.Contains(e.Location)) { hover = !hover; Invalidate(CloseArea); }
        }

        protected override void OnMouseLeave(EventArgs e) {
            base.OnMouseLeave(e);
            if (hover) { hover = false; Invalidate(CloseArea); }
        }

        protected override void OnMouseClick(MouseEventArgs e) {
            if (e.Button == MouseButtons.Left && CloseArea.Contains(e.Location)) Close();
        }

        protected override void OnShown(EventArgs e) {
            base.OnShown(e);
            if (ready != null) ready(Handle);
            if (!IsDisposed) Poll(null, e);
        }

        static int Dimension(byte[] png, int at) {
            return (png[at] << 24) | (png[at+1] << 16) | (png[at+2] << 8) | png[at+3];
        }

        static Bitmap Decode(byte[] png) {
            if (png == null || png.Length < 33 || png.Length > 1048576 ||
                Dimension(png, 0) != unchecked((int)0x89504e47) || Dimension(png, 4) != 0x0d0a1a0a ||
                Dimension(png, 8) != 13 || Dimension(png, 12) != 0x49484452) return null;
            int w = Dimension(png, 16), h = Dimension(png, 20);
            if (w < 1 || h < 1 || w > 1280 || h > 720) return null;
            using (var bytes = new MemoryStream(png, false))
            using (var image = Image.FromStream(bytes, false, true)) {
                if (image.Width != w || image.Height != h) return null;
                return new Bitmap(image);
            }
        }

        void ClearFrame() {
            if (frame != null) { frame.Dispose(); frame = null; }
            fresh = false;
        }

        // Never wait for the pipe on the UI thread. Poll the task only while it
        // is outstanding. A closed form owns no work that needs joining.
        void Poll(object sender, EventArgs e) {
            timer.Stop();
            bool visible = Visible && WindowState != FormWindowState.Minimized;
            // Hidden previews check only the lease. They must neither capture
            // frames nor keep the host running after this specific job ends.
            if (!visible && !active()) { Close(); return; }
            long age = clock.ElapsedMilliseconds - requested;
            if (pending != null && pending.IsCompleted) {
                ClearFrame();
                ViewFrame sample = null;
                try { sample = pending.GetAwaiter().GetResult(); }
                catch (Exception) { /* A reader failure must not preserve an old image. */ }
                pending = null;
                if (sample == null || sample.Ended) { Close(); return; }
                message = sample.Message == "noTaskForeground" ? T("等待测试窗口", "Waiting for test window") :
                          T("暂时没有画面", "Preview unavailable");
                if (visible && sample.received.ElapsedMilliseconds < 2500) {
                    try { frame = Decode(sample.Png); }
                    catch (ArgumentException) {}
                    catch (ExternalException) {}
                    catch (OutOfMemoryException) { Close(); return; }
                    fresh = frame != null;
                }
                Invalidate();
            }
            if (!visible || (pending != null && age >= 1500)) {
                if (frame != null) { ClearFrame(); Invalidate(); }
                if (pending != null && age >= 8000) { Close(); return; }
            }
            if (visible && pending == null && (sender == null || age >= 1000)) {
                requested = clock.ElapsedMilliseconds;
                pending = fetch();
                age = 0;
            }
            timer.Interval = !visible ? 1000 : pending != null ? 50 : (int)Math.Max(1, 1000 - age);
            timer.Start();
        }

        void Caption(Graphics g, string value, Rectangle bounds, Color color, TextFormatFlags alignment) {
            TextRenderer.DrawText(g, value, Font, bounds, color, alignment | TextFormatFlags.NoPrefix |
                TextFormatFlags.EndEllipsis | TextFormatFlags.VerticalCenter | TextFormatFlags.SingleLine);
        }

        protected override void OnPaint(PaintEventArgs e) {
            int w = ClientSize.Width, h = ClientSize.Height;
            Graphics g = e.Graphics;
            var body = new Rectangle(1, bar, w - 2, h - bar - foot);
            Color muted = Color.FromArgb(174, 185, 200);
            using (var chrome = new SolidBrush(Color.FromArgb(28, 34, 44))) {
                g.FillRectangle(chrome, 0, 0, w, bar);
                g.FillRectangle(chrome, 0, h-foot, w, foot);
            }
            int readOnlyWidth = TextRenderer.MeasureText(T("只读", "Read only"), Font).Width + 18;
            Caption(g, label, new Rectangle(10, 0, w-bar-readOnlyWidth-10, bar), Color.White, TextFormatFlags.Left);
            Caption(g, T("只读", "Read only"), new Rectangle(w-bar-readOnlyWidth, 0, readOnlyWidth, bar),
                    Color.Turquoise, TextFormatFlags.HorizontalCenter);
            if (hover) g.FillRectangle(Brushes.Firebrick, CloseArea);
            int x = w-bar/2, y = bar/2;
            g.DrawLine(Pens.WhiteSmoke, x-5, y-5, x+5, y+5);
            g.DrawLine(Pens.WhiteSmoke, x-5, y+5, x+5, y-5);

            bool painted = false;
            if (frame == null) Caption(g, message, body, muted, TextFormatFlags.HorizontalCenter);
            else {
                double fit = Math.Min((double)body.Width/frame.Width, (double)body.Height/frame.Height);
                int fw = Math.Max(1, (int)(frame.Width*fit)), fh = Math.Max(1, (int)(frame.Height*fit));
                g.DrawImage(frame, body.Left+(body.Width-fw)/2, body.Top+(body.Height-fh)/2, fw, fh);
                if (fresh && e.ClipRectangle.IntersectsWith(body)) { fresh = false; painted = true; count++; }
            }
            g.FillEllipse(frame != null ? Brushes.Turquoise : Brushes.DarkGray, 13, h-foot/2-3, 6, 6);
            string status = frame == null ? T("等待画面", "Waiting") : T("预览", "Preview") + "  ·  " + count;
            Caption(g, status, new Rectangle(24, h-foot, w/2-24, foot), muted, TextFormatFlags.Left);
            Caption(g, identity, new Rectangle(w/2, h-foot, w-w/2-18, foot), muted, TextFormatFlags.Right);
            for (int i = 5; i <= 11; i += 3) g.DrawLine(Pens.SlateGray, w-i, h-4, w-4, h-i);
            using (var outline = new Pen(Color.FromArgb(65, 75, 90))) g.DrawRectangle(outline, 0, 0, w-1, h-1);
            if (painted && rendered != null) rendered(count);
        }

        protected override void Dispose(bool disposing) {
            if (disposing) {
                timer.Dispose();
                ClearFrame();
            }
            base.Dispose(disposing);
        }
    }
}
