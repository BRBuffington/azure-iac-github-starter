// resources.bicep — Functional Foundry Hub Resource Group Stamp (`agentHub` or `gatewayHub`)
// Separates the middle AI Hub layer from both Shared Platform Services (RG #2)
// and lightweight Use-Case Slices (`bicep-ai-workload-stamp`):
//   * `agentHub` (default): Provisions a Foundry `AIServices` account injected
//     into a dedicated `/24`–`/27` `Microsoft.App/environments` subnet alongside
//     shared Hub Foundry IQ (AI Search S1+), Agent Cosmos DB, and Agent Blob
//     Storage. Multiple co-governed use cases add thin projects, tagged rate-capped
//     model deployments, and isolated containers/indexes without duplicating Search
//     or Cosmos instances.
//   * `gatewayHub`: Provisions a model-only Foundry `AIServices` account with
//     no agent subnet and no agent backing stores, designed to sit behind Shared
//     APIM across one or more subscriptions/regions for prompt/completion callers.

targetScope = 'resourceGroup'

import {
  GovernanceTags
  HubNetworkFoundationRefs
  SharedObservabilityRefs
  HubModelDeploymentSpec
  SharedAgentStoresSpec
  FoundryHubOutputs
} from './types.bicep'

import {
  resolveRegionShort
  cafResourceName
  cafCompactUniqueName
} from './functions.bicep'

@description('Azure region for all regional hub resources. Defaults dynamically to the target Resource Group location.')
param location string = resourceGroup().location

@description('Optional explicit region short-code override; when empty, derived automatically from `location` (`eastus2` -> `eus2`).')
param locationShortOverride string = ''

@description('Short organization/unit prefix (e.g. coe).')
@minLength(2)
@maxLength(8)
param orgPrefix string = 'coe'

@description('Functional hub identifier (e.g. `ai-hub01`, `ai-hub-clinical`, `ai-gw01`).')
@minLength(2)
@maxLength(16)
param hubName string = 'ai-hub01'

@description('CAF environment suffix.')
@allowed([
  'dev'
  'uat'
  'prd'
])
param environmentName string

@description('Hub operating mode (`agentHub` with BYO-VNet Agent Service + shared stores, or `gatewayHub` model-only behind Shared APIM).')
param hubMode ('agentHub' | 'gatewayHub') = 'agentHub'

@description('Mandatory governance & provenance tags.')
param governanceTags GovernanceTags

@description('Deploy-time UTC stamp (auto-populated; do not override in .bicepparam).')
param dateModified string = utcNow('yyyy-MM-ddTHH:mm:ssZ')

@description('Operator or OIDC workflow identity email stamping ModifiedBy.')
param modifiedBy string = 'github-oidc@example.org'

@description('Platform Connectivity references (RG #1 / Central Hub).')
param network HubNetworkFoundationRefs

@description('Shared AI Platform observability references (RG #2).')
param sharedPlatform SharedObservabilityRefs

@description('Optional hub-level model deployments (used by `gatewayHub` or shared baseline models; per-use-case tagged deployments are added by `bicep-ai-workload-stamp`).')
param hubModels HubModelDeploymentSpec[] = []

@description('Shared Agent Service backing store settings when `hubMode == agentHub`.')
param sharedAgentStores SharedAgentStoresSpec?

@description('Apply resource-level CanNotDelete locks on stateful hub stores (true in prd).')
param enableStatefulDeleteLocks bool = (environmentName == 'prd')

var locationShort = resolveRegionShort(location, locationShortOverride)
var nameStem = toLower('${orgPrefix}-${hubName}-${environmentName}-${locationShort}')
var uniqueSeed = '${subscription().subscriptionId}/${resourceGroup().name}/${hubName}'
var uniqueHash = toLower(substring(uniqueString(uniqueSeed), 0, 5))
var isAgentHub = hubMode == 'agentHub'

