#requires -Version 5.1
# No live startup entries, network lookups or UI. The unsigned fixture is never executed.
$ErrorActionPreference='Stop'
$source=Split-Path -Parent $PSScriptRoot
. "$source\AutoDesktop.ps1"
$lab=Join-Path ([IO.Path]::GetTempPath()) ('rdp-start-policy-'+[guid]::NewGuid().ToString('N'))
$null=[IO.Directory]::CreateDirectory("$lab\tests")
$probe="$lab\tests\PolicyChecks.exe"
$image="$lab\Ordinary.exe"
$fixture=@'
using System.Reflection;
[assembly:AssemblyProduct("Ordinary")]
[assembly:AssemblyCompany("Example")]
class Fixture { static int Main() {return 1;} }
'@
$tests=@'
using System;
using System.IO;
using System.Globalization;
using System.Text;
using System.Threading;
using System.Xml;
using RdpTest;
static class Checks {
    static void Require(bool test, string message) {
        if (!test) throw new Exception(message);
    }
    static bool Manifest(string info) {
        string raw = "<assembly xmlns='urn:schemas-microsoft-com:asm.v1'><trustInfo xmlns='urn:schemas-microsoft-com:asm.v3'><security><requestedPrivileges>" +
            info + "</requestedPrivileges></security></trustInfo></assembly>";
        return StartupPolicy.OrdinaryManifest(Encoding.UTF8.GetBytes(raw));
    }
    static int Main(string[] args) {
        try { return CheckPolicy(args); }
        catch (Exception ex) { Console.Error.WriteLine(ex.Message); return 1; }
    }
    static int CheckPolicy(string[] args) {
        Thread.CurrentThread.CurrentUICulture = CultureInfo.GetCultureInfo("en-US");
        string path = args[0];
        string plain = "<requestedExecutionLevel level='asInvoker' uiAccess='false'/>";
        Require(Manifest(plain) && Manifest("<requestedExecutionLevel level='asInvoker'/>"), "ordinary executionLevel rejected");
        foreach (var item in new [] {"",plain + plain,plain.Replace("false","true"),plain.Replace("false","1"),
                plain.Replace("asInvoker","highestAvailable"),plain.Replace("asInvoker","requireAdministrator"),
                plain.Replace("requestedExecutionLevel","requestedExecutionLevel xmlns='urn:unknown'")}) {
            Require(!Manifest(item),"ambiguous/elevated executionLevel admitted");
        }
        bool dtd = false;
        try { StartupPolicy.OrdinaryManifest(Encoding.UTF8.GetBytes("<!DOCTYPE doc><doc/>")); }
        catch (XmlException) { dtd = true; }
        Require(dtd,"Doctype unexpectedly enabled");
        Console.WriteLine("PASS only one asInvoker manifest with no UIAccess, DTDs disabled");

        foreach (var name in new [] {"Windows Security","NVIDIA Helper","FanControl","MSI Afterburner",
                "Process Lasso","HipsTray","Password Manager","SGTool","RazerAppEngine","powershell","cmd.exe",
                "node.exe","rundll32.exe","StartupManager","rdp-test-runner","AutoHotkey","services.exe","rdpclip.exe","msmpeng.exe"}) {
            Require(StartupPolicy.BlockReason(name,path,"/startup")=="Protected component","unprotected category " + name);
        }
        Console.WriteLine("PASS protected components and command hosts stay read-only");

        foreach (var value in new [] {"--password=x","/auth","--secret","-Command","/service","--driver",
                "--url=http://example.invalid","foo.js","/start & extra","--x\nmore","\n"}) {
            Require(StartupPolicy.BlockReason("Ordinary",path,value)=="Unsupported startup parameters","unsafe parameters");
        }
        foreach (var file in new [] {path + ":data.exe",path + ".com",@"\\host\share\sample.exe","Ordinary.exe",
                Path.Combine(Path.GetDirectoryName(path),@".\Ordinary.exe"), Environment.GetFolderPath(Environment.SpecialFolder.Windows)+@"\explorer.exe" }) {
            Require(StartupPolicy.BlockReason("Ordinary",file,"")=="Unsafe or unavailable path","unsafe file name");
        }
        Console.WriteLine("PASS indirect commands, sensitive flags and system or non-local paths refused");

        foreach (var argsText in new [] {"","/startup","--autostart --silent","-tray --background=true"}) {
            string reason = StartupPolicy.BlockReason("Ordinary",path,argsText);
            Require(reason=="Signature not verified offline","unsigned fixture must reach signature check, saw " + reason);
        }
        Console.WriteLine("PASS local GUI metadata alone cannot authorize an unsigned program");
        return 0;
    }
}
'@
try {
    New-RdpFrameworkImage $image @($fixture)
    New-RdpFrameworkImage $probe @([IO.File]::ReadAllText("$source\StartupPolicy.cs"),$tests) -Target exe
    & $probe $image
    if ($LASTEXITCODE) { throw "Startup policy checks failed: $LASTEXITCODE" }
} finally {
    foreach ($file in $probe,$image) { if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) } }
    [IO.Directory]::Delete("$lab\tests",$false)
    [IO.Directory]::Delete($lab,$false)
}
