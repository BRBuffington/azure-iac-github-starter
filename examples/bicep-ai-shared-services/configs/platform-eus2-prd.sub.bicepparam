// platform-eus2-prd.sub.bicepparam — Production Subscription-Scoped Shared Platform Config
// Identical shared-platform configuration to `platform-eus2-prd.bicepparam`,
// targeting `main.bicep` (`az stack sub create`) with 80%/100% RG budget alerts.

using '../main.bicep'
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
param monthlyBudgetAmountUsd = 2500
param budgetStartDate = '2026-12-01T00:00:00Z'
param budgetContactEmails = [
  'platform-owner@example.org'
  'ai-platform-ops@example.org'
]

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
