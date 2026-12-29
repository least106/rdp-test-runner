using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;

// Only runs inside the guest. The default WDAG login may be an administrator.
// Drop Administrators, disable privileges and lower integrity before reading a suite.
internal static class GuestToken {
    [StructLayout(LayoutKind.Sequential)] struct Sid { public IntPtr Value; public uint Attributes; }
    [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]
    struct Startup {
        public int Size; public string Reserved,Desktop,Title;
        public int X,Y,Width,Height,Columns,Rows,Color,Flags;
        public short Show,ReservedSize; public IntPtr Data,Input,Output,Error;
    }
    [StructLayout(LayoutKind.Sequential)] struct Child { public IntPtr Process,Thread; public int Id,ThreadId; }
    [DllImport("advapi32",SetLastError=true)]
    static extern bool CreateRestrictedToken(IntPtr token,uint flags,int count,ref Sid disabled,
        int privileges,IntPtr remove,int limits,IntPtr restrict,out IntPtr limited);
    [DllImport("advapi32",SetLastError=true)]
    static extern bool SetTokenInformation(IntPtr token,int key,ref Sid data,int size);
    [DllImport("advapi32",SetLastError=true)]
    static extern bool GetTokenInformation(IntPtr token,int key,IntPtr data,int size,out int used);
    [DllImport("advapi32",CharSet=CharSet.Unicode,SetLastError=true)]
    static extern bool CreateProcessAsUser(IntPtr token,string app,StringBuilder command,IntPtr pa,IntPtr ta,
        bool inherit,int flags,IntPtr env,string cwd,ref Startup startup,out Child process);
    [DllImport("kernel32")] static extern bool CloseHandle(IntPtr handle);

    static Sid Allocate(SecurityIdentifier id,uint flags) {
        byte[] bytes=new byte[id.BinaryLength];
        id.GetBinaryForm(bytes,0);
        IntPtr memory=Marshal.AllocHGlobal(bytes.Length);
        Marshal.Copy(bytes,0,memory,bytes.Length);
        return new Sid { Value=memory,Attributes=flags };
    }
    public static string Integrity(WindowsIdentity user) {
        IntPtr memory=Marshal.AllocHGlobal(256);
        try {
            int size;
            if(!GetTokenInformation(user.Token,25,memory,256,out size)) throw new Win32Exception();
            return new SecurityIdentifier(Marshal.ReadIntPtr(memory)).Value;
        } finally { Marshal.FreeHGlobal(memory); }
    }
    // Sandbox starts with Administrators and SYSTEM as the full-access
    // principals in its default DACL. After dropping Administrators the console
    // host must still be able to open this guest user's own child objects.
    // Only new objects created with this limited token receive this default.
    static void SetGuestDefaultAcl(IntPtr token,SecurityIdentifier user) {
        var descriptor=new System.Security.AccessControl.RawSecurityDescriptor(
            "D:(A;;GA;;;SY)(A;;GA;;;"+user.Value+")");
        var acl=descriptor.DiscretionaryAcl;
        var bytes=new byte[acl.BinaryLength];
        acl.GetBinaryForm(bytes,0);
        var memory=Marshal.AllocHGlobal(bytes.Length);
        try {
            Marshal.Copy(bytes,0,memory,bytes.Length);
            var value=new Sid {Value=memory};
            if(!SetTokenInformation(token,6,ref value,IntPtr.Size)) throw new Win32Exception();
        } finally { Marshal.FreeHGlobal(memory); }
    }
    public static void StartLimited(WindowsIdentity user) {
        var admins=Allocate(new SecurityIdentifier(WellKnownSidType.BuiltinAdministratorsSid,null),0);
        var medium=new SecurityIdentifier("S-1-16-8192");
        var label=Allocate(medium,0x20);
        IntPtr token=IntPtr.Zero;
        try {
            if(!CreateRestrictedToken(user.Token,1,1,ref admins,0,IntPtr.Zero,0,IntPtr.Zero,out token))
                throw new Win32Exception();
            if(!SetTokenInformation(token,25,ref label,Marshal.SizeOf(typeof(Sid))+medium.BinaryLength))
                throw new Win32Exception();
            SetGuestDefaultAcl(token,user.User);
            const string path=@"C:\LabInput\SandboxGuest.exe";
            var startup=new Startup{Size=Marshal.SizeOf(typeof(Startup))};
            Child child;
            if(!CreateProcessAsUser(token,path,new StringBuilder(path+" --limited"),IntPtr.Zero,IntPtr.Zero,
                false,0,IntPtr.Zero,@"C:\LabInput",ref startup,out child)) throw new Win32Exception();
            CloseHandle(child.Thread);
            CloseHandle(child.Process);
        } finally {
            if(token!=IntPtr.Zero) CloseHandle(token);
            Marshal.FreeHGlobal(admins.Value);
            Marshal.FreeHGlobal(label.Value);
        }
    }
}
