"""Collision-safe Podman lifecycle for repository-scoped Linux runners."""

from __future__ import annotations

import hashlib
import importlib
import json
import os
import re
import stat
import subprocess
import tarfile
import tempfile
import time
import uuid
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass
from importlib import resources
from pathlib import Path, PurePosixPath
from typing import Any, cast

from runner_tools.config import RunnerProfile
from runner_tools.planning import build_plan
from runner_tools.providers import ProviderError

_LABEL_PREFIX = "io.github.qubitrenegade.runner-tools"
_ATTEMPT_LABEL_PREFIX = "runner-tools-attempt-"
_RESULT_PREFIX = "RUNNER_TOOLS_RESULT="
_GH_API = ("gh", "api", "--hostname", "github.com")
_SUPPORTED_ACTIONS = {"doctor", "install", "remove", "restart", "status"}
_SAFE_RESOURCE_NAME = re.compile(r"^[A-Za-z0-9_.-]{1,128}$")
_CONTEXT_EXCLUSION_RULES = (
    "**/.git",
    "**/.git/**",
    "**/.runner-tools",
    "**/.runner-tools/**",
)
_fcntl = importlib.import_module("fcntl") if os.name == "posix" else None


def _is_posix_host() -> bool:
    return os.name == "posix"


def _lifecycle_lock_keys(profile: RunnerProfile) -> list[str]:
    """Return every external namespace that one lifecycle transaction mutates."""

    linux = cast(dict[str, Any], profile.data["platforms"]["linux"])
    container = cast(dict[str, Any], linux["container"])
    connection = "\0".join(
        (
            os.environ.get("CONTAINER_CONNECTION", "default"),
            os.environ.get("CONTAINER_HOST", "local"),
        )
    )
    keys = {
        "podman\0runner-tools-global-lifecycle",
        f"podman\0{connection}\0runner-tools-lifecycle",
        f"podman\0{connection}\0image\0{cast(str, container['image'])}",
    }
    for runner_name, container_name, volume_name in LinuxContainerProvider._resource_names(
        profile
    ):
        keys.update(
            {
                f"github\0{profile.repository.casefold()}\0runner\0{runner_name.casefold()}",
                f"podman\0{connection}\0container\0{container_name}",
                f"podman\0{connection}\0volume\0{volume_name}",
            }
        )
    return sorted(keys)


def _lifecycle_lock_root() -> Path:
    """Return a caller-environment-independent per-user lock namespace."""

    return Path("/tmp") / f"runner-tools-{os.getuid()}"


@contextmanager
def _lifecycle_lock(profile: RunnerProfile) -> Iterator[None]:
    """Serialize all actual Linux lifecycle collision domains."""

    if _fcntl is None:
        raise ProviderError("Linux container lifecycle mutations require a POSIX host.")

    lock_root = _lifecycle_lock_root()
    try:
        lock_root.mkdir(mode=0o700)
    except FileExistsError:
        pass
    root_metadata = lock_root.lstat()
    if (
        not stat.S_ISDIR(root_metadata.st_mode)
        or root_metadata.st_uid != os.getuid()
        or root_metadata.st_mode & 0o077
    ):
        raise ProviderError(f"Linux lifecycle lock root is unsafe: '{lock_root}'.")

    descriptors: list[tuple[int, Path]] = []
    try:
        deadline = time.monotonic() + 30
        for identity in _lifecycle_lock_keys(profile):
            digest = hashlib.sha256(identity.encode("utf-8")).hexdigest()
            lock_path = lock_root / f"linux-resource-{digest}.lock"
            flags = os.O_RDWR | os.O_CREAT | os.O_CLOEXEC
            if hasattr(os, "O_NOFOLLOW"):
                flags |= os.O_NOFOLLOW
            descriptor = os.open(lock_path, flags, 0o600)
            descriptors.append((descriptor, lock_path))
            metadata = os.fstat(descriptor)
            if (
                not stat.S_ISREG(metadata.st_mode)
                or metadata.st_uid != os.getuid()
                or metadata.st_mode & 0o077
            ):
                raise ProviderError(f"Linux lifecycle lock file is unsafe: '{lock_path}'.")
            while True:
                try:
                    _fcntl.flock(descriptor, _fcntl.LOCK_EX | _fcntl.LOCK_NB)
                    break
                except BlockingIOError as error:
                    if time.monotonic() >= deadline:
                        raise ProviderError(
                            f"Timed out waiting for Linux lifecycle lock '{lock_path}'."
                        ) from error
                    time.sleep(0.1)
        yield
    finally:
        for descriptor, _ in reversed(descriptors):
            try:
                _fcntl.flock(descriptor, _fcntl.LOCK_UN)
            finally:
                os.close(descriptor)


@dataclass(frozen=True)
class CommandResult:
    """Captured process result used by the provider and its deterministic tests."""

    returncode: int
    stdout: str
    stderr: str


@dataclass(frozen=True)
class ConsumerBuildSnapshot:
    """One immutable consumer context and the digest derived from its exact bytes."""

    archive_path: Path
    containerfile: str
    build_input_sha256: str


@dataclass(frozen=True)
class BuiltImages:
    """Immutable image identities produced from one consumer snapshot."""

    build_input_sha256: str
    helper_image_id: str
    runtime_image_id: str


class Commands:
    """Small subprocess boundary so lifecycle behavior can be tested without a daemon."""

    def run(
        self,
        arguments: list[str],
        *,
        input_text: str | None = None,
        input_path: Path | None = None,
        check: bool = True,
    ) -> CommandResult:
        if input_text is not None and input_path is not None:
            raise ProviderError("A command cannot receive both text and file standard input.")
        stream = input_path.open("rb") if input_path is not None else None
        try:
            completed = subprocess.run(
                arguments,
                input=input_text,
                stdin=stream,
                text=True,
                capture_output=True,
                check=False,
            )
        finally:
            if stream is not None:
                stream.close()
        result = CommandResult(completed.returncode, completed.stdout, completed.stderr)
        if check and result.returncode != 0:
            detail = result.stderr.strip() or result.stdout.strip() or "no diagnostic output"
            raise ProviderError(f"Command failed ({' '.join(arguments)}): {detail}")
        return result


def _provider_asset(name: str) -> Path:
    packaged = resources.files("runner_tools.providers.linux").joinpath("assets", name)
    if packaged.is_file():
        return Path(str(packaged))
    source = (
        Path(__file__).resolve().parents[4]
        / "platforms"
        / "linux"
        / "container"
        / name
    )
    if not source.is_file():
        raise ProviderError(f"The Linux container provider asset '{name}' is missing.")
    return source


def _json_object(text: str, description: str) -> dict[str, Any]:
    try:
        value = json.loads(text)
    except json.JSONDecodeError as error:
        raise ProviderError(f"{description} did not return valid JSON.") from error
    if isinstance(value, list) and len(value) == 1 and isinstance(value[0], dict):
        return cast(dict[str, Any], value[0])
    if not isinstance(value, dict):
        raise ProviderError(f"{description} must return one JSON object.")
    return cast(dict[str, Any], value)


def _json_array(text: str, description: str) -> list[dict[str, Any]]:
    try:
        value = json.loads(text)
    except json.JSONDecodeError as error:
        raise ProviderError(f"{description} did not return valid JSON.") from error
    if not isinstance(value, list) or not all(isinstance(item, dict) for item in value):
        raise ProviderError(f"{description} must return one JSON array of objects.")
    return cast(list[dict[str, Any]], value)


def _identity_from_output(text: str) -> dict[str, Any]:
    markers = [line for line in text.splitlines() if line.startswith(_RESULT_PREFIX)]
    if len(markers) != 1:
        raise ProviderError("Runner inspection did not return exactly one identity marker.")
    identity = _json_object(markers[0][len(_RESULT_PREFIX) :], "Runner identity")
    if (
        isinstance(identity.get("agent_id"), bool)
        or not isinstance(identity.get("agent_id"), int)
        or cast(int, identity["agent_id"]) <= 0
    ):
        raise ProviderError("Runner identity is missing a positive immutable AgentId.")
    return identity


