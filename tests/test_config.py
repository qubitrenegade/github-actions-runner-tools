from __future__ import annotations

import copy
from pathlib import Path
from typing import Any

import pytest
from ruamel.yaml import YAML

from runner_tools.config import ProfileError, load_profile

ROOT = Path(__file__).resolve().parents[1]
EXAMPLE = ROOT / "examples" / "runner-tools.yaml"


def _example_document() -> dict[str, Any]:
    yaml = YAML(typ="safe", pure=True)
    with EXAMPLE.open("r", encoding="utf-8") as stream:
        document = yaml.load(stream)
    assert isinstance(document, dict)
    return document


def _write_yaml(
    path: Path,
    document: dict[str, Any],
    *,
    create_containerfile: bool = True,
) -> None:
    configured = document["platforms"]["linux"]["container"]["containerfile"]
    if (
        create_containerfile
        and isinstance(configured, str)
        and ".." not in Path(configured).parts
    ):
        containerfile = path.parent / configured
        containerfile.parent.mkdir(parents=True, exist_ok=True)
        containerfile.write_text("FROM scratch\n", encoding="utf-8")
    yaml = YAML()
    yaml.version = (1, 2)
    with path.open("w", encoding="utf-8") as stream:
        yaml.dump(document, stream)


def test_example_profile_is_valid_and_stable() -> None:
    first = load_profile(EXAMPLE)
    second = load_profile(EXAMPLE)
    assert first.repository == "qubitrenegade/example"
    assert first.instance == "example"
    assert first.host_id == "build-host"
    assert first.local_command_names == ("hello",)
    assert first.local_commands_directory == (ROOT / "examples" / "tools" / "commands")
    assert len(first.canonical_sha256) == 64
    assert first.canonical_sha256 == second.canonical_sha256


def test_duplicate_keys_are_rejected(tmp_path: Path) -> None:
    profile = tmp_path / "runner-tools.yaml"
    profile.write_text(
        "schema_version: 1\nschema_version: 1\nproject: {}\nplatforms: {}\n",
        encoding="utf-8",
    )
    with pytest.raises(ProfileError, match="duplicate key"):
        load_profile(profile)


def test_yaml_11_boolean_alias_is_not_silently_accepted(tmp_path: Path) -> None:
    profile = tmp_path / "runner-tools.yaml"
    text = EXAMPLE.read_text(encoding="utf-8").replace("enabled: true", "enabled: yes", 1)
    profile.write_text(text, encoding="utf-8")
    with pytest.raises(ProfileError, match="is not of type 'boolean'"):
        load_profile(profile)


def test_unknown_fields_are_rejected(tmp_path: Path) -> None:
    document = _example_document()
    project = document["project"]
    assert isinstance(project, dict)
    project["surprise"] = True
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document, create_containerfile=False)
    with pytest.raises(ProfileError, match="Additional properties are not allowed"):
        load_profile(profile)


def test_stable_host_id_is_required(tmp_path: Path) -> None:
    document = _example_document()
    del document["project"]["host_id"]
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document, create_containerfile=False)
    with pytest.raises(ProfileError, match="host_id.*required"):
        load_profile(profile)


def test_extension_declaration_is_required(tmp_path: Path) -> None:
    document = _example_document()
    del document["extensions"]
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document, create_containerfile=False)
    with pytest.raises(ProfileError, match="extensions.*required"):
        load_profile(profile)


def test_local_extension_cannot_shadow_shared_runner_command(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["extensions"]["local_commands"]["enabled"] = ["runner"]
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)
    with pytest.raises(ProfileError, match="collides with the shared command"):
        load_profile(profile)


def test_reserved_github_labels_are_rejected(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["linux"]["runner"]["labels"] = ["example", "Linux"]
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document, create_containerfile=False)
    with pytest.raises(ProfileError, match="GitHub-reserved labels: Linux"):
        load_profile(profile)


def test_case_insensitive_duplicate_github_labels_are_rejected(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["linux"]["runner"]["labels"] = ["build", "BUILD"]
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)
    with pytest.raises(ProfileError, match="case-insensitive duplicates: build"):
        load_profile(profile)


