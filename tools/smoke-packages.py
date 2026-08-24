#!/usr/bin/env python3
"""Install each built distribution in isolation and verify packaged runtime assets."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
import venv
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DIST = Path(os.environ.get("RUNNER_TOOLS_DIST", ROOT / "dist")).resolve()
RUNTIME_LOCK = ROOT / "requirements" / "runtime.txt"


def run(arguments: list[str], *, cwd: Path | None = None) -> None:
    environment = os.environ.copy()
    environment.pop("PYTHONPATH", None)
    subprocess.run(arguments, cwd=cwd, env=environment, check=True)


def environment_python(root: Path) -> Path:
    if os.name == "nt":
        return root / "Scripts" / "python.exe"
    return root / "bin" / "python"


def environment_cli(root: Path) -> Path:
    if os.name == "nt":
        return root / "Scripts" / "runner-tools.exe"
    return root / "bin" / "runner-tools"


def smoke(artifact: Path) -> None:
    with tempfile.TemporaryDirectory(prefix="runner-tools-package-smoke-") as temporary:
        environment_root = Path(temporary) / "venv"
        venv.EnvBuilder(with_pip=True, clear=True).create(environment_root)
        python = environment_python(environment_root)
        run(
            [
                str(python),
                "-m",
                "pip",
                "install",
                "--disable-pip-version-check",
                "--require-hashes",
                "--requirement",
                str(RUNTIME_LOCK),
            ]
        )
        run(
            [
                str(python),
                "-m",
                "pip",
                "install",
                "--disable-pip-version-check",
                "--no-build-isolation",
                "--no-deps",
                str(artifact),
            ]
        )
        probe = """
import json
from importlib import resources

root = resources.files("runner_tools")
json.loads(root.joinpath("schemas", "runner-tools.schema.json").read_text(encoding="utf-8"))
for relative in (
    ("providers", "linux", "assets", "Containerfile"),
    ("providers", "linux", "assets", "context.containerignore"),
    ("providers", "linux", "assets", "entrypoint.sh"),
    ("providers", "linux", "assets", "runtime.Containerfile"),
    ("providers", "linux", "assets", "artifacts", "runner-entrypoints.json"),
    ("providers", "windows", "assets", "runner.ps1"),
    ("providers", "windows", "assets", "artifacts", "runner-artifact.json"),
):
    asset = root.joinpath(*relative)
    assert asset.is_file(), relative
    assert asset.read_bytes(), relative
print("packaged schema and provider assets: OK")
"""
        run([str(python), "-I", "-c", probe], cwd=Path(temporary))
        run([str(environment_cli(environment_root)), "--help"], cwd=Path(temporary))
        run([str(environment_cli(environment_root)), "runner", "--help"], cwd=Path(temporary))

        consumer = Path(temporary) / "consumer"
        (consumer / "tools").mkdir(parents=True)
        shutil.copy2(ROOT / "examples" / "runner-tools.yaml", consumer / "runner-tools.yaml")
        shutil.copy2(
            ROOT / "examples" / "consumer" / "tools" / "projectctl.py",
            consumer / "tools" / "projectctl.py",
        )
        shutil.copytree(
            ROOT / "examples" / "consumer" / "tools" / "commands",
            consumer / "tools" / "commands",
        )
        shutil.copytree(ROOT / "examples" / ".runner", consumer / ".runner")
        run(
            [str(python), "-I", str(consumer / "tools" / "projectctl.py"), "hello"],
            cwd=Path(temporary),
        )
        run(
            [
                str(python),
                "-I",
                str(consumer / "tools" / "projectctl.py"),
                "runner",
                "--profile",
                str(consumer / "runner-tools.yaml"),
                "validate",
            ],
            cwd=Path(temporary),
        )


def main() -> int:
    artifacts = sorted([*DIST.glob("*.whl"), *DIST.glob("*.tar.gz")])
    if len(artifacts) != 2 or len(list(DIST.glob("*.whl"))) != 1:
        raise SystemExit("dist must contain exactly one wheel and one source archive")
    for artifact in artifacts:
        smoke(artifact)
    return 0


if __name__ == "__main__":
    sys.exit(main())
