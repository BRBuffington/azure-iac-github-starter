#!/usr/bin/env python3
"""Deterministic contract & outcome tests for `examples/bicep-ai-foundry-hub`."""

from __future__ import annotations

import importlib.util
import json
import os
import re
import shutil
import subprocess
import tempfile
from pathlib import Path
from types import ModuleType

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
    by_name = {d["name"].rsplit("/", 1)[-1]: d for d in deployments}
    assert by_name["gpt-4.1"]["sku"] == {"name": "DataZoneStandard", "capacity": 60}
    assert by_name["gpt-4.1"]["properties"]["raiPolicyName"] == "Microsoft.DefaultV2"
    assert by_name["gpt-4.1-mini"]["sku"] == {"name": "DataZoneStandard", "capacity": 120}
    assert by_name["gpt-4.1-mini"]["properties"].get("raiPolicyName") is None
    assert all(d["properties"].get("modelProviderData") is None for d in deployments)

    assert "Microsoft.Search/searchServices" not in by_type
    assert "Microsoft.DocumentDB/databaseAccounts" not in by_type
    assert "Microsoft.Storage/storageAccounts" not in by_type

    pes = by_type["Microsoft.Network/privateEndpoints"]
    assert len(pes) == 1
    assert "/resourceGroups/rg-coe-ai-gw01-prd-eus2/" in pes[0]["id"]



