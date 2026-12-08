// East US shared platform on pre-provisioned spoke subnets, with DNS in the East US 2 hub.

using '../resources.bicep'
extends './common.bicepparam'

import {
  buildSharedHubPrivateDnsZones
  buildSharedSpokeRefs
} from '../functions.bicep'

var env = 'dev'
var region = 'eastus'
var devSubId = '00000000-0000-0000-0000-000000000101'
var hubDns = buildSharedHubPrivateDnsZones('00000000-0000-0000-0000-000000000900', 'rg-connectivity-hub-eus2')
var spoke = buildSharedSpokeRefs(devSubId, 'coe', env, region)

param location = region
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
  privateEndpointSubnetResourceId: spoke.peSubnetId
  acaInfrastructureSubnetResourceId: spoke.acaSubnetId
  containerRegistryPrivateDnsZoneResourceId: hubDns.containerRegistry
  blobPrivateDnsZoneResourceId: hubDns.blob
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
