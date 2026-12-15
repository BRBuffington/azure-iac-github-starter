// resources.bicep — Shared AI Platform Foundation (`RG #2` in the CAF AI Landing Zone Pattern)
// [WORKAROUND #1 — CENTRALIZED RESOURCE GROUP PROVISIONING]
//   * NORMAL CAF STANDARD (`main.bicep`): The platform OIDC pipeline runs at
//     `targetScope = 'subscription'` (`az stack sub create`), declaratively
//     owning `rg-<org>-ai-platform-<env>-<region>` under Management Group
//     Azure Policies for allowed regions, required tags, and Private Link.
//   * DAY-1 COMPATIBILITY (`resources.bicep`): Where `resourceGroups/write` is
//     provisioned centrally rather than delegated to platform pipelines,
//     deploying `resources.bicep` directly at `targetScope = 'resourceGroup'`
//     (`az stack group create`) provisions shared observability, telemetry
//     export, and container registry infrastructure inside the pre-created RG
//     and emits a `sharedPlatformRefs` object consumed directly by
//     `examples/bicep-ai-workload-stamp`.

targetScope = 'resourceGroup'

import {
  GovernanceTags
  SharedNetworkFoundationRefs
  TelemetryExportSinkSpec
  SharedAcaEnvironmentSpec
  SharedNonAgentApimSpec
  ContainerRegistryGovernanceSpec
  HorizonDbSpec
  SharedPlatformOutputs
} from './types.bicep'

import {
  resolveRegionShort
  cafResourceName
  cafCompactUniqueName
  cafSharedRegistryName
  acrRepositoryCondition
  acrPublisherSubject
  containsOnlyCharacters
  xmlEscape
  mcpHttpsUrl
  mcpEntraAudience
  versionlessKeyVaultSecretUri
} from './functions.bicep'

@description('Azure region for all regional resources. Defaults dynamically to the target Resource Group location.')
param location string = resourceGroup().location

@description('Optional explicit region short-code override; when empty, derived automatically from `location` (`eastus2` -> `eus2`).')
param locationShortOverride string = ''

@description('Short organization/unit prefix (e.g. coe).')
@minLength(2)
@maxLength(8)
param orgPrefix string = 'coe'

@description('Shared platform workload token (defaults to `ai-platform` to match `buildConventionPlatformIds` in `bicep-ai-workload-stamp`).')
@minLength(2)
@maxLength(16)
param platformName string = 'ai-platform'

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
param network SharedNetworkFoundationRefs

@description('Append a deterministic 5-character hash suffix to the shared Container Registry name (false matches `buildConventionPlatformIds`; set true when the convention name is globally taken).')
param useDeterministicRegistryHash bool = false

@description('Optional ACR repository governance and OIDC publishers. Legacy registry permissions are preserved by default.')
param containerRegistryGovernance ContainerRegistryGovernanceSpec = {}

@description('Apply resource-level CanNotDelete locks on shared stateful platform stores (true in prd).')
param enableStatefulDeleteLocks bool = (environmentName == 'prd')

@description('Log Analytics retention in days.')
@minValue(30)
@maxValue(730)
param logRetentionInDays int = (environmentName == 'prd' ? 90 : 30)

@description('Daily Log Analytics ingestion cap in GB (-1 for uncapped).')
param logDailyQuotaGb int = (environmentName == 'prd' ? 20 : 5)

@description('Disable shared-key/local authentication on the Log Analytics workspace. ACA logging in this stamp is keyless. Enable this after migrating any other shared-key workspace consumers.')
param disableWorkspaceLocalAuth bool = false

@description('Public network access for Log Analytics ingestion (`Enabled` by default; set `Disabled` only after linking the workspace to a Hub Azure Monitor Private Link Scope).')
@allowed([
  'Enabled'
  'Disabled'
])
param workspacePublicNetworkAccessForIngestion string = 'Enabled'

@description('Public network access for Log Analytics queries (`Enabled` by default; set `Disabled` only after linking the workspace to a Hub Azure Monitor Private Link Scope).')
@allowed([
  'Enabled'
  'Disabled'
])
param workspacePublicNetworkAccessForQuery string = 'Enabled'

