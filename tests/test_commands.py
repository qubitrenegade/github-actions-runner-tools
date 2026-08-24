from __future__ import annotations

from pathlib import Path
from unittest.mock import Mock, patch

import click
import pytest
from clickwork import CliContext

from runner_tools.commands.runner import _PROFILE_META_KEY, _execute
from runner_tools.config import RunnerProfile, load_profile


@pytest.fixture
def profile() -> RunnerProfile:
    return load_profile(Path("examples/runner-tools.yaml"))


@pytest.mark.parametrize(
    ("root_dry_run", "command_dry_run", "expected"),
    [
        (False, False, False),
        (False, True, True),
        (True, False, True),
        (True, True, True),
    ],
)
def test_execute_combines_root_and_command_dry_run(
    profile: RunnerProfile,
    root_dry_run: bool,
    command_dry_run: bool,
    expected: bool,
) -> None:
    context = click.Context(
        click.Command("runner-tools"),
        obj=CliContext(dry_run=root_dry_run),
    )
    context.meta[_PROFILE_META_KEY] = profile
    provider = Mock()
    provider.execute.return_value = {"changed": False}

    with patch(
        "runner_tools.commands.runner.get_provider",
        return_value=provider,
    ):
        _execute(context, "linux", "remove", dry_run=command_dry_run)

    provider.execute.assert_called_once_with(
        profile,
        "remove",
        current_runner_job=False,
        dry_run=expected,
    )
