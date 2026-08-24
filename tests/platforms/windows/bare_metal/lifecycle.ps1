[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    "PSAvoidOverwritingBuiltInCmdlets",
    "",
    Justification = "The executable harness intentionally replaces OS commands at explicit test boundaries."
)]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    "PSReviewUnusedParameter",
    "",
    Justification = "Boundary mocks preserve production signatures even when a scenario does not inspect every argument."
)]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    "PSUseShouldProcessForStateChangingFunctions",
    "",
    Justification = "All state changes are restricted to disposable test doubles and a unique temporary root."
)]
param()

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$env:RUNNER_TOOLS_TEST_MODE = "1"
. (Join-Path $PSScriptRoot "../../../../platforms/windows/bare-metal/runner.ps1")

$script:remoteInventory = @()
$script:deletedAgentIds = [Collections.Generic.List[uint64]]::new()
$script:deleteShouldFail = $false
$script:mockService = $null
$script:mockServiceImagePath = $null
$script:mockServiceAccountSid = "S-1-5-20"
$script:mockServiceSidType = 1
$script:serviceRemovalShouldFail = $false
$script:serviceControlFailure = ""
$script:labelUpdateShouldFail = $false
$script:serviceStartShouldFail = $false
$script:attemptCompletionShouldFail = $false
$script:nextConfigurationAgentId = [uint64]800
$script:configurationInstallInvocationCount = 0
$script:serviceControlOperations = [Collections.Generic.List[string]]::new()
$script:mockPathProtectionDrift = [Collections.Generic.HashSet[string]]::new(
    [StringComparer]::OrdinalIgnoreCase
)
$script:assertionCount = 0

function Assert-True {
    param(
        [Parameter(Mandatory = $true)][bool]$Condition,
        [Parameter(Mandatory = $true)][string]$Message
    )
    $script:assertionCount += 1
    if (-not $Condition) {
        throw "Assertion failed: $Message"
    }
}

function Assert-ThrowsLike {
    param(
        [Parameter(Mandatory = $true)][scriptblock]$Operation,
        [Parameter(Mandatory = $true)][string]$Pattern
    )
    $script:assertionCount += 1
    try {
        & $Operation
    } catch {
        if ($_.Exception.Message -like $Pattern) {
            return
        }
        throw "Expected error like '$Pattern', got '$($_.Exception.Message)'."
    }
    throw "Expected operation to throw like '$Pattern'."
}

function Get-TestEntryPointBytes {
    param([Parameter(Mandatory = $true)][ValidateSet("listener", "worker", "service")][string]$Id)
    return [Text.Encoding]::UTF8.GetBytes("runner-tools-test-$Id-entry-point")
}

function Get-TestEntryPointDefinition {
    param(
        [Parameter(Mandatory = $true)][ValidateSet("listener", "worker", "service")][string]$Id,
        [Parameter(Mandatory = $true)][string]$Path
    )
    $bytes = Get-TestEntryPointBytes -Id $Id
    $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    return [ordered]@{
        path = $Path
        size_bytes = [int64]$bytes.Length
        sha256 = $hash
    }
}

function Get-TestManagedDependencyDefinition {
    $bytes = [Text.Encoding]::UTF8.GetBytes("runner-tools-test-listener-managed-dependency")
    return [ordered]@{
        path = "bin/Runner.Listener.dll"
        size_bytes = [int64]$bytes.Length
        sha256 = [Convert]::ToHexString(
            [Security.Cryptography.SHA256]::HashData($bytes)
        ).ToLowerInvariant()
        bytes = $bytes
    }
}

function New-TestPlan {
    param([Parameter(Mandatory = $true)][string]$RunnerRoot)
    return [ordered]@{
        repository = "qubitrenegade/factory-game"
        repository_root = Split-Path -Parent $RunnerRoot
        runner_name = "build-host-factory-game-win"
        service_name = "actions.runner.qubitrenegade-factory-game.build-host-factory-game-win"
        service_sid = Get-ServiceSidFromName `
            -ServiceName "actions.runner.qubitrenegade-factory-game.build-host-factory-game-win"
        runner_root = $RunnerRoot
        work_directory = "_work"
        work_root = Join-Path $RunnerRoot "_work"
        tool_cache = Join-Path $RunnerRoot "_tool"
        labels = @(
            "self-hosted",
            "Windows",
            "X64",
            "factory-game",
            "runner-tools-testownership"
        )
        ownership_label = "runner-tools-testownership"
        required_capabilities = @("git", "powershell_7", "github_actions_runner")
        runner_artifact = [ordered]@{
            version = "2.336.0"
            sha256 = "d59123a43003e357b0805b5d0f611d0bd2f65ab67d51bd070dd4e7a0f685c162"
            listener = Get-TestEntryPointDefinition `
                -Id listener `
                -Path "bin/Runner.Listener.exe"
            worker = Get-TestEntryPointDefinition `
                -Id worker `
                -Path "bin/Runner.Worker.exe"
            service = Get-TestEntryPointDefinition `
                -Id service `
                -Path "bin/RunnerService.exe"
        }
    }
}

function Write-TestJson {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)]$Value
    )
    [IO.File]::WriteAllText($Path, (($Value | ConvertTo-Json -Depth 6) + "`n"))
}

function Initialize-TestRoot {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [uint64]$AgentId = 0,
        [switch]$Service
    )
    New-Item -ItemType Directory -Path $Plan.runner_root | Out-Null
    foreach ($id in @("listener", "worker", "service")) {
        $definition = $Plan.runner_artifact[$id]
        $path = Join-Path $Plan.runner_root $definition.path
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
        [IO.File]::WriteAllBytes($path, (Get-TestEntryPointBytes -Id $id))
    }
    $managedDependency = Get-TestManagedDependencyDefinition
    [IO.File]::WriteAllBytes(
        (Join-Path $Plan.runner_root $managedDependency.path),
        $managedDependency.bytes
    )
    $distributionFiles = @(
        foreach ($id in @("listener", "worker", "service")) {
            $definition = $Plan.runner_artifact[$id]
            [ordered]@{
                path = ([string]$definition.path).Replace('\', '/')
                size_bytes = [int64]$definition.size_bytes
                sha256 = [string]$definition.sha256
            }
        }
        $managedDependency = Get-TestManagedDependencyDefinition
        [ordered]@{
            path = ([string]$managedDependency.path).Replace('\', '/')
            size_bytes = [int64]$managedDependency.size_bytes
            sha256 = [string]$managedDependency.sha256
        }
    )
    Write-TestJson `
        -Path (Join-Path $Plan.runner_root ".runner-tools-bootstrap.json") `
        -Value ([ordered]@{
            schema_version = 5
            repository = $Plan.repository
            runner_name = $Plan.runner_name
            service_account_sid = "S-1-5-20"
            service_identity_sid = $Plan.service_sid
            runner_artifact = $Plan.runner_artifact
            distribution_files = $distributionFiles
        })
    [IO.File]::WriteAllText(
        (Join-Path $Plan.runner_root ".env"),
        "AGENT_TOOLSDIRECTORY=$($Plan.tool_cache)`n"
    )
    if ($AgentId -ne 0) {
        Write-TestRunnerConfiguration -Plan $Plan -AgentId $AgentId -Service:$Service
    } elseif ($Service) {
        [IO.File]::WriteAllText(
            (Join-Path $Plan.runner_root ".service"),
            ((Get-ExpectedServiceName -Plan $Plan) + "`n")
        )
    }
    if ($AgentId -ne 0 -and $Service) {
        Set-AppliedRunnerEnvironment -Plan $Plan
        $null = Initialize-RunnerWritableDirectories -Plan $Plan
    }
}

function Write-TestRunnerConfiguration {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][uint64]$AgentId,
        [switch]$Service
    )

    Write-TestJson `
        -Path (Join-Path $Plan.runner_root ".runner") `
        -Value ([ordered]@{
            AgentId = $AgentId
            AgentName = $Plan.runner_name
            DisableUpdate = $true
            GitHubUrl = "https://github.com/$($Plan.repository)"
            WorkFolder = $Plan.work_directory
        })
    if ($Service) {
        [IO.File]::WriteAllText(
            (Join-Path $Plan.runner_root ".service"),
            ((Get-ExpectedServiceName -Plan $Plan) + "`n")
        )
    }
}

function New-RemoteRunner {
    param(
        [Parameter(Mandatory = $true)][uint64]$AgentId,
        [Parameter(Mandatory = $true)]$Plan,
        [string[]]$ExtraLabels = @(),
        [string]$Name = $Plan.runner_name
    )
    $labels = @($Plan.labels) + @($ExtraLabels)
    return [pscustomobject]@{
        id = $AgentId
        name = $Name
        os = "Windows"
        status = "offline"
        busy = $false
        labels = @($labels | ForEach-Object {
            $type = if ($_ -in @("self-hosted", "Windows", "X64")) {
                "read-only"
            } else {
                "custom"
            }
            [pscustomobject]@{ name = $_; type = $type }
        })
    }
}

