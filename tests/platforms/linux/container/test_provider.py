from __future__ import annotations

import hashlib
import io
import json
import os
import subprocess
import tarfile
import tempfile
import threading
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from pathlib import Path
from typing import cast

import pytest

from runner_tools.config import RunnerProfile, load_profile
from runner_tools.providers import ProviderError
from runner_tools.providers.linux.container import (
    BuiltImages,
    CommandResult,
    Commands,
    ConsumerBuildSnapshot,
    LinuxContainerProvider,
    _lifecycle_lock,
    _lifecycle_lock_keys,
    _lifecycle_lock_root,
)

ROOT = Path(__file__).resolve().parents[4]
RESULT_PREFIX = "RUNNER_TOOLS_RESULT="
CONTAINER_ID = "a" * 64
CONFIGURE_CONTAINER_ID = "e" * 64
BUILD_INPUT = "b" * 64
HELPER_IMAGE_ID = "sha256:" + "c" * 64
RUNTIME_IMAGE_ID = "sha256:" + "d" * 64
GH_API = ["gh", "api", "--hostname", "github.com"]
pytestmark = pytest.mark.skipif(os.name != "posix", reason="Linux provider requires POSIX")


class RecordingCommands(Commands):
    def __init__(
        self,
        handler: Callable[[list[str], str | None, bool], CommandResult],
        *,
        volume_inventory: list[dict[str, object]] | None = None,
        attachments: list[dict[str, object]] | None = None,
        rootless: bool = True,
        remote: bool = False,
    ) -> None:
        self.calls: list[tuple[list[str], str | None, bool]] = []
        self._handler = handler
        self._volume_inventory = volume_inventory or []
        self._attachments = attachments or []
        self._rootless = rootless
        self._remote = remote

    def run(
        self,
        arguments: list[str],
        *,
        input_text: str | None = None,
        input_path: Path | None = None,
        check: bool = True,
    ) -> CommandResult:
        self.calls.append((arguments, input_text, check))
        if input_path is not None:
            assert input_text is None
            assert input_path.is_file()
        if arguments == [
            "podman",
            "info",
            "--format",
            "{{.Host.Security.Rootless}} {{.Host.ServiceIsRemote}}",
        ]:
            return _ok(
                f"{str(self._rootless).lower()} {str(self._remote).lower()}\n"
            )
        if arguments == ["podman", "volume", "ls", "--format", "json"]:
            return _ok(json.dumps(self._volume_inventory))
        if arguments[:3] == ["podman", "container", "ls"]:
            return _ok(json.dumps(self._attachments))
        result = self._handler(arguments, input_text, check)
        if check and result.returncode != 0:
            raise ProviderError(result.stderr or result.stdout or "command failed")
        return result


@pytest.fixture
def profile() -> RunnerProfile:
    return load_profile(ROOT / "examples" / "runner-tools.yaml")


def _ok(stdout: str = "") -> CommandResult:
    return CommandResult(0, stdout, "")


def _built_images() -> BuiltImages:
    return BuiltImages(BUILD_INPUT, HELPER_IMAGE_ID, RUNTIME_IMAGE_ID)


def _remote_labels(*names: str) -> list[dict[str, str]]:
    all_names = ("self-hosted", "Linux", "X64", *names)
    return [
        {
            "name": name,
            "type": "read-only" if name in {"self-hosted", "Linux", "X64"} else "custom",
        }
        for name in all_names
    ]


def _remote_runner(
    runner_name: str,
    *labels: str,
    agent_id: int = 73,
    operating_system: str = "Linux",
) -> dict[str, object]:
    return {
        "id": agent_id,
        "name": runner_name,
        "os": operating_system,
        "labels": _remote_labels(*labels),
    }


def _identity(profile: RunnerProfile, runner_name: str, agent_id: int = 73) -> dict[str, object]:
    return {
        "agent_id": agent_id,
        "agent_name": runner_name,
        "repository_url": f"https://github.com/{profile.repository}",
        "work_directory": "_work",
        "automatic_updates_disabled": True,
        "registration_complete": True,
    }


def _volume_inspection(
    volume_name: str,
    labels: dict[str, str],
    *,
    lock_number: int = 7,
) -> dict[str, object]:
    return {
        "Name": volume_name,
        "CreatedAt": "2026-08-24T00:00:00Z",
        "Mountpoint": f"/volumes/{volume_name}",
        "LockNumber": lock_number,
        "Labels": labels,
    }


def test_runner_listener_token_never_appears_in_child_argv() -> None:
    entrypoint = (ROOT / "platforms" / "linux" / "container" / "entrypoint.sh").read_text(
        encoding="utf-8"
    )
    assert 'ACTIONS_RUNNER_INPUT_TOKEN="$runner_token"' in entrypoint
    assert '--token "$runner_token"' not in entrypoint


def test_linux_runner_entry_points_are_independently_attested() -> None:
    manifest = json.loads(
        (
            ROOT
            / "platforms"
            / "linux"
            / "container"
            / "artifacts"
            / "runner-entrypoints.json"
        ).read_text(encoding="utf-8")
    )
    assert manifest == {
        "schema_version": 1,
        "runner_version": "2.336.0",
        "base_manifest_sha256": (
            "0cfdcc701ce933c6d243c6b0b2da767366dc9f2e99961d4c3754b0b78084cdda"
        ),
        "architectures": {
            "x64": {
                "listener": {
                    "path": "/home/runner/bin/Runner.Listener",
                    "size_bytes": 72568,
                    "sha256": (
                        "b73c247aa9f0b4198aeb00ae924b7b137c0a717e5dc1066919a80fa4876fdda4"
                    ),
                },
                "worker": {
                    "path": "/home/runner/bin/Runner.Worker",
                    "size_bytes": 72568,
                    "sha256": (
                        "a23441ed55e5e967ecfb7b9467310693ea73e429a97596ebdc979745cbcdba15"
                    ),
                },
            },
            "arm64": {
                "listener": {
                    "path": "/home/runner/bin/Runner.Listener",
                    "size_bytes": 72728,
                    "sha256": (
                        "ede0dbcc4146ddc36fac066cdf82f85ad4e947f5fccbf0944eccd42255843567"
                    ),
                },
                "worker": {
                    "path": "/home/runner/bin/Runner.Worker",
                    "size_bytes": 72728,
                    "sha256": (
                        "166cd0e1bf089ad4e2cd3903aef928d0cc6ab4b81cb5600b8fb532a7bfae0d8f"
                    ),
                },
            },
        },
    }
    containerfile = (
        ROOT / "platforms" / "linux" / "container" / "Containerfile"
    ).read_text(encoding="utf-8")
    assert manifest["base_manifest_sha256"] in containerfile
    assert "runner-entrypoints.json" in containerfile
    assert "sha256sum -c -" in containerfile
    assert "stat -c '%s'" in containerfile

    for name in ("Containerfile", "runtime.Containerfile"):
        source = (
            ROOT / "platforms" / "linux" / "container" / name
        ).read_text(encoding="utf-8")
        assert not source.startswith("# syntax=")

    expected_provider_digest = hashlib.sha256()
    for relative in (
        "Containerfile",
        "artifacts/runner-entrypoints.json",
        "context.containerignore",
        "runtime.Containerfile",
        "entrypoint.sh",
    ):
        expected_provider_digest.update(
            (ROOT / "platforms" / "linux" / "container" / relative).read_bytes()
        )
    assert LinuxContainerProvider()._image_digest() == expected_provider_digest.hexdigest()


def test_real_entrypoint_accepts_token_at_eof_without_newline() -> None:
    entrypoint = ROOT / "platforms" / "linux" / "container" / "entrypoint.sh"
    completed = subprocess.run(
        [str(entrypoint), "verify-token-input"],
        input="runner-tools-test-token",
        text=True,
        capture_output=True,
        check=False,
        env={**os.environ, "RUNNER_TOOLS_TEST_MODE": "1"},
    )
    assert completed.returncode == 0, completed.stderr
    assert completed.stdout == "runner-tools token input accepted\n"


def test_entrypoint_exposes_no_unconditional_runtime_preparation_bypass() -> None:
    entrypoint = (ROOT / "platforms" / "linux" / "container" / "entrypoint.sh").read_text(
        encoding="utf-8"
    )

    assert '"${RUNNER_TOOLS_TEST_MODE:-}" = "1"' in entrypoint
    assert '"${1:-}" = "verify-runtime-preparation"' in entrypoint
    assert '"${trusted_tools}/mkdir" -m 0700 "$runner_runtime"' in entrypoint
    assert '"${runner_uid}:${runner_gid}:700"' in entrypoint


def test_entrypoint_distinguishes_missing_identity_from_unsafe_identity() -> None:
    entrypoint = (ROOT / "platforms" / "linux" / "container" / "entrypoint.sh").read_text(
        encoding="utf-8"
    )

    assert '[ -e "$settings" ] || die "runner identity is not configured"' in entrypoint
    assert 'assert_state_file "$settings"' in entrypoint


