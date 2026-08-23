[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ConfigPath
)

$ErrorActionPreference = "Stop"
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if ($principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw "The consumer bootstrap child must run with a genuine standard-user token."
}

$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json
$env:PATH = [string]$config.tool_path
$env:TEMP = [string]$config.temp
$env:TMP = [string]$config.temp
$env:RUNNER_TOOLS_ORIGIN = [string]$config.local_origin
$env:RUNNER_TOOLS_ALLOW_LOCAL_ORIGIN = "1"
New-Item -ItemType Directory -Path $env:TEMP | Out-Null

$projectctl = Join-Path ([string]$config.consumer) "tools/projectctl.ps1"
$output = & ([string]$config.powershell) `
    -NoLogo `
    -NoProfile `
    -NonInteractive `
    -File $projectctl `
    runner validate
if ($LASTEXITCODE -ne 0) {
    throw "Consumer bootstrap returned exit code $LASTEXITCODE."
}
$jsonLine = @($output | Where-Object { $_ -match '^\s*\{' } | Select-Object -Last 1)
if ($jsonLine.Count -ne 1) {
    throw "Consumer bootstrap did not emit its validation JSON."
}
$result = $jsonLine[0] | ConvertFrom-Json
if (-not $result.valid -or $result.profile -cne [string]$config.expected_profile) {
    throw "Consumer bootstrap did not retain its repository-bound profile."
}
[ordered]@{
    standard_user = $true
    profile = [string]$result.profile
} | ConvertTo-Json -Compress
