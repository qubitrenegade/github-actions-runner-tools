$ErrorActionPreference = "Stop"
$env:RUNNER_TOOLS_TEST_MODE = "1"

$runnerScript = Join-Path $PSScriptRoot "..\..\..\..\platforms\windows\bare-metal\runner.ps1"
. ([IO.Path]::GetFullPath($runnerScript))

function ConvertTo-CSharpLiteral {
    param([Parameter(Mandatory = $true)][string]$Value)

    return '"' + $Value.Replace('\', '\\').Replace('"', '\"') + '"'
}

function Assert-ProbeThrows {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Operation,
        [Parameter(Mandatory = $true)][string]$Description
    )

    try {
        & $Operation
    } catch {
        return
    }
    throw "Expected rejection for $Description."
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "The real service-SID first-start probe requires an elevated Windows test runner."
}

$probeId = [Guid]::NewGuid().ToString("N")
$serviceName = "RunnerToolsSidProbe-$($probeId.Substring(0, 12))"
$testRoot = Join-Path $env:ProgramData "runner-tools-sid-probes\$probeId"
$administrativeParent = Join-Path $testRoot "actions-runners"
$runnerRoot = Join-Path $administrativeParent "probe"
$distributionPath = Join-Path $runnerRoot "bin\pinned.txt"
$environmentPath = Join-Path $runnerRoot ".env"
$settingsPath = Join-Path $runnerRoot ".runner"
$workRoot = Join-Path $runnerRoot "_work"
$toolRoot = Join-Path $runnerRoot "_tool"
$diagnosticRoot = Join-Path $runnerRoot "_diag"
$probeExecutable = Join-Path $runnerRoot "bin\RunnerToolsServiceSidProbe.exe"
$probeSource = Join-Path $testRoot "RunnerToolsServiceSidProbe.cs"
$serviceSid = Get-ServiceSidFromName -ServiceName $serviceName
$sc = Join-Path $env:SystemRoot "System32\sc.exe"
$frameworkRoots = @(
    (Join-Path $env:SystemRoot "Microsoft.NET\Framework64\v4.0.30319"),
    (Join-Path $env:SystemRoot "Microsoft.NET\Framework\v4.0.30319")
)
$frameworkRoot = @($frameworkRoots | Where-Object {
    Test-Path -LiteralPath (Join-Path $_ "csc.exe") -PathType Leaf
} | Select-Object -First 1)
if ($frameworkRoot.Count -ne 1) {
    throw "The real service-SID first-start probe requires the Windows .NET Framework C# compiler."
}

