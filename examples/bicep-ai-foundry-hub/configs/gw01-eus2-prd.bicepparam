// gw01-eus2-prd.bicepparam — Production Model-Only Gateway Hub Config (`gatewayHub`)
// Deploys a Foundry `AIServices` account with `DataZoneStandard` model endpoints
// behind Shared APIM (`networkInjections: null`, zero `/24` agent subnet consumed,
// zero Search/Cosmos/Agent Storage provisioned). Add additional Gateway Hubs in
// separate subscriptions or regions to expand APIM backend model quota seamlessly.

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
var plat = buildHubPlatformRefs(prdSubId, 'coe', 'ai-gw01', env, region)

param hubName = 'ai-gw01'
param environmentName = env
param hubMode = 'gatewayHub'
param enableStatefulDeleteLocks = true

param governanceTags = {
  'Department Name': 'AI-CoE'
  CostCenter: 'CC-1000-AI'
  ApplicationName: 'ai-gw01'
  Environment: 'Prod'
  Owner: 'hub-owner@example.org'
  Maintainer: 'ai-platform-ops@example.org'
  CreatedBy: 'github-oidc@example.org'
  DateCreated: '2026-12-01'
  DataClassification: 'ReviewRequired'
  DeployedByRepo: 'example-org/ai-gw01-infra'
}

param network = {
  privateEndpointSubnetResourceId: plat.peSubnetId
  cognitiveServicesPrivateDnsZoneResourceId: hubDns.cognitiveServices
  openAiPrivateDnsZoneResourceId: hubDns.openAi
  aiServicesPrivateDnsZoneResourceId: hubDns.aiServices
}

param sharedPlatform = {
  logAnalyticsWorkspaceResourceId: plat.logAnalyticsWorkspaceId
}

param hubModels = [
  {
    name: 'gpt-4.1'
    modelName: 'gpt-4.1'
    modelVersion: '2025-04-14'
    modelFormat: 'OpenAI'
    skuName: 'DataZoneStandard'
    capacity: 60
    raiPolicyName: 'Microsoft.DefaultV2'
  }
  {
    name: 'gpt-4.1-mini'
    modelName: 'gpt-4.1-mini'
    modelVersion: '2025-04-14'
    modelFormat: 'OpenAI'
    skuName: 'DataZoneStandard'
    capacity: 120
  }
]
