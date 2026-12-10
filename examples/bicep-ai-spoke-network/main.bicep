targetScope = 'subscription'

import { GovernanceTags, HubPeeringSpec, IpamAllocationSpec, SpokeNetworkOutputs, SpokeSubnetSpec } from './types.bicep'
import { cafResourceName, resolveRegionShort } from './functions.bicep'

param location string = deployment().location
param locationShortOverride string = ''
param orgPrefix string = 'coe'
param networkName string = 'network'
param environmentName 'dev' | 'uat' | 'prd'
param governanceTags GovernanceTags
param dateModified string = utcNow('yyyy-MM-ddTHH:mm:ssZ')
param modifiedBy string = 'github-oidc@example.org'
param addressPrefixes string[] = []
param ipamAllocation IpamAllocationSpec?
param subnets SpokeSubnetSpec[]
param dnsServers string[]?
param hubPeering HubPeeringSpec?
param enableStatefulDeleteLocks bool = environmentName == 'prd'
param workloadNetworkContributorPrincipalIds string[] = []
param budgetContactEmails string[] = []
@minValue(1)
param monthlyBudgetAmount int = 1000
param budgetStartDate string = '${utcNow('yyyy-MM')}-01T00:00:00Z'

var allTags = union(governanceTags, {
  DateModified: dateModified
  ModifiedBy: modifiedBy
})
var rgName = cafResourceName(
  'rg',
  orgPrefix,
  networkName,
  environmentName,
  resolveRegionShort(location, locationShortOverride)
)
var budgetName = 'budget-${rgName}'

resource networkRg 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: rgName
  location: location
  tags: allTags
}

@nullIfNotFound()
resource existingRgBudget 'Microsoft.Consumption/budgets@2026-06-01' existing = {
  scope: networkRg
  name: budgetName
}

module rgBudget 'br/public:avm/res/consumption/budget/rg-scope:0.1.0' = if (!empty(budgetContactEmails)) {
  scope: networkRg
  params: {
    name: budgetName
    amount: monthlyBudgetAmount
    startDate: existingRgBudget.?properties.timePeriod.startDate ?? budgetStartDate
    operator: 'GreaterThanOrEqualTo'
    thresholds: [
      80
      100
    ]
    contactEmails: budgetContactEmails
    enableTelemetry: false
  }
}

module spoke './resources.bicep' = {
  scope: networkRg
  params: {
    location: location
    locationShortOverride: locationShortOverride
    orgPrefix: orgPrefix
    networkName: networkName
    environmentName: environmentName
    governanceTags: governanceTags
    dateModified: dateModified
    modifiedBy: modifiedBy
    addressPrefixes: addressPrefixes
    ipamAllocation: ipamAllocation
    subnets: subnets
    dnsServers: dnsServers
    hubPeering: hubPeering
    enableStatefulDeleteLocks: enableStatefulDeleteLocks
    workloadNetworkContributorPrincipalIds: workloadNetworkContributorPrincipalIds
  }
}

output spokeNetwork SpokeNetworkOutputs = spoke.outputs.spokeNetwork
