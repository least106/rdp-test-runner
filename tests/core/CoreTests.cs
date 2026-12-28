using System;
using System.IO;
using RdpTest;

internal static class CoreTests {
    const string Job = "10000000000000000000000000000000";
    const string Next = "20000000000000000000000000000000";
    const string Sid = "S-1-5-18";
    static readonly DateTimeOffset Now = new DateTimeOffset(2026, 6, 1, 10, 0, 0, TimeSpan.Zero);
    static void Check(bool ok, string what) {
        if (!ok) throw new Exception(what);
        Console.WriteLine("PASS " + what);
    }
    static bool Rejected<T>(Action test) where T : Exception {
        try { test(); return false; } catch (T) { return true; }
    }
    static Ticket Row(string id, string kind = "run") {
        return new Ticket(id, kind, 101, Now) { Submitter = Sid, Origin = 7, Background = true, Owner = 321, Started = 435 };
    }
    static TestSessionInfo Session(int id) {
        return new TestSessionInfo { Id = id, Protocol = 2, State = 0, UserName = "tester", Account = @"PC\tester", UserSid = Sid };
    }

    static void Sessions() {
        var rows = new[] { Session(0), Session(7), Session(2), Session(3), Session(4), Session(5), Session(6) };
        rows[4].Error = "query failed";
        rows[5].State = 4;
        rows[6].Protocol = 0;
        Check(SessionSelector.Select(rows, 7, 2, -1, Sid, false).Id == 3, "only an isolated active RDP is eligible");
        Check(Rejected<InvalidOperationException>(() => SessionSelector.Select(rows,7,2,2,Sid,true)),
            "explicit selection never admits the console");
        rows[4].Error = "";
        Check(Rejected<InvalidOperationException>(() => SessionSelector.Select(rows,7,2,-1,Sid,false)),
            "multiple eligible sessions require a decision");
        Check(SessionSelector.Select(rows,7,2,4,@"pc\TESTER",false).Id == 4, "explicit account and session match");
        rows[4].UserSid = "S-fake";
        Check(Rejected<InvalidOperationException>(() => SessionSelector.Select(rows,7,2,4,"",false)),
            "a malformed SID cannot become a target");
        rows[4].Error = "denied";
        Check(SessionSelector.HasDesktop(new[] { rows[4] },7,Sid), "an unverifiable active row blocks automatic login");
    }

