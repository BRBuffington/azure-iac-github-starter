// resources.bicep — AI Workload Resource Group Stamp (`RG #3` in the 4-RG CAF Pattern)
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

targetScope = 'resourceGroup'

import {
  GovernanceTags
  NetworkFoundationRefs
  SharedPlatformRefs
  FoundryHubRefs
  FoundryModelDeploymentSpec
  ContainerWorkloadSpec
  PostgresWorkloadSpec
  HorizonDbSpec
  HostedAgentWorkloadSpec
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

@description('Optional Shared Functional Foundry Hub (`examples/bicep-ai-foundry-hub`). When set, deploys a thin use-case slice inside the shared Hub instead of creating a dedicated Foundry account, AI Search, or Cosmos DB.')
param foundryHub FoundryHubRefs?

@description('Foundry project name created under the Hub or workload AIServices account.')
param foundryProjectName string = '${workloadName}-proj'

@description('Model deployments provisioned on the workload Foundry account.')
param foundryModels FoundryModelDeploymentSpec[] = []

@description('Entra security group object IDs granted Azure AI User on the workload Foundry project only.')
param developerGroupPrincipalIds string[] = []

@description('Apply resource-level CanNotDelete locks + Key Vault purge protection on stateful stores (true in prd; never locks stateless ACA apps).')
param enableStatefulDeleteLocks bool = (environmentName == 'prd')

@description('Optional workload-owned PostgreSQL 18 Flexible Server (null = omit database).')
param postgres PostgresWorkloadSpec?

@description('Optional private-only Azure HorizonDB cluster (null = disabled).')
param horizonDb HorizonDbSpec?

@description('Optional BYO-VNet Foundry Standard / Hosted Agent runtime dependencies (null = model/ACA-only stamp).')
param hostedAgents HostedAgentWorkloadSpec?

@description('Dedicated Foundry: share project connections beyond the project (false by default).')
param shareProjectConnectionsToAll bool = hostedAgents.?shareConnectionsToAll ?? false

@description('Dedicated Foundry: grant account-wide Cognitive Services OpenAI User for direct account endpoint access (false by default).')
param grantAccountOpenAiUser bool = hostedAgents.?grantAccountOpenAiUser ?? false

@description('Dedicated Foundry: grant Cognitive Services Speech User on the account for Speech workloads (false by default).')
param grantSpeechUser bool = hostedAgents.?grantSpeechUser ?? false

@description('Map-keyed Container Apps specification (keyed by logical service name so services can be added or removed without array-index shifts).')
param containerApps { *: ContainerWorkloadSpec }

@description('Optional explicit infrastructure resource group name when stamping a workload-isolated ACA Environment (set at initial creation; leave empty for deterministic ME_<env-name>).')
param workloadAcaInfrastructureResourceGroupName string = ''

// Dynamic naming & tag composition
var locationShort = resolveRegionShort(location, locationShortOverride)
var nameStem = toLower('${orgPrefix}-${workloadName}-${environmentName}-${locationShort}')
var uniqueSeed = '${subscription().subscriptionId}/${resourceGroup().name}/${workloadName}'
var uniqueHash = toLower(substring(uniqueString(uniqueSeed), 0, 5))

var databaseSelectionValid = postgres == null || horizonDb == null
  ? true
  : fail('Enable either postgres or horizonDb, not both.')

var names = {
  uami: cafResourceName('id', orgPrefix, workloadName, environmentName, locationShort)
  appInsights: cafResourceName('appi', orgPrefix, workloadName, environmentName, locationShort)
  keyVault: cafCompactUniqueName('kv-', orgPrefix, workloadName, environmentName, locationShort, uniqueSeed, 24)
  storage: cafCompactUniqueName('st', orgPrefix, workloadName, environmentName, locationShort, uniqueSeed, 24)
  foundry: '${take(cafResourceName('aif', orgPrefix, workloadName, environmentName, locationShort), 58)}-${uniqueHash}'
  search: '${take(cafResourceName('srch', orgPrefix, workloadName, environmentName, locationShort), 54)}-${uniqueHash}'
  cosmos: '${take(cafResourceName('cosno', orgPrefix, workloadName, environmentName, locationShort), 38)}-${uniqueHash}'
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

// [WORKAROUND #2 — WORKLOAD-MANAGED SPOKE SUBNETS vs. PRE-PROVISIONED SUBNET IDs]
//   * CAF AI LANDING ZONE ATOMIC STAMP (`carveSubnetsEscapeHatch`): Platform
//     Connectivity owns the spoke VNet CIDR, hub peering, route table, and NSG,
//     while delegating `Microsoft.Network/virtualNetworks/subnets/write` +
//     `subnets/join/action` on that spoke VNet to the workload stack so
//     service delegations (`Microsoft.App/environments`, PostgreSQL) deploy
//     serially (`@batchSize(1)`) in one atomic run without mutating the VNet.
//   * CENTRAL-IT FALLBACK: When `subnets/write` is withheld, pass pre-created
//     `privateEndpointSubnetResourceId`, `acaInfrastructureSubnetResourceId`,
//     and `agentDelegatedSubnetResourceId` from `RG #1`.
var carveSpec = network.?carveSubnetsEscapeHatch
var shouldCarveSubnets = carveSpec != null
var useSharedFoundryHub = foundryHub != null
var createDedicatedFoundry = !useSharedFoundryHub
var enableHostedAgents = hostedAgents != null
var createDedicatedHostedAgents = createDedicatedFoundry && enableHostedAgents
var carveVnetRg = carveSpec.?vnetResourceGroupName ?? ''
var carveVnetName = carveSpec.?vnetName ?? ''
var carvePePrefix = carveSpec.?privateEndpointSubnetPrefix ?? ''
var carveAcaPrefix = carveSpec.?acaSubnetPrefix ?? ''
var carveAgentPrefix = carveSpec.?agentSubnetPrefix ?? ''
var carvePostgresPrefix = carveSpec.?postgresSubnetPrefix ?? ''
var configuredAcaSubnetId = network.?acaInfrastructureSubnetResourceId ?? ''
var configuredAgentSubnetId = network.?agentDelegatedSubnetResourceId ?? ''
var configuredPostgresSubnetId = trim(network.?postgresDelegatedSubnetResourceId ?? '')
var configuredPostgresDnsZoneId = trim(network.?postgresPrivateDnsZoneResourceId ?? '')
var usePostgresPrivateEndpoint = postgres.?networkingMode == 'privateEndpoint'
var usePostgresDelegatedSubnet = postgres != null && !usePostgresPrivateEndpoint
var postgresPrivateEndpointValid = !usePostgresPrivateEndpoint
  ? true
  : ((!empty(configuredPostgresSubnetId) || !empty(trim(carvePostgresPrefix)))
      ? fail('PostgreSQL privateEndpoint mode must not set network.postgresDelegatedSubnetResourceId or network.carveSubnetsEscapeHatch.postgresSubnetPrefix.')
      : (!empty(trim(network.privateEndpointSubnetResourceId))
          ? true
          : fail('PostgreSQL privateEndpoint mode requires network.privateEndpointSubnetResourceId.')))
var configuredSharedAcaEnvId = sharedPlatform.?sharedContainerAppsEnvironmentResourceId ?? ''
var configuredAiGatewayUrl = sharedPlatform.?sharedAiGatewayUrl ?? ''

var subnetDefinitions = [
  ...(shouldCarveSubnets
    ? [
        {
          name: 'snet-pe-${workloadName}-${environmentName}'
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
          name: 'snet-aca-${workloadName}-${environmentName}'
          prefix: carveAcaPrefix
          delegation: 'Microsoft.App/environments'
          networkSecurityGroupResourceId: carveSpec.?networkSecurityGroupResourceId
          routeTableResourceId: carveSpec.?routeTableResourceId
        }
      ]
    : [])
  ...((shouldCarveSubnets && !empty(carveAgentPrefix))
    ? [
        {
          name: 'snet-agent-${workloadName}-${environmentName}'
          prefix: carveAgentPrefix
          delegation: 'Microsoft.App/environments'
          networkSecurityGroupResourceId: carveSpec.?networkSecurityGroupResourceId
          routeTableResourceId: carveSpec.?routeTableResourceId
        }
      ]
    : [])
  ...((shouldCarveSubnets && !usePostgresPrivateEndpoint && !empty(carvePostgresPrefix))
    ? [
        {
          name: 'snet-psql-${workloadName}-${environmentName}'
          prefix: carvePostgresPrefix
          delegation: 'Microsoft.DBforPostgreSQL/flexibleServers'
          networkSecurityGroupResourceId: carveSpec.?networkSecurityGroupResourceId
          routeTableResourceId: carveSpec.?routeTableResourceId
        }
      ]
    : [])
]

module carvedSubnets './modules/spoke-subnets.bicep' = if (shouldCarveSubnets) {
  scope: resourceGroup(!empty(carveVnetRg) ? carveVnetRg : resourceGroup().name)
  params: {
    vnetName: !empty(carveVnetName) ? carveVnetName : 'unused-vnet'
    subnets: subnetDefinitions
  }
}

var effectivePeSubnetId = !empty(network.privateEndpointSubnetResourceId)
  ? network.privateEndpointSubnetResourceId
  : (shouldCarveSubnets
      ? resourceId(
          carveVnetRg,
          'Microsoft.Network/virtualNetworks/subnets',
          carveVnetName,
          'snet-pe-${workloadName}-${environmentName}'
        )
      : fail('Either network.privateEndpointSubnetResourceId or network.carveSubnetsEscapeHatch must be provided.'))

var createWorkloadAcaEnv = empty(configuredSharedAcaEnvId)

var effectiveAcaSubnetId = !empty(configuredAcaSubnetId)
  ? configuredAcaSubnetId
  : ((shouldCarveSubnets && !empty(carveAcaPrefix))
      ? resourceId(
          carveVnetRg,
          'Microsoft.Network/virtualNetworks/subnets',
          carveVnetName,
          'snet-aca-${workloadName}-${environmentName}'
        )
      : (createWorkloadAcaEnv
          ? fail('Creating a workload Container Apps Environment requires network.acaInfrastructureSubnetResourceId or network.carveSubnetsEscapeHatch.acaSubnetPrefix.')
          : ''))

var delegatedPostgresSubnetId = !empty(configuredPostgresSubnetId)
  ? configuredPostgresSubnetId
  : ((shouldCarveSubnets && !empty(trim(carvePostgresPrefix)))
      ? resourceId(
          carveVnetRg,
          'Microsoft.Network/virtualNetworks/subnets',
          carveVnetName,
          'snet-psql-${workloadName}-${environmentName}'
        )
      : (usePostgresDelegatedSubnet
          ? fail('PostgreSQL delegatedSubnet mode requires network.postgresDelegatedSubnetResourceId or network.carveSubnetsEscapeHatch.postgresSubnetPrefix.')
          : null))

var delegatedPostgresDnsZoneId = usePostgresDelegatedSubnet && empty(configuredPostgresDnsZoneId)
  ? fail('PostgreSQL delegatedSubnet mode requires network.postgresPrivateDnsZoneResourceId.')
  : configuredPostgresDnsZoneId

var rawAgentSubnetId = !empty(configuredAgentSubnetId)
  ? configuredAgentSubnetId
  : ((shouldCarveSubnets && !empty(carveAgentPrefix))
      ? resourceId(
          carveVnetRg,
          'Microsoft.Network/virtualNetworks/subnets',
          carveVnetName,
          'snet-agent-${workloadName}-${environmentName}'
        )
      : (createDedicatedHostedAgents
          ? fail('Enabling hostedAgents without foundryHub requires network.agentDelegatedSubnetResourceId or network.carveSubnetsEscapeHatch.agentSubnetPrefix.')
          : ''))

var effectiveAgentSubnetId = (createDedicatedHostedAgents && !empty(effectiveAcaSubnetId) && toLower(rawAgentSubnetId) == toLower(effectiveAcaSubnetId))
  ? fail('Foundry Standard/Hosted Agents require a dedicated Microsoft.App/environments subnet and cannot share the Container Apps Environment subnet.')
  : rawAgentSubnetId

var effectiveSearchDnsZoneId = (createDedicatedHostedAgents && empty(network.?searchPrivateDnsZoneResourceId))
  ? fail('Enabling hostedAgents without foundryHub requires network.searchPrivateDnsZoneResourceId so Azure AI Search remains private-only.')
  : (network.?searchPrivateDnsZoneResourceId ?? '')

var effectiveCosmosDnsZoneId = (createDedicatedHostedAgents && empty(network.?cosmosPrivateDnsZoneResourceId))
  ? fail('Enabling hostedAgents without foundryHub requires network.cosmosPrivateDnsZoneResourceId so Cosmos DB remains private-only.')
  : (network.?cosmosPrivateDnsZoneResourceId ?? '')

var effectiveCogDnsZoneId = (createDedicatedFoundry && empty(network.?cognitiveServicesPrivateDnsZoneResourceId))
  ? fail('Dedicated Foundry mode requires network.cognitiveServicesPrivateDnsZoneResourceId.')
  : (network.?cognitiveServicesPrivateDnsZoneResourceId ?? '')

var effectiveOpenAiDnsZoneId = (createDedicatedFoundry && empty(network.?openAiPrivateDnsZoneResourceId))
  ? fail('Dedicated Foundry mode requires network.openAiPrivateDnsZoneResourceId.')
  : (network.?openAiPrivateDnsZoneResourceId ?? '')

var effectiveAiServicesDnsZoneId = (createDedicatedFoundry && empty(network.?aiServicesPrivateDnsZoneResourceId))
  ? fail('Dedicated Foundry mode requires network.aiServicesPrivateDnsZoneResourceId.')
  : (network.?aiServicesPrivateDnsZoneResourceId ?? '')

var rawHubFoundryId = foundryHub.?foundryAccountResourceId ?? ''
var hubFoundrySegments = split(rawHubFoundryId, '/')
var validHubFoundryId = !useSharedFoundryHub || (length(hubFoundrySegments) == 9 && toLower(hubFoundrySegments[1]) == 'subscriptions' && toLower(hubFoundrySegments[3]) == 'resourcegroups' && toLower(hubFoundrySegments[5]) == 'providers' && toLower('${hubFoundrySegments[6]}/${hubFoundrySegments[7]}') == 'microsoft.cognitiveservices/accounts')
var hubSubscriptionId = useSharedFoundryHub && validHubFoundryId ? hubFoundrySegments[2] : subscription().subscriptionId
var hubResourceGroupName = useSharedFoundryHub && validHubFoundryId ? hubFoundrySegments[4] : resourceGroup().name
var hubFoundryAccountName = useSharedFoundryHub && validHubFoundryId ? hubFoundrySegments[8] : names.foundry
var rawHubSearchId = foundryHub.?aiSearchResourceId ?? ''
var rawHubCosmosId = foundryHub.?cosmosDbResourceId ?? ''
var rawHubAgentStorageId = foundryHub.?agentStorageResourceId ?? ''
var hubAgentStoresPresent = !useSharedFoundryHub || !enableHostedAgents || (!empty(rawHubSearchId) && !empty(rawHubCosmosId) && !empty(rawHubAgentStorageId))
var hubRefsVerified = !validHubFoundryId
  ? fail('foundryHub.foundryAccountResourceId must be a full Microsoft.CognitiveServices/accounts ARM resource ID.')
  : (!hubAgentStoresPresent
      ? fail('Enabling hostedAgents with foundryHub requires foundryHub.aiSearchResourceId, cosmosDbResourceId, and agentStorageResourceId (an agentHub, not a model-only gatewayHub).')
      : true)

// 1. Workload User-Assigned Managed Identity (keyless auth across KV, ACR, AI, Storage)
module workloadIdentity 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = {
  params: {
    name: names.uami
    location: location
    tags: allTags
  }
}

// 2. Workspace-Based Application Insights -> Shared Log Analytics Workspace (RG #2)
//    Local auth disabled; grants Monitoring Metrics Publisher to workloadIdentity
//    and wires APPLICATIONINSIGHTS_AUTHENTICATION_STRING for Entra telemetry ingestion.
var appInsightsId = resourceId('Microsoft.Insights/components', names.appInsights)

module appInsights 'br/public:avm/res/insights/component:0.8.0' = {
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

// 3. RBAC Key Vault + Private Endpoint
//    [CRITICAL SPLIT-RG AVM DETAIL]: `resourceGroupResourceId: resourceGroup().id`
//    is explicitly set on every AVM `privateEndpoints` entry. Without it, AVM
//    defaults the Private Endpoint's RG to the *subnet's* RG (`RG #1` Network RG),
//    which fails `AuthorizationFailed` when workload teams lack write on `RG #1`.
module keyVault 'br/public:avm/res/key-vault/vault:0.15.0' = {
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

// 4. Keyless Zone-Redundant Storage Account (staging / knowledge docs) + Blob PE
module storage 'br/public:avm/res/storage/storage-account:0.33.3' = {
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

// 5. Dedicated Workload Foundry AIServices Account + Child Project (omitted when `foundryHub` is supplied)
module foundry 'br/public:avm/res/cognitive-services/account:0.19.3' = if (createDedicatedFoundry) {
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
    networkInjections: createDedicatedHostedAgents
      ? {
          scenario: 'agent'
          subnetResourceId: effectiveAgentSubnetId
          useMicrosoftManagedNetwork: false
        }
      : null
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
        raiPolicyName: m.?raiPolicyName
      }
    ]
    // Keep tool roles opt-in. For Content Understanding Reader, grant on the target tool resource.
    roleAssignments: [
      for role in concat(
        grantAccountOpenAiUser ? ['Cognitive Services OpenAI User'] : [],
        grantSpeechUser ? ['f2dc8367-1007-4938-bd23-fe263f013447'] : []
      ): {
        principalId: workloadIdentity.outputs.principalId
        principalType: 'ServicePrincipal'
        roleDefinitionIdOrName: role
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
              privateDnsZoneResourceId: effectiveCogDnsZoneId
            }
            {
              name: 'openai'
              privateDnsZoneResourceId: effectiveOpenAiDnsZoneId
            }
            {
              name: 'aiservices'
              privateDnsZoneResourceId: effectiveAiServicesDnsZoneId
            }
          ]
        }
        tags: allTags
      }
    ]
    tags: allTags
  }
}

