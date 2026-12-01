#!/usr/bin/env python3
"""Deterministic contract & outcome tests for `examples/bicep-ai-workload-stamp`."""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
from types import ModuleType

REPO = Path(__file__).resolve().parents[2]
STAMP_ROOT = REPO / "examples" / "bicep-ai-workload-stamp"
SPEC_ROOT = REPO / "features" / "bicep-ai-workload-stamp"


def _load_guard_module() -> ModuleType:
    guard_path = STAMP_ROOT / "scripts" / "guard_whatif.py"
    spec = importlib.util.spec_from_file_location("guard_whatif", guard_path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_whatif_guard_fails_closed_on_malformed_or_failed_envelopes() -> None:
    guard = _load_guard_module()
    for bad_input, expected_code in (
        ("", "empty_whatif_payload"),
        ("   \n", "empty_whatif_payload"),
        ("{not-json", "invalid_whatif_json"),
        ("{}", "unexpected_whatif_envelope"),
        ('{"changes": "not-a-list"}', "unexpected_whatif_envelope"),
        ('{"status": "Failed", "changes": []}', "whatif_operation_failed"),
        ('{"status": "Succeeded", "changes": ["bad"]}', "unexpected_whatif_change_entry"),
        ('{"status": "Succeeded", "changes": [{"changeType": "Delete"}]}', "unexpected_whatif_change_entry"),
    ):
        res = guard.evaluate_whatif(bad_input)
        assert "error" in res and "ok" not in res, res
        assert res["error"] == expected_code, res


def test_whatif_guard_blocks_rg_and_vnet_lifecycle_while_allowing_child_subnets() -> None:
    guard = _load_guard_module()
    child_subnet_payload = json.dumps(
        {
            "status": "Succeeded",
            "changes": [
                {
                    "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-coe-automation-dev-eus2/providers/Microsoft.Network/virtualNetworks/vnet-coe-automation-dev-eus2/subnets/snet-pe-credentialing-dev",
                    "changeType": "Create",
                },
                {
                    "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-coe-automation-dev-eus2/providers/Microsoft.Network/virtualNetworks/vnet-coe-automation-dev-eus2",
                    "changeType": "Modify",
                    "delta": [{"path": "etag", "propertyChangeType": "Modify"}],
                },
            ],
        }
    )
    ok_res = guard.evaluate_whatif(child_subnet_payload)
    assert ok_res.get("ok") is True and "error" not in ok_res, ok_res
    assert ok_res["material_count"] == 1
    assert ok_res["cosmetic_count"] == 1

    vnet_delete_payload = json.dumps(
        {
            "status": "Succeeded",
            "changes": [
                {
                    "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-net/providers/Microsoft.Network/virtualNetworks/vnet-spoke",
                    "changeType": "Delete",
                }
            ],
        }
    )
    blocked_vnet = guard.evaluate_whatif(vnet_delete_payload)
    assert blocked_vnet.get("error") == "whatif_guard_blocked", blocked_vnet

    rg_create_payload = json.dumps(
        {
            "status": "Succeeded",
            "changes": [
                {
                    "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000103/resourceGroups/rg-coe-credentialing-prd-eus2",
                    "changeType": "Create",
                }
            ],
        }
    )
    blocked_rg = guard.evaluate_whatif(rg_create_payload, forbid_rg_vnet_mutations=True)
    assert blocked_rg.get("error") == "whatif_guard_blocked", blocked_rg

    allowed_sub_mode = guard.evaluate_whatif(rg_create_payload, forbid_rg_vnet_mutations=False)
    assert allowed_sub_mode.get("ok") is True, allowed_sub_mode


def test_whatif_guard_cli_allow_rg_create_still_blocks_vnet_delete() -> None:
    guard = _load_guard_module()
    work_dir = REPO / ".pytest_cache"
    work_dir.mkdir(parents=True, exist_ok=True)
    sample = work_dir / "_whatif_mixed_probe.json"
    try:
        sample.write_text(
            json.dumps(
                {
                    "status": "Succeeded",
                    "changes": [
                        {
                            "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000103/resourceGroups/rg-coe-credentialing-prd-eus2",
                            "changeType": "Create",
                        },
                        {
                            "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000103/resourceGroups/rg-coe-network-prd-eus2/providers/Microsoft.Network/virtualNetworks/vnet-spoke",
                            "changeType": "Delete",
                        },
                    ],
                }
            ),
            encoding="utf-8",
        )
        rc = guard.main(["--input", str(sample), "--allow-rg-create"])
        assert rc == 1
    finally:
        sample.unlink(missing_ok=True)


def test_production_snapshot_enforces_security_naming_and_split_rg_contracts() -> None:
    snapshot_path = STAMP_ROOT / "tests" / "cred-eus2-prd.snapshot.json"
    snapshot = json.loads(snapshot_path.read_text(encoding="utf-8"))
    resources = snapshot["predictedResources"]
    by_type: dict[str, list[dict]] = {}
    for res in resources:
        by_type.setdefault(res["type"], []).append(res)

    # 1. Dynamic naming derived `eus2` from `location = 'eastus2'` without duplicate param
    uami = by_type["Microsoft.ManagedIdentity/userAssignedIdentities"][0]
    assert uami["name"] == "id-coe-credentialing-prd-eus2"
    assert uami["tags"]["Department Name"] == "AI-CoE"

    app_names = sorted(a["name"] for a in by_type["Microsoft.App/containerApps"])
    assert app_names == [
        "ca-credentialing-api-prd-eus2",
        "ca-credentialing-worker-prd-eus2",
    ]
    for app_name in app_names:
        assert len(app_name) <= 32

    # 2. PaaS publicNetworkAccess = Disabled & local auth disabled
    kv = by_type["Microsoft.KeyVault/vaults"][0]
    assert kv["properties"]["publicNetworkAccess"] == "Disabled"
    assert kv["properties"]["enableRbacAuthorization"] is True
    assert kv["properties"]["enablePurgeProtection"] is True
    assert len(kv["name"]) <= 24

    stg = by_type["Microsoft.Storage/storageAccounts"][0]
    assert stg["properties"]["publicNetworkAccess"] == "Disabled"
    assert stg["properties"]["allowSharedKeyAccess"] is False
    assert stg["sku"]["name"] == "Standard_ZRS"
    assert len(stg["name"]) == 24 and not stg["name"].endswith("eus")

    foundry = by_type["Microsoft.CognitiveServices/accounts"][0]
    assert foundry["properties"]["publicNetworkAccess"] == "Disabled"
    assert foundry["properties"]["disableLocalAuth"] is True
    assert foundry["properties"]["allowProjectManagement"] is True

    pg = by_type["Microsoft.DBforPostgreSQL/flexibleServers"][0]
    assert pg["properties"]["network"]["publicNetworkAccess"] == "Disabled"
    assert pg["properties"]["authConfig"]["activeDirectoryAuth"] == "Enabled"
    assert pg["properties"]["authConfig"]["passwordAuth"] == "Disabled"

    role_defs = {
        ra["properties"]["roleDefinitionId"].rsplit("/", 1)[-1]
        for ra in by_type["Microsoft.Authorization/roleAssignments"]
    }
    assert "7f951dda-4ed3-4680-a7ca-43fe172d538d" in role_defs  # AcrPull on Shared ACR
    assert "3913510d-42f4-4e42-8a64-420c390055eb" in role_defs  # Monitoring Metrics Publisher

    # 3. Private Endpoints land in the Workload RG (`rg-coe-credentialing-prd-eus2`), NOT Network RG
    pes = by_type["Microsoft.Network/privateEndpoints"]
    assert len(pes) >= 3
    for pe in pes:
        assert "/resourceGroups/rg-coe-credentialing-prd-eus2/" in pe["id"], pe["id"]

    # 4. Stateful locks on data stores, zero locks on stateless Container Apps, Single revision mode & KV secretRefs
    locks = by_type.get("Microsoft.Authorization/locks", [])
    assert len(locks) >= 3
    for lock in locks:
        assert "Microsoft.App/containerApps" not in lock["id"], lock["id"]

    container_apps = by_type["Microsoft.App/containerApps"]
    assert len(container_apps) == 2
    for app in container_apps:
        cfg = app["properties"]["configuration"]
        assert cfg["activeRevisionsMode"] == "Single"
        for secret in cfg.get("secrets", []):
            assert "keyVaultUrl" in secret and "value" not in secret, secret
        env_names = {e["name"] for e in app["properties"]["template"]["containers"][0]["env"]}
        assert "APPLICATIONINSIGHTS_AUTHENTICATION_STRING" in env_names


def test_foundation_layout_and_sanitization() -> None:
    expected_files = (
        STAMP_ROOT / "bicepconfig.json",
        STAMP_ROOT / "main.bicep",
        STAMP_ROOT / "resources.bicep",
        STAMP_ROOT / "types.bicep",
        STAMP_ROOT / "functions.bicep",
        STAMP_ROOT / "modules" / "spoke-subnets.bicep",
        STAMP_ROOT / "modules" / "acr-pull-role.bicep",
        STAMP_ROOT / "configs" / "common.bicepparam",
        STAMP_ROOT / "configs" / "cred-eus2-dev.bicepparam",
        STAMP_ROOT / "configs" / "cred-eus2-uat.bicepparam",
        STAMP_ROOT / "configs" / "cred-eus2-prd.bicepparam",
        STAMP_ROOT / "configs" / "cred-eus2-prd.sub.bicepparam",
        STAMP_ROOT / "scripts" / "guard_whatif.py",
        STAMP_ROOT / "scripts" / "deploy-stack.sh",
    )
    for expected in expected_files:
        assert expected.is_file(), f"Missing idiomatic Bicep stamp file: {expected}"

    root_bicep_names = {p.name for p in STAMP_ROOT.glob("*.bicep")}
    assert root_bicep_names == {
        "main.bicep",
        "resources.bicep",
        "types.bicep",
        "functions.bicep",
    }, f"Unexpected root .bicep files: {sorted(root_bicep_names)}"

    rg_prd = (STAMP_ROOT / "configs" / "cred-eus2-prd.bicepparam").read_text(encoding="utf-8")
    sub_prd = (STAMP_ROOT / "configs" / "cred-eus2-prd.sub.bicepparam").read_text(encoding="utf-8")
    for required_app in ("api:", "worker:"):
        assert required_app in rg_prd and required_app in sub_prd, (
            f"Expected both {required_app} in RG and Sub production configs"
        )

    tracked_files = [
        p
        for root in (STAMP_ROOT, SPEC_ROOT)
        for p in sorted(root.rglob("*"))
        if p.is_file()
        and not any(
            part.startswith(".") or part == "__pycache__"
            for part in p.relative_to(root).parts
        )
        and p.suffix != ".pyc"
    ]
    assert tracked_files, "Expected stamp files to exist"

    combined = "\n".join(p.read_text(encoding="utf-8") for p in tracked_files)
    for marker in (
        "[WORKAROUND #1",
        "[WORKAROUND #2",
        "[WORKAROUND #3",
        "[WORKAROUND #4",
        "[WORKAROUND #5",
        "[WORKAROUND #6",
    ):
        assert marker in combined, f"Missing required inline documentation note: {marker}"

    lowered = combined.casefold()
    forbidden_markers = (
        "med" + "star",
        "fu" + "ria",
        "over" + "lord",
        "0312" + "0102-",
        "467c" + "9a81-",
        "dc26" + "c12e-",
        "3f62" + "04d4-",
        "10.116.",
    )
    for bad in forbidden_markers:
        assert bad not in lowered, f"Forbidden customer identifier leaked: {bad}"

    stamp_only = "\n".join(
        p.read_text(encoding="utf-8")
        for p in sorted(STAMP_ROOT.rglob("*"))
        if p.is_file()
        and not any(
            part.startswith(".") or part == "__pycache__"
            for part in p.relative_to(STAMP_ROOT).parts
        )
        and p.suffix != ".pyc"
    ).casefold()
    for internal_jargon in (
        "terraform",
        "tfvars",
        "tfstate",
        "z_locals",
        "z_variables",
        "hashicorp",
        "click-ops",
    ):
        assert internal_jargon not in stamp_only, (
            f"Internal comparison/editorial comment leaked into client-facing stamp: {internal_jargon}"
        )


def main() -> None:
    test_whatif_guard_fails_closed_on_malformed_or_failed_envelopes()
    test_whatif_guard_blocks_rg_and_vnet_lifecycle_while_allowing_child_subnets()
    test_whatif_guard_cli_allow_rg_create_still_blocks_vnet_delete()
    test_production_snapshot_enforces_security_naming_and_split_rg_contracts()
    test_foundation_layout_and_sanitization()
    print("Bicep AI workload stamp contracts passed")


if __name__ == "__main__":
    main()
