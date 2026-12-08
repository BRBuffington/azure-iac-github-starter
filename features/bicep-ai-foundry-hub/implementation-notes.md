# Functional Foundry Hub Implementation Notes

## Deployment Stack safety workflow

The stamp includes a dry-run-first Deployment Stack runner for Resource Group and subscription scopes. It requires explicit scope and deny controls, compiles the selected Bicep entrypoint and parameter file, and pipes ARM what-if JSON into a standard-library-only guard before stack creation. Application of the stack requires `--apply`; destructive unmanaged actions additionally require `--allow-delete`.

The recommended policy is `denyDelete` with `deleteResources` for DEV, and `denyWriteAndDelete` with `detachAll` for UAT and PRD. The canonical runner flags are `--deny-settings-excluded-principals` (maximum five Microsoft Entra security-group object IDs) and `--deny-settings-excluded-actions`; the shorter aliases still work. Avoid exempting all Container App writes on UAT/PRD stateful stacks. Use a separate digest-only release stack or enforce compensating Policy. The deploying OIDC identity requires ABAC-constrained `Microsoft.Authorization/roleAssignments/write` wherever templates create approved runtime/data grants, including RBAC-only Key Vault grants in the workload stamp.

The what-if guard rejects malformed or failed envelopes, parent-VNet lifecycle changes, Resource Group deletes, and parent network property modifications outside child subnet and cosmetic `etag` deltas. Guard output always includes `unsupported_count` for unexpanded ARM entries.

## Shared Agent Hub trust boundary

Project connection visibility does not narrow the service-scoped RBAC that project identities receive on shared Hub Search, Cosmos DB, and Blob stores. Workloads that need hard data-plane isolation use a dedicated Hub.

## Exclusive Foundry Agent subnet

For `agentHub`, the network contract optionally accepts the shared runtime infrastructure subnet resource ID. Parameter expansion fails closed when the Foundry Agent subnet equals either the Private Endpoint subnet or the configured Container Apps Environment subnet. The comparison is case-insensitive, while an omitted runtime subnet reference remains optional for deployments that do not provide that cross-stamp value.

## East US (`eus`) reference and CIDR policy

The four-root catalog is `bicep-ai-spoke-network` (RG #1, connectivity),
`bicep-ai-shared-services` (RG #2, regional platform), `bicep-ai-foundry-hub`
(Hub RG, Foundry and shared agent stores), and `bicep-ai-workload-stamp`
(RG #3, per use case).

[`hub01-eus-dev`](../../examples/bicep-ai-foundry-hub/configs/hub01-eus-dev.bicepparam) consumes pre-provisioned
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
