// Admission only. Never execute a candidate or load its imports during inspection.
// Match several independent signals. Unknown applications stay read-only.
using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography.X509Certificates;
using System.Text.RegularExpressions;
using System.Xml;
using Microsoft.Win32;

namespace RdpTest {
    internal static class StartupPolicy {
        static string Reason(string en, string zh) {
            return CultureInfo.CurrentUICulture.TwoLetterISOLanguageName == "zh" ? zh : en;
        }
        const RegexOptions Rules = RegexOptions.IgnoreCase | RegexOptions.CultureInvariant;
        static readonly Regex SystemImage = new Regex(
            @"microsoft|windowsapps|system32|winlogon|logonui|lsass|dwm\.exe|csrss|svchost|userinit|explorer\.exe|shellexperience|rdptest|rdp-test|startupfilter|startupmanager|" +
            @"\b(system|registry|smss|wininit|lsaiso|services|sihost|taskhostw|fontdrvhost|dllhost|conhost|runtimebroker|consent|mstsc|rdpclip|msmpeng|rdpdesktop|rdpcleanup|rdplaunch)\b", Rules);
        static readonly Regex SecurityImage = new Regex(
            @"security|protection|antivirus|anti.malware|firewall|defender|anticheat|hipstray|huorong|360safe|qihoo|kaspersky|avast|crowdstrike|sentinel|mcafee|\beset\b|vpn|credential|authenticator|password|smartcard|安全|防护|杀毒|火绒", Rules);
        static readonly Regex InputImage = new Regex(
            @"\bime\b|input.method|textinput|ctfmon|pinyin|sogou|sgtool|weasel|rime\.|输入法|拼音|搜狗", Rules);
        static readonly Regex HardwareImage = new Regex(
            @"driver|hardware|fan.?control|afterburner|hwinfo|nvidia|radeon|\bamd\b|advanced micro devices|intel\b|realtek|corsair|razer|steelseries|logitech|asustek|msi.?center|gigabyte|cooling|rgb.?control|power.?manage|驱动|风扇|显卡", Rules);
        internal static readonly Regex CommandHost = new Regex(
            @"\b(cmd|powershell(_ise)?|pwsh|wscript|cscript|mshta|rundll32|regsvr32|runas|sudo|mmc|reg|regedit|schtasks|taskmgr|msiexec|wsl|bash|sh|node|dotnet|javaw?|pythonw?[0-9.]*|ruby|perl|php)\b", Rules);
        static readonly Regex SpecialImage = new Regex(
            @"autohotkey|autoit|installer|updater|launcher|elevat|administra|service\.exe|wallpaper|管理器|更新程序", Rules);

        // The same categories explain a refusal in the editable and read-only lists.
        // Never expose command arguments, secrets or certificate contents in a label.
        internal static string Category(string identity) {
            if (Regex.IsMatch(identity,@"bitsumsessionagent|session agent for process.?lasso",Rules))
                return Reason("Process Lasso session agent","进程管理会话代理");
            if (Regex.IsMatch(identity,@"processlasso\.exe|process.?lasso management console",Rules))
                return Reason("Process Lasso interface","进程管理界面");
            if (Regex.IsMatch(identity,@"process.?lasso|bitsum",Rules))
                return Reason("Process management","进程管理组件");
            if (SecurityImage.IsMatch(identity)) return Reason("Security component","安全组件");
            if (HardwareImage.IsMatch(identity)) return Reason("Hardware or driver","硬件控制或驱动");
            if (InputImage.IsMatch(identity)) return Reason("Input method","输入法组件");
            if (CommandHost.IsMatch(identity)) return Reason("Command host","命令宿主");
            if (SystemImage.IsMatch(identity)) return Reason("System or RDP component","系统或 RDP 组件");
            if (SpecialImage.IsMatch(identity)) return Reason("Special startup component","启动器、服务或专用组件");
            return null;
        }

