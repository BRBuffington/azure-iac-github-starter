@export()
@sealed()
type GovernanceTags = {
  'Department Name': string
  CostCenter: string
  ApplicationName: string
  Environment: 'Dev' | 'Uat' | 'Prod'
  Owner: string
  Maintainer: string
  CreatedBy: string
  DateCreated: string
  DataClassification: string
  DeployedByRepo: string
}
@export()
@sealed()
type CarvedRunnerSubnetSpec = {
  vnetResourceGroupName: string
  vnetName: string
  runnerSubnetName: string?
  runnerSubnetPrefix: string
  networkSecurityGroupResourceId: string?
  firewallNextHopIpAddress: string?
  routeTableResourceId: string?
}
@export()
@sealed()
type RunnerHubPeeringSpec = {
  hubVirtualNetworkResourceId: string
  allowForwardedTraffic: bool?
  useRemoteGateways: bool?
  remotePeeringEnabled: bool?
}
@export()
@sealed()
type CreatedRunnerVnetSpec = {
  vnetName: string?
  vnetAddressPrefix: string
  runnerSubnetName: string?
  runnerSubnetPrefix: string
  dnsServers: string[]?
  firewallNextHopIpAddress: string?
  routeTableResourceId: string?
  networkSecurityGroupResourceId: string?
  hubPeering: RunnerHubPeeringSpec?
}
@export()
@sealed()
type ApnHostedRunnerSpec = {
  @description('GitHub organization or enterprise numeric databaseId, as a string.')
  @minLength(1)
  githubBusinessId: string
  networkSettingsName: string?
}
@export()
@sealed()
type AcaJobRunnerSpec = {
  @description('GitHub organization login, not a personal account.')
  @minLength(1)
  githubOrganization: string
  @description('Repository basenames to poll within the organization.')
  @minLength(1)
  scalerRepositories: string[]
  runnerGroupName: string?
  runnerLabels: string[]?
  githubAppId: string
  githubAppInstallationId: string
  @description('Key Vault secret URL, not a secret value. Omit to bootstrap without deploying the job.')
  githubAppKeyVaultSecretUrl: string?
  runnerImage: string
  containerRegistryServer: string?
  containerRegistryResourceId: string?
  existingManagedEnvironmentResourceId: string?
  logAnalyticsWorkspaceResourceId: string?
  cpu: string?
  memory: string?
  @minValue(1)
  @maxValue(100)
  maxExecutions: int?
  @minValue(10)
  @maxValue(300)
  pollingIntervalSeconds: int?
  @minValue(300)
  @maxValue(7200)
  replicaTimeoutSeconds: int?
}
@export()
@sealed()
type WorkflowOidcSpec = {
  @description('GitHub organization login owning the federated repositories.')
  @minLength(1)
  githubOrganization: string
  @description('Private repository basenames (1–4).')
  @minLength(1)
  @maxLength(4)
  repositories: string[]
  @description('Single target GitHub environment tier to federate (<tier> for Plan and <tier>-apply for Apply; defaults to environmentName).')
  targetEnvironment: ('dev' | 'uat' | 'prd')?
  @description('Provision the Apply UAMI in Bicep (true by default; set false when reusing an existing Entra App Registration for Apply).')
  createApplyManagedIdentity: bool?
  planManagedIdentityName: string?
  applyManagedIdentityName: string?
}
@export()
@sealed()
type RunnerStampOutputs = {
  runnerMode: 'apnHosted' | 'acaJob'
  runnerVnetResourceId: string
  runnerSubnetResourceId: string
  githubNetworkSettingsResourceId: string
  githubNetworkSettingsId: string
  runnerManagedIdentityResourceId: string
  runnerManagedIdentityPrincipalId: string
  planManagedIdentityResourceId: string
  planManagedIdentityClientId: string
  planManagedIdentityPrincipalId: string
  applyManagedIdentityResourceId: string
  applyManagedIdentityClientId: string
  applyManagedIdentityPrincipalId: string
  containerAppsEnvironmentResourceId: string
  containerAppsJobResourceId: string
}
