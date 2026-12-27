namespace RdpTest
{
    using System;
    using System.Collections;
    using System.Collections.Generic;
    using System.ComponentModel;
    using System.Globalization;
    using System.IO;
    using System.Runtime.InteropServices;
    using System.Text;
    using System.Threading;
    using Microsoft.Win32.SafeHandles;

    public sealed class ProcessLaunchException : Win32Exception
    {
        internal ProcessLaunchException(int error, string path)
            : base(error, "CreateProcess(" + path + "): " + new Win32Exception(error).Message) {}
    }

    // The worker owns a private, unnamed job until all descendants have exited.
    public sealed class JobProcess : IDisposable
    {
        private readonly SafeFileHandle job;
        private SafeFileHandle process;
        public int RootProcessId { get; private set; }

        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool GetProcessTimes(SafeFileHandle handle, out long created, out long exited, out long kernel, out long user);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool IsProcessInJob(SafeFileHandle handle, SafeFileHandle job, out bool member);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern SafeFileHandle OpenProcess(uint rights, bool inherit, int id);

        public bool IsOutsideJob(int id, long instance)
        {
            using (var handle = OpenProcess(0x1000, false, id)) {
                bool member;
                long created, exited, kernel, user;
                return !handle.IsInvalid && GetProcessTimes(handle,out created,out exited,out kernel,out user) &&
                    created == instance && exited == 0 && IsProcessInJob(handle, job, out member) && !member;
            }
        }

        public string RootTime(bool exit)
        {
            long created, exited, kernel, user;
            if (!GetProcessTimes(process, out created, out exited, out kernel, out user))
                throw Native.Error("GetProcessTimes(root process)");
            long value = exit ? exited : created;
            return value == 0 ? null : DateTime.FromFileTimeUtc(value).ToString("o");
        }

        public bool RootExited {
            get {
                uint wait = Native.WaitForSingleObject(process, 0);
                if (wait == 258) return false;
                if (wait != 0) throw Native.Error("WaitForSingleObject(root process)");
                return true;
            }
        }

        private JobProcess(SafeFileHandle jobHandle)
        {
            job = jobHandle;
        }

        // Read RT_MANIFEST / CREATEPROCESS_MANIFEST_RESOURCE_ID as data. Never
        // execute a registered program (or its imports) as part of inspection.
        public static byte[] ReadManifest(string executable)
        {
            if (!Path.IsPathRooted(executable) || !String.Equals(Path.GetExtension(executable), ".exe", StringComparison.OrdinalIgnoreCase))
                throw new ArgumentException("Expected a registered EXE.");
            IntPtr module = LoadLibraryExW(executable, IntPtr.Zero, 0x40 | 0x20);
            if (module == IntPtr.Zero) throw Native.Error("LoadLibraryEx(data)");
            try
            {
                IntPtr resource = FindResourceW(module, new IntPtr(1), new IntPtr(24));
                if (resource == IntPtr.Zero)
                {
                    int error = Marshal.GetLastWin32Error();
                    if (error >= 1812 && error <= 1815) return null;
                    throw new Win32Exception(error);
                }
                uint size = SizeofResource(module, resource);
                if (size == 0 || size > 1048576) throw new InvalidDataException("Invalid application manifest size.");
                IntPtr loaded = LoadResource(module, resource);
                if (loaded == IntPtr.Zero) throw Native.Error("LoadResource");
                IntPtr data = LockResource(loaded);
                if (data == IntPtr.Zero) throw new InvalidDataException("Cannot read application manifest.");
                var bytes = new byte[size];
                Marshal.Copy(data, bytes, 0, bytes.Length);
                return bytes;
            }
            finally { FreeLibrary(module); }
        }

        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, ExactSpelling=true, SetLastError=true)]
        static extern IntPtr LoadLibraryExW(string path, IntPtr file, uint flags);
        [DllImport("kernel32.dll", ExactSpelling=true, SetLastError=true)]
        static extern IntPtr FindResourceW(IntPtr module, IntPtr name, IntPtr type);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern uint SizeofResource(IntPtr module, IntPtr resource);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern IntPtr LoadResource(IntPtr module, IntPtr resource);
        [DllImport("kernel32.dll")] static extern IntPtr LockResource(IntPtr resource);
        [DllImport("kernel32.dll")] static extern bool FreeLibrary(IntPtr module);

        public static JobProcess Start(string executable, string[] arguments, string workingDirectory,
                                       IDictionary environment, string stdoutPath, string stderrPath)
        {
            if (!Path.IsPathRooted(executable) || !Path.IsPathRooted(workingDirectory) ||
                !Path.IsPathRooted(stdoutPath) || !Path.IsPathRooted(stderrPath))
                throw new ArgumentException("Expected absolute executable, working directory and log paths.");
            executable = Path.GetFullPath(executable);
            if (!String.Equals(Path.GetExtension(executable), ".exe", StringComparison.OrdinalIgnoreCase))
                throw new ArgumentException("Expected an executable with the .exe extension.");
            StringBuilder command = new StringBuilder();
            AppendArgument(command, executable);
            foreach (string argument in arguments)
            {
                command.Append(' ');
                AppendArgument(command, argument);
            }
            string environmentBlock = GetEnvironmentBlock(environment);

            SafeFileHandle handle = Native.CreateJobObjectW(IntPtr.Zero, null);
            if (handle.IsInvalid) throw Native.Error("CreateJobObject");
            JobProcess run = new JobProcess(handle);
            try
            {
                Native.ExtendedLimits limits = new Native.ExtendedLimits();
                limits.Basic.Flags = 0x2000; // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
                if (!Native.SetInformationJobObject(handle, 9, ref limits, Marshal.SizeOf(limits)))
                    throw Native.Error("SetInformationJobObject(KILL_ON_JOB_CLOSE)");
                run.Launch(executable, command, workingDirectory, environmentBlock, stdoutPath, stderrPath);
                return run;
            }
            catch
            {
                run.Dispose();
                throw;
            }
        }

        private void Launch(string executable, StringBuilder command, string workingDirectory,
                            string environment, string stdoutPath, string stderrPath)
        {
            using (SafeFileHandle stdin = OpenStream("NUL", true))
            using (SafeFileHandle stdout = OpenStream(stdoutPath, false))
            using (SafeFileHandle stderr = OpenStream(stderrPath, false))
            using (StartupAttributes attributes = new StartupAttributes())
            {
                Native.StartupInfoEx startup = new Native.StartupInfoEx();
                startup.Info.Size = Marshal.SizeOf(startup);
                startup.Info.Flags = 0x100; // STARTF_USESTDHANDLES. Let GUI applications show their own windows.
                startup.Info.Input = stdin.DangerousGetHandle();
                startup.Info.Output = stdout.DangerousGetHandle();
                startup.Info.Error = stderr.DangerousGetHandle();
                attributes.Add(0x20002, startup.Info.Input, startup.Info.Output, startup.Info.Error);
                // Assign the job as part of creation. Even a worker crash between CreateProcess
                // and ResumeThread cannot leave an unowned suspended process on the desktop.
                attributes.Add(0x2000d, job.DangerousGetHandle());
                startup.Attributes = attributes.List;
                const uint flags = 0x00080000 | 0x400 | 0x4 | 0x08000000;
                // EXTENDED_STARTUPINFO_PRESENT, UNICODE_ENVIRONMENT, SUSPENDED, NO_WINDOW (console).
                Native.ProcessInfo info;
                IntPtr block = Marshal.StringToHGlobalUni(environment);
                try
                {
                    if (!Native.CreateProcessW(executable, command, IntPtr.Zero, IntPtr.Zero, true,
                                               flags, block, workingDirectory, ref startup, out info))
                        throw new ProcessLaunchException(Marshal.GetLastWin32Error(), executable);
                }
                finally { Marshal.FreeHGlobal(block); }
                process = new SafeFileHandle(info.Process, true);
                RootProcessId = info.ProcessId;
                using (SafeFileHandle thread = new SafeFileHandle(info.Thread, true))
                {
                    if (Native.ResumeThread(thread) == UInt32.MaxValue)
                    {
                        Exception error = Native.Error("ResumeThread");
                        TerminateAndWait(1);
                        throw error;
                    }
                }
            }
        }

        // Encode one argv element using the Microsoft C runtime quoting rules. No shell participates.
        private static void AppendArgument(StringBuilder line, string value)
        {
            if (value == null || value.IndexOf('\0') >= 0)
                throw new ArgumentException("An argument contains NUL or is null.");
            line.Append('"');
            int slashes = 0;
            foreach (char c in value)
            {
                if (c == '\\') { slashes++; continue; }
                line.Append('\\', c == '"' ? slashes * 2 + 1 : slashes);
                line.Append(c);
                slashes = 0;
            }
            line.Append('\\', slashes * 2).Append('"');
        }

        private static string GetEnvironmentBlock(IDictionary overrides)
        {
            SortedDictionary<string, string> entries =
                new SortedDictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            foreach (DictionaryEntry item in Environment.GetEnvironmentVariables())
                entries[(string)item.Key] = (string)item.Value;
            foreach (DictionaryEntry item in overrides)
            {
                string key = item.Key as string;
                string value = item.Value as string;
                if (String.IsNullOrEmpty(key) || key.IndexOfAny(new char[] { '=', '\0' }) >= 0 ||
                    value == null || value.IndexOf('\0') >= 0)
                    throw new ArgumentException("Invalid process environment name or value.");
                entries[key] = value;
            }
            StringBuilder block = new StringBuilder();
            foreach (KeyValuePair<string, string> entry in entries)
                block.Append(entry.Key).Append('=').Append(entry.Value).Append('\0');
            return block.Append('\0').ToString();
        }

        private static SafeFileHandle OpenStream(string path, bool input)
        {
            Native.SecurityAttributes attributes = new Native.SecurityAttributes();
            attributes.Size = Marshal.SizeOf(attributes);
            attributes.Inherit = true;
            SafeFileHandle file = Native.CreateFileW(path, input ? 0x80000000u : 0x40000000u,
                input ? 3u : 1u, ref attributes, input ? 3u : 1u, 0x80, IntPtr.Zero);
            if (file.IsInvalid) throw Native.Error("Open standard stream " + path);
            return file;
        }

        public uint ActiveProcesses
        {
            get
            {
                Native.Accounting info;
                if (!Native.QueryInformationJobObject(job, 1, out info, Marshal.SizeOf(typeof(Native.Accounting)), IntPtr.Zero))
                    throw Native.Error("QueryInformationJobObject(BasicAccountingInformation)");
                return info.ActiveProcesses;
            }
        }

        public int ExitCode
        {
            get
            {
                // Job accounting may reach zero just before the root handle is signalled.
                // A live job must still allow a nonblocking query of an already-exited root.
                uint wait = Native.WaitForSingleObject(process, ActiveProcesses == 0 ? UInt32.MaxValue : 0);
                if (wait == 258) throw new InvalidOperationException("The root process is still running.");
                if (wait != 0) throw Native.Error("WaitForSingleObject(root process)");
                int code;
                if (!Native.GetExitCodeProcess(process, out code)) throw Native.Error("GetExitCodeProcess");
                return code;
            }
        }

        public void TerminateAndWait(uint exitCode)
        {
            if (!Native.TerminateJobObject(job, exitCode)) throw Native.Error("TerminateJobObject");
            while (ActiveProcesses != 0) Thread.Sleep(20);
            if (Native.WaitForSingleObject(process, UInt32.MaxValue) != 0)
                throw Native.Error("WaitForSingleObject(terminated root process)");
        }

        // The worker checks the live managed RDP binding and input desktop on
        // either side. Never take an HWND or PID from the observer.
        public string Observe(bool screenshot)
        {
            string reason = screenshot ? "noTaskForeground" : null;
            string empty = Window.View(null, new List<string>(), null, reason);
            int session;
            using (var self = System.Diagnostics.Process.GetCurrentProcess()) session = self.SessionId;
            int console = Window.ConsoleSession();
            if (session <= 0 || console < 0 || session == console || ActiveProcesses == 0) return empty;
            var windows = new List<string>();
            var candidates = new List<IntPtr>();
            string foreground = null, image = null;
            IntPtr front = Window.GetForegroundWindow();
            // Keep the native callback short. No expensive work or encoding
            // exceptions may cross the EnumWindows callback boundary.
            Window.EnumWindows(delegate(IntPtr hwnd, IntPtr unused) {
                if (Window.IsWindowVisible(hwnd) && !Window.IsIconic(hwnd)) candidates.Add(hwnd);
                return candidates.Count < 512;
            }, IntPtr.Zero);
            foreach (IntPtr hwnd in candidates) {
                int pid, target;
                if (Window.GetWindowThreadProcessId(hwnd, out pid) == 0 || pid <= 0 ||
                    !Window.ProcessIdToSessionId(pid, out target) || target != session) continue;
                // Pin the process across both checks, including title and pixel reads.
                using (var owner = OpenProcess(0x101000, false, pid)) { // SYNCHRONIZE | QUERY_LIMITED_INFORMATION
                    Window.Rect bounds, after;
                    if (!OwnsLiving(owner) || !Window.Visible(hwnd, pid, out bounds)) continue;
                    var title = new StringBuilder(161);
                    Window.GetWindowText(hwnd, title, title.Capacity);
                    string frame = screenshot && hwnd == front ? Window.Capture(hwnd, pid, bounds, out reason) : null;
                    if (!Window.Visible(hwnd, pid, out after) || !after.Equals(bounds) || !OwnsLiving(owner)) {
                        if (screenshot && hwnd == front) reason = "geometryChanged";
                        continue;
                    }
                    string entry = Window.Describe(pid, title.ToString(), bounds);
                    windows.Add(entry);
                    if (hwnd == front) { foreground = entry; image = frame; }
                }
                if (windows.Count == 32) break;
            }
            if (ActiveProcesses == 0 || console != Window.ConsoleSession()) return empty;
            if (front != Window.GetForegroundWindow()) {
                foreground = image = null;
                if (screenshot) reason = "foregroundChanged";
            }
            return Window.View(foreground, windows, image, reason);
        }

        bool OwnsLiving(SafeFileHandle owner)
        {
            bool member;
            return !owner.IsInvalid && IsProcessInJob(owner, job, out member) && member &&
                Native.WaitForSingleObject(owner, 0) == 258;
        }

        public void Dispose()
        {
            job.Dispose();
            if (process != null) process.Dispose();
        }

        private static class Window
        {
            [StructLayout(LayoutKind.Sequential)]
            internal struct Rect { internal int Left, Top, Right, Bottom; }
            [StructLayout(LayoutKind.Sequential)]
            struct Point { internal int X, Y; }
            internal delegate bool Visitor(IntPtr hwnd, IntPtr state);
            [DllImport("kernel32", EntryPoint="WTSGetActiveConsoleSessionId")]
            internal static extern int ConsoleSession();
            [DllImport("kernel32")] internal static extern bool ProcessIdToSessionId(int pid, out int session);
            [DllImport("user32")] internal static extern bool EnumWindows(Visitor visit, IntPtr state);
            [DllImport("user32")] static extern bool EnumChildWindows(IntPtr parent, Visitor visit, IntPtr state);
            [DllImport("user32")] internal static extern IntPtr GetForegroundWindow();
            [DllImport("user32")] internal static extern int GetWindowThreadProcessId(IntPtr hwnd, out int pid);
            [DllImport("user32")] internal static extern bool IsWindowVisible(IntPtr hwnd);
            [DllImport("user32")] internal static extern bool IsIconic(IntPtr hwnd);
            [DllImport("user32", CharSet=CharSet.Unicode)]
            internal static extern int GetWindowText(IntPtr hwnd, StringBuilder title, int size);
            [DllImport("user32")] static extern bool GetWindowRect(IntPtr hwnd, out Rect bounds);
            [DllImport("user32")] static extern bool GetClientRect(IntPtr hwnd, out Rect bounds);
            [DllImport("user32")] static extern bool ClientToScreen(IntPtr hwnd, ref Point origin);
            [DllImport("user32")] static extern int GetWindowLongW(IntPtr hwnd, int index);
            [DllImport("user32")] static extern bool GetWindowDisplayAffinity(IntPtr hwnd, out int affinity);
            [DllImport("dwmapi")] static extern int DwmGetWindowAttribute(IntPtr hwnd, int key, out int value, int size);
            [DllImport("user32")] static extern bool PrintWindow(IntPtr hwnd, IntPtr dc, uint flags);
            [DllImport("gdi32")] static extern IntPtr CreateBitmap(int width, int height, uint planes, uint bits, IntPtr pixels);
            [DllImport("gdi32")] static extern bool PatBlt(IntPtr dc, int x, int y, int w, int h, uint operation);
            [DllImport("gdi32")] static extern IntPtr CreateCompatibleDC(IntPtr dc);
            [DllImport("gdi32")] static extern bool DeleteDC(IntPtr dc);
            [DllImport("gdi32")] static extern IntPtr CreateCompatibleBitmap(IntPtr dc, int width, int height);
            [DllImport("gdi32")] static extern IntPtr SelectObject(IntPtr dc, IntPtr obj);
            [DllImport("gdi32")] static extern bool DeleteObject(IntPtr obj);
            [DllImport("gdi32")] static extern int SetStretchBltMode(IntPtr dc, int mode);
            [DllImport("gdi32")] static extern bool StretchBlt(IntPtr dest, int x, int y, int w, int h,
                IntPtr source, int sx, int sy, int sw, int sh, int op);

            internal static bool Visible(IntPtr hwnd, int pid, out Rect bounds)
            {
                int current, cloaked;
                return GetWindowRect(hwnd, out bounds) && bounds.Right > bounds.Left && bounds.Bottom > bounds.Top &&
                    IsWindowVisible(hwnd) && !IsIconic(hwnd) &&
                    DwmGetWindowAttribute(hwnd, 14, out cloaked, sizeof(int)) == 0 && cloaked == 0 &&
                    GetWindowThreadProcessId(hwnd, out current) != 0 && current == pid;
            }

            internal static string View(string foreground, List<string> windows, string image, string reason)
            {
                return "{\"foreground\":" + (foreground ?? "null") + ",\"windows\":[" +
                    String.Join(",", windows) + "],\"screenshot\":" + (image ?? "null") +
                    ",\"screenshotReason\":" + (reason == null ? "null" : "\"" + reason + "\"") + "}";
            }

            internal static string Describe(int pid, string title, Rect bounds)
            {
                var escaped = new StringBuilder();
                for (int i=0; i<title.Length; i++) {
                    char c = title[i];
                    if (Char.IsSurrogatePair(title, i)) { escaped.Append(c).Append(title[++i]); continue; }
                    if (Char.IsControl(c) || Char.IsSurrogate(c) || Char.GetUnicodeCategory(c) == UnicodeCategory.Format)
                        c = ' ';
                    if (c == '"' || c == '\\') escaped.Append('\\');
                    escaped.Append(c);
                }
                return String.Format(CultureInfo.InvariantCulture,
                    "{{\"pid\":{0},\"title\":\"{1}\",\"x\":{2},\"y\":{3},\"width\":{4},\"height\":{5}}}",
                    pid, escaped, bounds.Left, bounds.Top, bounds.Right-bounds.Left, bounds.Bottom-bounds.Top);
            }

            static bool Capturable(IntPtr hwnd, int pid)
            {
                int affinity, current;
                const int unsafeStyles = 0x80000 | 0x20 | 0x200000; // layered, transparent, no redirection bitmap
                if (hwnd == IntPtr.Zero || hwnd != GetForegroundWindow() ||
                    GetWindowThreadProcessId(hwnd, out current) == 0 || current != pid ||
                    (GetWindowLongW(hwnd, -20) & unsafeStyles) != 0 ||
                    !GetWindowDisplayAffinity(hwnd, out affinity) || affinity != 0) return false;
                // An embedded child can be hosted by a different process.
                bool safe = true;
                EnumChildWindows(hwnd, delegate(IntPtr child, IntPtr unused) {
                    int owner;
                    if (IsWindowVisible(child) &&
                        (GetWindowThreadProcessId(child, out owner) == 0 || owner != pid)) safe = false;
                    return safe;
                }, IntPtr.Zero);
                return safe;
            }

            internal static string Capture(IntPtr hwnd, int pid, Rect bounds, out string reason)
            {
                reason = "unsafeWindow";
                if (!Capturable(hwnd, pid)) return null;
                reason = "geometryChanged";
                Rect area;
                var start = new Point();
                if (!GetClientRect(hwnd, out area) || !ClientToScreen(hwnd, ref start) ||
                    area.Right <= 0 || area.Bottom <= 0 || start.X < bounds.Left || start.Y < bounds.Top ||
                    start.X + (long)area.Right > bounds.Right || start.Y + (long)area.Bottom > bounds.Bottom)
                    return null;
                if (area.Right > 4096 || area.Bottom > 4096 || (long)area.Right * area.Bottom > 9000000) {
                    reason = "imageTooLarge";
                    return null;
                }
                double scale = Math.Min(1, Math.Min(1280.0 / area.Right, 720.0 / area.Bottom));
                int width = Math.Max(1, (int)(area.Right*scale)), height = Math.Max(1, (int)(area.Bottom*scale));
                // PrintWindow renders this HWND into a private bitmap even when
                // RDP does not expose a redirected DC. Never copy the screen.
                reason = "copyFailed";
                byte[] png = BoundedRender(delegate {
                    if (!Capturable(hwnd, pid)) return null;
                    return RenderClient(hwnd, area.Right, area.Bottom, width, height);
                });
                if (png == null) return null;
                reason = "unsafeWindow";
                if (!Capturable(hwnd, pid)) return null;
                if (png.Length > 1048576) { reason = "imageTooLarge"; return null; }
                reason = null;
                return String.Format(CultureInfo.InvariantCulture,
                    "{{\"width\":{0},\"height\":{1},\"mimeType\":\"image/png\",\"data\":\"{2}\"}}",
                    width, height, Convert.ToBase64String(png));
            }

            // An unresponsive app can block PrintWindow. Limit it to one
            // background operation per worker. A late frame is never delivered.
            static int rendering;
            static byte[] BoundedRender(Func<byte[]> render)
            {
                if (Interlocked.CompareExchange(ref rendering, 1, 0) != 0) return null;
                byte[] result = null;
                var thread = new Thread(delegate() {
                    try { result = render(); }
                    catch (Exception) { result = null; }
                    finally { Interlocked.Exchange(ref rendering, 0); }
                });
                thread.IsBackground = true;
                try { thread.Start(); }
                catch { Interlocked.Exchange(ref rendering, 0); throw; }
                return thread.Join(500) ? result : null;
            }

            static byte[] RenderClient(IntPtr hwnd, int w, int h, int width, int height)
            {
                IntPtr dc = CreateCompatibleDC(IntPtr.Zero);
                if (dc == IntPtr.Zero) return null;
                IntPtr client = IntPtr.Zero;
                try {
                    client = CreateBitmap(w, h, 1, 32, IntPtr.Zero);
                    if (client == IntPtr.Zero) return null;
                    IntPtr previous = SelectObject(dc, client);
                    if (previous == IntPtr.Zero) return null;
                    try {
                        if (!PatBlt(dc, 0, 0, w, h, 0x42)) return null; // BLACKNESS
                        if (!PrintWindow(hwnd, dc, 3)) return null; // PW_CLIENTONLY | PW_RENDERFULLCONTENT
                        IntPtr bitmap = Scale(dc, 0, 0, w, h, width, height);
                        if (bitmap == IntPtr.Zero) return null;
                        try { return EncodePng(bitmap); }
                        finally { DeleteObject(bitmap); }
                    } finally { SelectObject(dc, previous); }
                } finally {
                    DeleteDC(dc);
                    if (client != IntPtr.Zero) DeleteObject(client);
                }
            }

            static IntPtr Scale(IntPtr source, int x, int y, int w, int h, int width, int height)
            {
                IntPtr dc = CreateCompatibleDC(source);
                if (dc == IntPtr.Zero) return IntPtr.Zero;
                IntPtr bitmap = IntPtr.Zero;
                bool copied = false;
                try {
                    bitmap = CreateCompatibleBitmap(source, width, height);
                    if (bitmap == IntPtr.Zero) return IntPtr.Zero;
                    IntPtr previous = SelectObject(dc, bitmap);
                    if (previous == IntPtr.Zero) return IntPtr.Zero;
                    SetStretchBltMode(dc, 4); // HALFTONE
                    copied = StretchBlt(dc, 0, 0, width, height, source, x, y, w, h, 0x00CC0020);
                    SelectObject(dc, previous);
                    return copied ? bitmap : IntPtr.Zero;
                } finally {
                    DeleteDC(dc);
                    if (!copied && bitmap != IntPtr.Zero) DeleteObject(bitmap);
                }
            }

            // System.Drawing forwards to System.Drawing.Common on PowerShell 7.
            // Resolve only on demand so Add-Type and the Framework build share
            // the same source without adding SDK or compile-time dependencies.
            static byte[] EncodePng(IntPtr bitmap)
            {
                Type image = Type.GetType("System.Drawing.Image, System.Drawing", true);
                Type format = Type.GetType("System.Drawing.Imaging.ImageFormat, System.Drawing", true);
                object png = format.GetProperty("Png").GetValue(null, null);
                using (var output = new MemoryStream())
                using (var frame = (IDisposable)image.GetMethod("FromHbitmap", new[] {typeof(IntPtr)})
                    .Invoke(null, new object[] {bitmap})) {
                    image.GetMethod("Save", new[] {typeof(Stream), format}).Invoke(frame, new object[] {output, png});
                    return output.ToArray();
                }
            }
        }
    }

    internal sealed class StartupAttributes : IDisposable
    {
        private readonly List<IntPtr> values = new List<IntPtr>();
        internal readonly IntPtr List;

        internal StartupAttributes()
        {
            IntPtr bytes = IntPtr.Zero;
            Native.InitializeProcThreadAttributeList(IntPtr.Zero, 2, 0, ref bytes);
            if (bytes == IntPtr.Zero) throw Native.Error("Size startup attribute list");
            List = Marshal.AllocHGlobal(bytes);
            if (!Native.InitializeProcThreadAttributeList(List, 2, 0, ref bytes))
            {
                Exception error = Native.Error("InitializeProcThreadAttributeList");
                Marshal.FreeHGlobal(List);
                throw error;
            }
        }

        internal void Add(int attribute, params IntPtr[] handles)
        {
            int bytes = handles.Length * IntPtr.Size;
            IntPtr value = Marshal.AllocHGlobal(bytes);
            values.Add(value);
            Marshal.Copy(handles, 0, value, handles.Length);
            if (!Native.UpdateProcThreadAttribute(List, 0, (IntPtr)attribute, value, (IntPtr)bytes, IntPtr.Zero, IntPtr.Zero))
                throw Native.Error("UpdateProcThreadAttribute(" + attribute.ToString("X") + ")");
        }

        public void Dispose()
        {
            Native.DeleteProcThreadAttributeList(List);
            foreach (IntPtr value in values) Marshal.FreeHGlobal(value);
            Marshal.FreeHGlobal(List);
        }
    }

    internal static class Native
    {
        internal static Exception Error(string operation)
        {
            int code = Marshal.GetLastWin32Error();
            return new Win32Exception(code, operation + ": " + new Win32Exception(code).Message);
        }

        [StructLayout(LayoutKind.Sequential)]
        internal struct Accounting
        {
            internal long TotalUser, TotalKernel, PeriodUser, PeriodKernel;
            internal uint PageFaults, TotalProcesses, ActiveProcesses, TerminatedProcesses;
        }
        [StructLayout(LayoutKind.Sequential)]
        internal struct BasicLimits
        {
            internal long ProcessTime, JobTime;
            internal uint Flags;
            internal UIntPtr MinWorkingSet, MaxWorkingSet;
            internal uint ActiveProcessLimit;
            internal UIntPtr Affinity;
            internal uint PriorityClass, SchedulingClass;
        }
        [StructLayout(LayoutKind.Sequential)]
        internal struct ExtendedLimits
        {
            internal BasicLimits Basic;
            internal ulong ReadCalls, WriteCalls, OtherCalls, ReadBytes, WriteBytes, OtherBytes;
            internal UIntPtr ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
        }
        [StructLayout(LayoutKind.Sequential)]
        internal struct SecurityAttributes
        {
            internal int Size;
            internal IntPtr Descriptor;
            internal bool Inherit;
        }
        [StructLayout(LayoutKind.Sequential)]
        internal struct StartupInfo
        {
            internal int Size;
            internal IntPtr Reserved, Desktop, Title;
            internal uint X, Y, Width, Height, Columns, Rows, FillAttribute, Flags;
            internal ushort ShowWindow, ReservedSize;
            internal IntPtr ReservedBytes, Input, Output, Error;
        }
        [StructLayout(LayoutKind.Sequential)]
        internal struct StartupInfoEx
        {
            internal StartupInfo Info;
            internal IntPtr Attributes;
        }
        [StructLayout(LayoutKind.Sequential)]
        internal struct ProcessInfo
        {
            internal IntPtr Process, Thread;
            internal int ProcessId, ThreadId;
        }

        [DllImport("kernel32", SetLastError = true, ExactSpelling = true, CharSet = CharSet.Unicode)]
        internal static extern SafeFileHandle CreateJobObjectW(IntPtr attributes, string name);
        [DllImport("kernel32", SetLastError = true)]
        internal static extern bool SetInformationJobObject(SafeFileHandle job, int kind, ref ExtendedLimits limits, int bytes);
        [DllImport("kernel32", SetLastError = true)]
        internal static extern bool QueryInformationJobObject(SafeFileHandle job, int kind, out Accounting info, int bytes, IntPtr returned);
        [DllImport("kernel32", SetLastError = true)]
        internal static extern bool TerminateJobObject(SafeFileHandle job, uint code);
        [DllImport("kernel32", SetLastError = true, ExactSpelling = true, CharSet = CharSet.Unicode)]
        internal static extern SafeFileHandle CreateFileW(string file, uint access, uint share, ref SecurityAttributes attributes,
                                                         uint disposition, uint flags, IntPtr template);
        [DllImport("kernel32", SetLastError = true, ExactSpelling = true, CharSet = CharSet.Unicode)]
        internal static extern bool CreateProcessW(string executable, StringBuilder command, IntPtr processAttributes,
            IntPtr threadAttributes, bool inheritHandles, uint flags, IntPtr environment, string directory,
            ref StartupInfoEx startup, out ProcessInfo info);
        [DllImport("kernel32", SetLastError = true)]
        internal static extern uint ResumeThread(SafeFileHandle thread);
        [DllImport("kernel32", SetLastError = true)]
        internal static extern uint WaitForSingleObject(SafeFileHandle handle, uint timeout);
        [DllImport("kernel32", SetLastError = true)]
        internal static extern bool GetExitCodeProcess(SafeFileHandle process, out int code);
        [DllImport("kernel32", SetLastError = true)]
        internal static extern bool InitializeProcThreadAttributeList(IntPtr list, int count, uint flags, ref IntPtr bytes);
        [DllImport("kernel32", SetLastError = true)]
        internal static extern bool UpdateProcThreadAttribute(IntPtr list, uint flags, IntPtr attribute, IntPtr value,
            IntPtr bytes, IntPtr previous, IntPtr returned);
        [DllImport("kernel32")]
        internal static extern void DeleteProcThreadAttributeList(IntPtr list);
    }
}
