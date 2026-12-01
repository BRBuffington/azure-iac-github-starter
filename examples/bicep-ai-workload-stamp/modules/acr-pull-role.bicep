// ============================================================================
// modules/acr-pull-role.bicep — Cross-RG AcrPull Grant on Shared Registry
// ============================================================================
targetScope = 'resourceGroup'

@description('Existing Azure Container Registry name in this Resource Group.')
param registryName string

@description('Static ARM resource ID of the workload User-Assigned Managed Identity (used for deterministic deployment-start roleAssignment GUID).')
param workloadIdentityResourceId string

@description('Principal ID of the workload User-Assigned Managed Identity.')
param principalId string

resource registry 'Microsoft.ContainerRegistry/registries@2025-04-01' existing = {
  name: registryName
}

var acrPullRoleDefinitionId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  '7f951dda-4ed3-4680-a7ca-43fe172d538d'
)

resource acrPullAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(registry.id, workloadIdentityResourceId, acrPullRoleDefinitionId)
  scope: registry
  properties: {
    principalId: principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: acrPullRoleDefinitionId
  }
}
