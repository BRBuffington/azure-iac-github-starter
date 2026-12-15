#!/usr/bin/env python3
"""Deterministic contract & outcome tests for `examples/bicep-ai-workload-stamp`."""

from __future__ import annotations

import importlib.util
import json
import re
import subprocess
import tempfile
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from types import ModuleType
from uuid import UUID, uuid5

from test_bicep_ai_shared_services import (
    HORIZON_CLUSTER_TYPE,
    HORIZON_DNS_ZONE,
    _assert_horizondb_uses_carved_pe_subnet,
    _bicep_cli,
    _snapshot,
)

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
    with tempfile.TemporaryDirectory() as directory:
        sample = Path(directory) / "whatif_mixed_probe.json"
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


def _assert_foundry_telemetry(by_type: dict[str, list[dict]]) -> None:
    (app_insights,) = by_type["Microsoft.Insights/components"]
    (project,) = by_type["Microsoft.CognitiveServices/accounts/projects"]
    (uami,) = by_type["Microsoft.ManagedIdentity/userAssignedIdentities"]
    assert app_insights["properties"]["DisableLocalAuth"] is True
    assert project["identity"]["type"] == "SystemAssigned"

    connections = by_type["Microsoft.CognitiveServices/accounts/projects/connections"]
    assert len(connections) == 4
    by_category = {c["properties"]["category"]: c for c in connections}
    assert set(by_category) == {"AppInsights", "AzureStorageAccount", "CognitiveSearch", "CosmosDb"}
    for connection in connections:
        props = connection["properties"]
        assert connection["id"].startswith(project["id"] + "/connections/")
        assert props["isSharedToAll"] is False
        assert props["metadata"]["ApiType"] == "Azure"
        assert props["metadata"]["ResourceId"]
        if props["category"] != "AppInsights":
            assert props["authType"] == "AAD"

    telemetry = by_category["AppInsights"]["properties"]
    assert telemetry["authType"] == "ProjectManagedIdentity"
    assert telemetry["target"] == telemetry["metadata"]["ResourceId"] == app_insights["id"]
    connection_string = telemetry["metadata"]["ApplicationInsightsConnectionString"]
    assert app_insights["id"] in connection_string and ".ConnectionString" in connection_string
    assert "credentials" not in telemetry

    roles = by_type["Microsoft.Authorization/roleAssignments"]
    publishers = [r for r in roles if r["properties"]["roleDefinitionId"].endswith("/3913510d-42f4-4e42-8a64-420c390055eb")]
    assert len(publishers) == 2
    assert all(app_insights["id"] in r["id"] for r in publishers)
    assert all(r["properties"]["principalType"] == "ServicePrincipal" for r in publishers)
    for identity in (project, uami):
        assert sum(identity["id"] in r["properties"]["principalId"] for r in publishers) == 1


def _assert_foundry_telemetry_and_rbac(by_type: dict[str, list[dict]]) -> None:
    _assert_foundry_telemetry(by_type)
    (project,) = by_type["Microsoft.CognitiveServices/accounts/projects"]
    (uami,) = by_type["Microsoft.ManagedIdentity/userAssignedIdentities"]
    roles = by_type["Microsoft.Authorization/roleAssignments"]
    ai_users = [r for r in roles if r["properties"]["roleDefinitionId"].endswith("/53ca6127-db72-4b80-b1b0-d745d6d5456d")]
    (ai_user,) = ai_users
    assert ai_user["id"].startswith(project["id"] + "/providers/Microsoft.Authorization/roleAssignments/")
    assert uami["id"] in ai_user["properties"]["principalId"]
    role_ids = {r["properties"]["roleDefinitionId"].rsplit("/", 1)[-1] for r in roles}
    assert "5e0bd9bd-7b93-4f28-af87-19fc36ad61bd" not in role_ids  # Account-wide OpenAI User is opt-in
    assert "f2dc8367-1007-4938-bd23-fe263f013447" not in role_ids  # Account-wide Speech User is opt-in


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

    #Thin-slice mode (`foundryHub` supplied): zero duplicate Foundry, Search, Cosmos, or ACA Env in workload RG
    assert "Microsoft.CognitiveServices/accounts" not in by_type
    assert "Microsoft.Search/searchServices" not in by_type
    assert "Microsoft.DocumentDB/databaseAccounts" not in by_type
    assert "Microsoft.App/managedEnvironments" not in by_type

    foundry_project = by_type["Microsoft.CognitiveServices/accounts/projects"][0]
    assert foundry_project["apiVersion"] == "2026-09-01"
    assert "/resourceGroups/rg-coe-ai-hub01-prd-eus2/" in foundry_project["id"]

    deployments = by_type["Microsoft.CognitiveServices/accounts/deployments"]
    assert {d["name"].rsplit("/", 1)[-1] for d in deployments} == {
        "credentialing-gpt-4.1",
        "credentialing-gpt-4.1-mini",
        "credentialing-text-embedding-3-small",
    }
    assert all(d["tags"]["ApplicationName"] == "credentialing" for d in deployments)
    assert all(d["tags"]["Workload"] == "credentialing" for d in deployments)
    assert all(d["tags"]["CostCenter"] == "CC-1000-AI" for d in deployments)
    assert all(d["tags"]["Environment"] == "Prod" for d in deployments)
    assert all(d["tags"]["DeploymentMode"] == "DataZoneStandard" for d in deployments)

    caphost = by_type["Microsoft.CognitiveServices/accounts/projects/capabilityHosts"][0]
    assert caphost["properties"]["capabilityHostKind"] == "Agents"
    assert caphost["properties"]["storageConnections"] == ["stcoeaihub01prdeus2uj23h"]
    assert caphost["properties"]["vectorStoreConnections"] == ["srch-coe-ai-hub01-prd-eus2-uj23h"]
    assert caphost["properties"]["threadStorageConnections"] == ["cosno-coe-ai-hub01-prd-eus2-uj23h"]

    pg = by_type["Microsoft.DBforPostgreSQL/flexibleServers"][0]
    pg_network = pg["properties"]["network"]
    assert pg_network["publicNetworkAccess"] == "Disabled"
    assert pg_network["delegatedSubnetResourceId"].endswith("/subnets/snet-psql-prd")
    assert pg_network["privateDnsZoneArmResourceId"]
    assert pg["properties"]["authConfig"]["activeDirectoryAuth"] == "Enabled"
    assert pg["properties"]["authConfig"]["passwordAuth"] == "Disabled"

    role_defs = {
        ra["properties"]["roleDefinitionId"].rsplit("/", 1)[-1]
        for ra in by_type["Microsoft.Authorization/roleAssignments"]
    }
    assert "7f951dda-4ed3-4680-a7ca-43fe172d538d" in role_defs  # AcrPull on Shared ACR
    _assert_foundry_telemetry_and_rbac(by_type)

    # 3. Private Endpoints land in the Workload RG (`rg-coe-credentialing-prd-eus2`), NOT Network RG
    pes = by_type["Microsoft.Network/privateEndpoints"]
    assert len(pes) == 2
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
        assert "AZURE_FOUNDRY_PROJECT_NAME" in env_names
        assert "2026-07-01" in app["properties"]["template"]["containers"][0]["image"]


