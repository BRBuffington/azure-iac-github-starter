#!/usr/bin/env python3
"""Guard the spoke stack's ARM what-if preview and check visible CIDR allocations."""

from __future__ import annotations

import argparse
import ipaddress
import json
import re
import sys
from pathlib import Path

VNET = "microsoft.network/virtualnetworks"
SUBNET = f"{VNET}/subnets"
RG = "microsoft.resources/resourcegroups"
FOUNDRY = tuple(map(ipaddress.ip_network, ("172.30.0.0/16", "172.31.0.0/16", "192.168.0.0/24")))
ADDRESS = re.compile(r"(?:^|\.)(?:addressprefix(?:es)?|allocatedaddressprefixes)(?:\[|\.|$)")
INLINE = re.compile(r"^properties\.subnets(?:\[(.*?)\])?(?:\.|$)")
COSMETIC = ("etag", "properties.provisioningstate", "systemdata", "tags.datemodified")


def resource_type(resource_id):
    _, sep, tail = resource_id.lower().rstrip("/").rpartition("/providers/")
    if not sep:
        return RG if re.fullmatch(r"/subscriptions/[^/]+/resourcegroups/[^/]+", tail) else ""
    parts = tail.split("/")
    return "/".join([parts[0], *parts[1::2]])


def address_values(node, selected=False):
    if isinstance(node, dict):
        for key, value in node.items():
            key = key.lower()
            if ADDRESS.match(key) or key in {"properties", "addressspace", "ipampoolprefixallocations"}:
                yield from address_values(value, bool(ADDRESS.match(key)))
    elif isinstance(node, list):
        for item in node:
            yield from address_values(item, selected)
    elif selected and node is not None:
        yield str(node)


def is_agent(subnet):
    return any("agent" in str(subnet.get(k, "")).lower() for k in ("name", "id", "resourceId"))


def delta_items(deltas, parent=""):
    for item in deltas:
        path = item["path"].lower()
        if parent and not (path.startswith(parent) or path.startswith(("properties.subnets", "properties.addressspace"))):
            path = parent + ("" if path.startswith("[") else ".") + path
        yield path, item.get("after")
        yield from delta_items(item.get("children") or [], path)


def cidr_candidates(change, arm_type, resource_id):
    after = change.get("after") or {}
    deltas = list(delta_items(change.get("delta") or []))
    if arm_type == SUBNET:
        agent = "agent" in resource_id.lower() or is_agent(after)
        yield from ((value, agent) for value in address_values(after))
        for path, value in deltas:
            yield from ((cidr, agent) for cidr in address_values(value, bool(ADDRESS.search(path))))
        return

    properties = after.get("properties") or {}
    yield from ((cidr, False) for cidr in address_values(properties.get("addressSpace")))
    subnets = properties.get("subnets") or []
    agents = {str(i): is_agent(s) for i, s in enumerate(subnets)}
    for subnet in subnets:
        yield from ((cidr, is_agent(subnet)) for cidr in address_values(subnet))
    for path, value in deltas:
        match = re.fullmatch(r"properties\.subnets\[(\d+)\]\.(?:name|id)", path)
        if match and isinstance(value, str):
            index = match[1]
            agents[index] = agents.get(index, False) or "agent" in value.lower()
    for path, value in deltas:
        if path.startswith("properties.addressspace"):
            yield from ((cidr, False) for cidr in address_values(value, bool(ADDRESS.search(path))))
        elif path == "properties" and isinstance(value, dict):
            yield from cidr_candidates({"after": {"properties": value}}, arm_type, resource_id)
        elif match := INLINE.match(path):
            index = match[1] or ""
            nodes = value if isinstance(value, list) else [value]
            for node in nodes:
                agent = "agent" in index or agents.get(index, False) or isinstance(node, dict) and is_agent(node)
                yield from ((cidr, agent) for cidr in address_values(node, bool(ADDRESS.search(path))))


def check_cidr(value, agent, reserved, approved):
    try:
        network = ipaddress.ip_network(value, strict=False)
    except ValueError:
        yield "invalid_network_cidr"
        return
    if agent and any(network.overlaps(block) for block in FOUNDRY):
        yield "foundry_agent_reserved_cidr"
    if any(network.overlaps(block) for block in reserved):
        yield "reserved_cidr_overlap"
    if approved and (network.version != approved.version or not network.subnet_of(approved)):
        yield "cidr_outside_approved_supernet"