var names = {
  foundry: '${take(cafResourceName('aif', orgPrefix, hubName, environmentName, locationShort), 58)}-${uniqueHash}'
  search: '${take(cafResourceName('srch', orgPrefix, hubName, environmentName, locationShort), 54)}-${uniqueHash}'
  cosmos: '${take(cafResourceName('cosno', orgPrefix, hubName, environmentName, locationShort), 38)}-${uniqueHash}'
  agentStorage: cafCompactUniqueName('st', orgPrefix, hubName, environmentName, locationShort, uniqueSeed, 24)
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

var carveSpec = network.?carveSubnetsEscapeHatch
var carveVnetRg = carveSpec.?vnetResourceGroupName ?? ''
var carveVnetName = carveSpec.?vnetName ?? ''
var carvePePrefix = carveSpec.?privateEndpointSubnetPrefix ?? ''
var carveAgentPrefix = carveSpec.?agentSubnetPrefix ?? ''

var subnetDefinitions = [
  ...(!empty(carvePePrefix)
    ? [
        {
          name: 'snet-pe-${hubName}-${environmentName}'
          prefix: carvePePrefix
          delegation: ''
          networkSecurityGroupResourceId: carveSpec.?networkSecurityGroupResourceId
          routeTableResourceId: carveSpec.?routeTableResourceId
        }
      ]
    : [])
  ...((isAgentHub && !empty(carveAgentPrefix))
    ? [
        {
          name: 'snet-agent-${hubName}-${environmentName}'
          prefix: carveAgentPrefix
          delegation: 'Microsoft.App/environments'
          networkSecurityGroupResourceId: carveSpec.?networkSecurityGroupResourceId
          routeTableResourceId: carveSpec.?routeTableResourceId
        }
      ]
    : [])
]

var shouldCarveSubnets = carveSpec != null && !empty(subnetDefinitions)

module carvedSubnets './modules/spoke-subnets.bicep' = if (shouldCarveSubnets) {
  scope: resourceGroup(!empty(carveVnetRg) ? carveVnetRg : resourceGroup().name)
  params: {
    vnetName: !empty(carveVnetName) ? carveVnetName : 'unused-vnet'
    subnets: subnetDefinitions
  }
}

var rawPeSubnetId = !empty(network.privateEndpointSubnetResourceId)
  ? network.privateEndpointSubnetResourceId
  : (!empty(carvePePrefix)
      ? resourceId(
          carveVnetRg,
          'Microsoft.Network/virtualNetworks/subnets',
          carveVnetName,
          'snet-pe-${hubName}-${environmentName}'
        )
      : '')

var effectivePeSubnetId = empty(rawPeSubnetId)
  ? fail('network.privateEndpointSubnetResourceId or network.carveSubnetsEscapeHatch.privateEndpointSubnetPrefix is required for private hub endpoints.')
  : rawPeSubnetId

var configuredAcaSubnetId = network.?acaInfrastructureSubnetResourceId ?? ''

var rawAgentSubnetId = !empty(network.?agentDelegatedSubnetResourceId)
  ? (network.?agentDelegatedSubnetResourceId ?? '')
  : (!empty(carveAgentPrefix)
      ? resourceId(
          carveVnetRg,
          'Microsoft.Network/virtualNetworks/subnets',
          carveVnetName,
          'snet-agent-${hubName}-${environmentName}'
        )
      : '')

var effectiveAgentSubnetId = isAgentHub && empty(rawAgentSubnetId)
  ? fail('hubMode = agentHub requires a dedicated Microsoft.App/environments subnet via network.agentDelegatedSubnetResourceId or network.carveSubnetsEscapeHatch.agentSubnetPrefix.')
  : isAgentHub && toLower(rawAgentSubnetId) == toLower(effectivePeSubnetId)
      ? fail('hubMode = agentHub requires an exclusive Microsoft.App/environments subnet and cannot share the Private Endpoint subnet.')
      : isAgentHub && !empty(configuredAcaSubnetId) && toLower(rawAgentSubnetId) == toLower(configuredAcaSubnetId)
          ? fail('hubMode = agentHub requires an exclusive Microsoft.App/environments subnet and cannot share the Container Apps Environment subnet.')
          : rawAgentSubnetId

var rawBlobDnsZoneId = network.?blobPrivateDnsZoneResourceId ?? ''
var effectiveBlobDnsZoneId = isAgentHub && empty(rawBlobDnsZoneId)
  ? fail('hubMode = agentHub requires network.blobPrivateDnsZoneResourceId for shared Agent Blob Storage.')
  : rawBlobDnsZoneId

var rawSearchDnsZoneId = network.?searchPrivateDnsZoneResourceId ?? ''
var effectiveSearchDnsZoneId = isAgentHub && empty(rawSearchDnsZoneId)
  ? fail('hubMode = agentHub requires network.searchPrivateDnsZoneResourceId for shared Hub Foundry IQ (AI Search).')
  : rawSearchDnsZoneId

var rawCosmosDnsZoneId = network.?cosmosPrivateDnsZoneResourceId ?? ''
var effectiveCosmosDnsZoneId = isAgentHub && empty(rawCosmosDnsZoneId)
  ? fail('hubMode = agentHub requires network.cosmosPrivateDnsZoneResourceId for shared Hub Agent Cosmos DB.')
  : rawCosmosDnsZoneId

// 1. Hub Foundry AIServices Account (`agentHub` injects snet-agent; `gatewayHub` omits agent subnet)
module foundry 'br/public:avm/res/cognitive-services/account:0.19.3' = {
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
    networkInjections: isAgentHub
      ? {
          scenario: 'agent'
          subnetResourceId: effectiveAgentSubnetId
          useMicrosoftManagedNetwork: false
        }
      : null
    managedIdentities: {
      systemAssigned: true
    }
    lock: statefulLock
    deployments: [
      for m in hubModels: {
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
        raiPolicyName: m.?raiPolicyName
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
    enableTelemetry: false
  }
}

// 2. Shared Hub Foundry IQ / Azure AI Search (`agentHub` only)
module aiSearch 'br/public:avm/res/search/search-service:0.13.1' = if (isAgentHub) {
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.search
    location: location
    sku: sharedAgentStores.?searchSku ?? (environmentName == 'dev' ? 'basic' : 'standard')
    replicaCount: sharedAgentStores.?searchReplicaCount ?? (environmentName == 'prd' ? 2 : 1)
    semanticSearch: sharedAgentStores.?semanticSearch ?? 'standard'
    disableLocalAuth: true
    publicNetworkAccess: 'Disabled'
    managedIdentities: {
      systemAssigned: true
    }
    lock: statefulLock
    diagnosticSettings: [
      {
        workspaceResourceId: sharedPlatform.logAnalyticsWorkspaceResourceId
      }
    ]
    privateEndpoints: [
      {
        name: 'pep-${names.search}'
        subnetResourceId: effectivePeSubnetId
        resourceGroupResourceId: resourceGroup().id
        service: 'searchService'
        privateDnsZoneGroup: {
          privateDnsZoneGroupConfigs: [
            {
              privateDnsZoneResourceId: effectiveSearchDnsZoneId
            }
          ]
        }
        tags: allTags
      }
    ]
    tags: allTags
    enableTelemetry: false
  }
}

// 3. Shared Hub Agent Cosmos DB (`agentHub` only; size >= 5,000 RU/s per Responses-API project when capped)
module cosmosDb 'br/public:avm/res/document-db/database-account:0.21.2' = if (isAgentHub) {
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.cosmos
    location: location
    disableLocalAuthentication: true
    disableKeyBasedMetadataWriteAccess: true
    totalThroughputLimit: sharedAgentStores.?cosmosTotalThroughputLimit ?? -1
    zoneRedundant: (environmentName == 'prd')
    networkRestrictions: {
      publicNetworkAccess: 'Disabled'
      networkAclBypass: 'None'
    }
    lock: statefulLock
    diagnosticSettings: [
      {
        workspaceResourceId: sharedPlatform.logAnalyticsWorkspaceResourceId
      }
    ]
    privateEndpoints: [
      {
        name: 'pep-${names.cosmos}-sql'
        subnetResourceId: effectivePeSubnetId
        resourceGroupResourceId: resourceGroup().id
        service: 'Sql'
        privateDnsZoneGroup: {
          privateDnsZoneGroupConfigs: [
            {
              privateDnsZoneResourceId: effectiveCosmosDnsZoneId
            }
          ]
        }
        tags: allTags
      }
    ]
    tags: allTags
    enableTelemetry: false
  }
}

