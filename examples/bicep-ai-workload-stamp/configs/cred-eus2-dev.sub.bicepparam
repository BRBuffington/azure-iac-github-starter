// cred-eus2-dev.sub.bicepparam — Greenfield Subscription-Scoped DEV Config
// Targets `main.bicep` (`az stack sub create`) so the stack and its `denyDelete`
// assignment live at subscription scope above the managed DEV Resource Group.

using '../main.bicep'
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
param monthlyBudgetAmountUsd = 500
param budgetStartDate = '2026-12-01T00:00:00Z'
param budgetContactEmails = [
  'workload-owner@example.org'
]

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
  keyVaultPrivateDnsZoneResourceId: '/subscriptions/${devSubId}/resourceGroups/rg-coe-shared-${env}-eus2/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net'
  blobPrivateDnsZoneResourceId: hubDns.blob
  cognitiveServicesPrivateDnsZoneResourceId: hubDns.cognitiveServices
  openAiPrivateDnsZoneResourceId: hubDns.openAi
  aiServicesPrivateDnsZoneResourceId: hubDns.aiServices
  searchPrivateDnsZoneResourceId: hubDns.search
  cosmosPrivateDnsZoneResourceId: hubDns.cosmosSql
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
