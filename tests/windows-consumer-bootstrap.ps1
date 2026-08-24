[CmdletBinding()]
param()

$ErrorActionPreference = "Stop"
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw "The Windows consumer bootstrap smoke requires Windows."
}
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "The smoke-test harness requires Administrator to create its disposable standard user."
}

$repositoryRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot ".."))
$smokeId = [Guid]::NewGuid().ToString("N")
$userName = "rt-smoke-$($smokeId.Substring(0, 8))"
$smokeRoot = Join-Path $env:SystemDrive "runner-tools-smoke-$smokeId"
$consumer = Join-Path $smokeRoot "consumer"
$localOrigin = Join-Path $smokeRoot "origin.git"
$childScript = Join-Path $smokeRoot "consumer-child.ps1"
$configPath = Join-Path $smokeRoot "consumer-config.json"
$standardOutput = Join-Path $smokeRoot "consumer.stdout"
$standardError = Join-Path $smokeRoot "consumer.stderr"
$userCreated = $false

$randomPassword = [Convert]::ToBase64String(
    [Security.Cryptography.RandomNumberGenerator]::GetBytes(24)
) + "aA1!"
$securePassword = ConvertTo-SecureString $randomPassword -AsPlainText -Force
$credential = [Management.Automation.PSCredential]::new(
    "$env:COMPUTERNAME\$userName",
    $securePassword
)
$randomPassword = $null

try {
    New-LocalUser `
        -Name $userName `
        -Password $securePassword `
        -PasswordNeverExpires `
        -UserMayNotChangePassword | Out-Null
    $userCreated = $true

    New-Item -ItemType Directory -Path $smokeRoot | Out-Null
    $smokePrincipal = "$env:COMPUTERNAME\$userName"
    & "$env:SystemRoot\System32\icacls.exe" `
        $smokeRoot `
        "/inheritance:r" `
        "/grant:r" `
        "BUILTIN\Administrators:(OI)(CI)F" `
        "NT AUTHORITY\SYSTEM:(OI)(CI)F" `
        "${smokePrincipal}:(OI)(CI)M" | Out-Null
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to grant the disposable standard user access to its smoke-test root."
    }

    git init --bare $localOrigin | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Unable to initialize the local bootstrap origin." }
    git -C $repositoryRoot push $localOrigin HEAD:refs/heads/bootstrap-smoke | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "Unable to populate the local bootstrap origin." }

    New-Item -ItemType Directory -Path (Join-Path $consumer "tools") | Out-Null
    Copy-Item `
        (Join-Path $repositoryRoot "examples/consumer/tools/projectctl.ps1") `
        (Join-Path $consumer "tools/projectctl.ps1")
    Copy-Item `
        (Join-Path $repositoryRoot "examples/consumer/tools/projectctl.py") `
        (Join-Path $consumer "tools/projectctl.py")
    Copy-Item `
        (Join-Path $repositoryRoot "examples/consumer/tools/commands") `
        (Join-Path $consumer "tools/commands") `
        -Recurse
    Copy-Item `
        (Join-Path $repositoryRoot "examples/.runner") `
        (Join-Path $consumer ".runner") `
        -Recurse
    Copy-Item `
        (Join-Path $repositoryRoot "examples/runner-tools.yaml") `
        (Join-Path $consumer "runner-tools.yaml")
    (git -C $repositoryRoot rev-parse HEAD).Trim() |
        Set-Content -LiteralPath (Join-Path $consumer ".runner-tools-version") -NoNewline
    Copy-Item `
        (Join-Path $PSScriptRoot "windows-consumer-bootstrap-child.ps1") `
        $childScript

    $python = (Get-Command python.exe -CommandType Application).Source
    $git = (Get-Command git.exe -CommandType Application).Source
    $pwsh = (Get-Command pwsh.exe -CommandType Application).Source
    $toolPath = @(
        (Split-Path -Parent $python),
        (Split-Path -Parent $git),
        (Split-Path -Parent $pwsh),
        (Join-Path $env:SystemRoot "System32"),
        $env:SystemRoot
    ) -join ";"
    [ordered]@{
        consumer = $consumer
        expected_profile = (Join-Path $consumer "runner-tools.yaml")
        local_origin = $localOrigin
        powershell = $pwsh
        temp = (Join-Path $smokeRoot "temp")
        tool_path = $toolPath
    } | ConvertTo-Json | Set-Content -LiteralPath $configPath

    $process = Start-Process `
        -FilePath $pwsh `
        -Credential $credential `
        -LoadUserProfile `
        -WorkingDirectory $smokeRoot `
        -ArgumentList @(
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-File",
            $childScript,
            "-ConfigPath",
            $configPath
        ) `
        -RedirectStandardOutput $standardOutput `
        -RedirectStandardError $standardError `
        -Wait `
        -PassThru
    if ($process.ExitCode -ne 0) {
        $diagnostic = Get-Content -LiteralPath $standardError -Raw -ErrorAction SilentlyContinue
        throw "Standard-user consumer bootstrap failed with exit $($process.ExitCode): $diagnostic"
    }
    $result = Get-Content -LiteralPath $standardOutput -Raw | ConvertFrom-Json
    if (-not $result.standard_user -or $result.profile -cne (Join-Path $consumer "runner-tools.yaml")) {
        throw "Consumer bootstrap did not prove a standard-user, repository-bound profile."
    }
} finally {
    if ($userCreated) {
        Remove-LocalUser -Name $userName -ErrorAction SilentlyContinue
    }
    Remove-Item -LiteralPath $smokeRoot -Recurse -Force -ErrorAction SilentlyContinue
}
