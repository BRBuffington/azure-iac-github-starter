import { HorizonDbSpec } from '../types.bicep'

@maxLength(63)
param clusterName string
param location string
param tags { *: string }
param spec HorizonDbSpec
param privateEndpointSubnetResourceId string
param horizonDbPrivateDnsZoneResourceId string
param enableStatefulDeleteLocks bool

var postgreSqlVersion = spec.?postgreSqlVersion ?? '17'
var nodeCount = spec.?nodeCount ?? 1
var highAvailabilityMode = spec.?highAvailabilityMode ?? 'Disabled'
var includeReadOnlyEndpoint = (spec.?enableReadOnlyPrivateEndpoint ?? false) || nodeCount >= 2
var endpointKinds = includeReadOnlyEndpoint ? ['rw', 'ro'] : ['rw']

// Evaluate these guards when expanding the cluster, before provisioning its pool or endpoints.
var creationMode = empty(trim(privateEndpointSubnetResourceId))
  ? fail('Enabling horizonDb requires network.privateEndpointSubnetResourceId.')
  : (!endsWith(toLower(horizonDbPrivateDnsZoneResourceId), '/privatednszones/privatelink.horizondb.azure.com')
      ? fail('Enabling horizonDb requires network.horizonDbPrivateDnsZoneResourceId for privatelink.horizondb.azure.com.')
      : ((highAvailabilityMode == 'Disabled' ? nodeCount != 1 : nodeCount < 2)
          ? fail('HorizonDB requires nodeCount = 1 when highAvailabilityMode is Disabled and nodeCount >= 2 otherwise.')
          : 'Create'))

resource cluster 'Microsoft.HorizonDb/clusters@2026-10-01-preview' = {
  name: clusterName
  location: location
  tags: tags
  properties: {
    creationMode: creationMode
    postgreSqlVersion: postgreSqlVersion
    backup: {
      geoRedundancy: spec.?geoRedundancy ?? 'Disabled'
      retentionDays: spec.?backupRetentionDays ?? 7
    }
    aiModelManagement: spec.?aiModelManagement ?? 'Enabled'
    dataEncryption: { type: 'SystemManaged' }
    network: { publicAccess: 'Disabled' }
  }
}

resource parameterGroup 'Microsoft.HorizonDb/parameterGroups@2026-10-01-preview' = {
  name: cluster.name
  location: location
  tags: tags
  properties: { postgreSqlVersion: postgreSqlVersion }
}

resource defaultPool 'Microsoft.HorizonDb/clusters/pools@2026-10-01-preview' = {
  parent: cluster
  name: 'defaultpool'
  properties: {
    computeModel: {
      type: 'Provisioned'
      computeProcessor: spec.?computeProcessor ?? 'AMD'
      computeGeneration: 1
      vCores: spec.?vCores ?? 2
    }
    highAvailability: { mode: highAvailabilityMode }
    nodeCount: nodeCount
    parameterGroup: {
      applyMethod: 'Immediate'
      parameterGroupResourceId: parameterGroup.id
    }
    scheduledMaintenance: { maintenanceManagementType: 'System' }
  }
}

resource entraAuth 'Microsoft.HorizonDb/clusters/authentications@2026-10-01-preview' = {
  parent: cluster
  name: 'microsoftEntra'
  properties: { state: 'Enabled' }
  dependsOn: [defaultPool]
}

resource entraAdmin 'Microsoft.HorizonDb/clusters/microsoftEntraAdministrators@2026-10-01-preview' = {
  parent: cluster
  name: spec.principalObjectId
  properties: {
    principalName: spec.principalName
    principalType: spec.principalType
    tenantId: tenant().tenantId
  }
  dependsOn: [entraAuth]
}

resource passwordAuth 'Microsoft.HorizonDb/clusters/authentications@2026-10-01-preview' = {
  parent: cluster
  name: 'passwordMethod'
  properties: { state: 'Disabled' }
  dependsOn: [entraAdmin]
}

resource endpoints 'Microsoft.Network/privateEndpoints@2025-05-01' = [
  for kind in endpointKinds: {
    name: 'pe-${cluster.name}-${kind}'
    location: location
    tags: tags
    properties: {
      subnet: { id: privateEndpointSubnetResourceId }
      privateLinkServiceConnections: [
        {
          name: kind
          properties: {
            privateLinkServiceId: cluster.id
            groupIds: [kind == 'rw' ? cluster.name : defaultPool.name]
          }
        }
      ]
    }
    // Keep the active-pool requirement explicit even though the RO group ID references it.
    #disable-next-line no-unnecessary-dependson
    dependsOn: [defaultPool]
  }
]

resource endpointDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2025-05-01' = [
  for (kind, i) in endpointKinds: {
    parent: endpoints[i]
    name: 'default'
    properties: {
      privateDnsZoneConfigs: [
        {
          name: 'horizondb'
          properties: { privateDnsZoneId: horizonDbPrivateDnsZoneResourceId }
        }
      ]
    }
  }
]

resource deleteLock 'Microsoft.Authorization/locks@2020-05-01' = if (enableStatefulDeleteLocks) {
  scope: cluster
  name: 'lock-${cluster.name}-stateful'
  properties: { level: 'CanNotDelete' }
}
