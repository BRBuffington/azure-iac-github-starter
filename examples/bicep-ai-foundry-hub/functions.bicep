// functions.bicep — Exported CAF Region Map & Naming Functions for Foundry Hub Stamp
// Shared naming and resource-ID helpers imported by both `.bicep` templates
// and `configs/*.bicepparam` parameter files.

@export()
@description('Canonical Azure region -> CAF short-code lookup map. Set `location` once; never repeat `-eus2` across configs.')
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
@description('Resolves an Azure region (e.g. `eastus2`) to its CAF short token (`eus2`), with an optional explicit override.')
func resolveRegionShort(location string, overrideShort string) string =>
  !empty(overrideShort) ? toLower(overrideShort) : (cafRegionShortMap[?toLower(location)] ?? toLower(location))

@export()
@description('Composes a standard CAF hyphenated name: `<resourceAbbr>-<org>-<hub>-<env>-<regionShort>`.')
func cafResourceName(resourceAbbr string, orgPrefix string, hubName string, environmentName string, regionShort string) string =>
  toLower('${resourceAbbr}-${orgPrefix}-${hubName}-${environmentName}-${regionShort}')

@export()
@description('Composes a compact alphanumeric name (Storage) capped at `maxLen`, reserving 5 characters for the deterministic ARM hash suffix.')
func cafCompactUniqueName(
  prefix string,
  orgPrefix string,
  hubName string,
  environmentName string,
  regionShort string,
  uniqueSeed string,
  maxLen int
) string =>
  maxLen <= 5
    ? take(toLower(substring(uniqueString(uniqueSeed), 0, 5)), max(maxLen, 1))
    : '${take(toLower('${prefix}${replace(orgPrefix, '-', '')}${replace(hubName, '-', '')}${environmentName}${regionShort}'), maxLen - 5)}${toLower(substring(uniqueString(uniqueSeed), 0, 5))}'

#disable-diagnostics no-hardcoded-env-urls
@export()
@description('Derives the Hub Private Link DNS Zone resource IDs consumed by a Foundry Agent or Gateway Hub.')
func buildHubPrivateDnsZones(hubSubscriptionId string, hubDnsResourceGroup string) {
  blob: string
  cognitiveServices: string
  openAi: string
  aiServices: string
  search: string
  cosmosSql: string
} => {
  blob: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net'
  cognitiveServices: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.cognitiveservices.azure.com'
  openAi: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.openai.azure.com'
  aiServices: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.services.ai.azure.com'
  search: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.search.windows.net'
  cosmosSql: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.documents.azure.com'
}

@export()
@description('Derives convention-based Spoke Network (RG #1) and Shared AI Platform (RG #2) IDs from `spokeSubscriptionId` + `orgPrefix` + `hubName` + `environmentName` + `location`.')
func buildHubPlatformRefs(
  spokeSubscriptionId string,
  orgPrefix string,
  hubName string,
  environmentName string,
  location string
) {
  networkRg: string
  spokeVnetName: string
  peSubnetId: string
  agentSubnetId: string
  logAnalyticsWorkspaceId: string
} => {
  networkRg: 'rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}'
  spokeVnetName: 'vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}'
  peSubnetId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.Network/virtualNetworks/vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}/subnets/snet-pe-${environmentName}'
  agentSubnetId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.Network/virtualNetworks/vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}/subnets/snet-agent-${hubName}-${environmentName}'
  logAnalyticsWorkspaceId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-ai-platform-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.OperationalInsights/workspaces/log-${orgPrefix}-ai-platform-${environmentName}-${resolveRegionShort(location, '')}'
}
#restore-diagnostics no-hardcoded-env-urls