resource foundryAccountExisting 'Microsoft.CognitiveServices/accounts@2026-09-01' existing = {
  name: names.foundry
}

resource foundryProject 'Microsoft.CognitiveServices/accounts/projects@2026-09-01' = if (createDedicatedFoundry) {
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

var azureAiUserRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '53ca6127-db72-4b80-b1b0-d745d6d5456d'
)

resource workloadProjectAiUserRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (createDedicatedFoundry) {
  scope: foundryProject
  name: guid(
    foundryProject.id,
    resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', names.uami),
    azureAiUserRoleId
  )
  properties: {
    roleDefinitionId: azureAiUserRoleId
    principalId: workloadIdentity.outputs.principalId
    principalType: 'ServicePrincipal'
  }
}

var developerGroups = union(map(developerGroupPrincipalIds, id => toLower(id)), [])

resource developerGroupProjectAiUserRoles 'Microsoft.Authorization/roleAssignments@2022-04-01' = [
  for groupId in developerGroups: if (createDedicatedFoundry) {
    scope: foundryProject
    name: guid(foundryProject.id, groupId, azureAiUserRoleId)
    properties: {
      roleDefinitionId: azureAiUserRoleId
      principalId: groupId
      principalType: 'Group'
    }
  }
]

// Foundry allows one AppInsights connection per project; this stable name is for greenfield ownership.
resource projectAppInsightsConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2026-09-01' = if (createDedicatedFoundry) {
  parent: foundryProject
  name: 'app-insights'
  dependsOn: [
    // Keep the dependency explicit for this cross-provider connection.
    #disable-next-line no-unnecessary-dependson
    appInsights
  ]
  properties: {
    category: 'AppInsights'
    // Foundry requires this documented value; the 2026-09-01 Bicep enum has not caught up.
    #disable-next-line BCP036
    authType: 'ProjectManagedIdentity'
    target: appInsightsId
    isSharedToAll: shareProjectConnectionsToAll
    metadata: {
      ApiType: 'Azure'
      ResourceId: appInsightsId
      ApplicationInsightsConnectionString: appInsights.outputs.connectionString
    }
  }
}

