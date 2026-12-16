using '../resources.bicep'
extends './common.bicepparam'

import { exampleGovernanceTags } from '../functions.bicep'
param location = 'eastus'
param environmentName = 'prd'
param governanceTags = union(exampleGovernanceTags, { Environment: 'Prod' })
param runnerMode = 'apnHosted'
param createRunnerVnet = {
  vnetAddressPrefix: '10.240.26.0/23'
  runnerSubnetPrefix: '10.240.26.0/24'
  dnsServers: ['10.240.0.4', '10.240.0.5']
  firewallNextHopIpAddress: '10.240.0.68'
}
param apnHosted = { githubBusinessId: '904827163' }
