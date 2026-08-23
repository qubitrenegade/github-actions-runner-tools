"""Read-only provider planning shared by the CLI and tests."""

from __future__ import annotations

import hashlib
from typing import Any, cast

from runner_tools.config import RunnerProfile

_SYSTEM_LABELS = {
    "linux": "Linux",
    "windows": "Windows",
    "macos": "macOS",
}
_PROTOTYPE_PROVIDERS = {("linux", "container"), ("windows", "bare-metal")}
_RUNNER_NAME_LIMIT = 64


def _bounded_runner_name(value: str) -> str:
    if len(value) <= _RUNNER_NAME_LIMIT:
        return value
    digest = hashlib.sha256(value.encode("utf-8")).hexdigest()[:12]
    prefix = value[: _RUNNER_NAME_LIMIT - len(digest) - 1].rstrip("-")
    return f"{prefix}-{digest}"


def build_plan(profile: RunnerProfile, platform_name: str | None = None) -> dict[str, Any]:
    """Build deterministic, non-mutating plans for selected configured platforms."""

    configured = cast(dict[str, dict[str, Any]], profile.data["platforms"])
    if platform_name is not None and platform_name not in configured:
        raise ValueError(f"Platform '{platform_name}' is not configured in '{profile.path}'.")
    selected = [platform_name] if platform_name else list(configured)
    host = profile.host_id.casefold()
    plans: list[dict[str, Any]] = []
    for name in selected:
        assert name is not None
        platform = configured[name]
        runner = cast(dict[str, Any], platform["runner"])
        provider = cast(str, platform["provider"])
        architecture = cast(str, runner["architecture"])
        custom_labels = cast(list[str], runner["labels"])
        count = 1
        if name == "linux":
            count = cast(int, platform["container"]["count"])
        suffix = {"linux": "linux", "windows": "win", "macos": "mac"}[name]
        raw_runner_names = (
            [f"{host}-{profile.instance}-{suffix}"]
            if count == 1 and name != "linux"
            else [
                f"{host}-{profile.instance}-{suffix}-{index}"
                for index in range(1, count + 1)
            ]
        )
        runner_names = [_bounded_runner_name(value) for value in raw_runner_names]
        plans.append(
            {
                "platform": name,
                "provider": provider,
                "enabled": cast(bool, platform["enabled"]),
                "implemented": (name, provider) in _PROTOTYPE_PROVIDERS,
                "repository": profile.repository,
                "instance": profile.instance,
                "host_id": profile.host_id,
                "runner_names": runner_names,
                "labels": [
                    "self-hosted",
                    _SYSTEM_LABELS[name],
                    architecture.upper(),
                    *custom_labels,
                ],
                "capabilities": cast(list[str], runner["capabilities"]),
                "settings": platform["container"]
                if provider == "container"
                else platform["bare_metal"],
            }
        )
    return {
        "schema_version": 1,
        "profile": str(profile.path),
        "profile_sha256": profile.canonical_sha256,
        "extensions": {
            "local_commands": {
                "directory": str(
                    profile.data["extensions"]["local_commands"]["directory"]
                ),
                "enabled": list(profile.local_command_names),
            }
        },
        "plans": plans,
    }
