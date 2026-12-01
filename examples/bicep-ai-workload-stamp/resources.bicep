// ============================================================================
// resources.bicep — AI Workload Resource Group Stamp (`RG #3` in the 4-RG CAF Pattern)
// ============================================================================
// [WORKAROUND #1 — CENTRALIZED RESOURCE GROUP PROVISIONING]
//   * NORMAL CAF STANDARD (`main.bicep`): The workload OIDC pipeline runs at
//     `targetScope = 'subscription'` (`az stack sub create`), declaratively
//     owning its `rg-<org>-<workload>-<env>-<region>` boundary under Management
//     Group Azure Policies for allowed regions, required tags, and Private Link.
//   * DAY-1 COMPATIBILITY (`resources.bicep`): Where `resourceGroups/write` is
//     provisioned centrally rather than delegated to workload pipelines,
//     deploying `resources.bicep` directly at `targetScope = 'resourceGroup'`
//     (`az stack group create`) isolates each workload in its dedicated
//     Resource Group today and promotes to `main.bicep` without resource changes
//     if subscription-scoped RBAC is later enabled.
// ============================================================================

targetScope = 'resourceGroup'

import {
  GovernanceTags
  NetworkFoundationRefs
  SharedPlatformRefs
  FoundryModelDeploymentSpec
  ContainerWorkloadSpec
  PostgresWorkloadSpec
} from './types.bicep'

import {
  resolveRegionShort
  cafResourceName
  cafCompactUniqueName
  cafContainerAppName
} from './functions.bicep'

@description('Azure region for all regional resources. Defaults dynamically to the target Resource Group location.')
param location string = resourceGroup().location

@description('Optional explicit region short-code override; when empty, derived automatically from `location` via `functions.bicep` (`eastus2` -> `eus2`).')
param locationShortOverride string = ''

@description('Short organization/unit prefix (e.g. coe).')
@minLength(2)
@maxLength(8)
param orgPrefix string = 'coe'

@description('Short workload token (e.g. credentialing).')
@minLength(2)
@maxLength(16)
param workloadName string

@description('CAF environment suffix.')
@allowed([
  'dev'
  'uat'
  'prd'
])
param environmentName string

@description('Mandatory governance & provenance tags.')
param governanceTags GovernanceTags

@description('Deploy-time UTC stamp (auto-populated; do not override in .bicepparam).')
param dateModified string = utcNow('yyyy-MM-ddTHH:mm:ssZ')

@description('Operator or OIDC workflow identity email stamping ModifiedBy.')
param modifiedBy string = 'github-oidc@example.org'

@description('Platform Connectivity references (RG #1 / Central Hub).')
param network NetworkFoundationRefs

@description('Shared AI Platform references (RG #2).')
param sharedPlatform SharedPlatformRefs

@description('Foundry project name created under the workload AIServices account.')
param foundryProjectName string = '${workloadName}-proj'

@description('Model deployments provisioned on the workload Foundry account.')
param foundryModels FoundryModelDeploymentSpec[] = []

@description('Apply resource-level CanNotDelete locks + Key Vault purge protection on stateful stores (true in prd; never locks stateless ACA apps).')
param enableStatefulDeleteLocks bool = (environmentName == 'prd')

@description('Optional workload-owned PostgreSQL 18 Flexible Server (null = omit database).')
param postgres PostgresWorkloadSpec?

@description('Map-keyed Container Apps specification (keyed by logical service name so services can be added or removed without array-index shifts).')
param containerApps { *: ContainerWorkloadSpec }

// ---- Dynamic Naming & Tag Composition ---
var locationShort = resolveRegionShort(location, locationShortOverride)
var nameStem = toLower('${orgPrefix}-${workloadName}-${environmentName}-${locationShort}')
var uniqueSeed = '${subscription().subscriptionId}/${resourceGroup().name}/${workloadName}'

var names = {
  uami: cafResourceName('id', orgPrefix, workloadName, environmentName, locationShort)
  appInsights: cafResourceName('appi', orgPrefix, workloadName, environmentName, locationShort)
  keyVault: cafCompactUniqueName('kv-', orgPrefix, workloadName, environmentName, locationShort, uniqueSeed, 24)
  storage: cafCompactUniqueName('st', orgPrefix, workloadName, environmentName, locationShort, uniqueSeed, 24)
  foundry: '${take(cafResourceName('aif', orgPrefix, workloadName, environmentName, locationShort), 58)}-${toLower(substring(uniqueString(uniqueSeed), 0, 5))}'
  postgres: cafResourceName('psql', orgPrefix, workloadName, environmentName, locationShort)
  acaEnv: cafResourceName('cae', orgPrefix, workloadName, environmentName, locationShort)
}

