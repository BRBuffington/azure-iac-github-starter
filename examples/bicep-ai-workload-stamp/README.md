# Regulated AI Workload Stamp — Modern Bicep + Deployment Stacks Reference

## Question & Verdict

- **Question:** How does an AI engineering team stamp out repeatable, private-endpoint-only workload environments (`dev`, `uat`, `prd`) in **Bicep** — with dynamic DRY naming, Azure Verified Modules (AVM), managed-resource lifecycle tracking, offline refactor snapshots, and out-of-band drift protection — **including Day-1 compatibility when Resource Group creation is centrally managed**?
- **Verdict:** Define **100% of workload resources** in [`resources.bicep`](./resources.bicep), driven by extendable `configs/<scope>-<region>-<env>.bicepparam` files and `@export() func` naming helpers in [`functions.bicep`](./functions.bicep). Deploy [`resources.bicep`](./resources.bicep) (`az stack group create`) on Day 1 into pre-provisioned Resource Groups, and switch the pipeline entrypoint to [`main.bicep`](./main.bicep) (`az stack sub create`) with **zero workload resource changes** when subscription-scoped `rg-<org>-*` creation is delegated under Management Group Azure Policies.

---

## In This Article

1. [Architecture & CAF 4-RG Alignment](#1-architecture--caf-4-rg-alignment)
2. [Dynamic Naming & DRY Multi-Environment Configs (`functions.bicep` + `extends`)](#2-dynamic-naming--dry-multi-environment-configs-functionsbicep--extends)
3. [Day-1 Enterprise Constraints vs. Target CAF Standard](#3-day-1-enterprise-constraints-vs-target-caf-standard)
4. [Deployment Stacks, Snapshots & Drift Protection](#4-deployment-stacks-snapshots--drift-protection)
5. [Directory Layout & Validation Commands](#5-directory-layout--validation-commands)

---

## 1. Architecture & CAF 4-RG Alignment

Rather than co-locating networking, shared platform services, multiple AI applications, and databases inside a single shared Resource Group, this stamp implements **RG #3 (Per-Workload Stamp)** of the 4-RG CAF Landing Zone pattern:

| RG Tier | Owner | Example Name | Relationship to This Stamp |
|---|---|---|---|
| **Central Connectivity Hub** | Enterprise Network / IS | `rg-connectivity-hub-eus2` | **Consumed by ID** — ExpressRoute, firewall, and centralized `privatelink.*` Private DNS zones. |
| **RG #1 · Spoke Network** | Platform Network | `rg-coe-network-<env>-eus2` | **IS-owned VNet + workload-carved subnets** — Spoke VNet CIDR (`/22` recommended for UAT/PRD, `/24` compact floor for DEV; avoid `172.30.0.0/16`, `172.31.0.0/16`, `192.168.0.0/24`), NSGs, and UDRs; `spoke-subnets.bicep` carves delegated child subnets atomically when `subnets/write` is scoped to the VNet (or consumes pre-created subnet IDs). |
| **RG #2 · Shared AI Platform** | AI Platform Team | `rg-coe-ai-platform-<env>-eus2` | **Consumed by ID** — `1` Log Analytics workspace, `1` shared ACR (`AcrPull` via UAMI), centralized Shared ACA Environment (`snet-aca`), and optional Shared APIM AI Gateway. |
| **RG #2b · Functional Foundry Hub** | AI Platform / Hub Owner | `rg-coe-ai-hub01-<env>-eus2` | **Consumed by ID (`foundryHub`, default)** — Shared BYO-VNet Foundry `AIServices` account (`snet-agent`), shared Foundry IQ (AI Search S1+), shared Agent Cosmos DB, and shared Agent Blob Storage (`../bicep-ai-foundry-hub/`). |
| **RG #3 · AI Use-Case Slice** *(this folder)* | Application Team CI/CD | `rg-coe-credentialing-<env>-eus2` | **Owned here** — Workload UAMI, App Insights (`->` shared LAW), RBAC Key Vault + PE, keyless ZRS Storage + PE, optional PG18 Flexible Server (Entra-only) + `CanNotDelete` data locks, Container Apps on the Shared ACA Environment, and `modules/hub-project-slice.bicep` provisioning the Project, per-use-case tagged/rate-capped deployments (`<workload>-<model>`), and explicit project `capabilityHost` inside `hub01` (with `foundryHub = null` retained as the dedicated-hub escape hatch). |

---

## 2. Dynamic Naming & DRY Multi-Environment Configs (`functions.bicep` + `extends`)

Modern Bicep (`v0.44.1+`) combines **`extends`** parameter inheritance with **`@export() func` user-defined functions** in [`functions.bicep`](./functions.bicep) that can be imported into **both `.bicep` templates and `.bicepparam` files**:

- **Set `location = 'eastus2'` once in [`configs/common.bicepparam`](./configs/common.bicepparam):** `resolveRegionShort()` maps `eastus2 -> eus2` automatically, and `resources.bicep` defaults `param location string = resourceGroup().location`.
- **Deterministic ARM resource naming:** `cafCompactUniqueName()` uses ARM's native `uniqueString(subscription().subscriptionId, resourceGroup().name, workloadName)` so Key Vault (`kv-...`), Storage (`st...`), and Foundry (`aif-...`) names remain globally unique and deterministic across redeployments.
- **Zero duplicated ARM resource ID strings:** `buildHubPrivateDnsZones(hubSubId, hubDnsRg)` and `buildConventionPlatformIds(spokeSubId, orgPrefix, env, region)` derive all 6 Hub Private DNS Zone IDs and Spoke/Platform resource IDs dynamically, while allowing single-field overrides for brownfield exceptions (shown in [`configs/cred-eus2-dev.bicepparam`](./configs/cred-eus2-dev.bicepparam)).

---

## 3. Day-1 Enterprise Constraints vs. Target CAF Standard

Every Day-1 enterprise accommodation is explicitly documented in code alongside the target Cloud Adoption Framework posture:

| Code Tag | Day-1 Enterprise Constraint | Day-1 Pattern in This Stamp | Target CAF Standard |
|---|---|---|---|
| **`[WORKAROUND #1]`** (`resources.bicep` vs. `main.bicep`) | `resourceGroups/write` is centrally provisioned rather than delegated to workload pipelines. | Deploy `resources.bicep` (`targetScope = 'resourceGroup'`) into the pre-provisioned RG via `az stack group create`. | Delegate `rg-<org>-*` creation to the OIDC pipeline under MG Azure Policies and switch to `main.bicep` (`az stack sub create`). |
| **`[WORKAROUND #2]`** (`modules/spoke-subnets.bicep`) | Service delegations (`Microsoft.App/environments`, PostgreSQL) are coupled to the workload stamp, or the spoke VNet arrives without pre-carved subnets. | `carveSubnetsEscapeHatch` creates child subnets sequentially (`@batchSize(1)`) inside the IS-allocated spoke VNet using scoped `subnets/write` + `subnets/join/action` while attaching IS route tables/NSGs and never mutating the parent VNet (`guard_whatif.py`). | Keep workload-managed subnets inside an IS-governed spoke VNet (`/22` UAT/PRD, `/24` compact DEV), or pass pre-provisioned `RG #1` subnet IDs when `subnets/write` is withheld. |
| **`[WORKAROUND #3]`** (`types.bicep` + `cred-eus2-dev.bicepparam`) | Split Private DNS (`privatelink.vaultcore.azure.net` hosted in spoke while other zones live in hub). | Each `privatelink.*` zone ID is independently overridable per environment; AVM PEs set `resourceGroupResourceId: resourceGroup().id` so PEs land in `RG #3`, not `RG #1`. | Register all `privatelink.*` zones centrally in the Connectivity Hub via Azure Policy `DeployIfNotExists`. |
| **`[WORKAROUND #4]`** (`GovernanceTags` in `types.bicep`) | Root-MG Deny policy requires exact space-key tag `'Department Name'`, including on ACA `ME_*` managed RGs. | `@sealed() type GovernanceTags` requires `'Department Name'` at compile time and stamps `allTags` onto the ACA Environment and every resource. | Retain required tags, supplemented by MG `Inherit a tag from the resource group` policies. |
| **`[WORKAROUND #5]`** (`existingContainerApps` in `resources.bicep`) | Re-running infrastructure Bicep must not roll back CI/CD-promoted container image tags. | `@nullIfNotFound() existing` reads each live Container App's active image (`existingContainerApps[idx].?properties...image ?? bootstrapImage`). | Infrastructure redeploys preserve live app tags automatically across `dev`, `uat`, and `prd`. |
| **`[WORKAROUND #6]`** (`keyVaultUrl` + `deploy-stack.sh`) | Out-of-band portal edits and inline `@secure()` parameters cause UAT/PROD configuration drift. | Zero inline app secret values in Bicep (`keyVaultUrl` + UAMI), `activeRevisionsMode: 'Single'`, and Deployment Stack `denyWriteAndDelete` excluding only OIDC principals. | Full declarative parity across `dev`, `uat`, and `prd` with out-of-band edits prevented by ARM Deny Assignments. |

---

### Container Apps release handoff and logging

Set `containerApps = {}` for a Plane 1 stamp that leaves Container App ownership to a separate Plane 2 release stack. Plane 1 still provisions the workload identity, Key Vault, and Application Insights, plus Foundry telemetry wiring when a project is deployed. Both entrypoints expose `appInsightsName` and `appInsightsResourceId` without emitting a connection string or instrumentation key.

When creating an isolated workload environment, set `workloadAcaInfrastructureResourceGroupName` at initial creation to override `ME_<env-name>`. It has no effect when reusing the shared environment.

When this stamp creates a workload Container Apps environment, it uses `azure-monitor` with a diagnostic setting that sends `ContainerAppConsoleLogs`, `ContainerAppSystemLogs`, and supported platform metrics to `sharedPlatform.logAnalyticsWorkspaceResourceId` without workspace keys. When the stamp reuses the shared environment, its owner manages logging.

### Foundry telemetry and isolation

In both thin-slice and dedicated mode, the project gets one `AppInsights` connection to workload Application Insights with `ProjectManagedIdentity` authentication. Local ingestion auth stays disabled. `Monitoring Metrics Publisher` is scoped to that component for both the project system-assigned identity (Foundry server-side spans) and `workloadIdentity` (runtime spans). When a hosted agent runs as a separate Foundry-created Agent Identity, grant that identity the same role separately on the component. See [Microsoft Learn](https://learn.microsoft.com/azure/foundry/observability/how-to/trace-ingestion-entra-authentication).

Connections are project-only by default. The workload identity gets project-scoped Azure AI User (Foundry User); it does not get account-wide Cognitive Services OpenAI User or Cognitive Services Speech User by default. A thin slice can opt in to `shareConnectionsToAll`, `grantAccountOpenAiUser`, or `grantSpeechUser` in `foundryHub`. In dedicated mode, set the same properties in `hostedAgents`, or use the corresponding RG-entrypoint parameters (`shareProjectConnectionsToAll`, `grantAccountOpenAiUser`, `grantSpeechUser`) if hosted agents are disabled. Enable an account grant only for workloads that need the corresponding direct service access. For other tool-specific permissions (such as Content Understanding Reader), grant only on the target tool resource.

Set `developerGroupPrincipalIds` to Entra security group **object IDs** (not client IDs) on either entrypoint. Each group receives Azure AI User only on the workload project (`<workload>-proj` by default), for interactive CLI/SDK access with Entra credentials. Omitting the list grants no developer access.

**Shared `agentHub` data access** (Foundry project managed identity, not the workload UAMI):

| `foundryHub` setting | Result when supplied |
|---|---|
| `allowedBlobContainerNames` | Exact allowlist of existing project Blob containers in the Hub RG. Each gets Storage Blob Data Contributor at container scope, with ABAC 2.0 matching the container name on blob reads (including list), writes, deletes, adds and moves. Container scope also bounds container management operations. |
| `cosmosIsolationScope` | Cosmos DB Built-in Data Contributor at `/dbs/<database>/colls/<container>` for each listed container. Omit `containerNames` only when the whole database belongs to this project. Never use database scope for a database shared by multiple projects. |

Omitting either setting preserves its legacy account-scoped grant. The settings narrow access; they do **not** create containers or change how Foundry names and routes to them. Verify that the Hub has provisioned the required stores and that the allowlists use the actual Foundry workspace ID and every container used by the selected runtime. [`cred-eus-dev`](configs/cred-eus-dev.bicepparam) uses illustrative IDs: replace them before deployment. Validate hosted-agent bootstrap and durable state access as well as file upload. Some runtime modes may require permissions this Contributor-only pattern intentionally does not grant; do not widen a shared assignment to work around a failure.

For brownfield rollout, inventory direct and inherited access, verify the scoped grants and permitted operations, then explicitly retire the old account-scoped Blob and Cosmos assignments through reviewed deployment. `detachAll` and incremental deployment do not revoke those grants automatically. Test that a second project's Blob and Cosmos data are denied before declaring isolation. Roll back only through reviewed deployment; reverting the inputs restores the broader trust boundary. Search roles and Cosmos control-plane permissions remain shared. Private connection visibility does not change RBAC. For strict physical isolation use `foundryHub = null` (Dedicated Hub).

For model deployments, `raiPolicyName` selects an existing account content policy. Optional `tags` apply to shared slice deployments only; the stamp's governance, `Workload`, and `DeploymentMode` values win on key conflicts.

**Existing projects:** Foundry accepts only one `AppInsights` connection per project. If one exists under a different name, adopt that name in the template or plan a migration before deploying the template's `app-insights` child; updating the old connection's auth type does not free the slot. Review legacy account-wide grants explicitly: `detachAll` can leave the previous OpenAI assignment in Azure even when the template stops declaring it.

## 4. Deployment Stacks, Snapshots & Drift Protection

1. **Offline PR Snapshot Gate (`0` Azure credentials):**
   ```bash
   az bicep snapshot \
     --file configs/cred-eus2-prd.bicepparam \
     --mode Validate \
     --deployment-name cred-eus2-prd \
     --subscription-id 00000000-0000-0000-0000-000000000103 \
     --resource-group rg-coe-credentialing-prd-eus2 \
     --location eastus2 \
     --tenant-id 00000000-0000-0000-0000-000000000001
   ```
   Fails PR CI in seconds if a module or naming refactor unintentionally alters any predicted ARM resource ID, SKU, identity, lock, or tag in [`tests/cred-eus2-prd.snapshot.json`](./tests/cred-eus2-prd.snapshot.json).

2. **Safe Dry-Run (`what-if` + Fail-Closed Boundary Guard):**
   ```bash
   ./scripts/deploy-stack.sh \
     --scope rg \
     --subscription <sub-id> \
     --resource-group rg-coe-credentialing-dev-eus2 \
     --stack-name stack-credentialing-dev \
     --parameters configs/cred-eus2-dev.bicepparam
   ```

3. **Greenfield Deployment Stack Apply (`DEV` vs. `UAT`/`PRD` Drift Protection):**
   - **RBAC prerequisite:** Bind **`Azure Deployment Stack Owner`** (not `Deployment Stack Contributor`, which lacks `Microsoft.Resources/deploymentStacks/manageDenySetting/action` when `deny-settings-mode != none`) to the workload OIDC identity, and place the stack at **subscription scope** (`--scope sub` via `main.bicep`) so RG-level access cannot delete the stack or strip its deny assignment.
   - **OIDC prerequisite:** Delegate `Microsoft.Authorization/roleAssignments/write` to the deploying OIDC identity at the assignment scopes, with [Azure ABAC conditions](https://learn.microsoft.com/azure/role-based-access-control/delegate-role-assignments-overview) limiting it to approved non-admin runtime and data roles. This is separate from the permission to deploy resources. Key Vaults in this architecture use `enableRbacAuthorization: true`; their data-plane grants must be provisioned by RBAC, not access policies.
   - Use `--deny-settings-excluded-actions` and `--deny-settings-excluded-principals` for reviewed exceptions; `--excluded-actions` and `--excluded-principals` remain CLI aliases. Limit excluded principals to five Microsoft Entra security-group object IDs. Exclude only approved groups, for example break-glass and Private DNS policy remediation.
   - **Container App releases:** Do not pass `--deny-settings-excluded-actions Microsoft.App/containerApps/write` on a UAT/PRD stateful infrastructure stack with `denyWriteAndDelete`. This exempts the entire Container App ARM write operation, including ingress, identity, secrets, and registry configuration, not just the image. Put the Container App in a separate release stack whose pipeline promotes immutable image digests only, with no overlapping stack ownership. If separation is not feasible, enforce compensating Azure Policy for the allowed private ACR login server, internal ingress, and required user-assigned managed identity (UAMI) before approving an exception.
   - **`DEV` greenfield apply (`denyDelete` + orphan cleanup):**
     ```bash
     ./scripts/deploy-stack.sh \
       --scope sub \
       --subscription <dev-sub-id> \
       --location eastus2 \
       --stack-name stack-credentialing-dev \
       --parameters configs/cred-eus2-dev.sub.bicepparam \
       --action-on-unmanage deleteResources \
       --allow-delete \
       --deny-mode denyDelete \
       --deny-settings-excluded-principals "<breakglass-group-oid>,<policy-dine-group-oid>" \
       --apply
     ```
   - **`UAT` / `PRD` greenfield apply (`denyWriteAndDelete` + `detachAll` stateful safety, paired with `Reader` human RG RBAC):**
     ```bash
     ./scripts/deploy-stack.sh \
       --scope sub \
       --subscription <prd-sub-id> \
       --location eastus2 \
       --stack-name stack-credentialing-prd \
       --parameters configs/cred-eus2-prd.sub.bicepparam \
       --action-on-unmanage detachAll \
       --deny-mode denyWriteAndDelete \
       --deny-settings-excluded-principals "<breakglass-group-oid>,<policy-dine-group-oid>" \
       --apply
     ```

4. **Two-Step Key Vault Secret Seeding (Day-1 Bootstrap):**
   - **Step 1 (Initial Stamp):** `configs/*.bicepparam` default `secretBindings: []` so the first Deployment Stack run provisions the private Key Vault, Private Endpoint, and UAMI `Key Vault Secrets User` RBAC without failing Container App creation on a not-yet-seeded secret.
   - **Step 2 (Out-of-Band Secret Seed + Bind):** Seed application secrets over Private Link (`az keyvault secret set --vault-name <kv-name> --name <secret-name> --file ...`), then add the `{ appSecretName, keyVaultSecretName, envVarName }` entry under `secretBindings` and re-run `./scripts/deploy-stack.sh --apply`.

---

## 5. Directory Layout & Validation Commands

```text
examples/bicep-ai-workload-stamp/
├── bicepconfig.json                      # Compile-time linter rules (errors on untyped objects/unused params)
├── main.bicep                            # Subscription-scoped CAF entrypoint (creates RG + AVM Budget + resources.bicep)
├── resources.bicep                       # Day-1 RG-scoped workload stamp (AVM modules + @nullIfNotFound)
├── types.bicep                           # @export() @sealed() User-Defined Types
├── functions.bicep                       # @export() CAF region map & DRY naming/ID builder functions
├── modules/
│   └── spoke-subnets.bicep               # @batchSize(1) cross-RG serialized subnet escape-hatch module
├── configs/
│   ├── common.bicepparam                 # Shared base parameters (location, orgPrefix, DataZone models)
│   ├── cred-eus2-dev.bicepparam          # Day-1 RG-scoped DEV config (carveSubnetsEscapeHatch + Hosted Agents)
│   ├── cred-eus2-dev.sub.bicepparam      # Greenfield subscription-scoped DEV config (`main.bicep`)
│   ├── cred-eus2-uat.bicepparam          # UAT config (4-RG clean references + Burstable PG18)
│   ├── cred-eus2-prd.bicepparam          # PRD RG-scoped config (ZoneRedundant PG18 + ZRS + stateful locks)
│   └── cred-eus2-prd.sub.bicepparam      # PRD subscription-scoped config (`main.bicep`)
├── tests/
│   ├── cred-eus2-dev.snapshot.json       # Offline `az bicep snapshot` fixture (subnet carving + BYO-VNet Hosted Agents)
│   └── cred-eus2-prd.snapshot.json       # Offline `az bicep snapshot` fixture (ZoneRedundant PG18 + stateful locks)
└── scripts/
    ├── guard_whatif.py                   # Fail-closed what-if RG/VNet/delete guard & cosmetic noise filter
    └── deploy-stack.sh                   # Lint -> build-params -> what-if guard -> az stack create runner
```

## East US (`eus`) development reference

The four-root catalog is `bicep-ai-spoke-network` (RG #1, connectivity),
`bicep-ai-shared-services` (RG #2, regional platform), `bicep-ai-foundry-hub`
(Hub RG, Foundry and shared agent stores), and `bicep-ai-workload-stamp`
(RG #3, per use case).

[`cred-eus-dev`](configs/cred-eus-dev.bicepparam) carves only `snet-pe` and the
ACA infrastructure subnet in an existing workload-dedicated spoke. It keeps Key
Vault and Blob on Private Link and creates an internal Consumption-only ACA
environment with zero minimum app replicas ([no replica compute charge at zero replicas](https://learn.microsoft.com/azure/container-apps/billing#no-replicas-are-running);
networking and other services can still incur charges). It creates a thin-slice
Foundry project and `caphostproj` in East US Hub 01 and deploys Entra-only
PostgreSQL 18 (`Standard_B2ms`, Burstable, 64 GiB, HA disabled).

### PostgreSQL 18 networking modes

- **`privateEndpoint` (recommended for greenfield hub-spoke):** Set
  `postgres.networkingMode` to `privateEndpoint` and supply the `snet-pe` ID in
  `network.privateEndpointSubnetResourceId`, even if the stamp carves the subnet.
  Do not set `network.postgresDelegatedSubnetResourceId` or a PostgreSQL subnet
  prefix. The server has no VNet injection or public access; the private endpoint
  lives in the workload resource group. This avoids PostgreSQL
  `serviceAssociationLinks` writes on `CanNotDelete`-locked central IT VNets and
  the need for a custom per-server delegated DNS zone. The endpoint still needs
  permission to join the shared subnet; carving still requires subnet write access.
- **Private Link DNS:** Set `network.postgresPrivateDnsZoneResourceId` to the hub's
  `privatelink.postgres.database.azure.com` zone ID to create an explicit DNS zone
  group. Omit it only when central IT manages the zone group with an Azure Policy
  `DeployIfNotExists` assignment. Ensure the zone is linked or resolvable from
  client VNets and verify the server FQDN resolves to the endpoint before cutover.
- **`delegatedSubnet` (default when omitted):** Keep the existing PostgreSQL
  delegated subnet ID or carved PostgreSQL prefix and the DNS zone ID for the
  delegated server. Ensure that zone is linked to the server's VNet. For a
  cross-subscription delegated DNS zone, also register
  `Microsoft.DBforPostgreSQL` in the DNS subscription.

**Migration guardrail:** VNet injection to Private Link is not an in-place toggle
in this stamp. Use `privateEndpoint` for a greenfield server or a blue/green
restore to a new server, never to convert an existing VNet-injected server in
place. A separate service-managed network migration is not part of this stamp.
Confirm PostgreSQL version and SKU availability in the target region and
subscription before deployment.

Pass `--approved-supernet <CIDR>` and/or `--reserved-cidrs-file <FILE>` to
`scripts/deploy-stack.sh` or `scripts/guard_whatif.py`. The file accepts a JSON
array of CIDR strings or one CIDR per line with `#` comments. The guard checks
visible VNet/subnet Create and Modify prefixes and always rejects Foundry-reserved
ranges on agent subnets. It does not discover live reservations or verify peering.

## Optional Azure HorizonDB

- Keep the existing PostgreSQL 18 Flexible Server configs as-is. For HorizonDB, start from [`msgpt-horizondb-eus-dev.bicepparam`](configs/msgpt-horizondb-eus-dev.bicepparam): set `horizonDb` with an Entra administrator and omit `postgres`.
- Use a pre-provisioned PE subnet via `network.privateEndpointSubnetResourceId`, or leave that ID empty (`''`) and set `network.carveSubnetsEscapeHatch` with `privateEndpointSubnetPrefix` to carve the PE subnet.
- Pass `network.horizonDbPrivateDnsZoneResourceId` for `privatelink.horizondb.azure.com` and link the zone to the client VNet. No delegated database subnet is required.
- The read-write endpoint uses `<cluster-name>` as its group ID; the optional read-only endpoint uses `<pool-name>` (`defaultpool`). Register `Microsoft.HorizonDb` in the deployment subscription before opting in.