try {
    New-Item -ItemType Directory -Path $testRoot -Force | Out-Null
    [IO.FileSystemAclExtensions]::Create(
        [IO.DirectoryInfo]::new($administrativeParent),
        (New-RunnerAdministrativeParentSecurity)
    )

    $administratorOnlyParent = Join-Path $testRoot "administrator-only-parent"
    $administratorOnlySecurity = New-RunnerPathSecurity `
        -Container $true `
        -ServiceWritable $false `
        -ServiceSid $serviceSid
    foreach ($rule in @($administratorOnlySecurity.GetAccessRules(
        $true,
        $false,
        [Security.Principal.SecurityIdentifier]
    ) | Where-Object { $_.IdentityReference.Value -ceq $serviceSid })) {
        $administratorOnlySecurity.RemoveAccessRuleSpecific($rule)
    }
    [IO.FileSystemAclExtensions]::Create(
        [IO.DirectoryInfo]::new($administratorOnlyParent),
        $administratorOnlySecurity
    )
    Assert-ProbeThrows `
        -Operation {
            Initialize-RunnerAdministrativeParent `
                -RunnerRoot (Join-Path $administratorOnlyParent "runner")
        } `
        -Description "an administrator-only existing parent"

    $foreignRunnerRoot = Join-Path $testRoot "foreign-runner"
    [IO.FileSystemAclExtensions]::Create(
        [IO.DirectoryInfo]::new($foreignRunnerRoot),
        (New-RunnerPathSecurity `
            -Container $true `
            -ServiceWritable $false `
            -ServiceSid $serviceSid)
    )
    [IO.File]::WriteAllText(
        (Join-Path $foreignRunnerRoot ".runner-tools-bootstrap.json"),
        "{}`n"
    )
    Assert-ProbeThrows `
        -Operation {
            Initialize-RunnerAdministrativeParent `
                -RunnerRoot (Join-Path $foreignRunnerRoot "nested\runner")
        } `
        -Description "a parent nested beneath another runner"

    New-Item -ItemType Directory -Path (
        Split-Path -Parent $distributionPath
    ), $workRoot, $toolRoot, $diagnosticRoot -Force | Out-Null
    [IO.File]::WriteAllText($distributionPath, "immutable-distribution`n")
    [IO.File]::WriteAllText($environmentPath, "PROBE_VALUE=available`n")
    [IO.File]::WriteAllText($settingsPath, "{}`n")

    $source = @"
using System;
using System.IO;
using System.Linq;
using System.Security.AccessControl;
using System.Security.Principal;
using System.ServiceProcess;
using System.Threading;

public sealed class RunnerToolsServiceSidProbe : ServiceBase
{
    private Timer stopTimer;

    public RunnerToolsServiceSidProbe()
    {
        ServiceName = $(ConvertTo-CSharpLiteral -Value $serviceName);
    }

    protected override void OnStart(string[] args)
    {
        try
        {
            using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
            {
                if (identity.User == null || identity.User.Value != "S-1-5-20")
                    throw new InvalidOperationException("service did not run as Network Service");
                if (!identity.Groups.Cast<IdentityReference>().Any(group =>
                    group.Translate(typeof(SecurityIdentifier)).Value ==
                        $(ConvertTo-CSharpLiteral -Value $serviceSid)))
                    throw new InvalidOperationException("service token lacks its unique service SID");
            }
            Directory.GetAccessControl($(ConvertTo-CSharpLiteral -Value $administrativeParent));
            File.ReadAllText($(ConvertTo-CSharpLiteral -Value $distributionPath));
            File.ReadAllText($(ConvertTo-CSharpLiteral -Value $environmentPath));
            File.WriteAllText($(ConvertTo-CSharpLiteral -Value (Join-Path $workRoot "probe.txt")), "ok");
            File.WriteAllText($(ConvertTo-CSharpLiteral -Value (Join-Path $toolRoot "probe.txt")), "ok");
            File.WriteAllText($(ConvertTo-CSharpLiteral -Value (Join-Path $diagnosticRoot "probe.txt")), "ok");
        }
        catch (Exception error)
        {
            try
            {
                File.WriteAllText(
                    $(ConvertTo-CSharpLiteral -Value (Join-Path $diagnosticRoot "error.txt")),
                    error.ToString()
                );
            }
            catch
            {
            }
            ExitCode = 1;
        }
        stopTimer = new Timer(_ => Stop(), null, 1000, Timeout.Infinite);
    }

    public static void Main()
    {
        ServiceBase.Run(new RunnerToolsServiceSidProbe());
    }
}
"@
    [IO.File]::WriteAllText($probeSource, $source)
    $compiler = Join-Path $frameworkRoot[0] "csc.exe"
    $serviceAssembly = Join-Path $frameworkRoot[0] "System.ServiceProcess.dll"
    $compilerOutput = @(& $compiler `
        /nologo `
        /target:exe `
        "/out:$probeExecutable" `
        "/reference:$serviceAssembly" `
        $probeSource 2>&1)
    if ($LASTEXITCODE -ne 0 -or
        -not (Test-Path -LiteralPath $probeExecutable -PathType Leaf)) {
        throw "Unable to compile service-SID first-start probe: $($compilerOutput -join ' ')"
    }

    Set-RunnerPathProtection -Path $runnerRoot -ServiceSid $serviceSid
    foreach ($path in @(
        $distributionPath,
        $environmentPath,
        $settingsPath,
        $probeExecutable
    )) {
        Set-RunnerPathProtection -Path $path -ServiceSid $serviceSid
        Assert-RunnerPathProtection -Path $path -ServiceSid $serviceSid
    }
    foreach ($path in @($workRoot, $toolRoot, $diagnosticRoot)) {
        Set-RunnerPathProtection -Path $path -ServiceSid $serviceSid -ServiceWritable
        Assert-RunnerPathProtection -Path $path -ServiceSid $serviceSid -ServiceWritable
    }
    Assert-RunnerPathProtection -Path $runnerRoot -ServiceSid $serviceSid

    $parentAcl = Get-Acl -LiteralPath $administrativeParent
    $networkServiceRules = @($parentAcl.GetAccessRules(
        $true,
        $false,
        [Security.Principal.SecurityIdentifier]
    ) | Where-Object { $_.IdentityReference.Value -ceq $networkServiceSid })
    if ($networkServiceRules.Count -ne 1 -or
        ($networkServiceRules[0].FileSystemRights -band
            [Security.AccessControl.FileSystemRights]::ReadPermissions) -eq 0 -or
        ($networkServiceRules[0].FileSystemRights -band
            [Security.AccessControl.FileSystemRights]::Write) -ne 0) {
        throw "Administrative parent does not grant exact read-only ACL inspection access."
    }

    foreach ($unexpectedRights in @(
        [Security.AccessControl.FileSystemRights]::FullControl,
        [Security.AccessControl.FileSystemRights]::ChangePermissions,
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    )) {
        $security = Get-Acl -LiteralPath $settingsPath
        $security.SetAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            [Security.Principal.SecurityIdentifier]::new($serviceSid),
            $unexpectedRights,
            [Security.AccessControl.AccessControlType]::Allow
        ))
        Set-Acl -LiteralPath $settingsPath -AclObject $security
        Assert-ProbeThrows `
            -Operation { Assert-RunnerPathProtection -Path $settingsPath -ServiceSid $serviceSid } `
            -Description "service rights '$unexpectedRights' on protected state"
        Set-RunnerPathProtection -Path $settingsPath -ServiceSid $serviceSid
    }
    Set-RunnerPathProtection -Path $settingsPath -ServiceSid $serviceSid -ServiceWritable
    $testPlan = [ordered]@{
        runner_root = $runnerRoot
        service_sid = $serviceSid
    }
    Assert-ProbeThrows `
        -Operation {
            Assert-RunnerConfigurationFileIdentity `
                -Plan $testPlan `
                -Path $settingsPath `
                -RequireProtected
        } `
        -Description "writable .runner state"
    Set-RunnerPathProtection -Path $settingsPath -ServiceSid $serviceSid

    $runnerSecurity = Get-Acl -LiteralPath $runnerRoot
    $runnerSecurity.SetAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        [Security.Principal.SecurityIdentifier]::new($serviceSid),
        [Security.AccessControl.FileSystemRights]::ReadAndExecute,
        [Security.AccessControl.InheritanceFlags]::None,
        [Security.AccessControl.PropagationFlags]::None,
        [Security.AccessControl.AccessControlType]::Allow
    ))
    Set-Acl -LiteralPath $runnerRoot -AclObject $runnerSecurity
    Assert-ProbeThrows `
        -Operation { Assert-RunnerPathProtection -Path $runnerRoot -ServiceSid $serviceSid } `
        -Description "unexpected service-rule inheritance"
    Set-RunnerPathProtection -Path $runnerRoot -ServiceSid $serviceSid

    $outsideServiceMarker = Join-Path $testRoot "outside-service-marker.txt"
    [IO.File]::WriteAllText($outsideServiceMarker, "$serviceName`n")
    $serviceMarkerPath = Join-Path $runnerRoot ".service"
    New-Item -ItemType SymbolicLink -Path $serviceMarkerPath -Target $outsideServiceMarker | Out-Null
    Assert-ProbeThrows `
        -Operation {
            Assert-RunnerConfigurationFileIdentity `
                -Plan $testPlan `
                -Path $serviceMarkerPath
        } `
        -Description "reparse-point .service state"
    Remove-Item -LiteralPath $serviceMarkerPath -Force

    $createOutput = @(& $sc create $serviceName `
        binPath= ('"' + $probeExecutable + '"') `
        start= demand `
        obj= "NT AUTHORITY\NetworkService" 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to create service-SID probe: $($createOutput -join ' ')"
    }
    if ((Get-RunnerServiceSidType -ServiceName $serviceName) -ne 0) {
        throw "Service-SID probe unexpectedly began with its unique SID enabled."
    }
    try {
        Start-Service -Name $serviceName -ErrorAction Stop
    } catch {
        # A service carrying only the shared account SID cannot execute or read
        # this runner tree. SCM may report that denial synchronously.
    }
    $prematureDeadline = [DateTime]::UtcNow.AddSeconds(10)
    do {
        $prematureService = Get-Service -Name $serviceName
        if ($prematureService.Status -eq "Stopped") {
            break
        }
        Start-Sleep -Milliseconds 100
    } while ([DateTime]::UtcNow -lt $prematureDeadline)
    if ($prematureService.Status -ne "Stopped" -or
        (Test-Path -LiteralPath (Join-Path $workRoot "probe.txt")) -or
        (Test-Path -LiteralPath (Join-Path $toolRoot "probe.txt")) -or
        (Test-Path -LiteralPath (Join-Path $diagnosticRoot "probe.txt"))) {
        throw "Shared Network Service identity reached protected runner state before SID hardening."
    }
    Set-RunnerServiceSidType -ServiceName $serviceName
    if ((Get-RunnerServiceSidType -ServiceName $serviceName) -ne 1) {
        throw "Service-SID probe was not hardened before first start."
    }

    Start-Service -Name $serviceName
    $deadline = [DateTime]::UtcNow.AddSeconds(20)
    $sentinels = @(
        (Join-Path $workRoot "probe.txt"),
        (Join-Path $toolRoot "probe.txt"),
        (Join-Path $diagnosticRoot "probe.txt")
    )
    while ([DateTime]::UtcNow -lt $deadline -and
        @($sentinels | Where-Object { -not (Test-Path -LiteralPath $_) }).Count -gt 0) {
        Start-Sleep -Milliseconds 100
    }
    $errorPath = Join-Path $diagnosticRoot "error.txt"
    if (Test-Path -LiteralPath $errorPath -PathType Leaf) {
        throw "Service-SID probe failed: $(Get-Content -LiteralPath $errorPath -Raw)"
    }
    foreach ($sentinel in $sentinels) {
        if ((Get-Content -LiteralPath $sentinel -Raw) -cne "ok") {
            throw "Unique service SID did not publish expected sentinel '$sentinel'."
        }
    }
    if ((Get-Content -LiteralPath $distributionPath -Raw) -cne "immutable-distribution`n") {
        throw "Service-SID first-start probe changed the read-only distribution."
    }
    "service-sid-first-start-ok"
} finally {
    $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
    if ($service -and $service.Status -ne "Stopped") {
        Stop-Service -Name $serviceName -Force -ErrorAction SilentlyContinue
    }
    if ($service) {
        $null = & $sc delete $serviceName 2>&1
    }
    if (Test-Path -LiteralPath $testRoot) {
        Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
    Remove-Item Env:RUNNER_TOOLS_TEST_MODE -ErrorAction SilentlyContinue
}
