using '../resources.bicep'
extends './common.bicepparam'

param releaseLane = 'release'
param imageDigest = 'crcoeaiplatformdeveus.azurecr.io/msgpt/api@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
param telemetry = {
  otelServiceName: 'msgpt-api'
  otelAgentId: 'msgpt-api'
  captureMessageContent: 'false'
}
param app = {
  roleSuffix: 'api'
  cpu: '0.5'
  memory: '1Gi'
  minReplicas: 1
  maxReplicas: 3
  targetPort: 8080
}