// 4. Shared Hub Agent Blob Storage (`agentHub` only)
module agentStorage 'br/public:avm/res/storage/storage-account:0.33.3' = if (isAgentHub) {
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.agentStorage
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
    diagnosticSettings: [
      {
        workspaceResourceId: sharedPlatform.logAnalyticsWorkspaceResourceId
      }
    ]
    privateEndpoints: [
      {
        name: 'pep-${names.agentStorage}-blob'
        subnetResourceId: effectivePeSubnetId
        resourceGroupResourceId: resourceGroup().id
        service: 'blob'
        privateDnsZoneGroup: {
          privateDnsZoneGroupConfigs: [
            {
              privateDnsZoneResourceId: effectiveBlobDnsZoneId
            }
          ]
        }
        tags: allTags
      }
    ]
    tags: allTags
    enableTelemetry: false
  }
}

var resolvedSearchId = isAgentHub ? (aiSearch.?outputs.resourceId ?? '') : ''
var resolvedCosmosId = isAgentHub ? (cosmosDb.?outputs.resourceId ?? '') : ''
var resolvedAgentStorageId = isAgentHub ? (agentStorage.?outputs.resourceId ?? '') : ''
var resolvedAgentBlobEndpoint = isAgentHub ? (agentStorage.?outputs.primaryBlobEndpoint ?? '') : ''

output foundryAccountResourceId string = foundry.outputs.resourceId
output foundryAccountName string = foundry.outputs.name
output foundryEndpoint string = foundry.outputs.endpoint
output aiSearchResourceId string = resolvedSearchId
output cosmosDbResourceId string = resolvedCosmosId
output agentStorageResourceId string = resolvedAgentStorageId
output foundryHubRefs FoundryHubOutputs = {
  hubMode: hubMode
  foundryAccountResourceId: foundry.outputs.resourceId
  foundryAccountName: foundry.outputs.name
  foundryEndpoint: foundry.outputs.endpoint
  aiSearchResourceId: resolvedSearchId
  cosmosDbResourceId: resolvedCosmosId
  agentStorageResourceId: resolvedAgentStorageId
  agentStorageBlobEndpoint: resolvedAgentBlobEndpoint
}
