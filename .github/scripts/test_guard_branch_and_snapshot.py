"""Tests for stale-checkout protection and deterministic snapshot generation."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
GUARD = ROOT / ".github/scripts/_guard_branch.py"
SNAPSHOT = ROOT / ".github/scripts/snapshot.sh"
GIT_BASH = Path(r"C:\Program Files\Git\bin\bash.exe")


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
    assert result.returncode == 0, result.stderr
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
    commit = git(repo, "rev-parse", "--verify", "HEAD")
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


@pytest.mark.parametrize("changed", ["stack/main.bicep", "stack/configs/main.bicepparam"])
def test_direct_bicep_or_parameters_staleness_is_blocked(tmp_path: Path, changed: str) -> None:
    repo = tmp_path / "repo"
    init_repo(repo)
    commit = set_stale_base(repo, changed, "// newer\n")
    result = invoke_guard(repo)
    assert result.returncode == 2, result.stdout + result.stderr
    assert changed in result.stderr
    payload = json.loads(result.stderr.splitlines()[-1])
    assert payload["behind_commits"][0]["commit"] == commit


def test_transitive_import_module_and_load_staleness_is_blocked(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    init_repo(repo)
    write(repo, "stack/main.bicep", "import { Thing } from '../shared/types.bicep'\n")
    write(repo, "shared/types.bicep", "module child '../shared/module.bicep' = {}\n")
    write(repo, "shared/module.bicep", "var policy = loadTextContent('./policy.txt')\n")
    write(repo, "shared/policy.txt", "version=1\n")
    git(repo, "add", ".")
    git(repo, "commit", "-m", "add transitive dependency")
    commit = set_stale_base(repo, "shared/policy.txt", "version=2\n")
    result = invoke_guard(repo)
    assert result.returncode == 2, result.stdout + result.stderr
    assert "shared/policy.txt" in result.stderr
    assert commit in result.stderr


@pytest.mark.parametrize("changed", ["README.md", "other/README.md", "other/code.py"])
def test_markdown_or_unrelated_stack_changes_are_allowed(tmp_path: Path, changed: str) -> None:
    repo = tmp_path / "repo"
    init_repo(repo)
    set_stale_base(repo, changed, "new content\n")
    result = invoke_guard(repo)
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout)["status"] == "fresh"


@pytest.mark.parametrize("ahead", [False, True])
def test_up_to_date_or_ahead_feature_branch_is_allowed(tmp_path: Path, ahead: bool) -> None:
    repo = tmp_path / "repo"
    init_repo(repo)
    git(repo, "checkout", "-b", "feature")
    if ahead:
        write(repo, "stack/main.bicep", "output feature string = 'ahead'\n")
        git(repo, "add", "stack/main.bicep")
        git(repo, "commit", "-m", "feature work")
        git(repo, "update-ref", "refs/remotes/origin/main", "HEAD~1")
    else:
        git(repo, "update-ref", "refs/remotes/origin/main", "HEAD")
    assert invoke_guard(repo).returncode == 0


def test_cycles_are_safe(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    init_repo(repo)
    write(repo, "stack/main.bicep", "import { A } from './a.bicep'\n")
    write(repo, "stack/a.bicep", "import { Main } from './main.bicep'\n")
    git(repo, "add", "stack")
    git(repo, "commit", "-m", "add cycle")
    git(repo, "update-ref", "refs/remotes/origin/main", "HEAD")
    result = invoke_guard(repo)
    assert result.returncode == 0, result.stderr


def test_missing_base_ref_fails_closed_for_apply_with_offline_override(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    init_repo(repo)
    blocked = invoke_guard(repo, "--apply")
    assert blocked.returncode == 2
    assert "missing-base-ref" in blocked.stderr
    allowed = invoke_guard(repo, "--apply", "--allow-offline-no-origin")
    assert allowed.returncode == 0
    assert json.loads(allowed.stdout)["allowed"] is True


def test_script_directory_is_part_of_dependency_closure(tmp_path: Path) -> None:
    repo = tmp_path / "repo"
    init_repo(repo)
    set_stale_base(repo, "stack/scripts/deploy-stack.sh", "#!/usr/bin/env bash\necho newer\n")
    assert invoke_guard(repo).returncode == 2


def test_snapshot_runs_bicep_with_sanitized_environment(tmp_path: Path) -> None:
    stamp = tmp_path / "bicep-github-runners"
    name = "runners-aca-eus-dev"
    write(tmp_path, f"{stamp.name}/configs/{name}.bicepparam", "using '../resources.bicep'\n")
    write(tmp_path, f"{stamp.name}/tests/{name}.snapshot.json", '{"old":true}\n')
    write(tmp_path, f"{stamp.name}/resources.bicep", "output ok string = 'ok'\n")
    fake = tmp_path / "fake-bicep"
    fake.write_text(
        "#!/usr/bin/env bash\n"
        "set -euo pipefail\n"
        "args=(\"$@\")\n"
        "for ((i=0; i<${#args[@]}; i++)); do\n"
        "  [[ ${args[$i]} == --file ]] && file=${args[$((i + 1))]}\n"
        "done\n"
        "printf '{\"leak\":\"%s\"}\\n' \"${LEAKED_TOKEN-unset}\" > \"${file%.bicepparam}.snapshot.json\"\n",
        encoding="utf-8",
    )
    fake.chmod(0o755)
    environment = os.environ.copy()
    environment.update({"BICEP_BIN": str(fake), "LEAKED_TOKEN": "must-not-leak"})
    command = [str(GIT_BASH), str(SNAPSHOT), str(stamp)]
    generated = run(command, ROOT, env=environment)
    assert generated.returncode == 0, generated.stdout + generated.stderr
    payload = json.loads((stamp / f"tests/{name}.snapshot.json").read_text(encoding="utf-8"))
    assert payload == {"leak": "unset"}
    checked = run([str(GIT_BASH), str(SNAPSHOT), "--check", str(stamp)], ROOT, env=environment)
    assert checked.returncode == 0, checked.stdout + checked.stderr

if __name__ == "__main__":
    raise SystemExit(pytest.main([__file__, "-q"]))
