#!/usr/bin/env python3
"""Deterministic contract & outcome tests for `examples/bicep-ai-shared-services`."""

from __future__ import annotations

import importlib.util
import json
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET
from collections.abc import Callable
from pathlib import Path
from types import ModuleType

REPO = Path(__file__).resolve().parents[2]
SHARED_ROOT = REPO / "examples" / "bicep-ai-shared-services"
SPEC_ROOT = REPO / "features" / "bicep-ai-shared-services"


def _load_guard_module() -> ModuleType:
    guard_path = SHARED_ROOT / "scripts" / "guard_whatif.py"
    spec = importlib.util.spec_from_file_location("shared_guard_whatif", guard_path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def test_whatif_guard_blocks_parent_vnet_modifications_and_counts_unsupported() -> None:
    guard = _load_guard_module()
    for bad_input, expected_code in (
        ("", "empty_whatif_payload"),
        ("{not-json", "invalid_whatif_json"),
        ("{}", "unexpected_whatif_envelope"),
        ('{"status": "Failed", "changes": []}', "whatif_operation_failed"),
    ):
        res = guard.evaluate_whatif(bad_input)
        assert res.get("error") == expected_code, res

    # Child subnet create + cosmetic parent VNet etag + properties.subnets delta + Unsupported entry pass cleanly
    allowed_payload = json.dumps(
        {
            "status": "Succeeded",
            "changes": [
                {
                    "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-coe-network-dev-eus2/providers/Microsoft.Network/virtualNetworks/vnet-coe-spoke-dev-eus2/subnets/snet-pe-ai-platform-dev",
                    "changeType": "Create",
                },
                {
                    "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-coe-network-dev-eus2/providers/Microsoft.Network/virtualNetworks/vnet-coe-spoke-dev-eus2",
                    "changeType": "Modify",
                    "delta": [
                        {"path": "etag", "propertyChangeType": "Modify"},
                        {"path": "properties.subnets[0]", "propertyChangeType": "Create"},
                    ],
                },
                {
                    "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-coe-ai-platform-dev-eus2/providers/Microsoft.OperationalInsights/workspaces/log-coe-ai-platform-dev-eus2/dataExports/export-ai-platform-dev",
                    "changeType": "Unsupported",
                },
            ],
        }
    )
    ok_res = guard.evaluate_whatif(allowed_payload)
    assert ok_res.get("ok") is True and "error" not in ok_res, ok_res
    assert ok_res["unsupported_count"] == 1

    # Unexpected parent VNet addressSpace Modify is blocked
    bad_vnet_modify = json.dumps(
        {
            "status": "Succeeded",
            "changes": [
                {
                    "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-coe-network-dev-eus2/providers/Microsoft.Network/virtualNetworks/vnet-coe-spoke-dev-eus2",
                    "changeType": "Modify",
                    "delta": [{"path": "properties.addressSpace.addressPrefixes", "propertyChangeType": "Modify"}],
                }
            ],
        }
    )
    blocked = guard.evaluate_whatif(bad_vnet_modify)
    assert blocked.get("error") == "whatif_guard_blocked", blocked
    assert blocked["violations"][0]["rule"] == "protected_parent_vnet_modify"


def test_production_snapshot_enforces_acr_arm_auth_telemetry_export_and_split_rg_pes() -> None:
    snapshot = json.loads((SHARED_ROOT / "tests" / "platform-eus2-prd.snapshot.json").read_text(encoding="utf-8"))
    by_type: dict[str, list[dict]] = {}
    for res in snapshot["predictedResources"]:
        by_type.setdefault(res["type"], []).append(res)

    law = by_type["Microsoft.OperationalInsights/workspaces"][0]
    assert law["name"] == "log-coe-ai-platform-prd-eus2"
    assert law["tags"]["Department Name"] == "AI-CoE"
    assert law["properties"]["features"]["enableLogAccessUsingOnlyResourcePermissions"] is True
    assert law["properties"]["features"]["disableLocalAuth"] is False
    assert law["properties"]["retentionInDays"] == 90

    export_rule = by_type["Microsoft.OperationalInsights/workspaces/dataExports"][0]
    assert export_rule["properties"]["enable"] is True
    assert "AppRequests" in export_rule["properties"]["tableNames"]

    stg = by_type["Microsoft.Storage/storageAccounts"][0]
    assert stg["sku"]["name"] == "Standard_ZRS"
    assert stg["properties"]["publicNetworkAccess"] == "Disabled"
    assert stg["properties"]["allowSharedKeyAccess"] is False
    assert stg["properties"]["isHnsEnabled"] is False
    assert stg["properties"]["networkAcls"]["defaultAction"] == "Deny"
    assert stg["properties"]["networkAcls"]["bypass"] == "AzureServices"

    acr = by_type["Microsoft.ContainerRegistry/registries"][0]
    assert acr["name"] == "crcoeplatformprdeus2"
    assert acr["sku"]["name"] == "Premium"
    assert acr["properties"]["publicNetworkAccess"] == "Disabled"
    assert acr["properties"]["adminUserEnabled"] is False
    assert acr["properties"]["anonymousPullEnabled"] is False
    assert acr["properties"]["policies"]["azureADAuthenticationAsArmPolicy"]["status"] == "enabled"
    assert acr["properties"]["roleAssignmentMode"] == "LegacyRegistryPermissions"

    pes = by_type["Microsoft.Network/privateEndpoints"]
    assert len(pes) == 2
    for pe in pes:
        assert "/resourceGroups/rg-coe-ai-platform-prd-eus2/" in pe["id"], pe["id"]

    locks = by_type.get("Microsoft.Authorization/locks", [])
    assert len(locks) >= 3
    assert "Microsoft.ApiManagement/service" not in by_type
    assert not any(row["id"].startswith(acr["id"] + "/") for row in by_type.get("Microsoft.Authorization/roleAssignments", []))
    assert "Microsoft.ManagedIdentity/userAssignedIdentities" not in by_type

    cae = by_type["Microsoft.App/managedEnvironments"][0]
    assert cae["name"] == "cae-coe-ai-platform-prd-eus2"
    assert cae["properties"]["publicNetworkAccess"] == "Disabled"
    assert cae["properties"]["vnetConfiguration"]["internal"] is True
    assert cae["properties"]["zoneRedundant"] is True
    assert cae["properties"]["workloadProfiles"][0]["workloadProfileType"] == "Consumption"


def test_dev_snapshot_stages_telemetry_sink_without_export_rule_and_carves_pe_subnet() -> None:
    snapshot = json.loads((SHARED_ROOT / "tests" / "platform-eus2-dev.snapshot.json").read_text(encoding="utf-8"))
    by_type: dict[str, list[dict]] = {}
    for res in snapshot["predictedResources"]:
        by_type.setdefault(res["type"], []).append(res)

    subnets = {s["name"].rsplit("/", 1)[-1]: s for s in by_type["Microsoft.Network/virtualNetworks/subnets"]}
    assert set(subnets) == {"snet-pe-ai-platform-dev", "snet-aca-ai-platform-dev"}
    assert subnets["snet-pe-ai-platform-dev"]["properties"]["addressPrefix"] == "10.240.12.0/27"
    assert subnets["snet-aca-ai-platform-dev"]["properties"]["addressPrefix"] == "10.240.12.32/27"
    assert (
        subnets["snet-aca-ai-platform-dev"]["properties"]["delegations"][0]["properties"]["serviceName"]
        == "Microsoft.App/environments"
    )
    cae = by_type["Microsoft.App/managedEnvironments"][0]
    assert cae["properties"]["zoneRedundant"] is False
    assert "Microsoft.OperationalInsights/workspaces/dataExports" not in by_type
    assert len(by_type["Microsoft.Storage/storageAccounts"]) == 1


def test_shared_aca_logs_route_to_the_workspace_without_keys() -> None:
    for baseline in sorted((SHARED_ROOT / "tests").glob("platform-*.snapshot.json")):
        resources = json.loads(baseline.read_text(encoding="utf-8"))["predictedResources"]
        env, = (r for r in resources if r["type"] == "Microsoft.App/managedEnvironments")
        workspace, = (r for r in resources if r["type"] == "Microsoft.OperationalInsights/workspaces")
        assert env["properties"]["appLogsConfiguration"] == {"destination": "azure-monitor"}, baseline
        assert "listkeys(" not in json.dumps(env).casefold(), baseline
        diagnostic, = (
            r for r in resources if r["type"] == "Microsoft.Insights/diagnosticSettings"
            and r["id"].startswith(env["id"] + "/providers/Microsoft.Insights/diagnosticSettings/")
        )
        props = diagnostic["properties"]
        assert props["workspaceId"] == workspace["id"], baseline
        assert props["logAnalyticsDestinationType"] == "Dedicated", baseline
        assert {log["category"] for log in props["logs"] if log["enabled"]} == {
            "ContainerAppConsoleLogs", "ContainerAppSystemLogs",
        }, baseline
        assert {metric["category"] for metric in props["metrics"] if metric["enabled"]} == {"AllMetrics"}, baseline


def test_shared_aca_and_budget_defaults_are_contractual() -> None:
    shared_default_re = re.compile(
        r"param sharedAcaEnvironment SharedAcaEnvironmentSpec = \{\s*"
        r"enabled: true\s*"
        r"zoneRedundant: \(environmentName == 'prd'\)\s*\}"
    )
    for filename in ("resources.bicep", "main.bicep"):
        content = (SHARED_ROOT / filename).read_text(encoding="utf-8")
        assert shared_default_re.search(content), filename

    main_content = (SHARED_ROOT / "main.bicep").read_text(encoding="utf-8")
    assert "param budgetStartDate string = '${utcNow('yyyy-MM')}-01T00:00:00Z'" in main_content
    assert "startDate: existingRgBudget.?properties.timePeriod.startDate ?? budgetStartDate" in main_content

    hardcoded_budget_files = [
        pf.relative_to(REPO).as_posix()
        for pf in sorted(SHARED_ROOT.rglob("*.sub.bicepparam"))
        if re.search(r"(?m)^\s*param\s+budgetStartDate\s*=\s*['\"]20", pf.read_text(encoding="utf-8"))
    ]
    assert hardcoded_budget_files == [], hardcoded_budget_files


def test_deployment_stack_deny_flag_contract() -> None:
    runner = (SHARED_ROOT / "scripts" / "deploy-stack.sh").read_text(encoding="utf-8")
    assert "(( ${#PRINCIPAL_LIST[@]} > 5 ))" in runner
    for flag in ("actions", "principals"):
        assert f"--deny-settings-excluded-{flag}|--excluded-{flag})" in runner
        assert f'EXTRA_STACK_ARGS+=("--deny-settings-excluded-{flag}" ' in runner


def test_bicep_best_practices_and_client_sanitization() -> None:
    bicep_files = sorted(SHARED_ROOT.rglob("*.bicep"))
    bicepparam_files = sorted(SHARED_ROOT.rglob("*.bicepparam"))
    assert sorted(p.name for p in (SHARED_ROOT / "modules").glob("*.bicep")) == [
        "horizondb.bicep", "spoke-subnets.bicep",
    ]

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
        for root in (SHARED_ROOT, SPEC_ROOT)
        for p in sorted(root.rglob("*"))
        if p.is_file() and p.suffix != ".pyc" and "__pycache__" not in p.parts
    ]
    lowered = "\n".join(p.read_text(encoding="utf-8") for p in tracked_files).casefold()
    for bad in (
        "med" + "star", "fu" + "ria", "over" + "lord", "10." + "116.", "10." + "118.", "health" + "stream",
        "verity" + "stream", "credential" + "stream", "med" + "ici", "na" + "than", "mi" + "2",
        "syn" + "optek", "az-eastus2-" + "mgmt-hub1-vnet",
    ):
        assert bad not in lowered, f"Forbidden customer identifier leaked: {bad}"

    shared_only = "\n".join(
        p.read_text(encoding="utf-8")
        for p in sorted(SHARED_ROOT.rglob("*"))
        if p.is_file() and p.suffix != ".pyc" and "__pycache__" not in p.parts
    ).casefold()
    for internal_jargon in ("terraform", "tfvars", "tfstate", "z_locals", "z_variables", "hashicorp", "click-ops"):
        assert internal_jargon not in shared_only, f"Internal comparison jargon leaked: {internal_jargon}"


