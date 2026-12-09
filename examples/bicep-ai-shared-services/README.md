# Shared AI Platform Foundation (`bicep-ai-shared-services`)

Production-ready Azure Bicep reference for **Domain 1 (`RG #2`) — Shared AI Platform Services**, designed to pair directly with [`../bicep-ai-workload-stamp/`](../bicep-ai-workload-stamp/) (`RG #3+` Workload Stamps) inside an enterprise Hub-and-Spoke landing zone.

## Architecture & Scope (`RG #2` -> `RG #3+` Contract)

1. **Shared Environment Log Analytics Workspace (`br/public:avm/res/operational-insights/workspace:0.16.2`):**
   - Consolidates environment observability into one `PerGB2018` workspace per tier (`enableLogAccessUsingOnlyResourcePermissions: true`, configurable `logRetentionInDays` and `logDailyQuotaGb`).
   - ACA logging no longer requires workspace keys. Set `disableWorkspaceLocalAuth = true` after confirming that any consumers outside this catalog no longer use shared-key ingestion. The default remains `false` for those existing consumers.
2. **Governed Telemetry Export Sink (`br/public:avm/res/storage/storage-account:0.33.3` + `workspaces/dataExports`):**
   - Provisions a private Standard GPv2 Storage Account (`publicNetworkAccess: 'Disabled'`, `allowSharedKeyAccess: false`, `Standard_ZRS` in `prd`) with `networkAcls.bypass: 'AzureServices'` so Azure Monitor Workspace Data Export can write `am-*` append blobs while downstream analytics readers (such as Azure Databricks Auto Loader) read strictly over Private Link using `Storage Blob Data Reader`.
   - Separates storage creation from rule activation via `telemetryExport.enableExportRule` (`false` in `dev` until source `App*` tables and subscription policy are verified; `true` once qualified).
3. **Shared Premium Container Registry (`br/public:avm/res/container-registry/registry:0.13.3`):**
   - Disables admin users, anonymous pulls, and public network access (`publicNetworkAccess: 'Disabled'`), provisions a split-RG Private Endpoint (`resourceGroupResourceId: resourceGroup().id`) bound to Central Hub `privatelink.azurecr.io`, and enables **`azureADAuthenticationAsArmPolicyStatus: 'enabled'`** with `LegacyRegistryPermissions` so Container Apps User-Assigned Managed Identity `AcrPull` grants succeed over Private Link.
4. **Centralized Shared ACA Environment (Default) & Optional Shared APIM:**
   - Standardizes on one internal Workload-Profiles Container Apps Environment per tier (`sharedAcaEnvironment` enabled in `configs/platform-eus2-*.bicepparam`, `zoneRedundant: true` in `prd`, optional `dedicatedProfiles` for Envelope 4 Performance isolation) so thin use-case slices deploy apps without burning extra delegated subnets; dedicated-stamp callers can still set `sharedAcaEnvironment = null`.
   - Uses `azure-monitor` with Azure Monitor diagnostic settings to route `ContainerAppConsoleLogs`, `ContainerAppSystemLogs`, and supported platform metrics to the shared workspace without fetching its keys. For existing environments, follow the [Azure Monitor migration guidance](https://learn.microsoft.com/azure/container-apps/migrate-logs-azure-monitor) and update any queries or alerts that use the old `_CL` tables.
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

### Deployment Stack guardrails

Use `--deny-settings-excluded-actions` and `--deny-settings-excluded-principals` for reviewed exceptions; `--excluded-actions` and `--excluded-principals` remain CLI aliases. Limit excluded principals to five Microsoft Entra security-group object IDs.

**Container App releases:** Do not pass `--deny-settings-excluded-actions Microsoft.App/containerApps/write` on a UAT/PRD stateful infrastructure stack with `denyWriteAndDelete`. This exempts the entire Container App ARM write operation, including ingress, identity, secrets, and registry configuration, not just the image. Put the Container App in a separate release stack whose pipeline promotes immutable image digests only, with no overlapping stack ownership. If separation is not feasible, enforce compensating Azure Policy for the allowed private ACR login server, internal ingress, and required user-assigned managed identity (UAMI) before approving an exception.

**OIDC prerequisite:** Delegate `Microsoft.Authorization/roleAssignments/write` to the deploying OIDC identity at the assignment scopes, with [Azure ABAC conditions](https://learn.microsoft.com/azure/role-based-access-control/delegate-role-assignments-overview) limiting it to approved non-admin runtime and data roles. This is separate from the permission to deploy resources. Key Vaults in this architecture use `enableRbacAuthorization: true`; their data-plane grants must be provisioned by RBAC, not access policies. This shared stamp does not provision a vault; the prerequisite covers its own role assignments and any vault grants when the same identity deploys workloads.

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

## East US (`eus`) development reference

The four-root catalog is `bicep-ai-spoke-network` (RG #1, connectivity),
`bicep-ai-shared-services` (RG #2, regional platform), `bicep-ai-foundry-hub`
(Hub RG, Foundry and shared agent stores), and `bicep-ai-workload-stamp`
(RG #3, per use case).

[`platform-eus-dev`](configs/platform-eus-dev.bicepparam) uses pre-provisioned
PE and ACA subnets in `rg-coe-network-dev-eus`; the East US spoke is expected to
be globally peered to the East US 2 connectivity hub. The global ACR and Blob
Private DNS zones stay in `rg-connectivity-hub-eus2`. The separate
`buildRegionalAcaPrivateDnsZoneId` helper is for callers adding an ACA private
endpoint; this config does not deploy one.

Pass `--approved-supernet <CIDR>` and/or `--reserved-cidrs-file <FILE>` to
`scripts/deploy-stack.sh` or `scripts/guard_whatif.py`. The file accepts a JSON
array of CIDR strings or one CIDR per line with `#` comments. The guard checks
visible VNet/subnet Create and Modify prefixes and always rejects Foundry-reserved
ranges on agent subnets. It does not discover live reservations or verify peering.

## Optional Azure HorizonDB

- To add shared grounding, set `param horizonDb = { ... }` with `principalObjectId`, `principalName`, and `principalType`. Existing platform configs leave HorizonDB off.
- Use a pre-provisioned PE subnet via `network.privateEndpointSubnetResourceId`, or leave that ID empty (`''`) and set `network.carveSubnetsEscapeHatch` with `privateEndpointSubnetPrefix` to carve the PE subnet.
- Pass `network.horizonDbPrivateDnsZoneResourceId` for `privatelink.horizondb.azure.com` and link the zone to the client VNet.
- The read-write endpoint group ID is `<cluster-name>`; the optional read-only group ID is `<pool-name>` (`defaultpool`). Register `Microsoft.HorizonDb` in the deployment subscription before opting in.
