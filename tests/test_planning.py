from __future__ import annotations

import re
from pathlib import Path

import pytest

from runner_tools.config import load_profile
from runner_tools.planning import build_plan

ROOT = Path(__file__).resolve().parents[1]


def test_plan_is_platform_first_and_marks_v1_macos_unimplemented() -> None:
    profile = load_profile(ROOT / "examples" / "runner-tools.yaml")
    plan = build_plan(profile)
    by_platform = {item["platform"]: item for item in plan["plans"]}
    assert by_platform["linux"]["provider"] == "container"
    assert by_platform["linux"]["implemented"] is True
    assert by_platform["windows"]["provider"] == "bare-metal"
    assert by_platform["windows"]["implemented"] is True
    assert by_platform["macos"]["provider"] == "bare-metal"
    assert by_platform["macos"]["implemented"] is False
    assert by_platform["macos"]["enabled"] is False
    assert plan["extensions"] == {
        "local_commands": {"directory": "tools/commands", "enabled": ["hello"]}
    }


def test_plan_adds_system_labels_without_profile_duplication() -> None:
    profile = load_profile(ROOT / "examples" / "runner-tools.yaml")
    linux = build_plan(profile, "linux")["plans"][0]
    assert linux["labels"] == ["self-hosted", "Linux", "X64", "example"]
    assert linux["runner_names"] == ["build-host-example-linux-1"]

    windows = build_plan(profile, "windows")["plans"][0]
    assert windows["runner_names"] == ["build-host-example-win"]


def test_unconfigured_platform_is_rejected() -> None:
    profile = load_profile(ROOT / "examples" / "runner-tools.yaml")
    del profile.data["platforms"]["macos"]
    with pytest.raises(ValueError, match="not configured"):
        build_plan(profile, "macos")


def test_derived_runner_names_are_bounded_safe_unique_and_deterministic(
) -> None:
    profile = load_profile(ROOT / "examples" / "runner-tools.yaml")
    profile.data["project"]["instance"] = "instance" * 8
    profile.data["project"]["host_id"] = "host" * 16
    profile.data["platforms"]["linux"]["container"]["count"] = 3

    first = build_plan(profile)
    second = build_plan(profile)
    names = [
        runner_name
        for platform_plan in first["plans"]
        for runner_name in platform_plan["runner_names"]
    ]

    assert first == second
    assert len(names) == len(set(names))
    assert all(len(name) <= 64 for name in names)
    assert all(re.fullmatch(r"[a-z0-9_.-]+", name) for name in names)


def test_runner_names_do_not_depend_on_the_current_hostname(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    profile = load_profile(ROOT / "examples" / "runner-tools.yaml")
    expected = build_plan(profile)
    monkeypatch.setattr("platform.node", lambda: "renamed-host")

    assert build_plan(profile) == expected
