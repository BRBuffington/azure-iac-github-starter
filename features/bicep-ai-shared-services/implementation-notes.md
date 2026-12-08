# Bicep AI Shared Services Implementation Notes

- The shared internal Container Apps Environment is enabled by default via non-nullable `SharedAcaEnvironmentSpec` (`enabled: true`, `zoneRedundant: (environmentName == 'prd')`). Callers set `enabled: false` only when workload stamps deploy isolated environments.
- The subscription budget start date is derived in the entrypoint with the current UTC month, producing the first day of that month in ISO-8601 form. Configuration files inherit this dynamic default instead of pinning a deployment to a fixed month.
- The runner uses the canonical `--deny-settings-excluded-actions` and `--deny-settings-excluded-principals` flags with backward-compatible aliases. Keep Container App control-plane writes out of UAT/PRD stateful deny exceptions; use a digest-only release stack or compensating Azure Policy. Scope the OIDC deployer's `Microsoft.Authorization/roleAssignments/write` with ABAC to approved non-admin runtime/data grants, including any RBAC-only Key Vault grants when deploying the workload stamp.

## East US (`eus`) reference and CIDR policy

The four-root catalog is `bicep-ai-spoke-network` (RG #1, connectivity),
`bicep-ai-shared-services` (RG #2, regional platform), `bicep-ai-foundry-hub`
(Hub RG, Foundry and shared agent stores), and `bicep-ai-workload-stamp`
(RG #3, per use case).

[`platform-eus-dev`](../../examples/bicep-ai-shared-services/configs/platform-eus-dev.bicepparam) uses pre-provisioned
PE and ACA subnets in `rg-coe-network-dev-eus`; the East US spoke is expected to
be globally peered to the East US 2 connectivity hub. The global ACR and Blob
Private DNS zones stay in `rg-connectivity-hub-eus2`. The separate
`buildRegionalAcaPrivateDnsZoneId` helper is for callers adding an ACA private
endpoint; this config does not deploy one.

Pass `--approved-supernet <CIDR>` and/or `--reserved-cidrs-file <FILE>` to
`scripts/deploy-stack.sh` or `scripts/guard_whatif.py`. The file accepts a JSON
array of CIDR strings or one CIDR per line with `#` comments. The guard checks
visible VNet/subnet Create and Modify prefixes and always rejects Foundry-reserved
ranges on agent subnets. It does not discover live reservations or verify peering.
