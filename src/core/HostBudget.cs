using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Threading;

namespace SandboxLab {
    // One on-demand sample, no resident monitor or per-process enumeration.
    public sealed class HostBudget {
        public long FreeMiB {get; private set;}
        public long CommitFreeMiB {get; private set;}
        public int CpuPercent {get; private set;}
        private HostBudget() {}

        [StructLayout(LayoutKind.Sequential)]
        struct PerformanceInfo {
            public uint Size;
            public UIntPtr CommitTotal, CommitLimit, CommitPeak, PhysicalTotal, PhysicalAvailable;
            public UIntPtr SystemCache, KernelTotal, KernelPaged, KernelNonpaged, PageSize;
            public uint HandleCount, ProcessCount, ThreadCount;
        }

        [DllImport("kernel32", SetLastError=true)]
        static extern bool K32GetPerformanceInfo(out PerformanceInfo info, uint size);

        [DllImport("kernel32", SetLastError=true)]
        static extern bool GetSystemTimes(out long idle, out long kernel, out long user);

        // A coordinator started by a legacy caller may serve a newer ticket.
        // Keep the sampler compatible with the .NET Framework C# compiler.
        static long MiB(ulong pages, ulong pageSize) {
            return checked((long)pages * (long)pageSize) / (1024 * 1024);
        }

        public static HostBudget Sample() {
            return BeginSample().Finish();
        }

        public static CpuWindow BeginSample() { return new CpuWindow(); }

        // No background thread or sample shared between submissions. A slow
        // inventory must not dilute current load with stale measurements.
        public sealed class CpuWindow {
            readonly long idle, kernel, user;
            readonly System.Diagnostics.Stopwatch clock;
            internal CpuWindow() {
                if (!GetSystemTimes(out idle, out kernel, out user))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                clock=System.Diagnostics.Stopwatch.StartNew();
            }
            public HostBudget Finish() {
                long elapsed=clock.ElapsedMilliseconds;
                if (elapsed>500) return ReadFresh();
                if (elapsed<200) Thread.Sleep(200-(int)elapsed);
                return Read(idle,kernel,user);
            }
            static HostBudget ReadFresh() {
                var fresh=BeginSample();
                Thread.Sleep(200);
                return Read(fresh.idle,fresh.kernel,fresh.user);
            }
        }

        static HostBudget Read(long idle, long kernel, long user) {
            long idle2, kernel2, user2;
            if (!GetSystemTimes(out idle2, out kernel2, out user2))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            // Kernel time includes idle. Use deltas from the same pair of readings.
            long total=(kernel2-kernel)+(user2-user);
            long busy=total-(idle2-idle);
            if (total<=0 || kernel2<kernel || user2<user || busy<0 || busy>total)
                throw new InvalidOperationException("Inconsistent CPU time sample.");

            PerformanceInfo info;
            if (!K32GetPerformanceInfo(out info, (uint)Marshal.SizeOf(typeof(PerformanceInfo))))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            ulong size=info.PageSize.ToUInt64(), totalPages=info.PhysicalTotal.ToUInt64();
            ulong available=info.PhysicalAvailable.ToUInt64();
            ulong limit=info.CommitLimit.ToUInt64(), committed=info.CommitTotal.ToUInt64();
            if (size==0 || totalPages==0 || available>totalPages || limit==0 || committed>limit)
                throw new InvalidOperationException("Inconsistent host memory sample.");

            // System-wide headroom in pages, independent of the submitter's process limits.
            return new HostBudget {
                FreeMiB=MiB(available,size),
                CommitFreeMiB=MiB(limit-committed,size),
                CpuPercent=(int)Math.Round(100.0*busy/total)
            };
        }
    }
}