@description('Optional governed telemetry export sink (`Microsoft.OperationalInsights/workspaces/dataExports` -> private Storage Account for downstream analytics readers such as Azure Databricks Auto Loader).')
param telemetryExport TelemetryExportSinkSpec?

@description('Shared internal Container Apps Environment, enabled by default with zone redundancy in prd; set `enabled: false` only when product stamps deploy isolated environments.')
param sharedAcaEnvironment SharedAcaEnvironmentSpec = {
  enabled: true
  zoneRedundant: (environmentName == 'prd')
}

@description('Optional shared API Management gateway for non-agent REST APIs and private regulated MCP endpoints (`null` by default; never auto-wired as an AI model gateway).')
param nonAgentApim SharedNonAgentApimSpec?

@description('Optional private-only Azure HorizonDB cluster (null = disabled).')
param horizonDb HorizonDbSpec?

@description('Optional explicit AI Gateway base URL passed through to `sharedPlatformRefs.sharedAiGatewayUrl` (defaults to empty string).')
param explicitSharedAiGatewayUrl string = ''

var locationShort = resolveRegionShort(location, locationShortOverride)
var nameStem = toLower('${orgPrefix}-${platformName}-${environmentName}-${locationShort}')
var uniqueSeed = '${subscription().subscriptionId}/${resourceGroup().name}/${platformName}'