def test_runtime_enters_consumer_filesystem_only_after_irreversible_privilege_drop() -> None:
    entrypoint = (ROOT / "platforms" / "linux" / "container" / "entrypoint.sh").read_text(
        encoding="utf-8"
    )
    helper = (ROOT / "platforms" / "linux" / "container" / "Containerfile").read_text(
        encoding="utf-8"
    )
    runtime = (
        ROOT / "platforms" / "linux" / "container" / "runtime.Containerfile"
    ).read_text(encoding="utf-8")

    assert '"${trusted_tools}/install" -o root -g root -m 0644' in entrypoint
    assert '"${trusted_tools}/install" -m 0400' in entrypoint
    assert "exec ./bin/Runner.Listener run" in entrypoint
    assert "assert_no_supplementary_groups" in entrypoint
    assert "($supplementary_groups | length) == 0" in entrypoint
    assert '--reuid="$runner_uid" --regid="$runner_gid" --clear-groups' in entrypoint
    assert 'for name in .credentials .credentials_rsaparams .runner; do' in entrypoint
    assert '"${trusted_tools}/mktemp"' in entrypoint
    assert '"${trusted_tools}/mv" -f -- "$temporary" "$runner_state/$name"' in entrypoint
    assert "effective_uid: $effective_uid" in entrypoint
    assert "supplementary_groups: $supplementary_groups" in entrypoint
    assert "has_executable_on_path git && git --version" in entrypoint
    assert 'cp -a "${runner_distribution}/." "$runner_home/"' not in entrypoint
    assert "gpasswd -d runner sudo" in helper
    assert "COPY --from=runner_tools_helper --chown=root:root /home/runner/" in runtime
    assert "for tool in bash chmod chown cp install" in helper
    assert "/usr/local/libexec/runner-tools/ /usr/local/libexec/runner-tools/" in runtime
    assert 'readonly privilege_drop="${trusted_tools}/setpriv"' in entrypoint
    self_contained = runtime.split("FROM ${RUNNER_TOOLS_CONSUMER_IMAGE}", 1)[1]
    assert "\nRUN " not in self_contained
    assert "\nUSER 1001:1001\n" in self_contained
    assert "SHELL" not in runtime

    provider = (
        ROOT / "src" / "runner_tools" / "providers" / "linux" / "container.py"
    ).read_text(encoding="utf-8")
    assert provider.count('"no-new-privileges"') == 2
    assert provider.count('"--cap-drop"') == 2
    assert provider.count('"1001:1001"') == 2


def test_dry_run_exposes_exact_derived_resource_names(profile: RunnerProfile) -> None:
    commands = RecordingCommands(lambda arguments, input_text, check: _ok())
    provider = LinuxContainerProvider(commands)

    result = provider.execute(profile, "install", dry_run=True)

    assert result["targets"] == [
        (
            LinuxContainerProvider._resource_names(profile)[0][0],
            "example-gha-runner-1",
            "example-gha-runner-1",
        )
    ]
    assert commands.calls == [
        (["podman", "volume", "ls", "--format", "json"], None, True)
    ]


def test_actual_lifecycle_rejects_rootful_podman_before_resource_access(
    profile: RunnerProfile,
) -> None:
    def reject_unexpected(
        arguments: list[str], input_text: str | None, check: bool
    ) -> CommandResult:
        del input_text, check
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(reject_unexpected, rootless=False)

    with pytest.raises(ProviderError, match="rootless Podman"):
        LinuxContainerProvider(commands).execute(profile, "status")

    assert commands.calls == [
        (
            [
                "podman",
                "info",
                "--format",
                "{{.Host.Security.Rootless}} {{.Host.ServiceIsRemote}}",
            ],
            None,
            True,
        )
    ]


def test_lifecycle_lock_serializes_same_instance(profile: RunnerProfile) -> None:
    first_entered = threading.Event()
    release_first = threading.Event()
    second_entered = threading.Event()

    def hold_first() -> None:
        with _lifecycle_lock(profile):
            first_entered.set()
            assert release_first.wait(timeout=5)

    def enter_second() -> None:
        with _lifecycle_lock(profile):
            second_entered.set()

    first = threading.Thread(target=hold_first)
    second = threading.Thread(target=enter_second)
    first.start()
    assert first_entered.wait(timeout=5)
    second.start()
    assert not second_entered.wait(timeout=0.2)
    release_first.set()
    first.join(timeout=5)
    second.join(timeout=5)

    assert not first.is_alive()
    assert not second.is_alive()
    assert second_entered.is_set()


def test_lifecycle_lock_keys_are_independent_of_consumer_worktree(
    profile: RunnerProfile,
    tmp_path: Path,
) -> None:
    alias_profile = RunnerProfile(
        path=tmp_path / "runner-tools.yaml",
        project_root=tmp_path,
        data=profile.data,
        canonical_sha256=profile.canonical_sha256,
    )

    assert _lifecycle_lock_keys(profile) == _lifecycle_lock_keys(alias_profile)


def test_lifecycle_lock_has_alias_independent_global_podman_key(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    monkeypatch.setenv("CONTAINER_CONNECTION", "first-alias")
    first = set(_lifecycle_lock_keys(profile))
    monkeypatch.setenv("CONTAINER_CONNECTION", "second-alias")
    second = set(_lifecycle_lock_keys(profile))

    assert "podman\0runner-tools-global-lifecycle" in first & second


def test_lifecycle_lock_root_ignores_caller_temp_environment(
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
) -> None:
    first = tmp_path / "first"
    second = tmp_path / "second"
    monkeypatch.setenv("TMPDIR", str(first))
    monkeypatch.setenv("TMP", str(first))
    monkeypatch.setenv("TEMP", str(first))
    expected = Path("/tmp") / f"runner-tools-{os.getuid()}"

    assert _lifecycle_lock_root() == expected

    monkeypatch.setenv("TMPDIR", str(second))
    monkeypatch.setenv("TMP", str(second))
    monkeypatch.setenv("TEMP", str(second))
    assert _lifecycle_lock_root() == expected


def test_disabled_provider_still_allows_removal_preview(
    profile: RunnerProfile,
) -> None:
    profile.data["platforms"]["linux"]["enabled"] = False
    commands = RecordingCommands(lambda arguments, input_text, check: _ok())

    result = LinuxContainerProvider(commands).execute(profile, "remove", dry_run=True)

    assert result["action"] == "remove"
    assert result["dry_run"] is True


def test_remote_podman_is_rejected_before_resource_access(
    profile: RunnerProfile,
) -> None:
    def unexpected(
        arguments: list[str], input_text: str | None, check: bool
    ) -> CommandResult:
        del input_text, check
        raise AssertionError(f"unexpected command after remote detection: {arguments}")

    commands = RecordingCommands(unexpected, remote=True)

    with pytest.raises(ProviderError, match="local rootless Podman"):
        LinuxContainerProvider(commands).execute(profile, "status")

    assert len(commands.calls) == 1


@pytest.mark.parametrize("action", ["status", "install"])
def test_non_posix_host_is_rejected_before_command_lookup(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
    action: str,
) -> None:
    def unexpected(
        arguments: list[str], input_text: str | None, check: bool
    ) -> CommandResult:
        del input_text, check
        raise AssertionError(f"unexpected command lookup: {arguments}")

    commands = RecordingCommands(unexpected)
    monkeypatch.setattr(
        "runner_tools.providers.linux.container._is_posix_host",
        lambda: False,
    )

    with pytest.raises(ProviderError, match="require a POSIX host"):
        LinuxContainerProvider(commands).execute(
            profile,
            action,
            dry_run=(action == "install"),
        )

    assert commands.calls == []


def test_build_image_captures_podman_iidfile(profile: RunnerProfile) -> None:
    del profile

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        assert arguments[:2] == ["podman", "build"]
        iidfile = Path(arguments[arguments.index("--iidfile") + 1])
        iidfile.write_text(f"{RUNTIME_IMAGE_ID}\n", encoding="utf-8")
        return _ok()

    provider = LinuxContainerProvider(RecordingCommands(handle))

    assert provider._build_image(["--tag", "localhost/example:test", "."]) == RUNTIME_IMAGE_ID


def test_consumer_input_collision_is_rejected_before_any_build(
    profile: RunnerProfile,
    tmp_path: Path,
) -> None:
    archive = tmp_path / "context.tar"
    archive.write_bytes(b"context")
    snapshot = ConsumerBuildSnapshot(archive, "Containerfile", BUILD_INPUT)
    expected_input_tag = LinuxContainerProvider()._consumer_input_tag(profile, BUILD_INPUT)

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "image", "exists"]:
            return _ok() if arguments[3] == expected_input_tag else CommandResult(1, "", "")
        if arguments[:3] == ["podman", "image", "inspect"]:
            assert arguments[3] == expected_input_tag
            return _ok('[{"Id":"sha256:' + "e" * 64 + '","Config":{"Labels":{}}}]')
        raise AssertionError(f"unexpected mutation before collision rejection: {arguments}")

    commands = RecordingCommands(handle)
    with pytest.raises(ProviderError, match="Refusing foreign or drifted"):
        LinuxContainerProvider(commands)._build_images(profile, snapshot)

    assert not any(
        arguments[:2] == ["podman", "build"] for arguments, _, _ in commands.calls
    )


@pytest.mark.parametrize("internal_kind", ["helper", "consumer-input"])
def test_output_image_cannot_alias_an_internal_image_tag(
    profile: RunnerProfile,
    tmp_path: Path,
    internal_kind: str,
) -> None:
    archive = tmp_path / "context.tar"
    archive.write_bytes(b"context")
    snapshot = ConsumerBuildSnapshot(archive, "Containerfile", BUILD_INPUT)

    def unexpected(
        arguments: list[str], input_text: str | None, check: bool
    ) -> CommandResult:
        del input_text, check
        raise AssertionError(f"unexpected Podman access: {arguments}")

    commands = RecordingCommands(unexpected)
    provider = LinuxContainerProvider(commands)
    internal = (
        provider._helper_image_tag(profile)
        if internal_kind == "helper"
        else provider._consumer_input_tag(profile, BUILD_INPUT)
    )
    profile.data["platforms"]["linux"]["container"]["image"] = internal

    with pytest.raises(ProviderError, match="must be distinct"):
        provider._build_images(profile, snapshot)

    assert commands.calls == []