def test_eastus_platform_reuses_connectivity_subnets_and_global_dns() -> None:
    snapshot = json.loads((SHARED_ROOT / "tests/platform-eus-dev.snapshot.json").read_text(encoding="utf-8"))
    rows = snapshot["predictedResources"]
    assert not snapshot["diagnostics"]
    assert not any(row["type"].lower().startswith("microsoft.network/virtualnetworks") for row in rows)
    workspace, = (r for r in rows if r["type"] == "Microsoft.OperationalInsights/workspaces")
    assert (workspace["name"], workspace["location"]) == ("log-coe-ai-platform-dev-eus", "eastus")
    aca, = (r for r in rows if r["type"] == "Microsoft.App/managedEnvironments")
    assert (aca["name"], aca["location"]) == ("cae-coe-ai-platform-dev-eus", "eastus")
    spoke = "/resourceGroups/rg-coe-network-dev-eus/providers/Microsoft.Network/virtualNetworks/vnet-coe-spoke-dev-eus"
    assert aca["properties"]["vnetConfiguration"]["infrastructureSubnetId"].endswith(f"{spoke}/subnets/snet-aca-dev")
    endpoints = [r for r in rows if r["type"] == "Microsoft.Network/privateEndpoints"]
    assert len(endpoints) == 2
    assert all(r["properties"]["subnet"]["id"].endswith(f"{spoke}/subnets/snet-pe-dev") for r in endpoints)
    zones = [
        item["properties"]["privateDnsZoneId"]
        for r in rows if r["type"] == "Microsoft.Network/privateEndpoints/privateDnsZoneGroups"
        for item in r["properties"]["privateDnsZoneConfigs"]
    ]
    assert all("/resourceGroups/rg-connectivity-hub-eus2/" in zone for zone in zones)
    assert {zone.rsplit("/", 1)[1] for zone in zones} == {"privatelink.azurecr.io", "privatelink.blob.core.windows.net"}


