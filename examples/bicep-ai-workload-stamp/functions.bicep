// functions.bicep — Exported CAF Region Map & Naming Functions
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
@description('Composes a standard CAF hyphenated name: `<resourceAbbr>-<org>-<workload>-<env>-<regionShort>`.')
func cafResourceName(
  resourceAbbr string,
  orgPrefix string,
  workloadName string,
  environmentName string,
  regionShort string
) string => toLower('${resourceAbbr}-${orgPrefix}-${workloadName}-${environmentName}-${regionShort}')

@export()
@description('Composes a compact alphanumeric name (Storage / Key Vault) capped at `maxLen` (for `maxLen >= 6`, reserves 5 characters for the deterministic ARM hash suffix).')
func cafCompactUniqueName(
  prefix string,
  orgPrefix string,
  workloadName string,
  environmentName string,
  regionShort string,
  uniqueSeed string,
  maxLen int
) string =>
  maxLen <= 5
    ? take(toLower(substring(uniqueString(uniqueSeed), 0, 5)), max(maxLen, 1))
    : '${take(toLower('${prefix}${replace(orgPrefix, '-', '')}${replace(workloadName, '-', '')}${environmentName}${regionShort}'), maxLen - 5)}${toLower(substring(uniqueString(uniqueSeed), 0, 5))}'

func normalizeAcaToken(workloadName string, roleSuffix string) string =>
  replace(toLower('ca-${replace(workloadName, '_', '-')}-${replace(roleSuffix, '_', '-')}'), '--', '-')

func trimTrailingHyphen(value string) string =>
  endsWith(value, '-') ? substring(value, 0, max(length(value) - 1, 0)) : value

@export()
@description('Composes a <= 32-character Azure Container App name from alphanumeric/hyphen tokens (`workloadName` + `roleSuffix`), reserving a 5-character deterministic hash suffix without trailing hyphens when truncated.')
func cafContainerAppName(
  workloadName string,
  roleSuffix string,
  environmentName string,
  regionShort string,
  uniqueSeed string
) string =>
  length(replace(
      '${normalizeAcaToken(workloadName, roleSuffix)}-${toLower(environmentName)}-${toLower(regionShort)}',
      '--',
      '-'
    )) <= 32
    ? replace(
        '${normalizeAcaToken(workloadName, roleSuffix)}-${toLower(environmentName)}-${toLower(regionShort)}',
        '--',
        '-'
      )
    : '${trimTrailingHyphen(take(normalizeAcaToken(workloadName, roleSuffix), 26))}-${toLower(substring(uniqueString(uniqueSeed), 0, 5))}'

// Canonical Azure Commercial Private Link DNS zone names & platform suffixes for `.bicepparam` defaults
// (`.bicepparam` files evaluate offline without `environment()`, so Sovereign-cloud adopters override in `.bicepparam`).
#disable-diagnostics no-hardcoded-env-urls
@export()
@description('Derives the 8 standard Hub Private Link DNS Zone resource IDs from 2 inputs (`hubSubId` + `hubDnsRg`), eliminating copy-pasted ARM ID strings in `.bicepparam`.')
func buildHubPrivateDnsZones(hubSubscriptionId string, hubDnsResourceGroup string) {
  keyVault: string
  blob: string
  cognitiveServices: string
  openAi: string
  aiServices: string
  postgres: string
  search: string
  cosmosSql: string
} => {
  keyVault: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.vaultcore.azure.net'
  blob: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net'
  cognitiveServices: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.cognitiveservices.azure.com'
  openAi: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.openai.azure.com'
  aiServices: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.services.ai.azure.com'
  postgres: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.postgres.database.azure.com'
  search: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.search.windows.net'
  cosmosSql: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.documents.azure.com'
}

