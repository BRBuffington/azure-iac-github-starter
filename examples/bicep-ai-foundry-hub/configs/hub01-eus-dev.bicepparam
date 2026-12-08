// East US Agent Hub on pre-provisioned subnets, with phased split-RG DNS in East US 2.

using '../resources.bicep'
extends './common.bicepparam'

import {
  buildHubPrivateDnsZones
  buildHubPlatformRefs
} from '../functions.bicep'

var env = 'dev'
var region = 'eastus'
var devSubId = '00000000-0000-0000-0000-000000000101'
var dnsSubId = '00000000-0000-0000-0000-000000000900'
var hubDns = buildHubPrivateDnsZones(dnsSubId, 'rg-connectivity-hub-eus2')
var legacyPrdDns = buildHubPrivateDnsZones(dnsSubId, 'rg-coe-legacy-ai-prd-eus2')
var legacyUatDns = buildHubPrivateDnsZones(dnsSubId, 'rg-coe-legacy-ai-uat-eus2')
var plat = buildHubPlatformRefs(devSubId, 'coe', 'ai-hub01', env, region)

param location = region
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
  privateEndpointSubnetResourceId: plat.peSubnetId
  agentDelegatedSubnetResourceId: plat.agentSubnetId
  cognitiveServicesPrivateDnsZoneResourceId: legacyPrdDns.cognitiveServices
  openAiPrivateDnsZoneResourceId: legacyUatDns.openAi
  aiServicesPrivateDnsZoneResourceId: legacyUatDns.aiServices
  blobPrivateDnsZoneResourceId: hubDns.blob
  searchPrivateDnsZoneResourceId: hubDns.search
  cosmosPrivateDnsZoneResourceId: hubDns.cosmosSql
}

param sharedPlatform = {
  logAnalyticsWorkspaceResourceId: plat.logAnalyticsWorkspaceId
}

param sharedAgentStores = {
  searchSku: 'standard'
  searchReplicaCount: 1
  semanticSearch: 'standard'
}