def test_cidr_guard_checks_vnet_after_and_nested_delta() -> None:
    guard = _load_guard_module()
    vnet = "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-example/providers/Microsoft.Network/virtualNetworks/vnet-example"
    payload = {"changes": [{
        "resourceId": vnet,
        "changeType": "Modify",
        "after": {"properties": {"addressSpace": {"addressPrefixes": ["10.240.16.0/24"]}}},
        "delta": [{"path": "properties.addressSpace", "children": [
            {"path": "addressPrefixes", "children": [{"path": "[0]", "after": "10.241.0.0/24"}]}
        ]}],
    }]}
    result = guard.evaluate_whatif(
        json.dumps(payload), forbid_rg_vnet_mutations=False, approved_supernet="10.240.0.0/16",
        reserved_cidrs=("10.240.16.128/25", "2001:db8::/32"),
    )
    assert result["error"] == "whatif_guard_blocked"
    assert {(v["cidr"], v["rule"]) for v in result["violations"]} == {
        ("10.240.16.0/24", "reserved_cidr_overlap"),
        ("10.241.0.0/24", "cidr_outside_approved_supernet"),
    }
    assert guard.evaluate_whatif(json.dumps(payload), approved_supernet="")["error"] == "invalid_cidr_config"
    assert guard.evaluate_whatif(json.dumps(payload), reserved_cidrs=("not-a-cidr",))["error"] == "invalid_cidr_config"


