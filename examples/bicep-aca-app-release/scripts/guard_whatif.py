#!/usr/bin/env python3
"""Fail closed unless a what-if predicts only Container App creates or updates."""

import argparse
import json
import re
import sys
from pathlib import Path

APP_ID = re.compile(
    r"/subscriptions/[^/]+/resourcegroups/[^/]+/providers/microsoft\.app/containerapps/[^/]+",
    re.IGNORECASE,
)


def evaluate_whatif(raw_json: str, *, fail_on_drift: bool = False) -> dict:
    violations, material = [], []
    try:
        payload = json.loads(raw_json)
        if not isinstance(payload, dict) or payload.get("status", "Succeeded") != "Succeeded":
            raise ValueError("Expected a successful what-if result.")
        if not isinstance(payload.get("changes"), list):
            raise ValueError("Expected a changes array.")
        for change in payload["changes"]:
            resource_id, kind = change["resourceId"], change["changeType"]
            if not isinstance(resource_id, str) or not resource_id or not isinstance(kind, str):
                raise ValueError("A change must have a resource ID and change type.")
            if kind in {"Ignore", "NoChange"}:
                continue
            entry = {"resourceId": resource_id, "changeType": kind}
            material.append(entry)
            if not APP_ID.fullmatch(resource_id):
                violations.append(dict(entry, rule="unauthorized_plane2_resource_type"))
            if kind == "Delete":
                violations.append(dict(entry, rule="unexpected_resource_delete"))
            elif kind not in {"Create", "Modify"}:
                violations.append(dict(entry, rule="unsupported_whatif_change"))
    except (ValueError, KeyError, TypeError) as exc:
        violations.append({"rule": "invalid_whatif_input", "detail": str(exc)})
    if fail_on_drift and material:
        violations.append({"rule": "material_drift_detected"})
    result = {"ok": not violations, "material_changes": material}
    if violations:
        result.update(error="whatif_guard_blocked", violations=violations)
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", type=Path, help="What-if JSON file; default: standard input")
    parser.add_argument("--fail-on-delete", action="store_true", help="Compatibility flag; deletes are always blocked")
    parser.add_argument("--fail-on-drift", action="store_true", help="Block all material changes")
    args = parser.parse_args()
    try:
        raw = args.input.read_text(encoding="utf-8-sig") if args.input else sys.stdin.read()
        result = evaluate_whatif(raw.lstrip("\ufeff"), fail_on_drift=args.fail_on_drift)
    except (OSError, UnicodeError) as exc:
        result = {"ok": False, "error": "whatif_guard_blocked",
                  "violations": [{"rule": "invalid_whatif_input", "detail": str(exc)}]}
    print(json.dumps(result))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
