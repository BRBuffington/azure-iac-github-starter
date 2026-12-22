# Private GitHub Actions runners on Azure — Bicep

This Slice 2 reference deploys a guarded Azure runner stamp and provides a separate GitHub control-plane synchronizer. It does not deploy or approve any live subscription, runner group, or access policy automatically. All sample identifiers are placeholders.

| Mode | What the stamp owns | Example |
|---|---|---|
| `apnHosted` | Azure NetworkSettings for GitHub-hosted larger runners, optional delete lock | [`runners-apn-eus-prd`](configs/runners-apn-eus-prd.bicepparam) |
| `acaJob` | Runner identity, optional ACR pull grant, optional internal Consumption environment, and scale-to-zero runner job | [`runners-aca-eus-dev`](configs/runners-aca-eus-dev.bicepparam) |

Use [`resources.bicep`](resources.bicep) with a platform-owned runner resource group, or [`main.bicep`](main.bicep) to own that resource group and an optional monthly 80%/100% budget. Both use the same `runnerStamp` outputs. Use one stack per mode and environment; changing modes on an existing stack is not a migration.

## Network, identity, and image ownership

Supply exactly one network input:

| Input | Ownership |
|---|---|
| `runnerSubnetResourceId` | Use an existing subnet without managing its VNet or subnet. |
| `carveRunnerSubnet` | Manage a child subnet on an existing spoke without modifying the parent VNet. |
| `createRunnerVnet` | Manage a dedicated VNet and subnet in the runner RG. See the [RG](configs/runners-apn-vnet-eus-prd.bicepparam) and [subscription](configs/runners-apn-vnet-eus-prd.sub.bicepparam) examples. |