# External-boundary mocks. The lifecycle logic remains real and executes against
# temporary marker/config files, deterministic service state, and remote records.
function Get-RemoteRunnerInventory {
    param([Parameter(Mandatory = $true)]$Plan)
    return @($script:remoteInventory)
}

function Remove-RemoteRunnerByOwnedId {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][uint64]$AgentId
    )
    if ($script:deleteShouldFail) {
        throw "mock remote deletion failure for AgentId '$AgentId'"
    }
    $script:deletedAgentIds.Add($AgentId)
    $script:remoteInventory = @($script:remoteInventory | Where-Object {
        [uint64]$_.id -ne $AgentId
    })
}

function Set-ExactRemoteRunnerLabelSet {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][uint64]$AgentId
    )

    if ($script:labelUpdateShouldFail) {
        throw "mock remote label replacement failure for AgentId '$AgentId'"
    }
    $matching = @($script:remoteInventory | Where-Object { [uint64]$_.id -eq $AgentId })
    if ($matching.Count -ne 1) {
        throw "mock label replacement did not find exact AgentId '$AgentId'"
    }
    $script:remoteInventory = @($script:remoteInventory | Where-Object {
        [uint64]$_.id -ne $AgentId
    }) + @(New-RemoteRunner -AgentId $AgentId -Plan $Plan)
}

function Get-EphemeralRunnerToken {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][ValidateSet("registration")][string]$Kind
    )

    return "mock-$Kind-token"
}

function Get-Service {
    param([Parameter(Mandatory = $true)][string]$Name)
    return $script:mockService
}

function Get-RunnerServiceImagePath {
    param([Parameter(Mandatory = $true)][string]$ServiceName)
    return $script:mockServiceImagePath
}

function Get-RunnerServiceAccountSid {
    param([Parameter(Mandatory = $true)][string]$ServiceName)
    return $script:mockServiceAccountSid
}

function Get-RunnerServiceSidType {
    param([Parameter(Mandatory = $true)][string]$ServiceName)
    return $script:mockServiceSidType
}

function Set-RunnerServiceSidType {
    param([Parameter(Mandatory = $true)][string]$ServiceName)
    $script:mockServiceSidType = 1
}

function Get-RunnerServiceConfiguration {
    param([Parameter(Mandatory = $true)][string]$ServiceName)
    return [ordered]@{
        desired = [bool]$script:mockServiceConfigurationDesired
        start = $(if ($script:mockServiceConfigurationDesired) { 2 } else { 3 })
        delayed_auto_start = $(if ($script:mockServiceConfigurationDesired) { 1 } else { 0 })
        failure_actions_on_non_crash = $(
            if ($script:mockServiceConfigurationDesired) { 1 } else { 0 }
        )
        failure_reset_seconds = 0
        failure_actions = @()
    }
}

function Set-RunnerServiceConfiguration {
    param([Parameter(Mandatory = $true)][string]$ServiceName)
    $script:mockServiceConfigurationDesired = $true
    $script:serviceControlOperations.Add("configure")
    return Get-RunnerServiceConfiguration -ServiceName $ServiceName
}

function Stop-Service {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [switch]$Force
)
    $script:serviceControlOperations.Add("stop")
    if ($script:serviceControlFailure -ceq "stop") {
        throw "mock service control failure during 'stop'"
    }
    $script:mockService.Status = "Stopped"
}

function Start-Service {
    param([Parameter(Mandatory = $true)][string]$Name)
    if ($script:serviceStartShouldFail) {
        throw "mock service start failure"
    }
    if (-not $script:mockService) {
        throw "mock service '$Name' is missing"
    }
    $script:mockService.Status = "Running"
}

function Restart-Service {
    param([Parameter(Mandatory = $true)][string]$Name)
    $script:serviceControlOperations.Add("restart")
    if (-not $script:mockService -or $script:mockService.Name -cne $Name) {
        throw "mock service '$Name' is missing"
    }
    $script:mockService.Status = "Running"
}

function Remove-Service {
    param([Parameter(Mandatory = $true)][string]$Name)
    $script:serviceControlOperations.Add("uninstall")
    if ($script:serviceRemovalShouldFail -or $script:serviceControlFailure -ceq "uninstall") {
        if ($script:serviceControlFailure -ceq "uninstall") {
            throw "mock service control failure during 'uninstall'"
        }
        throw "mock service uninstall failure"
    }
    $script:mockService = $null
}

function Assert-Windows {}

function Assert-Administrator {}

function Set-RunnerPathProtection {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ServiceSid,
        [switch]$ServiceWritable
    )
    $null = $script:mockPathProtectionDrift.Remove([IO.Path]::GetFullPath($Path))
}

function Assert-RunnerPathProtection {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ServiceSid,
        [switch]$ServiceWritable
    )
    if ($script:mockPathProtectionDrift.Contains([IO.Path]::GetFullPath($Path))) {
        throw "mock protected ACL drift: '$Path'"
    }
}

function Initialize-RunnerAdministrativeParent {
    param([Parameter(Mandatory = $true)][string]$RunnerRoot)
    return Split-Path -Parent $RunnerRoot
}

function Assert-RunnerOwnershipProtection {
    param([Parameter(Mandatory = $true)]$Plan)

    $marker = Join-Path $Plan.runner_root ".runner-tools-bootstrap.json"
    if (-not (Test-Path -LiteralPath $Plan.runner_root -PathType Container) -or
        -not (Test-Path -LiteralPath $marker -PathType Leaf)) {
        throw "Runner root lacks its stable bootstrap ownership marker: '$($Plan.runner_root)'."
    }
}

function Assert-CurrentRunnerProcessLineage {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$Identity,
        [Parameter(Mandatory = $true)]$Service
    )
    return "mock process lineage reaches pinned worker and exact service"
}

function Get-RunnerBinaryEvidence {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        $Artifact = $Plan.runner_artifact
    )
    return [ordered]@{
        path = Join-Path $Plan.runner_root $Plan.runner_artifact.listener.path
        version = [string]$Plan.runner_artifact.version
        size_bytes = [int64]$Plan.runner_artifact.listener.size_bytes
        sha256 = [string]$Plan.runner_artifact.listener.sha256
        version_probe = "mock pinned runner listener"
        entry_points = [ordered]@{
            listener = $Plan.runner_artifact.listener
            worker = $Plan.runner_artifact.worker
            service = $Plan.runner_artifact.service
        }
    }
}

function Invoke-RunnerConfigurationInstall {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][string]$ListenerPath,
        [Parameter(Mandatory = $true)][string]$Token,
        [Parameter(Mandatory = $true)][string]$ConfigurationLabels
    )

    $script:configurationInstallInvocationCount += 1
    $actualListener = [IO.Path]::GetFullPath($ListenerPath)
    $expectedListener = [IO.Path]::GetFullPath(
        (Join-Path $Plan.runner_root $Plan.runner_artifact.listener.path)
    )
    if (-not $actualListener.Equals(
        $expectedListener,
        [StringComparison]::OrdinalIgnoreCase
    )) {
        throw "mock configuration received an unexpected pinned listener path"
    }
    if ($Token -cne "mock-registration-token") {
        throw "mock configuration received an unexpected registration token"
    }
    $labels = @($ConfigurationLabels.Split(','))
    if ($labels.Count -ne 3 -or $labels[0] -cne [string]$Plan.labels[3] -or
        $labels[1] -cne [string]$Plan.ownership_label -or
        $labels[2] -notmatch '^runner-tools-attempt-[0-9a-f]{32}$') {
        throw "mock configuration received an invalid temporary label set"
    }
    $agentId = $script:nextConfigurationAgentId
    $script:nextConfigurationAgentId += 1
    Write-TestRunnerConfiguration -Plan $Plan -AgentId $agentId
    $script:remoteInventory = @(
        New-RemoteRunner -AgentId $agentId -Plan $Plan -ExtraLabels @($labels[2])
    )
}

function Install-ExactRunnerService {
    param([Parameter(Mandatory = $true)]$Plan)

    if ($script:mockService) {
        throw "mock native service install found a pre-existing service"
    }
    [IO.File]::WriteAllText(
        (Join-Path $Plan.runner_root ".service"),
        ((Get-ExpectedServiceName -Plan $Plan) + "`n")
    )
    $script:mockServiceSidType = 1
    Set-OwnedServiceMock -Plan $Plan -Status "Stopped"
    $script:serviceControlOperations.Add("install")
    return $script:mockService
}

function Complete-RunnerLifecycleAttempt {
    param([Parameter(Mandatory = $true)]$Plan)
    if ($script:attemptCompletionShouldFail) {
        throw "mock lifecycle attempt completion failure"
    }
    Remove-Item -LiteralPath (Get-ConfigurationAttemptPath -Plan $Plan) -Force
}

