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
4. **Opt-In Shared ACA Environment & Non-Agent APIM (`null` by default):**
   - Keeps `sharedAcaEnvironment` and `nonAgentApim` off by default, never auto-wiring non-agent APIM to `sharedPlatformRefs.sharedAiGatewayUrl`.
5. **Dual Scope + Deployment Stack Safety:**
   - Supports both Day-1 RG-scoped (`resources.bicep`) and subscription-scoped (`main.bicep`) Deployment Stacks, gated by offline `az bicep snapshot` baselines and `guard_whatif.py` (blocking RG/VNet lifecycle mutations and non-subnet parent-VNet modifications).

## Delivery Slices (`<= 800` prod LOC each)

- **Slice 1 (current):** `bicepconfig.json`, `@export() @sealed()` `types.bicep`, `@export() func` `functions.bicep`, and `@batchSize(1)` `modules/spoke-subnets.bicep`.
- **Slice 2 (planned next):** `resources.bicep`, `main.bicep`, and `examples/bicep-ai-shared-services/README.md`.
- **Slice 3 (planned final):** `configs/*.bicepparam`, `tests/*.snapshot.json`, `scripts/deploy-stack.sh`, `scripts/guard_whatif.py`, `.github/scripts/test_bicep_ai_shared_services.py`, and `.github/workflows/terraform-validate.yml`.

