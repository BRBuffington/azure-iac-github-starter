param githubSubjectRepository string
param tier 'dev' | 'prd'
param releaseRoleId string

module release 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = {
  params: {
    name: 'id-release'
    tags: resourceGroup().tags
    enableTelemetry: false
    federatedIdentityCredentials: [
      {
        name: 'github-release'
        issuer: 'https://token.actions.githubusercontent.com'
        audiences: ['api://AzureADTokenExchange']
        subject: 'repo:${githubSubjectRepository}:environment:${tier}'
      }
    ]
  }
}

module pull 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = {
  params: {
    name: 'id-image-pull'
    tags: resourceGroup().tags
    enableTelemetry: false
    roleAssignments: [
      {
        roleDefinitionIdOrName: 'Managed Identity Operator'
        principalId: release.outputs.principalId
        principalType: 'ServicePrincipal'
      }
    ]
  }
}

resource releaseGrant 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(resourceGroup().id, 'id-release', releaseRoleId)
  properties: {
    roleDefinitionId: releaseRoleId
    principalId: release.outputs.principalId
    principalType: 'ServicePrincipal'
  }
}

output releaseClientId string = release.outputs.clientId
output pullPrincipalId string = pull.outputs.principalId
