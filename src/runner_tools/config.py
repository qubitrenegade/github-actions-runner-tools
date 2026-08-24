"""Strict loading and semantic validation for consumer runner profiles."""

from __future__ import annotations

import hashlib
import json
import re
from dataclasses import dataclass
from importlib import resources
from pathlib import Path, PurePosixPath, PureWindowsPath
from typing import Any, cast

from jsonschema import Draft202012Validator
from ruamel.yaml import YAML
from ruamel.yaml.constructor import DuplicateKeyError
from ruamel.yaml.error import YAMLError

PROFILE_NAME = "runner-tools.yaml"
_RESERVED_LABELS = {"arm", "arm64", "linux", "macos", "self-hosted", "windows", "x64"}
_CANONICAL_IMAGE = re.compile(
    r"^(?:localhost|[a-z0-9.-]+(?::[0-9]+)?)/"
    r"[a-z0-9]+(?:[._-][a-z0-9]+)*(?:/[a-z0-9]+(?:[._-][a-z0-9]+)*)*"
    r":[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$"
)


class ProfileError(ValueError):
    """A profile is syntactically valid input but violates the contract."""


@dataclass(frozen=True)
class RunnerProfile:
    """Validated profile plus stable source and ownership evidence."""

    path: Path
    project_root: Path
    data: dict[str, Any]
    canonical_sha256: str

    @property
    def repository(self) -> str:
        """Return the exact GitHub owner/repository slug."""

        return cast(str, self.data["project"]["repository"])

    @property
    def instance(self) -> str:
        """Return the consumer-owned infrastructure instance name."""

        return cast(str, self.data["project"]["instance"])

    @property
    def host_id(self) -> str:
        """Return the configured host identity used in stable runner names."""

        return cast(str, self.data["project"]["host_id"])

    @property
    def local_command_names(self) -> tuple[str, ...]:
        """Return the explicitly enabled repository-local command names."""

        commands = self.data["extensions"]["local_commands"]["enabled"]
        return tuple(cast(list[str], commands))

    @property
    def local_commands_directory(self) -> Path:
        """Return the declared local-command directory inside the consumer repository."""

        relative = cast(str, self.data["extensions"]["local_commands"]["directory"])
        return self.project_root.joinpath(*PurePosixPath(relative).parts).resolve()


def _schema_path() -> Path:
    packaged = resources.files("runner_tools").joinpath(
        "schemas", "runner-tools.schema.json"
    )
    if packaged.is_file():
        return Path(str(packaged))
    source_tree = Path(__file__).resolve().parents[2] / "schemas" / "runner-tools.schema.json"
    if not source_tree.is_file():
        raise ProfileError("The runner-tools JSON Schema is missing from this installation.")
    return source_tree


def _load_yaml(path: Path) -> dict[str, Any]:
    yaml = YAML(typ="safe", pure=True)
    yaml.version = (1, 2)
    yaml.allow_duplicate_keys = False
    try:
        with path.open("r", encoding="utf-8") as stream:
            document = yaml.load(stream)
    except DuplicateKeyError as error:
        raise ProfileError(f"Profile contains a duplicate key: {error}") from error
    except YAMLError as error:
        raise ProfileError(f"Profile is not valid YAML 1.2: {error}") from error
    if not isinstance(document, dict):
        raise ProfileError("Profile root must be a mapping.")
    return cast(dict[str, Any], document)


def _validate_schema(document: dict[str, Any]) -> None:
    schema = json.loads(_schema_path().read_text(encoding="utf-8"))
    validator = Draft202012Validator(schema)
    errors = sorted(validator.iter_errors(document), key=lambda item: list(item.absolute_path))
    if not errors:
        return
    rendered: list[str] = []
    for error in errors:
        location = ".".join(str(part) for part in error.absolute_path) or "<root>"
        rendered.append(f"{location}: {error.message}")
    raise ProfileError("Profile schema validation failed: " + "; ".join(rendered))


