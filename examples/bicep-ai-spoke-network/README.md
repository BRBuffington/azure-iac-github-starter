# AI connectivity spoke (RG #1)

This stamp owns a spoke VNet and its initial subnets before the shared services,
Foundry hub, or workload stamps are deployed. It does not own the hub, IPAM
pool, DNS zones, route tables, or applications. Use the typed `spokeNetwork`
output for the VNet ID, name, network RG name, and a subnet-ID map keyed by subnet
name. Downstream stamps can consume these IDs through their existing network
inputs; those stamps are not changed here. Avoid managing the same subnet from
two stacks.

| Example | Scope | Allocation |
| --- | --- | --- |
| `configs/portfolio-eus-dev.bicepparam` | Existing network RG | Static IPv4 `10.240.16.0/21`; seven derived subnets |
| `configs/portfolio-eus-uat.bicepparam` | Existing network RG | Static IPv4 `10.240.8.0/21`; seven derived subnets |
| `configs/portfolio-eus-uat.sub.bicepparam` | Subscription | Same UAT spoke plus the network RG; optional budget |
| `configs/portfolio-eus-prd.bicepparam` | Existing network RG | One approved IPv4 `/21`; seven derived subnets |
| `configs/portfolio-eus-prd.sub.bicepparam` | Subscription | Same spoke plus the network RG; optional budget |
| `configs/workload-ipam-eus-dev.bicepparam` | Existing workload network RG | 256 addresses requested from an existing AVNM IPAM pool; three child requests |

The portfolio example uses 1,888 of 2,048 raw addresses, leaving 160 unallocated.
The seven subnets cover ACA, private endpoints, two exclusive Foundry Agent
hubs, private runners, optional internal APIM, and PostgreSQL. Azure reserves
addresses within each subnet. Use an approved `/21` as the single portfolio
input; do not edit the child CIDRs. The IPAM sample contains no static prefixes.
Register all applicable routed/reserved ranges in the authoritative IPAM design
before use; IPAM cannot prevent collision with allocations it does not know.

The optional ACA runner sample uses `10.240.24.0/23`, outside the DEV
portfolio `/21`. To carve it in the same VNet, the network owner must reserve
and add that separate `/23` to the VNet address space in a reviewed parent
network change before deploying runners. The runner stamp does not resize the
VNet; the stock DEV portfolio config declares only the `/21`.

## Before deploying

- Replace all sample IDs, tags, CIDRs, and budget contacts with reviewed values.
  Set `budgetContactEmails` in the subscription config to enable 80%/100%
  alerts; the budget is in the billing account's currency, not necessarily USD.
- Confirm `CanNotDelete` lock and stack deny-mode ownership. A VNet lock can
  affect child operations, including deleting network attachments. Reverse hub
  peering stays with the hub owner by default. Enable `remotePeeringEnabled`
  only if this stack is authorized to own both sides; gateway transit requires
  a compatible hub gateway and reverse peering.
- The shared baseline NSG denies all inbound traffic (including default
  intra-VNet and Azure Load Balancer allows); explicit rules with lower numeric
  priorities override it. Review required service and private-runner flows
  before attaching workloads. Customize the baseline under network ownership or
  opt a subnet out (`createDefaultDenyNsg: false`) only with an approved alternative.
  Default outbound access is disabled; supply reviewed egress and DNS separately.
- Use explicit OIDC principal object IDs only when VNet-scoped **Network
  Contributor** is approved; this is not a subnet-only join grant. Verify any
  required delegated services and role-assignment permissions before rollout.

## VNet supernet containment policy

Central IT can publish and assign the optional
[VNet containment policy](policies/vnet-supernet-containment-deny.json)
separately from this stamp. Set `approvedSupernet` to a canonical CIDR such as
`10.240.0.0/16`. The policy evaluates every `addressPrefixes[*]` entry on VNet
create or update. Any prefix outside the supernet or from a different IP family
triggers the configured effect, including on dual-stack VNets. Pilot with
`Audit` before using the default `Deny`. Use centrally governed Azure Policy
exemptions (`Microsoft.Authorization/policyExemptions`) or assignment
`notScopes` for exceptions, never writer-controlled resource tags. The rule
does not require the array to be present or nonempty, and cannot validate an
IPAM allocation before its prefix is known.

Azure RBAC governs who can deploy to the subscription or resource group.
Containment does not prevent overlaps inside the supernet: use authoritative
IPAM reservations or the CI guard's `--reserved-cidrs-file` with a current
inventory to prevent overlap.

## Central hub Private DNS policy

Central IT can publish the optional [Azure Policy definition](policies/private-endpoint-dns-dine.json)
separately from this stamp. Assign it to the spoke resource groups that own the
private endpoints, not the hub DNS resource group. For each target
`privateEndpointGroupId`, supply `privateDnsZoneIds` as **1–5 full resource IDs**
for existing hub Private DNS zones with distinct zone names. For example:

