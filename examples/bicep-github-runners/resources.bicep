targetScope = 'resourceGroup'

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

param location string = resourceGroup().location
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
var businessId = apnHosted.?githubBusinessId ?? ''
var existingEnvironmentId = acaJob.?existingManagedEnvironmentResourceId ?? ''
var workspaceId = acaJob.?logAnalyticsWorkspaceResourceId ?? ''
var invalidDigits = filter(range(0, length(businessId)), idx => !contains('0123456789', substring(businessId, idx, 1)))
var isApnMode = runnerMode == 'apnHosted'
  ? (apnHosted != null && acaJob == null && !empty(businessId) && empty(invalidDigits)
      ? true
      : fail('apnHosted requires only the apnHosted spec with an ASCII decimal githubBusinessId.'))
  : (acaJob != null && apnHosted == null && (!empty(existingEnvironmentId) || !empty(workspaceId))
      ? false
      : fail('acaJob requires only the acaJob spec and an existing environment ID or Log Analytics workspace ID.'))
var networkModeCount = (empty(runnerSubnetResourceId) ? 0 : 1) + (carveRunnerSubnet == null ? 0 : 1) + (createRunnerVnet == null
  ? 0
  : 1)
var validNetworkMode = networkModeCount == 1
  ? true
  : fail('Provide exactly one of runnerSubnetResourceId, carveRunnerSubnet, or createRunnerVnet.')
var shouldCarve = validNetworkMode && carveRunnerSubnet != null
var shouldCreateVnet = validNetworkMode && createRunnerVnet != null
var carvedPrefix = carveRunnerSubnet.?runnerSubnetPrefix ?? ''
var requestedVnetPrefix = trim(createRunnerVnet.?vnetAddressPrefix ?? '')
var vnetAddressPrefix = shouldCreateVnet && empty(requestedVnetPrefix)
  ? fail('createRunnerVnet.vnetAddressPrefix must not be empty.')
  : requestedVnetPrefix
var requestedSubnetPrefix = trim(createRunnerVnet.?runnerSubnetPrefix ?? '')
var createdSubnetPrefix = shouldCreateVnet && empty(requestedSubnetPrefix)
  ? fail('createRunnerVnet.runnerSubnetPrefix must not be empty.')
  : requestedSubnetPrefix
var runnerSubnetPrefix = shouldCreateVnet
  ? (parseCidr(createdSubnetPrefix).cidr >= parseCidr(vnetAddressPrefix).cidr && parseCidr('${parseCidr(createdSubnetPrefix).network}/${parseCidr(vnetAddressPrefix).cidr}').network == parseCidr(vnetAddressPrefix).network
      ? createdSubnetPrefix
      : fail('createRunnerVnet.runnerSubnetPrefix must be contained within vnetAddressPrefix.'))
  : (shouldCarve && empty(trim(carvedPrefix))
      ? fail('carveRunnerSubnet.runnerSubnetPrefix must not be empty.')
      : carvedPrefix)
var createEnvironment = !isApnMode && empty(existingEnvironmentId)
var keyUrl = acaJob.?githubAppKeyVaultSecretUrl ?? ''
var deployJob = !isApnMode && !empty(keyUrl)
var regionShort = resolveRegionShort(location, locationShortOverride)
var tags = union(governanceTags, { DateModified: dateModified, ModifiedBy: modifiedBy })
var configuredNsgId = shouldCreateVnet
  ? (createRunnerVnet.?networkSecurityGroupResourceId ?? '')
  : (carveRunnerSubnet.?networkSecurityGroupResourceId ?? '')
var acaInboundRules = createEnvironment
  ? [
      {
        name: 'AllowAzureLoadBalancerProbeInBound'
        properties: {
          priority: 100
          direction: 'Inbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: 'AzureLoadBalancer'
          sourcePortRange: '*'
          destinationAddressPrefix: 'VirtualNetwork'
          destinationPortRange: '30000-32767'
        }
      }
      {
        name: 'AllowAcaInfraSubnetInBound'
        properties: {
          priority: 110
          direction: 'Inbound'
          access: 'Allow'
          protocol: '*'
          sourceAddressPrefix: runnerSubnetPrefix
          sourcePortRange: '*'
          destinationAddressPrefix: runnerSubnetPrefix
          destinationPortRange: '*'
        }
      }
    ]
  : []
