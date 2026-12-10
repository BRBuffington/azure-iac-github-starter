#!/usr/bin/env python3
"""Fail closed when an apply would use code stale relative to the base ref."""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

EXIT_STALE = 2
GUARD_PATH = Path(".github/scripts/_guard_branch.py")
REFERENCE_PATTERNS = (
    re.compile(r"\b(?:using|extends)\s+['\"]([^'\"]+)['\"]", re.IGNORECASE),
    re.compile(r"\bimport\b.*?\bfrom\s+['\"]([^'\"]+)['\"]", re.IGNORECASE | re.DOTALL),
    re.compile(r"\bmodule\s+[A-Za-z_][\w.-]*\s+['\"]([^'\"]+)['\"]", re.IGNORECASE),
    re.compile(
        r"\b(?:load(?:Text|Json|Yaml)Content|loadFileAsBase64)\s*\(\s*['\"]([^'\"]+)['\"]",
        re.IGNORECASE,
    ),
)
PROMPT_ENV_VARS = (
    "GIT_ASKPASS",
    "SSH_ASKPASS",
    "SSH_ASKPASS_REQUIRE",
    "VSCODE_GIT_ASKPASS_NODE",
    "VSCODE_GIT_ASKPASS_EXTRA_ARGS",
    "VSCODE_GIT_ASKPASS_MAIN",
    "VSCODE_GIT_IPC_HANDLE",
)


def non_interactive_env() -> dict[str, str]:
    env = os.environ.copy()
    for key in PROMPT_ENV_VARS:
        env.pop(key, None)
    env["GIT_TERMINAL_PROMPT"] = "0"
    env["GCM_INTERACTIVE"] = "never"
    env["GIT_SSH_COMMAND"] = "ssh -oBatchMode=yes"
    return env


def git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        check=check,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=non_interactive_env(),
    )


def relative_to(path: Path, repo: Path) -> str:
    try:
        return path.relative_to(repo).as_posix()
    except ValueError as exc:
        raise ValueError(f"dependency escapes repository root: {path}") from exc


def local_dependency(source: Path, reference: str, repo: Path) -> Path | None:
    reference = reference.strip()
    lowered = reference.lower()
    if lowered.startswith(("br:", "br/", "ts:", "ts/")):
        return None
    windows_drive = re.match(r"^[A-Za-z]:[\\/]", reference) is not None
    if not windows_drive and re.match(r"^[A-Za-z][A-Za-z0-9+.-]*:", reference):
        if not lowered.startswith("file://"):
            return None
        reference = reference.removeprefix("file://")
    if "${" in reference:
        raise ValueError(f"unsupported dynamic dependency in {relative_to(source, repo)}: {reference}")
    return (source.parent / reference).resolve(strict=False)


def dependency_closure(repo: Path, roots: list[Path], script_dir: Path) -> set[str]:
    closure: set[str] = set()
    pending = list(roots)
    while pending:
        source = pending.pop().resolve(strict=False)
        relative = relative_to(source, repo)
        if relative in closure:
            continue
        closure.add(relative)
        if not source.is_file():
            raise ValueError(f"dependency does not exist: {relative}")
        if source.suffix.lower() in {".bicep", ".bicepparam"}:
            parent = source.parent
            while True:
                bicepconfig = parent / "bicepconfig.json"
                closure.add(relative_to(bicepconfig, repo))
                if parent == repo:
                    break
                parent = parent.parent
        content = source.read_text(encoding="utf-8")
        for pattern in REFERENCE_PATTERNS:
            for match in pattern.finditer(content):
                dependency = local_dependency(source, match.group(1), repo)
                if dependency is None:
                    continue
                relative_to(dependency, repo)
                if dependency.suffix.lower() in {".bicep", ".bicepparam"}:
                    pending.append(dependency)
                else:
                    if not dependency.is_file():
                        raise ValueError(f"dependency does not exist: {relative_to(dependency, repo)}")
                    closure.add(relative_to(dependency, repo))
    closure.add(GUARD_PATH.as_posix())
    try:
        script_prefix = relative_to(script_dir.resolve(strict=False), repo).rstrip("/") + "/"
    except ValueError:
        raise ValueError("scripts directory is outside the repository root") from None
    return closure | {script_prefix}


