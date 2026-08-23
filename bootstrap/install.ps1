[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RemainingArguments
)

$ErrorActionPreference = "Stop"
function Test-BootstrapAdministrator {
    if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        return $false
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator
    )
}

function Resolve-DirectBootstrapArguments {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][string[]]$Arguments,
        [Parameter(Mandatory = $true)][string]$ProfilePath
    )

    if ($Arguments.Count -eq 0) {
        $Arguments = @("runner", "validate")
    }
    if ($Arguments[0] -cne "runner") {
        throw ("Direct bootstrap requires 'runner' as its first argument; " +
            "Clickwork root options are not accepted at this trust boundary.")
    }
    if (@($Arguments | Where-Object {
        $_ -ceq "--profile" -or $_ -clike "--profile=*"
    }).Count -gt 0) {
        throw "Direct bootstrap owns the consumer profile; remove the --profile override."
    }
    return @(
        "runner",
        "--profile",
        $ProfilePath
    ) + @($Arguments | Select-Object -Skip 1)
}

$isBootstrapAdministrator = Test-BootstrapAdministrator
$trustedOrigin = "https://github.com/qubitrenegade/github-actions-runner-tools.git"
$originUrl = if ($env:RUNNER_TOOLS_ORIGIN) {
    $env:RUNNER_TOOLS_ORIGIN
} else {
    $trustedOrigin
}
if ($isBootstrapAdministrator -and $originUrl -cne $trustedOrigin) {
    throw "Elevated bootstrap requires the canonical runner-tools origin."
}
$isOptedInLocal = (
    -not $isBootstrapAdministrator -and
    $env:RUNNER_TOOLS_ALLOW_LOCAL_ORIGIN -ceq "1" -and
    [IO.Path]::IsPathFullyQualified($originUrl) -and
    (Test-Path -LiteralPath $originUrl -PathType Container)
)
if ($originUrl -cne $trustedOrigin -and -not $isOptedInLocal) {
    throw "Origin must be the canonical repository or an explicitly opted-in local test path."
}
if ($isBootstrapAdministrator) {
    if ($env:RUNNER_TOOLS_ALLOW_LOCAL_ORIGIN) {
        throw "Elevated bootstrap forbids the local-origin test override."
    }
    if ($env:RUNNER_TOOLS_VERSION_FILE) {
        throw "Elevated bootstrap forbids a version-file override."
    }
    if ([string]::IsNullOrWhiteSpace($env:RUNNER_TOOLS_VERIFIED_REF)) {
        throw "Elevated bootstrap requires an explicit RUNNER_TOOLS_VERIFIED_REF."
    }
}
$projectRoot = if ($env:RUNNER_TOOLS_PROJECT_ROOT) {
    [IO.Path]::GetFullPath($env:RUNNER_TOOLS_PROJECT_ROOT)
} else {
    [IO.Path]::GetFullPath((Get-Location).Path)
}
$versionFile = if ($env:RUNNER_TOOLS_VERSION_FILE) {
    [IO.Path]::GetFullPath($env:RUNNER_TOOLS_VERSION_FILE)
} else {
    Join-Path $projectRoot ".runner-tools-version"
}
$verifiedRef = if ($env:RUNNER_TOOLS_VERIFIED_REF) {
    $env:RUNNER_TOOLS_VERIFIED_REF
} else {
    $null
}
function Resolve-BootstrapCanonicalPath {
    param([Parameter(Mandatory = $true)][string]$Path)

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
        if (-not (Test-Path -LiteralPath $candidate)) {
            for ($remainder = $index; $remainder -lt $segments.Count; $remainder += 1) {
                $current = Join-Path $current $segments[$remainder]
            }
            break
        }
        $item = Get-Item -LiteralPath $candidate -Force -ErrorAction Stop
        if (($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
            $target = $item.ResolveLinkTarget($true)
            if (-not $target) {
                throw "Cannot resolve bootstrap reparse-point target '$candidate'."
            }
            $current = [IO.Path]::GetFullPath($target.FullName)
        } else {
            $current = [IO.Path]::GetFullPath($item.FullName)
        }
    }
    return [IO.Path]::GetFullPath($current)
}

