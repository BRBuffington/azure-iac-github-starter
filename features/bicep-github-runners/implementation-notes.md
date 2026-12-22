# Implementation notes

## Bicep stamp

- Bicep treats tracked-resource tags as deployment-start values (`BCP120`). The APN entrypoint reads `GitHubId` through an existing full reference and passes `existingGitHubId` into `modules/apn-network-settings.bicep`; the provider-stamped post-apply tag remains the authoritative APN handoff.
- `modules/spoke-subnets.bicep` targets only the explicitly named spoke resource group. For a carved `acaJob` subnet, `runnerNsg` adds Azure Load Balancer and infrastructure-subnet allowances ahead of the final deny-all rule.
- Both subnet-creation modes keep `defaultOutboundAccess: false`. They reuse the existing stack-owned route table declaration for a hub firewall next hop, including cross-RG carve, or attach a supplied route table ID. The Bicep inputs keep both fields optional for externally managed egress; neither field is applied to an existing subnet.
- KEDA uses `githubApiURL`, `noDefaultLabels: 'true'`, and GitHub App `appKey` authentication. A missing Key Vault secret URL defers the Container Apps job instead of creating an unauthenticated scaler.
- Snapshot validation covers both modes and the subscription wrapper. Runtime fields such as managed-identity principal IDs and provider stamps are not asserted as live values.
- For ACA images, reuse the Microsoft `github-runner-aca` image design and pin a private-ACR digest. Keep Plan and Apply OIDC identities separate from image execution and registry pull identities.

## Guarded stack deployment

- `scripts/deploy-stack.sh` selects `resources.bicep` for resource-group scope or `main.bicep` for subscription scope, lints, compiles parameters, and previews before any stack create. It defaults to dry-run and requires an explicit deny mode for `--apply`.
- `scripts/Deploy-GitHubRunnerStack.ps1` adds the PowerShell 7 preflight and `GitHub.Network` provider-registration flow. It is dry-run by default, requires `-Apply` and `-DenySettingsMode` together, creates stacks with detach-on-unmanage behavior, and verifies APN `tags.GitHubId` from the provisioned resource.
- `scripts/guard_whatif.py` rejects incomplete previews, resource deletes, Deploy/Unsupported change types, any parent VNet change, and foreign resource-group changes. For visible subnet Create/Modify payloads it checks address prefixes against the approved supernet and reserved CIDRs. It does not replace live IPAM or peering verification.
- `scripts/Start-RunnerBootstrap.ps1` validates the egress choice for new subnets and persists `runnerEgressChoice` and `existingSubnetEgressConfirmed`. An existing-only first run requires confirmation up front. With a creation fallback, an unconfirmed existing candidate passes `-RefuseExistingSubnet` to `Deploy-GitHubRunnerStack.ps1`; a successful existing-subnet probe then blocks deployment rather than triggering fallback. Reusing a route table requires a same-subscription ID and a read-only region check. Choice 1 retains the legacy firewall target signature; a valid pinned replay uses its recorded parameter pair without rewriting network parameters.

## GitHub control plane

- `scripts/Sync-GitHubPrivateRunner.ps1` separates `ResolveOrg`, `Ensure`, and `Remove`. Every mutating operation is hidden behind `-Apply`; Org Admin-scoped `GH_TOKEN` access is required for the organization.
- `Ensure` restricts repository and workflow reach, rejects default/inherited or drifted runner-group adoption, creates or updates APN network configuration bindings, and keeps hosted runner public networking disabled.
- The APN path consumes the verified Azure `GitHubId`; ACA uses this script only for the governed runner-group policy while the job image performs ephemeral self-hosted runner registration.

## CI

The `validate-bicep-github-runners` job formats, lints, and compiles Bicep, validates Bash syntax, executes both PowerShell 7 suites, and runs the Python snapshot plus guard/deployment contracts. CI is offline and never authorizes an Azure or GitHub mutation.

## Template repository

[BRBuffington/apn-runners](https://github.com/BRBuffington/apn-runners) is generated
from this starter. Update the sources or `templates/apn-runners/manifest.json`
here first (and keep the drift workflow's path filters in sync). From the
starter root, run `pwsh -File ./scripts/Publish-RunnerTemplate.ps1 -TargetPath ../apn-runners`
with a dedicated local clone of the template. The script replaces its working
tree except for `.git`, including deleting unlisted files. Review the diff,
then commit and push in the template clone. `-Check` compares against its public
`main` archive without credentials.
