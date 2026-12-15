# Foundry evaluation: Azure Monitor query connectivity

This Terraform root adds Monitor query connectivity and role assignments for
an **existing** Microsoft Foundry project with workspace-based Application
Insights. Choose one network pattern and keep it in the same Terraform state.
The root does not create the project, monitoring resources, networks, or firewall
policy. It does not change public access on Application Insights or its workspace.

## Choose a network pattern

| Mode | What it creates | What must already be in place |
|---|---|---|
| `ampls_private_link` (default; Pattern B) | Azure Monitor Private Link Scope (AMPLS), scoped Application Insights and Log Analytics resources, and an `azuremonitor` private endpoint. Optionally add a data collection endpoint, manage private DNS, or allow TCP/443 to the endpoint's private IPs on a hub firewall. | A non-delegated private endpoint subnet in `location`, enough free IPs for the Monitor endpoint, and DNS and routing from the Foundry network to that endpoint. Do not put the endpoint in the Foundry delegated subnet. |
| `firewall_fqdn_allowlist` (Pattern A) | One HTTPS/443 application rule from the Foundry delegated subnet to `api.loganalytics.io` and `api.applicationinsights.io`. No AMPLS, private endpoint, or private DNS resources. | A user-defined route already sends this traffic to Azure Firewall. Supply `firewall_policy_id` and `foundry_delegated_subnet_cidr`. The target monitoring resources must accept public queries, and your network policy must permit this public path. |

These are **query** hosts, not telemetry ingestion hosts. Foundry evaluation
reads traces from the connected Application Insights component. Monitor
`LogsQueryClient` can query a workspace or query in resource context through
the Logs Query API (`api.loganalytics.io` for clients using that endpoint);
Application Insights query workflows also use `api.applicationinsights.io`.
The rule covers both paths; a single `LogsQueryClient` call does not necessarily
contact both hosts. SDK versions or endpoint overrides can use different
hostnames. Check the actual DNS and firewall logs before changing the allowlist.
The rule does not authorize ingestion, identity endpoints, or model traffic.

