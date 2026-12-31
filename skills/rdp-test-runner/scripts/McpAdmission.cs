using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Management.Automation;
using System.Management.Automation.Runspaces;
using System.Reflection;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;

namespace RdpTest;

// One lazy PowerShell session for the validated dual-lane admission commands.
// The installed CLI still owns the queue, all permission checks and dispatch.
internal sealed class McpAdmission(string entry, string root) : IDisposable
{
    internal readonly record struct Result(string Body, int Code, string Error = null);
    // Per RPC, never stored on a ticket. CPU and pauses include concurrent
    // requests in this process. Timer lateness is a symptom, not a diagnosis.
    internal sealed class Timing : IDisposable
    {
        const int IntervalMs = 250;
        readonly Stopwatch clock = Stopwatch.StartNew();
        readonly TimeSpan cpu = Environment.CpuUsage.TotalTime, pause = GC.GetTotalPauseDuration();
        readonly Timer timer;
        readonly long dispatch;
        long last, late;
        bool done;
        internal long PrepareMs;
        internal string Mode = "cli";

        internal Timing(long received)
        {
            dispatch = (long)Stopwatch.GetElapsedTime(received).TotalMilliseconds;
            timer = new Timer(Tick, null, IntervalMs, IntervalMs);
        }

        void Tick(object state)
        {
            lock (clock)
            {
                if (done) return;
                long now = clock.ElapsedMilliseconds;
                late = Math.Max(late, now - last - IntervalMs);
                last = now;
            }
        }

        internal long Elapsed => clock.ElapsedMilliseconds;

        internal JsonObject Snapshot()
        {
            lock (clock)
            {
                Tick(null);
                return new JsonObject {
                    ["mode"] = Mode, ["dispatchMs"] = dispatch, ["prepareMs"] = PrepareMs,
                    ["elapsedMs"] = last, ["maxTimerDelayMs"] = late,
                    ["processCpuMs"] = (long)(Environment.CpuUsage.TotalTime - cpu).TotalMilliseconds,
                    ["gcPauseMs"] = (long)(GC.GetTotalPauseDuration() - pause).TotalMilliseconds
                };
            }
        }

        public void Dispose()
        {
            lock (clock) done = true;
            timer.Dispose();
        }
    }
    const int IdleMs = 30000;
    readonly object gate = new();
    // PowerShell's member binder retains rules keyed by the type table, even
    // after a runspace closes. Share only the built-in metadata on this
    // connection. Each reopened session still gets fresh state and commands.
    TypeTable defaultTypes;
    Runspace space;
    Timer idle;
    long lastUse;
    string generation;
    bool retired, busy;
    static readonly AssemblyMetadataAttribute[] Compiled =
        typeof(McpAdmission).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>().ToArray();

    // Compiled types and the in-memory runner core outlive a disposed runspace.
    // After an upgrade use the original isolated CLI until the next MCP restart.
    // Open briefly, allowing the installer to replace a file during the read.
    string Generation()
    {
        using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
        foreach (string path in new[] { entry, Path.Combine(root,"Invoke-BackgroundTest.ps1"),
            Path.Combine(root,"RdpCore.dll"), Path.Combine(root,"LaneStore.cs"),
            Path.Combine(root,"HostBudget.cs"), Path.Combine(root,"JobProcess.cs") })
        {
            using var file = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete);
            byte[] digest = SHA256.HashData(file);
            if (path.EndsWith(".cs", StringComparison.OrdinalIgnoreCase) &&
                !Compiled.Any(a => a.Key == Path.GetFileName(path) && a.Value == Convert.ToHexString(digest)))
                return null;
            hash.AppendData(digest);
        }
        return Convert.ToHexString(hash.GetHashAndReset());
    }

    bool Prepare()
    {
        try
        {
            string current = Generation();
            if (current == null || (generation != null && current != generation)) { Dispose(); return false; }
            generation = current;
            if (space == null)
            {
                var state = InitialSessionState.CreateDefault2();
                state.Types.Clear();
                state.Types.Add(new SessionStateTypeEntry(defaultTypes ??= TypeTable.LoadDefaultTypeFiles()));
                space = RunspaceFactory.CreateRunspace(state);
                space.ThreadOptions = PSThreadOptions.ReuseThread;
                space.Open();
            }
            return true;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or RuntimeException or InvalidOperationException)
        {
            Dispose();
            return false;
        }
    }

    // Null means nothing was invoked. A concurrent caller can use its own
    // short-lived CLI without waiting for a slow inventory or an admission lock.
    internal async Task<Result?> TryInvoke(string action, JsonObject args, Timing timing, CancellationToken stop)
    {
        if (action is not ("plan" or "submit")) return null;
        lock (gate)
        {
            if (busy || retired) return null;
            busy = true;
        }
        try
        {
            bool warm = space != null;
            if (!Prepare()) return null;
            timing.Mode = warm ? "reused" : "new";
            timing.PrepareMs = timing.Elapsed;
            using var command = PowerShell.Create();
            command.Runspace = space;
            command.AddCommand(entry, useLocalScope:true).AddParameter("InstallRoot",root)
                .AddParameter("Action",action).AddParameter("McpInProcess");
            // BindTool has already checked the closed schema. No command text,
            // file name or program path is ever supplied by the caller.
            foreach (var field in args)
            {
                switch (field.Value.GetValueKind())
                {
                    case JsonValueKind.True: command.AddParameter(field.Key); break;
                    case JsonValueKind.False: break;
                    case JsonValueKind.String: command.AddParameter(field.Key,field.Value.GetValue<string>()); break;
                    case JsonValueKind.Number: command.AddParameter(field.Key,field.Value.GetValue<int>()); break;
                    default: throw new InvalidDataException();
                }
            }
            stop.ThrowIfCancellationRequested();
            var pending = command.InvokeAsync();
            using var cancel = stop.Register(() => command.StopAsync(null,null));
            using var output = await pending.ConfigureAwait(false);
            stop.ThrowIfCancellationRequested();
            if (command.HadErrors)
                return new Result(null,1,command.Streams.Error.Count == 0 ? "" : command.Streams.Error[0].ToString());
            if (output.Count != 2 || output[0]?.BaseObject is not string json || output[1]?.BaseObject is not int code)
                throw new InvalidDataException();
            return new Result(json,code);
        }
        catch (RuntimeException error)
        {
            stop.ThrowIfCancellationRequested();
            return new Result(null,1,error.Message);
        }
        finally
        {
            // Never replay an attempted call, including a failed reset.
            try { space?.ResetRunspaceState(); }
            catch (Exception) { Dispose(); }
            lock (gate)
            {
                busy = false;
                if (space != null)
                {
                    lastUse = Environment.TickCount64;
                    idle ??= new Timer(ReleaseIdle);
                    idle.Change(IdleMs, Timeout.Infinite);
                }
            }
        }
    }

    // One shot per burst. No poller, PS job or thread waiting between bursts.
    void ReleaseIdle(object state)
    {
        lock (gate)
        {
            if (busy || retired || space == null) return;
            long left = IdleMs - (Environment.TickCount64 - lastUse);
            if (left > 0) { idle.Change(left, Timeout.Infinite); return; }
            space.Dispose();
            space = null;
        }
        // Let go of temporary script and parsing buffers even when the stdio
        // loop stays idle. The loaded assemblies remain valid for the next burst.
        GC.Collect(2, GCCollectionMode.Aggressive, blocking:true, compacting:true);
    }

    public void Dispose()
    {
        lock (gate)
        {
            retired = true;
            idle?.Dispose();
            space?.Dispose();
            space = null;
        }
    }
}
