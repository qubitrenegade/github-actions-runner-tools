"""Platform-first lifecycle providers."""

from __future__ import annotations

from typing import Any, Protocol

from runner_tools.config import RunnerProfile


class ProviderError(RuntimeError):
    """A provider could not safely complete the requested operation."""


class Provider(Protocol):
    """Minimal implemented-provider command boundary."""

    def execute(
        self,
        profile: RunnerProfile,
        action: str,
        *,
        current_runner_job: bool = False,
        dry_run: bool = False,
    ) -> dict[str, Any]:
        """Execute one provider lifecycle action and return JSON evidence."""


def get_provider(platform_name: str, mode: str) -> Provider:
    """Resolve only providers that actually exist in this release."""

    if (platform_name, mode) == ("windows", "bare-metal"):
        from runner_tools.providers.windows.bare_metal import WindowsBareMetalProvider

        return WindowsBareMetalProvider()
    if (platform_name, mode) == ("linux", "container"):
        from runner_tools.providers.linux.container import LinuxContainerProvider

        return LinuxContainerProvider()
    raise ProviderError(
        f"Provider '{platform_name}/{mode}' is defined by the profile schema but is not "
        "implemented in this release."
    )