HORIZON_DNS_ZONE = "privatelink.horizondb.azure.com"
HORIZON_CLUSTER_TYPE = "Microsoft.HorizonDb/clusters"


def _bicep_cli() -> str:
    binary = Path.home() / ".azure" / "bin" / "bicep"
    for item in (binary, binary.with_suffix(".exe")):
        if item.is_file():
            return str(item)
    found = shutil.which("bicep")
    assert found, "Install Bicep CLI 0.49.2 to run offline snapshot tests"
    return found


def _snapshot(
    root: Path,
    name: str,
    resource_group: str | None,
    *,
    edit: Callable[[str], str] | None = None,
    failure: str | None = None,
) -> list[dict]:
    validate = edit is None
    location = "eastus2" if "-eus2-" in name else "eastus"
    subscription_suffix = "103" if name.endswith("-prd") else "101"
    group_args = ["--resource-group", resource_group] if resource_group else []
    with tempfile.TemporaryDirectory(prefix="bicep-snapshot-") as temp:
        stamp = Path(temp) / root.name
        shutil.copytree(root, stamp, ignore=shutil.ignore_patterns("tests", "scripts", "README.md"))
        params = stamp / "configs" / f"{name}.bicepparam"
        snapshot = params.with_suffix(".snapshot.json")
        if edit is None:
            shutil.copyfile(root / "tests" / snapshot.name, snapshot)
        else:
            params.write_text(edit(params.read_text(encoding="utf-8")), encoding="utf-8")
        process = subprocess.run(
            [
                _bicep_cli(), "snapshot", str(params), "--mode", "Validate" if validate else "Overwrite",
                "--deployment-name", name, "--subscription-id", f"00000000-0000-0000-0000-000000000{subscription_suffix}",
                *group_args, "--location", location,
                "--tenant-id", "00000000-0000-0000-0000-000000000001",
            ],
            capture_output=True, text=True, timeout=120,
        )
        output = process.stdout + process.stderr
        if failure is not None:
            assert process.returncode == 1 and failure in output, output
            assert not snapshot.exists(), "Invalid input must not yield a snapshot"
            return []
        assert process.returncode == 0 and not process.stderr.strip(), output
        payload = json.loads(snapshot.read_text(encoding="utf-8"))
        assert not payload["diagnostics"], payload["diagnostics"]
        return payload["predictedResources"]


def _assert_horizondb_uses_carved_pe_subnet(
    root: Path, resources: list[dict], subnet_name: str, subnet_prefix: str,
) -> None:
    (subnet,) = (
        r for r in resources if r["type"] == "Microsoft.Network/virtualNetworks/subnets"
        and r["name"].endswith(f"/{subnet_name}")
    )
    assert subnet["properties"]["addressPrefix"] == subnet_prefix
    (cluster,) = (r for r in resources if r["type"] == HORIZON_CLUSTER_TYPE)
    endpoints = {
        r["name"]: r["properties"]["subnet"]["id"]
        for r in resources if r["type"] == "Microsoft.Network/privateEndpoints"
        and r["name"].startswith(f"pe-{cluster['name']}-")
    }
    assert endpoints == {f"pe-{cluster['name']}-{kind}": subnet["id"] for kind in ("rw", "ro")}

    # Flattened snapshots don't retain dependencies between modules.
    result = subprocess.run(
        [_bicep_cli(), "build", str(root / "resources.bicep"), "--stdout"],
        capture_output=True, text=True, check=True, timeout=120,
    )
    assert not result.stderr.strip(), result.stderr
    template = json.loads(result.stdout)
    assert "carvedSubnets" in template["resources"]["horizonDbCluster"]["dependsOn"]


def test_shared_horizondb_is_off_in_existing_platform_snapshots() -> None:
    for location, env in (("eus", "dev"), ("eus2", "dev"), ("eus2", "prd")):
        resources = _snapshot(SHARED_ROOT, f"platform-{location}-{env}", f"rg-coe-ai-platform-{env}-{location}")
        assert not any(row["type"].startswith("Microsoft.HorizonDb/") for row in resources)


def test_shared_aca_infrastructure_resource_group_override() -> None:
    def with_infrastructure_rg(text: str, override: str) -> str:
        marker = "param sharedAcaEnvironment = {\n"
        assert text.count(marker) == 1
        return text.replace(marker, f"{marker}  infrastructureResourceGroupName: '{override}'\n")

    for override in ("rg-coe-aca-infra-dev-eus", ""):
        rows = _snapshot(
            SHARED_ROOT, "platform-eus-dev", "rg-coe-ai-platform-dev-eus",
            edit=lambda text: with_infrastructure_rg(text, override),
        )
        (environment,) = (r for r in rows if r["type"] == "Microsoft.App/managedEnvironments")
        assert environment["properties"]["infrastructureResourceGroup"] == (override or f"ME_{environment['name']}")


