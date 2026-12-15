#!/usr/bin/env python3
"""Fail closed unless a what-if predicts only Container App creates or updates."""

import argparse
import json
import re
import sys
from pathlib import Path

RG_ID_PATTERN = r"/subscriptions/[^/]+/resourcegroups/[^/]+"
APP_ID = re.compile(
    rf"(?P<rg>{RG_ID_PATTERN})/providers/microsoft\.app/containerapps/[^/]+",
    re.IGNORECASE,
)


def evaluate_whatif(raw_json: str, *, fail_on_drift: bool = False, owned_rg_id: str | None = None) -> dict:
    violations, material = [], []
    try:
        payload = json.loads(raw_json)
        if not isinstance(payload, dict):
            raise ValueError("Expected a what-if result object.")
        if payload.get("status", "Succeeded") != "Succeeded" or payload.get("error"):
            raise ValueError("Expected a successful what-if result.")
        if not isinstance(payload.get("changes"), list):
            raise ValueError("Expected a changes array.")
        if owned_rg_id is not None:
            if not re.fullmatch(RG_ID_PATTERN, owned_rg_id, re.IGNORECASE):
                raise ValueError("Expected an ARM resource group ID for --owned-rg-id.")
            owned_rg_id = owned_rg_id.lower()
        for change in payload["changes"]:
            resource_id, kind = change["resourceId"], change["changeType"]
            if not isinstance(resource_id, str) or not resource_id or not isinstance(kind, str):
                raise ValueError("A change must have a resource ID and change type.")
            if kind in {"Ignore", "NoChange"}:
                continue
            entry = {"resourceId": resource_id, "changeType": kind}
            material.append(entry)
            app_match = APP_ID.fullmatch(resource_id)
            if not app_match:
                violations.append(dict(entry, rule="unauthorized_plane2_resource_type"))
            elif owned_rg_id is not None and app_match["rg"].lower() != owned_rg_id:
                violations.append(dict(entry, rule="foreign_resource_group"))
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
    parser.add_argument("--owned-rg-id", help="Allow material changes only to Container Apps in this ARM resource group")
    parser.add_argument("--fail-on-delete", action="store_true", help="Compatibility flag; deletes are always blocked")
    parser.add_argument("--fail-on-drift", action="store_true", help="Block all material changes")
    args = parser.parse_args()
    try:
        raw = args.input.read_text(encoding="utf-8-sig") if args.input else sys.stdin.read()
        result = evaluate_whatif(raw.lstrip("\ufeff"), fail_on_drift=args.fail_on_drift, owned_rg_id=args.owned_rg_id)
    except (OSError, UnicodeError) as exc:
        result = {"ok": False, "error": "whatif_guard_blocked",
                  "violations": [{"rule": "invalid_whatif_input", "detail": str(exc)}]}
    print(json.dumps(result))
    return 0 if result["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