    static void StateMachine(string inbox) {
        var older = Row(Job);
        var selected = Row(Next);
        selected.PriorityOrder = 0;
        var pending = new[] { older, selected };
        Check(Rejected<InvalidOperationException>(() => QueueStore.PriorityFor(pending,7,Next,false)),
            "pre-upgrade waiting coordinator blocks reordering");
        older.PriorityOrder = 0;
        Check(Rejected<InvalidOperationException>(() => QueueStore.PriorityFor(pending,8,Next,false)) &&
            Rejected<InvalidOperationException>(() => QueueStore.PriorityFor(pending,7,new string('3',32),false)),
            "priority is tied to the submitting session and original ID");
        selected.PriorityOrder = QueueStore.PriorityFor(pending,7,Next,false);
        Check(QueueStore.Compare(older,selected) > 0 && QueueStore.PriorityFor(pending,7,Next,false) == selected.PriorityOrder,
            "explicit promotion overrides admission order once");
        older.Local = true;
        Check(QueueStore.Compare(older,selected) < 0 &&
            Rejected<InvalidOperationException>(() => QueueStore.PriorityFor(pending,7,Job,false)),
            "a live local slot is never displaced or promoted");
        older.Local = false;
        older.Published = true;
        older.Blocked = true;
        Check(QueueStore.Compare(older,selected) < 0 &&
            Rejected<InvalidOperationException>(() => QueueStore.PriorityFor(pending,7,Job,false)),
            "a live guard stays ahead of promoted tests");
        var update = Row(Job,"refresh");
        update.PriorityOrder = 0;
        Check(Rejected<InvalidOperationException>(() => QueueStore.PriorityFor(new[] { update },7,Job,false)),
            "maintenance tasks cannot be promoted");
        var t = Row(Job);
        Check(QueueStore.NextSequence(Now, Now.AddHours(1).ToUnixTimeMilliseconds()) ==
            Now.AddHours(1).ToUnixTimeMilliseconds() + 1 && QueueStore.Compare(t,Row(Next)) < 0,
            "clock rollback and equal sequence numbers keep deterministic order");
        Check(t.Evaluate(Now.AddHours(2),false,false,true) == TurnAction.Keep &&
            t.Evaluate(Now.AddHours(2).AddTicks(1),false,false,true) == TurnAction.Expire, "queue timeout boundary");
        Check(t.Evaluate(Now,false,true,false) == TurnAction.Cancel && t.Evaluate(Now,false,false,false) == TurnAction.Abandoned,
            "cancellation takes precedence over coordinator loss");
        var orphan = Row(Job);
        orphan.Recoverable = true;
        Check(orphan.Evaluate(Now,false,false,false) == TurnAction.Keep && orphan.RecoveryPending &&
            orphan.Evaluate(Now,false,false,true) == TurnAction.Keep && !orphan.RecoveryPending &&
            orphan.Evaluate(Now.AddHours(2).AddTicks(1),false,false,false) == TurnAction.Expire &&
            orphan.Evaluate(Now,false,true,false) == TurnAction.Cancel &&
            orphan.Evaluate(Now,true,false,false) == TurnAction.Retire &&
            orphan.Evaluate(Now.AddTicks(-1),false,false,false) == TurnAction.Abandoned && !orphan.RecoveryPending,
            "coordinator recovery respects the original deadline, cancellation, closure and clock");
        orphan.Published = true;
        Check(orphan.Evaluate(Now,false,false,false) == TurnAction.Keep && !orphan.RecoveryPending,
            "published work cannot be adopted for redispatch");
        foreach (string kind in new[] { "probe", "review", "legacy", "refresh" }) {
            var excluded = Row(Next, kind);
            excluded.Recoverable = true;
            excluded.Evaluate(Now,false,false,false);
            Check(!excluded.RecoveryPending, "no automatic coordinator recovery for " + kind);
        }
        Check(t.WaitingFor(7,321,435) && !t.WaitingFor(7,321,436) && !t.WaitingFor(8,321,435),
            "coordinator identity includes the process start time and session");
        Check(!Row(Next,"review").WaitingFor(7,321,435), "review cannot be dispatched by the background pump");
        Check(QueueStore.Deadline(Now.AddSeconds(59),Now.ToString("o"),60) != null &&
            QueueStore.Deadline(Now.AddSeconds(60),Now.ToString("o"),60) == null &&
            QueueStore.Deadline(Now.AddSeconds(-1),Now.ToString("o"),60) == null,
            "grace period is fixed to the original offer");
        var other = Row(Next);
        var list = new[] { t, other };
        t.Published = true;
        Check(t.Evaluate(Now,false,true,false) == TurnAction.Keep && QueueStore.Review(list,Job,false,true) == ReviewSlot.Busy,
            "pending worker owns its slot even during pause");
        t.Completed = true;
        t.Blocked = true;
        Check(t.Evaluate(Now,false,false,false) == TurnAction.Keep && QueueStore.Review(list,Job,false,false) == ReviewSlot.Reserved &&
            QueueStore.Review(list,Next,false,true) == ReviewSlot.Busy, "guard blocks unrelated reviews");
        t.Blocked = false;
        t.HoldUntil = "pending";
        Check(QueueStore.Review(list,Job,true,false) == ReviewSlot.Busy, "a reminder cannot reclaim first-choice priority");
        t.HoldUntil = null;
        Check(t.Evaluate(Now,false,false,false) == TurnAction.Retire, "completed work retires after release");
        Check(!Scheduler.CanStart(inbox,list,Next,() => { throw new Exception("wrong head"); }),
            "a waiting project never bypasses the head");
        var legacy = Row(Next, "legacy");
        Check(legacy.Evaluate(Now.AddDays(2),true,true,true) == TurnAction.Keep &&
            legacy.Evaluate(Now,false,false,false) == TurnAction.Retire, "legacy worker survives client timeout");
    }