def test_shared_horizondb_opt_in_and_network_guard() -> None:
    opt_in = """
param horizonDb = {
  principalObjectId: '00000000-0000-0000-0000-000000000502'
  principalName: 'example-db-admins'
  principalType: 'Group'
  highAvailabilityMode: 'AnyZone'
  nodeCount: 2
}
"""
    dns_zone_id = (
        "/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-connectivity-hub-eus2"
        f"/providers/Microsoft.Network/privateDnsZones/{HORIZON_DNS_ZONE}"
    )

    def with_dns(text: str) -> str:
        return text.replace(
            "param network = {", f"param network = {{\n  horizonDbPrivateDnsZoneResourceId: '{dns_zone_id}'"
        )

    def enabled(text: str) -> str:
        return with_dns(text).replace("../resources.bicep", "../main.bicep").replace(
            "param enableStatefulDeleteLocks = false", "param enableStatefulDeleteLocks = true"
        ) + opt_in

    name, rg = "platform-eus-dev", "rg-coe-ai-platform-dev-eus"
    resources = _snapshot(SHARED_ROOT, name, None, edit=enabled)
    (cluster,) = (r for r in resources if r["type"] == HORIZON_CLUSTER_TYPE)
    assert cluster["properties"]["network"] == {"publicAccess": "Disabled"}
    assert cluster["properties"]["postgreSqlVersion"] == "17"
    (pool,) = (r for r in resources if r["type"] == f"{HORIZON_CLUSTER_TYPE}/pools")
    assert pool["properties"]["nodeCount"] == 2
    assert pool["properties"]["highAvailability"]["mode"] == "AnyZone"
    pe_names = {f"pe-{cluster['name']}-{kind}" for kind in ("rw", "ro")}
    assert pe_names <= {r["name"] for r in resources if r["type"] == "Microsoft.Network/privateEndpoints"}
    dns_groups = [
        r for r in resources if r["type"] == "Microsoft.Network/privateEndpoints/privateDnsZoneGroups"
        and r["name"].split("/")[0] in pe_names
    ]
    assert len(dns_groups) == 2
    assert all(r["properties"]["privateDnsZoneConfigs"][0]["properties"]["privateDnsZoneId"] == dns_zone_id for r in dns_groups)
    (lock,) = (r for r in resources if r["type"] == "Microsoft.Authorization/locks" and r["id"].startswith(cluster["id"] + "/"))
    assert lock["properties"]["level"] == "CanNotDelete"

    _snapshot(SHARED_ROOT, name, rg, edit=lambda text: text + opt_in, failure="network.horizonDbPrivateDnsZoneResourceId")
    _snapshot(
        SHARED_ROOT, name, None, edit=lambda text: enabled(text).replace("nodeCount: 2", "nodeCount: 1"),
        failure="nodeCount >= 2",
    )


def test_shared_horizondb_uses_carved_pe_subnet() -> None:
    def enable_horizon_db(text: str) -> str:
        assert "privateEndpointSubnetResourceId: ''" in text
        assert "privateEndpointSubnetPrefix: '10.240.12.0/27'" in text
        dns_zone_id = (
            "/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-connectivity-hub-eus2"
            f"/providers/Microsoft.Network/privateDnsZones/{HORIZON_DNS_ZONE}"
        )
        return text.replace(
            "param network = {", f"param network = {{\n  horizonDbPrivateDnsZoneResourceId: '{dns_zone_id}'"
        ) + """
param horizonDb = {
  principalObjectId: '00000000-0000-0000-0000-000000000502'
  principalName: 'example-db-admins'
  principalType: 'Group'
  enableReadOnlyPrivateEndpoint: true
}
"""

    resources = _snapshot(SHARED_ROOT, "platform-eus2-dev", "rg-coe-ai-platform-dev-eus2", edit=enable_horizon_db)
    _assert_horizondb_uses_carved_pe_subnet(SHARED_ROOT, resources, "snet-pe-ai-platform-dev", "10.240.12.0/27")


PLATFORM = "platform-eus-dev"
PLATFORM_RG = "rg-coe-ai-platform-dev-eus"


