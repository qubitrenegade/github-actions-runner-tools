[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = "Medium")]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute(
    "PSReviewUnusedParameter",
    "",
    Justification = "CLI parameters are consumed by Resolve-RunnerPlan through script scope."
)]
param(
    [Parameter(Position = 0)]
    [ValidateSet("Plan", "Inspect", "Install", "Status", "Doctor", "Restart", "Remove")]
    [string]$Action = "Plan",

    [string]$Owner,
    [string]$Repository,
    [string]$RepositoryRoot,
    [string]$RunnerName,
    [string]$RunnerRoot,
    [string]$WorkDirectory = "_work",
    [string]$ToolCacheDirectory,
    [string]$CustomLabelsCsv,
    [ValidateSet("Default")][string]$RunnerGroup = "Default",
    [string]$RequiredCapabilitiesCsv,
    [switch]$CurrentRunnerJob,

    # Test seam for deterministic plan output. Normal callers omit this.
    [string]$ComputerName = $env:COMPUTERNAME
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$artifactPath = Join-Path $PSScriptRoot "artifacts/runner-artifact.json"
$artifact = Get-Content -LiteralPath $artifactPath -Raw | ConvertFrom-Json
$networkServiceSid = "S-1-5-20" # NT AUTHORITY\NETWORK SERVICE
$administratorsSid = "S-1-5-32-544"
$localSystemSid = "S-1-5-18"

function Assert-RepositorySegment {
    param(
        [Parameter(Mandatory = $true)][string]$Value,
        [Parameter(Mandatory = $true)][string]$Field
    )

    if ($Value -notmatch '^[A-Za-z0-9_.-]+$' -or $Value -in @('.', '..')) {
        throw "Invalid ${Field}: '$Value'."
    }
}

function Get-GitHubRepositoryFromUrl {
    param([Parameter(Mandatory = $true)][string]$Url)

    $trimmed = $Url.Trim().TrimEnd('/')
    $path = $null
    if ($trimmed -match '^git@github\.com:(?<path>.+)$') {
        $path = $Matches.path
    } elseif ($trimmed -match '^ssh://git@github\.com/(?<path>.+)$') {
        $path = $Matches.path
    } elseif ($trimmed -match '^https://github\.com/(?<path>.+)$') {
        $path = $Matches.path
    } else {
        throw "Origin is not an unambiguous github.com repository URL: '$Url'."
    }

    if ($path.EndsWith('.git', [StringComparison]::OrdinalIgnoreCase)) {
        $path = $path.Substring(0, $path.Length - 4)
    }
    $parts = $path.Split('/')
    if ($parts.Count -ne 2) {
        throw "Origin does not identify exactly one owner/repository pair: '$Url'."
    }
    Assert-RepositorySegment -Value $parts[0] -Field "owner"
    Assert-RepositorySegment -Value $parts[1] -Field "repository"
    return [ordered]@{ owner = $parts[0]; repository = $parts[1] }
}

function Get-OriginRepository {
    param([Parameter(Mandatory = $true)][string]$Root)

    $git = Get-ApplicationPath -Names @("git.exe", "git")
    if (-not $git) {
        return $null
    }

    $originLines = @(& $git -C $Root remote get-url --all origin 2>$null)
    if ($LASTEXITCODE -ne 0 -or $originLines.Count -ne 1) {
        return $null
    }
    return Get-GitHubRepositoryFromUrl -Url ([string]$originLines[0])
}

function Join-RunnerPath {
    param(
        [Parameter(Mandatory = $true)][string]$Root,
        [Parameter(Mandatory = $true)][string]$Child
    )

    if ($Root -match '^[A-Za-z]:\\') {
        return "{0}\{1}" -f $Root.TrimEnd('\'), $Child
    }
    return Join-Path $Root $Child
}

function Assert-WindowsPathSegment {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$Value,
        [Parameter(Mandatory = $true)][string]$Field
    )

    $invalidCharacters = [Collections.Generic.HashSet[char]]::new()
    foreach ($character in '<>:"/\|?*'.ToCharArray()) {
        $null = $invalidCharacters.Add($character)
    }
    $invalid = (
        [string]::IsNullOrEmpty($Value) -or
        $Value -in @(".", "..") -or
        $Value.EndsWith(".", [StringComparison]::Ordinal) -or
        $Value.EndsWith(" ", [StringComparison]::Ordinal) -or
        $Value.Length -gt 255
    )
    foreach ($character in $Value.ToCharArray()) {
        if ([int]$character -lt 32 -or $invalidCharacters.Contains($character)) {
            $invalid = $true
        }
    }
    $deviceStem = $Value.Split('.')[0]
    if ($deviceStem -match '^(?i:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³])$') {
        $invalid = $true
    }
    if ($invalid) {
        throw "Windows $Field contains an invalid or aliased path segment: '$Value'."
    }
}

function Assert-WindowsAbsolutePathSyntax {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Field
    )

    if ($Path -notmatch '^[A-Za-z]:\\' -or $Path.Contains('/')) {
        throw "Windows $Field must be a canonical absolute local-drive path."
    }
    $segments = @($Path.Substring(3).Split('\'))
    if ($segments.Count -eq 0) {
        throw "Windows $Field must contain at least one directory segment."
    }
    foreach ($segment in $segments) {
        Assert-WindowsPathSegment -Value $segment -Field $Field
    }
}

function Assert-IsolatedRunnerPath {
    param(
        [Parameter(Mandatory = $true)][string]$ResolvedRunnerRoot,
        [Parameter(Mandatory = $true)][string]$ResolvedWorkRoot,
        [Parameter(Mandatory = $true)][string]$ResolvedToolCache
    )

    $windowsRoot = $ResolvedRunnerRoot -match '^[A-Za-z]:\\'
    $windowsCache = $ResolvedToolCache -match '^[A-Za-z]:\\'
    if ($windowsRoot -ne $windowsCache) {
        throw "RunnerRoot and ToolCacheDirectory must use the same absolute path form."
    }
    if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and -not $windowsRoot) {
        throw "RunnerRoot and ToolCacheDirectory must be absolute local Windows drive paths."
    }

    if ($windowsRoot) {
        Assert-WindowsAbsolutePathSyntax `
            -Path $ResolvedRunnerRoot `
            -Field "RunnerRoot"
        Assert-WindowsAbsolutePathSyntax `
            -Path $ResolvedWorkRoot `
            -Field "WorkDirectory"
        Assert-WindowsAbsolutePathSyntax `
            -Path $ResolvedToolCache `
            -Field "ToolCacheDirectory"
        $root = $ResolvedRunnerRoot.TrimEnd('\')
        $work = $ResolvedWorkRoot.TrimEnd('\')
        $cache = $ResolvedToolCache.TrimEnd('\')
        if (@($root.Split('\', [StringSplitOptions]::RemoveEmptyEntries)).Count -lt 3) {
            throw "RunnerRoot must be nested beneath a dedicated administrative parent."
        }
        if ($root.Split('\') -contains '..' -or $work.Split('\') -contains '..' -or
            $cache.Split('\') -contains '..') {
            throw "Runner paths must not contain '..' segments."
        }
        if (-not $cache.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) {
            throw "ToolCacheDirectory must be a child of RunnerRoot."
        }
        if ($work.Equals($cache, [StringComparison]::OrdinalIgnoreCase) -or
            $work.StartsWith($cache + '\', [StringComparison]::OrdinalIgnoreCase) -or
            $cache.StartsWith($work + '\', [StringComparison]::OrdinalIgnoreCase)) {
            throw "WorkDirectory and ToolCacheDirectory must be separate, non-nested trees."
        }
        $reservedScopes = @("bin", "externals", "_diag")
        foreach ($candidate in @($work, $cache)) {
            $relative = $candidate.Substring($root.Length).TrimStart('\')
            $scope = @($relative.Split('\', [StringSplitOptions]::RemoveEmptyEntries))[0]
            if ($scope -in $reservedScopes) {
                throw "Runner writable paths must not overlap reserved distribution scope '$scope'."
            }
        }
    } else {
        $root = [IO.Path]::GetFullPath($ResolvedRunnerRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
        $work = [IO.Path]::GetFullPath($ResolvedWorkRoot).TrimEnd([IO.Path]::DirectorySeparatorChar)
        $cache = [IO.Path]::GetFullPath($ResolvedToolCache).TrimEnd([IO.Path]::DirectorySeparatorChar)
        if (-not $cache.StartsWith($root + [IO.Path]::DirectorySeparatorChar, [StringComparison]::Ordinal)) {
            throw "ToolCacheDirectory must be a child of RunnerRoot."
        }
        if ($work.Equals($cache, [StringComparison]::Ordinal) -or
            $work.StartsWith($cache + [IO.Path]::DirectorySeparatorChar, [StringComparison]::Ordinal) -or
            $cache.StartsWith($work + [IO.Path]::DirectorySeparatorChar, [StringComparison]::Ordinal)) {
            throw "WorkDirectory and ToolCacheDirectory must be separate, non-nested trees."
        }
        $reservedScopes = @("bin", "externals", "_diag")
        foreach ($candidate in @($work, $cache)) {
            $relative = [IO.Path]::GetRelativePath($root, $candidate)
            $scope = @($relative.Split(
                [IO.Path]::DirectorySeparatorChar,
                [StringSplitOptions]::RemoveEmptyEntries
            ))[0]
            if ($scope -in $reservedScopes) {
                throw "Runner writable paths must not overlap reserved distribution scope '$scope'."
            }
        }
    }

    # Cross-platform planning accepts Windows-form paths on non-Windows hosts,
    # where .NET cannot resolve Windows reparse points. Every native path and
    # every Windows-form path on Windows also receives canonical filesystem
    # validation so junction/symlink aliases cannot escape or overlap.
    if (-not $windowsRoot -or [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
        $canonicalRoot = Resolve-RunnerCanonicalPath -Path $ResolvedRunnerRoot
        $canonicalWork = Resolve-RunnerCanonicalPath -Path $ResolvedWorkRoot
        $canonicalCache = Resolve-RunnerCanonicalPath -Path $ResolvedToolCache
        if (-not (Test-PathWithinRoot -Path $canonicalWork -Root $canonicalRoot)) {
            throw "WorkDirectory must remain within RunnerRoot after canonical path resolution."
        }
        if (-not (Test-PathWithinRoot -Path $canonicalCache -Root $canonicalRoot)) {
            throw "ToolCacheDirectory must remain within RunnerRoot after canonical path resolution."
        }
        if ((Test-PathWithinRoot -Path $canonicalWork -Root $canonicalCache) -or
            (Test-PathWithinRoot -Path $canonicalCache -Root $canonicalWork)) {
            throw "WorkDirectory and ToolCacheDirectory must remain separate after canonical path resolution."
        }
    }
}

function Get-BoundedRunnerName {
    param([Parameter(Mandatory = $true)][string]$Value)

    if ($Value.Length -le 64) {
        return $Value
    }
    $bytes = [Text.Encoding]::UTF8.GetBytes($Value)
    $digest = [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData($bytes)
    ).ToLowerInvariant().Substring(0, 12)
    $prefix = $Value.Substring(0, 51).TrimEnd('-')
    return "$prefix-$digest"
}

function Get-ServiceSidFromName {
    param([Parameter(Mandatory = $true)][string]$ServiceName)

    # Windows derives NT SERVICE\<name> identities from SHA-1 over the
    # upper-cased UTF-16LE service name, split into five little-endian words.
    $bytes = [Text.Encoding]::Unicode.GetBytes($ServiceName.ToUpperInvariant())
    $digest = [Security.Cryptography.SHA1]::HashData($bytes)
    $parts = for ($offset = 0; $offset -lt 20; $offset += 4) {
        if ([BitConverter]::IsLittleEndian) {
            [BitConverter]::ToUInt32($digest, $offset)
        } else {
            $word = @($digest[$offset..($offset + 3)])
            [Array]::Reverse($word)
            [BitConverter]::ToUInt32([byte[]]$word, 0)
        }
    }
    return "S-1-5-80-$($parts -join '-')"
}

function Resolve-RunnerPlan {
    $resolvedRepositoryRoot = $RepositoryRoot
    if (-not $resolvedRepositoryRoot) {
        $resolvedRepositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
    } else {
        $resolvedRepositoryRoot = [IO.Path]::GetFullPath($resolvedRepositoryRoot)
    }

    $hasOwner = -not [string]::IsNullOrWhiteSpace($Owner)
    $hasRepository = -not [string]::IsNullOrWhiteSpace($Repository)
    if ($hasOwner -xor $hasRepository) {
        throw "Owner and Repository must be supplied together."
    }

    $detected = Get-OriginRepository -Root $resolvedRepositoryRoot
    $source = "origin"
    if ($hasOwner) {
        Assert-RepositorySegment -Value $Owner -Field "owner"
        Assert-RepositorySegment -Value $Repository -Field "repository"
        if ($detected -and
            (($detected.owner -ine $Owner) -or
             ($detected.repository -ine $Repository))) {
            throw ("Explicit repository {0}/{1} does not match origin {2}/{3}." -f
                $Owner, $Repository, $detected.owner, $detected.repository)
        }
        $resolvedOwner = $Owner
        $resolvedRepository = $Repository
        $source = "explicit"
    } elseif ($detected) {
        $resolvedOwner = $detected.owner
        $resolvedRepository = $detected.repository
    } else {
        throw "Cannot resolve a GitHub repository. Supply Owner and Repository or configure one github.com origin."
    }

    $repoLabel = $resolvedRepository.ToLowerInvariant()
    $resolvedComputerName = $ComputerName
    if ([string]::IsNullOrWhiteSpace($resolvedComputerName)) {
        $resolvedComputerName = [Environment]::MachineName
    }
    $resolvedComputerName = $resolvedComputerName.ToLowerInvariant() -replace '[^a-z0-9_.-]', '-'
    $resolvedComputerName = $resolvedComputerName.Trim('-')
    if (-not $resolvedComputerName) {
        throw "ComputerName does not contain a usable runner-name segment."
    }

    $resolvedRunnerName = $RunnerName
    if (-not $resolvedRunnerName) {
        if ($Action -ne "Plan") {
            throw "RunnerName is required for lifecycle actions; use the profile's stable project.host_id-derived name."
        }
        $resolvedRunnerName = Get-BoundedRunnerName `
            -Value "${resolvedComputerName}-${repoLabel}-win"
    }
    if ($resolvedRunnerName -notmatch '^[A-Za-z0-9_.-]{1,64}$') {
        throw "RunnerName must contain 1-64 ASCII letters, digits, dots, underscores, or hyphens."
    }
    $expectedServiceName = "actions.runner.${resolvedOwner}-${resolvedRepository}.${resolvedRunnerName}"
    if ($expectedServiceName.Length -gt 256) {
        throw "Resolved Windows service name exceeds 256 characters. Supply a shorter RunnerName."
    }
    Assert-WindowsPathSegment -Value $WorkDirectory -Field "WorkDirectory"

    $resolvedRunnerRoot = $RunnerRoot
    if (-not $resolvedRunnerRoot) {
        $resolvedRunnerRoot = "C:\actions-runners\${repoLabel}"
    }
    $resolvedToolCache = $ToolCacheDirectory
    if (-not $resolvedToolCache) {
        $resolvedToolCache = Join-RunnerPath -Root $resolvedRunnerRoot -Child "_tool"
    }
    $resolvedWorkRoot = Join-RunnerPath -Root $resolvedRunnerRoot -Child $WorkDirectory
    Assert-IsolatedRunnerPath `
        -ResolvedRunnerRoot $resolvedRunnerRoot `
        -ResolvedWorkRoot $resolvedWorkRoot `
        -ResolvedToolCache $resolvedToolCache

    $resolvedCustomLabels = @()
    if (-not [string]::IsNullOrWhiteSpace($CustomLabelsCsv)) {
        $resolvedCustomLabels = @($CustomLabelsCsv.Split(','))
    }
    if ($resolvedCustomLabels.Count -eq 0) {
        $resolvedCustomLabels = @($repoLabel)
    }
    $reservedLabels = @("self-hosted", "Windows", "X64", "ARM64")
    $seenLabels = [Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )
    foreach ($label in $resolvedCustomLabels) {
        if ($label -notmatch '^[A-Za-z0-9_.-]{1,64}$') {
            throw "CustomLabels contains an unsafe label: '$label'."
        }
        if ($reservedLabels -contains $label) {
            throw "CustomLabels must not repeat GitHub system label '$label'."
        }
        if ($label.StartsWith("runner-tools-", [StringComparison]::OrdinalIgnoreCase)) {
            throw "CustomLabels must not use the reserved runner-tools namespace."
        }
        if (-not $seenLabels.Add($label)) {
            throw "CustomLabels contains a duplicate label: '$label'."
        }
    }
    $ownershipBytes = [Text.Encoding]::UTF8.GetBytes(
        "${resolvedOwner}/${resolvedRepository}`0${resolvedRunnerName}`0windows".ToLowerInvariant()
    )
    $ownershipDigest = [Convert]::ToHexString(
        [Security.Cryptography.SHA256]::HashData($ownershipBytes)
    ).ToLowerInvariant()
    $ownershipLabel = "runner-tools-$($ownershipDigest.Substring(0, 16))"

    $resolvedCapabilities = @()
    if (-not [string]::IsNullOrWhiteSpace($RequiredCapabilitiesCsv)) {
        $resolvedCapabilities = @($RequiredCapabilitiesCsv.Split(','))
    }
    if ($resolvedCapabilities.Count -eq 0) {
        $resolvedCapabilities = @("git", "powershell_7", "github_actions_runner")
    }
    $seenCapabilities = [Collections.Generic.HashSet[string]]::new(
        [StringComparer]::Ordinal
    )
    foreach ($capability in $resolvedCapabilities) {
        if ($capability -notmatch '^[a-z][a-z0-9_]*$') {
            throw "RequiredCapabilities contains an unsafe ID: '$capability'."
        }
        if (-not $seenCapabilities.Add($capability)) {
            throw "RequiredCapabilities contains a duplicate ID: '$capability'."
        }
    }

    return [ordered]@{
        schema_version = 1
        repository = "${resolvedOwner}/${resolvedRepository}"
        repository_source = $source
        repository_root = $resolvedRepositoryRoot
        runner_name = $resolvedRunnerName
        service_name = $expectedServiceName
        service_sid = Get-ServiceSidFromName -ServiceName $expectedServiceName
        labels = @("self-hosted", "Windows", "X64") + @($resolvedCustomLabels) + @($ownershipLabel)
        ownership_label = $ownershipLabel
        runner_group = $RunnerGroup
        required_capabilities = @($resolvedCapabilities)
        runner_root = $resolvedRunnerRoot
        work_directory = $WorkDirectory
        work_root = $resolvedWorkRoot
        tool_cache = $resolvedToolCache
        service_mode = $true
        runner_artifact = [ordered]@{
            version = [string]$artifact.version
            asset = [string]$artifact.asset
            url = [string]$artifact.url
            size_bytes = [int64]$artifact.size_bytes
            sha256 = [string]$artifact.sha256
            listener = [ordered]@{
                path = [string]$artifact.listener.path
                size_bytes = [int64]$artifact.listener.size_bytes
                sha256 = [string]$artifact.listener.sha256
            }
            worker = [ordered]@{
                path = [string]$artifact.worker.path
                size_bytes = [int64]$artifact.worker.size_bytes
                sha256 = [string]$artifact.worker.sha256
            }
            service = [ordered]@{
                path = [string]$artifact.service.path
                size_bytes = [int64]$artifact.service.size_bytes
                sha256 = [string]$artifact.service.sha256
            }
        }
    }
}

function Get-PlanOwnerRepository {
    param([Parameter(Mandatory = $true)]$Plan)
    $parts = $Plan.repository.Split('/')
    return [ordered]@{ owner = $parts[0]; repository = $parts[1] }
}

function Get-ExpectedServiceName {
    param([Parameter(Mandatory = $true)]$Plan)

    $pair = Get-PlanOwnerRepository -Plan $Plan
    $derived = "actions.runner.$($pair.owner)-$($pair.repository).$($Plan.runner_name)"
    if ($Plan.Contains("service_name") -and
        -not ([string]$Plan.service_name).Equals(
            $derived,
            [StringComparison]::OrdinalIgnoreCase
        )) {
        throw "Planned Windows service name does not match the repository runner identity."
    }
    return $derived
}

function Get-RunnerServiceImagePath {
    param([Parameter(Mandatory = $true)][string]$ServiceName)

    $serviceKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    $record = Get-ItemProperty -LiteralPath $serviceKey -Name ImagePath -ErrorAction Stop
    return [string]$record.ImagePath
}

function Get-RunnerServiceAccountSid {
    param([Parameter(Mandatory = $true)][string]$ServiceName)

    $serviceKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    $record = Get-ItemProperty -LiteralPath $serviceKey -Name ObjectName -ErrorAction Stop
    $account = [string]$record.ObjectName
    try {
        $identity = [Security.Principal.NTAccount]::new($account)
        return $identity.Translate([Security.Principal.SecurityIdentifier]).Value
    } catch {
        throw "Windows service '$ServiceName' has unresolvable account '$account'."
    }
}

function Get-RunnerServiceSidType {
    param([Parameter(Mandatory = $true)][string]$ServiceName)

    $serviceKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    $record = Get-ItemProperty -LiteralPath $serviceKey -ErrorAction Stop
    $property = $record.PSObject.Properties["ServiceSidType"]
    if ($null -eq $property) {
        return 0
    }
    return [int]$property.Value
}

function Set-RunnerServiceSidType {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The owning Install/recovery action gates this exact service hardening step."
    )]
    param([Parameter(Mandatory = $true)][string]$ServiceName)

    $sc = Get-ApplicationPath -Names @("sc.exe", "sc")
    if (-not $sc) {
        throw "Windows service control utility is required to enable the per-service SID."
    }
    $output = @(& $sc sidtype $ServiceName unrestricted 2>&1)
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to enable the unique service SID for '$ServiceName': $($output -join ' ')"
    }
    if ((Get-RunnerServiceSidType -ServiceName $ServiceName) -ne 1) {
        throw "Windows service '$ServiceName' did not retain SERVICE_SID_TYPE_UNRESTRICTED."
    }
}

function Get-RunnerServiceConfiguration {
    param([Parameter(Mandatory = $true)][string]$ServiceName)

    $serviceKey = "HKLM:\SYSTEM\CurrentControlSet\Services\$ServiceName"
    $start = Get-ItemPropertyValue `
        -LiteralPath $serviceKey `
        -Name Start `
        -ErrorAction Stop
    $delayed = Get-ItemPropertyValue `
        -LiteralPath $serviceKey `
        -Name DelayedAutoStart `
        -ErrorAction SilentlyContinue
    $failureFlag = Get-ItemPropertyValue `
        -LiteralPath $serviceKey `
        -Name FailureActionsOnNonCrashFailures `
        -ErrorAction SilentlyContinue
    $failureValue = Get-ItemPropertyValue `
        -LiteralPath $serviceKey `
        -Name FailureActions `
        -ErrorAction SilentlyContinue
    $failureBytes = if ($null -eq $failureValue) {
        [byte[]]@()
    } else {
        [byte[]]$failureValue
    }

    $resetPeriod = $null
    $rebootMessageOffset = $null
    $commandOffset = $null
    $actions = @()
    if ($failureBytes.Length -ge 20) {
        $resetPeriod = [BitConverter]::ToUInt32($failureBytes, 0)
        $rebootMessageOffset = [BitConverter]::ToUInt32($failureBytes, 4)
        $commandOffset = [BitConverter]::ToUInt32($failureBytes, 8)
        $actionCount = [BitConverter]::ToUInt32($failureBytes, 12)
        $actionsOffset = [BitConverter]::ToUInt32($failureBytes, 16)
        if ($actionsOffset -ge 20 -and
            $actionCount -le 32 -and
            $actionsOffset + ($actionCount * 8) -le $failureBytes.Length) {
            $actions = @(
                for ($index = 0; $index -lt $actionCount; $index += 1) {
                    $offset = [int]$actionsOffset + ($index * 8)
                    [ordered]@{
                        type = [BitConverter]::ToUInt32($failureBytes, $offset)
                        delay_ms = [BitConverter]::ToUInt32($failureBytes, $offset + 4)
                    }
                }
            )
        }
    }
    $desiredActions = @(
        [ordered]@{ type = 1; delay_ms = 0 },
        [ordered]@{ type = 1; delay_ms = 60000 },
        [ordered]@{ type = 1; delay_ms = 60000 }
    )
    $actionsDesired = $actions.Count -eq $desiredActions.Count
    if ($actionsDesired) {
        for ($index = 0; $index -lt $desiredActions.Count; $index += 1) {
            if ([uint32]$actions[$index].type -ne [uint32]$desiredActions[$index].type -or
                [uint32]$actions[$index].delay_ms -ne
                    [uint32]$desiredActions[$index].delay_ms) {
                $actionsDesired = $false
                break
            }
        }
    }
    $desired = (
        [int]$start -eq 2 -and
        [int]$delayed -eq 1 -and
        [int]$failureFlag -eq 1 -and
        $resetPeriod -eq 0 -and
        $rebootMessageOffset -eq 0 -and
        $commandOffset -eq 0 -and
        $actionsDesired
    )
    return [ordered]@{
        desired = [bool]$desired
        start = [int]$start
        delayed_auto_start = [int]$delayed
        failure_actions_on_non_crash = [int]$failureFlag
        failure_reset_seconds = $resetPeriod
        failure_actions = @($actions)
    }
}

function Set-RunnerServiceConfiguration {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The owning Install action gates exact service configuration repair."
    )]
    param([Parameter(Mandatory = $true)][string]$ServiceName)

    $sc = Get-ApplicationPath -Names @("sc.exe", "sc")
    if (-not $sc) {
        throw "Windows service control utility is required to configure the runner service."
    }
    $configurations = @(
        ,@("failure", $ServiceName, "reset=", "0", "actions=", "restart/0/restart/60000/restart/60000")
        ,@("failureflag", $ServiceName, "1")
        ,@("config", $ServiceName, "start=", "delayed-auto")
    )
    foreach ($configuration in $configurations) {
        $output = @(& $sc @configuration 2>&1)
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to configure runner service '$ServiceName': $($output -join ' ')"
        }
    }
    $result = Get-RunnerServiceConfiguration -ServiceName $ServiceName
    if (-not $result.desired) {
        throw "Windows service '$ServiceName' did not retain its startup and recovery policy."
    }
    return $result
}

function Assert-RunnerServiceOwnership {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$Service,
        [switch]$AllowDisabledServiceSid
    )

    $expectedServiceName = Get-ExpectedServiceName -Plan $Plan
    if ([string]$Service.Name -and
        -not ([string]$Service.Name).Equals($expectedServiceName, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Windows service '$($Service.Name)' is not exact runner service '$expectedServiceName'."
    }
    $expectedExecutable = [IO.Path]::GetFullPath(
        (Join-RunnerPath -Root $Plan.runner_root -Child "bin\RunnerService.exe")
    )
    $expectedCommand = '"' + $expectedExecutable + '"'
    $actualCommand = (Get-RunnerServiceImagePath -ServiceName $expectedServiceName).Trim()
    if (-not $actualCommand.Equals($expectedCommand, [StringComparison]::OrdinalIgnoreCase)) {
        throw ("Windows service '$expectedServiceName' ImagePath '$actualCommand' does not match " +
            "owned runner command '$expectedCommand'.")
    }
    $actualAccountSid = Get-RunnerServiceAccountSid -ServiceName $expectedServiceName
    if ($actualAccountSid -cne $networkServiceSid) {
        throw ("Windows service '$expectedServiceName' account SID '$actualAccountSid' does not " +
            "match required non-administrator service account SID '$networkServiceSid'.")
    }
    $actualServiceSidType = Get-RunnerServiceSidType -ServiceName $expectedServiceName
    $serviceSidTypeValid = (
        $actualServiceSidType -eq 1 -or
        ($AllowDisabledServiceSid -and $actualServiceSidType -eq 0)
    )
    if (-not $serviceSidTypeValid) {
        throw ("Windows service '$expectedServiceName' has ServiceSidType " +
            "'$actualServiceSidType', not SERVICE_SID_TYPE_UNRESTRICTED.")
    }
    return [ordered]@{
        service_name = $expectedServiceName
        image_path = $actualCommand
        executable = $expectedExecutable
        service_account_sid = $actualAccountSid
        service_identity_sid = [string]$Plan.service_sid
        service_sid_type = $actualServiceSidType
    }
}

function Assert-RunnerConfigurationFileIdentity {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$RequireProtected
    )

    $fullPath = [IO.Path]::GetFullPath($Path)
    $allowedPaths = @(Get-RunnerProtectedConfigurationFile -Plan $Plan) |
        ForEach-Object { [IO.Path]::GetFullPath($_) }
    if (-not ($allowedPaths | Where-Object {
        $_.Equals($fullPath, [StringComparison]::OrdinalIgnoreCase)
    })) {
        throw "Runner configuration path is not an exact known state file: '$fullPath'."
    }
    $item = Get-Item -LiteralPath $fullPath -Force -ErrorAction Stop
    if ($item.PSIsContainer -or
        ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Runner configuration state is not a plain file: '$fullPath'."
    }
    $canonicalPath = Resolve-RunnerCanonicalPath -Path $fullPath
    if (-not $canonicalPath.Equals($fullPath, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Runner configuration state resolves outside its exact path: '$fullPath'."
    }
    if ($RequireProtected) {
        Assert-RunnerPathProtection -Path $fullPath -ServiceSid $Plan.service_sid
    }
    return $item
}

function Get-RunnerSettingsIdentity {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [switch]$AllowMalformedConfigurationAttempt
    )

    $null = Get-BootstrapMarker -Plan $Plan
    $settingsPath = Join-RunnerPath -Root $Plan.runner_root -Child ".runner"
    if (-not (Test-Path -LiteralPath $settingsPath -PathType Leaf)) {
        throw "Runner is not configured at '$($Plan.runner_root)': missing .runner."
    }

    $null = Assert-RunnerConfigurationFileIdentity `
        -Plan $Plan `
        -Path $settingsPath `
        -RequireProtected:($Action -ne "Inspect")
    $settingsText = Get-Content -LiteralPath $settingsPath -Raw
    try {
        $settings = $settingsText | ConvertFrom-Json
    } catch {
        if ($AllowMalformedConfigurationAttempt) {
            return $null
        }
        throw
    }
    $requiredProperties = @(
        "GitHubUrl",
        "AgentName",
        "WorkFolder",
        "DisableUpdate",
        "AgentId"
    )
    if ($null -eq $settings) {
        if ($AllowMalformedConfigurationAttempt) {
            return $null
        }
        throw "Runner settings do not contain one JSON object."
    }
    $propertyNames = @($settings.PSObject.Properties.Name)
    if (@($requiredProperties | Where-Object { $_ -notin $propertyNames }).Count -ne 0) {
        if ($AllowMalformedConfigurationAttempt) {
            return $null
        }
        throw "Runner settings are missing required identity properties."
    }
    $expectedUrl = "https://github.com/$($Plan.repository)"
    if ([string]$settings.GitHubUrl -ine $expectedUrl) {
        throw "Runner root belongs to '$($settings.GitHubUrl)', not '$expectedUrl'."
    }
    if ([string]$settings.AgentName -cne [string]$Plan.runner_name) {
        throw "Runner root belongs to runner '$($settings.AgentName)', not '$($Plan.runner_name)'."
    }
    if ([string]$settings.WorkFolder -cne [string]$Plan.work_directory) {
        throw "Runner work folder '$($settings.WorkFolder)' does not match '$($Plan.work_directory)'."
    }
    if ($settings.DisableUpdate -ne $true) {
        throw "Runner is not configured with automatic updates disabled."
    }
    $agentId = [uint64]$settings.AgentId
    if ($agentId -eq 0) {
        throw "Runner settings do not contain a valid immutable AgentId."
    }

    return [ordered]@{
        repository = $Plan.repository
        agent_id = $agentId
        runner_name = [string]$settings.AgentName
        runner_root = $Plan.runner_root
        work_directory = [string]$settings.WorkFolder
        automatic_updates_disabled = [bool]$settings.DisableUpdate
    }
}

function Get-RunnerIdentity {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [switch]$ValidateRemote,
        [switch]$AllowConfigurationAttempt,
        [switch]$RequireDesiredLabels,
        [switch]$VerifyDistribution
    )

    if ($Action -ne "Inspect") {
        Assert-RunnerConfigurationStateProtection -Plan $Plan
    }
    $settingsIdentity = Get-RunnerSettingsIdentity -Plan $Plan
    $bootstrapMarker = Get-BootstrapMarker -Plan $Plan
    $servicePath = Join-RunnerPath -Root $Plan.runner_root -Child ".service"
    if (-not (Test-Path -LiteralPath $servicePath -PathType Leaf)) {
        throw "Runner is not configured as a service at '$($Plan.runner_root)': missing .service."
    }

    $null = Assert-RunnerConfigurationFileIdentity `
        -Plan $Plan `
        -Path $servicePath `
        -RequireProtected:($Action -ne "Inspect")
    $serviceName = (Get-Content -LiteralPath $servicePath -Raw).Trim()
    $expectedServiceName = Get-ExpectedServiceName -Plan $Plan
    if (-not $serviceName.Equals($expectedServiceName, [StringComparison]::OrdinalIgnoreCase)) {
        throw "Service marker '$serviceName' does not match exact runner service '$expectedServiceName'."
    }

    $binaryEvidence = $null
    if ($VerifyDistribution) {
        Assert-RunnerDistributionIntegrity -Plan $Plan -Marker $bootstrapMarker
        $binaryEvidence = Get-RunnerBinaryEvidence `
            -Plan $Plan `
            -Artifact $bootstrapMarker.runner_artifact
    }
    $remoteEvidence = $null
    if ($ValidateRemote) {
        $attemptPath = Get-ConfigurationAttemptPath -Plan $Plan
        if (-not $AllowConfigurationAttempt -and
            (Test-Path -LiteralPath $attemptPath -PathType Leaf)) {
            throw "Runner has an unfinished lifecycle attempt; run Status, then Install or Remove for recovery."
        }
        $remoteEvidence = Assert-RemoteRunnerIdentity `
            -Plan $Plan `
            -AgentId $settingsIdentity.agent_id `
            -RequireDesiredLabels:$RequireDesiredLabels
    }

    return [ordered]@{
        repository = $settingsIdentity.repository
        agent_id = $settingsIdentity.agent_id
        runner_name = $settingsIdentity.runner_name
        runner_root = $settingsIdentity.runner_root
        work_directory = $settingsIdentity.work_directory
        service_name = $serviceName
        automatic_updates_disabled = $settingsIdentity.automatic_updates_disabled
        runner_binary = $binaryEvidence
        installed_runner_artifact = $bootstrapMarker.runner_artifact
        remote_runner = $remoteEvidence
    }
}

function Assert-Windows {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw "Action '$Action' requires Windows. Use Plan or Inspect for cross-platform validation."
    }
}

function Test-CurrentAdministrator {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        return $false
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

function Assert-TrustedApplicationPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-CurrentAdministrator)) {
        return [IO.Path]::GetFullPath($Path)
    }
    $fullPath = [IO.Path]::GetFullPath($Path)
    $trustedRoots = @(
        [Environment]::GetFolderPath("Windows"),
        [Environment]::GetFolderPath("ProgramFiles"),
        [Environment]::GetFolderPath("ProgramFilesX86")
    ) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | ForEach-Object {
        [IO.Path]::GetFullPath($_).TrimEnd('\')
    }
    $trustedRoot = $null
    foreach ($candidate in @($trustedRoots | Sort-Object Length -Descending)) {
        if ($fullPath.Equals($candidate, [StringComparison]::OrdinalIgnoreCase) -or
            $fullPath.StartsWith($candidate + '\', [StringComparison]::OrdinalIgnoreCase)) {
            $trustedRoot = $candidate
            break
        }
    }
    if (-not $trustedRoot) {
        throw "Elevated application is outside Windows or Program Files: '$fullPath'."
    }

    $allowedPrincipals = @(
        $administratorsSid,
        $localSystemSid,
        "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"
    )
    $targets = [Collections.Generic.List[string]]::new()
    $targets.Add($trustedRoot)
    $current = $trustedRoot
    $relative = [IO.Path]::GetRelativePath($trustedRoot, $fullPath)
    foreach ($segment in $relative.Split(
        [IO.Path]::DirectorySeparatorChar,
        [StringSplitOptions]::RemoveEmptyEntries
    )) {
        $current = Join-Path $current $segment
        $targets.Add($current)
    }
    $writeMask = (
        [Security.AccessControl.FileSystemRights]::Write -bor
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    )
    foreach ($target in $targets) {
        $item = Get-Item -LiteralPath $target -Force -ErrorAction Stop
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Elevated application path contains a reparse point: '$target'."
        }
        $security = Get-Acl -LiteralPath $target
        $owner = $security.GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($owner -notin $allowedPrincipals) {
            throw "Elevated application path has an untrusted owner: '$target'."
        }
        $rules = @($security.GetAccessRules(
            $true,
            $true,
            [Security.Principal.SecurityIdentifier]
        ))
        foreach ($rule in $rules) {
            $inheritOnly = (
                $rule.PropagationFlags -band
                [Security.AccessControl.PropagationFlags]::InheritOnly
            ) -ne 0
            if (-not $inheritOnly -and
                $rule.AccessControlType -eq
                    [Security.AccessControl.AccessControlType]::Allow -and
                ($rule.FileSystemRights -band $writeMask) -ne 0 -and
                $rule.IdentityReference.Value -notin $allowedPrincipals) {
                throw "Elevated application path is writable by an untrusted SID: '$target'."
            }
        }
    }
    return $fullPath
}

function Assert-Administrator {
    if (-not (Test-CurrentAdministrator)) {
        throw "Action '$Action' requires an elevated PowerShell session."
    }
}

function Get-ApplicationPath {
    param([Parameter(Mandatory = $true)][string[]]$Names)

    foreach ($name in $Names) {
        $command = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($command) {
            return Assert-TrustedApplicationPath -Path ([string]$command.Source)
        }
    }
    return $null
}

function Get-ApplicationEvidence {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Arguments
    )

    try {
        $trustedPath = Assert-TrustedApplicationPath -Path $Path
        $lines = @(& $trustedPath @Arguments 2>&1 |
            ForEach-Object { ([string]$_).Trim() } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
        if ($LASTEXITCODE -ne 0 -or $lines.Count -eq 0) {
            return $null
        }
        return "$trustedPath :: $($lines[0].Trim())"
    } catch {
        return $null
    }
}

function Get-PythonEvidence {
    foreach ($name in @("python.exe", "python3.exe", "py.exe", "python", "python3", "py")) {
        $path = Get-ApplicationPath -Names @($name)
        if (-not $path) {
            continue
        }
        $arguments = @("--version")
        if ([IO.Path]::GetFileNameWithoutExtension($path) -ieq "py") {
            $arguments = @("-3", "--version")
        }
        $evidence = Get-ApplicationEvidence -Path $path -Arguments $arguments
        if ($evidence -and $evidence -match 'Python 3\.') {
            return $evidence
        }
    }
    return $null
}

function Get-FirstExistingFile {
    param([Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Paths)

    foreach ($path in $Paths) {
        if (-not [string]::IsNullOrWhiteSpace($path) -and
            (Test-Path -LiteralPath $path -PathType Leaf)) {
            return Assert-TrustedApplicationPath -Path ([IO.Path]::GetFullPath($path))
        }
    }
    return $null
}

function Get-RunnerEntryPointEvidence {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        $Artifact = $Plan.runner_artifact,
        [string]$Root = $Plan.runner_root
    )

    $evidence = [ordered]@{}
    foreach ($entry in @(
        [ordered]@{ id = "listener"; definition = $Artifact.listener },
        [ordered]@{ id = "worker"; definition = $Artifact.worker },
        [ordered]@{ id = "service"; definition = $Artifact.service }
    )) {
        $path = Join-RunnerPath -Root $Root -Child $entry.definition.path
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Pinned runner $($entry.id) entry point is missing: '$path'."
        }
        $file = Get-Item -LiteralPath $path
        if ($file.Length -ne [int64]$entry.definition.size_bytes) {
            throw "Runner $($entry.id) entry-point size does not match the pinned artifact."
        }
        $actualHash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -cne [string]$entry.definition.sha256) {
            throw "Runner $($entry.id) entry-point SHA-256 does not match the pinned artifact."
        }
        $evidence[$entry.id] = [ordered]@{
            path = $path
            size_bytes = [int64]$file.Length
            sha256 = $actualHash
        }
    }
    return $evidence
}

function Get-RunnerBinaryEvidence {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        $Artifact = $Plan.runner_artifact
    )

    $entryPoints = Get-RunnerEntryPointEvidence -Plan $Plan -Artifact $Artifact
    $listener = [string]$entryPoints.listener.path

    return [ordered]@{
        path = $listener
        version = [string]$Artifact.version
        size_bytes = [int64]$entryPoints.listener.size_bytes
        sha256 = [string]$entryPoints.listener.sha256
        version_probe = "complete protected distribution manifest"
        entry_points = $entryPoints
    }
}

function Get-CapabilityResult {
    param(
        [Parameter(Mandatory = $true)][string]$Id,
        [ValidateSet("available", "missing", "manual_required")][string]$Status,
        [Parameter(Mandatory = $true)][string]$Detail
    )

    return [ordered]@{ id = $Id; status = $Status; detail = $Detail }
}

function Get-RunnerReadinessAttestation {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Capabilities,
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$RequiredCapabilities,
        [switch]$CurrentRunnerJob
    )

    $knownIds = @($Capabilities | ForEach-Object { [string]$_.id })
    $unknown = @($RequiredCapabilities | Where-Object { $_ -notin $knownIds })
    if ($unknown.Count -gt 0) {
        throw "Unknown required capability IDs: $($unknown -join ', ')."
    }
    $missing = @($Capabilities | Where-Object {
        $_.status -eq "missing" -and $_.id -in $RequiredCapabilities
    } |
        ForEach-Object { $_.id })
    $runnerBinding = @($Capabilities | Where-Object {
        $_.id -eq "github_actions_runner" -and $_.status -eq "available"
    })
    if ($CurrentRunnerJob -and $runnerBinding.Count -ne 1 -and
        "github_actions_runner" -notin $missing) {
        $missing += "github_actions_runner"
    }
    return [ordered]@{
        scope = $(if ($CurrentRunnerJob) { "current_runner_service_job" } else { "interactive_diagnostics_only" })
        automated_ready = ($CurrentRunnerJob -and $runnerBinding.Count -eq 1 -and $missing.Count -eq 0)
        missing = $missing
    }
}

function Get-VisualStudioEvidence {
    $programFilesX86 = [Environment]::GetFolderPath("ProgramFilesX86")
    $vswhereCandidates = @(
        (Get-ApplicationPath -Names @("vswhere.exe")),
        (Join-Path $programFilesX86 "Microsoft Visual Studio\Installer\vswhere.exe")
    )
    $vswhere = Get-FirstExistingFile -Paths $vswhereCandidates
    if (-not $vswhere) {
        return $null
    }

    $vswhere = Assert-TrustedApplicationPath -Path $vswhere
    $installLines = @(& $vswhere `
        -latest `
        -products * `
        -version "[17.0,18.0)" `
        -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
        -property installationPath 2>$null)
    if ($LASTEXITCODE -ne 0 -or $installLines.Count -ne 1) {
        return $null
    }

    $installRoot = ([string]$installLines[0]).Trim()
    $compiler = Get-ChildItem `
        -Path (Join-Path $installRoot "VC\Tools\MSVC\*\bin\Hostx64\x64\cl.exe") `
        -File `
        -ErrorAction SilentlyContinue |
        Sort-Object FullName -Descending |
        Select-Object -First 1
    if (-not $compiler) {
        return $null
    }
    return Assert-TrustedApplicationPath -Path ([string]$compiler.FullName)
}

function Get-WindowsSdkEvidence {
    try {
        $roots = Get-ItemProperty `
            -LiteralPath "HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots" `
            -ErrorAction Stop
        $kitsRoot = [string]$roots.KitsRoot10
        $library = Get-ChildItem `
            -Path (Join-Path $kitsRoot "Lib\*\um\x64\kernel32.lib") `
            -File `
            -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending |
            Select-Object -First 1
        if ($library) {
            return [string]$library.FullName
        }
    } catch {
        return $null
    }
    return $null
}

function Get-ArchiveInspectorEvidence {
    $programFiles = [Environment]::GetFolderPath("ProgramFiles")
    $programFilesX86 = [Environment]::GetFolderPath("ProgramFilesX86")
    $peazipCommand = Get-ApplicationPath -Names @("peazip.exe", "peazip")
    $peazipRoot = if ($peazipCommand) { Split-Path -Parent $peazipCommand } else { $null }
    $candidates = @(
        $(if ($peazipRoot) { Join-Path $peazipRoot "res\bin\7z\7z.exe" } else { $null }),
        (Join-Path $programFiles "PeaZip\res\bin\7z\7z.exe"),
        (Join-Path $programFilesX86 "PeaZip\res\bin\7z\7z.exe"),
        (Get-ApplicationPath -Names @("7zz.exe", "7z.exe", "7zz", "7z")),
        (Join-Path $programFiles "7-Zip\7z.exe"),
        (Join-Path $programFilesX86 "7-Zip\7z.exe")
    )
    $inspector = Get-FirstExistingFile -Paths $candidates
    if (-not $inspector) {
        return $null
    }
    return Get-ApplicationEvidence -Path $inspector -Arguments @("i")
}

function Get-SteamClientEvidence {
    $candidatePaths = [Collections.Generic.List[string]]::new()
    foreach ($registryPath in @(
        "HKCU:\Software\Valve\Steam",
        "HKLM:\SOFTWARE\WOW6432Node\Valve\Steam",
        "HKLM:\SOFTWARE\Valve\Steam"
    )) {
        try {
            $record = Get-ItemProperty -LiteralPath $registryPath -ErrorAction Stop
            foreach ($property in @("SteamPath", "InstallPath")) {
                $propertyRecord = $record.PSObject.Properties[$property]
                $root = if ($propertyRecord) { [string]$propertyRecord.Value } else { $null }
                if (-not [string]::IsNullOrWhiteSpace($root)) {
                    $candidatePaths.Add((Join-Path $root "steam.exe"))
                }
            }
        } catch {
            Write-Verbose "Steam registry location is unavailable: $registryPath"
        }
    }
    $programFiles = [Environment]::GetFolderPath("ProgramFiles")
    $programFilesX86 = [Environment]::GetFolderPath("ProgramFilesX86")
    $candidatePaths.Add((Join-Path $programFiles "Steam\steam.exe"))
    $candidatePaths.Add((Join-Path $programFilesX86 "Steam\steam.exe"))
    return Get-FirstExistingFile -Paths @($candidatePaths)
}

function Test-PathWithinRoot {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Root
    )

    $resolvedPath = [IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    $resolvedRoot = [IO.Path]::GetFullPath($Root).TrimEnd('\', '/')
    return (
        $resolvedPath.Equals($resolvedRoot, [StringComparison]::OrdinalIgnoreCase) -or
        $resolvedPath.StartsWith($resolvedRoot + [IO.Path]::DirectorySeparatorChar,
            [StringComparison]::OrdinalIgnoreCase)
    )
}

function Resolve-RunnerCanonicalPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not [IO.Path]::IsPathFullyQualified($Path)) {
        throw "Path must be fully qualified before canonical resolution: '$Path'."
    }
    $fullPath = [IO.Path]::GetFullPath($Path)
    $pathRoot = [IO.Path]::GetPathRoot($fullPath)
    if ([string]::IsNullOrWhiteSpace($pathRoot)) {
        throw "Path does not have a resolvable filesystem root: '$Path'."
    }
    $relative = $fullPath.Substring($pathRoot.Length)
    $segments = @($relative.Split(
        [IO.Path]::DirectorySeparatorChar,
        [StringSplitOptions]::RemoveEmptyEntries
    ))
    $current = $pathRoot
    for ($index = 0; $index -lt $segments.Count; $index += 1) {
        $candidate = Join-Path $current $segments[$index]
        try {
            $exists = Test-Path -LiteralPath $candidate -ErrorAction Stop
        } catch {
            throw "Cannot inspect path ancestor '$candidate' during canonical resolution: $($_.Exception.Message)"
        }
        if (-not $exists) {
            for ($remainder = $index; $remainder -lt $segments.Count; $remainder += 1) {
                $current = Join-Path $current $segments[$remainder]
            }
            break
        }

        try {
            $item = Get-Item -LiteralPath $candidate -Force -ErrorAction Stop
            $isReparsePoint = (
                ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0
            )
            if ($isReparsePoint) {
                $target = $item.ResolveLinkTarget($true)
                if (-not $target) {
                    throw "reparse target could not be resolved"
                }
                $current = [IO.Path]::GetFullPath($target.FullName)
            } else {
                $current = [IO.Path]::GetFullPath($item.FullName)
            }
        } catch {
            throw "Cannot canonically resolve path ancestor '$candidate': $($_.Exception.Message)"
        }
    }
    return [IO.Path]::GetFullPath($current)
}

function Assert-RunnerDistributionDestination {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][string]$RelativePath
    )

    $normalized = $RelativePath.Replace('\', [IO.Path]::DirectorySeparatorChar)
    $normalized = $normalized.Replace('/', [IO.Path]::DirectorySeparatorChar)
    if ([IO.Path]::IsPathRooted($normalized) -or
        $normalized.Split([IO.Path]::DirectorySeparatorChar) -contains ".." -or
        [string]::IsNullOrWhiteSpace($normalized)) {
        throw "Runner distribution contains an unsafe relative path: '$RelativePath'."
    }

    $root = [IO.Path]::GetFullPath($Plan.runner_root)
    $destination = [IO.Path]::GetFullPath((Join-Path $root $normalized))
    if (-not (Test-PathWithinRoot -Path $destination -Root $root)) {
        throw "Runner distribution destination escapes the owned root: '$destination'."
    }

    $relative = [IO.Path]::GetRelativePath($root, $destination)
    $current = $root
    foreach ($segment in $relative.Split(
        [IO.Path]::DirectorySeparatorChar,
        [StringSplitOptions]::RemoveEmptyEntries
    )) {
        if (Test-Path -LiteralPath $current) {
            $item = Get-Item -LiteralPath $current -Force
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Runner distribution destination contains a reparse point: '$current'."
            }
        }
        $current = Join-Path $current $segment
    }
    if (Test-Path -LiteralPath $current) {
        $item = Get-Item -LiteralPath $current -Force
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Runner distribution destination contains a reparse point: '$current'."
        }
    }
    return $destination
}

function New-RunnerPathSecurity {
    param(
        [Parameter(Mandatory = $true)][bool]$Container,
        [Parameter(Mandatory = $true)][bool]$ServiceWritable,
        [Parameter(Mandatory = $true)][string]$ServiceSid
    )

    $security = if ($Container) {
        [Security.AccessControl.DirectorySecurity]::new()
    } else {
        [Security.AccessControl.FileSecurity]::new()
    }
    $security.SetAccessRuleProtection($true, $false)
    $administrator = [Security.Principal.SecurityIdentifier]::new($administratorsSid)
    $system = [Security.Principal.SecurityIdentifier]::new($localSystemSid)
    $service = [Security.Principal.SecurityIdentifier]::new($ServiceSid)
    $security.SetOwner($administrator)
    $inheritance = if ($Container) {
        [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
            [Security.AccessControl.InheritanceFlags]::ObjectInherit
    } else {
        [Security.AccessControl.InheritanceFlags]::None
    }
    $propagation = [Security.AccessControl.PropagationFlags]::None
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $rules = @(
        [Security.AccessControl.FileSystemAccessRule]::new(
            $administrator,
            [Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance,
            $propagation,
            $allow
        ),
        [Security.AccessControl.FileSystemAccessRule]::new(
            $system,
            [Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance,
            $propagation,
            $allow
        ),
        [Security.AccessControl.FileSystemAccessRule]::new(
            $service,
            $(if ($ServiceWritable) {
                [Security.AccessControl.FileSystemRights]::Modify
            } else {
                [Security.AccessControl.FileSystemRights]::ReadAndExecute
            }),
            $inheritance,
            $propagation,
            $allow
        )
    )
    foreach ($rule in $rules) {
        $security.AddAccessRule($rule) | Out-Null
    }
    return $security
}

function New-RunnerAdministrativeParentSecurity {
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $administrator = [Security.Principal.SecurityIdentifier]::new($administratorsSid)
    $system = [Security.Principal.SecurityIdentifier]::new($localSystemSid)
    $networkService = [Security.Principal.SecurityIdentifier]::new($networkServiceSid)
    $security.SetOwner($administrator)
    $allow = [Security.AccessControl.AccessControlType]::Allow
    $inheritance = (
        [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
        [Security.AccessControl.InheritanceFlags]::ObjectInherit
    )
    foreach ($identity in @($administrator, $system)) {
        $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
            $identity,
            [Security.AccessControl.FileSystemRights]::FullControl,
            $inheritance,
            [Security.AccessControl.PropagationFlags]::None,
            $allow
        )) | Out-Null
    }
    $serviceInspectionRights = (
        [Security.AccessControl.FileSystemRights]::Traverse -bor
        [Security.AccessControl.FileSystemRights]::ReadAttributes -bor
        [Security.AccessControl.FileSystemRights]::ReadExtendedAttributes -bor
        [Security.AccessControl.FileSystemRights]::ReadPermissions
    )
    $security.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        $networkService,
        $serviceInspectionRights,
        [Security.AccessControl.InheritanceFlags]::None,
        [Security.AccessControl.PropagationFlags]::None,
        $allow
    )) | Out-Null
    return $security
}

function Assert-RunnerAdministrativeParentAcl {
    param([Parameter(Mandatory = $true)][string]$Path)

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (-not $item.PSIsContainer -or
        ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Runner administrative parent is not a plain directory: '$Path'."
    }
    $actual = Get-Acl -LiteralPath $Path
    if (-not $actual.AreAccessRulesProtected) {
        throw "Runner administrative parent inherits mutable ACLs: '$Path'."
    }
    $owner = $actual.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -cne $administratorsSid) {
        throw "Runner administrative parent is not owned by BUILTIN\Administrators: '$Path'."
    }

    $expected = New-RunnerAdministrativeParentSecurity
    $actualRules = @($actual.GetAccessRules(
        $true,
        $false,
        [Security.Principal.SecurityIdentifier]
    ))
    $expectedRules = @($expected.GetAccessRules(
        $true,
        $false,
        [Security.Principal.SecurityIdentifier]
    ))
    if ($actualRules.Count -ne $expectedRules.Count) {
        throw "Runner administrative parent does not have the dedicated ACL contract: '$Path'."
    }
    foreach ($expectedRule in $expectedRules) {
        $matches = @($actualRules | Where-Object {
            $_.IdentityReference.Value -ceq $expectedRule.IdentityReference.Value -and
            $_.AccessControlType -eq $expectedRule.AccessControlType -and
            [int64]$_.FileSystemRights -eq [int64]$expectedRule.FileSystemRights -and
            $_.InheritanceFlags -eq $expectedRule.InheritanceFlags -and
            $_.PropagationFlags -eq $expectedRule.PropagationFlags -and
            -not $_.IsInherited
        })
        if ($matches.Count -ne 1) {
            throw "Runner administrative parent does not have the dedicated ACL contract: '$Path'."
        }
    }
}

function Set-RunnerPathProtection {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The owning Install action gates exact runner ACL publication."
    )]
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ServiceSid,
        [switch]$ServiceWritable
    )

    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Runner ACL target is an unsupported reparse point: '$Path'."
    }
    $security = New-RunnerPathSecurity `
        -Container ([bool]$item.PSIsContainer) `
        -ServiceWritable ([bool]$ServiceWritable) `
        -ServiceSid $ServiceSid
    Set-Acl -LiteralPath $Path -AclObject $security
}

function Test-RunnerServiceFileSystemRights {
    param(
        [Parameter(Mandatory = $true)]
        [Security.AccessControl.FileSystemRights]$Rights,
        [Parameter(Mandatory = $true)][bool]$ServiceWritable
    )

    $requiredRights = if ($ServiceWritable) {
        [Security.AccessControl.FileSystemRights]::Modify
    } else {
        [Security.AccessControl.FileSystemRights]::ReadAndExecute
    }
    $normalizedRights = (
        [int64]$requiredRights -bor
        [int64][Security.AccessControl.FileSystemRights]::Synchronize
    )
    return ([int64]$Rights -eq $normalizedRights)
}

function Assert-RunnerPathProtection {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$ServiceSid,
        [switch]$ServiceWritable
    )

    $item = Get-Item -LiteralPath $Path -Force
    if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Runner protected path is an unsupported reparse point: '$Path'."
    }
    $security = Get-Acl -LiteralPath $Path
    if (-not $security.AreAccessRulesProtected) {
        throw "Runner protected path inherits mutable ACLs: '$Path'."
    }
    $owner = $security.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -cne $administratorsSid) {
        throw "Runner protected path is not owned by BUILTIN\Administrators: '$Path'."
    }
    $rules = @($security.GetAccessRules(
        $true,
        $false,
        [Security.Principal.SecurityIdentifier]
    ))
    if ($rules.Count -ne 3) {
        throw "Runner protected path has an unexpected explicit ACL: '$Path'."
    }
    $expectedInheritance = if ($item.PSIsContainer) {
        [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
            [Security.AccessControl.InheritanceFlags]::ObjectInherit
    } else {
        [Security.AccessControl.InheritanceFlags]::None
    }
    foreach ($sid in @($administratorsSid, $localSystemSid, $ServiceSid)) {
        $matching = @($rules | Where-Object {
            $_.IdentityReference.Value -ceq $sid -and
            $_.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow
        })
        if ($matching.Count -ne 1) {
            throw "Runner protected path ACL does not contain exactly one rule for '$sid': '$Path'."
        }
        $rule = $matching[0]
        if ($rule.IsInherited -or
            $rule.InheritanceFlags -ne $expectedInheritance -or
            $rule.PropagationFlags -ne [Security.AccessControl.PropagationFlags]::None) {
            throw "Runner protected path has incorrect ACL inheritance for '$sid': '$Path'."
        }
        if ($sid -in @($administratorsSid, $localSystemSid)) {
            $expectedRule = [Security.AccessControl.FileSystemAccessRule]::new(
                [Security.Principal.SecurityIdentifier]::new($sid),
                [Security.AccessControl.FileSystemRights]::FullControl,
                $expectedInheritance,
                [Security.AccessControl.PropagationFlags]::None,
                [Security.AccessControl.AccessControlType]::Allow
            )
            if ([int64]$rule.FileSystemRights -ne [int64]$expectedRule.FileSystemRights) {
                throw "Runner protected path does not grant full control to '$sid': '$Path'."
            }
        } else {
            if (-not (Test-RunnerServiceFileSystemRights `
                -Rights $rule.FileSystemRights `
                -ServiceWritable ([bool]$ServiceWritable))) {
                throw "Runner service access is incorrect for protected path '$Path'."
            }
        }
    }
}

function Assert-RunnerAdministrativeAncestor {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [switch]$RequireNoUntrustedWrite
    )

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (-not $item.PSIsContainer -or
        ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Runner administrative path is not a plain directory: '$Path'."
    }
    $security = Get-Acl -LiteralPath $Path
    $allowedPrincipals = @(
        $administratorsSid,
        $localSystemSid,
        "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464"
    )
    $owner = $security.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -notin $allowedPrincipals) {
        throw "Runner administrative path has an untrusted owner: '$Path'."
    }
    $replacementMask = (
        [Security.AccessControl.FileSystemRights]::Delete -bor
        [Security.AccessControl.FileSystemRights]::DeleteSubdirectoriesAndFiles -bor
        [Security.AccessControl.FileSystemRights]::ChangePermissions -bor
        [Security.AccessControl.FileSystemRights]::TakeOwnership
    )
    if ($RequireNoUntrustedWrite) {
        $replacementMask = $replacementMask -bor
            [Security.AccessControl.FileSystemRights]::Write
    }
    foreach ($rule in @($security.GetAccessRules(
        $true,
        $true,
        [Security.Principal.SecurityIdentifier]
    ))) {
        $inheritOnly = (
            $rule.PropagationFlags -band
            [Security.AccessControl.PropagationFlags]::InheritOnly
        ) -ne 0
        if (-not $inheritOnly -and
            $rule.AccessControlType -eq
                [Security.AccessControl.AccessControlType]::Allow -and
            ($rule.FileSystemRights -band $replacementMask) -ne 0 -and
            $rule.IdentityReference.Value -notin $allowedPrincipals) {
            throw "Runner administrative path permits replacement by an untrusted SID: '$Path'."
        }
    }
}

function Assert-RunnerAdministrativeParentProtection {
    param([Parameter(Mandatory = $true)][string]$RunnerRoot)

    $parent = [IO.Path]::GetFullPath((Split-Path -Parent $RunnerRoot))
    if (-not (Test-Path -LiteralPath $parent -PathType Container)) {
        throw "Runner root parent does not exist: '$parent'."
    }
    $pathRoot = [IO.Path]::GetPathRoot($parent)
    if ([string]::IsNullOrWhiteSpace($pathRoot)) {
        throw "Runner root parent has no filesystem root: '$parent'."
    }
    $targets = [Collections.Generic.List[string]]::new()
    $current = $pathRoot
    $targets.Add($current)
    $relative = [IO.Path]::GetRelativePath($pathRoot, $parent)
    foreach ($segment in $relative.Split(
        [IO.Path]::DirectorySeparatorChar,
        [StringSplitOptions]::RemoveEmptyEntries
    )) {
        $current = Join-Path $current $segment
        $targets.Add($current)
    }
    foreach ($target in $targets) {
        $foreignMarker = Join-Path $target ".runner-tools-bootstrap.json"
        if (Test-Path -LiteralPath $foreignMarker) {
            throw "Runner root is nested beneath another runner ownership marker: '$foreignMarker'."
        }
        Assert-RunnerAdministrativeAncestor `
            -Path $target `
            -RequireNoUntrustedWrite:$target.Equals(
                $parent,
                [StringComparison]::OrdinalIgnoreCase
            )
    }
    Assert-RunnerAdministrativeParentAcl -Path $parent
}

function Initialize-RunnerAdministrativeParent {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The owning Install action gates creation of the protected runner namespace."
    )]
    param([Parameter(Mandatory = $true)][string]$RunnerRoot)

    $parent = [IO.Path]::GetFullPath((Split-Path -Parent $RunnerRoot))
    $pathRoot = [IO.Path]::GetPathRoot($parent)
    if ([string]::IsNullOrWhiteSpace($pathRoot)) {
        throw "Runner root parent has no filesystem root: '$parent'."
    }
    $current = $pathRoot
    $foreignMarker = Join-Path $current ".runner-tools-bootstrap.json"
    if (Test-Path -LiteralPath $foreignMarker) {
        throw "Runner root is nested beneath another runner ownership marker: '$foreignMarker'."
    }
    Assert-RunnerAdministrativeAncestor -Path $current
    $relative = [IO.Path]::GetRelativePath($pathRoot, $parent)
    foreach ($segment in $relative.Split(
        [IO.Path]::DirectorySeparatorChar,
        [StringSplitOptions]::RemoveEmptyEntries
    )) {
        $current = Join-Path $current $segment
        if (Test-Path -LiteralPath $current) {
            $foreignMarker = Join-Path $current ".runner-tools-bootstrap.json"
            if (Test-Path -LiteralPath $foreignMarker) {
                throw "Runner root is nested beneath another runner ownership marker: '$foreignMarker'."
            }
            Assert-RunnerAdministrativeAncestor -Path $current
            continue
        }
        [IO.FileSystemAclExtensions]::Create(
            [IO.DirectoryInfo]::new($current),
            (New-RunnerAdministrativeParentSecurity)
        )
        Assert-RunnerAdministrativeAncestor -Path $current -RequireNoUntrustedWrite
    }
    Assert-RunnerAdministrativeParentProtection -RunnerRoot $RunnerRoot
    return $parent
}

function Initialize-RunnerWritableDirectories {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The owning Install action gates exact runner writable-root ACLs."
    )]
    param([Parameter(Mandatory = $true)]$Plan)

    $marker = Get-BootstrapMarker -Plan $Plan
    $protectedScopes = [Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )
    foreach ($definition in @($marker.distribution_files)) {
        $segments = @(([string]$definition.path).Replace('\', '/').Split('/'))
        if ($segments.Count -gt 1) {
            $null = $protectedScopes.Add($segments[0])
        }
    }

    $writablePaths = @(Get-RunnerWritableDirectory -Plan $Plan)
    foreach ($scope in $protectedScopes) {
        $protectedPath = Assert-RunnerDistributionDestination `
            -Plan $Plan `
            -RelativePath $scope
        $canonicalProtected = Resolve-RunnerCanonicalPath -Path $protectedPath
        foreach ($writablePath in $writablePaths) {
            $canonicalWritable = Resolve-RunnerCanonicalPath -Path $writablePath
            if ((Test-PathWithinRoot -Path $canonicalWritable -Root $canonicalProtected) -or
                (Test-PathWithinRoot -Path $canonicalProtected -Root $canonicalWritable)) {
                throw ("Runner writable path '$writablePath' overlaps protected " +
                    "distribution scope '$protectedPath'.")
            }
        }
    }

    $changed = $false
    foreach ($path in $writablePaths) {
        $null = Assert-RunnerDistributionDestination `
            -Plan $Plan `
            -RelativePath ([IO.Path]::GetRelativePath($Plan.runner_root, $path))
        $pathChanged = -not (Test-Path -LiteralPath $path)
        if (-not $pathChanged) {
            $item = Get-Item -LiteralPath $path -Force -ErrorAction Stop
            if (-not $item.PSIsContainer -or
                ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Runner writable path is not a plain directory: '$path'."
            }
            try {
                Assert-RunnerPathProtection `
                    -Path $path `
                    -ServiceSid $Plan.service_sid `
                    -ServiceWritable
            } catch {
                $pathChanged = $true
            }
        }
        if ($pathChanged) {
            [IO.Directory]::CreateDirectory($path) | Out-Null
            Set-RunnerPathProtection `
                -Path $path `
                -ServiceSid $Plan.service_sid `
                -ServiceWritable
            $changed = $true
        }
        Assert-RunnerPathProtection `
            -Path $path `
            -ServiceSid $Plan.service_sid `
            -ServiceWritable
    }
    return [bool]$changed
}

function Enter-RunnerLifecycleMutexes {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [ValidateRange(1, 3600)][int]$TimeoutSeconds = 30
    )

    $canonicalRoot = (Resolve-RunnerCanonicalPath -Path $Plan.runner_root).ToUpperInvariant()
    $serviceName = (Get-ExpectedServiceName -Plan $Plan).ToUpperInvariant()
    $remoteName = "$($Plan.repository)/$($Plan.runner_name)".ToUpperInvariant()
    $resourceKeys = @(
        "github-runner`0$remoteName",
        "runner-root`0$canonicalRoot",
        "service`0$serviceName"
    ) | Sort-Object -Unique
    $mutexes = [Collections.Generic.List[Threading.Mutex]]::new()
    try {
        foreach ($resourceKey in $resourceKeys) {
            $bytes = [Text.Encoding]::UTF8.GetBytes($resourceKey)
            $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
            $mutex = [Threading.Mutex]::new($false, "Global\RunnerTools-Lifecycle-$digest")
            $mutexes.Add($mutex)
            try {
                $acquired = $mutex.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds))
            } catch [Threading.AbandonedMutexException] {
                $acquired = $true
            }
            if (-not $acquired) {
                throw "Timed out waiting for runner lifecycle resource '$resourceKey'."
            }
        }
        return $mutexes.ToArray()
    } catch {
        for ($index = $mutexes.Count - 1; $index -ge 0; $index -= 1) {
            try { $mutexes[$index].ReleaseMutex() } catch [ApplicationException] {}
            $mutexes[$index].Dispose()
        }
        throw
    }
}

function Exit-RunnerLifecycleMutexes {
    param([Parameter(Mandatory = $true)][Threading.Mutex[]]$Mutexes)

    for ($index = $Mutexes.Count - 1; $index -ge 0; $index -= 1) {
        $Mutexes[$index].ReleaseMutex()
        $Mutexes[$index].Dispose()
    }
}

function Invoke-WithRunnerLifecycleMutex {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][scriptblock]$Operation
    )

    $mutexes = @(Enter-RunnerLifecycleMutexes -Plan $Plan)
    try {
        return & $Operation
    } finally {
        Exit-RunnerLifecycleMutexes -Mutexes $mutexes
    }
}

function Assert-SteamworksSdkIsolation {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][string]$SdkRoot
    )

    $canonicalSdkRoot = Resolve-RunnerCanonicalPath -Path $SdkRoot
    foreach ($boundary in @(
        [ordered]@{ name = "runner tool cache"; path = $Plan.tool_cache },
        [ordered]@{ name = "runner work directory"; path = $Plan.work_root },
        [ordered]@{ name = "runner installation"; path = $Plan.runner_root },
        [ordered]@{ name = "repository checkout"; path = $Plan.repository_root }
    )) {
        $canonicalBoundary = Resolve-RunnerCanonicalPath -Path $boundary.path
        if ((Test-PathWithinRoot -Path $canonicalSdkRoot -Root $canonicalBoundary) -or
            (Test-PathWithinRoot -Path $canonicalBoundary -Root $canonicalSdkRoot)) {
            throw "STEAMWORKS_SDK_ROOT must be outside the $($boundary.name) '$($boundary.path)'."
        }
    }
}