    static void DurationPredictions() {
        var runs = new DurationHistory();
        foreach (double seconds in new[] { 8, 10.25, 17, 22.5, 60 })
            runs.Add("app","ui","managed","a",seconds,Now);
        runs.Add("app","ui","managed","b",90,Now);
        runs.Add("app","ui","managed","b",120,Now);
        foreach (string mode in new[] { "existing", "interactive", "legacy" })
            runs.Add("app","ui",mode,"a",300,Now);
        runs.Add("app","other","managed","a",300,Now);
        runs.Add("other","ui","managed","a",300,Now);
        var exact = runs.Predict("app","ui","managed","a",0,Now);
        Check(exact.scope == "snapshot" && exact.samples == 5 && exact.reason == null &&
            exact.medianSeconds == 17 && exact.p80Seconds == 23, "exact snapshot, mode and suite with nearest-rank P80");
        var fallback = runs.Predict("app","ui","managed","b",0,Now);
        Check(fallback.scope == "suite" && fallback.samples == 7 && fallback.medianSeconds == 23 &&
            fallback.p80Seconds == 90, "sparse snapshot uses the same project, suite and mode");
        var remaining = runs.Predict("app","ui","managed","a",8,Now);
        Check(remaining.samples == 4 && remaining.medianSeconds == 12 && remaining.p80Seconds == 52,
            "equal durations excluded, fractional even median rounded up after subtracting elapsed time");
        var late = runs.Predict("app","ui","managed","a",17,Now);
        Check(late.scope == "snapshot" && late.samples == 2 && late.reason == "elapsedBeyondHistory" &&
            !late.medianSeconds.HasValue && !late.p80Seconds.HasValue,
            "a long run cannot borrow slower runs from another snapshot");

        var recent = new DurationHistory();
        for (int i=0; i<23; i++)
            recent.Add("app","ui","legacy","",i+1,Now.AddDays(-i));
        var capped = recent.Predict("app","ui","legacy","",0,Now);
        Check(capped.scope == "legacy" && capped.samples == 20 && capped.medianSeconds == 11 &&
            capped.p80Seconds == 16, "only the newest twenty comparable results count despite input order");

        var probes = new DurationHistory();
        probes.Add("","","probe","",1,Now.AddDays(-30));
        probes.Add("","","probe","",2,Now);
        probes.Add("","","probe","",3,Now.AddDays(-30).AddTicks(-1));
        probes.Add("","","probe","",4,Now.AddTicks(1));
        foreach (double invalid in new[] { -1, 0, 86401, Double.NaN, Double.PositiveInfinity })
            probes.Add("","","probe","",invalid,Now);
        var sparse = probes.Predict("","","probe","",0,Now);
        Check(sparse.scope == "probe" && sparse.samples == 2 && sparse.reason == "insufficientHistory" &&
            !sparse.medianSeconds.HasValue && !sparse.p80Seconds.HasValue,
            "thirty-day window includes both boundaries but rejects future and invalid durations");
        probes.Add("","","probe","",3,Now.AddSeconds(-1));
        var enough = probes.Predict("","","probe","",0,Now);
        Check(enough.samples == 3 && enough.medianSeconds == 2 && enough.p80Seconds == 3 &&
            probes.Predict("","","probe","",0,DateTimeOffset.MinValue).samples == 0,
            "three comparable samples suffice and an extreme clock rollback cannot underflow the window");
        foreach (double invalid in new[] { -1, 86401, Double.NaN, Double.PositiveInfinity }) {
            var bad = runs.Predict("app","ui","managed","a",invalid,Now);
            if (bad.reason != "invalidTiming" || bad.medianSeconds.HasValue || bad.p80Seconds.HasValue)
                throw new Exception("invalid elapsed time returned a prediction");
        }
        Check(runs.Predict("app","ui","managed","a",0,Now).samples == 5,
            "invalid elapsed times suppress predictions and queries never mutate history");
    }

    static void QueueOverheads() {
        var history = new DurationHistory();
        for (int i = 0; i < 10; ++i) {
            history.AddOverhead(false, 0.4, 0.3, Now.AddSeconds(-i));
            history.AddOverhead(true, 15.0, 7.0, Now.AddSeconds(-i));
        }
        var start = history.Startup(false, 0.1, Now);
        var gap = history.Handoff(false, Now);
        var total = new QueueTimeline();
        total.Add(start);
        total.Add(gap);
        total.Add(history.Startup(false, 0, Now));
        Check(start.scope == "startup" && gap.scope == "handoff" && start.samples == 10 &&
            total.Typical == 1 && total.Slow == 1 && total.Confidence == "high" &&
            history.Startup(true, 4, Now).medianSeconds == 11 && history.Handoff(true, Now).medianSeconds == 7,
            "separate desktop populations, conditional startup and a single rounding step");
        history.AddOverhead(false, 22.14, null, Now);
        var variable = new QueueTimeline();
        variable.Add(history.Startup(false, 0, Now));
        Check(variable.Confidence == "low" && variable.Explanation == "variableHistory" &&
            variable.Typical == 1 && variable.Slow == 1 && history.Handoff(false, Now).samples == 10,
            "a single slow start reduces confidence even when it is invisible at P80");
        var overdue = history.Startup(false, 12, Now);
        total.Add(overdue);
        total.Add(gap);
        Check(overdue.samples == 1 && total.Confidence == "low" && total.Reason == "startupOverdue" &&
            !total.Typical.HasValue && !total.Slow.HasValue, "overdue worker suppresses all downstream totals");
        var blank = new QueueTimeline();
        blank.Add(new DurationHistory().Handoff(false, Now));
        blank.Add(start);
        Check(blank.Confidence == "unknown" && blank.Reason == "insufficientHistory" &&
            !blank.Typical.HasValue, "no invented handoff time for a new installation");
    }

