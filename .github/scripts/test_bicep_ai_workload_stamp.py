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


def test_foundation_layout_and_sanitization() -> None:
    expected_files = (
        STAMP_ROOT / "bicepconfig.json",
        STAMP_ROOT / "types.bicep",
        STAMP_ROOT / "functions.bicep",
        STAMP_ROOT / "modules" / "spoke-subnets.bicep",
        STAMP_ROOT / "modules" / "acr-pull-role.bicep",
        STAMP_ROOT / "resources.bicep",
        STAMP_ROOT / "scripts" / "guard_whatif.py",
    )
    for expected in expected_files:
        assert expected.is_file(), f"Missing foundation Bicep stamp file: {expected}"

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
    test_foundation_layout_and_sanitization()
    print("Bicep AI workload stamp foundation contracts passed")


if __name__ == "__main__":
    main()
