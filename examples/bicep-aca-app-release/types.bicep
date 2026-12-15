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
type Plane2PlatformBindingSpec = {
  acaEnvironmentResourceId: string
  workloadIdentityResourceId: string
  workloadIdentityClientId: string
  containerRegistryLoginServer: string
  keyVaultUri: string
  serverAppInsightsResourceId: string
  foundryEndpoint: string?
  foundryProjectName: string?
  aiGatewayBaseUrl: string?
}

@export()
@sealed()
type GenAiTelemetrySpec = {
  otelServiceName: string
  otelAgentId: string
  captureMessageContent: 'false'
  enableParallelSecondaryExporter: bool?
}

@export()
@sealed()
type TrafficWeightSpec = {
  @minValue(0)
  @maxValue(100)
  weight: int
  latestRevision: bool?
  revisionName: string?
  label: string?
}

@export()
@sealed()
type PlainEnvVar = {
  name: string
  value: string
}

@export()
@sealed()
type KeyVaultSecretBinding = {
  appSecretName: string
  keyVaultSecretName: string
  envVarName: string
}

@export()
@sealed()
type ContainerAppReleaseSpec = {
  @minLength(1)
  @maxLength(16)
  roleSuffix: string
  activeRevisionsMode: ('Single' | 'Multiple')?
  @description('CPU cores as a decimal string, for example 0.5.')
  cpu: string
  memory: string
  minReplicas: int
  maxReplicas: int
  targetPort: int?
  healthProbePath: string?
  workloadProfileName: string?
  trafficWeights: TrafficWeightSpec[]?
  envVars: PlainEnvVar[]?
  secretBindings: KeyVaultSecretBinding[]?
}
