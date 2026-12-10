"""Tests for stale-checkout protection and deterministic snapshot generation."""

from __future__ import annotations

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
GUARD = ROOT / ".github/scripts/_guard_branch.py"
SNAPSHOT = ROOT / ".github/scripts/snapshot.sh"


def run(command: list[str], cwd: Path, **kwargs: object) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        command,
        cwd=cwd,
        text=True,
        capture_output=True,
        check=False,
        **kwargs,
    )


def git(repo: Path, *args: str) -> str:
    environment = os.environ.copy()
    environment.update(
        {
            "GIT_AUTHOR_NAME": "Snapshot Test",
            "GIT_AUTHOR_EMAIL": "test@example.invalid",
            "GIT_COMMITTER_NAME": "Snapshot Test",
            "GIT_COMMITTER_EMAIL": "test@example.invalid",
        }
    )
    result = run(["git", *args], repo, env=environment)
    if result.returncode != 0:
        raise AssertionError(result.stderr)
    return result.stdout.strip()


def write(repo: Path, relative: str, content: str) -> None:
    path = repo / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")


def init_repo(path: Path) -> None:
    path.mkdir()
    git(path, "init", "-b", "main")
    git(path, "config", "user.email", "test@example.invalid")
    git(path, "config", "user.name", "Snapshot Test")
    write(path, ".github/scripts/_guard_branch.py", "# guard\n")
    write(path, "stack/main.bicep", "output value string = 'ok'\n")
    write(path, "stack/resources.bicep", "output value string = 'ok'\n")
    write(path, "stack/configs/main.bicepparam", "using '../main.bicep'\n")
    write(path, "stack/scripts/deploy-stack.sh", "#!/usr/bin/env bash\n")
    write(path, "other/README.md", "unrelated\n")
    git(path, "add", ".")
    git(path, "commit", "-m", "initial")


def set_stale_base(repo: Path, changed: str, content: str) -> str:
    git(repo, "checkout", "-b", "feature")
    git(repo, "checkout", "main")
    write(repo, changed, content)
    git(repo, "add", changed)
    git(repo, "commit", "-m", f"update {changed}")
    commit = git(repo, "rev-parse", "--verify", "HEAD")
    git(repo, "update-ref", "refs/remotes/origin/main", commit)
    git(repo, "checkout", "feature")
    return commit


def invoke_guard(repo: Path, *extra: str) -> subprocess.CompletedProcess[str]:
    return run(
        [
            sys.executable,
            str(GUARD),
            "--entrypoint",
            str(repo / "stack/main.bicep"),
            "--parameters",
            str(repo / "stack/configs/main.bicepparam"),
            *extra,
        ],
        repo,
    )


