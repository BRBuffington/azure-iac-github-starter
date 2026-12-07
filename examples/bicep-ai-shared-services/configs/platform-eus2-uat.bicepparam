// platform-eus2-uat.bicepparam — UAT RG-Scoped Shared Platform Config
// Binds to pre-provisioned central-IT Private Endpoint subnet IDs and enables
// continuous `App*` Workspace Data Export to the private telemetry storage sink.

using '../resources.bicep'
extends './common.bicepparam'

import {
  buildSharedHubPrivateDnsZones
  buildSharedSpokeRefs
} from '../functions.bicep'

var env = 'uat'
var region = 'eastus2'
var uatSubId = '00000000-0000-0000-0000-000000000102'
var hubDns = buildSharedHubPrivateDnsZones('00000000-0000-0000-0000-000000000900', 'rg-connectivity-hub-eus2')
var spoke = buildSharedSpokeRefs(uatSubId, 'coe', env, region)

param environmentName = env
param enableStatefulDeleteLocks = false

param governanceTags = {
  'Department Name': 'AI-CoE'
  CostCenter: 'CC-1000-AI'
  ApplicationName: 'ai-platform'
  Environment: 'Uat'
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
  enableExportRule: true
  tableNames: [
    'AppRequests'
    'AppDependencies'
    'AppExceptions'
    'AppTraces'
    'AppMetrics'
    'AppPerformanceCounters'
  ]
  enableHierarchicalNamespace: false
  readerPrincipalIds: [
    '00000000-0000-0000-0000-000000000602'
  ]
}