var names = {
  logAnalytics: cafResourceName('log', orgPrefix, platformName, environmentName, locationShort)
  telemetryStorage: cafCompactUniqueName('st', orgPrefix, 'logsink', environmentName, locationShort, uniqueSeed, 24)
  acr: cafSharedRegistryName(orgPrefix, environmentName, locationShort, uniqueSeed, useDeterministicRegistryHash)
  sharedAcaEnv: cafResourceName('cae', orgPrefix, platformName, environmentName, locationShort)
  apim: cafResourceName('apim', orgPrefix, 'api-gateway', environmentName, locationShort)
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

// [WORKAROUND #2 — SINGLE-WRITER SPOKE SUBNET CARVING vs. PRE-PROVISIONED SUBNET IDs]
var carveSpec = network.?carveSubnetsEscapeHatch
var shouldCarveSubnets = carveSpec != null
var carveVnetRg = carveSpec.?vnetResourceGroupName ?? ''
var carveVnetName = carveSpec.?vnetName ?? ''
var carvePePrefix = carveSpec.?privateEndpointSubnetPrefix ?? ''
var carveAcaPrefix = carveSpec.?acaSubnetPrefix ?? ''
var carveApimPrefix = carveSpec.?apimSubnetPrefix ?? ''

var subnetDefinitions = [
  ...(shouldCarveSubnets
    ? [
        {
          name: 'snet-pe-${platformName}-${environmentName}'
          prefix: carvePePrefix
          delegation: ''
          networkSecurityGroupResourceId: carveSpec.?networkSecurityGroupResourceId
          routeTableResourceId: carveSpec.?routeTableResourceId
        }
      ]
    : [])
  ...((shouldCarveSubnets && !empty(carveAcaPrefix))
    ? [
        {
          name: 'snet-aca-${platformName}-${environmentName}'
          prefix: carveAcaPrefix
          delegation: 'Microsoft.App/environments'
          networkSecurityGroupResourceId: carveSpec.?networkSecurityGroupResourceId
          routeTableResourceId: carveSpec.?routeTableResourceId
        }
      ]
    : [])
  ...((shouldCarveSubnets && !empty(carveApimPrefix))
    ? [
        {
          name: 'snet-apim-${platformName}-${environmentName}'
          prefix: carveApimPrefix
          delegation: apimSubnetDelegation
          networkSecurityGroupResourceId: carveSpec.?networkSecurityGroupResourceId
          routeTableResourceId: carveSpec.?routeTableResourceId
        }
      ]
    : [])
]

module carvedSubnets './modules/spoke-subnets.bicep' = if (shouldCarveSubnets) {
  scope: resourceGroup(carveVnetRg)
  params: {
    vnetName: carveVnetName
    subnets: subnetDefinitions
  }
}

var rawPeSubnetId = shouldCarveSubnets
  ? resourceId(
      carveVnetRg,
      'Microsoft.Network/virtualNetworks/subnets',
      carveVnetName,
      'snet-pe-${platformName}-${environmentName}'
    )
  : network.privateEndpointSubnetResourceId

var effectivePeSubnetId = empty(rawPeSubnetId)
  ? fail('network.privateEndpointSubnetResourceId (or network.carveSubnetsEscapeHatch.privateEndpointSubnetPrefix) is required for private-only platform endpoints.')
  : rawPeSubnetId

var rawAcaSubnetId = shouldCarveSubnets && !empty(carveAcaPrefix)
  ? resourceId(
      carveVnetRg,
      'Microsoft.Network/virtualNetworks/subnets',
      carveVnetName,
      'snet-aca-${platformName}-${environmentName}'
    )
  : (network.?acaInfrastructureSubnetResourceId ?? '')

var createSharedAcaEnv = sharedAcaEnvironment.?enabled ?? true
var acaAppLogsConfiguration = {
  destination: 'azure-monitor'
}
var effectiveAcaSubnetId = createSharedAcaEnv && empty(rawAcaSubnetId)
  ? fail('sharedAcaEnvironment requires network.acaInfrastructureSubnetResourceId or network.carveSubnetsEscapeHatch.acaSubnetPrefix.')
  : rawAcaSubnetId

var enableApim = nonAgentApim != null
var apimSku = nonAgentApim.?sku ?? 'StandardV2'
var apimStandardV2 = apimSku == 'StandardV2'
var apimPremiumV2 = apimSku == 'PremiumV2'
var apimV2 = apimStandardV2 || apimPremiumV2
var apimBootstrap = nonAgentApim.?bootstrapPrivateEndpoint ?? false
var configuredMcpApis = items(nonAgentApim.?regulatedMcpApis ?? {})
var apimDefaultVnetType = apimPremiumV2
  ? 'Internal'
  : (apimStandardV2 && (apimBootstrap || !empty(configuredMcpApis)) ? 'External' : 'None')
var apimRequestedVnetType = nonAgentApim.?virtualNetworkType ?? apimDefaultVnetType
var apimVnetTypeValid = apimStandardV2
  ? contains(['None', 'External'], apimRequestedVnetType)
  : (apimPremiumV2 ? apimRequestedVnetType == 'Internal' : apimRequestedVnetType != 'External')
var apimVnetType = apimVnetTypeValid
  ? apimRequestedVnetType
  : fail('StandardV2 supports None or External; PremiumV2 requires Internal injection; classic SKUs support None or Internal in this stamp.')
var apimStandardPrivateIngress = apimStandardV2 && (apimVnetType == 'External' || apimBootstrap)
var apimSubnetDelegation = !enableApim || apimVnetType == 'None'
  ? ''
  : (apimStandardV2 ? 'Microsoft.Web/serverFarms' : (apimPremiumV2 ? 'Microsoft.ApiManagement/service' : ''))
var apimRegulatedNetwork = apimV2 && apimVnetTypeValid && apimRequestedVnetType != 'None'
var regulatedMcpApis = empty(configuredMcpApis) || (apimRegulatedNetwork && !apimBootstrap)
  ? configuredMcpApis
  : fail('Regulated MCP APIs require StandardV2 with External outbound VNet integration and an approved private endpoint, or PremiumV2 with Internal VNet injection. Do not configure APIs during private endpoint bootstrap.')

var carveApimSubnet = shouldCarveSubnets && !empty(carveApimPrefix)
var rawApimSubnetId = carveApimSubnet
  ? resourceId(
      carveVnetRg,
      'Microsoft.Network/virtualNetworks/subnets',
      carveVnetName,
      'snet-apim-${platformName}-${environmentName}'
    )
  : (network.?apimSubnetResourceId ?? '')

var effectiveApimSubnetId = !enableApim || apimVnetType == 'None'
  ? null
  : (empty(rawApimSubnetId) || toLower(rawApimSubnetId) == toLower(effectivePeSubnetId)
      ? fail('APIM requires a dedicated network.apimSubnetResourceId or network.carveSubnetsEscapeHatch.apimSubnetPrefix, separate from the Private Endpoint subnet.')
      : (apimV2 && carveApimSubnet && (empty(carveSpec.?networkSecurityGroupResourceId ?? '') || empty(carveSpec.?routeTableResourceId ?? ''))
          ? fail('A carved APIM v2 subnet requires an NSG and a hub firewall route table.')
          : rawApimSubnetId))

var enableTelemetrySink = telemetryExport != null
var useTelemetryHns = telemetryExport.?enableHierarchicalNamespace ?? false
var rawDfsDnsZoneId = network.?dfsPrivateDnsZoneResourceId ?? ''
var effectiveDfsDnsZoneId = enableTelemetrySink && useTelemetryHns && empty(rawDfsDnsZoneId)
  ? fail('telemetryExport.enableHierarchicalNamespace = true requires network.dfsPrivateDnsZoneResourceId for the ADLS Gen2 DFS Private DNS Zone.')
  : rawDfsDnsZoneId

module horizonDbCluster './modules/horizondb.bicep' = if (horizonDb != null) {
  dependsOn: [
    carvedSubnets
  ]
  params: {
    clusterName: 'hdb-${take(nameStem, 53)}-${take(uniqueString(uniqueSeed), 5)}'
    location: location
    tags: allTags
    spec: horizonDb ?? fail('HorizonDB settings are required when enabled.')
    privateEndpointSubnetResourceId: effectivePeSubnetId
    horizonDbPrivateDnsZoneResourceId: network.?horizonDbPrivateDnsZoneResourceId ?? ''
    enableStatefulDeleteLocks: enableStatefulDeleteLocks
  }
}

// 1. Shared Environment Log Analytics Workspace
module logAnalytics 'br/public:avm/res/operational-insights/workspace:0.16.2' = {
  params: {
    name: names.logAnalytics
    location: location
    skuName: 'PerGB2018'
    dataRetention: logRetentionInDays
    dailyQuotaGb: string(logDailyQuotaGb)
    publicNetworkAccessForIngestion: workspacePublicNetworkAccessForIngestion
    publicNetworkAccessForQuery: workspacePublicNetworkAccessForQuery
    features: {
      enableLogAccessUsingOnlyResourcePermissions: true
      disableLocalAuth: disableWorkspaceLocalAuth
    }
    lock: statefulLock
    tags: allTags
    enableTelemetry: false
  }
}

// 2. Optional Telemetry Export Sink Storage Account + Workspace Data Export Rule
// [WORKAROUND #5 — WORKSPACE DATA EXPORT WRITER BYPASS vs. PRIVATE READER ENDPOINT]
//   * Azure Monitor Workspace Data Export writes `am-*` append blobs via the
//     Azure platform backplane (not through AMPLS or customer Private Endpoints),
//     requiring `networkAcls.bypass: 'AzureServices'` on a same-region Standard
//     GPv2 Storage Account (`enableHierarchicalNamespace: false` by default).
//   * Downstream analytics consumers (such as Azure Databricks Auto Loader)
//     read exported blobs strictly over the inbound Private Endpoint using
//     keyless Entra RBAC (`Storage Blob Data Reader`).
var telemetryReaderIds = telemetryExport.?readerPrincipalIds ?? []
var telemetryRoleAssignments = [
  for readerId in telemetryReaderIds: {
    principalId: readerId
    principalType: 'ServicePrincipal'
    roleDefinitionIdOrName: 'Storage Blob Data Reader'
  }
]

var telemetryPrivateEndpoints = [
  {
    name: 'pep-${names.telemetryStorage}-blob'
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
  ...(useTelemetryHns
    ? [
        {
          name: 'pep-${names.telemetryStorage}-dfs'
          subnetResourceId: effectivePeSubnetId
          resourceGroupResourceId: resourceGroup().id
          service: 'dfs'
          privateDnsZoneGroup: {
            privateDnsZoneGroupConfigs: [
              {
                privateDnsZoneResourceId: effectiveDfsDnsZoneId
              }
            ]
          }
          tags: allTags
        }
      ]
    : [])
]

module telemetryStorage 'br/public:avm/res/storage/storage-account:0.33.3' = if (enableTelemetrySink) {
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.telemetryStorage
    location: location
    kind: 'StorageV2'
    skuName: environmentName == 'prd' ? 'Standard_ZRS' : 'Standard_LRS'
    enableHierarchicalNamespace: useTelemetryHns
    allowSharedKeyAccess: false
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
      bypass: 'AzureServices'
    }
    lock: statefulLock
    tags: allTags
    roleAssignments: telemetryRoleAssignments
    diagnosticSettings: [
      {
        workspaceResourceId: logAnalytics.outputs.resourceId
      }
    ]
    privateEndpoints: telemetryPrivateEndpoints
    enableTelemetry: false
  }
}

