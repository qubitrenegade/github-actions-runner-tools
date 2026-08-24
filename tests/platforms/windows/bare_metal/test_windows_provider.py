from __future__ import annotations

import subprocess
from pathlib import Path
from unittest.mock import patch

import pytest

from runner_tools.config import load_profile
from runner_tools.providers import ProviderError
from runner_tools.providers.windows.bare_metal import (
    WindowsBareMetalProvider,
    _powershell_executable,
)

ROOT = Path(__file__).resolve().parents[4]


def test_provider_rejects_non_mapping_windows_configuration() -> None:
    profile = load_profile(ROOT / "examples" / "runner-tools.yaml")
    profile.data["platforms"]["windows"] = "invalid"

    with pytest.raises(ProviderError, match="does not configure Windows"):
        WindowsBareMetalProvider().execute(profile, "status")


def test_disabled_provider_allows_removal_but_not_install() -> None:
    profile = load_profile(ROOT / "examples" / "runner-tools.yaml")
    profile.data["platforms"]["windows"]["enabled"] = False
    completed = subprocess.CompletedProcess(
        args=[],
        returncode=0,
        stdout='{"changed": false}',
        stderr="",
    )

    with (
        patch(
            "runner_tools.providers.windows.bare_metal._powershell_executable",
            return_value="/trusted/pwsh",
        ),
        patch(
            "runner_tools.providers.windows.bare_metal.subprocess.run",
            return_value=completed,
        ) as run,
    ):
        result = WindowsBareMetalProvider().execute(
            profile,
            "remove",
            dry_run=True,
        )

    assert result == {"changed": False}
    command = run.call_args.args[0]
    assert "Remove" in command
    assert "-WhatIf" in command

    with pytest.raises(ProviderError, match="disabled"):
        WindowsBareMetalProvider().execute(profile, "install")


def test_elevated_provider_requires_bootstrap_bound_powershell(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.delenv("RUNNER_TOOLS_TRUSTED_PWSH", raising=False)
    with (
        patch(
            "runner_tools.providers.windows.bare_metal._is_windows_administrator",
            return_value=True,
        ),
        pytest.raises(ProviderError, match="verified projectctl bootstrap"),
    ):
        _powershell_executable()