    static void Urgency() {
        var empty = new TimingContext(null, null);
        Check(empty.Assess(Now, 6000, 7000, 20, 30, null).level == "unknown",
            "queue length alone cannot imply urgency");
        var boundary = Now.AddSeconds(-7000);
        Check(empty.Assess(Now, 100, 200, 1, 1, boundary).reason == "queueTimeoutRisk" &&
            empty.Assess(Now, 100, 199, 1, 1, boundary).reason == "noContext" &&
            empty.Assess(Now, null, null, 1, 1, boundary).level == "unknown",
            "risk when waiting can exceed the FIFO admission timeout, with no partial wait");
        Check(empty.Assess(Now, 190, 210, 10, 10, boundary, 199).reason == "noContext" &&
            empty.Assess(Now, 190, 210, 10, 10, boundary, 200).reason == "queueTimeoutRisk" &&
            new TimingContext(null, Now.AddSeconds(200).ToString("o")).Assess(Now,190,210,10,10,boundary,199)
                .reason == "deadlineLikelyMissed", "admission stops at dispatch while completion includes startup");
        var tight = new TimingContext("background", Now.AddSeconds(120).ToOffset(TimeSpan.FromHours(8)).ToString("o"));
        var risk = tight.Assess(Now, 40, 65, 60, 60, null);
        Check(risk.level == "elevated" && risk.reason == "deadlineAtRisk" && risk.slackSeconds == 20 &&
            risk.slowSlackSeconds == -5, "offset-aware completion budget combines wait and execution");
        var overdue = tight.Assess(Now, 100, 120, 20, 40, null);
        Check(overdue.level == "high" && overdue.reason == "deadlineLikelyMissed" &&
            tight.Assess(Now.AddMinutes(2), null, null, null, null, null).reason == "deadlinePassed",
            "deadline has precedence over background impact and prior unknowns");
        var uncertain = tight.Assess(Now, null, null, 10, 20, null);
        Check(uncertain.level == "unknown" && uncertain.reason == "missingTiming" && !uncertain.slackSeconds.HasValue &&
            new TimingContext("blocking", null).Assess(Now, null, null, null, null, null).level == "elevated" &&
            new TimingContext("background", null).Assess(Now, 0, 0, 10, 20, null).level == "low" &&
            new TimingContext(null, "2026-06-01T10:01:00Z").Assess(Now, 0, 0, 10, 20, null).level == "normal",
            "missing history, blocked work, background and sufficient time are distinct");
        var urgent = new TimingContext("background", null, "urgent").Assess(Now, null, null, null, null, null);
        var routine = new TimingContext("blocking", Now.AddSeconds(-5).ToString("o"), "normal")
            .Assess(Now, 10, 20, 5, 10, boundary, 250);
        Check(urgent.level == "high" && urgent.reason == "userUrgent" && !urgent.slackSeconds.HasValue &&
            routine.level == "normal" && routine.reason == "userNormal" && routine.slackSeconds == -20 &&
            routine.slowSlackSeconds == -35, "explicit urgency wins over inferred impact and deadline without hiding margins");
        Check(Rejected<ArgumentException>(() => new TimingContext(null, null, "foreground")) &&
            Rejected<ArgumentException>(() => new TimingContext(null, "2026-02-30T10:00:00Z", "normal")) &&
            Rejected<ArgumentException>(() => new TimingContext("priority", null)) &&
            Rejected<ArgumentException>(() => new TimingContext(null, "2026-06-01T10:02:00")) &&
            Rejected<ArgumentException>(() => new TimingContext(null, "2026-02-30T10:00:00Z")),
            "no implicit zone, invalid date or scheduling override");
    }