function Get-BootstrapMutex {
    param(
        [Parameter(Mandatory = $true)][string]$Purpose,
        [Parameter(Mandatory = $true)][string]$Path
    )

    $canonicalPath = Resolve-BootstrapCanonicalPath -Path $Path
    $normalizedPath = $canonicalPath.ToUpperInvariant()
    $bytes = [Text.Encoding]::UTF8.GetBytes("$Purpose`0$normalizedPath")
    $digest = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    $mutex = [Threading.Mutex]::new($false, "Global\RunnerTools-$Purpose-$digest")
    try {
        $acquired = $mutex.WaitOne([TimeSpan]::FromSeconds(30))
    } catch [Threading.AbandonedMutexException] {
        $acquired = $true
    }
    if (-not $acquired) {
        $mutex.Dispose()
        throw "Timed out waiting for bootstrap lock for '$canonicalPath'."
    }
    return $mutex
}

function Exit-BootstrapMutex {
    param([Parameter(Mandatory = $true)][Threading.Mutex]$Mutex)

    $Mutex.ReleaseMutex()
    $Mutex.Dispose()
}

function Write-AtomicText {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Text
    )

    $parent = Split-Path -Parent $Path
    $stage = Join-Path $parent (".runner-tools-stage-" + [Guid]::NewGuid().ToString("N"))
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
        [IO.File]::Move($stage, $Path, $true)
    } finally {
        if (Test-Path -LiteralPath $stage -PathType Leaf) {
            Remove-Item -LiteralPath $stage -Force
        }
    }
}

function New-BootstrapDirectorySecurity {
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    $administrator = [Security.Principal.SecurityIdentifier]::new("S-1-5-32-544")
    $system = [Security.Principal.SecurityIdentifier]::new("S-1-5-18")
    $security.SetOwner($administrator)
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
            [Security.AccessControl.AccessControlType]::Allow
        )) | Out-Null
    }
    return $security
}

function Assert-BootstrapDirectoryProtection {
    param([Parameter(Mandatory = $true)][string]$Path)

    $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
    if (-not $item.PSIsContainer -or
        ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -ne 0) {
        throw "Bootstrap staging path is not a plain directory: '$Path'."
    }
    $security = Get-Acl -LiteralPath $Path
    if (-not $security.AreAccessRulesProtected) {
        throw "Bootstrap staging directory inherits mutable ACLs: '$Path'."
    }
    $owner = $security.GetOwner([Security.Principal.SecurityIdentifier]).Value
    if ($owner -cne "S-1-5-32-544") {
        throw "Bootstrap staging directory has an unexpected owner: '$Path'."
    }
    $rules = @($security.GetAccessRules(
        $true,
        $false,
        [Security.Principal.SecurityIdentifier]
    ))
    if ($rules.Count -ne 2) {
        throw "Bootstrap staging directory has an unexpected explicit ACL: '$Path'."
    }
    $inheritance = (
        [Security.AccessControl.InheritanceFlags]::ContainerInherit -bor
        [Security.AccessControl.InheritanceFlags]::ObjectInherit
    )
    foreach ($sid in @("S-1-5-32-544", "S-1-5-18")) {
        $matching = @($rules | Where-Object {
            $_.IdentityReference.Value -ceq $sid -and
            $_.AccessControlType -eq [Security.AccessControl.AccessControlType]::Allow -and
            -not $_.IsInherited
        })
        if ($matching.Count -ne 1 -or
            ($matching[0].FileSystemRights -band
                [Security.AccessControl.FileSystemRights]::FullControl) -ne
                [Security.AccessControl.FileSystemRights]::FullControl -or
            $matching[0].InheritanceFlags -ne $inheritance -or
            $matching[0].PropagationFlags -ne
                [Security.AccessControl.PropagationFlags]::None) {
            throw "Bootstrap staging ACL is incomplete for '$sid': '$Path'."
        }
    }
}