var allTags = union(governanceTags, {
  DateModified: dateModified
  ModifiedBy: modifiedBy
})

var statefulLock = enableStatefulDeleteLocks
  ? {
      kind: 'CanNotDelete'
      name: 'lock-${nameStem}-stateful'
    }
  : null

// ============================================================================
// [WORKAROUND #2 — EXISTING SPOKE VNET & SERIALIZED SUBNET PROVISIONING]
//   * NORMAL CAF STANDARD: Subnets live in `RG #1` (`rg-<org>-network-<env>-eus2`)
//     and are passed via `network.privateEndpointSubnetResourceId`.
//   * DAY-1 COMPATIBILITY: When an existing spoke VNet is delivered without
//     pre-allocated workload subnets, `carveSubnetsEscapeHatch` creates child
//     subnets serially (`@batchSize(1)`) to avoid ARM's concurrent VNet write
//     conflict while leaving the parent VNet lifecycle untouched.
// ============================================================================
var carveSpec = network.?carveSubnetsEscapeHatch
var shouldCarveSubnets = carveSpec != null

var subnetDefinitions = [
  ...(shouldCarveSubnets
    ? [
        {
          name: 'snet-pe-${workloadName}-${environmentName}'
          prefix: carveSpec!.privateEndpointSubnetPrefix
          delegation: ''
          networkSecurityGroupResourceId: carveSpec.?networkSecurityGroupResourceId
          routeTableResourceId: carveSpec.?routeTableResourceId
        }
      ]
    : [])
  ...((shouldCarveSubnets && !empty(carveSpec.?acaSubnetPrefix))
    ? [
        {
          name: 'snet-aca-${workloadName}-${environmentName}'
          prefix: carveSpec!.acaSubnetPrefix!
          delegation: 'Microsoft.App/environments'
          networkSecurityGroupResourceId: carveSpec.?networkSecurityGroupResourceId
          routeTableResourceId: carveSpec.?routeTableResourceId
        }
      ]
    : [])
  ...((shouldCarveSubnets && !empty(carveSpec.?postgresSubnetPrefix))
    ? [
        {
          name: 'snet-psql-${workloadName}-${environmentName}'
          prefix: carveSpec!.postgresSubnetPrefix!
          delegation: 'Microsoft.DBforPostgreSQL/flexibleServers'
          networkSecurityGroupResourceId: carveSpec.?networkSecurityGroupResourceId
          routeTableResourceId: carveSpec.?routeTableResourceId
        }
      ]
    : [])
]

module carvedSubnets './modules/spoke-subnets.bicep' = if (shouldCarveSubnets) {
  name: 'subnets-${nameStem}'
  scope: resourceGroup(carveSpec.?vnetResourceGroupName ?? resourceGroup().name)
  params: {
    vnetName: carveSpec.?vnetName ?? 'unused-vnet'
    subnets: subnetDefinitions
  }
}

var effectivePeSubnetId = !empty(network.privateEndpointSubnetResourceId)
  ? network.privateEndpointSubnetResourceId
  : (shouldCarveSubnets
      ? resourceId(
          carveSpec!.vnetResourceGroupName,
          'Microsoft.Network/virtualNetworks/subnets',
          carveSpec!.vnetName,
          'snet-pe-${workloadName}-${environmentName}'
        )
      : fail('Either network.privateEndpointSubnetResourceId or network.carveSubnetsEscapeHatch must be provided.'))

var createWorkloadAcaEnv = empty(sharedPlatform.?sharedContainerAppsEnvironmentResourceId)

var effectiveAcaSubnetId = !empty(network.?acaInfrastructureSubnetResourceId)
  ? network.acaInfrastructureSubnetResourceId!
  : ((shouldCarveSubnets && !empty(carveSpec.?acaSubnetPrefix))
      ? resourceId(
          carveSpec!.vnetResourceGroupName,
          'Microsoft.Network/virtualNetworks/subnets',
          carveSpec!.vnetName,
          'snet-aca-${workloadName}-${environmentName}'
        )
      : (createWorkloadAcaEnv
          ? fail('Creating a workload Container Apps Environment requires network.acaInfrastructureSubnetResourceId or network.carveSubnetsEscapeHatch.acaSubnetPrefix.')
          : ''))

