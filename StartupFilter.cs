// One immutable description per pre-existing login item. The identifier in
// Run (or in the shortcut) binds both the original command and its backup.
using System;
using System.Diagnostics;
using System.IO;
using System.Runtime.Serialization;
using System.Runtime.Serialization.Json;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using Microsoft.Win32;

[assembly: System.Reflection.AssemblyVersion("0.3.14.0")]

namespace RdpTest {
    [DataContract]
    sealed class StartupRecord {
        internal const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
        [DataMember] public int Version {get;set;}
        [DataMember] public string Sid {get;set;}
        [DataMember] public string Source {get;set;}
        [DataMember] public string Name {get;set;}
        [DataMember] public string Image {get;set;}
        [DataMember] public string ImageHash {get;set;}
        [DataMember] public string Arguments {get;set;}
        [DataMember] public string Directory {get;set;}
        [DataMember] public string Command {get;set;}
        [DataMember] public string OriginalLink {get;set;}

        internal static string Hex(byte[] bytes) {
            return BitConverter.ToString(bytes).Replace("-","").ToLowerInvariant();
        }
        internal static string Digest(byte[] bytes) {
            using (var sha=SHA256.Create()) return Hex(sha.ComputeHash(bytes));
        }
        internal static string FileHash(string path) {
            using (var sha=SHA256.Create())
            using (var file=File.OpenRead(path)) return Hex(sha.ComputeHash(file));
        }
        internal static string User() {
            using (var user=WindowsIdentity.GetCurrent()) return user.User.Value;
        }
        internal static bool Local(string path) {
            if (String.IsNullOrEmpty(path) || !Regex.IsMatch(path,@"\A[A-Za-z]:\\[^:""\x00-\x1f]+\z") ||
                Path.GetFullPath(path)!=path || new DriveInfo(path.Substring(0,3)).DriveType!=DriveType.Fixed)
                return false;
            for (string p=path; p.Length>3; p=Path.GetDirectoryName(p))
                if ((File.GetAttributes(p)&FileAttributes.ReparsePoint)!=0) return false;
            return true;
        }
        internal static byte[] Read(string path) {
            if (!Local(path)) throw new IOException("Expected a local file without links.");
            using (var file=File.OpenRead(path)) {
                if (file.Length>1024*1024) throw new InvalidDataException("Oversized startup file.");
                using (var reader=new BinaryReader(file)) return reader.ReadBytes((int)file.Length);
            }
        }
        internal byte[] Bytes() {
            using (var buffer=new MemoryStream()) {
                new DataContractJsonSerializer(typeof(StartupRecord)).WriteObject(buffer,this);
                return buffer.ToArray();
            }
        }
        internal static StartupRecord Load(string folder,string id,string sid) {
            if (!Regex.IsMatch(id,@"\A[0-9a-f]{64}\z")) throw new InvalidDataException("Invalid startup ID.");
            foreach (string suffix in new[]{".json",".backup.json"}) {
                var path=Path.Combine(folder,id+suffix);
                if (!File.Exists(path)) continue;
                byte[] bytes;
                try { bytes=Read(path); }
                catch (IOException) { continue; }
                catch (InvalidDataException) { continue; }
                catch (UnauthorizedAccessException) { continue; }
                if (Digest(bytes)!=id) continue;
                using (var data=new MemoryStream(bytes)) {
                    var item=(StartupRecord)new DataContractJsonSerializer(typeof(StartupRecord)).ReadObject(data);
                    if (item.Version!=1 || item.Sid!=sid || String.IsNullOrEmpty(item.Name) ||
                        (item.Source!="Run" && item.Source!="Startup") ||
                        String.IsNullOrEmpty(item.Image) || !item.Image.EndsWith(".exe",StringComparison.OrdinalIgnoreCase) ||
                        (item.Source=="Startup" && (item.Name!=Path.GetFileName(item.Name) ||
                         !item.Name.EndsWith(".lnk",StringComparison.OrdinalIgnoreCase)))) break;
                    return item;
                }
            }
            throw new InvalidDataException("Missing or invalid original startup record.");
        }
        internal static string RunCommand(string root,string id) {
            return "\"" + Path.Combine(root,"StartupFilter.exe") + "\" " + id;
        }
    }

#if !STARTUP_MANAGER
    static class StartupFilter {
        // Only accept the ID of a still-registered login item for this user.
        // There is no path, command-line or elevation option.
        static bool Bound(StartupRecord record,string id,string root,string folder) {
            if (record.Source=="Run") {
                using (var run=Registry.CurrentUser.OpenSubKey(StartupRecord.RunKey)) {
                    return run!=null && run.GetValue(record.Name) as string==StartupRecord.RunCommand(root,id) &&
                        run.GetValueKind(record.Name)==RegistryValueKind.String;
                }
            }
            string startup=Environment.GetFolderPath(Environment.SpecialFolder.Startup);
            if (String.IsNullOrEmpty(startup)) return false;
            return StartupRecord.Digest(StartupRecord.Read(Path.Combine(startup,record.Name)))==
                   StartupRecord.Digest(StartupRecord.Read(Path.Combine(folder,id+".lnk")));
        }
        [STAThread]
        static int Main(string[] args) {
            if (args.Length!=1) return 2;
            try {
                using (var user=WindowsIdentity.GetCurrent()) {
                    if (new WindowsPrincipal(user).IsInRole(WindowsBuiltInRole.Administrator)) return 2;
                }
                string root=AppDomain.CurrentDomain.BaseDirectory;
                string folder=Path.Combine(root,"startup");
                string id=args[0];
                var record=StartupRecord.Load(folder,id,StartupRecord.User());
                if (!Bound(record,id,root,folder) || !StartupRecord.Local(record.Image) ||
                    (!String.IsNullOrEmpty(record.Directory) && !StartupRecord.Local(record.Directory)) ||
                    String.Equals(record.Image,Path.Combine(root,"StartupFilter.exe"),StringComparison.OrdinalIgnoreCase))
                    return 2;
                try {
                    if (StartupIdentity.Skip(Path.Combine(folder,id+".skip.json"),delegate {
                        return StartupRecord.FileHash(record.Image)==record.ImageHash;
                    })) return 0;
                } catch (Exception) { /* No reliable session proof. Preserve the original login behavior. */ }
                var start=new ProcessStartInfo(record.Image,record.Arguments) { UseShellExecute=false };
                if (!String.IsNullOrEmpty(record.Directory)) start.WorkingDirectory=record.Directory;
                using (var program=Process.Start(start)) return program==null ? 1 : 0;
            } catch (Exception) { return 1; }
        }
    }
#endif
}
