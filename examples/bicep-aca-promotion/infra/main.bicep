targetScope = 'subscription'
param location string
param prefix string
param githubRepository string
param githubSubjectRepository string = githubRepository

var tiers = ['dev', 'prd']
var tags = { DeployedByRepo: githubRepository }
var registryName = 'acr${uniqueString(subscription().id, prefix)}'
var acrPullRole = '7f951dda-4ed3-4680-a7ca-43fe172d538d'

resource shared 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: 'rg-${prefix}-shared'
  location: location
  tags: tags
}

resource workload 'Microsoft.Resources/resourceGroups@2025-04-01' = [
  for tier in tiers: {
    name: 'rg-${prefix}-${tier}'
    location: location
    tags: tags
  }
]

resource releaseRole 'Microsoft.Authorization/roleDefinitions@2022-04-01' = {
  name: guid(subscription().id, prefix, 'aca-release')
  properties: {
    roleName: 'Container App release - ${prefix}'
    type: 'CustomRole'
    assignableScopes: [for i in range(0, length(tiers)): workload[i].id]
    permissions: [
      {
        actions: [
          'Microsoft.App/containerApps/read'
          'Microsoft.App/containerApps/write'
          'Microsoft.App/containerApps/revisions/read'
          'Microsoft.App/containerApps/revisions/activate/action'
          'Microsoft.App/containerApps/revisions/deactivate/action'
          // Writing a container app also requires linked access to its environment.
          'Microsoft.App/managedEnvironments/read'
          'Microsoft.App/managedEnvironments/join/action'
        ]
      }
    ]
  }
  dependsOn: [workload]
}

module builder 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = {
  scope: shared
  params: {
    name: 'id-build'
    tags: tags
    enableTelemetry: false
    federatedIdentityCredentials: [
      {
        name: 'github-build'
        issuer: 'https://token.actions.githubusercontent.com'
        audiences: ['api://AzureADTokenExchange']
        subject: 'repo:${githubSubjectRepository}:environment:build'
      }
    ]
  }
}

module registry 'br/public:avm/res/container-registry/registry:0.13.3' = {
  scope: shared
  params: {
    name: registryName
    tags: tags
    enableTelemetry: false
    acrSku: 'Standard'
    acrAdminUserEnabled: false
    anonymousPullEnabled: false
    publicNetworkAccess: 'Enabled'
    networkRuleSetDefaultAction: 'Allow'
    roleAssignmentMode: 'LegacyRegistryPermissions'
    azureADAuthenticationAsArmPolicyStatus: 'enabled'
    roleAssignments: [
      for role in ['AcrPush', 'Reader']: {
        roleDefinitionIdOrName: role
        principalId: builder.outputs.principalId
        principalType: 'ServicePrincipal'
      }
    ]
  }
}

module identities './resources.bicep' = [
  for (tier, i) in tiers: {
    scope: workload[i]
    params: {
      githubSubjectRepository: githubSubjectRepository
      tier: tier
      releaseRoleId: releaseRole.id
    }
  }
]
module pullGrant 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = [
  for i in range(0, length(tiers)): {
    scope: shared
    params: {
      resourceId: registry.outputs.resourceId
      roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRole)
      principalId: identities[i].outputs.pullPrincipalId
      principalType: 'ServicePrincipal'
      name: guid(registryName, workload[i].id, 'id-image-pull', 'AcrPull')
      enableTelemetry: false
    }
  }
]

output acrName string = registryName
output acrLoginServer string = registry.outputs.loginServer
output buildClientId string = builder.outputs.clientId
output devClientId string = identities[0].outputs.releaseClientId
output prdClientId string = identities[1].outputs.releaseClientId
