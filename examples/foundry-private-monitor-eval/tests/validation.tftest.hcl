mock_provider "azurerm" {}

variables {
  subscription_id                     = "00000000-0000-0000-0000-000000000000"
  tenant_id                           = "11111111-1111-1111-1111-111111111111"
  resource_group_name                 = "rg-ai-eval"
  application_insights_resource_id    = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.Insights/components/appi-ai-eval"
  log_analytics_workspace_resource_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.OperationalInsights/workspaces/log-ai-eval"
  foundry_project_principal_id        = "11111111-1111-1111-1111-111111111111"
}

run "ampls_private_link_default" {
  command = plan

  variables {
    private_endpoint_subnet_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.Network/virtualNetworks/vnet-ai-eval/subnets/snet-endpoints"
  }

  assert {
    condition = (
      length(azurerm_monitor_private_link_scope.monitor) == 1 &&
      azurerm_monitor_private_link_scope.monitor["monitor"].query_access_mode == "Open" &&
      azurerm_monitor_private_link_scope.monitor["monitor"].ingestion_access_mode == "Open" &&
      toset([for service in azurerm_monitor_private_link_scoped_service.monitor : service.linked_resource_id]) ==
      toset([var.application_insights_resource_id, var.log_analytics_workspace_resource_id])
    )
    error_message = "The default mode must scope both Monitor resources with Open query and ingestion policies."
  }

  assert {
    condition = (
      length(azurerm_private_endpoint.monitor) == 1 &&
      toset(one(azurerm_private_endpoint.monitor["monitor"].private_service_connection).subresource_names) == toset(["azuremonitor"]) &&
      length(azurerm_private_endpoint.monitor["monitor"].private_dns_zone_group) == 0 &&
      length(azurerm_firewall_policy_rule_collection_group.monitor) == 0
    )
    error_message = "Plan one azuremonitor endpoint and leave DNS zones and firewall rules externally managed by default."
  }

  assert {
    condition = (
      toset([for grant in azurerm_role_assignment.application_insights : grant.role_definition_name]) == toset(["Reader", "Log Analytics Reader"]) &&
      alltrue([for grant in azurerm_role_assignment.application_insights : grant.scope == var.application_insights_resource_id && grant.principal_id == var.foundry_project_principal_id]) &&
      length(azurerm_role_assignment.workspace) == 0
    )
    error_message = "ResourceContext must grant the two component roles to the Foundry project identity only."
  }
}

run "ampls_private_dns_and_hub_firewall" {
  command = plan

  variables {
    private_endpoint_subnet_id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.Network/virtualNetworks/vnet-ai-eval/subnets/snet-endpoints"
    data_collection_endpoint_resource_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.Insights/dataCollectionEndpoints/dce-ai-eval"
    firewall_policy_id                   = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.Network/firewallPolicies/fwpol-ai-eval"
    foundry_delegated_subnet_cidr        = "10.0.0.0/24"
    ampls_query_access_mode              = "PrivateOnly"
    create_monitor_private_dns_zones     = true
    existing_monitor_private_dns_zone_ids = {
      blob = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net"
    }
    linked_virtual_network_ids = {
      hub = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.Network/virtualNetworks/vnet-ai-eval"
    }
    enable_protected_tables_reader = true
    workspace_access_mode          = "RequireWorkspacePermissions"
  }

  assert {
    condition = (
      length(azurerm_private_dns_zone.monitor) == 4 &&
      length(azurerm_private_dns_zone_virtual_network_link.monitor) == 5 &&
      length(one(azurerm_private_endpoint.monitor["monitor"].private_dns_zone_group).private_dns_zone_ids) == 5 &&
      azurerm_monitor_private_link_scoped_service.monitor["data-collection-endpoint"].linked_resource_id == var.data_collection_endpoint_resource_id &&
      azurerm_monitor_private_link_scope.monitor["monitor"].query_access_mode == "PrivateOnly"
    )
    error_message = "Reuse the supplied zone, create and link the missing zones, and honor the optional scoped service and query mode."
  }

  assert {
    condition = (
      length(azurerm_firewall_policy_rule_collection_group.monitor["monitor"].application_rule_collection) == 0 &&
      toset(one(one(azurerm_firewall_policy_rule_collection_group.monitor["monitor"].network_rule_collection).rule).protocols) == toset(["TCP"]) &&
      toset(one(one(azurerm_firewall_policy_rule_collection_group.monitor["monitor"].network_rule_collection).rule).destination_ports) == toset(["443"]) &&
      toset(one(one(azurerm_firewall_policy_rule_collection_group.monitor["monitor"].network_rule_collection).rule).source_addresses) == toset([var.foundry_delegated_subnet_cidr])
    )
    error_message = "The private-path firewall rule must use TCP/443 from the delegated subnet, without a public FQDN rule."
  }

  assert {
    condition = (
      azurerm_role_assignment.application_insights["protected_reader"].role_definition_name == "Privileged Monitoring Data Reader" &&
      toset([for grant in azurerm_role_assignment.workspace : grant.role_definition_name]) == toset(["Log Analytics Reader", "Privileged Monitoring Data Reader"]) &&
      alltrue([for grant in azurerm_role_assignment.workspace : grant.scope == var.log_analytics_workspace_resource_id && grant.principal_id == var.foundry_project_principal_id])
    )
    error_message = "Protected reads must be opt-in and assigned at the component and workspace scopes when the workspace requires its own grants."
  }
}

