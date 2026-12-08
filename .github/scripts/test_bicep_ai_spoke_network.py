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
    rg, suffix = ("rg-coe-cred-net-dev-eus", "101") if name == IPAM else ("rg-coe-network-prd-eus", "103")
    group_args = () if name.endswith(".sub") else ("--resource-group", rg)
    return ("snapshot", f"configs/{name}.bicepparam", "--mode", mode, "--location", "eastus", *group_args,
            "--subscription-id", f"00000000-0000-0000-0000-000000000{suffix}", "--tenant-id",
            "00000000-0000-0000-0000-000000000001", "--deployment-name", name)


def resources(snapshot, arm_type):
    return [r for r in snapshot["predictedResources"] if r["type"].lower() == arm_type]


def snapshot_file(path):
    return json.loads(path.read_text(encoding="utf-8"))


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

    def test_validate_both_checked_in_snapshots(self):
        for name in (PORTFOLIO, IPAM):
            with self.subTest(name=name):
                snapshot = f"{name}.snapshot.json"
                shutil.copyfile(ROOT / "tests" / snapshot, self.stamp / "configs" / snapshot)
                result = self.bicep(*snapshot_args(name, "Validate"))
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_subscription_wrapper_owns_resource_group_and_same_spoke(self):
        name = f"{PORTFOLIO}.sub"
        result = self.bicep(*snapshot_args(name, "Overwrite"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        snapshot = snapshot_file(self.stamp / "configs" / f"{name}.snapshot.json")
        self.assertEqual(snapshot["diagnostics"], [])
        rg, = resources(snapshot, guard.RG)
        self.assertEqual(rg["name"], "rg-coe-network-prd-eus")
        expected = snapshot_file(ROOT / "tests" / f"{PORTFOLIO}.snapshot.json")
        self.assertEqual(snapshot["outputs"]["spokeNetwork"], expected["outputs"]["spokeNetwork"])
        result = self.bicep(*snapshot_args(name, "Validate"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_portfolio_subnet_layout_and_safety_controls(self):
        snapshot = snapshot_file(ROOT / "tests" / f"{PORTFOLIO}.snapshot.json")
        vnet, = resources(snapshot, guard.VNET)
        space = vnet["properties"]["addressSpace"]
        supernet = ipaddress.ip_network(space["addressPrefixes"][0])
        self.assertEqual(str(supernet), "10.240.0.0/21")
        self.assertIsNone(space["ipamPoolPrefixAllocations"])
        subnets = {s["name"].split("/")[-1]: s for s in resources(snapshot, guard.SUBNET)}
        expected = {"aca": ("0.0/23", "Microsoft.App/environments"), "pe": ("2.0/23", None),
                    "agent-ai-hub01": ("4.0/24", "Microsoft.App/environments"),
                    "agent-ai-hub02": ("5.0/24", "Microsoft.App/environments"),
                    "runners": ("6.0/24", "GitHub.Network/networkSettings"), "apim": ("7.0/26", None),
                    "psql": ("7.64/27", "Microsoft.DBforPostgreSQL/flexibleServers")}
        self.assertEqual(set(subnets), {f"snet-{name}-prd" for name in expected})
        nsg, = resources(snapshot, "microsoft.network/networksecuritygroups")
        rule, = nsg["properties"]["securityRules"]
        self.assertEqual(rule["name"], "DenyAllInBound")
        self.assertEqual([rule["properties"][k] for k in ("access", "direction", "priority")], ["Deny", "Inbound", 4096])
        networks = []
        for name, (suffix, delegation) in expected.items():
            props = subnets[f"snet-{name}-prd"]["properties"]
            self.assertEqual(props["addressPrefix"], f"10.240.{suffix}")
            self.assertEqual([d["properties"]["serviceName"] for d in props["delegations"]], [delegation] if delegation else [])
            self.assertEqual(props["networkSecurityGroup"]["id"], nsg["id"])
            self.assertFalse(props["defaultOutboundAccess"])
            networks.append(ipaddress.ip_network(props["addressPrefix"]))
        self.assertEqual(subnets["snet-pe-prd"]["properties"]["privateEndpointNetworkPolicies"], "Disabled")
        self.assertTrue(all(n.subnet_of(supernet) for n in networks))
        self.assertFalse(any(a.overlaps(b) for a, b in itertools.combinations(networks, 2)))
        self.assertEqual(supernet.num_addresses - sum(n.num_addresses for n in networks), 160)
        self.assertEqual(snapshot["outputs"]["spokeNetwork"]["subnetResourceIds"], {n: s["id"] for n, s in subnets.items()})
        lock, = resources(snapshot, "microsoft.authorization/locks")
        role, = resources(snapshot, "microsoft.authorization/roleassignments")
        peer, = resources(snapshot, guard.VNET + "/virtualnetworkpeerings")
        self.assertEqual(lock["properties"]["level"], "CanNotDelete")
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
