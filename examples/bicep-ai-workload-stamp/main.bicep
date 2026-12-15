// main.bicep — Subscription-Scoped CAF Workload Stamp
// Standard subscription-scoped deployment (`main.bicep` -> `resources.bicep`):
//   1. The workload GitHub Actions OIDC identity holds subscription-scoped
//      permission to manage `rg-<org>-<workload>-<env>-<region>`, while
//      Management Group Azure Policies enforce allowed regions, required tags,
//      Private Link DNS registration (DeployIfNotExists), and disabled public
//      network access.
//   2. Deployed via `az stack sub create` (`Microsoft.Resources/deploymentStacks`),
//      providing native ARM lifecycle tracking, unmanage cleanup, and optional
//      `denyWriteAndDelete` out-of-band change protection.
//
// DAY-1 PRE-PROVISIONED RG PATH: When subscription-level Resource Group
// creation is managed centrally, deploy `resources.bicep` directly into the
// pre-provisioned Resource Group via `az stack group create`. Both entrypoints
// share the same workload template and `configs/common.bicepparam` base.

targetScope = 'subscription'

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
} from './functions.bicep'

@description('Azure region for the workload Resource Group and regional resources.')
param location string = 'eastus2'

@description('Optional explicit region short-code override; when empty, derived automatically from `location` (`eastus2` -> `eus2`).')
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

@description('Optional explicit Resource Group name override; defaults to rg-<org>-<workload>-<env>-<region>.')
param resourceGroupName string = ''

@description('Mandatory governance & provenance tags.')
param governanceTags GovernanceTags

@description('Deploy-time UTC stamp.')
param dateModified string = utcNow('yyyy-MM-ddTHH:mm:ssZ')

@description('Operator or OIDC identity email stamping ModifiedBy.')
param modifiedBy string = 'github-oidc@example.org'

@description('Platform Connectivity references (RG #1 / Central Hub).')
param network NetworkFoundationRefs

@description('Shared AI Platform references (RG #2).')
param sharedPlatform SharedPlatformRefs

@description('Optional Shared Functional Foundry Hub (`examples/bicep-ai-foundry-hub`) for thin use-case slices.')
param foundryHub FoundryHubRefs?

@description('Foundry project name.')
param foundryProjectName string = '${workloadName}-proj'

@description('Model deployments provisioned on the workload Foundry account.')
param foundryModels FoundryModelDeploymentSpec[] = []

@description('Entra security group object IDs granted Azure AI User on the workload Foundry project only.')
param developerGroupPrincipalIds string[] = []

@description('Enable stateful CanNotDelete resource locks + Key Vault purge protection.')
param enableStatefulDeleteLocks bool = (environmentName == 'prd')

@description('Optional workload PostgreSQL 18 Flexible Server.')
param postgres PostgresWorkloadSpec?

@description('Optional private-only Azure HorizonDB cluster (null = disabled).')
param horizonDb HorizonDbSpec?

@description('Optional BYO-VNet Foundry Standard / Hosted Agent runtime dependencies.')
param hostedAgents HostedAgentWorkloadSpec?

@description('Map-keyed Container Apps.')
param containerApps { *: ContainerWorkloadSpec }

@description('Optional explicit infrastructure resource group name when stamping a workload-isolated ACA Environment (set at initial creation; leave empty for deterministic ME_<env-name>).')
param workloadAcaInfrastructureResourceGroupName string = ''

@description('Monthly workload Resource Group budget in USD (80% and 100% actual-spend alerts).')
@minValue(50)
param monthlyBudgetAmountUsd int = 1500

@description('Budget start date (ISO-8601 first-of-month; defaults dynamically to the current UTC month).')
param budgetStartDate string = '${utcNow('yyyy-MM')}-01T00:00:00Z'

@description('Alert notification email addresses for 80% and 100% actual-spend thresholds.')
param budgetContactEmails string[] = []

var locationShort = resolveRegionShort(location, locationShortOverride)
var resolvedRgName = !empty(resourceGroupName)
  ? resourceGroupName
  : cafResourceName('rg', orgPrefix, workloadName, environmentName, locationShort)

var rgTags = union(governanceTags, {
  DateModified: dateModified
  ModifiedBy: modifiedBy
})

resource workloadRg 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: resolvedRgName
  location: location
  tags: rgTags
}

@nullIfNotFound()
resource existingRgBudget 'Microsoft.Consumption/budgets@2026-06-01' existing = {
  scope: workloadRg
  name: 'budget-${resolvedRgName}'
}

module rgBudget 'br/public:avm/res/consumption/budget/rg-scope:0.1.0' = if (!empty(budgetContactEmails)) {
  scope: workloadRg
  params: {
    name: 'budget-${resolvedRgName}'
    amount: monthlyBudgetAmountUsd
    startDate: existingRgBudget.?properties.timePeriod.startDate ?? budgetStartDate
    operator: 'GreaterThanOrEqualTo'
    thresholds: [
      80
      100
    ]
    thresholdType: 'Actual'
    contactEmails: budgetContactEmails
    enableTelemetry: false
  }
}

module workload './resources.bicep' = {
  scope: workloadRg
  params: {
    location: location
    locationShortOverride: locationShortOverride
    orgPrefix: orgPrefix
    workloadName: workloadName
    environmentName: environmentName
    governanceTags: governanceTags
    dateModified: dateModified
    modifiedBy: modifiedBy
    network: network
    sharedPlatform: sharedPlatform
    foundryHub: foundryHub
    foundryProjectName: foundryProjectName
    foundryModels: foundryModels
    developerGroupPrincipalIds: developerGroupPrincipalIds
    enableStatefulDeleteLocks: enableStatefulDeleteLocks
    postgres: postgres
    horizonDb: horizonDb
    hostedAgents: hostedAgents
    containerApps: containerApps
    workloadAcaInfrastructureResourceGroupName: workloadAcaInfrastructureResourceGroupName
  }
}

output resourceGroupName string = workloadRg.name
output workloadIdentityResourceId string = workload.outputs.workloadIdentityResourceId
output keyVaultUri string = workload.outputs.keyVaultUri
output appInsightsName string = workload.outputs.appInsightsName
output appInsightsResourceId string = workload.outputs.appInsightsResourceId
output foundryProjectResourceId string = workload.outputs.foundryProjectResourceId