function Get-RunnerEnvironmentFileValue {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][string]$Name
    )

    $environmentPath = Join-RunnerPath -Root $Plan.runner_root -Child ".env"
    if (-not (Test-Path -LiteralPath $environmentPath -PathType Leaf)) {
        return $null
    }
    $null = Assert-RunnerConfigurationFileIdentity `
        -Plan $Plan `
        -Path $environmentPath `
        -RequireProtected:($Action -ne "Inspect")
    $prefix = "${Name}="
    $environmentMatches = @(Get-Content -LiteralPath $environmentPath | Where-Object {
        $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
    })
    if ($environmentMatches.Count -gt 1) {
        throw "Runner .env contains duplicate '$Name' entries."
    }
    if ($environmentMatches.Count -eq 1) {
        return $environmentMatches[0].Substring($prefix.Length)
    }
    return $null
}

function Get-RunnerEnvironmentValue {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][string]$Name
    )

    $processValue = [Environment]::GetEnvironmentVariable($Name, "Process")
    if (-not [string]::IsNullOrWhiteSpace($processValue)) {
        return $processValue
    }
    return Get-RunnerEnvironmentFileValue -Plan $Plan -Name $Name
}

function Get-SteamworksSdkEvidence {
    param([Parameter(Mandatory = $true)]$Plan)

    $root = [string](Get-RunnerEnvironmentValue -Plan $Plan -Name "STEAMWORKS_SDK_ROOT")
    if ([string]::IsNullOrWhiteSpace($root)) {
        return $null
    }
    $root = [IO.Path]::GetFullPath($root)
    Assert-SteamworksSdkIsolation -Plan $Plan -SdkRoot $root
    $header = Join-Path $root "public\steam\steam_api.h"
    $library = Join-Path $root "redistributable_bin\win64\steam_api64.dll"
    if ((Test-Path -LiteralPath $header -PathType Leaf) -and
        (Test-Path -LiteralPath $library -PathType Leaf)) {
        return $root
    }
    return $null
}

function Assert-CurrentRunnerProcessLineage {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$Identity,
        [Parameter(Mandatory = $true)]$Service
    )

    Assert-Windows
    $null = Assert-RunnerServiceOwnership -Plan $Plan -Service $Service
    $escapedServiceName = ([string]$Identity.service_name).Replace("'", "''")
    $serviceRecord = Get-CimInstance Win32_Service `
        -Filter "Name='$escapedServiceName'" `
        -ErrorAction Stop
    if (-not $serviceRecord -or [uint32]$serviceRecord.ProcessId -eq 0) {
        throw "Exact runner service does not expose a live process identity."
    }

    $expectedWorker = Resolve-RunnerCanonicalPath -Path (
        Join-RunnerPath -Root $Plan.runner_root -Child "bin\Runner.Worker.exe"
    )
    $serviceProcessId = [uint32]$serviceRecord.ProcessId
    $currentProcessId = [uint32]$PID
    $visited = [Collections.Generic.HashSet[uint32]]::new()
    $workerFound = $false
    $serviceFound = $false
    for ($depth = 0; $depth -lt 64 -and $currentProcessId -ne 0; $depth += 1) {
        if (-not $visited.Add($currentProcessId)) {
            throw "Current process ancestry contains a cycle."
        }
        $processRecord = Get-CimInstance Win32_Process `
            -Filter "ProcessId=$currentProcessId" `
            -ErrorAction Stop
        if (-not $processRecord) {
            throw "Current process ancestry ended before reaching the exact runner service."
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$processRecord.ExecutablePath)) {
            $processExecutable = Resolve-RunnerCanonicalPath -Path (
                [string]$processRecord.ExecutablePath
            )
            if ($processExecutable.Equals($expectedWorker, [StringComparison]::OrdinalIgnoreCase)) {
                $workerFound = $true
            }
        }
        if ($currentProcessId -eq $serviceProcessId) {
            $serviceFound = $true
            break
        }
        $currentProcessId = [uint32]$processRecord.ParentProcessId
    }
    if (-not $workerFound -or -not $serviceFound) {
        throw ("Current process is not a descendant of the pinned Runner.Worker.exe and " +
            "exact Windows service process.")
    }
    return "process lineage reaches pinned Runner.Worker.exe and service PID $serviceProcessId"
}

function Get-CurrentRunnerJobEvidence {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$Identity,
        [Parameter(Mandatory = $true)]$Service
    )

    $requirements = @(
        [ordered]@{ name = "GITHUB_ACTIONS"; expected = "true" },
        [ordered]@{ name = "GITHUB_REPOSITORY"; expected = [string]$Plan.repository },
        [ordered]@{ name = "RUNNER_NAME"; expected = [string]$Plan.runner_name },
        [ordered]@{ name = "RUNNER_OS"; expected = "Windows" },
        [ordered]@{ name = "RUNNER_ARCH"; expected = "X64" }
    )
    foreach ($requirement in $requirements) {
        $actual = [Environment]::GetEnvironmentVariable($requirement.name, "Process")
        if ([string]::IsNullOrWhiteSpace($actual) -or $actual -ine $requirement.expected) {
            throw ("Current-runner-job validation requires {0}='{1}', got '{2}'." -f
                $requirement.name, $requirement.expected, $actual)
        }
    }
    $lineage = Assert-CurrentRunnerProcessLineage `
        -Plan $Plan `
        -Identity $Identity `
        -Service $Service
    return ("verified current GitHub Actions service job on {0} ({1}/{2}) for {3}; {4}" -f
        $env:RUNNER_NAME, $env:RUNNER_OS, $env:RUNNER_ARCH,
        $env:GITHUB_REPOSITORY, $lineage)
}

