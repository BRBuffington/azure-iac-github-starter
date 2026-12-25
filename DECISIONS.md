# Decisions & learned guardrails

A living, append-only record the agent — and humans — read **before** making a
choice, so a decision is made once, not re-litigated every session. This is the
operational companion to [`docs/architecture-decisions.md`](docs/architecture-decisions.md)
(the big, cited architecture decisions): this file captures the smaller,
accumulating decisions and the gotchas you hit along the way.

> **Agent:** read this file before any non-trivial change. If a decision below
> already covers what you're about to do, follow it. After you make a new durable
> decision — or hit a gotcha worth not repeating — append an entry here.

## Decisions

Newest first. One entry per decision: `### YYYY-MM-DD — summary`, then 1–3
sentences of *why*.

### 2026-12-25 — Remove the advisory LLM council

This supersedes the 2026-06-26 decision: GitHub Models retired, and the
fail-soft check stayed green even though it no longer reviewed pull requests.
We removed the workflow, script, and guide. Native GitHub Copilot code review is
optional and advisory; adopters configure it, and this starter does not enable it.

### 2026-12-24 — Pin live traffic before creating an ACA release candidate

The independent `bicep-aca-promotion` example builds and scans once, then passes
the same digest through dev and reviewer-gated `prd`. Pinning traffic to a named
revision prevents ACA's `latest` routing from moving traffic before the candidate
passes its smoke test; retain the previous revision for recovery.

### 2026-12-16 — Separate runner workflow identities from runner execution

Bicep CD federates and reconciles Plan trust only; the wizard verifies `<tier>-apply` reviewers. `carveRunnerSubnetPrefix` owns only the delegated subnet.

### 2026-12-16 — Keep private runner bootstrap inputs local and replayable

The APN wizard (`Start-RunnerBootstrap.ps1`) generates ignored parameter pairs,
derives the workload and environment from the subscription-scope RG name, and runs
guarded `what-if` before prompting to apply the Day-0 Deployment Stack with
`denyDelete` (or stopping cleanly under `-PreviewOnly`). Confirmed applies record
`tags.GitHubId` for Stage 4 and pin `effectiveParametersFile` in
`configs/runner-bootstrap.inputs.json` to preserve network ownership on replay.
Teams skipping local Day-0 apply can promote generated existing-subnet
`.bicepparam` files directly through `bicep-cd.yml` for Day 0 and Day 2.
The default workflow rejects dedicated VNet (`createRunnerVnet`) changes; for
Day 0 and Day 2, use the wizard or `Deploy-GitHubRunnerStack.ps1 -AllowOwnedVNet`,
or pass `--allow-owned-vnet` (plus `--owned-rg-id "/subscriptions/<subId>/resourceGroups/<rgName>"` at
resource-group scope) in the runner guard step of your private copy of `bicep-cd.yml`.

### 2026-12-15 — Separate Foundry evaluation query connectivity from dataset access

`examples/foundry-private-monitor-eval/` defaults to an Azure Monitor private endpoint
with `Open` scope policies to avoid blocking out-of-scope Monitor traffic on shared
DNS; an explicit mode instead allows two public HTTPS query hosts from the Foundry
subnet. Neither mode changes public access flags on monitoring resources, so the
managed **Create dataset > From traces** workflow has separate network prerequisites.

### 2026-12-14 — Promote Plane 2 Container App releases by verified digest

`.github/workflows/aca-app-release.yml` separates synthetic `feat/* -> dev-pilot`
validation from protected `RELEASE_BRANCH` (`main` default; align `<env>-apply`
deployment-branch rules when overriding) digest promotion, requiring
`promote-digest` in `uat` and `prd` rather than rebuilding source. Private builds
use `runner-buildx` on VNet-injected runners or `acr-agent-pool` (`ACR_AGENT_POOL`
required so Quick Tasks never run outside the VNet), protected applies recheck
the reviewed SHA, target, digest, and `--owned-rg-id` what-if under a separate
OIDC identity, and post-apply checks record revision health, rollback digest, and
optional Foundry `ExternalAgentDefinition` registration.