Carving or creating a subnet disables default outbound access and supplies a deny-inbound NSG unless you provide one. In either `carveRunnerSubnet` or `createRunnerVnet`, specify `firewallNextHopIpAddress` to create a route table with a default route to the firewall, or `routeTableResourceId` to attach an existing route table, not both. Omit both only if egress is handled elsewhere. [Azure requires the route table and subnet to be in the same subscription and region](https://learn.microsoft.com/azure/virtual-network/manage-route-table#associate-a-route-table-to-a-subnet). Optional custom DNS and hub peering in the Bicep parameters do not provision the hub or firewall. Verify reachability and arrange reciprocal peering with the hub owner; enable `remotePeeringEnabled` only with their approval and the required permissions. Treat the example CIDRs and DNS/firewall IPs as placeholders. Only one stack should own each subnet.

- **APN:** Confirm the GitHub plan, region, quota, and `GitHub.Network` provider registration. Use an empty, dedicated subnet delegated to `GitHub.Network/networkSettings` and the numeric GitHub organization or enterprise `databaseId`. The post-deploy `GitHubId` comes from the provider-stamped `tags.GitHubId` value.
- **ACA:** Use an organization, a restricted runner group, and explicit repository basenames. A new internal environment needs an exclusive `Microsoft.App/environments` subnet and a reviewed Log Analytics workspace ID (`acaJob.logAnalyticsWorkspaceResourceId`). It uses `azure-monitor` with a diagnostic setting that sends `ContainerAppConsoleLogs`, `ContainerAppSystemLogs`, and supported platform metrics to that workspace without fetching its keys. The stamp does not change logging when it reuses an existing environment. The created NSG allows Azure Load Balancer probes and required intra-infrastructure-subnet traffic before denying other inbound traffic. Set `containerRegistryServer` explicitly for a nonstandard registry login server.

For `acaJob`, reuse Microsoft's official [`Azure/avm-container-images-cicd-agents-and-runners`](https://github.com/Azure/avm-container-images-cicd-agents-and-runners) `github-runner-aca` image design. Build it or mirror it into a private ACR through an optional, separately governed ACR Task builder, then pin the deployed job to the reviewed digest. Keep image production, ACR administration, and runner execution identities separate.

Pair the stamp with separate least-privilege Plan and Apply user-assigned managed identities and GitHub federated credentials, using the pinned AVM managed-identity module `avm/res/managed-identity/user-assigned-identity:0.6.0` (optionally provisioned in-stamp via `workflowOidc` for `<targetEnvironment>` and `<targetEnvironment>-apply`, or Plan-only with `createApplyManagedIdentity: false` when reusing an existing Apply Entra App; custom identity names must be dedicated to this stack). The Plan identity performs read and `what-if` operations; the Apply identity is eligible only in the approved deployment job. Neither identity is the ACA runner image identity.

Do not consume `avm/ptn/dev-ops/cicd-agents-and-runners:0.3.2` directly for this runner surface. Its inline PAT handling weakens credential isolation, its `repos: null` behavior can broaden polling to the whole organization, and its resource-group `Contributor` grant is wider than the runner requires. The local stamp keeps GitHub control-plane state, image pull, execution, and Azure deployment permissions as separately reviewable surfaces.

## Bootstrap ACA

1. Omit `githubAppKeyVaultSecretUrl` on the first deployment. This creates the network and identity foundation without deploying an unauthenticated job. Install the GitHub App only on approved repositories, seed its private key into the approved Key Vault, and grant secret read at the narrowest supported scope.
2. Add the Key Vault secret URL, App and installation IDs, and a reviewed image digest. The image must exchange the App credential for a short-lived registration token, support the configured organization, runner group, labels, ephemeral mode, and update flags, and clear sensitive environment values before executing workflow code.

The runner identity and private network are privileged surfaces. Never run untrusted pull-request code here without an additional isolation design.

## Guarded Azure deployment toolchain

For GitHub-hosted Azure Private Networking (`apnHosted`), start the interactive wizard from this example directory:

```powershell
.\scripts\Start-RunnerBootstrap.ps1
```

Choose `All` or run the `ResolveOrg`, `AzureStack`, `GitHubSync`, and `SmokeVerify` phases separately when different admins own them. The wizard saves non-secret inputs and verified IDs in ignored `configs/runner-bootstrap.inputs.json` and prints a replay command; add `-PreviewOnly` (and `-NonInteractive` in automation) for dry-run validation. It uses `GH_TOKEN`, `GITHUB_TOKEN`, or the GitHub CLI credential in memory. Do not put credentials in the JSON file.

The wizard renders ignored `configs/bootstrap-*.bicepparam` files and guards `what-if`. At `-Scope sub`, `resourceGroupName` can be a non-CAF name. Network order: existing subnet → `carveRunnerSubnet` → `createRunnerVnet` when configured. Set `hubSubscriptionId` for cross-subscription firewall/DNS probes. Governance prompts collect department, cost center, owner, and data classification.

For a new subnet, including a configured fallback, the wizard asks **How will runners reach GitHub?** Save the answer as `runnerEgressChoice` in the inputs JSON:

1. **Create a route table to the hub firewall (enter the firewall's private IP).** Set `firewallNextHopIpAddress`. The wizard can suggest a next hop; Bicep associates a route table with `0.0.0.0/0` pointing to that IP.
2. **Use an existing route table (enter its resource ID).** Set `routeTableResourceId` to the full resource ID. The wizard checks the subscription from the ID and reads the route table to check its region. Use the runner subnet's region as `location`.
3. **Already handled (for example, Virtual WAN).** No route table is created or attached by the wizard.

Choices 1 and 2 require the runner VNet to be peered to the hub and a firewall that allows GitHub domains without TLS inspection. The wizard does not create peering or verify end-to-end reachability. To use an existing subnet, explicitly confirm that outbound access to GitHub is already in place (`existingSubnetEgressConfirmed: true`); the wizard does not change that subnet. When a carve or new VNet fallback is configured, answer `n` if the subnet does not exist yet, or leave confirmation unset in noninteractive inputs. If the subnet is found, the wizard stops before deployment; verify and confirm egress or use another subnet name. An unconfirmed answer never triggers a fallback.

Created subnets have no default outbound access. A missing or invalid new-subnet egress choice, or missing confirmation when no fallback is configured, stops the wizard before Azure or GitHub writes, including in `-NonInteractive` or `-PreviewOnly`. Legacy saved inputs with `firewallNextHopIpAddress` and no `runnerEgressChoice` are treated as choice 1. Valid pinned replays continue to use their existing parameters without re-prompting.

Confirming the Day-0 prompt (or passing `-AutoApprove` without `-PreviewOnly`) invokes [`scripts/Deploy-GitHubRunnerStack.ps1`](scripts/Deploy-GitHubRunnerStack.ps1) with `-Apply -DenySettingsMode denyDelete`, records `tags.GitHubId`, `effectiveParametersFile`, and network outputs in `configs/runner-bootstrap.inputs.json` to pin later replays, and hands `gitHubId` directly to Stage 4 (`Sync-GitHubPrivateRunner.ps1`).

Teams that skip local Day-0 apply can pass `-PreviewOnly` (with `bootstrapOidc = false` or `existingApplyClientId` set so `createApplyManagedIdentity` is `false`) and promote the generated **existing-subnet** parameters through [Bicep CD](../../.github/workflows/bicep-cd.yml), then supply the verified `gitHubId` to `-Phase GitHubSync`. Because `configs/bootstrap-*.bicepparam` is gitignored locally, copy the selected file into your private deployment repository under a tracked name that does not start with `bootstrap-`. For `-Scope sub`, copy and track both the `.sub.bicepparam` wrapper and the base `.bicepparam` it extends, and update the wrapper's `extends` path to match the renamed base file.

The default workflow also supports Day-2 updates on an existing subnet, but its runner guard rejects dedicated VNet (`createRunnerVnet`) changes. For dedicated VNets on both Day 0 and Day 2, use `Start-RunnerBootstrap.ps1` (which opts in for the dedicated VNet) or `Deploy-GitHubRunnerStack.ps1 -AllowOwnedVNet`; to deploy through Bicep CD instead, add `--allow-owned-vnet` (plus `--owned-rg-id "/subscriptions/<subId>/resourceGroups/<rgName>"` at resource-group scope) to the runner guard step in your private copy of `bicep-cd.yml`.

Repository guardrails are opt-in (`-BootstrapRepositories`) and only target selected private repositories. When the wizard saves its inputs, it records the `bootstrapRepositories` setting in `configs/runner-bootstrap.inputs.json` for replay. GitHub changes and smoke dispatch require confirmation or `-AutoApprove`; `-PreviewOnly` suppresses them regardless. Smoke dispatch requires an existing workflow on the default branch and, if `smokeAcrName` is set, an ACR with public network access disabled.

`targetEnvironment` configures `<tier>` (Plan) and `<tier>-apply` (Apply), scoping tenant, subscription, client IDs, and `BICEP_APPROVED_SUPERNET` per environment. Clearing `approvedSupernet` removes the variable from both. The wizard writes repo-level `RUNNER_LABELS_<TIER>` only for repositories whose `selectedWorkflows` allowlists `.github/workflows/bicep-cd.yml`, and removes stale tier labels otherwise. `bicep-cd.yml` falls back to `RUNNER_LABELS` for a shared runner pool, then `ubuntu-latest`. Use a separate `-ConfigPath` and stack per tier.

`bootstrapOidc` defaults to `true` on new runs (`false` when omitted from legacy saved JSON; `-BootstrapOidc` enables on replay); set `existingApplyClientId` to reuse an Entra App, `applyApprovers` to set reviewers, and `carveRunnerSubnetPrefix` to carve a child subnet. Custom identity names must be dedicated to this stack; standalone `Deploy-GitHubRunnerStack.ps1 -Apply` with Apply UAMI federation requires `-ConfirmApplyEnvironmentProtected`.

Before the first [Bicep CD](../../.github/workflows/bicep-cd.yml) preview, have an Azure RBAC administrator grant the provisioned Plan UAMI (`planManagedIdentityPrincipalId`, shown as `principalId` under **Plan OIDC Identity** in the summary) `Reader` plus `Microsoft.Resources/deployments/whatIf/action` at the target subscription or resource-group scope. Bicep configures OIDC federation but does not grant the identity Azure RBAC.

When switching from an in-stamp Apply UAMI to `existingApplyClientId`, the stack's `detachAll` behavior leaves the previous identity and its federated credentials in place. Switching to a different Entra App also leaves the old App's credentials untouched. Manually revoke the federated credentials on the previous Apply identity in either case.

This toolchain requires Azure CLI 2.76.0 or newer. Carving or resizing a subnet prefix and creating or modifying a dedicated VNet require an explicit `--approved-supernet` / `-ApprovedSupernet` CIDR boundary; existing-subnet deployments without prefix changes do not require it. To allow changes to a dedicated VNet in the named runner RG, pass `--allow-owned-vnet` or `-AllowOwnedVNet`.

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

PowerShell 7 users can run [`scripts/Deploy-GitHubRunnerStack.ps1`](scripts/Deploy-GitHubRunnerStack.ps1). It is also dry-run by default and requires `-Apply` plus an explicit `-DenySettingsMode` for mutation (and `-ConfirmApplyEnvironmentProtected` after verifying `<tier>-apply` required reviewers whenever `workflowOidc` creates an Apply UAMI; [Bicep CD](../../.github/workflows/bicep-cd.yml) accepts omitted `workflowOidc` or Plan-only `createApplyManagedIdentity: false` and prunes removed `gh-*` Plan credentials automatically). Before apply it performs the tool, identity, scope, template, and parameter preflight checks, checks `GitHub.Network` registration for APN mode and registers it only with `-Apply` when its state is not `Registered`, invokes the `what-if` guard, and creates the stack without unmanaged-resource deletion. After apply it reads the provisioned NetworkSettings resource with a full reference and verifies the non-empty RP-stamped `tags.GitHubId` needed by the GitHub control-plane step.

Use `-FallbackCreateVNetParametersFile` with `-ParametersFile`, `-ExistingVNetName`, and optionally `-ExistingSubnetName` to select the dedicated-VNet config only when the VNet or named subnet is missing. Both parameter files must match the chosen scope. Fallback enables `-AllowOwnedVNet`; if the runner RG is missing, use `-Scope sub`. Permission and other probe errors stop deployment rather than selecting fallback. Review `effectiveParametersFile` in the dry-run result; after apply the wrapper also returns `runnerVnetResourceId` (empty for attach or carve) and `runnerSubnetResourceId`. Use fallback for initial placement, not to switch an existing stack between networks: pin the selected config for subsequent runs.

[`scripts/guard_whatif.py`](scripts/guard_whatif.py) fails closed on malformed or incomplete previews. It blocks deletes and unevaluated deployments, unsupported changes, foreign resource-group changes, and all parent VNet changes by default. When explicitly enabled, it allows VNet Create/Modify only in the named runner RG and checks visible VNet, inline subnet, and standalone subnet prefixes against the approved supernet and reserved CIDRs. The reservation file is either a JSON array or one CIDR per line with `#` comments. The guard validates visible preview CIDRs only; the network owner must still verify live IPAM reservations and peering.

## GitHub control plane

[`scripts/Sync-GitHubPrivateRunner.ps1`](scripts/Sync-GitHubPrivateRunner.ps1) owns only the governed GitHub objects for the stamp:

- `ResolveOrg` resolves an organization login to the numeric GitHub business ID.
- `Ensure` creates or updates the restricted runner group, selected repositories and pinned workflows, and, for `apnHosted`, the private network configuration and hosted runner.
- `Remove` removes only exact-name objects after ownership and binding checks.

The script is dry-run by default. Add `-Apply` only after reviewing its planned actions. It requires a `GH_TOKEN` held by a GitHub Org Admin (or an equivalently authorized GitHub App token) for the selected organization. It refuses the built-in Default group, enterprise-inherited ownership, name collisions, binding drift, unpinned workflows, and public repository exposure.

For APN, pass the verified post-deploy `GitHubId` as `NetworkSettingsId`. For ACA, the GitHub operation is limited to restricted runner-group and repository/workflow policy; the ephemeral registrations themselves are created by the job image through the GitHub App.

## Validate and deploy

CI installs Bicep CLI 0.49.2, formats and compiles the runner stamp, checks `bash -n scripts/deploy-stack.sh`, runs three PowerShell 7 contract suites (including four generated parameter compiles), and validates the checked-in offline snapshots. It does not authenticate or deploy.

Before go-live, separately verify positive and negative scheduling, image pull by digest, App and Vault access, private DNS and egress, job cleanup and scale-to-zero, APN tag retention after redeploy, and least-privilege Plan/Apply authorization. Offline validation cannot exercise those service interactions.

To retire a deployment, stop GitHub scheduling first, revoke affected access, review stack ownership and locks, and detach or remove only the retired runner assets. Never broaden rollback into network-owner resources.