function Get-HostCapabilityReport {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [switch]$CurrentRunnerJob
    )

    Assert-Windows
    $capabilities = [Collections.Generic.List[object]]::new()

    $gitPath = Get-ApplicationPath -Names @("git.exe", "git")
    $gitEvidence = if ($gitPath) {
        Get-ApplicationEvidence -Path $gitPath -Arguments @("--version")
    } else {
        $null
    }
    $capabilities.Add((Get-CapabilityResult -Id "git" `
        -Status $(if ($gitEvidence) { "available" } else { "missing" }) `
        -Detail $(if ($gitEvidence) { $gitEvidence } else { "Git is not callable from the service environment." })))

    $pwshPath = Get-ApplicationPath -Names @("pwsh.exe", "pwsh")
    $pwshAvailable = $pwshPath -and $PSVersionTable.PSVersion.Major -ge 7
    $capabilities.Add((Get-CapabilityResult -Id "powershell_7" `
        -Status $(if ($pwshAvailable) { "available" } else { "missing" }) `
        -Detail $(if ($pwshAvailable) { "$pwshPath ($($PSVersionTable.PSVersion))" } else { "Run Doctor from PowerShell 7 or newer." })))

    try {
        $runnerIdentity = Get-RunnerIdentity -Plan $Plan -ValidateRemote -VerifyDistribution
        $runnerService = Get-Service -Name $runnerIdentity.service_name -ErrorAction SilentlyContinue
        $jobEvidence = if ($CurrentRunnerJob -and $runnerService) {
            Get-CurrentRunnerJobEvidence `
                -Plan $Plan `
                -Identity $runnerIdentity `
                -Service $runnerService
        } else {
            $null
        }
        if ($runnerService -and $runnerService.Status -eq "Running") {
            $serviceOwnership = Assert-RunnerServiceOwnership `
                -Plan $Plan `
                -Service $runnerService
            $runnerDetail = ("{0} ({1}); {2}; version {3}; SHA-256 {4}" -f
                $runnerIdentity.service_name,
                $runnerService.Status,
                $serviceOwnership.image_path,
                $runnerIdentity.runner_binary.version,
                $runnerIdentity.runner_binary.sha256)
            if ($jobEvidence) {
                $runnerDetail += "; $jobEvidence"
            }
            $runnerStatus = "available"
        } elseif ($runnerService) {
            $runnerDetail = "$($runnerIdentity.service_name) ($($runnerService.Status)); restart the service."
            $runnerStatus = "missing"
        } else {
            $runnerDetail = "Exact configured runner service is not installed."
            $runnerStatus = "missing"
        }
    } catch {
        $runnerDetail = $_.Exception.Message
        $runnerStatus = "missing"
    }
    $capabilities.Add((Get-CapabilityResult -Id "github_actions_runner" `
        -Status $runnerStatus -Detail $runnerDetail))

    $msvcPath = Get-VisualStudioEvidence
    $capabilities.Add((Get-CapabilityResult -Id "visual_studio_2022_msvc_x64" `
        -Status $(if ($msvcPath) { "available" } else { "missing" }) `
        -Detail $(if ($msvcPath) { $msvcPath } else { "VS 2022 MSVC x64 tools were not found through vswhere." })))

    $sdkPath = Get-WindowsSdkEvidence
    $capabilities.Add((Get-CapabilityResult -Id "windows_sdk_x64" `
        -Status $(if ($sdkPath) { "available" } else { "missing" }) `
        -Detail $(if ($sdkPath) { $sdkPath } else { "An x64 Windows 10/11 SDK library was not found." })))

    foreach ($commandRequirement in @(
        [ordered]@{ id = "cmake"; names = @("cmake.exe", "cmake"); arguments = @("--version") },
        [ordered]@{ id = "ninja"; names = @("ninja.exe", "ninja"); arguments = @("--version") },
        [ordered]@{ id = "dotnet_sdk"; names = @("dotnet.exe", "dotnet"); arguments = @("--list-sdks") },
        [ordered]@{ id = "java_runtime"; names = @("java.exe", "java"); arguments = @("-version") }
    )) {
        $path = Get-ApplicationPath -Names $commandRequirement.names
        $evidence = if ($path) {
            Get-ApplicationEvidence -Path $path -Arguments $commandRequirement.arguments
        } else {
            $null
        }
        $capabilities.Add((Get-CapabilityResult -Id $commandRequirement.id `
            -Status $(if ($evidence) { "available" } else { "missing" }) `
            -Detail $(if ($evidence) { $evidence } else { "$($commandRequirement.id) is not callable with the required capability." })))
    }

    $pythonEvidence = Get-PythonEvidence
    $capabilities.Add((Get-CapabilityResult -Id "python_3" `
        -Status $(if ($pythonEvidence) { "available" } else { "missing" }) `
        -Detail $(if ($pythonEvidence) { $pythonEvidence } else { "A callable Python 3 runtime was not found." })))

    $nodePath = Get-ApplicationPath -Names @("node.exe", "node")
    $packageManagerPath = Get-ApplicationPath -Names @(
        "npm.cmd", "pnpm.cmd", "yarn.cmd", "corepack.cmd", "npm", "pnpm", "yarn", "corepack"
    )
    $nodeEvidence = if ($nodePath) {
        Get-ApplicationEvidence -Path $nodePath -Arguments @("--version")
    } else {
        $null
    }
    $packageManagerEvidence = if ($packageManagerPath) {
        Get-ApplicationEvidence -Path $packageManagerPath -Arguments @("--version")
    } else {
        $null
    }
    $nodeAvailable = $nodeEvidence -and $packageManagerEvidence
    $capabilities.Add((Get-CapabilityResult -Id "node_package_manager" `
        -Status $(if ($nodeAvailable) { "available" } else { "missing" }) `
        -Detail $(if ($nodeAvailable) { "$nodeEvidence; $packageManagerEvidence" } else { "Node.js and at least one callable package manager must both be on PATH." })))

    $rustcPath = Get-ApplicationPath -Names @("rustc.exe", "rustc")
    $cargoPath = Get-ApplicationPath -Names @("cargo.exe", "cargo")
    $rustcEvidence = if ($rustcPath) {
        Get-ApplicationEvidence -Path $rustcPath -Arguments @("--version")
    } else {
        $null
    }
    $cargoEvidence = if ($cargoPath) {
        Get-ApplicationEvidence -Path $cargoPath -Arguments @("--version")
    } else {
        $null
    }
    $rustAvailable = $rustcEvidence -and $cargoEvidence
    $capabilities.Add((Get-CapabilityResult -Id "rust_toolchain" `
        -Status $(if ($rustAvailable) { "available" } else { "missing" }) `
        -Detail $(if ($rustAvailable) { "$rustcEvidence; $cargoEvidence" } else { "rustc and cargo must both be callable from the service environment." })))

    $archivePath = Get-ArchiveInspectorEvidence
    $capabilities.Add((Get-CapabilityResult -Id "archive_inspector" `
        -Status $(if ($archivePath) { "available" } else { "missing" }) `
        -Detail $(if ($archivePath) { $archivePath } else { "PeaZip or 7-Zip was not found." })))

    $adapters = @()
    try {
        $adapters = @(Get-CimInstance Win32_VideoController -ErrorAction Stop)
        $driverDetail = ($adapters | ForEach-Object {
            "$($_.Name) driver $($_.DriverVersion)"
        }) -join "; "
    } catch {
        $driverDetail = "Graphics adapter and driver inventory could not be read."
    }
    $capabilities.Add((Get-CapabilityResult -Id "graphics_driver_inventory" `
        -Status $(if ($adapters.Count -gt 0) { "available" } else { "missing" }) `
        -Detail $driverDetail))
    $capabilities.Add((Get-CapabilityResult -Id "graphics_driver_current" `
        -Status "manual_required" `
        -Detail "Compare the recorded driver with the current hardware-vendor release."))
    $capabilities.Add((Get-CapabilityResult -Id "interactive_desktop_1920x1080" `
        -Status "manual_required" `
        -Detail "Verify a logged-in interactive desktop session at 1920x1080 or greater; a Windows service cannot attest it."))

    $steamPath = Get-SteamClientEvidence
    $capabilities.Add((Get-CapabilityResult -Id "steam_client" `
        -Status $(if ($steamPath) { "available" } else { "missing" }) `
        -Detail $(if ($steamPath) { $steamPath } else { "Steam client installation was not found." })))
    $capabilities.Add((Get-CapabilityResult -Id "steam_interactive_session" `
        -Status "manual_required" `
        -Detail "Verify Steam launch/login/offline behavior in the logged-in desktop session, not the runner service."))

    try {
        $steamworksPath = Get-SteamworksSdkEvidence -Plan $Plan
        $steamworksDetail = if ($steamworksPath) {
            $steamworksPath
        } else {
            "Set STEAMWORKS_SDK_ROOT to an external SDK root containing public and win64 redistributable files."
        }
        $steamworksStatus = if ($steamworksPath) { "available" } else { "missing" }
    } catch {
        $steamworksStatus = "missing"
        $steamworksDetail = $_.Exception.Message
    }
    $capabilities.Add((Get-CapabilityResult -Id "steamworks_sdk_external" `
        -Status $steamworksStatus -Detail $steamworksDetail))

    $attestation = Get-RunnerReadinessAttestation `
        -Capabilities @($capabilities) `
        -RequiredCapabilities @($Plan.required_capabilities) `
        -CurrentRunnerJob:$CurrentRunnerJob
    $manual = @($capabilities | Where-Object {
        $_.status -eq "manual_required" -and $_.id -in $Plan.required_capabilities
    } | ForEach-Object { $_.id })
    return [ordered]@{
        schema_version = 2
        repository = $Plan.repository
        runner_name = $Plan.runner_name
        required_capabilities = @($Plan.required_capabilities)
        readiness_scope = $attestation.scope
        automated_ready = $attestation.automated_ready
        missing = $attestation.missing
        manual_checks_required = $manual
        capabilities = @($capabilities)
    }
}

function Get-EphemeralRunnerToken {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [ValidateSet("registration")][string]$Kind
    )

    $gh = Get-ApplicationPath -Names @("gh.exe", "gh")
    if (-not $gh) {
        throw "GitHub CLI is required. Install gh and authenticate before retrying."
    }
    $lines = @(& $gh api --hostname github.com --method POST `
        "repos/$($Plan.repository)/actions/runners/registration-token" --jq ".token")
    if ($LASTEXITCODE -ne 0 -or $lines.Count -ne 1 -or [string]::IsNullOrWhiteSpace($lines[0])) {
        throw "GitHub did not return one short-lived $Kind token for '$($Plan.repository)'."
    }
    return ([string]$lines[0]).Trim()
}

function Get-RemoteRunnerInventory {
    param([Parameter(Mandatory = $true)]$Plan)

    $gh = Get-ApplicationPath -Names @("gh.exe", "gh")
    if (-not $gh) {
        throw "GitHub CLI is required. Install gh and authenticate before retrying."
    }
    $jsonLines = @(& $gh api --hostname github.com --paginate --slurp `
        "repos/$($Plan.repository)/actions/runners?per_page=100")
    if ($LASTEXITCODE -ne 0 -or $jsonLines.Count -eq 0) {
        throw "GitHub runner inventory failed for '$($Plan.repository)'."
    }
    $pages = @(($jsonLines -join "`n") | ConvertFrom-Json)
    return @($pages | ForEach-Object { $_.runners })
}

