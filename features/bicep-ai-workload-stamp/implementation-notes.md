# Implementation Notes — Bicep AI Workload Stamp

## Keyless Foundry telemetry and least-privilege deployment

- Both modes declare one project-scoped `AppInsights` connection using `ProjectManagedIdentity`, and grant Monitoring Metrics Publisher on the workload Application Insights component to the project system-assigned identity and workload UAMI. A separate hosted Agent Identity, if used, needs its own grant.
- Connection sharing and account-wide OpenAI/Speech grants are opt-in. Shared Agent Hub store RBAC remains service-scoped; dedicated mode is the boundary for hard data-plane isolation.
- The runner accepts the Azure CLI deny-setting flag names and preserves the old aliases. Keep broad Container App ARM writes out of UAT/PRD stateful stack exceptions; use a separate digest-only release stack or compensating Azure Policy. The OIDC deployer needs ABAC-constrained `Microsoft.Authorization/roleAssignments/write` for approved non-admin roles, including RBAC Key Vault grants.
- Existing projects must reconcile the single App Insights connection and review legacy role assignments retained by `detachAll`. Offline DEV/PRD baselines cover dedicated and thin-slice defaults respectively.

## 2026-12-07 — Dynamic Budget Dates and Deployment Cost Attribution

- Budget defaults now derive the ISO-8601 first day of the current UTC month, so
  subscription configurations do not carry a stale hardcoded month.
- Thin-slice model deployments now add explicit `Workload` and `DeploymentMode`
  tags while retaining the shared governance tags for cost attribution.
- Derived storage endpoints now use the active Azure cloud's storage DNS suffix,
  with diagnostic suppression limited to endpoints that lack an equivalent suffix property.

## 2026-12-07 — Shared Functional Foundry Hub Thin-Slice Mode (`foundryHub` + `modules/hub-project-slice.bicep`)

- **3-Tier Separation (`Shared Platform` -> `Foundry Hub` -> `Thin Use-Case Slice`):**
  Added optional `param foundryHub FoundryHubRefs?` and cross-RG helper
  `modules/hub-project-slice.bicep` (`scope: resourceGroup(hubSubId, hubRg)`).
  When `foundryHub` is supplied (`cred-eus2-uat`, `cred-eus2-prd`, `cred-eus2-prd.sub`),
  the workload RG deploys zero duplicate Foundry accounts, AI Search services,
  Cosmos DB accounts, or ACA Environments — keeping only the use-case UAMI,
  App Insights, Key Vault, Storage, optional PostgreSQL Flexible Server, and
  Container Apps on the Shared ACA Environment while provisioning `<workload>-proj`,
  serialized `@batchSize(1)` `<workload>-<model>` deployments with per-use-case
  TPM rate caps and FinOps tags, and an explicit project `capabilityHost` bound
  to the Hub's shared Search, Cosmos DB, and Agent Blob Storage. Leaving
  `foundryHub = null` (`cred-eus2-dev`) preserves dedicated-hub isolation when
  Control, Billing, Quota, or Performance envelopes require a separate hub.

## 2026-12-01 — Architectural & Bicep `v0.46.1` Decisions (Staged Across Slices 1–3)

- **Slice Rollout (`<= 800` prod LOC per PR):** Slice 1 ships `bicepconfig.json`,
  `types.bicep`, `functions.bicep`, `modules/spoke-subnets.bicep`, and
  `scripts/guard_whatif.py`; Slice 2 adds `resources.bicep`; Slice 3 adds
  `main.bicep`, `configs/*.bicepparam`, `tests/cred-eus2-prd.snapshot.json`,
  `scripts/deploy-stack.sh`, and `az bicep snapshot --mode Validate` in PR CI.
- **Idiomatic Microsoft Bicep File Layout (`main.bicep` + `resources.bicep` + `modules/`):**
  Follows AVM `BCPNFR23` and `azd` / Foundry CLI conventions: `main.bicep`
  (`targetScope = 'subscription'`), `resources.bicep` (`targetScope = 'resourceGroup'`),
  `types.bicep`, `functions.bicep`, and `modules/spoke-subnets.bicep` (for the
  cross-RG child subnet escape hatch), replacing the custom budget helper with
  pinned `br/public:avm/res/consumption/budget/rg-scope:0.1.0`. Teams blocked by
  central-IT manual RG tickets deploy `resources.bicep` via `az stack group create`
  on Day 1 and promote to `main.bicep` (`az stack sub create`) with zero workload
  refactor once subscription-scoped OIDC RG RBAC is granted.
- **Explicit `resourceGroupResourceId: resourceGroup().id` on AVM Private Endpoints:**
  Verified against `avm-common-types:0.6.1` (`privateEndpointSingleServiceType`):
  omitting `resourceGroupResourceId` defaults Private Endpoint creation to the
  **subnet's** Resource Group (`RG #1` Network RG), which fails `AuthorizationFailed`
  under least-privilege CAF split-RG RBAC. Setting `resourceGroupResourceId: resourceGroup().id`
  places the PE and NIC inside the Workload RG (`RG #3`) while joining the Network
  RG's PE subnet.
- **Live Container Image Preservation via `@nullIfNotFound()`:** Because Bicep has
  no HCL `lifecycle { ignore_changes = [image] }`, `resources.bicep` declares
  `@nullIfNotFound() resource existingApiApp ... existing` and resolves
  `existingApiApp.?properties.template.containers[0].image ?? app.bootstrapImage`,
  preventing infrastructure redeploys from rolling back CI/CD-promoted container tags.
