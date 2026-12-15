targetScope = 'resourceGroup'

import { ContainerAppReleaseSpec, GenAiTelemetrySpec, GovernanceTags, Plane2PlatformBindingSpec } from './types.bicep'
import { cafContainerAppName, isPinnedImage, resolveRegionShort } from './functions.bicep'

param location string = resourceGroup().location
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

var revisionsMode = app.?activeRevisionsMode ?? 'Single'
var locationShort = resolveRegionShort(location, locationShortOverride)
var uniqueSeed = '${resourceGroup().id}/${orgPrefix}/${workloadName}/${app.roleSuffix}/${environmentName}/${locationShort}'
var secretBindings = app.?secretBindings ?? []
var userEnv = app.?envVars ?? []
var standardEnv = {
  APPLICATIONINSIGHTS_AUTHENTICATION_STRING: 'Authorization=AAD;ClientId=${platformBinding.workloadIdentityClientId}'
  AZURE_CLIENT_ID: platformBinding.workloadIdentityClientId
  OTEL_SERVICE_NAME: telemetry.otelServiceName
  OTEL_AGENT_ID: telemetry.otelAgentId
  OTEL_RESOURCE_ATTRIBUTES: 'gen_ai.agent.id=${telemetry.otelAgentId},deployment.environment=${environmentName}${releaseLane == 'pilot' ? '-pilot' : ''}'
  OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT: telemetry.captureMessageContent
  APP_GIT_SHA: gitRevisionSha
  APP_IMAGE_DIGEST: imageDigest
  AZURE_FOUNDRY_ENDPOINT: platformBinding.?foundryEndpoint
  AZURE_FOUNDRY_PROJECT_NAME: platformBinding.?foundryProjectName
  AI_GATEWAY_BASE_URL: platformBinding.?aiGatewayBaseUrl
  PARALLEL_TELEMETRY_ENABLED: (telemetry.?enableParallelSecondaryExporter ?? false) ? 'true' : null
}
var reservedEnvNames = union(map(items(standardEnv), kv => kv.key), ['APPLICATIONINSIGHTS_CONNECTION_STRING'])
var suppliedEnvNames = concat(map(userEnv, env => env.name), map(secretBindings, binding => binding.envVarName))

var aiId = platformBinding.serverAppInsightsResourceId
var aiParts = split(aiId, '/')
var aiSubId = aiParts[?2] ?? ''
var aiRgName = aiParts[?4] ?? ''
var aiName = aiParts[?8] ?? ''
var aiExpectedId = '/subscriptions/${aiSubId}/resourceGroups/${aiRgName}/providers/Microsoft.Insights/components/${aiName}'
var validAiId = length(aiParts) == 9 && !contains([aiSubId, aiRgName, aiName], '') && aiId =~ aiExpectedId

// Evaluate policy guards independently of the live telemetry lookup.
var appName = !isPinnedImage(imageDigest, platformBinding.containerRegistryLoginServer)
  ? fail('imageDigest must be <bound registry>/<repository>@sha256:<64 lowercase hex characters>.')
  : releaseLane == 'pilot' && (environmentName != 'dev' || revisionsMode != 'Single')
      ? fail('The pilot release lane requires dev and Single revision mode.')
      : !empty(filter(suppliedEnvNames, name => contains(reservedEnvNames, toUpper(name))))
          ? fail('App environment bindings cannot override reserved release or telemetry variables.')
          : !validAiId
              ? fail('serverAppInsightsResourceId must be a resource-group scoped Microsoft.Insights/components ID.')
              : cafContainerAppName(workloadName, app.roleSuffix, environmentName, locationShort, uniqueSeed)

// Plane 1 supplies a dedicated server-side GenAI OTel sink with DisableLocalAuth: true.
// Browser SDKs must use a separate client-facing sink.
resource serverAppInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  scope: resourceGroup(aiSubId, aiRgName)
  name: aiName
}

var vaultBaseUri = endsWith(platformBinding.keyVaultUri, '/')
  ? platformBinding.keyVaultUri
  : '${platformBinding.keyVaultUri}/'
var allTags = union(governanceTags, {
  DateModified: dateModified
  ModifiedBy: modifiedBy
  ReleaseLane: releaseLane
})

module containerApp 'br/public:avm/res/app/container-app:0.23.1' = {
  params: {
    name: appName
    location: location
    enableTelemetry: false
    environmentResourceId: platformBinding.acaEnvironmentResourceId
    workloadProfileName: app.?workloadProfileName
    activeRevisionsMode: revisionsMode
    disableIngress: app.?targetPort == null
    ingressExternal: false
    ingressAllowInsecure: false
    ingressTargetPort: app.?targetPort ?? 80
    traffic: app.?trafficWeights
    registries: [
      {
        server: platformBinding.containerRegistryLoginServer
        identity: platformBinding.workloadIdentityResourceId
      }
    ]
    managedIdentities: {
      userAssignedResourceIds: [platformBinding.workloadIdentityResourceId]
    }
    scaleSettings: {
      minReplicas: app.minReplicas
      maxReplicas: app.maxReplicas
    }
    secrets: [
      for binding in secretBindings: {
        name: binding.appSecretName
        keyVaultUrl: '${vaultBaseUri}secrets/${binding.keyVaultSecretName}'
        identity: platformBinding.workloadIdentityResourceId
      }
    ]
    containers: [
      {
        name: 'app'
        image: imageDigest
        resources: {
          cpu: json(app.cpu)
          memory: app.memory
        }
        probes: app.?targetPort == null
          ? []
          : map(['Startup', 'Readiness', 'Liveness'], probeType => {
              type: probeType
              httpGet: {
                path: app.?healthProbePath ?? '/healthz'
                port: app.?targetPort ?? 80
                scheme: 'HTTP'
              }
            })
        env: [
          {
            name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
            value: serverAppInsights.properties.ConnectionString
          }
          ...map(filter(items(standardEnv), kv => kv.?value != null), kv => { name: kv.key, value: kv.?value })
          ...userEnv
          ...map(secretBindings, binding => { name: binding.envVarName, secretRef: binding.appSecretName })
        ]
      }
    ]
    tags: allTags
  }
}

output containerAppName string = containerApp.outputs.name
output containerAppResourceId string = containerApp.outputs.resourceId
output containerAppFqdn string = containerApp.outputs.fqdn
output deployedImageDigest string = imageDigest
output otelAgentId string = telemetry.otelAgentId
output releaseLane string = releaseLane