function Get-RemoteRunnerByExactName {
    param([Parameter(Mandatory = $true)]$Plan)

    $records = @(Get-RemoteRunnerInventory -Plan $Plan | Where-Object {
        [string]$_.name -ieq [string]$Plan.runner_name
    })
    if ($records.Count -gt 1) {
        throw "GitHub returned duplicate exact-name runners for '$($Plan.runner_name)'."
    }
    return @($records)
}

function Get-RemoteRunnerById {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][uint64]$AgentId
    )

    return @(Get-RemoteRunnerInventory -Plan $Plan | Where-Object {
        [uint64]$_.id -eq $AgentId
    })
}

function Get-RemoteRunnerLabelSet {
    param([Parameter(Mandatory = $true)]$RemoteRunner)
    return @($RemoteRunner.labels | ForEach-Object { [string]$_.name })
}

function Test-LabelPresent {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Labels,
        [Parameter(Mandatory = $true)][string]$Expected
    )
    return $null -ne ($Labels | Where-Object {
        $_.Equals($Expected, [StringComparison]::OrdinalIgnoreCase)
    } | Select-Object -First 1)
}

function Assert-RemoteRunnerIdentity {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][uint64]$AgentId,
        [string]$RequiredAttemptLabel,
        [string]$PermittedAttemptLabel,
        [switch]$RequireDesiredLabels
    )

    if ($AgentId -eq 0) {
        throw "Remote runner validation requires a nonzero immutable AgentId."
    }
    $records = @(Get-RemoteRunnerById -Plan $Plan -AgentId $AgentId)
    if ($records.Count -eq 0) {
        throw "GitHub runner AgentId '$AgentId' is not registered for '$($Plan.repository)'."
    }
    if ($records.Count -ne 1) {
        throw "GitHub returned duplicate records for immutable runner AgentId '$AgentId'."
    }

    $remote = $records[0]
    if (-not ([string]$remote.name).Equals(
        [string]$Plan.runner_name,
        [StringComparison]::OrdinalIgnoreCase
    )) {
        throw "GitHub runner AgentId '$AgentId' is named '$($remote.name)', not '$($Plan.runner_name)'."
    }
    if ([string]$remote.os -ine "Windows") {
        throw "GitHub runner AgentId '$AgentId' reports OS '$($remote.os)', not 'Windows'."
    }
    $labels = @(Get-RemoteRunnerLabelSet -RemoteRunner $remote)
    $foldedLabels = @($labels | ForEach-Object { $_.ToLowerInvariant() })
    if (($foldedLabels | Sort-Object -Unique).Count -ne $labels.Count) {
        throw "GitHub runner AgentId '$AgentId' contains case-insensitive duplicate labels."
    }
    foreach ($stable in @(
        [ordered]@{ name = "self-hosted"; type = "read-only" },
        [ordered]@{ name = "Windows"; type = "read-only" },
        [ordered]@{ name = "X64"; type = "read-only" },
        [ordered]@{ name = $Plan.ownership_label; type = "custom" }
    )) {
        $matchingStable = @($remote.labels | Where-Object {
            ([string]$_.name).Equals([string]$stable.name, [StringComparison]::OrdinalIgnoreCase) -and
            ([string]$_.type).Equals([string]$stable.type, [StringComparison]::OrdinalIgnoreCase)
        })
        if ($matchingStable.Count -ne 1) {
            throw "GitHub runner AgentId '$AgentId' lacks stable ownership label '$($stable.name)'."
        }
    }
    $requiredAttemptPresent = (
        -not [string]::IsNullOrWhiteSpace($RequiredAttemptLabel) -and
        (Test-LabelPresent -Labels $labels -Expected $RequiredAttemptLabel)
    )
    if (-not [string]::IsNullOrWhiteSpace($RequiredAttemptLabel) -and
        -not $requiredAttemptPresent) {
        throw "GitHub runner AgentId '$AgentId' does not carry owned attempt label '$RequiredAttemptLabel'."
    }
    $permittedAttemptPresent = (
        -not [string]::IsNullOrWhiteSpace($PermittedAttemptLabel) -and
        (Test-LabelPresent -Labels $labels -Expected $PermittedAttemptLabel)
    )
    $desiredLabelsMatch = $remote.labels.Count -eq $Plan.labels.Count
    if ($desiredLabelsMatch) {
        for ($index = 0; $index -lt $Plan.labels.Count; $index += 1) {
            $desiredType = if ($index -lt 3) { "read-only" } else { "custom" }
            $matches = @($remote.labels | Where-Object {
                ([string]$_.name).Equals([string]$Plan.labels[$index], [StringComparison]::OrdinalIgnoreCase) -and
                ([string]$_.type).Equals($desiredType, [StringComparison]::OrdinalIgnoreCase)
            })
            if ($matches.Count -ne 1) {
                $desiredLabelsMatch = $false
                break
            }
        }
    }
    if (-not $RequireDesiredLabels -and
        [string]::IsNullOrWhiteSpace($RequiredAttemptLabel) -and
        [string]::IsNullOrWhiteSpace($PermittedAttemptLabel)) {
        return [ordered]@{
            agent_id = [uint64]$remote.id
            name = [string]$remote.name
            os = [string]$remote.os
            status = [string]$remote.status
            busy = [bool]$remote.busy
            labels = $labels
            desired_labels = $desiredLabelsMatch
        }
    }
    $expectedLabels = [Collections.Generic.List[object]]::new()
    for ($index = 0; $index -lt $Plan.labels.Count; $index += 1) {
        $expectedLabels.Add([ordered]@{
            name = [string]$Plan.labels[$index]
            type = $(if ($index -lt 3) { "read-only" } else { "custom" })
        })
    }
    if ($requiredAttemptPresent) {
        $expectedLabels.Add([ordered]@{ name = $RequiredAttemptLabel; type = "custom" })
    } elseif ($permittedAttemptPresent) {
        $expectedLabels.Add([ordered]@{ name = $PermittedAttemptLabel; type = "custom" })
    }
    if ($remote.labels.Count -ne $expectedLabels.Count) {
        throw ("GitHub runner AgentId '$AgentId' label set is not exact: expected " +
            "$($expectedLabels.Count), got $($remote.labels.Count).")
    }
    foreach ($expected in $expectedLabels) {
        $matchingLabels = @($remote.labels | Where-Object {
            ([string]$_.name).Equals([string]$expected.name, [StringComparison]::OrdinalIgnoreCase) -and
            ([string]$_.type).Equals([string]$expected.type, [StringComparison]::OrdinalIgnoreCase)
        })
        if ($matchingLabels.Count -ne 1) {
            throw ("GitHub runner AgentId '$AgentId' must carry exactly one label " +
                "'$($expected.name)' of type '$($expected.type)'.")
        }
    }

    return [ordered]@{
        agent_id = [uint64]$remote.id
        name = [string]$remote.name
        os = [string]$remote.os
        status = [string]$remote.status
        busy = [bool]$remote.busy
        labels = $labels
        desired_labels = $true
    }
}

