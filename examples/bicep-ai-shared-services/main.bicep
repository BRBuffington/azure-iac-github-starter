// main.bicep — Subscription-Scoped Shared AI Platform Foundation (RG #2)
// Standard subscription-scoped deployment (`main.bicep` -> `resources.bicep`):
//   1. The platform GitHub Actions OIDC identity holds subscription-scoped
//      permission to manage `rg-<org>-ai-platform-<env>-<region>` under
//      Management Group Azure Policies for allowed regions, required tags,
//      Private Link DNS registration (DeployIfNotExists), and disabled public
//      network access.
//   2. Deployed via `az stack sub create` (`Microsoft.Resources/deploymentStacks`),
//      providing native ARM lifecycle tracking, unmanage protection (`detachAll`
//      in UAT/PRD), and `denyWriteAndDelete` drift protection.
//
// DAY-1 PRE-PROVISIONED RG PATH: When subscription-level Resource Group
// creation is managed centrally, deploy `resources.bicep` directly into the
// pre-provisioned Resource Group via `az stack group create`. Both entrypoints
// share the same template and `configs/common.bicepparam` base.

targetScope = 'subscription'

import {
  GovernanceTags
  SharedNetworkFoundationRefs
  TelemetryExportSinkSpec
  SharedAcaEnvironmentSpec
  SharedNonAgentApimSpec
  ContainerRegistryGovernanceSpec
  HorizonDbSpec
  SharedPlatformOutputs
} from './types.bicep'

import {
  resolveRegionShort
  cafResourceName
} from './functions.bicep'

@description('Azure region for the platform Resource Group and regional resources.')
param location string = 'eastus2'

@description('Optional explicit region short-code override; when empty, derived automatically from `location` (`eastus2` -> `eus2`).')
param locationShortOverride string = ''

@description('Short organization/unit prefix (e.g. coe).')
@minLength(2)
@maxLength(8)
param orgPrefix string = 'coe'

@description('Shared platform workload token (defaults to `ai-platform`).')
@minLength(2)
@maxLength(16)
param platformName string = 'ai-platform'

@description('CAF environment suffix.')
@allowed([
  'dev'
  'uat'
  'prd'
])
param environmentName string

@description('Optional explicit Resource Group name override; defaults to rg-<org>-<platform>-<env>-<region>.')
param resourceGroupName string = ''

@description('Mandatory governance & provenance tags.')
param governanceTags GovernanceTags

@description('Deploy-time UTC stamp.')
param dateModified string = utcNow('yyyy-MM-ddTHH:mm:ssZ')

@description('Operator or OIDC identity email stamping ModifiedBy.')
param modifiedBy string = 'github-oidc@example.org'

@description('Platform Connectivity references (RG #1 / Central Hub).')
param network SharedNetworkFoundationRefs

@description('Append a deterministic 5-character hash suffix to the shared Container Registry name.')
param useDeterministicRegistryHash bool = false

@description('Optional ACR repository governance and OIDC publishers. Legacy registry permissions are preserved by default.')
param containerRegistryGovernance ContainerRegistryGovernanceSpec = {}

@description('Enable stateful CanNotDelete resource locks.')
param enableStatefulDeleteLocks bool = (environmentName == 'prd')

@description('Log Analytics retention in days.')
@minValue(30)
@maxValue(730)
param logRetentionInDays int = (environmentName == 'prd' ? 90 : 30)

@description('Daily Log Analytics ingestion cap in GB (-1 for uncapped).')
param logDailyQuotaGb int = (environmentName == 'prd' ? 20 : 5)

@description('Disable shared-key/local authentication on the Log Analytics workspace.')
param disableWorkspaceLocalAuth bool = false

@description('Public network access for Log Analytics ingestion.')
@allowed([
  'Enabled'
  'Disabled'
])
param workspacePublicNetworkAccessForIngestion string = 'Enabled'

