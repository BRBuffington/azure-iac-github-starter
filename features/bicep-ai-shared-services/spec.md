# Bicep AI Shared Services Foundation (`examples/bicep-ai-shared-services`)

## Objective

Provide an idiomatic, client-agnostic Azure Bicep (`v0.49+`) reference implementation for **RG #2 — Shared AI Platform Services** that pairs directly with `examples/bicep-ai-workload-stamp` (`RG #3+` Workload Stamps), emitting a sealed `SharedPlatformOutputs` object matching `SharedPlatformRefs`.

## Scope & Guardrails

1. **Shared Environment Log Analytics Workspace (`avm/res/operational-insights/workspace:0.16.2`):**
   - Consolidates environment observability into one `PerGB2018` workspace per tier with `features.enableLogAccessUsingOnlyResourcePermissions = true` and configurable `disableWorkspaceLocalAuth` (`false` by default for downstream Container Apps Environment `destination: 'log-analytics'` compatibility).
2. **Governed Telemetry Export Sink (`avm/res/storage/storage-account:0.33.3` + `workspaces/dataExports`):**
   - Deploys a private Standard GPv2 Storage Account (`publicNetworkAccess: 'Disabled'`, `allowSharedKeyAccess: false`, `enableHierarchicalNamespace: false` default, `networkAcls.bypass: 'AzureServices'`) with split-RG Private Endpoints (`resourceGroupResourceId: resourceGroup().id`) and explicit `telemetryExport.enableExportRule` staging.
3. **Shared Premium Container Registry (`avm/res/container-registry/registry:0.13.3`):**
   - Enforces `publicNetworkAccess: 'Disabled'`, `acrAdminUserEnabled: false`, `anonymousPullEnabled: false`, `azureADAuthenticationAsArmPolicyStatus: 'enabled'`, and `roleAssignmentMode: 'LegacyRegistryPermissions'` so workload Container Apps User-Assigned Managed Identity `AcrPull` grants succeed over Private Link.
4. **Centralized Shared ACA Environment (Default) & Optional Shared APIM:**
   - Enables `sharedAcaEnvironment` across the sample `.bicepparam` configs (`zoneRedundant: true` in `prd`, plus optional `dedicatedProfiles`) so thin use-case slices reuse a single regional ACA Environment (`sharedPlatformRefs.sharedContainerAppsEnvironmentResourceId`), while keeping `nonAgentApim` opt-in (`null` by default) for model-only Gateway Hubs or non-agent REST APIs.
5. **Dual Scope + Deployment Stack Safety:**
   - Supports both Day-1 RG-scoped (`resources.bicep`) and subscription-scoped (`main.bicep`) Deployment Stacks, gated by offline `az bicep snapshot` baselines and `guard_whatif.py` (blocking RG/VNet lifecycle mutations and non-subnet parent-VNet modifications).