def test_consumer_onbuild_is_rejected_before_hardened_runtime_build(
    profile: RunnerProfile,
    tmp_path: Path,
) -> None:
    archive = tmp_path / "context.tar"
    archive.write_bytes(b"context")
    snapshot = ConsumerBuildSnapshot(archive, "Containerfile", BUILD_INPUT)
    provider_for_names = LinuxContainerProvider()
    helper_tag = provider_for_names._helper_image_tag(profile)
    consumer_tag = provider_for_names._consumer_input_tag(profile, BUILD_INPUT)
    helper_labels = provider_for_names._ownership(profile, "helper-image")
    consumer_labels = {
        **provider_for_names._ownership(profile, "consumer-input-image"),
        "io.github.qubitrenegade.runner-tools.build-input-sha256": BUILD_INPUT,
    }

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "image", "exists"]:
            return _ok() if arguments[3] in {helper_tag, consumer_tag} else CommandResult(1, "", "")
        if arguments[:3] == ["podman", "image", "inspect"]:
            reference = arguments[3]
            if reference in {helper_tag, HELPER_IMAGE_ID}:
                image_id = HELPER_IMAGE_ID
                labels = helper_labels
                onbuild: list[str] | None = None
            elif reference in {consumer_tag, BUILD_INPUT, f"sha256:{BUILD_INPUT}"}:
                image_id = BUILD_INPUT
                labels = consumer_labels
                onbuild = ["RUN touch /root/consumer-onbuild-ran"]
            else:
                raise AssertionError(f"unexpected image inspection: {reference}")
            return _ok(
                json.dumps(
                    [
                        {
                            "Id": image_id,
                            "Config": {"Labels": labels, "OnBuild": onbuild},
                        }
                    ]
                )
            )
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    with pytest.raises(ProviderError, match="may not publish ONBUILD"):
        LinuxContainerProvider(commands)._build_images(profile, snapshot)

    assert not any(arguments[:2] == ["podman", "build"] for arguments, _, _ in commands.calls)


def test_foreign_container_collision_is_rejected_before_mutation(
    profile: RunnerProfile,
) -> None:
    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:2] == ["gh", "api"]:
            return _ok('{"total_count":0,"runners":[]}')
        if arguments[:3] == ["podman", "container", "exists"]:
            return _ok()
        if arguments[:3] == ["podman", "volume", "exists"]:
            return CommandResult(1, "", "")
        if arguments[:3] == ["podman", "container", "inspect"]:
            return _ok('[{"Config":{"Labels":{"owner":"someone-else"}}}]')
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    provider = LinuxContainerProvider(commands)

    with pytest.raises(ProviderError, match="Refusing foreign or drifted"):
        provider.execute(profile, "install")

    mutating_verbs = {"build", "create", "rm", "run", "start"}
    assert not any(
        len(arguments) > 1 and arguments[0] == "podman" and arguments[1] in mutating_verbs
        for arguments, _, _ in commands.calls
    )


def test_registration_token_uses_direct_stdin_and_trusted_helper_image(
    profile: RunnerProfile,
) -> None:
    registered_labels: list[str] = []
    runner_name = LinuxContainerProvider._resource_names(profile)[0][0]
    container_name = LinuxContainerProvider._resource_names(profile)[0][1]
    volume_name = LinuxContainerProvider._resource_names(profile)[0][2]
    volume_labels = {
        **LinuxContainerProvider._volume_ownership(
            profile, runner_name, container_name
        ),
        "io.github.qubitrenegade.runner-tools.attempt-label": "runner-tools-attempt-proof",
    }

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del check
        if arguments[:4] == ["podman", "volume", "create", "--label"]:
            return _ok()
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(volume_name, volume_labels)]))
        if arguments[:2] == ["podman", "create"] and arguments[-1] == "configure":
            assert input_text is None
            assert "--interactive" in arguments
            assert "--secret" not in arguments
            assert HELPER_IMAGE_ID in arguments
            labels_argument = next(
                argument for argument in arguments if argument.startswith("RUNNER_LABELS=")
            )
            registered_labels.extend(labels_argument.removeprefix("RUNNER_LABELS=").split(","))
            return _ok(f"{CONFIGURE_CONTAINER_ID}\n")
        if arguments[:3] == ["podman", "container", "inspect"] and (
            arguments[-1] == CONFIGURE_CONTAINER_ID
        ):
            create_arguments = next(
                call_arguments
                for call_arguments, _, _ in commands.calls
                if call_arguments[:2] == ["podman", "create"]
                and call_arguments[-1] == "configure"
            )
            configure_labels = {
                value.split("=", maxsplit=1)[0]: value.split("=", maxsplit=1)[1]
                for index, value in enumerate(create_arguments)
                if index > 0 and create_arguments[index - 1] == "--label"
            }
            return _ok(json.dumps([{
                "Id": CONFIGURE_CONTAINER_ID,
                "Image": HELPER_IMAGE_ID,
                "Config": {"Labels": configure_labels},
                "Mounts": [{
                    "Type": "volume",
                    "Name": volume_name,
                    "Destination": "/runner-data",
                }],
                "State": {"Running": False},
            }]))
        if arguments[:6] == [*GH_API, "--method", "POST"]:
            return _ok("single-use-token\n")
        if arguments == [
            "podman",
            "start",
            "--attach",
            "--interactive",
            CONFIGURE_CONTAINER_ID,
        ]:
            assert input_text == "single-use-token\n"
            identity = _identity(
                profile,
                LinuxContainerProvider._resource_names(profile)[0][0],
            )
            return _ok(f"{RESULT_PREFIX}{json.dumps(identity)}\n")
        if arguments == ["podman", "rm", "--force", CONFIGURE_CONTAINER_ID]:
            return _ok()
        if arguments[:4] == GH_API and any(
            "actions/runners?" in argument for argument in arguments
        ):
            payload = {
                "total_count": 1,
                "runners": [
                    {
                        "id": 73,
                        "name": runner_name,
                        "os": "Linux",
                        "labels": _remote_labels(*registered_labels),
                    }
                ],
            }
            return _ok(json.dumps(payload))
        if arguments[:6] == [*GH_API, "--method", "PUT"]:
            assert input_text is not None
            assert "single-use-token" not in input_text
            registered_labels[:] = json.loads(input_text)["labels"]
            return _ok("{}")
        if arguments[:2] == ["podman", "create"]:
            assert arguments[arguments.index("--user") + 1] == "1001:1001"
            assert arguments[arguments.index("--security-opt") + 1] == "no-new-privileges"
            assert arguments[arguments.index("--cap-drop") + 1] == "all"
            assert arguments[arguments.index("--tmpfs") + 1] == (
                "/runner-runtime:rw,nodev,nosuid,size=1g,mode=1777"
            )
            return _ok(f"{CONTAINER_ID}\n")
        if arguments[:2] == ["podman", "start"]:
            return _ok()
        if arguments[:3] == ["podman", "container", "inspect"]:
            labels = provider._expected_container_labels(
                profile,
                runner_name,
                73,
                BUILD_INPUT,
                RUNTIME_IMAGE_ID,
            )
            return _ok(
                json.dumps(
                    [
                        {
                            "Id": CONTAINER_ID,
                            "Image": RUNTIME_IMAGE_ID,
                            "Config": {"Labels": labels},
                            "Mounts": [
                                {
                                    "Type": "volume",
                                    "Name": volume_name,
                                    "Destination": "/runner-data",
                                }
                            ],
                            "State": {"Running": True},
                        }
                    ]
                )
            )
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    provider = LinuxContainerProvider(commands)
    runner_name, container_name, volume_name = provider._resource_names(profile)[0]

    result = provider._register_fresh(
        profile,
        runner_name,
        container_name,
        volume_name,
        _built_images(),
    )

    assert result["agent_id"] == 73
    assert result["recovered"] is False
    for arguments, input_text, _ in commands.calls:
        assert "single-use-token" not in arguments
        if arguments != [
            "podman",
            "start",
            "--attach",
            "--interactive",
            CONFIGURE_CONTAINER_ID,
        ]:
            assert input_text is None or "single-use-token" not in input_text
    configure_create_index = next(
        index
        for index, (arguments, _, _) in enumerate(commands.calls)
        if arguments[:2] == ["podman", "create"] and arguments[-1] == "configure"
    )
    configure_inspect_index = next(
        index
        for index, (arguments, _, _) in enumerate(commands.calls)
        if arguments[:3] == ["podman", "container", "inspect"]
        and arguments[-1] == CONFIGURE_CONTAINER_ID
    )
    token_index = next(
        index
        for index, (arguments, _, _) in enumerate(commands.calls)
        if arguments[:6] == [*GH_API, "--method", "POST"]
    )
    configure_start_index = next(
        index
        for index, (arguments, _, _) in enumerate(commands.calls)
        if arguments[:4] == ["podman", "start", "--attach", "--interactive"]
    )
    assert configure_create_index < configure_inspect_index < token_index < configure_start_index
    assert any(
        arguments == ["podman", "rm", "--force", CONFIGURE_CONTAINER_ID]
        for arguments, _, _ in commands.calls
    )
    assert any(
        arguments == ["podman", "start", CONTAINER_ID]
        for arguments, _, _ in commands.calls
    )


