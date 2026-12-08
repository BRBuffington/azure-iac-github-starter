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