class LinuxContainerProvider:
    """Manage exact Podman resources and bind them to immutable GitHub AgentIds."""

    def __init__(self, commands: Commands | None = None) -> None:
        self._commands = commands or Commands()
        self._volume_mount_bindings: dict[
            tuple[str, str, str, int], tuple[int, int]
        ] = {}

    def execute(
        self,
        profile: RunnerProfile,
        action: str,
        *,
        current_runner_job: bool = False,
        dry_run: bool = False,
    ) -> dict[str, Any]:
        del current_runner_job
        if action not in _SUPPORTED_ACTIONS:
            raise ProviderError(f"Linux containers do not support action '{action}'.")
        if not _is_posix_host():
            raise ProviderError(
                "Linux container lifecycle and preview operations require a POSIX host."
            )
        linux = cast(dict[str, Any] | None, profile.data["platforms"].get("linux"))
        if linux is None:
            raise ProviderError("The profile does not configure Linux.")
        if not cast(bool, linux["enabled"]) and action not in {"remove", "status"}:
            raise ProviderError("The Linux provider is disabled in the profile.")
        if not dry_run:
            self._assert_rootless_podman()
        if action == "install":
            if dry_run:
                return self._install(profile, dry_run=True)
            with _lifecycle_lock(profile):
                return self._install(profile, dry_run=False)
        if action == "status":
            return self._status(profile)
        if action == "doctor":
            return self._doctor(profile)
        if action == "restart":
            if dry_run:
                return self._restart(profile, dry_run=True)
            with _lifecycle_lock(profile):
                return self._restart(profile, dry_run=False)
        if dry_run:
            return self._remove(profile, dry_run=True)
        with _lifecycle_lock(profile):
            return self._remove(profile, dry_run=False)

    def _run(
        self,
        arguments: list[str],
        *,
        input_text: str | None = None,
        input_path: Path | None = None,
        check: bool = True,
    ) -> CommandResult:
        return self._commands.run(
            arguments,
            input_text=input_text,
            input_path=input_path,
            check=check,
        )

    def _podman_exists(self, resource_type: str, name: str) -> bool:
        result = self._run(["podman", resource_type, "exists", name], check=False)
        if result.returncode not in {0, 1}:
            detail = result.stderr.strip() or result.stdout.strip()
            raise ProviderError(f"Unable to inspect Podman {resource_type} '{name}': {detail}")
        return result.returncode == 0

    def _assert_rootless_podman(self) -> None:
        result = self._run(
            [
                "podman",
                "info",
                "--format",
                "{{.Host.Security.Rootless}} {{.Host.ServiceIsRemote}}",
            ]
        )
        if result.stdout.strip() != "true false":
            raise ProviderError(
                "Linux runner lifecycle operations require local rootless Podman; "
                "remote Podman services cannot provide trustworthy host mountpoints."
            )

    def _podman_inspect(self, resource_type: str, name: str) -> dict[str, Any]:
        result = self._run(["podman", resource_type, "inspect", name])
        return _json_object(result.stdout, f"Podman {resource_type} inspection")

    @staticmethod
    def _normalize_image_id(value: Any, description: str) -> str:
        if not isinstance(value, str):
            raise ProviderError(f"{description} is missing its immutable image ID.")
        normalized = value.removeprefix("sha256:")
        if len(normalized) != 64 or any(
            character not in "0123456789abcdef" for character in normalized
        ):
            raise ProviderError(f"{description} has a malformed immutable image ID.")
        return f"sha256:{normalized}"

    @classmethod
    def _image_id(cls, inspection: dict[str, Any], image_name: str) -> str:
        return cls._normalize_image_id(
            inspection.get("Id"),
            f"Podman image '{image_name}'",
        )

    @classmethod
    def _container_image_id(
        cls,
        inspection: dict[str, Any],
        container_name: str,
    ) -> str:
        return cls._normalize_image_id(
            inspection.get("Image"),
            f"Podman container '{container_name}'",
        )

    @staticmethod
    def _container_id(inspection: dict[str, Any], container_name: str) -> str:
        container_id = inspection.get("Id")
        if (
            not isinstance(container_id, str)
            or len(container_id) != 64
            or any(character not in "0123456789abcdef" for character in container_id)
        ):
            raise ProviderError(
                f"Podman container '{container_name}' is missing its immutable 64-hex ID."
            )
        return container_id

    @staticmethod
    def _volume_identity(
        inspection: dict[str, Any], volume_name: str
    ) -> tuple[str, str, str, int]:
        name = inspection.get("Name")
        created_at = inspection.get("CreatedAt")
        mountpoint = inspection.get("Mountpoint")
        lock_number = inspection.get("LockNumber")
        if (
            name != volume_name
            or not isinstance(created_at, str)
            or not created_at
            or not isinstance(mountpoint, str)
            or not mountpoint
            or isinstance(lock_number, bool)
            or not isinstance(lock_number, int)
            or lock_number < 0
        ):
            raise ProviderError(
                f"Podman volume '{volume_name}' is missing stable local identity evidence."
            )
        return name, created_at, mountpoint, lock_number

    def _assert_same_owned_volume(
        self,
        profile: RunnerProfile,
        runner_name: str,
        container_name: str,
        volume_name: str,
        expected_identity: tuple[str, str, str, int],
    ) -> dict[str, Any]:
        inspection = self._assert_owned(
            profile,
            "volume",
            volume_name,
            self._volume_ownership(profile, runner_name, container_name),
        )
        actual_identity = self._volume_identity(inspection, volume_name)
        if actual_identity != expected_identity:
            raise ProviderError(
                f"Podman volume '{volume_name}' changed after lifecycle preflight."
            )
        return inspection

    @staticmethod
    def _assert_private_mountpoint_path(mountpoint: Path, volume_name: str) -> None:
        """Reject aliases and require a private, user-owned storage boundary."""

        if not mountpoint.is_absolute():
            raise ProviderError(
                f"Runner volume '{volume_name}' returned a non-absolute host mountpoint."
            )
        try:
            resolved = mountpoint.resolve(strict=True)
        except OSError as error:
            raise ProviderError(
                f"Runner volume '{volume_name}' host mountpoint cannot be resolved safely."
            ) from error
        if resolved != mountpoint:
            raise ProviderError(
                f"Runner volume '{volume_name}' host mountpoint contains an alias or symlink."
            )

        private_boundary = False
        for candidate in (mountpoint, *mountpoint.parents):
            metadata = candidate.lstat()
            if not stat.S_ISDIR(metadata.st_mode):
                raise ProviderError(
                    f"Runner volume '{volume_name}' host mountpoint has a non-directory ancestor."
                )
            if metadata.st_uid == os.getuid() and metadata.st_mode & 0o077 == 0:
                private_boundary = True
        if not private_boundary:
            raise ProviderError(
                f"Runner volume '{volume_name}' is not beneath a private user-owned "
                "storage boundary."
            )

    @contextmanager
    def _open_owned_volume_mountpoint(
        self,
        profile: RunnerProfile,
        runner_name: str,
        container_name: str,
        volume_name: str,
        expected_volume_identity: tuple[str, str, str, int],
        *,
        require_prior_binding: bool = False,
    ) -> Iterator[int]:
        """Open and bind an owned mountpoint to its exact directory inode."""

        self._assert_same_owned_volume(
            profile,
            runner_name,
            container_name,
            volume_name,
            expected_volume_identity,
        )
        mountpoint = Path(expected_volume_identity[2])
        self._assert_private_mountpoint_path(mountpoint, volume_name)
        before = mountpoint.lstat()
        flags = os.O_RDONLY | os.O_CLOEXEC
        if hasattr(os, "O_DIRECTORY"):
            flags |= os.O_DIRECTORY
        if hasattr(os, "O_NOFOLLOW"):
            flags |= os.O_NOFOLLOW
        try:
            descriptor = os.open(mountpoint, flags)
        except OSError as error:
            raise ProviderError(
                f"Cannot open owned Podman volume mountpoint for '{volume_name}'."
            ) from error
        try:
            opened = os.fstat(descriptor)
            current = mountpoint.lstat()
            binding = (opened.st_dev, opened.st_ino)
            if (
                not stat.S_ISDIR(opened.st_mode)
                or opened.st_uid != os.getuid()
                or opened.st_mode & 0o022
                or binding != (before.st_dev, before.st_ino)
                or binding != (current.st_dev, current.st_ino)
            ):
                raise ProviderError(
                    f"Runner volume '{volume_name}' has an unsafe or replaced host mountpoint."
                )
            prior = self._volume_mount_bindings.get(expected_volume_identity)
            if require_prior_binding and prior is None:
                raise ProviderError(
                    f"Runner volume '{volume_name}' lacks a preflighted mountpoint binding."
                )
            if prior is not None and prior != binding:
                raise ProviderError(
                    f"Runner volume '{volume_name}' mountpoint inode changed after preflight."
                )
            self._volume_mount_bindings[expected_volume_identity] = binding
            self._assert_same_owned_volume(
                profile,
                runner_name,
                container_name,
                volume_name,
                expected_volume_identity,
            )
            yield descriptor
        finally:
            os.close(descriptor)

    @staticmethod
    def _labels_from_inspection(resource_type: str, inspection: dict[str, Any]) -> dict[str, str]:
        if resource_type == "volume":
            raw = inspection.get("Labels", {})
        else:
            config = inspection.get("Config", {})
            raw = config.get("Labels", {}) if isinstance(config, dict) else {}
        if raw is None:
            return {}
        if not isinstance(raw, dict) or not all(
            isinstance(key, str) and isinstance(value, str) for key, value in raw.items()
        ):
            raise ProviderError(f"Podman {resource_type} returned malformed labels.")
        return cast(dict[str, str], raw)

    @staticmethod
    def _ownership(profile: RunnerProfile, kind: str) -> dict[str, str]:
        return {
            f"{_LABEL_PREFIX}.managed": "true",
            f"{_LABEL_PREFIX}.repository": profile.repository.casefold(),
            f"{_LABEL_PREFIX}.instance": profile.instance,
            f"{_LABEL_PREFIX}.platform": "linux",
            f"{_LABEL_PREFIX}.provider": "container",
            f"{_LABEL_PREFIX}.kind": kind,
        }

    @classmethod
    def _runner_ownership(
        cls,
        profile: RunnerProfile,
        kind: str,
        runner_name: str,
    ) -> dict[str, str]:
        return {
            **cls._ownership(profile, kind),
            f"{_LABEL_PREFIX}.host-id": profile.host_id.casefold(),
            f"{_LABEL_PREFIX}.runner-name": runner_name,
        }

    @classmethod
    def _volume_ownership(
        cls,
        profile: RunnerProfile,
        runner_name: str,
        container_name: str,
    ) -> dict[str, str]:
        return {
            **cls._runner_ownership(profile, "volume", runner_name),
            f"{_LABEL_PREFIX}.container-name": container_name,
        }

    @staticmethod
    def _label_arguments(labels: dict[str, str]) -> list[str]:
        arguments: list[str] = []
        for key, value in sorted(labels.items()):
            arguments.extend(["--label", f"{key}={value}"])
        return arguments

    def _assert_owned(
        self,
        profile: RunnerProfile,
        resource_type: str,
        name: str,
        expected: dict[str, str],
    ) -> dict[str, Any]:
        inspection = self._podman_inspect(resource_type, name)
        actual = self._labels_from_inspection(resource_type, inspection)
        mismatches = {
            key: {"expected": value, "actual": actual.get(key)}
            for key, value in expected.items()
            if actual.get(key) != value
        }
        if mismatches:
            raise ProviderError(
                f"Refusing foreign or drifted Podman {resource_type} '{name}': "
                f"{json.dumps(mismatches, sort_keys=True)}"
            )
        return inspection

    @staticmethod
    def _resource_names(profile: RunnerProfile) -> list[tuple[str, str, str]]:
        linux = cast(dict[str, Any], profile.data["platforms"]["linux"])
        container = cast(dict[str, Any], linux["container"])
        runner_names = cast(list[str], build_plan(profile, "linux")["plans"][0]["runner_names"])
        return [
            (
                runner_name,
                f"{cast(str, container['container_prefix'])}-{index}",
                f"{cast(str, container['volume_prefix'])}-{index}",
            )
            for index, runner_name in enumerate(runner_names, start=1)
        ]

    def _managed_targets(self, profile: RunnerProfile) -> list[tuple[str, str, str]]:
        """Return desired targets plus every prior volume with exact stable ownership."""

        desired = self._resource_names(profile)
        listed = _json_array(
            self._run(["podman", "volume", "ls", "--format", "json"]).stdout,
            "Podman volume inventory",
        )
        base = {
            **self._ownership(profile, "volume"),
            f"{_LABEL_PREFIX}.host-id": profile.host_id.casefold(),
        }
        discovered: list[tuple[str, str, str]] = []
        for record in listed:
            volume_name = record.get("Name")
            if not isinstance(volume_name, str) or not volume_name:
                raise ProviderError("Podman volume inventory contains a malformed name.")
            inspection = self._podman_inspect("volume", volume_name)
            labels = self._labels_from_inspection("volume", inspection)
            if any(labels.get(key) != value for key, value in base.items()):
                continue
            runner_name = labels.get(f"{_LABEL_PREFIX}.runner-name")
            container_name = labels.get(f"{_LABEL_PREFIX}.container-name")
            if (
                not isinstance(runner_name, str)
                or not _SAFE_RESOURCE_NAME.fullmatch(runner_name)
                or not isinstance(container_name, str)
                or not _SAFE_RESOURCE_NAME.fullmatch(container_name)
                or not _SAFE_RESOURCE_NAME.fullmatch(volume_name)
            ):
                raise ProviderError(
                    f"Owned Podman volume '{volume_name}' has malformed retained coordinates."
                )
            discovered.append((runner_name, container_name, volume_name))

        all_targets = list(dict.fromkeys([*desired, *discovered]))
        runner_names: dict[str, tuple[str, str, str]] = {}
        for target in all_targets:
            previous = runner_names.setdefault(target[0].casefold(), target)
            if previous != target:
                raise ProviderError(
                    f"Multiple owned local targets claim GitHub runner name '{target[0]}'. "
                    "Restore the prior resource prefixes and remove it before renaming."
                )
        return all_targets

    @staticmethod
    def _remote_ownership_label(profile: RunnerProfile) -> str:
        ownership = hashlib.sha256(
            f"{profile.repository.casefold()}\0{profile.instance}\0linux".encode()
        ).hexdigest()[:16]
        return f"runner-tools-{ownership}"

    @classmethod
    def _custom_labels(cls, profile: RunnerProfile) -> list[str]:
        linux = cast(dict[str, Any], profile.data["platforms"]["linux"])
        configured = cast(list[str], cast(dict[str, Any], linux["runner"])["labels"])
        return [*configured, cls._remote_ownership_label(profile)]

    def _github_runners(self, profile: RunnerProfile) -> list[dict[str, Any]]:
        runners: list[dict[str, Any]] = []
        page = 1
        while True:
            endpoint = (
                f"repos/{profile.repository}/actions/runners?per_page=100&page={page}"
            )
            payload = _json_object(
                self._run([*_GH_API, endpoint]).stdout,
                "GitHub runner inventory",
            )
            batch = payload.get("runners")
            if not isinstance(batch, list) or not all(isinstance(item, dict) for item in batch):
                raise ProviderError("GitHub runner inventory contains malformed runner entries.")
            runners.extend(cast(list[dict[str, Any]], batch))
            if len(batch) < 100:
                return runners
            page += 1

    @staticmethod
    def _remote_by_name(runners: list[dict[str, Any]], name: str) -> dict[str, Any] | None:
        folded_name = name.casefold()
        matches = [
            runner
            for runner in runners
            if isinstance(runner.get("name"), str)
            and cast(str, runner["name"]).casefold() == folded_name
        ]
        if len(matches) > 1:
            raise ProviderError(f"GitHub returned duplicate runner name '{name}'.")
        return matches[0] if matches else None

    @staticmethod
    def _remote_by_id(runners: list[dict[str, Any]], agent_id: int) -> dict[str, Any] | None:
        matches = [runner for runner in runners if runner.get("id") == agent_id]
        if len(matches) > 1:
            raise ProviderError(f"GitHub returned duplicate AgentId '{agent_id}'.")
        return matches[0] if matches else None

    @staticmethod
    def _remote_label_names(remote: dict[str, Any]) -> set[str]:
        return set(LinuxContainerProvider._remote_labels(remote))

    @staticmethod
    def _remote_labels(remote: dict[str, Any]) -> dict[str, str]:
        labels = remote.get("labels")
        if not isinstance(labels, list):
            raise ProviderError("GitHub runner returned malformed labels.")
        parsed = {
            cast(str, label["name"]): cast(str, label["type"])
            for label in labels
            if isinstance(label, dict)
            and isinstance(label.get("name"), str)
            and isinstance(label.get("type"), str)
            and cast(str, label["type"]) in {"read-only", "custom"}
        }
        if len(parsed) != len(labels):
            raise ProviderError("GitHub runner returned malformed label entries.")
        return parsed

    @staticmethod
    def _architecture(profile: RunnerProfile) -> str:
        linux = cast(dict[str, Any], profile.data["platforms"]["linux"])
        return cast(str, cast(dict[str, Any], linux["runner"])["architecture"])

    @classmethod
    def _podman_platform(cls, profile: RunnerProfile) -> str:
        return {"x64": "linux/amd64", "arm64": "linux/arm64"}[cls._architecture(profile)]

    @classmethod
    def _system_labels(cls, profile: RunnerProfile) -> set[str]:
        architecture = {"x64": "X64", "arm64": "ARM64"}[cls._architecture(profile)]
        return {"self-hosted", "Linux", architecture}

    @staticmethod
    def _stable_system_labels() -> set[str]:
        """Return GitHub labels that identify the retained platform, not desired CPU."""

        return {"self-hosted", "Linux"}

    def _validate_remote(
        self,
        profile: RunnerProfile,
        remote: dict[str, Any],
        runner_name: str,
        agent_id: int,
        *,
        attempt_label: str | None = None,
        require_desired_labels: bool = False,
    ) -> None:
        remote_name = remote.get("name")
        if (
            remote.get("id") != agent_id
            or not isinstance(remote_name, str)
            or remote_name.casefold() != runner_name.casefold()
            or not isinstance(remote.get("os"), str)
            or cast(str, remote["os"]).casefold() != "linux"
        ):
            raise ProviderError(
                f"GitHub identity mismatch for '{runner_name}'; expected Linux AgentId "
                f"{agent_id}."
            )
        label_types = self._remote_labels(remote)
        labels = set(label_types)
        folded_labels = {label.casefold() for label in labels}
        if len(folded_labels) != len(labels):
            raise ProviderError(
                f"GitHub labels for '{runner_name}' contain case-insensitive duplicates."
            )
        stable = {
            self._remote_ownership_label(profile).casefold(),
            *(label.casefold() for label in self._stable_system_labels()),
        }
        if not stable.issubset(folded_labels):
            raise ProviderError(
                f"GitHub labels for '{runner_name}' lack stable platform ownership."
            )
        types_by_folded_name = {
            label.casefold(): label_type for label, label_type in label_types.items()
        }
        if any(
            types_by_folded_name.get(label.casefold()) != "read-only"
            for label in self._stable_system_labels()
        ):
            raise ProviderError(
                f"GitHub system labels for '{runner_name}' lack read-only provenance."
            )
        if types_by_folded_name.get(
            self._remote_ownership_label(profile).casefold()
        ) != "custom":
            raise ProviderError(
                f"GitHub ownership label for '{runner_name}' lacks custom provenance."
            )
        if not require_desired_labels and attempt_label is None:
            return
        expected = set(self._custom_labels(profile)).union(self._system_labels(profile))
        expected_folded = {label.casefold() for label in expected}
        permitted_sets = [expected_folded]
        if attempt_label is not None:
            permitted_sets.append(expected_folded.union({attempt_label.casefold()}))
        custom_expected = {
            label.casefold() for label in self._custom_labels(profile)
        }
        if attempt_label is not None and attempt_label.casefold() in folded_labels:
            custom_expected.add(attempt_label.casefold())
        desired_system = {
            label.casefold() for label in self._system_labels(profile)
        }
        provenance_valid = all(
            types_by_folded_name.get(label) == "custom" for label in custom_expected
        ) and all(
            types_by_folded_name.get(label) == "read-only" for label in desired_system
        )
        if folded_labels in permitted_sets and provenance_valid:
            return
        raise ProviderError(
            f"GitHub labels for '{runner_name}' are not the exact owned routing set."
        )

    def _remote_has_desired_labels(
        self,
        profile: RunnerProfile,
        remote: dict[str, Any],
    ) -> bool:
        try:
            labels_by_type = self._remote_labels(remote)
        except ProviderError:
            return False
        labels = set(labels_by_type)
        folded = {label.casefold() for label in labels}
        expected = set(self._custom_labels(profile)).union(self._system_labels(profile))
        types_by_folded_name = {
            label.casefold(): label_type for label, label_type in labels_by_type.items()
        }
        return (
            isinstance(remote.get("os"), str)
            and cast(str, remote["os"]).casefold() == "linux"
            and len(folded) == len(labels)
            and folded == {label.casefold() for label in expected}
            and all(
                types_by_folded_name.get(label.casefold()) == "read-only"
                for label in self._system_labels(profile)
            )
            and all(
                types_by_folded_name.get(label.casefold()) == "custom"
                for label in self._custom_labels(profile)
            )
        )

    def _remote_has_desired_architecture(
        self,
        profile: RunnerProfile,
        remote: dict[str, Any],
    ) -> bool:
        desired = {"x64": "x64", "arm64": "arm64"}[self._architecture(profile)]
        return desired in {label.casefold() for label in self._remote_label_names(remote)}

    @staticmethod
    def _image_settings(profile: RunnerProfile) -> tuple[str, str]:
        linux = cast(dict[str, Any], profile.data["platforms"]["linux"])
        container = cast(dict[str, Any], linux["container"])
        configured = PurePosixPath(cast(str, container["containerfile"]).replace("\\", "/"))
        return cast(str, container["image"]), configured.as_posix()

    def _helper_image_tag(self, profile: RunnerProfile) -> str:
        owner_digest = hashlib.sha256(
            f"{profile.repository}\0{profile.instance}".encode()
        ).hexdigest()[:12]
        return (
            f"localhost/runner-tools-helper:{self._image_digest()[:12]}-"
            f"{self._architecture(profile)}-{owner_digest}"
        )

    def _consumer_input_tag(self, profile: RunnerProfile, build_input: str) -> str:
        owner_digest = hashlib.sha256(
            f"{profile.repository}\0{profile.instance}".encode()
        ).hexdigest()[:12]
        return (
            f"localhost/runner-tools-consumer-input:"
            f"{build_input[:12]}-"
            f"{self._architecture(profile)}-{owner_digest}"
        )

    def _image_digest(self) -> str:
        digest = hashlib.sha256()
        for path in (
            _provider_asset("Containerfile"),
            _provider_asset("artifacts/runner-entrypoints.json"),
            _provider_asset("context.containerignore"),
            _provider_asset("runtime.Containerfile"),
            _provider_asset("entrypoint.sh"),
        ):
            digest.update(path.read_bytes())
        return digest.hexdigest()

    def _consumer_image_labels(
        self,
        profile: RunnerProfile,
        build_input: str,
    ) -> dict[str, str]:
        return {
            **self._ownership(profile, "consumer-image"),
            f"{_LABEL_PREFIX}.build-input-sha256": build_input,
        }

    @staticmethod
    def _write_consumer_context_archive(project_root: Path, archive_path: Path) -> None:
        """Write one canonical Podman context through no-follow directory handles."""

        configured_rules = tuple(
            _provider_asset("context.containerignore").read_text(encoding="utf-8").splitlines()
        )
        if configured_rules != _CONTEXT_EXCLUSION_RULES:
            raise ProviderError("The packaged consumer context exclusion policy is drifted.")
        excluded_roots = {".git", ".runner-tools"}
        stable_fields = ("st_dev", "st_ino", "st_mode", "st_size", "st_mtime_ns")

        def metadata_changed(before: os.stat_result, after: os.stat_result) -> bool:
            return any(
                getattr(before, field) != getattr(after, field)
                for field in stable_fields
            )

        def tar_info(name: str, metadata: os.stat_result) -> tarfile.TarInfo:
            info = tarfile.TarInfo(name)
            info.mode = metadata.st_mode & 0o7777
            info.uid = 0
            info.gid = 0
            info.uname = ""
            info.gname = ""
            info.mtime = 0
            return info

        directory_flags = os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC | os.O_NOFOLLOW
        file_flags = os.O_RDONLY | os.O_CLOEXEC | os.O_NOFOLLOW
        if hasattr(os, "O_NONBLOCK"):
            file_flags |= os.O_NONBLOCK

        def add_directory(
            archive: tarfile.TarFile,
            directory_fd: int,
            relative_parts: tuple[str, ...],
        ) -> None:
            names = sorted(os.listdir(directory_fd))
            for name in names:
                if name in excluded_roots:
                    continue
                member_parts = (*relative_parts, name)
                member_name = PurePosixPath(*member_parts).as_posix()
                before = os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
                info = tar_info(member_name, before)
                if stat.S_ISLNK(before.st_mode):
                    linkname = os.readlink(name, dir_fd=directory_fd)
                    after = os.stat(name, dir_fd=directory_fd, follow_symlinks=False)
                    if metadata_changed(before, after) or (
                        os.readlink(name, dir_fd=directory_fd) != linkname
                    ):
                        raise ProviderError(
                            f"Consumer build input changed while snapshotting '{member_name}'."
                        )
                    info.type = tarfile.SYMTYPE
                    info.linkname = linkname
                    archive.addfile(info)
                elif stat.S_ISREG(before.st_mode):
                    descriptor = os.open(name, file_flags, dir_fd=directory_fd)
                    with os.fdopen(descriptor, "rb") as payload:
                        opened = os.fstat(payload.fileno())
                        if metadata_changed(before, opened):
                            raise ProviderError(
                                f"Consumer build input changed while snapshotting '{member_name}'."
                            )
                        info.type = tarfile.REGTYPE
                        info.size = opened.st_size
                        archive.addfile(info, payload)
                        after = os.fstat(payload.fileno())
                        if metadata_changed(opened, after):
                            raise ProviderError(
                                f"Consumer build input changed while snapshotting '{member_name}'."
                            )
                elif stat.S_ISDIR(before.st_mode):
                    child_fd = os.open(name, directory_flags, dir_fd=directory_fd)
                    try:
                        opened = os.fstat(child_fd)
                        if metadata_changed(before, opened):
                            raise ProviderError(
                                f"Consumer build input changed while snapshotting '{member_name}'."
                            )
                        info.type = tarfile.DIRTYPE
                        archive.addfile(info)
                        add_directory(archive, child_fd, member_parts)
                        after = os.fstat(child_fd)
                        if metadata_changed(opened, after):
                            raise ProviderError(
                                f"Consumer build input changed while snapshotting '{member_name}'."
                            )
                    finally:
                        os.close(child_fd)
                else:
                    raise ProviderError(
                        "Consumer build context contains unsupported filesystem entry "
                        f"'{member_name}'."
                    )

        try:
            root_before = project_root.stat(follow_symlinks=False)
            root_fd = os.open(project_root, directory_flags)
            try:
                if metadata_changed(root_before, os.fstat(root_fd)):
                    raise ProviderError(
                        "Consumer repository changed while opening the build context."
                    )
                with tarfile.open(archive_path, "w", format=tarfile.PAX_FORMAT) as archive:
                    add_directory(archive, root_fd, ())
            finally:
                os.close(root_fd)
        except ProviderError:
            raise
        except (OSError, tarfile.TarError) as error:
            raise ProviderError(
                "Consumer build input changed or became unsafe while snapshotting."
            ) from error

    @contextmanager
    def _consumer_build_snapshot(
        self,
        profile: RunnerProfile,
    ) -> Iterator[ConsumerBuildSnapshot]:
        _, containerfile = self._image_settings(profile)
        with tempfile.TemporaryDirectory(prefix="runner-tools-context-") as temporary:
            archive_path = Path(temporary) / "context.tar"
            self._write_consumer_context_archive(profile.project_root, archive_path)
            try:
                with tarfile.open(archive_path, "r") as archive:
                    member = archive.getmember(containerfile)
                    ancestor = PurePosixPath()
                    for part in PurePosixPath(containerfile).parts[:-1]:
                        ancestor /= part
                        try:
                            ancestor_member = archive.getmember(ancestor.as_posix())
                        except KeyError as error:
                            raise ProviderError(
                                "Consumer Containerfile ancestor "
                                f"'{ancestor}' is absent from the snapshot."
                            ) from error
                        if not ancestor_member.isdir():
                            raise ProviderError(
                                "Consumer Containerfile ancestor "
                                f"'{ancestor}' is not a directory."
                            )
            except (KeyError, tarfile.TarError) as error:
                raise ProviderError(
                    f"Consumer Containerfile '{containerfile}' is absent from the snapshot."
                ) from error
            if not member.isfile():
                raise ProviderError(
                    f"Consumer Containerfile '{containerfile}' is not a regular file."
                )
            build_input = hashlib.sha256()
            build_input.update(self._image_digest().encode())
            build_input.update(self._architecture(profile).encode())
            with archive_path.open("rb") as stream:
                for block in iter(lambda: stream.read(1024 * 1024), b""):
                    build_input.update(block)
            yield ConsumerBuildSnapshot(
                archive_path=archive_path,
                containerfile=containerfile,
                build_input_sha256=build_input.hexdigest(),
            )

    def _consumer_build_input(self, profile: RunnerProfile) -> str:
        """Return the exact canonical context digest for diagnostics and tests."""

        with self._consumer_build_snapshot(profile) as snapshot:
            return snapshot.build_input_sha256

    @staticmethod
    def _desired_profile_digest(profile: RunnerProfile) -> str:
        linux = profile.data["platforms"]["linux"]
        canonical = json.dumps(linux, sort_keys=True, separators=(",", ":"))
        build_input = hashlib.sha256()
        build_input.update(canonical.encode("utf-8"))
        return build_input.hexdigest()

    def _inspect_owned_image_id(
        self,
        profile: RunnerProfile,
        reference: str,
        labels: dict[str, str],
    ) -> str:
        inspection = self._assert_owned(profile, "image", reference, labels)
        return self._image_id(inspection, reference)

    def _assert_consumer_input_has_no_onbuild(
        self,
        profile: RunnerProfile,
        image_id: str,
        labels: dict[str, str],
    ) -> None:
        inspection = self._assert_owned(profile, "image", image_id, labels)
        config = inspection.get("Config")
        if not isinstance(config, dict):
            raise ProviderError(
                f"Podman consumer input image '{image_id}' returned malformed configuration."
            )
        onbuild = config.get("OnBuild")
        if onbuild is not None and onbuild != []:
            raise ProviderError(
                "Consumer Containerfiles may not publish ONBUILD instructions; "
                "they would execute as root in the toolkit-owned final stage."
            )

    def _build_image(
        self,
        arguments: list[str],
        *,
        input_path: Path | None = None,
    ) -> str:
        """Build once and return the exact immutable image ID written by Podman."""

        with tempfile.TemporaryDirectory(prefix="runner-tools-iid-") as temporary:
            iidfile = Path(temporary) / "image-id"
            self._run(
                ["podman", "build", "--iidfile", str(iidfile), *arguments],
                input_path=input_path,
            )
            try:
                raw_id = iidfile.read_text(encoding="utf-8").strip()
            except OSError as error:
                raise ProviderError("Podman build did not write its immutable image ID.") from error
        return self._normalize_image_id(raw_id, "Podman build output")

    def _build_images(
        self,
        profile: RunnerProfile,
        snapshot: ConsumerBuildSnapshot,
    ) -> BuiltImages:
        image, _ = self._image_settings(profile)
        build_input = snapshot.build_input_sha256
        helper_tag = self._helper_image_tag(profile)
        helper_labels = self._ownership(profile, "helper-image")
        image_labels = self._consumer_image_labels(profile, build_input)
        consumer_input_tag = self._consumer_input_tag(profile, build_input)
        consumer_input_labels = {
            **self._ownership(profile, "consumer-input-image"),
            f"{_LABEL_PREFIX}.build-input-sha256": build_input,
        }
        references = (image, helper_tag, consumer_input_tag)
        if len(set(references)) != len(references):
            raise ProviderError(
                "Configured output, helper, and consumer-input image references must be distinct."
            )

        # Inspect every deterministic tag before the first build. A collision must
        # fail without pulling or publishing any other image.
        helper_exists = self._podman_exists("image", helper_tag)
        helper_id: str | None = None
        if helper_exists:
            helper_id = self._inspect_owned_image_id(
                profile,
                helper_tag,
                helper_labels,
            )
        runtime_inspection: dict[str, Any] | None = None
        if self._podman_exists("image", image):
            runtime_inspection = self._assert_owned(
                profile,
                "image",
                image,
                self._ownership(profile, "consumer-image"),
            )
        consumer_input_exists = self._podman_exists("image", consumer_input_tag)
        consumer_input_id: str | None = None
        if consumer_input_exists:
            consumer_input_id = self._inspect_owned_image_id(
                profile,
                consumer_input_tag,
                consumer_input_labels,
            )

        if helper_id is None:
            helper_id = self._build_image(
                [
                    "--platform",
                    self._podman_platform(profile),
                    "--file",
                    str(_provider_asset("Containerfile")),
                    "--tag",
                    helper_tag,
                    *self._label_arguments(helper_labels),
                    str(_provider_asset("Containerfile").parent),
                ]
            )
            self._assert_owned(profile, "image", helper_id, helper_labels)

        if runtime_inspection is not None:
            existing_labels = self._labels_from_inspection("image", runtime_inspection)
            if all(existing_labels.get(key) == value for key, value in image_labels.items()):
                return BuiltImages(
                    build_input_sha256=build_input,
                    helper_image_id=helper_id,
                    runtime_image_id=self._image_id(runtime_inspection, image),
                )

        if consumer_input_id is None:
            consumer_input_id = self._build_image(
                [
                    "--platform",
                    self._podman_platform(profile),
                    "--file",
                    snapshot.containerfile,
                    "--tag",
                    consumer_input_tag,
                    "--build-arg",
                    f"RUNNER_TOOLS_BASE_IMAGE={helper_id}",
                    *self._label_arguments(consumer_input_labels),
                    "-",
                ],
                input_path=snapshot.archive_path,
            )
            self._assert_owned(
                profile,
                "image",
                consumer_input_id,
                consumer_input_labels,
            )
        self._assert_consumer_input_has_no_onbuild(
            profile,
            consumer_input_id,
            consumer_input_labels,
        )
        runtime_id = self._build_image(
            [
                "--platform",
                self._podman_platform(profile),
                "--file",
                str(_provider_asset("runtime.Containerfile")),
                "--tag",
                image,
                "--build-arg",
                f"RUNNER_TOOLS_HELPER_IMAGE={helper_id}",
                "--build-arg",
                f"RUNNER_TOOLS_CONSUMER_IMAGE={consumer_input_id}",
                *self._label_arguments(image_labels),
                str(_provider_asset("runtime.Containerfile").parent),
            ]
        )
        self._assert_owned(profile, "image", runtime_id, image_labels)
        return BuiltImages(
            build_input_sha256=build_input,
            helper_image_id=helper_id,
            runtime_image_id=runtime_id,
        )

    def _try_inspect_identity(
        self,
        profile: RunnerProfile,
        runner_name: str,
        container_name: str,
        volume_name: str,
        expected_volume_identity: tuple[str, str, str, int],
        malformed_as_incomplete: bool = False,
    ) -> dict[str, Any] | None:
        with self._open_owned_volume_mountpoint(
            profile,
            runner_name,
            container_name,
            volume_name,
            expected_volume_identity,
        ) as mount_descriptor:
            try:
                before = os.stat(
                    ".runner", dir_fd=mount_descriptor, follow_symlinks=False
                )
            except FileNotFoundError:
                return None
            if (
                not stat.S_ISREG(before.st_mode)
                or before.st_uid != os.getuid()
                or before.st_gid != os.getgid()
                or stat.S_IMODE(before.st_mode) != 0o644
                or before.st_size > 64 * 1024
            ):
                raise ProviderError(
                    f"Runner identity file in volume '{volume_name}' is unsafe."
                )
            flags = os.O_RDONLY | os.O_CLOEXEC
            if hasattr(os, "O_NOFOLLOW"):
                flags |= os.O_NOFOLLOW
            descriptor = os.open(".runner", flags, dir_fd=mount_descriptor)
            try:
                opened = os.fstat(descriptor)
                if (opened.st_dev, opened.st_ino) != (before.st_dev, before.st_ino):
                    raise ProviderError(
                        f"Runner identity file in volume '{volume_name}' changed while opening."
                    )
                payload = os.read(descriptor, 64 * 1024 + 1)
                after = os.fstat(descriptor)
            finally:
                os.close(descriptor)
            if len(payload) > 64 * 1024 or any(
                getattr(opened, field) != getattr(after, field)
                for field in ("st_dev", "st_ino", "st_mode", "st_size", "st_mtime_ns")
            ):
                raise ProviderError(
                    f"Runner identity file in volume '{volume_name}' changed while reading."
                )
            registration_complete = True
            for filename in (".credentials", ".credentials_rsaparams"):
                try:
                    metadata = os.stat(
                        filename,
                        dir_fd=mount_descriptor,
                        follow_symlinks=False,
                    )
                except FileNotFoundError:
                    registration_complete = False
                    continue
                if (
                    not stat.S_ISREG(metadata.st_mode)
                    or metadata.st_uid != os.getuid()
                    or metadata.st_gid != os.getgid()
                    or stat.S_IMODE(metadata.st_mode) != 0o644
                    or metadata.st_size > 64 * 1024
                ):
                    raise ProviderError(
                        f"Runner registration file '{filename}' in volume "
                        f"'{volume_name}' is unsafe."
                    )
        try:
            raw = json.loads(payload.decode("utf-8"))
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            if malformed_as_incomplete:
                return None
            raise ProviderError(
                f"Runner identity file in volume '{volume_name}' is malformed."
            ) from error
        if not isinstance(raw, dict):
            if malformed_as_incomplete:
                return None
            raise ProviderError(
                f"Runner identity file in volume '{volume_name}' must be one object."
            )
        identity = {
            "agent_id": raw.get("agentId", raw.get("AgentId")),
            "agent_name": raw.get("agentName", raw.get("AgentName")),
            "repository_url": raw.get("gitHubUrl", raw.get("GitHubUrl")),
            "work_directory": raw.get("workFolder", raw.get("WorkFolder")),
            "automatic_updates_disabled": raw.get(
                "disableUpdate", raw.get("DisableUpdate")
            ),
        }
        if (
            isinstance(identity["agent_id"], bool)
            or not isinstance(identity["agent_id"], int)
            or identity["agent_id"] <= 0
        ):
            if malformed_as_incomplete:
                return None
            raise ProviderError("Runner identity is missing a positive immutable AgentId.")
        self._validate_local_identity(profile, identity, runner_name)
        identity["registration_complete"] = registration_complete
        return identity

    def _inspect_identity(
        self,
        profile: RunnerProfile,
        runner_name: str,
        container_name: str,
        volume_name: str,
        expected_volume_identity: tuple[str, str, str, int],
    ) -> dict[str, Any]:
        identity = self._try_inspect_identity(
            profile,
            runner_name,
            container_name,
            volume_name,
            expected_volume_identity,
        )
        if identity is None:
            raise ProviderError(f"Runner volume '{volume_name}' is not configured.")
        return identity

    @staticmethod
    def _validate_local_identity(
        profile: RunnerProfile,
        identity: dict[str, Any],
        runner_name: str,
    ) -> None:
        linux = cast(dict[str, Any], profile.data["platforms"]["linux"])
        work_directory = cast(
            str,
            cast(dict[str, Any], linux["container"]).get("work_directory", "_work"),
        )
        expected: dict[str, Any] = {
            "agent_name": runner_name,
            "repository_url": f"https://github.com/{profile.repository}",
            "work_directory": work_directory,
            "automatic_updates_disabled": True,
        }
        mismatches = {
            key: {"expected": value, "actual": identity.get(key)}
            for key, value in expected.items()
            if identity.get(key) != value
        }
        if mismatches:
            raise ProviderError(
                f"Runner local identity for '{runner_name}' is drifted: "
                f"{json.dumps(mismatches, sort_keys=True)}"
            )

    @staticmethod
    def _attempt_from_volume(labels: dict[str, str]) -> str:
        attempt = labels.get(f"{_LABEL_PREFIX}.attempt-label")
        if not attempt or not attempt.startswith(_ATTEMPT_LABEL_PREFIX):
            raise ProviderError("Runner volume is missing its recovery attempt label.")
        return attempt

    def _set_remote_labels(
        self,
        profile: RunnerProfile,
        agent_id: int,
    ) -> None:
        endpoint = f"repos/{profile.repository}/actions/runners/{agent_id}/labels"
        body = json.dumps({"labels": self._custom_labels(profile)}, sort_keys=True)
        self._run(
            [*_GH_API, "--method", "PUT", endpoint, "--input", "-"],
            input_text=body,
        )

    def _create_runtime_container(
        self,
        profile: RunnerProfile,
        runner_name: str,
        container_name: str,
        volume_name: str,
        agent_id: int,
        build_input: str,
        runtime_image_id: str,
        expected_volume_identity: tuple[str, str, str, int],
    ) -> str:
        labels = self._expected_container_labels(
            profile,
            runner_name,
            agent_id,
            build_input,
            runtime_image_id,
        )
        self._assert_same_owned_volume(
            profile,
            runner_name,
            container_name,
            volume_name,
            expected_volume_identity,
        )
        result = self._run(
            [
                "podman",
                "create",
                "--platform",
                self._podman_platform(profile),
                "--name",
                container_name,
                "--init",
                "--user",
                "1001:1001",
                "--security-opt",
                "no-new-privileges",
                "--cap-drop",
                "all",
                "--tmpfs",
                "/runner-runtime:rw,nodev,nosuid,size=1g,mode=1777",
                "--entrypoint",
                "/usr/local/libexec/runner-tools/bash",
                *self._label_arguments(labels),
                "--volume",
                f"{volume_name}:/runner-data",
                runtime_image_id,
                "/usr/local/bin/runner-tools-entrypoint",
                "run",
            ]
        )
        container_id = result.stdout.strip()
        if (
            len(container_id) != 64
            or any(character not in "0123456789abcdef" for character in container_id)
        ):
            raise ProviderError(
                f"Podman did not return an immutable 64-hex ID for '{container_name}'."
            )
        try:
            inspection = self._assert_owned(
                profile,
                "container",
                container_id,
                labels,
            )
            if self._container_id(inspection, container_name) != container_id:
                raise ProviderError(
                    f"Podman container '{container_name}' changed immediately after creation."
                )
            if self._container_image_id(inspection, container_name) != runtime_image_id:
                raise ProviderError(
                    f"Podman container '{container_name}' did not use the pinned runtime image."
                )
            self._assert_volume_binding(inspection, container_id, volume_name)
            self._assert_same_owned_volume(
                profile,
                runner_name,
                container_name,
                volume_name,
                expected_volume_identity,
            )
            self._run(["podman", "start", container_id])
            self._assert_container_running(container_id)
        except Exception:
            self._run(["podman", "rm", "--force", container_id], check=False)
            raise
        return container_id

    def _expected_container_labels(
        self,
        profile: RunnerProfile,
        runner_name: str,
        agent_id: int,
        build_input: str,
        runtime_image_id: str,
    ) -> dict[str, str]:
        return {
            **self._runner_ownership(profile, "container", runner_name),
            f"{_LABEL_PREFIX}.agent-id": str(agent_id),
            f"{_LABEL_PREFIX}.profile-sha256": self._desired_profile_digest(profile),
            f"{_LABEL_PREFIX}.build-input-sha256": build_input,
            f"{_LABEL_PREFIX}.image-id": runtime_image_id,
        }

    def _remove_owned_volume(
        self,
        profile: RunnerProfile,
        runner_name: str,
        container_name: str,
        volume_name: str,
        expected_volume_identity: tuple[str, str, str, int],
        *,
        owned_container_id: str | None = None,
    ) -> bool:
        """Remove one proven container and retire registration state in its volume.

        Podman exposes no immutable volume ID to a removal command. The named
        volume is therefore retained; deleting it by name after inspection
        would permit a replacement race. Only the three toolkit-owned runner
        registration files are removed through an already opened, validated
        mountpoint directory descriptor.
        """

        self._assert_same_owned_volume(
            profile,
            runner_name,
            container_name,
            volume_name,
            expected_volume_identity,
        )
        self._assert_expected_volume_attachments(
            volume_name,
            owned_container_id=owned_container_id,
        )
        container_removed = owned_container_id is not None
        if owned_container_id is not None:
            inspection = self._podman_inspect("container", owned_container_id)
            if self._container_id(inspection, owned_container_id) != owned_container_id:
                raise ProviderError(
                    f"Runner container for '{volume_name}' changed before deletion."
                )
            self._assert_volume_binding(inspection, owned_container_id, volume_name)
            self._run(["podman", "rm", "--force", owned_container_id])
        self._assert_same_owned_volume(
            profile,
            runner_name,
            container_name,
            volume_name,
            expected_volume_identity,
        )
        remaining = self._volume_attachment_ids(volume_name)
        if remaining:
            raise ProviderError(
                f"Owned Podman volume '{volume_name}' acquired container attachments: "
                f"{', '.join(sorted(remaining))}."
            )
        state_cleared = self._access_owned_registration_state(
            profile,
            runner_name,
            container_name,
            volume_name,
            expected_volume_identity,
            clear=True,
        )
        return container_removed or state_cleared

    def _access_owned_registration_state(
        self,
        profile: RunnerProfile,
        runner_name: str,
        container_name: str,
        volume_name: str,
        expected_volume_identity: tuple[str, str, str, int],
        *,
        clear: bool,
    ) -> bool:
        """Validate or clear exact owned state through a bound mountpoint handle."""

        with self._open_owned_volume_mountpoint(
            profile,
            runner_name,
            container_name,
            volume_name,
            expected_volume_identity,
            require_prior_binding=clear,
        ) as descriptor:
            changed = False
            for filename in (".runner", ".credentials", ".credentials_rsaparams"):
                try:
                    metadata = os.stat(filename, dir_fd=descriptor, follow_symlinks=False)
                except FileNotFoundError:
                    continue
                if (
                    not stat.S_ISREG(metadata.st_mode)
                    or metadata.st_uid != os.getuid()
                    or metadata.st_gid != os.getgid()
                    or stat.S_IMODE(metadata.st_mode) != 0o644
                    or metadata.st_size > 64 * 1024
                ):
                    raise ProviderError(
                        f"Runner registration file '{filename}' in volume "
                        f"'{volume_name}' is unsafe."
                    )
                if clear:
                    os.unlink(filename, dir_fd=descriptor)
                    changed = True
            return changed

    def _assert_owned_registration_state_safe(
        self,
        profile: RunnerProfile,
        runner_name: str,
        container_name: str,
        volume_name: str,
        expected_volume_identity: tuple[str, str, str, int],
    ) -> None:
        self._access_owned_registration_state(
            profile,
            runner_name,
            container_name,
            volume_name,
            expected_volume_identity,
            clear=False,
        )

    def _volume_attachment_ids(self, volume_name: str) -> set[str]:
        records = _json_array(
            self._run(
                [
                    "podman",
                    "container",
                    "ls",
                    "--all",
                    "--no-trunc",
                    "--filter",
                    f"volume={volume_name}",
                    "--format",
                    "json",
                ]
            ).stdout,
            f"Podman attachments for volume '{volume_name}'",
        )
        attached: set[str] = set()
        for record in records:
            raw_id = record.get("Id", record.get("ID"))
            if not isinstance(raw_id, str):
                raise ProviderError(
                    f"Podman attachments for volume '{volume_name}' contain a malformed ID."
                )
            normalized = raw_id.removeprefix("sha256:")
            if len(normalized) != 64 or any(
                character not in "0123456789abcdef" for character in normalized
            ):
                raise ProviderError(
                    f"Podman attachments for volume '{volume_name}' lack full immutable IDs."
                )
            attached.add(normalized)
        return attached

    def _assert_expected_volume_attachments(
        self,
        volume_name: str,
        *,
        owned_container_id: str | None = None,
    ) -> None:
        permitted = {owned_container_id} if owned_container_id is not None else set()
        unexpected = self._volume_attachment_ids(volume_name) - permitted
        if unexpected:
            raise ProviderError(
                f"Owned Podman volume '{volume_name}' is attached to unowned containers: "
                f"{', '.join(sorted(unexpected))}."
            )

    @staticmethod
    def _assert_volume_binding(
        inspection: dict[str, Any],
        container_name: str,
        volume_name: str,
    ) -> None:
        mounts = inspection.get("Mounts")
        if not isinstance(mounts, list):
            raise ProviderError(f"Podman container '{container_name}' returned malformed mounts.")
        matches = [
            mount
            for mount in mounts
            if isinstance(mount, dict)
            and mount.get("Type") == "volume"
            and mount.get("Name") == volume_name
            and mount.get("Destination") == "/runner-data"
        ]
        if len(matches) != 1:
            raise ProviderError(
                f"Podman container '{container_name}' is not bound to exact runner volume "
                f"'{volume_name}' at /runner-data."
            )

    def _assert_container_running(self, container_name: str) -> None:
        inspection = self._podman_inspect("container", container_name)
        state = inspection.get("State")
        if not isinstance(state, dict) or state.get("Running") is not True:
            raise ProviderError(f"Runner container '{container_name}' did not reach running state.")

    def _recover_volume(
        self,
        profile: RunnerProfile,
        runner_name: str,
        container_name: str,
        volume_name: str,
        runners: list[dict[str, Any]],
        images: BuiltImages,
        expected_volume_identity: tuple[str, str, str, int] | None = None,
    ) -> dict[str, Any]:
        expected = self._volume_ownership(profile, runner_name, container_name)
        inspection = self._assert_owned(profile, "volume", volume_name, expected)
        current_volume_identity = self._volume_identity(inspection, volume_name)
        if (
            expected_volume_identity is not None
            and current_volume_identity != expected_volume_identity
        ):
            raise ProviderError(
                f"Podman volume '{volume_name}' changed after lifecycle preflight."
            )
        expected_volume_identity = current_volume_identity
        attempt = self._attempt_from_volume(self._labels_from_inspection("volume", inspection))
        identity = self._try_inspect_identity(
            profile,
            runner_name,
            container_name,
            volume_name,
            expected_volume_identity,
            True,
        )
        if identity is None:
            partial = self._remote_by_name(runners, runner_name)
            if partial is not None:
                partial_id = partial.get("id")
                if isinstance(partial_id, bool) or not isinstance(partial_id, int):
                    raise ProviderError(
                        f"Incomplete remote registration for '{runner_name}' lacks an "
                        "immutable AgentId."
                    )
                if attempt.casefold() not in {
                    label.casefold() for label in self._remote_label_names(partial)
                }:
                    raise ProviderError(
                        f"Incomplete local registration for '{runner_name}' has no "
                        "immutable AgentId evidence and its remote lacks the exact "
                        "local recovery-attempt label."
                    )
                self._validate_remote(
                    profile,
                    partial,
                    runner_name,
                    partial_id,
                    attempt_label=attempt,
                )
                self._assert_expected_volume_attachments(volume_name)
                self._run(
                    [
                        *_GH_API,
                        "--method",
                        "DELETE",
                        f"repos/{profile.repository}/actions/runners/{partial_id}",
                    ]
                )
            self._remove_owned_volume(
                profile,
                runner_name,
                container_name,
                volume_name,
                expected_volume_identity,
            )
            result = self._register_fresh(
                profile,
                runner_name,
                container_name,
                volume_name,
                images,
                expected_volume_identity,
            )
            result["recovered_from"] = "incomplete-registration"
            return result
        agent_id = cast(int, identity["agent_id"])
        remote = self._remote_by_id(runners, agent_id)
        if not cast(bool, identity["registration_complete"]):
            if remote is not None:
                self._validate_remote(
                    profile,
                    remote,
                    runner_name,
                    agent_id,
                    attempt_label=attempt,
                )
                self._assert_expected_volume_attachments(volume_name)
                self._run(
                    [
                        *_GH_API,
                        "--method",
                        "DELETE",
                        f"repos/{profile.repository}/actions/runners/{agent_id}",
                    ]
                )
            elif self._remote_by_name(runners, runner_name) is not None:
                raise ProviderError(
                    f"GitHub runner name '{runner_name}' belongs to another AgentId."
                )
            self._remove_owned_volume(
                profile,
                runner_name,
                container_name,
                volume_name,
                expected_volume_identity,
            )
            result = self._register_fresh(
                profile,
                runner_name,
                container_name,
                volume_name,
                images,
                expected_volume_identity,
            )
            result["recovered_from"] = "partial-registration-files"
            return result
        if remote is None:
            collision = self._remote_by_name(runners, runner_name)
            if collision is not None:
                raise ProviderError(
                    f"GitHub runner name '{runner_name}' belongs to another AgentId."
                )
            self._remove_owned_volume(
                profile,
                runner_name,
                container_name,
                volume_name,
                expected_volume_identity,
            )
            result = self._register_fresh(
                profile,
                runner_name,
                container_name,
                volume_name,
                images,
                expected_volume_identity,
            )
            result["recovered_from"] = "missing-remote-registration"
            return result
        self._validate_remote(profile, remote, runner_name, agent_id)
        if not self._remote_has_desired_architecture(profile, remote):
            self._assert_expected_volume_attachments(volume_name)
            self._run(
                [
                    *_GH_API,
                    "--method",
                    "DELETE",
                    f"repos/{profile.repository}/actions/runners/{agent_id}",
                ]
            )
            self._remove_owned_volume(
                profile,
                runner_name,
                container_name,
                volume_name,
                expected_volume_identity,
            )
            result = self._register_fresh(
                profile,
                runner_name,
                container_name,
                volume_name,
                images,
                expected_volume_identity,
            )
            result["recovered_from"] = "architecture-change"
            return result
        self._reconcile_remote_labels(profile, runner_name, agent_id)
        self._create_runtime_container(
            profile,
            runner_name,
            container_name,
            volume_name,
            agent_id,
            images.build_input_sha256,
            images.runtime_image_id,
            expected_volume_identity,
        )
        return {"runner_name": runner_name, "agent_id": agent_id, "recovered": True}

    def _register_fresh(
        self,
        profile: RunnerProfile,
        runner_name: str,
        container_name: str,
        volume_name: str,
        images: BuiltImages,
        existing_volume_identity: tuple[str, str, str, int] | None = None,
    ) -> dict[str, Any]:
        linux = cast(dict[str, Any], profile.data["platforms"]["linux"])
        runner = cast(dict[str, Any], linux["runner"])
        if existing_volume_identity is None:
            attempt = f"{_ATTEMPT_LABEL_PREFIX}{uuid.uuid4().hex}"
            volume_labels = {
                **self._volume_ownership(profile, runner_name, container_name),
                f"{_LABEL_PREFIX}.attempt-label": attempt,
            }
            self._run(
                [
                    "podman",
                    "volume",
                    "create",
                    *self._label_arguments(volume_labels),
                    volume_name,
                ]
            )
        else:
            retained = self._assert_same_owned_volume(
                profile,
                runner_name,
                container_name,
                volume_name,
                existing_volume_identity,
            )
            attempt = self._attempt_from_volume(
                self._labels_from_inspection("volume", retained)
            )
        volume_inspection = self._assert_owned(
            profile,
            "volume",
            volume_name,
            self._volume_ownership(profile, runner_name, container_name),
        )
        volume_identity = self._volume_identity(volume_inspection, volume_name)
        if (
            existing_volume_identity is not None
            and volume_identity != existing_volume_identity
        ):
            raise ProviderError(
                f"Podman volume '{volume_name}' changed before fresh registration."
            )
        labels = ",".join([*self._custom_labels(profile), attempt])
        group = cast(str, runner.get("group", "Default"))
        work_directory = cast(
            str,
            cast(dict[str, Any], linux["container"]).get("work_directory", "_work"),
        )
        configure_name = f"{container_name}-configure-{uuid.uuid4().hex[:8]}"
        configure_labels = {
            **self._runner_ownership(
                profile,
                "configure-container",
                runner_name,
            ),
            f"{_LABEL_PREFIX}.attempt-label": attempt,
        }
        created = self._run(
            [
                "podman",
                "create",
                "--init",
                "--interactive",
                "--user",
                "root",
                "--platform",
                self._podman_platform(profile),
                "--name",
                configure_name,
                *self._label_arguments(configure_labels),
                "--env",
                f"GITHUB_REPOSITORY={profile.repository}",
                "--env",
                f"RUNNER_NAME={runner_name}",
                "--env",
                f"RUNNER_LABELS={labels}",
                "--env",
                f"RUNNER_GROUP={group}",
                "--env",
                f"RUNNER_WORK_DIRECTORY={work_directory}",
                "--volume",
                f"{volume_name}:/runner-data",
                "--entrypoint",
                "/usr/local/bin/runner-tools-entrypoint",
                images.helper_image_id,
                "configure",
            ]
        )
        configure_id = created.stdout.strip()
        if (
            len(configure_id) != 64
            or any(character not in "0123456789abcdef" for character in configure_id)
        ):
            raise ProviderError(
                f"Podman did not return an immutable 64-hex ID for '{configure_name}'."
            )
        try:
            configure_inspection = self._assert_owned(
                profile,
                "container",
                configure_id,
                configure_labels,
            )
            if self._container_id(configure_inspection, configure_name) != configure_id:
                raise ProviderError(
                    f"Podman configure container '{configure_name}' changed after creation."
                )
            if (
                self._container_image_id(configure_inspection, configure_name)
                != images.helper_image_id
            ):
                raise ProviderError(
                    f"Podman configure container '{configure_name}' did not use the pinned "
                    "helper image."
                )
            self._assert_volume_binding(
                configure_inspection,
                configure_id,
                volume_name,
            )
            self._assert_same_owned_volume(
                profile,
                runner_name,
                container_name,
                volume_name,
                volume_identity,
            )
            token = self._run(
                [
                    *_GH_API,
                    "--method",
                    "POST",
                    f"repos/{profile.repository}/actions/runners/registration-token",
                    "--jq",
                    ".token",
                ]
            ).stdout.strip()
            if not token:
                raise ProviderError("GitHub returned an empty runner registration token.")
            try:
                result = self._run(
                    [
                        "podman",
                        "start",
                        "--attach",
                        "--interactive",
                        configure_id,
                    ],
                    input_text=f"{token}\n",
                )
            finally:
                token = ""
        finally:
            self._run(
                ["podman", "rm", "--force", configure_id],
                check=False,
            )
        identity = _identity_from_output(result.stdout)
        self._validate_local_identity(profile, identity, runner_name)
        agent_id = cast(int, identity["agent_id"])
        runners = self._github_runners(profile)
        remote = self._remote_by_id(runners, agent_id)
        if remote is None:
            raise ProviderError(
                f"GitHub registration did not expose immutable AgentId {agent_id}."
            )
        self._validate_remote(
            profile,
            remote,
            runner_name,
            agent_id,
            attempt_label=attempt,
        )
        self._reconcile_remote_labels(profile, runner_name, agent_id)
        self._create_runtime_container(
            profile,
            runner_name,
            container_name,
            volume_name,
            agent_id,
            images.build_input_sha256,
            images.runtime_image_id,
            volume_identity,
        )
        return {"runner_name": runner_name, "agent_id": agent_id, "recovered": False}

    def _preflight_target(
        self,
        profile: RunnerProfile,
        target: tuple[str, str, str],
        runners: list[dict[str, Any]],
        *,
        require_container: bool = False,
        allow_missing_remote: bool = False,
    ) -> dict[str, Any]:
        runner_name, container_name, volume_name = target
        container_exists = self._podman_exists("container", container_name)
        volume_exists = self._podman_exists("volume", volume_name)
        container_id: str | None = None
        container_inspection: dict[str, Any] | None = None
        volume_identity: tuple[str, str, str, int] | None = None
        if require_container and not container_exists:
            raise ProviderError(f"Runner container '{container_name}' does not exist.")
        if container_exists:
            initial_container_inspection = self._assert_owned(
                profile,
                "container",
                container_name,
                self._runner_ownership(profile, "container", runner_name),
            )
            container_id = self._container_id(initial_container_inspection, container_name)
        if container_exists and not volume_exists:
            raise ProviderError(
                f"Owned runner container '{container_name}' is missing volume '{volume_name}'."
            )

        attempt: str | None = None
        identity: dict[str, Any] | None = None
        remote: dict[str, Any] | None = None
        remote_by_name = self._remote_by_name(runners, runner_name)
        if volume_exists:
            volume_inspection = self._assert_owned(
                profile,
                "volume",
                volume_name,
                self._volume_ownership(profile, runner_name, container_name),
            )
            volume_identity = self._volume_identity(volume_inspection, volume_name)
            attempt = self._attempt_from_volume(
                self._labels_from_inspection("volume", volume_inspection)
            )
            identity = self._try_inspect_identity(
                profile,
                runner_name,
                container_name,
                volume_name,
                volume_identity,
                True,
            )

        if identity is None:
            if remote_by_name is not None:
                remote_id = remote_by_name.get("id")
                if (
                    attempt is None
                    or isinstance(remote_id, bool)
                    or not isinstance(remote_id, int)
                    or attempt.casefold()
                    not in {
                        label.casefold()
                        for label in self._remote_label_names(remote_by_name)
                    }
                ):
                    raise ProviderError(
                        f"Refusing to mutate GitHub runner '{runner_name}' without local "
                        "AgentId or exact recovery-attempt evidence."
                    )
                self._validate_remote(
                    profile,
                    remote_by_name,
                    runner_name,
                    remote_id,
                    attempt_label=attempt,
                )
                remote = remote_by_name
        else:
            agent_id = cast(int, identity["agent_id"])
            remote = self._remote_by_id(runners, agent_id)
            if remote is None and remote_by_name is not None:
                raise ProviderError(
                    f"GitHub runner name '{runner_name}' belongs to another AgentId."
                )
            if remote is not None:
                self._validate_remote(
                    profile,
                    remote,
                    runner_name,
                    agent_id,
                )

        if container_exists:
            if identity is None or (remote is None and not allow_missing_remote):
                raise ProviderError(
                    f"Owned container '{container_name}' lacks complete local and remote identity."
                )
            agent_id = cast(int, identity["agent_id"])
            container_inspection = self._assert_owned(
                profile,
                "container",
                cast(str, container_id),
                {
                    **self._runner_ownership(profile, "container", runner_name),
                    f"{_LABEL_PREFIX}.agent-id": str(agent_id),
                },
            )
            if self._container_id(container_inspection, container_name) != container_id:
                raise ProviderError(
                    f"Podman container '{container_name}' changed after lifecycle preflight."
                )
            container_labels = self._labels_from_inspection(
                "container", container_inspection
            )
            labeled_image_id = self._normalize_image_id(
                container_labels.get(f"{_LABEL_PREFIX}.image-id"),
                f"Podman container '{container_name}' image label",
            )
            if self._container_image_id(container_inspection, container_name) != labeled_image_id:
                raise ProviderError(
                    f"Podman container '{container_name}' image differs from its pinned label."
                )
            self._assert_volume_binding(container_inspection, container_id, volume_name)
        if volume_exists:
            if volume_identity is None:
                raise ProviderError(
                    f"Podman volume '{volume_name}' lacks lifecycle identity evidence."
                )
            self._assert_same_owned_volume(
                profile,
                runner_name,
                container_name,
                volume_name,
                volume_identity,
            )
            self._assert_expected_volume_attachments(
                volume_name,
                owned_container_id=(container_id if container_exists else None),
            )

        return {
            "runner_name": runner_name,
            "container_name": container_name,
            "volume_name": volume_name,
            "container_exists": container_exists,
            "volume_exists": volume_exists,
            "container_id": container_id,
            "container_labels": (
                self._labels_from_inspection("container", container_inspection)
                if container_inspection is not None
                else None
            ),
            "container_image_id": (
                self._container_image_id(container_inspection, container_name)
                if container_inspection is not None
                else None
            ),
            "container_running": (
                cast(dict[str, Any], container_inspection.get("State", {})).get("Running")
                is True
                if container_inspection is not None
                else False
            ),
            "volume_identity": volume_identity,
            "attempt": attempt,
            "identity": identity,
            "remote": remote,
        }

    def _reconcile_remote_labels(
        self,
        profile: RunnerProfile,
        runner_name: str,
        agent_id: int,
    ) -> dict[str, Any]:
        self._set_remote_labels(profile, agent_id)
        remote = self._remote_by_id(self._github_runners(profile), agent_id)
        if remote is None:
            raise ProviderError(
                f"GitHub runner AgentId {agent_id} disappeared during label reconciliation."
            )
        self._validate_remote(
            profile,
            remote,
            runner_name,
            agent_id,
            require_desired_labels=True,
        )
        return remote

    def _remove_preflighted_target(
        self,
        profile: RunnerProfile,
        target_state: dict[str, Any],
    ) -> dict[str, Any]:
        runner_name = cast(str, target_state["runner_name"])
        container_name = cast(str, target_state["container_name"])
        volume_name = cast(str, target_state["volume_name"])
        container_exists = cast(bool, target_state["container_exists"])
        volume_exists = cast(bool, target_state["volume_exists"])
        container_id = cast(str | None, target_state["container_id"])
        remote = cast(dict[str, Any] | None, target_state["remote"])
        local_changed = False
        if volume_exists:
            self._assert_owned_registration_state_safe(
                profile,
                runner_name,
                container_name,
                volume_name,
                cast(
                    tuple[str, str, str, int],
                    target_state["volume_identity"],
                ),
            )
        if remote is not None:
            if volume_exists:
                self._assert_expected_volume_attachments(
                    volume_name,
                    owned_container_id=(container_id if container_exists else None),
                )
            self._run(
                [
                    *_GH_API,
                    "--method",
                    "DELETE",
                    f"repos/{profile.repository}/actions/runners/{cast(int, remote['id'])}",
                ]
            )
        if volume_exists:
            local_changed = self._remove_owned_volume(
                profile,
                runner_name,
                container_name,
                volume_name,
                cast(
                    tuple[str, str, str, int],
                    target_state["volume_identity"],
                ),
                owned_container_id=(cast(str, container_id) if container_exists else None),
            )
        elif container_exists:
            self._run(["podman", "rm", "--force", cast(str, container_id)])
            local_changed = True
        return {
            "runner_name": runner_name,
            "agent_id": remote.get("id") if remote else None,
            "removed": local_changed or remote is not None,
            "retained_volume": volume_name if volume_exists else None,
        }

    def _install(self, profile: RunnerProfile, *, dry_run: bool) -> dict[str, Any]:
        desired_targets = self._resource_names(profile)
        targets = self._managed_targets(profile)
        if dry_run:
            return {
                "schema_version": 1,
                "action": "install",
                "dry_run": True,
                "targets": targets,
            }

        runners = self._github_runners(profile)
        state = [
            self._preflight_target(
                profile,
                target,
                runners,
                allow_missing_remote=True,
            )
            for target in targets
        ]

        image, _ = self._image_settings(profile)
        image_exists = self._podman_exists("image", image)
        if image_exists:
            self._assert_owned(
                profile,
                "image",
                image,
                self._ownership(profile, "consumer-image"),
            )
        desired_set = set(desired_targets)
        surplus = [item for item in state if (
            cast(str, item["runner_name"]),
            cast(str, item["container_name"]),
            cast(str, item["volume_name"]),
        ) not in desired_set]
        state = [item for item in state if item not in surplus]

        with self._consumer_build_snapshot(profile) as snapshot:
            images = self._build_images(profile, snapshot)
            removed_surplus = [
                self._remove_preflighted_target(profile, item) for item in surplus
            ]

            results: list[dict[str, Any]] = []
            for target_state in state:
                runner_name = cast(str, target_state["runner_name"])
                container_name = cast(str, target_state["container_name"])
                volume_name = cast(str, target_state["volume_name"])
                container_exists = cast(bool, target_state["container_exists"])
                volume_exists = cast(bool, target_state["volume_exists"])
                if container_exists:
                    identity = cast(dict[str, Any], target_state["identity"])
                    if not cast(bool, identity["registration_complete"]):
                        retained_volume_identity = cast(
                            tuple[str, str, str, int],
                            target_state["volume_identity"],
                        )
                        self._remove_preflighted_target(profile, target_state)
                        result = self._register_fresh(
                            profile,
                            runner_name,
                            container_name,
                            volume_name,
                            images,
                            retained_volume_identity,
                        )
                        result["recovered_from"] = "partial-registration-files"
                        results.append(result)
                        runners = self._github_runners(profile)
                        continue
                    agent_id = cast(int, identity["agent_id"])
                    container_id = cast(str, target_state["container_id"])
                    if target_state["remote"] is None:
                        retained_volume_identity = cast(
                            tuple[str, str, str, int],
                            target_state["volume_identity"],
                        )
                        self._remove_owned_volume(
                            profile,
                            runner_name,
                            container_name,
                            volume_name,
                            retained_volume_identity,
                            owned_container_id=container_id,
                        )
                        result = self._register_fresh(
                            profile,
                            runner_name,
                            container_name,
                            volume_name,
                            images,
                            retained_volume_identity,
                        )
                        result["recovered_from"] = "missing-remote-registration"
                        results.append(result)
                        runners = self._github_runners(profile)
                        continue
                    remote = cast(dict[str, Any], target_state["remote"])
                    if not self._remote_has_desired_architecture(profile, remote):
                        retained_volume_identity = cast(
                            tuple[str, str, str, int],
                            target_state["volume_identity"],
                        )
                        self._remove_preflighted_target(profile, target_state)
                        result = self._register_fresh(
                            profile,
                            runner_name,
                            container_name,
                            volume_name,
                            images,
                            retained_volume_identity,
                        )
                        result["recovered_from"] = "architecture-change"
                        results.append(result)
                        runners = self._github_runners(profile)
                        continue
                    self._reconcile_remote_labels(profile, runner_name, agent_id)
                    desired_labels = self._expected_container_labels(
                        profile,
                        runner_name,
                        agent_id,
                        images.build_input_sha256,
                        images.runtime_image_id,
                    )
                    actual_labels = cast(dict[str, str], target_state["container_labels"])
                    drifted = any(
                        actual_labels.get(key) != value
                        for key, value in desired_labels.items()
                    )
                    if drifted:
                        self._run(["podman", "rm", "--force", container_id])
                        self._create_runtime_container(
                            profile,
                            runner_name,
                            container_name,
                            volume_name,
                            agent_id,
                            images.build_input_sha256,
                            images.runtime_image_id,
                            cast(
                                tuple[str, str, str, int],
                                target_state["volume_identity"],
                            ),
                        )
                        results.append(
                            {"runner_name": runner_name, "agent_id": agent_id, "recreated": True}
                        )
                    else:
                        self._run(["podman", "start", container_id])
                        self._assert_container_running(container_id)
                        results.append(
                            {"runner_name": runner_name, "agent_id": agent_id, "existing": True}
                        )
                elif volume_exists:
                    results.append(
                        self._recover_volume(
                            profile,
                            runner_name,
                            container_name,
                            volume_name,
                            runners,
                            images,
                            cast(
                                tuple[str, str, str, int],
                                target_state["volume_identity"],
                            ),
                        )
                    )
                else:
                    result = self._register_fresh(
                        profile,
                        runner_name,
                        container_name,
                        volume_name,
                        images,
                    )
                    results.append(result)
                    runners = self._github_runners(profile)
        return {
            "schema_version": 1,
            "action": "install",
            "runners": results,
            "removed_surplus": removed_surplus,
        }

    def _status(self, profile: RunnerProfile) -> dict[str, Any]:
        runners = self._github_runners(profile)
        targets = self._managed_targets(profile)
        state = [
            self._preflight_target(
                profile,
                target,
                runners,
                allow_missing_remote=True,
            )
            for target in targets
        ]
        desired = set(self._resource_names(profile))
        desired_build_input: str | None = None
        if cast(bool, profile.data["platforms"]["linux"]["enabled"]):
            desired_build_input = self._consumer_build_input(profile)
        results: list[dict[str, Any]] = []
        for target_state in state:
            target = (
                cast(str, target_state["runner_name"]),
                cast(str, target_state["container_name"]),
                cast(str, target_state["volume_name"]),
            )
            labels = cast(dict[str, str] | None, target_state["container_labels"])
            remote = cast(dict[str, Any] | None, target_state["remote"])
            identity = cast(dict[str, Any] | None, target_state["identity"])
            desired_local = (
                labels is not None
                and labels.get(f"{_LABEL_PREFIX}.profile-sha256")
                == self._desired_profile_digest(profile)
                and (
                    desired_build_input is None
                    or labels.get(f"{_LABEL_PREFIX}.build-input-sha256")
                    == desired_build_input
                )
            )
            results.append(
                {
                    "runner_name": target[0],
                    "container": target[1],
                    "container_exists": target_state["container_exists"],
                    "container_id": target_state["container_id"],
                    "container_image_id": target_state["container_image_id"],
                    "container_running": target_state["container_running"],
                    "volume": target[2],
                    "volume_exists": target_state["volume_exists"],
                    "local_agent_id": identity.get("agent_id") if identity else None,
                    "remote_agent_id": remote.get("id") if remote else None,
                    "remote_status": remote.get("status") if remote else None,
                    "remote_busy": remote.get("busy") if remote else None,
                    "remote_labels_desired": (
                        self._remote_has_desired_labels(profile, remote)
                        if remote is not None
                        else False
                    ),
                    "desired_target": target in desired,
                    "desired_local_state": desired_local,
                }
            )
        return {"schema_version": 1, "action": "status", "runners": results}

    def _doctor(self, profile: RunnerProfile) -> dict[str, Any]:
        image, _ = self._image_settings(profile)
        if not self._podman_exists("image", image):
            raise ProviderError(f"Consumer image '{image}' is not installed.")
        with self._consumer_build_snapshot(profile) as snapshot:
            runtime_image_id = self._inspect_owned_image_id(
                profile,
                image,
                self._consumer_image_labels(profile, snapshot.build_input_sha256),
            )
        linux = cast(dict[str, Any], profile.data["platforms"]["linux"])
        capabilities = cast(list[str], cast(dict[str, Any], linux["runner"])["capabilities"])
        result = self._run(
            [
                "podman",
                "run",
                "--rm",
                "--init",
                "--user",
                "1001:1001",
                "--security-opt",
                "no-new-privileges",
                "--cap-drop",
                "all",
                "--platform",
                self._podman_platform(profile),
                "--env",
                f"RUNNER_REQUIRED_CAPABILITIES={','.join(capabilities)}",
                runtime_image_id,
                "doctor",
            ]
        )
        audit = _json_object(result.stdout, "Linux capability audit")
        return {"schema_version": 1, "action": "doctor", "audit": audit}

    def _restart(self, profile: RunnerProfile, *, dry_run: bool) -> dict[str, Any]:
        targets = self._managed_targets(profile)
        if dry_run:
            return {"schema_version": 1, "action": "restart", "dry_run": True, "targets": targets}
        runners = self._github_runners(profile)
        state = [
            self._preflight_target(profile, target, runners, require_container=True)
            for target in targets
        ]
        restarted: list[str] = []
        for target_state in state:
            container_name = cast(str, target_state["container_name"])
            container_id = cast(str, target_state["container_id"])
            self._run(["podman", "restart", container_id])
            self._assert_container_running(container_id)
            restarted.append(container_name)
        return {"schema_version": 1, "action": "restart", "containers": restarted}

    def _remove(self, profile: RunnerProfile, *, dry_run: bool) -> dict[str, Any]:
        targets = self._managed_targets(profile)
        if dry_run:
            return {"schema_version": 1, "action": "remove", "dry_run": True, "targets": targets}
        runners = self._github_runners(profile)
        state = [
            self._preflight_target(
                profile,
                target,
                runners,
                allow_missing_remote=True,
            )
            for target in targets
        ]
        removed = [
            self._remove_preflighted_target(profile, target_state)
            for target_state in state
        ]
        return {"schema_version": 1, "action": "remove", "runners": removed}