@export()
@description('Derives convention-based Spoke Network (RG #1) and Shared AI Platform (RG #2) IDs from `spokeSubId` + `orgPrefix` + `env` + `location` so `.bicepparam` files stay DRY.')
func buildConventionPlatformIds(spokeSubscriptionId string, orgPrefix string, environmentName string, location string) {
  networkRg: string
  spokeVnetName: string
  peSubnetId: string
  acaSubnetId: string
  agentSubnetId: string
  postgresSubnetId: string
  platformRg: string
  logAnalyticsWorkspaceId: string
  sharedAcaEnvId: string
  containerRegistryResourceId: string
  containerRegistryLoginServer: string
  sharedAiGatewayUrl: string
} => {
  networkRg: 'rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}'
  spokeVnetName: 'vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}'
  peSubnetId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.Network/virtualNetworks/vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}/subnets/snet-pe-${environmentName}'
  acaSubnetId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.Network/virtualNetworks/vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}/subnets/snet-aca-${environmentName}'
  agentSubnetId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.Network/virtualNetworks/vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}/subnets/snet-agent-${environmentName}'
  postgresSubnetId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.Network/virtualNetworks/vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}/subnets/snet-psql-${environmentName}'
  platformRg: 'rg-${orgPrefix}-ai-platform-${environmentName}-${resolveRegionShort(location, '')}'
  logAnalyticsWorkspaceId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-ai-platform-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.OperationalInsights/workspaces/log-${orgPrefix}-ai-platform-${environmentName}-${resolveRegionShort(location, '')}'
  sharedAcaEnvId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-ai-platform-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.App/managedEnvironments/cae-${orgPrefix}-ai-platform-${environmentName}-${resolveRegionShort(location, '')}'
  containerRegistryResourceId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-ai-platform-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.ContainerRegistry/registries/${toLower('cr${replace(orgPrefix, '-', '')}platform${environmentName}${resolveRegionShort(location, '')}')}'
  containerRegistryLoginServer: toLower('cr${replace(orgPrefix, '-', '')}platform${environmentName}${resolveRegionShort(location, '')}.azurecr.io')
  sharedAiGatewayUrl: toLower('https://apim-${orgPrefix}-ai-gateway-${environmentName}-${resolveRegionShort(location, '')}.azure-api.net')
}

@export()
@description('Derives deterministic Shared Agent Hub (`examples/bicep-ai-foundry-hub`) resource IDs and endpoints from `spokeSubId` + `orgPrefix` + `hubName` + `env` + `location`.')
func buildConventionHubRefs(
  spokeSubscriptionId string,
  orgPrefix string,
  hubName string,
  environmentName string,
  location string
) {
  hubRg: string
  foundryAccountResourceId: string
  foundryEndpoint: string
  aiSearchResourceId: string
  cosmosDbResourceId: string
  agentStorageResourceId: string
  agentStorageBlobEndpoint: string
} => {
  hubRg: 'rg-${orgPrefix}-${hubName}-${environmentName}-${resolveRegionShort(location, '')}'
  foundryAccountResourceId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-${hubName}-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.CognitiveServices/accounts/${take(cafResourceName('aif', orgPrefix, hubName, environmentName, resolveRegionShort(location, '')), 58)}-${toLower(substring(uniqueString('${spokeSubscriptionId}/rg-${orgPrefix}-${hubName}-${environmentName}-${resolveRegionShort(location, '')}/${hubName}'), 0, 5))}'
  foundryEndpoint: 'https://${take(cafResourceName('aif', orgPrefix, hubName, environmentName, resolveRegionShort(location, '')), 58)}-${toLower(substring(uniqueString('${spokeSubscriptionId}/rg-${orgPrefix}-${hubName}-${environmentName}-${resolveRegionShort(location, '')}/${hubName}'), 0, 5))}.cognitiveservices.azure.com/'
  aiSearchResourceId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-${hubName}-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.Search/searchServices/${take(cafResourceName('srch', orgPrefix, hubName, environmentName, resolveRegionShort(location, '')), 54)}-${toLower(substring(uniqueString('${spokeSubscriptionId}/rg-${orgPrefix}-${hubName}-${environmentName}-${resolveRegionShort(location, '')}/${hubName}'), 0, 5))}'
  cosmosDbResourceId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-${hubName}-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.DocumentDB/databaseAccounts/${take(cafResourceName('cosno', orgPrefix, hubName, environmentName, resolveRegionShort(location, '')), 38)}-${toLower(substring(uniqueString('${spokeSubscriptionId}/rg-${orgPrefix}-${hubName}-${environmentName}-${resolveRegionShort(location, '')}/${hubName}'), 0, 5))}'
  agentStorageResourceId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-${hubName}-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.Storage/storageAccounts/${cafCompactUniqueName('st', orgPrefix, hubName, environmentName, resolveRegionShort(location, ''), '${spokeSubscriptionId}/rg-${orgPrefix}-${hubName}-${environmentName}-${resolveRegionShort(location, '')}/${hubName}', 24)}'
  agentStorageBlobEndpoint: 'https://${cafCompactUniqueName('st', orgPrefix, hubName, environmentName, resolveRegionShort(location, ''), '${spokeSubscriptionId}/rg-${orgPrefix}-${hubName}-${environmentName}-${resolveRegionShort(location, '')}/${hubName}', 24)}.blob.core.windows.net/'
}
#restore-diagnostics no-hardcoded-env-urls