// 5a. Shared Functional Foundry Hub Project Slice (cross-RG when `foundryHub` is supplied)
var deployHubProjectSlice = useSharedFoundryHub && hubRefsVerified

module hubProjectSlice './modules/hub-project-slice.bicep' = if (deployHubProjectSlice) {
  scope: resourceGroup(hubSubscriptionId, hubResourceGroupName)
  params: {
    location: location
    workloadName: workloadName
    environmentName: environmentName
    foundryAccountName: hubFoundryAccountName
    foundryProjectName: foundryProjectName
    foundryModels: foundryModels
    developerGroupPrincipalIds: developerGroups
    workloadIdentityResourceId: resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', names.uami)
    workloadIdentityPrincipalId: workloadIdentity.outputs.principalId
    enableHostedAgents: enableHostedAgents
    capabilityHostName: hostedAgents.?capabilityHostName ?? 'caphostproj'
    aiSearchResourceId: rawHubSearchId
    cosmosDbResourceId: rawHubCosmosId
    agentStorageResourceId: rawHubAgentStorageId
    agentStorageBlobEndpoint: foundryHub.?agentStorageBlobEndpoint ?? ''
    allowedBlobContainerNames: foundryHub.?allowedBlobContainerNames
    cosmosIsolationScope: foundryHub.?cosmosIsolationScope
    appInsightsResourceId: appInsightsId
    appInsightsConnectionString: appInsights.outputs.connectionString
    shareProjectConnectionsToAll: foundryHub.?shareConnectionsToAll ?? false
    grantAccountOpenAiUser: foundryHub.?grantAccountOpenAiUser ?? false
    grantSpeechUser: foundryHub.?grantSpeechUser ?? false
    allTags: allTags
  }
}

