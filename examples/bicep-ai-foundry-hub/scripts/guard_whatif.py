#!/usr/bin/env python3
"""Fail-closed ARM what-if safety & drift classifier for Functional Foundry Hub Bicep Stacks.

Enforces two deterministic stdlib-only gates:
1. Network/RG Boundary Guard (always enforced; `--allow-rg-create` permits RG
   creation only for subscription-scoped `main.bicep`):
   Aborts if `az deployment group/sub what-if --no-pretty-print` proposes
   `Create` or `Delete` on `Microsoft.Resources/resourceGroups` or
   `Microsoft.Network/virtualNetworks`, or proposes non-cosmetic parent VNet
   property modifications outside `properties.subnets` (while permitting child
   `Microsoft.Network/virtualNetworks/subnets` writes).
2. Unexpected-Destroy, Unexpanded-Unsupported & Drift Gate (`--fail-on-delete`,
   `--fail-on-drift`):
   Separates material resource deltas from known ARM read-only/etag noise and
   surfaces `unsupported_count` explicitly rather than treating unexpanded
   `Unsupported` entries as verified no-ops.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any

_PROTECTED_TOP_TYPES = frozenset(
    {
        "microsoft.resources/resourcegroups",
        "microsoft.network/virtualnetworks",
    }
)
_COSMETIC_PATH_PREFIXES = (
    "etag",
    "properties.provisioningstate",
    "systemdata",
    "tags.datemodified",
)


def extract_resource_type(resource_id: str) -> str:
    """Resolve the ARM resource type from a resource ID (including RG-root IDs)."""
    cleaned = (resource_id or "").strip().rstrip("/")
    if re.fullmatch(r"/subscriptions/[^/]+/resourceGroups/[^/]+", cleaned, re.IGNORECASE):
        return "microsoft.resources/resourcegroups"
    providers_idx = cleaned.lower().rfind("/providers/")
    if providers_idx == -1:
        return ""
    tail = cleaned[providers_idx + len("/providers/") :]
    segments = [seg for seg in tail.split("/") if seg]
    if len(segments) < 2:
        return ""
    namespace = segments[0]
    type_parts = [segments[idx] for idx in range(1, len(segments), 2)]
    return f"{namespace}/{'/'.join(type_parts)}".lower()


def _is_cosmetic_delta(delta: dict[str, Any]) -> bool:
    path = str(delta.get("path") or "").strip().lower()
    return any(path == prefix or path.startswith(f"{prefix}.") for prefix in _COSMETIC_PATH_PREFIXES)


def _is_allowed_vnet_child_subnet_delta(delta: dict[str, Any]) -> bool:
    path = str(delta.get("path") or "").strip().lower()
    return _is_cosmetic_delta(delta) or path == "properties.subnets" or path.startswith("properties.subnets[")


def evaluate_whatif(
    raw_json: str,
    *,
    forbid_rg_vnet_mutations: bool = True,
    allow_rg_create: bool = False,
    fail_on_delete: bool = False,
    fail_on_drift: bool = False,
) -> dict[str, Any]:
    if not raw_json or not raw_json.strip():
        return {"error": "empty_whatif_payload", "detail": "what-if JSON input was empty."}
    try:
        payload = json.loads(raw_json)
    except json.JSONDecodeError as exc:
        return {"error": "invalid_whatif_json", "detail": str(exc)}

    if not isinstance(payload, dict) or not isinstance(payload.get("changes"), list):
        return {
            "error": "unexpected_whatif_envelope",
            "detail": "Expected top-level object containing a 'changes' list.",
        }
    if payload.get("status", "Succeeded") != "Succeeded" or payload.get("error"):
        return {
            "error": "whatif_operation_failed",
            "detail": json.dumps(payload.get("error") or payload.get("status")),
        }

    violations: list[dict[str, str]] = []
    material_changes: list[dict[str, Any]] = []
    cosmetic_count = 0
    unsupported_count = 0

    for idx, change in enumerate(payload["changes"]):
        if not isinstance(change, dict):
            return {
                "error": "unexpected_whatif_change_entry",
                "detail": f"changes[{idx}] must be an object.",
            }
        change_type = str(change.get("changeType") or "").strip()
        resource_id = str(change.get("resourceId") or "").strip()
        if not change_type or not resource_id:
            return {
                "error": "unexpected_whatif_change_entry",
                "detail": f"changes[{idx}] is missing non-empty changeType or resourceId.",
            }
        arm_type = extract_resource_type(resource_id)
        deltas = change.get("delta") if isinstance(change.get("delta"), list) else []

        if change_type in {"Ignore", "NoChange"}:
            continue
        if change_type == "Unsupported":
            unsupported_count += 1
            continue

        if change_type == "Modify" and deltas and all(
            isinstance(d, dict) and _is_cosmetic_delta(d) for d in deltas
        ):
            cosmetic_count += 1
            continue

        entry = {
            "resourceId": resource_id,
            "resourceType": arm_type,
            "changeType": change_type,
        }
        material_changes.append(entry)

        is_allowed_rg_create = (
            allow_rg_create
            and arm_type == "microsoft.resources/resourcegroups"
            and change_type == "Create"
        )
        if forbid_rg_vnet_mutations and arm_type in _PROTECTED_TOP_TYPES:
            if change_type in {"Create", "Delete"} and not is_allowed_rg_create:
                violations.append(
                    {
                        "rule": "protected_rg_or_vnet_lifecycle",
                        "changeType": change_type,
                        "resourceType": arm_type,
                        "resourceId": resource_id,
                    }
                )
            elif (
                arm_type == "microsoft.network/virtualnetworks"
                and change_type == "Modify"
                and (not deltas or not all(isinstance(d, dict) and _is_allowed_vnet_child_subnet_delta(d) for d in deltas))
            ):
                violations.append(
                    {
                        "rule": "protected_parent_vnet_modify",
                        "changeType": change_type,
                        "resourceType": arm_type,
                        "resourceId": resource_id,
                    }
                )
        if fail_on_delete and change_type == "Delete":
            violations.append(
                {
                    "rule": "unexpected_resource_delete",
                    "changeType": change_type,
                    "resourceType": arm_type,
                    "resourceId": resource_id,
                }
            )

    if fail_on_drift and material_changes:
        violations.append(
            {
                "rule": "material_drift_detected",
                "changeType": "Drift",
                "resourceType": "multiple",
                "resourceId": f"{len(material_changes)} resource(s)",
            }
        )

    if violations:
        return {
            "error": "whatif_guard_blocked",
            "detail": f"{len(violations)} policy violation(s) in ARM what-if preview.",
            "violations": violations,
            "material_count": len(material_changes),
            "cosmetic_count": cosmetic_count,
            "unsupported_count": unsupported_count,
            "material_changes": material_changes,
        }

    return {
        "ok": True,
        "material_count": len(material_changes),
        "cosmetic_count": cosmetic_count,
        "unsupported_count": unsupported_count,
        "material_changes": material_changes,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", help="Path to what-if JSON file (defaults to stdin).")
    parser.add_argument(
        "--allow-rg-create",
        action="store_true",
        help="Allow Resource Group creation (use ONLY with subscription-scoped main.bicep).",
    )
    parser.add_argument(
        "--fail-on-delete",
        action="store_true",
        help="Block any Delete change unless explicitly reviewed and waived.",
    )
    parser.add_argument(
        "--fail-on-drift",
        action="store_true",
        help="Exit non-zero when any non-cosmetic change exists (for scheduled drift checks).",
    )
    args = parser.parse_args(argv)

    raw = (
        Path(args.input).read_text(encoding="utf-8")
        if args.input
        else sys.stdin.read()
    )
    result = evaluate_whatif(
        raw,
        forbid_rg_vnet_mutations=True,
        allow_rg_create=args.allow_rg_create,
        fail_on_delete=args.fail_on_delete,
        fail_on_drift=args.fail_on_drift,
    )
    if "error" in result:
        print(json.dumps(result, indent=2), file=sys.stderr)
        return 1

    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
