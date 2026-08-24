#!/usr/bin/env python3
"""Cross-platform contract tests for the Windows runner bootstrap plan."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from typing import cast

ROOT = Path(__file__).resolve().parents[4]
SCRIPT = ROOT / "platforms" / "windows" / "bare-metal" / "runner.ps1"
LIFECYCLE_TESTS = Path(__file__).with_name("lifecycle.ps1")
SERVICE_SID_FIRST_START_TEST = Path(__file__).with_name("service_sid_first_start.ps1")
PWSH = shutil.which("pwsh")


class WindowsRunnerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if PWSH is None:
            raise unittest.SkipTest(
                "pwsh is required to test the Windows bare-metal provider"
            )

    def setUp(self) -> None:
        self.temp_dir = tempfile.TemporaryDirectory()
        self.root = Path(self.temp_dir.name).resolve()

    def tearDown(self) -> None:
        self.temp_dir.cleanup()

    def test_every_github_api_call_is_bound_to_github_dot_com(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertEqual(4, source.count("& $gh api --hostname github.com"))
        self.assertNotIn("& gh api", source)

    def test_elevated_applications_are_bound_to_protected_paths(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("function Assert-TrustedApplicationPath", source)
        self.assertIn("Get-Command $name -CommandType Application", source)
        self.assertIn("RUNNER_TOOLS_TRUSTED_PWSH", source)
        self.assertIn("[Environment]::ProcessPath", source)
        self.assertIn("FileSystemRights]::Write", source)
        self.assertIn("FileSystemRights]::DeleteSubdirectoriesAndFiles", source)
        first_existing = source.split("function Get-FirstExistingFile {", 1)[1].split(
            "function Get-RunnerEntryPointEvidence {", 1
        )[0]
        self.assertIn("Assert-TrustedApplicationPath", first_existing)
        application_evidence = source.split("function Get-ApplicationEvidence {", 1)[1].split(
            "function Get-PythonEvidence {", 1
        )[0]
        self.assertIn("$trustedPath = Assert-TrustedApplicationPath", application_evidence)

    def test_runner_distribution_is_bound_to_a_protected_parent_namespace(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("function Assert-RunnerAdministrativeAncestor", source)
        self.assertIn("function Assert-RunnerAdministrativeParentAcl", source)
        self.assertIn("function Assert-RunnerAdministrativeParentProtection", source)
        self.assertIn("function Initialize-RunnerAdministrativeParent", source)
        ownership = source.split("function Assert-RunnerOwnershipProtection {", 1)[1].split(
            "function New-RunnerDistributionManifest {", 1
        )[0]
        self.assertIn("Assert-RunnerAdministrativeParentProtection", ownership)
        install = source.split("function Install-RunnerDistribution {", 1)[1].split(
            "function Start-ExactRunnerService {", 1
        )[0]
        self.assertLess(
            install.index("Initialize-RunnerAdministrativeParent"),
            install.index("$workingRoot = Join-Path $parent"),
        )
        parent_protection = source.split(
            "function Assert-RunnerAdministrativeParentProtection {", 1
        )[1].split("function Initialize-RunnerAdministrativeParent {", 1)[0]
        self.assertIn("Assert-RunnerAdministrativeParentAcl -Path $parent", parent_protection)
        self.assertIn("nested beneath another runner ownership marker", parent_protection)

    def git_repo(self, origin: str | None) -> Path:
        repo = self.root / "checkout"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        if origin is not None:
            subprocess.run(
                ["git", "-C", str(repo), "remote", "add", "origin", origin],
                check=True,
            )
        return repo

    def run_script(
        self, *args: str, expected_code: int = 0
    ) -> subprocess.CompletedProcess[str]:
        command = [
            str(PWSH),
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-File",
            str(SCRIPT),
            *args,
        ]
        environment = os.environ.copy()
        if os.name == "nt":
            environment["RUNNER_TOOLS_TRUSTED_PWSH"] = str(
                Path(cast(str, PWSH)).resolve()
            )
        result = subprocess.run(
            command,
            text=True,
            capture_output=True,
            env=environment,
        )
        self.assertEqual(
            expected_code,
            result.returncode,
            msg=f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )
        return result

    def plan(self, repo: Path, *args: str) -> dict[str, object]:
        result = self.run_script(
            "Plan",
            "-RepositoryRoot",
            str(repo),
            "-ComputerName",
            "BUILD HOST",
            *args,
        )
        document = json.loads(result.stdout)
        self.assertIsInstance(document, dict)
        return cast(dict[str, object], document)

    def test_detects_ssh_origin_and_isolates_every_path(self) -> None:
        repo = self.git_repo("git@github.com:qubitrenegade/factory-game.git")
        plan = self.plan(repo)
        self.assertEqual("qubitrenegade/factory-game", plan["repository"])
        self.assertEqual("origin", plan["repository_source"])
        self.assertEqual("build-host-factory-game-win", plan["runner_name"])
        self.assertEqual(
            "actions.runner.qubitrenegade-factory-game.build-host-factory-game-win",
            plan["service_name"],
        )
        self.assertEqual(
            "S-1-5-80-2883437819-2096008205-3304746036-3801799111-1112354536",
            plan["service_sid"],
        )
        labels = cast(list[str], plan["labels"])
        self.assertEqual(
            ["self-hosted", "Windows", "X64", "factory-game"], labels[:4]
        )
        self.assertRegex(labels[4], r"^runner-tools-[0-9a-f]{16}$")
        self.assertEqual(labels[4], plan["ownership_label"])
        self.assertEqual(r"C:\actions-runners\factory-game", plan["runner_root"])
        self.assertEqual(
            r"C:\actions-runners\factory-game\_work", plan["work_root"]
        )
        self.assertEqual(
            r"C:\actions-runners\factory-game\_tool", plan["tool_cache"]
        )

    def test_detects_https_origin(self) -> None:
        repo = self.git_repo("https://github.com/qubitrenegade/factory-game.git")
        self.assertEqual("qubitrenegade/factory-game", self.plan(repo)["repository"])

    def test_whatif_lifecycle_actions_return_exactly_one_json_document(self) -> None:
        repo = self.git_repo(None)
        for action in ("Install", "Restart", "Remove"):
            with self.subTest(action=action):
                result = self.run_script(
                    action,
                    "-RepositoryRoot",
                    str(repo),
                    "-Owner",
                    "qubitrenegade",
                    "-Repository",
                    "factory-game",
                    "-RunnerName",
                    "build-host-factory-game-win",
                    "-WhatIf",
                )
                self.assertNotIn("What if:", result.stdout)
                document = json.loads(result.stdout)
                self.assertFalse(document["changed"])
                self.assertEqual(action, document["action"])

    def test_automatic_detection_rejects_multiple_origin_urls(self) -> None:
        repo = self.git_repo("git@github.com:qubitrenegade/factory-game.git")
        subprocess.run(
            [
                "git",
                "-C",
                str(repo),
                "remote",
                "set-url",
                "--add",
                "origin",
                "https://github.com/qubitrenegade/another-game.git",
            ],
            check=True,
        )
        result = self.run_script(
            "Plan", "-RepositoryRoot", str(repo), expected_code=1
        )
        self.assertIn("Cannot resolve a GitHub repository", result.stderr)
        explicit = self.plan(
            repo,
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
        )
        self.assertEqual("explicit", explicit["repository_source"])

    def test_explicit_repository_works_without_origin(self) -> None:
        repo = self.git_repo(None)
        plan = self.plan(
            repo,
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
        )
        self.assertEqual("explicit", plan["repository_source"])

    def test_partial_explicit_repository_rejects(self) -> None:
        repo = self.git_repo(None)
        result = self.run_script(
            "Plan",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            expected_code=1,
        )
        self.assertIn("must be supplied together", result.stderr)

    def test_explicit_repository_must_match_origin(self) -> None:
        repo = self.git_repo("git@github.com:qubitrenegade/factory-game.git")
        result = self.run_script(
            "Plan",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "wrong-repo",
            expected_code=1,
        )
        self.assertIn("does not match origin", result.stderr)

    def test_tool_cache_must_remain_under_project_runner_root(self) -> None:
        repo = self.git_repo(None)
        result = self.run_script(
            "Plan",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-RunnerRoot",
            r"C:\actions-runners\factory-game",
            "-ToolCacheDirectory",
            r"C:\actions-runners\qbrd-orbit-widener\_tool",
            expected_code=1,
        )
        self.assertIn("must be a child of RunnerRoot", result.stderr)

    def test_runner_root_must_have_a_dedicated_parent(self) -> None:
        repo = self.git_repo(None)
        result = self.run_script(
            "Plan",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-RunnerRoot",
            r"C:\runner",
            "-ToolCacheDirectory",
            r"C:\runner\_tool",
            expected_code=1,
        )
        self.assertIn("dedicated administrative parent", result.stderr)

    def test_invalid_windows_path_segments_reject_during_read_only_planning(self) -> None:
        repo = self.git_repo(None)
        cases = (
            ("-RunnerRoot", "C:\\actions-runners\\factory-game."),
            ("-RunnerRoot", "C:\\actions-runners\\CON"),
            ("-RunnerRoot", "C:\\actions-runners\\COM¹"),
            ("-RunnerRoot", "C:\\actions-runners\\com².txt"),
            ("-RunnerRoot", "C:\\actions-runners\\COM³"),
            ("-RunnerRoot", "C:\\actions-runners\\LPT¹"),
            ("-RunnerRoot", "C:\\actions-runners\\lpt².cache"),
            ("-RunnerRoot", "C:\\actions-runners\\LPT³"),
            ("-RunnerRoot", "C:\\actions-runners\\bad*name"),
            ("-RunnerRoot", "C:\\actions-runners\\bad\x01name"),
            ("-RunnerRoot", "C:\\actions-runners\\double\\\\segment"),
            ("-WorkDirectory", "NUL"),
            ("-WorkDirectory", "work."),
            (
                "-ToolCacheDirectory",
                "C:\\actions-runners\\factory-game\\LPT1.cache",
            ),
        )
        for option, value in cases:
            arguments = [
                "Plan",
                "-RepositoryRoot",
                str(repo),
                "-Owner",
                "qubitrenegade",
                "-Repository",
                "factory-game",
                "-RunnerRoot",
                r"C:\actions-runners\factory-game",
                option,
                value,
            ]
            if option == "-RunnerRoot":
                arguments = arguments[:-4] + [option, value]
            with self.subTest(option=option, value=value):
                result = self.run_script(*arguments, expected_code=1)
                self.assertIn("invalid or aliased path segment", result.stderr)

    def test_work_and_tool_cache_must_be_disjoint(self) -> None:
        repo = self.git_repo(None)
        common = (
            "Plan",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-RunnerRoot",
            r"C:\actions-runners\factory-game",
        )
        for extra in (
            ("-WorkDirectory", "_tool"),
            (
                "-WorkDirectory",
                "_work",
                "-ToolCacheDirectory",
                r"C:\actions-runners\factory-game\_work\cache",
            ),
        ):
            with self.subTest(arguments=extra):
                result = self.run_script(*common, *extra, expected_code=1)
                self.assertIn("must be separate, non-nested trees", result.stderr)

    def test_writable_paths_reject_reserved_distribution_scopes(self) -> None:
        repo = self.git_repo(None)
        common = (
            "Plan",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-RunnerRoot",
            r"C:\actions-runners\factory-game",
        )
        for extra in (
            ("-WorkDirectory", "bin"),
            (
                "-ToolCacheDirectory",
                r"C:\actions-runners\factory-game\externals\cache",
            ),
        ):
            with self.subTest(arguments=extra):
                result = self.run_script(*common, *extra, expected_code=1)
                self.assertIn("reserved distribution scope", result.stderr)

    def test_invalid_runner_name_rejects(self) -> None:
        repo = self.git_repo(None)
        result = self.run_script(
            "Plan",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-RunnerName",
            "factory game runner",
            expected_code=1,
        )
        self.assertIn("RunnerName must contain", result.stderr)

    def test_derived_runner_name_is_bounded_without_windows_service_truncation(self) -> None:
        repo = self.git_repo(None)
        result = self.run_script(
            "Plan",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-ComputerName",
            "host" * 40,
        )
        plan = json.loads(result.stdout)
        self.assertLessEqual(len(plan["runner_name"]), 64)
        self.assertRegex(plan["runner_name"], r"^[a-z0-9_.-]+$")

    def test_non_github_origin_rejects(self) -> None:
        repo = self.git_repo("https://example.com/owner/repository.git")
        result = self.run_script(
            "Plan", "-RepositoryRoot", str(repo), expected_code=1
        )
        self.assertIn("not an unambiguous github.com", result.stderr)

    def test_current_runner_job_mode_is_doctor_only(self) -> None:
        repo = self.git_repo(None)
        result = self.run_script(
            "Plan",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-CurrentRunnerJob",
            expected_code=1,
        )
        self.assertIn("valid only with the Doctor action", result.stderr)

    def write_identity(
        self,
        runner_root: Path,
        *,
        github_url: str = "https://github.com/qubitrenegade/factory-game",
    ) -> None:
        runner_root.mkdir()
        (runner_root / ".runner-tools-bootstrap.json").write_text(
            json.dumps(
                {
                    "schema_version": 5,
                    "repository": "qubitrenegade/factory-game",
                    "runner_name": "build-host-factory-game-win",
                    "service_account_sid": "S-1-5-20",
                    "service_identity_sid": (
                        "S-1-5-80-2883437819-2096008205-3304746036-"
                        "3801799111-1112354536"
                    ),
                    "runner_artifact": json.loads(
                        (ROOT / "platforms" / "windows" / "bare-metal" / "artifacts" /
                         "runner-artifact.json").read_text(encoding="utf-8")
                    ),
                    "distribution_files": [
                        {
                            "path": "bin/Runner.Listener.exe",
                            "size_bytes": 1,
                            "sha256": "0" * 64,
                        }
                    ],
                }
            ),
            encoding="utf-8",
        )
        (runner_root / ".runner").write_text(
            json.dumps(
                {
                    "AgentId": 101,
                    "AgentName": "build-host-factory-game-win",
                    "DisableUpdate": True,
                    "GitHubUrl": github_url,
                    "WorkFolder": "_work",
                }
            ),
            encoding="utf-8",
        )
        (runner_root / ".service").write_text(
            "actions.runner.qubitrenegade-factory-game.build-host-factory-game-win\n",
            encoding="utf-8",
        )

    def test_inspect_targets_exact_repository_service(self) -> None:
        repo = self.git_repo(None)
        runner_root = self.root / "runner"
        self.write_identity(runner_root)
        result = self.run_script(
            "Inspect",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-RunnerName",
            "build-host-factory-game-win",
            "-RunnerRoot",
            str(runner_root),
        )
        identity = json.loads(result.stdout)
        self.assertEqual("qubitrenegade/factory-game", identity["repository"])
        self.assertEqual(
            "actions.runner.qubitrenegade-factory-game.build-host-factory-game-win",
            identity["service_name"],
        )

    def test_inspect_rejects_another_repository(self) -> None:
        repo = self.git_repo(None)
        runner_root = self.root / "runner"
        self.write_identity(
            runner_root,
            github_url="https://github.com/qubitrenegade/qbrd-orbit-widener",
        )
        result = self.run_script(
            "Inspect",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-RunnerName",
            "build-host-factory-game-win",
            "-RunnerRoot",
            str(runner_root),
            expected_code=1,
        )
        self.assertIn("qbrd-orbit-widener", result.stderr)
        self.assertIn("qubitrenegade/factory-game", result.stderr)

    def test_inspect_rejects_another_service_marker(self) -> None:
        repo = self.git_repo(None)
        runner_root = self.root / "runner"
        self.write_identity(runner_root)
        (runner_root / ".service").write_text(
            "actions.runner.qubitrenegade-qbrd-orbit-widener.orbit-win\n",
            encoding="utf-8",
        )
        result = self.run_script(
            "Inspect",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-RunnerName",
            "build-host-factory-game-win",
            "-RunnerRoot",
            str(runner_root),
            expected_code=1,
        )
        self.assertIn("qbrd-orbit-widener", result.stderr)
        self.assertIn("build-host-factory-game-win", result.stderr)

    def test_inspect_rejects_different_runner_in_same_repository(self) -> None:
        repo = self.git_repo(None)
        runner_root = self.root / "runner"
        self.write_identity(runner_root)
        (runner_root / ".service").write_text(
            "actions.runner.qubitrenegade-factory-game.some-other-runner\n",
            encoding="utf-8",
        )
        result = self.run_script(
            "Inspect",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-RunnerName",
            "build-host-factory-game-win",
            "-RunnerRoot",
            str(runner_root),
            expected_code=1,
        )
        self.assertIn("some-other-runner", result.stderr)
        self.assertIn("build-host-factory-game-win", result.stderr)

    @unittest.skipIf(os.name == "nt", "non-Windows rejection is Linux-only")
    def test_install_rejects_before_mutating_on_non_windows(self) -> None:
        repo = self.git_repo(None)
        runner_root = self.root / "must-not-exist"
        result = self.run_script(
            "Install",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-RunnerName",
            "build-host-factory-game-win",
            "-RunnerRoot",
            str(runner_root),
            expected_code=1,
        )
        self.assertIn("requires Windows", result.stderr)
        self.assertFalse(runner_root.exists())

    @unittest.skipIf(os.name == "nt", "non-Windows rejection is Linux-only")
    def test_restart_rejects_before_service_lookup_on_non_windows(self) -> None:
        repo = self.git_repo(None)
        runner_root = self.root / "runner"
        self.write_identity(runner_root)
        result = self.run_script(
            "Restart",
            "-RepositoryRoot",
            str(repo),
            "-Owner",
            "qubitrenegade",
            "-Repository",
            "factory-game",
            "-RunnerName",
            "build-host-factory-game-win",
            "-RunnerRoot",
            str(runner_root),
            expected_code=1,
        )
        self.assertIn("requires Windows", result.stderr)

    def test_cli_surface_has_no_long_lived_secret_parameter(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("GitHubPat", source)
        self.assertNotIn("[string]$RunnerToken", source)
        self.assertNotIn("gh auth token", source)

    def test_install_does_not_replace_an_existing_runner_registration(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertNotIn("--replace", source)

    def test_status_and_remove_define_an_idempotent_unconfigured_result(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertGreaterEqual(source.count('service_status = "NotConfigured"'), 2)
        self.assertGreaterEqual(source.count("changed = $false"), 4)
        status = source.split("function Get-RunnerStatus {", 1)[1].split(
            "function Restart-RunnerService {", 1
        )[0]
        self.assertIn("Assert-Administrator", status)

    def test_doctor_covers_the_windows_host_capability_contract(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        for capability_id in (
            "git",
            "powershell_7",
            "github_actions_runner",
            "visual_studio_2022_msvc_x64",
            "windows_sdk_x64",
            "cmake",
            "ninja",
            "python_3",
            "dotnet_sdk",
            "java_runtime",
            "node_package_manager",
            "rust_toolchain",
            "archive_inspector",
            "graphics_driver_inventory",
            "graphics_driver_current",
            "interactive_desktop_1920x1080",
            "steam_client",
            "steam_interactive_session",
            "steamworks_sdk_external",
        ):
            self.assertRegex(source, rf'(?:Id |id = )"{capability_id}"')

    def test_doctor_accepts_peazip_as_the_preferred_archive_inspector(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertIn('"PeaZip\\res\\bin\\7z\\7z.exe"', source)
        self.assertLess(
            source.index("PeaZip\\res\\bin\\7z\\7z.exe"),
            source.index("7-Zip\\7z.exe"),
        )
        self.assertIn(
            'Get-ApplicationEvidence -Path $inspector -Arguments @("i")', source
        )

    def test_install_owns_and_rolls_back_partial_configuration_attempts(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        install = source.split("function Install-Runner {", 1)[1].split(
            "function Get-RunnerStatus {", 1
        )[0]
        fresh_install = install[
            install.index("Assert-RunnerNameAvailable -Plan $Plan") :
        ]
        self.assertLess(
            fresh_install.index("Assert-RunnerNameAvailable -Plan $Plan"),
            fresh_install.index("Install-RunnerDistribution -Plan $Plan"),
        )
        self.assertLess(
            fresh_install.index("Assert-RunnerNameAvailable -Plan $Plan"),
            fresh_install.index("Set-RunnerEnvironmentFile"),
        )
        self.assertLess(
            fresh_install.index("Assert-RunnerNameAvailable -Plan $Plan"),
            fresh_install.index("Write-ConfigurationAttemptMarker"),
        )
        self.assertLess(
            fresh_install.index("Write-ConfigurationAttemptMarker"),
            fresh_install.index("Invoke-RunnerConfigurationInstall"),
        )
        configuration_boundary = source.split(
            "function Invoke-RunnerConfigurationInstall {", 1
        )[1].split("function Remove-ExactRunnerService {", 1)[0]
        self.assertIn('"ACTIONS_RUNNER_INPUT_TOKEN"', source)
        self.assertNotIn("--token $Token", configuration_boundary)
        self.assertIn('"--runnergroup", $Plan.runner_group', configuration_boundary)
        self.assertIn("Reset-PartialRunnerConfiguration -Plan $Plan", install)
        self.assertIn("RecoveryRequired", source)

        status = source.split("function Get-RunnerStatus {", 1)[1].split(
            "function Restart-RunnerService {", 1
        )[0]
        self.assertNotIn("Write-ConfigurationAttemptMarker", status)
        self.assertIn("Get-RunnerEnvironmentFileValue", status)
        self.assertIn("configured_tool_cache", status)
        self.assertIn("desired_environment_file", status)
        self.assertIn("Test-AppliedRunnerEnvironment", status)
        self.assertIn("desired_environment", status)

        distribution = source.split("function Publish-RunnerDistributionOverlay {", 1)[
            1
        ].split("function Start-ExactRunnerService {", 1)[0]
        self.assertIn("Write-JsonAtomically", distribution)
        self.assertLess(
            distribution.index("[IO.File]::Copy"),
            distribution.index("Write-JsonAtomically"),
        )

        remove = source.split("function Remove-RunnerRegistration {", 1)[1].split(
            "$plan = Resolve-RunnerPlan", 1
        )[0]
        self.assertIn("Write-ConfigurationAttemptMarker", remove)
        self.assertLess(
            remove.index("Remove-ExactRunnerService"),
            remove.index("Remove-RemoteRunnerByOwnedId"),
        )
        self.assertNotIn("Invoke-RunnerListenerWithToken", remove)
        self.assertNotIn("Get-EphemeralRunnerToken", remove)
        self.assertNotIn('Child "config.cmd"', install + remove)
        self.assertNotIn('Child "svc.cmd"', install + remove)

    def test_lifecycle_failure_transitions_execute_with_boundary_mocks(self) -> None:
        lifecycle_source = LIFECYCLE_TESTS.read_text(encoding="utf-8")
        self.assertIn("function Get-RunnerBinaryEvidence", lifecycle_source)
        result = subprocess.run(
            [
                str(PWSH),
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-File",
                str(LIFECYCLE_TESTS),
            ],
            text=True,
            capture_output=True,
        )
        self.assertEqual(
            0,
            result.returncode,
            msg=f"stdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )
        report = json.loads(result.stdout)
        self.assertEqual("passed", report["result"])
        self.assertGreaterEqual(report["assertions"], 94)
        self.assertEqual(
            [303, 353, 505, 606, 800, 850, 900, 1000, 1100, 1200, 1300],
            report["deleted_agent_ids"],
        )

    def test_doctor_attests_the_complete_protected_runner_distribution(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        identity = source.split("function Get-RunnerIdentity {", 1)[1].split(
            "function Assert-Windows {", 1
        )[0]
        self.assertIn("Get-RunnerBinaryEvidence `", identity)
        self.assertIn("-Plan $Plan `", identity)
        self.assertIn("-Artifact $bootstrapMarker.runner_artifact", identity)
        self.assertIn("Get-RunnerEntryPointEvidence -Plan $Plan", source)
        self.assertIn("Assert-RunnerDistributionIntegrity -Plan $Plan", source)
        self.assertIn("distribution_files", source)
        self.assertIn("Assert-RunnerPathProtection `\n            -Path $path", source)
        self.assertIn("entry.definition.sha256", source)
        entry_points = source.split("function Get-RunnerEntryPointEvidence {", 1)[
            1
        ].split("function Get-RunnerBinaryEvidence {", 1)[0]
        for role in ("listener", "worker", "service"):
            self.assertIn(f"definition = $Artifact.{role}", entry_points)
        self.assertNotIn(
            'Get-ApplicationEvidence -Path $listener -Arguments @("--version")',
            source,
        )
        self.assertIn('[IO.File]::Move($stagePath, $environmentPath, $true)', source)
        self.assertIn("-VerifyDistribution", source)
        self.assertIn("Assert-CurrentRunnerProcessLineage", source)
        self.assertIn("Win32_Process", source)
        self.assertIn("Win32_Service", source)
        for variable in (
            "GITHUB_ACTIONS",
            "GITHUB_REPOSITORY",
            "RUNNER_NAME",
            "RUNNER_OS",
            "RUNNER_ARCH",
        ):
            self.assertIn(variable, source)
        self.assertIn('"interactive_diagnostics_only"', source)
        attestation = source.split("function Get-RunnerReadinessAttestation {", 1)[
            1
        ].split("function Get-VisualStudioEvidence {", 1)[0]
        self.assertIn("$CurrentRunnerJob -and $runnerBinding.Count -eq 1", attestation)
        self.assertIn("$missing.Count -eq 0", attestation)

    def test_runner_artifact_is_exactly_pinned(self) -> None:
        manifest = json.loads(
            (
                ROOT
                / "platforms"
                / "windows"
                / "bare-metal"
                / "artifacts"
                / "runner-artifact.json"
            ).read_text(encoding="utf-8")
        )
        self.assertEqual(
            {
                "schema_version": 1,
                "version": "2.336.0",
                "asset": "actions-runner-win-x64-2.336.0.zip",
                "url": "https://github.com/actions/runner/releases/download/v2.336.0/actions-runner-win-x64-2.336.0.zip",
                "size_bytes": 103253740,
                "sha256": "d59123a43003e357b0805b5d0f611d0bd2f65ab67d51bd070dd4e7a0f685c162",
                "listener": {
                    "path": "bin/Runner.Listener.exe",
                    "size_bytes": 151552,
                    "sha256": "9b9aa8d700066aff0429f90a65cfb5e5310cf45a0b23919d2cdd1f884d98a908",
                },
                "worker": {
                    "path": "bin/Runner.Worker.exe",
                    "size_bytes": 151552,
                    "sha256": "4d92c8b12a17d52b8fcf45c23e55cdd484a4a6df41f244bbbf070e854dbf6d52",
                },
                "service": {
                    "path": "bin/RunnerService.exe",
                    "size_bytes": 16384,
                    "sha256": "440b4f34b8a2065ce7d848d3080217cb5f8f93fe4f4597ec0d0e09fa923543da",
                },
            },
            manifest,
        )

    def test_lifecycle_markers_publish_atomically(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        marker_writer = source.split("function Write-ConfigurationAttemptMarker {", 1)[
            1
        ].split("function Set-ConfigurationAttemptAgentId {", 1)[0]
        marker_update = source.split("function Set-ConfigurationAttemptAgentId {", 1)[
            1
        ].split("function Get-RunnerConfigurationFile {", 1)[0]
        atomic_writer = source.split("function Write-JsonAtomically {", 1)[1].split(
            "function Set-RunnerEnvironmentFile {", 1
        )[0]

        self.assertIn("Write-JsonAtomically", marker_writer)
        self.assertIn("Write-JsonAtomically", marker_update)
        self.assertIn("-ProtectBeforePublish", marker_writer)
        self.assertIn("-ProtectBeforePublish", marker_update)
        self.assertIn("[IO.FileOptions]::WriteThrough", atomic_writer)
        self.assertIn("$stream.Flush($true)", atomic_writer)
        self.assertLess(
            atomic_writer.index("Set-RunnerPathProtection -Path $stage"),
            atomic_writer.index("[IO.File]::Move($stage, $Path, $true)"),
        )

    def test_listener_output_is_captured_before_json_bridge(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        listener = source.split("function Invoke-RunnerListenerWithToken {", 1)[1].split(
            "function Complete-RunnerLifecycleAttempt {", 1
        )[0]
        self.assertIn("RedirectStandardOutput = $true", listener)
        self.assertIn("RedirectStandardError = $true", listener)
        self.assertIn("ReadToEndAsync", listener)
        self.assertIn("exit_code", listener)

    def test_mutations_hold_exact_runner_lifecycle_mutex(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("function Enter-RunnerLifecycleMutexes", source)
        self.assertIn("Resolve-RunnerCanonicalPath -Path $Plan.runner_root", source)
        self.assertIn('"runner-root`0$canonicalRoot"', source)
        self.assertIn('"service`0$serviceName"', source)
        self.assertIn(".ToUpperInvariant()", source)
        self.assertEqual(3, source.count("Invoke-WithRunnerLifecycleMutex -Plan $plan"))

    def test_service_ownership_pins_non_administrator_account_sid(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        ownership = source.split("function Assert-RunnerServiceOwnership {", 1)[1].split(
            "function Get-RunnerSettingsIdentity {", 1
        )[0]
        self.assertIn('networkServiceSid = "S-1-5-20"', source)
        self.assertIn("Get-RunnerServiceAccountSid", ownership)
        self.assertIn("Get-RunnerServiceSidType", ownership)
        self.assertIn("SERVICE_SID_TYPE_UNRESTRICTED", ownership)
        self.assertIn("service_account_sid", ownership)
        self.assertIn("service_identity_sid", source)
        self.assertIn("service_account_sid = $networkServiceSid", source)

    def test_each_runner_acl_uses_its_unique_service_identity(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        self.assertIn("function Get-ServiceSidFromName", source)
        self.assertIn("Set-RunnerServiceSidType", source)
        self.assertIn("sidtype $ServiceName unrestricted", source)
        acl = source.split("function New-RunnerPathSecurity {", 1)[1].split(
            "function New-RunnerAdministrativeParentSecurity {", 1
        )[0]
        self.assertIn("$ServiceSid", acl)
        self.assertNotIn("$networkServiceSid", acl)
        self.assertIn("ReadAndExecute", acl)
        parent_acl = source.split(
            "function New-RunnerAdministrativeParentSecurity {", 1
        )[1].split("function Set-RunnerPathProtection {", 1)[0]
        for required_right in (
            "Traverse",
            "ReadAttributes",
            "ReadExtendedAttributes",
            "ReadPermissions",
        ):
            self.assertIn(required_right, parent_acl)
        self.assertIn("$networkServiceSid", parent_acl)

    def test_distribution_acl_denies_service_write_and_overlay_preflights_destinations(
        self,
    ) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        acl = source.split("function New-RunnerPathSecurity {", 1)[1].split(
            "function Initialize-RunnerWritableDirectories {", 1
        )[0]
        self.assertIn("SetAccessRuleProtection($true, $false)", acl)
        self.assertIn("$administratorsSid", acl)
        self.assertIn("$localSystemSid", acl)
        self.assertIn("$ServiceSid", acl)
        self.assertIn("ReadAndExecute", acl)
        self.assertIn("Modify", acl)
        self.assertIn("DeleteSubdirectoriesAndFiles", acl)
        self.assertIn("AreAccessRulesProtected", acl)
        configuration_protection = source.split(
            "function Get-RunnerProtectedConfigurationFile {", 1
        )[1].split("function Clear-RunnerConfiguration {", 1)[0]
        self.assertIn("Assert-RunnerConfigurationFileIdentity", configuration_protection)
        self.assertIn("Get-RunnerConfigurationFile", configuration_protection)
        self.assertIn("Get-ConfigurationAttemptPath", configuration_protection)
        self.assertIn("Repair-RunnerConfigurationStateProtection", configuration_protection)

        fresh_install = source.split("function Install-Runner {", 1)[1].split(
            "function Get-RunnerStatus {", 1
        )[0]
        self.assertLess(
            fresh_install.index("Invoke-RunnerConfigurationInstall"),
            fresh_install.index("Protect-RunnerConfigurationState -Plan $Plan"),
        )
        self.assertLess(
            fresh_install.index("Protect-RunnerConfigurationState -Plan $Plan"),
            fresh_install.index("Get-RunnerSettingsIdentity -Plan $Plan"),
        )
        self.assertLess(
            fresh_install.index("Set-ExactRemoteRunnerLabelSet"),
            fresh_install.index("Install-ExactRunnerService -Plan $Plan"),
        )
        self.assertLess(
            fresh_install.index("Install-ExactRunnerService -Plan $Plan"),
            fresh_install.index(
                "Start-ExactRunnerService",
                fresh_install.index("Install-ExactRunnerService -Plan $Plan"),
            ),
        )

        overlay = source.split("function Publish-RunnerDistributionOverlay {", 1)[
            1
        ].split("function Install-RunnerDistribution {", 1)[0]
        self.assertGreaterEqual(
            overlay.count("Assert-RunnerDistributionDestination"),
            3,
        )
        self.assertLess(
            overlay.index("Assert-RunnerDistributionDestination"),
            overlay.index("[IO.File]::Copy"),
        )
        self.assertLess(
            overlay.index("Protect-RunnerDistribution -Plan $Plan -Marker $nextMarker"),
            overlay.index("Write-JsonAtomically"),
        )
        self.assertIn("-ProtectBeforePublish", overlay)

        install = source.split("function Install-RunnerDistribution {", 1)[1].split(
            "function Start-ExactRunnerService {", 1
        )[0]
        self.assertNotIn("Initialize-RunnerWritableDirectories", install)
        self.assertNotIn("[IO.Path]::GetTempPath()", install)
        self.assertIn("[IO.FileSystemAclExtensions]::Create", install)
        self.assertLess(
            install.index("[IO.FileSystemAclExtensions]::Create"),
            install.index("Invoke-WebRequest"),
        )
        self.assertLess(
            install.index("Assert-RunnerPathProtection -Path $stage"),
            install.index("Expand-Archive"),
        )
        self.assertLess(
            install.index("Protect-RunnerDistribution -Plan $stagedPlan"),
            install.index("[IO.Directory]::Move"),
        )

        writable = source.split("function Initialize-RunnerWritableDirectories {", 1)[
            1
        ].split("function Enter-RunnerLifecycleMutexes {", 1)[0]
        self.assertIn("$marker.distribution_files", writable)
        self.assertIn("overlaps protected", writable)

        fresh_install = source.split("function Install-Runner {", 1)[1].split(
            "function Get-RunnerStatus {", 1
        )[0].split("# A fresh install proves both local and remote names are unused", 1)[1]
        self.assertEqual(fresh_install.count("Initialize-RunnerWritableDirectories"), 1)
        self.assertIn(
            "$writableDirectoriesChanged = Initialize-RunnerWritableDirectories",
            fresh_install.replace("`\n                ", " "),
        )

        configurator = source.split(
            "function Invoke-RunnerConfigurationInstall {", 1
        )[1].split("function Install-ExactRunnerService {", 1)[0]
        self.assertNotIn("--runasservice", configurator)
        native_service = source.split("function Install-ExactRunnerService {", 1)[
            1
        ].split("function Remove-ExactRunnerService {", 1)[0]
        self.assertIn('ArgumentList.Add("init")', native_service)
        self.assertIn("& $sc create $serviceName", native_service)
        self.assertIn("Set-RunnerServiceSidType -ServiceName $serviceName", native_service)
        self.assertIn(
            "New runner service '$serviceName' started before SID hardening",
            native_service,
        )
        self.assertNotIn("Start-Service", native_service)

    def test_attempt_markers_bind_to_installed_not_desired_artifact(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        reader = source.split("function Get-ConfigurationAttemptMarker {", 1)[1].split(
            "function Test-ConfigurationAttemptMarker {", 1
        )[0]
        writer = source.split("function Write-ConfigurationAttemptMarker {", 1)[1].split(
            "function Set-ConfigurationAttemptAgentId {", 1
        )[0]
        self.assertIn("Get-BootstrapMarker -Plan $Plan", reader)
        self.assertIn("$bootstrapMarker.runner_artifact.sha256", reader)
        self.assertIn("Get-BootstrapMarker -Plan $Plan", writer)
        self.assertIn("$bootstrapMarker.runner_artifact.sha256", writer)

    def test_applied_environment_marker_is_published_only_after_service_reload(self) -> None:
        source = SCRIPT.read_text(encoding="utf-8")
        install = source.split("function Install-Runner {", 1)[1].split(
            "function Get-RunnerStatus {", 1
        )[0]
        self.assertIn("Test-AppliedRunnerEnvironment", install)
        self.assertLess(
            install.index("Restart-Service"),
            install.index("Set-AppliedRunnerEnvironment"),
        )
        self.assertIn("[bool]$serviceStart.started", install)
        self.assertIn("service_started = [bool]$serviceStart.started", install)
        existing, fresh = install.split(
            "# A fresh install proves both local and remote names are unused", 1
        )
        self.assertIn("configuration_protection_changed", existing)
        self.assertIn("writable_directories_changed", existing)
        self.assertIn("service_configuration_changed", existing)
        self.assertIn("configuration_protection_changed", fresh)
        self.assertIn("writable_directories_changed", fresh)
        self.assertIn("service_started = [bool]$serviceStart.started", fresh)
        status = source.split("function Get-RunnerStatus {", 1)[1].split(
            "function Restart-RunnerService {", 1
        )[0]
        self.assertIn("desired_service_configuration", status)
        self.assertIn("Get-RunnerServiceConfiguration", status)
        self.assertIn("Assert-RunnerConfigurationStateProtection", status)

    @unittest.skipUnless(os.name == "nt", "Windows ACL round trip requires NTFS")
    def test_distribution_acl_round_trips_on_windows(self) -> None:
        runner_root = self.root / "acl-runner"
        writable = runner_root / "_work"
        marker = runner_root / ".runner-tools-bootstrap.json"
        writable.mkdir(parents=True)
        marker.write_text("{}\n", encoding="utf-8")
        harness = self.root / "acl-harness.ps1"
        script_path = str(SCRIPT).replace("'", "''")
        root_path = str(runner_root).replace("'", "''")
        marker_path = str(marker).replace("'", "''")
        writable_path = str(writable).replace("'", "''")
        harness.write_text(
            "$ErrorActionPreference='Stop'\n"
            "$env:RUNNER_TOOLS_TEST_MODE='1'\n"
            f". '{script_path}'\n"
            "$sid=Get-ServiceSidFromName -ServiceName 'runner-tools-acl-test'\n"
            f"Set-RunnerPathProtection -Path '{marker_path}' -ServiceSid $sid\n"
            f"Set-RunnerPathProtection -Path '{writable_path}' -ServiceSid $sid -ServiceWritable\n"
            f"Set-RunnerPathProtection -Path '{root_path}' -ServiceSid $sid\n"
            f"Assert-RunnerPathProtection -Path '{marker_path}' -ServiceSid $sid\n"
            "Assert-RunnerPathProtection "
            f"-Path '{writable_path}' -ServiceSid $sid -ServiceWritable\n"
            f"Assert-RunnerPathProtection -Path '{root_path}' -ServiceSid $sid\n"
            "'acl-round-trip-ok'\n",
            encoding="utf-8",
        )
        result = subprocess.run(
            [
                str(PWSH),
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-File",
                str(harness),
            ],
            text=True,
            capture_output=True,
        )
        self.assertEqual(0, result.returncode, msg=result.stderr)
        self.assertIn("acl-round-trip-ok", result.stdout)

    @unittest.skipUnless(os.name == "nt", "real service ACL probe requires Windows")
    def test_unique_service_sid_is_enabled_before_real_first_start(
        self,
    ) -> None:
        administrator_probe = subprocess.run(
            [
                str(PWSH),
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-Command",
                "([Security.Principal.WindowsPrincipal]::new("
                "[Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole("
                "[Security.Principal.WindowsBuiltInRole]::Administrator))",
            ],
            text=True,
            capture_output=True,
        )
        is_administrator = administrator_probe.stdout.strip().lower() == "true"
        if not is_administrator:
            if os.environ.get("RUNNER_TOOLS_REQUIRE_WINDOWS_SERVICE_TEST") == "1":
                self.fail("Windows CI must run the real first-start ACL probe as Administrator")
            self.skipTest("real service ACL probe requires Administrator")

        result = subprocess.run(
            [
                str(PWSH),
                "-NoLogo",
                "-NoProfile",
                "-NonInteractive",
                "-File",
                str(SERVICE_SID_FIRST_START_TEST),
            ],
            text=True,
            capture_output=True,
        )
        self.assertEqual(0, result.returncode, msg=result.stderr)
        self.assertIn("service-sid-first-start-ok", result.stdout)

    @unittest.skipUnless(os.name == "nt", "named lifecycle mutex requires Windows")
    def test_lifecycle_mutex_serializes_concurrent_processes(self) -> None:
        runner_root = self.root / "runner"
        runner_root.mkdir()
        events = self.root / "events.txt"
        harness = self.root / "mutex-harness.ps1"
        source_path = str(SCRIPT).replace("'", "''")
        harness.write_text(
            "param([string]$RunnerRoot,[string]$Events,[string]$Id)\n"
            "$ErrorActionPreference='Stop'\n"
            "$env:RUNNER_TOOLS_TEST_MODE='1'\n"
            f". '{source_path}'\n"
            "$plan=[ordered]@{repository='qubitrenegade/factory-game';"
            "runner_name='factory-game-win';runner_root=$RunnerRoot}\n"
            "$mutexes=@(Enter-RunnerLifecycleMutexes -Plan $plan -TimeoutSeconds 10)\n"
            "try { Add-Content -LiteralPath $Events -Value \"$Id-start\";"
            "Start-Sleep -Milliseconds 500;"
            "Add-Content -LiteralPath $Events -Value \"$Id-end\" }"
            " finally { Exit-RunnerLifecycleMutexes -Mutexes $mutexes }\n",
            encoding="utf-8",
        )
        processes = [
            subprocess.Popen(
                [
                    str(PWSH),
                    "-NoLogo",
                    "-NoProfile",
                    "-NonInteractive",
                    "-File",
                    str(harness),
                    "-RunnerRoot",
                    str(runner_root),
                    "-Events",
                    str(events),
                    "-Id",
                    identity,
                ],
                text=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            for identity in ("a", "b")
        ]
        for process in processes:
            stdout, stderr = process.communicate(timeout=20)
            self.assertEqual(0, process.returncode, msg=f"{stdout}\n{stderr}")
        lines = events.read_text(encoding="utf-8").splitlines()
        self.assertIn(lines, [["a-start", "a-end", "b-start", "b-end"],
                              ["b-start", "b-end", "a-start", "a-end"]])


if __name__ == "__main__":
    unittest.main()
