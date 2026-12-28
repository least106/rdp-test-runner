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
        internal long OwnedConnection { get; private set; }
        internal bool? PersistentCacheBefore { get; private set; }
        internal bool? PersistentCache { get; private set; }
        internal bool? FrameBufferRequested { get; private set; }
        internal bool ShellRequested { get; private set; }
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
        static bool OptionalSetting(Exception ex) {
            var cause = ex.GetBaseException();
            int hr = cause.HResult;
            return cause is MissingMemberException || (cause is COMException &&
                (hr == unchecked((int)0x80020003) || hr == unchecked((int)0x80020006) ||
                 hr == unchecked((int)0x80070057) || hr == unchecked((int)0x80004001)));
        }
        void ConfigureGraphics(object advanced) {
            // This is the persistent bitmap file, not the negotiated graphics cache.
            try {
                PersistentCacheBefore = Convert.ToInt32(Get(advanced, "BitmapPersistence")) != 0;
                Set(advanced, "BitmapPersistence", 0);
                PersistentCache = Convert.ToInt32(Get(advanced, "BitmapPersistence")) != 0;
            } catch (Exception ex) { if (!OptionalSetting(ex)) throw; }
            // Read-back only confirms the local request, not server negotiation.
            try {
                object share = true;
                ((Extended)client).Set("EnableFrameBufferRedirection", ref share);
                FrameBufferRequested = Object.Equals(((Extended)client).Get("EnableFrameBufferRedirection"), true);
            } catch (Exception ex) { if (!OptionalSetting(ex)) throw; }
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
            ConfigureGraphics(advanced);
            if (!String.IsNullOrEmpty(initialProgram)) {
                // Apply last, to the child connection only. Do not modify a logon policy.
                Set(secured, "WorkDir", AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\'));
                Set(secured, "StartProgram", initialProgram);
                ShellRequested = Object.Equals(Get(secured, "StartProgram"), initialProgram);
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
            ConnectChecked(delegate {
                if (!ChildSession.Enabled() || ChildSession.Id()!=vacant || (vacant!=-1 && !ChildSession.Reserved(vacant)))
                    throw new InvalidOperationException("Child sessions are disabled or already occupied.");
            });
        }
        internal void ConnectChecked(Action validate) {
            CheckMode();
            if (earliest!=0) throw new InvalidOperationException("Connection attempt already made.");
            validate();
            ChildLogin.Apply(client, delegate(string domain, string user) {
                Set(client, "Domain", domain);
                Set(client, "UserName", user);
                CheckMode();
            });
            CheckMode();
            validate();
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
        public long Claim(int id) {
            var link = ChildSession.Link(id);
            long logon = link.Logon;
            if (ownedId != 0 || earliest == 0 || logon < earliest || !Live(id))
                throw new InvalidOperationException("Cannot prove ownership of this login.");
            ownedId = id;
            ownedLogon = logon;
            OwnedConnection = link.Connected;
            return ownedLogon;
        }
        internal long ClaimRestored(int id,long expected,long previous) {
            var link=ChildSession.Link(id);
            if (ownedId!=0 || earliest==0 || expected<=0 || previous<=0 || link.Logon!=expected ||
                link.State!=0 || link.Connected<=previous || !Live(id))
                throw new InvalidOperationException("Original login not confirmed. No logoff requested.");
            ownedId=id;
            ownedLogon=expected;
            OwnedConnection=link.Connected;
            return link.Connected;
        }
        public void ReleaseChild() {
            Pump();
            if (!Live(ownedId)) throw new InvalidOperationException("Lost the managed connection.");
            ChildSession.End(ownedId, ownedLogon, OwnedConnection);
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
