// East US shared Foundry thin slice with workload-owned HorizonDB over Private Link.
using '../resources.bicep'
extends './common.bicepparam'

import {
  buildConventionHubRefs
  buildConventionPlatformIds
  buildHubPrivateDnsZones
} from '../functions.bicep'

var env = 'dev'
var region = 'eastus'
var devSubId = '00000000-0000-0000-0000-000000000101'
var dnsSubId = '00000000-0000-0000-0000-000000000900'
var dnsRg = 'rg-connectivity-hub-eus2'
var hubDns = buildHubPrivateDnsZones(dnsSubId, dnsRg)
var platform = buildConventionPlatformIds(devSubId, 'coe', env, region)
var hub = buildConventionHubRefs(devSubId, 'coe', 'ai-hub01', env, region)

param location = region
param environmentName = env
param workloadName = 'msgpt'
param foundryProjectName = 'msgpt-proj'

param governanceTags = {
  'Department Name': 'AI-CoE'
  CostCenter: 'CC-1000-AI'
  ApplicationName: 'msgpt'
  Environment: 'Dev'
  Owner: 'workload-owner@example.org'
  Maintainer: 'ai-platform-ops@example.org'
  CreatedBy: 'github-oidc@example.org'
  DateCreated: '2026-12-01'
  DataClassification: 'ReviewRequired'
  DeployedByRepo: 'example-org/msgpt-infra'
}

param network = {
  privateEndpointSubnetResourceId: platform.peSubnetId
  keyVaultPrivateDnsZoneResourceId: hubDns.keyVault
  blobPrivateDnsZoneResourceId: hubDns.blob
  horizonDbPrivateDnsZoneResourceId: '/subscriptions/${dnsSubId}/resourceGroups/${dnsRg}/providers/Microsoft.Network/privateDnsZones/privatelink.horizondb.azure.com'
}

param sharedPlatform = {
  logAnalyticsWorkspaceResourceId: platform.logAnalyticsWorkspaceId
  sharedContainerAppsEnvironmentResourceId: platform.sharedAcaEnvId
  containerRegistryLoginServer: platform.containerRegistryLoginServer
  containerRegistryResourceId: platform.containerRegistryResourceId
}

param foundryHub = {
  foundryAccountResourceId: hub.foundryAccountResourceId
  foundryEndpoint: hub.foundryEndpoint
  aiSearchResourceId: hub.aiSearchResourceId
  cosmosDbResourceId: hub.cosmosDbResourceId
  agentStorageResourceId: hub.agentStorageResourceId
  agentStorageBlobEndpoint: hub.agentStorageBlobEndpoint
}

param hostedAgents = {
  capabilityHostName: 'caphostproj'
}

param horizonDb = {
  postgreSqlVersion: '17'
  enableReadOnlyPrivateEndpoint: true
  principalObjectId: '00000000-0000-0000-0000-000000000502'
  principalName: 'grp-coe-msgpt-db-admins'
  principalType: 'Group'
}

param containerApps = {
  api: {
    roleSuffix: 'api'
    bootstrapImage: 'mcr.microsoft.com/k8se/quickstart:latest'
    cpu: '0.5'
    memory: '1Gi'
    minReplicas: 0
    maxReplicas: 2
    targetPort: 8000
  }
}
