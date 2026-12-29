#requires -Version 7.6
# Pure policy tests. No runner, live samples, application manifests or desktop access.
$ErrorActionPreference='Stop'
Set-StrictMode -Version Latest
$source=Join-Path $PSScriptRoot '..\..\src'
. "$source\queue\Routing.ps1"
$script:checks=0

function Assert-Lane([string]$Expected,[hashtable]$Plan,[hashtable]$Environment=@{}) {
    $request=@{Channel='auto';Portable=$true;RequiresHost=$false;Network='any';SessionId=0
        Repeat=1;Load='normal';PeakMiB=0}
    $context=@{Eligible=$true;SandboxAvailable=$true;SandboxBusy=$false
        RdpAvailable=$true;RdpBusy=$false;Warm=$false}
    foreach($key in $Plan.Keys){$request[$key]=$Plan[$key]}
    foreach($key in $Environment.Keys){$context[$key]=$Environment[$key]}
    $reply=Select-TestLane -Request ([pscustomobject]$request) -Context ([pscustomobject]$context)
    if($reply -is [array] -or $reply.channel -cne $Expected -or $reply.reason -isnot [string] -or
        [string]::IsNullOrWhiteSpace($reply.reason)){
        $case=@{plan=$Plan;context=$Environment;actual=$reply}|ConvertTo-Json -Compress -Depth 4
        throw "Expected $Expected for $case"
    }
    $script:checks++
}

# Explicit choices survive load, warm-state preference and lack of a portability declaration.
Assert-Lane rdp @{Channel='rdp'} @{RdpBusy=$true}
Assert-Lane sandbox @{Channel='sandbox';Portable=$false} @{Warm=$true;SandboxBusy=$true}
Assert-Lane rdp @{SessionId=6} @{RdpBusy=$true}
Assert-Lane none @{Channel='sandbox';SessionId=6}
Assert-Lane none @{Channel='sandbox';RequiresHost=$true}
Assert-Lane none @{Channel='sandbox';Network='required'}
Assert-Lane none @{Channel='sandbox';PeakMiB=1281}
Assert-Lane none @{Channel='sandbox'} @{Eligible=$false}
Assert-Lane none @{Channel='sandbox'} @{SandboxAvailable=$false}
Assert-Lane none @{Channel='rdp';Network='offline'}
Assert-Lane none @{Channel='rdp';Repeat=2}
Assert-Lane none @{Network='offline';SessionId=6}
Assert-Lane none @{Network='required';Repeat=2}

# Auto does not infer portability. Hard requirements outlive preferences for an idle lane.
Assert-Lane sandbox @{}
Assert-Lane sandbox @{PeakMiB=1280}
Assert-Lane rdp @{PeakMiB=1281}
Assert-Lane rdp @{Portable=$false}
Assert-Lane rdp @{RequiresHost=$true}
Assert-Lane rdp @{Network='required'}
Assert-Lane rdp @{} @{Eligible=$false}
Assert-Lane rdp @{} @{SandboxAvailable=$false}
Assert-Lane rdp @{} @{Warm=$true}
Assert-Lane rdp @{} @{SandboxBusy=$true}
Assert-Lane sandbox @{} @{Warm=$true;RdpBusy=$true}
Assert-Lane sandbox @{} @{RdpAvailable=$false}
Assert-Lane sandbox @{Repeat=2} @{Warm=$true}
Assert-Lane sandbox @{Network='offline'} @{Warm=$true;SandboxBusy=$true}
Assert-Lane none @{Network='offline';Portable=$false}
Assert-Lane none @{Network='offline'} @{Eligible=$false}
Assert-Lane none @{Network='offline'} @{SandboxAvailable=$false}
Assert-Lane none @{RequiresHost=$true} @{RdpAvailable=$false}
Assert-Lane none @{} @{SandboxAvailable=$false;RdpAvailable=$false}

function Assert-Budget([string]$Lane,[string]$Load,[string]$Peer,[bool]$Expected,
    [int]$Cpu=10,[long]$Physical=65536,[long]$Commit=65536) {
    $sample=[pscustomobject]@{FreeMiB=$Physical;CommitFreeMiB=$Commit;CpuPercent=$Cpu}
    $reply=Get-StartBudget -Channel $Lane -Load $Load -PeakMiB 0 -Sample $sample -Peer $Peer
    if($reply -is [array] -or $reply.allowed -isnot [bool] -or $reply.allowed -ne $Expected -or
        $reply.reason -isnot [string] -or [string]::IsNullOrWhiteSpace($reply.reason) -or
        $reply.requiredMiB -isnot [long] -or $reply.requiredMiB -le 0){
        throw "Budget $Lane/$Load/$Peer cpu=$Cpu physical=$Physical commit=$Commit expected=$Expected got $($reply|ConvertTo-Json -Compress)"
    }
    $script:checks++
}