resource existingWorkspaceForExport 'Microsoft.OperationalInsights/workspaces@2025-02-01' existing = {
  name: names.logAnalytics
}

var deployExportRule = enableTelemetrySink && (telemetryExport.?enableExportRule ?? false)

resource workspaceAppTelemetryExport 'Microsoft.OperationalInsights/workspaces/dataExports@2025-02-01' = if (deployExportRule) {
  parent: existingWorkspaceForExport
  name: 'export-${platformName}-${environmentName}'
  properties: {
    enable: true
    tableNames: telemetryExport.?tableNames ?? [
      'AppRequests'
    ]
    destination: {
      resourceId: telemetryStorage.?outputs.resourceId ?? ''
    }
  }
}

// 3. Shared Premium Container Registry (Keyless UAMI AcrPull Ready)
// [WORKAROUND #6 — ARM-AUDIENCE TOKEN POLICY FOR CONTAINER APPS MANAGED IDENTITY PULLS]
//   * Azure Container Apps authenticates `AcrPull` managed identities with
//     ARM-audience Entra tokens. ACR AVM `0.13.3` defaults
//     `azureADAuthenticationAsArmPolicyStatus` to `'disabled'`, which rejects
//     ACA managed-identity pulls unless explicitly enabled alongside
//     `roleAssignmentMode: 'LegacyRegistryPermissions'`.
module containerRegistry 'br/public:avm/res/container-registry/registry:0.13.3' = {
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.acr
    location: location
    acrSku: 'Premium'
    acrAdminUserEnabled: false
    anonymousPullEnabled: false
    azureADAuthenticationAsArmPolicyStatus: 'enabled'
    roleAssignmentMode: containerRegistryGovernance.?roleAssignmentMode ?? 'LegacyRegistryPermissions'
    publicNetworkAccess: 'Disabled'
    networkRuleBypassOptions: 'None'
    lock: statefulLock
    tags: allTags
    diagnosticSettings: [
      {
        workspaceResourceId: logAnalytics.outputs.resourceId
      }
    ]
    privateEndpoints: [
      {
        name: 'pep-${names.acr}'
        subnetResourceId: effectivePeSubnetId
        resourceGroupResourceId: resourceGroup().id
        service: 'registry'
        privateDnsZoneGroup: {
          privateDnsZoneGroupConfigs: [
            {
              privateDnsZoneResourceId: network.containerRegistryPrivateDnsZoneResourceId
            }
          ]
        }
        tags: allTags
      }
    ]
    enableTelemetry: false
  }
}