var effectivePostgresSubnetId = !empty(network.?postgresDelegatedSubnetResourceId)
  ? network.postgresDelegatedSubnetResourceId!
  : ((shouldCarveSubnets && !empty(carveSpec.?postgresSubnetPrefix))
      ? resourceId(
          carveSpec!.vnetResourceGroupName,
          'Microsoft.Network/virtualNetworks/subnets',
          carveSpec!.vnetName,
          'snet-psql-${workloadName}-${environmentName}'
        )
      : (postgres != null
          ? fail('Enabling postgres requires network.postgresDelegatedSubnetResourceId or network.carveSubnetsEscapeHatch.postgresSubnetPrefix.')
          : ''))

var effectivePostgresDnsZoneId = (postgres != null && empty(network.?postgresPrivateDnsZoneResourceId))
  ? fail('Enabling postgres requires network.postgresPrivateDnsZoneResourceId so PostgreSQL Flexible Server remains private-only.')
  : (network.?postgresPrivateDnsZoneResourceId ?? '')

// ============================================================================
// 1. Workload User-Assigned Managed Identity (keyless auth across KV, ACR, AI, Storage)
// ============================================================================
module workloadIdentity 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = {
  name: 'avm-uami-${nameStem}'
  params: {
    name: names.uami
    location: location
    tags: allTags
  }
}

// ============================================================================
// 2. Workspace-Based Application Insights -> Shared Log Analytics Workspace (RG #2)
//    Local auth disabled; grants Monitoring Metrics Publisher to workloadIdentity
//    and wires APPLICATIONINSIGHTS_AUTHENTICATION_STRING for Entra telemetry ingestion.
// ============================================================================
module appInsights 'br/public:avm/res/insights/component:0.8.0' = {
  name: 'avm-appi-${nameStem}'
  params: {
    name: names.appInsights
    location: location
    workspaceResourceId: sharedPlatform.logAnalyticsWorkspaceResourceId
    disableLocalAuth: true
    roleAssignments: [
      {
        principalId: workloadIdentity.outputs.principalId
        principalType: 'ServicePrincipal'
        roleDefinitionIdOrName: 'Monitoring Metrics Publisher'
      }
    ]
    tags: allTags
  }
}

// ============================================================================
// 3. RBAC Key Vault + Private Endpoint
//    [CRITICAL SPLIT-RG AVM DETAIL]: `resourceGroupResourceId: resourceGroup().id`
//    is explicitly set on every AVM `privateEndpoints` entry. Without it, AVM
//    defaults the Private Endpoint's RG to the *subnet's* RG (`RG #1` Network RG),
//    which fails `AuthorizationFailed` when workload teams lack write on `RG #1`.
// ============================================================================
module keyVault 'br/public:avm/res/key-vault/vault:0.15.0' = {
  name: 'avm-kv-${nameStem}'
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.keyVault
    location: location
    sku: 'standard'
    enableRbacAuthorization: true
    enablePurgeProtection: enableStatefulDeleteLocks
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
      ipRules: []
      virtualNetworkRules: []
    }
    lock: statefulLock
    tags: allTags
    roleAssignments: [
      {
        principalId: workloadIdentity.outputs.principalId
        principalType: 'ServicePrincipal'
        roleDefinitionIdOrName: 'Key Vault Secrets User'
      }
    ]
    diagnosticSettings: [
      {
        workspaceResourceId: sharedPlatform.logAnalyticsWorkspaceResourceId
      }
    ]
    privateEndpoints: [
      {
        name: 'pep-${names.keyVault}'
        subnetResourceId: effectivePeSubnetId
        resourceGroupResourceId: resourceGroup().id
        service: 'vault'
        privateDnsZoneGroup: {
          privateDnsZoneGroupConfigs: [
            {
              privateDnsZoneResourceId: network.keyVaultPrivateDnsZoneResourceId
            }
          ]
        }
        tags: allTags
      }
    ]
  }
}

