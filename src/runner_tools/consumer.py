"""Strict construction of a consumer CLI with declared local extensions."""

from __future__ import annotations

from pathlib import Path

import click
from clickwork import create_cli

from runner_tools.config import ProfileError, load_profile


def _casefolded(values: set[str]) -> dict[str, str]:
    return {value.casefold(): value for value in values}


def create_consumer_cli(*, name: str, profile_path: Path) -> click.Group:
    """Create a strict CLI only when discovered local commands match the profile."""

    profile = load_profile(profile_path)
    commands_dir = profile.local_commands_directory
    if not commands_dir.is_relative_to(profile.project_root):
        raise ProfileError(
            "Local extension directory resolves outside the consumer repository: "
            f"'{commands_dir}'."
        )
    local_cli = create_cli(
        name=f"{name}-local-contract",
        commands_dir=commands_dir,
        discovery_mode="dev",
        strict=True,
    )
    installed_cli = create_cli(
        name=f"{name}-installed-contract",
        discovery_mode="installed",
        strict=True,
    )
    local_names = set(local_cli.commands)
    installed_names = set(installed_cli.commands)
    declared_names = set(profile.local_command_names)
    if local_names != declared_names:
        missing = sorted(declared_names - local_names)
        undeclared = sorted(local_names - declared_names)
        details: list[str] = []
        if missing:
            details.append("declared but not discovered: " + ", ".join(missing))
        if undeclared:
            details.append("discovered but not declared: " + ", ".join(undeclared))
        raise ProfileError("Local extension declaration mismatch (" + "; ".join(details) + ").")
    local_folded = _casefolded(local_names)
    installed_folded = _casefolded(installed_names)
    collisions = sorted(local_folded.keys() & installed_folded.keys())
    if collisions:
        rendered = [
            f"{local_folded[key]} (installed as {installed_folded[key]})" for key in collisions
        ]
        raise ProfileError(
            "Local extension commands collide with installed shared commands: "
            + ", ".join(rendered)
        )
    return create_cli(name=name, commands_dir=commands_dir, strict=True)
