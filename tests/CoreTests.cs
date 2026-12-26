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
        var t = Row(Job);
        Check(QueueStore.NextSequence(Now, Now.AddHours(1).ToUnixTimeMilliseconds()) ==
            Now.AddHours(1).ToUnixTimeMilliseconds() + 1 && QueueStore.Compare(t,Row(Next)) < 0,
            "clock rollback and equal sequence numbers keep deterministic order");
        Check(t.Evaluate(Now.AddHours(2),false,false,true) == TurnAction.Keep &&
            t.Evaluate(Now.AddHours(2).AddTicks(1),false,false,true) == TurnAction.Expire, "queue timeout boundary");
        Check(t.Evaluate(Now,false,true,false) == TurnAction.Cancel && t.Evaluate(Now,false,false,false) == TurnAction.Abandoned,
            "cancellation takes precedence over coordinator loss");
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

    static int Main() {
        try {
            Sessions();
            StateMachine(Environment.CurrentDirectory);
            Persistence(Environment.CurrentDirectory);
            return 0;
        } catch (Exception error) { Console.Error.WriteLine(error); return 1; }
    }
}