resource runnerNsg 'Microsoft.Network/networkSecurityGroups@2025-05-01' = if ((shouldCarve || shouldCreateVnet) && empty(configuredNsgId)) {
  name: cafResourceName('nsg', orgPrefix, workloadName, environmentName, regionShort)
  location: location
  tags: tags
  properties: {
    securityRules: [
      ...acaInboundRules
      {
        name: 'DenyAllInBound'
        properties: {
          priority: 4096
          direction: 'Inbound'
          access: 'Deny'
          protocol: '*'
          sourceAddressPrefix: '*'
          sourcePortRange: '*'
          destinationAddressPrefix: '*'
          destinationPortRange: '*'
        }
      }
    ]
  }
}
var effectiveNsgId = empty(configuredNsgId) ? runnerNsg.id : configuredNsgId
module carve './modules/spoke-subnets.bicep' = if (shouldCarve) {
  scope: resourceGroup(carveRunnerSubnet.?vnetResourceGroupName ?? resourceGroup().name)
  params: {
    vnetName: carveRunnerSubnet.?vnetName ?? ''
    subnetName: carveRunnerSubnet.?runnerSubnetName ?? 'snet-runners-${environmentName}'
    subnetPrefix: runnerSubnetPrefix
    delegation: isApnMode ? 'GitHub.Network/networkSettings' : (createEnvironment ? 'Microsoft.App/environments' : '')
    networkSecurityGroupResourceId: effectiveNsgId
    routeTableResourceId: carveRunnerSubnet.?routeTableResourceId ?? ''
  }
}
var configuredFirewallIp = trim(createRunnerVnet.?firewallNextHopIpAddress ?? '')
var configuredRouteTableId = trim(createRunnerVnet.?routeTableResourceId ?? '')
var firewallNextHopIp = !empty(configuredFirewallIp) && !empty(configuredRouteTableId)
  ? fail('Specify at most one of firewallNextHopIpAddress or routeTableResourceId in createRunnerVnet.')
  : configuredFirewallIp
resource runnerRouteTable 'Microsoft.Network/routeTables@2025-05-01' = if (shouldCreateVnet && !empty(firewallNextHopIp)) {
  name: cafResourceName('rt', orgPrefix, workloadName, environmentName, regionShort)
  location: location
  tags: tags
  properties: {
    disableBgpRoutePropagation: false
    routes: [
      {
        name: 'DefaultToHubFirewall'
        properties: {
          addressPrefix: '0.0.0.0/0'
          nextHopType: 'VirtualAppliance'
          nextHopIpAddress: firewallNextHopIp
        }
      }
    ]
  }
}
var effectiveRouteTableId = !empty(firewallNextHopIp)
  ? runnerRouteTable.id
  : (empty(configuredRouteTableId) ? null : configuredRouteTableId)
var createdSubnetName = createRunnerVnet.?runnerSubnetName ?? 'snet-runners-${environmentName}'
var hubPeering = createRunnerVnet.?hubPeering
module createdVnet 'br/public:avm/res/network/virtual-network:0.10.2' = if (shouldCreateVnet) {
  params: {
    name: createRunnerVnet.?vnetName ?? cafResourceName('vnet', orgPrefix, workloadName, environmentName, regionShort)
    location: location
    tags: tags
    enableTelemetry: false
    addressPrefixes: [vnetAddressPrefix]
    dnsServers: createRunnerVnet.?dnsServers
    lock: enableStatefulDeleteLocks ? { kind: 'CanNotDelete' } : null
    peerings: hubPeering == null
      ? []
      : [
          {
            name: 'to-hub'
            remoteVirtualNetworkResourceId: hubPeering.?hubVirtualNetworkResourceId ?? ''
            allowForwardedTraffic: hubPeering.?allowForwardedTraffic ?? false
            useRemoteGateways: hubPeering.?useRemoteGateways ?? false
            remotePeeringEnabled: hubPeering.?remotePeeringEnabled ?? false
            remotePeeringAllowGatewayTransit: hubPeering.?useRemoteGateways ?? false
          }
        ]
    subnets: [
      {
        name: createdSubnetName
        addressPrefix: runnerSubnetPrefix
        delegation: isApnMode
          ? 'GitHub.Network/networkSettings'
          : (createEnvironment ? 'Microsoft.App/environments' : null)
        privateEndpointNetworkPolicies: 'Enabled'
        defaultOutboundAccess: false
        networkSecurityGroupResourceId: effectiveNsgId
        routeTableResourceId: effectiveRouteTableId
      }
    ]
  }
}
var runnerVnetId = createdVnet.?outputs.resourceId ?? ''
var effectiveRunnerSubnetId = shouldCreateVnet
  ? '${runnerVnetId}/subnets/${createdSubnetName}'
  : (shouldCarve ? (carve.?outputs.resourceId ?? '') : runnerSubnetResourceId)
