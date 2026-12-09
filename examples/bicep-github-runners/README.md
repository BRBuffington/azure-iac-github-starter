# Private GitHub Actions runners on Azure — Bicep

This Slice 2 reference deploys a guarded Azure runner stamp and provides a separate GitHub control-plane synchronizer. It does not deploy or approve any live subscription, runner group, or access policy automatically. All sample identifiers are placeholders.

| Mode | What the stamp owns | Example |
|---|---|---|
| `apnHosted` | Azure NetworkSettings for GitHub-hosted larger runners, optional delete lock | [`runners-apn-eus-prd`](configs/runners-apn-eus-prd.bicepparam) |
| `acaJob` | Runner identity, optional ACR pull grant, optional internal Consumption environment, and scale-to-zero runner job | [`runners-aca-eus-dev`](configs/runners-aca-eus-dev.bicepparam) |

Use [`resources.bicep`](resources.bicep) with a platform-owned runner resource group, or [`main.bicep`](main.bicep) to own that resource group and an optional monthly 80%/100% budget. Both use the same `runnerStamp` outputs. Use one stack per mode and environment; changing modes on an existing stack is not a migration.

## Network, identity, and image ownership

Supply either an existing subnet ID or an approved child subnet to carve from an existing spoke. The stamp never modifies the parent VNet. Carving disables default outbound access and creates a deny-inbound NSG unless an existing one is supplied. The network owner must approve CIDR allocation, route tables, controlled egress, DNS, and private endpoint reachability. Only one stack should own each subnet.

- **APN:** Confirm the GitHub plan, region, quota, and `GitHub.Network` provider registration. Use an empty, dedicated subnet delegated to `GitHub.Network/networkSettings` and the numeric GitHub organization or enterprise `databaseId`. The post-deploy `GitHubId` comes from the provider-stamped `tags.GitHubId` value.
- **ACA:** Use an organization, a restricted runner group, and explicit repository basenames. A new internal environment needs an exclusive `Microsoft.App/environments` subnet and a reviewed Log Analytics workspace ID (`acaJob.logAnalyticsWorkspaceResourceId`). It uses `azure-monitor` with a diagnostic setting that sends `ContainerAppConsoleLogs`, `ContainerAppSystemLogs`, and supported platform metrics to that workspace without fetching its keys. The stamp does not change logging when it reuses an existing environment. The created NSG allows Azure Load Balancer probes and required intra-infrastructure-subnet traffic before denying other inbound traffic. Set `containerRegistryServer` explicitly for a nonstandard registry login server.

For `acaJob`, reuse Microsoft's official [`Azure/avm-container-images-cicd-agents-and-runners`](https://github.com/Azure/avm-container-images-cicd-agents-and-runners) `github-runner-aca` image design. Build it or mirror it into a private ACR through an optional, separately governed ACR Task builder, then pin the deployed job to the reviewed digest. Keep image production, ACR administration, and runner execution identities separate.

Pair the stamp with separate least-privilege Plan and Apply user-assigned managed identities and GitHub federated credentials, using the pinned AVM managed-identity module `avm/res/managed-identity/user-assigned-identity:0.6.0`. The Plan identity performs read and `what-if` operations; the Apply identity is eligible only in the approved deployment job. Neither identity is the ACA runner image identity.

Do not consume `avm/ptn/dev-ops/cicd-agents-and-runners:0.3.2` directly for this runner surface. Its inline PAT handling weakens credential isolation, its `repos: null` behavior can broaden polling to the whole organization, and its resource-group `Contributor` grant is wider than the runner requires. The local stamp keeps GitHub control-plane state, image pull, execution, and Azure deployment permissions as separately reviewable surfaces.

## Bootstrap ACA

1. Omit `githubAppKeyVaultSecretUrl` on the first deployment. This creates the network and identity foundation without deploying an unauthenticated job. Install the GitHub App only on approved repositories, seed its private key into the approved Key Vault, and grant secret read at the narrowest supported scope.
2. Add the Key Vault secret URL, App and installation IDs, and a reviewed image digest. The image must exchange the App credential for a short-lived registration token, support the configured organization, runner group, labels, ephemeral mode, and update flags, and clear sensitive environment values before executing workflow code.

The runner identity and private network are privileged surfaces. Never run untrusted pull-request code here without an additional isolation design.

