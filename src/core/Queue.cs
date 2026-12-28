namespace RdpTest {
    using System;
    using System.Collections.Generic;
    using System.Diagnostics;
    using System.IO;
    using System.Text.RegularExpressions;

    public enum TurnKind { Probe, Run, Review, Legacy, Refresh }
    public enum TurnAction { Keep, Retire, Cancel, Expire, Abandoned }
    public enum ReviewSlot { Busy, Idle, Reserved }

    // The JSON adapter retains the original envelope. No untrusted project payload
    // or command line is interpreted by the scheduler.
    public sealed class Ticket {
        public string Id, Submitter, TaskName, WorkerState, HoldUntil;
        public int Origin, Owner;
        public long Started, Sequence;
        public long? PriorityOrder;
        public bool Background, Published, Completed, Blocked, Local, Recoverable, RecoveryPending;
        public DateTimeOffset QueuedAt;
        public TurnKind Kind;
        public bool Synchronous { get { return Kind == TurnKind.Legacy || Kind == TurnKind.Refresh; } }
        public bool Reserved { get { return Blocked || !String.IsNullOrEmpty(HoldUntil); } }
        public string State {
            get {
                if (Blocked) return "blockedByApps";
                if (!String.IsNullOrEmpty(HoldUntil)) return "awaitingExitChoice";
                if (Local || WorkerState == "running") return "running";
                if (Published) return "dispatched";
                return "queued";
            }
        }

        public Ticket(string id, string kind, long sequence, DateTimeOffset queuedAt) {
            if (!QueueStore.ValidId(id)) throw new InvalidDataException("Invalid queue ID.");
            Id = id;
            Sequence = sequence;
            QueuedAt = queuedAt;
            switch (kind) {
                case "probe": Kind = TurnKind.Probe; break;
                case "run": Kind = TurnKind.Run; break;
                case "review": Kind = TurnKind.Review; break;
                case "legacy": Kind = TurnKind.Legacy; break;
                case "refresh": Kind = TurnKind.Refresh; break;
                default: throw new InvalidDataException("Queue identity mismatch.");
            }
        }

        public TurnAction Evaluate(DateTimeOffset now, bool ended, bool cancelled, bool ownerAlive) {
            RecoveryPending = false;
            if (Synchronous) return ownerAlive ? TurnAction.Keep : TurnAction.Retire;
            if (Published) return !Completed || (Kind == TurnKind.Run && Reserved) ? TurnAction.Keep : TurnAction.Retire;
            if (ended) return TurnAction.Retire;
            if (cancelled) return TurnAction.Cancel;
            if (now - QueuedAt > QueueStore.Timeout) return TurnAction.Expire;
            // Readers may report a vanished scheduler, but never start a new one.
            // A submission or an active pump claims these under the lifecycle gate.
            if (!ownerAlive) {
                if (!Recoverable || Local || Kind != TurnKind.Run || now < QueuedAt) return TurnAction.Abandoned;
                RecoveryPending = true;
            }
            return TurnAction.Keep;
        }

        public bool WaitingFor(int session, int pid, long started) {
            return Background && !Published && Origin == session && Owner == pid && Started == started &&
                (Kind == TurnKind.Run || Kind == TurnKind.Probe);
        }
    }

    // Per-query statistics only. These values never participate in scheduling.
    public sealed class DurationEstimate {
        public string scope, reason;
        public int samples;
        public int? medianSeconds, p80Seconds;
        // Round only the displayed totals. Several short startups can fit in a second.
        internal double Median, P80;
        internal bool Unstable;
        internal bool IsOutlier(double seconds) {
            return medianSeconds.HasValue && seconds > Math.Max(Median * 3, Median + 2);
        }
    }

    public sealed class DurationHistory {
        private sealed class Sample {
            public string Project, Suite, Mode, Snapshot;
            public double Seconds;
            public DateTimeOffset Finished;
        }
        private readonly List<Sample> history = new List<Sample>();

        public void Add(string project, string suite, string mode, string snapshot, double seconds, DateTimeOffset finished) {
            if (!(seconds > 0 && seconds <= 86400)) return;
            history.Add(new Sample { Project = project, Suite = suite, Mode = mode, Snapshot = snapshot,
                Seconds = seconds, Finished = finished });
        }

        // Ordinary runs and probes share the same worker. Never combine the
        // external and managed desktop populations or pool test execution time.
        public void AddOverhead(bool managed, double startup, double? handoff, DateTimeOffset finished) {
            var desktop = managed ? "managed" : "existing";
            Add(desktop, "", "startup", "", startup, finished);
            if (handoff.HasValue) Add(desktop, "", "handoff", "", handoff.Value, finished);
        }

        public DurationEstimate Startup(bool managed, double elapsed, DateTimeOffset now) {
            var result = Predict(managed ? "managed" : "existing", "", "startup", "", elapsed, now);
            if (result.reason == "elapsedBeyondHistory") result.reason = "startupOverdue";
            return result;
        }

        public DurationEstimate Handoff(bool managed, DateTimeOffset now) {
            return Predict(managed ? "managed" : "existing", "", "handoff", "", 0, now);
        }

        public bool SlowStartup(bool managed, double seconds, DateTimeOffset now) {
            return Startup(managed, 0, now).IsOutlier(seconds);
        }

        public DurationEstimate Predict(string project, string suite, string mode, string snapshot,
                                        double elapsedSeconds, DateTimeOffset now) {
            const int minimum = 3;
            var estimate = new DurationEstimate();
            if (!(elapsedSeconds >= 0 && elapsedSeconds <= 86400)) {
                estimate.reason = "invalidTiming";
                return estimate;
            }
            var matches = history.FindAll(s => s.Mode == mode && s.Project == project && s.Suite == suite &&
                s.Finished <= now && now - s.Finished <= TimeSpan.FromDays(30));
            matches.Sort((a, b) => b.Finished.CompareTo(a.Finished));
            if (matches.Count > 20) matches.RemoveRange(20, matches.Count - 20);
            estimate.scope = mode == "legacy" || mode == "probe" || mode == "startup" || mode == "handoff"
                ? mode : "suite";
            if (!String.IsNullOrEmpty(snapshot) && estimate.scope == "suite") {
                var same = matches.FindAll(s => s.Snapshot == snapshot);
                if (same.Count >= minimum) {
                    matches = same;
                    estimate.scope = "snapshot";
                }
            }
            // Condition on still running. A duration below the current elapsed
            // time cannot be a sample of the remaining time.
            var remaining = new List<double>();
            foreach (var s in matches)
                if (s.Seconds > elapsedSeconds) remaining.Add(s.Seconds - elapsedSeconds);
            estimate.samples = remaining.Count;
            if (remaining.Count < minimum) {
                estimate.reason = matches.Count < minimum ? "insufficientHistory" : "elapsedBeyondHistory";
                return estimate;
            }
            remaining.Sort();
            int n = remaining.Count;
            estimate.Median = (remaining[(n-1)/2] + remaining[n/2]) / 2;
            estimate.P80 = remaining[(4*n+4)/5-1];
            estimate.medianSeconds = (int)Math.Ceiling(estimate.Median);
            estimate.p80Seconds = (int)Math.Ceiling(estimate.P80);
            // P80 alone can hide a single long stall. Allow for sub-second jitter.
            estimate.Unstable = estimate.IsOutlier(remaining[n-1]);
            return estimate;
        }
    }

    // A prefix of the FIFO view, never written back to a ticket. Preserve the
    // first unknown boundary; subsequent stages cannot turn a partial sum into an ETA.
    public sealed class QueueTimeline {
        double typical, slow;
        string level = "high", detail = "consistentHistory";
        public string Reason { get; private set; }
        public long? Typical { get { return Reason == null ? (long?)Math.Ceiling(typical) : null; } }
        public long? Slow { get { return Reason == null ? (long?)Math.Ceiling(slow) : null; } }
        public string Confidence { get { return Reason == null ? level :
            (Reason == "startupOverdue" || Reason == "slowStartup" || Reason == "elapsedBeyondHistory" ? "low" : "unknown"); } }
        public string Explanation { get { return Reason ?? detail; } }

        public void Block(string reason) {
            if (Reason == null) Reason = reason;
        }

        public void Add(DurationEstimate stage) {
            if (Reason != null) return;
            if (stage.reason != null) { Block(stage.reason); return; }
            typical += stage.Median;
            slow += stage.P80;
            if (stage.Unstable) { level = "low"; detail = "variableHistory"; }
            else if (stage.samples < 5 && level != "low") { level = "low"; detail = "fewSamples"; }
            else if (level == "high" && (stage.samples < 10 || stage.scope == "suite")) {
                level = "medium";
                detail = stage.scope == "suite" ? "suiteFallback" : "limitedHistory";
            }
        }
    }

    // An estimate is for planning only. Context lives in this CLI invocation,
    // never in a ticket, consent record or test process.
    public sealed class UrgencyEstimate {
        public string level, reason;
        public long? slackSeconds, slowSlackSeconds;
        internal UrgencyEstimate(string level, string reason) {
            this.level = level;
            this.reason = reason;
        }
    }

    public sealed class TimingContext {
        private readonly string impact;
        private readonly DateTimeOffset? neededBy;

        public TimingContext(string impact, string deadline) : this(impact, deadline, null) { }

        private readonly string userUrgency;
        public UrgencyEstimate UserUrgency {
            get {
                if (userUrgency == "urgent") return new UrgencyEstimate("high", "userUrgent");
                if (userUrgency == "normal") return new UrgencyEstimate("normal", "userNormal");
                return null;
            }
        }

        public TimingContext(string impact, string deadline, string userUrgency) {
            if (!String.IsNullOrEmpty(userUrgency) && userUrgency != "urgent" && userUrgency != "normal")
                throw new ArgumentException("Expected --user-urgency urgent or normal.");
            this.userUrgency = userUrgency;
            if (!String.IsNullOrEmpty(impact) && impact != "blocking" && impact != "background")
                throw new ArgumentException("Expected --impact blocking or background.");
            this.impact = impact;
            if (String.IsNullOrEmpty(deadline)) return;
            DateTimeOffset date;
            if (deadline.Length > 33 ||
                !Regex.IsMatch(deadline, @"\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?(Z|[+-]\d{2}:\d{2})\z") ||
                !DateTimeOffset.TryParse(deadline, System.Globalization.CultureInfo.InvariantCulture,
                    System.Globalization.DateTimeStyles.None, out date))
                throw new ArgumentException("Expected --needed-by ISO 8601 with seconds and explicit offset or Z.");
            neededBy = date;
        }

        public UrgencyEstimate Assess(DateTimeOffset now, long? wait, long? slowWait,
                                      int? execution, int? slowExecution, DateTimeOffset? queuedAt) {
            return Assess(now, wait, slowWait, execution, slowExecution, queuedAt, slowWait);
        }

        // A deadline includes the job's startup. The FIFO timeout ends at dispatch.
        public UrgencyEstimate Assess(DateTimeOffset now, long? wait, long? slowWait,
                                      int? execution, int? slowExecution, DateTimeOffset? queuedAt, long? untilDispatch) {
            long? budget = neededBy.HasValue ? (long?)Math.Floor((neededBy.Value - now).TotalSeconds) : null;
            long? slack = budget - wait - execution;
            long? slowSlack = budget - slowWait - slowExecution;
            // An explicit user instruction outranks predictions but leaves the
            // measured time margins intact. It never changes the FIFO.
            UrgencyEstimate result;
            if (!String.IsNullOrEmpty(userUrgency))
                result = UserUrgency;
            else if (neededBy <= now)
                result = new UrgencyEstimate("high", "deadlinePassed");
            else if (slack <= 0)
                result = new UrgencyEstimate("high", "deadlineLikelyMissed");
            else if (slowSlack <= 0)
                result = new UrgencyEstimate("elevated", "deadlineAtRisk");
            else if (queuedAt <= now && untilDispatch >= (QueueStore.Timeout - (now - queuedAt.Value)).TotalSeconds)
                result = new UrgencyEstimate("elevated", "queueTimeoutRisk");
            else if (impact == "blocking")
                result = new UrgencyEstimate("elevated", "blockingNextStep");
            else if (neededBy.HasValue && !slowSlack.HasValue)
                result = new UrgencyEstimate("unknown", "missingTiming");
            else if (impact == "background")
                result = new UrgencyEstimate("low", "background");
            else if (neededBy.HasValue)
                result = new UrgencyEstimate("normal", "withinBudget");
            else
                result = new UrgencyEstimate("unknown", "noContext");
            result.slackSeconds = slack;
            result.slowSlackSeconds = slowSlack;
            return result;
        }
    }

    public static class QueueStore {
        public static readonly TimeSpan Timeout = TimeSpan.FromHours(2);
        static readonly Regex IdPattern = new Regex(@"\A[a-f0-9]{32}\z", RegexOptions.CultureInvariant);
        public static bool ValidId(string id) { return id != null && IdPattern.IsMatch(id) && id != Guid.Empty.ToString("N"); }
        public static long NextSequence(DateTimeOffset now, long previous) {
            return Math.Max(now.ToUnixTimeMilliseconds(), checked(previous + 1));
        }
        public static bool DispatchEvidence(string prefix) {
            return File.Exists(prefix + ".json") || File.Exists(prefix + ".dispatch.json") ||
                File.Exists(prefix + ".not-started.json") || File.Exists(prefix + ".recovered.json");
        }
        public static bool Alive(int pid, long ticks) {
            if (pid <= 0 || ticks <= 0) return false;
            try {
                using (var p = Process.GetProcessById(pid)) return p.StartTime.ToUniversalTime().Ticks == ticks;
            } catch (ArgumentException) { return false; }
              catch (InvalidOperationException) { return false; }
        }
        public static string Deadline(DateTimeOffset now, string offeredAt, int seconds) {
            DateTimeOffset start;
            if (seconds <= 0 || seconds > 300 || !DateTimeOffset.TryParse(offeredAt, out start) || now < start ||
                start > DateTimeOffset.MaxValue.AddSeconds(-seconds)) return null;
            var deadline = start.AddSeconds(seconds);
            return now < deadline ? deadline.ToString("o") : null;
        }

        // Snapshot first. An invalid row, identity mismatch or failed observation
        // must not retire earlier turns. Caller holds the lifecycle gate throughout.
        public static Ticket[] Reconcile(string inbox, string sid, Func<string,Ticket> read,
                Action<Ticket> observe, Func<string,bool> legacyBusy, Action<string,string> finish) {
            const string suffix = ".turn.json";
            var turns = new List<Ticket>();
            foreach (var path in Directory.EnumerateFiles(inbox, "*" + suffix)) {
                string name = Path.GetFileName(path);
                if (name.Length != 32 + suffix.Length || !name.EndsWith(suffix, StringComparison.Ordinal) ||
                    !ValidId(name.Substring(0, 32))) continue;
                if ((File.GetAttributes(path) & FileAttributes.ReparsePoint) != 0)
                    throw new InvalidDataException("Linked queue record.");
                var turn = read(path);
                if (turn == null || turn.Id + suffix != name || turn.Submitter != sid)
                    throw new InvalidDataException("Queue identity mismatch.");
                string prefix = Path.Combine(inbox, turn.Id);
                turn.Local = File.Exists(prefix + ".local");
                turn.Published = !turn.Synchronous && File.Exists(prefix + ".json");
                turns.Add(turn);
            }
            turns.Sort(Compare);
            var actions = new TurnAction[turns.Count];
            for (int i = 0; i < turns.Count; i++) {
                var t = turns[i];
                string prefix = Path.Combine(inbox, t.Id);
                if (t.Published) observe(t);
                bool ended = File.Exists(prefix + ".queue-end.json");
                bool cancel = File.Exists(prefix + ".cancel");
                bool alive = !t.Published && (t.Synchronous || !(ended || cancel)) && Alive(t.Owner, t.Started);
                if (t.Synchronous && !alive && !String.IsNullOrEmpty(t.TaskName)) alive = legacyBusy(t.TaskName);
                if (!alive && !t.Published && t.Recoverable && DispatchEvidence(prefix)) t.Recoverable = false;
                actions[i] = t.Evaluate(DateTimeOffset.UtcNow, ended, cancel, alive);
            }
            var active = new List<Ticket>();
            for (int i = 0; i < turns.Count; i++) {
                var t = turns[i];
                switch (actions[i]) {
                    case TurnAction.Keep: active.Add(t); break;
                    case TurnAction.Retire: Retire(inbox, t.Id, t.Synchronous); break;
                    case TurnAction.Cancel: finish(t.Id, "userCancelled"); break;
                    case TurnAction.Expire: finish(t.Id, "queueTimeout"); break;
                    case TurnAction.Abandoned: finish(t.Id, "coordinatorStopped"); break;
                }
            }
            return active.ToArray();
        }

        public static int Compare(Ticket left, Ticket right) {
            // A published request (including its handoff guard) or a local
            // reservation owns the desktop. Only reorder waiting tickets.
            bool active = left.Local || left.Published;
            bool otherActive = right.Local || right.Published;
            if (active != otherActive) return active ? -1 : 1;
            if (!active) {
                int priority = (right.PriorityOrder ?? 0).CompareTo(left.PriorityOrder ?? 0);
                if (priority != 0) return priority;
            }
            int order = left.Sequence.CompareTo(right.Sequence);
            return order != 0 ? order : String.CompareOrdinal(left.Id, right.Id);
        }
        public static long PriorityFor(Ticket[] turns, int origin, string id, bool group) {
            var target = Array.Find(turns, t => t.Id == id);
            if (!ValidId(id) || origin <= 0 || target == null || target.Origin != origin || target.State != "queued" ||
                !(target.Synchronous ? group : target.Background && (target.Kind == TurnKind.Run || target.Kind == TurnKind.Probe)))
                throw new InvalidOperationException("Only a queued test or complete queued group from this submitting session can be prioritized.");
            long highest = 0;
            foreach (var ticket in turns) {
                // A pre-upgrade coordinator understands sequence numbers only.
                if (!ticket.PriorityOrder.HasValue && ticket.State == "queued")
                    throw new InvalidOperationException("Wait for earlier runner versions to drain before prioritizing.");
                highest = Math.Max(highest, ticket.PriorityOrder ?? 0);
            }
            // Replaying an earlier instruction must not undo a later one.
            return target.PriorityOrder > 0 ? target.PriorityOrder.Value : checked(highest + 1);
        }
        public static void Retire(string inbox, string id, bool local) {
            if (!ValidId(id)) throw new InvalidDataException("Invalid queue ID.");
            string prefix = Path.Combine(inbox, id);
            File.Delete(prefix + ".turn.json");
            if (local) File.Delete(prefix + ".local");
        }
        public static bool Paused(string inbox) { return File.Exists(Path.Combine(inbox, "queue.pause.json")); }
        public static void Control(string inbox, string command, Ticket[] turns, int origin, string id, Action<string> writeNote) {
            string pause = Path.Combine(inbox, "queue.pause.json");
            switch (command) {
                case "pause": if (!Paused(inbox)) writeNote(pause); return;
                case "resumequeue": File.Delete(pause); return;
                case "allowhandoff":
                    if (ValidId(id) && Array.FindAll(turns, t => t.Id == id && t.Origin == origin && t.Blocked).Length == 1 &&
                        !Array.Exists(turns, t => t.Local || (t.Published && !t.Completed))) {
                        writeNote(Path.Combine(inbox, id + ".allow.json"));
                        Retire(inbox, id, false);
                        return;
                    }
                    throw new InvalidOperationException("Specify the blocked original job from its submitting session, with no running review or test.");
                default: throw new ArgumentException("Invalid queue control.");
            }
        }
        public static ReviewSlot Review(Ticket[] turns, string id, bool repeat, bool paused) {
            if (turns.Length == 0) return ReviewSlot.Idle;
            foreach (var t in turns)
                if (t.Local || (t.Published && !t.Completed) || (t.Id != id && t.Reserved)) return ReviewSlot.Busy;
            var first = turns[0];
            bool owns = first.Id == id && (first.Blocked || (!repeat && first.Reserved));
            return owns || paused ? ReviewSlot.Reserved : ReviewSlot.Busy;
        }
    }
}