        static bool UnsafeText(string value) {
            return value.Any(c => Char.IsControl(c) || Char.GetUnicodeCategory(c) == UnicodeCategory.Format);
        }
        static bool OrdinarySwitches(string arguments) {
            if (String.IsNullOrEmpty(arguments)) return true;
            if (arguments.Length > 256 || UnsafeText(arguments)) return false;
            // Do not capture credentials, script bodies, URLs or external documents.
            foreach (var part in arguments.Split(new[]{' '},StringSplitOptions.RemoveEmptyEntries)) {
                if (!Regex.IsMatch(part, @"\A(?:/|--?)[a-z0-9_.-]{1,50}(?:=(?:true|false|[0-9]{1,5}))?\z", Rules) ||
                    Regex.IsMatch(part, "password|passwd|token|secret|api.?key|credential|auth|admin|elevat|exec|command|script|runas|service|install|update|driver", Rules))
                    return false;
            }
            return true;
        }
        static bool LocalImage(string exe) {
            if (String.IsNullOrEmpty(exe) || exe.Length >= 260 || UnsafeText(exe) ||
                !Regex.IsMatch(exe, @"\A[a-z]:\\[^:""%/<>?*|]+\.exe\z", Rules) ||
                Path.GetFullPath(exe) != exe || new DriveInfo(exe.Substring(0,3)).DriveType != DriveType.Fixed) return false;
            foreach (string root in new[]{Environment.GetFolderPath(Environment.SpecialFolder.Windows),
                    Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
                    AppDomain.CurrentDomain.BaseDirectory}) {
                if (String.IsNullOrEmpty(root) || exe.StartsWith(root.TrimEnd('\\')+"\\",StringComparison.OrdinalIgnoreCase)) return false;
            }
            string path = exe.Substring(0,3);
            foreach (var part in exe.Substring(3).Split('\\')) {
                if (part.Length == 0 || part != part.TrimEnd(' ','.')) return false;
                path = Path.Combine(path,part);
                if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0) return false;
            }
            return !File.Exists(exe+".manifest");
        }
        static bool DesktopImage(Stream stream) {
            using (var reader = new BinaryReader(stream,System.Text.Encoding.UTF8,true)) {
                if (reader.ReadUInt16() != 0x5a4d) return false;
                stream.Position = 60;
                int pe = reader.ReadInt32();
                if (pe < 64 || pe > stream.Length-94) return false;
                stream.Position = pe;
                if (reader.ReadUInt32() != 0x4550) return false;
                stream.Position = pe+20;
                if (reader.ReadUInt16() < 70 || (reader.ReadUInt16() & 0x2002) != 2) return false;
                int format = reader.ReadUInt16();
                stream.Position = pe+24+68;
                return (format == 0x10b || format == 0x20b) && reader.ReadUInt16() == 2; // WINDOWS_GUI
            }
        }
        [DllImport("kernel32.dll",CharSet=CharSet.Unicode,ExactSpelling=true)]
        static extern IntPtr LoadLibraryExW(string path,IntPtr file,int flags);
        [DllImport("kernel32.dll",ExactSpelling=true)] static extern IntPtr FindResourceW(IntPtr module,IntPtr name,IntPtr type);
        [DllImport("kernel32.dll")] static extern uint SizeofResource(IntPtr module,IntPtr resource);
        [DllImport("kernel32.dll")] static extern IntPtr LoadResource(IntPtr module,IntPtr resource);
        [DllImport("kernel32.dll")] static extern IntPtr LockResource(IntPtr data);
        [DllImport("kernel32.dll")] static extern bool FreeLibrary(IntPtr module);

        static bool AsInvoker(string exe) {
            foreach (string hive in new[]{"HKEY_CURRENT_USER","HKEY_LOCAL_MACHINE"}) {
                object layer = Registry.GetValue(hive+@"\Software\Microsoft\Windows NT\CurrentVersion\AppCompatFlags\Layers",exe,null);
                if (layer != null && Regex.IsMatch(layer.ToString(),"RUNASADMIN|RUNASHIGHEST",Rules)) return false;
            }
            IntPtr module = LoadLibraryExW(exe,IntPtr.Zero,0x60); // image resource, data file exclusive
            if (module == IntPtr.Zero) return false;
            try {
                IntPtr resource = FindResourceW(module,new IntPtr(1),new IntPtr(24));
                if (resource == IntPtr.Zero) return false;
                uint size = SizeofResource(module,resource);
                if (size == 0 || size > 1048576) return false;
                IntPtr loaded = LoadResource(module,resource);
                if (loaded == IntPtr.Zero) return false;
                IntPtr data = LockResource(loaded);
                if (data == IntPtr.Zero) return false;
                var bytes = new byte[size];
                Marshal.Copy(data,bytes,0,bytes.Length);
                return OrdinaryManifest(bytes);
            } finally { FreeLibrary(module); }
        }
        internal static bool OrdinaryManifest(byte[] bytes) {
            var doc = new XmlDocument {XmlResolver=null};
            using (var reader = XmlReader.Create(new MemoryStream(bytes),new XmlReaderSettings {
                DtdProcessing=DtdProcessing.Prohibit,XmlResolver=null,MaxCharactersInDocument=1048576 })) doc.Load(reader);
            var levels = doc.SelectNodes("//*[local-name()='requestedExecutionLevel']");
            if (levels.Count != 1) return false;
            var ns = new XmlNamespaceManager(doc.NameTable);
            // Framework csc uses v2 trustInfo with v3 privileges. Native apps also use all-v3 trustInfo.
            ns.AddNamespace("asm","urn:schemas-microsoft-com:asm.v1");
            ns.AddNamespace("b","urn:schemas-microsoft-com:asm.v2");
            ns.AddNamespace("a","urn:schemas-microsoft-com:asm.v3");
            var level = doc.SelectSingleNode("(/asm:assembly/a:trustInfo/a:security | /asm:assembly/b:trustInfo/b:security)" +
                "/a:requestedPrivileges/a:requestedExecutionLevel",ns) as XmlElement;
            return level != null && level.GetAttribute("level") == "asInvoker" &&
                (!level.HasAttribute("uiAccess") || level.GetAttribute("uiAccess") == "false");
        }

