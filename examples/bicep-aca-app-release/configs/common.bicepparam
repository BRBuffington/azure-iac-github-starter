using none

var subscriptionId = '00000000-0000-0000-0000-000000000101'
var platform = '/subscriptions/${subscriptionId}/resourceGroups/rg-coe-ai-platform-dev-eus/providers'
var workload = '/subscriptions/${subscriptionId}/resourceGroups/rg-coe-msgpt-dev-eus/providers'

param location = 'eastus'
param orgPrefix = 'coe'
param workloadName = 'msgpt'
param environmentName = 'dev'
param dateModified = '2026-01-01T00:00:00Z'
param governanceTags = {
  'Department Name': 'AI-CoE'
  CostCenter: 'CC-1000'
  ApplicationName: 'msgpt'
  Environment: 'Dev'
  Owner: 'owner@example.org'
  Maintainer: 'maintainer@example.org'
  CreatedBy: 'github-oidc@example.org'
  DateCreated: '2026-01-01'
  DataClassification: 'Internal'
  DeployedByRepo: 'example-org/azure-iac-starter'
}

#disable-diagnostics no-hardcoded-env-urls
param platformBinding = {
  acaEnvironmentResourceId: '${platform}/Microsoft.App/managedEnvironments/cae-coe-ai-platform-dev-eus'
  workloadIdentityResourceId: '${workload}/Microsoft.ManagedIdentity/userAssignedIdentities/id-coe-msgpt-dev-eus'
  workloadIdentityClientId: '00000000-0000-0000-0000-000000000201'
  containerRegistryLoginServer: 'crcoeaiplatformdeveus.azurecr.io'
  keyVaultUri: 'https://kvcoemsgptdeveus.vault.azure.net/'
  serverAppInsightsResourceId: '/subscriptions/${subscriptionId}/resourceGroups/rg-coe-monitor-dev-eus/providers/Microsoft.Insights/components/appi-coe-msgpt-server-dev-eus'
  foundryEndpoint: 'https://foundry.example.org/api/projects/msgpt'
  foundryProjectName: 'msgpt'
  aiGatewayBaseUrl: 'https://gateway.example.org'
}