def test_registration_rejects_volume_replacement_before_requesting_token(
    profile: RunnerProfile,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    volume_labels = {
        **provider_for_labels._volume_ownership(
            profile,
            runner_name,
            container_name,
        ),
        "io.github.qubitrenegade.runner-tools.attempt-label": "runner-tools-attempt-proof",
    }
    volume_inspections = 0

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        nonlocal volume_inspections
        del input_text, check
        if arguments[:4] == ["podman", "volume", "create", "--label"]:
            return _ok()
        if arguments[:3] == ["podman", "volume", "inspect"]:
            volume_inspections += 1
            return _ok(json.dumps([_volume_inspection(
                volume_name,
                volume_labels,
                lock_number=7 if volume_inspections == 1 else 8,
            )]))
        if arguments[:2] == ["podman", "create"] and arguments[-1] == "configure":
            return _ok(f"{CONFIGURE_CONTAINER_ID}\n")
        if arguments[:3] == ["podman", "container", "inspect"]:
            create_arguments = next(
                call_arguments
                for call_arguments, _, _ in commands.calls
                if call_arguments[:2] == ["podman", "create"]
            )
            labels = {
                value.split("=", maxsplit=1)[0]: value.split("=", maxsplit=1)[1]
                for index, value in enumerate(create_arguments)
                if index > 0 and create_arguments[index - 1] == "--label"
            }
            return _ok(json.dumps([{
                "Id": CONFIGURE_CONTAINER_ID,
                "Image": HELPER_IMAGE_ID,
                "Config": {"Labels": labels},
                "Mounts": [{
                    "Type": "volume",
                    "Name": volume_name,
                    "Destination": "/runner-data",
                }],
            }]))
        if arguments == ["podman", "rm", "--force", CONFIGURE_CONTAINER_ID]:
            return _ok()
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    provider = LinuxContainerProvider(commands)

    with pytest.raises(ProviderError, match="changed after lifecycle preflight"):
        provider._register_fresh(
            profile,
            runner_name,
            container_name,
            volume_name,
            _built_images(),
        )

    assert not any(
        arguments[:6] == [*GH_API, "--method", "POST"]
        for arguments, _, _ in commands.calls
    )
    assert not any(
        arguments[:2] == ["podman", "start"]
        for arguments, _, _ in commands.calls
    )
    assert any(
        arguments == ["podman", "rm", "--force", CONFIGURE_CONTAINER_ID]
        for arguments, _, _ in commands.calls
    )


def test_remote_labels_must_be_an_exact_case_insensitive_routing_set(
    profile: RunnerProfile,
) -> None:
    provider = LinuxContainerProvider()
    runner_name = provider._resource_names(profile)[0][0]
    expected = provider._custom_labels(profile)
    remote = {
        "id": 73,
        "name": runner_name,
        "os": "Linux",
        "labels": _remote_labels(*expected, "unexpected-selector"),
    }
    with pytest.raises(ProviderError, match="not the exact owned routing set"):
        provider._validate_remote(
            profile,
            remote,
            runner_name,
            73,
            require_desired_labels=True,
        )

    duplicate = {
        "id": 73,
        "name": runner_name,
        "os": "Linux",
        "labels": _remote_labels(*expected, "EXAMPLE"),
    }
    with pytest.raises(ProviderError, match="case-insensitive duplicates"):
        provider._validate_remote(profile, duplicate, runner_name, 73)


def test_remote_label_parser_uses_github_rest_read_only_spelling() -> None:
    documented = {
        "labels": [
            {"name": "self-hosted", "type": "read-only"},
            {"name": "Linux", "type": "read-only"},
            {"name": "X64", "type": "read-only"},
            {"name": "factory-game", "type": "custom"},
        ]
    }

    assert LinuxContainerProvider._remote_labels(documented) == {
        "self-hosted": "read-only",
        "Linux": "read-only",
        "X64": "read-only",
        "factory-game": "custom",
    }

    stale_client_spelling = json.loads(json.dumps(documented))
    stale_client_spelling["labels"][0]["type"] = "readOnly"
    with pytest.raises(ProviderError, match="malformed label entries"):
        LinuxContainerProvider._remote_labels(stale_client_spelling)


def test_remote_runner_name_lookup_is_case_insensitive() -> None:
    provider = LinuxContainerProvider()
    remote = {"id": 73, "name": "Build-Runner"}

    assert provider._remote_by_name([remote], "build-runner") is remote
    with pytest.raises(ProviderError, match="duplicate runner name"):
        provider._remote_by_name(
            [remote, {"id": 74, "name": "BUILD-RUNNER"}],
            "build-runner",
        )


def test_remote_runner_identity_validation_is_case_insensitive(
    profile: RunnerProfile,
) -> None:
    provider = LinuxContainerProvider()
    runner_name = provider._resource_names(profile)[0][0]
    remote = {
        "id": 73,
        "name": runner_name.upper(),
        "os": "Linux",
        "labels": _remote_labels(*provider._custom_labels(profile)),
    }

    provider._validate_remote(profile, remote, runner_name, 73)


@pytest.mark.parametrize(
    ("mutation", "message"),
    [
        ("wrong-os", "expected Linux AgentId"),
        ("forged-system-label", "read-only provenance"),
        ("forged-ownership-label", "custom provenance"),
    ],
)
def test_remote_runner_requires_linux_and_exact_label_provenance(
    profile: RunnerProfile,
    mutation: str,
    message: str,
) -> None:
    provider = LinuxContainerProvider()
    runner_name = provider._resource_names(profile)[0][0]
    remote = _remote_runner(runner_name, *provider._custom_labels(profile))
    if mutation == "wrong-os":
        remote["os"] = "Windows"
    elif mutation == "forged-system-label":
        labels = cast(list[dict[str, str]], remote["labels"])
        labels[0]["type"] = "custom"
    else:
        labels = cast(list[dict[str, str]], remote["labels"])
        ownership = provider._remote_ownership_label(profile)
        next(label for label in labels if label["name"] == ownership)["type"] = "read-only"

    with pytest.raises(ProviderError, match=message):
        provider._validate_remote(profile, remote, runner_name, 73)


def test_remove_targets_remote_by_immutable_agent_id(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    container_labels = provider_for_labels._expected_container_labels(
        profile, runner_name, 73, BUILD_INPUT, RUNTIME_IMAGE_ID
    )
    container_labels["io.github.qubitrenegade.runner-tools.profile-sha256"] = "old-profile"
    container_labels["io.github.qubitrenegade.runner-tools.build-input-sha256"] = "old-build"
    volume_labels = {
        **provider_for_labels._volume_ownership(
            profile, runner_name, container_name
        ),
        "io.github.qubitrenegade.runner-tools.attempt-label": "runner-tools-attempt-proof",
    }
    custom_labels = provider_for_labels._custom_labels(profile)
    resources_removed = False

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        nonlocal resources_removed
        del input_text, check
        if arguments[:4] == GH_API and any(
            "actions/runners?" in argument for argument in arguments
        ):
            payload = {
                "total_count": 1,
                "runners": [
                    {
                        "id": 73,
                        "name": runner_name,
                        "os": "Linux",
                        "labels": _remote_labels(*custom_labels),
                    }
                ],
            }
            return _ok(json.dumps(payload))
        if tuple(arguments[:3]) in {
            ("podman", "container", "exists"),
            ("podman", "volume", "exists"),
        }:
            return CommandResult(1, "", "") if resources_removed else _ok()
        if arguments[:3] == ["podman", "container", "inspect"]:
            return _ok(
                json.dumps(
                    [
                        {
                            "Id": CONTAINER_ID,
                            "Image": RUNTIME_IMAGE_ID,
                            "Config": {"Labels": container_labels},
                            "Mounts": [
                                {
                                    "Type": "volume",
                                    "Name": volume_name,
                                    "Destination": "/runner-data",
                                }
                            ],
                        }
                    ]
                )
            )
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(volume_name, volume_labels)]))
        if arguments[:3] == ["podman", "rm", "--force"]:
            return _ok()
        if arguments[:3] == ["podman", "volume", "rm"]:
            resources_removed = True
            return _ok()
        if arguments[:6] == [*GH_API, "--method", "DELETE"]:
            return _ok()
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    provider = LinuxContainerProvider(commands)
    monkeypatch.setattr(provider, "_try_inspect_identity", lambda *arguments: _identity(
        profile, runner_name
    ))
    monkeypatch.setattr(
        provider,
        "_assert_owned_registration_state_safe",
        lambda *arguments: None,
    )
    monkeypatch.setattr(
        provider,
        "_access_owned_registration_state",
        lambda *arguments, **keywords: False,
    )
    result = provider.execute(profile, "remove")

    assert result["runners"][0]["agent_id"] == 73
    delete_calls = [
        arguments
        for arguments, _, _ in commands.calls
        if arguments[:6] == [*GH_API, "--method", "DELETE"]
    ]
    assert delete_calls == [
        [
            *GH_API,
            "--method",
            "DELETE",
            f"repos/{profile.repository}/actions/runners/73",
        ]
    ]
    assert not any(
        arguments[:3] == ["podman", "volume", "rm"]
        for arguments, _, _ in commands.calls
    )


def test_recovery_replaces_unregistered_volume_without_persisted_secret(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    attempt = "runner-tools-attempt-proof"
    volume_labels = {
        **provider_for_labels._volume_ownership(
            profile, runner_name, container_name
        ),
        "io.github.qubitrenegade.runner-tools.attempt-label": attempt,
    }
    removed = False

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        nonlocal removed
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(volume_name, volume_labels)]))
        if arguments[:3] == ["podman", "volume", "rm"]:
            removed = True
            return _ok()
        if arguments[:3] in (
            ["podman", "volume", "exists"],
            ["podman", "container", "exists"],
        ):
            return CommandResult(1, "", "") if removed else _ok()
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    provider = LinuxContainerProvider(commands)
    monkeypatch.setattr(
        provider,
        "_register_fresh",
        lambda *arguments: {"runner_name": runner_name, "recovered": False},
    )
    monkeypatch.setattr(provider, "_try_inspect_identity", lambda *arguments: None)
    monkeypatch.setattr(
        provider,
        "_access_owned_registration_state",
        lambda *arguments, **keywords: False,
    )

    result = provider._recover_volume(
        profile,
        runner_name,
        container_name,
        volume_name,
        [],
        _built_images(),
    )

    assert result["recovered_from"] == "incomplete-registration"
    assert not any(call[0][:2] == ["podman", "secret"] for call in commands.calls)
    assert not any(call[0][:3] == ["podman", "volume", "rm"] for call in commands.calls)


