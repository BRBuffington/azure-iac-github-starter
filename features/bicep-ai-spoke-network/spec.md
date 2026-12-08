# Spoke network stamp — Slice 1

- Deploy RG #1 independently: subscription wrapper creates the network RG;
  resource-group entrypoint targets an existing RG. Use pinned Azure Verified
  Modules for VNet, baseline NSG, and optional RG budget.
- Derive the seven portfolio subnets from a single approved IPv4 `/21` or
  request a VNet and matching subnets from approved AVNM IPAM pools. Reject
  mixed or missing allocation modes and explicit agent-reserved overlaps.
- Expose a typed VNet and subnet ID handoff for the three downstream Bicep
  stamps. Keep hub peering one-sided by default and scope downstream grants
  to the spoke VNet.
- Require ARM what-if before a stack write; guard VNet/RG lifecycle, parent
  VNet changes and visible CIDRs. Treat unseen IPAM allocations and stack
  unmanage actions as separate approval checks.
- Deliver synthetic RG and subscription configs, offline snapshots, targeted
  tests and a dedicated validation job. No live deployment or downstream
  wiring is in scope.