function Set-OwnedServiceMock {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [string]$Status = "Running"
    )
    $script:mockService = [pscustomobject]@{
        Name = Get-ExpectedServiceName -Plan $Plan
        Status = $Status
    }
    $serviceExecutable = [IO.Path]::GetFullPath(
        (Join-RunnerPath -Root $Plan.runner_root -Child "bin\RunnerService.exe")
    )
    $script:mockServiceImagePath = '"' + $serviceExecutable + '"'
}

function Reset-LifecycleBoundaryMock {
    $script:remoteInventory = @()
    $script:mockService = $null
    $script:mockServiceImagePath = $null
    $script:mockServiceAccountSid = "S-1-5-20"
    $script:mockServiceSidType = 1
    $script:mockServiceConfigurationDesired = $true
    $script:deleteShouldFail = $false
    $script:serviceRemovalShouldFail = $false
    $script:serviceControlFailure = ""
    $script:labelUpdateShouldFail = $false
    $script:serviceStartShouldFail = $false
    $script:attemptCompletionShouldFail = $false
    $script:configurationInstallInvocationCount = 0
    $script:serviceControlOperations.Clear()
    $script:mockPathProtectionDrift.Clear()
}

function New-TestDirectoryLink {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Target
    )
    if ($IsWindows) {
        New-Item -ItemType Junction -Path $Path -Target $Target | Out-Null
    } else {
        New-Item -ItemType SymbolicLink -Path $Path -Target $Target | Out-Null
    }
}

function New-TestFileLink {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Target
    )
    New-Item -ItemType SymbolicLink -Path $Path -Target $Target | Out-Null
}

