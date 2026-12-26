// Windows PowerShell / PowerShell 7 and the .NET Framework viewer. No installed COM wrappers are needed.
using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

namespace RdpTest {
    // A Win32 desktop protects the *viewer*. Tests still require a different WTS session.
    // Start the entire process here so even ActiveX-created threads inherit this desktop.
    public sealed class PrivateViewer : IDisposable {
        [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
        struct Startup {
            public int Size;
            public string Reserved, Desktop, Title;
            public int X, Y, Width, Height, Columns, Rows, Color, Flags;
            public short Show, ReservedSize;
            public IntPtr ReservedData, Input, Output, Error;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct ProcessInfo {
            public IntPtr Process, Thread;
            public int Id, ThreadId;
        }
        [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern IntPtr CreateDesktop(string name, IntPtr device, IntPtr mode, int flags, uint access, IntPtr security);
        [DllImport("user32.dll")] static extern bool CloseDesktop(IntPtr desktop);
        [DllImport("user32.dll", SetLastError=true)] static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
        [DllImport("user32.dll")] static extern IntPtr GetThreadDesktop(uint thread);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
        [DllImport("user32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern bool GetUserObjectInformation(IntPtr handle, int key, StringBuilder value, int size, out int length);
        [DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern bool CreateProcess(string program, StringBuilder command, IntPtr pa, IntPtr ta, bool inherit,
            uint flags, IntPtr env, string dir, ref Startup startup, out ProcessInfo process);
        [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
        [DllImport("kernel32.dll", SetLastError=true)] static extern uint WaitForSingleObject(IntPtr handle, uint milliseconds);

        IntPtr desktop, process;
        public bool Exited { get { return WaitForSingleObject(process, 0) == 0; } }
        static string Name(IntPtr desktop) {
            var value = new StringBuilder(256);
            int length;
            if (!GetUserObjectInformation(desktop, 2, value, value.Capacity * 2, out length)) throw new Win32Exception();
            return value.ToString();
        }
        public static void Check(string token) {
            var expected = "RdpTest-" + Guid.ParseExact(token, "N").ToString("N");
            if (Name(GetThreadDesktop(GetCurrentThreadId())) != expected)
                throw new InvalidOperationException("Viewer is not on its private desktop.");
            IntPtr input = OpenInputDesktop(0, false, 1);
            if (input == IntPtr.Zero) throw new Win32Exception();
            try {
                if (String.Equals(Name(input), expected, StringComparison.OrdinalIgnoreCase))
                    throw new InvalidOperationException("Refusing to use the input desktop.");
            } finally { CloseDesktop(input); }
        }
        public PrivateViewer(string directory, string token, bool checkOnly) {
            var name = "RdpTest-" + Guid.ParseExact(token, "N").ToString("N");
            string shell = Path.Combine(Path.GetFullPath(directory), "RdpDesktop.exe");
            if (!File.Exists(shell) || shell.Contains("\"")) throw new InvalidOperationException("Install or update the local desktop host first.");
            var args = new StringBuilder("\"" + shell + "\" " + (checkOnly ? "--check " : "--host ") + token);
            // READOBJECTS | CREATEWINDOW | CREATEMENU | WRITEOBJECTS. No switch requested.
            desktop = CreateDesktop(name, IntPtr.Zero, IntPtr.Zero, 0, 0x87, IntPtr.Zero);
            if (desktop == IntPtr.Zero) throw new Win32Exception();
            try {
                var startup = new Startup { Size=Marshal.SizeOf(typeof(Startup)), Desktop=@"WinSta0\" + name, Flags=1, Show=0 };
                ProcessInfo info;
                if (!CreateProcess(shell, args, IntPtr.Zero, IntPtr.Zero, false, 0x08000000, IntPtr.Zero,
                    directory, ref startup, out info)) throw new Win32Exception();
                process = info.Process;
                CloseHandle(info.Thread);
            } catch { Dispose(); throw; }
        }
        public void Dispose() {
            if (process != IntPtr.Zero) CloseHandle(process);
            if (desktop != IntPtr.Zero) CloseDesktop(desktop);
            process = desktop = IntPtr.Zero;
        }
    }

    public static class ChildSession {
        [DllImport("wtsapi32.dll", SetLastError=true)] static extern bool WTSIsChildSessionsEnabled(out bool enabled);
        [DllImport("wtsapi32.dll", SetLastError=true)] static extern bool WTSGetChildSessionId(out uint id);
        [DllImport("wtsapi32.dll", SetLastError=true)] static extern bool WTSLogoffSession(IntPtr server, int id, bool wait);
        [DllImport("wtsapi32.dll", SetLastError=true)]
        static extern bool WTSQuerySessionInformationW(IntPtr server, int id, int kind, out IntPtr data, out int size);
        [DllImport("wtsapi32.dll")] static extern void WTSFreeMemory(IntPtr data);
        [DllImport("kernel32.dll")] static extern uint WTSGetActiveConsoleSessionId();
        public static bool Enabled() {
            bool enabled;
            if (!WTSIsChildSessionsEnabled(out enabled)) throw new Win32Exception();
            return enabled;
        }
        public static int Id() {
            uint id;
            if (!WTSGetChildSessionId(out id)) {
                int error = Marshal.GetLastWin32Error();
                if (error == 1168) return -1; // ERROR_NOT_FOUND on a console without a child.
                throw new Win32Exception(error);
            }
            return id == UInt32.MaxValue ? -1 : checked((int)id);
        }
        // Windows may reserve a number after a failed sign-in. Never reuse an actual
        // session, including a disconnected one. The caller also checks WTS enumeration.
        public static bool Reserved(int id) {
            if (id <= 0) return false;
            try { Logon(id); return false; }
            catch (Win32Exception ex) { if (ex.NativeErrorCode == 2) return true; throw; }
        }
        // WTSINFOW ends with five LARGE_INTEGER times. Bind to this logon, not just an ID.
        public static long Logon(int id) {
            IntPtr data; int size;
            if (!WTSQuerySessionInformationW(IntPtr.Zero, id, 24, out data, out size)) throw new Win32Exception();
            try {
                if (data == IntPtr.Zero || size != 216 || Marshal.ReadInt32(data, 4) != id)
                    throw new InvalidOperationException("Unexpected WTSINFOW identity or layout.");
                return Marshal.ReadInt64(data, size - 16);
            } finally { WTSFreeMemory(data); }
        }
        internal static void End(int id, long logon) {
            if (id <= 0 || id == Process.GetCurrentProcess().SessionId || id == WTSGetActiveConsoleSessionId() ||
                id != Id() || logon <= 0 || Logon(id) != logon) throw new InvalidOperationException("Child session changed.");
            if (!WTSLogoffSession(IntPtr.Zero, id, false)) throw new Win32Exception();
        }
    }

    // COM declarations adapted from Anode's RdpInterop.cs, revision 9474787f.
    /*
MIT License

Copyright (c) 2026 skulitom

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
    */
    [ComImport, Guid("302D8188-0052-4807-806A-362B628F9AC5"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface Extended {
        void Set([MarshalAs(UnmanagedType.BStr)] string key, [In, MarshalAs(UnmanagedType.Struct)] ref object value);
        [return: MarshalAs(UnmanagedType.Struct)] object Get([MarshalAs(UnmanagedType.BStr)] string key);
    }
    [ComImport, Guid("4F6996D5-D7B1-412C-B0FF-063718566907"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface Prompts {
        void _VtblGap1_16();
        void Prompt([MarshalAs(UnmanagedType.VariantBool)] bool value);
        void _VtblGap2_25();
        void Save([MarshalAs(UnmanagedType.VariantBool)] bool value);
        void _VtblGap3_1();
        void Client([MarshalAs(UnmanagedType.VariantBool)] bool value);
        void _VtblGap4_15();
        void Allow([MarshalAs(UnmanagedType.VariantBool)] bool value);
    }

    // Optional and local only. Never turn a credential into a .NET string, a CLI argument or a job field.
    [ComImport, Guid("C1E6743A-41C1-4A74-832A-0DD06C1C7A0E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface LocalLogin {
        void SetPassword(IntPtr bstr);
        void _VtblGap1_8();
        void ResetPassword();
    }

    static class ChildLogin {
        const string Target = "rdp-test-runner/localhost";
        [StructLayout(LayoutKind.Sequential)]
        struct Credential {
            public uint Flags, Type;
            public IntPtr TargetName, Comment;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
            public int Length;
            public IntPtr Blob;
            public uint Persist, AttributeCount;
            public IntPtr Attributes, Alias, UserName;
        }
        [DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern bool CredRead(string target, uint type, uint flags, out IntPtr credential);
        [DllImport("advapi32.dll")] static extern void CredFree(IntPtr credential);
        [DllImport("oleaut32.dll")] static extern IntPtr SysAllocStringLen(IntPtr source, uint chars);

        internal static bool Apply(object control, Action<string,string> identify) {
            IntPtr buffer;
            if (!CredRead(Target, 1, 0, out buffer)) {
                int error = Marshal.GetLastWin32Error();
                if (error == 1168) return false;
                throw new Win32Exception(error);
            }
            IntPtr value = IntPtr.Zero;
            var credential = new Credential();
            try {
                credential = (Credential)Marshal.PtrToStructure(buffer, typeof(Credential));
                string account = Marshal.PtrToStringUni(credential.UserName);
                using (var user = System.Security.Principal.WindowsIdentity.GetCurrent()) {
                    if (!String.Equals(account, user.Name, StringComparison.OrdinalIgnoreCase))
                        throw new InvalidOperationException("The local runner credential must match the current DOMAIN\\user.");
                }
                if (credential.Length <= 0 || credential.Length % 2 != 0 || credential.Blob == IntPtr.Zero)
                    throw new InvalidOperationException("Invalid local runner credential.");
                string[] parts = account.Split('\\');
                if (parts.Length != 2) throw new InvalidOperationException("Expected DOMAIN\\user.");
                identify(parts[0], parts[1]);
                value = SysAllocStringLen(credential.Blob, (uint)credential.Length / 2);
                if (value == IntPtr.Zero) throw new OutOfMemoryException();
                ((LocalLogin)control).SetPassword(value);
                return true;
            } finally {
                if (value != IntPtr.Zero) Marshal.ZeroFreeBSTR(value);
                if (credential.Blob != IntPtr.Zero)
                    for (int i = 0; i < credential.Length; i++) Marshal.WriteByte(credential.Blob, i, 0);
                CredFree(buffer);
            }
        }
    }

    sealed class RdpControl : AxHost {
        public RdpControl() : base("A0C63C30-F08D-4AB4-907C-34905D770C7D") {}
        public object Instance { get { return GetOcx(); } }
    }

    public sealed class Viewer : Form {
        readonly RdpControl control = new RdpControl();
        readonly string token;
        object client;
        static readonly Guid EventInterface = new Guid("336D5562-EFA8-482E-8CB3-C5C0FC7A7DB6");
        int ownedId;
        long ownedLogon, earliest;
        public bool LoggedIn { get; private set; }
        public string Failure { get; private set; }

        protected override bool ShowWithoutActivation { get { return true; } }
        protected override CreateParams CreateParams {
            get {
                var cp = base.CreateParams;
                cp.ExStyle |= 0x08000080; // WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW
                return cp;
            }
        }
        static object Get(object obj, string name) {
            return obj.GetType().InvokeMember(name, BindingFlags.GetProperty, null, obj, null);
        }
        static void Set(object obj, string name, object value) {
            try { obj.GetType().InvokeMember(name, BindingFlags.SetProperty, null, obj, new object[] { value }); }
            catch (Exception ex) { throw new InvalidOperationException(name + ": " + ex.GetBaseException().Message, ex); }
        }
        void Call(string name) { client.GetType().InvokeMember(name, BindingFlags.InvokeMethod, null, client, null); }
        public Viewer(string hostToken) : this(hostToken, null) {}
        internal Viewer(string hostToken, string initialProgram) {
            token = hostToken;
            PrivateViewer.Check(token);
            ShowInTaskbar = false;
            FormBorderStyle = FormBorderStyle.None;
            StartPosition = FormStartPosition.Manual;
            Bounds = new Rectangle(-30000, -30000, 1920, 1080);
            ((ISupportInitialize)control).BeginInit();
            control.Dock = DockStyle.Fill;
            Controls.Add(control);
            ((ISupportInitialize)control).EndInit();
            Show(); // Only on the non-input desktop. Do not minimize the RDP control.
            Enabled = false;
            client = control.Instance;
            ComEventsHelper.Combine(client, EventInterface, 3, new Action(delegate { LoggedIn = true; }));
            ComEventsHelper.Combine(client, EventInterface, 4, new Action<int>(delegate(int code) {
                Failure = "RDP disconnected (" + code + ", extended " + Get(client, "ExtendedDisconnectReason") + ")." +
                    (code == 2055 ? " Check Windows child login or the optional rdp-test-runner/localhost credential." : "");
            }));
            ComEventsHelper.Combine(client, EventInterface, 10, new Action<int>(delegate(int code) { Failure = "RDP fatal error (" + code + ")."; }));
            Set(client, "Server", "localhost");
            Set(client, "DesktopWidth", 1920);
            Set(client, "DesktopHeight", 1080);
            Set(client, "ColorDepth", 32);
            object advanced = Get(client, "AdvancedSettings9");
            Set(advanced, "EnableCredSspSupport", true);
            var port = Microsoft.Win32.Registry.GetValue(
                @"HKEY_LOCAL_MACHINE\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp", "PortNumber", null);
            if (!(port is int) || (int)port < 1 || (int)port > 65535)
                throw new InvalidOperationException("Invalid local RDP listener port.");
            Set(advanced, "RDPPort", port);
            foreach (var key in new [] { "GrabFocusOnConnect", "EnableAutoReconnect", "RedirectClipboard",
                "RedirectDrives", "RedirectPrinters", "RedirectPorts", "RedirectSmartCards", "AudioCaptureRedirectionMode" })
                Set(advanced, key, false);
            var secured = Get(client, "SecuredSettings2");
            if (!String.IsNullOrEmpty(initialProgram)) {
                // Per-connection request only. Windows policy may keep the usual shell.
                Set(secured, "StartProgram", initialProgram);
            }
            Set(secured, "KeyboardHookMode", 0);
            Set(secured, "AudioRedirectionMode", 2);
            var prompts = (Prompts)client;
            prompts.Save(false);
            prompts.Allow(false);
            prompts.Client(false);
            prompts.Prompt(false);
            object yes = true;
            ((Extended)client).Set("ConnectToChildSession", ref yes);
            ((Extended)client).Set("IgnoreCursors", ref yes);
            // On supporting hosts, share the loopback frame buffer instead of copying it.
            try { ((Extended)client).Set("EnableFrameBufferRedirection", ref yes); }
            catch (COMException error) {
                if (error.ErrorCode != unchecked((int)0x80070057) && error.ErrorCode != unchecked((int)0x80004001)) throw;
            }
            CheckMode();
        }
        void CheckMode() {
            PrivateViewer.Check(token);
            if (!Object.Equals(((Extended)client).Get("ConnectToChildSession"), true) ||
                !Object.Equals(Get(client, "Server"), "localhost"))
                throw new InvalidOperationException("Local child mode unavailable.");
        }
        public void ConnectChild(int vacant) {
            CheckMode();
            if (!ChildSession.Enabled() || ChildSession.Id() != vacant || (vacant != -1 && !ChildSession.Reserved(vacant)) || earliest != 0)
                throw new InvalidOperationException("Child sessions are disabled or already occupied.");
            ChildLogin.Apply(client, delegate(string domain, string user) {
                Set(client, "Domain", domain);
                Set(client, "UserName", user);
                CheckMode();
            });
            CheckMode();
            earliest = DateTime.UtcNow.ToFileTimeUtc();
            Call("Connect");
        }
        public void Pump() {
            Application.DoEvents();
            if (Failure != null) throw new InvalidOperationException(Failure);
        }
        public bool Live(int id) {
            return Failure == null && LoggedIn && id > 0 && id == ChildSession.Id() && Convert.ToInt32(Get(client, "Connected")) == 1;
        }
        public void Claim(int id) {
            long logon = ChildSession.Logon(id);
            if (ownedId != 0 || earliest == 0 || logon < earliest || !Live(id))
                throw new InvalidOperationException("Cannot prove ownership of this login.");
            ownedId = id;
            ownedLogon = logon;
        }
        public void ReleaseChild() {
            Pump();
            if (!Live(ownedId)) throw new InvalidOperationException("Lost the managed connection.");
            ChildSession.End(ownedId, ownedLogon);
        }
        protected override void Dispose(bool disposing) {
            try {
                if (disposing && client != null) {
                    if (Convert.ToInt32(Get(client, "Connected")) != 0) Call("Disconnect");
                    if (Convert.ToInt32(Get(client, "Connected")) == 0) ((LocalLogin)client).ResetPassword();
                }
            } finally { client = null; base.Dispose(disposing); }
        }
    }
}
