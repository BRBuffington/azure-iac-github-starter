// East US workload spoke with local Consumption ACA, shared Hub 01, and private PostgreSQL.

using '../resources.bicep'
extends './common.bicepparam'

import {
  buildHubPrivateDnsZones
  buildConventionHubRefs
  buildConventionPlatformIds
} from '../functions.bicep'

var env = 'dev'
var region = 'eastus'
var devSubId = '00000000-0000-0000-0000-000000000101'
var dnsSubId = '00000000-0000-0000-0000-000000000900'
var dnsRg = 'rg-connectivity-hub-eus2'
var hubDns = buildHubPrivateDnsZones(dnsSubId, dnsRg)
var plat = buildConventionPlatformIds(devSubId, 'coe', env, region)
var hub01 = buildConventionHubRefs(devSubId, 'coe', 'ai-hub01', env, region)

param location = region
param environmentName = env
param enableStatefulDeleteLocks = false

param governanceTags = {
  'Department Name': 'AI-CoE'
  CostCenter: 'CC-1000-AI'
  ApplicationName: 'credentialing'
  Environment: 'Dev'
  Owner: 'workload-owner@example.org'
  Maintainer: 'ai-platform-ops@example.org'
  CreatedBy: 'github-oidc@example.org'
  DateCreated: '2026-12-01'
  DataClassification: 'ReviewRequired'
  DeployedByRepo: 'example-org/credentialing-infra'
}

param network = {
  privateEndpointSubnetResourceId: ''
  keyVaultPrivateDnsZoneResourceId: hubDns.keyVault
  blobPrivateDnsZoneResourceId: hubDns.blob
  // VNet-integrated PostgreSQL uses a delegated-access zone, not a Private Link zone.
  postgresPrivateDnsZoneResourceId: '/subscriptions/${dnsSubId}/resourceGroups/${dnsRg}/providers/Microsoft.Network/privateDnsZones/cred-dev.postgres.database.azure.com'
  carveSubnetsEscapeHatch: {
    vnetResourceGroupName: 'rg-coe-cred-net-dev-eus'
    vnetName: 'vnet-coe-cred-dev-eus'
    privateEndpointSubnetPrefix: '10.240.16.0/26'
    acaSubnetPrefix: '10.240.16.64/26'
    postgresSubnetPrefix: '10.240.16.128/27'
  }
}

param sharedPlatform = {
  logAnalyticsWorkspaceResourceId: plat.logAnalyticsWorkspaceId
  containerRegistryLoginServer: plat.containerRegistryLoginServer
  containerRegistryResourceId: plat.containerRegistryResourceId
}

param foundryHub = {
  foundryAccountResourceId: hub01.foundryAccountResourceId
  foundryEndpoint: hub01.foundryEndpoint
  aiSearchResourceId: hub01.aiSearchResourceId
  cosmosDbResourceId: hub01.cosmosDbResourceId
  agentStorageResourceId: hub01.agentStorageResourceId
  agentStorageBlobEndpoint: hub01.agentStorageBlobEndpoint
}

param hostedAgents = {
  capabilityHostName: 'caphostproj'
}

param postgres = {
  skuName: 'Standard_B2ms'
  tier: 'Burstable'
  storageSizeGB: 64
  availabilityZone: -1
  highAvailability: 'Disabled'
  entraAdminObjectId: '00000000-0000-0000-0000-000000000501'
  entraAdminPrincipalName: 'grp-coe-credentialing-db-admins'
  entraAdminPrincipalType: 'Group'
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
    envVars: [
      {
        name: 'APP_ENV'
        value: 'dev'
      }
    ]
    secretBindings: []
  }
  worker: {
    roleSuffix: 'worker'
    bootstrapImage: 'mcr.microsoft.com/k8se/quickstart:latest'
    cpu: '0.5'
    memory: '1Gi'
    minReplicas: 0
    maxReplicas: 2
    secretBindings: []
  }
}