def _validate_custom_labels(document: dict[str, Any]) -> None:
    platforms = cast(dict[str, dict[str, Any]], document["platforms"])
    for platform_name, platform in platforms.items():
        labels = cast(list[str], platform["runner"]["labels"])
        folded = [label.casefold() for label in labels]
        duplicates = sorted(
            {label for label in folded if folded.count(label) > 1}
        )
        if duplicates:
            raise ProfileError(
                f"platforms.{platform_name}.runner.labels contains case-insensitive "
                f"duplicates: {', '.join(duplicates)}"
            )
        reserved = sorted(label for label in labels if label.casefold() in _RESERVED_LABELS)
        if reserved:
            raise ProfileError(
                f"platforms.{platform_name}.runner.labels contains GitHub-reserved "
                f"labels: {', '.join(reserved)}"
            )
        ownership = sorted(
            label for label in labels if label.casefold().startswith("runner-tools-")
        )
        if ownership:
            raise ProfileError(
                f"platforms.{platform_name}.runner.labels uses the reserved toolkit "
                f"namespace: {', '.join(ownership)}"
            )


def _validate_containerfile(project_root: Path, document: dict[str, Any]) -> None:
    linux = cast(dict[str, Any] | None, document["platforms"].get("linux"))
    if linux is None:
        return
    image = cast(str, linux["container"]["image"])
    if not _CANONICAL_IMAGE.fullmatch(image):
        raise ProfileError(
            "Linux image must be a canonical fully qualified reference with an "
            "explicit tag."
        )
    if not cast(bool, linux["enabled"]):
        return
    configured = cast(str, linux["container"]["containerfile"])
    relative = PurePosixPath(configured.replace("\\", "/"))
    if relative.is_absolute() or ".." in relative.parts:
        raise ProfileError(
            "Linux containerfile must be a relative path within the consumer repository."
        )
    candidate = project_root / Path(*relative.parts)
    current = project_root
    for part in relative.parts:
        current /= part
        if current.is_symlink():
            raise ProfileError(
                "Linux containerfile must be a regular file reached without "
                "symbolic links."
            )
    resolved_candidate = candidate.resolve(strict=False)
    try:
        resolved_candidate.relative_to(project_root.resolve())
    except ValueError as error:
        raise ProfileError(
            "Linux containerfile must resolve within the consumer repository."
        ) from error
    if not candidate.is_file():
        raise ProfileError(f"Linux containerfile does not exist: '{candidate}'.")