### 2026-12-14 — Isolate mutable Container App releases in a dedicated Plane 2 Bicep stamp

`examples/bicep-aca-app-release/` owns `Microsoft.App/containerApps` exclusively
so Plane 1 infrastructure stacks can omit `containerApps` (`{}`) and retain full
`denyWriteAndDelete` protection without `Microsoft.App/containerApps/write`
exclusions. The stamp requires `<bound-registry>/<repo>@sha256:<64-hex>` digests,
restricts `pilot` releases to `dev` in `Single` revision mode, resolves the
dedicated server-side `Microsoft.Insights/components` connection string
symbolically while keeping `OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT`
hard-set to `'false'`, and fails closed in `guard_whatif.py` on deletes or
non-Container-App changes.

### 2026-12-14 — Separate VNet containment, release-branch guard, and Plane 2 telemetry handoff

The East US UAT portfolio uses `10.240.8.0/21`; Azure Policy checks explicit VNet
prefix containment across `addressPrefixes[*]`, Azure RBAC controls deployment
access, and IPAM or CI reservation checks prevent overlap. UAT/PRD applies
require the validated repository-scoped `RELEASE_BRANCH` GitHub variable
(`main` default; align `uat-apply` and `prd-apply` environment deployment-branch
rules whenever overriding `main`), ACA Managed Environments expose an optional
`infrastructureResourceGroupName` creation-time override while preserving
`ME_<env-name>` defaults, and `bicep-ai-workload-stamp` exports non-secret
`appInsightsName` and `appInsightsResourceId` outputs for separate Plane 2
Container App stacks.

### 2026-12-09 — Separate read-only Bicep preview from approved stack changes

Use `bicep-cd.yml` for manual and reusable promotion, not push or PR applies.
The Repo Admin owns `<env>` and `<env>-apply`, their OIDC variables, independent
apply reviewers, and `main`-only UAT/PRD apply policy; the Org Admin is needed only
for org-managed private runners. The `-apply` job refreshes the guarded preview at
the reviewed SHA with a separate identity before running stack what-if and a
detach-only update. Stack what-if needs write access to stored preview results,
so it stays on the approved side of the gate.

### 2026-12-09 — Prefer the official ACA image and split Plan/Apply OIDC identity

For `acaJob`, recommend Microsoft's official `Azure/avm-container-images-cicd-agents-and-runners`
`github-runner-aca` image, optionally built or mirrored into private ACR by a separately
governed ACR Task and always pinned by digest. Pair the runner stamp with distinct
least-privilege Plan and Apply user-assigned managed identities plus GitHub federated
credentials from `avm/res/managed-identity/user-assigned-identity:0.6.0`; the runner
execution identity is not either deployment identity.

Do not consume `avm/ptn/dev-ops/cicd-agents-and-runners:0.3.2` directly: its inline PAT
handling, organization-wide polling when `repos` is `null`, and resource-group
`Contributor` grant are unnecessarily broad. The checked-in stamp instead keeps image,
GitHub control plane, runner execution, and Azure deployment permissions separate.

### 2026-12-08 — Separate runner infrastructure from GitHub runner ownership

Use `examples/bicep-github-runners/` to stamp either APN Azure NetworkSettings or an
ephemeral ACA job and its identity; GitHub groups, pool bindings, and private network
policy remain separately governed. Slice 2 ships both Bash and PowerShell 7 guarded
stack entrypoints plus `guard_whatif.py`: previews are dry-run by default, apply requires
an explicit deny mode, and unmanaged resources are detached rather than deleted. The
PowerShell stack runner registers `GitHub.Network`, performs preflight checks, verifies
post-deploy `tags.GitHubId`, and hands that value to the separately governed
`Sync-GitHubPrivateRunner.ps1` control-plane flow. ACA bootstrap defers the job until a
Key Vault reference is available.

