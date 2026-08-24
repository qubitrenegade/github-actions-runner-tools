from __future__ import annotations

import json
import os
import shutil
import subprocess
from pathlib import Path
from typing import cast

import pytest

ROOT = Path(__file__).resolve().parents[1]
PWSH = shutil.which("pwsh.exe") or shutil.which("pwsh")


def _invoke_direct_argument_policy(arguments: list[str]) -> dict[str, object]:
    assert PWSH is not None
    script_path = str(ROOT / "bootstrap" / "install.ps1").replace("'", "''")
    expression = (
        "$tokens=$null;$errors=$null;"
        f"$ast=[Management.Automation.Language.Parser]::ParseFile('{script_path}',"
        "[ref]$tokens,[ref]$errors);"
        "$definition=$ast.Find({param($node) "
        "$node -is [Management.Automation.Language.FunctionDefinitionAst] -and "
        "$node.Name -ceq 'Resolve-DirectBootstrapArguments'},$true);"
        "if($null -eq $definition){throw 'argument policy function not found'};"
        "Invoke-Expression $definition.Extent.Text;"
        "$inputArguments=@(ConvertFrom-Json $env:RUNNER_TOOLS_TEST_ARGUMENTS);"
        "try{$result=@(Resolve-DirectBootstrapArguments "
        "-Arguments $inputArguments -ProfilePath 'C:\\bound\\runner-tools.yaml');"
        "[ordered]@{ok=$true;result=$result}|ConvertTo-Json -Compress}"
        "catch{[ordered]@{ok=$false;error=$_.Exception.Message}|ConvertTo-Json -Compress}"
    )
    completed = subprocess.run(
        [PWSH, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", expression],
        text=True,
        capture_output=True,
        check=False,
        env={
            **os.environ,
            "POWERSHELL_TELEMETRY_OPTOUT": "1",
            "RUNNER_TOOLS_TEST_ARGUMENTS": json.dumps(arguments),
        },
    )
    assert completed.returncode == 0, completed.stderr
    payload: object = json.loads(completed.stdout)
    assert isinstance(payload, dict)
    return cast(dict[str, object], payload)


def test_posix_bootstrap_and_consumer_shim_parse() -> None:
    for relative in ("bootstrap/install.sh", "examples/consumer/tools/projectctl"):
        completed = subprocess.run(
            ["sh", "-n", str(ROOT / relative)],
            text=True,
            capture_output=True,
            check=False,
        )
        assert completed.returncode == 0, completed.stderr


@pytest.mark.skipif(PWSH is None, reason="PowerShell 7 is not installed")
def test_powershell_bootstrap_and_consumer_shim_parse() -> None:
    assert PWSH is not None
    paths = [
        ROOT / "bootstrap" / "install.ps1",
        ROOT / "examples" / "consumer" / "tools" / "projectctl.ps1",
    ]
    quoted_paths = [str(path).replace("'", "''") for path in paths]
    parse_calls = [
        "$tokens=$null;$errors=$null;"
        "[void][Management.Automation.Language.Parser]::ParseFile("
        f"'{path}',[ref]$tokens,[ref]$errors);"
        "if($errors.Count -ne 0){$errors | Out-String | Write-Error;exit 1}"
        for path in quoted_paths
    ]
    expression = "$ErrorActionPreference='Stop';" + ";".join(parse_calls)
    completed = subprocess.run(
        [PWSH, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", expression],
        text=True,
        capture_output=True,
        check=False,
        env={**os.environ, "POWERSHELL_TELEMETRY_OPTOUT": "1"},
    )
    assert completed.returncode == 0, completed.stderr


def test_consumer_version_pin_is_an_explicit_nonfunctional_placeholder() -> None:
    pin = (ROOT / "examples" / "consumer" / ".runner-tools-version").read_text(
        encoding="utf-8"
    ).strip()
    assert pin == "0" * 40


def test_bootstraps_do_not_evaluate_version_file_contents() -> None:
    shell = (ROOT / "bootstrap" / "install.sh").read_text(encoding="utf-8")
    powershell = (ROOT / "bootstrap" / "install.ps1").read_text(encoding="utf-8")
    assert "source \"$version_file\"" not in shell
    assert "eval " not in shell
    assert "Invoke-Expression" not in powershell


def test_consumer_shims_bind_profile_to_repository_root() -> None:
    shell = (ROOT / "examples" / "consumer" / "tools" / "projectctl").read_text(
        encoding="utf-8"
    )
    powershell = (
        ROOT / "examples" / "consumer" / "tools" / "projectctl.ps1"
    ).read_text(encoding="utf-8")

    assert 'RUNNER_TOOLS_PROFILE="$project_root/runner-tools.yaml"' in shell
    assert '$env:RUNNER_TOOLS_PROFILE = Join-Path $projectRoot "runner-tools.yaml"' in powershell


def test_direct_powershell_bootstrap_binds_profile_to_repository_root() -> None:
    powershell = (ROOT / "bootstrap" / "install.ps1").read_text(encoding="utf-8")
    direct = powershell.split("} else {\n    $profilePath =", 1)[1].split(
        "$bootstrapExitCode = $LASTEXITCODE", 1
    )[0]
    policy = powershell.split("function Resolve-DirectBootstrapArguments {", 1)[1].split(
        "$ErrorActionPreference", 1
    )[0]

    assert 'Join-Path $projectRoot "runner-tools.yaml"' in direct
    assert '"runner",\n        "--profile",\n        $ProfilePath' in policy
    assert "Direct bootstrap owns the consumer profile" in policy
    assert "Remove-Item Env:RUNNER_TOOLS_PROFILE" in direct
    assert "Resolve-DirectBootstrapArguments" in direct
    assert "@directArguments" in direct
    assert "@RemainingArguments" not in direct


@pytest.mark.skipif(PWSH is None, reason="PowerShell 7 is not installed")
def test_direct_powershell_argument_policy_forces_exact_profile() -> None:
    result = _invoke_direct_argument_policy(
        ["runner", "remove", "--platform", "windows"]
    )
    assert result == {
        "ok": True,
        "result": [
            "runner",
            "--profile",
            "C:\\bound\\runner-tools.yaml",
            "remove",
            "--platform",
            "windows",
        ],
    }

    default_result = _invoke_direct_argument_policy([])
    assert default_result == {
        "ok": True,
        "result": ["runner", "--profile", "C:\\bound\\runner-tools.yaml", "validate"],
    }


@pytest.mark.skipif(PWSH is None, reason="PowerShell 7 is not installed")
@pytest.mark.parametrize(
    "arguments",
    [
        ["--verbose", "runner", "remove", "--platform", "windows"],
        ["-v", "runner", "remove", "--platform", "windows"],
        ["-vv", "runner", "remove", "--platform", "windows"],
        ["--quiet", "runner", "remove", "--platform", "windows"],
        ["-q", "runner", "remove", "--platform", "windows"],
        ["--dry-run", "runner", "remove", "--platform", "windows"],
        ["--env", "production", "runner", "remove", "--platform", "windows"],
        ["--env=production", "runner", "remove", "--platform", "windows"],
        ["--yes", "runner", "remove", "--platform", "windows"],
        ["-y", "runner", "remove", "--platform", "windows"],
        ["--help", "runner", "remove", "--platform", "windows"],
    ],
)
def test_direct_powershell_argument_policy_rejects_every_clickwork_root_option(
    arguments: list[str],
) -> None:
    result = _invoke_direct_argument_policy(arguments)
    assert result["ok"] is False
    assert "requires 'runner' as its first argument" in str(result["error"])


@pytest.mark.skipif(PWSH is None, reason="PowerShell 7 is not installed")
@pytest.mark.parametrize(
    "arguments",
    [
        ["runner", "--profile", "C:\\other\\runner-tools.yaml", "remove"],
        ["runner", "--profile=C:\\other\\runner-tools.yaml", "remove"],
    ],
)
def test_direct_powershell_argument_policy_rejects_profile_overrides(
    arguments: list[str],
) -> None:
    result = _invoke_direct_argument_policy(arguments)
    assert result["ok"] is False
    assert "owns the consumer profile" in str(result["error"])


def test_direct_posix_bootstrap_forces_profile_and_rejects_root_options() -> None:
    shell = (ROOT / "bootstrap" / "install.sh").read_text(encoding="utf-8")
    assert "set -- runner validate" in shell
    assert '[ "$1" != "runner" ]' in shell
    assert "Clickwork root options are not accepted" in shell
    assert 'runner --profile "$project_root/runner-tools.yaml" "$@"' in shell


def test_bootstraps_require_commit_pins_and_fresh_verified_materialization() -> None:
    shell = (ROOT / "bootstrap" / "install.sh").read_text(encoding="utf-8")
    powershell = (ROOT / "bootstrap" / "install.ps1").read_text(encoding="utf-8")

    assert "v[0-9]" not in shell
    assert "fsck --strict --no-dangling" in shell
    assert "git --git-dir=\"$git_directory\" archive" in shell
    assert "acquire_lock" in shell
    assert "worktree add --detach" not in shell
    assert "environment_manifest" not in shell
    assert "v[0-9]" not in powershell
    assert "fsck --strict --no-dangling" in powershell
    assert '"--git-dir=$gitDirectory" archive' in powershell
    assert "Get-BootstrapMutex" in powershell
    assert "worktree add --detach" not in powershell
    assert "environmentManifest" not in powershell


def test_bootstraps_ignore_all_prior_git_repository_configuration() -> None:
    shell = (ROOT / "bootstrap" / "install.sh").read_text(encoding="utf-8")
    powershell = (ROOT / "bootstrap" / "install.ps1").read_text(encoding="utf-8")
    shell_shim = (ROOT / "examples" / "consumer" / "tools" / "projectctl").read_text(
        encoding="utf-8"
    )
    powershell_shim = (
        ROOT / "examples" / "consumer" / "tools" / "projectctl.ps1"
    ).read_text(encoding="utf-8")

    for source in (shell, shell_shim):
        assert "RUNNER_TOOLS_CHECKOUT" not in source
        assert "status --porcelain" not in source
        assert "remote get-url" not in source
        assert "git init --bare" in source
        assert "GIT_CONFIG_NOSYSTEM" in source
        assert "GIT_CONFIG_GLOBAL" in source
        assert "GIT_TERMINAL_PROMPT" in source
    for source in (powershell, powershell_shim):
        assert "RUNNER_TOOLS_CHECKOUT" not in source
        assert "status --porcelain" not in source
        assert "remote get-url" not in source
        assert "$gitApplication init --bare" in source
        assert "GIT_CONFIG_NOSYSTEM" in source
        assert "GIT_CONFIG_GLOBAL" in source
        assert "GIT_TERMINAL_PROMPT" in source

    assert "raw.githubusercontent.com" not in shell_shim
    assert "raw.githubusercontent.com" not in powershell_shim
    assert "cat-file" in shell_shim
    assert '"${resolved}:bootstrap/install.sh"' in shell_shim
    assert "bootstrap/install.ps1" in powershell_shim
    assert "--format=zip" in powershell_shim


def test_bootstraps_reject_alternate_origins_and_scrub_git_environment() -> None:
    shell = (ROOT / "bootstrap" / "install.sh").read_text(encoding="utf-8")
    powershell = (ROOT / "bootstrap" / "install.ps1").read_text(encoding="utf-8")
    shell_shim = (ROOT / "examples" / "consumer" / "tools" / "projectctl").read_text(
        encoding="utf-8"
    )
    powershell_shim = (
        ROOT / "examples" / "consumer" / "tools" / "projectctl.ps1"
    ).read_text(encoding="utf-8")

    for source in (shell, shell_shim):
        assert 'trusted_origin="https://github.com/qubitrenegade/' in source
        assert '"$trusted_origin")' in source
        assert "RUNNER_TOOLS_ALLOW_LOCAL_ORIGIN" in source
        assert "env -i" in source
    for source in (powershell, powershell_shim):
        assert '$trustedOrigin = "https://github.com/qubitrenegade/' in source
        assert "$originUrl -cne $trustedOrigin" in source
        assert "RUNNER_TOOLS_ALLOW_LOCAL_ORIGIN" in source
        assert 'Where-Object { $_.Name -like "GIT_*" }' in source
        assert '-clike "GIT_*"' not in source


def test_elevated_windows_bootstrap_uses_protected_staging_and_no_consumer_python() -> None:
    powershell = (ROOT / "bootstrap" / "install.ps1").read_text(encoding="utf-8")
    shim = (
        ROOT / "examples" / "consumer" / "tools" / "projectctl.ps1"
    ).read_text(encoding="utf-8")

    assert "CommonApplicationData" in powershell
    assert "[IO.FileSystemAclExtensions]::Create" in powershell
    assert "SetAccessRuleProtection($true, $false)" in powershell
    assert "FileSystemRights]::DeleteSubdirectoriesAndFiles" in powershell
    assert '"S-1-5-32-544"' in powershell
    assert '"S-1-5-18"' in powershell
    assert powershell.index("$sessionRoot = New-BootstrapSessionRoot") < powershell.index(
        "$gitApplication init --bare"
    )
    assert "Consumer CLI entry points are forbidden in an elevated bootstrap" in powershell
    administrator_check = "$isBootstrapAdministrator = Test-BootstrapAdministrator"
    elevated_guard = "if ($isBootstrapAdministrator) {"
    assert powershell.index(administrator_check) < powershell.index("$originUrl =")
    assert powershell.index(elevated_guard) < powershell.index("$ref = if ($verifiedRef)")
    assert "Elevated bootstrap requires the canonical runner-tools origin" in powershell
    assert "Elevated bootstrap forbids the local-origin test override" in powershell
    assert "Elevated bootstrap forbids a version-file override" in powershell
    assert "Elevated bootstrap requires an explicit RUNNER_TOOLS_VERIFIED_REF" in powershell
    assert "Direct bootstrap owns the consumer profile" in powershell
    refusal = "refusing to execute checkout-owned code as Administrator"
    assert refusal in shim
    assert shim.index(refusal) < shim.index("$projectRoot =")
    assert shim.index(refusal) < shim.index("Get-Content -LiteralPath")


def test_bootstrap_execution_is_bound_to_verified_ref_and_isolated_runtimes() -> None:
    shell = (ROOT / "bootstrap" / "install.sh").read_text(encoding="utf-8")
    shell_shim = (ROOT / "examples" / "consumer" / "tools" / "projectctl").read_text(
        encoding="utf-8"
    )
    powershell = (ROOT / "bootstrap" / "install.ps1").read_text(encoding="utf-8")
    powershell_shim = (
        ROOT / "examples" / "consumer" / "tools" / "projectctl.ps1"
    ).read_text(encoding="utf-8")

    assert 'RUNNER_TOOLS_VERIFIED_REF="$ref"' in shell_shim
    assert 'verified_ref="${RUNNER_TOOLS_VERIFIED_REF:-}"' in shell
    assert shell.index('if [ -n "$verified_ref" ]') < shell.index('sed -e')
    assert "$env:RUNNER_TOOLS_VERIFIED_REF = $ref" in powershell_shim
    assert "$ref = if ($verifiedRef)" in powershell

    assert shell.index('if [ "$(id -u)" -eq 0 ]') < shell.index("python_command=\"\"")
    assert "safe_python()" in shell
    assert "runtime_python()" in shell
    assert "env -i" in shell
    assert "PIP_CONFIG_FILE=/dev/null" in shell
    assert '"$environment_root/bin/python" -I -m pip' in shell
    assert '"$python_command" -c' not in shell
    assert 'runtime_python "$environment_root/bin/python" "$entrypoint" "$@"' in shell
    assert 'RUNNER_TOOLS_PROFILE="${RUNNER_TOOLS_PROFILE:-}"' in shell
    assert 'GH_CONFIG_DIR="${GH_CONFIG_DIR:-}"' in shell
    assert 'CONTAINER_CONNECTION="${CONTAINER_CONNECTION:-}"' in shell
    assert 'XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-}"' in shell

    assert "Assert-BootstrapTrustedApplicationPath" in powershell
    assert "Get-Command $name -CommandType Application" in powershell
    assert "Get-Command $name -CommandType Application" in powershell_shim
    assert "$pythonEnvironmentPattern" in powershell
    assert "$environmentPython -I -m pip" in powershell
    assert "$env:RUNNER_TOOLS_TRUSTED_PWSH" in powershell
    assert "$env:RUNNER_TOOLS_TRUSTED_PWSH" not in powershell_shim


def test_windows_consumer_shim_contains_only_unprivileged_bootstrap_logic() -> None:
    shim = (ROOT / "examples" / "consumer" / "tools" / "projectctl.ps1").read_text(
        encoding="utf-8"
    )
    assert len(shim.splitlines()) < 150
    assert "refusing to execute checkout-owned code as Administrator" in shim
    for removed in (
        "New-ProjectctlDirectorySecurity",
        "Ensure-ProjectctlAdministrativeDirectory",
        "Assert-ProjectctlTrustedApplicationPath",
        "CommonApplicationData",
    ):
        assert removed not in shim


def test_bootstrap_locks_are_os_backed_and_alias_canonical() -> None:
    shell = (ROOT / "bootstrap" / "install.sh").read_text(encoding="utf-8")
    powershell = (ROOT / "bootstrap" / "install.ps1").read_text(encoding="utf-8")

    assert "fcntl.LOCK_EX | fcntl.LOCK_NB" in shell
    assert "os.path.realpath" in shell
    assert 'f"/tmp/runner-tools-bootstrap-{os.getuid()}"' in shell
    assert "os.O_NOFOLLOW" in shell
    assert 'exec 9<>"$lock_file"' in shell
    assert 'exec 9>"$lock_file"' not in shell
    assert '"$active_lock/pid"' not in shell
    assert "Resolve-BootstrapCanonicalPath" in powershell
    assert "ResolveLinkTarget($true)" in powershell
    assert "$canonicalPath.ToUpperInvariant()" in powershell
    assert '"$Purpose`0$normalizedPath"' in powershell
    assert '"Global\\RunnerTools-$Purpose-$digest"' in powershell


def test_bootstraps_never_execute_writable_checkout_or_environment_caches() -> None:
    shell = (ROOT / "bootstrap" / "install.sh").read_text(encoding="utf-8")
    powershell = (ROOT / "bootstrap" / "install.ps1").read_text(encoding="utf-8")

    for source in (shell, powershell):
        assert ".runner-tools-ready" not in source
        assert "venvs" not in source
    assert '"$source_root"' in shell
    assert "$sourceRoot" in powershell


def test_runtime_lock_covers_click_windows_dependency() -> None:
    lock = (ROOT / "requirements" / "runtime.txt").read_text(encoding="utf-8")
    assert 'colorama==0.4.6 ; platform_system == "Windows"' in lock
    assert 'typing-extensions==4.16.0 ; python_version < "3.13"' in lock
    assert "clickwork-1.0.0-py3-none-any.whl#sha256=f6c90303" in lock
    assert "76b83302f472db4ccc21e8a9f7dc37a4c52212af028fcbd316978d2caed554ce" not in lock


def test_development_lock_covers_ci_and_build_tools() -> None:
    lock = (ROOT / "requirements" / "dev.txt").read_text(encoding="utf-8")
    workflow = (ROOT / ".github" / "workflows" / "ci.yml").read_text(
        encoding="utf-8"
    )
    for package in ("build==", "mypy==", "pytest==", "ruff==", "types-jsonschema=="):
        assert package in lock
    assert 'colorama==0.4.6 ; platform_system == "Windows"' in lock
    assert "76b83302f472db4ccc21e8a9f7dc37a4c52212af028fcbd316978d2caed554ce" not in lock
    assert "--requirement requirements/dev.txt" in workflow
    assert "--no-build-isolation --no-deps ." in workflow
    assert "python -m build --no-isolation" in workflow
    assert "python tools/smoke-packages.py" in workflow
    assert "Smoke-test exact local-origin consumer bootstrap" in workflow
    assert '".[dev]"' not in workflow


def test_windows_ci_separates_admin_probe_from_standard_user_consumer_smoke() -> None:
    workflow = (ROOT / ".github" / "workflows" / "ci.yml").read_text(
        encoding="utf-8"
    )
    harness = (ROOT / "tests" / "windows-consumer-bootstrap.ps1").read_text(
        encoding="utf-8"
    )
    child = (ROOT / "tests" / "windows-consumer-bootstrap-child.ps1").read_text(
        encoding="utf-8"
    )

    assert "RUNNER_TOOLS_REQUIRE_WINDOWS_SERVICE_TEST" in workflow
    assert "tests/windows-consumer-bootstrap.ps1" in workflow
    assert "New-LocalUser" in harness
    assert "-Credential $credential" in harness
    assert "genuine standard-user token" in child
    assert "RUNNER_TOOLS_ALLOW_LOCAL_ORIGIN" in child
