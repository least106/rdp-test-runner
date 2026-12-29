using System;
using System.IO;
using System.Text.Json;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Threading;
using System.Runtime.InteropServices;
using System.Text;

namespace SandboxLab {
    public sealed class Ticket {
        public string Id {get;set;}
        public string Channel {get;set;}
        public string Requested {get;set;}
        public bool Portable {get;set;}
        public bool RequiresHost {get;set;}
        public string Network {get;set;}
        public string Load {get;set;}
        public int PeakMiB {get;set;}
        public int StartReserveMiB {get;set;}
        public string EffectiveLoad {get;set;}
        public string RouteReason {get;set;}
        public string Project {get;set;}
        public string Suite {get;set;}
        public string Snapshot {get;set;}
        public int SessionId {get;set;}
        public int Repeat {get;set;}
        public string VcRuntime {get;set;}
        public bool TraceQtShortcuts {get;set;}
        public bool CancelRequested {get;set;}
        public string SandboxApproval {get;set;}
        public int Origin {get;set;}
        public long OriginLogon {get;set;}
        public string Intent {get;set;}
        public long Sequence {get;set;}
        public DateTimeOffset QueuedAt {get;set;}
        public string State {get;set;}
        public string Reason {get;set;}
        public DateTimeOffset? ClaimedAt {get;set;}
        public DateTimeOffset? BlockedAt {get;set;}
        public string FirstBlock {get;set;}
        public bool Matches(Ticket other) {
            return other!=null && other.Id==Id && other.Channel==Channel && other.Intent==Intent &&
                other.Project==Project && other.Suite==Suite && other.Snapshot==Snapshot &&
                other.Origin==Origin && other.SessionId==SessionId && other.Repeat==Repeat && other.VcRuntime==VcRuntime &&
                other.TraceQtShortcuts==TraceQtShortcuts && other.SandboxApproval==SandboxApproval;
        }
    }

    // One short admission lock across channels. Never hold it while running a lab or invoking RDP.
    // Pending -> archive is a same-volume rename. Queue reads never enumerate history.
    public sealed class LaneStore {
        readonly string root;
        const string pending="pending", history="history";
        static void Plain(string path) {
            if ((File.GetAttributes(path)&FileAttributes.ReparsePoint)!=0)
                throw new IOException("Unexpected link in queue storage.");
        }
        public LaneStore(string parent,string sid) {
            if (String.IsNullOrEmpty(sid) || sid!=Path.GetFileName(sid) || !sid.StartsWith("S-1-"))
                throw new ArgumentException("Expected a local SID.");
            root=Path.Combine(parent,"queue",sid);
            foreach(var dir in new[]{parent,Path.Combine(parent,"queue"),root,Path.Combine(root,pending),Path.Combine(root,history)}) {
                Directory.CreateDirectory(dir);
                Plain(dir);
            }
        }
        string PathFor(string folder,string id) {
            Guid value;
            if(!Guid.TryParseExact(id,"N",out value) || id!=value.ToString("N") || value==Guid.Empty)
                throw new ArgumentException("Invalid request ID.");
            return Path.Combine(root,folder,id+".json");
        }
        FileStream TryLock(string name) {
            string path=Path.Combine(root,name+".lock");
            if(File.Exists(path)) Plain(path);
            try {return File.Open(path,FileMode.OpenOrCreate,FileAccess.ReadWrite,FileShare.None);}
            catch(IOException e) when ((e.HResult & 65535)==32) {return null;}
        }
        public FileStream Admission() { return Admission(5000); }
        public FileStream Admission(int timeoutMs) {
            if(timeoutMs<1 || timeoutMs>5000) throw new ArgumentOutOfRangeException(nameof(timeoutMs));
            var time=Stopwatch.StartNew();
            do {
                var handle=TryLock("admit");
                if(handle!=null) return handle;
                var left=timeoutMs-time.ElapsedMilliseconds;
                if(left<=0) break;
                Thread.Sleep((int)Math.Min(25L,left));
            }while(time.ElapsedMilliseconds<timeoutMs);
            throw new TimeoutException("Queue admission busy.");
        }
        // Separate from admission: queue reads must not wait for a native RDP submission.
        // A timed-out caller may leave a CLI running before its native ticket
        // is visible. The CLI itself holds the handoff handle until it exits.
        // If it hasn't opened the handle yet, invalidate its one-use intent
        // before resampling capacity. No history scan or PID timeout needed.
        public FileStream TryStart() {
            var gate=TryLock("start");
            if(gate==null) return null;
            try {
                using(var native=TryLock("native")) {
                    if(native==null) {gate.Dispose(); return null;}
                    if(native.Length>0) native.SetLength(0);
                }
                return gate;
            } catch {gate.Dispose(); throw;}
        }
        // Called only while holding the start lock for this exact submission.
        public void PrepareNative(string id) {
            PathFor(history,id);
            using(var native=TryLock("native")) {
                if(native==null || native.Length!=0) throw new IOException("Another native submission is pending.");
                var binding=Encoding.ASCII.GetBytes(id);
                native.Write(binding,0,binding.Length);
                native.Flush(true);
            }
        }
        public FileStream TryPump() {return TryLock("pump");}

