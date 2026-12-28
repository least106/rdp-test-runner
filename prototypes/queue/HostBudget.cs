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
            public nuint CommitTotal, CommitLimit, CommitPeak, PhysicalTotal, PhysicalAvailable;
            public nuint SystemCache, KernelTotal, KernelPaged, KernelNonpaged, PageSize;
            public uint HandleCount, ProcessCount, ThreadCount;
        }

        [DllImport("kernel32", SetLastError=true)]
        static extern bool K32GetPerformanceInfo(out PerformanceInfo info, uint size);

        [DllImport("kernel32", SetLastError=true)]
        static extern bool GetSystemTimes(out long idle, out long kernel, out long user);

        public static HostBudget Sample() {
            if (!GetSystemTimes(out long idle, out long kernel, out long user))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            Thread.Sleep(200);
            if (!GetSystemTimes(out long idle2, out long kernel2, out long user2))
                throw new Win32Exception(Marshal.GetLastWin32Error());

            // Kernel time includes idle. Use deltas from the same pair of readings.
            long total=(kernel2-kernel)+(user2-user);
            long busy=total-(idle2-idle);
            if (total<=0 || kernel2<kernel || user2<user || busy<0 || busy>total)
                throw new InvalidOperationException("Inconsistent CPU time sample.");

            if (!K32GetPerformanceInfo(out var info, (uint)Marshal.SizeOf<PerformanceInfo>()))
                throw new Win32Exception(Marshal.GetLastWin32Error());
            if (info.PageSize==0 || info.PhysicalTotal==0 || info.PhysicalAvailable>info.PhysicalTotal ||
                info.CommitLimit==0 || info.CommitTotal>info.CommitLimit)
                throw new InvalidOperationException("Inconsistent host memory sample.");

            // System-wide headroom in pages, independent of the submitter's process limits.
            long mib(nuint pages) => checked((long)pages*(long)info.PageSize)/(1024*1024);
            return new HostBudget {
                FreeMiB=mib(info.PhysicalAvailable),
                CommitFreeMiB=mib(info.CommitLimit-info.CommitTotal),
                CpuPercent=(int)Math.Round(100.0*busy/total)
            };
        }
    }
}