foreach($lane in 'sandbox','rdp'){
    foreach($load in 'light','normal','heavy'){
        Assert-Budget $lane $load idle $true
        Assert-Budget $lane $load light ($load -eq 'light')
        Assert-Budget $lane $load active $false
        Assert-Budget $lane $load unknown $false
    }
    Assert-Budget $lane light idle $true -Cpu 84
    Assert-Budget $lane light idle $false -Cpu 85
    Assert-Budget $lane light idle $false -Cpu 100
    Assert-Budget $lane light idle $false -Physical 1
    Assert-Budget $lane light idle $false -Commit 1
}
$sample=[pscustomobject]@{FreeMiB=65536;CommitFreeMiB=65536;CpuPercent=0}
$heavy=Get-StartBudget rdp heavy 1 $sample idle
if($heavy.requiredMiB -lt 6656){throw 'Understated estimate bypassed heavy reserve.'}
$script:checks++
$limit=Get-StartBudget sandbox light 0 $sample idle
if($limit.requiredMiB -ne 4352){throw 'Host reserve lost.'}
$script:checks++
Assert-Budget sandbox light idle $true -Physical 4352 -Commit 4352
Assert-Budget sandbox light idle $false -Physical 4351
Assert-Budget sandbox light idle $false -Commit 4351
Assert-Budget sandbox light light $false -Physical 4352
Assert-Lane rdp @{} @{PreferRdp=$true}
Assert-Lane sandbox @{Channel='sandbox'} @{PreferRdp=$true}
Assert-Lane sandbox @{Network='offline'} @{PreferRdp=$true}
Assert-Lane none @{Channel='sandbox';PeakMiB=4000} @{Warm=$true}
Assert-Lane rdp @{Channel='auto';SessionId=8} @{RdpAvailable=$false}
Assert-Lane none @{Channel='auto';RequiresHost=$true;Network='offline'}

# Exercise the planner as well as the policy. Calling Get-StartBudget with a literal
# 'light' would miss an interactive request being reclassified before admission.
. "$source\queue\Admission.ps1"
. "$source\queue\External.ps1"
$ApprovedOnly=$false
. "$source\sandbox\Sandbox.ps1"
$config=@{}
$identity=@{UserSid='offline'}
function Resolve-RdpSuite { $boundFixture }
function Get-RdpRequirements { $requirementsFixture }
function Get-SandboxHead { $null }
function Get-SandboxPeer { 'light' }
function Get-RdpLaneQueue { @{count=0;paused=$false;handoffBlocked=$false} }
function Get-HostSample { $sample }
function Get-TicketIntent { 'offline' }
function Assert-RdpName {}
function Get-RdpExternalSession { if($gone){throw 'External session unavailable.'} }
function Get-RdpScriptReview { if($invalid){throw 'Invalid script.'}; @{reviewHash='0'*64} }
function Assert-RdpStandardScript { if($invalid){throw 'Invalid script.'} }
function Assert-ExternalPlan([string]$Expected,[string]$Load='light',[int]$Peak=0,
    [string]$Level='asInvoker',[switch]$ScriptEntry,[switch]$Admin,[switch]$UiAccess,[switch]$HighLoad,
    [switch]$Plain,[switch]$Invalid,[switch]$Gone) {
    $boundFixture=@{Snapshot='a'*64;IsScript=$ScriptEntry.IsPresent;HighLoadApps=@(if($HighLoad){'render.exe'})
        Arguments=@(1,2,3,4,5,'sample.ps1')}
    $requirementsFixture=@{executionLevel=$Level;requiresInteraction=!$Plain;requiresAdministrator=$Admin.IsPresent
        uiAccess=$UiAccess.IsPresent;script=$ScriptEntry.IsPresent}
    $ticket=[pscustomobject]@{Id='b'*32;Requested='rdp';Channel='rdp';SessionId=7;Project='sandbox-manual'
        Suite='confirm';Snapshot=$boundFixture.Snapshot;Load=$Load;PeakMiB=$Peak;Network='any';Repeat=1
        RequiresHost=$false;EffectiveLoad=$null;Intent=$null;RouteReason=$null;BlockedAt=$null}
    $plan=Resolve-ChannelPlan $ticket
    if($Expected -in 'unsupportedSuite','externalSessionUnavailable'){
        if($plan.state -cne 'blocked' -or $plan.channel -cne 'none' -or $plan.reason -cne $Expected -or
            $plan.context.RdpAvailable -or $plan.PSObject.Properties['budget']){throw "Expected $Expected without admission"}
        $script:checks++
        return
    }
    if($plan.channel -cne 'rdp' -or !$plan.requiresExternalDecision -or $plan.context.Eligible -or
        !$plan.context.RdpAvailable -or $plan.context.externalSession -ne 7 -or $plan.scriptReviewRequired -ne $Plain.IsPresent -or
        $plan.routing.load -cne $Expected -or $plan.budget.allowed -ne ($Expected -eq 'light')){
        throw "Expected external RDP load $Expected, got $($plan|ConvertTo-Json -Compress -Depth 5)"
    }
    $script:checks++
}
Assert-ExternalPlan light
Assert-ExternalPlan light -Peak 1280
Assert-ExternalPlan normal -Load normal
Assert-ExternalPlan heavy -Load heavy
Assert-ExternalPlan heavy -HighLoad
Assert-ExternalPlan heavy -Peak 1281
Assert-ExternalPlan normal -ScriptEntry -Level unknown
Assert-ExternalPlan normal -ScriptEntry -Level unknown -Plain
Assert-ExternalPlan unsupportedSuite -ScriptEntry -Level unknown -Plain -Invalid
Assert-ExternalPlan unsupportedSuite -ScriptEntry -Level unknown -Invalid
Assert-ExternalPlan unsupportedSuite -Admin
Assert-ExternalPlan unsupportedSuite -UiAccess
Assert-ExternalPlan unsupportedSuite -Level unknown
Assert-ExternalPlan externalSessionUnavailable -Gone
"PASS: $script:checks offline routing checks"