| Group ID | Hub Private DNS zone names |
| --- | --- |
| `blob` | `privatelink.blob.core.windows.net` |
| `account` (Foundry `AIServices`) | `privatelink.cognitiveservices.azure.com`, `privatelink.openai.azure.com`, `privatelink.services.ai.azure.com` |

For Foundry, pass all three IDs in **one assignment**. An endpoint can have only
one zone group; separate policies can overwrite the same `/default` group. Group
IDs can be reused by other services, so scope assignments to endpoints with the
same DNS requirements and do not let multiple policies or IaC stacks manage a
single endpoint's zone group. The rule matches `privateLinkServiceConnections`,
not manually requested connections. Set `ExcludePrivateDnsPolicy=true` on an
endpoint only for an approved exception with separate DNS ownership.

1. Pilot with the default `AuditIfNotExists`. Confirm each scoped endpoint has
   all required zones in its group, check for competing assignments, and review
   any existing zone configs before allowing writes. Zone groups that already
   include all required IDs are compliant, even if they also include other zones.
2. For `DeployIfNotExists`, use an assignment managed identity. Grant **Network
   Contributor** only on the spoke endpoint resource groups and **Private DNS
   Zone Contributor** only on each referenced hub zone. Verify the per-zone
   grants explicitly, especially across subscriptions; do not rely on portal
   role creation for the array parameter or grant both roles at both scopes.
3. Switch effects through reviewed deployment, and run a remediation task for
   existing noncompliant endpoints. Remediation writes the complete configured
   list to `/default`, not a merge. Include any zones that must be retained and
   migrate or exempt endpoints with an incomplete, non-default group before
   enabling remediation. Verify private resolution from the spokes after rollout.
   Switching back to audit or `Disabled` stops new policy writes; it does not
   undo zone group changes. Cancel active remediation tasks separately.

For tighter permissions, central IT can replace `roleDefinitionIds` in its
reviewed copy with custom role IDs and bind them at the scopes below:

| Assignment scope | Custom role actions |
| --- | --- |
| Spoke endpoint resource groups | `Microsoft.Network/privateEndpoints/read`, `Microsoft.Network/privateEndpoints/privateDnsZoneGroups/read`, `Microsoft.Network/privateEndpoints/privateDnsZoneGroups/write`, `Microsoft.Resources/deployments/*` |
| Exact hub DNS zones | `Microsoft.Network/privateDnsZones/read`, `Microsoft.Network/privateDnsZones/join/action` |

The policy manages DNS zone associations only. Central IT still owns zone
creation, VNet links, resolvers, and forwarding. See [Private DNS zone group
limits and resolution patterns](https://learn.microsoft.com/azure/private-link/private-endpoint-dns-integration#private-dns-zone-group).

## Preview, review, then deploy from approved CI

From this example directory, with Azure CLI authenticated and standalone Bicep
0.49.2 installed (override `BICEP_BIN` or `PYTHON_BIN` if needed):

```bash
bash scripts/deploy-stack.sh --scope rg \
  --subscription 00000000-0000-0000-0000-000000000103 \
  --resource-group rg-coe-network-prd-eus --stack-name portfolio-eus-prd \
  --parameters configs/portfolio-eus-prd.bicepparam \
  --approved-supernet 10.240.0.0/21 --reserved-cidrs-file /path/to/reserved-cidrs.txt
```

The runner requires a pinned subscription and uses a full-payload ARM what-if.
Pass the current on-premises/ExpressRoute/BGP, peer, and cross-cloud reservations
as a JSON array of strings or one CIDR per line (`#` comments allowed). The
optional `--approved-supernet` bounds all visible IPv4 or IPv6 prefixes; values
from the other address family fail containment. What-if cannot predict the
prefixes allocated by IPAM at deploy time: verify the pool policy in advance
and validate the actual allocation before connecting routes or attaching services.

For a subscription preview use `--scope sub --location eastus` and the `.sub`
config. Apply requires `--apply` **and** an explicit `--deny-mode` in an approved
job. Use `denyWriteAndDelete` with `detachAll` in production when compatible with
downstream operations. An ARM what-if is not a preview of stack unmanage actions;
deletion modes require `--allow-delete` plus separate stack review. The guard
still blocks VNet/RG deletes and parent VNet address-space or DNS changes. Review
any parent reconfiguration separately; do not bypass the guard to force a retry.

Run the job in [bicep-validate.yml](../../.github/workflows/bicep-validate.yml)
or `python .github/scripts/test_bicep_ai_spoke_network.py` from the repository
root to check the offline snapshots and failure paths. No live deployment is
required for those checks.