function Ensure-BootstrapAdministrativeDirectory {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        $directory = [IO.DirectoryInfo]::new($Path)
        [IO.FileSystemAclExtensions]::Create(
            $directory,
            (New-BootstrapDirectorySecurity)
        )
    }
    Assert-BootstrapDirectoryProtection -Path $Path
}

function Assert-BootstrapTrustedApplicationPath {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-BootstrapAdministrator)) {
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
        throw "Elevated bootstrap application is outside Windows or Program Files: '$fullPath'."
    }

    $allowedPrincipals = @(
        "S-1-5-32-544",
        "S-1-5-18",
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
            throw "Elevated bootstrap application path contains a reparse point: '$target'."
        }
        $security = Get-Acl -LiteralPath $target
        $owner = $security.GetOwner([Security.Principal.SecurityIdentifier]).Value
        if ($owner -notin $allowedPrincipals) {
            throw "Elevated bootstrap application path has an untrusted owner: '$target'."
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
                throw "Elevated bootstrap application path is writable by an untrusted SID: '$target'."
            }
        }
    }
    return $fullPath
}

function Get-BootstrapApplicationPath {
    param([Parameter(Mandatory = $true)][string[]]$Names)

    foreach ($name in $Names) {
        $command = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($command) {
            return Assert-BootstrapTrustedApplicationPath -Path ([string]$command.Source)
        }
    }
    throw "Required application was not found: $($Names -join ', ')."
}

function New-BootstrapSessionRoot {
    if (-not (Test-BootstrapAdministrator)) {
        $sessionParent = Join-Path $projectRoot ".runner-tools\sessions"
        [IO.Directory]::CreateDirectory($sessionParent) | Out-Null
        $sessionRoot = Join-Path $sessionParent (
            "bootstrap-" + [Guid]::NewGuid().ToString("N")
        )
        [IO.Directory]::CreateDirectory($sessionRoot) | Out-Null
        return $sessionRoot
    }

    $commonData = [Environment]::GetFolderPath(
        [Environment+SpecialFolder]::CommonApplicationData
    )
    if ([string]::IsNullOrWhiteSpace($commonData)) {
        throw "Cannot resolve the protected Windows application-data directory."
    }
    $protectedRoot = Join-Path $commonData "GitHubActionsRunnerTools"
    Ensure-BootstrapAdministrativeDirectory -Path $protectedRoot
    $sessionParent = Join-Path $protectedRoot "bootstrap-sessions"
    Ensure-BootstrapAdministrativeDirectory -Path $sessionParent
    $sessionRoot = Join-Path $sessionParent (
        "bootstrap-" + [Guid]::NewGuid().ToString("N")
    )
    if (Test-Path -LiteralPath $sessionRoot) {
        throw "Refusing to reuse an existing bootstrap session directory."
    }
    [IO.FileSystemAclExtensions]::Create(
        [IO.DirectoryInfo]::new($sessionRoot),
        (New-BootstrapDirectorySecurity)
    )
    Assert-BootstrapDirectoryProtection -Path $sessionRoot
    if (@(Get-ChildItem -LiteralPath $sessionRoot -Force).Count -ne 0) {
        throw "Protected bootstrap session directory was not empty after creation."
    }
    return $sessionRoot
}