    static void Persistence(string inbox) {
        var path = Path.Combine(inbox, Job);
        var second = Path.Combine(inbox, Next);
        File.WriteAllText(path + ".turn.json", "");
        File.WriteAllText(second + ".turn.json", "");
        int stopped = 0;
        Check(Rejected<InvalidDataException>(() => QueueStore.Reconcile(inbox, Sid, p => Row(Job), t => {}, n => false,
            (id,reason) => stopped++)) && stopped == 0 && File.Exists(path + ".turn.json"), "invalid snapshot commits no cleanup");
        File.Delete(second + ".turn.json");
        var plan = new DispatchRequest { Id=Job, RequestId=Job, Kind="run", Mode="run", Origin=7, Target=3,
            Submitter=Sid, TargetSid=Sid };
        plan.Validate(7,Sid,Sid);
        Check(Rejected<InvalidDataException>(() => plan.Validate(3,Sid,Sid)) &&
            Rejected<InvalidOperationException>(() => plan.CheckOwner("same","same",true,"x","y")),
            "target and ownership drift prevent dispatch");
        var calls = 0;
        RunTask start = (id,flags,session,sid) => {
            if (flags != 12 || id != Job || sid != Sid || session != 3 || !File.Exists(path+".json"))
                throw new InvalidOperationException("wrong dispatch");
            calls++;
            throw new IOException("lost reply");
        };
        Action<string> persist = stamp => File.WriteAllText(path+".json",stamp);
        File.WriteAllText(path+".cancel","");
        Check(Rejected<OperationCanceledException>(() => plan.Publish(inbox,persist,start)) && calls == 0 &&
            !File.Exists(path+".json"), "cancelled request never reaches Task Scheduler");
        File.Delete(path+".cancel");
        foreach (string suffix in new[] { ".queue-end.json", ".dispatch.json", ".not-started.json", ".recovered.json" }) {
            File.WriteAllText(path + suffix,"");
            Check(Rejected<InvalidOperationException>(() => plan.Publish(inbox,persist,start)) && calls == 0 &&
                !File.Exists(path+".json"), "existing " + suffix + " cannot be replayed");
            File.Delete(path + suffix);
        }
        var receipt = plan.Publish(inbox,persist,start);
        Check(receipt.error == "lost reply" && Rejected<InvalidOperationException>(() => plan.Publish(inbox,persist,start)) &&
            calls == 1, "a lost dispatch response cannot replay a request");
        string scope = Guid.NewGuid().ToString("N");
        using (var lease = LifecycleGate.Acquire(scope, false, 2000, @"Local\RdpTestRunner.Test." + scope)) {
            bool control = false, duplicate = false;
            lease.DuringConnection(() => {
                var thread = new System.Threading.Thread(() => {
                    using (var query = LifecycleGate.Acquire(scope, true, 0, @"Local\RdpTestRunner.Test." + scope)) control = query != null;
                    using (var competing = LifecycleGate.Acquire(scope, false, 0, @"Local\RdpTestRunner.Test." + scope)) duplicate = competing != null;
                });
                thread.Start();
                thread.Join();
            });
            bool free = true;
            var after = new System.Threading.Thread(() => {
                using (var query = LifecycleGate.Acquire(scope, true, 0, @"Local\RdpTestRunner.Test." + scope)) free = query != null;
            });
            after.Start();
            after.Join();
            Check(control && !duplicate && !free, "cold login admits queue controls but no competing creator and reacquires the gate");
        }
        bool gate = false;
        Check(Rejected<IOException>(() => Scheduler.Pump(inbox,7,"",() => gate=true, () => gate=false,
            () => { throw new IOException("unreadable"); }, () => true, id => {})) && !gate,
            "coordinator releases its gate when scanning fails");
        File.Delete(path+".json");
        File.Delete(path+".turn.json");
    }

    static void ResultNotifications(string inbox) {
        var jobs = Path.Combine(inbox, "jobs");
        var first = Directory.CreateDirectory(Path.Combine(jobs, Job)).FullName;
        var next = Directory.CreateDirectory(Path.Combine(jobs, Next)).FullName;
        File.WriteAllText(Path.Combine(first, "result.json"), "");
        using (var changes = new QueueChanges(inbox)) {
            changes.WatchResult(jobs, Job);
            Check(changes.Wait(0), "a result published before subscription wakes the waiting coordinator");
            changes.WatchResult(jobs, Next);
            File.Delete(Path.Combine(first, "result.json"));
            File.WriteAllText(Path.Combine(next, "pending.tmp"), "");
            File.WriteAllText(Path.Combine(next, "activity.json"), "");
            Check(!changes.Wait(100), "a previous job and activity updates do not wake the current result watch");
            File.Move(Path.Combine(next, "pending.tmp"), Path.Combine(next, "result.json"));
            Check(changes.Wait(2500), "atomic result publication wakes the coordinator outside its mutex");
        }
    }

    static int Main() {
        try {
            Sessions();
            StateMachine(Environment.CurrentDirectory);
            DurationPredictions();
            QueueOverheads();
            Urgency();
            Persistence(Environment.CurrentDirectory);
            ResultNotifications(Environment.CurrentDirectory);
            return 0;
        } catch (Exception error) { Console.Error.WriteLine(error); return 1; }
    }
}