def test_dev_hosted_agent_snapshot_and_deploy_stack_guards() -> None:
    snapshot_path = STAMP_ROOT / "tests" / "cred-eus2-dev.snapshot.json"
    snapshot = json.loads(snapshot_path.read_text(encoding="utf-8"))
    by_type: dict[str, list[dict]] = {}
    for res in snapshot["predictedResources"]:
        by_type.setdefault(res["type"], []).append(res)

    subnets = {s["name"].rsplit("/", 1)[-1]: s for s in by_type["Microsoft.Network/virtualNetworks/subnets"]}
    assert set(subnets) == {
        "snet-pe-credentialing-dev",
        "snet-aca-credentialing-dev",
        "snet-agent-credentialing-dev",
    }
    assert subnets["snet-agent-credentialing-dev"]["properties"]["addressPrefix"] == "10.240.12.128/26"
    assert (
        subnets["snet-agent-credentialing-dev"]["properties"]["delegations"][0]["properties"]["serviceName"]
        == "Microsoft.App/environments"
    )

    foundry = by_type["Microsoft.CognitiveServices/accounts"][0]
    injections = foundry["properties"]["networkInjections"]
    assert len(injections) == 1 and injections[0]["scenario"] == "agent", injections
    assert injections[0]["subnetArmId"].endswith("/subnets/snet-agent-credentialing-dev")
    assert injections[0]["useMicrosoftManagedNetwork"] is False

    search = by_type["Microsoft.Search/searchServices"][0]
    assert str(search["properties"]["publicNetworkAccess"]).casefold() == "disabled"
    assert search["properties"]["disableLocalAuth"] is True
    assert len(search["name"]) <= 60

    cosmos = by_type["Microsoft.DocumentDB/databaseAccounts"][0]
    assert cosmos["properties"]["publicNetworkAccess"] == "Disabled"
    assert cosmos["properties"]["disableLocalAuth"] is True
    assert cosmos["properties"]["disableKeyBasedMetadataWriteAccess"] is True
    assert len(cosmos["name"]) <= 44

    _assert_foundry_telemetry_and_rbac(by_type)

    caphost = by_type["Microsoft.CognitiveServices/accounts/projects/capabilityHosts"][0]
    assert caphost["properties"]["capabilityHostKind"] == "Agents"
    assert caphost["properties"]["storageConnections"] == [by_type["Microsoft.Storage/storageAccounts"][0]["name"]]
    assert caphost["properties"]["vectorStoreConnections"] == [search["name"]]
    assert caphost["properties"]["threadStorageConnections"] == [cosmos["name"]]
    assert "Microsoft.CognitiveServices/accounts/capabilityHosts" not in by_type

    pes = by_type["Microsoft.Network/privateEndpoints"]
    assert len(pes) == 5
    for pe in pes:
        assert "/resourceGroups/rg-coe-credentialing-dev-eus2/" in pe["id"], pe["id"]

    deploy_sh = (STAMP_ROOT / "scripts" / "deploy-stack.sh").read_text(encoding="utf-8")
    assert "(( ${#PRINCIPAL_LIST[@]} > 5 ))" in deploy_sh
    for flag in ("actions", "principals"):
        assert f"--deny-settings-excluded-{flag}|--excluded-{flag})" in deploy_sh
        assert f'EXTRA_STACK_ARGS+=("--deny-settings-excluded-{flag}" ' in deploy_sh