        [StructLayout(LayoutKind.Sequential)]
        struct FileSubject { public int Size; public IntPtr Path, File, Subject; }
        [StructLayout(LayoutKind.Sequential)]
        struct TrustData {
            public int Size;
            public IntPtr PolicyCallback, Client;
            public int UI, Revocation, Choice;
            public IntPtr File;
            public int Action;
            public IntPtr State, Url;
            public int Flags, Context;
            public IntPtr Signature;
        }
        [DllImport("wintrust.dll",ExactSpelling=true)]
        static extern int WinVerifyTrust(IntPtr window,ref Guid action,ref TrustData data);
        static bool TrustedFile(string exe) {
            Guid verify = new Guid("00aac56b-cd44-11d0-8cc2-00c04fc295ee");
            var file = new FileSubject { Size=Marshal.SizeOf(typeof(FileSubject)) };
            // WTD_UI_NONE, WTD_CHOICE_FILE, cache-only retrieval and no revocation fetch.
            var data = new TrustData { Size=Marshal.SizeOf(typeof(TrustData)), UI=2, Choice=1, Flags=0x1010 };
            try {
                file.Path = Marshal.StringToHGlobalUni(exe);
                data.File = Marshal.AllocHGlobal(file.Size);
                Marshal.StructureToPtr(file,data.File,false);
                return WinVerifyTrust(new IntPtr(-1),ref verify,ref data)==0;
            } finally {
                Marshal.FreeHGlobal(data.File);
                Marshal.FreeHGlobal(file.Path);
            }
        }

        public static string BlockReason(string name,string exe,string arguments) {
            try {
                if (String.IsNullOrWhiteSpace(name) || UnsafeText(name) || !LocalImage(exe))
                    return Reason("Unsafe or unavailable path","路径不安全或不可用");
                if (!OrdinarySwitches(arguments)) {
                    string kind = Category(name+" "+Path.GetFileName(exe));
                    return (kind==null ? "" : kind+" · ")+Reason("Unsupported startup parameters","启动参数不受支持");
                }
                using (var input = File.Open(exe,FileMode.Open,FileAccess.Read,FileShare.Read)) {
                    var info = FileVersionInfo.GetVersionInfo(exe);
                    string identity = String.Join(" ",name,exe,info.CompanyName,info.ProductName,info.FileDescription,
                        info.InternalName,info.OriginalFilename);
                    string category = Category(identity);
                    if (category!=null) return category;
                    if (String.IsNullOrWhiteSpace(info.CompanyName) || String.IsNullOrWhiteSpace(info.ProductName) ||
                        !String.Equals(info.OriginalFilename,Path.GetFileName(exe),StringComparison.OrdinalIgnoreCase) ||
                        !DesktopImage(input)) return Reason("Unrecognized desktop app","无法确认普通桌面程序");
                    if (!AsInvoker(exe)) return Reason("Privilege level or manifest","权限要求或清单不符合条件");
                    if (!TrustedFile(exe)) return Reason("Signature not verified offline","离线签名验证未通过");
                    using (var cert = X509Certificate.CreateFromSignedFile(exe)) {
                        if (String.IsNullOrWhiteSpace(cert.Subject) || Category(cert.Subject)!=null)
                            return Reason("Protected or unknown publisher","受保护或未知的发布者");
                    }
                }
                return null;
            } catch (Exception) { return Reason("Unable to verify application","无法核实程序身份"); }
        }
    }
}
