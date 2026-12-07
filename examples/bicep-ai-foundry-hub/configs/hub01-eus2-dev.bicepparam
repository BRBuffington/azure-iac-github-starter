// hub01-eus2-dev.bicepparam — Development RG-Scoped Shared Agent Hub Config
// Exercises single-writer spoke subnet carving (`snet-pe` + dedicated `snet-agent`)
// and provisions shared Hub Foundry IQ (AI Search), Agent Cosmos DB, and Agent Blob Storage.

using '../resources.bicep'
extends './common.bicepparam'

import {
  buildHubPrivateDnsZones
  buildHubPlatformRefs
} from '../functions.bicep'

var env = 'dev'
var region = 'eastus2'
var devSubId = '00000000-0000-0000-0000-000000000101'
var hubDns = buildHubPrivateDnsZones('00000000-0000-0000-0000-000000000900', 'rg-connectivity-hub-eus2')
var plat = buildHubPlatformRefs(devSubId, 'coe', 'ai-hub01', env, region)

param environmentName = env
param hubMode = 'agentHub'
param enableStatefulDeleteLocks = false

param governanceTags = {
  'Department Name': 'AI-CoE'
  CostCenter: 'CC-1000-AI'
  ApplicationName: 'ai-hub01'
  Environment: 'Dev'
  Owner: 'hub-owner@example.org'
  Maintainer: 'ai-platform-ops@example.org'
  CreatedBy: 'github-oidc@example.org'
  DateCreated: '2026-12-01'
  DataClassification: 'ReviewRequired'
  DeployedByRepo: 'example-org/ai-hub01-infra'
}

param network = {
  privateEndpointSubnetResourceId: ''
  cognitiveServicesPrivateDnsZoneResourceId: hubDns.cognitiveServices
  openAiPrivateDnsZoneResourceId: hubDns.openAi
  aiServicesPrivateDnsZoneResourceId: hubDns.aiServices
  blobPrivateDnsZoneResourceId: hubDns.blob
  searchPrivateDnsZoneResourceId: hubDns.search
  cosmosPrivateDnsZoneResourceId: hubDns.cosmosSql
  carveSubnetsEscapeHatch: {
    vnetResourceGroupName: plat.networkRg
    vnetName: plat.spokeVnetName
    privateEndpointSubnetPrefix: '10.240.13.0/27'
    agentSubnetPrefix: '10.240.13.64/26'
  }
}

param sharedPlatform = {
  logAnalyticsWorkspaceResourceId: plat.logAnalyticsWorkspaceId
}

param sharedAgentStores = {
  searchSku: 'basic'
  searchReplicaCount: 1
  semanticSearch: 'standard'
}
