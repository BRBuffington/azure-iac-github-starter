targetScope = 'resourceGroup'

import { GovernanceTags, HubPeeringSpec, IpamAllocationSpec, SpokeNetworkOutputs, SpokeSubnetSpec } from './types.bicep'
import { cafResourceName, resolveRegionShort } from './functions.bicep'

param location string = resourceGroup().location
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

func poolAllocations(allocation IpamAllocationSpec?) { pool: { id: string }, numberOfIpAddresses: string }[]? =>
  allocation == null
    ? null
    : [
        {
          pool: { id: allocation.?poolResourceId ?? '' }
          numberOfIpAddresses: allocation.?numberOfIpAddresses ?? ''
        }
      ]

func normalizedNetwork(prefix string, bits int) string => parseCidr('${parseCidr(prefix).network}/${bits}').network

func sharesNetwork(prefix string, reserved string, bits int) bool =>
  normalizedNetwork(prefix, bits) == normalizedNetwork(reserved, bits)

func foundryReserved(prefix string) bool =>
  !contains(prefix, ':') && (sharesNetwork(prefix, '172.30.0.0/16', min(parseCidr(prefix).cidr, 16)) || sharesNetwork(
    prefix,
    '172.31.0.0/16',
    min(parseCidr(prefix).cidr, 16)
  ) || sharesNetwork(prefix, '192.168.0.0/24', min(parseCidr(prefix).cidr, 24)))

var allTags = union(governanceTags, {
  DateModified: dateModified
  ModifiedBy: modifiedBy
})
var validAddressMode = (empty(addressPrefixes) != (ipamAllocation == null))
  ? true
  : fail('Specify exactly one of addressPrefixes or ipamAllocation.')
var ipamMode = ipamAllocation != null
var invalidSubnetMode = filter(
  subnets,
  s =>
    ipamMode
      ? (s.?ipamAllocation == null || s.?addressPrefix != null)
      : (s.?ipamAllocation != null || empty(s.?addressPrefix ?? ''))
)
var reservedAgentSubnets = ipamMode
  ? []
  : filter(
      subnets,
      s =>
        contains(toLower(s.name), 'agent') && !empty(s.?addressPrefix ?? '') && foundryReserved(s.?addressPrefix ?? '')
    )
var validSubnets = !empty(invalidSubnetMode)
  ? fail('Every subnet must use the same allocation mode as the VNet.')
  : !empty(reservedAgentSubnets) ? fail('Agent subnet overlaps a Foundry-reserved CIDR.') : true
var regionShort = resolveRegionShort(location, locationShortOverride)
var vnetName = cafResourceName(
  'vnet',
  orgPrefix,
  networkName == 'network' ? 'spoke' : networkName,
  environmentName,
  regionShort
)

module baseline 'br/public:avm/res/network/network-security-group:0.5.4' = if (!empty(filter(
  subnets,
  s => s.?createDefaultDenyNsg ?? true
))) {
  params: {
    name: 'nsg-${substring(vnetName, 5)}'
    location: location
    tags: allTags
    enableTelemetry: false
    securityRules: [
      {
        name: 'DenyAllInBound'
        properties: {
          access: 'Deny'
          direction: 'Inbound'
          priority: 4096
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

module vnet 'br/public:avm/res/network/virtual-network:0.10.2' = {
  params: {
    name: vnetName
    location: location
    tags: allTags
    enableTelemetry: false
    addressPrefixes: validAddressMode && !ipamMode ? addressPrefixes : null
    ipamPoolPrefixAllocations: poolAllocations(ipamAllocation)
    dnsServers: dnsServers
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
    roleAssignments: [
      for principalId in union(workloadNetworkContributorPrincipalIds, []): {
        principalId: principalId
        principalType: 'ServicePrincipal'
        roleDefinitionIdOrName: 'Network Contributor'
      }
    ]
    subnets: [
      for s in (validSubnets ? subnets : []): {
        name: s.name
        addressPrefix: s.?addressPrefix
        ipamPoolPrefixAllocations: poolAllocations(s.?ipamAllocation)
        delegation: s.?delegation
        privateEndpointNetworkPolicies: s.?privateEndpointNetworkPolicies ?? 'Enabled'
        defaultOutboundAccess: s.?defaultOutboundAccess ?? false
        routeTableResourceId: s.?routeTableResourceId
        networkSecurityGroupResourceId: (s.?createDefaultDenyNsg ?? true) ? baseline.?outputs.resourceId : null
      }
    ]
  }
}

output spokeNetwork SpokeNetworkOutputs = {
  spokeVnetResourceId: vnet.outputs.resourceId
  spokeVnetName: vnet.outputs.name
  networkResourceGroupName: resourceGroup().name
  subnetResourceIds: toObject(subnets, s => s.name, s => '${vnet.outputs.resourceId}/subnets/${s.name}')
}
