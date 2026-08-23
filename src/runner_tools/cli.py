"""Installed Clickwork CLI entry point."""

from __future__ import annotations

from pathlib import Path

from clickwork import create_cli

cli = create_cli(
    name="runner-tools",
    commands_dir=Path(__file__).resolve().parent / "commands",
    strict=True,
)


def main() -> None:
    """Run the installed command group."""

    cli()
