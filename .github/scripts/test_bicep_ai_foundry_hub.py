#!/usr/bin/env python3
"""Deterministic contract & outcome tests for `examples/bicep-ai-foundry-hub`."""

from __future__ import annotations

import json
import re
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
HUB_ROOT = REPO / "examples" / "bicep-ai-foundry-hub"
SPEC_ROOT = REPO / "features" / "bicep-ai-foundry-hub"


def _load_snapshot(filename: str) -> dict[str, list[dict]]:
    snapshot = json.loads((HUB_ROOT / "tests" / filename).read_text(encoding="utf-8"))
    by_type: dict[str, list[dict]] = {}
    for res in snapshot["predictedResources"]:
        by_type.setdefault(res["type"], []).append(res)
    return by_type


def test_agent_hub_production_snapshot_enforces_shared_stores_locks_and_split_rg_pes() -> None:
    by_type = _load_snapshot("hub01-eus2-prd.snapshot.json")

    foundry = by_type["Microsoft.CognitiveServices/accounts"][0]
    assert foundry["properties"]["publicNetworkAccess"] == "Disabled"
    assert foundry["properties"]["disableLocalAuth"] is True
    assert foundry["properties"]["allowProjectManagement"] is True
    assert foundry["tags"]["Department Name"] == "AI-CoE"
    injections = foundry["properties"]["networkInjections"]
    assert len(injections) == 1 and injections[0]["scenario"] == "agent", injections
    assert injections[0]["subnetArmId"].endswith("/subnets/snet-agent-ai-hub01-prd")
    assert injections[0]["useMicrosoftManagedNetwork"] is False

    search = by_type["Microsoft.Search/searchServices"][0]
    assert str(search["properties"]["publicNetworkAccess"]).casefold() == "disabled"
    assert search["properties"]["disableLocalAuth"] is True
    assert search["sku"]["name"] == "standard"
    assert search["properties"]["replicaCount"] == 2

    cosmos = by_type["Microsoft.DocumentDB/databaseAccounts"][0]
    assert cosmos["properties"]["publicNetworkAccess"] == "Disabled"
    assert cosmos["properties"]["disableLocalAuth"] is True
    assert cosmos["properties"]["disableKeyBasedMetadataWriteAccess"] is True
    assert cosmos["properties"]["locations"][0]["isZoneRedundant"] is True

    stg = by_type["Microsoft.Storage/storageAccounts"][0]
    assert stg["sku"]["name"] == "Standard_ZRS"
    assert stg["properties"]["publicNetworkAccess"] == "Disabled"
    assert stg["properties"]["allowSharedKeyAccess"] is False
    assert len(stg["name"]) == 24

    pes = by_type["Microsoft.Network/privateEndpoints"]
    assert len(pes) == 4
    for pe in pes:
        assert "/resourceGroups/rg-coe-ai-hub01-prd-eus2/" in pe["id"], pe["id"]

    locks = by_type.get("Microsoft.Authorization/locks", [])
    assert len(locks) >= 4


def test_agent_hub_dev_snapshot_carves_dedicated_agent_and_pe_subnets() -> None:
    by_type = _load_snapshot("hub01-eus2-dev.snapshot.json")
    subnets = {s["name"].rsplit("/", 1)[-1]: s for s in by_type["Microsoft.Network/virtualNetworks/subnets"]}
    assert set(subnets) == {"snet-pe-ai-hub01-dev", "snet-agent-ai-hub01-dev"}
    assert (
        subnets["snet-agent-ai-hub01-dev"]["properties"]["delegations"][0]["properties"]["serviceName"]
        == "Microsoft.App/environments"
    )
    assert "Microsoft.Authorization/locks" not in by_type


