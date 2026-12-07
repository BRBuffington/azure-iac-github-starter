# Shared AI Platform Foundation (`bicep-ai-shared-services`)

Production-ready Azure Bicep reference for **Domain 1 (`RG #2`) — Shared AI Platform Services**, designed to pair directly with [`../bicep-ai-workload-stamp/`](../bicep-ai-workload-stamp/) (`RG #3+` Workload Stamps) inside an enterprise Hub-and-Spoke landing zone.

## Architecture & Scope (`RG #2` -> `RG #3+` Contract)

1. **Shared Environment Log Analytics Workspace (`br/public:avm/res/operational-insights/workspace:0.16.2`):**
   - Consolidates environment observability into one `PerGB2018` workspace per tier (`enableLogAccessUsingOnlyResourcePermissions: true`, configurable `logRetentionInDays` and `logDailyQuotaGb`).
   - Keeps `disableWorkspaceLocalAuth = false` by default when downstream Container Apps Environments configure `appLogsConfiguration.destination: 'log-analytics'` (`listKeys()`), with opt-in `true` once all consumers emit via Azure Monitor diagnostic settings.
2. **Governed Telemetry Export Sink (`br/public:avm/res/storage/storage-account:0.33.3` + `workspaces/dataExports`):**
   - Provisions a private Standard GPv2 Storage Account (`publicNetworkAccess: 'Disabled'`, `allowSharedKeyAccess: false`, `Standard_ZRS` in `prd`) with `networkAcls.bypass: 'AzureServices'` so Azure Monitor Workspace Data Export can write `am-*` append blobs while downstream analytics readers (such as Azure Databricks Auto Loader) read strictly over Private Link using `Storage Blob Data Reader`.
   - Separates storage creation from rule activation via `telemetryExport.enableExportRule` (`false` in `dev` until source `App*` tables and subscription policy are verified; `true` once qualified).
3. **Shared Premium Container Registry (`br/public:avm/res/container-registry/registry:0.13.3`):**
   - Disables admin users, anonymous pulls, and public network access (`publicNetworkAccess: 'Disabled'`), provisions a split-RG Private Endpoint (`resourceGroupResourceId: resourceGroup().id`) bound to Central Hub `privatelink.azurecr.io`, and enables **`azureADAuthenticationAsArmPolicyStatus: 'enabled'`** with `LegacyRegistryPermissions` so Container Apps User-Assigned Managed Identity `AcrPull` grants succeed over Private Link.
4. **Centralized Shared ACA Environment (Default) & Optional Shared APIM:**
   - Standardizes on one internal Workload-Profiles Container Apps Environment per tier (`sharedAcaEnvironment` enabled in `configs/platform-eus2-*.bicepparam`, `zoneRedundant: true` in `prd`, optional `dedicatedProfiles` for Envelope 4 Performance isolation) so thin use-case slices deploy apps without burning extra delegated subnets; dedicated-stamp callers can still set `sharedAcaEnvironment = null`.
   - `nonAgentApim` (`null` by default) fronts model-only Gateway Hubs (`explicitSharedAiGatewayUrl`) or multi-consumer non-agent REST APIs while Foundry Agent runtimes connect directly to regional Agent Hubs.

## Dual Deployment Entrypoints

- **Day-1 Resource Group Scope (`resources.bicep` via `az stack group create`):**
  ```bash
  ./scripts/deploy-stack.sh \
    --scope rg \
    --subscription 00000000-0000-0000-0000-000000000103 \
    --resource-group rg-coe-ai-platform-prd-eus2 \
    --stack-name stack-ai-platform-prd \
    --parameters configs/platform-eus2-prd.bicepparam \
    --deny-mode denyWriteAndDelete \
    --action-on-unmanage detachAll
  ```
- **Subscription Scope (`main.bicep` via `az stack sub create`):**
  ```bash
  ./scripts/deploy-stack.sh \
    --scope sub \
    --subscription 00000000-0000-0000-0000-000000000103 \
    --location eastus2 \
    --stack-name stack-ai-platform-prd \
    --parameters configs/platform-eus2-prd.sub.bicepparam \
    --deny-mode denyWriteAndDelete \
    --action-on-unmanage detachAll
  ```

## Offline Validation & Snapshot Gate

```bash
az bicep lint --file resources.bicep
az bicep lint --file main.bicep
az bicep build-params --file configs/platform-eus2-prd.bicepparam --stdout >/dev/null
az bicep snapshot \
  --file configs/platform-eus2-prd.bicepparam \
  --mode Validate \
  --deployment-name platform-eus2-prd \
  --subscription-id 00000000-0000-0000-0000-000000000103 \
  --resource-group rg-coe-ai-platform-prd-eus2 \
  --location eastus2 \
  --tenant-id 00000000-0000-0000-0000-000000000001
```
