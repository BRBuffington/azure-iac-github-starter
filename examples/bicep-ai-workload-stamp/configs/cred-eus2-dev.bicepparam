// cred-eus2-dev.bicepparam — Day-1 RG-Scoped DEV Config
// Demonstrates Day-1 deployment into a pre-provisioned Resource Group with
// `carveSubnetsEscapeHatch` enabled (when the spoke VNet does not yet include
// dedicated workload subnets) and per-zone Private DNS overrides (central hub
// zones for Blob/Foundry alongside a spoke-hosted Key Vault zone).

using '../resources.bicep'
extends './common.bicepparam'

import {
  buildHubPrivateDnsZones
  buildConventionPlatformIds
} from '../functions.bicep'

var env = 'dev'
var region = 'eastus2'
var devSubId = '00000000-0000-0000-0000-000000000101'
var hubDns = buildHubPrivateDnsZones('00000000-0000-0000-0000-000000000900', 'rg-connectivity-hub-eus2')
var plat = buildConventionPlatformIds(devSubId, 'coe', env, region)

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
  // Empty because workload-managed subnet carving creates delegated subnets inside the spoke VNet below:
  privateEndpointSubnetResourceId: ''
  // [WORKAROUND #3]: Override ONLY Key Vault to a spoke zone until central IT links vaultcore to hub DNS:
  keyVaultPrivateDnsZoneResourceId: '/subscriptions/${devSubId}/resourceGroups/rg-coe-shared-${env}-eus2/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net'
  blobPrivateDnsZoneResourceId: hubDns.blob
  cognitiveServicesPrivateDnsZoneResourceId: hubDns.cognitiveServices
  openAiPrivateDnsZoneResourceId: hubDns.openAi
  aiServicesPrivateDnsZoneResourceId: hubDns.aiServices
  searchPrivateDnsZoneResourceId: hubDns.search
  cosmosPrivateDnsZoneResourceId: hubDns.cosmosSql
  // Compact /24-compatible subnet layout (3 x /26 = 192 IPs inside 10.240.12.0/24; use /22 spoke VNet in UAT/PRD for /24 agent subnet):
  carveSubnetsEscapeHatch: {
    vnetResourceGroupName: 'rg-coe-automation-dev-eus2'
    vnetName: 'vnet-coe-automation-dev-eus2'
    privateEndpointSubnetPrefix: '10.240.12.0/26'
    acaSubnetPrefix: '10.240.12.64/26'
    agentSubnetPrefix: '10.240.12.128/26'
  }
}

param sharedPlatform = {
  logAnalyticsWorkspaceResourceId: plat.logAnalyticsWorkspaceId
  containerRegistryLoginServer: plat.containerRegistryLoginServer
  containerRegistryResourceId: plat.containerRegistryResourceId
  sharedAiGatewayUrl: plat.sharedAiGatewayUrl
}

param postgres = null

param hostedAgents = {
  searchSku: 'basic'
  searchReplicaCount: 1
  semanticSearch: 'standard'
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
    // Populate Key Vault secrets out-of-band after initial vault creation, then bind by name:
    // secretBindings: [{ appSecretName: 'vendor-psv-credentials', keyVaultSecretName: 'credentialing-vendor-connect-b64', envVarName: 'VENDOR_PSV_CONNECT_B64' }]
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
