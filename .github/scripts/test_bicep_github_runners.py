#!/usr/bin/env python3
"""Offline runner resource and guarded deployment contracts."""

import importlib.util
import ipaddress
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2] / 'examples/bicep-github-runners'
GUARD = ROOT / 'scripts/guard_whatif.py'
SPEC = importlib.util.spec_from_file_location('runner_guard', GUARD)
assert SPEC and SPEC.loader
guard = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(guard)
APN = 'runners-apn-eus-prd'
APN_VNET = 'runners-apn-vnet-eus-prd'
ACA = 'runners-aca-eus-dev'
ACA_PREFIX = '10.240.24.0/23'
PRD_SUB = '00000000-0000-0000-0000-000000000103'
DEV_SUB = '00000000-0000-0000-0000-000000000101'
TENANT = '00000000-0000-0000-0000-000000000001'
RG = f'/subscriptions/{PRD_SUB}/resourceGroups/rg-coe-network-prd-eus'
RUNNER_RG = f'/subscriptions/{PRD_SUB}/resourceGroups/rg-coe-runners-prd-eus'
VNET = f'{RG}/providers/Microsoft.Network/virtualNetworks/vnet-coe-spoke-prd-eus'
OWNED_VNET = f'{RUNNER_RG}/providers/Microsoft.Network/virtualNetworks/vnet-coe-runners-prd-eus'
SUBNET = f'{VNET}/subnets/snet-runners-prd'


def preview(rid, kind, **content):
    return json.dumps({'status': 'Succeeded', 'changes': [{'resourceId': rid, 'changeType': kind, **content}]})


def violations(result):
    return {v['rule'] for v in result['violations']}


