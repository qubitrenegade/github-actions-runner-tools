#!/usr/bin/env python3
"""Example consumer CLI with installed shared commands and local extensions."""

from __future__ import annotations

from pathlib import Path

from runner_tools.consumer import create_consumer_cli

cli = create_consumer_cli(
    name="projectctl",
    profile_path=Path(__file__).resolve().parent.parent / "runner-tools.yaml",
)

if __name__ == "__main__":
    cli()
