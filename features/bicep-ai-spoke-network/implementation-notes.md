# Implementation notes

- The default network RG is `rg-coe-network-prd-eus` for the portfolio;
  `vnet-coe-spoke-prd-eus` matches the shared services naming helper. A custom
  `networkName` distinguishes dedicated workload spokes. AVM 0.10.2 serializes
  its subnet deployments with `@batchSize(1)`.
- The portfolio uses `/23` indices 0–1, `/24` indices 4–6, `/26` index 28, and
  `/27` index 58. Those ranges are contiguous and pairwise disjoint. The unused
  tail is `.7.96`–`.7.255` in the example. The allocation counts are raw, not
  usable host counts.
- `build-params` checks the parameter schema, not cross-parameter runtime
  invariants. The negative tests compile parameters first, then use offline
  snapshot evaluation to exercise ARM `fail()` in the VNet module inputs.
- The budget preserves the existing start date, otherwise defaults to the first
  day of the current UTC month. The sample leaves budgeting off so it does not
  require a real billing destination.
- CIDR evidence comes from ARM what-if (full resource payload and after-side
  deltas), not a BGP session or direct route-table query. The reservations file
  must be sourced and reviewed by the network owner. Verify actual IPAM
  allocations and service requirements before downstream rollout.
- Rollback for this un-applied reference is a source revert. Once adopted, plan
  rollback through the protected deployment job; keep `detachAll`, review
  exclusive ownership, and do not remove locks or peering implicitly.

## East US (`eus`) downstream handoff

The four-root catalog is `bicep-ai-spoke-network` (RG #1, connectivity),
`bicep-ai-shared-services` (RG #2, regional platform), `bicep-ai-foundry-hub`
(Hub RG, Foundry and shared agent stores), and `bicep-ai-workload-stamp`
(RG #3, per use case).

The East US dev platform and Hub 01 configs expect pre-provisioned spoke
subnets (PE, ACA and an exclusive agent subnet) on a VNet globally peered to
the East US 2 connectivity hub. Provision these from reviewed RG #1 inputs;
the checked-in IPAM sample is a separate dedicated-workload example.

Pass `--approved-supernet <CIDR>` and/or `--reserved-cidrs-file <FILE>` to
`scripts/deploy-stack.sh` or `scripts/guard_whatif.py`. The file accepts a JSON
array of CIDR strings or one CIDR per line with `#` comments. The guard checks
visible VNet/subnet Create and Modify prefixes and always rejects Foundry-reserved
ranges on agent subnets. It does not discover live reservations or verify peering.