var defaultSettingsName = cafResourceName('ghns', orgPrefix, workloadName, environmentName, regionShort)
var resolvedNetworkSettingsName = apnHosted.?networkSettingsName ?? defaultSettingsName

@nullIfNotFound()
resource existingNetworkSettings 'GitHub.Network/networkSettings@2024-04-02' existing = if (isApnMode) {
  name: resolvedNetworkSettingsName
}
var githubIdTag = existingNetworkSettings.?tags.?GitHubId ?? ''
// Tracked resource tags require a start-time value; pass the runtime tag read across a module boundary.
module networkSettings './modules/apn-network-settings.bicep' = if (isApnMode) {
  params: {
    name: resolvedNetworkSettingsName
    location: location
    baseTags: tags
    existingGitHubId: githubIdTag
    businessId: businessId
    subnetId: effectiveRunnerSubnetId
    enableLock: enableStatefulDeleteLocks
  }
}
var uamiName = cafResourceName('id', orgPrefix, workloadName, environmentName, regionShort)
module runnerUami 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = if (!isApnMode) {
  params: {
    name: uamiName
    location: location
    tags: tags
    enableTelemetry: false
  }
}
func invalidGithubSegment(value string) bool =>
  empty(value) || contains(value, '/') || contains(value, ',') || !empty(filter(
    range(0, length(value)),
    i => empty(trim(substring(value, i, 1)))
  ))

func invalidOidcEnvironment(value string) bool =>
  empty(value) || !empty(filter(
    range(0, length(value)),
    i => !contains('abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-', substring(value, i, 1))
  ))

@sealed()
type WorkflowCredential = {
  issuer: string
  audiences: string[]
  name: string
  subject: string
}

func workflowCredentials(org string, repositories string[], environments string[]) WorkflowCredential[] =>
  flatten(map(
    repositories,
    repo =>
      map(environments, envName => {
        issuer: 'https://token.actions.githubusercontent.com'
        audiences: ['api://AzureADTokenExchange']
        name: 'gh-${uniqueString(toLower(org), toLower(repo), toLower(envName))}'
        subject: 'repo:${org}/${repo}:environment:${envName}'
      })
  ))

var oidcOrg = workflowOidc.?githubOrganization ?? ''
var oidcRepos = workflowOidc.?repositories ?? []
var previewEnvironments = workflowOidc.?previewEnvironments ?? ['dev-pilot', 'dev', 'uat', 'prd']
var applyEnvironments = workflowOidc.?applyEnvironments ?? ['dev-pilot-apply', 'dev-apply', 'uat-apply', 'prd-apply']
var repoKeys = map(oidcRepos, repo => toLower(repo))
var oidcEnvironments = concat(previewEnvironments, applyEnvironments)
var environmentKeys = map(oidcEnvironments, envName => toLower(envName))
var planUamiName = workflowOidc.?planManagedIdentityName ?? cafResourceName(
  'id',
  orgPrefix,
  '${workloadName}-plan',
  environmentName,
  regionShort
)
var applyUamiName = workflowOidc.?applyManagedIdentityName ?? cafResourceName(
  'id',
  orgPrefix,
  '${workloadName}-apply',
  environmentName,
  regionShort
)
var identityNames = isApnMode
  ? [toLower(planUamiName), toLower(applyUamiName)]
  : [toLower(planUamiName), toLower(applyUamiName), toLower(uamiName)]