// Stage repository grants before switching an existing registry to ABAC mode.
var acrRepositoryReader = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  'b93aa761-3e63-49ed-ac28-beffa264f7ac'
)
var acrRepositoryWriter = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '2a1e307c-b015-4ebd-883e-5b7698a07328'
)
var acrBindings = containerRegistryGovernance.?repositoryBindings ?? []
var acrBindingKeys = map(acrBindings, binding => '${toLower(binding.principalId)}/${binding.access}')
var validatedAcrBindings = length(union(acrBindingKeys, [])) == length(acrBindings) ? acrBindings : fail('Combine ACR repository grants into one binding per principal/access pair.')
var acrPublishers = items(containerRegistryGovernance.?oidcPublishers ?? {})
var acrPublisherNames = map(acrPublishers, publisher => 'id-acr-publish-${uniqueString(uniqueSeed, publisher.key)}')

resource sharedRegistry 'Microsoft.ContainerRegistry/registries@2025-11-01' existing = {
  name: names.acr
}

resource acrRepositoryGrant 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for binding in validatedAcrBindings: {
    scope: sharedRegistry
    name: guid(
      sharedRegistry.id,
      toLower(binding.principalId),
      binding.access == 'pull' ? acrRepositoryReader : acrRepositoryWriter
    )
    dependsOn: [containerRegistry]
    properties: {
      principalId: binding.principalId
      principalType: 'ServicePrincipal'
      roleDefinitionId: binding.access == 'pull' ? acrRepositoryReader : acrRepositoryWriter
      conditionVersion: '2.0'
      condition: acrRepositoryCondition(binding.repositories)
    }
  }
]