// ============================================================================
// 4. Keyless Zone-Redundant Storage Account (staging / knowledge docs) + Blob PE
// ============================================================================
module storage 'br/public:avm/res/storage/storage-account:0.33.3' = {
  name: 'avm-st-${nameStem}'
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.storage
    location: location
    kind: 'StorageV2'
    skuName: environmentName == 'prd' ? 'Standard_ZRS' : 'Standard_LRS'
    allowSharedKeyAccess: false
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
    lock: statefulLock
    tags: allTags
    roleAssignments: [
      {
        principalId: workloadIdentity.outputs.principalId
        principalType: 'ServicePrincipal'
        roleDefinitionIdOrName: 'Storage Blob Data Contributor'
      }
    ]
    diagnosticSettings: [
      {
        workspaceResourceId: sharedPlatform.logAnalyticsWorkspaceResourceId
      }
    ]
    privateEndpoints: [
      {
        name: 'pep-${names.storage}-blob'
        subnetResourceId: effectivePeSubnetId
        resourceGroupResourceId: resourceGroup().id
        service: 'blob'
        privateDnsZoneGroup: {
          privateDnsZoneGroupConfigs: [
            {
              privateDnsZoneResourceId: network.blobPrivateDnsZoneResourceId
            }
          ]
        }
        tags: allTags
      }
    ]
  }
}

// ============================================================================
// 5. Workload Foundry AIServices Account + Child Project (DataZoneStandard, LocalAuth Disabled)
// ============================================================================
module foundry 'br/public:avm/res/cognitive-services/account:0.19.3' = {
  name: 'avm-aif-${nameStem}'
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.foundry
    location: location
    kind: 'AIServices'
    sku: 'S0'
    customSubDomainName: names.foundry
    disableLocalAuth: true
    publicNetworkAccess: 'Disabled'
    allowProjectManagement: true
    managedIdentities: {
      systemAssigned: true
      userAssignedResourceIds: [
        workloadIdentity.outputs.resourceId
      ]
    }
    deployments: [
      for m in foundryModels: {
        name: m.name
        model: {
          format: m.?modelFormat ?? 'OpenAI'
          name: m.modelName
          version: m.modelVersion
        }
        sku: {
          name: m.skuName
          capacity: m.capacity
        }
      }
    ]
    roleAssignments: [
      {
        principalId: workloadIdentity.outputs.principalId
        principalType: 'ServicePrincipal'
        roleDefinitionIdOrName: 'Cognitive Services OpenAI User'
      }
    ]
    diagnosticSettings: [
      {
        workspaceResourceId: sharedPlatform.logAnalyticsWorkspaceResourceId
      }
    ]
    privateEndpoints: [
      {
        name: 'pep-${names.foundry}'
        subnetResourceId: effectivePeSubnetId
        resourceGroupResourceId: resourceGroup().id
        service: 'account'
        privateDnsZoneGroup: {
          privateDnsZoneGroupConfigs: [
            {
              name: 'cognitiveservices'
              privateDnsZoneResourceId: network.cognitiveServicesPrivateDnsZoneResourceId
            }
            {
              name: 'openai'
              privateDnsZoneResourceId: network.openAiPrivateDnsZoneResourceId
            }
            {
              name: 'aiservices'
              privateDnsZoneResourceId: network.aiServicesPrivateDnsZoneResourceId
            }
          ]
        }
        tags: allTags
      }
    ]
    tags: allTags
  }
}

resource foundryAccountExisting 'Microsoft.CognitiveServices/accounts@2026-05-01' existing = {
  name: names.foundry
}

resource foundryProject 'Microsoft.CognitiveServices/accounts/projects@2026-05-01' = {
  parent: foundryAccountExisting
  name: foundryProjectName
  location: location
  dependsOn: [
    foundry
  ]
  identity: {
    type: 'SystemAssigned'
  }
  tags: allTags
  properties: {
    displayName: '${workloadName} (${environmentName})'
    description: 'Governed Foundry project for ${workloadName} (${environmentName}).'
  }
}

