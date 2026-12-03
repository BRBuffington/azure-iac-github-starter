// modules/spoke-subnets.bicep — Single-Writer Child Subnets on an Existing Spoke VNet
// Note: `@batchSize(1)` serializes child subnet operations within this stack run;
// assign subnet carving for a given prefix range to a single stack owner.
targetScope = 'resourceGroup'

import { CarvedSubnetItem } from '../types.bicep'

@description('Existing spoke VNet name in this Resource Group.')
param vnetName string

@description('Ordered list of child subnets to create/reconcile sequentially (@batchSize(1)).')
param subnets CarvedSubnetItem[]

resource existingVnet 'Microsoft.Network/virtualNetworks@2025-05-01' existing = {
  name: vnetName
}

@batchSize(1)
resource carvedSubnets 'Microsoft.Network/virtualNetworks/subnets@2025-05-01' = [
  for item in subnets: {
    parent: existingVnet
    name: item.name
    properties: {
      addressPrefix: item.prefix
      privateEndpointNetworkPolicies: 'Disabled'
      privateLinkServiceNetworkPolicies: 'Disabled'
      networkSecurityGroup: !empty(item.?networkSecurityGroupResourceId)
        ? {
            id: item.?networkSecurityGroupResourceId ?? ''
          }
        : null
      routeTable: !empty(item.?routeTableResourceId)
        ? {
            id: item.?routeTableResourceId ?? ''
          }
        : null
      delegations: empty(item.delegation)
        ? []
        : [
            {
              name: replace(item.delegation, '/', '.')
              properties: {
                serviceName: item.delegation
              }
            }
          ]
    }
  }
]
