namespace RdpTest {
    using System;
    using System.Diagnostics;
    using System.IO;
    using System.Threading;

    // Compiled separately into the limited worker and the confirmation helper.
    // Each check opens its own handles, recomputes every byte, and owns its
    // own buffers. There is no shared result across authorization boundaries.
    public sealed class ReviewFingerprints : IDisposable {
        public sealed class FileTiming {
            public long bytes;
            public double pathMs, versionMs, openMs, startMs, readMs, hashMs, wallMs;
            public double? cpuMs;
            public int reads, slowReads, slowHashes;
            public double maxReadMs, maxHashMs;
        }
        readonly System.Collections.Generic.List<FileStream> files = new System.Collections.Generic.List<FileStream>();
        readonly System.Collections.Generic.List<FileTiming> timings = new System.Collections.Generic.List<FileTiming>();
        public FileTiming[] Timings { get { return timings.ToArray(); } }
        public bool ParallelRead { get; private set; }
        long batchStart;
        bool started;

        static double Milliseconds(long ticks) {
            return Math.Round(ticks * 1000.0 / Stopwatch.Frequency, 3);
        }
        [System.Runtime.InteropServices.DllImport("kernel32.dll")]
        static extern IntPtr GetCurrentThread();
        [System.Runtime.InteropServices.DllImport("kernel32.dll")]
        static extern bool GetThreadTimes(IntPtr thread, out long created, out long ended, out long kernel, out long user);
        static long? CpuTime() {
            long created, ended, kernel, user;
            if (!GetThreadTimes(GetCurrentThread(), out created, out ended, out kernel, out user)) return null;
            return kernel + user;
        }
        const int LargeFile = 32*1024*1024;
        static readonly long SlowTicks = Stopwatch.Frequency/64; // ~16 ms, diagnostic only
        public void Add(string path, long pathTicks, long versionTicks) {
            if (started || files.Count >= 16) throw new InvalidOperationException("Invalid review target count.");
            var info = new FileTiming { pathMs=Milliseconds(pathTicks), versionMs=Milliseconds(versionTicks) };
            timings.Add(info);
            long start = Stopwatch.GetTimestamp();
            try {
                var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 1, FileOptions.SequentialScan);
                files.Add(file);
                info.bytes = file.Length;
            } finally { info.openMs=Milliseconds(Stopwatch.GetTimestamp()-start); }
        }

        // One complete, independent SHA-256 per handle. Only the byte buffer
        // can be reused. Timing information never includes paths or digests.
        string Read(int index, byte[] buffer) {
            FileStream file=files[index];
            FileTiming info=timings[index];
            long start=Stopwatch.GetTimestamp(), reads=0, hashes=0, total=0;
            long maxRead=0, maxHash=0;
            info.startMs=Milliseconds(start-batchStart);
            long? cpu=CpuTime();
            try {
                using (var sha=System.Security.Cryptography.IncrementalHash.CreateHash(System.Security.Cryptography.HashAlgorithmName.SHA256)) {
                    while (true) {
                        long before=Stopwatch.GetTimestamp();
                        int count=file.Read(buffer,0,buffer.Length);
                        long after=Stopwatch.GetTimestamp();
                        long read=after-before;
                        reads+=read;
                        maxRead=Math.Max(maxRead,read);
                        if (read>=SlowTicks) info.slowReads++;
                        if (count==0) break;
                        info.reads++;
                        sha.AppendData(buffer,0,count);
                        long hash=Stopwatch.GetTimestamp()-after;
                        hashes+=hash;
                        maxHash=Math.Max(maxHash,hash);
                        if (hash>=SlowTicks) info.slowHashes++;
                        total+=count;
                    }
                    if (total!=info.bytes || file.Length!=total) throw new IOException("Review target changed while reading.");
                    return BitConverter.ToString(sha.GetHashAndReset()).Replace("-","");
                }
            } finally {
                info.cpuMs=(CpuTime()-cpu)/10000.0;
                info.readMs=Milliseconds(reads);
                info.hashMs=Milliseconds(hashes);
                info.maxReadMs=Milliseconds(maxRead);
                info.maxHashMs=Milliseconds(maxHash);
                info.wallMs=Milliseconds(Stopwatch.GetTimestamp()-start);
            }
        }

        public string[] Compute() {
            if (started || files.Count==0) throw new InvalidOperationException("Expected fresh review files.");
            started=true;
            var results=new string[files.Count];
            // Start the longest streams first so a slow thread-pool wakeup
            // delays the smaller tail. Results stay in the original order.
            int large=0;
            var order=new int[files.Count];
            for (int i=0;i<order.Length;i++) {
                order[i]=i;
                if (timings[i].bytes>=LargeFile) large++;
            }
            ParallelRead=large>=2 && Environment.ProcessorCount>=4;
            if (ParallelRead) Array.Sort(order,(a,b)=>timings[b].bytes.CompareTo(timings[a].bytes));
            // Fewer synchronous reads and crypto calls on large files. No
            // process-wide pool tuning, thread priority or affinity changes.
            int block=large>0 ? 512*1024 : 128*1024;
            batchStart=Stopwatch.GetTimestamp();
            int cursor=-1;
            Action consume=delegate {
                byte[] buffer=new byte[block];
                int next;
                while ((next=Interlocked.Increment(ref cursor))<order.Length) {
                    int index=order[next];
                    results[index]=Read(index,buffer);
                }
            };
            if (ParallelRead) System.Threading.Tasks.Parallel.Invoke(consume,consume);
            else consume();
            return results;
        }
        public void Dispose() {
            started=true;
            foreach (var file in files) file.Dispose();
            files.Clear();
        }
    }
}
