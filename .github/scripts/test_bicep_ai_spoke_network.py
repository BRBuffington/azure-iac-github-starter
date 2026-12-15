#!/usr/bin/env python3
"""Offline spoke deployment contracts and guard behavior; no Azure login required."""

from __future__ import annotations

import importlib.util
import ipaddress
import itertools
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2] / "examples/bicep-ai-spoke-network"
GUARD_PATH = ROOT / "scripts/guard_whatif.py"
SPEC = importlib.util.spec_from_file_location("spoke_guard", GUARD_PATH)
assert SPEC and SPEC.loader
guard = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(guard)

PORTFOLIO = "portfolio-eus-prd"
PORTFOLIO_DEV = "portfolio-eus-dev"
PORTFOLIO_UAT = "portfolio-eus-uat"
POLICY_PATH = ROOT / "policies/private-endpoint-dns-dine.json"
SUPERNET_POLICY_PATH = ROOT / "policies/vnet-supernet-containment-deny.json"
ZONE_GROUP = "Microsoft.Network/privateEndpoints/privateDnsZoneGroups"
IPAM = "workload-ipam-eus-dev"
RG_ID = "/subscriptions/00000000-0000-0000-0000-000000000103/resourceGroups/rg-coe-network-prd-eus"
VNET_ID = f"{RG_ID}/providers/Microsoft.Network/virtualNetworks/vnet-coe-spoke-prd-eus"
SUBNET_ID = VNET_ID + "/subnets/snet-agent-ai-hub01-prd"


def evaluate(*changes, **flags):
    return guard.evaluate_whatif(json.dumps({"status": "Succeeded", "changes": changes}), **flags)


def change(resource_id, kind="Create", **data):
    return {"resourceId": resource_id, "changeType": kind, **data}


def rules(result):
    return {v["rule"] for v in result.get("violations", [])}