// ============================================================================
// 6. Optional PostgreSQL 18 Flexible Server (Entra-Only Auth + Resource Lock)
// ============================================================================
module postgresServer 'br/public:avm/res/db-for-postgre-sql/flexible-server:0.16.2' = if (postgres != null) {
  name: 'avm-psql-${nameStem}'
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.postgres
    location: location
    skuName: postgres.?skuName ?? 'Standard_B2ms'
    tier: postgres.?tier ?? 'Burstable'
    version: '18'
    storageSizeGB: postgres.?storageSizeGB ?? 128
    availabilityZone: postgres.?availabilityZone ?? -1
    highAvailability: postgres.?highAvailability ?? 'Disabled'
    publicNetworkAccess: 'Disabled'
    delegatedSubnetResourceId: !empty(effectivePostgresSubnetId) ? effectivePostgresSubnetId : null
    privateDnsZoneArmResourceId: !empty(effectivePostgresDnsZoneId) ? effectivePostgresDnsZoneId : null
    authConfig: {
      activeDirectoryAuth: 'Enabled'
      passwordAuth: 'Disabled'
      tenantId: tenant().tenantId
    }
    administrators: postgres != null
      ? [
          {
            objectId: postgres!.entraAdminObjectId
            principalName: postgres!.entraAdminPrincipalName
            principalType: postgres!.entraAdminPrincipalType
            tenantId: tenant().tenantId
          }
        ]
      : []
    lock: statefulLock
    diagnosticSettings: [
      {
        workspaceResourceId: sharedPlatform.logAnalyticsWorkspaceResourceId
      }
    ]
    tags: allTags
  }
}

// ============================================================================
// 7. Container Apps Hosting (Reuses Shared Platform ACA Env or Stamps Workload ACA Env)
// ============================================================================
module workloadAcaEnv 'br/public:avm/res/app/managed-environment:0.17.1' = if (createWorkloadAcaEnv) {
  name: 'avm-cae-${nameStem}'
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.acaEnv
    location: location
    internal: true
    infrastructureSubnetResourceId: effectiveAcaSubnetId
    publicNetworkAccess: 'Disabled'
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsWorkspaceResourceId: sharedPlatform.logAnalyticsWorkspaceResourceId
    }
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ]
    tags: allTags
  }
}

var effectiveAcaEnvironmentId = !createWorkloadAcaEnv
  ? sharedPlatform.sharedContainerAppsEnvironmentResourceId!
  : workloadAcaEnv!.outputs.resourceId

// ============================================================================
// 8. Stateless Container Apps
//
// [WORKAROUND #5 — PRESERVING LIVE CONTAINER IMAGES ACROSS INFRASTRUCTURE REDEPLOYS]
//   * Challenge: Hardcoding a bootstrap image tag in Bicep overwrites
//     CI/CD-promoted container tags on subsequent infrastructure deployments,
//     while imperative `az containerapp update --set-env-vars` calls overwrite
//     declarative environment configuration.
//   * Solution (`@nullIfNotFound()`): Read each existing Container App at
//     deploy time. Initial creation (`null`) uses `bootstrapImage`; subsequent
//     infrastructure deployments preserve the currently running image tag.
//
// [WORKAROUND #6 — KEY VAULT SECRET REFERENCES + SINGLE REVISION MODE]
//   * Secrets bind via `keyVaultUrl` + `workloadIdentity` rather than inline
//     `@secure()` Bicep parameters, and `activeRevisionsMode: 'Single'`
//     automatically retires superseded revisions so inactive `minReplicas` do
//     not accrue charges. Stateless apps omit `CanNotDelete` locks while
//     stateful data stores remain protected.
// ============================================================================
var containerAppEntries = items(containerApps)

// Validate Shared ACR pull RBAC contract before deploying Container Apps:
var rawAcrId = sharedPlatform.?containerRegistryResourceId ?? ''
var hasAcrResourceId = !empty(rawAcrId)
var acrSegments = split(rawAcrId, '/')
var validAcrResourceId = !hasAcrResourceId || (length(acrSegments) == 9 && toLower(acrSegments[1]) == 'subscriptions' && toLower(acrSegments[3]) == 'resourcegroups' && toLower(acrSegments[5]) == 'providers' && toLower('${acrSegments[6]}/${acrSegments[7]}') == 'microsoft.containerregistry/registries')
var acrContractVerified = !validAcrResourceId
  ? fail('sharedPlatform.containerRegistryResourceId must be a full Microsoft.ContainerRegistry/registries ARM resource ID.')
  : ((!empty(sharedPlatform.containerRegistryLoginServer) && !hasAcrResourceId && !(sharedPlatform.?acrPullManagedExternally ?? false))
      ? fail('Setting sharedPlatform.containerRegistryLoginServer requires either sharedPlatform.containerRegistryResourceId (to grant AcrPull before Container Apps start) or sharedPlatform.acrPullManagedExternally = true.')
      : true)

