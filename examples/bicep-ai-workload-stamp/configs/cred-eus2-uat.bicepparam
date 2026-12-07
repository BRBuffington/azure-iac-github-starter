// cred-eus2-uat.bicepparam — UAT Workload Config (Clean 4-RG References)

using '../resources.bicep'
extends './common.bicepparam'

import {
  buildHubPrivateDnsZones
  buildConventionPlatformIds
  buildConventionHubRefs
} from '../functions.bicep'

var env = 'uat'
var region = 'eastus2'
var uatSubId = '00000000-0000-0000-0000-000000000102'
var hubDns = buildHubPrivateDnsZones('00000000-0000-0000-0000-000000000900', 'rg-connectivity-hub-eus2')
var plat = buildConventionPlatformIds(uatSubId, 'coe', env, region)
var hub01 = buildConventionHubRefs(uatSubId, 'coe', 'ai-hub01', env, region)

param environmentName = env
param enableStatefulDeleteLocks = false

param governanceTags = {
  'Department Name': 'AI-CoE'
  CostCenter: 'CC-1000-AI'
  ApplicationName: 'credentialing'
  Environment: 'Uat'
  Owner: 'workload-owner@example.org'
  Maintainer: 'ai-platform-ops@example.org'
  CreatedBy: 'github-oidc@example.org'
  DateCreated: '2026-12-01'
  DataClassification: 'ReviewRequired'
  DeployedByRepo: 'example-org/credentialing-infra'
}

param network = {
  privateEndpointSubnetResourceId: plat.peSubnetId
  postgresDelegatedSubnetResourceId: plat.postgresSubnetId
  keyVaultPrivateDnsZoneResourceId: hubDns.keyVault
  blobPrivateDnsZoneResourceId: hubDns.blob
  postgresPrivateDnsZoneResourceId: hubDns.postgres
}

param sharedPlatform = {
  logAnalyticsWorkspaceResourceId: plat.logAnalyticsWorkspaceId
  containerRegistryLoginServer: plat.containerRegistryLoginServer
  containerRegistryResourceId: plat.containerRegistryResourceId
  sharedContainerAppsEnvironmentResourceId: plat.sharedAcaEnvId
  sharedAiGatewayUrl: plat.sharedAiGatewayUrl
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
  storageSizeGB: 128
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
    cpu: '1.0'
    memory: '2Gi'
    minReplicas: 1
    maxReplicas: 3
    targetPort: 8000
    envVars: [
      {
        name: 'APP_ENV'
        value: 'uat'
      }
    ]
    // Populate Key Vault secrets out-of-band after initial vault creation, then bind by name:
    secretBindings: []
  }
}
