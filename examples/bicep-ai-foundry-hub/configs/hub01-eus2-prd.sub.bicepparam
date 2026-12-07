// hub01-eus2-prd.sub.bicepparam — Production Subscription-Scoped Agent Hub Config
// Targets `main.bicep` (`az stack sub create`) with 80%/100% Hub RG budget alerts.

using '../main.bicep'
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
param monthlyBudgetAmountUsd = 4000
param budgetStartDate = '2026-12-01T00:00:00Z'
param budgetContactEmails = [
  'hub-owner@example.org'
  'ai-platform-ops@example.org'
]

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