def test_recovery_never_deletes_remote_without_local_agent_id(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    attempt = "runner-tools-attempt-proof"
    volume_labels = {
        **provider_for_labels._volume_ownership(
            profile, runner_name, container_name
        ),
        "io.github.qubitrenegade.runner-tools.attempt-label": attempt,
    }

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(volume_name, volume_labels)]))
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    provider = LinuxContainerProvider(commands)
    monkeypatch.setattr(provider, "_try_inspect_identity", lambda *arguments: None)
    remote = _remote_runner(runner_name, "example")

    with pytest.raises(ProviderError, match="no immutable AgentId evidence"):
        provider._recover_volume(
            profile,
            runner_name,
            container_name,
            volume_name,
            [remote],
            _built_images(),
        )

    assert not any(
        arguments[:6] == [*GH_API, "--method", "DELETE"]
        for arguments, _, _ in commands.calls
    )
    assert not any(
        arguments[:3] == ["podman", "volume", "rm"]
        for arguments, _, _ in commands.calls
    )


def test_recovery_retires_exact_attempt_labeled_remote_without_local_identity(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    provider = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider._resource_names(profile)[0]
    attempt = "runner-tools-attempt-proof"
    volume_labels = {
        **provider._volume_ownership(profile, runner_name, container_name),
        "io.github.qubitrenegade.runner-tools.attempt-label": attempt,
    }

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(volume_name, volume_labels)]))
        if arguments[:6] == [*GH_API, "--method", "DELETE"]:
            return _ok()
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    provider = LinuxContainerProvider(commands)
    monkeypatch.setattr(provider, "_try_inspect_identity", lambda *arguments: None)
    monkeypatch.setattr(
        provider,
        "_remove_owned_volume",
        lambda *arguments, **keywords: True,
    )
    monkeypatch.setattr(
        provider,
        "_register_fresh",
        lambda *arguments: {"runner_name": runner_name, "recovered": False},
    )
    remote = {
        "id": 73,
        "name": runner_name,
        "os": "Linux",
        "labels": _remote_labels(*provider._custom_labels(profile), attempt),
    }

    result = provider._recover_volume(
        profile,
        runner_name,
        container_name,
        volume_name,
        [remote],
        _built_images(),
    )

    assert result["recovered_from"] == "incomplete-registration"
    assert [
        arguments
        for arguments, _, _ in commands.calls
        if arguments[:6] == [*GH_API, "--method", "DELETE"]
    ] == [
        [
            *GH_API,
            "--method",
            "DELETE",
            f"repos/{profile.repository}/actions/runners/73",
        ]
    ]


def test_recovery_retires_partial_registration_files_by_local_agent_id(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    provider = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider._resource_names(profile)[0]
    attempt = "runner-tools-attempt-proof"
    volume_labels = {
        **provider._volume_ownership(profile, runner_name, container_name),
        "io.github.qubitrenegade.runner-tools.attempt-label": attempt,
    }

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(volume_name, volume_labels)]))
        if arguments[:6] == [*GH_API, "--method", "DELETE"]:
            return _ok()
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    provider = LinuxContainerProvider(commands)
    partial_identity = _identity(profile, runner_name)
    partial_identity["registration_complete"] = False
    monkeypatch.setattr(
        provider,
        "_try_inspect_identity",
        lambda *arguments: partial_identity,
    )
    monkeypatch.setattr(
        provider,
        "_remove_owned_volume",
        lambda *arguments, **keywords: True,
    )
    monkeypatch.setattr(
        provider,
        "_register_fresh",
        lambda *arguments: {"runner_name": runner_name, "recovered": False},
    )
    remote = {
        "id": 73,
        "name": runner_name,
        "os": "Linux",
        "labels": _remote_labels(*provider._custom_labels(profile), attempt),
    }

    result = provider._recover_volume(
        profile,
        runner_name,
        container_name,
        volume_name,
        [remote],
        _built_images(),
    )

    assert result["recovered_from"] == "partial-registration-files"
    assert any(
        arguments[-1].endswith("/actions/runners/73")
        for arguments, _, _ in commands.calls
        if arguments[:6] == [*GH_API, "--method", "DELETE"]
    )


def test_volume_only_recovery_reconciles_mutable_label_drift(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    provider = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider._resource_names(profile)[0]
    attempt = "runner-tools-attempt-proof"
    volume_labels = {
        **provider._volume_ownership(profile, runner_name, container_name),
        "io.github.qubitrenegade.runner-tools.attempt-label": attempt,
    }

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(volume_name, volume_labels)]))
        raise AssertionError(f"unexpected command: {arguments}")

    provider = LinuxContainerProvider(RecordingCommands(handle))
    monkeypatch.setattr(
        provider,
        "_try_inspect_identity",
        lambda *arguments: _identity(profile, runner_name),
    )
    reconciled: list[tuple[str, int]] = []
    created: list[tuple[object, ...]] = []
    monkeypatch.setattr(
        provider,
        "_reconcile_remote_labels",
        lambda profile, name, agent_id: reconciled.append((name, agent_id)),
    )
    monkeypatch.setattr(
        provider,
        "_create_runtime_container",
        lambda *arguments: created.append(arguments),
    )
    remote = {
        "id": 73,
        "name": runner_name,
        "os": "Linux",
        "labels": _remote_labels(provider._remote_ownership_label(profile), "old-route"),
    }

    result = provider._recover_volume(
        profile,
        runner_name,
        container_name,
        volume_name,
        [remote],
        _built_images(),
    )

    assert result["recovered"] is True
    assert reconciled == [(runner_name, 73)]
    assert created


def test_volume_only_recovery_reregisters_on_architecture_change(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    profile.data["platforms"]["linux"]["runner"]["architecture"] = "arm64"
    provider = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider._resource_names(profile)[0]
    attempt = "runner-tools-attempt-proof"
    volume_labels = {
        **provider._volume_ownership(profile, runner_name, container_name),
        "io.github.qubitrenegade.runner-tools.attempt-label": attempt,
    }

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(volume_name, volume_labels)]))
        if arguments[:6] == [*GH_API, "--method", "DELETE"]:
            return _ok()
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    provider = LinuxContainerProvider(commands)
    monkeypatch.setattr(
        provider,
        "_try_inspect_identity",
        lambda *arguments: _identity(profile, runner_name),
    )
    monkeypatch.setattr(provider, "_remove_owned_volume", lambda *arguments: True)
    monkeypatch.setattr(
        provider,
        "_register_fresh",
        lambda *arguments: {"runner_name": runner_name, "recovered": False},
    )
    remote = {
        "id": 73,
        "name": runner_name,
        "os": "Linux",
        "labels": _remote_labels(provider._remote_ownership_label(profile)),
    }

    result = provider._recover_volume(
        profile,
        runner_name,
        container_name,
        volume_name,
        [remote],
        _built_images(),
    )

    assert result["recovered_from"] == "architecture-change"
    assert [
        arguments[-1]
        for arguments, _, _ in commands.calls
        if arguments[:6] == [*GH_API, "--method", "DELETE"]
    ] == [f"repos/{profile.repository}/actions/runners/73"]


def test_install_reaches_attempt_labeled_pre_identity_recovery(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
    tmp_path: Path,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    attempt = "runner-tools-attempt-proof"
    volume_labels = {
        **provider_for_labels._volume_ownership(profile, runner_name, container_name),
        "io.github.qubitrenegade.runner-tools.attempt-label": attempt,
    }
    mountpoint = tmp_path / "volume"
    mountpoint.mkdir(mode=0o700)
    (mountpoint / ".runner").write_text("{", encoding="utf-8")
    (mountpoint / ".runner").chmod(0o644)
    remote = {
        "id": 73,
        "name": runner_name,
        "os": "Linux",
        "labels": _remote_labels(*provider_for_labels._custom_labels(profile), attempt),
    }

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:4] == GH_API and any(
            "actions/runners?" in argument for argument in arguments
        ):
            return _ok(json.dumps({"total_count": 1, "runners": [remote]}))
        if arguments[:3] == ["podman", "container", "exists"]:
            return CommandResult(1, "", "")
        if arguments[:3] == ["podman", "volume", "exists"]:
            return _ok()
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([{
                **_volume_inspection(volume_name, volume_labels),
                "Mountpoint": str(mountpoint),
            }]))
        if arguments[:3] == ["podman", "image", "exists"]:
            return CommandResult(1, "", "")
        raise AssertionError(f"unexpected command: {arguments}")

    provider = LinuxContainerProvider(
        RecordingCommands(handle, volume_inventory=[{"Name": volume_name}])
    )

    @contextmanager
    def snapshot(profile: RunnerProfile) -> Iterator[object]:
        del profile
        yield object()

    monkeypatch.setattr(provider, "_consumer_build_snapshot", snapshot)
    monkeypatch.setattr(provider, "_build_images", lambda *arguments: _built_images())
    recovered: list[tuple[object, ...]] = []

    def recover(*arguments: object) -> dict[str, object]:
        recovered.append(arguments)
        return {"runner_name": runner_name, "agent_id": 73, "recovered": True}

    monkeypatch.setattr(provider, "_recover_volume", recover)

    result = provider._install(profile, dry_run=False)

    assert result["runners"] == [
        {"runner_name": runner_name, "agent_id": 73, "recovered": True}
    ]
    assert recovered and recovered[0][1:5] == (
        runner_name,
        container_name,
        volume_name,
        [remote],
    )