def is_dependency(path: str, closure: set[str]) -> bool:
    return path in closure or any(item.endswith("/") and path.startswith(item) for item in closure)


def fail(payload: dict[str, object], message: str) -> int:
    print(message, file=sys.stderr)
    print(json.dumps(payload, sort_keys=True), file=sys.stderr)
    return EXIT_STALE


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--entrypoint", required=True, help="main.bicep or resources.bicep")
    parser.add_argument("--parameters", help="bicepparam selected for the deployment")
    parser.add_argument("--base-ref", default="origin/main")
    parser.add_argument("--apply", action="store_true", help="enforce fail-closed base-ref semantics")
    parser.add_argument("--require-fresh-fetch", action="store_true")
    parser.add_argument("--allow-offline-no-origin", action="store_true")
    return parser.parse_args()


def fetch_base_ref(repo: Path, base_ref: str) -> tuple[str, str | None]:
    remotes = git(repo, "remote").stdout.splitlines()
    remote: str | None = None
    branch: str | None = None

    if base_ref.startswith("refs/remotes/"):
        remote_ref = base_ref.removeprefix("refs/remotes/")
        remote, separator, branch = remote_ref.partition("/")
        if not separator or not remote or not branch:
            return base_ref, f"Cannot parse remote base ref {base_ref!r}; refusing stale checkout state."
    elif "/" in base_ref and not base_ref.startswith(("refs/heads/", "refs/tags/")):
        remote, separator, branch = base_ref.partition("/")
        if not separator or not remote or not branch:
            return base_ref, f"Cannot parse remote base ref {base_ref!r}; refusing stale checkout state."
    else:
        branch = base_ref.removeprefix("refs/heads/")
        if "origin" in remotes:
            remote = "origin"
        elif len(remotes) == 1:
            remote = remotes[0]
        else:
            return base_ref, (
                f"Cannot select a configured remote for local base ref {base_ref!r}; "
                "refusing stale checkout state."
            )

    if remote is None or branch is None or not branch:
        return base_ref, f"Cannot parse base ref {base_ref!r}; refusing stale checkout state."

    remote_url = git(repo, "remote", "get-url", remote, check=False)
    if remote_url.returncode != 0:
        return base_ref, f"silent-git-fetch-failure-stale-data: could not resolve remote {remote!r}."
    remote_value = remote_url.stdout.strip()
    local_remote = remote_value.lower().startswith("file://")
    if not local_remote:
        remote_path = Path(remote_value).expanduser()
        if not remote_path.is_absolute():
            remote_path = repo / remote_path
        local_remote = remote_path.exists()

    safe_git_value = os.environ.get("SAFE_GIT_PY")
    safe_git = Path(safe_git_value) if safe_git_value else None
    if safe_git is None or not safe_git.is_file():
        fallback_safe_git = Path.home() / ".copilot-tools" / "bin" / "safe-git.py"
        safe_git = fallback_safe_git if fallback_safe_git.is_file() else None

    agent_runtime = any(
        os.environ.get(key)
        for key in ("COPILOT_AGENT_MODEL", "CLAUDECODE", "CODEX_SANDBOX", "GEMINI_CLI")
    )
    if not local_remote and safe_git is not None:
        command = [
            sys.executable,
            str(safe_git),
            "--repo",
            str(repo),
            *(
                ["--identity", identity]
                if (identity := os.environ.get("SAFE_GIT_IDENTITY"))
                else []
            ),
            "--",
            "fetch",
            "--quiet",
            remote,
            f"+refs/heads/{branch}:refs/remotes/{remote}/{branch}",
        ]
    else:
        if not local_remote and agent_runtime:
            return base_ref, "Agent network Git requires safe-git.py; refusing raw network fetch"
        command = [
            "git",
            "--no-pager",
            "-C",
            str(repo),
            "-c",
            "credential.interactive=never",
            "-c",
            "core.askPass=",
            "fetch",
            "--quiet",
            remote,
            f"+refs/heads/{branch}:refs/remotes/{remote}/{branch}",
        ]
    try:
        fetched = subprocess.run(
            command,
            check=False,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=non_interactive_env(),
            timeout=60,
        )
    except (OSError, subprocess.TimeoutExpired):
        return base_ref, f"silent-git-fetch-failure-stale-data: could not fetch {remote}/{branch}."
    if fetched.returncode != 0:
        return base_ref, f"silent-git-fetch-failure-stale-data: could not fetch {remote}/{branch}."
    return f"refs/remotes/{remote}/{branch}", None