### Use East US reference configurations without moving connectivity ownership

The four-root catalog is `bicep-ai-spoke-network` (RG #1, connectivity),
`bicep-ai-shared-services` (RG #2, regional platform), `bicep-ai-foundry-hub`
(Hub RG, Foundry and shared agent stores), and `bicep-ai-workload-stamp`
(RG #3, per use case).

`platform-eus-dev` and `hub01-eus-dev` use pre-provisioned East US subnet IDs;
`cred-eus-dev` carves subnets on a separate workload spoke, joins Hub 01, and
uses a local Consumption ACA environment and Entra-only Burstable PostgreSQL 18.
The connectivity hub stays in East US 2; per-zone IDs support phased DNS
consolidation without encoding a resource move. Snapshots do not prove regional
capacity, connectivity, or migration continuity.

Pass `--approved-supernet <CIDR>` and/or `--reserved-cidrs-file <FILE>` to
`scripts/deploy-stack.sh` or `scripts/guard_whatif.py`. The file accepts a JSON
array of CIDR strings or one CIDR per line with `#` comments. The guard checks
visible VNet/subnet Create and Modify prefixes and always rejects Foundry-reserved
ranges on agent subnets. It does not discover live reservations or verify peering.

### 2026-12-08 — Own AI spoke addressing in a separate connectivity stamp
`examples/bicep-ai-spoke-network/` owns RG #1 networking and emits a typed VNet/subnet ID handoff. Use one approved `/21` for deterministic portfolio carving or governed AVNM IPAM allocation for dedicated spokes, never both. The what-if gate checks visible CIDRs; the network owner must separately verify pool reservations and actual IPAM allocations before routing or workload attachment.

### 2026-12-08 — Keyless Foundry project AppInsights trace wiring, least-privilege project RBAC, and split release-stack guidance
`examples/bicep-ai-workload-stamp/` now wires a single `AppInsights` project connection (`authType: 'ProjectManagedIdentity'` with `metadata.ApplicationInsightsConnectionString`) in both thin-slice and dedicated-Foundry modes while granting `Monitoring Metrics Publisher` to both the Foundry project's system-assigned managed identity and the workload runtime identity. Project connections default `isSharedToAll` to `false` and account-scoped `Cognitive Services OpenAI User` becomes opt-in (`grantAccountOpenAiUser: false`) alongside project-scoped `Azure AI User`, preventing unintended cross-project model access on shared Agent Hubs. All three `scripts/deploy-stack.sh` runners accept canonical `--deny-settings-excluded-actions` / `--deny-settings-excluded-principals` flags while documenting why stateful `denyWriteAndDelete` infrastructure stacks must stay separate from digest-only Container App release stacks.

### 2026-12-07 — Functional Foundry hub Bicep stamp and thin use-case slice pattern (un-applied starter catalog, 3 PR slices)
Adding `examples/bicep-ai-foundry-hub/` and thin-slice `foundryHub` composition across three
`<= 800` prod LOC PR slices as client-agnostic, un-applied reference examples in this starter
catalog (no live Azure infrastructure, authentication model, or external inventory is deployed
or retired). Separating the middle Foundry Hub tier (`agentHub` with an exclusive delegated
agent subnet plus shared Hub Foundry IQ, Cosmos DB, and Agent Blob stores, or `gatewayHub`
model-only endpoints behind Shared APIM) lets co-governed use cases deploy lightweight projects
and tagged rate-capped deployments on shared hub stores while retaining dedicated-hub escape
hatches when control, billing, quota, or performance envelopes require isolation.

### 2026-12-01 — Dual-scope Bicep AI workload stamp reference example (un-applied starter catalog, 3 PR slices)
Adding `examples/bicep-ai-workload-stamp/` across three `<= 800` prod LOC PR slices (Slice 1:
foundation types, naming functions, spoke-subnets helper, and fail-closed `what-if` guard;
Slice 2: `resources.bicep` workload RG stamp; Slice 3: `main.bicep` subscription wrapper,
`configs/*.bicepparam`, stack runner, and `az bicep snapshot --mode Validate` PR CI gate) as a
client-agnostic, un-applied reference example in this starter catalog (no live Azure
infrastructure, authentication model, or external inventory is deployed or retired). Exported
`@export() func` helpers in `functions.bicep` and extendable `configs/*.bicepparam` files
(`extends './common.bicepparam'`) derive CAF region tokens, deterministic names, and platform
resource IDs from `location` and `env` once, while keeping `resources.bicep`
(`targetScope = 'resourceGroup'`) wrapped inside `main.bicep` (`targetScope = 'subscription'`)
so teams with centralized RG provisioning can deploy via Azure Deployment Stacks on Day 1 and
promote to subscription-scoped stamps with zero workload refactoring.

### 2026-09-20 - Validate composed storage names and attribute scan diagnostics
The infrastructure AI root rejects invalid composed storage names at its existing
input boundary without truncating or normalizing names; the Terraform 1.12 minimum
already supports the cross-variable validation. Infrastructure scan diagnostics run
only when their own blocking Checkov step fails, not after unrelated failures.
Both sanitized tfvars samples retain `DataClassification = "ReviewRequired"` as a
placeholder for the adopter's approved classification, not an approval itself.

### 2026-09-18 - Keep infrastructure references separate from application publication
The Azure AI infrastructure examples follow shared/network versus workload state
ownership, with an optional spoke and a private Foundry foundation that consumes
existing platform IDs. Their empty HTTP backend preserves an adopting team's internal
GitLab state convention; it is an explicit example-specific exception, not a change
to this starter's Azure backend or deployment workflows. They are generic un-applied
references, and neither the council advice nor mock tests authorize deployment.

### 2026-09-10 - Use the personal GitHub MCP for this repository
The repository owner confirmed standing authorization to use the configured personal
GitHub MCP for this repository. Select that identity directly for platform operations
and its matching process-scoped credential for native Git network operations; do not
ask for renewed identity-selection approval on routine repository work.

### 2026-09-10 - Keep the attended APN walkthrough separate from Terraform
The requested Matt Allford-style PowerShell walkthrough reuses an existing resource
group, VNet, empty subnet, and reviewed NSG, with current NetworkSettings and GitHub
handoff guidance. It omits the old static-IP Bicep rules and destructive cleanup;
the Terraform root and REST association bridge remain unchanged. This is an
operator-run teaching companion, not authorization to deploy or dual-manage resources.

### 2026-08-31 — Organization APN derives numeric GitHub identifiers
The organization-scoped APN root accepts the GitHub organization login and repository
names, then derives the organization `databaseId` and repository IDs through the pinned
GitHub provider. The runner image, image source, machine size, and concurrency retain
documented defaults with explicit overrides. Enterprise-scoped APN remains a separate
composition because it requires an enterprise `databaseId` and enterprise runner group.

### 2026-08-31 — Private runner delivery has two supported ownership models
Private-endpoint delivery can use self-hosted Container Apps job runners or
GitHub-hosted larger runners attached through Azure Private Networking. Keep each
implementation in its existing runner owner and one environment per state. The APN
reference uses AVM networking and AzAPI for `GitHub.Network/networkSettings`; a narrow,
idempotent REST bridge owns only the hosted-compute association missing from GitHub
provider 6.13.0. The repository owner authorized this generic, un-applied reference on
2026-08-31; every consuming VNet, subnet, route, endpoint, identity, and GitHub scope
remains an explicit environment decision before deployment. `GitHub.Network`
registration remains in the subscription bootstrap, never a copied per-environment
root whose destroy could unregister the provider for another APN deployment. A
same-named GitHub network configuration is not adoption authority: the bridge creates
an absent object or verifies an exact owner match, and fails closed on any mismatch.

### 2026-08-14 — Publication diagnostics collect evidence without naming the cause
The private Foundry client flow includes a read-only collector for PNA, network
injection, VNet/peer CIDRs, roles, private endpoints, and Network Watcher VNet
flow logs. Sequential 502/403 responses remain separate observations until
service-side evidence links or distinguishes them; the client script preserves
the service code and request ID instead of inferring network, RBAC, licensing,
or tenant policy.

### 2026-08-14 — Compose defaults with current Microsoft CAF abbreviations
The Foundry Bicep starter composes workload, region, and environment inputs once,
then applies Microsoft resource prefixes (`aif`, `proj`, `srch`, `cosno`, `st`,
`cr`, `appi`, `log`, `pep`, `vnet`, `snet`, and `bot`). Full-name parameters
remain available for existing resources and client-specific exceptions.

### 2026-08-14 — Use the proven Step 4 flow as a baseline, not a ceiling
Jonathan's working Bicep and PowerShell remain the client MVP and troubleshooting
path. Improve individual steps when IaC is simpler, as with Bot Service, and
default standard values so adopters supply only environment-specific resource
IDs, CIDRs, and identities while retaining explicit overrides.

### 2026-08-14 — Reuse the working private Foundry Bicep package directly
The third Foundry agent-to-Teams option preserves the already-working Bicep
foundation, network attachment, and Step 1-4 PowerShell flow rather than
reimplementing them. Only client parameter examples are generalized; the small
Step 2 Bot Service template keeps supported ARM resources in IaC.

### 2026-08-07 — Foundry public and private patterns are independent staged roots
The Foundry agent-to-Teams starter keeps public and Standard/BYO-private
architectures in separate roots and states. Terraform owns Azure resources;
repository JSON plus the human-gated data-plane workflow own immutable toolbox
versions, Prompt Agent versions, identity handoff, and Microsoft 365 publication.
The private root reuses existing ingress and platform-owned BYOR/DNS resources by
input rather than creating a gateway or a second copy of shared services.

### 2026-07-28 — fixed starter composition belongs in readable locals
The cross-tenant DNS roots accept only customer facts such as provider resource
IDs, optional existing zone IDs, a DNS label and TTL, and resolver addresses.
Endpoint, zone, record, approval, and forwarding maps are named locals consumed
by `for_each`. Do not make adopters author nested `map(object(...))` schemas for
the fixed DFS, Blob, and SQL composition shown by these starters.

### 2026-07-28 — reusable roots do not ship generated dependency locks
The starter owns provider constraints in each root's `z_versions.tf` but excludes
`.terraform.lock.hcl`. After copying one root, the consumer runs `terraform init`
to generate and review a lockfile for that repository and execution platform. This
supersedes the lockfile wording in the separate-roots decision below; the two
architectures remain fully independent.

### 2026-07-28 — client-selectable Terraform architectures are separate roots
The standard-context and prefixed-backing Private Link DNS designs are
alternatives, not modes in one composition. Each lives in a self-contained
Terraform root with its own provider contract, lockfile, inputs, tfvars,
resources, outputs, README, tests, and state; the parent directory is a catalog
only. Duplicate endpoint and resolver scaffolding intentionally so either root
can be copied for another client without a selector, sibling dependency, or
shared state. Do not recombine them behind an architecture flag.

### 2026-07-28 — validate config selectors before paths and queries
The CD workflow rejects any config selector that is not a lowercase basename of
letters, numbers, and hyphens, then verifies the corresponding tfvars file exists.
This fail-closed gate runs in both plan and apply before the selector reaches a
file path, artifact name, backend key, or JMESPath query.

### 2026-07-28 — compose DNS with AVM; use raw PE only for manual cross-tenant approval
The cross-tenant Private Link DNS example pins Terraform MCP catalog modules for
Private DNS Zone (`0.5.0`) and DNS Resolver (`0.8.0`). The Private Endpoint AVM
`0.2.0` hardcodes `is_manual_connection=false`, so the consumer-side cross-tenant
request uses one documented raw `azurerm_private_endpoint` block with manual
approval while the remaining resources stay on AVM. AVM-managed resources use
`LastAppliedStamp=Disabled` because module blocks cannot express resource-level
`ignore_changes`; static repository/config provenance remains intact.

### 2026-07-16 — AI guidance is portable; central guardrails are structurally read-only
Added an agent-neutral `AGENTS.md`, Terraform path instructions, and a review skill so
standing rules survive client or model changes. The optional MCP reference exposes one
exact eight-tool lookup/validation allowlist backed by an immutable, provenance-stamped
artifact; contract tests fail if a generic or mutation tool appears. AI remains advisory,
and deterministic checks plus people retain merge and apply authority.

### 2026-06-26 — advisory, multi-model "LLM council" PR review (provider-pluggable)
Added an optional council (`.github/workflows/llm-council.yml` + `.github/scripts/llm-council.py`):
2-3 *distinct* models independently review each PR diff and one consolidated verdict comment is
posted. Chose **advisory** (never blocks unless an adopter opts in via `COUNCIL_BLOCKING` + a
required check) so the human + `CODEOWNERS` stay the gate, and **multi-model** so no single
model's blind spot decides. Ships defaulting to GitHub Models (zero setup) but is
provider-pluggable to Azure OpenAI / OpenAI / Anthropic. Because the diff leaves the repo, the
data-governance note in `docs/llm-council.md` steers regulated/PHI repos to keep inference
in-tenant (Azure OpenAI) and validate the provider's data terms first. Self-contained,
stdlib-only, and fail-soft so an unconfigured backend never breaks a PR.

### 2026-06-26 — lint the repo's own workflows in CI (actionlint)
A workflow file can parse as valid YAML yet still be rejected by GitHub's workflow
compiler (invalid context access, an empty interpolation expression, a broken
`needs` ref), which aborts the run at startup with zero jobs and an opaque message.
`workflow-lint.yml` runs actionlint on every change to `.github/workflows/**` so
that class is caught in PR review, not after merge. actionlint is pinned to a
release (same supply-chain posture as the pinned conftest install) and shellcheck
on the hosted runner deep-checks the embedded run: scripts.

## Learned guardrails (anti-patterns — don't repeat)

Things that bit us once. Each: the symptom, then the rule that prevents it.

### A Docker action cannot run on a Container Apps job runner
**Symptom:** the private-runner design used Azure Container Apps jobs, but the PR
workflow invoked Checkov through a Docker action. Container Apps jobs do not support
Docker-in-Docker, so the scan would fail only after an adopter switched from a hosted
runner. **Rule:** preinstall tools in the runner image or install a pinned native CLI;
never use Docker-based actions or Docker commands on this runner class.

### A CD apply gate flipped by a null-coalesced plan-only input
**Symptom:** an apply gate that derives "apply vs plan" from a nullable
`plan_only` dispatch input via a loose comparison silently misfires. On a push the
input is null, and GitHub's loose equality coerces null against a boolean: a gate
that reads the flag with a not-equal-false test flips push-to-main into an APPLY,
and its null-coalescing mirror turns a dispatch-to-apply into a no-op.
**Rule:** gate apply on the EVENT plus an explicit boolean
(`github.event_name == 'workflow_dispatch' && inputs.apply && ...`), never on a
nullable `plan_only` expression (see the `apply` job in `terraform-cd.yml`), and
lint workflows in CI (`workflow-lint.yml`) so expression footguns surface in review.

### The agent re-created infrastructure it had already deployed
**Symptom:** the agent couldn't find a resource it built weeks earlier and
proposed re-creating it — it took three reminders. **Rule:** every resource
carries a `DeployedByRepo` tag + a post-apply `LastApplied` stamp (see
`infra/locals.tf` and the CD stamp step) so prior work is traceable off the
resource itself, and the agent reads this file before deciding.
