using '../resources.bicep'
extends './common.bicepparam'

var region = 'eastus'
var pool = '/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-connectivity-hub-eus2/providers/Microsoft.Network/networkManagers/vnm-enterprise-eus2/ipamPools/pool-ai-spokes-eus'
param location = region
param networkName = 'cred-net'
param environmentName = 'dev'
param ipamAllocation = { poolResourceId: pool, numberOfIpAddresses: '256' }
param subnets = [
  {
    name: 'snet-pe-dev'
    privateEndpointNetworkPolicies: 'Disabled'
    ipamAllocation: { poolResourceId: pool, numberOfIpAddresses: '64' }
  }
  {
    name: 'snet-aca-dev'
    delegation: 'Microsoft.App/environments'
    ipamAllocation: { poolResourceId: pool, numberOfIpAddresses: '64' }
  }
  {
    name: 'snet-psql-dev'
    delegation: 'Microsoft.DBforPostgreSQL/flexibleServers'
    ipamAllocation: { poolResourceId: pool, numberOfIpAddresses: '32' }
  }
]
param governanceTags = {
  'Department Name': 'Platform Engineering'
  CostCenter: 'CC-1000'
  ApplicationName: 'workload-network'
  Environment: 'Dev'
  Owner: 'platform-owner@example.org'
  Maintainer: 'network-ops@example.org'
  CreatedBy: 'github-oidc@example.org'
  DateCreated: '2026-01-01'
  DataClassification: 'ReviewRequired'
  DeployedByRepo: 'example-org/azure-iac-github-starter'
}