def test_bicep_mcp_best_practices_and_elegance_contracts() -> None:
    bicep_files = sorted(STAMP_ROOT.rglob("*.bicep"))
    bicepparam_files = sorted(STAMP_ROOT.rglob("*.bicepparam"))
    main_text = (STAMP_ROOT / "main.bicep").read_text(encoding="utf-8")
    assert "param budgetStartDate string = '${utcNow('yyyy-MM')}-01T00:00:00Z'" in main_text
    assert "startDate: existingRgBudget.?properties.timePeriod.startDate ?? budgetStartDate" in main_text
    sub_bicepparam_files = sorted(STAMP_ROOT.rglob("*.sub.bicepparam"))
    hardcoded_budget_files = [
        path
        for path in sub_bicepparam_files
        if re.search(r"^param budgetStartDate = '20", path.read_text(encoding="utf-8"), re.MULTILINE)
    ]
    assert not hardcoded_budget_files, hardcoded_budget_files

    hub_slice_text = (STAMP_ROOT / "modules" / "hub-project-slice.bicep").read_text(
        encoding="utf-8"
    )
    assert "environment().suffixes.storage" in hub_slice_text

    deploy_text = (STAMP_ROOT / "scripts" / "deploy-stack.sh").read_text(encoding="utf-8")
    assert "# ====" not in deploy_text
    assert sorted(p.name for p in (STAMP_ROOT / "modules").glob("*.bicep")) == [
        "horizondb.bicep",
        "hub-project-slice.bicep",
        "spoke-subnets.bicep",
    ]

    resources_text = (STAMP_ROOT / "resources.bicep").read_text(encoding="utf-8")
    assert "br/public:avm/ptn/authorization/resource-role-assignment:0.1.2" in resources_text
    assert "subscriptionResourceId(\n  acrSubscriptionId," in resources_text

    functions_text = (STAMP_ROOT / "functions.bicep").read_text(encoding="utf-8")
    assert "var cafRegionShortMap { *: string } =" in functions_text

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
                        f"Module declaration in {bf.name} still sets redundant explicit `name:`:\n{raw_line}"
                    )
                elif not raw_line.startswith(prop_indent) and raw_line.strip().startswith("}"):
                    break
        code_lines = [ln for ln in content.splitlines() if not ln.lstrip().startswith("//")]
        for ln in code_lines:
            assert not non_null_bang_re.search(ln), (
                f"Prefer safe-dereference (`.?` + `??`) over `!` assertion in {bf.name}: {ln}"
            )

    for pf in bicepparam_files:
        assert "// ====" not in pf.read_text(encoding="utf-8"), (
            f"Unnecessary ASCII banner comment in {pf.name}"
        )


def test_foundation_layout_and_sanitization() -> None:
    expected_files = (
        STAMP_ROOT / "bicepconfig.json",
        STAMP_ROOT / "main.bicep",
        STAMP_ROOT / "resources.bicep",
        STAMP_ROOT / "types.bicep",
        STAMP_ROOT / "functions.bicep",
        STAMP_ROOT / "modules" / "spoke-subnets.bicep",
        STAMP_ROOT / "modules" / "hub-project-slice.bicep",
        STAMP_ROOT / "configs" / "common.bicepparam",
        STAMP_ROOT / "configs" / "cred-eus2-dev.bicepparam",
        STAMP_ROOT / "configs" / "cred-eus2-dev.sub.bicepparam",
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
        "10." + "116.",
        "10." + "118.",
        "verity" + "stream",
        "syn" + "optek",
        "az-eastus2-" + "mgmt-hub1-vnet",
    )
    for bad in forbidden_markers:
        assert bad not in lowered, f"Forbidden customer identifier leaked: {bad}"
    assert not re.search(r"\bmi" + r"2\b", lowered), "Forbidden customer identifier leaked"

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


def test_workload_aca_logs_route_to_the_shared_workspace_without_keys() -> None:
    for name in ("cred-eus-dev", "cred-eus2-dev"):
        baseline = STAMP_ROOT / "tests" / f"{name}.snapshot.json"
        resources = json.loads(baseline.read_text(encoding="utf-8"))["predictedResources"]
        env, = (r for r in resources if r["type"] == "Microsoft.App/managedEnvironments")
        app_insights, = (r for r in resources if r["type"] == "Microsoft.Insights/components")
        assert env["properties"]["infrastructureResourceGroup"] == f"ME_{env['name']}", name
        assert env["properties"]["appLogsConfiguration"] == {"destination": "azure-monitor"}, name
        assert "listkeys(" not in json.dumps(env).casefold(), name
        diagnostic, = (
            r for r in resources if r["type"] == "Microsoft.Insights/diagnosticSettings"
            and r["id"].startswith(env["id"] + "/providers/Microsoft.Insights/diagnosticSettings/")
        )
        props = diagnostic["properties"]
        assert props["workspaceId"] == app_insights["properties"]["WorkspaceResourceId"], name
        assert props["logAnalyticsDestinationType"] == "Dedicated", name
        assert {log["category"] for log in props["logs"] if log["enabled"]} == {
            "ContainerAppConsoleLogs", "ContainerAppSystemLogs",
        }, name
        assert {metric["category"] for metric in props["metrics"] if metric["enabled"]} == {"AllMetrics"}, name