$ref = if ($verifiedRef) {
    $verifiedRef.Trim().ToLowerInvariant()
} else {
    if (-not (Test-Path -LiteralPath $versionFile -PathType Leaf)) {
        throw "Missing version pin: '$versionFile'."
    }
    (Get-Content -LiteralPath $versionFile -Raw).Trim().ToLowerInvariant()
}
if ($ref -notmatch '^[0-9a-f]{40}$') {
    throw "Version pin must be a full 40-character hexadecimal commit SHA."
}
if ($isBootstrapAdministrator -and $env:RUNNER_TOOLS_ENTRYPOINT) {
    throw "Consumer CLI entry points are forbidden in an elevated bootstrap."
}
$currentPowerShell = [Environment]::ProcessPath
if ([string]::IsNullOrWhiteSpace($currentPowerShell)) {
    throw "Cannot resolve the current PowerShell executable."
}
$currentPowerShell = Assert-BootstrapTrustedApplicationPath -Path $currentPowerShell
$env:RUNNER_TOOLS_TRUSTED_PWSH = $currentPowerShell
$gitApplication = Get-BootstrapApplicationPath -Names @("git.exe", "git")
$sessionRoot = New-BootstrapSessionRoot
$priorPythonEnvironment = @{}
$pythonEnvironmentPattern = '^(?:PYTHON|PY_|PIP_|VIRTUAL_ENV)'
try {
$checkoutMutex = Get-BootstrapMutex `
    -Purpose "Bootstrap" `
    -Path (Join-Path $projectRoot ".runner-tools\bootstrap")
try {
    $gitDirectory = Join-Path $sessionRoot "repository.git"
    $priorGitEnvironment = @{}
    foreach ($item in @(Get-ChildItem Env: | Where-Object { $_.Name -like "GIT_*" })) {
        $priorGitEnvironment[[string]$item.Name] = [string]$item.Value
        Remove-Item -LiteralPath ("Env:" + $item.Name)
    }
    try {
        $env:GIT_CONFIG_NOSYSTEM = "1"
        $env:GIT_CONFIG_GLOBAL = "NUL"
        $env:GIT_TERMINAL_PROMPT = "0"
        & $gitApplication init --bare $gitDirectory
        if ($LASTEXITCODE -ne 0) { throw "Unable to initialize an isolated Git repository." }
        & $gitApplication "--git-dir=$gitDirectory" fetch --depth=1 $originUrl $ref
        if ($LASTEXITCODE -ne 0) { throw "Unable to fetch runner-tools pin '$ref'." }
        $resolved = (& $gitApplication "--git-dir=$gitDirectory" rev-parse FETCH_HEAD |
            Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $resolved -cne $ref) {
            throw "Fetched commit does not match the requested pin."
        }
        & $gitApplication "--git-dir=$gitDirectory" fsck --strict --no-dangling $resolved
        if ($LASTEXITCODE -ne 0) { throw "Fetched runner-tools Git objects failed integrity checks." }
        $sourceArchive = Join-Path $sessionRoot "source.tar"
        & $gitApplication "--git-dir=$gitDirectory" archive `
            --format=tar `
            "--output=$sourceArchive" `
            $resolved
        if ($LASTEXITCODE -ne 0) { throw "Unable to materialize the pinned runner-tools tree." }
    } finally {
        foreach ($item in @(Get-ChildItem Env: | Where-Object { $_.Name -like "GIT_*" })) {
            Remove-Item -LiteralPath ("Env:" + $item.Name)
        }
        foreach ($name in $priorGitEnvironment.Keys) {
            Set-Item -LiteralPath ("Env:" + $name) -Value $priorGitEnvironment[$name]
        }
    }
} finally {
    Exit-BootstrapMutex -Mutex $checkoutMutex
}

$tarApplication = Get-BootstrapApplicationPath -Names @("tar.exe", "tar")
$sourceRoot = Join-Path $sessionRoot "source"
[IO.Directory]::CreateDirectory($sourceRoot) | Out-Null
& $tarApplication -xf $sourceArchive -C $sourceRoot
if ($LASTEXITCODE -ne 0) { throw "Unable to extract the pinned runner-tools source tree." }
Remove-Item -LiteralPath $sourceArchive -Force

foreach ($item in @(Get-ChildItem Env: | Where-Object {
    $_.Name -cmatch $pythonEnvironmentPattern
})) {
    $priorPythonEnvironment[[string]$item.Name] = [string]$item.Value
    Remove-Item -LiteralPath ("Env:" + $item.Name)
}
$env:PYTHONDONTWRITEBYTECODE = "1"
$env:PYTHONSAFEPATH = "1"
$env:PIP_CONFIG_FILE = "NUL"
$env:PIP_DISABLE_PIP_VERSION_CHECK = "1"
$env:PIP_NO_INPUT = "1"

$pythonExecutable = $null
$pythonPrefix = @()
Push-Location $sessionRoot
try {
    $pythonCandidates = @(
        [ordered]@{
            names = @("python.exe", "python3.exe", "python", "python3")
            prefix = @()
        }
    )
    if (-not $isBootstrapAdministrator) {
        $pythonCandidates = @(
            [ordered]@{ names = @("py.exe", "py"); prefix = @("-3") }
        ) + $pythonCandidates
    }
    foreach ($candidate in $pythonCandidates) {
        try {
            $candidatePath = Get-BootstrapApplicationPath -Names $candidate.names
        } catch {
            continue
        }
        & $candidatePath @($candidate.prefix) -I -S -c `
            "import sys; raise SystemExit(sys.version_info < (3, 11))" 2>$null
        if ($LASTEXITCODE -eq 0) {
            $pythonExecutable = $candidatePath
            $pythonPrefix = @($candidate.prefix)
            break
        }
    }
    if (-not $pythonExecutable -and -not $isBootstrapAdministrator) {
        $mise = Get-Command mise -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($mise) {
            $misePython = (& $mise.Source which python 2>$null | Out-String).Trim()
            if ($LASTEXITCODE -eq 0 -and
                (Test-Path -LiteralPath $misePython -PathType Leaf)) {
                & $misePython -I -S -c `
                    "import sys; raise SystemExit(sys.version_info < (3, 11))" 2>$null
                if ($LASTEXITCODE -eq 0) {
                    $pythonExecutable = $misePython
                    $pythonPrefix = @()
                }
            }
        }
    }
    if (-not $pythonExecutable) { throw "Python 3.11 or newer is required." }

    $environmentRoot = Join-Path $sessionRoot "venv"
    & $pythonExecutable @pythonPrefix -I -S -m venv $environmentRoot
    if ($LASTEXITCODE -ne 0) { throw "Unable to create the runner-tools environment." }
    $environmentPython = Join-Path $environmentRoot "Scripts\python.exe"
    & $environmentPython -I -m pip install `
        --disable-pip-version-check `
        --require-hashes `
        --requirement (Join-Path $sourceRoot "requirements\runtime.txt")
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to install locked runner-tools dependencies."
    }
    & $environmentPython -I -m pip install `
        --disable-pip-version-check `
        --no-build-isolation `
        --no-deps `
        $sourceRoot
    if ($LASTEXITCODE -ne 0) { throw "Unable to install runner tools." }
} finally {
    Pop-Location
}

if ($env:RUNNER_TOOLS_ENTRYPOINT) {
    $entrypoint = [IO.Path]::GetFullPath($env:RUNNER_TOOLS_ENTRYPOINT)
    if (-not (Test-Path -LiteralPath $entrypoint -PathType Leaf)) {
        throw "Consumer CLI entry point does not exist: '$entrypoint'."
    }
    & $environmentPython $entrypoint @RemainingArguments
    $bootstrapExitCode = $LASTEXITCODE
} else {
    $profilePath = Join-Path $projectRoot "runner-tools.yaml"
    Remove-Item Env:RUNNER_TOOLS_PROFILE -ErrorAction SilentlyContinue
    $directArguments = @(Resolve-DirectBootstrapArguments `
        -Arguments @($RemainingArguments) `
        -ProfilePath $profilePath)
    & $environmentPython -I -c "from runner_tools.cli import main; main()" `
        @directArguments
    $bootstrapExitCode = $LASTEXITCODE
}
} finally {
    foreach ($item in @(Get-ChildItem Env: | Where-Object {
        $_.Name -cmatch $pythonEnvironmentPattern
    })) {
        Remove-Item -LiteralPath ("Env:" + $item.Name)
    }
    foreach ($name in $priorPythonEnvironment.Keys) {
        Set-Item -LiteralPath ("Env:" + $name) -Value $priorPythonEnvironment[$name]
    }
    if (Test-Path -LiteralPath $sessionRoot) {
        Remove-Item -LiteralPath $sessionRoot -Recurse -Force
    }
}
exit $bootstrapExitCode
