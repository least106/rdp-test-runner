# Model the operator gate and exercise the pinned handles on two silent, locally built
# throwaway processes. Never launch the review window, elevate or touch any installed task.
#requires -Version 5.1
param([switch]$SlowPreparation,[switch]$SlowDispatch)
$ErrorActionPreference='Stop'
if ($SlowPreparation -and $SlowDispatch) { throw 'Exercise the two delays in separate runs.' }
$src=& "$PSScriptRoot\..\Get-TestRunner.ps1"
. "$src\Common.ps1"
. "$src\Session.ps1"
function Require($value,$message) { if (!$value) { throw $message } }
function Reject([scriptblock]$action) { try { $null=& $action } catch { return }; throw 'Unsafe request accepted.' }

# Exercise the same binding used by RDP and console with the two-image fixture.
# The timestamps are synthetic. No dispatcher, desktop or prompt is started.
function Test-TrackedReview {
    Write-RdpJson "$inbox\$key.json" @{confirmCleanup=$plan;trackDelivery=$true} -Replace
    $tracked=Read-RdpJson "$active\result.json"
    $seed=[guid]::NewGuid().ToString('N')
    $tracked.exitReview.offerId=$seed
    $tracked.exitReview | Add-Member NoteProperty trackDelivery $true
    Write-RdpJson "$active\result.json" $tracked -Replace
    $decision=$choice.Clone()
    $decision.remind=$false
    Write-RdpJson "$inbox\$key.choice.json" $decision -Replace
    Require (!(Get-Match)) 'Missing initial delivery accepted.'
    $delivery=@{kind='initial';state='claimed';id=$key;original=$seed;batchId=$batchId;offerId=$offer
        busyAt=$issued.ToString('o');claimedAt=$issued.ToString('o');offeredAt=$issued.ToString('o')}
    Write-RdpJson "$inbox\$key.initial.json" $delivery
    Require (!(Get-Match)) 'A claim alone opened the first prompt.'
    $delivery.state='delivered'
    Write-RdpJson "$inbox\$key.initial.json" $delivery -Replace
    $bound=Get-Match
    Require ($bound -cmatch '^[A-F0-9]{64}$' -and $bound -cne $mixed) 'Tracked delivery lost the mixed-image binding.'
    foreach ($bad in @(@{original=$key},@{offerId=$seed},@{kind='busy'},@{batchId=$key},@{id=$offer},
            @{busyAt=$issued.AddSeconds(-1).ToString('o')},@{claimedAt=$issued.AddSeconds(-1).ToString('o')},
            @{offeredAt=$issued.AddSeconds(60).ToString('o')})) {
        $copy=$delivery.Clone()
        foreach ($name in $bad.Keys) { $copy[$name]=$bad[$name] }
        Write-RdpJson "$inbox\$key.initial.json" $copy -Replace
        Require (!(Get-Match)) "Initial delivery accepted invalid $($bad.Keys)."
    }
    Write-RdpJson "$inbox\$key.initial.json" $delivery -Replace
    $decision.offerId=$seed
    Write-RdpJson "$inbox\$key.choice.json" $decision -Replace
    Require (!(Get-Match)) 'The raw offer ID could still be used for consent.'
    'PASS tracked mixed-image cleanup requires the delivered initial question and matching batch'

    $old=[guid]::NewGuid().ToString('N')
    $delivery.offerId=$old
    Write-RdpJson "$inbox\$key.initial.json" $delivery -Replace
    $decision.offerId=$old
    $decision.choice='busy'
    $decision.remind=$true
    Write-RdpJson "$inbox\$key.choice.json" $decision -Replace
    $after=$issued.AddSeconds(3).ToString('o')
    $reminder=@{kind='busy';state='delivered';id=$key;original=$old;batchId=$batchId;offerId=$offer
        busyAt=$decision.chosenAt;claimedAt=$after;offeredAt=$after}
    Write-RdpJson "$inbox\$key.reminder.json" $reminder -Replace
    $answer=$choice.Clone()
    $answer.remind=$false
    $answer.chosenAt=$after
    Write-RdpJson "$inbox\$key.reply.json" $answer -Replace
    $busyDigest=Get-Match
    Require ($busyDigest -cmatch '^[A-F0-9]{64}$' -and $busyDigest -cne $bound) 'Tracked busy reminder rejected.'
    $decision.choice='showUac'
    $decision.remind=$false
    $decision.consoleLogon='123'
    Write-RdpJson "$inbox\$key.choice.json" $decision -Replace
    Require (!(Get-Match)) 'An earlier consent was treated as a busy reminder.'
    $reminder.kind='preWindowsTimeout'
    Write-RdpJson "$inbox\$key.reminder.json" $reminder -Replace
    Require (!(Get-Match)) 'Missing timeout evidence accepted.'
    $prior="$lab\state\jobs\$old"
    [void][IO.Directory]::CreateDirectory($prior)
    $receipt=$reviewStart.Clone()
    $receipt.id=$old
    $receipt.consoleLogon='123'
    $receipt.state='passed'
    $receipt.stage='complete'
    $receipt.exitCode=0
    $receipt.started=$issued.AddMilliseconds(100).ToString('o')
    $receipt.finished=$issued.AddSeconds(2).ToString('o')
    $begin=$reviewStart.Clone()
    $begin.id=$old
    $begin.started=$receipt.started
    $begin.consoleLogon='123'
    Write-RdpJson "$prior\started.json" $begin
    Write-RdpJson "$inbox\$old.json" @{id=$old;reviewOf=$key;mode='review';targetSessionId=$session;targetUserSid=$identity.UserSid
        originSessionId=$begin.originSessionId;consoleLogon='123';project=$begin.project;suite=$begin.suite;snapshot=$begin.snapshot}
    $attempt=@{id=$key;offerId=$old;batchId=$batchId;desktop='console';retry=$false;receivedAt=$issued.ToString('o')}
    Write-RdpJson "$inbox\$old.review-attempt.json" $attempt
    $dispatch=@{instance=[guid]::NewGuid().ToString('D')}
    Write-RdpJson "$inbox\$old.dispatch.json" $dispatch
    $receipt.exitReview=@{reviewJobId=$old;reason='dispatchTimeout';state='expired';stage='binding'
        uacRequested=$false;handoff='ready';consentDesktop='console';finished=$issued.AddSeconds(1).ToString('o')}
    Write-RdpJson "$prior\result.json" $receipt
    $lock=[IO.File]::Open("$prior\claimed",'CreateNew','Write','None')
    try { Require (!(Get-Match)) 'A still-running review permitted a retry.' } finally { $lock.Dispose() }
    $retryDigest=Get-Match
    Require ($retryDigest -cmatch '^[A-F0-9]{64}$' -and $retryDigest -cne $busyDigest) 'A fresh timeout answer was lost.'
    foreach ($marker in @("$inbox\$old.cancel","$inbox\$key.allow.json","$inbox\$old.not-started.json",
            "$inbox\$old.recovered.json","$prior\finish.claim","$prior\uac.request","$prior\console.ready",
            "$prior\console.result","$prior\console.guard")) {
        [IO.File]::WriteAllText($marker,'')
        try { Require (!(Get-Match)) "Prior attempt marker ignored: $marker" } finally { [IO.File]::Delete($marker) }
    }
    Write-RdpJson "$inbox\$old.dispatch.json" @{instance=$dispatch.instance;error='unknown'} -Replace
    Require (!(Get-Match)) 'A failed dispatch permitted a retry.'
    Write-RdpJson "$inbox\$old.dispatch.json" $dispatch -Replace
    $attempt.desktop='rdp'
    Write-RdpJson "$inbox\$old.review-attempt.json" $attempt -Replace
    Require (!(Get-Match)) 'A mismatched earlier desktop permitted a retry.'
    $attempt.desktop='console'
    Write-RdpJson "$inbox\$old.review-attempt.json" $attempt -Replace
    foreach ($bad in @(@{id=$offer},@{reviewOf=$offer},@{mode='run'},@{exitCode=1},@{stage='binding'},
            @{originSessionId=$session},@{session=($session+1)},@{userSid='other'},@{submitterSid='other'},
            @{snapshot=('c'*64)},@{project='other'},@{suite='other'},@{consoleLogon='124'},@{managed=$true},
            @{state='running'},@{finished=$issued.AddSeconds(4).ToString('o')})) {
        $copy=$receipt.Clone()
        foreach ($name in $bad.Keys) { $copy[$name]=$bad[$name] }
        Write-RdpJson "$prior\result.json" $copy -Replace
        Require (!(Get-Match)) "Retry accepted mismatched review $($bad.Keys)."
    }
    foreach ($bad in @(@{reviewJobId=$key},@{stage='windows'},@{reason='consentTimeout'},@{state='declined'},
            @{consentDesktop='rdp'},@{handoff='desktopUnavailable'},@{uacRequested=$true},@{uacRequested='false'},
            @{uacRequestedAt=$after},@{requestedAt=$after},@{helperExitCode=0},@{helperCheckMs=0},@{helperTiming=$null},
            @{helperExitCode=$null},@{finished=$null})) {
        $copy=$receipt.Clone()
        $copy.exitReview=$receipt.exitReview.Clone()
        foreach ($name in $bad.Keys) { $copy.exitReview[$name]=$bad[$name] }
        Write-RdpJson "$prior\result.json" $copy -Replace
        Require (!(Get-Match)) "Retry accepted conflicting receipt $($bad.Keys)."
    }
    $receipt.exitReview.Remove('uacRequested')
    Write-RdpJson "$prior\result.json" $receipt -Replace
    Require (!(Get-Match)) 'Missing explicit uacRequested=false treated as proof.'
    $receipt.exitReview.uacRequested=$false
    $receipt.exitReview.reason='preparationTimeout'
    foreach ($stage in @('binding','snapshot','desktop','helper')) {
        $receipt.exitReview.stage=$stage
        # Once binding completes the worker writes all three scalar fields.
        # In a batch the identities live in the original offer's instances.
        if ($stage -ne 'binding') {
            $receipt.exitReview.image=$null
            $receipt.exitReview.pid=$null
            $receipt.exitReview.created=$null
        }
        Write-RdpJson "$prior\result.json" $receipt -Replace
        $match=Get-Match
        if ($stage -eq 'helper') { Require (!$match) 'Uncertain helper state permitted retry.' }
        else { Require ($match -cmatch '^[A-F0-9]{64}$' -and $match -cne $retryDigest) "Missing retry binding for $stage." }
    }
    foreach ($field in 'pid','image','created') { $receipt.exitReview.Remove($field) }
    $receipt.exitReview.stage='binding'
    $receipt.exitReview.reason='dispatchTimeout'
    Write-RdpJson "$prior\result.json" $receipt -Replace
    Require ((Get-Match) -ceq $retryDigest) 'Restored timeout receipt failed.'
    Write-RdpJson "$inbox\$key.reply.json" $decision -Replace
    Require (!(Get-Match)) 'Replaying the previous answer permitted another prompt.'
    [IO.File]::Delete("$inbox\$key.reply.json")
    Require (!(Get-Match)) 'A retry without a fresh reply opened a prompt.'
    Write-RdpJson "$inbox\$key.json" @{confirmCleanup=$plan} -Replace
    Write-RdpJson "$active\result.json" $failed -Replace
    Write-RdpJson "$inbox\$key.choice.json" $choice -Replace
    Require ((Get-Match) -ceq $mixed) 'Legacy binding failed after tracked tests.'
    'PASS one new answer after a verified pre-Windows timeout, no consent replay or contradictory receipts'
}
. "$src\AutoDesktop.ps1"
$lab=Join-Path ([IO.Path]::GetTempPath()) ('rdp-exit-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory($lab)
$exe=Join-Path $lab 'SilentFixture.exe'
$children=@()
try {
    New-RdpFrameworkImage $exe @('class Fixture { static void Main() { System.Threading.Thread.Sleep(60000); } }')
    $fixture=@'
using System;
using System.Diagnostics;
using System.IO;
using System.Security.Principal;
using System.Threading;
namespace RdpTest {
    public static class GuardFixture {
        static void Check(bool value, string message) { if (!value) throw new Exception(message); }
        public static void VerifyWakeup(string dir) {
            var ready=System.IO.Path.Combine(dir,"console.ready");
            var result=System.IO.Path.Combine(dir,"result.json");
            var temp=ready+".tmp";
            System.IO.File.WriteAllText(temp,"");
            var thread=new Thread(new ThreadStart(delegate {
                Thread.Sleep(80);
                System.IO.File.Move(temp,ready);
            }));
            thread.Start();
            try {
                Check(ConsoleConsent.WaitForPublication(dir,System.Diagnostics.Stopwatch.StartNew()),"Lost ready rename.");
                Check(ConsoleConsent.WaitForPublication(dir,System.Diagnostics.Stopwatch.StartNew()),"Already published before listener.");
                System.IO.File.WriteAllText(result,"");
                Check(!ConsoleConsent.WaitForPublication(dir,System.Diagnostics.Stopwatch.StartNew()),"Terminal job accepted.");
            } finally { thread.Join(); }
        }
        public static void VerifyWarmup(string dir) {
            Directory.CreateDirectory(dir);
            const string choice="test.choice.json";
            var ready=Path.Combine(dir,"console.ready");
            File.WriteAllText(Path.Combine(dir,"started.json"),"{\"id\":\"test\",\"session\":2,\"workerPid\":12,\"interactive\":true}");
            File.WriteAllText(Path.Combine(dir,choice),"{\"choice\":\"showUac\"}");
            int attempts=0;
            Func<Run,bool> bind=delegate(Run start) {
                attempts++;
                return start.id=="test" && Run.ReadRecord<ExitChoice>(dir,choice).choice=="showUac";
            };
            foreach (var name in new[]{"started.json",choice}) {
                attempts=0;
                using (var held=File.Open(Path.Combine(dir,name),FileMode.Open,FileAccess.Read,FileShare.None)) {
                    var thread=new Thread(new ThreadStart(delegate {
                        Thread.Sleep(250);
                        held.Dispose();
                        Thread.Sleep(150);
                        File.WriteAllText(ready,"");
                    }));
                    thread.Start();
                    try {
                        Check(ConsoleConsent.WarmAndWaitForPublication(dir,Stopwatch.StartNew(),bind) &&
                            File.Exists(ready),"Transient conflict lost the publication: "+name);
                    } finally { thread.Join(); }
                }
                Check(attempts==(name==choice ? 1 : 0),"Repeated warmup or missed contention.");
                Check(bind(Run.Read(dir,"started.json")),"Fresh read failed.");
                File.Delete(ready);
            }
            File.WriteAllText(ready,"");
            Check(!ConsoleConsent.WarmAndWaitForPublication(dir,Stopwatch.StartNew(),delegate { return false; }),
                "Invalid route accepted.");
            using (var held=File.Open(Path.Combine(dir,choice),FileMode.Open,FileAccess.ReadWrite,FileShare.ReadWrite)) {
                held.Lock(0,1);
                Check(ConsoleConsent.WarmAndWaitForPublication(dir,Stopwatch.StartNew(),bind),"Byte-range conflict aborted wait.");
                File.WriteAllText(Path.Combine(dir,"result.json"),"");
                Check(!ConsoleConsent.WarmAndWaitForPublication(dir,Stopwatch.StartNew(),bind),"Terminal job accepted after conflict.");
            }
            File.Delete(Path.Combine(dir,choice));
            try { ConsoleConsent.WarmAndWaitForPublication(dir,Stopwatch.StartNew(),bind); }
            catch (FileNotFoundException) { return; }
            throw new Exception("Missing consent was mistaken for a sharing conflict.");
        }
        public static void VerifyProfile() {
            var clock=new ReviewClock(System.Diagnostics.Stopwatch.GetTimestamp());
            using(var stream=new System.IO.MemoryStream()) {
                clock.Save(stream);
                Check(stream.Length==0,"Unexpected partial profile.");
                for(int i=0;i<6;i++) clock.Mark();
                clock.Save(stream);
                Check(stream.Length==28 && BitConverter.ToInt32(stream.ToArray(),0)==1,"Profile format mismatch.");
            }
            int here=System.Diagnostics.Process.GetCurrentProcess().SessionId;
            Check(TestSessionApi.BoundSessions(0).Length==0 &&
                  TestSessionApi.BoundSessions(here,-1).Length==0,"Invalid session accepted.");
            if (here>0) {
                var rows=TestSessionApi.BoundSessions(here);
                Check(rows.Length==1 && rows[0].Id==here,"Unexpected WTS session.");
            }
        }
        public static void VerifyTiming() {
            var t=DateTime.UtcNow;
            var r=new Run { mode="review",interactive=true,managed=false,originSessionId=1,session=3,
                userSid="A",submitterSid="A",consoleLogon="123" };
            Check(ConsoleConsent.ValidRoute(r,1,1,"A",123) && !ConsoleConsent.ValidRoute(r,1,2,"A",123) &&
                !ConsoleConsent.ValidRoute(r,2,2,"A",123) && !ConsoleConsent.ValidRoute(r,1,1,"B",123) &&
                !ConsoleConsent.ValidRoute(r,1,1,"A",124),"Wrong console, user or logon.");
            r.session=1;
            Check(!ConsoleConsent.ValidRoute(r,1,1,"A",123),"Console process admitted.");
            r.session=3;
            r.managed=true;
            Check(!ConsoleConsent.ValidRoute(r,1,1,"A",123),"Managed desktop admitted.");
            Check(Activity.Covers(-1920,0,0,1080,-1920,0,0,1080) &&
                !Activity.Covers(0,0,1920,1040,0,0,1920,1080) &&
                !Activity.Covers(0,0,1920,1080,0,0,0,0),"Fullscreen bounds.");
            Check(ExitConfirmation.Timely(t,t,t.AddMilliseconds(450),t.AddMilliseconds(16904)),"Slow snapshot rejected.");
            Check(ExitConfirmation.Timely(t,t,t.AddMilliseconds(540),t.AddMilliseconds(26416)),"Second slow snapshot rejected.");
            Check(ExitConfirmation.Timely(t,t,t.AddMilliseconds(14999),t.AddMilliseconds(59999)),"Valid near-limit review lost.");
            Check(ExitConfirmation.Timely(t,t,t.AddSeconds(15),t.AddSeconds(16)),"Legacy 15 s cutoff still applies.");
            Check(ExitConfirmation.Timely(t.AddSeconds(-299),t,t.AddMilliseconds(29785),t.AddSeconds(47)),
                "Valid choice lost during worker startup.");
            Check(ExitConfirmation.Timely(t,t,t.AddMilliseconds(59998),t.AddMilliseconds(59999)),"Late but valid dispatch lost.");
            Check(!ExitConfirmation.Timely(t,t,t.AddSeconds(60),t.AddSeconds(60)),"Expired dispatch accepted.");
            Check(!ExitConfirmation.Timely(t,t,t.AddMilliseconds(29785),t.AddSeconds(60)),"Dispatch restarted the preparation clock.");
            Check(!ExitConfirmation.Timely(t,t,t,t.AddSeconds(60)),"Late preparation accepted.");
            Check(!ExitConfirmation.Timely(t,t,t.AddSeconds(-1),t),"Worker predates consent.");
            Check(!ExitConfirmation.Timely(t,t,t.AddSeconds(1),t),"Preparation predates worker.");
            Check(!ExitConfirmation.Timely(t.AddMinutes(-5),t,t,t),"Expired choice accepted.");
        }
        public static string Match(string root,int session,long logon,string key) {
            string sid=WindowsIdentity.GetCurrent().User.Value;
            var row=ExitConfirmation.Match(root,key,sid,session,logon);
            return row==null ? "" : row.Digest;
        }
        public static void CheckScoped(string root, int session, long logon, string key, int pid) {
            var catalog=Catalog.Scan(root,WindowsIdentity.GetCurrent().User.Value,session,logon,key);
            Check(catalog.Skipped==0 && catalog.ActiveJobs==0 && catalog.Items.Length==1 &&
                  catalog.Items[0].Job.id==key && catalog.Items[0].App.pid==pid,"Unrelated starts were read or outcome changed.");
        }
        public static void CheckRecordLimit(string dir) {
            const string name="size.json";
            var path=System.IO.Path.Combine(dir,name);
            var json="{\"id\":\"test\",\"session\":2,\"workerPid\":12,\"interactive\":true}".PadRight(131072);
            System.IO.File.WriteAllBytes(path,System.Text.Encoding.UTF8.GetBytes(json));
            Check(Run.Read(dir,name).id=="test","Record at limit rejected.");
            System.IO.File.AppendAllText(path," ");
            try { Run.Read(dir,name); }
            catch(System.IO.InvalidDataException) { return; }
            throw new Exception("Oversized record accepted.");
        }
        public static bool Notify(string root, int session, long logon, string key) {
            return Catalog.StillRunning(root,key) &&
                Catalog.Scan(root,WindowsIdentity.GetCurrent().User.Value,session,logon).CanNotify(key);
        }
        public static string[] Find(string root, int session, long logon) {
            var catalog=Catalog.Scan(root,WindowsIdentity.GetCurrent().User.Value,session,logon);
            var list=new System.Collections.Generic.List<string>();
            list.Add(catalog.ActiveJobs.ToString());
            foreach (var row in catalog.Items)
                list.Add(row.Job.id+" "+(row.Running ? "live" : "old")+" "+row.Title+" "+row.App.pid);
            return list.ToArray();
        }
        public static void Verify(string exe) {
            Check(ExitConfirmation.SafeText("Window test") && !ExitConfirmation.SafeText("fake\ntarget") &&
                !ExitConfirmation.SafeText("case \u202e exe") && !ExitConfirmation.SafeText(new string('a',81)),
                "Unsafe text allowed.");
            string key=Guid.NewGuid().ToString("N");
            Check(Catalog.ValidKey(key) && !Catalog.ValidKey("") && !Catalog.ValidKey(key+"1") &&
                !Catalog.ValidKey(Guid.Empty.ToString("N")) && !Catalog.ValidKey("../"+key),
                "Discovery accepted a missing, invalid or truncated job ID.");
            Check(ExitPermit.SafeFlags(true,false,true,0xfffffffe), "Normal protection level rejected.");
            Check(!ExitPermit.SafeFlags(true,true,true,0xfffffffe) &&
                  !ExitPermit.SafeFlags(false,false,true,0xfffffffe) &&
                  !ExitPermit.SafeFlags(true,false,false,0xfffffffe) &&
                  !ExitPermit.SafeFlags(true,false,true,0), "Critical, protected or unknown process admitted.");
            foreach (string image in new [] {"FanControl.exe","consent.exe","lsass.exe","powershell.exe","cmd.exe",
                    "WindowsTerminal.exe","explorer.exe","RdpDesktop.exe","RdpCleanup.exe","dwm.exe","svchost.exe"}) {
                Check(!ExitPermit.AllowedPath(@"D:\Tools\"+image,null,null), "Name protection lost.");
                Check(!ExitPermit.AllowedPath(exe,image,null), "Original name protection lost.");
            }
            Check(!ExitPermit.AllowedPath(Environment.SystemDirectory+@"\sample.exe",null,null) &&
                !ExitPermit.AllowedPath(exe,"sample.exe","Microsoft Corporation") &&
                !ExitPermit.AllowedPath(@"\\server\share\app.exe",null,null) &&
                !ExitPermit.AllowedPath("D:\\Tools\\\u202eexe.app.exe",null,null), "Unsafe path accepted.");
            DateTime now=DateTime.UtcNow;
            Check(Review.Within(TimeSpan.Zero,now,now.AddMinutes(1)) && !Review.Within(TimeSpan.Zero,now,now) &&
                !Review.Within(TimeSpan.FromMinutes(10),now,now.AddDays(1)), "Approval lifetime broken.");
            string sid=WindowsIdentity.GetCurrent().User.Value;
            var start = new Run { id="abc",session=17,workerPid=55,interactive=true,managed=false,
                originSessionId=1,userSid=sid,submitterSid=sid,mode="run" };
            var run = new Run { id="abc",session=17,workerPid=55,rootPid=65,interactive=true,externalProcesses=new Seen[0] };
            Check(run.Matches(start,"abc",sid,17) && !run.Matches(start,"def",sid,17) && !run.Matches(start,"abc",sid,18)
                && !run.Matches(start,"abc","another",17), "Wrong job, session or SID accepted.");
            start.managed=true;
            Check(!run.Matches(start,"abc",sid,17), "Managed desktop admitted.");
        }
        public static IDisposable PermitForTest(string id, int session, int pid, string stamp) {
            var run=new Run { id=id,session=session,workerPid=33,rootPid=42,
                rootStartedAt=DateTime.UtcNow.AddMinutes(-1).ToString("o"),observedAt=DateTime.UtcNow.ToString("o") };
            var permit=new ExitPermit(run,new Seen { pid=pid,created=stamp,state="present" },WindowsIdentity.GetCurrent().User.Value);
            permit.Arm();
            return permit;
        }
        public static void Exercise(string id, int session, int pid, int other, string stamp) {
            string sid=WindowsIdentity.GetCurrent().User.Value;
            var run=new Run { id=id,session=session,workerPid=33,rootPid=42,
                rootStartedAt=DateTime.UtcNow.AddMinutes(-1).ToString("o"),observedAt=DateTime.UtcNow.ToString("o") };
            var app=new Seen { pid=pid,created=stamp,state="present" };
            bool denied=false;
            app.created=(Int64.Parse(stamp)+1).ToString();
            try { using (new ExitPermit(run,app,sid)) {} } catch (UnauthorizedAccessException) { denied=true; }
            Check(denied,"Recycled PID was accepted.");
            app.created=stamp;
            using (var permit=new ExitPermit(run,app,sid)) {
                permit.Arm();
                Check(Activity.Approved(id,session,pid,stamp) && !Activity.Approved(id,session,other,stamp) &&
                    !Activity.Approved(Guid.NewGuid().ToString("N"),session,pid,stamp),"Approval leaked to another job.");
                using (var request=new EventWaitHandle(false,EventResetMode.ManualReset,Activity.Signal(id,session,pid,stamp)+".request")) {
                    Check(permit.Finished(delegate {return false;}) && !request.WaitOne(0),"Expired review acknowledged.");
                }
            }
            Check(!Activity.Approved(id,session,pid,stamp) && Activity.Inspect(pid,session)[0]=="present","Revocation failed.");
            using (var permit=new ExitPermit(run,app,sid)) {
                permit.Arm();
                string response=null;
                var thread=new Thread(new ThreadStart(delegate {response=Activity.Request(id,session,pid,stamp);}));
                thread.Start();
                while (thread.IsAlive && !permit.Finished(delegate {return true;})) Thread.Sleep(20);
                thread.Join();
                Check(response=="acknowledged","No confirmation from the pinned fixture.");
            }
        }
    }
}
'@
    $sources=[string[]]@((Get-IsolatedTestSessionSource),[IO.File]::ReadAllText("$src\ProcessActivity.cs"),
        [IO.File]::ReadAllText("$src\ReviewFingerprints.cs"),[IO.File]::ReadAllText("$src\ExitReview.cs"),$fixture)
    if ($PSEdition -eq 'Core') {
        [IO.File]::WriteAllText("$lab\Session.cs",$sources[0])
        [IO.File]::WriteAllText("$lab\GuardFixture.cs",$fixture)
        Add-Type -Path "$lab\Session.cs","$src\ProcessActivity.cs","$src\ReviewFingerprints.cs","$src\ExitReview.cs","$lab\GuardFixture.cs" -ReferencedAssemblies (Get-RdpCoreReferences) -CompilerOptions '/define:RDP_CORE'
    } else {
        $dll=Join-Path $lab 'GuardFixture.dll'
        New-RdpFrameworkImage $dll $sources -Target library
        $null=[Reflection.Assembly]::Load([IO.File]::ReadAllBytes($dll))
    }
    $identity=Get-RdpExecutionIdentity
    if ($identity.Elevated) { throw 'Run the exit review checks without elevation.' }
    [void][IO.Directory]::CreateDirectory("$lab\signal")
    [RdpTest.GuardFixture]::VerifyWakeup("$lab\signal")
    'PASS console rename wakes the reader, original file remains authoritative and terminal jobs win'
    [RdpTest.GuardFixture]::VerifyWarmup("$lab\prefetch")
    'PASS console warmup tolerates temporary sharing and byte locks, invalid or terminal records still fail closed'
    [RdpTest.GuardFixture]::CheckRecordLimit("$lab\signal")
    'PASS bounded reads accept the exact limit and reject the next byte'
    [RdpTest.GuardFixture]::VerifyProfile()
    'PASS helper clock exports only complete numeric samples and WTS queries stay scoped'
    [RdpTest.GuardFixture]::VerifyTiming()
    'PASS slow preparations remain eligible, stale starts, stale choices and reversed clocks are rejected'
    [RdpTest.GuardFixture]::Verify($exe)
    'PASS critical, protected, unknown, system, shell, fan, runner and mismatched jobs refused; expiry checked'
    $session=$identity.Session
    $key=[guid]::NewGuid().ToString('N')
    foreach ($n in 1,2) { $children+=Start-Process -FilePath $exe -WindowStyle Hidden -PassThru }
    $different="$lab\Second Window.exe"
    [IO.File]::Copy($exe,$different)
    $third=Start-Process -FilePath $different -WindowStyle Hidden -PassThru
    $children+=$third
    $first=$children[0]
    $second=$children[1]
    $null=$first.Handle
    $stamp=[RdpTest.Activity]::Inspect($first.Id,$session)[1]
    function New-ObservedApp($child,$jobId,[switch]$Finished) {
        $dir="$lab\state\jobs\$jobId"
        $null=[IO.Directory]::CreateDirectory($dir)
        $time=$child.StartTime.ToUniversalTime().AddSeconds(-1).ToString('o')
        $start=@{id=$jobId;session=$session;workerPid=$PID;interactive=$true;managed=$false;originSessionId=($session+1)
            started=$time;project='test';suite='observe';mode='run';userSid=$identity.UserSid;submitterSid=$identity.UserSid}
        $app=@{pid=$child.Id;created=[RdpTest.Activity]::Inspect($child.Id,$session)[1];state='present'}
        $a=@{id=$jobId;session=$session;workerPid=$PID;interactive=$true;rootPid=42;rootStartedAt=$time
            observedAt=[DateTime]::UtcNow.ToString('o');externalProcesses=@($app)}
        Write-RdpJson "$dir\started.json" $start
        Write-RdpJson "$dir\activity.json" $a
        if ($Finished){Write-RdpJson "$dir\result.json" $start}
        return $dir
    }
    $oldId=[guid]::NewGuid().ToString('N')
    $active=New-ObservedApp $first $key
    $done=New-ObservedApp $second $oldId -Finished
    $claim=[IO.File]::Open("$active\claimed",'CreateNew','Write','None')
    $logon=[DateTime]::UtcNow.AddMinutes(-1).ToFileTimeUtc()
    try {
        $list=[RdpTest.GuardFixture]::Find($lab,$session,$logon)
        Require ($list.Count -eq 3 -and $list[0] -eq '1' -and $list[1] -ceq "$key live test / observe $($first.Id)" -and
            $list[2] -ceq "$oldId old test / observe $($second.Id)") "Wrong automatic list: $list"
        # A task with no observations is still an active owner until it ends.
        $empty=New-ObservedApp $first ([guid]::NewGuid().ToString('N'))
        [IO.File]::Delete("$empty\activity.json")
        $lease=[IO.File]::Open("$empty\claimed",'CreateNew','Write','None')
        try {
            $missing=[RdpTest.GuardFixture]::Find($lab,$session,$logon)
            Require ($missing[0] -eq '2' -and $missing.Length -eq 3) 'Overlooked running job without activity'
        } finally { $lease.Dispose() }
        [IO.File]::WriteAllText("$empty\result.json",'{}')
        Require (([RdpTest.GuardFixture]::Find($lab,$session,$logon) -join '|') -ceq ($list -join '|')) 'Empty historical job affected ownership'
        'PASS only completed jobs without observations skip historical deserialization'
        Require ([RdpTest.GuardFixture]::Find($lab,($session+1),$logon).Length -eq 1) 'Listed another desktop.'
        Require ([RdpTest.GuardFixture]::Find($lab,$session,[DateTime]::UtcNow.ToFileTimeUtc()).Length -eq 1) 'Listed a previous logon.'
        Require ([RdpTest.GuardFixture]::Notify($lab,$session,$logon,$key)) 'Missing notice for live job.'
        Require (![RdpTest.GuardFixture]::Notify($lab,$session,$logon,$oldId)) 'Historical task could show a notice.'
        Require (![RdpTest.GuardFixture]::Notify($lab,$session,$logon,'..')) 'Invalid notice accepted.'
        $registration=[guid]::NewGuid().ToString('N')
        $folder="$lab\snapshots\$registration"
        [void][IO.Directory]::CreateDirectory($folder)
        [void][IO.Directory]::CreateDirectory("$lab\registry")
        [IO.File]::Copy($exe,"$folder\SilentFixture.exe")
        $desc='One selected sample'
        $reg=@{project='test';snapshot=('a'*64);snapshotRoot=$folder;sourceRoot=$lab;submitterSids=@($identity.UserSid)
            cleanupTarget=@{suite='observe';image='SilentFixture.exe';sha256=(Get-FileHash $exe).Hash}}
        Write-RdpJson "$lab\registry\test.json" $reg
        $start=Read-RdpJson "$active\started.json"
        $start|Add-Member NoteProperty snapshot $reg.snapshot
        $start|Add-Member NoteProperty confirmCleanup @{image='SilentFixture.exe';registration=$registration;description=$desc}
        Write-RdpJson "$active\started.json" $start -Replace
        $a=Read-RdpJson "$active\activity.json"
        $a.externalProcesses[0]|Add-Member NoteProperty image 'SilentFixture.exe'
        $a.externalProcesses[0]|Add-Member NoteProperty observedAt $a.observedAt
        $a|Add-Member NoteProperty rootExitedAt $a.observedAt
        $a|Add-Member NoteProperty rootExitCode 0
        Write-RdpJson "$active\activity.json" $a -Replace
        # The test has completed and released the queue. Only a second, matching
        # live review job may request Windows consent. The fixture opens no UI.
        $offer=[guid]::NewGuid().ToString('N')
        $review="$lab\state\jobs\$offer"
        $inbox="$lab\state\inbox\$($identity.UserSid)"
        [void][IO.Directory]::CreateDirectory($review)
        [void][IO.Directory]::CreateDirectory($inbox)
        $issued=[datetime]::UtcNow
        $outcome=@{id=$key;state='passed';exitCode=0;session=$session;workerPid=$PID;interactive=$true;originSessionId=($session+1)
            project='test';suite='observe';snapshot=$reg.snapshot;userSid=$identity.UserSid;submitterSid=$identity.UserSid
            exitReview=@{state='awaitingChoice';offerId=$offer;offeredAt=$issued.ToString('o');image='SilentFixture.exe'
                logon=[string]$logon;pid=$first.Id;created=$stamp}}
        Write-RdpJson "$active\result.json" $outcome
        $reviewStart=@{id=$offer;reviewOf=$key;mode='review';interactive=$true;managed=$false;state='running';workerPid=$PID
            originSessionId=($session+1);session=$session;userSid=$identity.UserSid;submitterSid=$identity.UserSid
            project='test';suite='observe';snapshot=$reg.snapshot}
        Write-RdpJson "$review\started.json" $reviewStart
        $choice=@{id=$key;offerId=$offer;choice='keep';chosenAt=$issued.ToString('o')}
        Write-RdpJson "$inbox\$key.choice.json" $choice
        function Get-Match { [RdpTest.GuardFixture]::Match($lab,$session,$logon,$offer) }
        # Both the initial choice and the synthetic reminder precede worker admission.
        $waitMs=if ($SlowDispatch) { 29785 } else { 3100 }
        Start-Sleep -Milliseconds $waitMs
        $activeClaim=[IO.File]::Open("$review\claimed",'CreateNew','Write','None')
        if ($SlowPreparation) { Start-Sleep -Seconds 24 }
        if ($SlowDispatch) { Start-Sleep -Seconds 3 }
        $lease=[IO.File]::Open("$review\finish.claim",'CreateNew','Write','None')
        try {
            Require (!(Get-Match)) 'Keep opened consent.'
            $choice.choice='showUac'
            Write-RdpJson "$inbox\$key.choice.json" $choice -Replace
            $outcome.exitReview.offeredAt=$issued.AddMinutes(-5).ToString('o')
            Write-RdpJson "$active\result.json" $outcome -Replace
            Require (!(Get-Match)) 'Expired choice accepted.'
            $outcome.exitReview.offeredAt=$issued.ToString('o')
            $outcome.exitReview.logon=[string]($logon+1)
            Write-RdpJson "$active\result.json" $outcome -Replace
            Require (!(Get-Match)) 'A different logon reused a choice.'
            $outcome.exitReview.logon=[string]$logon
            $outcome.exitReview.created=[string]([long]$stamp+1)
            Write-RdpJson "$active\result.json" $outcome -Replace
            Require (!(Get-Match)) 'Wrong process instance accepted.'
            $outcome.exitReview.created=$stamp
            Write-RdpJson "$active\result.json" $outcome -Replace
            $digest=Get-Match
            Require ($digest -cmatch '^[A-F0-9]{64}$') 'Dedicated registered sample not recognized.'
            $peer=New-ObservedApp $first ([guid]::NewGuid().ToString('N'))
            $peerStart=Read-RdpJson "$peer\started.json"
            $peerStart.project='other-project'
            Write-RdpJson "$peer\started.json" $peerStart -Replace
            $peerActivity=Read-RdpJson "$peer\activity.json"
            [IO.File]::Delete("$peer\activity.json")
            $otherClaim=[IO.File]::Open("$peer\claimed",'CreateNew','Write','None')
            try { Require (!(Get-Match)) 'A live job without activity must block confirmation.' }
            finally { $otherClaim.Dispose() }
            [IO.File]::WriteAllText("$peer\result.json",'{}')
            Require ((Get-Match) -ceq $digest) 'A finished job without activity blocked confirmation.'
            Write-RdpJson "$peer\activity.json" $peerActivity
            [IO.Directory]::SetLastWriteTimeUtc($peer,[DateTime]::UtcNow.AddDays(-1))
            Require (!(Get-Match)) 'Ignored an older cross-project owner of the same instance.'
            $peerActivity.externalProcesses[0].created=([long]$stamp+1).ToString()
            Write-RdpJson "$peer\activity.json" $peerActivity -Replace
            Require ((Get-Match) -ceq $digest) 'PID reuse prevented confirmation.'
            'PASS live jobs block before observation and a changed cross-project claim is rechecked by PID and creation time'
            # An invalid start would increment Skipped if the scoped scan opened
            # it. Repeat with unrelated instances, then add a conflict at the end.
            foreach ($i in 1..32) {
                $otherId=[guid]::NewGuid().ToString('N')
                $otherDir=New-ObservedApp $second $otherId -Finished
                [IO.File]::WriteAllText("$otherDir\started.json",'{')
            }
            [RdpTest.GuardFixture]::CheckScoped($lab,$session,$logon,$key,$first.Id)
            $peerActivity.externalProcesses[0].created=$stamp
            Write-RdpJson "$peer\activity.json" $peerActivity -Replace
            Require (!(Get-Match)) 'A previous catalog hid a new conflict.'
            $peerActivity.externalProcesses=@()
            Write-RdpJson "$peer\activity.json" $peerActivity -Replace
            Require ((Get-Match) -ceq $digest) 'Stale conflict after activity replacement.'
            'PASS scoped lookup skips unrelated starts and observes a new conflict after many unrelated records'
            $choice.consoleLogon='123'
            Write-RdpJson "$inbox\$key.choice.json" $choice -Replace
            Require (!(Get-Match)) 'Changed destination redirected an RDP choice.'
            $reviewStart.consoleLogon='123'
            Write-RdpJson "$review\started.json" $reviewStart -Replace
            $newDigest=Get-Match
            Require ($newDigest -cmatch '^[A-F0-9]{64}$' -and $newDigest -cne $digest) 'Console login missing from binding.'
            $choice.Remove('consoleLogon')
            Write-RdpJson "$inbox\$key.choice.json" $choice -Replace
            Require (!(Get-Match)) 'Removed choice fell back to RDP.'
            $reviewStart.Remove('consoleLogon')
            Write-RdpJson "$review\started.json" $reviewStart -Replace
            Require ((Get-Match) -ceq $digest) 'Default consent changed.'
            'PASS the one-time console choice must match the review and cannot switch desktops'
            if ($SlowPreparation -or $SlowDispatch) {
                $delay=([IO.File]::GetCreationTimeUtc("$review\finish.claim")-$issued).TotalSeconds
                $admission=([IO.File]::GetCreationTimeUtc("$review\claimed")-$issued).TotalSeconds
                Require ($delay -gt 26 -and $delay -lt 60 -and !(Test-Path "$review\uac.request")) 'Did not exercise the slow path without elevation.'
                if ($SlowDispatch) { Require ($admission -gt 29 -and $delay -gt 32) 'Expected late admission.' }
                "PASS actual locked claims still bind after $admission seconds to dispatch and $delay seconds total, no UAC"
            }
            # Bind a second question to the original busy choice, never to a
            # previous consent, another job, or an expired/replayed selection.
            $initial=[guid]::NewGuid().ToString('N')
            $outcome.exitReview.offerId=$initial
            Write-RdpJson "$active\result.json" $outcome -Replace
            $busy=@{id=$key;offerId=$initial;choice='busy';remind=$true;chosenAt=$issued.ToString('o')}
            Write-RdpJson "$inbox\$key.choice.json" $busy -Replace
            $note=@{id=$key;original=$initial;state='issued';offerId=$offer;busyAt=$busy.chosenAt;offeredAt=$issued.AddSeconds(3).ToString('o')}
            Write-RdpJson "$inbox\$key.reminder.json" $note
            $reply=@{id=$key;offerId=$offer;choice='keep';chosenAt=$note.offeredAt}
            Write-RdpJson "$inbox\$key.reply.json" $reply
            Require (!(Get-Match)) 'Keep on a reminder requested UAC.'
            $reply.choice='showUac'
            Write-RdpJson "$inbox\$key.reply.json" $reply -Replace
            $newDigest=Get-Match
            Require ($newDigest -cmatch '^[A-F0-9]{64}$' -and $newDigest -cne $digest) 'Fresh idle reminder lost its binding.'
            $note.state='claimed'
            Write-RdpJson "$inbox\$key.reminder.json" $note -Replace
            Require (!(Get-Match)) 'Unacknowledged claim permitted UAC.'
            $note.state='delivered'
            $note.claimedAt=$note.offeredAt
            Write-RdpJson "$inbox\$key.reminder.json" $note -Replace
            Require ((Get-Match) -cmatch '^[A-F0-9]{64}$') 'Valid delivery rejected.'
            $note.claimedAt=$issued.AddSeconds(-60).ToString('o')
            Write-RdpJson "$inbox\$key.reminder.json" $note -Replace
            Require (!(Get-Match)) 'Late delivery accepted.'
            $note.claimedAt=$note.offeredAt
            Write-RdpJson "$inbox\$key.reminder.json" $note -Replace
            'PASS confirmation helper independently rejects an unacknowledged or invalid reminder claim'
            $busy.remind=$false
            Write-RdpJson "$inbox\$key.choice.json" $busy -Replace
            Require (!(Get-Match)) 'Old busy record reused.'
            $busy.remind=$true
            Write-RdpJson "$inbox\$key.choice.json" $busy -Replace
            $note.offeredAt=$issued.AddSeconds(2).ToString('o')
            Write-RdpJson "$inbox\$key.reminder.json" $note -Replace
            Require (!(Get-Match)) 'Quiet interval ignored.'
            $note.offeredAt=$reply.chosenAt
            $note.original=$offer
            Write-RdpJson "$inbox\$key.reminder.json" $note -Replace
            Require (!(Get-Match)) 'Mismatched reminder accepted.'
            $outcome.exitReview.offerId=$offer
            Write-RdpJson "$active\result.json" $outcome -Replace
            Write-RdpJson "$inbox\$key.choice.json" $choice -Replace
            'PASS helper revalidates the busy decision, idle interval and distinct one-use reply'
            $start.confirmCleanup.description='Changed after preview'
            Write-RdpJson "$active\started.json" $start -Replace
            Require ((Get-Match) -cne $digest) 'Unbound purpose.'
            $start.confirmCleanup.description=$desc
            Write-RdpJson "$active\started.json" $start -Replace
            $a.externalProcesses+=@{pid=$second.Id;created='55';state='unknown';image='second.exe'}
            Write-RdpJson "$active\activity.json" $a -Replace
            Require (!(Get-Match)) 'Ambiguous instance accepted.'
            $a.externalProcesses=@($a.externalProcesses[0])
            Write-RdpJson "$active\activity.json" $a -Replace
            # Both ordinary fixtures must have unambiguous provenance. Matching
            # exercises verification only and never launches UAC or terminates.
            $oldActivity=Read-RdpJson "$done\activity.json"
            $additional=$oldActivity.externalProcesses[0]
            $additional | Add-Member NoteProperty image 'SilentFixture.exe'
            $additional | Add-Member NoteProperty observedAt $a.observedAt
            $a.externalProcesses+=@($additional)
            $single=$outcome.exitReview
            $batchId=[guid]::NewGuid().ToString('N')
            $sorted=@($a.externalProcesses|Sort-Object pid)
            $outcome.exitReview=@{state='awaitingChoice';offerId=$offer;offeredAt=$issued.ToString('o');image='SilentFixture.exe'
                logon=[string]$logon;batchId=$batchId;instances=$sorted}
            $choice.batchId=$batchId
            Write-RdpJson "$inbox\$key.choice.json" $choice -Replace
            Write-RdpJson "$active\result.json" $outcome -Replace
            Write-RdpJson "$active\activity.json" $a -Replace
            Require (!(Get-Match)) 'Cross-job ambiguity was accepted.'
            $oldActivity.externalProcesses=@()
            Write-RdpJson "$done\activity.json" $oldActivity -Replace
            $multiDigest=Get-Match
            Require ($multiDigest -cmatch '^[A-F0-9]{64}$' -and $multiDigest -cne $digest) 'Missing batch match.'
            $choice.batchId=$key
            Write-RdpJson "$inbox\$key.choice.json" $choice -Replace
            Require (!(Get-Match)) 'Different batch accepted.'
            $choice.batchId=$batchId
            Write-RdpJson "$inbox\$key.choice.json" $choice -Replace
            $outcome.exitReview.instances=@($sorted[0],$sorted[0])
            Write-RdpJson "$active\result.json" $outcome -Replace
            Require (!(Get-Match)) 'Duplicate target accepted.'
            $outcome.exitReview.instances=@($sorted[1],$sorted[0])
            Write-RdpJson "$active\result.json" $outcome -Replace
            Require (!(Get-Match)) 'Reordered outcome mask accepted.'
            $outcome.exitReview.instances=$sorted
            Write-RdpJson "$active\result.json" $outcome -Replace
            Require ((Get-Match) -ceq $multiDigest) 'Stable batch binding lost.'
            # The two approved paths may differ. Other windows never join the set.
            & {
                $plan=@{image=$null;registration=$registration;description='Test pair';targets=@(New-RdpRunTargets "$exe|$different")}
                $begin=Read-RdpJson "$active\started.json"
                $begin.confirmCleanup=$plan
                $unbound=Read-RdpJson "$lab\registry\test.json"
                $unbound.PSObject.Properties.Remove('cleanupTarget')
                $failed=Read-RdpJson "$active\result.json"
                $failed.state='testFailed'
                $failed.exitCode=19
                $failed|Add-Member -NotePropertyMembers @{confirmCleanup=$plan;processExitCode=19;stage='test';reason='processExit'}
                $observed=Read-RdpJson "$active\activity.json"
                $observed.rootExitCode=19
                $observed|Add-Member -NotePropertyMembers @{exitSource='processExit';rootTerminationRequested=$false}
                $other=[pscustomobject]@{pid=$third.Id;created=[RdpTest.Activity]::Inspect($third.Id,$session)[1];image='Second Window.exe'
                    state='present';observedAt=$a.observedAt}
                $pair=@($a.externalProcesses[0],$other|Sort-Object { [int]$_.pid })
                Require ($pair[0].pid -lt $pair[1].pid) 'Expected two ordered test instances.'
                $observed.externalProcesses=$pair+@(@{pid=4;created=$stamp;image='svchost.exe';state='present'})
                $failed.exitReview.image=$null
                $failed.exitReview.instances=$pair
                Write-RdpJson "$active\started.json" $begin -Replace
                Write-RdpJson "$inbox\$key.json" @{confirmCleanup=$plan}
                Write-RdpJson "$lab\registry\test.json" $unbound -Replace
                Write-RdpJson "$active\result.json" $failed -Replace
                Write-RdpJson "$active\activity.json" $observed -Replace
                $mixed=Get-Match
                Require ($mixed -cmatch '^[A-F0-9]{64}$' -and $mixed -cne $multiDigest) 'Unregistered mixed pair unavailable.'
                Test-TrackedReview
                $observed.rootTerminationRequested=$true
                Write-RdpJson "$active\activity.json" $observed -Replace
                Require (!(Get-Match)) 'Termination treated as an ordinary failure.'
                $observed.rootTerminationRequested=$false
                Write-RdpJson "$active\activity.json" $observed -Replace
                $failed.state='timedOut'
                Write-RdpJson "$active\result.json" $failed -Replace
                Require (!(Get-Match)) 'Timeout permitted.'
                $failed.state='testFailed'
                $plan.targets[1].path=$exe
                Write-RdpJson "$active\result.json" $failed -Replace
                Require (!(Get-Match)) 'Path substituted after observation.'
                $plan.targets[1].path=$different
                $plan.targets[1].sha256='F'*64
                Write-RdpJson "$active\started.json" $begin -Replace
                Write-RdpJson "$active\result.json" $failed -Replace
                Write-RdpJson "$inbox\$key.json" @{confirmCleanup=$plan} -Replace
                Require (!(Get-Match)) 'Unverified application hash.'
                Write-RdpJson "$active\started.json" $start -Replace
                Write-RdpJson "$lab\registry\test.json" $reg -Replace
                Write-RdpJson "$active\result.json" $outcome -Replace
                'PASS helper checks two distinct per-run images on a failed suite, excludes other processes and rejects drift'
            }
            $a.externalProcesses=@($a.externalProcesses[0])
            Write-RdpJson "$active\activity.json" $a -Replace
            Require (!(Get-Match)) 'A smaller live set silently changed a batch.'
            $oldActivity.externalProcesses=@($additional)
            Write-RdpJson "$done\activity.json" $oldActivity -Replace
            $outcome.exitReview=$single
            $choice.Remove('batchId')
            Write-RdpJson "$inbox\$key.choice.json" $choice -Replace
            Write-RdpJson "$active\result.json" $outcome -Replace
            'PASS batch matches only a fixed ordered set of distinct live instances belonging to one test'
            $reg.sourceRoot=$folder
            Write-RdpJson "$lab\registry\test.json" $reg -Replace
            Require (!(Get-Match)) 'Matched by name and hash despite a different path.'
            $reg.sourceRoot=$lab
            Write-RdpJson "$lab\registry\test.json" $reg -Replace
            Require ((Get-Match) -ceq $digest) 'Stable match lost.'
            $inbox="$lab\state\inbox\$($identity.UserSid)"
            [void][IO.Directory]::CreateDirectory($inbox)
            [IO.File]::WriteAllText("$inbox\$key.cancel",'cancelled')
            Require (!(Get-Match)) 'Cancelled test could use a late UAC confirmation.'
            [IO.File]::Delete("$inbox\$key.cancel")
            $start.confirmCleanup.registration=[guid]::NewGuid().ToString('N')
            Write-RdpJson "$active\started.json" $start -Replace
            Require (!(Get-Match)) 'Re-registration retained the previous confirmation.'
            $start.confirmCleanup.registration=$registration
            Write-RdpJson "$active\started.json" $start -Replace
            Require ((Get-Match) -ceq $digest) 'Fixture restoration failed.'
            [IO.File]::AppendAllText("$folder\SilentFixture.exe",'changed')
            Require (!(Get-Match)) 'Tampered registered app accepted.'
            [IO.File]::Copy($exe,"$folder\SilentFixture.exe",$true)
        } finally { $lease.Dispose() }
        try { Require (!(Get-Match)) 'Expired worker claim accepted.' } finally { $activeClaim.Dispose() }
        'PASS one-use review binds registration, image bytes, path, purpose, job and live worker claim'
        $copy=New-ObservedApp $first ([guid]::NewGuid().ToString('N')) -Finished
        $list=[RdpTest.GuardFixture]::Find($lab,$session,$logon)
        Require ($list.Length -eq 2 -and $list[1].StartsWith($oldId)) 'Ambiguous job ownership.'
        $a=Read-RdpJson "$copy\activity.json"
        $a.externalProcesses[0].created=([long]$stamp+1).ToString()
        Write-RdpJson "$copy\activity.json" $a -Replace
        Require ([RdpTest.GuardFixture]::Find($lab,$session,$logon).Length -eq 3) 'PID reuse suppressed the real instance.'
        $start=Read-RdpJson "$done\started.json"
        $start.userSid='other'
        Write-RdpJson "$done\started.json" $start -Replace
        Require ([RdpTest.GuardFixture]::Find($lab,$session,$logon).Length -eq 2) 'Foreign user appeared.'
        $start.userSid=$identity.UserSid
        $start.managed=$true
        Write-RdpJson "$done\started.json" $start -Replace
        Require ([RdpTest.GuardFixture]::Find($lab,$session,$logon).Length -eq 2) 'Managed job appeared.'
        [IO.File]::WriteAllText("$done\started.json",'{')
        Require ([RdpTest.GuardFixture]::Find($lab,$session,$logon).Length -eq 2) 'Damaged historic job blocked active review.'
    } finally {
        if ($activeClaim) { $activeClaim.Dispose() }
        $claim.Dispose()
    }
    Require (![RdpTest.GuardFixture]::Notify($lab,$session,$logon,$key)) 'Notice outlived its worker.'
    'PASS notice tracks only the originating interactive job until handoff'
    'PASS active and residual app discovery checks ownership, session, logon, time, unique instance and broken records'
    $request=[pscustomobject]@{id=$key;targetSessionId=$session;interactive=$true;managed=$false;mode='run'
        originSessionId=$session+1;targetUserSid=$identity.UserSid}
    $app=[pscustomobject]@{pid=$first.Id;created=$stamp;image='SilentFixture.exe';state='present'}
    $status=[pscustomobject]@{activity=[pscustomobject]@{id=$key;session=$session;interactive=$true;rootPid=42;externalProcesses=@($app)}}
    $record=Get-RdpCleanup $status $request $identity $lab
    Require ($record.remaining -eq 1 -and !$record.apps[0].approved) 'Unapproved or missing fixture.'
    Reject { Get-RdpCleanup $status $request $identity $lab -Stop }
    $request.managed=$true
    Reject { Get-RdpCleanup $status $request $identity $lab -Stop }
    $request.managed=$false
    Require ([RdpTest.Activity]::Request($key,$session,$first.Id,$stamp) -eq 'notApproved') 'No consent required.'
    'PASS an unapproved request, managed job and wrong dispatcher cannot stop the fixture'
    & {
        function Get-RdpAppState { 'unknown' }
        function Get-RdpProcessTableState { 'unknown' }
        $before=Get-RdpCleanup $status $request $identity $lab
        Require ($before.unknown -eq 1 -and !$before.apps[0].approved) 'Missing access was treated as approval.'
        $permit=[RdpTest.GuardFixture]::PermitForTest($key,$session,$first.Id,$stamp)
        try {
            $during=Get-RdpCleanup $status $request $identity $lab
            Require ($during.unknown -eq 1 -and $during.apps[0].approved) 'Cross-session query denial hid a valid review.'
            $app.state='unknown'
            Require (!(Get-RdpCleanup $status $request $identity $lab).apps[0].approved) 'Unverified worker observation accepted.'
            $app.state='present'
        } finally { $permit.Dispose() }
        Require (!(Get-RdpCleanup $status $request $identity $lab).apps[0].approved) 'Cached approval persisted after revocation.'
    }
    'PASS a denied origin query keeps unknown state and only the exact live, locally verified permit is visible'
    & {
        function Get-RdpAppState { 'unknown' }
        $app.state='unknown'
        $before=Get-RdpCleanup $status $request $identity $lab
        Require ($before.remaining -eq 1 -and !$before.unknown -and !$before.apps[0].approved -and
            !$before.apps[0].exitObservedAt) 'Live fixture was not independently identified.'
        $permit=[RdpTest.GuardFixture]::PermitForTest($key,$session,$first.Id,$stamp)
        try {
            Require (!(Get-RdpCleanup $status $request $identity $lab).apps[0].approved) 'A process list match expanded exit rights.'
        } finally { $permit.Dispose() }
        $app.state='present'
        $id=[guid]::NewGuid().ToString('N')
        $otherSession=$session+1
        $old=[pscustomobject]@{id=$id;interactive=$true;managed=$false;mode='run';targetSessionId=$otherSession}
        $other=[pscustomobject]@{pid=$first.Id;created=$stamp;image=$app.image;state='unknown'}
        $otherJob=[pscustomobject]@{activity=[pscustomobject]@{id=$id;session=$otherSession;interactive=$true
            rootPid=42;externalProcesses=@($other)}}
        Write-RdpJson "$lab\$id.cleanup.json" @{id=$id;rootPid=42;session=$otherSession;apps=@($other);unknown=1}
        $confirmed=Get-RdpCleanup $otherJob $old $identity $lab
        $saved=Read-RdpJson "$lab\$id.cleanup.json"
        Require (!$confirmed.unknown -and !$confirmed.remaining -and $confirmed.apps[0].state -ceq 'replaced' -and
            $saved.apps[0].exitObservedAt -and $saved.apps[0].state -ceq 'replaced' -and
            !$saved.apps[0].approved) 'A reused cross-session PID kept a stale unknown receipt.'
        $hash=(Get-FileHash "$lab\$id.cleanup.json").Hash
        $repeated=Get-RdpCleanup $otherJob $old $identity $lab
        Require ($repeated.apps[0].exitObservedAt -ceq $saved.apps[0].exitObservedAt -and
            (Get-FileHash "$lab\$id.cleanup.json").Hash -ceq $hash) 'Rechecking rewrote the first exit observation.'
        $other.created=([long]$stamp+1).ToString()
        $old.targetSessionId=$otherJob.activity.session=$session
        $old.id=$otherJob.activity.id=[guid]::NewGuid().ToString('N')
        Require ((Get-RdpCleanup $otherJob $old $identity $lab).apps[0].state -ceq 'replaced') 'PID creation-time mismatch ignored.'
        $other.created=$stamp
        Require ((Get-RdpCleanup $otherJob $old $identity $lab).apps[0].state -ceq 'present') 'Previous PID observation leaked to a different instance.'
        $other.pid=[int]::MaxValue
        $gone=Get-RdpCleanup $otherJob $old $identity $lab
        Require ($gone.apps[0].state -ceq 'exited' -and $gone.apps[0].exitObservedAt -and
            !$gone.remaining -and !$gone.unknown) 'An absent PID was not independently confirmed.'
    }
    'PASS process table resolves a historical unknown by session, creation time or absence without granting rights'
    [RdpTest.GuardFixture]::Exercise($key,$session,$first.Id,$second.Id,$stamp)
    Require ($first.WaitForExit(1000) -and $first.ExitCode -eq 125 -and !$second.HasExited) 'Exact-instance termination failed.'
    Require ([RdpTest.GuardFixture]::Find($lab,$session,$logon).Length -eq 1) 'Exited target still listed.'
    'PASS only the approved silent instance exits; the same-name instance survives and no stale permit remains'
    $record=Get-RdpCleanup $status $request $identity $lab
    $saved=Read-RdpJson "$lab\$key.cleanup.json"
    Require (!$record.remaining -and $record.apps[0].exitObservedAt -and $saved.apps[0].state -eq 'exited') 'Late exit not recorded.'
    $app.pid=$second.Id
    Require ((Get-RdpAppState $app $session) -eq 'replaced') 'PID reuse was treated as a live old instance.'
    'PASS late exit and reused process ID are recorded separately from the original suite outcome'
} finally {
    foreach ($child in $children) {
        try { if (!$child.HasExited) { $child.Kill(); $child.WaitForExit() } } finally { $child.Dispose() }
    }
    $resolved=(Get-Item -LiteralPath $lab).FullName
    if ([IO.Path]::GetDirectoryName($resolved) -ieq [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') -and
        [IO.Path]::GetFileName($resolved) -cmatch '^rdp-exit-[0-9a-f]{32}$') { Remove-Item -LiteralPath $resolved -Recurse -Force }
}