$testRoot = Join-Path ([IO.Path]::GetTempPath()) ("runner-tools-lifecycle-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $testRoot | Out-Null
$testRoot = Resolve-RunnerCanonicalPath -Path $testRoot
try {
    $trustedInstallerSid = Get-ServiceSidFromName -ServiceName "TrustedInstaller"
    Assert-True -Condition ($trustedInstallerSid -ceq (
        "S-1-5-80-956008885-3418522649-1831038044-" +
        "1853292631-2271478464"
    )) -Message "service SID derivation matches the Windows-defined identity"
    Assert-True -Condition (
        (Get-ServiceSidFromName -ServiceName "runner-one") -cne
        (Get-ServiceSidFromName -ServiceName "runner-two")
    ) -Message "distinct runner services receive distinct service identities"

    $deleteChildRights = (
        [Security.AccessControl.FileSystemRights]::ReadAndExecute -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles
    )
    Assert-True -Condition (-not (Test-RunnerServiceFileSystemRights `
        -Rights $deleteChildRights `
        -ServiceWritable $false)) `
        -Message "delete-child authority is rejected on a nonwritable runner path"
    $normalizedModifyRights = (
        [Security.AccessControl.FileSystemRights]::Modify -bor
        [Security.AccessControl.FileSystemRights]::Synchronize
    )
    Assert-True -Condition (Test-RunnerServiceFileSystemRights `
        -Rights $normalizedModifyRights `
        -ServiceWritable $true) `
        -Message "Modify is accepted on an explicitly service-writable runner path"

    $casePlan = New-TestPlan -RunnerRoot (Join-Path $testRoot "case-folded-remote")
    $script:remoteInventory = @(
        New-RemoteRunner `
            -AgentId 71 `
            -Plan $casePlan `
            -Name ([string]$casePlan.runner_name).ToUpperInvariant()
    )
    $null = Assert-RemoteRunnerIdentity -Plan $casePlan -AgentId 71
    Assert-True -Condition $true `
        -Message "remote identity validation accepts GitHub's case-insensitive runner name"
    $script:remoteInventory = @()

    # The production listener boundary captures noisy child output so the
    # Python bridge still receives exactly one JSON document from this script.
    $currentPowerShell = (Get-Process -Id $PID).Path
    $listenerResult = Invoke-RunnerListenerWithToken `
        -ListenerPath $currentPowerShell `
        -Arguments @(
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-Command",
            'if ($env:ACTIONS_RUNNER_INPUT_TOKEN -cne "noisy-secret") { exit 9 }; ' +
                '[Console]::Out.Write("listener stdout"); ' +
                '[Console]::Error.Write("listener stderr")'
        ) `
        -Token "noisy-secret"
    Assert-True -Condition ($listenerResult.exit_code -eq 0) `
        -Message "noisy listener completed successfully"
    Assert-True -Condition ($listenerResult.stdout -ceq "listener stdout") `
        -Message "listener stdout was captured rather than emitted"
    Assert-True -Condition ($listenerResult.stderr -ceq "listener stderr") `
        -Message "listener stderr was captured rather than emitted"

    # A stale local AgentId must never authorize deleting a same-name replacement.
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "stale-name")
    Initialize-TestRoot -Plan $plan -AgentId 101
    $null = Write-ConfigurationAttemptMarker -Plan $plan -Operation configure -AgentId 101
    $script:remoteInventory = @(New-RemoteRunner -AgentId 202 -Plan $plan)
    Reset-PartialRunnerConfiguration -Plan $plan
    Assert-True -Condition ($script:deletedAgentIds.Count -eq 0) `
        -Message "same-name runner with a different immutable ID was preserved"

    # A crash after server registration but before .runner creation is recoverable
    # only through the unpredictable, persisted attempt label.
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "pre-identity-crash")
    Initialize-TestRoot -Plan $plan
    $attempt = Write-ConfigurationAttemptMarker -Plan $plan -Operation configure
    $script:remoteInventory = @(
        New-RemoteRunner -AgentId 303 -Plan $plan -ExtraLabels @($attempt.attempt_label)
    )
    Reset-PartialRunnerConfiguration -Plan $plan
    Assert-True -Condition ($script:deletedAgentIds.Contains(303)) `
        -Message "attempt-labelled pre-identity registration was deleted by immutable ID"
    Assert-True -Condition (-not (Test-Path (Get-ConfigurationAttemptPath -Plan $plan))) `
        -Message "successful recovery removed its attempt marker"

    # The runner writes .runner itself, so a host crash can leave a truncated
    # identity file. The protected attempt marker and its exact remote label
    # remain the only authority for recovering that incomplete publication.
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "truncated-identity-crash")
    Initialize-TestRoot -Plan $plan
    $attempt = Write-ConfigurationAttemptMarker -Plan $plan -Operation configure
    [IO.File]::WriteAllText((Join-Path $plan.runner_root ".runner"), "{")
    $script:remoteInventory = @(
        New-RemoteRunner -AgentId 353 -Plan $plan -ExtraLabels @($attempt.attempt_label)
    )
    Reset-PartialRunnerConfiguration -Plan $plan
    Assert-True -Condition ($script:deletedAgentIds.Contains(353)) `
        -Message "truncated local identity recovered through exact attempt evidence"
    Assert-True -Condition (-not (Test-Path (Join-Path $plan.runner_root ".runner"))) `
        -Message "truncated local identity was cleared after owned remote deletion"

    # A name collision without the attempt label is not owned and is preserved.
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "foreign-collision")
    Initialize-TestRoot -Plan $plan
    $null = Write-ConfigurationAttemptMarker -Plan $plan -Operation configure
    $script:remoteInventory = @(New-RemoteRunner -AgentId 404 -Plan $plan)
    Reset-PartialRunnerConfiguration -Plan $plan
    Assert-True -Condition (-not $script:deletedAgentIds.Contains(404)) `
        -Message "unlabelled same-name collision was preserved"

    # A reused deterministic service name is not ownership proof. Its exact SCM
    # ImagePath must bind it to this runner root before any stop/delete action.
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "foreign-service")
    Initialize-TestRoot -Plan $plan -Service
    $attempt = Write-ConfigurationAttemptMarker -Plan $plan -Operation configure
    $script:remoteInventory = @(
        New-RemoteRunner -AgentId 454 -Plan $plan -ExtraLabels @($attempt.attempt_label)
    )
    Set-OwnedServiceMock -Plan $plan
    $script:mockServiceImagePath = '"' + (Join-Path $testRoot "another-runner/bin/RunnerService.exe") + '"'
    Assert-ThrowsLike -Operation { Reset-PartialRunnerConfiguration -Plan $plan } `
        -Pattern "*ImagePath*does not match*"
    Assert-True -Condition (-not $script:deletedAgentIds.Contains(454)) `
        -Message "foreign same-name service blocked remote and local deletion"
    Assert-True -Condition (Test-Path (Get-ConfigurationAttemptPath -Plan $plan)) `
        -Message "foreign same-name service preserved recovery evidence"

    # Remote drift is validated before the first service mutation during
    # partial recovery.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "remote-drift-preflight")
    Initialize-TestRoot -Plan $plan -AgentId 455 -Service
    $null = Write-ConfigurationAttemptMarker -Plan $plan -Operation configure -AgentId 455
    $script:remoteInventory = @(
        New-RemoteRunner -AgentId 455 -Plan $plan -ExtraLabels @("unexpected-selector")
    )
    Set-OwnedServiceMock -Plan $plan
    Assert-ThrowsLike -Operation { Reset-PartialRunnerConfiguration -Plan $plan } `
        -Pattern "*label set is not exact*"
    Assert-True -Condition ($script:serviceControlOperations.Count -eq 0) `
        -Message "remote drift was rejected before stopping or removing the service"

    # Failed service uninstall preserves recovery evidence; retry finishes safely.
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "service-retry")
    Initialize-TestRoot -Plan $plan -Service
    $attempt = Write-ConfigurationAttemptMarker -Plan $plan -Operation configure
    $script:remoteInventory = @(
        New-RemoteRunner -AgentId 505 -Plan $plan -ExtraLabels @($attempt.attempt_label)
    )
    Set-OwnedServiceMock -Plan $plan
    $script:serviceRemovalShouldFail = $true
    Assert-ThrowsLike -Operation { Reset-PartialRunnerConfiguration -Plan $plan } `
        -Pattern "*service uninstall failure*"
    Assert-True -Condition (Test-Path (Get-ConfigurationAttemptPath -Plan $plan)) `
        -Message "failed service uninstall preserved the attempt marker"
    Assert-True -Condition (-not $script:deletedAgentIds.Contains(505)) `
        -Message "remote deletion did not run after failed service uninstall"
    $script:serviceRemovalShouldFail = $false
    Reset-PartialRunnerConfiguration -Plan $plan
    Assert-True -Condition ($script:deletedAgentIds.Contains(505)) `
        -Message "retry deleted the owned remote registration"

    # Failed remote deletion also preserves local identity and marker for retry.
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "remote-retry")
    Initialize-TestRoot -Plan $plan -AgentId 606
    $null = Write-ConfigurationAttemptMarker -Plan $plan -Operation configure -AgentId 606
    $script:remoteInventory = @(New-RemoteRunner -AgentId 606 -Plan $plan)
    $script:deleteShouldFail = $true
    Assert-ThrowsLike -Operation { Reset-PartialRunnerConfiguration -Plan $plan } `
        -Pattern "*remote deletion failure*"
    Assert-True -Condition (Test-Path (Join-Path $plan.runner_root ".runner")) `
        -Message "failed remote deletion preserved immutable local identity"
    Assert-True -Condition (Test-Path (Get-ConfigurationAttemptPath -Plan $plan)) `
        -Message "failed remote deletion preserved the attempt marker"
    $script:deleteShouldFail = $false
    Reset-PartialRunnerConfiguration -Plan $plan
    Assert-True -Condition ($script:deletedAgentIds.Contains(606)) `
        -Message "remote deletion retry used the same immutable ID"

    # Healthy-state validation rejects immutable identity replacement and
    # reconciles mutable routing-label drift by the retained AgentId.
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "remote-health")
    Initialize-TestRoot -Plan $plan -AgentId 707 -Service
    $script:remoteInventory = @(New-RemoteRunner -AgentId 707 -Plan $plan)
    Set-OwnedServiceMock -Plan $plan
    $installResult = Install-Runner -Plan $plan
    Assert-True -Condition (-not $installResult.changed) `
        -Message "idempotent install accepted the exact healthy remote identity"
    Assert-True -Condition ($installResult.identity.agent_id -eq 707) `
        -Message "healthy install preserved immutable AgentId"
    Set-OwnedServiceMock -Plan $plan -Status "Stopped"
    $startRepair = Install-Runner -Plan $plan
    Assert-True -Condition $startRepair.changed `
        -Message "starting a stopped healthy service reports a lifecycle change"
    Assert-True -Condition $startRepair.service_started `
        -Message "starting a stopped healthy service reports the exact cause"
    Assert-True -Condition ($script:mockService.Status -ceq "Running") `
        -Message "healthy install restored the stopped service"
    $script:mockServiceConfigurationDesired = $false
    $configurationStatus = Get-RunnerStatus -Plan $plan
    Assert-True -Condition (-not $configurationStatus.desired_service_configuration) `
        -Message "status exposes startup and recovery policy drift"
    $configurationRepair = Install-Runner -Plan $plan
    Assert-True -Condition $configurationRepair.changed `
        -Message "service policy repair reports a lifecycle change"
    Assert-True -Condition $configurationRepair.service_configuration_changed `
        -Message "service policy repair reports the exact cause"
    Assert-True -Condition $script:mockServiceConfigurationDesired `
        -Message "install restored exact startup and recovery policy"

    # Status rejects protected configuration ACL drift without mutation. Install
    # repairs every exact known file and reports that repair even when identity,
    # labels, environment, service policy, and running state are otherwise healthy.
    $credentialsPath = Join-Path $plan.runner_root ".credentials"
    [IO.File]::WriteAllText($credentialsPath, "{}")
    foreach ($protectedPath in @(
        $credentialsPath,
        (Join-Path $plan.runner_root ".env"),
        (Join-Path $plan.runner_root ".runner-tools-environment-applied.json")
    )) {
        $null = $script:mockPathProtectionDrift.Add(
            [IO.Path]::GetFullPath($protectedPath)
        )
        Assert-ThrowsLike -Operation {
            Get-RunnerStatus -Plan $plan
        } -Pattern "*mock protected ACL drift*"
        $protectionRepair = Install-Runner -Plan $plan
        Assert-True -Condition $protectionRepair.changed `
            -Message "protected configuration ACL repair reports a lifecycle change"
        Assert-True -Condition $protectionRepair.configuration_protection_changed `
            -Message "protected configuration ACL repair reports the exact cause"
        Assert-True -Condition (
            -not $script:mockPathProtectionDrift.Contains(
                [IO.Path]::GetFullPath($protectedPath)
            )
        ) -Message "install restored the exact protected configuration ACL"
    }

    # Missing writable roots and writable-root ACL drift are also material
    # repairs, with an exact cause in the lifecycle response.
    $diagnosticPath = Join-Path $plan.runner_root "_diag"
    Remove-Item -LiteralPath $diagnosticPath -Recurse -Force
    $writableCreation = Install-Runner -Plan $plan
    Assert-True -Condition $writableCreation.changed `
        -Message "recreating a missing writable root reports a lifecycle change"
    Assert-True -Condition $writableCreation.writable_directories_changed `
        -Message "missing writable-root repair reports the exact cause"
    Assert-True -Condition (Test-Path -LiteralPath $diagnosticPath -PathType Container) `
        -Message "install recreated the missing diagnostic directory"
    $null = $script:mockPathProtectionDrift.Add(
        [IO.Path]::GetFullPath($plan.work_root)
    )
    $writableAclRepair = Install-Runner -Plan $plan
    Assert-True -Condition $writableAclRepair.changed `
        -Message "repairing writable-root ACL drift reports a lifecycle change"
    Assert-True -Condition $writableAclRepair.writable_directories_changed `
        -Message "writable-root ACL repair reports the exact cause"

    $script:remoteInventory = @(New-RemoteRunner -AgentId 708 -Plan $plan)
    Assert-ThrowsLike -Operation {
        Install-Runner -Plan $plan
    } -Pattern "*AgentId '707' is not registered*"
    $script:remoteInventory = @(
        New-RemoteRunner -AgentId 707 -Plan $plan -ExtraLabels @("unexpected-selector")
    )
    $labelRepair = Install-Runner -Plan $plan
    Assert-True -Condition $labelRepair.labels_changed `
        -Message "healthy install reconciled an unexpected routing label"
    $script:remoteInventory = @(
        New-RemoteRunner -AgentId 707 -Plan $plan -ExtraLabels @("runner-tools-attempt-deadbeef")
    )
    $attemptRepair = Install-Runner -Plan $plan
    Assert-True -Condition $attemptRepair.labels_changed `
        -Message "healthy install removed a stale attempt label"

    # Protected state must remain a plain exact file. Credential, environment,
    # and applied-generation reparse substitutions are rejected before content
    # is read or any lifecycle boundary is crossed.
    $reparseIndex = 0
    foreach ($stateName in @(
        ".credentials",
        ".env",
        ".runner-tools-environment-applied.json"
    )) {
        $reparseIndex += 1
        $reparsePlan = New-TestPlan `
            -RunnerRoot (Join-Path $testRoot "configuration-reparse-$reparseIndex")
        Initialize-TestRoot `
            -Plan $reparsePlan `
            -AgentId ([uint64](9000 + $reparseIndex)) `
            -Service
        $statePath = Join-Path $reparsePlan.runner_root $stateName
        if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
            [IO.File]::WriteAllText($statePath, "{}")
        }
        $outsideState = Join-Path $testRoot "outside-state-$reparseIndex.json"
        [IO.File]::WriteAllText($outsideState, "outside")
        Remove-Item -LiteralPath $statePath -Force
        New-TestFileLink -Path $statePath -Target $outsideState
        Assert-ThrowsLike -Operation {
            Assert-RunnerConfigurationStateProtection -Plan $reparsePlan
        } -Pattern "*configuration state is not a plain file*"
    }

    # A same-name registration collision is a read-only preflight failure. It
    # must not even create the installation root, tool cache, marker, or .env.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "collision-no-mutation")
    $script:remoteInventory = @(New-RemoteRunner -AgentId 750 -Plan $plan)
    Assert-ThrowsLike -Operation { Install-Runner -Plan $plan } `
        -Pattern "*runner name collision*already registered*"
    Assert-True -Condition (-not (Test-Path -LiteralPath $plan.runner_root)) `
        -Message "collision preflight left the complete runner filesystem absent"
    Assert-True -Condition ($script:configurationInstallInvocationCount -eq 0) `
        -Message "collision preflight did not execute the runner listener"

    # Even an empty pre-existing root may be a foreign directory, junction, or
    # ACL boundary. It is never deleted or adopted without an ownership marker.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "foreign-empty-root")
    New-Item -ItemType Directory -Path $plan.runner_root | Out-Null
    Assert-ThrowsLike -Operation { Install-RunnerDistribution -Plan $plan } `
        -Pattern "*lacks its stable bootstrap ownership marker*"
    Assert-True -Condition (Test-Path -LiteralPath $plan.runner_root -PathType Container) `
        -Message "foreign empty root was preserved"

    # The absent-root orchestration must expose exactly one response object.
    # Its distribution boundary is replaced with a deterministic fixture so
    # this suite exercises creation without downloading or executing a runner.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "absent-root-install")
    $productionInstallRunnerDistribution = (
        Get-Item -LiteralPath Function:Install-RunnerDistribution
    ).ScriptBlock
    try {
        Set-Item -LiteralPath Function:Install-RunnerDistribution -Value {
            param([Parameter(Mandatory = $true)]$Plan)
            if (Test-Path -LiteralPath $Plan.runner_root) {
                throw "mock fresh distribution expected an absent runner root"
            }
            Initialize-TestRoot -Plan $Plan
        }
        $freshInstallOutput = @(Install-Runner -Plan $plan)
        Assert-True -Condition ($freshInstallOutput.Count -eq 1) `
            -Message "absent-root install returned exactly one response object"
        $freshInstallResult = $freshInstallOutput[0]
        Assert-True -Condition $freshInstallResult.writable_directories_changed `
            -Message "absent-root install reports writable-directory creation"
        foreach ($writablePath in Get-RunnerWritableDirectory -Plan $plan) {
            Assert-True -Condition (
                Test-Path -LiteralPath $writablePath -PathType Container
            ) -Message "absent-root install created every writable directory"
        }
    } finally {
        Set-Item `
            -LiteralPath Function:Install-RunnerDistribution `
            -Value $productionInstallRunnerDistribution
    }

    # An explicitly unregistered owned root can advance its distribution pin.
    # Managed files are overlaid idempotently, unrelated data is preserved, and
    # the stable ownership marker is the final publication boundary.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "distribution-overlay")
    Initialize-TestRoot -Plan $plan
    $preserved = Join-Path $plan.runner_root "operator-note.txt"
    [IO.File]::WriteAllText($preserved, "keep")
    [IO.File]::WriteAllText(
        (Join-Path $plan.runner_root $plan.runner_artifact.listener.path),
        "interrupted-old-overlay"
    )
    $stage = Join-Path $testRoot "distribution-overlay-stage"
    New-Item -ItemType Directory -Path $stage | Out-Null
    foreach ($id in @("listener", "worker", "service")) {
        $definition = $plan.runner_artifact[$id]
        $path = Join-Path $stage $definition.path
        New-Item -ItemType Directory -Path (Split-Path -Parent $path) -Force | Out-Null
        [IO.File]::WriteAllBytes($path, (Get-TestEntryPointBytes -Id $id))
    }
    $stageManagedDependency = Get-TestManagedDependencyDefinition
    [IO.File]::WriteAllBytes(
        (Join-Path $stage $stageManagedDependency.path),
        $stageManagedDependency.bytes
    )
    $stageDistributionFiles = @(
        foreach ($id in @("listener", "worker", "service")) {
            $definition = $plan.runner_artifact[$id]
            [ordered]@{
                path = ([string]$definition.path).Replace('\', '/')
                size_bytes = [int64]$definition.size_bytes
                sha256 = [string]$definition.sha256
            }
        }
        [ordered]@{
            path = ([string]$stageManagedDependency.path).Replace('\', '/')
            size_bytes = [int64]$stageManagedDependency.size_bytes
            sha256 = [string]$stageManagedDependency.sha256
        }
    )
    Write-TestJson `
        -Path (Join-Path $stage ".runner-tools-bootstrap.json") `
        -Value ([ordered]@{
            schema_version = 5
            repository = $plan.repository
            runner_name = $plan.runner_name
            service_account_sid = "S-1-5-20"
            service_identity_sid = $plan.service_sid
            runner_artifact = $plan.runner_artifact
            distribution_files = $stageDistributionFiles
        })

    # Existing consumer data is never overwritten just because a new archive
    # contains the same relative path.
    $collision = Join-Path $stage "operator-note.txt"
    [IO.File]::WriteAllText($collision, "archive-content")
    Assert-ThrowsLike -Operation {
        Publish-RunnerDistributionOverlay -Plan $plan -Stage $stage
    } -Pattern "*would overwrite retained data*"
    Assert-True -Condition ((Get-Content -LiteralPath $preserved -Raw) -ceq "keep") `
        -Message "overlay collision preflight preserved unrelated runner-root data"
    Remove-Item -LiteralPath $collision -Force

    # Distribution archives may not claim any writable runner state, even if
    # that path does not yet contain a colliding file.
    $workCollision = Join-Path $stage "_work/collision.txt"
    New-Item -ItemType Directory -Path (Split-Path -Parent $workCollision) -Force | Out-Null
    [IO.File]::WriteAllText($workCollision, "archive-content")
    Assert-ThrowsLike -Operation {
        Publish-RunnerDistributionOverlay -Plan $plan -Stage $stage
    } -Pattern "*overlaps writable runner data*"
    Remove-Item -LiteralPath (Join-Path $stage "_work") -Recurse -Force

    Publish-RunnerDistributionOverlay -Plan $plan -Stage $stage
    $null = Get-RunnerEntryPointEvidence -Plan $plan -Artifact $plan.runner_artifact
    Assert-True -Condition ((Get-Content -LiteralPath $preserved -Raw) -ceq "keep") `
        -Message "distribution overlay preserved unrelated runner-root data"
    Assert-True -Condition (
        (Get-BootstrapMarker -Plan $plan).runner_artifact.sha256 -ceq
            $plan.runner_artifact.sha256
    ) -Message "distribution overlay published the desired marker last"

    # Retained bootstrap roots re-hash the complete distribution before any
    # registration boundary. Corrupt service bytes cannot reach configuration.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "tampered-entry-point")
    Initialize-TestRoot -Plan $plan
    [IO.File]::WriteAllBytes(
        (Join-Path $plan.runner_root $plan.runner_artifact.service.path),
        [byte[]]@(0, 1, 2, 3)
    )
    Assert-ThrowsLike -Operation { Install-Runner -Plan $plan } `
        -Pattern "*distribution file size differs*"
    Assert-True -Condition ($script:configurationInstallInvocationCount -eq 0) `
        -Message "tampered retained entry point was rejected before listener configuration"

    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "tampered-managed-dependency")
    Initialize-TestRoot -Plan $plan
    [IO.File]::WriteAllText(
        (Join-Path $plan.runner_root "bin/Runner.Listener.dll"),
        "tampered managed dependency"
    )
    Assert-ThrowsLike -Operation { Install-Runner -Plan $plan } `
        -Pattern "*distribution file size differs*"
    Assert-True -Condition ($script:configurationInstallInvocationCount -eq 0) `
        -Message "tampered managed dependency was rejected before listener configuration"

    # Existing overlay destinations are preflighted as one set. A junction in
    # any destination ancestor blocks every copy before an outside file can be
    # overwritten.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "distribution-reparse")
    Initialize-TestRoot -Plan $plan
    $outsideDistribution = Join-Path $testRoot "distribution-reparse-outside"
    New-Item -ItemType Directory -Path $outsideDistribution | Out-Null
    $outsideSentinel = Join-Path $outsideDistribution "Runner.Listener.exe"
    [IO.File]::WriteAllText($outsideSentinel, "outside-sentinel")
    Remove-Item -LiteralPath (Join-Path $plan.runner_root "bin") -Recurse -Force
    New-TestDirectoryLink `
        -Path (Join-Path $plan.runner_root "bin") `
        -Target $outsideDistribution
    Assert-ThrowsLike -Operation {
        Publish-RunnerDistributionOverlay -Plan $plan -Stage $stage
    } -Pattern "*destination contains a reparse point*"
    Assert-True -Condition (
        (Get-Content -LiteralPath $outsideSentinel -Raw) -ceq "outside-sentinel"
    ) -Message "reparse-point preflight prevented every outside overwrite"

    # The tool never executes the mutable config.cmd/svc.cmd wrappers. Even if
    # present, every lifecycle boundary uses a hash-pinned EXE or native SCM.
    Reset-LifecycleBoundaryMock
    $script:nextConfigurationAgentId = 800
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "full-install-remove")
    Initialize-TestRoot -Plan $plan
    [IO.File]::WriteAllText((Join-Path $plan.runner_root "config.cmd"), "untrusted wrapper")
    [IO.File]::WriteAllText((Join-Path $plan.runner_root "svc.cmd"), "untrusted wrapper")

    # The real Install-Runner orchestration reaches every production boundary:
    # temporary label registration, immutable-ID capture, exact label cleanup,
    # owned service start, marker completion, and idempotent re-entry.
    $installResult = Install-Runner -Plan $plan
    $installedAgentId = [uint64]$installResult.identity.agent_id
    Assert-True -Condition $installResult.changed `
        -Message "full install reported a state transition"
    Assert-True -Condition $installResult.service_started `
        -Message "full install reports its stopped-to-running transition"
    Assert-True -Condition ($installResult.service_status -ceq "Running") `
        -Message "full install started the exact owned service"
    Assert-True -Condition (
        ($script:serviceControlOperations -join ",") -ceq "install"
    ) -Message "fresh install created the hardened service before its first start"
    Assert-True -Condition (-not (Test-Path (Get-ConfigurationAttemptPath -Plan $plan))) `
        -Message "full install completed its attempt marker"
    Assert-True -Condition ($script:remoteInventory.Count -eq 1) `
        -Message "full install registered exactly one remote runner"
    Assert-True -Condition ($script:remoteInventory[0].labels.Count -eq 5) `
        -Message "full install removed its temporary ownership label"
    $idempotentResult = Install-Runner -Plan $plan
    Assert-True -Condition (-not $idempotentResult.changed) `
        -Message "full install is idempotent after the exact transition"
    $plan.tool_cache = Join-Path $plan.runner_root "_tool-next"
    $toolCacheResult = Install-Runner -Plan $plan
    Assert-True -Condition $toolCacheResult.environment_changed `
        -Message "installed runner reconciled a changed tool-cache path"
    Assert-True -Condition (
        (Get-Content -LiteralPath (Join-Path $plan.runner_root ".env") -Raw) -like
            "*AGENT_TOOLSDIRECTORY=$($plan.tool_cache)*"
    ) -Message "installed runner environment contains the new tool-cache path"
    Assert-True -Condition ("restart" -in $script:serviceControlOperations) `
        -Message "tool-cache reconciliation restarted the exact service"
    $script:serviceControlOperations.Clear()

    # The real Remove-RunnerRegistration orchestration stops and uninstalls the
    # service, removes the registration, completes its marker, and preserves the
    # installation/tool-cache directories for explicit operator cleanup.
    $removeResult = Remove-RunnerRegistration -Plan $plan
    Assert-True -Condition $removeResult.changed `
        -Message "full removal reported a state transition"
    Assert-True -Condition (($script:serviceControlOperations -join ",") -ceq "stop,uninstall") `
        -Message "full removal used the production stop/uninstall ordering"
    Assert-True -Condition ($script:remoteInventory.Count -eq 0) `
        -Message "full removal removed the registered AgentId"
    Assert-True -Condition (-not (Test-Path (Join-Path $plan.runner_root ".runner"))) `
        -Message "full removal cleared local runner identity"
    Assert-True -Condition (-not (Test-Path (Get-ConfigurationAttemptPath -Plan $plan))) `
        -Message "full removal completed its attempt marker"
    Assert-True -Condition (Test-Path $plan.runner_root -PathType Container) `
        -Message "full removal preserved the runner installation root"
    Assert-True -Condition (Test-Path $plan.tool_cache -PathType Container) `
        -Message "full removal preserved the tool cache"
    Assert-True -Condition ($installedAgentId -eq 800) `
        -Message "full install returned the immutable registered AgentId"
    Assert-True -Condition (
        (Get-Content -LiteralPath (Join-Path $plan.runner_root "config.cmd") -Raw) -ceq
            "untrusted wrapper"
    ) -Message "install ignored the untrusted config.cmd wrapper"
    Assert-True -Condition (
        (Get-Content -LiteralPath (Join-Path $plan.runner_root "svc.cmd") -Raw) -ceq
            "untrusted wrapper"
    ) -Message "remove ignored the untrusted svc.cmd wrapper"

    # A crash after publishing .env but before restarting leaves the applied
    # generation stale. Status exposes the mismatch and Install reloads the
    # service even though the desired file itself no longer changes.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "environment-reload-retry")
    Initialize-TestRoot -Plan $plan -AgentId 825 -Service
    $script:remoteInventory = @(New-RemoteRunner -AgentId 825 -Plan $plan)
    Set-OwnedServiceMock -Plan $plan
    Set-AppliedRunnerEnvironment -Plan $plan
    $plan.tool_cache = Join-Path $plan.runner_root "_tool-next"
    $null = Set-RunnerEnvironmentFile -Plan $plan -SteamworksRoot $null
    $statusBeforeReload = Get-RunnerStatus -Plan $plan
    Assert-True -Condition (-not $statusBeforeReload.desired_environment) `
        -Message "status exposed environment file that the service had not applied"
    $script:serviceControlOperations.Clear()
    $reloadResult = Install-Runner -Plan $plan
    Assert-True -Condition (-not $reloadResult.environment_changed) `
        -Message "retry recognized that the desired environment file was already published"
    Assert-True -Condition $reloadResult.environment_reloaded `
        -Message "retry reloaded an unapplied environment generation"
    Assert-True -Condition ("restart" -in $script:serviceControlOperations) `
        -Message "unapplied environment generation restarted the exact service"
    Assert-True -Condition ([bool](Get-RunnerStatus -Plan $plan).desired_environment) `
        -Message "successful reload published the applied environment generation"

    # Stable ownership remains usable after the toolkit advances its desired
    # artifact pin. Removal uses native SCM and immutable-ID REST boundaries;
    # it never executes the retained installed binary.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "artifact-pin-transition")
    Initialize-TestRoot -Plan $plan -AgentId 850 -Service
    $script:remoteInventory = @(New-RemoteRunner -AgentId 850 -Plan $plan)
    Set-OwnedServiceMock -Plan $plan
    $null = Write-ConfigurationAttemptMarker `
        -Plan $plan `
        -Operation remove `
        -AgentId 850
    $plan.runner_artifact.version = "2.337.0"
    $plan.runner_artifact.sha256 = "f" * 64
    $artifactTransitionRemoval = Remove-RunnerRegistration -Plan $plan
    Assert-True -Condition $artifactTransitionRemoval.changed `
        -Message "retained installed artifact authorized removal after desired pin changed"
    Assert-True -Condition ($script:remoteInventory.Count -eq 0) `
        -Message "artifact transition removal deleted only the retained AgentId"

    # Service-writable work and cache paths may never overlap a top-level
    # protected distribution scope derived from the installed manifest.
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "distribution-writable-overlap")
    Initialize-TestRoot -Plan $plan
    $plan.work_root = Join-Path $plan.runner_root "bin/work"
    Assert-ThrowsLike -Operation {
        Initialize-RunnerWritableDirectories -Plan $plan
    } -Pattern "*overlaps protected distribution scope*"
    $plan.work_root = Join-Path $plan.runner_root "_work"
    $plan.tool_cache = Join-Path $plan.runner_root "bin/cache"
    Assert-ThrowsLike -Operation {
        Initialize-RunnerWritableDirectories -Plan $plan
    } -Pattern "*overlaps protected distribution scope*"

    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "label-transition")
    Initialize-TestRoot -Plan $plan -AgentId 875 -Service
    $script:remoteInventory = @(New-RemoteRunner -AgentId 875 -Plan $plan)
    $script:remoteInventory[0].labels[3].name = "old-routing-label"
    Set-OwnedServiceMock -Plan $plan
    $labelTransition = Install-Runner -Plan $plan
    Assert-True -Condition $labelTransition.labels_changed `
        -Message "install reconciled desired labels by retained AgentId"
    Assert-True -Condition (
        $script:remoteInventory[0].labels[3].name -ceq $plan.labels[3]
    ) -Message "label reconciliation restored the desired routing set"

    # A production-path service uninstall failure keeps the removal marker,
    # local immutable identity, remote registration, and exact service for retry.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "full-remove-service-retry")
    Initialize-TestRoot -Plan $plan -AgentId 900 -Service
    $script:remoteInventory = @(New-RemoteRunner -AgentId 900 -Plan $plan)
    Set-OwnedServiceMock -Plan $plan
    $script:serviceControlFailure = "uninstall"
    Assert-ThrowsLike -Operation { Remove-RunnerRegistration -Plan $plan } `
        -Pattern "*service control failure during 'uninstall'*"
    Assert-True -Condition (Test-Path (Get-ConfigurationAttemptPath -Plan $plan)) `
        -Message "failed production uninstall preserved its removal marker"
    Assert-True -Condition (Test-Path (Join-Path $plan.runner_root ".runner")) `
        -Message "failed production uninstall preserved local immutable identity"
    Assert-True -Condition ($script:remoteInventory.Count -eq 1) `
        -Message "failed production uninstall preserved the remote registration"
    Assert-True -Condition ($script:mockService.Status -ceq "Stopped") `
        -Message "failed production uninstall left the owned service safely stopped"
    $script:serviceControlFailure = ""
    $script:serviceControlOperations.Clear()
    $removeResult = Remove-RunnerRegistration -Plan $plan
    Assert-True -Condition $removeResult.changed `
        -Message "production uninstall retry completed"
    Assert-True -Condition (($script:serviceControlOperations -join ",") -ceq "uninstall") `
        -Message "production uninstall retry did not repeat an unnecessary stop"
    Assert-True -Condition (-not (Test-Path (Get-ConfigurationAttemptPath -Plan $plan))) `
        -Message "production uninstall retry completed its marker"

    # A REST deletion failure occurs after service uninstall. The exact marker
    # and local AgentId make a service-free retry safe and deterministic.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "full-remove-remote-retry")
    Initialize-TestRoot -Plan $plan -AgentId 1000 -Service
    $script:remoteInventory = @(New-RemoteRunner -AgentId 1000 -Plan $plan)
    Set-OwnedServiceMock -Plan $plan
    $script:deleteShouldFail = $true
    Assert-ThrowsLike -Operation { Remove-RunnerRegistration -Plan $plan } `
        -Pattern "*remote deletion failure*"
    Assert-True -Condition (Test-Path (Get-ConfigurationAttemptPath -Plan $plan)) `
        -Message "failed production registration removal preserved its marker"
    Assert-True -Condition (Test-Path (Join-Path $plan.runner_root ".runner")) `
        -Message "failed production registration removal preserved local AgentId"
    Assert-True -Condition ($script:remoteInventory.Count -eq 1) `
        -Message "failed production registration removal preserved remote identity"
    Assert-True -Condition ($null -eq $script:mockService) `
        -Message "registration-removal retry does not depend on a removed service"
    $script:deleteShouldFail = $false
    $script:serviceControlOperations.Clear()
    $removeResult = Remove-RunnerRegistration -Plan $plan
    Assert-True -Condition $removeResult.changed `
        -Message "production registration-removal retry completed"
    Assert-True -Condition ($script:serviceControlOperations.Count -eq 0) `
        -Message "registration-removal retry skipped the already removed service"
    Assert-True -Condition ($script:deletedAgentIds.Contains(1000)) `
        -Message "registration-removal retry deleted the immutable AgentId through REST"
    Assert-True -Condition ($script:remoteInventory.Count -eq 0) `
        -Message "registration-removal retry removed the remote identity"

    # A crash after the REST deletion leaves the removal marker and local
    # AgentId but no service or remote record. Remove reconciles and finishes
    # locally without another external deletion.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "post-server-delete-crash")
    Initialize-TestRoot -Plan $plan -AgentId 1050 -Service
    $null = Write-ConfigurationAttemptMarker -Plan $plan -Operation remove -AgentId 1050
    $script:remoteInventory = @()
    $script:mockService = $null
    $removeResult = Remove-RunnerRegistration -Plan $plan
    Assert-True -Condition $removeResult.changed `
        -Message "post-server-delete crash recovery completed"
    Assert-True -Condition $removeResult.remote_registration_already_absent `
        -Message "post-server-delete crash recovery reported remote reconciliation"
    Assert-True -Condition (-not $script:deletedAgentIds.Contains(1050)) `
        -Message "post-server-delete recovery did not repeat external deletion"
    Assert-True -Condition (-not (Test-Path (Join-Path $plan.runner_root ".runner"))) `
        -Message "post-server-delete recovery cleared local identity"
    Assert-True -Condition (-not (Test-Path (Get-ConfigurationAttemptPath -Plan $plan))) `
        -Message "post-server-delete recovery completed its marker"

    # Late install failures execute the real rollback route. Label cleanup and
    # service start failures remove only the attempt-owned registration, and the
    # same installation root can then be retried to a healthy state.
    Reset-LifecycleBoundaryMock
    $script:nextConfigurationAgentId = 1100
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "full-install-label-retry")
    Initialize-TestRoot -Plan $plan
    [IO.File]::WriteAllText(
        (Join-Path $plan.runner_root ".env"),
        "CUSTOM_BUILD_SETTING=preserve-me`nagent_toolsdirectory=stale-cache`n"
    )
    $script:labelUpdateShouldFail = $true
    Assert-ThrowsLike -Operation { Install-Runner -Plan $plan } `
        -Pattern "*remote label replacement failure*"
    Assert-True -Condition ($script:deletedAgentIds.Contains(1100)) `
        -Message "label-cleanup rollback deleted only its immutable AgentId"
    Assert-True -Condition (-not (Test-Path (Get-ConfigurationAttemptPath -Plan $plan))) `
        -Message "successful label-cleanup rollback completed its marker"
    Assert-True -Condition (-not (Test-Path (Join-Path $plan.runner_root ".runner"))) `
        -Message "successful label-cleanup rollback removed local identity"
    $environmentLines = @(Get-Content -LiteralPath (Join-Path $plan.runner_root ".env"))
    Assert-True -Condition ($environmentLines -contains "CUSTOM_BUILD_SETTING=preserve-me") `
        -Message "configuration rollback preserved unrelated service environment"
    Assert-True -Condition (
        @($environmentLines | Where-Object {
            $_.StartsWith("AGENT_TOOLSDIRECTORY=", [StringComparison]::OrdinalIgnoreCase)
        }).Count -eq 1
    ) -Message "configuration recovery kept exactly one tool-owned cache setting"
    Assert-True -Condition (
        $environmentLines -contains "AGENT_TOOLSDIRECTORY=$($plan.tool_cache)"
    ) -Message "configuration recovery replaced the stale tool-owned cache setting"
    $script:labelUpdateShouldFail = $false
    $installResult = Install-Runner -Plan $plan
    Assert-True -Condition ($installResult.identity.agent_id -eq 1101) `
        -Message "label-cleanup failure retried to a new healthy immutable identity"
    Assert-True -Condition (
        @(Get-Content -LiteralPath (Join-Path $plan.runner_root ".env")) -contains
            "CUSTOM_BUILD_SETTING=preserve-me"
    ) -Message "successful retry retained unrelated service environment"

    Reset-LifecycleBoundaryMock
    $script:nextConfigurationAgentId = 1200
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "full-install-service-retry")
    Initialize-TestRoot -Plan $plan
    $script:serviceStartShouldFail = $true
    Assert-ThrowsLike -Operation { Install-Runner -Plan $plan } `
        -Pattern "*service start failure*"
    Assert-True -Condition ($script:deletedAgentIds.Contains(1200)) `
        -Message "service-start rollback deleted only its immutable AgentId"
    Assert-True -Condition (-not (Test-Path (Join-Path $plan.runner_root ".runner"))) `
        -Message "service-start rollback removed local identity"
    $script:serviceStartShouldFail = $false
    $installResult = Install-Runner -Plan $plan
    Assert-True -Condition ($installResult.identity.agent_id -eq 1201) `
        -Message "service-start failure retried to a healthy running service"

    # If final marker deletion itself fails, rollback may also be unable to
    # complete that marker. The marker survives, while owned service/remote/local
    # configuration is removed; the next Install completes recovery first.
    Reset-LifecycleBoundaryMock
    $script:nextConfigurationAgentId = 1300
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "full-install-marker-retry")
    Initialize-TestRoot -Plan $plan
    $script:attemptCompletionShouldFail = $true
    Assert-ThrowsLike -Operation { Install-Runner -Plan $plan } `
        -Pattern "*exact rollback also failed*owned attempt marker was preserved*"
    Assert-True -Condition (Test-Path (Get-ConfigurationAttemptPath -Plan $plan)) `
        -Message "failed final marker deletion preserved recovery evidence"
    Assert-True -Condition (-not (Test-Path (Join-Path $plan.runner_root ".runner"))) `
        -Message "failed final marker deletion still removed local registration"
    Assert-True -Condition ($script:remoteInventory.Count -eq 0) `
        -Message "failed final marker deletion still removed owned remote identity"
    $script:attemptCompletionShouldFail = $false
    $installResult = Install-Runner -Plan $plan
    Assert-True -Condition ($installResult.identity.agent_id -eq 1301) `
        -Message "preserved final marker enabled a safe clean install retry"

    # Storage paths are validated by canonical target. On Windows these are
    # real junctions; Linux CI exercises the same contract with symlinks.
    $storageRoot = Join-Path $testRoot "work-junction-escape/runner"
    $outsideWork = Join-Path $testRoot "work-junction-escape/outside"
    New-Item -ItemType Directory -Path $storageRoot, $outsideWork -Force | Out-Null
    New-TestDirectoryLink -Path (Join-Path $storageRoot "_work") -Target $outsideWork
    Assert-ThrowsLike -Operation {
        Assert-IsolatedRunnerPath `
            -ResolvedRunnerRoot $storageRoot `
            -ResolvedWorkRoot (Join-Path $storageRoot "_work") `
            -ResolvedToolCache (Join-Path $storageRoot "_tool")
    } -Pattern "*WorkDirectory must remain within RunnerRoot*"

    $storageRoot = Join-Path $testRoot "tool-junction-escape/runner"
    $outsideTool = Join-Path $testRoot "tool-junction-escape/outside"
    New-Item -ItemType Directory -Path $storageRoot, $outsideTool -Force | Out-Null
    New-TestDirectoryLink -Path (Join-Path $storageRoot "_tool") -Target $outsideTool
    Assert-ThrowsLike -Operation {
        Assert-IsolatedRunnerPath `
            -ResolvedRunnerRoot $storageRoot `
            -ResolvedWorkRoot (Join-Path $storageRoot "_work") `
            -ResolvedToolCache (Join-Path $storageRoot "_tool")
    } -Pattern "*ToolCacheDirectory must remain within RunnerRoot*"

    $storageRoot = Join-Path $testRoot "storage-junction-overlap/runner"
    $workRoot = Join-Path $storageRoot "_work"
    New-Item -ItemType Directory -Path $storageRoot, $workRoot -Force | Out-Null
    New-TestDirectoryLink -Path (Join-Path $storageRoot "_tool") -Target $workRoot
    Assert-ThrowsLike -Operation {
        Assert-IsolatedRunnerPath `
            -ResolvedRunnerRoot $storageRoot `
            -ResolvedWorkRoot $workRoot `
            -ResolvedToolCache (Join-Path $storageRoot "_tool")
    } -Pattern "*must remain separate after canonical path resolution*"

    # A workflow-time Doctor binds its credential-free local audit to the exact
    # active GitHub Actions job rather than trusting arbitrary process context.
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "current-runner-job")
    $env:GITHUB_ACTIONS = "true"
    $env:GITHUB_REPOSITORY = $plan.repository
    $env:RUNNER_NAME = $plan.runner_name
    $env:RUNNER_OS = "Windows"
    $env:RUNNER_ARCH = "X64"
    $jobIdentity = [pscustomobject]@{ service_name = Get-ExpectedServiceName -Plan $plan }
    $jobService = [pscustomobject]@{ Name = $jobIdentity.service_name; Status = "Running" }
    $jobEvidence = Get-CurrentRunnerJobEvidence `
        -Plan $plan `
        -Identity $jobIdentity `
        -Service $jobService
    Assert-True -Condition ($jobEvidence -like "verified current GitHub Actions service job*") `
        -Message "current-job audit accepted the exact workflow identity"
    $env:RUNNER_NAME = "foreign-runner"
    Assert-ThrowsLike -Operation {
        Get-CurrentRunnerJobEvidence `
            -Plan $plan `
            -Identity $jobIdentity `
            -Service $jobService
    } `
        -Pattern "*RUNNER_NAME*build-host-factory-game-win*foreign-runner*"
    foreach ($name in @(
        "GITHUB_ACTIONS", "GITHUB_REPOSITORY", "RUNNER_NAME", "RUNNER_OS", "RUNNER_ARCH"
    )) {
        Remove-Item -LiteralPath "Env:$name" -ErrorAction SilentlyContinue
    }

    # Interactive administrator discovery is diagnostic only. Even an entirely
    # green capability set (including a user-only tool) cannot attest that the
    # runner service account can execute it; only a bound service job can.
    $interactiveCapabilities = @(
        [pscustomobject]@{
            id = "user_only_tool"
            status = "available"
            detail = "C:\\Users\\Administrator\\bin\\tool.exe"
        },
        [pscustomobject]@{
            id = "github_actions_runner"
            status = "available"
            detail = "exact service lineage is bound"
        }
    )
    $interactiveReadiness = Get-RunnerReadinessAttestation `
        -Capabilities $interactiveCapabilities `
        -RequiredCapabilities @("user_only_tool")
    Assert-True -Condition (-not $interactiveReadiness.automated_ready) `
        -Message "interactive-only tool evidence could not attest service readiness"
    Assert-True -Condition ($interactiveReadiness.scope -ceq "interactive_diagnostics_only") `
        -Message "interactive Doctor reported its non-attesting scope"
    $serviceReadiness = Get-RunnerReadinessAttestation `
        -Capabilities $interactiveCapabilities `
        -RequiredCapabilities @("user_only_tool") `
        -CurrentRunnerJob
    Assert-True -Condition $serviceReadiness.automated_ready `
        -Message "current service job can attest an all-green capability set"
    $unboundReadiness = Get-RunnerReadinessAttestation `
        -Capabilities @(
            [pscustomobject]@{ id = "git"; status = "available"; detail = "git" },
            [pscustomobject]@{
                id = "github_actions_runner"
                status = "missing"
                detail = "current job lineage did not match"
            }
        ) `
        -RequiredCapabilities @("git") `
        -CurrentRunnerJob
    Assert-True -Condition (-not $unboundReadiness.automated_ready) `
        -Message "current job never attests ready without exact service lineage"
    Assert-True -Condition ("github_actions_runner" -in $unboundReadiness.missing) `
        -Message "failed mandatory service lineage is reported even when not configured"

    # Service identity is part of immutable ownership. A drift to LocalSystem
    # must be rejected before any start, restart, readiness, or removal action.
    Reset-LifecycleBoundaryMock
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "service-account-drift")
    Initialize-TestRoot -Plan $plan -AgentId 1400 -Service
    Set-OwnedServiceMock -Plan $plan -Status "Stopped"
    $script:mockServiceAccountSid = "S-1-5-18"
    Assert-ThrowsLike -Operation {
        Start-ExactRunnerService `
            -Plan $plan `
            -Identity (Get-RunnerIdentity -Plan $plan)
    } -Pattern "*does not match required non-administrator service account SID*"
    Assert-True -Condition ($script:mockService.Status -ceq "Stopped") `
        -Message "service-account drift was rejected before service start"

    # Proprietary SDK input may not live in any job-controlled or cached tree.
    $plan = New-TestPlan -RunnerRoot (Join-Path $testRoot "sdk-isolation/runner")
    $plan.repository_root = Join-Path $testRoot "sdk-isolation/repository"
    foreach ($prohibited in @(
        (Join-Path $plan.repository_root "sdk"),
        (Join-Path $plan.runner_root "sdk"),
        (Join-Path $plan.work_root "sdk"),
        (Join-Path $plan.tool_cache "sdk")
    )) {
        Assert-ThrowsLike -Operation {
            Assert-SteamworksSdkIsolation -Plan $plan -SdkRoot $prohibited
        } -Pattern "*STEAMWORKS_SDK_ROOT must be outside*"
    }
    Assert-ThrowsLike -Operation {
        Assert-SteamworksSdkIsolation `
            -Plan $plan `
            -SdkRoot (Join-Path $testRoot "sdk-isolation")
    } -Pattern "*STEAMWORKS_SDK_ROOT must be outside*"
    Assert-SteamworksSdkIsolation `
        -Plan $plan `
        -SdkRoot (Join-Path $testRoot "external-steamworks-sdk")
    Assert-True -Condition $true -Message "external Steamworks SDK root was accepted"

    $junctionTarget = Join-Path $plan.work_root "junction-target-sdk"
    $junctionAlias = Join-Path $testRoot "external-sdk-alias"
    New-Item -ItemType Directory -Path $junctionTarget -Force | Out-Null
    if ($IsWindows) {
        New-Item -ItemType Junction -Path $junctionAlias -Target $junctionTarget | Out-Null
    } else {
        New-Item -ItemType SymbolicLink -Path $junctionAlias -Target $junctionTarget | Out-Null
    }
    Assert-ThrowsLike -Operation {
        Assert-SteamworksSdkIsolation -Plan $plan -SdkRoot $junctionAlias
    } -Pattern "*STEAMWORKS_SDK_ROOT must be outside*"

    [ordered]@{
        assertions = $script:assertionCount
        deleted_agent_ids = @($script:deletedAgentIds)
        result = "passed"
    } | ConvertTo-Json -Depth 4
} finally {
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item Env:RUNNER_TOOLS_TEST_MODE -ErrorAction SilentlyContinue
}
