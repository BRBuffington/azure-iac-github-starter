using './app.bicep'

param appName = 'example-promotion-dev'
param bootstrapImage = readEnvironmentVariable('ACA_BOOTSTRAP_IMAGE', '')
