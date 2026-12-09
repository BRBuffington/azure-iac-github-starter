targetScope = 'resourceGroup'

param vnetName string
param subnetName string
param subnetPrefix string
param delegation '' | 'GitHub.Network/networkSettings' | 'Microsoft.App/environments' = ''
param networkSecurityGroupResourceId string
param routeTableResourceId string = ''

resource existingVnet 'Microsoft.Network/virtualNetworks@2025-05-01' existing = {
  name: vnetName
}

@batchSize(1)
resource carvedSubnets 'Microsoft.Network/virtualNetworks/subnets@2025-05-01' = [
  for name in [subnetName]: {
    parent: existingVnet
    name: name
    properties: {
      addressPrefix: subnetPrefix
      defaultOutboundAccess: false
      privateEndpointNetworkPolicies: 'Enabled'
      networkSecurityGroup: { id: networkSecurityGroupResourceId }
      routeTable: empty(routeTableResourceId) ? null : { id: routeTableResourceId }
      delegations: empty(delegation)
        ? []
        : [
            {
              name: replace(delegation, '/', '.')
              properties: { serviceName: delegation }
            }
          ]
    }
  }
]

output resourceId string = carvedSubnets[0].id