var deployWorkflowOidc = workflowOidc == null
  ? false
  : invalidGithubSegment(oidcOrg)
      ? fail('workflowOidc.githubOrganization must be non-empty and contain no slash, comma, or whitespace.')
      : !empty(filter(oidcRepos, repo => invalidGithubSegment(repo) || contains(['.', '..'], repo))) || length(union(
            repoKeys,
            []
          )) != length(repoKeys)
          ? fail('workflowOidc.repositories must contain unique repository basenames.')
          : !empty(filter(oidcEnvironments, envName => invalidOidcEnvironment(envName))) || length(union(
                environmentKeys,
                []
              )) != length(environmentKeys)
              ? fail('workflowOidc environments must use only letters, digits, underscores, and hyphens, with no duplicates or overlap between preview and apply.')
              : length(union(identityNames, [])) != length(identityNames) ? fail('workflowOidc requires distinct Plan, Apply, and ACA runner identity names.') : true

module planOidcUami 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = if (deployWorkflowOidc) {
  params: {
    name: planUamiName
    location: location
    tags: tags
    enableTelemetry: false
    federatedIdentityCredentials: workflowCredentials(oidcOrg, oidcRepos, previewEnvironments)
  }
}
module applyOidcUami 'br/public:avm/res/managed-identity/user-assigned-identity:0.6.0' = if (deployWorkflowOidc) {
  params: {
    name: applyUamiName
    location: location
    tags: tags
    enableTelemetry: false
    federatedIdentityCredentials: workflowCredentials(oidcOrg, oidcRepos, applyEnvironments)
  }
}

var rawAcrId = acaJob.?containerRegistryResourceId ?? ''
var acr = split(rawAcrId, '/')
var hasAcr = !isApnMode && !empty(rawAcrId)
var acrIdValid = !hasAcr || (length(acr) == 9 && toLower(acr[1]) == 'subscriptions' && toLower(acr[3]) == 'resourcegroups' && toLower(acr[5]) == 'providers' && toLower('${acr[6]}/${acr[7]}') == 'microsoft.containerregistry/registries')
var grantAcrPull = acrIdValid ? hasAcr : fail('containerRegistryResourceId must be an ACR ARM resource ID.')
var acrSubscription = grantAcrPull ? acr[2] : subscription().subscriptionId
var acrResourceGroup = grantAcrPull ? acr[4] : resourceGroup().name
var acrPullRole = '/subscriptions/${acrSubscription}/providers/Microsoft.Authorization/roleDefinitions/7f951dda-4ed3-4680-a7ca-43fe172d538d'
module acrPull 'br/public:avm/ptn/authorization/resource-role-assignment:0.1.2' = if (grantAcrPull) {
  scope: resourceGroup(acrSubscription, acrResourceGroup)
  params: {
    resourceId: rawAcrId
    name: guid(rawAcrId, resourceId('Microsoft.ManagedIdentity/userAssignedIdentities', uamiName), acrPullRole)
    roleDefinitionId: acrPullRole
    roleName: 'AcrPull'
    principalId: runnerUami.?outputs.principalId ?? ''
    principalType: 'ServicePrincipal'
    enableTelemetry: false
  }
}
module acaEnvironment 'br/public:avm/res/app/managed-environment:0.17.1' = if (createEnvironment) {
  params: {
    name: cafResourceName('cae', orgPrefix, workloadName, environmentName, regionShort)
    location: location
    tags: tags
    enableTelemetry: false
    internal: true
    publicNetworkAccess: 'Disabled'
    zoneRedundant: environmentName == 'prd'
    infrastructureSubnetResourceId: effectiveRunnerSubnetId
    workloadProfiles: [{ name: 'Consumption', workloadProfileType: 'Consumption' }]
    appLogsConfiguration: {
      destination: 'azure-monitor'
    }
    diagnosticSettings: [
      {
        workspaceResourceId: workspaceId
        logAnalyticsDestinationType: 'Dedicated'
        logCategoriesAndGroups: [
          { category: 'ContainerAppConsoleLogs' }
          { category: 'ContainerAppSystemLogs' }
        ]
        metricCategories: [
          { category: 'AllMetrics' }
        ]
      }
    ]
  }
}
var environmentId = createEnvironment ? (acaEnvironment.?outputs.resourceId ?? '') : existingEnvironmentId
var uamiId = runnerUami.?outputs.resourceId ?? ''
var keyName = 'github-app-private-key'
var repos = acaJob.?scalerRepositories ?? []
var badRepos = filter(repos, repo => empty(trim(repo)) || contains(repo, ',') || contains(repo, '/'))
var labels = join(acaJob.?runnerLabels ?? ['self-hosted', 'aca-runner', 'linux', 'x64'], ',')
var acrLoginServerSuffix = environment().suffixes.acrLoginServer
var defaultRegistry = grantAcrPull
  ? '${acr[8]}${startsWith(acrLoginServerSuffix, '.') ? '' : '.'}${acrLoginServerSuffix}'
  : ''
