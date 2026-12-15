# The Terraform AVM catalog does not have a dedicated Monitor Private Link Scope
# module. AzureRM exposes the scope and scoped services without an AzAPI wrapper.
resource "azurerm_monitor_private_link_scope" "monitor" {
  for_each = local.ampls_enabled

  name                  = "ampls-${local.name_prefix}"
  resource_group_name   = var.resource_group_name
  query_access_mode     = var.ampls_query_access_mode
  ingestion_access_mode = var.ampls_ingestion_access_mode
  tags                  = local.common_tags

  depends_on = [terraform_data.configuration_guard]

  lifecycle {
    ignore_changes = [tags["LastApplied"]]
  }
}

resource "azurerm_monitor_private_link_scoped_service" "monitor" {
  for_each = local.monitor_scoped_services

  name                = "${local.name_prefix}-${each.key}"
  resource_group_name = var.resource_group_name
  scope_name          = azurerm_monitor_private_link_scope.monitor["monitor"].name
  linked_resource_id  = each.value
}

# The private DNS AVM does not expose a LastApplied ignore for the zone. Use
# AzureRM links for consistent ownership across both new and pre-existing zones.
resource "azurerm_private_dns_zone" "monitor" {
  for_each = local.monitor_dns_zones_to_create

  name                = each.value
  resource_group_name = var.resource_group_name
  tags                = local.common_tags

  depends_on = [terraform_data.configuration_guard]

  lifecycle {
    ignore_changes = [tags["LastApplied"]]
  }
}

resource "azurerm_private_dns_zone_virtual_network_link" "monitor" {
  for_each = local.monitor_dns_zone_links

  name                  = "link-${local.name_prefix}-${each.value.vnet_alias}"
  resource_group_name   = each.value.resource_group_name
  private_dns_zone_name = local.monitor_dns_zones[each.value.zone_key]
  virtual_network_id    = each.value.virtual_network_id
  registration_enabled  = false
  tags                  = local.common_tags

  depends_on = [terraform_data.configuration_guard]

  lifecycle {
    ignore_changes = [tags["LastApplied"]]
  }
}

# The generic endpoint AVM does not expose a LastApplied ignore for its tags.
# AzureRM keeps the endpoint and its conditional Monitor DNS zone group together.
resource "azurerm_private_endpoint" "monitor" {
  for_each = local.ampls_endpoints

  name                = "pe-${local.name_prefix}-monitor"
  resource_group_name = var.resource_group_name
  location            = var.location
  subnet_id           = each.value
  tags                = local.common_tags

  private_service_connection {
    name                           = "psc-${local.name_prefix}-monitor"
    private_connection_resource_id = azurerm_monitor_private_link_scope.monitor[each.key].id
    is_manual_connection           = false
    subresource_names              = ["azuremonitor"]
  }

  dynamic "private_dns_zone_group" {
    for_each = local.monitor_dns_zone_group

    content {
      name                 = private_dns_zone_group.key
      private_dns_zone_ids = private_dns_zone_group.value
    }
  }

  depends_on = [azurerm_monitor_private_link_scoped_service.monitor]

  lifecycle {
    ignore_changes = [tags["LastApplied"]]
  }
}
