"""Example repository-local command discovered alongside shared runner commands."""

from __future__ import annotations

import click


@click.command(name="hello")
def cli() -> None:
    """Prove that consumer-owned commands can extend the shared CLI."""

    click.echo("hello from the consumer repository")