def test_acr_repository_grants_oidc_and_mode_migration() -> None:
    config = """
param containerRegistryGovernance = {
  roleAssignmentMode: 'AbacRepositoryPermissions'
  repositoryBindings: [
    { principalId: '00000000-0000-0000-0000-000000000502', access: 'pull', repositories: ['coe/regulated-mcp', 'coe/base'] }
    { principalId: '00000000-0000-0000-0000-000000000503', access: 'push', repositories: ['coe/external-saas-connector'] }
  ]
  oidcPublishers: {
    'coe/regulated-mcp': { githubOrganization: 'coe', githubRepository: 'regulated-mcp' }
  }
}
"""
    reader = "b93aa761-3e63-49ed-ac28-beffa264f7ac"
    writer = "2a1e307c-b015-4ebd-883e-5b7698a07328"
    for mode in ("AbacRepositoryPermissions", "LegacyRegistryPermissions"):
        rows = _snapshot(
            SHARED_ROOT, PLATFORM, None,
            edit=lambda text: text.replace("../resources.bicep", "../main.bicep")
            + config.replace("AbacRepositoryPermissions", mode),
        )
        registry, = (r for r in rows if r["type"] == "Microsoft.ContainerRegistry/registries")
        assert registry["properties"]["roleAssignmentMode"] == mode
        assert registry["properties"]["policies"]["azureADAuthenticationAsArmPolicy"]["status"] == "enabled"
        grants = [r for r in rows if r["type"] == "Microsoft.Authorization/roleAssignments"
                  and r["id"].startswith(registry["id"] + "/")]
        assert len(grants) == 3
        expected = {(reader, ("coe/regulated-mcp", "coe/base")), (writer, ("coe/external-saas-connector",)),
                    (writer, ("coe/regulated-mcp",))}
        actual = set()
        condition = re.compile(
            r"\(@Request\[Microsoft\.ContainerRegistry/registries/repositories:name\] "
            r"StringEqualsIgnoreCase '([a-z0-9/._-]+)'\)"
        )
        for grant in grants:
            assert grant["id"].startswith(registry["id"] + "/providers/Microsoft.Authorization/roleAssignments/")
            props = grant["properties"]
            assert props["principalType"] == "ServicePrincipal" and props["conditionVersion"] == "2.0"
            terms = props["condition"].split(" OR ")
            assert all(condition.fullmatch(term) for term in terms), terms
            actual.add((props["roleDefinitionId"].rsplit("/", 1)[-1], tuple(condition.findall(props["condition"]))))
        assert actual == expected
        identity, = (r for r in rows if r["type"] == "Microsoft.ManagedIdentity/userAssignedIdentities")
        credential, = (r for r in rows if r["type"].endswith("/federatedIdentityCredentials"))
        assert credential["id"].startswith(identity["id"] + "/")
        assert credential["properties"] == {
            "issuer": "https://token.actions.githubusercontent.com",
            "audiences": ["api://AzureADTokenExchange"],
            "subject": "repo:coe/regulated-mcp:environment:acr-publish",
        }
        publisher_grant, = (r for r in grants if "'coe/regulated-mcp')" == r["properties"]["condition"].split()[-1])
        assert identity["name"] in publisher_grant["properties"]["principalId"]

    for before, after, error in (
        ("githubRepository: 'regulated-mcp'", "githubRepository: 'regulated-mcp:pull_request'", "without an OIDC subject"),
        ("githubRepository: 'regulated-mcp'", "githubRepository: 'refs/heads/main'", "without an OIDC subject"),
        ("'coe/base'", "'coe/*'", "ACR repository names"),
        ("000000000503', access: 'push'", "000000000502', access: 'pull'", "one binding per principal/access pair"),
    ):
        _snapshot(SHARED_ROOT, PLATFORM, PLATFORM_RG, edit=lambda text: text + config.replace(before, after), failure=error)


APIM = "Microsoft.ApiManagement/service"
MCP_METADATA_PATH = "/.well-known/oauth-protected-resource"
APIM_DNS_ZONE = (
    "/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-connectivity-hub-eus2"
    "/providers/Microsoft.Network/privateDnsZones/privatelink.azure-api.net"
)
APIM_CONFIG = """
param nonAgentApim = {
  publisherEmail: 'api-ops@example.org'
  publisherName: 'AI Platform Operations'
  applicationInsightsLoggerName: 'platform-app-insights'
  regulatedMcpApis: {
    'regulated-mcp': {
      callerAudience: '00000000-0000-0000-0000-000000000503'
      oauthTokenUrl: 'https://auth.example.org/oauth/token'
      backendApiUrl: 'https://api.example.org/api/mcp'
      oauthBasicCredentialSecretUri: 'https://coe-connector.vault.azure.net/secrets/connector-oauth-basic'
    }
  }
}
"""


def _with_apim_network(text: str) -> str:
    return text.replace(
        "param network = {", "param network = {\n"
        f"  apimPrivateDnsZoneResourceId: '{APIM_DNS_ZONE}'\n"
        "  apimSubnetResourceId: spoke.apimSubnetId",
    )


