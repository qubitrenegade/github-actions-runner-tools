"""Runner profile validation and lifecycle command group."""

from __future__ import annotations

import json
import os
from pathlib import Path
from typing import Any, cast

import click
from clickwork import CliContext

from runner_tools.config import PROFILE_NAME, ProfileError, RunnerProfile, load_profile
from runner_tools.planning import build_plan
from runner_tools.providers import ProviderError, get_provider

_PROFILE_META_KEY = "runner_tools_profile"


def _profile(context: click.Context) -> RunnerProfile:
    return cast(RunnerProfile, context.find_root().meta[_PROFILE_META_KEY])


@click.group(name="runner")
@click.option(
    "--profile",
    "profile_path",
    default=lambda: Path(os.environ.get("RUNNER_TOOLS_PROFILE", PROFILE_NAME)),
    type=click.Path(path_type=Path, dir_okay=False),
    show_default=True,
    help="Consumer runner-tools YAML profile.",
)
@click.pass_context
def cli(context: click.Context, profile_path: Path) -> None:
    """Validate, inspect, and manage repository-scoped runners."""

    try:
        context.find_root().meta[_PROFILE_META_KEY] = load_profile(profile_path)
    except ProfileError as error:
        raise click.ClickException(str(error)) from error


@cli.command()
@click.pass_context
def validate(context: click.Context) -> None:
    """Validate the complete profile without mutating local or remote state."""

    profile = _profile(context)
    click.echo(
        json.dumps(
            {
                "valid": True,
                "profile": str(profile.path),
                "profile_sha256": profile.canonical_sha256,
            },
            sort_keys=True,
        )
    )


@cli.command()
@click.option("--platform", "platform_name", type=click.Choice(["linux", "windows", "macos"]))
@click.pass_context
def plan(context: click.Context, platform_name: str | None) -> None:
    """Print the exact non-mutating plan for one or every configured platform."""

    profile = _profile(context)
    try:
        result: dict[str, Any] = build_plan(profile, platform_name)
    except ValueError as error:
        raise click.ClickException(str(error)) from error
    click.echo(json.dumps(result, indent=2, sort_keys=True))


def _execute(
    context: click.Context,
    platform_name: str,
    action: str,
    *,
    current_runner_job: bool = False,
    dry_run: bool = False,
) -> None:
    profile = _profile(context)
    root_context = context.find_root().obj
    root_dry_run = (
        root_context.dry_run if isinstance(root_context, CliContext) else False
    )
    configured = profile.data["platforms"].get(platform_name)
    if not isinstance(configured, dict):
        raise click.ClickException(f"Platform '{platform_name}' is not configured.")
    try:
        provider = get_provider(platform_name, cast(str, configured["provider"]))
        result = provider.execute(
            profile,
            action,
            current_runner_job=current_runner_job,
            dry_run=dry_run or root_dry_run,
        )
    except ProviderError as error:
        raise click.ClickException(str(error)) from error
    click.echo(json.dumps(result, indent=2, sort_keys=True))


def _platform_option(function: Any) -> Any:
    return click.option(
        "--platform",
        "platform_name",
        required=True,
        type=click.Choice(["linux", "windows", "macos"]),
    )(function)


@cli.command()
@_platform_option
@click.option("--dry-run", is_flag=True, help="Ask the provider to preview mutations.")
@click.pass_context
def install(context: click.Context, platform_name: str, dry_run: bool) -> None:
    """Install or start the selected provider."""

    _execute(context, platform_name, "install", dry_run=dry_run)


@cli.command()
@_platform_option
@click.option("--dry-run", is_flag=True, help="Ask the provider to preview mutations.")
@click.pass_context
def up(context: click.Context, platform_name: str, dry_run: bool) -> None:
    """Alias for install, matching container-oriented operator vocabulary."""

    _execute(context, platform_name, "install", dry_run=dry_run)


@cli.command()
@_platform_option
@click.pass_context
def status(context: click.Context, platform_name: str) -> None:
    """Report exact local and remote provider state."""

    _execute(context, platform_name, "status")


@cli.command()
@_platform_option
@click.option(
    "--current-runner-job",
    is_flag=True,
    help="Bind Windows readiness evidence to the active service job.",
)
@click.pass_context
def doctor(context: click.Context, platform_name: str, current_runner_job: bool) -> None:
    """Audit requested provider capabilities without provisioning them."""

    _execute(context, platform_name, "doctor", current_runner_job=current_runner_job)


@cli.command()
@_platform_option
@click.option("--dry-run", is_flag=True, help="Ask the provider to preview mutations.")
@click.pass_context
def restart(context: click.Context, platform_name: str, dry_run: bool) -> None:
    """Restart the exact owned provider instance."""

    _execute(context, platform_name, "restart", dry_run=dry_run)


@cli.command()
@_platform_option
@click.option("--dry-run", is_flag=True, help="Ask the provider to preview mutations.")
@click.pass_context
def remove(context: click.Context, platform_name: str, dry_run: bool) -> None:
    """Remove the exact registration while preserving documented caches."""

    _execute(context, platform_name, "remove", dry_run=dry_run)


@cli.command()
@_platform_option
@click.option("--dry-run", is_flag=True, help="Ask the provider to preview mutations.")
@click.pass_context
def down(context: click.Context, platform_name: str, dry_run: bool) -> None:
    """Alias for remove, matching container-oriented operator vocabulary."""

    _execute(context, platform_name, "remove", dry_run=dry_run)