def test_app_insights_handoff_outputs_are_non_secret() -> None:
    for name in ("cred-eus2-prd", "cred-eus2-dev", "cred-eus-dev", "msgpt-horizondb-eus-dev"):
        snapshot = json.loads((STAMP_ROOT / "tests" / f"{name}.snapshot.json").read_text(encoding="utf-8"))
        (app_insights,) = (r for r in snapshot["predictedResources"] if r["type"] == "Microsoft.Insights/components")
        outputs = snapshot["outputs"]
        assert outputs["appInsightsName"] == app_insights["name"], name
        assert outputs["appInsightsResourceId"] == app_insights["id"], name
        assert not re.search(
            r"secret|connectionstring|instrumentationkey|password|listkeys\(",
            json.dumps(outputs), re.IGNORECASE,
        ), name


def test_plane_one_handoff_with_no_container_apps() -> None:
    def without_container_apps(text: str) -> str:
        edited, count = re.subn(r"(?ms)^param containerApps = \{.*?^\}", "param containerApps = {}", text)
        assert count == 1
        return edited

    for region in ("eus", "eus2"):
        rows = _snapshot(
            STAMP_ROOT, f"cred-{region}-dev", f"rg-coe-credentialing-dev-{region}", edit=without_container_apps,
        )
        by_type: dict[str, list[dict]] = {}
        for row in rows:
            by_type.setdefault(row["type"], []).append(row)
        assert not by_type.get("Microsoft.App/containerApps")
        (vault,) = by_type["Microsoft.KeyVault/vaults"]
        assert vault["properties"]["enableRbacAuthorization"] is True
        _assert_foundry_telemetry(by_type)


def test_workload_aca_infrastructure_resource_group_override() -> None:
    override = "rg-coe-credentialing-aca-infra-dev-eus2"
    for name, rg in (("cred-eus2-dev", "rg-coe-credentialing-dev-eus2"), ("cred-eus2-dev.sub", None)):
        rows = _snapshot(
            STAMP_ROOT, name, rg,
            edit=lambda text: f"{text}\nparam workloadAcaInfrastructureResourceGroupName = '{override}'\n",
        )
        (environment,) = (r for r in rows if r["type"] == "Microsoft.App/managedEnvironments")
        assert environment["properties"]["infrastructureResourceGroup"] == override, name


def test_eastus_workload_spoke_consumption_hub_and_postgres() -> None:
    snapshot = json.loads((STAMP_ROOT / "tests/cred-eus-dev.snapshot.json").read_text(encoding="utf-8"))
    assert not snapshot["diagnostics"]
    rows = snapshot["predictedResources"]

    def resources(arm_type: str) -> list[dict]:
        return [row for row in rows if row["type"].lower() == arm_type.lower()]

    subnets = {r["properties"]["addressPrefix"]: r["id"] for r in resources("Microsoft.Network/virtualNetworks/subnets")}
    assert set(subnets) == {"10.240.16.0/26", "10.240.16.64/26"}
    assert all("/resourceGroups/rg-coe-cred-net-dev-eus/" in r for r in subnets.values())
    assert all("/virtualNetworks/vnet-coe-cred-dev-eus/" in r for r in subnets.values())
    assert not resources("Microsoft.Network/virtualNetworks")
    aca, = resources("Microsoft.App/managedEnvironments")
    assert (aca["location"], aca["name"]) == ("eastus", "cae-coe-credentialing-dev-eus")
    assert aca["properties"]["workloadProfiles"] == [{"name": "Consumption", "workloadProfileType": "Consumption"}]
    assert aca["properties"]["vnetConfiguration"]["infrastructureSubnetId"] == subnets["10.240.16.64/26"]
    apps = resources("Microsoft.App/containerApps")
    assert len(apps) == 2
    assert all(r["properties"]["environmentId"] == aca["id"] for r in apps)
    assert all(r["properties"]["template"]["scale"]["minReplicas"] == 0 for r in apps)
    assert not resources("Microsoft.CognitiveServices/accounts")
    assert not resources("Microsoft.Search/searchServices")
    assert not resources("Microsoft.DocumentDB/databaseAccounts")
    host, = resources("Microsoft.CognitiveServices/accounts/projects/capabilityHosts")
    hub_path = STAMP_ROOT.parent / "bicep-ai-foundry-hub/tests/hub01-eus-dev.snapshot.json"
    hub_rows = json.loads(hub_path.read_text(encoding="utf-8"))["predictedResources"]
    hub_account, = (r for r in hub_rows if r["type"] == "Microsoft.CognitiveServices/accounts")
    assert host["id"].startswith(hub_account["id"] + "/projects/")
    assert host["id"].endswith("/caphostproj")
    assert host["properties"]["capabilityHostKind"] == "Agents"
    postgres, = resources("Microsoft.DBforPostgreSQL/flexibleServers")
    assert postgres["location"] == "eastus" and postgres["name"].endswith("-eus")
    assert postgres["sku"] == {"name": "Standard_B2ms", "tier": "Burstable"}
    props = postgres["properties"]
    assert props["storage"]["storageSizeGB"] == 64
    assert props["highAvailability"]["mode"] == "Disabled"
    assert len(resources("Microsoft.KeyVault/vaults")) == len(resources("Microsoft.Storage/storageAccounts")) == 1
    _assert_postgres_private_endpoint(rows, explicit_dns=True)


def _predicted(stamp_name: str) -> list[dict]:
    snapshot = STAMP_ROOT / "tests" / f"{stamp_name}.snapshot.json"
    return json.loads(snapshot.read_text(encoding="utf-8"))["predictedResources"]


def _assignments(rows: list[dict], role_id: str) -> list[dict]:
    return [r for r in rows if r["type"] == "Microsoft.Authorization/roleAssignments"
            and r["properties"]["roleDefinitionId"].endswith("/" + role_id)]


