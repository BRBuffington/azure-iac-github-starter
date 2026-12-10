using '../resources.bicep'
extends './common.bicepparam'
var region = 'eastus'
param location = region
param environmentName = 'dev'
param runnerMode = 'acaJob'
param carveRunnerSubnet = {
  vnetResourceGroupName: 'rg-coe-network-dev-eus'
  vnetName: 'vnet-coe-spoke-dev-eus'
  runnerSubnetName: 'snet-runners-aca-dev'
  // The network owner must add this separate prefix to the target VNet before carving.
  runnerSubnetPrefix: '10.240.24.0/23'
}
param acaJob = {
  githubOrganization: 'example-org'
  scalerRepositories: ['ai-platform-infra', 'ai-hub01-infra', 'credentialing-infra']
  runnerGroupName: 'example-private-runners'
  githubAppId: '123456'
  githubAppInstallationId: '12345678'
  githubAppKeyVaultSecretUrl: 'https://kv-coe-runners-dev-eus.vault.azure.net/secrets/github-app-private-key'
  runnerImage: 'crexamplerunners.azurecr.io/github-runner@sha256:0000000000000000000000000000000000000000000000000000000000000000'
  containerRegistryServer: 'crexamplerunners.azurecr.io'
  containerRegistryResourceId: '/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-coe-ai-platform-dev-eus/providers/Microsoft.ContainerRegistry/registries/crexamplerunners'
  logAnalyticsWorkspaceResourceId: '/subscriptions/00000000-0000-0000-0000-000000000101/resourceGroups/rg-coe-ai-platform-dev-eus/providers/Microsoft.OperationalInsights/workspaces/log-coe-ai-platform-dev-eus'
}