// 5b. Dedicated BYO-VNet Foundry Standard / Hosted Agent Dependencies (omitted when `foundryHub` is supplied)
module aiSearch 'br/public:avm/res/search/search-service:0.13.1' = if (createDedicatedHostedAgents) {
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.search
    location: location
    sku: hostedAgents.?searchSku ?? 'standard'
    replicaCount: hostedAgents.?searchReplicaCount ?? (environmentName == 'prd' ? 2 : 1)
    semanticSearch: hostedAgents.?semanticSearch ?? 'standard'
    disableLocalAuth: true
    publicNetworkAccess: 'Disabled'
    managedIdentities: {
      systemAssigned: true
    }
    lock: statefulLock
    roleAssignments: [
      {
        principalId: workloadIdentity.outputs.principalId
        principalType: 'ServicePrincipal'
        roleDefinitionIdOrName: 'Search Index Data Contributor'
      }
    ]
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
  }
}

module cosmosDb 'br/public:avm/res/document-db/database-account:0.21.2' = if (createDedicatedHostedAgents) {
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.cosmos
    location: location
    disableLocalAuthentication: true
    disableKeyBasedMetadataWriteAccess: true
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
  }
}

var storageResourceId = resourceId('Microsoft.Storage/storageAccounts', names.storage)
var searchResourceId = resourceId('Microsoft.Search/searchServices', names.search)
var cosmosResourceId = resourceId('Microsoft.DocumentDB/databaseAccounts', names.cosmos)
var dedicatedProjectId = resourceId('Microsoft.CognitiveServices/accounts/projects', names.foundry, foundryProjectName)

var monitoringMetricsPublisherRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '3913510d-42f4-4e42-8a64-420c390055eb'
)

// Separate from the workload UAMI's grant: Foundry Agent Service emits server-side spans as the project identity.
#disable-diagnostics BCP318
module projectAppInsightsPublisher 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = if (createDedicatedFoundry || deployHubProjectSlice) {
  params: {
    resourceId: appInsights.outputs.resourceId
    name: guid(appInsightsId, effectiveProjectResourceId, monitoringMetricsPublisherRoleId)
    roleDefinitionId: monitoringMetricsPublisherRoleId
    roleName: 'Monitoring Metrics Publisher'
    principalId: createDedicatedFoundry
      ? foundryProject.identity.principalId
      : hubProjectSlice.outputs.foundryProjectPrincipalId
    principalType: 'ServicePrincipal'
    enableTelemetry: false
  }
}
#restore-diagnostics BCP318

var storageBlobContributorRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
)
var searchIndexDataContributorRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '8ebe5a00-799e-43f5-93ac-243d3dce84a7'
)
var searchServiceContributorRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '7ca78c08-252a-4471-8644-bb5ff32d4ba0'
)
var cosmosDbOperatorRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '230815da-be43-4aae-9cb4-875f7bd000aa'
)

#disable-diagnostics BCP318
module projectStorageBlobRole 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = if (createDedicatedHostedAgents) {
  dependsOn: [
    storage
  ]
  params: {
    resourceId: storageResourceId
    name: guid(storageResourceId, dedicatedProjectId, storageBlobContributorRoleId)
    roleDefinitionId: storageBlobContributorRoleId
    roleName: 'Storage Blob Data Contributor'
    principalId: foundryProject.identity.principalId
    principalType: 'ServicePrincipal'
    enableTelemetry: false
  }
}