module sharedAcrPull './modules/acr-pull-role.bicep' = if (acrContractVerified && hasAcrResourceId) {
  name: 'acrpull-${nameStem}'
  scope: resourceGroup(
    hasAcrResourceId ? acrSegments[2] : subscription().subscriptionId,
    hasAcrResourceId ? acrSegments[4] : resourceGroup().name
  )
  params: {
    registryName: hasAcrResourceId ? acrSegments[8] : 'unused-acr'
    workloadIdentityResourceId: resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', names.uami)
    principalId: workloadIdentity.outputs.principalId
  }
}

var containerAppNames = [
  for entry in containerAppEntries: cafContainerAppName(
    workloadName,
    entry.value.roleSuffix,
    environmentName,
    locationShort,
    '${uniqueSeed}/${entry.key}'
  )
]

var keyVaultBaseUri = endsWith(keyVault.outputs.uri, '/')
  ? keyVault.outputs.uri
  : '${keyVault.outputs.uri}/'

@nullIfNotFound()
resource existingContainerApps 'Microsoft.App/containerApps@2025-07-01' existing = [
  for (entry, idx) in containerAppEntries: {
    name: containerAppNames[idx]
  }
]

module apps 'br/public:avm/res/app/container-app:0.23.1' = [
  for (entry, idx) in containerAppEntries: {
    name: take('avm-ca-${workloadName}-${entry.key}-${environmentName}', 64)
    dependsOn: [
      sharedAcrPull
    ]
    params: {
      name: containerAppNames[idx]
      location: location
      environmentResourceId: effectiveAcaEnvironmentId
      activeRevisionsMode: 'Single'
      ingressExternal: false
      ingressTargetPort: entry.value.?targetPort ?? 8000
      disableIngress: entry.value.?targetPort == null
      managedIdentities: {
        userAssignedResourceIds: [
          workloadIdentity.outputs.resourceId
        ]
      }
      registries: !empty(sharedPlatform.containerRegistryLoginServer)
        ? [
            {
              server: sharedPlatform.containerRegistryLoginServer
              identity: workloadIdentity.outputs.resourceId
            }
          ]
        : []
      secrets: [
        for sb in (entry.value.?secretBindings ?? []): {
          name: sb.appSecretName
          identity: workloadIdentity.outputs.resourceId
          keyVaultUrl: '${keyVaultBaseUri}secrets/${sb.keyVaultSecretName}'
        }
      ]
      scaleSettings: {
        minReplicas: entry.value.minReplicas
        maxReplicas: entry.value.maxReplicas
      }
      containers: [
        {
          name: entry.value.roleSuffix
          image: existingContainerApps[idx].?properties.template.containers[0].image ?? entry.value.bootstrapImage
          resources: {
            cpu: json(entry.value.cpu)
            memory: entry.value.memory
          }
          env: [
            {
              name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
              value: appInsights.outputs.connectionString
            }
            {
              name: 'APPLICATIONINSIGHTS_AUTHENTICATION_STRING'
              value: 'Authorization=AAD;ClientId=${workloadIdentity.outputs.clientId}'
            }
            {
              name: 'AZURE_CLIENT_ID'
              value: workloadIdentity.outputs.clientId
            }
            {
              name: 'AZURE_FOUNDRY_ENDPOINT'
              value: foundry.outputs.endpoint
            }
            {
              name: 'AZURE_STORAGE_BLOB_ENDPOINT'
              value: storage.outputs.primaryBlobEndpoint
            }
            ...(!empty(sharedPlatform.?sharedAiGatewayUrl)
              ? [
                  {
                    name: 'AI_GATEWAY_BASE_URL'
                    value: sharedPlatform.sharedAiGatewayUrl!
                  }
                ]
              : [])
            ...(entry.value.?envVars ?? [])
            ...map(entry.value.?secretBindings ?? [], sb => {
              name: sb.envVarName
              secretRef: sb.appSecretName
            })
          ]
        }
      ]
      tags: allTags
    }
  }
]

output workloadIdentityResourceId string = workloadIdentity.outputs.resourceId
output workloadIdentityPrincipalId string = workloadIdentity.outputs.principalId
output workloadIdentityClientId string = workloadIdentity.outputs.clientId
output keyVaultName string = keyVault.outputs.name
output keyVaultUri string = keyVault.outputs.uri
output storageAccountName string = storage.outputs.name
output foundryAccountName string = foundry.outputs.name
output foundryProjectResourceId string = foundryProject.id
output acaEnvironmentResourceId string = effectiveAcaEnvironmentId