def evaluate_whatif(raw_json, *, allow_vnet_create=False, allow_rg_create=False,
                    fail_on_delete=False, fail_on_drift=False, approved_supernet=None, reserved_cidrs=()):
    violations, material = [], []
    unsupported = cosmetic = 0
    try:
        payload = json.loads(raw_json)
        if payload.get("status", "Succeeded") != "Succeeded" or payload.get("error"):
            raise ValueError("ARM what-if did not succeed")
        if not isinstance(payload["changes"], list):
            raise ValueError("Expected a changes list")
        approved = ipaddress.ip_network(approved_supernet, strict=False) if approved_supernet else None
        reserved = tuple(ipaddress.ip_network(cidr, strict=False) for cidr in reserved_cidrs)
        for change in payload["changes"]:
            kind, resource_id = change["changeType"], change["resourceId"]
            if not isinstance(resource_id, str) or not resource_id.startswith("/"):
                raise ValueError("Missing or invalid resource ID")
            arm_type = resource_type(resource_id)
            entry = {"resourceId": resource_id, "resourceType": arm_type, "changeType": kind}
            if kind == "Unsupported":
                unsupported += 1
                if arm_type in {RG, VNET, SUBNET} or fail_on_drift:
                    violations.append(dict(entry, rule="unsupported_whatif_change"))
                continue
            if kind not in {"Create", "Delete", "Modify", "Deploy", "Ignore", "NoChange"}:
                raise ValueError(f"Unexpected change type: {kind}")
            if arm_type == SUBNET and kind == "Deploy":
                violations.append(dict(entry, rule="unsupported_whatif_change"))
            if arm_type in {VNET, SUBNET} and kind != "Delete":
                for value, agent in sorted(set(cidr_candidates(change, arm_type, resource_id))):
                    for rule in check_cidr(value, agent, reserved, approved):
                        violations.append(dict(entry, rule=rule, cidr=value))
            if kind in {"Ignore", "NoChange"}:
                continue
            deltas = [d["path"].lower() for d in change.get("delta") or []]
            if kind == "Modify" and deltas and all(is_cosmetic(p) for p in deltas):
                cosmetic += 1
                continue
            material.append(entry)
            allow_create = {VNET: allow_vnet_create, RG: allow_rg_create}
            if arm_type in allow_create and (kind == "Delete" or kind == "Create" and not allow_create[arm_type]):
                violations.append(dict(entry, rule="protected_rg_or_vnet_lifecycle"))
            if arm_type == VNET and (kind == "Deploy" or kind == "Modify" and (
                not deltas or any(not (is_cosmetic(p) or INLINE.match(p)) for p in deltas)
            )):
                violations.append(dict(entry, rule="protected_parent_vnet_modify"))
            if fail_on_delete and kind == "Delete":
                violations.append(dict(entry, rule="unexpected_resource_delete"))
    except (AttributeError, KeyError, TypeError, ValueError) as exc:
        return {"error": "invalid_whatif_or_cidr_input", "detail": str(exc)}
    if fail_on_drift and material:
        violations.append({"rule": "material_drift_detected"})
    result = dict(material_count=len(material), cosmetic_count=cosmetic, unsupported_count=unsupported,
                  material_changes=material)
    return dict(result, error="whatif_guard_blocked", violations=violations) if violations else dict(result, ok=True)


def is_cosmetic(path):
    return any(path == prefix or path.startswith(prefix + ".") for prefix in COSMETIC)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", type=Path, help="What-if JSON file (defaults to stdin)")
    parser.add_argument("--reserved-cidrs-file", type=Path, help="JSON array or line-delimited CIDRs")
    parser.add_argument("--approved-supernet")
    for name in ("allow-vnet-create", "allow-rg-create", "fail-on-delete", "fail-on-drift"):
        parser.add_argument(f"--{name}", action="store_true")
    args = vars(parser.parse_args())
    try:
        raw = args.pop("input")
        path = args.pop("reserved_cidrs_file")
        reserved = []
        if path:
            text = path.read_text(encoding="utf-8-sig")
            if path.suffix.lower() == ".json" or text.lstrip().startswith("["):
                reserved = json.loads(text)
                if not isinstance(reserved, list) or any(not isinstance(cidr, str) for cidr in reserved):
                    raise ValueError("Expected a JSON array of CIDR strings")
            else:
                reserved = [cidr for line in text.splitlines() if (cidr := line.partition("#")[0].strip())]
        result = evaluate_whatif(raw.read_text(encoding="utf-8-sig") if raw else sys.stdin.read(),
                                 reserved_cidrs=reserved, **args)
    except (OSError, ValueError) as exc:
        result = {"error": "invalid_whatif_or_cidr_input", "detail": str(exc)}
    blocked = "error" in result
    print(json.dumps(result, indent=2), file=sys.stderr if blocked else sys.stdout)
    return int(blocked)


if __name__ == "__main__":
    raise SystemExit(main())
