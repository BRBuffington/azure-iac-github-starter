// hub01-eus2-prd.bicepparam — Production RG-Scoped Shared Agent Hub Config
// Binds to pre-provisioned central-IT `snet-pe` and `/24` `snet-agent` subnets,
// enforcing CanNotDelete locks, Dedicated S1+ Foundry IQ (2 replicas),
// ZoneRedundant Cosmos DB, and ZRS Agent Blob Storage shared across child projects.

using '../resources.bicep'
extends './common.bicepparam'

import {
  buildHubPrivateDnsZones
  buildHubPlatformRefs
} from '../functions.bicep'

var env = 'prd'
var region = 'eastus2'
var prdSubId = '00000000-0000-0000-0000-000000000103'
var hubDns = buildHubPrivateDnsZones('00000000-0000-0000-0000-000000000900', 'rg-connectivity-hub-eus2')
var plat = buildHubPlatformRefs(prdSubId, 'coe', 'ai-hub01', env, region)

param environmentName = env
param hubMode = 'agentHub'
param enableStatefulDeleteLocks = true

param governanceTags = {
  'Department Name': 'AI-CoE'
  CostCenter: 'CC-1000-AI'
  ApplicationName: 'ai-hub01'
  Environment: 'Prod'
  Owner: 'hub-owner@example.org'
  Maintainer: 'ai-platform-ops@example.org'
  CreatedBy: 'github-oidc@example.org'
  DateCreated: '2026-12-01'
  DataClassification: 'ReviewRequired'
  DeployedByRepo: 'example-org/ai-hub01-infra'
}

param network = {
  privateEndpointSubnetResourceId: plat.peSubnetId
  agentDelegatedSubnetResourceId: plat.agentSubnetId
  cognitiveServicesPrivateDnsZoneResourceId: hubDns.cognitiveServices
  openAiPrivateDnsZoneResourceId: hubDns.openAi
  aiServicesPrivateDnsZoneResourceId: hubDns.aiServices
  blobPrivateDnsZoneResourceId: hubDns.blob
  searchPrivateDnsZoneResourceId: hubDns.search
  cosmosPrivateDnsZoneResourceId: hubDns.cosmosSql
}

param sharedPlatform = {
  logAnalyticsWorkspaceResourceId: plat.logAnalyticsWorkspaceId
}

param sharedAgentStores = {
  searchSku: 'standard'
  searchReplicaCount: 2
  semanticSearch: 'standard'
  cosmosTotalThroughputLimit: -1
}
