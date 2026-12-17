targetScope = 'subscription'

import {
  AcaJobRunnerSpec
  ApnHostedRunnerSpec
  CarvedRunnerSubnetSpec
  CreatedRunnerVnetSpec
  GovernanceTags
  RunnerStampOutputs
  WorkflowOidcSpec
} from './types.bicep'
import { cafResourceName, resolveRegionShort } from './functions.bicep'
param location string = deployment().location
param locationShortOverride string = ''
param orgPrefix string
param workloadName string = 'runners'
param environmentName 'dev' | 'uat' | 'prd'
param governanceTags GovernanceTags
param dateModified string
param modifiedBy string
param runnerMode 'apnHosted' | 'acaJob' = 'apnHosted'
param runnerSubnetResourceId string = ''
param carveRunnerSubnet CarvedRunnerSubnetSpec?
param createRunnerVnet CreatedRunnerVnetSpec?
param apnHosted ApnHostedRunnerSpec?
param acaJob AcaJobRunnerSpec?
param workflowOidc WorkflowOidcSpec?
param enableStatefulDeleteLocks bool = environmentName == 'prd'
param budgetContactEmails string[] = []
@minValue(1)
param monthlyBudgetAmount int = 1000
param budgetStartDate string = '${utcNow('yyyy-MM')}-01T00:00:00Z'
@description('Optional explicit Resource Group name override; defaults to rg-<org>-<workload>-<env>-<region>.')
param resourceGroupName string = ''
var regionShort = resolveRegionShort(location, locationShortOverride)
var customRgName = trim(resourceGroupName)
var rgName = empty(customRgName)
  ? cafResourceName('rg', orgPrefix, workloadName, environmentName, regionShort)
  : customRgName
var budgetName = 'budget-${rgName}'
resource runnerRg 'Microsoft.Resources/resourceGroups@2025-04-01' = {
  name: rgName
  location: location
  tags: union(governanceTags, { DateModified: dateModified, ModifiedBy: modifiedBy })
}

@nullIfNotFound()
resource existingRgBudget 'Microsoft.Consumption/budgets@2026-06-01' existing = {
  scope: runnerRg
  name: budgetName
}
module rgBudget 'br/public:avm/res/consumption/budget/rg-scope:0.1.0' = if (!empty(budgetContactEmails)) {
  scope: runnerRg
  params: {
    name: budgetName
    amount: monthlyBudgetAmount
    startDate: existingRgBudget.?properties.timePeriod.startDate ?? budgetStartDate
    operator: 'GreaterThanOrEqualTo'
    thresholds: [80, 100]
    contactEmails: budgetContactEmails
    enableTelemetry: false
  }
}
module runners './resources.bicep' = {
  scope: runnerRg
  params: {
    location: location
    locationShortOverride: locationShortOverride
    orgPrefix: orgPrefix
    workloadName: workloadName
    environmentName: environmentName
    governanceTags: governanceTags
    dateModified: dateModified
    modifiedBy: modifiedBy
    runnerMode: runnerMode
    runnerSubnetResourceId: runnerSubnetResourceId
    carveRunnerSubnet: carveRunnerSubnet
    createRunnerVnet: createRunnerVnet
    apnHosted: apnHosted
    acaJob: acaJob
    workflowOidc: workflowOidc
    enableStatefulDeleteLocks: enableStatefulDeleteLocks
  }
}
output runnerStamp RunnerStampOutputs = runners.outputs.runnerStamp