- **Pinned MCR AVM Versions (verified live on `mcr.microsoft.com` 2026-12-01):**
  - `br/public:avm/res/consumption/budget/rg-scope:0.1.0`
  - `br/public:avm/res/managed-identity/user-assigned-identity:0.6.0`
  - `br/public:avm/res/insights/component:0.8.0`
  - `br/public:avm/res/key-vault/vault:0.15.0`
  - `br/public:avm/res/storage/storage-account:0.33.3`
  - `br/public:avm/res/cognitive-services/account:0.19.3`
  - `br/public:avm/res/db-for-postgre-sql/flexible-server:0.16.2`
  - `br/public:avm/res/app/managed-environment:0.17.1`
  - `br/public:avm/res/app/container-app:0.23.1`

## 2026-12-02 — Bicep MCP (`v0.49.2`) Best-Practices & Elegance Pass

- **Omitted explicit `name:` on all `module` declarations:** Per `Azure.Bicep.McpServer`
  `get_bicep_best_practices` (General #1), modern Bicep 2.0 auto-generates collision-safe
  nested deployment names from `uniqueString('<symbol>', deployment().name)`. Removing
  hardcoded `name:` strings eliminates nested-deployment collisions on concurrent runs;
  `az bicep snapshot` passes `--deployment-name cred-eus2-prd` so offline preflight
  inlines nested module outputs cleanly.
- **Replaced local `modules/acr-pull-role.bicep` with `br/public:avm/ptn/authorization/resource-role-assignment:0.1.2`:**
  Preserves the deterministic resource-scoped `AcrPull` `roleAssignments` GUID on the
  shared registry in `RG #2` while keeping `modules/spoke-subnets.bicep` as the sole
  local helper module.
- **Typed `@export()` map, safe `.?`/`??` access, single-line comments, and `v0.49.2` GA APIs:**
  Typed `var cafRegionShortMap { *: string }`, replaced non-null `!` assertions with
  `.?` + `??` (`use-safe-access: error` in `bicepconfig.json`), removed `// ====`
  banner comments, formatted all files via `az bicep format`, and updated raw/existing
  resources + PR CI pin to Bicep `v0.49.2` (`Microsoft.CognitiveServices/accounts/projects@2026-09-01`,
  `Microsoft.App/containerApps@2026-07-01`).
- **Opt-In BYO-VNet Foundry Standard / Hosted Agents & Greenfield Deployment Stack Guardrails:**
  Added optional `HostedAgentWorkloadSpec` (`hostedAgents`) to `types.bicep`,
  `resources.bicep`, and `main.bicep`, provisioning a dedicated `snet-agent`
  (`Microsoft.App/environments` delegation, fail-closed if pointed at the ACA
  subnet), Foundry `networkInjections` (`scenario: 'agent'`), private-only
  `br/public:avm/res/search/search-service:0.13.1` and
  `br/public:avm/res/document-db/database-account:0.21.2`, AAD project
  `connections@2026-09-01`, Entra + Cosmos SQL data-plane RBAC for the project
  managed identity, and `projects/capabilityHosts@2026-09-01` (relying on the
  RP-managed account capability host to avoid HTTP 409 conflicts). Updated
  `scripts/deploy-stack.sh` to support `--excluded-actions` and fail closed when
  `--excluded-principals` exceeds Azure's 5-principal silent limit, and added
  `tests/cred-eus2-dev.snapshot.json` to validate the Hosted Agent + compact
  `/24`-compatible (`3 x /26`) subnet-carving path offline in PR CI.

## East US (`eus`) reference and CIDR policy

The four-root catalog is `bicep-ai-spoke-network` (RG #1, connectivity),
`bicep-ai-shared-services` (RG #2, regional platform), `bicep-ai-foundry-hub`
(Hub RG, Foundry and shared agent stores), and `bicep-ai-workload-stamp`
(RG #3, per use case).

[`cred-eus-dev`](../../examples/bicep-ai-workload-stamp/configs/cred-eus-dev.bicepparam) carves PE, ACA, and PostgreSQL
subnets in an existing workload-dedicated spoke (`vnet-coe-cred-dev-eus`). It
creates an internal Consumption-only ACA environment with zero minimum app
replicas ([no replica compute charge at zero replicas](https://learn.microsoft.com/azure/container-apps/billing#no-replicas-are-running);
networking and other services can still incur charges). It creates a thin-slice project and `caphostproj` in East
US Hub 01 and deploys Entra-only PostgreSQL 18 (`Standard_B2ms`, Burstable,
64 GiB, HA disabled) in the delegated subnet. Provision and link the delegated
PostgreSQL DNS zone and confirm SKU/version availability in the target subscription.
For a cross-subscription zone, also register `Microsoft.DBforPostgreSQL` in the
DNS subscription.

Pass `--approved-supernet <CIDR>` and/or `--reserved-cidrs-file <FILE>` to
`scripts/deploy-stack.sh` or `scripts/guard_whatif.py`. The file accepts a JSON
array of CIDR strings or one CIDR per line with `#` comments. The guard checks
visible VNet/subnet Create and Modify prefixes and always rejects Foundry-reserved
ranges on agent subnets. It does not discover live reservations or verify peering.
