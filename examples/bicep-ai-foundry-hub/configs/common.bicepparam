// common.bicepparam — Shared Base Parameters for Functional Foundry Hub Stamp
// Inherited by each `configs/<hub>-<region>-<env>.bicepparam` file via
// `extends './common.bicepparam'` (Bicep CLI >= 0.44.1).

using none

param location = 'eastus2'
param orgPrefix = 'coe'
param hubName = 'ai-hub01'
