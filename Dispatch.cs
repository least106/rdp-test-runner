namespace RdpTest {
    using System;
    using System.Diagnostics;
    using System.IO;
    using System.Threading;

    public delegate string RunTask(string id, int flags, int session, string sid);

    public sealed class DispatchReceipt {
        public string time, instance, error;
    }

    public sealed class DispatchRequest {
        public string Id, Kind, Mode, RequestId, Submitter, TargetSid;
        public int Origin, Target;
        public bool AllowCurrent, Interactive, Managed, RequireApproval;

        public void Validate(int session, string caller, string worker) {
            if (!QueueStore.ValidId(Id) || Id != RequestId || Kind != Mode ||
                (Mode != "probe" && Mode != "run" && Mode != "review") ||
                Origin <= 0 || Origin != session || Target <= 0 || Target == Origin ||
                TargetSid != worker || Submitter != caller || AllowCurrent ||
                (Mode == "review" && (!Interactive || Managed || RequireApproval)))
                throw new InvalidDataException("Unexpected queued identity.");
        }

        public void CheckOwner(string account, string expected, bool managed, string token, string expectedToken) {
            if (!String.Equals(account, expected, StringComparison.OrdinalIgnoreCase))
                throw new InvalidOperationException("The target account changed while queued.");
            if (managed != Managed || (managed && (Interactive || String.IsNullOrEmpty(token) || token != expectedToken)))
                throw new InvalidOperationException("Desktop ownership changed while queued.");
        }

        // The request is the durable point of no return. A lost COM reply or a
        // failed receipt write must never cause a second RunEx call.
        public DispatchReceipt Publish(string inbox, Action<string> persist, RunTask start) {
            if (!QueueStore.ValidId(Id)) throw new InvalidDataException("Invalid dispatch ID.");
            var prefix = Path.Combine(inbox, Id);
            if (File.Exists(prefix + ".cancel")) throw new OperationCanceledException("Cancelled before dispatch.");
            if (File.Exists(prefix + ".json")) throw new InvalidOperationException("Request already dispatched.");
            persist(DateTimeOffset.UtcNow.ToString("o"));
            if (!File.Exists(prefix + ".json")) throw new IOException("Request not persisted.");
            var receipt = new DispatchReceipt { time = DateTimeOffset.UtcNow.ToString("o") };
            try {
                // TASK_RUN_USE_SESSION_ID | TASK_RUN_USER_SID. Never supply a path or command.
                receipt.instance = start(Id, 12, Target, TargetSid);
            } catch (Exception error) { receipt.error = error.GetBaseException().Message; }
            return receipt;
        }
    }

    // One transient coordinator for each submitting session with pending work.
    // The file system is authoritative. Notifications only shorten the next wait.
    public static class Scheduler {
        public static bool Available(bool busy, string sharedLock) {
            if (busy) return false;
            if (String.IsNullOrEmpty(sharedLock)) return true;
            try { using (File.Open(sharedLock, FileMode.Open, FileAccess.Read, FileShare.None)) return true; }
            catch (IOException ex) {
                int code = ex.HResult & 65535;
                if (code == 32 || code == 33) return false;
                throw;
            }
        }

        public static bool CanStart(string inbox, Ticket[] turns, string id, Func<bool> available) {
            return (turns.Length == 0 || (turns[0].Id == id && !turns[0].Reserved && !turns[0].Published &&
                !turns[0].Local)) && !QueueStore.Paused(inbox) && available();
        }
        public static Ticket Coordinator(Ticket[] turns, int origin) {
            foreach (var t in turns)
                if (t.WaitingFor(origin, t.Owner, t.Started) && QueueStore.Alive(t.Owner, t.Started)) return t;
            return null;
        }
        public static Ticket Next(Ticket[] turns, int session, int pid, long start) {
            return Array.Find(turns, t => t.WaitingFor(session, pid, start));
        }

        // Run the script adapters synchronously on their owning thread. Never
        // switch threads or wait for IO notifications while holding a mutex.
        public static void Pump(string inbox, int origin, string localId,
                                Action enter, Action leave, Func<Ticket[]> refresh,
                                Func<bool> available, Action<string> dispatch) {
            bool local = !String.IsNullOrEmpty(localId);
            var clock = Stopwatch.StartNew();
            using (var process = Process.GetCurrentProcess())
            using (var changes = new QueueChanges(inbox)) {
                int pid = process.Id;
                long started = process.StartTime.ToUniversalTime().Ticks;
                while (true) {
                    if (local && clock.Elapsed >= QueueStore.Timeout)
                        throw new TimeoutException("Queue timeout before dispatch: " + localId);
                    bool slow;
                    enter();
                    try {
                        var turns = refresh();
                        if (turns == null) throw new InvalidDataException("Missing queue snapshot.");
                        var next = local ? Array.Find(turns, t => t.Id == localId && t.Synchronous)
                                         : Next(turns, origin, pid, started);
                        if (next == null) {
                            if (local) throw new InvalidOperationException("Local reservation was lost.");
                            return;
                        }
                        if (CanStart(inbox, turns, next.Id, available)) {
                            if (local) {
                                File.Open(Path.Combine(inbox, localId + ".local"), FileMode.CreateNew, FileAccess.Write, FileShare.None).Dispose();
                                return;
                            }
                            dispatch(next.Id);
                            continue;
                        }
                        slow = QueueStore.Paused(inbox) || turns[0].Blocked;
                    } finally { leave(); }
                    changes.Wait(slow ? 1000 : 350);
                }
            }
        }
    }

    // Full operations are serialized across this account's submitting sessions.
    // A queue-only observer takes just the inbox mutex, never a desktop lock.
    // During a cold login, keep the creator and viewer leases but let queue
    // queries, pause and cancellation proceed. Never await on the owning thread.
    public sealed class LifecycleGate : IDisposable {
        readonly Mutex operation, queue, viewer;
        bool ownsOperation, ownsQueue, ownsViewer;

        LifecycleGate(string scope, bool queueOnly, string viewerName) {
            queue = new Mutex(false, @"Global\RdpTestRunner.Queue." + scope);
            if (!queueOnly) {
                operation = new Mutex(false, @"Global\RdpTestRunner.Operation." + scope);
                viewer = new Mutex(false, viewerName);
            }
        }
        static bool Take(Mutex mutex, Stopwatch timer, int milliseconds) {
            if (mutex == null) return false;
            int left = (int)Math.Max(0L, milliseconds - timer.ElapsedMilliseconds);
            try { return mutex.WaitOne(left); }
            catch (AbandonedMutexException) { return true; }
        }
        public static LifecycleGate Acquire(string scope, bool queueOnly, int milliseconds) {
            return Acquire(scope, queueOnly, milliseconds, @"Local\RdpTestRunner.Lifecycle");
        }
        internal static LifecycleGate Acquire(string scope, bool queueOnly, int milliseconds, string viewerName) {
            var gate = new LifecycleGate(scope, queueOnly, viewerName);
            bool ready = false;
            try {
                var timer = Stopwatch.StartNew();
                if (!queueOnly) gate.ownsOperation = Take(gate.operation, timer, milliseconds);
                if (queueOnly || gate.ownsOperation) gate.ownsQueue = Take(gate.queue, timer, milliseconds);
                if (!queueOnly && gate.ownsQueue) gate.ownsViewer = Take(gate.viewer, timer, milliseconds);
                ready = gate.ownsQueue && (queueOnly || gate.ownsViewer);
                if (ready) return gate;
                if (milliseconds == 0) return null;
                throw new TimeoutException("Desktop lifecycle operation timed out.");
            } finally { if (!ready) gate.Dispose(); }
        }
        public void DuringConnection(Action connect) {
            if (!ownsOperation || !ownsViewer || !ownsQueue) throw new InvalidOperationException("No desktop lease.");
            queue.ReleaseMutex();
            ownsQueue = false;
            try { connect(); }
            finally {
                ownsQueue = Take(queue, Stopwatch.StartNew(), 50000);
                if (!ownsQueue) throw new TimeoutException("Could not recheck the queue after connecting.");
            }
        }
        public void Dispose() {
            if (ownsViewer) { viewer.ReleaseMutex(); ownsViewer = false; }
            if (ownsQueue) { queue.ReleaseMutex(); ownsQueue = false; }
            if (ownsOperation) { operation.ReleaseMutex(); ownsOperation = false; }
            if (viewer != null) viewer.Dispose();
            queue.Dispose();
            if (operation != null) operation.Dispose();
        }
    }

    internal sealed class QueueChanges : IDisposable {
        readonly AutoResetEvent changed = new AutoResetEvent(false);
        FileSystemWatcher watcher;

        internal QueueChanges(string inbox) {
            try {
                watcher = new FileSystemWatcher(inbox) { NotifyFilter = NotifyFilters.FileName };
                watcher.Created += Wake;
                watcher.Deleted += Wake;
                watcher.Renamed += Wake;
                watcher.EnableRaisingEvents = true;
            } catch (IOException) { Disable(); }
              catch (UnauthorizedAccessException) { Disable(); }
        }
        void Wake(object sender, FileSystemEventArgs args) {
            try { changed.Set(); } catch (ObjectDisposedException) { }
        }
        void Disable() { if (watcher != null) watcher.Dispose(); watcher = null; }
        public void Wait(int milliseconds) { changed.WaitOne(milliseconds); }
        public void Dispose() { Disable(); changed.Dispose(); }
    }
}