var registryServer = acaJob.?containerRegistryServer ?? defaultRegistry
var githubOrg = acaJob.?githubOrganization ?? ''
var appId = acaJob.?githubAppId ?? ''
var installationId = acaJob.?githubAppInstallationId ?? ''
module runnerJob 'br/public:avm/res/app/job:0.7.2' = if (deployJob) {
  params: {
    name: cafResourceName('caj', orgPrefix, workloadName, environmentName, regionShort)
    location: location
    tags: tags
    enableTelemetry: false
    environmentResourceId: environmentId
    workloadProfileName: createEnvironment ? 'Consumption' : null
    triggerType: 'Event'
    replicaRetryLimit: 0
    replicaTimeout: acaJob.?replicaTimeoutSeconds ?? 3600
    managedIdentities: { userAssignedResourceIds: [uamiId] }
    registries: empty(registryServer) ? [] : [{ server: registryServer, identity: uamiId }]
    secrets: [{ name: keyName, keyVaultUrl: keyUrl, identity: uamiId }]
    containers: [
      {
        name: 'runner'
        image: acaJob.?runnerImage ?? ''
        resources: { cpu: acaJob.?cpu ?? '2.0', memory: acaJob.?memory ?? '4Gi' }
        env: [
          { name: 'EPHEMERAL', value: '1' }
          { name: 'DISABLE_AUTO_UPDATE', value: '1' }
          { name: 'RUNNER_SCOPE', value: 'org' }
          { name: 'ORG_NAME', value: githubOrg }
          { name: 'RUNNER_GROUP', value: acaJob.?runnerGroupName ?? 'Default' }
          { name: 'LABELS', value: labels }
          { name: 'GITHUB_APP_ID', value: appId }
          { name: 'GITHUB_APP_INSTALLATION_ID', value: installationId }
          { name: 'GITHUB_APP_PRIVATE_KEY', secretRef: keyName }
        ]
      }
    ]
    eventTriggerConfig: {
      parallelism: 1
      replicaCompletionCount: 1
      scale: {
        minExecutions: 0
        maxExecutions: acaJob.?maxExecutions ?? 10
        pollingInterval: acaJob.?pollingIntervalSeconds ?? 30
        rules: [
          {
            name: 'github-runner'
            type: 'github-runner'
            metadata: {
              githubApiURL: 'https://api.github.com'
              owner: githubOrg
              runnerScope: 'org'
              repos: empty(badRepos) ? join(repos, ',') : fail('scalerRepositories must contain repository basenames.')
              applicationID: appId
              installationID: installationId
              labels: labels
              noDefaultLabels: 'true'
            }
            auth: [{ secretRef: keyName, triggerParameter: 'appKey' }]
          }
        ]
      }
    }
  }
  dependsOn: [acrPull]
}
output runnerStamp RunnerStampOutputs = {
  runnerMode: runnerMode
  runnerVnetResourceId: runnerVnetId
  runnerSubnetResourceId: effectiveRunnerSubnetId
  githubNetworkSettingsResourceId: isApnMode ? (networkSettings.?outputs.resourceId ?? '') : ''
  githubNetworkSettingsId: isApnMode ? (networkSettings.?outputs.githubId ?? '') : ''
  runnerManagedIdentityResourceId: isApnMode ? '' : uamiId
  runnerManagedIdentityPrincipalId: isApnMode ? '' : (runnerUami.?outputs.principalId ?? '')
  planManagedIdentityResourceId: planOidcUami.?outputs.resourceId ?? ''
  planManagedIdentityClientId: planOidcUami.?outputs.clientId ?? ''
  planManagedIdentityPrincipalId: planOidcUami.?outputs.principalId ?? ''
  applyManagedIdentityResourceId: applyOidcUami.?outputs.resourceId ?? ''
  applyManagedIdentityClientId: applyOidcUami.?outputs.clientId ?? ''
  applyManagedIdentityPrincipalId: applyOidcUami.?outputs.principalId ?? ''
  containerAppsEnvironmentResourceId: environmentId
  containerAppsJobResourceId: deployJob ? (runnerJob.?outputs.resourceId ?? '') : ''
}