module acrPublisherIdentity 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = [
  for (publisher, i) in acrPublishers: {
    params: {
      name: acrPublisherNames[i]
      location: location
      tags: union(allTags, { AcrRepository: publisher.key })
      enableTelemetry: false
      federatedIdentityCredentials: [
        {
          name: 'acr-publish'
          issuer: 'https://token.actions.githubusercontent.com'
          audiences: ['api://AzureADTokenExchange']
          subject: acrPublisherSubject(publisher.value.githubOrganization, publisher.value.githubRepository)
        }
      ]
    }
  }
]

resource acrPublisherGrant 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for (publisher, i) in acrPublishers: {
    scope: sharedRegistry
    name: guid(
      sharedRegistry.id,
      resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', acrPublisherNames[i]),
      acrRepositoryWriter
    )
    dependsOn: [containerRegistry]
    properties: {
      principalId: acrPublisherIdentity[i].outputs.principalId
      principalType: 'ServicePrincipal'
      roleDefinitionId: acrRepositoryWriter
      conditionVersion: '2.0'
      condition: acrRepositoryCondition([publisher.key])
    }
  }
]

// 4. Shared internal Container Apps Environment (enabled by default; zoneRedundant: true in prd; set `enabled: false` only when product stamps deploy isolated environments)
module sharedAcaEnv 'br/public:avm/res/app/managed-environment:0.17.1' = if (createSharedAcaEnv) {
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.sharedAcaEnv
    location: location
    internal: true
    infrastructureSubnetResourceId: effectiveAcaSubnetId
    infrastructureResourceGroupName: !empty(sharedAcaEnvironment.?infrastructureResourceGroupName)
      ? sharedAcaEnvironment.?infrastructureResourceGroupName
      : null
    publicNetworkAccess: 'Disabled'
    zoneRedundant: sharedAcaEnvironment.?zoneRedundant ?? (environmentName == 'prd')
    appLogsConfiguration: acaAppLogsConfiguration
    diagnosticSettings: [
      {
        workspaceResourceId: logAnalytics.outputs.resourceId
        logAnalyticsDestinationType: 'Dedicated'
        logCategoriesAndGroups: [
          { category: 'ContainerAppConsoleLogs' }
          { category: 'ContainerAppSystemLogs' }
        ]
        metricCategories: [
          { category: 'AllMetrics' }
        ]
      }
    ]
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
      ...(map(sharedAcaEnvironment.?dedicatedProfiles ?? [], wp => {
        name: wp.name
        workloadProfileType: wp.workloadProfileType
        minimumCount: wp.minimumCount
        maximumCount: wp.maximumCount
      }))
    ]
    tags: allTags
    enableTelemetry: false
  }
}

// Request diagnostics are suppressed; use platform metrics without relying on wildcard matching.
var apimSafeMessage = {
  body: { bytes: 0 }
  headers: []
  dataMasking: { queryParams: [{ value: '*', mode: 'Hide' }] }
}
var apimSafePipeline = {
  request: apimSafeMessage
  response: apimSafeMessage
}
var apimSafeDiagnostic = {
  backend: apimSafePipeline
  frontend: apimSafePipeline
  logClientIp: false
  sampling: { samplingType: 'fixed', percentage: 0 }
  verbosity: 'error'
  operationNameFormat: 'Name'
}
var apimDnsZoneId = network.?apimPrivateDnsZoneResourceId ?? ''
var appInsightsLoggerName = nonAgentApim.?applicationInsightsLoggerName ?? ''

