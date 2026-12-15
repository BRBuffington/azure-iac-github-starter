locals {
  name_prefix = "${var.scope}-${var.region_alias}-${var.environment}"
  common_tags = merge(var.tags, {
    DeployedByRepo = var.deployed_by_repo
    LastApplied    = "ManagedByCI"
  })

  is_ampls_mode = var.network_remediation_mode == "ampls_private_link"
  ampls_enabled = local.is_ampls_mode ? { monitor = true } : {}
  ampls_endpoints = {
    for key in keys(local.ampls_enabled) : key => var.private_endpoint_subnet_id
    if var.private_endpoint_subnet_id != null
  }
  monitor_scoped_services = {
    for key, id in {
      application-insights     = var.application_insights_resource_id
      log-analytics            = var.log_analytics_workspace_resource_id
      data-collection-endpoint = var.data_collection_endpoint_resource_id
    } : key => id if local.is_ampls_mode && id != null
  }

  monitor_dns_zones = {
    monitor  = "privatelink.monitor.azure.com"
    oms      = "privatelink.oms.opinsights.azure.com"
    ods      = "privatelink.ods.opinsights.azure.com"
    agentsvc = "privatelink.agentsvc.azure-automation.net"
    blob     = "privatelink.blob.core.windows.net"
  }
  existing_monitor_dns_zones = {
    for key, id in var.existing_monitor_private_dns_zone_ids : key => {
      id                  = id
      resource_group_name = try(split("/", id)[4], null)
      subscription_id     = try(lower(split("/", id)[2]), "")
    } if local.is_ampls_mode && contains(keys(local.monitor_dns_zones), key)
  }
  monitor_dns_zones_to_create = {
    for key, domain in local.monitor_dns_zones : key => domain
    if local.is_ampls_mode && var.create_monitor_private_dns_zones && !contains(keys(local.existing_monitor_dns_zones), key)
  }
  monitor_private_dns_zone_ids = merge(
    { for key, zone in local.existing_monitor_dns_zones : key => zone.id },
    { for key, zone in azurerm_private_dns_zone.monitor : key => zone.id }
  )
  monitor_dns_zone_group = length(local.monitor_private_dns_zone_ids) > 0 ? { monitor = values(local.monitor_private_dns_zone_ids) } : {}
  monitor_dns_zone_links = {
    for pair in setproduct(concat(keys(local.existing_monitor_dns_zones), keys(local.monitor_dns_zones_to_create)), keys(var.linked_virtual_network_ids)) :
    "${pair[0]}/${pair[1]}" => {
      zone_key            = pair[0]
      vnet_alias          = pair[1]
      virtual_network_id  = var.linked_virtual_network_ids[pair[1]]
      resource_group_name = contains(keys(local.existing_monitor_dns_zones), pair[0]) ? local.existing_monitor_dns_zones[pair[0]].resource_group_name : azurerm_private_dns_zone.monitor[pair[0]].resource_group_name
    }
  }

  firewall_inputs_present       = var.firewall_policy_id != null && var.foundry_delegated_subnet_cidr != null
  firewall_query_fqdns          = ["api.loganalytics.io", "api.applicationinsights.io"]
  firewall_fqdn_rule_enabled    = !local.is_ampls_mode && local.firewall_inputs_present ? { monitor = true } : {}
  firewall_private_rule_enabled = local.firewall_inputs_present ? { for key in keys(local.ampls_endpoints) : key => true } : {}
  firewall_rule_groups          = merge(local.firewall_fqdn_rule_enabled, local.firewall_private_rule_enabled)

  privileged_reader_role = "Privileged Monitoring Data Reader"
  app_insights_roles = merge(
    { reader = "Reader", log_reader = "Log Analytics Reader" },
    var.enable_protected_tables_reader ? { protected_reader = local.privileged_reader_role } : {}
  )
  workspace_roles = var.workspace_access_mode == "ResourceContext" ? {} : merge(
    { log_reader = var.workspace_access_mode == "DataActionsOnly" ? "Log Analytics Data Reader" : "Log Analytics Reader" },
    var.enable_protected_tables_reader ? { protected_reader = local.privileged_reader_role } : {}
  )
}