def test_toolkit_ownership_label_namespace_is_rejected(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["linux"]["runner"]["labels"] = ["runner-tools-forged"]
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)
    with pytest.raises(ProfileError, match="reserved toolkit namespace"):
        load_profile(profile)


def test_containerfile_cannot_escape_consumer_repository(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["linux"]["container"]["containerfile"] = "../Containerfile"
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)
    with pytest.raises(ProfileError, match="relative path within"):
        load_profile(profile)


def test_containerfile_must_exist(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["linux"]["container"]["containerfile"] = "missing"
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document, create_containerfile=False)
    with pytest.raises(ProfileError, match="containerfile does not exist"):
        load_profile(profile)


@pytest.mark.parametrize("symlinked_parent", [False, True])
def test_containerfile_must_not_use_symbolic_links(
    tmp_path: Path,
    symlinked_parent: bool,
) -> None:
    document = copy.deepcopy(_example_document())
    profile = tmp_path / "runner-tools.yaml"
    if symlinked_parent:
        document["platforms"]["linux"]["container"]["containerfile"] = (
            "linked/Containerfile"
        )
        target = tmp_path / "actual"
        target.mkdir()
        (target / "Containerfile").write_text("FROM scratch\n", encoding="utf-8")
        link = tmp_path / "linked"
        link.symlink_to(target, target_is_directory=True)
    else:
        document["platforms"]["linux"]["container"]["containerfile"] = "Containerfile"
        target = tmp_path / "actual.Containerfile"
        target.write_text("FROM scratch\n", encoding="utf-8")
        link = tmp_path / "Containerfile"
        link.symlink_to(target)
    _write_yaml(profile, document, create_containerfile=False)

    with pytest.raises(ProfileError, match="without symbolic links"):
        load_profile(profile)


def test_disabled_linux_provider_can_load_without_build_input(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["linux"]["enabled"] = False
    document["platforms"]["linux"]["container"]["containerfile"] = "removed"
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document, create_containerfile=False)

    loaded = load_profile(profile)

    assert loaded.data["platforms"]["linux"]["enabled"] is False


@pytest.mark.parametrize(
    "image",
    [
        "example",
        "localhost/example",
        "Example.COM/team/image:dev",
        "ghcr.io/example/runner@sha256:" + "a" * 64,
    ],
)
def test_linux_image_requires_one_canonical_explicit_reference(
    tmp_path: Path,
    image: str,
) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["linux"]["container"]["image"] = image
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)

    with pytest.raises(ProfileError, match="does not match"):
        load_profile(profile)


def test_repository_slug_is_canonicalized_case_insensitively(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["project"]["repository"] = "QubitRenegade/Example"
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)

    assert load_profile(profile).repository == "qubitrenegade/example"


@pytest.mark.parametrize("repository", ["./repository", "../repository", "owner/.", "owner/.."])
def test_repository_slug_rejects_dot_only_segments(
    tmp_path: Path,
    repository: str,
) -> None:
    document = copy.deepcopy(_example_document())
    document["project"]["repository"] = repository
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)

    with pytest.raises(ProfileError, match="schema validation failed"):
        load_profile(profile)


@pytest.mark.parametrize("field", ["container_prefix", "volume_prefix"])
@pytest.mark.parametrize("prefix", ["-runner", ".runner", "_runner"])
def test_linux_resource_prefix_must_begin_with_alphanumeric(
    tmp_path: Path,
    field: str,
    prefix: str,
) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["linux"]["container"][field] = prefix
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)

    with pytest.raises(ProfileError, match="schema validation failed"):
        load_profile(profile)


def test_runner_capabilities_cannot_be_empty(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["windows"]["runner"]["capabilities"] = []
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)

    with pytest.raises(ProfileError, match="should be non-empty"):
        load_profile(profile)


def test_windows_cache_cannot_overlap_work_tree(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["windows"]["bare_metal"]["tool_cache"] = (
        "C:\\actions-runners\\example\\_work\\cache"
    )
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)
    with pytest.raises(ProfileError, match="separate and non-nested"):
        load_profile(profile)


