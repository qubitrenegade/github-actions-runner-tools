"""Bridge from validated profiles to the hardened native PowerShell provider."""

from __future__ import annotations

import ctypes
import json
import os
import shutil
import subprocess
from importlib import resources
from pathlib import Path
from typing import Any, cast

from runner_tools.config import RunnerProfile
from runner_tools.planning import build_plan
from runner_tools.providers import ProviderError

_ACTIONS = {
    "doctor": "Doctor",
    "inspect": "Inspect",
    "install": "Install",
    "remove": "Remove",
    "restart": "Restart",
    "status": "Status",
}


def _is_windows_administrator() -> bool:
    """Return whether the current Windows token has administrator authority."""

    if os.name != "nt":
        return False
    windll = ctypes.windll  # type: ignore[attr-defined]
    shell32 = windll.shell32
    shell32.IsUserAnAdmin.restype = ctypes.c_bool
    return bool(shell32.IsUserAnAdmin())


def _powershell_executable() -> str:
    """Resolve the bootstrap-bound PowerShell used for privileged lifecycle work."""

    configured = os.environ.get("RUNNER_TOOLS_TRUSTED_PWSH")
    if _is_windows_administrator() and not configured:
        raise ProviderError(
            "Elevated Windows lifecycle requires the verified projectctl bootstrap."
        )
    candidate = configured or shutil.which("pwsh.exe") or shutil.which("pwsh")
    if not candidate:
        raise ProviderError("PowerShell 7 is required for the Windows bare-metal provider.")
    path = Path(candidate)
    if not path.is_absolute() or not path.is_file():
        raise ProviderError("The selected PowerShell executable is not an absolute file path.")
    return str(path)


def _provider_script() -> Path:
    packaged = resources.files("runner_tools.providers.windows").joinpath(
        "assets", "runner.ps1"
    )
    if packaged.is_file():
        return Path(str(packaged))
    source = (
        Path(__file__).resolve().parents[4]
        / "platforms"
        / "windows"
        / "bare-metal"
        / "runner.ps1"
    )
    if not source.is_file():
        raise ProviderError("The Windows bare-metal PowerShell provider is missing.")
    return source


class WindowsBareMetalProvider:
    """Execute the Windows service lifecycle using explicit validated arguments."""

    def execute(
        self,
        profile: RunnerProfile,
        action: str,
        *,
        current_runner_job: bool = False,
        dry_run: bool = False,
    ) -> dict[str, Any]:
        native_action = _ACTIONS.get(action)
        if native_action is None:
            raise ProviderError(f"Windows bare metal does not support action '{action}'.")
        platform_value = profile.data["platforms"].get("windows")
        if not isinstance(platform_value, dict):
            raise ProviderError("The profile does not configure Windows.")
        platform = cast(dict[str, Any], platform_value)
        if not cast(bool, platform["enabled"]) and action not in {
            "inspect",
            "remove",
            "status",
        }:
            raise ProviderError("The Windows provider is disabled in the profile.")
        pwsh = _powershell_executable()

        owner, repository = profile.repository.split("/", maxsplit=1)
        plan = build_plan(profile, "windows")["plans"][0]
        settings = cast(dict[str, str], platform["bare_metal"])
        runner = cast(dict[str, Any], platform["runner"])
        command = [
            pwsh,
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-File",
            str(_provider_script()),
            native_action,
            "-Owner",
            owner,
            "-Repository",
            repository,
            "-RepositoryRoot",
            str(profile.project_root),
            "-RunnerName",
            cast(list[str], plan["runner_names"])[0],
            "-RunnerRoot",
            settings["runner_root"],
            "-WorkDirectory",
            settings["work_directory"],
            "-ToolCacheDirectory",
            settings["tool_cache"],
            "-CustomLabelsCsv",
            ",".join(cast(list[str], runner["labels"])),
            "-RunnerGroup",
            cast(str, runner.get("group", "Default")),
            "-RequiredCapabilitiesCsv",
            ",".join(cast(list[str], runner["capabilities"])),
        ]
        if current_runner_job:
            command.append("-CurrentRunnerJob")
        if dry_run and native_action in {"Install", "Remove", "Restart"}:
            command.append("-WhatIf")
        completed = subprocess.run(command, text=True, capture_output=True, check=False)
        if completed.returncode != 0:
            detail = completed.stderr.strip() or completed.stdout.strip()
            raise ProviderError(f"Windows provider failed: {detail}")
        try:
            result = json.loads(completed.stdout)
        except json.JSONDecodeError as error:
            raise ProviderError("Windows provider did not return one JSON document.") from error
        if not isinstance(result, dict):
            raise ProviderError("Windows provider JSON result must be an object.")
        return cast(dict[str, Any], result)
