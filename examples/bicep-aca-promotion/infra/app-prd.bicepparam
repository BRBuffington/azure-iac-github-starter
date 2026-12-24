using './app.bicep'

param appName = 'example-promotion-prd'
param bootstrapImage = readEnvironmentVariable('ACA_BOOTSTRAP_IMAGE', '')
