// modules/hub-project-slice.bicep — Cross-RG Use-Case Slice Inside a Shared Foundry Hub
// Provisions a use case's Foundry Project, per-use-case tagged and
// rate-capped model deployments (`<workload>-<model>`), least-privilege RBAC,
// and optional project-level `capabilityHost` bound to the Hub's shared
// Foundry IQ (AI Search), Agent Cosmos DB, and Agent Blob Storage.

targetScope = 'resourceGroup'

import { FoundryModelDeploymentSpec } from '../types.bicep'

@description('Azure region matching the Hub Foundry account.')
param location string

@description('Short use-case workload token (prefixes hub deployments so rate limits and FinOps tags never collide).')
param workloadName string

@description('CAF environment suffix.')
param environmentName string

@description('Existing Hub Foundry AIServices account name in this Resource Group.')
param foundryAccountName string

@description('Project name created under the Hub Foundry account.')
param foundryProjectName string

@description('Per-use-case model deployments provisioned on the Hub Foundry account.')
param foundryModels FoundryModelDeploymentSpec[] = []

@description('Compile-time ARM resource ID of the use-case UAMI (used for BCP120-safe deterministic role assignment GUIDs).')
param workloadIdentityResourceId string

@description('Runtime principalId of the use-case UAMI.')
param workloadIdentityPrincipalId string

@description('Wire BYO-VNet Agent Service connections and an explicit project capabilityHost to the Hub shared stores.')
param enableHostedAgents bool = false

@description('Project capabilityHost resource name.')
param capabilityHostName string = 'caphostproj'

@description('Shared Hub AI Search ARM resource ID (in this Resource Group when enableHostedAgents is true).')
param aiSearchResourceId string = ''

@description('Shared Hub Agent Cosmos DB ARM resource ID (in this Resource Group when enableHostedAgents is true).')
param cosmosDbResourceId string = ''

@description('Shared Hub Agent Blob Storage ARM resource ID (in this Resource Group when enableHostedAgents is true).')
param agentStorageResourceId string = ''

@description('Shared Hub Agent Blob Storage primary endpoint URL (derived from storage name when empty).')
param agentStorageBlobEndpoint string = ''

@description('Workload Application Insights ARM resource ID. Empty omits the project trace connection.')
param appInsightsResourceId string = ''

@secure()
@description('Full connection string for the keyless Application Insights component.')
param appInsightsConnectionString string = ''

@description('Allow sharing project connections beyond the project.')
param shareProjectConnectionsToAll bool = false

@description('Allow account-wide Cognitive Services OpenAI User for direct account endpoint access.')
param grantAccountOpenAiUser bool = false

@description('Allow Cognitive Services Speech User on the account for Speech workloads.')
param grantSpeechUser bool = false

@description('Use-case governance and FinOps tags stamped onto the Project and per-use-case deployments.')
param allTags { *: string }

resource hubFoundry 'Microsoft.CognitiveServices/accounts@2026-09-01' existing = {
  name: foundryAccountName
}

resource foundryProject 'Microsoft.CognitiveServices/accounts/projects@2026-09-01' = {
  parent: hubFoundry
  name: foundryProjectName
  location: location
  identity: {
    type: 'SystemAssigned'
  }
  tags: allTags
  properties: {
    displayName: '${workloadName} (${environmentName})'
    description: 'Governed Foundry project for ${workloadName} (${environmentName}).'
  }
}

@batchSize(1)
resource useCaseDeployments 'Microsoft.CognitiveServices/accounts/deployments@2026-09-01' = [
  for m in foundryModels: {
    parent: hubFoundry
    name: '${workloadName}-${m.name}'
    sku: {
      name: m.skuName
      capacity: m.capacity
    }
    tags: union(allTags, {
      Workload: workloadName
      DeploymentMode: m.skuName
    })
    properties: {
      model: {
        format: m.?modelFormat ?? 'OpenAI'
        name: m.modelName
        version: m.modelVersion
      }
    }
  }
]

var openAiUserRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '5e0bd9bd-7b93-4f28-af87-19fc36ad61bd'
)
var azureAiUserRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '53ca6127-db72-4b80-b1b0-d745d6d5456d'
)

resource workloadOpenAiUserRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (grantAccountOpenAiUser) {
  scope: hubFoundry
  name: guid(hubFoundry.id, workloadIdentityResourceId, openAiUserRoleId)
  properties: {
    roleDefinitionId: openAiUserRoleId
    principalId: workloadIdentityPrincipalId
    principalType: 'ServicePrincipal'
  }
}

// For other tool-specific access (for example Content Understanding Reader), grant only on the target tool resource.
var speechUserRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  'f2dc8367-1007-4938-bd23-fe263f013447'
)

resource workloadSpeechUserRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (grantSpeechUser) {
  scope: hubFoundry
  name: guid(hubFoundry.id, workloadIdentityResourceId, speechUserRoleId)
  properties: {
    roleDefinitionId: speechUserRoleId
    principalId: workloadIdentityPrincipalId
    principalType: 'ServicePrincipal'
  }
}

resource workloadProjectAiUserRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: foundryProject
  name: guid(foundryProject.id, workloadIdentityResourceId, azureAiUserRoleId)
  properties: {
    roleDefinitionId: azureAiUserRoleId
    principalId: workloadIdentityPrincipalId
    principalType: 'ServicePrincipal'
  }
}

var hubSearchName = !empty(aiSearchResourceId) ? last(split(aiSearchResourceId, '/')) : 'unused-search'
var hubCosmosName = !empty(cosmosDbResourceId) ? last(split(cosmosDbResourceId, '/')) : 'unused-cosmos'
var hubStorageName = !empty(agentStorageResourceId) ? last(split(agentStorageResourceId, '/')) : 'unused-storage'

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

module projectStorageBlobRole 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = if (enableHostedAgents) {
  params: {
    resourceId: agentStorageResourceId
    name: guid(agentStorageResourceId, foundryProject.id, storageBlobContributorRoleId)
    roleDefinitionId: storageBlobContributorRoleId
    roleName: 'Storage Blob Data Contributor'
    principalId: foundryProject.identity.principalId
    principalType: 'ServicePrincipal'
    enableTelemetry: false
  }
}

module projectSearchDataRole 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = if (enableHostedAgents) {
  params: {
    resourceId: aiSearchResourceId
    name: guid(aiSearchResourceId, foundryProject.id, searchIndexDataContributorRoleId)
    roleDefinitionId: searchIndexDataContributorRoleId
    roleName: 'Search Index Data Contributor'
    principalId: foundryProject.identity.principalId
    principalType: 'ServicePrincipal'
    enableTelemetry: false
  }
}

module projectSearchServiceRole 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = if (enableHostedAgents) {
  params: {
    resourceId: aiSearchResourceId
    name: guid(aiSearchResourceId, foundryProject.id, searchServiceContributorRoleId)
    roleDefinitionId: searchServiceContributorRoleId
    roleName: 'Search Service Contributor'
    principalId: foundryProject.identity.principalId
    principalType: 'ServicePrincipal'
    enableTelemetry: false
  }
}

module projectCosmosOperatorRole 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = if (enableHostedAgents) {
  params: {
    resourceId: cosmosDbResourceId
    name: guid(cosmosDbResourceId, foundryProject.id, cosmosDbOperatorRoleId)
    roleDefinitionId: cosmosDbOperatorRoleId
    roleName: 'Cosmos DB Operator'
    principalId: foundryProject.identity.principalId
    principalType: 'ServicePrincipal'
    enableTelemetry: false
  }
}

resource hubCosmosExisting 'Microsoft.DocumentDB/databaseAccounts@2026-03-15' existing = {
  name: hubCosmosName
}