def _assert_developer_group(rows: list[dict], group_id: str) -> None:
    (project,) = (r for r in rows if r["type"] == "Microsoft.CognitiveServices/accounts/projects")
    users = _assignments(rows, "53ca6127-db72-4b80-b1b0-d745d6d5456d")
    (group,) = (r for r in users if r["properties"]["principalType"] == "Group")
    (runtime,) = (r for r in users if r["properties"]["principalType"] == "ServicePrincipal")
    props = group["properties"]
    assert props["principalId"] == group_id
    guid_namespace = UUID("11fb06fb-712d-4ddd-98c7-e71bbd588830")
    expected = uuid5(guid_namespace, "-".join((project["id"], group_id, props["roleDefinitionId"])))
    assignment_root = project["id"] + "/providers/Microsoft.Authorization/roleAssignments/"
    assert group["id"] == assignment_root + str(expected)
    assert runtime["id"].startswith(assignment_root)
    assert not [r for r in rows if r["type"] == "Microsoft.Authorization/roleAssignments"
                and r["properties"]["principalId"] == group_id and r != group]


def test_shared_agent_stores_use_exact_project_scopes() -> None:
    rows = _predicted("cred-eus-dev")
    workspace_id = "00000000-0000-0000-0000-000000000601"
    (project,) = (r for r in rows if r["type"] == "Microsoft.CognitiveServices/accounts/projects")
    stores = {r["properties"]["category"]: r["properties"]["metadata"]["ResourceId"] for r in rows
              if r["type"] == "Microsoft.CognitiveServices/accounts/projects/connections"}
    project_blob_roles = [r for r in _assignments(rows, "ba92f5b4-2d11-453d-a403-e96b0029c9fe")
                          if project["id"] in r["properties"]["principalId"]]
    container_root = stores["AzureStorageAccount"] + "/blobServices/default/containers/"
    allowed_names = {f"{workspace_id}-{suffix}" for suffix in ("azureml-agent", "azureml-blobstore")}
    assert {r["id"].split("/providers/Microsoft.Authorization/")[0] for r in project_blob_roles} == {
        container_root + name for name in allowed_names
    }
    assert len(project_blob_roles) == len(allowed_names)
    assert not _assignments(rows, "b7e6dc6d-f1e8-4753-8033-0f276bb0955b")
    for row in project_blob_roles:
        props = row["properties"]
        assert props["conditionVersion"] == "2.0" and props["principalType"] == "ServicePrincipal"
        container = row["id"].split("/providers/Microsoft.Authorization/")[0].rsplit("/", 1)[-1]
        condition = props["condition"]
        actions = " AND ".join(
            f"!(ActionMatches{{'Microsoft.Storage/storageAccounts/blobServices/containers/blobs/{action}'}})"
            for action in ("read", "write", "delete", "add/action", "move/action")
        )
        assert condition == (
            f"(({actions}) OR (@Resource[Microsoft.Storage/storageAccounts/blobServices/containers:name] "
            f"StringEquals '{container}'))"
        )

    sql_roles = [r for r in rows if r["type"] == "Microsoft.DocumentDB/databaseAccounts/sqlRoleAssignments"]
    cosmos = stores["CosmosDb"]
    assert len({r["id"] for r in sql_roles}) == len(sql_roles) == 3
    assert {r["properties"]["scope"] for r in sql_roles} == {
        f"{cosmos}/dbs/enterprise_memory/colls/{workspace_id}-{suffix}"
        for suffix in ("agent-definitions-v1", "run-state-v1", "state-storage-v1")
    }
    for row in sql_roles:
        assert row["id"].startswith(cosmos + "/sqlRoleAssignments/")
        assert project["id"] in row["properties"]["principalId"]
        assert row["properties"]["roleDefinitionId"] == cosmos + "/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002"
    _assert_developer_group(rows, "00000000-0000-0000-0000-000000000602")


def test_shared_agent_store_isolation_is_opt_in() -> None:
    rows = _predicted("cred-eus2-prd")
    (project,) = (r for r in rows if r["type"] == "Microsoft.CognitiveServices/accounts/projects")
    (blob,) = (r for r in _assignments(rows, "ba92f5b4-2d11-453d-a403-e96b0029c9fe")
               if project["id"] in r["properties"]["principalId"])
    assert "/containers/" not in blob["id"] and not blob["properties"].get("condition")
    (sql,) = (r for r in rows if r["type"] == "Microsoft.DocumentDB/databaseAccounts/sqlRoleAssignments")
    assert sql["properties"]["scope"] == sql["id"].split("/sqlRoleAssignments/")[0]
    assert not [r for r in _assignments(rows, "53ca6127-db72-4b80-b1b0-d745d6d5456d")
                if r["properties"]["principalType"] == "Group"]


