@maxLength(32)
param appName string

@description('Bootstrap only. Leave empty for infrastructure-only updates after the first app deployment.')
param bootstrapImage string = ''

resource imagePull 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' existing = {
  name: 'id-image-pull'
}

module logs 'br/public:avm/res/operational-insights/workspace:0.16.2' = {
  params: {
    name: '${appName}-logs'
    features: { disableLocalAuth: true }
    forceCmkForQuery: false
    dataRetention: 30
    tags: resourceGroup().tags
    enableTelemetry: false
  }
}

module environment 'br/public:avm/res/app/managed-environment:0.17.1' = {
  params: {
    name: '${appName}-env'
    tags: resourceGroup().tags
    enableTelemetry: false
    zoneRedundant: false
    publicNetworkAccess: 'Enabled'
    workloadProfiles: [{ name: 'Consumption', workloadProfileType: 'Consumption' }]
    appLogsConfiguration: { destination: 'azure-monitor' }
    diagnosticSettings: [
      {
        workspaceResourceId: logs.outputs.resourceId
        logAnalyticsDestinationType: 'Dedicated'
        logCategoriesAndGroups: [
          { category: 'ContainerAppConsoleLogs' }
          { category: 'ContainerAppSystemLogs' }
        ]
      }
    ]
  }
}

module app 'br/public:avm/res/app/container-app:0.23.1' = if (!empty(bootstrapImage)) {
  params: {
    name: appName
    tags: resourceGroup().tags
    enableTelemetry: false
    environmentResourceId: environment.outputs.resourceId
    workloadProfileName: 'Consumption'
    ingressTargetPort: 8080
    ingressExternal: true
    ingressAllowInsecure: false
    activeRevisionsMode: 'Multiple'
    maxInactiveRevisions: 5
    traffic: [{ latestRevision: true, weight: 100 }]
    managedIdentities: { userAssignedResourceIds: [imagePull.id] }
    identitySettings: [{ identity: imagePull.id, lifecycle: 'None' }]
    registries: [{ server: split(bootstrapImage, '/')[0], identity: imagePull.id }]
    scaleSettings: { minReplicas: 1, maxReplicas: 3 }
    containers: [
      {
        name: 'app'
        image: contains(bootstrapImage, '@sha256:')
          ? bootstrapImage
          : fail('Bootstrap with the scanned ACR image digest, not a tag.')
        resources: { cpu: json('0.25'), memory: '0.5Gi' }
        probes: [
          for probe in ['Startup', 'Readiness', 'Liveness']: {
            type: probe
            httpGet: { path: probe == 'Readiness' ? '/ready' : '/health', port: 8080, scheme: 'HTTP' }
          }
        ]
      }
    ]
  }
}
