# Azure Landing Zone — Terraform CI/CD Reference

A clean, self-contained starting point for running **Terraform for an Azure Landing
Zone through GitHub Actions**, hardened for a **private-endpoint-only, regulated
(PHI / HIPAA / HITRUST) environment**.

It encodes the decisions an Azure architecture review converged on for a health-system
landing zone, with every pattern grounded in Microsoft's own guidance (Cloud Adoption
Framework, Well-Architected Framework, Azure Verified Modules). Clone it, adapt the
names, and you have a working, opinionated pipeline on day one.

> This is a **reference / starter**, not a turnkey product. Replace the example names,
> review every value against your own security baseline, and validate the Microsoft
> Learn citations in `docs/architecture-decisions.md` before adopting.

## What's in here

| Path | What it is |
|---|---|
| `.github/workflows/terraform-validate.yml` | PR gate: `fmt`, `validate` (backend-free, so a template clone is green), IaC security scan; plus a speculative `plan` + **governance guardrails** when a backend is configured. |
| `.github/workflows/bicep-validate.yml` | Bicep PR gate: compile, lint, format, snapshot validation, and contract tests for the supported Bicep reference roots. |
| [`.github/workflows/bicep-cd.yml`](.github/workflows/bicep-cd.yml) | Manual or reusable Bicep promotion: guarded what-if, then optional environment-approved Deployment Stack update. |
| `.github/workflows/terraform-cd.yml` | Push/dispatch: `plan` → captured artifact → **OPA state-safety + governance gate** → **gated** `apply`. |
| `.github/workflows/terraform-drift-detect.yml` | Scheduled read-only plan that alerts when live infrastructure drifts from the committed Terraform. |
| `.github/workflows/foundry-iq-sync.yml` | Optional: sync this repo's docs + policies to an Azure Blob container so a Foundry IQ knowledge source can ground an agent on them. Inert until configured. |
| `.github/workflows/state-migrate.yml` | One-time, attended migration of a flat/laptop state file to the per-config CD key (Terraform-native, no Azure CLI needed). |
| `.github/workflows/policy-test.yml` | Runs the OPA policy unit tests on every change to `policy/`. |
| `.github/workflows/workflow-lint.yml` | Lints the repo's own GitHub Actions workflows with **actionlint** on every change to `.github/workflows/**` — catches the "valid YAML, invalid to GitHub's compiler" class (bad context refs, empty interpolations, broken `needs`) in PR review, before it reaches `main`. |
| `.github/workflows/llm-council.yml` | Optional **advisory multi-model PR review** — 2-3 distinct LLMs independently review each PR diff and post one consolidated verdict comment (`.github/scripts/llm-council.py`). Defaults to GitHub Models (zero setup), provider-pluggable. Not a merge gate unless you opt in. See `docs/llm-council.md`. |
| `.github/CODEOWNERS` | Required-reviewer governance — the human gate on infra and policy changes. |
| `policy/*.rego` | **State-safety gate** (flat-key + rebuild guards) **and a governance pack** (regions, tags, subscriptions, network, transport). All unit-tested (39 tests). |
| `policy/governance.params.json` | Client-editable config that turns each governance guardrail on/off and scopes it. |
| `infra/` | Minimal Terraform skeleton + `backend.hcl.example` + `configs/<scope>-<region>-<env>.tfvars` naming. |
| `examples/cross-tenant-private-link-dns/` | Catalog of two independent client-agnostic Terraform roots: standard resolution contexts and prefixed backing zones. Each uses readable scalar/list inputs and local resource maps for manual-approval cross-tenant Storage DFS/Blob and Azure SQL Private Endpoints. |
| `examples/foundry-agent-teams/` | Three independent Microsoft Foundry Prompt Agent roots: Terraform public and Standard/BYO private patterns, plus a client-parameterized copy of a working Bicep private-publication package and its Step 1-4 script. |
| [`examples/foundry-private-monitor-eval/`](examples/foundry-private-monitor-eval/) | Terraform reference for Foundry trace evaluation: a private Azure Monitor endpoint or a narrow firewall allowlist for public query endpoints, plus project identity permissions. |
| `examples/azure-ai-infrastructure/` | Infrastructure-only deployment checklist and two sanitized Terraform roots: optional workload spoke and private Foundry foundation, with an example-specific internal GitLab HTTP state contract. |
| `examples/bicep-ai-shared-services/` | Companion Bicep (`v0.49+`) **RG #2 Shared AI Platform** foundation (environment Log Analytics workspace, governed `workspaces/dataExports` -> private Standard GPv2 Blob sink for downstream analytics readers, ARM-token-enabled Premium ACR for keyless ACA `AcrPull`, and shared ACA Env / non-agent APIM) emitting `sharedPlatformRefs` directly into `bicep-ai-workload-stamp`. |
| `examples/bicep-ai-foundry-hub/` | Companion Bicep (`v0.49+`) **Functional Foundry Hub** stamp (`agentHub` with exclusive `/24` agent subnet + shared Hub Foundry IQ, Cosmos DB, and Agent Blob stores, or `gatewayHub` model-only endpoints behind Shared APIM) emitting `foundryHubRefs` into thin use-case slices. |
| `examples/bicep-ai-workload-stamp/` | Modern Bicep (`v0.46+`) AI workload landing-zone stamp (`main.bicep` + central-IT RG-blocked `resources.bicep` escape hatch) with `@export() func` DRY naming (`functions.bicep`), `extends` `.bicepparam` configs, pinned AVM modules, offline `az bicep snapshot` gating, and an Azure Deployment Stacks runner + fail-closed `what-if` guard. |
| [`examples/bicep-github-runners/`](examples/bicep-github-runners/) | Azure Bicep stamp for private GitHub-hosted larger runners or self-hosted ephemeral Container Apps jobs. |
| [`examples/bicep-aca-promotion/`](examples/bicep-aca-promotion/) | Manual Azure Container Apps release: build and scan once, promote the same digest dev → approved production, and switch or roll back traffic between revisions. |
| `.github/workflows/foundry-agent-data-plane.yml` | Human-gated OIDC workflow that versions/promotes the checked-in Toolbox, creates the Prompt Agent, emits the Terraform principal-ID handoff, and publishes to Microsoft 365 only after Bot Service apply. |
| `infra/locals.tf` | **Provenance tags** — `DeployedByRepo` (from `github.repository`) on every resource via `local.common_tags`, plus a `LastApplied` stamp the CD job writes post-apply. Lets an agent — or a human weeks later — trace what deployed a resource and when. |
| `runners/README.md` | Decision guide for private, ephemeral runners: self-hosted Container Apps jobs or GitHub-hosted larger runners with Azure Private Networking. |
| `runners/github-hosted-azure-private-networking/` | Client-agnostic Terraform root for one environment-specific GitHub-hosted larger runner pool attached to a delegated Azure subnet. |
| `.vscode/mcp.json.example` | Agent config: the Terraform + Azure MCP servers for the VS Code + GitHub Copilot authoring loop. |
| `.github/copilot-instructions.md` | Repo-scoped Copilot guidance so the agent writes Terraform that matches these conventions. |
| `.github/instructions/terraform.instructions.md` | Path-scoped Terraform rules for modules, state, identity, security, and required evidence. |
| `.github/skills/terraform-review/SKILL.md` | Agent-neutral, evidence-first Terraform review procedure that cannot authorize apply. |
| `AGENTS.md` | Shared operating contract for Copilot, Claude Code, Codex, Gemini CLI, and other agents. |
| `examples/read-only-guardrails-mcp/` | Runnable eight-tool MCP reference whose exact read-only contract and immutable artifact are tested in CI. |
| `.github/workflows/read-only-mcp-test.yml` | Contract gate for the read-only MCP allowlist, artifact immutability, and pinned real-SDK load. |
| `DECISIONS.md` | A living, append-only decisions + learned-guardrails log the agent reads **before** choosing, so a decision is made once — not re-litigated each session. |
| `docs/architecture-decisions.md` | The cited decision record (runners, state, local plans, identity, agent platform). |
| `docs/implementation-playbook.md` | Engineering adoption sequence with commands, file links, exit evidence, rollback, and preview/entitlement gates. |
| `docs/policy-guardrails.md` | What each OPA policy checks, how to configure it, and how to add your own. |
| `docs/foundry-iq.md` | How to ground an AI agent on this repo via a Foundry IQ knowledge base (repo → blob → knowledge source → agent). |
| `docs/llm-council.md` | The advisory multi-model PR-review council: how it works, provider config (GitHub Models / Azure OpenAI / OpenAI / Anthropic), advisory→required-gate promotion, and the data-governance note for regulated repos. |
| `docs/state-migration-runbook.md` | Step-by-step for the flat → per-config state migration. |

