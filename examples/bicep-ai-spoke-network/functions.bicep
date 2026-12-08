import { SpokeSubnetSpec } from './types.bicep'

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
func derivePortfolioSubnets(supernetCidr string, environmentName string) SpokeSubnetSpec[] => [
  {
    name: 'snet-aca-${environmentName}'
    addressPrefix: cidrSubnet(supernetCidr, 23, 0)
    delegation: 'Microsoft.App/environments'
  }
  {
    name: 'snet-pe-${environmentName}'
    addressPrefix: cidrSubnet(supernetCidr, 23, 1)
    privateEndpointNetworkPolicies: 'Disabled'
  }
  {
    name: 'snet-agent-ai-hub01-${environmentName}'
    addressPrefix: cidrSubnet(supernetCidr, 24, 4)
    delegation: 'Microsoft.App/environments'
  }
  {
    name: 'snet-agent-ai-hub02-${environmentName}'
    addressPrefix: cidrSubnet(supernetCidr, 24, 5)
    delegation: 'Microsoft.App/environments'
  }
  {
    name: 'snet-runners-${environmentName}'
    addressPrefix: cidrSubnet(supernetCidr, 24, 6)
    delegation: 'GitHub.Network/networkSettings'
  }
  {
    name: 'snet-apim-${environmentName}'
    addressPrefix: cidrSubnet(supernetCidr, 26, 28)
  }
  {
    name: 'snet-psql-${environmentName}'
    addressPrefix: cidrSubnet(supernetCidr, 27, 58)
    delegation: 'Microsoft.DBforPostgreSQL/flexibleServers'
  }
]