class GuardTests(unittest.TestCase):
    def test_parent_vnet_and_foreign_rg_are_never_written(self):
        for rid, rule in ((RG, 'protected_resource_group'), (VNET, 'protected_parent_vnet')):
            for kind in ('Create', 'Modify', 'Delete', 'Deploy'):
                with self.subTest(rid=rid, kind=kind):
                    result = guard.evaluate_whatif(preview(rid, kind, delta=[{'path': 'tags.Name'}]),
                                                   owned_rg_id=RUNNER_RG)
                    self.assertEqual(violations(result), {rule})

    def test_wrapper_only_allows_owned_rg_create_and_tags(self):
        self.assertTrue(guard.evaluate_whatif(preview(RUNNER_RG, 'Create'), owned_rg_id=RUNNER_RG)['ok'])
        for path, allowed in (('tags.DateModified', True), ('location', False)):
            with self.subTest(path=path):
                result = guard.evaluate_whatif(preview(RUNNER_RG, 'Modify', delta=[{'path': path}]),
                                               owned_rg_id=RUNNER_RG)
                self.assertEqual(result.get('ok', False), allowed)
        self.assertEqual(violations(guard.evaluate_whatif(preview(RUNNER_RG, 'Delete'), owned_rg_id=RUNNER_RG)),
                         {'protected_resource_group'})

    def test_owned_vnet_requires_opt_in_and_exact_rg(self):
        create = {'properties': {'addressSpace': {'addressPrefixes': ['10.240.26.0/23']}}}
        cases = ((OWNED_VNET, True, RUNNER_RG.upper(), True),
                 (OWNED_VNET, False, RUNNER_RG, False),
                 (OWNED_VNET, True, '', False),
                 (VNET, True, RUNNER_RG, False),
                 (OWNED_VNET.replace('-prd-eus/', '-prd-eus-other/', 1), True, RUNNER_RG, False))
        for rid, opt_in, owner, allowed in cases:
            with self.subTest(rid=rid, opt_in=opt_in, owner=owner):
                result = guard.evaluate_whatif(preview(rid, 'Create', after=create),
                                               allow_owned_vnet=opt_in, owned_rg_id=owner,
                                               approved_supernet='10.240.16.0/20')
                if allowed:
                    self.assertTrue(result['ok'])
                else:
                    self.assertEqual(violations(result), {'protected_parent_vnet'})

    def test_owned_vnet_lifecycle_and_nested_cidrs(self):
        def evaluate(kind, *, approved='10.240.16.0/20', **content):
            return guard.evaluate_whatif(preview(OWNED_VNET, kind, **content),
                                         allow_owned_vnet=True, owned_rg_id=RUNNER_RG,
                                         approved_supernet=approved, reserved_cidrs=['10.240.28.0/24'])

        for kind in ('Delete', 'Deploy'):
            self.assertEqual(violations(evaluate(kind)), {'delete_or_unevaluated_change'})
        self.assertEqual(violations(evaluate('Modify', approved=None)), {'missing_approved_supernet'})

        after = {'properties': {'subnets': [{'properties': {'addressPrefix': '10.240.28.0/24'}}]}}
        self.assertEqual(violations(evaluate('Create', after=after)), {'missing_vnet_prefix', 'reserved_cidr_overlap'})
        after['properties']['addressSpace'] = {'addressPrefixes': ['10.240.32.0/23']}
        self.assertEqual(violations(evaluate('Create', after=after)),
                         {'cidr_outside_approved_supernet', 'reserved_cidr_overlap'})
        delta = [{'path': 'properties.addressSpace', 'children': [
                     {'path': 'addressPrefixes', 'children': [{'path': '[0]', 'after': '10.240.26.0/23'}]}]},
                 {'path': 'properties.subnets[0]', 'after': {'properties': {'addressPrefixes': ['fd01::/64']}}}]
        self.assertEqual(violations(evaluate('Modify', delta=delta)), {'cidr_outside_approved_supernet'})
        delta[1] = {'path': 'properties.subnets[0].properties.addressPrefix', 'after': '10.240.26.0/24'}
        self.assertTrue(evaluate('Modify', delta=delta)['ok'])

    def test_subnet_create_and_nested_modify_check_prefixes(self):
        after = {'properties': {'addressPrefix': '10.240.20.0/23'}}
        self.assertTrue(guard.evaluate_whatif(preview(SUBNET, 'Create', after=after),
                                             approved_supernet='10.240.16.0/20')['ok'])
        result = guard.evaluate_whatif(preview(SUBNET, 'Create', after=after),
                                       approved_supernet='10.240.16.0/22', reserved_cidrs=['10.240.21.0/24', 'fd00::/8'])
        self.assertEqual(violations(result), {'cidr_outside_approved_supernet', 'reserved_cidr_overlap'})
        delta = [{'path': 'properties.addressPrefixes', 'children': [{'path': '[0]', 'after': 'fd01::/64'}]}]
        result = guard.evaluate_whatif(preview(SUBNET, 'Modify', delta=delta), approved_supernet='10.240.16.0/20')
        self.assertEqual(violations(result), {'cidr_outside_approved_supernet'})

    def test_subnet_modify_requires_approval_for_visible_prefixes(self):
        delta = [{'path': 'properties.addressPrefix', 'after': '10.240.20.0/23'}]
        result = guard.evaluate_whatif(preview(SUBNET, 'Modify', delta=delta))
        self.assertEqual(violations(result), {'missing_approved_supernet'})
        self.assertTrue(guard.evaluate_whatif(preview(SUBNET, 'Modify', delta=delta),
                                              approved_supernet='10.240.16.0/20')['ok'])
        self.assertTrue(guard.evaluate_whatif(
            preview(SUBNET, 'Modify', delta=[{'path': 'tags.Name'}])
        )['ok'])

    def test_subnet_create_requires_approved_supernet_but_other_creates_do_not(self):
        after = {'properties': {'addressPrefix': '10.240.20.0/23'}}
        result = guard.evaluate_whatif(preview(SUBNET, 'Create', after=after))
        self.assertEqual(violations(result), {'missing_approved_supernet'})
        network_settings = (
            f'{RUNNER_RG}/providers/GitHub.Network/networkSettings/example'
        )
        self.assertTrue(guard.evaluate_whatif(preview(network_settings, 'Create'))['ok'])

    def test_nonreviewable_preview_is_blocked(self):
        self.assertIn('error', guard.evaluate_whatif('{"status":"Failed", "changes":[]}'))
        self.assertIn('error', guard.evaluate_whatif('{"changes":[],"diagnostics":[{"code":"Skipped"}]}'))
        for kind, rule in (('Delete', 'delete_or_unevaluated_change'), ('Deploy', 'delete_or_unevaluated_change'),
                           ('Unsupported', 'unsupported_whatif_change'),
                           ('Create', {'missing_approved_supernet', 'missing_subnet_prefix'})):
            with self.subTest(kind=kind):
                result = guard.evaluate_whatif(preview(SUBNET, kind))
                expected = rule if isinstance(rule, set) else {rule}
                self.assertEqual(violations(result), expected)
                self.assertEqual(result['unsupported_count'], int(kind == 'Unsupported'))

    def test_cli_checks_json_and_text_reservations(self):
        raw = preview(SUBNET, 'Create', after={'properties': {'addressPrefix': '10.240.20.0/23'}})
        with tempfile.TemporaryDirectory() as directory:
            for name, content in (('reserved.json', '["10.240.20.0/24"]'), ('reserved.txt', '10.240.20.0/24 # route')):
                with self.subTest(name=name):
                    path = Path(directory) / name
                    path.write_text(content, encoding='utf-8')
                    result = subprocess.run([sys.executable, str(GUARD), '--reserved-cidrs-file', str(path),
                                             '--approved-supernet', '10.240.16.0/20'],
                                            input=raw, text=True, capture_output=True, check=False)
                    self.assertEqual(result.returncode, 1, result.stderr)
                    self.assertEqual(violations(json.loads(result.stderr)), {'reserved_cidr_overlap'})

    def wrapper(self, *flags, command=None, **env):
        git_bash = Path(os.environ.get('ProgramFiles', 'C:/Program Files')) / 'Git/bin/bash.exe'
        bash = str(git_bash) if os.name == 'nt' and git_bash.is_file() else shutil.which('bash')
        self.assertIsNotNone(bash, 'Bash is required to exercise the stack wrapper')
        entry = ['-c', command, 'wrapper-test'] if command else []
        return subprocess.run([bash, *entry, 'scripts/deploy-stack.sh', '--subscription', PRD_SUB,
                               '--resource-group', 'rg-coe-runners-prd-eus', '--stack-name', 'example',
                               '--parameters', f'configs/{APN}.bicepparam', *flags], cwd=ROOT,
                              env={**os.environ, **env}, text=True, capture_output=True, check=False)

    def test_apply_requires_explicit_deny_mode_before_tools_run(self):
        result = self.wrapper('--apply')
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn('--apply requires an explicit --deny-mode', result.stderr)

    def test_wrapper_previews_before_apply_and_never_applies_blocked_preview(self):
        mock_az = r"""
          az() {
            case "$1:$3" in
              deployment:what-if) printf '%s\n' "$PREVIEW" ;;
              stack:create) printf 'STACK %s\n' "$*" ;;
              *) return 3 ;;
            esac
          }
          export -f az
          bash "$@"
        """
        clean = '{"status":"Succeeded","changes":[]}'
        denied = preview(VNET, 'Modify')
        owned = preview(OWNED_VNET, 'Create', after={'properties': {'addressSpace': {'addressPrefixes': ['10.240.26.0/23']}}})
        vnet_flags = ('--allow-owned-vnet', '--approved-supernet', '10.240.16.0/20')
        apply_flags = ('--apply', '--deny-mode', 'none', '--allow-offline-no-origin')
        for raw, flags, status, applied in ((clean, (), 0, False), (clean, apply_flags, 0, True),
                                            (denied, apply_flags, 1, False), (denied, vnet_flags, 1, False),
                                            (owned, (), 1, False), (owned, vnet_flags, 0, False),
                                            (owned, (*vnet_flags, '--scope', 'sub'), 0, False)):
            with self.subTest(flags=flags, status=status):
                result = self.wrapper(*flags, command=mock_az, PREVIEW=raw, BICEP_BIN='true', PYTHON_BIN=sys.executable)
                self.assertEqual(result.returncode, status, result.stderr)
                self.assertEqual('STACK ' in result.stdout, applied)
                if applied:
                    self.assertIn('--action-on-unmanage detachAll', result.stdout)
                    self.assertNotIn('--deny-settings-apply-to-child-scopes', result.stdout)

class SnapshotTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        binary = 'bicep.exe' if os.name == 'nt' else 'bicep'
        managed_cli = Path.home() / '.azure/bin' / binary
        cls.bicep = os.environ.get('BICEP_BIN') or (str(managed_cli) if managed_cli.exists() else shutil.which(binary))
        if not cls.bicep:
            raise RuntimeError('Install Bicep CLI 0.49.2 or set BICEP_BIN')
        workspace = tempfile.TemporaryDirectory()
        cls.addClassCleanup(workspace.cleanup)
        cls.stamp = Path(workspace.name) / 'stamp'
        shutil.copytree(ROOT, cls.stamp, ignore=shutil.ignore_patterns('scripts', 'tests', 'README.md'))

    def snapshot(self, name, mode, *, aca=False, sub_scope=False):
        scope = [] if sub_scope else ['--resource-group', f'rg-coe-runners-{"dev" if aca else "prd"}-eus']
        return subprocess.run([self.bicep, 'snapshot', f'configs/{name}.bicepparam', '--mode', mode,
                               '--location', 'eastus', '--deployment-name', name, '--tenant-id', TENANT,
                               '--subscription-id', DEV_SUB if aca else PRD_SUB, *scope],
                              cwd=self.stamp, text=True, encoding='utf-8', capture_output=True, timeout=90, check=False)

    def load(self, name, *, baseline=False):
        folder = ROOT / 'tests' if baseline else self.stamp / 'configs'
        payload = json.loads((folder / f'{name}.snapshot.json').read_text(encoding='utf-8'))
        self.assertEqual(payload['diagnostics'], [])
        return payload, {r['type'].lower(): r for r in payload['predictedResources']}

    def assert_snapshot_ok(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def variant(self, base, name, edit):
        configs = self.stamp / 'configs'
        (configs / f'{name}.bicepparam').write_text(edit((configs / f'{base}.bicepparam').read_text(encoding='utf-8')),
                                                   encoding='utf-8')

    def test_validate_checked_in_snapshots(self):
        for name in (APN, ACA, APN_VNET):
            with self.subTest(name=name):
                relative = f'{name}.snapshot.json'
                shutil.copyfile(ROOT / 'tests' / relative, self.stamp / 'configs' / relative)
                self.assert_snapshot_ok(self.snapshot(name, 'Validate', aca=name == ACA))

    def test_subscription_wrapper_owns_only_runner_rg_and_same_apn(self):
        for base in (APN, APN_VNET):
            with self.subTest(base=base):
                name = f'{base}.sub'
                self.assert_snapshot_ok(self.snapshot(name, 'Overwrite', sub_scope=True))
                self.assert_snapshot_ok(self.snapshot(name, 'Validate', sub_scope=True))
                snapshot, resources = self.load(name)
                baseline, _ = self.load(base, baseline=True)
                self.assertEqual(resources['microsoft.resources/resourcegroups']['id'], RUNNER_RG)
                self.assertEqual(snapshot['outputs'], baseline['outputs'])

    def test_workflow_oidc_creates_distinct_plan_and_apply_uamis(self):
        oidc = "\nparam workflowOidc = { githubOrganization: 'example-org', repositories: ['example-app'] }\n"
        for sub_scope in (False, True):
            with self.subTest(sub_scope=sub_scope):
                name = 'oidc-sub' if sub_scope else 'oidc-rg'
                self.variant(f'{APN}.sub' if sub_scope else APN, name, lambda s: s + oidc)
                self.assert_snapshot_ok(self.snapshot(name, 'Overwrite', sub_scope=sub_scope))
                snapshot, _ = self.load(name)
                identities = {r['name']: r['id'] for r in snapshot['predictedResources']
                              if r['type'].lower() == 'microsoft.managedidentity/userassignedidentities'}
                self.assertEqual(set(identities), {'id-coe-runners-plan-prd-eus', 'id-coe-runners-apply-prd-eus'})
                credentials = [r for r in snapshot['predictedResources']
                               if r['type'].endswith('/federatedIdentityCredentials')]
                self.assertEqual(len(credentials), 8)
                for identity, suffix in (('plan', ''), ('apply', '-apply')):
                    parent = identities[f'id-coe-runners-{identity}-prd-eus']
                    actual = [r for r in credentials if r['id'].startswith(f'{parent}/')]
                    names = {r['id'].rsplit('/', 1)[-1] for r in actual}
                    self.assertEqual(len(names), len(actual))
                    self.assertTrue(all(name.startswith('gh-') for name in names))
                    self.assertEqual({r['properties']['subject'] for r in actual}, {
                        f'repo:example-org/example-app:environment:{env}{suffix}'
                        for env in ('dev-pilot', 'dev', 'uat', 'prd')
                    })
                    for r in actual:
                        self.assertEqual(r['properties']['issuer'], 'https://token.actions.githubusercontent.com')
                        self.assertEqual(r['properties']['audiences'], ['api://AzureADTokenExchange'])

        by_order = []
        for name, repos in (('oidc-ab', "['example-a', 'example-b']"), ('oidc-ba', "['example-b', 'example-a']")):
            self.variant(APN, name, lambda s: s + oidc.replace("['example-app']", repos))
            self.assert_snapshot_ok(self.snapshot(name, 'Overwrite'))
            snapshot, _ = self.load(name)
            by_order.append({(r['id'], r['properties']['subject']) for r in snapshot['predictedResources']
                             if r['type'].endswith('/federatedIdentityCredentials')})
        self.assertEqual(len(by_order[0]), 16)
        self.assertEqual(*by_order)

        self.variant(APN, 'oidc-overlap', lambda s: s + oidc.replace("['example-app']", "['example-app'], applyEnvironments: ['DEV']"))
        result = self.snapshot('oidc-overlap', 'Overwrite')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('no duplicates or overlap', result.stderr)

    def test_apn_uses_existing_subnet_and_retains_provider_tag(self):
        snapshot, resources = self.load(APN, baseline=True)
        self.assertEqual(set(resources), {'github.network/networksettings', 'microsoft.authorization/locks'})
        settings = resources['github.network/networksettings']
        self.assertEqual(settings['properties']['subnetId'], SUBNET)
        self.assertEqual(settings['properties']['businessId'], '904827163')
        self.assertIn("'GitHubId'", settings['tags'])
        self.assertIn('union(', settings['tags'])
        self.assertEqual(resources['microsoft.authorization/locks']['properties']['level'], 'CanNotDelete')
        self.assertEqual(snapshot['outputs']['runnerStamp']['githubNetworkSettingsResourceId'], settings['id'])
        self.assertEqual(snapshot['outputs']['runnerStamp']['runnerVnetResourceId'], '')

    def test_apn_creates_owned_vnet_subnet_and_firewall_route(self):
        snapshot, resources = self.load(APN_VNET, baseline=True)
        vnet = resources['microsoft.network/virtualnetworks']
        self.assertEqual(vnet['id'], OWNED_VNET)
        self.assertEqual(vnet['properties']['addressSpace']['addressPrefixes'], ['10.240.26.0/23'])
        self.assertEqual(vnet['properties']['dhcpOptions']['dnsServers'], ['10.240.0.4', '10.240.0.5'])
        self.assertTrue(any(r['id'].startswith(vnet['id'] + '/providers/Microsoft.Authorization/locks/')
                            and r['properties']['level'] == 'CanNotDelete' for r in snapshot['predictedResources']))
        subnet = resources['microsoft.network/virtualnetworks/subnets']
        props = subnet['properties']
        self.assertEqual(props['addressPrefix'], '10.240.26.0/24')
        self.assertFalse(props['defaultOutboundAccess'])
        self.assertEqual(props['privateEndpointNetworkPolicies'], 'Enabled')
        self.assertEqual(props['delegations'][0]['properties']['serviceName'], 'GitHub.Network/networkSettings')
        nsg = resources['microsoft.network/networksecuritygroups']
        self.assertEqual(props['networkSecurityGroup']['id'], nsg['id'])
        self.assertEqual([r['name'] for r in nsg['properties']['securityRules']], ['DenyAllInBound'])
        table = resources['microsoft.network/routetables']
        self.assertEqual(props['routeTable']['id'], table['id'])
        self.assertFalse(table['properties']['disableBgpRoutePropagation'])
        self.assertEqual(table['properties']['routes'], [{'name': 'DefaultToHubFirewall', 'properties': {
            'addressPrefix': '0.0.0.0/0', 'nextHopType': 'VirtualAppliance', 'nextHopIpAddress': '10.240.0.68',
        }}])
        self.assertEqual(resources['github.network/networksettings']['properties']['subnetId'], subnet['id'])
        self.assertEqual(snapshot['outputs']['runnerStamp']['runnerVnetResourceId'], vnet['id'])
        self.assertEqual(snapshot['outputs']['runnerStamp']['runnerSubnetResourceId'], subnet['id'])

    def test_apn_reuses_network_controls_and_peers_to_hub(self):
        name = 'apn-owned-vnet-with-hub'
        route = f'{RG}/providers/Microsoft.Network/routeTables/rt-existing'
        nsg = f'{RG}/providers/Microsoft.Network/networkSecurityGroups/nsg-existing'
        self.variant(APN_VNET, name, lambda s: s.replace("firewallNextHopIpAddress: '10.240.0.68'", f"""routeTableResourceId: '{route}'
  networkSecurityGroupResourceId: '{nsg}'
  hubPeering: {{
    hubVirtualNetworkResourceId: '{VNET}'
    allowForwardedTraffic: true
    useRemoteGateways: true
  }}"""))
        self.assert_snapshot_ok(self.snapshot(name, 'Overwrite'))
        _, resources = self.load(name)
        self.assertNotIn('microsoft.network/routetables', resources)
        self.assertNotIn('microsoft.network/networksecuritygroups', resources)
        subnet = resources['microsoft.network/virtualnetworks/subnets']['properties']
        self.assertEqual(subnet['routeTable']['id'], route)
        self.assertEqual(subnet['networkSecurityGroup']['id'], nsg)
        peering = resources['microsoft.network/virtualnetworks/virtualnetworkpeerings']
        self.assertEqual(peering['id'], f'{OWNED_VNET}/virtualNetworkPeerings/to-hub')
        self.assertEqual(peering['properties']['remoteVirtualNetwork']['id'], VNET)
        self.assertTrue(peering['properties']['allowForwardedTraffic'])
        self.assertTrue(peering['properties']['useRemoteGateways'])

    def test_aca_creates_owned_vnet_subnet_for_internal_environment(self):
        name = 'aca-created-vnet'
        self.variant(ACA, name, lambda s: s.replace('param carveRunnerSubnet', 'param createRunnerVnet')
                     .replace("vnetResourceGroupName: 'rg-coe-network-dev-eus'", "vnetAddressPrefix: '10.240.24.0/22'")
                     .replace("vnetName: 'vnet-coe-spoke-dev-eus'", "vnetName: 'vnet-coe-runners-custom'"))
        self.assert_snapshot_ok(self.snapshot(name, 'Overwrite', aca=True))
        _, resources = self.load(name)
        vnet = resources['microsoft.network/virtualnetworks']
        subnet = resources['microsoft.network/virtualnetworks/subnets']
        self.assertEqual(vnet['name'], 'vnet-coe-runners-custom')
        self.assertEqual(subnet['id'], f"{vnet['id']}/subnets/snet-runners-aca-dev")
        self.assertEqual(subnet['properties']['delegations'][0]['properties']['serviceName'], 'Microsoft.App/environments')
        env = resources['microsoft.app/managedenvironments']
        self.assertEqual(env['properties']['vnetConfiguration']['infrastructureSubnetId'], subnet['id'])
        rules = resources['microsoft.network/networksecuritygroups']['properties']['securityRules']
        self.assertEqual([r['name'] for r in rules],
                         ['AllowAzureLoadBalancerProbeInBound', 'AllowAcaInfraSubnetInBound', 'DenyAllInBound'])
        self.assertNotIn('microsoft.network/routetables', resources)

    def test_apn_github_id_reads_provisioned_resource(self):
        result = subprocess.run([self.bicep, 'build', 'modules/apn-network-settings.bicep', '--stdout'],
                                cwd=self.stamp, text=True, encoding='utf-8', capture_output=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stderr)
        template = json.loads(result.stdout)
        output = template['outputs']['githubId']['value']
        self.assertIn("reference('provisionedNetworkSettings', '2024-04-02', 'full')", output)
        self.assertIn("'tags'), 'GitHubId'", output)
        self.assertNotIn('parameters(', output)
        deployed = template['resources']['networkSettings']
        read = template['resources']['provisionedNetworkSettings']
        self.assertIs(read['existing'], True)
        self.assertEqual(read['dependsOn'], ['networkSettings'])
        for field in ('type', 'apiVersion', 'name'):
            self.assertEqual(read[field], deployed[field])

    def test_apn_carved_nsg_is_deny_only(self):
        name = 'apn-carved'
        carved_subnet = """param carveRunnerSubnet = {
  vnetResourceGroupName: 'rg-coe-network-prd-eus'
  vnetName: 'vnet-coe-spoke-prd-eus'
  runnerSubnetPrefix: '10.240.22.0/24'
}"""
        self.variant(APN, name, lambda s: s.replace('buildConventionSpokeRunnerSubnetId, ', '')
                     .replace(f"var prdSubId = '{PRD_SUB}'\n", '')
                     .replace("param runnerSubnetResourceId = "
                              "buildConventionSpokeRunnerSubnetId(prdSubId, 'coe', env, region)", carved_subnet))
        self.assert_snapshot_ok(self.snapshot(name, 'Overwrite'))
        _, resources = self.load(name)
        subnet = resources['microsoft.network/virtualnetworks/subnets']['properties']
        nsg = resources['microsoft.network/networksecuritygroups']
        self.assertEqual(subnet['networkSecurityGroup']['id'], nsg['id'])
        self.assertEqual(subnet['delegations'][0]['properties']['serviceName'], 'GitHub.Network/networkSettings')
        rule, = nsg['properties']['securityRules']
        self.assertEqual(rule['name'], 'DenyAllInBound')
        self.assertEqual(rule['properties']['priority'], 4096)
        self.assertEqual(rule['properties']['access'], 'Deny')

    def test_aca_prefix_is_outside_static_portfolio_spokes(self):
        _, deployed = self.load(ACA, baseline=True)
        subnet = deployed['microsoft.network/virtualnetworks/subnets']
        runner = ipaddress.ip_network(subnet['properties']['addressPrefix'])
        self.assertEqual(runner.prefixlen, 23)
        self.assertTrue(runner.subnet_of(ipaddress.ip_network('10.240.16.0/20')))
        fixtures = ROOT.parent / 'bicep-ai-spoke-network/tests'
        for env in ('dev', 'prd'):
            # The checked-in spoke snapshots are validated against derivePortfolioSubnets in the spoke suite.
            path = fixtures / f'portfolio-eus-{env}.snapshot.json'
            portfolio = json.loads(path.read_text(encoding='utf-8'))['predictedResources']
            vnet, = (r for r in portfolio if r['type'].lower() == 'microsoft.network/virtualnetworks')
            prefixes = list(vnet['properties']['addressSpace']['addressPrefixes'])
            prefixes.extend(r['properties']['addressPrefix'] for r in portfolio
                            if r['type'].lower() == 'microsoft.network/virtualnetworks/subnets')
            for cidr in prefixes:
                with self.subTest(env=env, portfolio_prefix=cidr):
                    self.assertFalse(runner.overlaps(ipaddress.ip_network(cidr)))

    def test_aca_network_identity_and_scaler_contract(self):
        _, resources = self.load(ACA, baseline=True)
        self.assertNotIn('microsoft.network/virtualnetworks', resources)
        self.assertNotIn('github.network/networksettings', resources)
        subnet = resources['microsoft.network/virtualnetworks/subnets']
        network = subnet['properties']
        self.assertEqual(network['addressPrefix'], ACA_PREFIX)
        self.assertFalse(network['defaultOutboundAccess'])
        self.assertEqual(network['delegations'][0]['properties']['serviceName'], 'Microsoft.App/environments')
        nsg = resources['microsoft.network/networksecuritygroups']
        self.assertEqual(network['networkSecurityGroup']['id'], nsg['id'])
        rules = {r['name']: r['properties'] for r in nsg['properties']['securityRules']}
        probe = rules['AllowAzureLoadBalancerProbeInBound']
        self.assertEqual(probe['priority'], 100)
        self.assertEqual(probe['destinationPortRange'], '30000-32767')
        self.assertEqual(rules['AllowAcaInfraSubnetInBound'], {
            'priority': 110,
            'direction': 'Inbound',
            'access': 'Allow',
            'protocol': '*',
            'sourceAddressPrefix': network['addressPrefix'],
            'sourcePortRange': '*',
            'destinationAddressPrefix': network['addressPrefix'],
            'destinationPortRange': '*',
        })
        self.assertEqual(rules['DenyAllInBound']['priority'], 4096)
        self.assertEqual(rules['DenyAllInBound']['access'], 'Deny')
        environment = resources['microsoft.app/managedenvironments']
        self.assertEqual(environment['properties']['publicNetworkAccess'], 'Disabled')
        self.assertTrue(environment['properties']['vnetConfiguration']['internal'])
        self.assertEqual(environment['properties']['vnetConfiguration']['infrastructureSubnetId'], subnet['id'])
        job = resources['microsoft.app/jobs']['properties']
        self.assertEqual(job['environmentId'], environment['id'])
        config = job['configuration']
        identity = resources['microsoft.managedidentity/userassignedidentities']['id']
        self.assertEqual(config['registries'][0]['identity'], identity)
        self.assertTrue(resources['microsoft.authorization/roleassignments']['properties']['roleDefinitionId']
                        .endswith('/7f951dda-4ed3-4680-a7ca-43fe172d538d'))
        self.assertEqual(config['triggerType'], 'Event')
        self.assertEqual(config['replicaRetryLimit'], 0)
        event = config['eventTriggerConfig']
        self.assertEqual((event['parallelism'], event['replicaCompletionCount']), (1, 1))
        self.assertEqual(event['scale']['minExecutions'], 0)
        secret, = config['secrets']
        self.assertEqual(set(secret), {'name', 'identity', 'keyVaultUrl'})
        self.assertEqual(secret['identity'], identity)
        rule, = event['scale']['rules']
        self.assertEqual(rule['auth'], [{'secretRef': secret['name'], 'triggerParameter': 'appKey'}])
        self.assertEqual(rule['type'], 'github-runner')
        self.assertEqual(rule['metadata']['repos'], 'ai-platform-infra,ai-hub01-infra,credentialing-infra')
        env = {v['name']: v for v in job['template']['containers'][0]['env']}
        self.assertEqual(env['LABELS']['value'], rule['metadata']['labels'])
        self.assertEqual(env['EPHEMERAL']['value'], '1')
        self.assertEqual(env['GITHUB_APP_PRIVATE_KEY']['secretRef'], secret['name'])

    def test_aca_logs_route_to_the_workspace_without_keys(self):
        snapshot, resources = self.load(ACA, baseline=True)
        env = resources['microsoft.app/managedenvironments']
        self.assertEqual(env['properties']['appLogsConfiguration'], {'destination': 'azure-monitor'})
        self.assertNotIn('listkeys(', json.dumps(env).casefold())
        diagnostic, = (
            r for r in snapshot['predictedResources'] if r['type'] == 'Microsoft.Insights/diagnosticSettings'
            and r['id'].startswith(env['id'] + '/providers/Microsoft.Insights/diagnosticSettings/')
        )
        props = diagnostic['properties']
        self.assertEqual(props['workspaceId'], f'/subscriptions/{DEV_SUB}/resourceGroups/rg-coe-ai-platform-dev-eus'
                         '/providers/Microsoft.OperationalInsights/workspaces/log-coe-ai-platform-dev-eus')
        self.assertEqual(props['logAnalyticsDestinationType'], 'Dedicated')
        self.assertEqual({log['category'] for log in props['logs'] if log['enabled']},
                         {'ContainerAppConsoleLogs', 'ContainerAppSystemLogs'})
        self.assertEqual({metric['category'] for metric in props['metrics'] if metric['enabled']}, {'AllMetrics'})

    def test_aca_registry_server_defaults_from_resource_id(self):
        name = 'aca-default-registry'
        fixture = self.stamp / 'resources-azure-cloud.bicep'
        self.variant(ACA, name, lambda s: '\n'.join(
            line for line in s.replace("using '../resources.bicep'", f"using '../{fixture.name}'").split('\n')
            if not line.lstrip().startswith('containerRegistryServer:')))
        source = (self.stamp / 'resources.bicep').read_text(encoding='utf-8')
        cloud_suffix = 'environment().suffixes.acrLoginServer'
        self.assertEqual(source.count(cloud_suffix), 1)
        # Offline snapshots cannot evaluate environment(); supply only the cloud suffix.
        for suffix in ('.azurecr.io', 'azurecr.io'):
            with self.subTest(suffix=suffix):
                fixture.write_text(source.replace(cloud_suffix, repr(suffix)), encoding='utf-8')
                self.assert_snapshot_ok(self.snapshot(name, 'Overwrite', aca=True))
                _, resources = self.load(name)
                registries = resources['microsoft.app/jobs']['properties']['configuration']['registries']
                self.assertEqual(registries[0]['server'], 'crexamplerunners.azurecr.io')

    def test_bootstrap_does_not_deploy_unauthenticated_job(self):
        name = 'aca-bootstrap'
        self.variant(ACA, name, lambda s: '\n'.join(line for line in s.split('\n')
                                                   if 'githubAppKeyVaultSecretUrl:' not in line))
        self.assert_snapshot_ok(self.snapshot(name, 'Overwrite', aca=True))
        _, resources = self.load(name)
        self.assertIn('microsoft.managedidentity/userassignedidentities', resources)
        self.assertIn('microsoft.app/managedenvironments', resources)
        self.assertNotIn('microsoft.app/jobs', resources)

    def test_fail_closed_input_combinations(self):
        cases = (
            (APN, 'apn-unicode', lambda s: s.replace('904827163', '904\uff193'), 'ASCII decimal githubBusinessId'),
            (APN, 'apn-wrong-mode', lambda s: s.replace("= 'apnHosted'", "= 'acaJob'"), 'requires only the acaJob spec'),
            (ACA, 'aca-no-workspace', lambda s: '\n'.join(line for line in s.split('\n')
                                                          if 'logAnalyticsWorkspaceResourceId:' not in line),
             'existing environment ID or Log Analytics workspace ID'),
            (ACA, 'aca-two-subnets', lambda s: s + f"\nparam runnerSubnetResourceId = '{SUBNET}'\n",
             'Provide exactly one of runnerSubnetResourceId, carveRunnerSubnet, or createRunnerVnet.'),
            (APN_VNET, 'apn-two-network-modes', lambda s: s + f"\nparam runnerSubnetResourceId = '{SUBNET}'\n",
             'Provide exactly one of runnerSubnetResourceId, carveRunnerSubnet, or createRunnerVnet.'),
            (APN_VNET, 'apn-vnet-empty', lambda s: s.replace("'10.240.26.0/23'", "' '"),
             'createRunnerVnet.vnetAddressPrefix must not be empty.'),
            (APN_VNET, 'apn-subnet-empty', lambda s: s.replace("'10.240.26.0/24'", "' '"),
             'createRunnerVnet.runnerSubnetPrefix must not be empty.'),
            (APN_VNET, 'apn-subnet-outside-vnet', lambda s: s.replace("'10.240.26.0/24'", "'10.240.28.0/24'"),
             'createRunnerVnet.runnerSubnetPrefix must be contained within vnetAddressPrefix.'),
            (APN_VNET, 'apn-subnet-wider-than-vnet', lambda s: s.replace("'10.240.26.0/24'", "'10.240.24.0/22'"),
             'createRunnerVnet.runnerSubnetPrefix must be contained within vnetAddressPrefix.'),
            (APN_VNET, 'apn-vnet-two-routes', lambda s: s.replace('  firewallNextHopIpAddress:',
              f"  routeTableResourceId: '{RG}/providers/Microsoft.Network/routeTables/existing'\n  firewallNextHopIpAddress:"),
             'Specify at most one of firewallNextHopIpAddress or routeTableResourceId in createRunnerVnet.'),
            (ACA, 'aca-empty-subnet-prefix', lambda s: s.replace(f"runnerSubnetPrefix: '{ACA_PREFIX}'", "runnerSubnetPrefix: ' '"),
             'carveRunnerSubnet.runnerSubnetPrefix must not be empty'),
            (ACA, 'aca-bad-repos', lambda s: s.replace("'ai-platform-infra'", "'example-org/ai-platform-infra'"),
             'scalerRepositories must contain repository basenames'),
        )
        for base, name, edit, expected in cases:
            with self.subTest(name=name):
                self.variant(base, name, edit)
                result = self.snapshot(name, 'Overwrite', aca=base == ACA)
                self.assertNotEqual(result.returncode, 0, result.stdout)
                self.assertIn(expected, result.stderr)


if __name__ == '__main__':
    unittest.main()