function Assert-RunnerNameAvailable {
    param([Parameter(Mandatory = $true)]$Plan)

    $expectedServiceName = Get-ExpectedServiceName -Plan $Plan
    if (Get-Service -Name $expectedServiceName -ErrorAction SilentlyContinue) {
        throw "Windows service name collision: '$expectedServiceName' already exists."
    }
    $remote = @(Get-RemoteRunnerByExactName -Plan $Plan)
    if ($remote.Count -ne 0) {
        throw "GitHub runner name collision: '$($Plan.runner_name)' is already registered."
    }
}

function Get-ConfigurationAttemptPath {
    param([Parameter(Mandatory = $true)]$Plan)
    return Join-RunnerPath -Root $Plan.runner_root -Child ".runner-tools-attempt.json"
}

function Get-ConfigurationAttemptMarker {
    param([Parameter(Mandatory = $true)]$Plan)

    $path = Get-ConfigurationAttemptPath -Plan $Plan
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return $null
    }
    $null = Assert-RunnerConfigurationFileIdentity `
        -Plan $Plan `
        -Path $path `
        -RequireProtected:($Action -ne "Inspect")
    $marker = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $attemptId = [Guid]::Empty
    $validAttemptId = [Guid]::TryParse([string]$marker.attempt_id, [ref]$attemptId)
    $operation = [string]$marker.operation
    $expectedAttemptLabel = if ($validAttemptId) {
        "runner-tools-attempt-$($attemptId.ToString('N'))"
    } else {
        ""
    }
    $agentId = [uint64]$marker.agent_id
    $bootstrapMarker = Get-BootstrapMarker -Plan $Plan
    $valid = (
        ([int]$marker.schema_version -eq 2) -and
        ([string]$marker.repository -ceq [string]$Plan.repository) -and
        ([string]$marker.runner_name -ceq [string]$Plan.runner_name) -and
        ([string]$marker.artifact_sha256 -ceq
            [string]$bootstrapMarker.runner_artifact.sha256) -and
        $validAttemptId -and
        ($attemptId -ne [Guid]::Empty) -and
        ($operation -in @("configure", "remove")) -and
        (($operation -ne "configure") -or
            ([string]$marker.attempt_label -ceq $expectedAttemptLabel))
    )
    if (-not $valid) {
        throw "Configuration-attempt marker is invalid or does not match this exact plan."
    }
    return [ordered]@{
        operation = $operation
        attempt_id = $attemptId
        attempt_label = [string]$marker.attempt_label
        agent_id = $agentId
    }
}

function Test-ConfigurationAttemptMarker {
    param([Parameter(Mandatory = $true)]$Plan)

    try {
        $marker = Get-ConfigurationAttemptMarker -Plan $Plan
    } catch {
        return $false
    }
    return $null -ne $marker
}

function Write-ConfigurationAttemptMarker {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [ValidateSet("configure", "remove")][string]$Operation = "configure",
        [uint64]$AgentId = 0
    )

    $attemptId = [Guid]::NewGuid()
    $attemptLabel = if ($Operation -eq "configure") {
        "runner-tools-attempt-$($attemptId.ToString('N'))"
    } else {
        ""
    }
    $bootstrapMarker = Get-BootstrapMarker -Plan $Plan
    $marker = [ordered]@{
        schema_version = 2
        repository = $Plan.repository
        runner_name = $Plan.runner_name
        artifact_sha256 = $bootstrapMarker.runner_artifact.sha256
        operation = $Operation
        attempt_id = $attemptId.ToString("D")
        attempt_label = $attemptLabel
        agent_id = $AgentId
    } | ConvertTo-Json
    Write-JsonAtomically `
        -Path (Get-ConfigurationAttemptPath -Plan $Plan) `
        -Text ($marker + "`n") `
        -ServiceSid $Plan.service_sid `
        -ProtectBeforePublish
    return Get-ConfigurationAttemptMarker -Plan $Plan
}

function Set-ConfigurationAttemptAgentId {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level Install action gates this owned marker update with ShouldProcess."
    )]
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][uint64]$AgentId
    )

    $path = Get-ConfigurationAttemptPath -Plan $Plan
    $marker = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    $marker.agent_id = $AgentId
    Write-JsonAtomically `
        -Path $path `
        -Text (($marker | ConvertTo-Json) + "`n") `
        -ServiceSid $Plan.service_sid `
        -ProtectBeforePublish
    return Get-ConfigurationAttemptMarker -Plan $Plan
}

function Get-RunnerConfigurationFile {
    param([Parameter(Mandatory = $true)]$Plan)

    return @(
        ".runner",
        ".runner_migrated",
        ".credentials",
        ".credentials_migrated",
        ".credentials_rsaparams",
        ".credential_store",
        ".certificates",
        ".options",
        ".setup_info",
        ".service",
        ".runner-tools-environment-applied.json"
    ) | ForEach-Object { Join-RunnerPath -Root $Plan.runner_root -Child $_ }
}

function Get-RunnerProtectedConfigurationFile {
    param([Parameter(Mandatory = $true)]$Plan)

    return @(
        @(Get-RunnerConfigurationFile -Plan $Plan) +
        @(
            (Join-RunnerPath -Root $Plan.runner_root -Child ".env"),
            (Get-ConfigurationAttemptPath -Plan $Plan)
        )
    )
}

function Assert-RunnerConfigurationStateProtection {
    param([Parameter(Mandatory = $true)]$Plan)

    foreach ($path in Get-RunnerProtectedConfigurationFile -Plan $Plan) {
        if (Test-Path -LiteralPath $path) {
            $null = Assert-RunnerConfigurationFileIdentity `
                -Plan $Plan `
                -Path $path `
                -RequireProtected
        }
    }
}

function Repair-RunnerConfigurationStateProtection {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The owning Install/recovery action gates exact configuration ACL repair."
    )]
    param([Parameter(Mandatory = $true)]$Plan)

    $changed = $false
    foreach ($path in Get-RunnerProtectedConfigurationFile -Plan $Plan) {
        if (-not (Test-Path -LiteralPath $path)) {
            continue
        }
        $null = Assert-RunnerConfigurationFileIdentity -Plan $Plan -Path $path
        $protected = $true
        try {
            Assert-RunnerPathProtection -Path $path -ServiceSid $Plan.service_sid
        } catch {
            $protected = $false
        }
        if (-not $protected) {
            Set-RunnerPathProtection -Path $path -ServiceSid $Plan.service_sid
            $changed = $true
        }
        $null = Assert-RunnerConfigurationFileIdentity `
            -Plan $Plan `
            -Path $path `
            -RequireProtected
    }
    return [bool]$changed
}

function Protect-RunnerConfigurationState {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The owning fresh Install action restores exact ACLs after runner configuration."
    )]
    param([Parameter(Mandatory = $true)]$Plan)

    $marker = Get-BootstrapMarker -Plan $Plan
    Assert-RunnerDistributionIntegrity -Plan $Plan -Marker $marker

    $null = Repair-RunnerConfigurationStateProtection -Plan $Plan
    $null = Initialize-RunnerWritableDirectories -Plan $Plan
}

function Clear-RunnerConfiguration {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The owning Install/Remove action gates cleanup of exact known runner files."
    )]
    param([Parameter(Mandatory = $true)]$Plan)

    foreach ($path in Get-RunnerConfigurationFile -Plan $Plan) {
        if (Test-Path -LiteralPath $path) {
            $null = Assert-RunnerConfigurationFileIdentity `
                -Plan $Plan `
                -Path $path `
                -RequireProtected
            Remove-Item -LiteralPath $path -Force
        }
    }
}

function Remove-RemoteRunnerByOwnedId {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level Install action gates exact-attempt rollback with ShouldProcess."
    )]
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][uint64]$AgentId
    )

    $gh = Get-ApplicationPath -Names @("gh.exe", "gh")
    if (-not $gh) {
        throw "GitHub CLI is required. Install gh and authenticate before retrying."
    }
    & $gh api --hostname github.com --method DELETE `
        "repos/$($Plan.repository)/actions/runners/$AgentId"
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to remove owned GitHub runner AgentId '$AgentId'."
    }
}

function Set-ExactRemoteRunnerLabelSet {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level Install action gates this owned remote-label update with ShouldProcess."
    )]
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][uint64]$AgentId
    )

    $payload = [ordered]@{
        labels = @($Plan.labels | Select-Object -Skip 3)
    } | ConvertTo-Json
    $gh = Get-ApplicationPath -Names @("gh.exe", "gh")
    if (-not $gh) {
        throw "GitHub CLI is required. Install gh and authenticate before retrying."
    }
    $output = @($payload | & $gh api --hostname github.com --method PUT `
        "repos/$($Plan.repository)/actions/runners/$AgentId/labels" --input -)
    if ($LASTEXITCODE -ne 0 -or $output.Count -eq 0) {
        throw "Failed to replace custom labels for owned GitHub runner AgentId '$AgentId'."
    }
}

