// functions.bicep — Exported CAF Region Map & Naming Functions for Shared AI Platform (RG #2)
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
@description('Composes a compact alphanumeric name (Storage / Container Registry) capped at `maxLen`, reserving 5 characters for the deterministic ARM hash suffix.')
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

@export()
@description('Composes the convention-aligned Container Registry name (`cr<org>platform<env><region>` when `useDeterministicHash` is false, or appends a 5-character hash suffix for global uniqueness).')
func cafSharedRegistryName(
  orgPrefix string,
  environmentName string,
  regionShort string,
  uniqueSeed string,
  useDeterministicHash bool
) string =>
  useDeterministicHash
    ? cafCompactUniqueName('cr', orgPrefix, 'platform', environmentName, regionShort, uniqueSeed, 50)
    : take(toLower('cr${replace(orgPrefix, '-', '')}platform${environmentName}${regionShort}'), 50)

#disable-diagnostics no-hardcoded-env-urls
@export()
@description('Derives the Hub Private Link DNS Zone resource IDs consumed by Shared AI Platform (RG #2) from `hubSubscriptionId` + `hubDnsResourceGroup`.')
func buildSharedHubPrivateDnsZones(hubSubscriptionId string, hubDnsResourceGroup string) {
  containerRegistry: string
  blob: string
  dfs: string
} => {
  containerRegistry: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.azurecr.io'
  blob: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net'
  dfs: '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.dfs.core.windows.net'
}

@export()
@description('Builds the regional Private Link DNS zone ID for an ACA Environment private endpoint.')
func buildRegionalAcaPrivateDnsZoneId(hubSubscriptionId string, hubDnsResourceGroup string, location string) string =>
  '/subscriptions/${hubSubscriptionId}/resourceGroups/${hubDnsResourceGroup}/providers/Microsoft.Network/privateDnsZones/privatelink.${toLower(location)}.azurecontainerapps.io'

@export()
@description('Derives convention-based Spoke Network (RG #1) subnet IDs from `spokeSubscriptionId` + `orgPrefix` + `environmentName` + `location`.')
func buildSharedSpokeRefs(spokeSubscriptionId string, orgPrefix string, environmentName string, location string) {
  networkRg: string
  spokeVnetName: string
  peSubnetId: string
  acaSubnetId: string
  apimSubnetId: string
} => {
  networkRg: 'rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}'
  spokeVnetName: 'vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}'
  peSubnetId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.Network/virtualNetworks/vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}/subnets/snet-pe-${environmentName}'
  acaSubnetId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.Network/virtualNetworks/vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}/subnets/snet-aca-${environmentName}'
  apimSubnetId: '/subscriptions/${spokeSubscriptionId}/resourceGroups/rg-${orgPrefix}-network-${environmentName}-${resolveRegionShort(location, '')}/providers/Microsoft.Network/virtualNetworks/vnet-${orgPrefix}-spoke-${environmentName}-${resolveRegionShort(location, '')}/subnets/snet-apim-${environmentName}'
}
#restore-diagnostics no-hardcoded-env-urls

@export()
func containsOnlyCharacters(value string, allowed string) bool =>
  !empty(value) && empty(reduce(
    range(0, length(allowed)),
    value,
    (rest, index) => replace(rest, substring(allowed, index, 1), '')
  ))

var lowerAlphaNumeric = 'abcdefghijklmnopqrstuvwxyz0123456789'

@export()
@description('Restricts all data actions of the ACR Repository Reader/Writer role to exact repository names.')
func acrRepositoryCondition(repositories string[]) string =>
  join(
    map(
      repositories,
      repo =>
        containsOnlyCharacters(repo, '${lowerAlphaNumeric}._-/')
          ? '(@Request[Microsoft.ContainerRegistry/registries/repositories:name] StringEqualsIgnoreCase \'${repo}\')'
          : fail('ACR repository names must contain only lower-case letters, digits, periods, underscores, hyphens or slashes.')
    ),
    ' OR '
  )

@export()
func acrPublisherSubject(organization string, repository string) string =>
  containsOnlyCharacters(toLower(organization), '${lowerAlphaNumeric}-') && containsOnlyCharacters(
      toLower(repository),
      '${lowerAlphaNumeric}._-'
    )
    ? 'repo:${organization}/${repository}:environment:acr-publish'
    : fail('Supply a GitHub organization and repository name without an OIDC subject, ref or path.')

@export()
func xmlEscape(value string) string =>
  replace(
    replace(replace(replace(replace(value, '&', '&amp;'), '<', '&lt;'), '>', '&gt;'), '"', '&quot;'),
    '\'',
    '&apos;'
  )

@export()
func mcpHttpsUrl(value string) string =>
  startsWith(value, 'https://') && !empty(split(value, '/')[?2] ?? '') && !contains(value, '?') && !contains(value, '#') && !contains(
      value,
      '{{'
    ) && !contains(value, '@')
    ? value
    : fail('Regulated MCP upstream URLs must be literal HTTPS endpoints without a query or fragment.')

@export()
func mcpEntraAudience(value string) string =>
  containsOnlyCharacters(toLower(value), '${lowerAlphaNumeric}:/._-')
    ? value
    : fail('Supply a literal Microsoft Entra application audience for the regulated MCP API.')

// Key Vault URI allowlist: validate the supplied secret destination without a live environment lookup.
#disable-next-line no-hardcoded-env-urls
var vaultDnsSuffixes = ['.vault.azure.net', '.vault.usgovcloudapi.net', '.vault.azure.cn']

func isVersionlessKeyVaultSecret(parts string[]) bool =>
  length(parts) == 5 && parts[?3] == 'secrets' && containsOnlyCharacters(
    toLower(parts[?4] ?? ''),
    '${lowerAlphaNumeric}-'
  ) && containsOnlyCharacters(toLower(parts[?2] ?? ''), '${lowerAlphaNumeric}.-') && !empty(filter(
    vaultDnsSuffixes,
    suffix => endsWith(toLower(parts[?2] ?? ''), suffix)
  ))

@export()
func versionlessKeyVaultSecretUri(value string) string =>
  isVersionlessKeyVaultSecret(split(value, '/'))
    ? mcpHttpsUrl(value)
    : fail('Supply a versionless Key Vault secret URI for the MCP OAuth Basic credential.')
