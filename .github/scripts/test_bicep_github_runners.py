#!/usr/bin/env python3
"""Offline runner resource and Bicep snapshot contracts."""

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2] / 'examples/bicep-github-runners'
APN = 'runners-apn-eus-prd'
ACA = 'runners-aca-eus-dev'
PRD_SUB = '00000000-0000-0000-0000-000000000103'
DEV_SUB = '00000000-0000-0000-0000-000000000101'
TENANT = '00000000-0000-0000-0000-000000000001'
RG = f'/subscriptions/{PRD_SUB}/resourceGroups/rg-coe-network-prd-eus'
VNET = f'{RG}/providers/Microsoft.Network/virtualNetworks/vnet-coe-spoke-prd-eus'
SUBNET = f'{VNET}/subnets/snet-runners-prd'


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

    def test_validate_both_checked_in_snapshots(self):
        for name in (APN, ACA):
            with self.subTest(name=name):
                relative = f'{name}.snapshot.json'
                shutil.copyfile(ROOT / 'tests' / relative, self.stamp / 'configs' / relative)
                self.assert_snapshot_ok(self.snapshot(name, 'Validate', aca=name == ACA))

    def test_subscription_wrapper_owns_only_runner_rg_and_same_apn(self):
        name = f'{APN}.sub'
        self.assert_snapshot_ok(self.snapshot(name, 'Overwrite', sub_scope=True))
        self.assert_snapshot_ok(self.snapshot(name, 'Validate', sub_scope=True))
        snapshot, resources = self.load(name)
        baseline, _ = self.load(APN, baseline=True)
        self.assertEqual(resources['microsoft.resources/resourcegroups']['name'], 'rg-coe-runners-prd-eus')
        self.assertEqual(snapshot['outputs'], baseline['outputs'])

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

    def test_aca_network_identity_and_scaler_contract(self):
        _, resources = self.load(ACA, baseline=True)
        self.assertNotIn('microsoft.network/virtualnetworks', resources)
        self.assertNotIn('github.network/networksettings', resources)
        subnet = resources['microsoft.network/virtualnetworks/subnets']
        network = subnet['properties']
        self.assertEqual(network['addressPrefix'], '10.240.20.0/23')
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
        self.assertEqual(environment['properties']['appLogsConfiguration']['destination'], 'log-analytics')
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
             'Provide exactly one of runnerSubnetResourceId or carveRunnerSubnet'),
            (ACA, 'aca-empty-subnet-prefix', lambda s: s.replace("'10.240.20.0/23'", "' '"),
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