def test_local_identity_rejects_update_and_repository_drift(profile: RunnerProfile) -> None:
    runner_name = LinuxContainerProvider._resource_names(profile)[0][0]
    identity = _identity(profile, runner_name)
    identity["repository_url"] = "https://github.com/qubitrenegade/other"
    identity["automatic_updates_disabled"] = False

    with pytest.raises(ProviderError) as error:
        LinuxContainerProvider._validate_local_identity(profile, identity, runner_name)
    assert "repository_url" in str(error.value)
    assert "automatic_updates_disabled" in str(error.value)


def test_desired_architecture_is_not_stable_deletion_ownership(
    profile: RunnerProfile,
) -> None:
    provider = LinuxContainerProvider()
    profile.data["platforms"]["linux"]["runner"]["architecture"] = "arm64"
    runner_name = provider._resource_names(profile)[0][0]
    remote = {
        "id": 73,
        "name": runner_name,
        "os": "Linux",
        "labels": _remote_labels(*provider._custom_labels(profile)),
    }

    provider._validate_remote(profile, remote, runner_name, 73)

    assert not provider._remote_has_desired_architecture(profile, remote)


def test_build_context_digest_covers_consumer_files(tmp_path: Path) -> None:
    project = tmp_path / "project"
    project.mkdir()
    context_file = project / "payload.txt"
    context_file.write_text("first", encoding="utf-8")
    first_archive = tmp_path / "first.tar"
    LinuxContainerProvider._write_consumer_context_archive(project, first_archive)
    first = first_archive.read_bytes()

    context_file.write_text("second", encoding="utf-8")
    second_archive = tmp_path / "second.tar"
    LinuxContainerProvider._write_consumer_context_archive(project, second_archive)
    second = second_archive.read_bytes()

    assert first != second


def test_build_context_archive_attests_special_permission_bits(tmp_path: Path) -> None:
    project = tmp_path / "project"
    project.mkdir()
    payload = project / "payload"
    payload.write_text("stable", encoding="utf-8")
    payload.chmod(0o755)
    first_archive = tmp_path / "first.tar"
    LinuxContainerProvider._write_consumer_context_archive(project, first_archive)

    payload.chmod(0o4755)
    second_archive = tmp_path / "second.tar"
    LinuxContainerProvider._write_consumer_context_archive(project, second_archive)

    assert first_archive.read_bytes() != second_archive.read_bytes()
    with tarfile.open(second_archive, "r") as archive:
        assert archive.getmember("payload").mode == 0o4755