def test_shared_slice_database_scope_and_model_options() -> None:
    def edit(text: str) -> str:
        text, count = re.subn(r"(?ms)(^  cosmosIsolationScope: \{\n).*?(^  \})",
                              r"\1    databaseName: 'project_db'\n\2", text)
        assert count == 1
        text = text.replace("  '00000000-0000-0000-0000-000000000602'",
                            "  '00000000-0000-0000-0000-000000000602'\n  '00000000-0000-0000-0000-000000000602'")
        return text + """
param foundryModels = [
  {
    name: 'test-model'
    modelName: 'gpt-4.1'
    modelVersion: '2025-04-14'
    skuName: 'DataZoneStandard'
    capacity: 12
    raiPolicyName: 'Microsoft.DefaultV2'
    tags: {
      costcenter: 'ignored'
      workload: 'ignored'
      Purpose: 'test'
    }
  }
]
"""

    rows = _snapshot(STAMP_ROOT, "cred-eus-dev", "rg-coe-credentialing-dev-eus", edit=edit)
    (sql,) = (r for r in rows if r["type"] == "Microsoft.DocumentDB/databaseAccounts/sqlRoleAssignments")
    assert sql["properties"]["scope"] == sql["id"].split("/sqlRoleAssignments/")[0] + "/dbs/project_db"
    _assert_developer_group(rows, "00000000-0000-0000-0000-000000000602")
    (deployment,) = (r for r in rows if r["type"] == "Microsoft.CognitiveServices/accounts/deployments")
    assert deployment["apiVersion"] == "2026-09-01"
    assert deployment["properties"]["raiPolicyName"] == "Microsoft.DefaultV2"
    assert "modelProviderData" not in deployment["properties"]
    assert deployment["sku"] == {"name": "DataZoneStandard", "capacity": 12}
    tags = deployment["tags"]
    assert tags["CostCenter"] == "CC-1000-AI" and tags["Purpose"] == "test"
    assert tags["Workload"] == "credentialing" and tags["DeploymentMode"] == "DataZoneStandard"
    assert "costcenter" not in tags and "workload" not in tags


def test_shared_slice_isolation_rejects_unsafe_names() -> None:
    for old, new, message in (
        ("-azureml-agent'", "-azureml-*'", "allowedBlobContainerNames must contain exact lowercase Blob container names"),
        ("'enterprise_memory'", "'db/colls/other-project'", "cosmosIsolationScope must specify an exact database name"),
    ):
        _snapshot(STAMP_ROOT, "cred-eus-dev", "rg-coe-credentialing-dev-eus",
                  edit=lambda text: text.replace(old, new), failure=message)


def test_dedicated_project_group_access_through_subscription_entrypoint() -> None:
    group_id = "00000000-0000-0000-0000-000000000602"
    rows = _snapshot(STAMP_ROOT, "cred-eus2-dev.sub", None, edit=lambda text: text +
                     f"\nparam developerGroupPrincipalIds = ['{group_id}']\n")
    _assert_developer_group(rows, group_id)


def _assert_postgres_private_endpoint(rows: list[dict], *, explicit_dns: bool) -> None:
    (postgres,) = (r for r in rows if r["type"] == "Microsoft.DBforPostgreSQL/flexibleServers")
    props = postgres["properties"]
    assert props["version"] == "18"
    assert props["authConfig"] == {
        "activeDirectoryAuth": "Enabled",
        "passwordAuth": "Disabled",
        "tenantId": "00000000-0000-0000-0000-000000000001",
    }
    assert props["network"] == {"publicNetworkAccess": "Disabled"}
    assert not any(r["type"] == postgres["type"] + "/firewallRules" for r in rows)

    (endpoint,) = (
        r for r in rows if r["type"] == "Microsoft.Network/privateEndpoints"
        and any(c["properties"]["privateLinkServiceId"] == postgres["id"]
                for c in r["properties"]["privateLinkServiceConnections"])
    )
    (connection,) = endpoint["properties"]["privateLinkServiceConnections"]
    assert connection["properties"]["groupIds"] == ["postgresqlServer"]
    (subnet,) = (
        r for r in rows if r["type"] == "Microsoft.Network/virtualNetworks/subnets"
        and r["name"].endswith("/snet-pe-credentialing-dev")
    )
    assert endpoint["properties"]["subnet"]["id"] == subnet["id"]
    workload_rg = postgres["id"].split("/providers/", 1)[0]
    assert endpoint["id"].startswith(workload_rg + "/providers/")
    assert not subnet["id"].startswith(workload_rg + "/providers/")

    dns_groups = [r for r in rows if r["type"] == "Microsoft.Network/privateEndpoints/privateDnsZoneGroups"
                  and r["id"].startswith(endpoint["id"] + "/")]
    if explicit_dns:
        (dns,) = dns_groups
        (zone,) = dns["properties"]["privateDnsZoneConfigs"]
        assert zone["properties"]["privateDnsZoneId"].endswith(
            "/resourceGroups/rg-connectivity-hub-eus2/providers/Microsoft.Network/privateDnsZones/"
            "privatelink.postgres.database.azure.com"
        )
    else:
        assert not dns_groups


def _without_postgres_dns(text: str) -> str:
    return text.replace("  postgresPrivateDnsZoneResourceId: hubDns.postgres\n", "")


def test_postgres_private_endpoint_supports_policy_managed_dns() -> None:
    rows = _snapshot(STAMP_ROOT, "cred-eus-dev", "rg-coe-credentialing-dev-eus", edit=_without_postgres_dns)
    _assert_postgres_private_endpoint(rows, explicit_dns=False)


