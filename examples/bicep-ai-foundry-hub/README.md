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

`agentHub` is a co-governed trust boundary. The [workload slice](../bicep-ai-workload-stamp/README.md#foundry-telemetry-and-isolation) can opt in to project-container Blob ABAC and database- or container-scoped Cosmos data roles. Search roles and Cosmos control-plane permissions remain shared. For strict physical isolation, use a dedicated workload hub (`foundryHub = null`).

## Model deployment options

`hubModels` takes `skuName`, `capacity`, and optional `raiPolicyName` (an existing content policy on the Foundry account). Bicep v0.49.2 types `sku` and `tags` at the deployment resource level and `raiPolicyName` under `properties` in `Microsoft.CognitiveServices/accounts/deployments@2026-09-01` (also in `2025-06-01` and `2026-09-15-preview`). The Hub and dedicated stamp use cognitive-services account AVM `0.19.3`, which forwards SKU and policy but does not expose deployment tags. Shared workload slices use the direct `2026-09-01` resource and support deployment tags.

None of those catalog schemas types `properties.modelProviderData`. This stamp does not surface that field or pass it as tags. If a model requires provider attestation, verify its offer terms and use a supported provisioning path before assigning it to the Hub.

## Hosted Agent identities and private tools

- After creating a Hosted Agent, discover its per-agent `instance_identity` and use the **principal/object ID** for least-privilege grants on the services that agent code calls. The hosted token service returns the agent instance identity, not the Foundry account or project managed identity. Before the first production run, wait for RBAC propagation and verify access with a bounded, low-impact probe under the actual agent identity. A successful ARM role assignment alone does not prove data-plane readiness.
- For service-managed private OpenAPI/MCP connections, select managed-identity authentication where the connection supports it. For new OpenAPI and MCP project-managed-identity connections, grant the target role to the **Foundry project managed identity**. A role assigned to the Foundry account managed identity does not transfer to the project. Review any legacy account-identity connection before migrating it. Configure the tool's Entra audience where required and verify private DNS and network reachability separately. Do not assume the hosted agent's own grant authorizes a managed-identity connection, or vice versa.

See [hosted agent token service](https://learn.microsoft.com/azure/foundry/agents/concepts/hosted-agent-token-service), [OpenAPI tools](https://learn.microsoft.com/azure/foundry/agents/how-to/tools/openapi), and [MCP authentication](https://learn.microsoft.com/azure/foundry/agents/how-to/mcp-authentication).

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
- Use `--deny-settings-excluded-actions` and `--deny-settings-excluded-principals` for reviewed exceptions; `--excluded-actions` and `--excluded-principals` remain CLI aliases. Limit excluded principals to five Microsoft Entra security-group object IDs.
- **Container App releases:** Do not pass `--deny-settings-excluded-actions Microsoft.App/containerApps/write` on a UAT/PRD stateful infrastructure stack with `denyWriteAndDelete`. This exempts the entire Container App ARM write operation, including ingress, identity, secrets, and registry configuration, not just the image. Put the Container App in a separate release stack whose pipeline promotes immutable image digests only, with no overlapping stack ownership. If separation is not feasible, enforce compensating Azure Policy for the allowed private ACR login server, internal ingress, and required user-assigned managed identity (UAMI) before approving an exception.
- **OIDC prerequisite:** Delegate `Microsoft.Authorization/roleAssignments/write` to the deploying OIDC identity at the assignment scopes, with [Azure ABAC conditions](https://learn.microsoft.com/azure/role-based-access-control/delegate-role-assignments-overview) limiting it to approved non-admin runtime and data roles. This is separate from the permission to deploy resources. Key Vaults in this architecture use `enableRbacAuthorization: true`; their data-plane grants must be provisioned by RBAC, not access policies. The hub does not provision a vault, but provisioners that also deploy the workload must be authorized for its vault grants.

The what-if guard fails on malformed or failed envelopes, Resource Group or parent-VNet deletions, and non-cosmetic parent-VNet property changes. Child subnet writes and `etag` changes are allowed, and every result reports `unsupported_count` so unexpanded entries remain visible.

## East US (`eus`) development reference

The four-root catalog is `bicep-ai-spoke-network` (RG #1, connectivity),
`bicep-ai-shared-services` (RG #2, regional platform), `bicep-ai-foundry-hub`
(Hub RG, Foundry and shared agent stores), and `bicep-ai-workload-stamp`
(RG #3, per use case).

[`hub01-eus-dev`](configs/hub01-eus-dev.bicepparam) consumes pre-provisioned
PE and exclusive Hub 01 agent subnets on the East US spoke, with a dedicated
Standard AI Search service for the shared hub. During a phased DNS migration,
Blob, Search, and Cosmos SQL zones remain in `rg-connectivity-hub-eus2`;
Cognitive Services points to `rg-coe-legacy-ai-prd-eus2`, and OpenAI and AI
Services point to `rg-coe-legacy-ai-uat-eus2`. Before an `az resource move`
into the connectivity RG, validate move eligibility, zone links, and resolver
continuity, then update the IDs; the sample does not move zones or guarantee
zero downtime. Check regional SKU, model, and Hosted Agents quota before deployment.

Pass `--approved-supernet <CIDR>` and/or `--reserved-cidrs-file <FILE>` to
`scripts/deploy-stack.sh` or `scripts/guard_whatif.py`. The file accepts a JSON
array of CIDR strings or one CIDR per line with `#` comments. The guard checks
visible VNet/subnet Create and Modify prefixes and always rejects Foundry-reserved
ranges on agent subnets. It does not discover live reservations or verify peering.
