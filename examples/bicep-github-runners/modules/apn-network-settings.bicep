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

output resourceId string = networkSettings.id
output githubId string = networkSettings.?tags.?GitHubId ?? ''