def main() -> int:
    args = parse_args()
    entrypoint = Path(args.entrypoint).resolve(strict=False)
    parameters = Path(args.parameters).resolve(strict=False) if args.parameters else None
    try:
        repo = Path(git(entrypoint.parent, "rev-parse", "--show-toplevel").stdout.strip()).resolve()
        relative_to(entrypoint, repo)
        if parameters is not None:
            relative_to(parameters, repo)
        closure = dependency_closure(
            repo, [entrypoint] + ([parameters] if parameters else []), entrypoint.parent / "scripts"
        )
    except (OSError, subprocess.CalledProcessError, ValueError) as exc:
        return fail({"status": "error", "error": str(exc)}, f"Branch guard could not inspect dependencies: {exc}")

    strict = args.apply or args.require_fresh_fetch
    offline = args.allow_offline_no_origin
    effective_ref = args.base_ref
    if strict and not offline:
        effective_ref, fetch_error = fetch_base_ref(repo, args.base_ref)
        if fetch_error is not None:
            return fail(
                {"status": "fetch-failure", "base_ref": args.base_ref, "error": fetch_error},
                fetch_error,
            )

        shallow = git(repo, "rev-parse", "--is-shallow-repository", check=False)
        if shallow.returncode != 0 or shallow.stdout.strip() == "true":
            return fail(
                {"status": "incomplete-history", "base_ref": args.base_ref},
                "Shallow repository cannot prove transitive branch freshness; convert to a full clone before applying",
            )

    base = git(repo, "rev-parse", "--verify", f"{effective_ref}^{{commit}}", check=False)
    if base.returncode != 0:
        payload = {"status": "missing-base-ref", "base_ref": args.base_ref}
        if strict and not offline:
            return fail(payload, f"Base ref {args.base_ref!r} is missing; refusing an apply without fresh checkout state.")
        payload["allowed"] = True
        print(json.dumps(payload, sort_keys=True))
        return 0

    merge_base = git(repo, "merge-base", "HEAD", effective_ref, check=False)
    if merge_base.returncode != 0:
        return fail(
            {"status": "incomplete-history", "base_ref": args.base_ref},
            f"Cannot establish a common ancestor between HEAD and {effective_ref!r}; refusing stale checkout state.",
        )

    mb = merge_base.stdout.strip()
    net_diff = git(repo, "diff", "--name-only", "-z", mb, effective_ref)
    net_paths = [path.replace("\\", "/") for path in net_diff.stdout.split("\0") if path]
    matched_paths = sorted(path for path in net_paths if is_dependency(path, closure))
    if not matched_paths:
        print(json.dumps({"status": "fresh", "base_ref": args.base_ref, "behind_commits": []}, sort_keys=True))
        return 0

    log_args = [
        "log",
        "--reverse",
        "--first-parent",
        "--format=%H%x00%ct%x00%s",
        f"HEAD..{effective_ref}",
        "--",
        *matched_paths,
    ]
    commit_log = git(repo, *log_args)
    if not commit_log.stdout.strip():
        log_args.remove("--first-parent")
        commit_log = git(repo, *log_args)

    stale_commits: list[dict[str, object]] = []
    for record in commit_log.stdout.rstrip("\n").splitlines():
        metadata = record.split("\0")
        stale_commits.append(
            {
                "commit": metadata[0],
                "timestamp": int(metadata[1]),
                "subject": metadata[2],
                "touched_dependencies": matched_paths,
            }
        )

    payload = {
        "status": "stale",
        "base_ref": args.base_ref,
        "dependencies": sorted(path for path in closure if not path.endswith("/")),
        "behind_commits": stale_commits,
    }
    return fail(payload, "Current checkout is stale for this stack; update it before applying.")


if __name__ == "__main__":
    raise SystemExit(main())