function Get-AttemptOwnedRemoteRunner {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$Marker
    )

    if ($Marker.operation -ne "configure" -or
        [string]::IsNullOrWhiteSpace($Marker.attempt_label)) {
        return @()
    }
    $records = @(Get-RemoteRunnerByExactName -Plan $Plan | Where-Object {
        $labels = @(Get-RemoteRunnerLabelSet -RemoteRunner $_)
        Test-LabelPresent -Labels $labels -Expected $Marker.attempt_label
    })
    if ($records.Count -gt 1) {
        throw "GitHub returned duplicate runners carrying owned attempt label '$($Marker.attempt_label)'."
    }
    return @($records)
}

function Reset-PartialRunnerConfiguration {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level Install action gates exact-attempt rollback with ShouldProcess."
    )]
    param([Parameter(Mandatory = $true)]$Plan)

    $null = Get-BootstrapMarker -Plan $Plan
    if (-not (Test-ConfigurationAttemptMarker -Plan $Plan)) {
        throw "Partial runner recovery requires exact bootstrap and configuration-attempt markers."
    }
    $marker = Get-ConfigurationAttemptMarker -Plan $Plan
    Protect-RunnerConfigurationState -Plan $Plan

    $settingsPath = Join-RunnerPath -Root $Plan.runner_root -Child ".runner"
    $settingsIdentity = $null
    if (Test-Path -LiteralPath $settingsPath -PathType Leaf) {
        $settingsIdentity = Get-RunnerSettingsIdentity `
            -Plan $Plan `
            -AllowMalformedConfigurationAttempt
        if ($settingsIdentity -and
            $marker.agent_id -ne 0 -and
            $marker.agent_id -ne $settingsIdentity.agent_id) {
            throw "Configuration-attempt AgentId does not match local runner settings."
        }
    }
    $servicePath = Join-RunnerPath -Root $Plan.runner_root -Child ".service"
    $ownsService = Test-Path -LiteralPath $servicePath -PathType Leaf
    if ($ownsService) {
        $null = Assert-RunnerConfigurationFileIdentity `
            -Plan $Plan `
            -Path $servicePath `
            -RequireProtected
        $recordedService = (Get-Content -LiteralPath $servicePath -Raw).Trim()
        $expectedService = Get-ExpectedServiceName -Plan $Plan
        if (-not $recordedService.Equals($expectedService, [StringComparison]::OrdinalIgnoreCase)) {
            throw "Partial runner service marker does not match '$expectedService'."
        }
    }

    $expectedService = Get-ExpectedServiceName -Plan $Plan
    $service = Get-Service -Name $expectedService -ErrorAction SilentlyContinue
    if ($service -and ($ownsService -or $settingsIdentity)) {
        $null = Assert-RunnerServiceOwnership `
            -Plan $Plan `
            -Service $service `
            -AllowDisabledServiceSid
        if ((Get-RunnerServiceSidType -ServiceName $expectedService) -eq 0) {
            Set-RunnerServiceSidType -ServiceName $expectedService
        }
        $null = Assert-RunnerServiceOwnership -Plan $Plan -Service $service
    }
    $ownedAgentId = if ($settingsIdentity) {
        [uint64]$settingsIdentity.agent_id
    } else {
        [uint64]$marker.agent_id
    }
    $removeRemote = $false
    if ($ownedAgentId -ne 0) {
        $remote = @(Get-RemoteRunnerById -Plan $Plan -AgentId $ownedAgentId)
        if ($remote.Count -gt 0) {
            $null = Assert-RemoteRunnerIdentity `
                -Plan $Plan `
                -AgentId $ownedAgentId `
                -PermittedAttemptLabel $marker.attempt_label
            $removeRemote = $true
        }
    } else {
        $attemptOwned = @(Get-AttemptOwnedRemoteRunner -Plan $Plan -Marker $marker)
        if ($attemptOwned.Count -eq 1) {
            $ownedAgentId = [uint64]$attemptOwned[0].id
            $null = Assert-RemoteRunnerIdentity `
                -Plan $Plan `
                -AgentId $ownedAgentId `
                -RequiredAttemptLabel $marker.attempt_label
            $removeRemote = $true
        }
    }

    # All local and remote ownership evidence is now resolved. Nothing above
    # this boundary may stop a service, delete a registration, or clear files.
    Protect-RunnerConfigurationState -Plan $Plan
    if ($settingsIdentity) {
        $freshSettingsIdentity = Get-RunnerSettingsIdentity -Plan $Plan
        if ($freshSettingsIdentity.agent_id -ne $settingsIdentity.agent_id -or
            $freshSettingsIdentity.runner_name -cne $settingsIdentity.runner_name) {
            throw "Runner settings identity changed before partial-recovery mutation."
        }
    }
    if ($ownsService) {
        $null = Assert-RunnerConfigurationFileIdentity `
            -Plan $Plan `
            -Path $servicePath `
            -RequireProtected
        $freshRecordedService = (Get-Content -LiteralPath $servicePath -Raw).Trim()
        if (-not $freshRecordedService.Equals(
            $expectedService,
            [StringComparison]::OrdinalIgnoreCase
        )) {
            throw "Partial runner service marker changed before recovery mutation."
        }
    }
    if ($service -and ($ownsService -or $settingsIdentity)) {
        if ($service.Status -ne "Stopped") {
            Stop-Service -Name $expectedService -Force
        }
        Remove-Service -Name $expectedService
    }
    if ($removeRemote) {
        Remove-RemoteRunnerByOwnedId -Plan $Plan -AgentId $ownedAgentId
    }

    Clear-RunnerConfiguration -Plan $Plan
    Complete-RunnerLifecycleAttempt -Plan $Plan
}

function Write-Utf8NoBom {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text
    )
    $encoding = [Text.UTF8Encoding]::new($false)
    [IO.File]::WriteAllText($Path, $Text, $encoding)
}

function Write-JsonAtomically {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text,
        [string]$ServiceSid,
        [switch]$ProtectBeforePublish
    )

    $parent = Split-Path -Parent $Path
    $stage = Join-Path $parent (".runner-tools-json-stage-" + [Guid]::NewGuid().ToString("N"))
    $encoding = [Text.UTF8Encoding]::new($false)
    $bytes = $encoding.GetBytes($Text)
    try {
        $stream = [IO.FileStream]::new(
            $stage,
            [IO.FileMode]::CreateNew,
            [IO.FileAccess]::Write,
            [IO.FileShare]::None,
            4096,
            [IO.FileOptions]::WriteThrough
        )
        try {
            $stream.Write($bytes, 0, $bytes.Length)
            $stream.Flush($true)
        } finally {
            $stream.Dispose()
        }
        if ($ProtectBeforePublish) {
            if ([string]::IsNullOrWhiteSpace($ServiceSid)) {
                throw "Protected atomic JSON publication requires the runner service SID."
            }
            Set-RunnerPathProtection -Path $stage -ServiceSid $ServiceSid
        }
        [IO.File]::Move($stage, $Path, $true)
    } finally {
        if (Test-Path -LiteralPath $stage -PathType Leaf) {
            Remove-Item -LiteralPath $stage -Force
        }
    }
}

function Set-RunnerEnvironmentFile {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level Install action gates its exact runner-local environment update."
    )]
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [AllowNull()][string]$SteamworksRoot
    )

    $environmentPath = Join-RunnerPath -Root $Plan.runner_root -Child ".env"
    $preservedLines = [Collections.Generic.List[string]]::new()
    if (Test-Path -LiteralPath $environmentPath -PathType Leaf) {
        foreach ($line in Get-Content -LiteralPath $environmentPath) {
            if (-not $line.StartsWith("AGENT_TOOLSDIRECTORY=", [StringComparison]::OrdinalIgnoreCase) -and
                -not $line.StartsWith("STEAMWORKS_SDK_ROOT=", [StringComparison]::OrdinalIgnoreCase)) {
                $preservedLines.Add([string]$line)
            }
        }
    }

    $ownedValues = @([string]$Plan.tool_cache, [string]$SteamworksRoot)
    if ($ownedValues | Where-Object { $_ -match '[\r\n]' }) {
        throw "Runner-local environment values must not contain newline characters."
    }
    $lines = [Collections.Generic.List[string]]::new()
    foreach ($line in $preservedLines) {
        $lines.Add($line)
    }
    $lines.Add("AGENT_TOOLSDIRECTORY=$($Plan.tool_cache)")
    if (-not [string]::IsNullOrWhiteSpace($SteamworksRoot)) {
        $lines.Add("STEAMWORKS_SDK_ROOT=$([IO.Path]::GetFullPath($SteamworksRoot))")
    }
    $environmentText = ($lines -join "`n") + "`n"
    if (Test-Path -LiteralPath $environmentPath -PathType Leaf) {
        $existingText = Get-Content -LiteralPath $environmentPath -Raw
        if ($existingText -ceq $environmentText) {
            return $false
        }
    }
    $stagePath = Join-RunnerPath `
        -Root $Plan.runner_root `
        -Child (".runner-tools-env-stage-" + [Guid]::NewGuid().ToString("N"))
    try {
        Write-Utf8NoBom -Path $stagePath -Text $environmentText
        Set-RunnerPathProtection -Path $stagePath -ServiceSid $Plan.service_sid
        [IO.File]::Move($stagePath, $environmentPath, $true)
    } finally {
        if (Test-Path -LiteralPath $stagePath -PathType Leaf) {
            Remove-Item -LiteralPath $stagePath -Force
        }
    }
    return $true
}

function Get-RunnerEnvironmentDigest {
    param([Parameter(Mandatory = $true)]$Plan)

    $path = Join-RunnerPath -Root $Plan.runner_root -Child ".env"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return $null
    }
    $null = Assert-RunnerConfigurationFileIdentity `
        -Plan $Plan `
        -Path $path `
        -RequireProtected:($Action -ne "Inspect")
    return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-AppliedRunnerEnvironmentDigest {
    param([Parameter(Mandatory = $true)]$Plan)

    $path = Join-RunnerPath `
        -Root $Plan.runner_root `
        -Child ".runner-tools-environment-applied.json"
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        return $null
    }
    $null = Assert-RunnerConfigurationFileIdentity `
        -Plan $Plan `
        -Path $path `
        -RequireProtected:($Action -ne "Inspect")
    $marker = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json
    if (([int]$marker.schema_version -ne 1) -or
        ([string]$marker.repository -cne [string]$Plan.repository) -or
        ([string]$marker.runner_name -cne [string]$Plan.runner_name) -or
        ([string]$marker.environment_sha256 -notmatch '^[0-9a-f]{64}$')) {
        throw "Runner applied-environment marker is invalid: '$path'."
    }
    return [string]$marker.environment_sha256
}

function Test-AppliedRunnerEnvironment {
    param([Parameter(Mandatory = $true)]$Plan)

    $desired = [string](Get-RunnerEnvironmentDigest -Plan $Plan)
    $applied = [string](Get-AppliedRunnerEnvironmentDigest -Plan $Plan)
    return (
        -not [string]::IsNullOrWhiteSpace($desired) -and
        $desired -ceq $applied
    )
}

function Set-AppliedRunnerEnvironment {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The owning Install/Restart action publishes this marker only after a successful service reload."
    )]
    param([Parameter(Mandatory = $true)]$Plan)

    $digest = [string](Get-RunnerEnvironmentDigest -Plan $Plan)
    if ([string]::IsNullOrWhiteSpace($digest)) {
        throw "Cannot record an applied runner environment without an .env file."
    }
    $path = Join-RunnerPath `
        -Root $Plan.runner_root `
        -Child ".runner-tools-environment-applied.json"
    $marker = [ordered]@{
        schema_version = 1
        repository = $Plan.repository
        runner_name = $Plan.runner_name
        environment_sha256 = $digest
    } | ConvertTo-Json
    Write-JsonAtomically `
        -Path $path `
        -Text ($marker + "`n") `
        -ServiceSid $Plan.service_sid `
        -ProtectBeforePublish
}

function Assert-RunnerOwnershipProtection {
    param([Parameter(Mandatory = $true)]$Plan)

    $markerPath = Join-RunnerPath -Root $Plan.runner_root -Child ".runner-tools-bootstrap.json"
    if (-not (Test-Path -LiteralPath $Plan.runner_root -PathType Container) -or
        -not (Test-Path -LiteralPath $markerPath -PathType Leaf)) {
        throw "Runner root lacks its stable bootstrap ownership marker: '$($Plan.runner_root)'."
    }
    # Inspect is a cross-platform, non-authorizing identity decoder. Every
    # operation that executes, controls, reports health for, or removes a
    # runner validates the native Windows ACL before trusting this marker.
    if ($Action -eq "Inspect") {
        return
    }
    Assert-RunnerAdministrativeParentProtection -RunnerRoot $Plan.runner_root
    Assert-RunnerPathProtection `
        -Path $Plan.runner_root `
        -ServiceSid $Plan.service_sid
    Assert-RunnerPathProtection `
        -Path $markerPath `
        -ServiceSid $Plan.service_sid
}

function New-RunnerDistributionManifest {
    param([Parameter(Mandatory = $true)][string]$Root)

    $rootPath = [IO.Path]::GetFullPath($Root)
    $entries = [Collections.Generic.List[object]]::new()
    foreach ($item in @(Get-ChildItem -LiteralPath $rootPath -Force -Recurse | Sort-Object FullName)) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Runner archive contains an unsupported reparse point: '$($item.FullName)'."
        }
        if ($item.PSIsContainer -or $item.Name -ceq ".runner-tools-bootstrap.json") {
            continue
        }
        $relative = [IO.Path]::GetRelativePath($rootPath, $item.FullName).Replace('\', '/')
        $entries.Add([ordered]@{
            path = $relative
            size_bytes = [int64]$item.Length
            sha256 = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
        })
    }
    if ($entries.Count -eq 0) {
        throw "Runner archive contains no regular distribution files."
    }
    return $entries.ToArray()
}

function Assert-RunnerDistributionIntegrity {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$Marker
    )

    $definitions = @($Marker.distribution_files)
    if ($definitions.Count -eq 0) {
        throw "Runner bootstrap marker lacks its complete distribution manifest."
    }
    $declared = [Collections.Generic.Dictionary[string, object]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )
    $protectedScopes = [Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )
    foreach ($definition in $definitions) {
        $relative = [string]$definition.path
        if ($relative -notmatch '^[^:/\\]+(?:[/\\][^:/\\]+)*$' -or
            $relative.Replace('\', '/').Split('/') -contains ".." -or
            ([string]$definition.sha256 -notmatch '^[0-9a-f]{64}$') -or
            ([int64]$definition.size_bytes -lt 0)) {
            throw "Runner bootstrap marker contains an unsafe distribution entry: '$relative'."
        }
        if (-not $declared.TryAdd($relative.Replace('\', '/'), $definition)) {
            throw "Runner bootstrap marker contains duplicate distribution path '$relative'."
        }
        $segments = @($relative.Replace('\', '/').Split('/'))
        if ($segments.Count -gt 1) {
            $null = $protectedScopes.Add($segments[0])
        }

        $path = Assert-RunnerDistributionDestination -Plan $Plan -RelativePath $relative
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
            throw "Protected runner distribution file is missing: '$path'."
        }
        $file = Get-Item -LiteralPath $path -Force
        if ($file.Length -ne [int64]$definition.size_bytes) {
            throw "Protected runner distribution file size differs from its manifest: '$path'."
        }
        $hash = (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hash -cne [string]$definition.sha256) {
            throw "Protected runner distribution file SHA-256 differs from its manifest: '$path'."
        }
        Assert-RunnerPathProtection `
            -Path $path `
            -ServiceSid $Plan.service_sid
    }

    foreach ($scope in $protectedScopes) {
        $scopePath = Assert-RunnerDistributionDestination -Plan $Plan -RelativePath $scope
        if (-not (Test-Path -LiteralPath $scopePath -PathType Container)) {
            throw "Protected runner distribution directory is missing: '$scopePath'."
        }
        foreach ($item in @(Get-ChildItem -LiteralPath $scopePath -Force -Recurse)) {
            if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Protected runner distribution contains a reparse point: '$($item.FullName)'."
            }
            Assert-RunnerPathProtection `
                -Path $item.FullName `
                -ServiceSid $Plan.service_sid
            if (-not $item.PSIsContainer) {
                $relative = [IO.Path]::GetRelativePath(
                    $Plan.runner_root,
                    $item.FullName
                ).Replace('\', '/')
                if (-not $declared.ContainsKey($relative)) {
                    throw "Protected runner distribution contains an unmanifested file: '$relative'."
                }
            }
        }
    }
}

function Protect-RunnerDistribution {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The owning Install action gates exact runner distribution ACL publication."
    )]
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$Marker
    )

    $directories = [Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )
    foreach ($definition in @($Marker.distribution_files)) {
        $path = Assert-RunnerDistributionDestination `
            -Plan $Plan `
            -RelativePath ([string]$definition.path)
        Set-RunnerPathProtection `
            -Path $path `
            -ServiceSid $Plan.service_sid
        $parent = Split-Path -Parent $path
        while (-not $parent.Equals(
            [IO.Path]::GetFullPath($Plan.runner_root),
            [StringComparison]::OrdinalIgnoreCase
        )) {
            $null = $directories.Add($parent)
            $parent = Split-Path -Parent $parent
        }
    }
    foreach ($directory in @($directories | Sort-Object Length -Descending)) {
        Set-RunnerPathProtection `
            -Path $directory `
            -ServiceSid $Plan.service_sid
    }
    $markerPath = Join-RunnerPath -Root $Plan.runner_root -Child ".runner-tools-bootstrap.json"
    Set-RunnerPathProtection `
        -Path $markerPath `
        -ServiceSid $Plan.service_sid
    Set-RunnerPathProtection `
        -Path $Plan.runner_root `
        -ServiceSid $Plan.service_sid
    Assert-RunnerOwnershipProtection -Plan $Plan
}

function Read-RunnerBootstrapMarker {
    param([Parameter(Mandatory = $true)]$Plan)

    $markerPath = Join-RunnerPath -Root $Plan.runner_root -Child ".runner-tools-bootstrap.json"
    $marker = Get-Content -LiteralPath $markerPath -Raw | ConvertFrom-Json
    if (
        ([int]$marker.schema_version -ne 5) -or
        ([string]$marker.repository -cne [string]$Plan.repository) -or
        ([string]$marker.runner_name -cne [string]$Plan.runner_name) -or
        ([string]$marker.service_account_sid -cne $networkServiceSid) -or
        ([string]$marker.service_identity_sid -cne [string]$Plan.service_sid) -or
        -not $marker.runner_artifact -or
        @($marker.distribution_files).Count -eq 0
    ) {
        throw "Runner root is not owned by this stable bootstrap identity: '$($Plan.runner_root)'."
    }
    return $marker
}

function Get-BootstrapMarker {
    param([Parameter(Mandatory = $true)]$Plan)

    Assert-RunnerOwnershipProtection -Plan $Plan
    return Read-RunnerBootstrapMarker -Plan $Plan
}

function Get-RunnerWritableDirectory {
    param([Parameter(Mandatory = $true)]$Plan)

    return @(
        [string]$Plan.work_root,
        [string]$Plan.tool_cache,
        (Join-RunnerPath -Root $Plan.runner_root -Child "_diag")
    )
}

function Test-DesiredRunnerArtifact {
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$Marker
    )

    return (
        ([string]$Marker.runner_artifact.version -ceq [string]$Plan.runner_artifact.version) -and
        ([string]$Marker.runner_artifact.sha256 -ceq [string]$Plan.runner_artifact.sha256)
    )
}

function Publish-RunnerDistributionOverlay {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level Install action gates this owned distribution update."
    )]
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][string]$Stage
    )

    $markerName = ".runner-tools-bootstrap.json"
    $priorMarker = Get-BootstrapMarker -Plan $Plan
    $nextMarker = Get-Content -LiteralPath (Join-Path $Stage $markerName) -Raw |
        ConvertFrom-Json
    $items = @(Get-ChildItem -LiteralPath $Stage -Force -Recurse | Sort-Object FullName)
    $priorPaths = [Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )
    foreach ($definition in @($priorMarker.distribution_files)) {
        $relative = ([string]$definition.path).Replace('\', '/')
        $null = $priorPaths.Add($relative)
    }
    $nextPaths = [Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )
    $nextScopes = [Collections.Generic.HashSet[string]]::new(
        [StringComparer]::OrdinalIgnoreCase
    )
    foreach ($definition in @($nextMarker.distribution_files)) {
        $relative = ([string]$definition.path).Replace('\', '/')
        $null = $nextPaths.Add($relative)
        $segments = @($relative.Split('/'))
        if ($segments.Count -gt 1) {
            $null = $nextScopes.Add($segments[0])
        }
    }
    # A prior crash may leave a mixture of files from the retained and desired
    # manifests. Preflight every touched scope as that exact union. New paths
    # are accepted only when their bytes already equal the staged artifact;
    # unrelated retained data can therefore never be adopted or overwritten.
    foreach ($scope in $nextScopes) {
        $scopePath = Assert-RunnerDistributionDestination `
            -Plan $Plan `
            -RelativePath $scope
        if (-not (Test-Path -LiteralPath $scopePath -PathType Container)) {
            continue
        }
        foreach ($existing in @(Get-ChildItem -LiteralPath $scopePath -Force -Recurse)) {
            if (($existing.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
                throw "Runner distribution scope contains a reparse point: '$($existing.FullName)'."
            }
            if ($existing.PSIsContainer) {
                continue
            }
            $existingRelative = [IO.Path]::GetRelativePath(
                $Plan.runner_root,
                $existing.FullName
            ).Replace('\', '/')
            if (-not $priorPaths.Contains($existingRelative) -and
                -not $nextPaths.Contains($existingRelative)) {
                throw "Runner distribution collides with retained data: '$($existing.FullName)'."
            }
            if (-not $priorPaths.Contains($existingRelative)) {
                $stagedPath = Join-Path $Stage $existingRelative
                if (-not (Test-Path -LiteralPath $stagedPath -PathType Leaf) -or
                    $existing.Length -ne (Get-Item -LiteralPath $stagedPath).Length -or
                    (Get-FileHash -LiteralPath $existing.FullName -Algorithm SHA256).Hash -cne
                        (Get-FileHash -LiteralPath $stagedPath -Algorithm SHA256).Hash) {
                    throw "Runner distribution would overwrite retained data: '$($existing.FullName)'."
                }
            }
        }
    }
    $writablePaths = @(Get-RunnerWritableDirectory -Plan $Plan)
    # Resolve every existing destination ancestor before the first write. A
    # retained junction or symlink must fail the whole overlay closed rather
    # than redirect an elevated copy outside the owned runner root.
    foreach ($item in $items) {
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            throw "Runner archive contains an unsupported reparse point: '$($item.FullName)'."
        }
        $relative = [IO.Path]::GetRelativePath($Stage, $item.FullName)
        if ($relative -ceq $markerName) {
            continue
        }
        $destination = Assert-RunnerDistributionDestination `
            -Plan $Plan `
            -RelativePath $relative
        $canonicalDestination = Resolve-RunnerCanonicalPath -Path $destination
        foreach ($writablePath in $writablePaths) {
            $canonicalWritable = Resolve-RunnerCanonicalPath -Path $writablePath
            if ((Test-PathWithinRoot -Path $canonicalDestination -Root $canonicalWritable) -or
                (Test-PathWithinRoot -Path $canonicalWritable -Root $canonicalDestination)) {
                throw ("Runner distribution path '$destination' overlaps writable " +
                    "runner data '$writablePath'.")
            }
        }
        if ($item.PSIsContainer) {
            if (Test-Path -LiteralPath $destination -PathType Leaf) {
                throw "Runner distribution directory collides with a file: '$destination'."
            }
        } else {
            if (Test-Path -LiteralPath $destination -PathType Container) {
                throw "Runner distribution file collides with a directory: '$destination'."
            }
            $portableRelative = $relative.Replace('\', '/')
            if ((Test-Path -LiteralPath $destination -PathType Leaf) -and
                -not $priorPaths.Contains($portableRelative)) {
                $destinationFile = Get-Item -LiteralPath $destination
                if ($destinationFile.Length -ne $item.Length -or
                    (Get-FileHash -LiteralPath $destination -Algorithm SHA256).Hash -cne
                        (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash) {
                    throw "Runner distribution would overwrite retained data: '$destination'."
                }
            }
        }
    }
    foreach ($item in $items) {
        $relative = [IO.Path]::GetRelativePath($Stage, $item.FullName)
        if ($relative -ceq $markerName) {
            continue
        }
        $destination = Assert-RunnerDistributionDestination `
            -Plan $Plan `
            -RelativePath $relative
        if ($item.PSIsContainer) {
            [IO.Directory]::CreateDirectory($destination) | Out-Null
        } else {
            $parent = Split-Path -Parent $destination
            [IO.Directory]::CreateDirectory($parent) | Out-Null
            [IO.File]::Copy($item.FullName, $destination, $true)
        }
    }
    foreach ($definition in @($priorMarker.distribution_files)) {
        $relative = ([string]$definition.path).Replace('\', '/')
        if ($nextPaths.Contains($relative)) {
            continue
        }
        $obsolete = Assert-RunnerDistributionDestination `
            -Plan $Plan `
            -RelativePath $relative
        if (Test-Path -LiteralPath $obsolete -PathType Leaf) {
            Assert-RunnerPathProtection -Path $obsolete -ServiceSid $Plan.service_sid
            Remove-Item -LiteralPath $obsolete -Force
        }
    }
    # Protect the complete next distribution while the retained protected
    # marker still authorizes recovery. Publishing the new marker is the final
    # state transition, so an interruption can always retry the overlay.
    Protect-RunnerDistribution -Plan $Plan -Marker $nextMarker
    $markerText = Get-Content -LiteralPath (Join-Path $Stage $markerName) -Raw
    Write-JsonAtomically `
        -Path (Join-RunnerPath -Root $Plan.runner_root -Child $markerName) `
        -Text $markerText `
        -ServiceSid $Plan.service_sid `
        -ProtectBeforePublish
    Assert-RunnerOwnershipProtection -Plan $Plan
}

function Install-RunnerDistribution {
    param([Parameter(Mandatory = $true)]$Plan)

    $replaceExisting = $false
    if (Test-Path -LiteralPath $Plan.runner_root) {
        $marker = Get-BootstrapMarker -Plan $Plan
        if (Test-DesiredRunnerArtifact -Plan $Plan -Marker $marker) {
            Assert-RunnerDistributionIntegrity -Plan $Plan -Marker $marker
            return
        }
        $configuredFiles = @(Get-RunnerConfigurationFile -Plan $Plan | Where-Object {
            Test-Path -LiteralPath $_
        })
        if ($configuredFiles.Count -ne 0 -or
            (Test-Path -LiteralPath (Get-ConfigurationAttemptPath -Plan $Plan))) {
            throw ("Runner root contains a different pinned runner artifact. Run Remove with " +
                "the retained ownership marker before Install performs replacement.")
        }
        $service = Get-Service -Name (Get-ExpectedServiceName -Plan $Plan) -ErrorAction SilentlyContinue
        if ($service) {
            throw "Runner artifact replacement requires the exact owned service to be removed first."
        }
        $replaceExisting = $true
    }

    $parent = Initialize-RunnerAdministrativeParent -RunnerRoot $Plan.runner_root
    $workingRoot = Join-Path $parent (
        ".runner-stage-" + [Guid]::NewGuid().ToString("N")
    )
    if (Test-Path -LiteralPath $workingRoot) {
        throw "Refusing to reuse an existing runner staging directory."
    }
    [IO.FileSystemAclExtensions]::Create(
        [IO.DirectoryInfo]::new($workingRoot),
        (New-RunnerPathSecurity `
            -Container $true `
            -ServiceWritable $false `
            -ServiceSid $Plan.service_sid)
    )
    Assert-RunnerPathProtection -Path $workingRoot -ServiceSid $Plan.service_sid
    if (@(Get-ChildItem -LiteralPath $workingRoot -Force).Count -ne 0) {
        throw "Protected runner staging directory was not empty after creation."
    }
    $stage = Join-Path $workingRoot "payload"
    [IO.FileSystemAclExtensions]::Create(
        [IO.DirectoryInfo]::new($stage),
        (New-RunnerPathSecurity `
            -Container $true `
            -ServiceWritable $false `
            -ServiceSid $Plan.service_sid)
    )
    Assert-RunnerPathProtection -Path $stage -ServiceSid $Plan.service_sid
    $archive = Join-Path $workingRoot "actions-runner.zip"
    try {
        $oldProgressPreference = $ProgressPreference
        $ProgressPreference = "SilentlyContinue"
        try {
            Invoke-WebRequest -Uri $Plan.runner_artifact.url -OutFile $archive -UseBasicParsing
        } finally {
            $ProgressPreference = $oldProgressPreference
        }

        $file = Get-Item -LiteralPath $archive
        if ($file.Length -ne [int64]$Plan.runner_artifact.size_bytes) {
            throw "Runner archive size mismatch: expected $($Plan.runner_artifact.size_bytes), got $($file.Length)."
        }
        $actualHash = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -cne [string]$Plan.runner_artifact.sha256) {
            throw "Runner archive SHA-256 mismatch."
        }

        Expand-Archive -LiteralPath $archive -DestinationPath $stage
        $entryPoints = Get-RunnerEntryPointEvidence -Plan $Plan -Root $stage
        if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
            foreach ($entryPoint in $entryPoints.Values) {
                Unblock-File -LiteralPath $entryPoint.path
            }
            $null = Get-RunnerEntryPointEvidence -Plan $Plan -Root $stage
        }
        $distributionFiles = @(New-RunnerDistributionManifest -Root $stage)
        $marker = [ordered]@{
            schema_version = 5
            repository = $Plan.repository
            runner_name = $Plan.runner_name
            service_account_sid = $networkServiceSid
            service_identity_sid = $Plan.service_sid
            runner_artifact = $Plan.runner_artifact
            distribution_files = $distributionFiles
        } | ConvertTo-Json -Depth 10
        Write-Utf8NoBom -Path (Join-Path $stage ".runner-tools-bootstrap.json") -Text ($marker + "`n")
        $stagedPlan = $Plan.Clone()
        $stagedPlan.runner_root = $stage
        $stagedMarker = Get-Content `
            -LiteralPath (Join-Path $stage ".runner-tools-bootstrap.json") `
            -Raw | ConvertFrom-Json
        Protect-RunnerDistribution -Plan $stagedPlan -Marker $stagedMarker
        Assert-RunnerDistributionIntegrity -Plan $stagedPlan -Marker $stagedMarker
        if ($replaceExisting) {
            Publish-RunnerDistributionOverlay -Plan $Plan -Stage $stage
        } else {
            [IO.Directory]::Move($stage, $Plan.runner_root)
        }
        $publishedMarker = Get-Content `
            -LiteralPath (Join-RunnerPath -Root $Plan.runner_root -Child ".runner-tools-bootstrap.json") `
            -Raw | ConvertFrom-Json
        Protect-RunnerDistribution -Plan $Plan -Marker $publishedMarker
        Assert-RunnerDistributionIntegrity -Plan $Plan -Marker $publishedMarker
    } finally {
        if (Test-Path -LiteralPath $workingRoot) {
            Remove-Item -LiteralPath $workingRoot -Recurse -Force
        }
    }
}