def test_regulated_mcp_private_apim_diagnostics_and_auth() -> None:
    rows = _snapshot(SHARED_ROOT, PLATFORM, PLATFORM_RG, edit=lambda text: _with_apim_network(text) + APIM_CONFIG)
    gateway, = (r for r in rows if r["type"] == APIM)
    assert gateway["sku"]["name"] == "StandardV2"
    assert gateway["identity"]["type"] == "SystemAssigned"
    assert gateway["properties"]["publicNetworkAccess"] == "Disabled"
    assert gateway["properties"]["virtualNetworkType"] == "External"
    assert gateway["properties"]["virtualNetworkConfiguration"]["subnetResourceId"].endswith("/subnets/snet-apim-dev")
    endpoint, = (r for r in rows if r["type"] == "Microsoft.Network/privateEndpoints" and "pep-apim-" in r["name"])
    assert endpoint["properties"]["subnet"]["id"].endswith("/subnets/snet-pe-dev")
    assert endpoint["properties"]["privateLinkServiceConnections"][0]["properties"]["groupIds"] == ["Gateway"]
    dns, = (r for r in rows if r["type"].endswith("/privateDnsZoneGroups") and r["id"].startswith(endpoint["id"] + "/"))
    assert dns["properties"]["privateDnsZoneConfigs"][0]["properties"]["privateDnsZoneId"] == APIM_DNS_ZONE

    metrics, = (r["properties"] for r in rows if r["id"].startswith(gateway["id"] + "/providers/Microsoft.Insights/"))
    assert not metrics.get("logs")
    assert {m["category"] for m in metrics["metrics"] if m["enabled"]} == {"AllMetrics"}
    diagnostics = {r["name"].split("/")[-1]: r["properties"] for r in rows if r["type"] == APIM + "/diagnostics"}
    assert {k: v["loggerId"] for k, v in diagnostics.items()} == {
        "applicationinsights": "/loggers/platform-app-insights", "azuremonitor": "/loggers/azuremonitor",
    }
    for props in diagnostics.values():
        assert props["sampling"]["percentage"] == 0 and not props.get("alwaysLog")
        assert props["logClientIp"] is False and props["operationNameFormat"] == "Name"
        for leg in ("backend", "frontend"):
            for direction in ("request", "response"):
                assert props[leg][direction] == {
                    "body": {"bytes": 0}, "headers": [], "dataMasking": {"queryParams": [{"value": "*", "mode": "Hide"}]},
                }

    api, = (r["properties"] for r in rows if r["type"] == APIM + "/apis")
    assert api["subscriptionRequired"] is False and api["protocols"] == ["https"]
    assert api["serviceUrl"] == "https://api.example.org/api/mcp"
    operations = [r for r in rows if r["type"] == APIM + "/apis/operations"]
    assert sorted((op["properties"]["method"], op["properties"]["urlTemplate"]) for op in operations) == [
        ("DELETE", "/"), ("GET", "/"), ("GET", MCP_METADATA_PATH), ("POST", "/"),
    ]
    discovery, = (op for op in operations if op["properties"]["urlTemplate"] == MCP_METADATA_PATH)
    discovery_policy, = (r for r in rows if r["type"] == APIM + "/apis/operations/policies")
    assert discovery_policy["id"] == f"{discovery['id']}/policies/policy"
    metadata = ET.fromstring(discovery_policy["properties"]["value"])
    assert not list(metadata.iter("base")) and not list(metadata.iter("validate-azure-ad-token"))
    assert not list(metadata.iter("send-request")) and not list(metadata.find("backend"))
    assert metadata.find("inbound/choose/when").get("condition") == "@(true && context.Request.PrivateEndpointConnection == null)"
    response = metadata.find("inbound/return-response")
    assert response.find("set-status").get("code") == "200"
    assert response.findtext("set-header[@name='Content-Type']/value") == "application/json"
    body = response.findtext("set-body")
    assert "context.Request.OriginalUrl" in body
    assert '["resource"] = url.Scheme + "://" + url.Host + "/" + context.Api.Path.Trim(\'/\'),' in body
    assert dict(re.findall(r'\["(\w+)"\] = new JArray\("([^"]+)"\)', body)) == {
        "authorization_servers": "https://login.microsoftonline.com/00000000-0000-0000-0000-000000000001/v2.0",
        "bearer_methods_supported": "header",
        "scopes_supported": "00000000-0000-0000-0000-000000000503/.default",
    }
    named_value, = (r["properties"] for r in rows if r["type"] == APIM + "/namedValues")
    assert named_value["secret"] is True and "value" not in named_value
    assert named_value["keyVault"] == {"secretIdentifier": "https://coe-connector.vault.azure.net/secrets/connector-oauth-basic"}
    policy, = (r["properties"]["value"] for r in rows if r["type"] == APIM + "/apis/policies")
    xml = ET.fromstring(policy)
    auth, *_, outbound_auth = xml.find("inbound")
    assert auth.tag == "validate-azure-ad-token" and auth.get("header-name") == "Authorization"
    assert auth.get("failed-validation-httpcode") == "401"
    assert auth.get("tenant-id") == "00000000-0000-0000-0000-000000000001"
    assert auth.findtext("audiences/audience") == "00000000-0000-0000-0000-000000000503"
    assert auth.findtext("required-claims/claim[@name='roles']/value") == "Mcp.Invoke"
    assert xml.find("inbound/choose/when").get("condition") == "@(true && context.Request.PrivateEndpointConnection == null)"
    token = xml.find("inbound/send-request")
    assert token.get("mode") == "new" and token.findtext("set-url") == "https://auth.example.org/oauth/token"
    assert token.findtext("set-header[@name='Authorization']/value") == "Basic {{regulated-mcp-oauth-basic}}"
    assert xml.find("inbound/set-header[@name='Authorization'][@exists-action='delete']") is not None
    assert outbound_auth.get("exists-action") == "override" and "backendBearer" in outbound_auth.findtext("value")
    assert xml.find("backend/forward-request").get("buffer-response") == "false"
    assert list(xml.find("inbound").iter("set-body")) == [token.find("set-body")]
    on_error = xml.find("on-error/choose")
    when = on_error.find("when")
    condition = when.get("condition")
    assert "context.Response?.StatusCode == 401" in condition
    assert 'context.LastError?.Source == "validate-azure-ad-token"' in condition
    unauthorized = when.find("return-response")
    assert unauthorized.find("set-status").get("code") == "401"
    assert json.loads(unauthorized.findtext("set-body")) == {"error": "unauthorized"}
    challenge = unauthorized.findtext("set-header[@name='WWW-Authenticate'][@exists-action='override']/value")
    assert r'Bearer error=\"invalid_token\", resource_metadata=\"' in challenge
    assert all(part in challenge for part in ("context.Request.OriginalUrl", "url.Scheme", "url.Host", "context.Api.Path"))
    assert MCP_METADATA_PATH in challenge
    fallback = on_error.find("otherwise/return-response/set-status")
    assert fallback.attrib == {"code": "502", "reason": "Gateway request failed"}
    assert not any(xml.iter("base")) and not any(xml.iter("trace")) and not list(xml.find("outbound"))