module projectSearchDataRole 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = if (createDedicatedHostedAgents) {
  dependsOn: [
    aiSearch
  ]
  params: {
    resourceId: searchResourceId
    name: guid(searchResourceId, dedicatedProjectId, searchIndexDataContributorRoleId)
    roleDefinitionId: searchIndexDataContributorRoleId
    roleName: 'Search Index Data Contributor'
    principalId: foundryProject.identity.principalId
    principalType: 'ServicePrincipal'
    enableTelemetry: false
  }
}

module projectSearchServiceRole 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = if (createDedicatedHostedAgents) {
  dependsOn: [
    aiSearch
  ]
  params: {
    resourceId: searchResourceId
    name: guid(searchResourceId, dedicatedProjectId, searchServiceContributorRoleId)
    roleDefinitionId: searchServiceContributorRoleId
    roleName: 'Search Service Contributor'
    principalId: foundryProject.identity.principalId
    principalType: 'ServicePrincipal'
    enableTelemetry: false
  }
}

module projectCosmosOperatorRole 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = if (createDedicatedHostedAgents) {
  dependsOn: [
    cosmosDb
  ]
  params: {
    resourceId: cosmosResourceId
    name: guid(cosmosResourceId, dedicatedProjectId, cosmosDbOperatorRoleId)
    roleDefinitionId: cosmosDbOperatorRoleId
    roleName: 'Cosmos DB Operator'
    principalId: foundryProject.identity.principalId
    principalType: 'ServicePrincipal'
    enableTelemetry: false
  }
}

resource cosmosAccountExisting 'Microsoft.DocumentDB/databaseAccounts@2026-03-15' existing = {
  name: names.cosmos
}

resource projectCosmosDataRole 'Microsoft.DocumentDB/databaseAccounts/sqlRoleAssignments@2026-03-15' = if (createDedicatedHostedAgents) {
  parent: cosmosAccountExisting
  name: guid(cosmosResourceId, dedicatedProjectId, '00000000-0000-0000-0000-000000000002')
  dependsOn: [
    cosmosDb
  ]
  properties: {
    roleDefinitionId: '${cosmosAccountExisting.id}/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002'
    scope: cosmosAccountExisting.id
    principalId: foundryProject.identity.principalId
  }
}
#restore-diagnostics BCP318