Pattern B implements the Monitor portion of Microsoft's
[15a evaluation-only sample](https://github.com/azure-ai-foundry/foundry-samples/tree/main/infrastructure/infrastructure-setup-bicep/15a-private-network-evaluation-only-setup).
It is the option for a private path to the scoped resources. To require
private-only access end to end, the Monitor owners must also review and, where
appropriate, disable public query and ingestion on **both** the component and the
workspace. The AMPLS modes do not change those resource flags. Controlling
public egress separately is important because Log Analytics ingestion uses
resource-specific endpoints that do not honor AMPLS ingestion access mode.

### DNS and routing in Pattern B

- Use one AMPLS per shared DNS context. If there is already a scope serving the
  same DNS context, extend it through its owning stack instead of deploying a
  competing scope and overwriting shared records.
- Supply `existing_monitor_private_dns_zone_ids` using the aliases `monitor`,
  `oms`, `ods`, `agentsvc`, and `blob`. Use all five existing zones or set
  `create_monitor_private_dns_zones = true` to create the missing zones. The
  endpoint integrates them in one DNS zone group. With both DNS maps empty and
  creation disabled, the root leaves DNS integration to the network owner.
- Supply `linked_virtual_network_ids` only for links this root should own, using
  stable short aliases. If a central resolver already serves the Foundry network,
  reuse its links and forwarding. For zones in another subscription, this root can
  attach them to the endpoint with the right permissions but cannot create their
  VNet links; leave that to the DNS owner.
- If an existing route sends private endpoint traffic through a hub firewall,
  supply both firewall inputs. The network rule permits TCP/443 to the private
  IPs on this endpoint's NIC, not to the entire endpoint subnet. The rule does not
  create routes or peering. Check DNS resolution, route symmetry, and effective
  firewall policy. Pick an unused collection group priority (default `1100`).

### Why `Open` is the AMPLS default

`Open` still uses the private endpoint for scoped resources, but does not block
access to other Monitor resources that allow public access. A change to
`PrivateOnly` can disrupt out-of-scope resources across networks sharing the
same DNS. Inventory those resources and test both query and ingestion before
tightening either setting.

**Create dataset > From traces** is distinct from a query initiated inside the
Foundry network. The documented managed dataset-generation flow requires
public query access on the linked Application Insights component and public
network access on any connected bring-your-own storage account. Setting the
AMPLS query policy to `Open` alone does not enable public access on either
resource. If policy requires public access to remain disabled, do not relax it
to make this flow pass; use an approved private query and dataset workflow instead.

## Identity and ownership

Use the **object/principal ID** of the Foundry project managed identity.
The root grants `Reader` and `Log Analytics Reader` on Application Insights in
both modes. Choose `workspace_access_mode` to match the existing workspace:

| Workspace access mode | Additional role on the workspace |
|---|---|
| `ResourceContext` | None |
| `RequireWorkspacePermissions` | `Log Analytics Reader` |
| `DataActionsOnly` | `Log Analytics Data Reader` |

`enable_protected_tables_reader` additionally grants `Privileged Monitoring Data
Reader` on the component and, when workspace assignments are required, on the
workspace. It is off by default. This root does not grant the submitting user
Foundry permissions or authorize model inference or storage. Wait for role
propagation before testing a trace evaluation with the project identity.

The Terraform Registry has no dedicated AMPLS Azure Verified Module (AVM).
The direct `azurerm_monitor_private_link_*` resources own the scope and scoped
services. The generic DNS and private endpoint AVMs do not expose the per-tag
`LastApplied` lifecycle behavior this starter uses. The firewall rule collection
group is a child of an externally owned policy; the `azurerm_role_assignment`
resources use the supplied principal without introducing an Entra provider.

## Validate and adopt

From this directory, the following commands validate the reference without
Azure credentials or a remote backend:

```shell
terraform fmt -check -recursive
terraform init -input=false -backend=false
terraform validate -no-color
terraform test -no-color
```

The tests use a mocked AzureRM provider and plan-only runs. The repository PR
workflow also runs Checkov. These checks do not prove Azure-side connectivity,
provider registration, service support in a region, or permissions.

For adoption in a private repository, replace the synthetic values from
`terraform.tfvars.example` in protected configuration, not in this public
example. Pre-register the required Azure resource providers (`Microsoft.Insights`
and `Microsoft.Network`, plus the providers for existing resources). Configure
the Azure Storage backend in the deployment subscription with Entra ID and OIDC
and a stable `<prefix>/<scope>-<region>-<env>.tfstate` key. Use separate read-only
plan and scoped apply identities. The latter needs access to manage the new
resources and authorize the endpoint, zone and VNet joins, firewall policy child,
and role assignments at the supplied scopes. Use a reviewed PR and an approved
CD run, not a local apply.

After deployment, verify query DNS and TCP/443 from the Foundry network, then
run a trace evaluation. For AMPLS, verify the hostnames resolve to this endpoint
and public-query flags match policy. For the FQDN mode, verify the expected
application-rule hits. Check **Create dataset > From traces** separately when
that workflow is in scope. To roll back, first review the plan for removing the
rule or changing/removing the private endpoint; coordinate shared DNS changes
with its owner. Changing `network_remediation_mode` can remove the old path, so
do not treat a mode switch as a zero-downtime rollback.

Sources: [Azure Monitor Private Link design](https://learn.microsoft.com/azure/azure-monitor/fundamentals/private-link-design),
[DNS configuration](https://learn.microsoft.com/azure/azure-monitor/fundamentals/private-link-configure),
[Monitor firewall endpoints](https://learn.microsoft.com/azure/azure-monitor/fundamentals/azure-monitor-network-access#logs-query-api-endpoints),
[Foundry evaluation permissions](https://learn.microsoft.com/azure/foundry/observability/how-to/evaluation-permissions),
and [trace dataset requirements](https://learn.microsoft.com/azure/foundry/observability/how-to/traces-to-dataset).
