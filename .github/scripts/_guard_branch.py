#!/usr/bin/env python3
"""Fail closed when an apply would use code stale relative to the base ref."""

from __future__ import annotations

import argparse
import json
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
    re.compile(r"\bload(?:Text|Json)Content\s*\(\s*['\"]([^'\"]+)['\"]", re.IGNORECASE),
)


def git(repo: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        check=check,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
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


def touched_paths(repo: Path, commit: str) -> set[str]:
    process = git(repo, "diff-tree", "--no-commit-id", "--name-only", "-r", "-m", commit)
    return {line.replace("\\", "/") for line in process.stdout.splitlines() if line.strip()}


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

    base = git(repo, "rev-parse", "--verify", f"{args.base_ref}^{{commit}}", check=False)
    if base.returncode != 0:
        payload = {"status": "missing-base-ref", "base_ref": args.base_ref}
        strict = args.apply or args.require_fresh_fetch
        if strict and not args.allow_offline_no_origin:
            return fail(payload, f"Base ref {args.base_ref!r} is missing; refusing an apply without fresh checkout state.")
        payload["allowed"] = True
        print(json.dumps(payload, sort_keys=True))
        return 0

    commits = git(repo, "rev-list", "--reverse", f"HEAD..{args.base_ref}").stdout.splitlines()
    stale_commits: list[dict[str, object]] = []
    for commit in commits:
        paths = sorted(
            path
            for path in touched_paths(repo, commit)
            if not path.lower().endswith(".md") and is_dependency(path, closure)
        )
        if not paths:
            continue
        metadata = git(repo, "show", "-s", "--format=%H%x00%ct%x00%s", commit).stdout.rstrip("\n").split("\0")
        stale_commits.append(
            {
                "commit": metadata[0],
                "timestamp": int(metadata[1]),
                "subject": metadata[2],
                "touched_dependencies": paths,
            }
        )

    if stale_commits:
        payload = {
            "status": "stale",
            "base_ref": args.base_ref,
            "dependencies": sorted(path for path in closure if not path.endswith("/")),
            "behind_commits": stale_commits,
        }
        return fail(payload, "Current checkout is stale for this stack; update it before applying.")

    print(json.dumps({"status": "fresh", "base_ref": args.base_ref, "behind_commits": []}, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())