#disable-diagnostics no-hardcoded-env-urls
var searchServiceEndpoint = 'https://${names.search}.search.windows.net'
var cosmosDocumentEndpoint = 'https://${names.cosmos}.documents.azure.com:443/'
#restore-diagnostics no-hardcoded-env-urls

resource projectStorageConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2026-09-01' = if (createDedicatedHostedAgents) {
  parent: foundryProject
  name: names.storage
  properties: {
    category: 'AzureStorageAccount'
    target: storage.outputs.primaryBlobEndpoint
    authType: 'AAD'
    isSharedToAll: shareProjectConnectionsToAll
    metadata: {
      ApiType: 'Azure'
      ResourceId: storageResourceId
      location: location
    }
  }
}

resource projectSearchConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2026-09-01' = if (createDedicatedHostedAgents) {
  parent: foundryProject
  name: names.search
  dependsOn: [
    aiSearch
  ]
  properties: {
    category: 'CognitiveSearch'
    target: searchServiceEndpoint
    authType: 'AAD'
    isSharedToAll: shareProjectConnectionsToAll
    metadata: {
      ApiType: 'Azure'
      ResourceId: searchResourceId
      location: location
    }
  }
}

resource projectCosmosConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2026-09-01' = if (createDedicatedHostedAgents) {
  parent: foundryProject
  name: names.cosmos
  dependsOn: [
    cosmosDb
  ]
  properties: {
    category: 'CosmosDb'
    target: cosmosDocumentEndpoint
    authType: 'AAD'
    isSharedToAll: shareProjectConnectionsToAll
    metadata: {
      ApiType: 'Azure'
      ResourceId: cosmosResourceId
      location: location
    }
  }
}

// Account-level capability host ({account}@aml_aiagentservice) is auto-created
// by the Cognitive Services RP when networkInjections.scenario='agent'; only
// the project capability host is declared here to avoid HTTP 409 conflicts.
resource projectCapabilityHost 'Microsoft.CognitiveServices/accounts/projects/capabilityHosts@2026-09-01' = if (createDedicatedHostedAgents) {
  parent: foundryProject
  name: hostedAgents.?capabilityHostName ?? 'caphostproj'
  dependsOn: [
    projectStorageConnection
    projectSearchConnection
    projectCosmosConnection
    projectStorageBlobRole
    projectSearchDataRole
    projectSearchServiceRole
    projectCosmosOperatorRole
    projectCosmosDataRole
  ]
  properties: {
    #disable-next-line BCP037
    capabilityHostKind: 'Agents'
    storageConnections: [
      names.storage
    ]
    threadStorageConnections: [
      names.cosmos
    ]
    vectorStoreConnections: [
      names.search
    ]
  }
}

