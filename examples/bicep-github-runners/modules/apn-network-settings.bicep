targetScope = 'resourceGroup'

param name string
param location string
param baseTags { *: string }
param existingGitHubId string = ''
param businessId string
param subnetId string
param enableLock bool = true

resource networkSettings 'GitHub.Network/networkSettings@2024-04-02' = {
  name: name
  location: location
  tags: empty(existingGitHubId) ? baseTags : union(baseTags, { GitHubId: existingGitHubId })
  properties: {
    businessId: businessId
    subnetId: subnetId
  }
}

resource networkSettingsLock 'Microsoft.Authorization/locks@2020-05-01' = if (enableLock) {
  scope: networkSettings
  name: 'protect-network-settings'
  properties: {
    level: 'CanNotDelete'
  }
}

// Read provider-stamped tags through an existing-resource reference that depends on the deployment.
resource provisionedNetworkSettings 'GitHub.Network/networkSettings@2024-04-02' existing = {
  name: networkSettings.name
}

output resourceId string = networkSettings.id
output githubId string = provisionedNetworkSettings.?tags.?GitHubId ?? ''
