@export()
@sealed()
type GovernanceTags = {
  'Department Name': string
  CostCenter: string
  ApplicationName: string
  Environment: 'Dev' | 'Uat' | 'Prod'
  Owner: string
  Maintainer: string
  CreatedBy: string
  DateCreated: string
  DataClassification: string
  DeployedByRepo: string
}

@export()
@sealed()
type IpamAllocationSpec = {
  poolResourceId: string
  numberOfIpAddresses: string
}

@export()
@sealed()
type SpokeSubnetSpec = {
  name: string
  addressPrefix: string?
  ipamAllocation: IpamAllocationSpec?
  delegation: string?
  privateEndpointNetworkPolicies: ('Disabled' | 'Enabled' | 'NetworkSecurityGroupEnabled' | 'RouteTableEnabled')?
  defaultOutboundAccess: bool?
  routeTableResourceId: string?
  createDefaultDenyNsg: bool?
}

@export()
@sealed()
type HubPeeringSpec = {
  hubVirtualNetworkResourceId: string
  allowForwardedTraffic: bool?
  useRemoteGateways: bool?
  remotePeeringEnabled: bool?
}

@export()
@sealed()
type SpokeNetworkOutputs = {
  spokeVnetResourceId: string
  spokeVnetName: string
  networkResourceGroupName: string
  subnetResourceIds: { *: string }
}
