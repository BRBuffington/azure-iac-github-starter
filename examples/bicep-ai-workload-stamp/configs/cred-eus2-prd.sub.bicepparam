// cred-eus2-prd.sub.bicepparam — Normal CAF Subscription-Scoped Production Config
// Identical workload configuration to `cred-eus2-prd.bicepparam`, targeting
// `main.bicep` (`az stack sub create`) once central IT delegates `rg-coe-*`
// creation to the workload GitHub Actions OIDC identity.

using '../main.bicep'
extends './common.bicepparam'

import {
  buildHubPrivateDnsZones
  buildConventionPlatformIds
  buildConventionHubRefs
} from '../functions.bicep'

var env = 'prd'
var region = 'eastus2'
var prdSubId = '00000000-0000-0000-0000-000000000103'
var hubDns = buildHubPrivateDnsZones('00000000-0000-0000-0000-000000000900', 'rg-connectivity-hub-eus2')
var plat = buildConventionPlatformIds(prdSubId, 'coe', env, region)
var hub01 = buildConventionHubRefs(prdSubId, 'coe', 'ai-hub01', env, region)

param environmentName = env
param enableStatefulDeleteLocks = true
param monthlyBudgetAmountUsd = 2500
param budgetStartDate = '2026-12-01T00:00:00Z'
param budgetContactEmails = [
  'workload-owner@example.org'
  'ai-platform-ops@example.org'
]

param governanceTags = {
  'Department Name': 'AI-CoE'
  CostCenter: 'CC-1000-AI'
  ApplicationName: 'credentialing'
  Environment: 'Prod'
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
  skuName: 'Standard_D4ds_v5'
  tier: 'GeneralPurpose'
  storageSizeGB: 256
  availabilityZone: 1
  highAvailability: 'ZoneRedundant'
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
    minReplicas: 2
    maxReplicas: 6
    targetPort: 8000
    envVars: [
      {
        name: 'APP_ENV'
        value: 'prd'
      }
    ]
    // Initial greenfield stamp leaves secretBindings empty until the Key Vault secret
    // is seeded out-of-band over Private Link (avoids Day-1 SecretNotFound on ACA create):
    // secretBindings: [{ appSecretName: 'vendor-psv-credentials', keyVaultSecretName: 'credentialing-vendor-connect-b64', envVarName: 'VENDOR_PSV_CONNECT_B64' }]
    secretBindings: []
  }
  worker: {
    roleSuffix: 'worker'
    bootstrapImage: 'mcr.microsoft.com/k8se/quickstart:latest'
    cpu: '1.0'
    memory: '2Gi'
    minReplicas: 1
    maxReplicas: 4
    secretBindings: []
  }
}
