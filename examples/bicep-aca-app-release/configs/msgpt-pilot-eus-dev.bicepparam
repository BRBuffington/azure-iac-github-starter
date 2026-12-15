using '../resources.bicep'
extends './common.bicepparam'

param releaseLane = 'pilot'
param imageDigest = 'crcoeaiplatformdeveus.azurecr.io/msgpt/api@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
param telemetry = {
  otelServiceName: 'msgpt-pilot'
  otelAgentId: 'msgpt-pilot'
  captureMessageContent: 'false'
  enableParallelSecondaryExporter: true
}
param app = {
  roleSuffix: 'pilot'
  activeRevisionsMode: 'Single'
  cpu: '0.5'
  memory: '1Gi'
  minReplicas: 0
  maxReplicas: 1
  targetPort: 8080
  healthProbePath: '/healthz'
}