// 6. Optional PostgreSQL 18 Flexible Server (Entra-Only Auth + Resource Lock)
module postgresServer 'br/public:avm/res/db-for-postgre-sql/flexible-server:0.16.2' = if (postgres != null && databaseSelectionValid && postgresPrivateEndpointValid) {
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
    delegatedSubnetResourceId: delegatedPostgresSubnetId
    privateDnsZoneArmResourceId: usePostgresPrivateEndpoint ? '' : delegatedPostgresDnsZoneId
    privateEndpoints: usePostgresPrivateEndpoint
      ? [
          {
            subnetResourceId: network.privateEndpointSubnetResourceId
            resourceGroupResourceId: resourceGroup().id
            service: 'postgresqlServer'
            privateDnsZoneGroup: empty(configuredPostgresDnsZoneId)
              ? null
              : {
                  privateDnsZoneGroupConfigs: [
                    { privateDnsZoneResourceId: configuredPostgresDnsZoneId }
                  ]
                }
            tags: allTags
          }
        ]
      : null
    authConfig: {
      activeDirectoryAuth: 'Enabled'
      passwordAuth: 'Disabled'
      tenantId: subscription().tenantId
    }
    administrators: postgres != null
      ? [
          {
            objectId: postgres.?entraAdminObjectId ?? ''
            principalName: postgres.?entraAdminPrincipalName ?? ''
            principalType: postgres.?entraAdminPrincipalType ?? 'Group'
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

module horizonDbCluster './modules/horizondb.bicep' = if (horizonDb != null && databaseSelectionValid) {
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

// 7. Container Apps Hosting (Reuses Shared Platform ACA Env or Stamps Workload ACA Env)
module workloadAcaEnv 'br/public:avm/res/app/managed-environment:0.17.1' = if (createWorkloadAcaEnv) {
  dependsOn: [
    carvedSubnets
  ]
  params: {
    name: names.acaEnv
    location: location
    internal: true
    infrastructureSubnetResourceId: effectiveAcaSubnetId
    infrastructureResourceGroupName: !empty(workloadAcaInfrastructureResourceGroupName)
      ? workloadAcaInfrastructureResourceGroupName
      : null
    publicNetworkAccess: 'Disabled'
    appLogsConfiguration: {
      destination: 'azure-monitor'
    }
    diagnosticSettings: [
      {
        workspaceResourceId: sharedPlatform.logAnalyticsWorkspaceResourceId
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
    ]
    tags: allTags
  }
}

var effectiveAcaEnvironmentId = !createWorkloadAcaEnv
  ? configuredSharedAcaEnvId
  : (workloadAcaEnv.?outputs.resourceId ?? '')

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

var acrSubscriptionId = hasAcrResourceId && validAcrResourceId ? acrSegments[2] : subscription().subscriptionId
var acrResourceGroupName = hasAcrResourceId && validAcrResourceId ? acrSegments[4] : resourceGroup().name
var acrPullRoleDefinitionId = subscriptionResourceId(
  acrSubscriptionId,
  'Microsoft.Authorization/roleDefinitions',
  '7f951dda-4ed3-4680-a7ca-43fe172d538d'
)

module sharedAcrPull 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = if (acrContractVerified && hasAcrResourceId) {
  scope: resourceGroup(acrSubscriptionId, acrResourceGroupName)
  params: {
    resourceId: rawAcrId
    name: guid(
      rawAcrId,
      resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', names.uami),
      acrPullRoleDefinitionId
    )
    roleDefinitionId: acrPullRoleDefinitionId
    roleName: 'AcrPull'
    principalId: workloadIdentity.outputs.principalId
    principalType: 'ServicePrincipal'
    enableTelemetry: false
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

var keyVaultBaseUri = endsWith(keyVault.outputs.uri, '/') ? keyVault.outputs.uri : '${keyVault.outputs.uri}/'

@nullIfNotFound()
resource existingContainerApps 'Microsoft.App/containerApps@2026-07-01' existing = [
  for (entry, idx) in containerAppEntries: {
    name: containerAppNames[idx]
  }
]

module apps 'br/public:avm/res/app/container-app:0.23.1' = [
  for (entry, idx) in containerAppEntries: {
    dependsOn: [
      sharedAcrPull
    ]
    params: {
      name: containerAppNames[idx]
      location: location
      environmentResourceId: effectiveAcaEnvironmentId
      workloadProfileName: entry.value.?workloadProfileName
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
              #disable-next-line BCP318
              value: useSharedFoundryHub ? (foundryHub.?foundryEndpoint ?? '') : foundry.outputs.endpoint
            }
            ...(useSharedFoundryHub
              ? [
                  {
                    name: 'AZURE_FOUNDRY_PROJECT_NAME'
                    value: foundryProjectName
                  }
                ]
              : [])
            {
              name: 'AZURE_STORAGE_BLOB_ENDPOINT'
              value: storage.outputs.primaryBlobEndpoint
            }
            ...(!empty(configuredAiGatewayUrl)
              ? [
                  {
                    name: 'AI_GATEWAY_BASE_URL'
                    value: configuredAiGatewayUrl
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

var effectiveFoundryAccountName = useSharedFoundryHub ? hubFoundryAccountName : names.foundry
var effectiveProjectResourceId = useSharedFoundryHub
  ? '${rawHubFoundryId}/projects/${foundryProjectName}'
  : dedicatedProjectId
var effectiveSearchServiceName = useSharedFoundryHub
  ? (!empty(rawHubSearchId) ? last(split(rawHubSearchId, '/')) : '')
  : (createDedicatedHostedAgents ? names.search : '')
var effectiveCosmosAccountName = useSharedFoundryHub
  ? (!empty(rawHubCosmosId) ? last(split(rawHubCosmosId, '/')) : '')
  : (createDedicatedHostedAgents ? names.cosmos : '')

output workloadIdentityResourceId string = workloadIdentity.outputs.resourceId
output workloadIdentityPrincipalId string = workloadIdentity.outputs.principalId
output workloadIdentityClientId string = workloadIdentity.outputs.clientId
output keyVaultName string = keyVault.outputs.name
output keyVaultUri string = keyVault.outputs.uri
output appInsightsName string = appInsights.outputs.name
output appInsightsResourceId string = appInsights.outputs.resourceId
output storageAccountName string = storage.outputs.name
output foundryAccountName string = effectiveFoundryAccountName
output foundryProjectResourceId string = effectiveProjectResourceId
output aiSearchServiceName string = effectiveSearchServiceName
output cosmosDbAccountName string = effectiveCosmosAccountName
output acaEnvironmentResourceId string = effectiveAcaEnvironmentId
