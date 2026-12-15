targetScope = 'subscription'

import { ContainerAppReleaseSpec, GenAiTelemetrySpec, GovernanceTags, Plane2PlatformBindingSpec } from './types.bicep'

param resourceGroupName string
@description('Defaults to the location of the existing workload resource group.')
param location string = ''
param locationShortOverride string = ''
param orgPrefix string = 'coe'
@minLength(2)
@maxLength(16)
param workloadName string
param environmentName 'dev' | 'uat' | 'prd'
param releaseLane 'release' | 'pilot' = 'release'
param governanceTags GovernanceTags
param dateModified string = utcNow('yyyy-MM-ddTHH:mm:ssZ')
param modifiedBy string = 'github-oidc@example.org'
param imageDigest string
param gitRevisionSha string = '0000000000000000000000000000000000000000'
param platformBinding Plane2PlatformBindingSpec
param telemetry GenAiTelemetrySpec
param app ContainerAppReleaseSpec

// The release interface pins this read-only resource group API.
#disable-next-line use-recent-api-versions
resource existingRg 'Microsoft.Resources/resourceGroups@2024-03-01' existing = {
  name: resourceGroupName
}

module release './resources.bicep' = {
  scope: existingRg
  params: {
    location: empty(location) ? existingRg.location : location
    locationShortOverride: locationShortOverride
    orgPrefix: orgPrefix
    workloadName: workloadName
    environmentName: environmentName
    releaseLane: releaseLane
    governanceTags: governanceTags
    dateModified: dateModified
    modifiedBy: modifiedBy
    imageDigest: imageDigest
    gitRevisionSha: gitRevisionSha
    platformBinding: platformBinding
    telemetry: telemetry
    app: app
  }
}

output containerAppName string = release.outputs.containerAppName
output containerAppResourceId string = release.outputs.containerAppResourceId
output containerAppFqdn string = release.outputs.containerAppFqdn
output deployedImageDigest string = release.outputs.deployedImageDigest
output otelAgentId string = release.outputs.otelAgentId
output releaseLane string = release.outputs.releaseLane