def test_apim_standard_v2_without_regulated_mcp_keeps_legacy_networking() -> None:
    general = APIM_CONFIG.split("  regulatedMcpApis:")[0]
    for config in (general, general + "  sku: 'StandardV2'\n  virtualNetworkType: 'None'\n  regulatedMcpApis: {}\n"):
        rows = _snapshot(SHARED_ROOT, PLATFORM, PLATFORM_RG, edit=lambda text: text + config + "}\n")
        gateway, = (r for r in rows if r["type"] == APIM)
        assert gateway["sku"]["name"] == "StandardV2"
        assert gateway["properties"]["virtualNetworkType"] == "None"
        assert not gateway["properties"].get("virtualNetworkConfiguration")
        assert gateway["properties"]["publicNetworkAccess"] == "Enabled"
        assert not any("pep-apim-" in r["name"] or r["type"] == APIM + "/apis" for r in rows)


def test_apim_private_bootstrap_premium_and_fail_closed_inputs() -> None:
    bootstrap = APIM_CONFIG.split("  regulatedMcpApis:")[0] + "  bootstrapPrivateEndpoint: true\n}\n"
    rows = _snapshot(SHARED_ROOT, PLATFORM, PLATFORM_RG, edit=lambda text: _with_apim_network(text) + bootstrap)
    gateway, = (r for r in rows if r["type"] == APIM)
    assert gateway["properties"]["publicNetworkAccess"] == "Enabled"
    assert not any(r["type"] == APIM + "/apis" for r in rows)

    premium = APIM_CONFIG.replace("  regulatedMcpApis:", "  sku: 'PremiumV2'\n  regulatedMcpApis:")
    rows = _snapshot(SHARED_ROOT, PLATFORM, PLATFORM_RG, edit=lambda text: _with_apim_network(text) + premium)
    gateway, = (r for r in rows if r["type"] == APIM)
    assert gateway["sku"]["name"] == "PremiumV2" and gateway["zones"] == ["1", "2", "3"]
    assert gateway["properties"]["virtualNetworkType"] == "Internal"
    assert not any("pep-apim-" in r["name"] for r in rows)
    policy, = (r["properties"]["value"] for r in rows if r["type"] == APIM + "/apis/policies")
    assert ET.fromstring(policy).find("inbound/choose/when").get("condition").startswith("@(false && ")

    no_integration = APIM_CONFIG.replace("  regulatedMcpApis:", "  virtualNetworkType: 'None'\n  regulatedMcpApis:")
    for edit, error in (
        (lambda t: _with_apim_network(t) + no_integration, "require StandardV2 with External outbound VNet integration"),
        (lambda t: t + APIM_CONFIG, "requires a dedicated network.apimSubnetResourceId"),
        (lambda t: _with_apim_network(t).replace(APIM_DNS_ZONE, "") + APIM_CONFIG, "requires network.apimPrivateDnsZoneResourceId"),
        (lambda t: _with_apim_network(t) + APIM_CONFIG.replace("  regulatedMcpApis:", "  bootstrapPrivateEndpoint: true\n  regulatedMcpApis:"), "Do not configure APIs during private endpoint bootstrap"),
        (lambda t: _with_apim_network(t) + APIM_CONFIG.replace("/secrets/connector-oauth-basic", "/secrets/connector-oauth-basic/some-version"), "versionless Key Vault secret URI"),
    ):
        _snapshot(SHARED_ROOT, PLATFORM, PLATFORM_RG, edit=edit, failure=error)


def main() -> None:
    test_acr_repository_grants_oidc_and_mode_migration()
    test_regulated_mcp_private_apim_diagnostics_and_auth()
    test_apim_standard_v2_without_regulated_mcp_keeps_legacy_networking()
    test_apim_private_bootstrap_premium_and_fail_closed_inputs()
    test_shared_horizondb_is_off_in_existing_platform_snapshots()
    test_shared_horizondb_opt_in_and_network_guard()
    test_shared_horizondb_uses_carved_pe_subnet()
    test_eastus_platform_reuses_connectivity_subnets_and_global_dns()
    test_cidr_guard_checks_vnet_after_and_nested_delta()
    test_whatif_guard_blocks_parent_vnet_modifications_and_counts_unsupported()
    test_production_snapshot_enforces_acr_arm_auth_telemetry_export_and_split_rg_pes()
    test_dev_snapshot_stages_telemetry_sink_without_export_rule_and_carves_pe_subnet()
    test_shared_aca_and_budget_defaults_are_contractual()
    test_shared_aca_logs_route_to_the_workspace_without_keys()
    test_shared_aca_infrastructure_resource_group_override()
    test_deployment_stack_deny_flag_contract()
    test_bicep_best_practices_and_client_sanitization()
    print("Bicep AI shared services contracts passed")


if __name__ == "__main__":
    main()
