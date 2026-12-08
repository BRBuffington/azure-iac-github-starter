// main.bicep — Subscription-Scoped Functional Foundry Hub Stamp
// Deploys `rg-<org>-<hubName>-<env>-<region>` + optional 80%/100% RG budget
// (`az stack sub create`) and invokes `resources.bicep` (`agentHub` or `gatewayHub`).
// When Resource Group creation is centrally managed on Day 1, deploy
// `resources.bicep` directly into the pre-created RG via `az stack group create`.

targetScope = 'subscription'

import {
  GovernanceTags
  HubNetworkFoundationRefs
  SharedObservabilityRefs
  HubModelDeploymentSpec
  SharedAgentStoresSpec
  FoundryHubOutputs
} from './types.bicep'

import {
  resolveRegionShort
  cafResourceName
} from './functions.bicep'

@description('Azure region for the Hub Resource Group and regional resources.')
param location string = 'eastus2'

@description('Optional explicit region short-code override; when empty, derived automatically from `location` (`eastus2` -> `eus2`).')
param locationShortOverride string = ''

@description('Short organization/unit prefix (e.g. coe).')
@minLength(2)
@maxLength(8)
param orgPrefix string = 'coe'

@description('Functional hub identifier (e.g. `ai-hub01`, `ai-gw01`).')
@minLength(2)
@maxLength(16)
param hubName string = 'ai-hub01'

@description('CAF environment suffix.')
@allowed([
  'dev'
  'uat'
  'prd'
])
param environmentName string

@description('Hub operating mode (`agentHub` or `gatewayHub`).')
param hubMode ('agentHub' | 'gatewayHub') = 'agentHub'

@description('Optional explicit Resource Group name override; defaults to rg-<org>-<hubName>-<env>-<region>.')
param resourceGroupName string = ''

@description('Mandatory governance & provenance tags.')
param governanceTags GovernanceTags

@description('Deploy-time UTC stamp.')
param dateModified string = utcNow('yyyy-MM-ddTHH:mm:ssZ')

@description('Operator or OIDC identity email stamping ModifiedBy.')
param modifiedBy string = 'github-oidc@example.org'

@description('Platform Connectivity references (RG #1 / Central Hub).')
param network HubNetworkFoundationRefs

@description('Shared AI Platform observability references (RG #2).')
param sharedPlatform SharedObservabilityRefs

@description('Optional hub-level model deployments.')
param hubModels HubModelDeploymentSpec[] = []

@description('Shared Agent Service backing store settings when `hubMode == agentHub`.')
param sharedAgentStores SharedAgentStoresSpec?

@description('Enable stateful CanNotDelete resource locks.')
param enableStatefulDeleteLocks bool = (environmentName == 'prd')

@description('Monthly Hub Resource Group budget in USD (80% and 100% actual-spend alerts).')
@minValue(50)
param monthlyBudgetAmountUsd int = 3000

@description('Budget start date (ISO-8601 first-of-month; defaults dynamically to the current UTC month).')
param budgetStartDate string = '${utcNow('yyyy-MM')}-01T00:00:00Z'

@description('Alert notification email addresses for 80% and 100% actual-spend thresholds.')
param budgetContactEmails string[] = []

var locationShort = resolveRegionShort(location, locationShortOverride)
var resolvedRgName = !empty(resourceGroupName)
  ? resourceGroupName
  : cafResourceName('rg', orgPrefix, hubName, environmentName, locationShort)

var rgTags = union(governanceTags, {
  DateModified: dateModified
  ModifiedBy: modifiedBy
})

resource hubRg 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: resolvedRgName
  location: location
  tags: rgTags
}

@nullIfNotFound()
resource existingRgBudget 'Microsoft.Consumption/budgets@2026-06-01' existing = {
  scope: hubRg
  name: 'budget-${resolvedRgName}'
}

module rgBudget 'br/public:avm/res/consumption/budget/rg-scope:0.1.0' = if (!empty(budgetContactEmails)) {
  scope: hubRg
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

module hub './resources.bicep' = {
  scope: hubRg
  params: {
    location: location
    locationShortOverride: locationShortOverride
    orgPrefix: orgPrefix
    hubName: hubName
    environmentName: environmentName
    hubMode: hubMode
    governanceTags: governanceTags
    dateModified: dateModified
    modifiedBy: modifiedBy
    network: network
    sharedPlatform: sharedPlatform
    hubModels: hubModels
    sharedAgentStores: sharedAgentStores
    enableStatefulDeleteLocks: enableStatefulDeleteLocks
  }
}

output resourceGroupName string = hubRg.name
output foundryAccountResourceId string = hub.outputs.foundryAccountResourceId
output foundryHubRefs FoundryHubOutputs = hub.outputs.foundryHubRefs
