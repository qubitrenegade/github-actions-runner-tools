[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RemainingArguments
)

$ErrorActionPreference = "Stop"
if ([Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT) {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw ("projectctl: refusing to execute checkout-owned code as Administrator; " +
            "use a separately downloaded, checksum-verified bootstrap/install.ps1")
    }
}

$projectRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
$ref = (Get-Content -LiteralPath (Join-Path $projectRoot ".runner-tools-version") -Raw).Trim()
if ($ref -notmatch '^[0-9a-fA-F]{40}$') {
    throw "projectctl: invalid .runner-tools-version"
}
$ref = $ref.ToLowerInvariant()
$trustedOrigin = "https://github.com/qubitrenegade/github-actions-runner-tools.git"
$originUrl = if ($env:RUNNER_TOOLS_ORIGIN) {
    $env:RUNNER_TOOLS_ORIGIN
} else {
    $trustedOrigin
}
$isOptedInLocal = (
    $env:RUNNER_TOOLS_ALLOW_LOCAL_ORIGIN -ceq "1" -and
    [IO.Path]::IsPathFullyQualified($originUrl) -and
    (Test-Path -LiteralPath $originUrl -PathType Container)
)
if ($originUrl -cne $trustedOrigin -and -not $isOptedInLocal) {
    throw "projectctl: origin must be the canonical repository or an opted-in local test path"
}

function Get-ProjectctlApplicationPath {
    param([Parameter(Mandatory = $true)][string[]]$Names)

    foreach ($name in $Names) {
        $command = Get-Command $name -CommandType Application -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($command) {
            return [IO.Path]::GetFullPath([string]$command.Source)
        }
    }
    throw "projectctl: required application was not found: $($Names -join ', ')"
}

$gitApplication = Get-ProjectctlApplicationPath -Names @("git.exe", "git")
$sessionRoot = Join-Path ([IO.Path]::GetTempPath()) (
    "runner-tools-bootstrap-" + [Guid]::NewGuid().ToString("N")
)
[IO.Directory]::CreateDirectory($sessionRoot) | Out-Null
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
        if ($LASTEXITCODE -ne 0) {
            throw "projectctl: unable to initialize isolated Git repository"
        }
        & $gitApplication "--git-dir=$gitDirectory" fetch --depth=1 $originUrl $ref
        if ($LASTEXITCODE -ne 0) {
            throw "projectctl: unable to fetch pin '$ref'"
        }
        $resolved = (& $gitApplication "--git-dir=$gitDirectory" rev-parse FETCH_HEAD |
            Out-String).Trim()
        if ($LASTEXITCODE -ne 0 -or $resolved -cne $ref) {
            throw "projectctl: fetched commit does not match the requested pin"
        }
        & $gitApplication "--git-dir=$gitDirectory" fsck --strict --no-dangling $resolved
        if ($LASTEXITCODE -ne 0) {
            throw "projectctl: fetched Git objects failed verification"
        }
        $archive = Join-Path $sessionRoot "bootstrap.zip"
        & $gitApplication "--git-dir=$gitDirectory" archive `
            --format=zip `
            "--output=$archive" `
            $resolved `
            bootstrap/install.ps1
        if ($LASTEXITCODE -ne 0) {
            throw "projectctl: unable to materialize verified bootstrap"
        }
    } finally {
        foreach ($item in @(Get-ChildItem Env: | Where-Object { $_.Name -like "GIT_*" })) {
            Remove-Item -LiteralPath ("Env:" + $item.Name)
        }
        foreach ($name in $priorGitEnvironment.Keys) {
            Set-Item -LiteralPath ("Env:" + $name) -Value $priorGitEnvironment[$name]
        }
    }

    $sourceRoot = Join-Path $sessionRoot "source"
    Expand-Archive -LiteralPath $archive -DestinationPath $sourceRoot
    $temporary = Join-Path $sourceRoot "bootstrap\install.ps1"
    if (-not (Test-Path -LiteralPath $temporary -PathType Leaf)) {
        throw "projectctl: verified commit lacks bootstrap/install.ps1"
    }
    $env:RUNNER_TOOLS_PROJECT_ROOT = $projectRoot
    $env:RUNNER_TOOLS_ENTRYPOINT = Join-Path $projectRoot "tools\projectctl.py"
    $env:RUNNER_TOOLS_PROFILE = Join-Path $projectRoot "runner-tools.yaml"
    $env:RUNNER_TOOLS_ORIGIN = $originUrl
    $env:RUNNER_TOOLS_VERIFIED_REF = $ref
    & $temporary @RemainingArguments
    exit $LASTEXITCODE
} finally {
    Remove-Item -LiteralPath $sessionRoot -Recurse -Force -ErrorAction SilentlyContinue
}
