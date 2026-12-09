@export()
var cafRegionShortMap { *: string } = {
  eastus: 'eus'
  eastus2: 'eus2'
  centralus: 'cus'
  northcentralus: 'ncus'
  southcentralus: 'scus'
  westus: 'wus'
  westus2: 'wus2'
  westus3: 'wus3'
}
@export()
func resolveRegionShort(location string, overrideShort string) string =>
  empty(overrideShort) ? (cafRegionShortMap[?toLower(location)] ?? toLower(location)) : toLower(overrideShort)
@export()
func cafResourceName(prefix string, org string, workload string, env string, regionShort string) string =>
  toLower('${prefix}-${org}-${workload}-${env}-${regionShort}')
@export()
func buildConventionSpokeRunnerSubnetId(
  spokeSubscriptionId string,
  orgPrefix string,
  environmentName string,
  location string
) string =>
  '/subscriptions/${spokeSubscriptionId}/resourceGroups/${cafResourceName('rg', orgPrefix, 'network', environmentName, resolveRegionShort(location, ''))}/providers/Microsoft.Network/virtualNetworks/${cafResourceName('vnet', orgPrefix, 'spoke', environmentName, resolveRegionShort(location, ''))}/subnets/snet-runners-${environmentName}'
@export()
var exampleGovernanceTags { *: string } = {
  'Department Name': 'Platform Engineering'
  CostCenter: 'example'
  ApplicationName: 'Private GitHub Runners'
  Owner: 'platform@example.org'
  Maintainer: 'platform@example.org'
  CreatedBy: 'platform@example.org'
  DateCreated: '2026-12-08'
  DataClassification: 'ReviewRequired'
  DeployedByRepo: 'example-org/platform-infra'
}