def test_postgres_networking_guards_fail_closed() -> None:
    def delegated(text: str) -> str:
        return text.replace("networkingMode: 'privateEndpoint'", "networkingMode: 'delegatedSubnet'")

    def with_delegated_subnet(text: str) -> str:
        return text.replace(
            "param network = {", "param network = {\n  postgresDelegatedSubnetResourceId: plat.postgresSubnetId"
        )

    def without_pe_subnet(text: str) -> str:
        return re.sub(r"(?m)^  privateEndpointSubnetResourceId: .*", "  privateEndpointSubnetResourceId: ''", text)

    def with_carved_postgres_subnet(text: str) -> str:
        return text.replace("    acaSubnetPrefix:", "    postgresSubnetPrefix: '10.240.16.128/27'\n    acaSubnetPrefix:")

    for edit, failure in (
        (without_pe_subnet, "privateEndpoint mode requires network.privateEndpointSubnetResourceId"),
        (with_delegated_subnet, "privateEndpoint mode must not set network.postgresDelegatedSubnetResourceId"),
        (with_carved_postgres_subnet, "privateEndpoint mode must not set network.postgresDelegatedSubnetResourceId"),
        (delegated, "delegatedSubnet mode requires network.postgresDelegatedSubnetResourceId"),
        (lambda text: _without_postgres_dns(with_delegated_subnet(delegated(text))),
         "delegatedSubnet mode requires network.postgresPrivateDnsZoneResourceId"),
    ):
        _snapshot(STAMP_ROOT, "cred-eus-dev", "rg-coe-credentialing-dev-eus", edit=edit, failure=failure)


def test_workload_cidr_cli_reads_both_file_formats_and_fails_closed() -> None:
    guard = _load_guard_module()
    runner = (STAMP_ROOT / "scripts/deploy-stack.sh").read_text(encoding="utf-8")
    assert "--approved-supernet|--reserved-cidrs-file)" in runner
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        preview = root / "preview.json"
        preview.write_text(json.dumps({"changes": [{
            "resourceId": "/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-example/providers/Microsoft.Network/virtualNetworks/vnet-example/subnets/snet-app",
            "changeType": "Create", "after": {"properties": {"addressPrefixes": ["10.240.16.64/26"]}},
        }]}), encoding="utf-8")

        def invoke(file: Path, approved: str) -> dict:
            stdout, stderr = StringIO(), StringIO()
            with redirect_stdout(stdout), redirect_stderr(stderr):
                status = guard.main(["--input", str(preview), "--approved-supernet", approved,
                                     "--reserved-cidrs-file", str(file)])
            assert status in {0, 1}
            return json.loads(stderr.getvalue() if status else stdout.getvalue())

        plain = root / "reserved ranges.txt"
        plain.write_text("# Review address allocations\n10.240.16.64/27 # occupied\n", encoding="utf-8")
        result = invoke(plain, "10.240.0.0/16")
        assert {v["rule"] for v in result["violations"]} == {"reserved_cidr_overlap"}
        json_file = root / "reserved.json"
        json_file.write_text('["10.240.17.0/24"]', encoding="utf-8")
        assert invoke(json_file, "10.240.16.0/24")["ok"]
        result = invoke(json_file, "2001:db8::/32")
        assert {v["rule"] for v in result["violations"]} == {"cidr_outside_approved_supernet"}
        json_file.write_text('{"cidr": "10.240.17.0/24"}', encoding="utf-8")
        assert invoke(json_file, "10.240.16.0/24")["error"] == "invalid_cidr_config"
        assert invoke(root / "missing.txt", "10.240.16.0/24")["error"] == "invalid_cidr_config"


def test_existing_workload_snapshots_keep_postgres_selection() -> None:
    for location, env in (("eus", "dev"), ("eus2", "dev"), ("eus2", "prd")):
        resources = _snapshot(STAMP_ROOT, f"cred-{location}-{env}", f"rg-coe-credentialing-{env}-{location}")
        versions = [r["properties"]["version"] for r in resources if r["type"] == "Microsoft.DBforPostgreSQL/flexibleServers"]
        assert versions == ([] if (location, env) == ("eus2", "dev") else ["18"])
        assert not any(r["type"].startswith("Microsoft.HorizonDb/") for r in resources)


def test_workload_horizondb_snapshot_proves_private_link_contract() -> None:
    resources = _snapshot(STAMP_ROOT, "msgpt-horizondb-eus-dev", "rg-coe-msgpt-dev-eus")
    (cluster,) = (r for r in resources if r["type"] == HORIZON_CLUSTER_TYPE)
    assert cluster["apiVersion"] == "2026-10-01-preview"
    assert cluster["properties"]["network"] == {"publicAccess": "Disabled"}
    assert cluster["properties"]["postgreSqlVersion"] == "17"
    assert not any(r["type"] == "Microsoft.DBforPostgreSQL/flexibleServers" for r in resources)

    (pool,) = (r for r in resources if r["type"] == f"{HORIZON_CLUSTER_TYPE}/pools")
    assert pool["name"] == f"{cluster['name']}/defaultpool"
    assert pool["properties"]["nodeCount"] == 1
    (group,) = (r for r in resources if r["type"] == "Microsoft.HorizonDb/parameterGroups")
    assert pool["properties"]["parameterGroup"] == {"applyMethod": "Immediate", "parameterGroupResourceId": group["id"]}
    (admin,) = (r for r in resources if r["type"] == f"{HORIZON_CLUSTER_TYPE}/microsoftEntraAdministrators")
    assert admin["name"] == f"{cluster['name']}/00000000-0000-0000-0000-000000000502"
    assert admin["properties"]["principalType"] == "Group"
    assert {
        r["name"].split("/")[-1]: r["properties"]["state"]
        for r in resources if r["type"] == f"{HORIZON_CLUSTER_TYPE}/authentications"
    } == {"microsoftEntra": "Enabled", "passwordMethod": "Disabled"}

    for kind, target in (("rw", cluster["name"]), ("ro", "defaultpool")):
        pe_name = f"pe-{cluster['name']}-{kind}"
        (pe,) = (r for r in resources if r["type"] == "Microsoft.Network/privateEndpoints" and r["name"] == pe_name)
        (connection,) = pe["properties"]["privateLinkServiceConnections"]
        assert connection["properties"]["privateLinkServiceId"] == cluster["id"]
        assert connection["properties"]["groupIds"] == [target]
        (dns,) = (r for r in resources if r["type"] == "Microsoft.Network/privateEndpoints/privateDnsZoneGroups"
                  and r["id"].startswith(pe["id"] + "/"))
        (zone,) = dns["properties"]["privateDnsZoneConfigs"]
        assert zone["properties"]["privateDnsZoneId"].endswith(f"/privateDnsZones/{HORIZON_DNS_ZONE}")

    # The flattened snapshot doesn't retain ARM dependencies; verify the PE loop's compiled dependency too.
    result = subprocess.run(
        [_bicep_cli(), "build", str(STAMP_ROOT / "modules/horizondb.bicep"), "--stdout"],
        capture_output=True, text=True, check=True, timeout=120,
    )
    assert not result.stderr.strip(), result.stderr
    template = json.loads(result.stdout)
    assert "defaultPool" in template["resources"]["endpoints"]["dependsOn"]