## East US AI Bicep catalog

The five-root catalog is `bicep-ai-spoke-network` (RG #1, connectivity),
`bicep-ai-shared-services` (RG #2, regional platform), `bicep-ai-foundry-hub`
(Hub RG, Foundry and shared agent stores), `bicep-ai-workload-stamp`
(RG #3, per use case), and [`bicep-github-runners`](examples/bicep-github-runners/)
(runner RG, private CI/CD runners).

The East US dev references are
[`platform-eus-dev`](examples/bicep-ai-shared-services/configs/platform-eus-dev.bicepparam),
[`hub01-eus-dev`](examples/bicep-ai-foundry-hub/configs/hub01-eus-dev.bicepparam), and
[`cred-eus-dev`](examples/bicep-ai-workload-stamp/configs/cred-eus-dev.bicepparam).
They assume pre-provisioned connectivity, with East US spokes globally peered
to an East US 2 hub. Offline snapshots validate the resource shape, not live
connectivity or capacity. The roots' `scripts/deploy-stack.sh` pass optional
`--approved-supernet <CIDR>` and `--reserved-cidrs-file <FILE>` to
`guard_whatif.py` to check visible proposed network prefixes.

## Promote Bicep deployment stacks

Run **bicep-cd** from Actions, or call it from a manually dispatched promotion
workflow (pin cross-repo calls to a reviewed commit SHA). The caller supplies
`contents: read` and `id-token: write`; checkout, environments, and variables
come from the caller repo. Both entry points default to preview. Choose a root,
a `.bicepparam` relative to it, a stack name, and the target or stack-owned RG.
Use a config that references `resources.bicep` for `resourceGroup` or `main.bicep`
for `subscription` (also set the stack location). The ten-field dispatch form
uses optional `BICEP_APPROVED_SUPERNET` and `BICEP_RESERVED_CIDRS_FILE` variables
(the latter is repo-relative); reusable callers can override them with
`approved_supernet` and `reserved_cidrs_file`.

- **Repo Admin:** Create `dev`, `uat`, `prd` and their `-apply` environments in
  the caller repo. Require independent reviewers on each `-apply` environment,
  prevent self-review and bypass where supported, and restrict `uat-apply` and
  `prd-apply` to `main`. Set `AZURE_TENANT_ID` and `AZURE_SUBSCRIPTION_ID` on both
  environments for each tier (matching repo variables are a fallback). Set
  `AZURE_CI_CLIENT_ID` on the preview environment and `AZURE_CD_CLIENT_ID` on
  its `-apply` counterpart. These are variables, not secrets. Keep CIDR defaults
  at repo level or identical across the two environments. GitHub-hosted Linux
  is the default. Set repo variable `RUNNER_LABELS` to a JSON array of labels for
  trusted ephemeral Linux runners with Bash, Git, Python 3.10+, Azure CLI 2.76+,
  and GitHub runner support for Node.js 24 actions.
- **Azure identity owner:** Federate CI and CD identities separately to the
  caller repository's corresponding environment subjects and lock down Azure
  scope. CI needs Reader plus `Microsoft.Resources/deployments/whatIf/action`,
  with no write grants; CD needs scoped deployment and stack permissions,
  including stack what-if result create/run and `manageDenySetting` when deny
  settings are enabled. Grant any resource-specific permissions separately.
- **Org Admin:** Only needed for org-managed private runners (runner group,
  network configuration, and caller-repo access); not for the standard workflow.

Review the target, code changes, and counts-only preview before approving. CD
then checks out the reviewed commit, rechecks Azure what-if, and previews stack changes before applying
with detach-only unmanaged settings. What-if is not a saved deployment plan;
keep other writers coordinated. The official stack action prints a formatted
stack diff in the apply logs. Restrict log access and never put plaintext secrets
in Bicep parameters or outputs. See [Microsoft's Bicep deployment gates guidance](https://learn.microsoft.com/azure/azure-resource-manager/bicep/validation-deployment-gates).

## The decisions this repo encodes (one-liners — full rationale + citations in `docs/`)

1. **Runners: private and ephemeral, with an explicit ownership choice.** Use
   self-hosted Container Apps jobs when the organization must own the runner image and
   tools. Use GitHub-hosted larger runners with Azure Private Networking when GitHub
   should own runner lifecycle and the required plan and region are available.
2. **Remote state: Azure Storage, Entra-auth, no keys, private-endpoint only**, with
   versioning + native blob-lease locking, one state file **per layer per environment**.
   Not a cross-cloud object store.
3. **Local plans: read-only only, from an in-network workstation, under your own
   least-privilege identity. No local `apply`, ever** — all authoritative plan + apply
   run in the pipeline (the private-endpoint backend enforces this off-network).
4. **Identity: OIDC workload-identity federation, no secrets.** Two least-privilege
   identities per environment: a **plan** identity (Reader + state read) and an
   **apply** identity (scoped write), gated behind a GitHub Environment with approvals.
5. **State safety is a gate, not a hope.** Two OPA policies hard-fail the pipeline if
   the backend key is flat or the plan looks like an empty-state rebuild.
6. **Authoring: VS Code + GitHub Copilot + scoped MCP now; PR review native in GitHub.**
   A centralized managed agent (Azure AI Foundry Agent Service, VNet-injected, scoped
   Terraform-only, **advisory not approver**) is a deferred follow-on, after the
   compliance boundary is proven.
7. **Provenance is a tag, not a memory.** Every resource carries `DeployedByRepo`
   (from `github.repository`) and a post-apply `LastApplied` stamp, so an agent — or a
   human weeks later — can answer "what deployed this, and when?" off the resource
   itself, with no state access. `LastApplied` is stamped by CI and excluded from the
   plan via `ignore_changes`, so it never churns a diff.
8. **AI review is advisory, multi-model, and a second opinion — never the gate.** An
   optional "LLM council" has 2-3 *distinct* models independently review each PR and post
   one consolidated verdict, alongside `CODEOWNERS` (the human gate). It defaults to
   off-critical-path advisory and only becomes a required check if you opt in. Multi-model
   avoids single-model blind spots; advisory avoids handing merge authority to a model.
   See `docs/llm-council.md`.

## Quick start

```bash
# 1. Create the remote-state storage account (Entra-auth, private endpoint) out of band.
# 2. Render your backend config:
cp infra/backend.hcl.example infra/backend.hcl   # then fill in your values
# 3. Name your first config (env suffix LAST so *-prd.tfvars globs across regions):
cp infra/configs/example-eus-dev.tfvars infra/configs/<scope>-<region>-<env>.tfvars
# 4. Configure GitHub Environments (<env> + <env>-apply) with OIDC federated identities.
# 5. Open a PR — terraform-validate runs. Merge — terraform-cd plans, gates, applies.
```

See `docs/architecture-decisions.md` for the why, and `runners/README.md` for the
two supported private-runner patterns.
Use `docs/implementation-playbook.md` for the phase-by-phase build and validation
sequence, including the tested read-only MCP and agent-review examples.

## Provenance

The CI/CD shape, the OPA state-safety policies, and the state-migration runbook are
generalized from a production Azure Terraform fleet. Customer, tenant, and
resource-specific identifiers have been stripped — every value here is a placeholder.
