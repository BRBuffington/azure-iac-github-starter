# Private GitHub Actions runners on Azure — Bicep

This Phase 1 reference deploys the Azure infrastructure, not the GitHub pool or
its access policies. Use one stack per mode and environment; do not switch the
mode on a deployed stack as a migration. All sample identifiers are placeholders.

| Mode | What the stamp owns | Example |
|---|---|---|
| `apnHosted` | Azure NetworkSettings for GitHub-hosted larger runners, optional delete lock | [`runners-apn-eus-prd`](configs/runners-apn-eus-prd.bicepparam) |
| `acaJob` | Runner identity, optional ACR pull grant, optional internal Consumption environment, and scale-to-zero runner job | [`runners-aca-eus-dev`](configs/runners-aca-eus-dev.bicepparam) |

Use [`resources.bicep`](resources.bicep) with a platform-owned runner resource
group, or [`main.bicep`](main.bicep) to own the runner resource group and an
optional monthly 80%/100% budget. See the [subscription example](configs/runners-apn-eus-prd.sub.bicepparam).
Both use the same `runnerStamp` outputs.

## Bring the right network and identity

Supply either an existing subnet ID or an approved child subnet to carve from an
existing spoke. The stamp does not modify the parent VNet. Carving disables
Azure default outbound access and creates a deny-inbound NSG unless an existing
one is supplied. The network owner must confirm CIDR allocation, route table,
controlled egress, DNS, and private endpoint reachability. Validate that a custom
NSG allows any platform-required traffic without allowing unsolicited inbound
traffic. Only one stack should own each subnet.

- **APN:** Confirm GitHub plan, region, quota and `GitHub.Network` provider
  registration. Use an empty, dedicated subnet delegated to
  `GitHub.Network/networkSettings` and the numeric GitHub org or enterprise
  `databaseId`. After creation, use the RP-stamped `GitHubId` (the
  `githubNetworkSettingsId` output, or read the tag after provisioning) to
  configure GitHub private networking and bind the governed larger-runner group.
  Do not dual-manage it with the [Terraform APN root](../../runners/github-hosted-azure-private-networking/).
- **ACA:** Use an organization, a restricted runner group, and named repository
  basenames. For a new environment, use an exclusive `Microsoft.App/environments`
  subnet and a Log Analytics workspace that permits the shared-key authentication
  the AVM uses. If the stamp carves the subnet and creates its NSG, it allows Azure
  Load Balancer probes and traffic within the infrastructure subnet before denying
  all other inbound traffic. For environment reuse, pass its existing subnet ID
  and verify the environment's network posture; carving a subnet does not attach
  it to a reused environment. For ACR, ensure managed-identity image pulls and registry
  network access work; use registry RBAC mode compatible with `AcrPull` if this
  stamp owns the grant. Set `containerRegistryServer` explicitly for a nonstandard
  login server.

## Bootstrap ACA in two deployments

1. Omit `githubAppKeyVaultSecretUrl` to create the managed identity and network
   infrastructure without a job. Install the GitHub App only on approved
   repositories, with Actions read and organization self-hosted runners write
   as needed. Seed the private key into the approved Key Vault and grant the
   runner identity secret read at the narrowest supported scope. Vault access and
   DNS are owned outside this stamp.
2. Set the secret URL (not the key), App and installation IDs, and a reviewed
   runner image digest. The job uses the same Key Vault reference for KEDA `appKey`
   and for runner registration. Your image must honor the configured org, runner
   group, labels, ephemeral and update flags; exchange the App credentials for a
   short-lived runner registration token and clear them from the runner process
   environment before executing workflow code. The job identity and private
   network are still privileged surfaces: never run untrusted PRs here. Use a
   distinctive label such as `aca-runner` in protected workflows. Use separate
   scoped OIDC identities for Azure plan and apply; this runner identity is not
   the workload deployment identity.

## Validate and deploy

CI uses standalone Bicep CLI 0.49.2 and offline snapshots; it does not authenticate
or deploy. Use Azure CLI 2.76.0 or later and an identity authorized for `what-if`
and resource reads. Validate offline or run a live `what-if` preview from this folder:

```bash
az deployment group what-if --subscription 00000000-0000-0000-0000-000000000101 \
  --resource-group rg-coe-runners-dev-eus --template-file resources.bicep \
  --parameters configs/runners-aca-eus-dev.bicepparam --result-format FullResourcePayloads
```

Use `az deployment sub what-if` / `az stack sub create` with `main.bicep` and the
`.sub.bicepparam` wrapper when subscription-level resource group creation is permitted.
Before applying an Azure Deployment Stack, verify that `what-if` contains no parent
VNet changes, foreign RG changes, deletes, or overlapping CIDRs, and always pass
`--action-on-unmanage detachAll` with an explicit `--deny-settings-mode` (`none`,
`denyDelete`, or `denyWriteAndDelete`). Review deny assignments before applying
child-scope protections so Azure and platform owners can operate managed resources.

Before go-live, verify positive and negative scheduling, image pull, App/Vault
access, private DNS/egress, job cleanup and scale-to-zero, or APN tag retention
on redeploy. Offline validation cannot exercise those service interactions.
To roll back, stop GitHub scheduling first, revoke affected access, review
stack ownership and locks, then detach or remove only the retired runner assets.