## Guarded Azure deployment toolchain

This toolchain requires Azure CLI 2.76.0 or newer. Carving or resizing a subnet prefix requires an explicit `--approved-supernet` / `-ApprovedSupernet` CIDR boundary; existing-subnet deployments without prefix changes do not require it.

[`scripts/deploy-stack.sh`](scripts/deploy-stack.sh) is the Bash entrypoint. It is dry-run by default, lints the selected Bicep root, compiles the parameter file, runs a full-payload `what-if`, and pipes the preview to `guard_whatif.py`. Apply mode requires an explicit deny mode and creates a Deployment Stack with `detachAll` unmanage behavior.

```bash
./scripts/deploy-stack.sh \
  --subscription 00000000-0000-0000-0000-000000000101 \
  --resource-group rg-coe-runners-dev-eus \
  --stack-name runners-aca-eus-dev \
  --parameters configs/runners-aca-eus-dev.bicepparam \
  --approved-supernet 10.240.16.0/20 \
  --reserved-cidrs-file approved-reservations.txt
```

Add `--apply --deny-mode denyDelete` (or `denyWriteAndDelete`) only in an approved deployment job. Use `none` only when the owning design explicitly accepts no deny assignment. `--scope sub` selects `main.bicep`, the subscription wrapper, and permits only the named runner resource-group lifecycle.

PowerShell 7 users can run [`scripts/Deploy-GitHubRunnerStack.ps1`](scripts/Deploy-GitHubRunnerStack.ps1). It is also dry-run by default and requires `-Apply` plus an explicit `-DenySettingsMode` for mutation. Before apply it performs the tool, identity, scope, template, and parameter preflight checks, checks `GitHub.Network` registration for APN mode and registers it only with `-Apply` when its state is not `Registered`, invokes the `what-if` guard, and creates the stack without unmanaged-resource deletion. After apply it reads the provisioned NetworkSettings resource with a full reference and verifies the non-empty RP-stamped `tags.GitHubId` needed by the GitHub control-plane step.

[`scripts/guard_whatif.py`](scripts/guard_whatif.py) fails closed on malformed or incomplete previews. It blocks deletes and unevaluated deployments, unsupported changes, parent VNet edits, foreign resource-group changes, and subnet Creates or nested prefix Modifies outside the approved supernet or overlapping a reserved CIDR. The reservation file is either a JSON array or one CIDR per line with `#` comments. The guard validates visible preview CIDRs only; the network owner must still verify live IPAM reservations and peering.

## GitHub control plane

[`scripts/Sync-GitHubPrivateRunner.ps1`](scripts/Sync-GitHubPrivateRunner.ps1) owns only the governed GitHub objects for the stamp:

- `ResolveOrg` resolves an organization login to the numeric GitHub business ID.
- `Ensure` creates or updates the restricted runner group, selected repositories and pinned workflows, and, for `apnHosted`, the private network configuration and hosted runner.
- `Remove` removes only exact-name objects after ownership and binding checks.

The script is dry-run by default. Add `-Apply` only after reviewing its planned actions. It requires a `GH_TOKEN` held by a GitHub Org Admin (or an equivalently authorized GitHub App token) for the selected organization. It refuses the built-in Default group, enterprise-inherited ownership, name collisions, binding drift, unpinned workflows, and public repository exposure.

For APN, pass the verified post-deploy `GitHubId` as `NetworkSettingsId`. For ACA, the GitHub operation is limited to restricted runner-group and repository/workflow policy; the ephemeral registrations themselves are created by the job image through the GitHub App.

## Validate and deploy

CI installs Bicep CLI 0.49.2, formats and compiles all runner templates and parameter files, checks `bash -n scripts/deploy-stack.sh`, runs both PowerShell 7 contract suites, and validates the checked-in offline snapshots. It does not authenticate or deploy.

Before go-live, separately verify positive and negative scheduling, image pull by digest, App and Vault access, private DNS and egress, job cleanup and scale-to-zero, APN tag retention after redeploy, and least-privilege Plan/Apply authorization. Offline validation cannot exercise those service interactions.

To retire a deployment, stop GitHub scheduling first, revoke affected access, review stack ownership and locks, and detach or remove only the retired runner assets. Never broaden rollback into network-owner resources.
