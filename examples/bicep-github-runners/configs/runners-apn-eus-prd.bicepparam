using '../resources.bicep'
extends './common.bicepparam'

import { buildConventionSpokeRunnerSubnetId, exampleGovernanceTags } from '../functions.bicep'
var region = 'eastus'
var env = 'prd'
var prdSubId = '00000000-0000-0000-0000-000000000103'
param location = region
param environmentName = env
param governanceTags = union(exampleGovernanceTags, { Environment: 'Prod' })
param runnerMode = 'apnHosted'
param runnerSubnetResourceId = buildConventionSpokeRunnerSubnetId(prdSubId, 'coe', env, region)
param apnHosted = { githubBusinessId: '123456789' }
param enableStatefulDeleteLocks = true