function Start-ExactRunnerService {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level advanced script gates this internal helper with ShouldProcess."
    )]
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$Identity
    )

    $service = Get-Service -Name $Identity.service_name -ErrorAction SilentlyContinue
    if (-not $service) {
        throw "Configured runner service '$($Identity.service_name)' is not installed."
    }
    $null = Assert-RunnerServiceOwnership -Plan $Plan -Service $service
    $started = $service.Status -ne "Running"
    if ($started) {
        Start-Service -Name $Identity.service_name
        $service = Get-Service -Name $Identity.service_name
    }
    if ($service.Status -ne "Running") {
        throw "Runner service '$($Identity.service_name)' did not reach Running."
    }
    return [ordered]@{
        service = $service
        started = [bool]$started
    }
}

function Invoke-RunnerConfigurationInstall {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level Install action gates this process boundary with ShouldProcess."
    )]
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)][string]$ListenerPath,
        [Parameter(Mandatory = $true)][string]$Token,
        [Parameter(Mandatory = $true)][string]$ConfigurationLabels
    )

    $arguments = @(
        "configure",
        "--unattended",
        "--url", "https://github.com/$($Plan.repository)",
        "--name", $Plan.runner_name,
        "--labels", $ConfigurationLabels,
        "--runnergroup", $Plan.runner_group,
        "--work", $Plan.work_directory,
        "--disableupdate"
    )
    $listenerResult = Invoke-RunnerListenerWithToken `
        -ListenerPath $ListenerPath `
        -Arguments $arguments `
        -Token $Token
    if ($listenerResult.exit_code -ne 0) {
        throw "GitHub runner configuration failed with exit code $($listenerResult.exit_code)."
    }
}

function Install-ExactRunnerService {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level Install action gates exact native service creation."
    )]
    param([Parameter(Mandatory = $true)]$Plan)

    $serviceName = Get-ExpectedServiceName -Plan $Plan
    if (Get-Service -Name $serviceName -ErrorAction SilentlyContinue) {
        throw "Refusing to replace existing Windows service '$serviceName'."
    }
    $marker = Get-BootstrapMarker -Plan $Plan
    Assert-RunnerDistributionIntegrity -Plan $Plan -Marker $marker
    $serviceExecutable = [IO.Path]::GetFullPath(
        (Join-RunnerPath -Root $Plan.runner_root -Child "bin\RunnerService.exe")
    )
    $serviceEvidence = Get-RunnerEntryPointEvidence `
        -Plan $Plan `
        -Artifact $marker.runner_artifact
    if (-not ([string]$serviceEvidence.service.path).Equals(
        $serviceExecutable,
        [StringComparison]::OrdinalIgnoreCase
    )) {
        throw "Pinned runner service entry point does not match '$serviceExecutable'."
    }

    $initialization = [Diagnostics.ProcessStartInfo]::new()
    $initialization.FileName = $serviceExecutable
    $initialization.WorkingDirectory = [IO.Path]::GetFullPath($Plan.runner_root)
    $initialization.UseShellExecute = $false
    $initialization.RedirectStandardOutput = $true
    $initialization.RedirectStandardError = $true
    $initialization.ArgumentList.Add("init")
    $process = [Diagnostics.Process]::Start($initialization)
    if (-not $process) {
        throw "Unable to initialize the pinned runner service executable."
    }
    try {
        $standardOutput = $process.StandardOutput.ReadToEndAsync()
        $standardError = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) {
            throw ("Pinned runner service initialization failed with exit code " +
                "$($process.ExitCode): $($standardError.GetAwaiter().GetResult())")
        }
        $null = $standardOutput.GetAwaiter().GetResult()
    } finally {
        $process.Dispose()
    }

    $sc = Get-ApplicationPath -Names @("sc.exe", "sc")
    if (-not $sc) {
        throw "Windows service control utility is required to install the runner service."
    }
    $pair = Get-PlanOwnerRepository -Plan $Plan
    $displayName = "GitHub Actions Runner ($($pair.owner)-$($pair.repository).$($Plan.runner_name))"
    $created = $false
    try {
        $createOutput = @(& $sc create $serviceName `
            binPath= ('"' + $serviceExecutable + '"') `
            start= auto `
            error= normal `
            obj= "NT AUTHORITY\NetworkService" `
            DisplayName= $displayName 2>&1)
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to create exact runner service '$serviceName': $($createOutput -join ' ')"
        }
        $created = $true
        $null = Set-RunnerServiceConfiguration -ServiceName $serviceName
        Set-RunnerServiceSidType -ServiceName $serviceName
        $service = Get-Service -Name $serviceName -ErrorAction Stop
        if ($service.Status -ne "Stopped") {
            throw "New runner service '$serviceName' started before SID hardening completed."
        }
        $null = Assert-RunnerServiceOwnership -Plan $Plan -Service $service

        $servicePath = Join-RunnerPath -Root $Plan.runner_root -Child ".service"
        Write-JsonAtomically `
            -Path $servicePath `
            -Text ($serviceName + "`n") `
            -ServiceSid $Plan.service_sid `
            -ProtectBeforePublish
        $null = Assert-RunnerConfigurationFileIdentity `
            -Plan $Plan `
            -Path $servicePath `
            -RequireProtected
        return $service
    } catch {
        $installationFailure = $_
        if ($created) {
            $createdService = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
            if ($createdService) {
                try {
                    Remove-Service -Name $serviceName
                } catch {
                    throw ("Runner service installation failed ('$($installationFailure.Exception.Message)') " +
                        "and service rollback failed ('$($_.Exception.Message)').")
                }
            }
        }
        throw $installationFailure
    }
}

function Remove-ExactRunnerService {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level Remove action gates this process boundary with ShouldProcess."
    )]
    param(
        [Parameter(Mandatory = $true)]$Plan,
        [Parameter(Mandatory = $true)]$Identity,
        [Parameter(Mandatory = $true)]$Service
    )

    $null = Assert-RunnerServiceOwnership -Plan $Plan -Service $Service
    if ($Service.Status -ne "Stopped") {
        Stop-Service -Name $Identity.service_name -Force
    }
    Remove-Service -Name $Identity.service_name
}

function Invoke-RunnerListenerWithToken {
    param(
        [Parameter(Mandatory = $true)][string]$ListenerPath,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$Token
    )

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $ListenerPath
    $startInfo.UseShellExecute = $false
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($argument in $Arguments) {
        $startInfo.ArgumentList.Add($argument)
    }
    $startInfo.Environment["ACTIONS_RUNNER_INPUT_TOKEN"] = $Token
    $process = [Diagnostics.Process]::Start($startInfo)
    if (-not $process) {
        throw "Unable to start the pinned GitHub runner listener."
    }
    try {
        $standardOutput = $process.StandardOutput.ReadToEndAsync()
        $standardError = $process.StandardError.ReadToEndAsync()
        $process.WaitForExit()
        return [pscustomobject]@{
            exit_code = $process.ExitCode
            stdout = $standardOutput.GetAwaiter().GetResult()
            stderr = $standardError.GetAwaiter().GetResult()
        }
    } finally {
        $null = $startInfo.Environment.Remove("ACTIONS_RUNNER_INPUT_TOKEN")
        $process.Dispose()
    }
}

function Complete-RunnerLifecycleAttempt {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The owning lifecycle action gates deletion of its exact attempt marker."
    )]
    param([Parameter(Mandatory = $true)]$Plan)

    Remove-Item -LiteralPath (Get-ConfigurationAttemptPath -Plan $Plan) -Force
}

function Install-Runner {
    param([Parameter(Mandatory = $true)]$Plan)

    Assert-Windows
    Assert-Administrator
    $configurationProtectionChanged = $false
    if (Test-Path -LiteralPath $Plan.runner_root) {
        $null = Get-BootstrapMarker -Plan $Plan
        $configurationProtectionChanged = `
            Repair-RunnerConfigurationStateProtection -Plan $Plan
    }
    $settingsPath = Join-RunnerPath -Root $Plan.runner_root -Child ".runner"
    $servicePath = Join-RunnerPath -Root $Plan.runner_root -Child ".service"
    $settingsExists = Test-Path -LiteralPath $settingsPath
    $serviceExists = Test-Path -LiteralPath $servicePath
    $attemptPath = Get-ConfigurationAttemptPath -Plan $Plan
    $attemptExists = Test-Path -LiteralPath $attemptPath -PathType Leaf
    if ($settingsExists -and $serviceExists) {
        if ($attemptExists) {
            if (-not (Test-ConfigurationAttemptMarker -Plan $Plan)) {
                throw "Configured runner has an invalid configuration-attempt marker."
            }
            Reset-PartialRunnerConfiguration -Plan $Plan
            $settingsExists = $false
            $serviceExists = $false
            $attemptExists = $false
        } else {
            $marker = Get-BootstrapMarker -Plan $Plan
            if (-not (Test-DesiredRunnerArtifact -Plan $Plan -Marker $marker)) {
                throw ("Installed runner artifact differs from the desired pin. Run Remove, " +
                    "then Install to perform an explicit replacement.")
            }
            $configurationProtectionChanged = (
                $configurationProtectionChanged -or
                (Repair-RunnerConfigurationStateProtection -Plan $Plan)
            )
            $stableIdentity = Get-RunnerIdentity `
                -Plan $Plan `
                -ValidateRemote `
                -VerifyDistribution
            $labelsChanged = -not [bool]$stableIdentity.remote_runner.desired_labels
            if ($labelsChanged) {
                Set-ExactRemoteRunnerLabelSet `
                    -Plan $Plan `
                    -AgentId $stableIdentity.agent_id
            }
            $identity = Get-RunnerIdentity `
                -Plan $Plan `
                -ValidateRemote `
                -RequireDesiredLabels `
                -VerifyDistribution
            $serviceConfiguration = Get-RunnerServiceConfiguration `
                -ServiceName $identity.service_name
            $serviceConfigurationChanged = -not [bool]$serviceConfiguration.desired
            if ($serviceConfigurationChanged) {
                $serviceConfiguration = Set-RunnerServiceConfiguration `
                    -ServiceName $identity.service_name
            }
            $steamworksRoot = Get-RunnerEnvironmentValue `
                -Plan $Plan `
                -Name "STEAMWORKS_SDK_ROOT"
            if (-not [string]::IsNullOrWhiteSpace($steamworksRoot) -and
                -not (Get-SteamworksSdkEvidence -Plan $Plan)) {
                throw "STEAMWORKS_SDK_ROOT is set but does not identify a valid external Steamworks SDK."
            }
            $writableDirectoriesChanged = `
                Initialize-RunnerWritableDirectories -Plan $Plan
            $environmentChanged = Set-RunnerEnvironmentFile `
                -Plan $Plan `
                -SteamworksRoot $steamworksRoot
            $environmentReloadRequired = (
                $environmentChanged -or
                -not (Test-AppliedRunnerEnvironment -Plan $Plan)
            )
            $serviceStart = Start-ExactRunnerService -Plan $Plan -Identity $identity
            $service = $serviceStart.service
            if ($environmentReloadRequired) {
                Restart-Service -Name $identity.service_name
                $service = Get-Service -Name $identity.service_name
                if ($service.Status -ne "Running") {
                    throw "Runner service '$($identity.service_name)' did not reload its environment."
                }
                Set-AppliedRunnerEnvironment -Plan $Plan
            }
            return [ordered]@{
                changed = (
                    $labelsChanged -or
                    $configurationProtectionChanged -or
                    $writableDirectoriesChanged -or
                    $serviceConfigurationChanged -or
                    $environmentReloadRequired -or
                    [bool]$serviceStart.started
                )
                labels_changed = [bool]$labelsChanged
                configuration_protection_changed = [bool]$configurationProtectionChanged
                writable_directories_changed = [bool]$writableDirectoriesChanged
                service_configuration_changed = [bool]$serviceConfigurationChanged
                environment_changed = [bool]$environmentChanged
                environment_reloaded = [bool]$environmentReloadRequired
                service_started = [bool]$serviceStart.started
                service_status = [string]$service.Status
                identity = $identity
            }
        }
    }

    $configurationPaths = @(Get-RunnerConfigurationFile -Plan $Plan)
    $partialPaths = @($configurationPaths | Where-Object {
        Test-Path -LiteralPath $_ -PathType Leaf
    })
    if ($partialPaths.Count -gt 0 -or $attemptExists) {
        Reset-PartialRunnerConfiguration -Plan $Plan
    }

    # A fresh install proves both local and remote names are unused before it
    # creates, rewrites, downloads, unblocks, or executes anything locally.
    Assert-RunnerNameAvailable -Plan $Plan

    $steamworksRoot = Get-RunnerEnvironmentValue -Plan $Plan -Name "STEAMWORKS_SDK_ROOT"
    if (-not [string]::IsNullOrWhiteSpace($steamworksRoot) -and
        -not (Get-SteamworksSdkEvidence -Plan $Plan)) {
        throw "STEAMWORKS_SDK_ROOT is set but does not identify a valid external Steamworks SDK."
    }

    Install-RunnerDistribution -Plan $Plan
    $configurationProtectionChanged = (
        $configurationProtectionChanged -or
        (Repair-RunnerConfigurationStateProtection -Plan $Plan)
    )
    $writableDirectoriesChanged = Initialize-RunnerWritableDirectories -Plan $Plan
    $null = Set-RunnerEnvironmentFile -Plan $Plan -SteamworksRoot $steamworksRoot

    $configurationAttempt = Write-ConfigurationAttemptMarker `
        -Plan $Plan `
        -Operation configure
    $token = Get-EphemeralRunnerToken -Plan $Plan -Kind registration
    $listener = Join-RunnerPath `
        -Root $Plan.runner_root `
        -Child $Plan.runner_artifact.listener.path
    $configurationLabels = (@(
        @($Plan.labels | Select-Object -Skip 3) + @($configurationAttempt.attempt_label)
    ) -join ",")
    Push-Location $Plan.runner_root
    try {
        try {
            Invoke-RunnerConfigurationInstall `
                -Plan $Plan `
                -ListenerPath $listener `
                -Token $token `
                -ConfigurationLabels $configurationLabels
            Protect-RunnerConfigurationState -Plan $Plan

            $settingsIdentity = Get-RunnerSettingsIdentity -Plan $Plan
            $configurationAttempt = Set-ConfigurationAttemptAgentId `
                -Plan $Plan `
                -AgentId $settingsIdentity.agent_id
            $null = Assert-RemoteRunnerIdentity `
                -Plan $Plan `
                -AgentId $settingsIdentity.agent_id `
                -RequiredAttemptLabel $configurationAttempt.attempt_label
            Set-ExactRemoteRunnerLabelSet `
                -Plan $Plan `
                -AgentId $settingsIdentity.agent_id
            $null = Install-ExactRunnerService -Plan $Plan
            $identity = Get-RunnerIdentity `
                -Plan $Plan `
                -ValidateRemote `
                -AllowConfigurationAttempt `
                -RequireDesiredLabels `
                -VerifyDistribution
            $serviceStart = Start-ExactRunnerService -Plan $Plan -Identity $identity
            $service = $serviceStart.service
            Set-AppliedRunnerEnvironment -Plan $Plan
            Complete-RunnerLifecycleAttempt -Plan $Plan
        } catch {
            $configurationFailure = $_
            try {
                Reset-PartialRunnerConfiguration -Plan $Plan
            } catch {
                throw (("Runner configuration failed ('{0}') and exact rollback also failed ('{1}'). " +
                    "The owned attempt marker was preserved; rerun Install to retry rollback.") -f
                    $configurationFailure.Exception.Message, $_.Exception.Message)
            }
            throw $configurationFailure
        }
    } finally {
        $token = $null
        Pop-Location
    }

    return [ordered]@{
        changed = $true
        configuration_protection_changed = [bool]$configurationProtectionChanged
        writable_directories_changed = [bool]$writableDirectoriesChanged
        service_started = [bool]$serviceStart.started
        service_status = [string]$service.Status
        identity = $identity
    }
}