def test_build_context_archive_rejects_a_concurrent_directory_symlink_swap(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    project = tmp_path / "project"
    context = project / "context"
    context.mkdir(parents=True)
    (context / "Containerfile").write_text("FROM scratch\n", encoding="utf-8")
    retained = project / "retained-context"
    outside = tmp_path / "outside"
    outside.mkdir()
    (outside / "Containerfile").write_text("FROM hostile\n", encoding="utf-8")
    original_open = os.open
    swapped = False

    def swapping_open(
        path: str | bytes | os.PathLike[str] | os.PathLike[bytes],
        flags: int,
        mode: int = 0o777,
        *,
        dir_fd: int | None = None,
    ) -> int:
        nonlocal swapped
        if path == "context" and dir_fd is not None and not swapped:
            context.rename(retained)
            context.symlink_to(outside, target_is_directory=True)
            swapped = True
        return original_open(path, flags, mode, dir_fd=dir_fd)

    monkeypatch.setattr(os, "open", swapping_open)

    with pytest.raises(ProviderError, match="changed or became unsafe"):
        LinuxContainerProvider._write_consumer_context_archive(
            project, tmp_path / "context.tar"
        )
    assert swapped


def test_snapshot_rejects_an_archived_symlink_containerfile_ancestor(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    profile.data["platforms"]["linux"]["container"]["containerfile"] = (
        "context/Containerfile"
    )

    def write_ambiguous_archive(project_root: Path, archive_path: Path) -> None:
        del project_root
        with tarfile.open(archive_path, "w", format=tarfile.PAX_FORMAT) as archive:
            ancestor = tarfile.TarInfo("context")
            ancestor.type = tarfile.SYMTYPE
            ancestor.linkname = "outside"
            archive.addfile(ancestor)
            payload = b"FROM scratch\n"
            containerfile = tarfile.TarInfo("context/Containerfile")
            containerfile.type = tarfile.REGTYPE
            containerfile.size = len(payload)
            archive.addfile(containerfile, io.BytesIO(payload))

    monkeypatch.setattr(
        LinuxContainerProvider,
        "_write_consumer_context_archive",
        staticmethod(write_ambiguous_archive),
    )

    with (
        pytest.raises(ProviderError, match="ancestor 'context' is not a directory"),
        LinuxContainerProvider()._consumer_build_snapshot(profile),
    ):
        pass


def test_unrelated_platform_changes_do_not_drift_linux_desired_state(
    profile: RunnerProfile,
) -> None:
    before = LinuxContainerProvider._desired_profile_digest(profile)
    profile.data["platforms"]["windows"]["runner"]["labels"] = ["changed"]
    after = LinuxContainerProvider._desired_profile_digest(profile)

    assert before == after


def test_install_recreates_an_owned_container_when_desired_state_drifts(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    provider = LinuxContainerProvider(RecordingCommands(
        lambda arguments, input_text, check: _ok()
    ))
    runner_name, container_name, volume_name = provider._resource_names(profile)[0]
    volume_identity = (
        volume_name,
        "2026-08-24T00:00:00Z",
        f"/volumes/{volume_name}",
        7,
    )
    state = {
        "runner_name": runner_name,
        "container_name": container_name,
        "volume_name": volume_name,
        "container_exists": True,
        "volume_exists": True,
        "container_id": CONTAINER_ID,
        "container_labels": {
            **provider._runner_ownership(profile, "container", runner_name),
            "io.github.qubitrenegade.runner-tools.agent-id": "73",
            "io.github.qubitrenegade.runner-tools.profile-sha256": "old",
            "io.github.qubitrenegade.runner-tools.build-input-sha256": "old",
        },
        "volume_identity": volume_identity,
        "identity": _identity(profile, runner_name),
        "remote": {
            "id": 73,
            "os": "Linux",
            "labels": _remote_labels(*provider._custom_labels(profile)),
        },
    }
    monkeypatch.setattr(provider, "_github_runners", lambda profile: [])
    monkeypatch.setattr(
        provider,
        "_reconcile_remote_labels",
        lambda *arguments: {"id": 73},
    )
    monkeypatch.setattr(
        provider,
        "_preflight_target",
        lambda *arguments, **keywords: state,
    )
    monkeypatch.setattr(provider, "_podman_exists", lambda *arguments: False)

    @contextmanager
    def snapshot(profile: RunnerProfile) -> Iterator[object]:
        del profile
        yield object()

    monkeypatch.setattr(provider, "_consumer_build_snapshot", snapshot)
    monkeypatch.setattr(
        provider,
        "_build_images",
        lambda profile, snapshot: _built_images(),
    )
    recreated: list[tuple[object, ...]] = []

    def recreate(*arguments: object) -> str:
        recreated.append(arguments)
        return CONTAINER_ID

    monkeypatch.setattr(
        provider,
        "_create_runtime_container",
        recreate,
    )

    result = provider._install(profile, dry_run=False)

    assert result["runners"] == [
        {"runner_name": runner_name, "agent_id": 73, "recreated": True}
    ]
    assert recreated


def test_install_replaces_owned_container_with_incomplete_registration(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    provider = LinuxContainerProvider(
        RecordingCommands(lambda arguments, input_text, check: _ok())
    )
    runner_name, container_name, volume_name = provider._resource_names(profile)[0]
    volume_identity = (
        volume_name,
        "2026-08-24T00:00:00Z",
        f"/volumes/{volume_name}",
        7,
    )
    incomplete = _identity(profile, runner_name)
    incomplete["registration_complete"] = False
    state = {
        "runner_name": runner_name,
        "container_name": container_name,
        "volume_name": volume_name,
        "container_exists": True,
        "volume_exists": True,
        "container_id": CONTAINER_ID,
        "container_labels": {},
        "volume_identity": volume_identity,
        "identity": incomplete,
        "remote": {"id": 73},
    }
    monkeypatch.setattr(provider, "_github_runners", lambda profile: [])
    monkeypatch.setattr(provider, "_preflight_target", lambda *args, **kwargs: state)
    monkeypatch.setattr(provider, "_podman_exists", lambda *arguments: False)

    @contextmanager
    def snapshot(profile: RunnerProfile) -> Iterator[object]:
        del profile
        yield object()

    monkeypatch.setattr(provider, "_consumer_build_snapshot", snapshot)
    monkeypatch.setattr(provider, "_build_images", lambda *arguments: _built_images())
    removed: list[dict[str, object]] = []

    def remove_preflighted(
        profile: RunnerProfile,
        target_state: dict[str, object],
    ) -> dict[str, object]:
        del profile
        removed.append(target_state)
        return {"removed": True}

    monkeypatch.setattr(
        provider,
        "_remove_preflighted_target",
        remove_preflighted,
    )
    monkeypatch.setattr(
        provider,
        "_register_fresh",
        lambda *arguments: {"runner_name": runner_name, "agent_id": 74},
    )

    result = provider._install(profile, dry_run=False)

    assert removed == [state]
    assert result["runners"] == [
        {
            "runner_name": runner_name,
            "agent_id": 74,
            "recovered_from": "partial-registration-files",
        }
    ]


def test_build_context_digest_ignores_only_inputs_excluded_from_podman(
    tmp_path: Path,
) -> None:
    project = tmp_path / "project"
    visible = project / "src" / "payload.txt"
    visible.parent.mkdir(parents=True)
    visible.write_text("visible", encoding="utf-8")
    (project / "nested").mkdir()
    first_archive = tmp_path / "first.tar"
    LinuxContainerProvider._write_consumer_context_archive(project, first_archive)
    first = first_archive.read_bytes()

    for excluded in (
        project / ".git" / "config",
        project / ".runner-tools" / "cache",
        project / "nested" / ".git" / "secret",
        project / "nested" / ".runner-tools" / "state",
    ):
        excluded.parent.mkdir(parents=True, exist_ok=True)
        excluded.write_text("ignored", encoding="utf-8")
    second_archive = tmp_path / "second.tar"
    LinuxContainerProvider._write_consumer_context_archive(project, second_archive)
    second = second_archive.read_bytes()

    assert first == second
    ignore_file = ROOT / "platforms" / "linux" / "container" / "context.containerignore"
    assert ignore_file.read_text(encoding="utf-8").splitlines() == [
        "**/.git",
        "**/.git/**",
        "**/.runner-tools",
        "**/.runner-tools/**",
    ]

    with tarfile.open(second_archive, "r") as archive:
        archived = set(archive.getnames())
    assert "src/payload.txt" in archived
    assert not any(
        part in name.split("/")
        for name in archived
        for part in (".git", ".runner-tools")
    )


def test_volume_replacement_after_preflight_is_never_deleted(
    profile: RunnerProfile,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    volume_labels = {
        **provider_for_labels._volume_ownership(
            profile, runner_name, container_name
        ),
        "io.github.qubitrenegade.runner-tools.attempt-label": "runner-tools-attempt-proof",
    }
    inspection_count = 0

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        nonlocal inspection_count
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            inspection_count += 1
            return _ok(
                json.dumps(
                    [
                        _volume_inspection(
                            volume_name,
                            volume_labels,
                            lock_number=7 if inspection_count == 1 else 8,
                        )
                    ]
                )
            )
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    with pytest.raises(ProviderError, match="changed after lifecycle preflight"):
        LinuxContainerProvider(commands)._recover_volume(
            profile,
            runner_name,
            container_name,
            volume_name,
            [],
            _built_images(),
        )

    assert not any(
        arguments[:3] == ["podman", "volume", "rm"]
        for arguments, _, _ in commands.calls
    )


def test_runtime_container_start_failure_is_not_reported_as_success(
    profile: RunnerProfile,
) -> None:
    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            labels = provider._volume_ownership(
                profile, runner_name, container_name
            )
            return _ok(json.dumps([_volume_inspection(volume_name, labels)]))
        if arguments[:2] == ["podman", "create"]:
            return _ok(f"{CONTAINER_ID}\n")
        if arguments[:3] == ["podman", "container", "inspect"]:
            labels = provider._expected_container_labels(
                profile,
                runner_name,
                73,
                BUILD_INPUT,
                RUNTIME_IMAGE_ID,
            )
            return _ok(
                json.dumps(
                    [
                        {
                            "Id": CONTAINER_ID,
                            "Image": RUNTIME_IMAGE_ID,
                            "Config": {"Labels": labels},
                            "Mounts": [
                                {
                                    "Type": "volume",
                                    "Name": volume_name,
                                    "Destination": "/runner-data",
                                }
                            ],
                        }
                    ]
                )
            )
        if arguments[:2] == ["podman", "start"]:
            return CommandResult(125, "", "start failed")
        if arguments[:3] == ["podman", "rm", "--force"]:
            return _ok()
        raise AssertionError(f"unexpected command: {arguments}")

    provider = LinuxContainerProvider(RecordingCommands(handle))
    runner_name, container_name, volume_name = provider._resource_names(profile)[0]
    with pytest.raises(ProviderError, match="start failed"):
        provider._create_runtime_container(
            profile,
            runner_name,
            container_name,
            volume_name,
            73,
            BUILD_INPUT,
            RUNTIME_IMAGE_ID,
            (volume_name, "2026-08-24T00:00:00Z", f"/volumes/{volume_name}", 7),
        )


def test_multi_runner_remove_preflights_every_target_before_mutation(
    profile: RunnerProfile,
) -> None:
    profile.data["platforms"]["linux"]["container"]["count"] = 2
    targets = LinuxContainerProvider._resource_names(profile)
    foreign_container = targets[1][1]

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:2] == ["gh", "api"]:
            return _ok('{"total_count":0,"runners":[]}')
        if arguments[:3] == ["podman", "container", "exists"]:
            return _ok() if arguments[3] == foreign_container else CommandResult(1, "", "")
        if arguments[:3] == ["podman", "volume", "exists"]:
            return CommandResult(1, "", "")
        if arguments[:3] == ["podman", "container", "inspect"]:
            return _ok('[{"Config":{"Labels":{"managed":"foreign"}}}]')
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    with pytest.raises(ProviderError, match="Refusing foreign or drifted"):
        LinuxContainerProvider(commands).execute(profile, "remove")

    assert not any(
        arguments[:3] in (["podman", "rm", "--force"], ["podman", "volume", "rm"])
        or arguments[:6] == [*GH_API, "--method", "DELETE"]
        for arguments, _, _ in commands.calls
    )


def test_owned_volume_refuses_unknown_container_attachment(
    profile: RunnerProfile,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    volume_labels = provider_for_labels._volume_ownership(
        profile, runner_name, container_name
    )
    unknown_id = "e" * 64

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(volume_name, volume_labels)]))
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle, attachments=[{"Id": unknown_id}])
    provider = LinuxContainerProvider(commands)
    identity = (volume_name, "2026-08-24T00:00:00Z", f"/volumes/{volume_name}", 7)

    with pytest.raises(ProviderError, match="attached to unowned containers"):
        provider._remove_owned_volume(
            profile,
            runner_name,
            container_name,
            volume_name,
            identity,
        )

    assert [
        "podman",
        "container",
        "ls",
        "--all",
        "--no-trunc",
        "--filter",
        f"volume={volume_name}",
        "--format",
        "json",
    ] in [arguments for arguments, _, _ in commands.calls]
    assert not any(
        arguments[:3] == ["podman", "volume", "rm"]
        for arguments, _, _ in commands.calls
    )


def test_remove_rechecks_volume_attachments_before_remote_deletion(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    unknown_id = "e" * 64

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle, attachments=[{"Id": unknown_id}])
    provider = LinuxContainerProvider(commands)
    runner_name, container_name, volume_name = provider._resource_names(profile)[0]
    monkeypatch.setattr(provider, "_assert_owned_registration_state_safe", lambda *args: None)
    target_state = {
        "runner_name": runner_name,
        "container_name": container_name,
        "volume_name": volume_name,
        "container_exists": False,
        "volume_exists": True,
        "container_id": None,
        "volume_identity": (
            volume_name,
            "2026-08-24T00:00:00Z",
            f"/volumes/{volume_name}",
            7,
        ),
        "remote": {"id": 73},
    }

    with pytest.raises(ProviderError, match="attached to unowned containers"):
        provider._remove_preflighted_target(profile, target_state)

    assert not any(
        arguments[:6] == [*GH_API, "--method", "DELETE"]
        for arguments, _, _ in commands.calls
    )


def test_recovery_rechecks_volume_attachments_before_remote_deletion(
    profile: RunnerProfile,
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    unknown_id = "e" * 64

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle, attachments=[{"Id": unknown_id}])
    provider = LinuxContainerProvider(commands)
    runner_name, container_name, volume_name = provider._resource_names(profile)[0]
    attempt = "runner-tools-attempt-review-regression"
    volume_labels = {
        **provider._volume_ownership(profile, runner_name, container_name),
        "io.github.qubitrenegade.runner-tools.attempt-label": attempt,
    }
    identity = (
        volume_name,
        "2026-08-24T00:00:00Z",
        f"/volumes/{volume_name}",
        7,
    )
    monkeypatch.setattr(
        provider,
        "_assert_owned",
        lambda *args: _volume_inspection(volume_name, volume_labels),
    )
    monkeypatch.setattr(provider, "_try_inspect_identity", lambda *args: None)
    monkeypatch.setattr(provider, "_validate_remote", lambda *args, **kwargs: None)
    remote = {
        "id": 73,
        "name": runner_name,
        "os": "Linux",
        "labels": [{"name": attempt, "type": "custom"}],
    }

    with pytest.raises(ProviderError, match="attached to unowned containers"):
        provider._recover_volume(
            profile,
            runner_name,
            container_name,
            volume_name,
            [remote],
            _built_images(),
            identity,
        )

    assert not any(
        arguments[:6] == [*GH_API, "--method", "DELETE"]
        for arguments, _, _ in commands.calls
    )


def test_owned_volume_retirement_clears_only_registration_through_open_mountpoint(
    profile: RunnerProfile,
    tmp_path: Path,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    mountpoint = tmp_path / "volume"
    mountpoint.mkdir(mode=0o711)
    for filename in (".runner", ".credentials", ".credentials_rsaparams"):
        path = mountpoint / filename
        path.write_text("owned", encoding="utf-8")
        path.chmod(0o644)
    work = mountpoint / "_work"
    work.mkdir()
    payload = work / "preserved.txt"
    payload.write_text("keep", encoding="utf-8")
    labels = provider_for_labels._volume_ownership(profile, runner_name, container_name)
    identity = (volume_name, "2026-08-24T00:00:00Z", str(mountpoint), 7)

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([{
                **_volume_inspection(volume_name, labels),
                "Mountpoint": str(mountpoint),
            }]))
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    provider = LinuxContainerProvider(commands)
    provider._access_owned_registration_state(
        profile,
        runner_name,
        container_name,
        volume_name,
        identity,
        clear=False,
    )
    changed = provider._access_owned_registration_state(
        profile,
        runner_name,
        container_name,
        volume_name,
        identity,
        clear=True,
    )

    assert changed
    assert all(not (mountpoint / name).exists() for name in (
        ".runner", ".credentials", ".credentials_rsaparams"
    ))
    assert payload.read_text(encoding="utf-8") == "keep"
    assert not any(call[0][:3] == ["podman", "volume", "rm"] for call in commands.calls)


def test_registration_cleanup_rejects_mountpoint_inode_replacement(
    profile: RunnerProfile,
    tmp_path: Path,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    mountpoint = tmp_path / "volume"
    mountpoint.mkdir(mode=0o700)
    for filename in (".runner", ".credentials", ".credentials_rsaparams"):
        path = mountpoint / filename
        path.write_text("owned", encoding="utf-8")
        path.chmod(0o644)
    labels = provider_for_labels._volume_ownership(profile, runner_name, container_name)
    identity = (volume_name, "2026-08-24T00:00:00Z", str(mountpoint), 7)

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(
                json.dumps(
                    [
                        {
                            **_volume_inspection(volume_name, labels),
                            "Mountpoint": str(mountpoint),
                        }
                    ]
                )
            )
        raise AssertionError(f"unexpected command: {arguments}")

    provider = LinuxContainerProvider(RecordingCommands(handle))
    provider._access_owned_registration_state(
        profile,
        runner_name,
        container_name,
        volume_name,
        identity,
        clear=False,
    )

    retained = tmp_path / "retained-volume"
    mountpoint.rename(retained)
    mountpoint.mkdir(mode=0o700)
    foreign = mountpoint / ".credentials"
    foreign.write_text("foreign", encoding="utf-8")
    foreign.chmod(0o644)

    with pytest.raises(ProviderError, match="inode changed after preflight"):
        provider._access_owned_registration_state(
            profile,
            runner_name,
            container_name,
            volume_name,
            identity,
            clear=True,
        )

    assert foreign.read_text(encoding="utf-8") == "foreign"
    assert (retained / ".credentials").read_text(encoding="utf-8") == "owned"


def test_registration_access_rejects_mountpoint_ancestor_alias(
    profile: RunnerProfile,
    tmp_path: Path,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    storage = tmp_path / "storage"
    mountpoint = storage / "volume"
    mountpoint.mkdir(parents=True, mode=0o700)
    alias = tmp_path / "storage-alias"
    alias.symlink_to(storage, target_is_directory=True)
    alias_mountpoint = alias / "volume"
    labels = provider_for_labels._volume_ownership(profile, runner_name, container_name)
    identity = (volume_name, "2026-08-24T00:00:00Z", str(alias_mountpoint), 7)

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(
                json.dumps(
                    [
                        {
                            **_volume_inspection(volume_name, labels),
                            "Mountpoint": str(alias_mountpoint),
                        }
                    ]
                )
            )
        raise AssertionError(f"unexpected command: {arguments}")

    with pytest.raises(ProviderError, match="alias or symlink"):
        LinuxContainerProvider(RecordingCommands(handle))._access_owned_registration_state(
            profile,
            runner_name,
            container_name,
            volume_name,
            identity,
            clear=False,
        )


def test_registration_access_requires_private_user_owned_storage_boundary() -> None:
    canonical_temp_root = Path("/tmp").resolve()
    with tempfile.TemporaryDirectory(
        prefix="runner-tools-shared-", dir=canonical_temp_root
    ) as temporary:
        mountpoint = Path(temporary)
        mountpoint.chmod(0o755)

        with pytest.raises(ProviderError, match="private user-owned storage boundary"):
            LinuxContainerProvider._assert_private_mountpoint_path(
                mountpoint,
                "shared-volume",
            )


def test_runtime_container_rejects_image_id_substitution(
    profile: RunnerProfile,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    volume_labels = provider_for_labels._volume_ownership(
        profile, runner_name, container_name
    )
    substituted_id = "sha256:" + "e" * 64

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(volume_name, volume_labels)]))
        if arguments[:2] == ["podman", "create"]:
            assert RUNTIME_IMAGE_ID in arguments
            return _ok(f"{CONTAINER_ID}\n")
        if arguments[:3] == ["podman", "container", "inspect"]:
            labels = provider_for_labels._expected_container_labels(
                profile,
                runner_name,
                73,
                BUILD_INPUT,
                RUNTIME_IMAGE_ID,
            )
            return _ok(json.dumps([{
                "Id": CONTAINER_ID,
                "Image": substituted_id,
                "Config": {"Labels": labels},
                "Mounts": [{
                    "Type": "volume",
                    "Name": volume_name,
                    "Destination": "/runner-data",
                }],
            }]))
        if arguments[:3] == ["podman", "rm", "--force"]:
            return _ok()
        raise AssertionError(f"unexpected command: {arguments}")

    provider = LinuxContainerProvider(RecordingCommands(handle))
    with pytest.raises(ProviderError, match="did not use the pinned runtime image"):
        provider._create_runtime_container(
            profile,
            runner_name,
            container_name,
            volume_name,
            73,
            BUILD_INPUT,
            RUNTIME_IMAGE_ID,
            (volume_name, "2026-08-24T00:00:00Z", f"/volumes/{volume_name}", 7),
        )


def test_managed_targets_retain_surplus_after_count_reduction(
    profile: RunnerProfile,
) -> None:
    profile.data["platforms"]["linux"]["container"]["count"] = 2
    prior_targets = LinuxContainerProvider._resource_names(profile)
    surplus = prior_targets[1]
    profile.data["platforms"]["linux"]["container"]["count"] = 1
    provider_for_labels = LinuxContainerProvider()
    volume_labels = provider_for_labels._volume_ownership(
        profile, surplus[0], surplus[1]
    )

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(surplus[2], volume_labels)]))
        raise AssertionError(f"unexpected command: {arguments}")

    provider = LinuxContainerProvider(
        RecordingCommands(handle, volume_inventory=[{"Name": surplus[2]}])
    )

    assert provider._managed_targets(profile) == [
        LinuxContainerProvider._resource_names(profile)[0],
        surplus,
    ]


