# Monitor can assign multiple IPs to one private endpoint. Read only the NIC
# created for this endpoint rather than allowing all of the endpoint subnet.
data "azurerm_network_interface" "monitor" {
  for_each = local.firewall_private_rule_enabled

  name                = one(azurerm_private_endpoint.monitor[each.key].network_interface).name
  resource_group_name = var.resource_group_name
}

# The firewall policy is externally owned. Manage only one explicitly scoped
# child rule collection group, not the firewall policy AVM or its other rules.
resource "azurerm_firewall_policy_rule_collection_group" "monitor" {
  for_each = local.firewall_rule_groups

  name               = "rcg-${local.name_prefix}-monitor"
  firewall_policy_id = var.firewall_policy_id
  priority           = var.firewall_rule_collection_group_priority

  dynamic "application_rule_collection" {
    for_each = local.firewall_fqdn_rule_enabled

    content {
      name     = "monitor-query"
      priority = 100
      action   = "Allow"

      rule {
        name              = "allow-monitor-query"
        source_addresses  = [var.foundry_delegated_subnet_cidr]
        destination_fqdns = local.firewall_query_fqdns

        protocols {
          type = "Https"
          port = 443
        }
      }
    }
  }

  dynamic "network_rule_collection" {
    for_each = local.firewall_private_rule_enabled

    content {
      name     = "monitor-private-link"
      priority = 100
      action   = "Allow"

      rule {
        name                  = "allow-monitor-private-link"
        source_addresses      = [var.foundry_delegated_subnet_cidr]
        protocols             = ["TCP"]
        destination_ports     = ["443"]
        destination_addresses = sort(distinct(data.azurerm_network_interface.monitor[each.key].private_ip_addresses))
      }
    }
  }

  depends_on = [terraform_data.configuration_guard]

  lifecycle {
    precondition {
      condition     = contains(keys(local.firewall_fqdn_rule_enabled), each.key) ? true : length(data.azurerm_network_interface.monitor[each.key].private_ip_addresses) > 0
      error_message = "The Monitor endpoint NIC must have at least one private IP before creating its firewall rule."
    }
  }
}
