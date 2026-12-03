// common.bicepparam — Shared Base Parameters for Shared AI Platform Foundation (RG #2)
// Inherited by each `configs/platform-<region>-<env>.bicepparam` file via
// `extends './common.bicepparam'` (Bicep CLI >= 0.44.1).

using none

// Set `location` once here — `functions.bicep` maps `eastus2` -> `eus2`
// consistently across resource names, Resource Group names, and subnet IDs.
param location = 'eastus2'
param orgPrefix = 'coe'
param platformName = 'ai-platform'
