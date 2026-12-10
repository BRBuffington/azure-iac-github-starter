"""Tests for stale-checkout protection and deterministic snapshot generation."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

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
    result = run(["git", *args], repo)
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
        self.assertIn("missing-base-ref", blocked.stderr)
        allowed = invoke_guard(repo, "--apply", "--allow-offline-no-origin")
        self.assertEqual(allowed.returncode, 0)
        self.assertTrue(json.loads(allowed.stdout)["allowed"])

    def test_shallow_detached_checkout_requires_explicit_offline_override(self) -> None:
        source = self.repo("source")
        shallow = self.root / "shallow"
        cloned = run(
            ["git", "clone", "--depth=1", "--no-local", str(source), str(shallow)], self.root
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
            'for ((i=0; i<${#args[@]}; i++)); do\n'
            '  [[ ${args[$i]} == --file ]] && file=${args[$((i + 1))]}\n'
            "done\n"
            'printf \'{"leak":"%s"}\\n\' "${LEAKED_TOKEN-unset}" > "${file%.bicepparam}.snapshot.json"\n',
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


if __name__ == "__main__":
    unittest.main()