        [StructLayout(LayoutKind.Sequential)]
        struct Startup {
            public int Size;
            public IntPtr Reserved,Desktop,Title;
            public int X,Y,Width,Height,Columns,Rows,Color,Flags;
            public short Show,ReservedSize;
            public IntPtr ReservedData,Input,Output,Error;
        }
        [StructLayout(LayoutKind.Sequential)]
        struct Created {public IntPtr Process,Thread; public uint Pid,Tid;}
        [DllImport("kernel32",CharSet=CharSet.Unicode,SetLastError=true)]
        static extern bool CreateProcess(string application,StringBuilder command,IntPtr pa,IntPtr ta,bool inherit,
            uint flags,IntPtr env,string cwd,ref Startup startup,out Created child);
        [DllImport("kernel32")] static extern bool CloseHandle(IntPtr handle);
        public void Wake(string scriptDirectory) {
            // Do not pass the submitter's redirected output, admission lock or other handles to the pump.
            // An inherited pipe delays EOF in PowerShell and MCP until the entire queue has drained.
            string shell=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),@"PowerShell\7\pwsh.exe");
            string entry=Path.Combine(Path.GetFullPath(scriptDirectory),"SandboxPump.ps1");
            Plain(entry);
            var command=new StringBuilder("\""+shell+"\" -NoProfile -NonInteractive -File \""+entry+"\"");
            var start=new Startup {Size=Marshal.SizeOf<Startup>()};
            Created child;
            if (!CreateProcess(shell,command,IntPtr.Zero,IntPtr.Zero,false,0x08000000,IntPtr.Zero,
                    Path.GetDirectoryName(entry),ref start,out child))
                throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
            CloseHandle(child.Thread);
            CloseHandle(child.Process);
        }
        Ticket ReadFrom(string area,string id) {
            string path=PathFor(area,id);
            if(!File.Exists(path)) return null;
            Plain(path);
            Ticket t;
            using(var file=File.OpenRead(path)) {
                if(file.Length>32768) throw new IOException("Oversize ticket.");
                t=JsonSerializer.Deserialize<Ticket>(file);
            }
            if(t==null || t.Id!=id || (t.Channel!="sandbox" && t.Channel!="rdp") ||
               t.Sequence<=0 || t.Origin<=0 || (area==pending && t.Channel!="sandbox"))
                throw new IOException("Invalid ticket.");
            return t;
        }
        public Ticket Find(string id) {return ReadFrom(pending,id) ?? ReadFrom(history,id);}
        // The pump calls this outside admission. On Windows even a reader with
        // delete sharing can block replacement of the destination by File.Move.
        public bool IsCancellationRequested(string id) {
            using(Admission()) {
                var ticket=Find(id) ?? throw new IOException("Missing cancellation ticket.");
                return ticket.CancelRequested;
            }
        }
        public Ticket[] Pending() {
            return Directory.EnumerateFiles(Path.Combine(root,pending),"*.json")
              .Select(path=>ReadFrom(pending,Path.GetFileNameWithoutExtension(path)))
              .OrderBy(t=>t.Sequence).ThenBy(t=>t.Id,StringComparer.Ordinal).ToArray();
        }
        void Write(string area,Ticket t,bool replace) {
            var dest=PathFor(area,t.Id);
            var temp=Path.Combine(root,Guid.NewGuid().ToString("N")+".tmp");
            var stream=File.Open(temp,FileMode.CreateNew,FileAccess.Write,FileShare.None);
            try {
                using(stream) {
                    stream.Write(JsonSerializer.SerializeToUtf8Bytes(t));
                    stream.Flush(true);
                }
                File.Move(temp,dest,replace);
            } catch {
                try { File.Delete(temp); } catch(IOException) {} catch(UnauthorizedAccessException) {}
                throw;
            }
        }
        public void Admit(Ticket t) {
            if(Find(t.Id)!=null) throw new InvalidOperationException("Request ID already bound.");
            Write(t.Channel=="sandbox"?pending:history,t,false);
        }
        // Called under admission. The pump may be sampling outside that lock.
        public void Cancel(Ticket ticket) {
            var saved=ReadFrom(pending,ticket.Id);
            if(!ticket.Matches(saved) || saved.Sequence!=ticket.Sequence ||
               (saved.State!="queued" && saved.State!="preparing" && saved.State!="running"))
                throw new InvalidOperationException("Sandbox is not cancellable.");
            saved.CancelRequested=true;
            Write(pending,saved,true);
        }
        // Under the admission lock, durably consume the right to start the native CLI.
        // A crash from here on is ambiguous. No receipt is NOT proof that a run is safe.
        public void MarkRdpDispatch(Ticket t, int reserveMiB) {
            var saved=ReadFrom(history,t.Id);
            if(t.Channel!="rdp" || !t.Matches(saved) || t.Sequence!=saved.Sequence ||
               saved.State!="reserved" || saved.ClaimedAt.HasValue || reserveMiB<0 ||
               saved.OriginLogon!=t.OriginLogon || saved.QueuedAt!=t.QueuedAt)
                throw new InvalidOperationException("RDP reservation changed or already consumed.");
            saved.State="dispatching";
            saved.ClaimedAt=DateTimeOffset.UtcNow;
            saved.StartReserveMiB=reserveMiB;
            Write(history,saved,true);
            t.State=saved.State;
            t.ClaimedAt=saved.ClaimedAt;
            t.StartReserveMiB=reserveMiB;
        }
        public void SetHead(Ticket t,bool retire) {
            var head=Pending().FirstOrDefault();
            if(!t.Matches(head) || t.Sequence!=head.Sequence || t.OriginLogon!=head.OriginLogon)
                throw new InvalidOperationException("Not the queue head.");
            if(head.CancelRequested) {
                if (!head.ClaimedAt.HasValue && (t.State=="preparing" || t.State=="running"))
                    throw new OperationCanceledException("Cancelled before claim.");
                t.CancelRequested=true;
            }
            Write(pending,t,true);
            if(retire) File.Move(PathFor(pending,t.Id),PathFor(history,t.Id));
        }
    }
}
