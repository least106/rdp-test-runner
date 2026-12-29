using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace SandboxLab {
    // Win32 desktop isolation is for the *viewer*. The test process runs inside the guest.
    public sealed class PrivateDisplay : IDisposable {
        [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
        struct Startup {
            public int Size;
            public string Reserved, Desktop, Title;
            public int X,Y,Width,Height,Columns,Rows,Color,Flags;
            public short Show,ReservedSize;
            public IntPtr ReservedData,Input,Output,Error;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct Created { public IntPtr Process, Thread; public uint Pid,Tid; }
        delegate bool Visit(IntPtr hwnd, IntPtr data);
        [DllImport("user32", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern IntPtr CreateDesktop(string name, IntPtr device, IntPtr mode, uint flags, uint access, IntPtr security);
        [DllImport("user32", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern IntPtr OpenDesktop(string name,uint flags,bool inherit,uint access);
        [DllImport("user32", SetLastError=true)] static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
        [DllImport("user32")] static extern bool CloseDesktop(IntPtr desktop);
        [DllImport("user32", SetLastError=true)] static extern bool EnumDesktopWindows(IntPtr desktop, Visit visitor, IntPtr data);
        [DllImport("user32")] static extern bool IsWindowVisible(IntPtr window);
        [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
        [DllImport("user32", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern bool GetUserObjectInformation(IntPtr h,int key,StringBuilder value,int size,out int needed);
        [DllImport("kernel32", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern bool CreateProcess(string app, StringBuilder args, IntPtr pa, IntPtr ta, bool inherit,
            uint flags, IntPtr env, string cwd, ref Startup si, out Created created);
        [DllImport("kernel32")] static extern bool CloseHandle(IntPtr handle);
        [DllImport("kernel32")] static extern uint GetCurrentProcessId();
        [DllImport("kernel32", SetLastError=true)] static extern bool ProcessIdToSessionId(uint pid,out uint session);
        [DllImport("kernel32", SetLastError=true)] static extern IntPtr OpenProcess(uint access,bool inherit,uint pid);
        [DllImport("kernel32", SetLastError=true)]
        static extern bool GetProcessTimes(IntPtr process,out long creation,out long exit,out long kernel,out long user);
        [DllImport("kernel32", CharSet=CharSet.Unicode, SetLastError=true)]
        static extern bool QueryFullProcessImageName(IntPtr process,uint flags,StringBuilder path,ref uint length);
        [DllImport("kernel32", SetLastError=true)] static extern bool TerminateProcess(IntPtr process, uint exit);
        [DllImport("kernel32", SetLastError=true)] static extern uint WaitForSingleObject(IntPtr handle, uint ms);

        IntPtr desktop, process;
        readonly string name;
        readonly bool recovered;
        public string DesktopName { get { return name; } }
        public uint Pid { get; private set; }
        public long CreationFileTime {
            get {
                long created,exit,kernel,user;
                if (!GetProcessTimes(process,out created,out exit,out kernel,out user)) throw new Win32Exception();
                return created;
            }
        }
        public bool Exited {
            get {
                if (process==IntPtr.Zero) return true;
                uint result=WaitForSingleObject(process,0);
                if (result!=0 && result!=258) throw new Win32Exception();
                return result==0;
            }
        }
        static string NameOf(IntPtr d) {
            var result=new StringBuilder(256);
            int length;
            if (d==IntPtr.Zero || !GetUserObjectInformation(d,2,result,512,out length)) throw new Win32Exception();
            return result.ToString();
        }
        public static void RequireDefault() {
            var current=OpenInputDesktop(0,false,1);
            if (current==IntPtr.Zero) throw new Win32Exception();
            try {
                if (!String.Equals(NameOf(current),"Default",StringComparison.OrdinalIgnoreCase))
                    throw new InvalidOperationException("The console is not on its normal input desktop.");
            } finally { CloseDesktop(current); }
        }
        static string Prefix(Guid id) { return "SandboxLab-"+id.ToString("N")+"-"; }
        static void CheckViewer(string exe,Guid id) {
            if (id==Guid.Empty || !File.Exists(exe) || Path.GetFullPath(exe)!=exe ||
                Path.GetFileName(exe)!="WindowsSandboxRemoteSession.exe")
                throw new ArgumentException("Expected the packaged Windows Sandbox viewer.");
        }
        public PrivateDisplay(string exe, Guid id) {
            RequireDefault();
            CheckViewer(exe,id);
            name=Prefix(id)+Guid.NewGuid().ToString("N");
            // DESKTOP_READOBJECTS | CREATEWINDOW | CREATEMENU | ENUMERATE | WRITEOBJECTS. No SWITCHDESKTOP.
            desktop=CreateDesktop(name,IntPtr.Zero,IntPtr.Zero,0,0xc7,IntPtr.Zero);
            if (desktop==IntPtr.Zero) throw new Win32Exception();
            try {
                var startup=new Startup { Size=Marshal.SizeOf(typeof(Startup)), Desktop=@"WinSta0\"+name };
                var args=new StringBuilder("\""+exe+"\" --id "+id.ToString("D"));
                Created child;
                // This client needs a normally displayed window on its private desktop.
                if (!CreateProcess(exe,args,IntPtr.Zero,IntPtr.Zero,false,0x08000000,IntPtr.Zero,
                       Path.GetDirectoryName(exe),ref startup,out child)) throw new Win32Exception();
                process=child.Process;
                Pid=child.Pid;
                CloseHandle(child.Thread);
            } catch { Dispose(); throw; }
        }
        PrivateDisplay(string desktopName,uint pid) {
            name=desktopName;
            Pid=pid;
            recovered=true;
        }
        // Reopen only the original object. A reused PID, missing desktop or ambiguous
        // window is not authority to close the process or to dispatch another task.
        public static PrivateDisplay Reopen(string exe,Guid id,uint pid,long creationFileTime,string desktopName) {
            CheckViewer(exe,id);
            string prefix=Prefix(id);
            Guid nonce;
            if (pid==0 || creationFileTime<=0 || desktopName==null ||
                !desktopName.StartsWith(prefix,StringComparison.Ordinal) || desktopName.Length!=prefix.Length+32 ||
                !Guid.TryParseExact(desktopName.Substring(prefix.Length),"N",out nonce) || nonce==Guid.Empty)
                throw new ArgumentException("Invalid saved viewer identity.");
            var view=new PrivateDisplay(desktopName,pid);
            // Keep this handle through CloseAfterStop. Never reopen by PID at shutdown.
            const uint synchronize=0x100000, queryLimited=0x1000, terminate=1;
            view.process=OpenProcess(synchronize|queryLimited|terminate,false,pid);
            if (view.process==IntPtr.Zero) {
                int error=Marshal.GetLastWin32Error();
                if (error==87) return null; // ERROR_INVALID_PARAMETER for a PID that no longer exists.
                throw new Win32Exception(error);
            }
            bool accepted=false;
            try {
                if (view.Exited) return null;
                uint own,target;
                if (!ProcessIdToSessionId(GetCurrentProcessId(),out own) || !ProcessIdToSessionId(pid,out target))
                    throw new Win32Exception();
                if (own==0 || own!=target || view.CreationFileTime!=creationFileTime)
                    throw new InvalidOperationException("Viewer session or creation time changed.");
                var path=new StringBuilder(32768);
                uint size=(uint)path.Capacity;
                if (!QueryFullProcessImageName(view.process,0,path,ref size)) throw new Win32Exception();
                if (!String.Equals(path.ToString(),exe,StringComparison.OrdinalIgnoreCase))
                    throw new InvalidOperationException("Viewer executable changed.");
                view.desktop=OpenDesktop(desktopName,0,false,0x41); // READOBJECTS | ENUMERATE
                if (view.desktop==IntPtr.Zero) throw new Win32Exception();
                if (!view.Visible()) throw new InvalidOperationException("Private viewer window not confirmed.");
                accepted=true;
                return view;
            } catch when (view.Exited) {
                return null;
            } finally {
                if (!accepted) view.Dispose();
            }
        }
        public bool Visible() {
            if (Exited) throw new InvalidOperationException("Sandbox viewer exited before completion.");
            RequireDefault();
            // Enumerate both desktops by handle. GetThreadDesktop for another
            // process can fail even when we can enumerate its visible windows.
            if (NameOf(desktop)!=name) throw new InvalidOperationException("Private desktop changed.");
            var input=OpenInputDesktop(0,false,1);
            if (input==IntPtr.Zero) throw new Win32Exception();
            try {
                if (NameOf(input)!="Default" || HasWindow(input,false))
                    throw new InvalidOperationException("Viewer isolation check failed.");
            } finally { CloseDesktop(input); }
            return HasWindow(desktop,true) && !Exited;
        }
        bool HasWindow(IntPtr handle, bool onlyVisible) {
            bool found=false;
            bool ok=EnumDesktopWindows(handle,delegate(IntPtr hwnd,IntPtr _) {
                uint owner;
                GetWindowThreadProcessId(hwnd,out owner);
                if (owner==Pid && (!onlyVisible || IsWindowVisible(hwnd))) found=true;
                return true;
            },IntPtr.Zero);
            // An empty private desktop during startup may return FALSE with ERROR_SUCCESS.
            if (!ok && (!onlyVisible || Marshal.GetLastWin32Error()!=0))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Cannot enumerate " + (onlyVisible?"private":"input") + " desktop.");
            return found;
        }
        public void CloseAfterStop() {
            // A failed connection can leave a modal dialog after the VM has gone.
            // Retain the validated handle and recheck a recovered window before closing it.
            if (Exited) return;
            if (WaitForSingleObject(process,4000)==258) {
                if (recovered && !Visible()) throw new InvalidOperationException("Cannot confirm recovered viewer.");
                if (!TerminateProcess(process,1) && !Exited) throw new Win32Exception();
            }
            if (WaitForSingleObject(process,3000)!=0) throw new InvalidOperationException("Viewer exit unconfirmed.");
        }
        public void Dispose() {
            if (process!=IntPtr.Zero) { CloseHandle(process); process=IntPtr.Zero; }
            if (desktop!=IntPtr.Zero) { CloseDesktop(desktop); desktop=IntPtr.Zero; }
        }
    }
}