def _load_guard_module() -> ModuleType:
    guard_path = HUB_ROOT / "scripts" / "guard_whatif.py"
    spec = importlib.util.spec_from_file_location("foundry_hub_guard_whatif", guard_path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def test_whatif_guard_fails_closed_and_reports_unsupported_changes() -> None:
    guard = _load_guard_module()
    for malformed, expected_error in (
        ("", "empty_whatif_payload"),
        ("{not-json", "invalid_whatif_json"),
        ("{}", "unexpected_whatif_envelope"),
        ('{"status": "Failed", "changes": []}', "whatif_operation_failed"),
    ):
        result = guard.evaluate_whatif(malformed)
        assert result.get("error") == expected_error, result

    vnet_id = (
        "/subscriptions/00000000-0000-0000-0000-000000000101/"
        "resourceGroups/rg-network-dev-eus2/providers/Microsoft.Network/"
        "virtualNetworks/vnet-spoke-dev-eus2"
    )
    allowed = json.dumps(
        {
            "status": "Succeeded",
            "changes": [
                {
                    "resourceId": f"{vnet_id}/subnets/snet-pe-agent-hub-dev",
                    "changeType": "Create",
                },
                {
                    "resourceId": vnet_id,
                    "changeType": "Modify",
                    "delta": [
                        {"path": "etag", "propertyChangeType": "Modify"},
                        {"path": "properties.subnets[0]", "propertyChangeType": "Create"},
                    ],
                },
                {
                    "resourceId": f"{vnet_id}/subnets/snet-unknown",
                    "changeType": "Unsupported",
                },
            ],
        }
    )
    result = guard.evaluate_whatif(allowed)
    assert result.get("ok") is True and "error" not in result, result
    assert result["unsupported_count"] == 1

    address_space_modify = json.dumps(
        {
            "status": "Succeeded",
            "changes": [
                {
                    "resourceId": vnet_id,
                    "changeType": "Modify",
                    "delta": [
                        {
                            "path": "properties.addressSpace.addressPrefixes",
                            "propertyChangeType": "Modify",
                        }
                    ],
                }
            ],
        }
    )
    blocked_modify = guard.evaluate_whatif(address_space_modify)
    assert blocked_modify.get("error") == "whatif_guard_blocked", blocked_modify
    assert blocked_modify["violations"][0]["rule"] == "protected_parent_vnet_modify"

    for deleted_id in (
        vnet_id,
        "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-network-dev-eus2",
    ):
        blocked_delete = guard.evaluate_whatif(
            json.dumps(
                {
                    "status": "Succeeded",
                    "changes": [{"resourceId": deleted_id, "changeType": "Delete"}],
                }
            )
        )
        assert blocked_delete.get("error") == "whatif_guard_blocked", blocked_delete


def test_deployment_stack_runner_contract() -> None:
    runner = HUB_ROOT / "scripts" / "deploy-stack.sh"
    assert runner.is_file()
    content = runner.read_text(encoding="utf-8")
    assert "if (( ${#PRINCIPAL_LIST[@]} > 5 )); then" in content
    for flag in ("actions", "principals"):
        assert f"--deny-settings-excluded-{flag}|--excluded-{flag})" in content
        assert f'EXTRA_STACK_ARGS+=("--deny-settings-excluded-{flag}" ' in content
    assert "--no-pretty-print |" in content
    assert "guard_whatif.py" in content
    assert "# ====" not in content
    ls_stage = subprocess.run(
        ["git", "-C", str(REPO), "ls-files", "--stage", "--", "examples/bicep-ai-foundry-hub/scripts/deploy-stack.sh"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()
    assert ls_stage.startswith("100755 "), f"Expected executable mode 100755 on deploy-stack.sh, got: {ls_stage!r}"


def _find_bicep_cli() -> list[str]:
    az_bin_bicep = Path.home() / ".azure" / "bin" / ("bicep.exe" if os.name == "nt" else "bicep")
    for candidate in (
        os.environ.get("BICEP_CLI"),
        shutil.which("bicep"),
        shutil.which("bicep.exe"),
        str(az_bin_bicep),
    ):
        if candidate and Path(candidate).is_file():
            return [str(candidate)]
    az_cli = shutil.which("az")
    if az_cli:
        return [az_cli, "bicep"]
    raise AssertionError("Bicep CLI is required for the agent subnet negative contract test")


def _collision_parameter_file(agent_subnet: str, pe_subnet: str, aca_subnet: str) -> str:
    resources_path = (HUB_ROOT / "resources.bicep").as_posix()
    lines = [
        f"using '{resources_path}'",
        "param environmentName = 'prd'",
        "param hubMode = 'agentHub'",
        "param governanceTags = {",
        "  'Department Name': 'AI-CoE'",
        "  CostCenter: 'CC-TEST'",
        "  ApplicationName: 'ai-hub01'",
        "  Environment: 'Prod'",
        "  Owner: 'owner@example.org'",
        "  Maintainer: 'maintainer@example.org'",
        "  CreatedBy: 'github-oidc@example.org'",
        "  DateCreated: '2026-01-01'",
        "  DataClassification: 'ReviewRequired'",
        "  DeployedByRepo: 'example-org/ai-hub01-infra'",
        "}",
        "param network = {",
        f"  privateEndpointSubnetResourceId: '{pe_subnet}'",
        f"  agentDelegatedSubnetResourceId: '{agent_subnet}'",
        f"  acaInfrastructureSubnetResourceId: '{aca_subnet}'",
        "  cognitiveServicesPrivateDnsZoneResourceId: '/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-dns/providers/Microsoft.Network/privateDnsZones/privatelink.cognitiveservices.azure.com'",
        "  openAiPrivateDnsZoneResourceId: '/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-dns/providers/Microsoft.Network/privateDnsZones/privatelink.openai.azure.com'",
        "  aiServicesPrivateDnsZoneResourceId: '/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-dns/providers/Microsoft.Network/privateDnsZones/privatelink.services.ai.azure.com'",
        "  blobPrivateDnsZoneResourceId: '/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-dns/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net'",
        "  searchPrivateDnsZoneResourceId: '/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-dns/providers/Microsoft.Network/privateDnsZones/privatelink.search.windows.net'",
        "  cosmosPrivateDnsZoneResourceId: '/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-dns/providers/Microsoft.Network/privateDnsZones/privatelink.documents.azure.com'",
        "}",
        "param sharedPlatform = {",
        "  logAnalyticsWorkspaceResourceId: '/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-observability/providers/Microsoft.OperationalInsights/workspaces/log-shared'",
        "}",
    ]
    return '\n'.join(lines) + '\n'


def _assert_collision_snapshot_fails(parameter_content: str, expected_message: str) -> None:
    with tempfile.TemporaryDirectory(prefix="foundry-hub-collision-") as temp_dir:
        parameter_file = Path(temp_dir) / "collision.bicepparam"
        resources_relative = os.path.relpath(HUB_ROOT / "resources.bicep", temp_dir).replace("\\", "/")
        parameter_content = parameter_content.replace(
            (HUB_ROOT / "resources.bicep").as_posix(), resources_relative
)
        parameter_file.write_text(parameter_content, encoding="utf-8", newline='\n')
        completed = subprocess.run(
            [
                *_find_bicep_cli(),
                "snapshot",
                str(parameter_file),
                "--mode",
                "validate",
                "--deployment-name",
                "agent-subnet-collision",
                "--subscription-id",
                "00000000-0000-0000-0000-000000000101",
                "--resource-group",
                "rg-coe-ai-hub01-prd-eus2",
                "--location",
                "eastus2",
                "--tenant-id",
                "00000000-0000-0000-0000-000000000001",
            ],
            capture_output=True,
            text=True,
            timeout=120,
            check=False,
        )
    output = completed.stdout + completed.stderr
    assert completed.returncode != 0, output
    assert expected_message in output, output


def test_agent_subnet_collision_guards_fail_closed() -> None:
    pe_subnet = "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-network/providers/Microsoft.Network/virtualNetworks/vnet-spoke/subnets/snet-pe"
    aca_subnet = "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-network/providers/Microsoft.Network/virtualNetworks/vnet-spoke/subnets/snet-aca"

    _assert_collision_snapshot_fails(
        _collision_parameter_file(pe_subnet.upper(), pe_subnet, aca_subnet),
        "cannot share the Private Endpoint subnet",
    )
    _assert_collision_snapshot_fails(
        _collision_parameter_file(aca_subnet.upper(), pe_subnet, aca_subnet),
        "cannot share the Container Apps Environment subnet",
    )


def test_budget_start_date_remains_dynamic_without_subscription_parameter_override() -> None:
    main_content = (HUB_ROOT / "main.bicep").read_text(encoding="utf-8")
    assert "param budgetStartDate string = '${utcNow('yyyy-MM')}-01T00:00:00Z'" in main_content
    hardcoded_files = [
        parameter_file.relative_to(REPO).as_posix()
        for parameter_file in sorted(HUB_ROOT.rglob("*.sub.bicepparam"))
        if re.search(
            r"(?m)^\s*param\s+budgetStartDate\s*=\s*[\x27\x22]20",
            parameter_file.read_text(encoding="utf-8"),
        )
    ]
    assert hardcoded_files == [], hardcoded_files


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


def test_eastus_hub_uses_preprovisioned_subnets_and_split_dns() -> None:
    by_type = _load_snapshot("hub01-eus-dev.snapshot.json")
    account, = by_type["Microsoft.CognitiveServices/accounts"]
    search, = by_type["Microsoft.Search/searchServices"]
    assert account["location"] == search["location"] == "eastus"
    assert account["name"].startswith("aif-coe-ai-hub01-dev-eus-")
    assert search["sku"]["name"] == "standard"
    assert "Microsoft.Network/virtualNetworks/subnets" not in by_type
    subnet = account["properties"]["networkInjections"][0]["subnetArmId"]
    assert subnet.endswith("/virtualNetworks/vnet-coe-spoke-dev-eus/subnets/snet-agent-ai-hub01-dev")
    endpoints = by_type["Microsoft.Network/privateEndpoints"]
    assert len(endpoints) == 4
    assert all(r["properties"]["subnet"]["id"].endswith("/vnet-coe-spoke-dev-eus/subnets/snet-pe-dev") for r in endpoints)
    zones = {
        dns_id.rsplit("/", 1)[1]: dns_id.split("/")[4]
        for row in by_type["Microsoft.Network/privateEndpoints/privateDnsZoneGroups"]
        for item in row["properties"]["privateDnsZoneConfigs"]
        if (dns_id := item["properties"]["privateDnsZoneId"])
    }
    assert zones == {
        "privatelink.blob.core.windows.net": "rg-connectivity-hub-eus2",
        "privatelink.search.windows.net": "rg-connectivity-hub-eus2",
        "privatelink.documents.azure.com": "rg-connectivity-hub-eus2",
        "privatelink.cognitiveservices.azure.com": "rg-coe-legacy-ai-prd-eus2",
        "privatelink.openai.azure.com": "rg-coe-legacy-ai-uat-eus2",
        "privatelink.services.ai.azure.com": "rg-coe-legacy-ai-uat-eus2",
    }


def test_cidr_guard_recognizes_agent_subnets_in_after_and_indexed_delta() -> None:
    guard = _load_guard_module()
    vnet = "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-example/providers/Microsoft.Network/virtualNetworks/vnet-example"
    payload = {"changes": [
        {"changeType": "Create", "resourceId": vnet + "/subnets/snet-agent-one",
         "after": {"properties": {"addressPrefix": "172.30.1.0/24"}}},
        {"changeType": "Create", "resourceId": vnet + "/subnets/snet-other",
         "after": {"resourceId": vnet + "/subnets/snet-agent-two", "properties": {"addressPrefix": "172.31.1.0/24"}}},
        {"changeType": "Modify", "resourceId": vnet + "/subnets/snet-other-two",
         "delta": [{"path": "name", "after": "snet-agent-four"},
                   {"path": "properties.addressPrefix", "after": "172.30.2.0/24"}]},
        {"changeType": "Modify", "resourceId": vnet,
         "before": {"properties": {"subnets": [{"name": "snet-agent-three"}, {"name": "snet-aca"}]}},
         "delta": [
            {"path": "properties.subnets[0].properties.addressPrefixes[0]", "after": "192.168.0.0/25"},
            {"path": "properties.subnets[1].properties.addressPrefix", "after": "192.168.0.128/25"},
         ]},
    ]}
    result = guard.evaluate_whatif(json.dumps(payload))
    assert result["error"] == "whatif_guard_blocked"
    assert {(v["cidr"], v["rule"]) for v in result["violations"]} == {
        (cidr, "foundry_agent_reserved_cidr") for cidr in ("172.30.1.0/24", "172.31.1.0/24", "172.30.2.0/24", "192.168.0.0/25")
    }


def main() -> None:
    test_eastus_hub_uses_preprovisioned_subnets_and_split_dns()
    test_cidr_guard_recognizes_agent_subnets_in_after_and_indexed_delta()
    test_agent_hub_production_snapshot_enforces_shared_stores_locks_and_split_rg_pes()
    test_agent_hub_dev_snapshot_carves_dedicated_agent_and_pe_subnets()
    test_gateway_hub_snapshot_omits_agent_subnet_and_agent_stores()
    test_whatif_guard_fails_closed_and_reports_unsupported_changes()
    test_deployment_stack_runner_contract()
    test_agent_subnet_collision_guards_fail_closed()
    test_budget_start_date_remains_dynamic_without_subscription_parameter_override()
    test_bicep_best_practices_and_client_sanitization()
    print("Bicep AI Foundry hub contracts passed")


if __name__ == "__main__":
    main()