// StandardV2 requires an approved Private Endpoint before public access can be disabled.
module nonAgentApimGateway 'br/public:avm/res/api-management/service:0.16.0' = if (enableApim) {
  dependsOn: [carvedSubnets]
  params: {
    name: names.apim
    location: location
    publisherEmail: nonAgentApim.?publisherEmail ?? 'api-ops@example.org'
    publisherName: nonAgentApim.?publisherName ?? 'AI Platform Operations'
    sku: apimSku
    skuCapacity: nonAgentApim.?skuCapacity ?? 1
    virtualNetworkType: apimVnetType
    subnetResourceId: effectiveApimSubnetId
    publicNetworkAccess: apimStandardPrivateIngress ? (apimBootstrap ? 'Enabled' : 'Disabled') : null
    managedIdentities: apimV2 ? { systemAssigned: true } : null
    privateEndpoints: apimStandardPrivateIngress
      ? [
          {
            name: 'pep-${names.apim}'
            subnetResourceId: effectivePeSubnetId
            resourceGroupResourceId: resourceGroup().id
            privateDnsZoneGroup: {
              privateDnsZoneGroupConfigs: [
                {
                  privateDnsZoneResourceId: endsWith(
                      toLower(apimDnsZoneId),
                      '/privatednszones/privatelink.azure-api.net'
                    )
                    ? apimDnsZoneId
                    : fail('StandardV2 requires network.apimPrivateDnsZoneResourceId for privatelink.azure-api.net.')
                }
              ]
            }
            tags: allTags
          }
        ]
      : []
    diagnosticSettings: [
      {
        workspaceResourceId: logAnalytics.outputs.resourceId
        metricCategories: [{ category: 'AllMetrics' }]
        logCategoriesAndGroups: []
      }
    ]
    tags: allTags
    enableTelemetry: false
  }
}

resource existingApim 'Microsoft.ApiManagement/service@2024-05-01' existing = {
  name: names.apim
}

// The AVM diagnostic child defaults alwaysLog to allErrors; omit it here so zero sampling applies to errors too.
resource apimMonitorDiagnostic 'Microsoft.ApiManagement/service/diagnostics@2024-05-01' = if (enableApim) {
  parent: existingApim
  name: 'azuremonitor'
  dependsOn: [nonAgentApimGateway]
  properties: union(apimSafeDiagnostic, { loggerId: '/loggers/azuremonitor' })
}

resource apimAppInsightsDiagnostic 'Microsoft.ApiManagement/service/diagnostics@2024-05-01' = if (enableApim && !empty(appInsightsLoggerName)) {
  parent: existingApim
  name: 'applicationinsights'
  dependsOn: [nonAgentApimGateway]
  properties: union(apimSafeDiagnostic, {
    loggerId: '/loggers/${appInsightsLoggerName}'
    httpCorrelationProtocol: 'None'
    metrics: false
  })
}

resource regulatedApi 'Microsoft.ApiManagement/service/apis@2024-05-01' = [
  for api in regulatedMcpApis: {
    parent: existingApim
    name: api.key
    dependsOn: [nonAgentApimGateway, apimMonitorDiagnostic, apimAppInsightsDiagnostic]
    properties: {
      displayName: api.key
      path: containsOnlyCharacters(api.key, 'abcdefghijklmnopqrstuvwxyz0123456789-')
        ? api.key
        : fail('Use a lower-case MCP API ID with letters, digits or hyphens.')
      protocols: ['https']
      serviceUrl: mcpHttpsUrl(api.value.backendApiUrl)
      subscriptionRequired: false
    }
  }
]

resource regulatedOAuthCredential 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = [
  for api in regulatedMcpApis: {
    parent: existingApim
    name: '${api.key}-oauth-basic'
    dependsOn: [nonAgentApimGateway]
    properties: {
      displayName: '${api.key}-oauth-basic'
      secret: true
      // The pre-authorized APIM system-assigned identity resolves the versionless URI.
      keyVault: {
        secretIdentifier: versionlessKeyVaultSecretUri(api.value.oauthBasicCredentialSecretUri)
      }
    }
  }
]