run "firewall_fqdn_allowlist" {
  command = plan

  variables {
    network_remediation_mode      = "firewall_fqdn_allowlist"
    firewall_policy_id            = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.Network/firewallPolicies/fwpol-ai-eval"
    foundry_delegated_subnet_cidr = "10.0.0.0/24"
    workspace_access_mode         = "DataActionsOnly"
  }

  assert {
    condition = (
      length(azurerm_monitor_private_link_scope.monitor) == 0 &&
      length(azurerm_monitor_private_link_scoped_service.monitor) == 0 &&
      length(azurerm_private_endpoint.monitor) == 0 &&
      length(azurerm_private_dns_zone.monitor) == 0 &&
      length(azurerm_private_dns_zone_virtual_network_link.monitor) == 0 &&
      length(azurerm_firewall_policy_rule_collection_group.monitor["monitor"].network_rule_collection) == 0
    )
    error_message = "FQDN mode must not create any AMPLS, private DNS, or private network rule resources."
  }

  assert {
    condition = (
      one(one(azurerm_firewall_policy_rule_collection_group.monitor["monitor"].application_rule_collection).rule).protocols[0].type == "Https" &&
      one(one(azurerm_firewall_policy_rule_collection_group.monitor["monitor"].application_rule_collection).rule).protocols[0].port == 443 &&
      toset(one(one(azurerm_firewall_policy_rule_collection_group.monitor["monitor"].application_rule_collection).rule).destination_fqdns) == toset(["api.loganalytics.io", "api.applicationinsights.io"]) &&
      toset(one(one(azurerm_firewall_policy_rule_collection_group.monitor["monitor"].application_rule_collection).rule).source_addresses) == toset([var.foundry_delegated_subnet_cidr])
    )
    error_message = "FQDN mode must allow only HTTPS/443 to the two query hosts from the Foundry delegated subnet."
  }

  assert {
    condition = (
      toset([for grant in azurerm_role_assignment.application_insights : grant.role_definition_name]) == toset(["Reader", "Log Analytics Reader"]) &&
      toset([for grant in azurerm_role_assignment.workspace : grant.role_definition_name]) == toset(["Log Analytics Data Reader"])
    )
    error_message = "FQDN mode must still grant component RBAC and use the workspace data-plane role for DataActionsOnly."
  }
}

run "reject_missing_ampls_subnet" {
  command = plan

  expect_failures = [terraform_data.configuration_guard]
}

run "reject_missing_firewall_policy_and_source" {
  command = plan

  variables {
    network_remediation_mode = "firewall_fqdn_allowlist"
  }

  expect_failures = [terraform_data.configuration_guard]
}

run "reject_partial_ampls_firewall_inputs" {
  command = plan

  variables {
    private_endpoint_subnet_id    = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.Network/virtualNetworks/vnet-ai-eval/subnets/snet-endpoints"
    foundry_delegated_subnet_cidr = "10.0.0.0/24"
  }

  expect_failures = [terraform_data.configuration_guard]
}

run "reject_wrong_dns_zone_id_for_alias" {
  command = plan

  variables {
    private_endpoint_subnet_id       = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.Network/virtualNetworks/vnet-ai-eval/subnets/snet-endpoints"
    create_monitor_private_dns_zones = true
    existing_monitor_private_dns_zone_ids = {
      monitor = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-ai-eval/providers/Microsoft.Network/privateDnsZones/privatelink.blob.core.windows.net"
    }
  }

  expect_failures = [terraform_data.configuration_guard]
}
