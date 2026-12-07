// platform-eus2-dev.bicepparam — Development RG-Scoped Shared Platform Config
// Exercises single-writer spoke subnet carving and stages the Standard GPv2
// telemetry sink storage account with `enableExportRule = false` until source
// `App*` tables and destination policies are verified in the target workspace.

using '../resources.bicep'
extends './common.bicepparam'

import {
  buildSharedHubPrivateDnsZones
  buildSharedSpokeRefs
} from '../functions.bicep'

var env = 'dev'
var region = 'eastus2'
var devSubId = '00000000-0000-0000-0000-000000000101'
var hubDns = buildSharedHubPrivateDnsZones('00000000-0000-0000-0000-000000000900', 'rg-connectivity-hub-eus2')
var spoke = buildSharedSpokeRefs(devSubId, 'coe', env, region)

param environmentName = env
param enableStatefulDeleteLocks = false

param governanceTags = {
  'Department Name': 'AI-CoE'
  CostCenter: 'CC-1000-AI'
  ApplicationName: 'ai-platform'
  Environment: 'Dev'
  Owner: 'platform-owner@example.org'
  Maintainer: 'ai-platform-ops@example.org'
  CreatedBy: 'github-oidc@example.org'
  DateCreated: '2026-12-01'
  DataClassification: 'ReviewRequired'
  DeployedByRepo: 'example-org/ai-platform-infra'
}

param network = {
  privateEndpointSubnetResourceId: ''
  containerRegistryPrivateDnsZoneResourceId: hubDns.containerRegistry
  blobPrivateDnsZoneResourceId: hubDns.blob
  carveSubnetsEscapeHatch: {
    vnetResourceGroupName: spoke.networkRg
    vnetName: spoke.spokeVnetName
    privateEndpointSubnetPrefix: '10.240.12.0/27'
    acaSubnetPrefix: '10.240.12.32/27'
  }
}

param sharedAcaEnvironment = {
  zoneRedundant: false
}

param telemetryExport = {
  enableExportRule: false
  tableNames: [
    'AppRequests'
    'AppDependencies'
    'AppExceptions'
    'AppTraces'
  ]
  enableHierarchicalNamespace: false
  readerPrincipalIds: [
    '00000000-0000-0000-0000-000000000601'
  ]
}