def test_managed_targets_do_not_adopt_a_prior_host_identity(
    profile: RunnerProfile,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    prior_target = provider_for_labels._resource_names(profile)[0]
    prior_labels = provider_for_labels._volume_ownership(
        profile, prior_target[0], prior_target[1]
    )
    profile.data["project"]["host_id"] = "replacement-host"
    container = profile.data["platforms"]["linux"]["container"]
    container["container_prefix"] = "replacement-runner"
    container["volume_prefix"] = "replacement-data"
    desired_target = provider_for_labels._resource_names(profile)[0]

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([_volume_inspection(prior_target[2], prior_labels)]))
        raise AssertionError(f"unexpected command: {arguments}")

    provider = LinuxContainerProvider(
        RecordingCommands(handle, volume_inventory=[{"Name": prior_target[2]}])
    )

    assert provider._managed_targets(profile) == [desired_target]
    assert prior_labels["io.github.qubitrenegade.runner-tools.host-id"] != (
        profile.host_id.casefold()
    )


def test_identity_inspection_uses_root_owned_volume_file_not_helper_image(
    profile: RunnerProfile,
    tmp_path: Path,
) -> None:
    provider_for_labels = LinuxContainerProvider()
    runner_name, container_name, volume_name = provider_for_labels._resource_names(profile)[0]
    mountpoint = tmp_path / "volume"
    mountpoint.mkdir(mode=0o700)
    settings = mountpoint / ".runner"
    settings.write_text(json.dumps({
        "agentId": 73,
        "agentName": runner_name,
        "gitHubUrl": f"https://github.com/{profile.repository}",
        "workFolder": "_work",
        "disableUpdate": True,
    }), encoding="utf-8")
    settings.chmod(0o644)
    volume_labels = provider_for_labels._volume_ownership(
        profile, runner_name, container_name
    )
    identity = (volume_name, "2026-08-24T00:00:00Z", str(mountpoint), 7)

    def handle(arguments: list[str], input_text: str | None, check: bool) -> CommandResult:
        del input_text, check
        if arguments[:3] == ["podman", "volume", "inspect"]:
            return _ok(json.dumps([{
                **_volume_inspection(volume_name, volume_labels),
                "Mountpoint": str(mountpoint),
            }]))
        raise AssertionError(f"unexpected command: {arguments}")

    commands = RecordingCommands(handle)
    actual = LinuxContainerProvider(commands)._try_inspect_identity(
        profile,
        runner_name,
        container_name,
        volume_name,
        identity,
    )

    assert actual is not None and actual["agent_id"] == 73
    assert actual["registration_complete"] is False

    for filename in (".credentials", ".credentials_rsaparams"):
        credential = mountpoint / filename
        credential.write_text("opaque", encoding="utf-8")
        credential.chmod(0o644)
    complete = LinuxContainerProvider(commands)._try_inspect_identity(
        profile,
        runner_name,
        container_name,
        volume_name,
        identity,
    )
    assert complete is not None and complete["registration_complete"] is True
    assert not any(arguments[:2] == ["podman", "run"] for arguments, _, _ in commands.calls)