@description('Public network access for Log Analytics queries.')
@allowed([
  'Enabled'
  'Disabled'
])
param workspacePublicNetworkAccessForQuery string = 'Enabled'

@description('Optional governed telemetry export sink.')
param telemetryExport TelemetryExportSinkSpec?

@description('Shared internal Container Apps Environment, enabled by default with zone redundancy in prd; set `enabled: false` only when product stamps deploy isolated environments.')
param sharedAcaEnvironment SharedAcaEnvironmentSpec = {
  enabled: true
  zoneRedundant: (environmentName == 'prd')
}

@description('Optional shared API Management gateway for non-agent REST APIs and private regulated MCP endpoints.')
param nonAgentApim SharedNonAgentApimSpec?

@description('Optional private-only Azure HorizonDB cluster (null = disabled).')
param horizonDb HorizonDbSpec?

@description('Optional explicit AI Gateway base URL.')
param explicitSharedAiGatewayUrl string = ''

@description('Monthly platform Resource Group budget in USD (80% and 100% actual-spend alerts).')
@minValue(50)
param monthlyBudgetAmountUsd int = 2000

@description('Budget start date (ISO-8601 first-of-month; defaults dynamically to the current UTC month).')
param budgetStartDate string = '${utcNow('yyyy-MM')}-01T00:00:00Z'

@description('Alert notification email addresses for 80% and 100% actual-spend thresholds.')
param budgetContactEmails string[] = []

var locationShort = resolveRegionShort(location, locationShortOverride)
var resolvedRgName = !empty(resourceGroupName)
  ? resourceGroupName
  : cafResourceName('rg', orgPrefix, platformName, environmentName, locationShort)

var rgTags = union(governanceTags, {
  DateModified: dateModified
  ModifiedBy: modifiedBy
})

resource platformRg 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: resolvedRgName
  location: location
  tags: rgTags
}

@nullIfNotFound()
resource existingRgBudget 'Microsoft.Consumption/budgets@2026-06-01' existing = {
  scope: platformRg
  name: 'budget-${resolvedRgName}'
}

module rgBudget 'br/public:avm/res/consumption/budget/rg-scope:0.1.0' = if (!empty(budgetContactEmails)) {
  scope: platformRg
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

module platform './resources.bicep' = {
  scope: platformRg
  params: {
    location: location
    locationShortOverride: locationShortOverride
    orgPrefix: orgPrefix
    platformName: platformName
    environmentName: environmentName
    governanceTags: governanceTags
    dateModified: dateModified
    modifiedBy: modifiedBy
    network: network
    useDeterministicRegistryHash: useDeterministicRegistryHash
    containerRegistryGovernance: containerRegistryGovernance
    enableStatefulDeleteLocks: enableStatefulDeleteLocks
    logRetentionInDays: logRetentionInDays
    logDailyQuotaGb: logDailyQuotaGb
    disableWorkspaceLocalAuth: disableWorkspaceLocalAuth
    workspacePublicNetworkAccessForIngestion: workspacePublicNetworkAccessForIngestion
    workspacePublicNetworkAccessForQuery: workspacePublicNetworkAccessForQuery
    telemetryExport: telemetryExport
    sharedAcaEnvironment: sharedAcaEnvironment
    nonAgentApim: nonAgentApim
    horizonDb: horizonDb
    explicitSharedAiGatewayUrl: explicitSharedAiGatewayUrl
  }
}

output resourceGroupName string = platformRg.name
output logAnalyticsWorkspaceResourceId string = platform.outputs.logAnalyticsWorkspaceResourceId
output containerRegistryResourceId string = platform.outputs.containerRegistryResourceId
output containerRegistryLoginServer string = platform.outputs.containerRegistryLoginServer
output telemetrySinkStorageAccountResourceId string = platform.outputs.telemetrySinkStorageAccountResourceId
output sharedPlatformRefs SharedPlatformOutputs = platform.outputs.sharedPlatformRefs
