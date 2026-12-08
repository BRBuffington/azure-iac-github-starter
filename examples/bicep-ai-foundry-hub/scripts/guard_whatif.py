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
import ipaddress
import json
import re
import sys
from collections.abc import Sequence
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


# Delta paths can address a whole prefix array or one of its elements.
_PREFIX_PATH = re.compile(r"(?:^|\.)addressprefix(?:es)?(?:\[[^\]]*\])?$")
_INLINE_SUBNET_PATH = re.compile(r"(?:^|\.)subnets\[([^\]]+)\]")
_VNET = "microsoft.network/virtualnetworks"
_SUBNET = f"{_VNET}/subnets"
_FOUNDRY_RESERVED = tuple(map(ipaddress.ip_network, ("172.30.0.0/16", "172.31.0.0/16", "192.168.0.0/24")))


def _cidr(value, *, strict=True):
    if not isinstance(value, str) or "/" not in value:
        raise ValueError(f"Expected a CIDR string, got {value!r}")
    return ipaddress.ip_network(value.strip(), strict=strict)


def _agent_subnet(node):
    return isinstance(node, dict) and any(
        key.lower() in {"name", "id", "resourceid"} and "agent" in str(value).lower()
        for key, value in node.items()
    )


def _prefixes(node, agent=False, selected=False):
    if isinstance(node, dict):
        for key, value in node.items():
            key = key.lower()
            if key == "subnets" and isinstance(value, list):
                for subnet in value:
                    yield from _prefixes(subnet, _agent_subnet(subnet))
            elif key in {"properties", "addressspace"} or _PREFIX_PATH.fullmatch(key):
                yield from _prefixes(value, agent, bool(_PREFIX_PATH.fullmatch(key)))
    elif isinstance(node, list):
        for item in node:
            yield from _prefixes(item, agent, selected)
    elif selected and node is not None:
        yield str(node), agent


def _delta_entries(deltas, parent=""):
    for item in deltas if isinstance(deltas, list) else ():
        if not isinstance(item, dict):
            continue
        path = str(item.get("path") or "").strip().lower()
        if parent and path != parent and not path.startswith((parent + ".", parent + "[")):
            path = parent + ("" if path.startswith("[") else ".") + path
        yield path, item.get("after"), item.get("before")
        yield from _delta_entries(item.get("children"), path)


def _cidr_candidates(change, deltas, arm_type, resource_id):
    after = change.get("after")
    items = list(_delta_entries(deltas))
    agent = arm_type == _SUBNET and (
        "agent" in resource_id.lower() or _agent_subnet(after)
        or any(p in {"name", "id", "resourceid"} and "agent" in str(v).lower() for p, v, _ in items)
    )
    yield from _prefixes(after, agent)
    agent_indices = set()
    # ARM may emit an indexed prefix without a subnet name in the same delta.
    for state in (change.get("before"), after):
        if isinstance(state, dict):
            props = state.get("properties", state)
            subnets = props.get("subnets") if isinstance(props, dict) else None
            if isinstance(subnets, list):
                agent_indices.update(str(i) for i, s in enumerate(subnets) if _agent_subnet(s))
    for path, value, before in items:
        if (match := _INLINE_SUBNET_PATH.search(path)) and (
            _agent_subnet(value) or _agent_subnet(before)
            or path.endswith((".name", ".id", ".resourceid")) and "agent" in str(value or before).lower()
        ):
            agent_indices.add(match[1])
    for path, value, _ in items:
        match = _INLINE_SUBNET_PATH.search(path)
        inline_agent = bool(match and ("agent" in match[1] or match[1] in agent_indices))
        selected = bool(_PREFIX_PATH.search(path))
        if selected or not path or path.endswith(("properties", "addressspace", "subnets")) or match:
            if path.endswith("subnets") and isinstance(value, list):
                value = {"subnets": value}
            yield from _prefixes(value, agent or inline_agent or bool(match and _agent_subnet(value)), selected)


def _cidr_rules(value, agent, approved, reserved):
    try:
        network = _cidr(value, strict=False)
    except ValueError:
        yield "invalid_network_cidr"
        return
    if agent and any(network.overlaps(block) for block in _FOUNDRY_RESERVED):
        yield "foundry_agent_reserved_cidr"
    if any(network.overlaps(block) for block in reserved):
        yield "reserved_cidr_overlap"
    if approved is not None and (network.version != approved.version or not network.subnet_of(approved)):
        yield "cidr_outside_approved_supernet"


def _load_reserved_cidrs(path):
    text = path.read_text(encoding="utf-8-sig")
    if path.suffix.lower() == ".json" or text.lstrip().startswith("["):
        cidrs = json.loads(text)
        if not isinstance(cidrs, list):
            raise ValueError("Expected a JSON array of CIDR strings")
        return cidrs
    return [cidr for line in text.splitlines() if (cidr := line.partition("#")[0].strip())]


def evaluate_whatif(
    raw_json: str,
    *,
    forbid_rg_vnet_mutations: bool = True,
    allow_rg_create: bool = False,
    fail_on_delete: bool = False,
    fail_on_drift: bool = False,
    approved_supernet: str | None = None,
    reserved_cidrs: Sequence[str] = (),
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

    try:
        approved = _cidr(approved_supernet) if approved_supernet is not None else None
        reserved = tuple(_cidr(value) for value in reserved_cidrs)
    except (TypeError, ValueError) as exc:
        return {"error": "invalid_cidr_config", "detail": str(exc)}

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

        if arm_type in {_VNET, _SUBNET} and change_type in {"Create", "Modify"}:
            candidates = _cidr_candidates(change, deltas, arm_type, resource_id)
            for cidr, rule in sorted({
                (cidr, rule) for cidr, agent in candidates for rule in _cidr_rules(cidr, agent, approved, reserved)
            }):
                violations.append({
                    "resourceId": resource_id, "resourceType": arm_type, "changeType": change_type,
                    "rule": rule, "cidr": cidr,
                })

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
    parser.add_argument("--approved-supernet", help="Require visible network CIDRs to fit within this CIDR.")
    parser.add_argument("--reserved-cidrs-file", type=Path, help="JSON array or # commentable CIDR lines.")
    args = parser.parse_args(argv)
    try:
        reserved_cidrs = _load_reserved_cidrs(args.reserved_cidrs_file) if args.reserved_cidrs_file else ()
    except (OSError, ValueError) as exc:
        print(json.dumps({"error": "invalid_cidr_config", "detail": str(exc)}, indent=2), file=sys.stderr)
        return 1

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
        approved_supernet=args.approved_supernet,
        reserved_cidrs=reserved_cidrs,
    )
    if "error" in result:
        print(json.dumps(result, indent=2), file=sys.stderr)
        return 1

    print(json.dumps(result, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