resource projectCosmosDataRole 'Microsoft.DocumentDB/databaseAccounts/sqlRoleAssignments@2026-03-15' = if (enableHostedAgents) {
  parent: hubCosmosExisting
  name: guid(cosmosDbResourceId, foundryProject.id, '00000000-0000-0000-0000-000000000002')
  properties: {
    roleDefinitionId: '${hubCosmosExisting.id}/sqlRoleDefinitions/00000000-0000-0000-0000-000000000002'
    scope: hubCosmosExisting.id
    principalId: foundryProject.identity.principalId
  }
}

var resolvedBlobEndpoint = !empty(agentStorageBlobEndpoint)
  ? agentStorageBlobEndpoint
  : 'https://${hubStorageName}.blob.${environment().suffixes.storage}/'
#disable-diagnostics no-hardcoded-env-urls
var resolvedSearchEndpoint = 'https://${hubSearchName}.search.windows.net'
var resolvedCosmosEndpoint = 'https://${hubCosmosName}.documents.azure.com:443/'
#restore-diagnostics no-hardcoded-env-urls

resource projectStorageConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2026-09-01' = if (enableHostedAgents) {
  parent: foundryProject
  name: hubStorageName
  properties: {
    category: 'AzureStorageAccount'
    target: resolvedBlobEndpoint
    authType: 'AAD'
    isSharedToAll: shareProjectConnectionsToAll
    metadata: {
      ApiType: 'Azure'
      ResourceId: agentStorageResourceId
      location: location
    }
  }
}

resource projectSearchConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2026-09-01' = if (enableHostedAgents) {
  parent: foundryProject
  name: hubSearchName
  properties: {
    category: 'CognitiveSearch'
    target: resolvedSearchEndpoint
    authType: 'AAD'
    isSharedToAll: shareProjectConnectionsToAll
    metadata: {
      ApiType: 'Azure'
      ResourceId: aiSearchResourceId
      location: location
    }
  }
}

resource projectCosmosConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2026-09-01' = if (enableHostedAgents) {
  parent: foundryProject
  name: hubCosmosName
  properties: {
    category: 'CosmosDb'
    target: resolvedCosmosEndpoint
    authType: 'AAD'
    isSharedToAll: shareProjectConnectionsToAll
    metadata: {
      ApiType: 'Azure'
      ResourceId: cosmosDbResourceId
      location: location
    }
  }
}

// Foundry allows one AppInsights connection per project; this stable name is for greenfield ownership.
resource projectAppInsightsConnection 'Microsoft.CognitiveServices/accounts/projects/connections@2026-09-01' = if (!empty(appInsightsResourceId)) {
  parent: foundryProject
  name: 'app-insights'
  properties: {
    category: 'AppInsights'
    // Foundry requires this documented value; the 2026-09-01 Bicep enum has not caught up.
    #disable-next-line BCP036
    authType: 'ProjectManagedIdentity'
    target: appInsightsResourceId
    isSharedToAll: shareProjectConnectionsToAll
    metadata: {
      ApiType: 'Azure'
      ResourceId: appInsightsResourceId
      ApplicationInsightsConnectionString: appInsightsConnectionString
    }
  }
}

// A shared agentHub assumes a co-governed trust boundary: project identities have service-scoped
// roles on the Hub Search, Cosmos DB and Blob stores. Use foundryHub = null for hard RBAC isolation.
resource projectCapabilityHost 'Microsoft.CognitiveServices/accounts/projects/capabilityHosts@2026-09-01' = if (enableHostedAgents) {
  parent: foundryProject
  name: capabilityHostName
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
      hubStorageName
    ]
    threadStorageConnections: [
      hubCosmosName
    ]
    vectorStoreConnections: [
      hubSearchName
    ]
  }
}

output foundryProjectResourceId string = foundryProject.id
output foundryProjectPrincipalId string = foundryProject.identity.principalId