def test_windows_runner_root_requires_a_dedicated_parent(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["windows"]["bare_metal"]["runner_root"] = "C:\\runner"
    document["platforms"]["windows"]["bare_metal"]["tool_cache"] = "C:\\runner\\_tool"
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)

    with pytest.raises(ProfileError, match="dedicated administrative parent"):
        load_profile(profile)


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("runner_root", "C:\\actions-runners\\example."),
        ("runner_root", "C:\\actions-runners\\bad name "),
        ("runner_root", "C:\\actions-runners\\bad*name"),
        ("runner_root", "C:\\actions-runners\\bad:name"),
        ("runner_root", "C:\\actions-runners\\bad/name"),
        ("runner_root", "C:\\actions-runners\\bad\x01name"),
        ("runner_root", "C:\\actions-runners\\CON"),
        ("runner_root", "C:\\actions-runners\\con.txt"),
        ("runner_root", "C:\\actions-runners\\COM¹"),
        ("runner_root", "C:\\actions-runners\\com².txt"),
        ("runner_root", "C:\\actions-runners\\COM³"),
        ("runner_root", "C:\\actions-runners\\LPT¹"),
        ("runner_root", "C:\\actions-runners\\lpt².cache"),
        ("runner_root", "C:\\actions-runners\\LPT³"),
        ("runner_root", "C:\\actions-runners\\double\\\\segment"),
        ("work_directory", "NUL"),
        ("work_directory", "work."),
        ("tool_cache", "C:\\actions-runners\\example\\LPT9.cache"),
    ],
)
def test_windows_storage_rejects_invalid_or_aliased_segments(
    tmp_path: Path,
    field: str,
    value: str,
) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["windows"]["bare_metal"][field] = value
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)

    with pytest.raises(ProfileError, match="schema validation failed|invalid or aliased"):
        load_profile(profile)


@pytest.mark.parametrize(
    ("platform", "field", "value"),
    [
        ("windows", "runner_root", "C:\\actions-runners\\example\\.."),
        (
            "windows",
            "tool_cache",
            "C:\\actions-runners\\example\\..\\..\\outside",
        ),
        ("macos", "runner_root", "/Users/runner/actions-runners/example/.."),
        (
            "macos",
            "tool_cache",
            "/Users/runner/actions-runners/example/../../outside",
        ),
    ],
)
def test_bare_metal_storage_rejects_dot_segments(
    tmp_path: Path,
    platform: str,
    field: str,
    value: str,
) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"][platform]["bare_metal"][field] = value
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)

    with pytest.raises(
        ProfileError,
        match="must not contain.*path segments|invalid or aliased path segment",
    ):
        load_profile(profile)


@pytest.mark.parametrize("platform", ["windows", "macos"])
@pytest.mark.parametrize("work_directory", [".", ".."])
def test_bare_metal_work_directory_rejects_dot_segments(
    tmp_path: Path,
    platform: str,
    work_directory: str,
) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"][platform]["bare_metal"]["work_directory"] = work_directory
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)

    with pytest.raises(ProfileError, match="schema validation failed"):
        load_profile(profile)


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("work_directory", "bin"),
        ("tool_cache", "C:\\actions-runners\\example\\externals\\cache"),
        ("tool_cache", "C:\\actions-runners\\example\\_diag\\cache"),
    ],
)
def test_windows_writable_trees_reject_distribution_scopes(
    tmp_path: Path,
    field: str,
    value: str,
) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["windows"]["bare_metal"][field] = value
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)
    with pytest.raises(ProfileError, match="reserved runner distribution scope"):
        load_profile(profile)


def test_macos_cache_cannot_overlap_work_tree(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["macos"]["bare_metal"]["tool_cache"] = (
        "/Users/runner/actions-runners/example/_work/cache"
    )
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)
    with pytest.raises(ProfileError, match="macOS work and tool-cache trees"):
        load_profile(profile)


def test_repository_scoped_runners_reject_non_default_groups(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["linux"]["runner"]["group"] = "privileged"
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)
    with pytest.raises(ProfileError, match="'Default' was expected"):
        load_profile(profile)


def test_windows_v1_rejects_unsupported_arm64_artifact(tmp_path: Path) -> None:
    document = copy.deepcopy(_example_document())
    document["platforms"]["windows"]["runner"]["architecture"] = "arm64"
    profile = tmp_path / "runner-tools.yaml"
    _write_yaml(profile, document)
    with pytest.raises(ProfileError, match="supports only x64"):
        load_profile(profile)