def _validate_windows_storage(document: dict[str, Any]) -> None:
    windows = cast(dict[str, Any] | None, document["platforms"].get("windows"))
    if windows is None:
        return
    architecture = cast(str, windows["runner"]["architecture"])
    if architecture != "x64":
        raise ProfileError("The Windows bare-metal v1 provider supports only x64.")
    settings = cast(dict[str, str], windows["bare_metal"])
    invalid_characters = set('<>:"/\\|?*')
    reserved_devices = {
        "con",
        "prn",
        "aux",
        "nul",
        *(f"com{number}" for number in range(1, 10)),
        *(f"lpt{number}" for number in range(1, 10)),
        *(f"com{number}" for number in "¹²³"),
        *(f"lpt{number}" for number in "¹²³"),
    }

    def validate_segment(segment: str, field: str) -> None:
        if (
            not segment
            or segment in {".", ".."}
            or segment.endswith((".", " "))
            or len(segment) > 255
            or any(character in invalid_characters or ord(character) < 32 for character in segment)
            or segment.split(".", 1)[0].casefold() in reserved_devices
        ):
            raise ProfileError(
                f"Windows {field} contains an invalid or aliased path segment: "
                f"'{segment}'."
            )

    for field in ("runner_root", "tool_cache"):
        value = settings[field]
        if not re.fullmatch(r"[A-Za-z]:\\[^/:]+(?:\\[^/:]+)*", value):
            raise ProfileError(
                f"Windows {field} must be a canonical absolute local-drive path."
            )
        for segment in value[3:].split("\\"):
            validate_segment(segment, field)
    validate_segment(settings["work_directory"], "work_directory")
    root = PureWindowsPath(settings["runner_root"])
    work = root / settings["work_directory"]
    cache = PureWindowsPath(settings["tool_cache"])
    if len(root.parts) < 3:
        raise ProfileError(
            "Windows runner_root must be nested beneath a dedicated administrative parent."
        )
    root_key = tuple(part.casefold() for part in root.parts)
    work_key = tuple(part.casefold() for part in work.parts)
    cache_key = tuple(part.casefold() for part in cache.parts)
    if cache_key[: len(root_key)] != root_key or cache_key == root_key:
        raise ProfileError("Windows tool_cache must be a child of runner_root.")
    if work_key[: len(cache_key)] == cache_key or cache_key[: len(work_key)] == work_key:
        raise ProfileError("Windows work and tool-cache trees must be separate and non-nested.")
    reserved_scopes = {"bin", "externals", "_diag"}
    for name, key in (("work_directory", work_key), ("tool_cache", cache_key)):
        relative = key[len(root_key) :]
        if relative and relative[0] in reserved_scopes:
            raise ProfileError(
                f"Windows {name} must not overlap reserved runner distribution "
                f"scope '{relative[0]}'."
            )


def _validate_macos_storage(document: dict[str, Any]) -> None:
    macos = cast(dict[str, Any] | None, document["platforms"].get("macos"))
    if macos is None:
        return
    settings = cast(dict[str, str], macos["bare_metal"])
    for field in ("runner_root", "tool_cache"):
        if any(segment in {".", ".."} for segment in settings[field].split("/")):
            raise ProfileError(
                f"macOS {field} must not contain '.' or '..' path segments."
            )
    root = PurePosixPath(settings["runner_root"])
    work = root / settings["work_directory"]
    cache = PurePosixPath(settings["tool_cache"])
    if not cache.is_relative_to(root) or cache == root:
        raise ProfileError("macOS tool_cache must be a child of runner_root.")
    if work.is_relative_to(cache) or cache.is_relative_to(work):
        raise ProfileError("macOS work and tool-cache trees must be separate and non-nested.")


def _validate_extensions(document: dict[str, Any]) -> None:
    """Reject ambiguous local-command declarations before command discovery."""

    names = cast(list[str], document["extensions"]["local_commands"]["enabled"])
    normalized = [name.casefold() for name in names]
    duplicates = sorted({name for name in normalized if normalized.count(name) > 1})
    if duplicates:
        raise ProfileError(
            "Local extension command names contain case-insensitive duplicates: "
            + ", ".join(duplicates)
        )
    if "runner" in normalized:
        raise ProfileError("Local extension command 'runner' collides with the shared command.")


def load_profile(path: Path | str = PROFILE_NAME) -> RunnerProfile:
    """Load a profile with strict YAML, schema, and semantic validation."""

    profile_path = Path(path).expanduser().resolve()
    if not profile_path.is_file():
        raise ProfileError(f"Runner profile does not exist: '{profile_path}'.")
    document = _load_yaml(profile_path)
    _validate_schema(document)
    project = cast(dict[str, Any], document["project"])
    project["repository"] = cast(str, project["repository"]).casefold()
    _validate_extensions(document)
    _validate_custom_labels(document)
    _validate_containerfile(profile_path.parent, document)
    _validate_windows_storage(document)
    _validate_macos_storage(document)
    canonical = json.dumps(document, sort_keys=True, separators=(",", ":"), ensure_ascii=True)
    return RunnerProfile(
        path=profile_path,
        project_root=profile_path.parent,
        data=document,
        canonical_sha256=hashlib.sha256(canonical.encode("utf-8")).hexdigest(),
    )
