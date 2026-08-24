from __future__ import annotations

from pathlib import Path
from typing import Any

import click
import pytest

from runner_tools.config import ProfileError
from runner_tools.consumer import create_consumer_cli

ROOT = Path(__file__).resolve().parents[1]
PROFILE = ROOT / "examples" / "runner-tools.yaml"


def _group(name: str, commands: list[str]) -> click.Group:
    group = click.Group(name)
    for command_name in commands:
        group.add_command(click.Command(command_name))
    return group


def test_consumer_cli_requires_exact_declared_extensions_and_strict_discovery(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    calls: list[dict[str, Any]] = []

    def fake_create_cli(**kwargs: Any) -> click.Group:
        calls.append(kwargs)
        mode = kwargs.get("discovery_mode", "auto")
        if mode == "dev":
            return _group("local", ["hello"])
        if mode == "installed":
            return _group("installed", ["runner"])
        return _group("combined", ["hello", "runner"])

    monkeypatch.setattr("runner_tools.consumer.create_cli", fake_create_cli)
    cli = create_consumer_cli(name="projectctl", profile_path=PROFILE)

    assert set(cli.commands) == {"hello", "runner"}
    assert [call.get("discovery_mode", "auto") for call in calls] == [
        "dev",
        "installed",
        "auto",
    ]
    assert all(call["strict"] is True for call in calls)


@pytest.mark.parametrize(
    ("local", "installed", "match"),
    [
        (["other"], ["runner"], "declaration mismatch"),
        (["hello"], ["runner", "HELLO"], "collide with installed"),
    ],
)
def test_consumer_cli_rejects_undeclared_or_colliding_extensions(
    monkeypatch: pytest.MonkeyPatch,
    local: list[str],
    installed: list[str],
    match: str,
) -> None:
    def fake_create_cli(**kwargs: Any) -> click.Group:
        mode = kwargs.get("discovery_mode", "auto")
        if mode == "dev":
            return _group("local", local)
        if mode == "installed":
            return _group("installed", installed)
        raise AssertionError("combined CLI must not be built after a contract failure")

    monkeypatch.setattr("runner_tools.consumer.create_cli", fake_create_cli)
    with pytest.raises(ProfileError, match=match):
        create_consumer_cli(name="projectctl", profile_path=PROFILE)
