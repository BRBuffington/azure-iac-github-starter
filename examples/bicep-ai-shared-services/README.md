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
   - To override the default `ME_<env-name>` infrastructure resource group, set `sharedAcaEnvironment.infrastructureResourceGroupName` when the environment is first created.
   - `nonAgentApim` (`null` by default) fronts model-only Gateway Hubs (`explicitSharedAiGatewayUrl`) or multi-consumer REST/regulated MCP APIs while Foundry Agent runtimes connect directly to regional Agent Hubs.

## Opt-in ACR repository permissions and publishers

Leave `containerRegistryGovernance` unset to preserve `LegacyRegistryPermissions`
and the existing cross-resource-group `AcrPull` contract. To stage strictly
repository-scoped grants, add a block like this to either entry point's parameters:

```bicep
param containerRegistryGovernance = {
  roleAssignmentMode: 'LegacyRegistryPermissions' // Switch only after staging and review.
  repositoryBindings: [
    {
      principalId: '00000000-0000-0000-0000-000000000502'
      access: 'pull'
      repositories: ['coe/regulated-mcp']
    }
  ]
  oidcPublishers: {
    'coe/regulated-mcp': {
      githubOrganization: 'coe'
      githubRepository: 'regulated-mcp'
    }
  }
}
```

- **Migrate before switching:** `AbacRepositoryPermissions` ignores legacy
  `AcrPull`, `AcrPush`, and `AcrDelete` assignments. Inventory all existing
  workloads and ACR Task identities. Stage Container Registry Repository Reader
  for pulls or Writer for pushes at the registry, conditioned to their exact
  repositories. If an identity legitimately requires deletion or catalog listing,
  review Repository Contributor or Catalog Lister separately; this stamp never
  grants either. Tasks that relied on implicit registry access must use an explicit
  managed identity. Do not switch while a workload stamp only declares `AcrPull`.
  Keep legacy assignments during the rollback window. Rehearse the migration,
  switch in a separate approved deployment, refresh clients' cached credentials,
  and verify allowed pulls and pushes and denied access to an unrelated repo.
  If needed, restore `LegacyRegistryPermissions` through reviewed CD and refresh
  credentials again. See the [ACR migration guide](https://learn.microsoft.com/azure/container-registry/container-registry-rbac-abac-repository-permissions).
- Publishers receive Repository Writer on exactly one ACR repository each, with
  no registry-wide role. Use a job on a runner with Private Link reachability and
  private DNS, `id-token: write`, and the protected `acr-publish` GitHub Environment
  (approved branches/tags and independent reviewers). The federated subject is
  `repo:<org>/<repo>:environment:acr-publish`; branch and PR subjects are not accepted.
  Find the UAMI by its `AcrRepository` tag. Supply its client ID as a workflow variable and promote immutable `@sha256:`
  image digests in runtime deployments, not mutable tags.

## Optional private regulated MCP gateway

1. **Connect privately first.** StandardV2 is the default when `nonAgentApim` is set.
   Give it a dedicated `snet-apim` (`network.apimSubnetResourceId`, delegated to
   `Microsoft.Web/serverFarms`, same region/subscription, /27 or larger) for outbound
   integration. Inbound Private Link uses the separate PE subnet and
   `network.apimPrivateDnsZoneResourceId` (`privatelink.azure-api.net`). For a new
   StandardV2 gateway, deploy once with `bootstrapPrivateEndpoint: true` and no APIs.
   After the endpoint is approved and clients resolve the gateway through the private
   IP, set `bootstrapPrivateEndpoint: false` (the default) to disable public access.
   Prefer the default `azure-api.net` gateway hostname with private resolution for
   clients. A StandardV2 custom gateway hostname must also be publicly resolvable;
   use split-horizon DNS and a matching TLS certificate, not a private-only vanity name.
   For private VNet injection or availability zones, use `sku: 'PremiumV2'` on a new
   gateway in a supported region, delegate the subnet to `Microsoft.ApiManagement/service`,
   and resolve the gateway hostname to the injected private VIP. PremiumV2 injection
   does not use this stamp's StandardV2 PE bootstrap. Its injected gateway has no
   public ingress; the `publicNetworkAccess` switch applies to Private Link.
   See [Private Link](https://learn.microsoft.com/azure/api-management/private-endpoint)
   and [outbound integration](https://learn.microsoft.com/azure/api-management/integrate-vnet-outbound).

   **Existing StandardV2 gateways:** With no regulated APIs or bootstrap, omit
   `virtualNetworkType` or keep `None` to retain the existing public gateway without
   adding subnets or Private Link. To migrate, leave `regulatedMcpApis` empty, set
   `virtualNetworkType: 'External'`, and bootstrap Private Link as above. Confirm
   existing callers can reach the private gateway before disabling public access
   and adding regulated APIs.
2. **Prove egress and provision secrets separately.** Associate the APIM subnet with
   the spoke UDR to the hub firewall. Allow only required TCP/443 destinations for
   the connector's distinct token and API hosts and Azure dependencies (including
   Entra and Key Vault), plus DNS to the approved resolver. Verify in firewall logs
   that both token and API traffic use the approved route and cannot bypass it before
   publishing. If the selected SKU/network configuration cannot enforce the path to
   a public upstream, use a private connector with firewall-governed egress instead.
   In a prior reviewed deployment, grant the gateway's system-assigned identity
   `Key Vault Secrets User` on the dedicated connector vault or approved narrow scope
   and allow RBAC to propagate. Verify APIM supports and can reach the vault with the
   selected network configuration, including named-value refresh. Store the OAuth
   Basic credential in Key Vault (form-encode the client ID and secret separately,
   join with `:`, then Base64 encode). Never place it in parameters, logs, or policy XML.
3. **Publish the API only after those checks pass.** For example, set the following
   in the platform parameters. Use a separate Entra app audience and assign the
   `Mcp.Invoke` application role only to approved caller principals. A caller
   authentication failure returns `401` with a `WWW-Authenticate` challenge that
   links to `/<api-path>/.well-known/oauth-protected-resource`. That `GET` returns
   RFC 9728 metadata without a token or an upstream call, but is reachable only
   over the private gateway. Use `https://<gateway-host>/<api-path>` as the MCP
   resource and the advertised `/.default` scope to request an Entra app token.

   ```bicep
   param nonAgentApim = {
     publisherEmail: 'api-ops@example.org'
     publisherName: 'AI Platform Operations'
     regulatedMcpApis: {
       'regulated-mcp': {
         callerAudience: '00000000-0000-0000-0000-000000000503'
         oauthTokenUrl: 'https://auth.example.org/oauth/token'
         backendApiUrl: 'https://api.example.org/api/mcp'
         oauthBasicCredentialSecretUri: 'https://coe-connector.vault.azure.net/secrets/connector-oauth-basic'
       }
     }
   }
   ```

   The [policy](policies/regulated-mcp.xml) validates tenant, audience and role on
   inbound Entra JWTs, without an APIM subscription key. It discards the caller
   token and checks the Private Link connection on StandardV2 as defense in depth.
   It uses the versionless Key Vault named value only for a separate OAuth
   client-credentials token request, and presents the resulting bearer only to
   the backend. MCP Streamable HTTP (`POST`, `GET`, `DELETE`) is passed through
   without rewriting JSON-RPC payloads or `tools/list` schemas. Query strings are
   rejected; keep sensitive data out of URLs and headers. The API policy intentionally
   does not inherit transforms or trace policies; review any added global controls.
4. **Use metrics, not traffic capture.** Azure Monitor exports platform metrics
   only. APIM diagnostics for Azure Monitor and, if `applicationInsightsLoggerName`
   selects a pre-provisioned managed-identity logger, Application Insights use zero
   sampling, no always-log-errors override, zero request/response body bytes,
   no captured headers or client IP, and `Hide` for `*` query parameters. The REST
   contract documents named parameters, not wildcard matching guarantees; `*` is
   defense in depth, not a basis for enabling traffic logs. Remove any existing
   API-level diagnostics overrides or other content sinks and restrict request tracing,
   policy edits, and named-value access. With synthetic data, verify denied public
   requests and invalid caller tokens, unchanged `tools/list` results, bearer-token
   separation, and no canary values in logs before routing regulated traffic.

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