function Get-RunnerStatus {
    param([Parameter(Mandatory = $true)]$Plan)

    Assert-Windows
    Assert-Administrator
    if (-not (Test-Path -LiteralPath $Plan.runner_root)) {
        return [ordered]@{
            service_status = "NotConfigured"
            repository = $Plan.repository
            runner_name = $Plan.runner_name
            runner_root = $Plan.runner_root
        }
    }
    $null = Get-BootstrapMarker -Plan $Plan
    Assert-RunnerConfigurationStateProtection -Plan $Plan
    $settingsPath = Join-RunnerPath -Root $Plan.runner_root -Child ".runner"
    $servicePath = Join-RunnerPath -Root $Plan.runner_root -Child ".service"
    $settingsExists = Test-Path -LiteralPath $settingsPath
    $serviceMarkerExists = Test-Path -LiteralPath $servicePath
    $attemptPath = Get-ConfigurationAttemptPath -Plan $Plan
    $attemptExists = Test-Path -LiteralPath $attemptPath -PathType Leaf
    if ($attemptExists -and -not (Test-ConfigurationAttemptMarker -Plan $Plan)) {
        throw "Runner has an invalid configuration-attempt marker."
    }
    if (-not $settingsExists -and -not $serviceMarkerExists) {
        if ($attemptExists) {
            return [ordered]@{
                service_status = "RecoveryRequired"
                repository = $Plan.repository
                runner_name = $Plan.runner_name
                runner_root = $Plan.runner_root
            }
        }
        return [ordered]@{
            service_status = "NotConfigured"
            repository = $Plan.repository
            runner_name = $Plan.runner_name
            runner_root = $Plan.runner_root
        }
    }
    if ($settingsExists -ne $serviceMarkerExists) {
        if ($attemptExists) {
            return [ordered]@{
                service_status = "RecoveryRequired"
                repository = $Plan.repository
                runner_name = $Plan.runner_name
                runner_root = $Plan.runner_root
            }
        }
        throw "Runner configuration is incomplete: .runner and .service must either both exist or both be absent."
    }
    if ($attemptExists) {
        return [ordered]@{
            service_status = "RecoveryRequired"
            repository = $Plan.repository
            runner_name = $Plan.runner_name
            runner_root = $Plan.runner_root
        }
    }
    $identity = Get-RunnerIdentity -Plan $Plan -ValidateRemote -VerifyDistribution
    $desiredLabels = $true
    try {
        $null = Assert-RemoteRunnerIdentity `
            -Plan $Plan `
            -AgentId $identity.agent_id `
            -RequireDesiredLabels
    } catch {
        $desiredLabels = $false
    }
    $service = Get-Service -Name $identity.service_name -ErrorAction SilentlyContinue
    $status = "NotInstalled"
    $serviceConfiguration = $null
    $desiredServiceConfiguration = $false
    if ($service) {
        $null = Assert-RunnerServiceOwnership -Plan $Plan -Service $service
        $status = [string]$service.Status
        $serviceConfiguration = Get-RunnerServiceConfiguration `
            -ServiceName $identity.service_name
        $desiredServiceConfiguration = [bool]$serviceConfiguration.desired
    }
    $configuredToolCache = [string](
        Get-RunnerEnvironmentFileValue -Plan $Plan -Name "AGENT_TOOLSDIRECTORY"
    )
    $desiredEnvironmentFile = (
        -not [string]::IsNullOrWhiteSpace($configuredToolCache) -and
        $configuredToolCache.Equals(
            [string]$Plan.tool_cache,
            [StringComparison]::OrdinalIgnoreCase
        )
    )
    $desiredEnvironment = (
        $desiredEnvironmentFile -and
        (Test-AppliedRunnerEnvironment -Plan $Plan)
    )
    return [ordered]@{
        service_status = $status
        service_configuration = $serviceConfiguration
        desired_service_configuration = $desiredServiceConfiguration
        desired_labels = $desiredLabels
        configured_tool_cache = $configuredToolCache
        desired_environment_file = $desiredEnvironmentFile
        desired_environment = $desiredEnvironment
        desired_runner_artifact = Test-DesiredRunnerArtifact `
            -Plan $Plan `
            -Marker (Get-BootstrapMarker -Plan $Plan)
        identity = $identity
    }
}

function Restart-RunnerService {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level advanced script gates this internal helper with ShouldProcess."
    )]
    param([Parameter(Mandatory = $true)]$Plan)

    Assert-Windows
    Assert-Administrator
    $identity = Get-RunnerIdentity -Plan $Plan -ValidateRemote -VerifyDistribution
    $service = Get-Service -Name $identity.service_name -ErrorAction SilentlyContinue
    if (-not $service) {
        throw "Configured runner service '$($identity.service_name)' is not installed."
    }
    $null = Assert-RunnerServiceOwnership -Plan $Plan -Service $service
    if ($service.Status -eq "Running") {
        Restart-Service -Name $identity.service_name
    } else {
        Start-Service -Name $identity.service_name
    }
    $service = Get-Service -Name $identity.service_name
    if ($service.Status -ne "Running") {
        throw "Runner service '$($identity.service_name)' did not reach Running after restart."
    }
    Set-AppliedRunnerEnvironment -Plan $Plan
    return [ordered]@{
        changed = $true
        service_status = [string]$service.Status
        identity = $identity
    }
}

function Remove-RunnerRegistration {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(
        "PSUseShouldProcessForStateChangingFunctions",
        "",
        Justification = "The top-level advanced script gates this internal helper with ShouldProcess."
    )]
    param([Parameter(Mandatory = $true)]$Plan)

    Assert-Windows
    Assert-Administrator
    if (-not (Test-Path -LiteralPath $Plan.runner_root)) {
        return [ordered]@{
            changed = $false
            preserved_runner_root = $Plan.runner_root
            preserved_tool_cache = $Plan.tool_cache
        }
    }
    $null = Get-BootstrapMarker -Plan $Plan
    $settingsPath = Join-RunnerPath -Root $Plan.runner_root -Child ".runner"
    $servicePath = Join-RunnerPath -Root $Plan.runner_root -Child ".service"
    $settingsExists = Test-Path -LiteralPath $settingsPath
    $serviceMarkerExists = Test-Path -LiteralPath $servicePath
    $attemptPath = Get-ConfigurationAttemptPath -Plan $Plan
    $attemptExists = Test-Path -LiteralPath $attemptPath -PathType Leaf
    if ($attemptExists -and -not (Test-ConfigurationAttemptMarker -Plan $Plan)) {
        throw "Runner has an invalid configuration-attempt marker."
    }
    if (-not $settingsExists -and -not $serviceMarkerExists) {
        if ($attemptExists) {
            Reset-PartialRunnerConfiguration -Plan $Plan
            return [ordered]@{
                changed = $true
                removed_partial_attempt = $true
                preserved_runner_root = $Plan.runner_root
                preserved_tool_cache = $Plan.tool_cache
            }
        }
        return [ordered]@{
            changed = $false
            preserved_runner_root = $Plan.runner_root
            preserved_tool_cache = $Plan.tool_cache
        }
    }
    if ($settingsExists -ne $serviceMarkerExists) {
        if ($attemptExists) {
            Reset-PartialRunnerConfiguration -Plan $Plan
            return [ordered]@{
                changed = $true
                removed_partial_attempt = $true
                preserved_runner_root = $Plan.runner_root
                preserved_tool_cache = $Plan.tool_cache
            }
        }
        throw "Runner configuration is incomplete: .runner and .service must either both exist or both be absent."
    }
    $identity = Get-RunnerIdentity -Plan $Plan
    if ($attemptExists) {
        $attempt = Get-ConfigurationAttemptMarker -Plan $Plan
        if ($attempt.operation -eq "configure") {
            Reset-PartialRunnerConfiguration -Plan $Plan
            return [ordered]@{
                changed = $true
                removed_partial_attempt = $true
                preserved_runner_root = $Plan.runner_root
                preserved_tool_cache = $Plan.tool_cache
            }
        }
        if ($attempt.agent_id -ne $identity.agent_id) {
            throw "Removal-attempt AgentId does not match local runner settings."
        }
    }
    if (-not $attemptExists) {
        $null = Write-ConfigurationAttemptMarker `
            -Plan $Plan `
            -Operation remove `
            -AgentId $identity.agent_id
        $attemptExists = $true
    }

    $remoteRecords = @(Get-RemoteRunnerById -Plan $Plan -AgentId $identity.agent_id)
    if ($remoteRecords.Count -gt 1) {
        throw "GitHub returned duplicate records for immutable runner AgentId '$($identity.agent_id)'."
    }
    $remoteRegistrationExists = $remoteRecords.Count -eq 1
    if ($remoteRegistrationExists) {
        $null = Assert-RemoteRunnerIdentity `
            -Plan $Plan `
            -AgentId $identity.agent_id
    }

    $service = Get-Service -Name $identity.service_name -ErrorAction SilentlyContinue
    if ($service) {
        $null = Assert-RunnerServiceOwnership -Plan $Plan -Service $service
    }

    # Removal never executes retained runner binaries. The exact SCM identity
    # and immutable GitHub AgentId are independently validated above, then
    # removed through native service control and GitHub's REST endpoint.
    $freshIdentity = Get-RunnerIdentity -Plan $Plan
    if ($freshIdentity.agent_id -ne $identity.agent_id -or
        $freshIdentity.runner_name -cne $identity.runner_name -or
        -not $freshIdentity.service_name.Equals(
            $identity.service_name,
            [StringComparison]::OrdinalIgnoreCase
        )) {
        throw "Runner identity changed before removal mutation."
    }
    $identity = $freshIdentity
    if ($service) {
        Remove-ExactRunnerService `
            -Plan $Plan `
            -Identity $identity `
            -Service $service
    }
    if ($remoteRegistrationExists) {
        $freshIdentity = Get-RunnerIdentity -Plan $Plan
        if ($freshIdentity.agent_id -ne $identity.agent_id -or
            $freshIdentity.runner_name -cne $identity.runner_name -or
            -not $freshIdentity.service_name.Equals(
                $identity.service_name,
                [StringComparison]::OrdinalIgnoreCase
            )) {
            throw "Runner identity changed before remote-registration removal."
        }
        $identity = $freshIdentity
        Remove-RemoteRunnerByOwnedId `
            -Plan $Plan `
            -AgentId $identity.agent_id
        $remainingRemote = @(
            Get-RemoteRunnerById -Plan $Plan -AgentId $identity.agent_id
        )
        if ($remainingRemote.Count -ne 0) {
            throw "Owned GitHub runner AgentId '$($identity.agent_id)' remains after removal."
        }
    }
    Clear-RunnerConfiguration -Plan $Plan

    if ($attemptExists) {
        Complete-RunnerLifecycleAttempt -Plan $Plan
    }

    return [ordered]@{
        changed = $true
        removed_service = $identity.service_name
        remote_registration_already_absent = (-not $remoteRegistrationExists)
        preserved_runner_root = $Plan.runner_root
        preserved_tool_cache = $Plan.tool_cache
    }
}

if ($env:RUNNER_TOOLS_TEST_MODE -eq "1") {
    return
}

if ($CurrentRunnerJob -and $Action -ne "Doctor") {
    throw "-CurrentRunnerJob is valid only with the Doctor action."
}
if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT -and
    (Test-CurrentAdministrator)) {
    $expectedPowerShell = $env:RUNNER_TOOLS_TRUSTED_PWSH
    if ([string]::IsNullOrWhiteSpace($expectedPowerShell)) {
        throw "Elevated provider execution requires the verified bootstrap PowerShell binding."
    }
    $expectedPowerShell = Assert-TrustedApplicationPath -Path $expectedPowerShell
    $actualPowerShell = [Environment]::ProcessPath
    if ([string]::IsNullOrWhiteSpace($actualPowerShell)) {
        throw "Cannot resolve the current PowerShell executable."
    }
    $actualPowerShell = Assert-TrustedApplicationPath -Path $actualPowerShell
    if (-not $actualPowerShell.Equals(
        $expectedPowerShell,
        [StringComparison]::OrdinalIgnoreCase
    )) {
        throw "Current PowerShell does not match the verified bootstrap executable."
    }
}

$plan = Resolve-RunnerPlan
$result = switch ($Action) {
    "Plan" { $plan }
    "Inspect" { Get-RunnerIdentity -Plan $plan }
    "Install" {
        if ($WhatIfPreference) {
            [ordered]@{ changed = $false; action = "Install"; plan = $plan }
        } elseif ($PSCmdlet.ShouldProcess($plan.runner_root, "Install and register exact GitHub runner service")) {
            Invoke-WithRunnerLifecycleMutex -Plan $plan -Operation {
                Install-Runner -Plan $plan
            }
        } else {
            [ordered]@{ changed = $false; action = "Install"; plan = $plan }
        }
    }
    "Status" { Get-RunnerStatus -Plan $plan }
    "Doctor" { Get-HostCapabilityReport -Plan $plan -CurrentRunnerJob:$CurrentRunnerJob }
    "Restart" {
        if ($WhatIfPreference) {
            [ordered]@{ changed = $false; action = "Restart"; plan = $plan }
        } elseif ($PSCmdlet.ShouldProcess($plan.runner_root, "Restart exact GitHub runner service")) {
            Invoke-WithRunnerLifecycleMutex -Plan $plan -Operation {
                Restart-RunnerService -Plan $plan
            }
        } else {
            [ordered]@{ changed = $false; action = "Restart"; plan = $plan }
        }
    }
    "Remove" {
        if ($WhatIfPreference) {
            [ordered]@{ changed = $false; action = "Remove"; plan = $plan }
        } elseif ($PSCmdlet.ShouldProcess($plan.runner_root, "Unregister and uninstall exact GitHub runner service")) {
            Invoke-WithRunnerLifecycleMutex -Plan $plan -Operation {
                Remove-RunnerRegistration -Plan $plan
            }
        } else {
            [ordered]@{ changed = $false; action = "Remove"; plan = $plan }
        }
    }
}
$result | ConvertTo-Json -Depth 8