class GuardBranchAndSnapshotTests(unittest.TestCase):
    def setUp(self) -> None:
        self.workspace = tempfile.TemporaryDirectory()
        self.addCleanup(self.workspace.cleanup)
        self.root = Path(self.workspace.name)

    def repo(self, name: str = "repo") -> Path:
        path = self.root / name
        init_repo(path)
        return path

    def test_direct_bicep_or_parameters_staleness_is_blocked(self) -> None:
        for index, changed in enumerate(("stack/main.bicep", "stack/configs/main.bicepparam")):
            with self.subTest(changed=changed):
                repo = self.repo(f"direct-{index}")
                commit = set_stale_base(repo, changed, "// newer\n")
                result = invoke_guard(repo)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn(changed, result.stderr)
                payload = json.loads(result.stderr.splitlines()[-1])
                self.assertEqual(payload["behind_commits"][0]["commit"], commit)

    def test_transitive_import_module_and_load_staleness_is_blocked(self) -> None:
        repo = self.repo()
        write(repo, "stack/main.bicep", "import { Thing } from '../shared/types.bicep'\n")
        write(repo, "shared/types.bicep", "module child '../shared/module.bicep' = {}\n")
        write(repo, "shared/module.bicep", "var policy = loadTextContent('./policy.txt')\n")
        write(repo, "shared/policy.txt", "version=1\n")
        git(repo, "add", ".")
        git(repo, "commit", "-m", "add transitive dependency")
        commit = set_stale_base(repo, "shared/policy.txt", "version=2\n")
        result = invoke_guard(repo)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("shared/policy.txt", result.stderr)
        self.assertIn(commit, result.stderr)

    def test_external_module_references_are_not_local_dependencies(self) -> None:
        repo = self.repo()
        write(
            repo,
            "stack/main.bicep",
            "\n".join(
                (
                    "module registry 'br/public:avm/res/example/module:1.0.0' = {}",
                    "module registrySlash 'br/public/example/module:1.0.0' = {}",
                    "module specification 'ts:01234567/specification/module:1.0.0' = {}",
                    "module specificationSlash 'ts/01234567/specification/module:1.0.0' = {}",
                    "module remote 'https://example.invalid/module.bicep' = {}",
                )
            )
            + "\n",
        )
        git(repo, "add", "stack/main.bicep")
        git(repo, "commit", "-m", "add external modules")
        git(repo, "update-ref", "refs/remotes/origin/main", "HEAD")
        result = invoke_guard(repo)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)["status"], "fresh")

    def test_markdown_or_unrelated_stack_changes_are_allowed(self) -> None:
        for index, changed in enumerate(("README.md", "other/README.md", "other/code.py")):
            with self.subTest(changed=changed):
                repo = self.repo(f"unrelated-{index}")
                set_stale_base(repo, changed, "new content\n")
                result = invoke_guard(repo)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout)["status"], "fresh")

    def test_markdown_loaded_as_text_is_a_dependency(self) -> None:
        repo = self.repo()
        write(repo, "stack/main.bicep", "var prompt = loadTextContent('./prompt.md')\n")
        write(repo, "stack/prompt.md", "version=1\n")
        git(repo, "add", "stack")
        git(repo, "commit", "-m", "add prompt dependency")
        set_stale_base(repo, "stack/prompt.md", "version=2\n")

        result = invoke_guard(repo)

        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("stack/prompt.md", result.stderr)

    def test_yaml_base64_and_bicepconfig_are_dependencies(self) -> None:
        repo = self.repo()
        write(
            repo,
            "stack/main.bicep",
            "var yaml = loadYamlContent('./values.yaml')\nvar image = loadFileAsBase64('./logo.bin')\n",
        )
        write(repo, "stack/values.yaml", "version: 1\n")
        write(repo, "stack/logo.bin", "binary\n")
        write(repo, "stack/bicepconfig.json", '{"analyzers": {}}\n')
        git(repo, "add", "stack")
        git(repo, "commit", "-m", "add data dependencies")

        for index, (changed, content) in enumerate(
            (
                ("stack/values.yaml", "version: 2\n"),
                ("stack/logo.bin", "new-binary\n"),
                ("stack/bicepconfig.json", '{"analyzers": {"core": {}}}\n'),
            )
        ):
            with self.subTest(changed=changed):
                case = self.root / f"load-dependency-{index}"
                cloned = run(["git", "clone", str(repo), str(case)], self.root)
                self.assertEqual(cloned.returncode, 0, cloned.stderr)
                set_stale_base(case, changed, content)
                result = invoke_guard(case)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertIn(changed, result.stderr)

    def test_apply_detects_new_upstream_bicepconfig_dependency(self) -> None:
        origin = self.repo("new-bicepconfig-origin")
        clone = self.root / "new-bicepconfig-clone"
        cloned = run(["git", "clone", str(origin), str(clone)], self.root)
        self.assertEqual(cloned.returncode, 0, cloned.stderr)
        git(clone, "checkout", "-b", "feature")

        write(origin, "bicepconfig.json", '{"analyzers": {}}\n')
        git(origin, "add", "bicepconfig.json")
        git(origin, "commit", "-m", "add root bicep config")
        advanced_commit = git(origin, "rev-parse", "HEAD")

        self.assertFalse((clone / "bicepconfig.json").exists())
        result = invoke_guard(clone, "--apply")

        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        payload = json.loads(result.stderr.splitlines()[-1])
        self.assertEqual(payload["status"], "stale")
        self.assertEqual(payload["behind_commits"][0]["commit"], advanced_commit)
        self.assertIn("bicepconfig.json", result.stderr)

    def test_up_to_date_or_ahead_feature_branch_is_allowed(self) -> None:
        for ahead in (False, True):
            with self.subTest(ahead=ahead):
                repo = self.repo(f"ahead-{ahead}")
                git(repo, "checkout", "-b", "feature")
                if ahead:
                    write(repo, "stack/main.bicep", "output feature string = 'ahead'\n")
                    git(repo, "add", "stack/main.bicep")
                    git(repo, "commit", "-m", "feature work")
                    git(repo, "update-ref", "refs/remotes/origin/main", "HEAD~1")
                else:
                    git(repo, "update-ref", "refs/remotes/origin/main", "HEAD")
                self.assertEqual(invoke_guard(repo).returncode, 0)

    def test_cycles_are_safe(self) -> None:
        repo = self.repo()
        write(repo, "stack/main.bicep", "import { A } from './a.bicep'\n")
        write(repo, "stack/a.bicep", "import { Main } from './main.bicep'\n")
        git(repo, "add", "stack")
        git(repo, "commit", "-m", "add cycle")
        git(repo, "update-ref", "refs/remotes/origin/main", "HEAD")
        result = invoke_guard(repo)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_missing_base_ref_fails_closed_for_apply_with_offline_override(self) -> None:
        repo = self.repo()
        blocked = invoke_guard(repo, "--apply")
        self.assertEqual(blocked.returncode, 2)
        self.assertIn("silent-git-fetch-failure-stale-data", blocked.stderr)
        local_ref = invoke_guard(repo, "--apply", "--base-ref", "main")
        self.assertEqual(local_ref.returncode, 2)
        self.assertIn("Cannot select a configured remote", local_ref.stderr)
        allowed = invoke_guard(repo, "--apply", "--allow-offline-no-origin")
        self.assertEqual(allowed.returncode, 0)
        self.assertTrue(json.loads(allowed.stdout)["allowed"])

    def test_apply_fetches_advanced_origin_before_comparing(self) -> None:
        origin = self.repo("origin")
        clone = self.root / "clone"
        cloned = run(["git", "clone", str(origin), str(clone)], self.root)
        self.assertEqual(cloned.returncode, 0, cloned.stderr)
        git(clone, "checkout", "-b", "feature")

        write(origin, "stack/main.bicep", "output advanced string = 'yes'\n")
        git(origin, "add", "stack/main.bicep")
        git(origin, "commit", "-m", "advance origin")
        advanced_commit = git(origin, "rev-parse", "HEAD")

        before_fetch = invoke_guard(clone, "--allow-offline-no-origin")
        self.assertEqual(before_fetch.returncode, 0, before_fetch.stderr)
        self.assertEqual(json.loads(before_fetch.stdout)["status"], "fresh")

        result = invoke_guard(clone, "--apply")

        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        payload = json.loads(result.stderr.splitlines()[-1])
        self.assertEqual(payload["status"], "stale")
        self.assertEqual(payload["behind_commits"][0]["commit"], advanced_commit)
        self.assertEqual(git(clone, "rev-parse", "origin/main"), advanced_commit)

    def test_apply_ignores_unrelated_merge_attributed_to_second_parent(self) -> None:
        origin = self.repo("unrelated-merge-origin")
        git(origin, "checkout", "-b", "older-unrelated")
        write(origin, "other/unrelated.txt", "older unrelated work\n")
        git(origin, "add", "other/unrelated.txt")
        git(origin, "commit", "-m", "older unrelated work")

        git(origin, "checkout", "main")
        write(origin, "stack/main.bicep", "output included string = 'already in HEAD'\n")
        git(origin, "add", "stack/main.bicep")
        git(origin, "commit", "-m", "stack change already in feature")

        clone = self.root / "unrelated-merge-clone"
        cloned = run(["git", "clone", str(origin), str(clone)], self.root)
        self.assertEqual(cloned.returncode, 0, cloned.stderr)
        git(clone, "checkout", "-b", "feature")

        git(origin, "merge", "--no-ff", "-m", "merge older unrelated work", "older-unrelated")
        result = invoke_guard(clone, "--apply")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(json.loads(result.stdout)["status"], "fresh")

    def test_apply_local_main_uses_fresh_remote_ref(self) -> None:
        origin = self.repo("local-main-origin")
        clone = self.root / "local-main-clone"
        cloned = run(["git", "clone", str(origin), str(clone)], self.root)
        self.assertEqual(cloned.returncode, 0, cloned.stderr)
        git(clone, "checkout", "-b", "feature")

        write(origin, "stack/main.bicep", "output upstream string = 'new'\n")
        git(origin, "add", "stack/main.bicep")
        git(origin, "commit", "-m", "advance upstream dependency")
        advanced_commit = git(origin, "rev-parse", "HEAD")

        self.assertNotEqual(git(clone, "rev-parse", "main"), advanced_commit)
        result = invoke_guard(clone, "--apply", "--base-ref", "main")

        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        payload = json.loads(result.stderr.splitlines()[-1])
        self.assertEqual(payload["behind_commits"][0]["commit"], advanced_commit)
        self.assertEqual(git(clone, "rev-parse", "origin/main"), advanced_commit)

    def test_agent_network_fetch_without_safe_git_fails_before_raw_git(self) -> None:
        spec = importlib.util.spec_from_file_location("guard_branch", GUARD)
        if spec is None or spec.loader is None:
            self.fail("Could not load branch guard module")
        guard = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(guard)
        repo = self.root / "network-repo"
        repo.mkdir()
        remote_url = "https://example.invalid/repo.git"

        def fake_git(_repo: Path, *args: str, **_kwargs: object) -> subprocess.CompletedProcess[str]:
            if args == ("remote",):
                return subprocess.CompletedProcess(["git", *args], 0, "origin\n", "")
            if args == ("remote", "get-url", "origin"):
                return subprocess.CompletedProcess(["git", *args], 0, remote_url + "\n", "")
            raise AssertionError(f"Unexpected git command: {args}")

        environment = {
            "COPILOT_AGENT_MODEL": "test",
            "HOME": str(self.root),
            "USERPROFILE": str(self.root),
        }
        with (
            mock.patch.dict(os.environ, environment, clear=True),
            mock.patch.object(guard, "git", side_effect=fake_git) as mocked_git,
            mock.patch.object(guard.subprocess, "run") as raw_run,
        ):
            effective_ref, error = guard.fetch_base_ref(repo, "origin/main")

        self.assertEqual(effective_ref, "origin/main")
        self.assertEqual(
            error, "Agent network Git requires safe-git.py; refusing raw network fetch"
        )
        self.assertEqual(mocked_git.call_count, 2)
        raw_run.assert_not_called()

    def test_apply_fails_closed_when_origin_fetch_fails(self) -> None:
        repo = self.repo()
        git(repo, "remote", "add", "origin", str(self.root / "missing-origin.git"))
        git(repo, "update-ref", "refs/remotes/origin/main", "HEAD")

        result = invoke_guard(repo, "--apply")

        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("silent-git-fetch-failure-stale-data", result.stderr)

    def test_shallow_detached_checkout_requires_explicit_offline_override(self) -> None:
        source = self.repo("source")
        shallow = self.root / "shallow"
        cloned = run(
            ["git", "clone", "--depth=1", "file://" + source.as_posix(), str(shallow)], self.root
        )
        self.assertEqual(cloned.returncode, 0, cloned.stderr)
        git(shallow, "checkout", "--detach", "HEAD")
        git(shallow, "update-ref", "-d", "refs/remotes/origin/main")
        self.assertEqual(git(shallow, "rev-parse", "--is-shallow-repository"), "true")
        blocked = invoke_guard(shallow, "--apply")
        self.assertEqual(blocked.returncode, 2, blocked.stderr)
        allowed = invoke_guard(shallow, "--apply", "--allow-offline-no-origin")
        self.assertEqual(allowed.returncode, 0, allowed.stderr)

    def test_script_directory_is_part_of_dependency_closure(self) -> None:
        repo = self.repo()
        set_stale_base(repo, "stack/scripts/deploy-stack.sh", "#!/usr/bin/env bash\necho newer\n")
        self.assertEqual(invoke_guard(repo).returncode, 2)

    def test_snapshot_runs_bicep_with_sanitized_environment(self) -> None:
        stamp = self.root / "bicep-github-runners"
        name = "runners-aca-eus-dev"
        write(self.root, f"{stamp.name}/configs/{name}.bicepparam", "using '../resources.bicep'\n")
        write(self.root, f"{stamp.name}/tests/{name}.snapshot.json", '{"old":true}\n')
        write(self.root, f"{stamp.name}/resources.bicep", "output ok string = 'ok'\n")
        fake = self.root / "fake-bicep"
        fake.write_text(
            "#!/usr/bin/env bash\n"
            "set -euo pipefail\n"
            'args=("$@")\n'
            "mode=\n"
            'for ((i=0; i<${#args[@]}; i++)); do\n'
            '  if [[ ${args[$i]} == --file ]]; then echo "unexpected --file" >&2; exit 64; fi\n'
            '  if [[ ${args[$i]} == --mode ]]; then mode=${args[$((i + 1))]-}; fi\n'
            "done\n"
            '[[ ${args[0]-} == snapshot && ${args[1]-} == *.bicepparam ]] || exit 65\n'
            'file=${args[1]}\n'
            'snapshot=${file%.bicepparam}.snapshot.json\n'
            "expected=$(printf '{\"leak\":\"%s\"}\\n' \"${LEAKED_TOKEN-unset}\")\n"
            'if [[ $mode == Overwrite ]]; then\n'
            "  printf '%s\\n' \"$expected\" > \"$snapshot\"\n"
            'elif [[ $mode == Validate ]]; then\n'
            '  [[ -f $snapshot ]] || exit 1\n'
            '  [[ $(<"$snapshot") == "$expected" ]] || exit 1\n'
            'else\n'
            '  exit 66\n'
            'fi\n',
            encoding="utf-8",
        )
        fake.chmod(0o755)
        environment = os.environ.copy()
        environment.update({"BICEP_BIN": str(fake), "LEAKED_TOKEN": "must-not-leak"})
        git_bash = Path(os.environ.get("ProgramFiles", "C:/Program Files")) / "Git/bin/bash.exe"
        bash = str(git_bash) if os.name == "nt" and git_bash.is_file() else shutil.which("bash")
        self.assertIsNotNone(bash, "Bash is required for snapshot tests")
        generated = run([str(bash), str(SNAPSHOT), str(stamp)], ROOT, env=environment)
        self.assertEqual(generated.returncode, 0, generated.stdout + generated.stderr)
        payload = json.loads((stamp / f"tests/{name}.snapshot.json").read_text(encoding="utf-8"))
        self.assertEqual(payload, {"leak": "unset"})
        checked = run([str(bash), str(SNAPSHOT), "--check", str(stamp)], ROOT, env=environment)
        self.assertEqual(checked.returncode, 0, checked.stdout + checked.stderr)

        write(self.root, f"{stamp.name}/tests/{name}.snapshot.json", '{"wrong":true}\n')
        mismatched = run([str(bash), str(SNAPSHOT), "--check", str(stamp)], ROOT, env=environment)
        self.assertEqual(mismatched.returncode, 1, mismatched.stdout + mismatched.stderr)


if __name__ == "__main__":
    unittest.main()
