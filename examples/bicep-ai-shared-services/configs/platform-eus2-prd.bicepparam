// platform-eus2-prd.bicepparam — Production RG-Scoped Shared Platform Config
// Enforces CanNotDelete locks, Standard_ZRS telemetry export storage with
// private Blob endpoint + trusted-service writer bypass, and a Premium
// Container Registry configured for ARM-audience Container Apps UAMI pulls.

using '../resources.bicep'
extends './common.bicepparam'

import {
  buildSharedHubPrivateDnsZones
  buildSharedSpokeRefs
} from '../functions.bicep'

var env = 'prd'
var region = 'eastus2'
var prdSubId = '00000000-0000-0000-0000-000000000103'
var hubDns = buildSharedHubPrivateDnsZones('00000000-0000-0000-0000-000000000900', 'rg-connectivity-hub-eus2')
var spoke = buildSharedSpokeRefs(prdSubId, 'coe', env, region)

param environmentName = env
param enableStatefulDeleteLocks = true

param governanceTags = {
  'Department Name': 'AI-CoE'
  CostCenter: 'CC-1000-AI'
  ApplicationName: 'ai-platform'
  Environment: 'Prod'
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
  zoneRedundant: true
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
    '00000000-0000-0000-0000-000000000603'
  ]
}
