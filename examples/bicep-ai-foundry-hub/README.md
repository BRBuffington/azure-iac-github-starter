# Functional Foundry Hub Stamp (`bicep-ai-foundry-hub`)

Production-ready Azure Bicep (`v0.49+`) reference for the **middle AI Hub tier** between [`../bicep-ai-shared-services/`](../bicep-ai-shared-services/) (`RG #2` Global Regional Platform) and [`../bicep-ai-workload-stamp/`](../bicep-ai-workload-stamp/) (`RG #3+` Thin Use-Case Slices).

## Why Separate the Hub Tier?

Rather than duplicating a Foundry `AIServices` account, `/24` delegated agent subnet, Dedicated S1+ Azure AI Search service, and Agent Cosmos DB account inside every single use case, this stamp establishes two reusable Hub modes governed by four intake envelopes (**Control**, **Billing**, **Quota**, and **Performance**):

1. **`agentHub` (`hubMode = 'agentHub'`, default - e.g. `rg-coe-ai-hub01-prd-eus2`):**
   - Deploys **one Foundry `AIServices` account** (`allowProjectManagement: true`, `disableLocalAuth: true`, `publicNetworkAccess: 'Disabled'`) injected into an exclusive `Microsoft.App/environments` agent subnet (`/24` recommended in production).
   - Deploys **shared Hub Foundry IQ (`avm/res/search/search-service:0.13.1`)**, **shared Hub Agent Cosmos DB (`avm/res/document-db/database-account:0.21.2`)**, and **shared Hub Agent Blob Storage (`avm/res/storage/storage-account:0.33.3`)** once per functional hub (~`4` Private Endpoints total in `snet-pe`), with `CanNotDelete` locks in production.
   - Emits a sealed `FoundryHubOutputs` object (`foundryHubRefs`) consumed by thin use-case slices, which add child Foundry Projects, per-use-case tagged and rate-capped model deployments, and project-scoped `capabilityHosts`.
2. **`gatewayHub` (`hubMode = 'gatewayHub'` - e.g. `rg-coe-ai-gw01-prd-eus2`):**
   - Deploys a **model-only Foundry `AIServices` account** (`networkInjections: null`) with `DataZoneStandard` model deployments and **zero** `/24` agent subnet, AI Search, Cosmos DB, or Agent Storage resources (~`1` Private Endpoint).
   - Designed to sit behind Shared API Management (`bicep-ai-shared-services`) for applications that only need prompt/completion endpoints; when subscription/region TPM quota fills up, add another `gatewayHub` in a second subscription or region to the APIM backend pool with zero caller changes.

## Validation & Offline Snapshot Gate

```bash
az bicep lint --file resources.bicep
az bicep lint --file main.bicep
az bicep build-params --file configs/hub01-eus2-prd.bicepparam --stdout >/dev/null
az bicep build-params --file configs/gw01-eus2-prd.bicepparam --stdout >/dev/null
cp tests/hub01-eus2-prd.snapshot.json configs/hub01-eus2-prd.snapshot.json
trap 'rm -f configs/hub01-eus2-prd.snapshot.json' EXIT
az bicep snapshot \
  --file configs/hub01-eus2-prd.bicepparam \
  --mode Validate \
  --deployment-name hub01-eus2-prd \
  --subscription-id 00000000-0000-0000-0000-000000000103 \
  --resource-group rg-coe-ai-hub01-prd-eus2 \
  --location eastus2 \
  --tenant-id 00000000-0000-0000-0000-000000000001
```

## Deployment Stack Workflow

Use `scripts/deploy-stack.sh` for a dry-run-first, fail-closed Deployment Stack workflow. The runner requires an explicit subscription, stack name, parameter file, scope (`rg` or `sub`), deny mode, and unmanaged-action policy. It compiles the entrypoint and parameters, runs the matching ARM `what-if`, and sends the JSON directly to `scripts/guard_whatif.py` before any stack mutation. Pass `--apply` only after the guarded preview is reviewed.

```bash
scripts/deploy-stack.sh \
  --subscription <subscription-id> \
  --stack-name <stack-name> \
  --parameters configs/<config>.bicepparam \
  --scope rg \
  --resource-group <resource-group> \
  --deny-mode denyDelete \
  --action-on-unmanage deleteResources \
  --allow-delete
```

Recommended environment controls:

- **DEV:** `--deny-mode denyDelete` with `--action-on-unmanage deleteResources` and explicit `--allow-delete`.
- **UAT and PRD:** `--deny-mode denyWriteAndDelete` with `--action-on-unmanage detachAll`.
- Limit `--excluded-principals` to no more than five Microsoft Entra security-group object IDs. Consolidate identities into groups instead of listing individual users or service principals.
- Pass required deny-setting exceptions through `--excluded-actions`, for example the approved `Microsoft.App/containerApps/write` action when image promotion is owned outside the stack.

The what-if guard fails on malformed or failed envelopes, Resource Group or parent-VNet deletions, and non-cosmetic parent-VNet property changes. Child subnet writes and `etag` changes are allowed, and every result reports `unsupported_count` so unexpanded entries remain visible.