class GuardTests(unittest.TestCase):
    def test_detects_bgp_overlap_in_after_without_false_cross_family_overlap(self):
        preview = change(VNET_ID, after={"properties": {"addressSpace": {"addressPrefixes": ["10.240.0.25/21"]}}})
        self.assertEqual(rules(evaluate(preview, allow_vnet_create=True,
                                        reserved_cidrs=["10.240.3.0/24", "fd00::/8"])), {"reserved_cidr_overlap"})
        self.assertTrue(evaluate(preview, allow_vnet_create=True, reserved_cidrs=["10.240.8.0/21", "fd00::/8"],
                                 approved_supernet="10.240.0.0/21")["ok"])

    def test_rejects_outside_approved_ipv6_in_child_delta(self):
        preview = change(SUBNET_ID, "Modify", delta=[
            {"path": "properties.addressPrefixes", "children": [{"path": "[0]", "after": "fd00:1::/64"}]},
        ])
        for supernet in ("fd00::/32", "10.240.0.0/21"):
            with self.subTest(supernet=supernet):
                self.assertEqual(rules(evaluate(preview, approved_supernet=supernet)),
                                 {"cidr_outside_approved_supernet"})
        self.assertTrue(evaluate(preview, approved_supernet="fd00:1::/32")["ok"])

    def test_foundry_reserved_rules_cover_inline_after_and_indexed_delta(self):
        for cidr in ("172.30.79.3/24", "172.28.0.0/14", "192.168.0.0/23"):
            subnet = {"name": "SNET-AGENT-HUB", "properties": {"addressPrefix": cidr}}
            with self.subTest(cidr=cidr):
                embedded = change(VNET_ID, after={"properties": {"subnets": [subnet]}})
                self.assertEqual(rules(evaluate(embedded, allow_vnet_create=True)), {"foundry_agent_reserved_cidr"})
                delta = change(VNET_ID, "Modify", delta=[{"path": "properties.subnets[0]", "children": [
                    {"path": "name", "after": subnet["name"]},
                    {"path": "properties.addressPrefix", "after": cidr},
                ]}])
                self.assertEqual(rules(evaluate(delta)), {"foundry_agent_reserved_cidr"})
        full_delta = change(VNET_ID, "Modify", delta=[{"path": "properties", "after": {"subnets": [subnet]}}])
        self.assertIn("foundry_agent_reserved_cidr", rules(evaluate(full_delta)))
        child = change(SUBNET_ID, after={"properties": {"addressPrefix": "172.31.0.0/24"}})
        self.assertEqual(rules(evaluate(child)), {"foundry_agent_reserved_cidr"})

    def test_lifecycle_boundary_remains_protected(self):
        create = change(VNET_ID)
        self.assertEqual(rules(evaluate(create, allow_rg_create=True)), {"protected_rg_or_vnet_lifecycle"})
        self.assertTrue(evaluate(create, change(RG_ID), allow_vnet_create=True, allow_rg_create=True)["ok"])
        for resource_id in (RG_ID, VNET_ID):
            with self.subTest(resource_id=resource_id):
                self.assertEqual(rules(evaluate(change(resource_id, "Delete"), allow_vnet_create=True,
                                                allow_rg_create=True)), {"protected_rg_or_vnet_lifecycle"})
        parent_dns = change(VNET_ID, "Modify", delta=[{"path": "properties.dhcpOptions.dnsServers"}])
        self.assertEqual(rules(evaluate(parent_dns, allow_vnet_create=True)), {"protected_parent_vnet_modify"})
        self.assertEqual(rules(evaluate(change(SUBNET_ID, "Delete"), fail_on_delete=True)),
                         {"unexpected_resource_delete"})
        self.assertEqual(rules(evaluate(change(SUBNET_ID), fail_on_drift=True)), {"material_drift_detected"})

    def test_incomplete_network_preview_is_not_treated_as_clean(self):
        for kind in ("Deploy", "Unsupported"):
            with self.subTest(kind=kind):
                self.assertEqual(rules(evaluate(change(SUBNET_ID, kind))), {"unsupported_whatif_change"})
        bad = change(SUBNET_ID, after={"properties": {"addressPrefix": "not-a-cidr"}})
        self.assertEqual(rules(evaluate(bad)), {"invalid_network_cidr"})

    def test_cli_loads_text_and_json_reservations_and_blocks_apply(self):
        preview = change(SUBNET_ID, after={"properties": {"addressPrefix": "10.240.4.0/24"}})
        payload = json.dumps({"changes": [preview]})
        with tempfile.TemporaryDirectory() as directory:
            for filename, data in (("bgp.txt", "# routes\n10.240.0.0/21\n"), ("bgp.json", '["10.240.0.0/21"]')):
                with self.subTest(filename=filename):
                    reservation_file = Path(directory) / filename
                    reservation_file.write_text(data, encoding="utf-8")
                    result = subprocess.run([sys.executable, str(GUARD_PATH), "--reserved-cidrs-file", str(reservation_file)],
                                            input=payload, text=True, capture_output=True, check=False)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertEqual(rules(json.loads(result.stderr)), {"reserved_cidr_overlap"})


def snapshot_args(name, mode):
    rg, suffix = {
        IPAM: ("rg-coe-cred-net-dev-eus", "101"),
        PORTFOLIO_DEV: ("rg-coe-network-dev-eus", "101"),
        PORTFOLIO_UAT: ("rg-coe-network-uat-eus", "102"),
    }.get(name.removesuffix(".sub"), ("rg-coe-network-prd-eus", "103"))
    group_args = () if name.endswith(".sub") else ("--resource-group", rg)
    return ("snapshot", f"configs/{name}.bicepparam", "--mode", mode, "--location", "eastus", *group_args,
            "--subscription-id", f"00000000-0000-0000-0000-000000000{suffix}", "--tenant-id",
            "00000000-0000-0000-0000-000000000001", "--deployment-name", name)


def resources(snapshot, arm_type):
    return [r for r in snapshot["predictedResources"] if r["type"].lower() == arm_type]


def snapshot_file(path):
    return json.loads(path.read_text(encoding="utf-8"))


class PrivateDnsPolicyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.definition = snapshot_file(POLICY_PATH)
        cls.rule = cls.definition["policyRule"]
        cls.details = cls.rule["then"]["details"]

    def test_definition_parameters_and_endpoint_filter(self):
        self.assertEqual(self.definition["mode"], "Indexed")
        parameters = self.definition["parameters"]
        self.assertEqual(set(parameters), {"privateEndpointGroupId", "privateDnsZoneIds", "effect"})
        self.assertEqual(parameters["privateEndpointGroupId"]["type"], "String")
        zones = parameters["privateDnsZoneIds"]
        self.assertEqual(zones["type"], "Array")
        self.assertEqual(zones["metadata"]["strongType"], "Microsoft.Network/privateDnsZones")
        self.assertIs(zones["metadata"]["assignPermissions"], True)
        self.assertEqual(parameters["effect"]["type"], "String")
        self.assertEqual(parameters["effect"]["defaultValue"], "AuditIfNotExists")
        self.assertEqual(set(parameters["effect"]["allowedValues"]), {"AuditIfNotExists", "DeployIfNotExists", "Disabled"})
        self.assertEqual(self.rule["then"]["effect"], "[parameters('effect')]")
        group_ids = "Microsoft.Network/privateEndpoints/privateLinkServiceConnections[*].groupIds[*]"
        self.assertCountEqual(self.rule["if"]["allOf"], [
            {"field": "type", "equals": "Microsoft.Network/privateEndpoints"},
            {"field": "tags['ExcludePrivateDnsPolicy']", "notEquals": "true"},
            {"count": {"field": group_ids, "where": {
                "field": group_ids, "equals": "[parameters('privateEndpointGroupId')]",
            }}, "greaterOrEquals": 1},
        ])

    def test_existence_counts_missing_zones_in_one_group(self):
        self.assertEqual(self.details["type"], ZONE_GROUP)
        self.assertEqual(self.details["evaluationDelay"], "AfterProvisioningSuccess")
        zone_alias = f"{ZONE_GROUP}/privateDnsZoneConfigs[*].privateDnsZoneId"
        self.assertEqual(self.details["existenceCondition"], {
            "count": {"value": "[parameters('privateDnsZoneIds')]", "name": "zoneId", "where": {
                "count": {"field": zone_alias, "where": {"field": zone_alias, "equals": "[current('zoneId')]"}},
                "equals": 0,
            }},
            "equals": 0,
        })

    def test_incremental_deployment_contract(self):
        roles = "/providers/Microsoft.Authorization/roleDefinitions/"
        self.assertCountEqual(self.details["roleDefinitionIds"], [
            roles + "b12aa53e-6015-4669-85d0-8515ebb3ae7f",
            roles + "4d97b98b-1d4f-4787-a291-c67834d212e7",
        ])
        deployment = self.details["deployment"]["properties"]
        self.assertEqual(deployment["mode"], "Incremental")
        self.assertEqual(deployment["parameters"], {
            "privateEndpointName": {"value": "[field('name')]"},
            "privateEndpointGroupId": {"value": "[parameters('privateEndpointGroupId')]"},
            "privateDnsZoneIds": {"value": "[parameters('privateDnsZoneIds')]"},
        })
        template = deployment["template"]
        self.assertEqual(template["$schema"], "https://schema.management.azure.com/schemas/2019-04-01/deploymentTemplate.json#")
        self.assertEqual(template["parameters"], {
            "privateEndpointName": {"type": "string"},
            "privateEndpointGroupId": {"type": "string"},
            "privateDnsZoneIds": {"type": "array", "minLength": 1, "maxLength": 5},
        })
        group, = template["resources"]
        self.assertEqual(group["type"], ZONE_GROUP)
        self.assertEqual(group["apiVersion"], "2023-11-01")
        self.assertEqual(group["name"], "[concat(parameters('privateEndpointName'), '/default')]")
        copy, = group["properties"]["copy"]
        self.assertEqual(copy["name"], "privateDnsZoneConfigs")
        self.assertEqual(copy["count"], "[length(parameters('privateDnsZoneIds'))]")


class SupernetContainmentPolicyTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.definition = snapshot_file(SUPERNET_POLICY_PATH)

    def test_definition_parameters_and_metadata(self):
        self.assertEqual(set(self.definition), {"displayName", "description", "mode", "metadata", "parameters", "policyRule"})
        self.assertEqual(self.definition["mode"], "Indexed")
        self.assertEqual(self.definition["metadata"], {"category": "Network"})
        parameters = self.definition["parameters"]
        self.assertEqual(set(parameters), {"approvedSupernet", "effect"})
        approved = parameters["approvedSupernet"]
        self.assertEqual(set(approved), {"type", "metadata"})
        self.assertEqual(approved["type"], "String")
        self.assertEqual(set(approved["metadata"]), {"displayName", "description"})
        self.assertIn("CIDR", approved["metadata"]["displayName"])
        self.assertIn("canonical CIDR", approved["metadata"]["description"])
        self.assertIn("10.240.0.0/16", approved["metadata"]["description"])
        effect = parameters["effect"]
        self.assertEqual(set(effect), {"type", "allowedValues", "defaultValue", "metadata"})
        self.assertEqual(effect["type"], "String")
        self.assertEqual(effect["allowedValues"], ["Audit", "Deny", "Disabled"])
        self.assertEqual(effect["defaultValue"], "Deny")

    def test_rule_counts_every_prefix_with_a_family_guard_and_no_tag_bypass(self):
        alias = "Microsoft.Network/virtualNetworks/addressSpace.addressPrefixes[*]"
        supernet = "parameters('approvedSupernet')"
        prefix = f"current('{alias}')"
        rule = self.definition["policyRule"]
        self.assertEqual(rule, {
            "if": {"allOf": [
                {"field": "type", "equals": "Microsoft.Network/virtualNetworks"},
                {"count": {"field": alias, "where": {
                    "value": (
                        f"[if(equals(contains({supernet}, ':'), contains({prefix}, ':')), "
                        f"ipRangeContains({supernet}, {prefix}), false)]"
                    ),
                    "equals": False,
                }}, "greater": 0},
            ]},
            "then": {"effect": "[parameters('effect')]"},
        })
        count_condition = rule["if"]["allOf"][1]
        self.assertIs(count_condition["count"]["where"]["equals"], False)
        self.assertIs(type(count_condition["greater"]), int)

    def test_family_guarded_containment(self):
        cases = (
            ("10.240.0.0/16", "10.240.1.0/24", True),
            ("10.240.0.0/16", "10.241.1.0/24", False),
            ("10.240.0.0/16", "fd00:1:2::/64", False),
            ("fd00:1::/32", "fd00:1:2::/64", True),
        )
        for supernet, prefix, expected in cases:
            with self.subTest(supernet=supernet, prefix=prefix):
                # Like ipRangeContains, subnet_of raises for mixed IP families.
                contained = (
                    ipaddress.ip_network(prefix).subnet_of(ipaddress.ip_network(supernet))
                    if (":" in supernet) == (":" in prefix)
                    else False
                )
                self.assertIs(contained, expected)


class SnapshotTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        binary_name = "bicep.exe" if os.name == "nt" else "bicep"
        managed_cli = Path.home() / ".azure/bin" / binary_name
        cls.bicep_bin = os.environ.get("BICEP_BIN") or (str(managed_cli) if managed_cli.exists() else shutil.which(binary_name))
        if not cls.bicep_bin:
            raise RuntimeError("Install Bicep CLI 0.49.2 or set BICEP_BIN to its path")
        workspace = tempfile.TemporaryDirectory()
        cls.addClassCleanup(workspace.cleanup)
        cls.stamp = Path(workspace.name) / "spoke"
        shutil.copytree(ROOT, cls.stamp, ignore=shutil.ignore_patterns("scripts", "tests", "README.md"))

    def bicep(self, *args):
        return subprocess.run([self.bicep_bin, *args], cwd=self.stamp, capture_output=True, text=True,
                              timeout=90, check=False)

    def test_validate_checked_in_snapshots(self):
        for name in (PORTFOLIO, PORTFOLIO_DEV, PORTFOLIO_UAT, IPAM):
            with self.subTest(name=name):
                snapshot = f"{name}.snapshot.json"
                shutil.copyfile(ROOT / "tests" / snapshot, self.stamp / "configs" / snapshot)
                result = self.bicep(*snapshot_args(name, "Validate"))
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_subscription_wrapper_owns_resource_group_and_same_spoke(self):
        for config, env in ((PORTFOLIO, "prd"), (PORTFOLIO_UAT, "uat")):
            with self.subTest(config=config):
                self.assert_subscription_wrapper(config, f"rg-coe-network-{env}-eus")

    def assert_subscription_wrapper(self, config, resource_group):
        name = f"{config}.sub"
        parameters = self.stamp / "configs" / f"{name}.bicepparam"
        date_modified, modified_by = "2026-01-01T00:00:00Z", "platform@example.org"
        with parameters.open("a", encoding="utf-8") as fixture:
            fixture.write(f"\nparam dateModified = '{date_modified}'\nparam modifiedBy = '{modified_by}'\n")
        result = self.bicep(*snapshot_args(name, "Overwrite"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        snapshot = snapshot_file(self.stamp / "configs" / f"{name}.snapshot.json")
        self.assertEqual(snapshot["diagnostics"], [])
        rg, = resources(snapshot, guard.RG)
        self.assertEqual(rg["name"], resource_group)
        expected = snapshot_file(ROOT / "tests" / f"{config}.snapshot.json")
        self.assertEqual(snapshot["outputs"]["spokeNetwork"], expected["outputs"]["spokeNetwork"])
        vnet, = resources(expected, guard.VNET)
        expected_tags = vnet["tags"] | {"DateModified": date_modified, "ModifiedBy": modified_by}
        for arm_type in (guard.RG, guard.VNET, "microsoft.network/networksecuritygroups"):
            tagged, = resources(snapshot, arm_type)
            self.assertEqual(tagged["tags"], expected_tags)
        result = self.bicep(*snapshot_args(name, "Validate"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_policy_template_expands_one_or_multiple_zones_in_one_group(self):
        definition = snapshot_file(POLICY_PATH)
        template = definition["policyRule"]["then"]["details"]["deployment"]["properties"]["template"]
        (self.stamp / "policy-template.json").write_text(json.dumps(template), encoding="utf-8")
        hub = "/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-connectivity-hub"
        cases = {
            "blob": ("privatelink.blob.core.windows.net",),
            "account": ("privatelink.cognitiveservices.azure.com", "privatelink.openai.azure.com",
                        "privatelink.services.ai.azure.com"),
        }
        for group_id, zones in cases.items():
            with self.subTest(group_id=group_id):
                ids = [f"{hub}/providers/Microsoft.Network/privateDnsZones/{name}" for name in zones]
                name = f"policy-{group_id}"
                (self.stamp / f"{name}.bicepparam").write_text(
                    "using './policy-template.json'\nparam privateEndpointName = 'pe-example'\n"
                    f"param privateEndpointGroupId = '{group_id}'\nparam privateDnsZoneIds = {ids!r}\n",
                    encoding="utf-8",
                )
                result = self.bicep("snapshot", f"{name}.bicepparam", "--mode", "Overwrite",
                                    "--resource-group", "rg-coe-network-dev-eus")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                snap = snapshot_file(self.stamp / f"{name}.snapshot.json")
                self.assertEqual(snap["diagnostics"], [])
                group, = snap["predictedResources"]
                self.assertEqual(group["type"], ZONE_GROUP)
                self.assertEqual(group["name"], "pe-example/default")
                self.assertEqual(group["properties"]["privateDnsZoneConfigs"], [
                    {"name": f"{group_id}-{i}", "properties": {"privateDnsZoneId": zone_id}}
                    for i, zone_id in enumerate(ids)
                ])

    def test_spoke_resources_merge_default_provenance_tags(self):
        expected = {"Department Name", "CostCenter", "ApplicationName", "Environment", "Owner", "Maintainer",
                    "CreatedBy", "DateCreated", "DataClassification", "DeployedByRepo", "DateModified", "ModifiedBy"}
        for name in (PORTFOLIO, PORTFOLIO_DEV, PORTFOLIO_UAT, IPAM):
            with self.subTest(name=name):
                snap = snapshot_file(ROOT / "tests" / f"{name}.snapshot.json")
                vnet, = resources(snap, guard.VNET)
                nsg, = resources(snap, "microsoft.network/networksecuritygroups")
                self.assertEqual(vnet["tags"], nsg["tags"])
                self.assertEqual(set(vnet["tags"]), expected)
                self.assertEqual(vnet["tags"]["DateModified"], "[utcNow('yyyy-MM-ddTHH:mm:ssZ')]")
                self.assertEqual(vnet["tags"]["ModifiedBy"], "github-oidc@example.org")

    def test_portfolio_subnet_layout_and_safety_controls(self):
        for name, env, third_octet in ((PORTFOLIO, "prd", 0), (PORTFOLIO_DEV, "dev", 16), (PORTFOLIO_UAT, "uat", 8)):
            with self.subTest(name=name):
                self.assert_portfolio_layout(name, env, third_octet)

    def test_uat_snapshot_uses_expected_tags_and_workload_network_contributor(self):
        snapshot = snapshot_file(ROOT / "tests" / f"{PORTFOLIO_UAT}.snapshot.json")
        vnet, = resources(snapshot, guard.VNET)
        role, = resources(snapshot, "microsoft.authorization/roleassignments")
        self.assertEqual(vnet["tags"]["Environment"], "Uat")
        self.assertEqual(vnet["tags"]["Department Name"], "Platform Engineering")
        self.assertEqual(role["properties"]["principalId"], "00000000-0000-0000-0000-000000000703")

    def assert_portfolio_layout(self, name, env, third_octet):
        snapshot = snapshot_file(ROOT / "tests" / f"{name}.snapshot.json")
        self.assertEqual(snapshot["diagnostics"], [])
        vnet, = resources(snapshot, guard.VNET)
        space = vnet["properties"]["addressSpace"]
        expected_prefix = f"10.240.{third_octet}.0/21"
        self.assertEqual(space["addressPrefixes"], [expected_prefix])
        supernet = ipaddress.ip_network(expected_prefix)
        self.assertIsNone(space["ipamPoolPrefixAllocations"])
        subnets = {s["name"].split("/")[-1]: s for s in resources(snapshot, guard.SUBNET)}
        expected = {"aca": ("0.0/23", "Microsoft.App/environments"), "pe": ("2.0/23", None),
                    "agent-ai-hub01": ("4.0/24", "Microsoft.App/environments"),
                    "agent-ai-hub02": ("5.0/24", "Microsoft.App/environments"),
                    "runners": ("6.0/24", "GitHub.Network/networkSettings"), "apim": ("7.0/26", None),
                    "psql": ("7.64/27", "Microsoft.DBforPostgreSQL/flexibleServers")}
        self.assertEqual(set(subnets), {f"snet-{name}-{env}" for name in expected})
        nsg, = resources(snapshot, "microsoft.network/networksecuritygroups")
        rule, = nsg["properties"]["securityRules"]
        self.assertEqual(rule["name"], "DenyAllInBound")
        self.assertEqual([rule["properties"][k] for k in ("access", "direction", "priority")], ["Deny", "Inbound", 4096])
        networks = []
        for name, (suffix, delegation) in expected.items():
            props = subnets[f"snet-{name}-{env}"]["properties"]
            offset, host = suffix.split(".", 1)
            self.assertEqual(props["addressPrefix"], f"10.240.{third_octet + int(offset)}.{host}")
            self.assertEqual([d["properties"]["serviceName"] for d in props["delegations"]], [delegation] if delegation else [])
            self.assertEqual(props["networkSecurityGroup"]["id"], nsg["id"])
            self.assertFalse(props["defaultOutboundAccess"])
            networks.append(ipaddress.ip_network(props["addressPrefix"]))
        self.assertEqual(subnets[f"snet-pe-{env}"]["properties"]["privateEndpointNetworkPolicies"], "Disabled")
        self.assertTrue(all(n.subnet_of(supernet) for n in networks))
        self.assertFalse(any(a.overlaps(b) for a, b in itertools.combinations(networks, 2)))
        self.assertEqual(supernet.num_addresses - sum(n.num_addresses for n in networks), 160)
        self.assertEqual(snapshot["outputs"]["spokeNetwork"]["subnetResourceIds"], {n: s["id"] for n, s in subnets.items()})
        locks = resources(snapshot, "microsoft.authorization/locks")
        self.assertEqual([lock["properties"]["level"] for lock in locks], ["CanNotDelete"] if env == "prd" else [])
        role, = resources(snapshot, "microsoft.authorization/roleassignments")
        peer, = resources(snapshot, guard.VNET + "/virtualnetworkpeerings")
        self.assertTrue(role["id"].startswith(vnet["id"] + "/providers/"))
        self.assertTrue(role["properties"]["roleDefinitionId"].endswith("4d97b98b-1d4f-4787-a291-c67834d212e7"))
        self.assertTrue(peer["properties"]["remoteVirtualNetwork"]["id"].endswith("/vnet-connectivity-hub-eus2"))

    def test_ipam_uses_pool_and_size_at_each_scope_without_explicit_prefixes(self):
        snapshot = snapshot_file(ROOT / "tests" / f"{IPAM}.snapshot.json")
        vnet, = resources(snapshot, guard.VNET)
        space = vnet["properties"]["addressSpace"]
        self.assertIsNone(space["addressPrefixes"])
        allocation, = space["ipamPoolPrefixAllocations"]
        self.assertTrue(allocation["pool"]["id"].endswith("/ipamPools/pool-ai-spokes-eus"))
        self.assertEqual(allocation["numberOfIpAddresses"], "256")
        sizes = {}
        for subnet in resources(snapshot, guard.SUBNET):
            props = subnet["properties"]
            self.assertIsNone(props["addressPrefix"])
            self.assertIsNone(props["addressPrefixes"])
            entry, = props["ipamPoolPrefixAllocations"]
            self.assertEqual(entry["pool"], allocation["pool"])
            sizes[subnet["name"].split("/")[-1]] = entry["numberOfIpAddresses"]
        self.assertEqual(sizes, {"snet-aca-dev": "64", "snet-pe-dev": "64", "snet-psql-dev": "32"})
        self.assertNotRegex((ROOT / "configs" / f"{IPAM}.bicepparam").read_text(encoding="utf-8"), r"\d+\.\d+\.\d+\.\d+")

    def test_negative_bicep_parameter_evaluation(self):
        cases = (
            ("mixed-modes", IPAM, "param addressPrefixes = ['10.240.0.0/21']", "Specify exactly one"),
            ("missing-mode", PORTFOLIO, "param addressPrefixes = []", "Specify exactly one"),
            ("mixed-subnet", PORTFOLIO, "param subnets = [{ name: 'snet-pe-prd' }]", "same allocation mode"),
            ("reserved-agent", PORTFOLIO,
             "param subnets = [{ name: 'snet-agent-prd', addressPrefix: '172.28.0.0/14' }]", "Foundry-reserved CIDR"),
        )
        for name, base, override, reason in cases:
            with self.subTest(name=name):
                target = self.stamp / "configs" / f"{name}.bicepparam"
                original = (ROOT / "configs" / f"{base}.bicepparam").read_text(encoding="utf-8")
                param = override.split(" = ", 1)[0]
                updated, count = re.subn(rf"^{re.escape(param)} = [^\n]*$", override, original, flags=re.MULTILINE)
                self.assertLessEqual(count, 1)
                target.write_text(updated if count else f"{original}\n{override}\n", encoding="utf-8")
                # Build checks schema; snapshot evaluates cross-parameter ARM fail() expressions.
                build = self.bicep("build-params", f"configs/{name}.bicepparam", "--stdout")
                self.assertEqual(build.returncode, 0, build.stderr)
                result = self.bicep(*snapshot_args(name, "Overwrite"))
                report = result.stdout + result.stderr
                snapshot = target.with_suffix(".snapshot.json")
                if snapshot.exists():
                    data = snapshot_file(snapshot)
                    self.assertFalse(resources(data, guard.VNET))
                    report += str(data["diagnostics"])
                else:
                    self.assertNotEqual(result.returncode, 0, report)
                self.assertIn(reason, report)


if __name__ == "__main__":
    unittest.main()
