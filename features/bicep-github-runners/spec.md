# Private GitHub Actions runner infrastructure — Slice 2

Provide a client-agnostic Bicep runner stamp with guarded Azure Deployment Stack entrypoints and a separate GitHub control-plane synchronizer. `apnHosted` provisions the Azure side of GitHub-hosted larger runner networking. `acaJob` provisions an internal or reused Container Apps environment for single-replica ephemeral runner jobs and a pinned-repository GitHub App scaler.

## Azure resource contract

- Validate mutually exclusive mode, subnet, and bootstrap inputs; preserve the APN provider `GitHubId` tag.
- Treat an existing VNet as read-only; carve an approved child subnet only when requested.
- Bootstrap ACA without loading a GitHub App private key into deployment inputs.
- Keep runner execution, image pull, and Azure Plan/Apply OIDC identities distinct and least privileged.
- Support both resource-group and subscription-scoped stacks with the same stamped outputs.

## Deployment and preview contract

- `scripts/deploy-stack.sh` is the Bash stack entrypoint and `scripts/Deploy-GitHubRunnerStack.ps1` is the PowerShell 7 entrypoint. Both default to a non-mutating dry run; applying requires `--apply`/`-Apply` plus an explicit deny-settings mode.
- Lint and compile the selected Bicep entrypoint before a full-payload `what-if`. A PowerShell run also performs preflight checks, registers `GitHub.Network` where required, and verifies `tags.GitHubId` after APN apply.
- `scripts/guard_whatif.py` must block deletes, unevaluated and unsupported changes, parent VNet edits, foreign resource-group changes, and subnet CIDRs outside the approved supernet or overlapping reserved CIDRs.
- Deployment Stacks use `detachAll` for unmanaged resources. The PowerShell entrypoint keeps provider registration, stack creation, and GitHub handoff as explicit reviewed stages.
- Validate both resource shapes offline via checked-in Bicep snapshots and exercise the Bash guard and PowerShell contract tests in CI.

## GitHub control-plane contract

- `scripts/Sync-GitHubPrivateRunner.ps1` supports `ResolveOrg`, `Ensure`, and `Remove` and is dry-run by default with mutation only under `-Apply`.
- `Ensure` owns only a named non-default runner group, its selected repositories and pinned workflows, and APN private network configuration and hosted runner bindings.
- Refuse adoption drift, unapproved/default groups, unpinned workflows, public repository exposure, and exact-owner mismatches.
- Require a GitHub Org Admin-scoped `GH_TOKEN` (or equivalently authorized GitHub App credential) in the organization selected by the operator.

GitHub organization policy, image production, production rollout, credential issuance, and live network/role validation remain explicitly operator-owned.
