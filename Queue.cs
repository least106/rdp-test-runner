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
        public bool Background, Published, Completed, Blocked, Local;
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
            if (Synchronous) return ownerAlive ? TurnAction.Keep : TurnAction.Retire;
            if (Published) return !Completed || (Kind == TurnKind.Run && Reserved) ? TurnAction.Keep : TurnAction.Retire;
            if (ended) return TurnAction.Retire;
            if (cancelled) return TurnAction.Cancel;
            if (!ownerAlive) return TurnAction.Abandoned;
            if (now - QueuedAt > QueueStore.Timeout) return TurnAction.Expire;
            return TurnAction.Keep;
        }

        public bool WaitingFor(int session, int pid, long started) {
            return Background && !Published && Origin == session && Owner == pid && Started == started &&
                (Kind == TurnKind.Run || Kind == TurnKind.Probe);
        }
    }

    public static class QueueStore {
        public static readonly TimeSpan Timeout = TimeSpan.FromHours(2);
        static readonly Regex IdPattern = new Regex(@"\A[a-f0-9]{32}\z", RegexOptions.CultureInvariant);
        public static bool ValidId(string id) { return id != null && IdPattern.IsMatch(id) && id != Guid.Empty.ToString("N"); }
        public static long NextSequence(DateTimeOffset now, long previous) {
            return Math.Max(now.ToUnixTimeMilliseconds(), checked(previous + 1));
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
            int order = left.Sequence.CompareTo(right.Sequence);
            return order != 0 ? order : String.CompareOrdinal(left.Id, right.Id);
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