def test_workload_horizondb_uses_carved_pe_subnet() -> None:
    def carve_pe_subnet(text: str) -> str:
        return text.replace("privateEndpointSubnetResourceId: platform.peSubnetId", """privateEndpointSubnetResourceId: ''
  carveSubnetsEscapeHatch: {
    vnetResourceGroupName: 'rg-example-workload-network-dev-eus'
    vnetName: 'vnet-example-workload-dev-eus'
    privateEndpointSubnetPrefix: '10.240.16.0/26'
  }""")

    resources = _snapshot(STAMP_ROOT, "msgpt-horizondb-eus-dev", "rg-coe-msgpt-dev-eus", edit=carve_pe_subnet)
    _assert_horizondb_uses_carved_pe_subnet(STAMP_ROOT, resources, "snet-pe-msgpt-dev", "10.240.16.0/26")


def test_workload_horizondb_guards_fail_closed() -> None:
    name, rg = "msgpt-horizondb-eus-dev", "rg-coe-msgpt-dev-eus"
    for mode in ("ZoneRedundant", "AnyZone"):
        _snapshot(
            STAMP_ROOT, name, rg,
            edit=lambda text: text.replace("enableReadOnlyPrivateEndpoint: true", f"highAvailabilityMode: '{mode}'\n  nodeCount: 1"),
            failure="nodeCount >= 2",
        )
    _snapshot(
        STAMP_ROOT, name, rg,
        edit=lambda text: re.sub(r"(?m)^  horizonDbPrivateDnsZoneResourceId: .*\n", "", text),
        failure="network.horizonDbPrivateDnsZoneResourceId",
    )
    _snapshot(
        STAMP_ROOT, name, rg,
        edit=lambda text: text.replace("privateEndpointSubnetResourceId: platform.peSubnetId", "privateEndpointSubnetResourceId: ' '"),
        failure="Enabling horizonDb requires network.privateEndpointSubnetResourceId",
    )
    cred = (STAMP_ROOT / "configs/cred-eus-dev.bicepparam").read_text(encoding="utf-8")
    postgres = re.search(r"(?ms)^param postgres = \{.*?^\}", cred)
    assert postgres is not None
    _snapshot(
        STAMP_ROOT, name, rg, edit=lambda text: f"{text}\n{postgres.group()}\n",
        failure="Enable either postgres or horizonDb, not both.",
    )


def main() -> None:
    test_existing_workload_snapshots_keep_postgres_selection()
    test_workload_horizondb_snapshot_proves_private_link_contract()
    test_workload_horizondb_uses_carved_pe_subnet()
    test_workload_horizondb_guards_fail_closed()
    test_eastus_workload_spoke_consumption_hub_and_postgres()
    test_shared_agent_stores_use_exact_project_scopes()
    test_shared_agent_store_isolation_is_opt_in()
    test_shared_slice_database_scope_and_model_options()
    test_shared_slice_isolation_rejects_unsafe_names()
    test_dedicated_project_group_access_through_subscription_entrypoint()
    test_postgres_private_endpoint_supports_policy_managed_dns()
    test_postgres_networking_guards_fail_closed()
    test_workload_aca_logs_route_to_the_shared_workspace_without_keys()
    test_app_insights_handoff_outputs_are_non_secret()
    test_plane_one_handoff_with_no_container_apps()
    test_workload_aca_infrastructure_resource_group_override()
    test_workload_cidr_cli_reads_both_file_formats_and_fails_closed()
    test_whatif_guard_fails_closed_on_malformed_or_failed_envelopes()
    test_whatif_guard_blocks_rg_and_vnet_lifecycle_while_allowing_child_subnets()
    test_whatif_guard_cli_allow_rg_create_still_blocks_vnet_delete()
    test_production_snapshot_enforces_security_naming_and_split_rg_contracts()
    test_dev_hosted_agent_snapshot_and_deploy_stack_guards()
    test_bicep_mcp_best_practices_and_elegance_contracts()
    test_foundation_layout_and_sanitization()
    print("Bicep AI workload stamp contracts passed")


if __name__ == "__main__":
    main()
