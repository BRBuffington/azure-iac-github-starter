using '../resources.bicep'
extends './common.bicepparam'

import { derivePortfolioSubnets } from '../functions.bicep'

var env = 'dev'
var region = 'eastus'
var supernet = '10.240.16.0/21'
param location = region
param environmentName = env
param addressPrefixes = [supernet]
param subnets = derivePortfolioSubnets(supernet, env)
param hubPeering = {
  hubVirtualNetworkResourceId: '/subscriptions/00000000-0000-0000-0000-000000000900/resourceGroups/rg-connectivity-hub-eus2/providers/Microsoft.Network/virtualNetworks/vnet-connectivity-hub-eus2'
  remotePeeringEnabled: false
}
param enableStatefulDeleteLocks = false
param workloadNetworkContributorPrincipalIds = ['00000000-0000-0000-0000-000000000702']
param governanceTags = {
  'Department Name': 'Platform Engineering'
  CostCenter: 'CC-1000'
  ApplicationName: 'portfolio-network'
  Environment: 'Dev'
  Owner: 'platform-owner@example.org'
  Maintainer: 'network-ops@example.org'
  CreatedBy: 'github-oidc@example.org'
  DateCreated: '2026-01-01'
  DataClassification: 'ReviewRequired'
  DeployedByRepo: 'example-org/azure-iac-github-starter'
}