def test_gateway_hub_snapshot_omits_agent_subnet_and_agent_stores() -> None:
    by_type = _load_snapshot("gw01-eus2-prd.snapshot.json")

    foundry = by_type["Microsoft.CognitiveServices/accounts"][0]
    assert foundry["properties"]["publicNetworkAccess"] == "Disabled"
    assert foundry["properties"]["disableLocalAuth"] is True
    assert not foundry["properties"].get("networkInjections")

    deployments = by_type["Microsoft.CognitiveServices/accounts/deployments"]
    assert {d["name"].rsplit("/", 1)[-1] for d in deployments} == {"gpt-4.1", "gpt-4.1-mini"}
    assert all(d["sku"]["name"] == "DataZoneStandard" for d in deployments)

    assert "Microsoft.Search/searchServices" not in by_type
    assert "Microsoft.DocumentDB/databaseAccounts" not in by_type
    assert "Microsoft.Storage/storageAccounts" not in by_type

    pes = by_type["Microsoft.Network/privateEndpoints"]
    assert len(pes) == 1
    assert "/resourceGroups/rg-coe-ai-gw01-prd-eus2/" in pes[0]["id"]


def test_bicep_best_practices_and_client_sanitization() -> None:
    bicep_files = sorted(HUB_ROOT.rglob("*.bicep"))
    bicepparam_files = sorted(HUB_ROOT.rglob("*.bicepparam"))
    assert [p.name for p in (HUB_ROOT / "modules").glob("*.bicep")] == ["spoke-subnets.bicep"]

    non_null_bang_re = re.compile(r"[A-Za-z0-9_\])]\!(?=[.\s\],)])")
    for bf in bicep_files:
        content = bf.read_text(encoding="utf-8")
        assert "// ====" not in content, f"Unnecessary ASCII banner comment in {bf.name}"
        for match in re.finditer(
            r"^module\s+\w+\s+'[^']+'\s*=\s*(?:if\s*\([^)]*\)\s*)?(?:\[\s*for[^\n]*\{\n(?P<loop_indent>[ \t]+)|\{\n(?P<direct_indent>[ \t]+))",
            content,
            re.MULTILINE,
        ):
            prop_indent = match.group("loop_indent") or match.group("direct_indent")
            tail = content[match.end() - len(prop_indent) :]
            for raw_line in tail.splitlines():
                if raw_line.startswith(prop_indent) and not raw_line[len(prop_indent) :].startswith(" "):
                    prop = raw_line.strip()
                    if prop.startswith("}"):
                        break
                    assert not prop.startswith("name:"), (
                        f"Module declaration in {bf.name} sets redundant explicit `name:`:\n{raw_line}"
                    )
                elif not raw_line.startswith(prop_indent) and raw_line.strip().startswith("}"):
                    break
        for ln in content.splitlines():
            if not ln.lstrip().startswith("//"):
                assert not non_null_bang_re.search(ln), f"Avoid `!` non-null operator in {bf.name}: {ln}"

    for pf in bicepparam_files:
        assert "// ====" not in pf.read_text(encoding="utf-8")

    tracked_files = [
        p
        for root in (HUB_ROOT, SPEC_ROOT)
        for p in sorted(root.rglob("*"))
        if p.is_file() and p.suffix != ".pyc" and "__pycache__" not in p.parts
    ]
    lowered = "\n".join(p.read_text(encoding="utf-8") for p in tracked_files).casefold()
    for bad in ("med" + "star", "fu" + "ria", "over" + "lord", "10.116."):
        assert bad not in lowered, f"Forbidden customer identifier leaked: {bad}"

    hub_only = "\n".join(
        p.read_text(encoding="utf-8")
        for p in sorted(HUB_ROOT.rglob("*"))
        if p.is_file() and p.suffix != ".pyc" and "__pycache__" not in p.parts
    ).casefold()
    for internal_jargon in ("terraform", "tfvars", "tfstate", "z_locals", "z_variables", "hashicorp", "click-ops"):
        assert internal_jargon not in hub_only, f"Internal comparison jargon leaked: {internal_jargon}"


def main() -> None:
    test_agent_hub_production_snapshot_enforces_shared_stores_locks_and_split_rg_pes()
    test_agent_hub_dev_snapshot_carves_dedicated_agent_and_pe_subnets()
    test_gateway_hub_snapshot_omits_agent_subnet_and_agent_stores()
    test_bicep_best_practices_and_client_sanitization()
    print("Bicep AI Foundry hub contracts passed")


if __name__ == "__main__":
    main()
