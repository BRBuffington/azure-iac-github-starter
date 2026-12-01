# Regulated AI Workload Stamp (Idiomatic Bicep + Deployment Stacks + Central-IT Escape Hatch)

**Status:** IN PROGRESS — Slice 1 of 3 (Foundation types, naming helpers, child spoke-subnets module, and fail-closed `what-if` guard; Slice 2 lands `resources.bicep`; Slice 3 lands `main.bicep`, `configs/*.bicepparam`, snapshot baseline, and stack runner)

## Goal

Provide a copyable, client-agnostic **Bicep AI Workload Landing Zone stamp** under
`examples/bicep-ai-workload-stamp/` that brings modern Bicep (`v0.46+`) to parity
with this repository's settled Terraform fleet conventions (`1` shared entrypoint +
`configs/<scope>-<region>-<env>.bicepparam` + `extends` inheritance + pinned Azure
Verified Modules + offline snapshot drift gates + Deployment Stacks) while
explicitly documenting and solving six real-world enterprise central-IT constraints.

## Ownership & Architecture Boundary

- **Target CAF 4-RG Separation:** Assumes Platform Connectivity (`RG #1`: Hub/Spoke
  VNet, subnets, NSGs, route tables, centralized `privatelink.*` Private DNS) and
  Shared AI Platform (`RG #2`: shared Log Analytics workspace, shared Container
  Registry, optional shared AI Gateway / Container Apps Environment) are owned
  outside the application stamp and passed in as explicit ARM resource IDs.
- **Dual Entrypoints (Normal CAF vs. Central-IT Escape Hatch):**
  1. `main.bicep` (`targetScope = 'subscription'`): **Normal CAF Standard** —
     declaratively creates/manages the workload Resource Group, attaches an RG
     Cost Management budget via `br/public:avm/res/consumption/budget/rg-scope:0.1.0`,
     and invokes `resources.bicep`.
  2. `resources.bicep` (`targetScope = 'resourceGroup'`): **Day-1 Central-IT Escape
     Hatch** — deploys directly into a pre-provisioned Resource Group when central
     IT withholds `Microsoft.Resources/subscriptions/resourceGroups/write` behind
     manual tickets, optionally provisioning serialized child subnets on an
     `existing` VNet (`modules/spoke-subnets.bicep`, `@batchSize(1)`) when subnets
     were not pre-carved.
- **No Statefile Bootstrapping:** Uses **Azure Deployment Stacks** (`az stack group`
  / `az stack sub`) as the ARM-native lifecycle manifest (`--action-on-unmanage`
  for orphan cleanup, `--deny-settings-mode` + `--deny-settings-excluded-principals`
  to prevent portal click-ops drift) paired with offline **`az bicep snapshot`**
  baselines for credential-free PR refactor verification.
- **Zero Inline App Secrets or Image Rollbacks:** Binds Container App secrets via
  Key Vault `keyVaultUrl` + User-Assigned Managed Identity (`Single` revision mode)
  and preserves live CI/CD-promoted container images across infrastructure
  redeploys via `@nullIfNotFound() existing` lookup.

## Constraints

- Strictly client-agnostic, un-applied reference example for `BRBuffington/azure-iac-github-starter`
  (recorded in `DECISIONS.md`; does not deploy, swap, or retire any live Azure
  infrastructure, authentication boundary, or `MSX_LLM` `regressions/`/`leverages/`/`infra-inventory/`
  inventory): zero customer names, tenant IDs, real subscription GUIDs, internal
  hostnames, or employee email addresses.
- Every enterprise workaround in `resources.bicep`, `main.bicep`, `types.bicep`,
  `configs/common.bicepparam`, and `scripts/` must carry an inline
  `WORKAROUND vs. NORMAL CAF STANDARD` engineering note explaining *why* the
  workaround exists and when to retire it.
- All networked PaaS data planes (`Key Vault`, `Storage`, `Foundry AIServices`,
  optional `PostgreSQL Flexible Server`) enforce `publicNetworkAccess = 'Disabled'`,
  keyless/RBAC auth (`disableLocalAuth = true`, `allowSharedKeyAccess = false`),
  and explicit `resourceGroupResourceId: resourceGroup().id` on AVM Private
  Endpoints so PEs land in the Workload RG even when the VNet lives in a separate
  Network RG.

## Success Criteria

1. `az bicep lint` and `az bicep build` pass with zero errors/warnings on
   `types.bicep`, `functions.bicep`, `modules/spoke-subnets.bicep`, `resources.bicep`,
   and `main.bicep`.
2. `az bicep build-params` compiles `cred-eus2-dev.bicepparam`,
   `cred-eus2-uat.bicepparam`, `cred-eus2-prd.bicepparam`, and
   `cred-eus2-prd.sub.bicepparam` (demonstrating `extends './common.bicepparam'`).
3. `az bicep snapshot --mode Validate` passes offline against the committed
   `tests/cred-eus2-prd.snapshot.json` baseline without Azure credentials.
4. `scripts/guard_whatif.py` blocks unauthorized RG/VNet creates/deletes on
   `what-if` JSON, fails closed on malformed/empty input, and separates cosmetic
   ARM noise from material drift.
5. Deterministic Python contract tests (`test_bicep_ai_workload_stamp.py`) and
   GitHub Actions CI (`terraform-validate.yml` + `actionlint`) pass cleanly.
