// ============================================================================
// common.bicepparam — Shared Base Parameters
// ============================================================================
// Inherited by each `configs/<scope>-<region>-<env>.bicepparam` file via
// `extends './common.bicepparam'` (Bicep CLI >= 0.44.1), replacing external
// JSON token-replacement scripts with native compile-time parameter inheritance.
// ============================================================================

using none

// Set `location` once here — `functions.bicep` maps `eastus2` -> `eus2`
// consistently across resource names, Resource Group names, and platform IDs.
param location = 'eastus2'
param orgPrefix = 'coe'
param workloadName = 'credentialing'
param foundryProjectName = 'credentialing-psv'

// US DataZoneStandard SKUs keep healthcare/regulated inference inside US boundaries.
param foundryModels = [
  {
    name: 'gpt-4.1'
    modelName: 'gpt-4.1'
    modelVersion: '2025-04-14'
    modelFormat: 'OpenAI'
    skuName: 'DataZoneStandard'
    capacity: 30
  }
  {
    name: 'gpt-4.1-mini'
    modelName: 'gpt-4.1-mini'
    modelVersion: '2025-04-14'
    modelFormat: 'OpenAI'
    skuName: 'DataZoneStandard'
    capacity: 75
  }
  {
    name: 'text-embedding-3-small'
    modelName: 'text-embedding-3-small'
    modelVersion: '1'
    modelFormat: 'OpenAI'
    skuName: 'DataZoneStandard'
    capacity: 50
  }
]