var regulatedPolicyXml = replace(
  loadTextContent('./policies/regulated-mcp.xml'),
  '__REQUIRE_PRIVATE_ENDPOINT__',
  apimStandardV2 ? 'true' : 'false'
)
resource regulatedPolicy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = [
  for (api, i) in regulatedMcpApis: {
    parent: regulatedApi[i]
    name: 'policy'
    dependsOn: [regulatedOAuthCredential[i]]
    properties: {
      format: 'rawxml'
      value: replace(
        replace(
          replace(
            replace(regulatedPolicyXml, '__TENANT_ID__', tenant().tenantId),
            '__AUDIENCE__',
            mcpEntraAudience(api.value.callerAudience)
          ),
          '__OAUTH_TOKEN_URL__',
          xmlEscape(mcpHttpsUrl(api.value.oauthTokenUrl))
        ),
        '__OAUTH_BASIC_NAMED_VALUE__',
        '${api.key}-oauth-basic'
      )
    }
  }
]

// Publish operations only after caller validation and outbound authentication are in place.
var regulatedOperations = flatten(map(
  regulatedMcpApis,
  (api, i) =>
    map(['POST', 'GET', 'DELETE'], method => {
      apiIndex: i
      method: method
    })
))
resource regulatedOperation 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = [
  for operation in regulatedOperations: {
    parent: regulatedApi[operation.apiIndex]
    name: toLower(operation.method)
    dependsOn: [regulatedPolicy[operation.apiIndex]]
    properties: {
      displayName: 'MCP ${operation.method}'
      method: operation.method
      urlTemplate: '/'
    }
  }
]

resource regulatedMetadataOperation 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = [
  for (api, i) in regulatedMcpApis: {
    parent: regulatedApi[i]
    name: 'oauth-protected-resource'
    dependsOn: [regulatedPolicy[i]]
    properties: {
      displayName: 'OAuth protected resource metadata'
      method: 'GET'
      urlTemplate: '/.well-known/oauth-protected-resource'
    }
  }
]

var regulatedMetadataPolicyXml = replace(
  loadTextContent('./policies/regulated-mcp-metadata.xml'),
  '__REQUIRE_PRIVATE_ENDPOINT__',
  apimStandardV2 ? 'true' : 'false'
)
resource regulatedMetadataPolicy 'Microsoft.ApiManagement/service/apis/operations/policies@2024-05-01' = [
  for (api, i) in regulatedMcpApis: {
    parent: regulatedMetadataOperation[i]
    name: 'policy'
    properties: {
      format: 'rawxml'
      value: replace(
        replace(regulatedMetadataPolicyXml, '__TENANT_ID__', tenant().tenantId),
        '__CALLER_SCOPE__',
        '${mcpEntraAudience(api.value.callerAudience)}/.default'
      )
    }
  }
]

var resolvedSharedAcaEnvId = createSharedAcaEnv ? (sharedAcaEnv.?outputs.resourceId ?? '') : ''

output logAnalyticsWorkspaceResourceId string = logAnalytics.outputs.resourceId
output containerRegistryResourceId string = containerRegistry.outputs.resourceId
output containerRegistryLoginServer string = containerRegistry.outputs.loginServer
output telemetrySinkStorageAccountResourceId string = enableTelemetrySink
  ? (telemetryStorage.?outputs.resourceId ?? '')
  : ''
output sharedContainerAppsEnvironmentResourceId string = resolvedSharedAcaEnvId
output nonAgentApimResourceId string = enableApim ? (nonAgentApimGateway.?outputs.resourceId ?? '') : ''
output sharedPlatformRefs SharedPlatformOutputs = {
  logAnalyticsWorkspaceResourceId: logAnalytics.outputs.resourceId
  containerRegistryLoginServer: containerRegistry.outputs.loginServer
  containerRegistryResourceId: containerRegistry.outputs.resourceId
  sharedContainerAppsEnvironmentResourceId: resolvedSharedAcaEnvId
  sharedAiGatewayUrl: explicitSharedAiGatewayUrl
}
