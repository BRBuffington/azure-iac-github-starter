// ============================================================================
// cred-eus2-uat.bicepparam — UAT Workload Config (Clean 4-RG References)
// ============================================================================

using '../resources.bicep'
extends './common.bicepparam'

import {
  buildHubPrivateDnsZones
  buildConventionPlatformIds
} from '../functions.bicep'

var env = 'uat'
var region = 'eastus2'
var uatSubId = '00000000-0000-0000-0000-000000000102'
var hubDns = buildHubPrivateDnsZones('00000000-0000-0000-0000-000000000900', 'rg-connectivity-hub-eus2')
var plat = buildConventionPlatformIds(uatSubId, 'coe', env, region)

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
  cognitiveServicesPrivateDnsZoneResourceId: hubDns.cognitiveServices
  openAiPrivateDnsZoneResourceId: hubDns.openAi
  aiServicesPrivateDnsZoneResourceId: hubDns.aiServices
  postgresPrivateDnsZoneResourceId: hubDns.postgres
}

param sharedPlatform = {
  logAnalyticsWorkspaceResourceId: plat.logAnalyticsWorkspaceId
  containerRegistryLoginServer: plat.containerRegistryLoginServer
  containerRegistryResourceId: plat.containerRegistryResourceId
  sharedContainerAppsEnvironmentResourceId: plat.sharedAcaEnvId
  sharedAiGatewayUrl: plat.sharedAiGatewayUrl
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
    secretBindings: [
      {
        appSecretName: 'vendor-psv-credentials'
        keyVaultSecretName: 'credentialing-vendor-connect-b64'
        envVarName: 'VENDOR_PSV_CONNECT_B64'
      }
    ]
  }
}
