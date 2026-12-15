resource "terraform_data" "configuration_guard" {
  lifecycle {
    precondition {
      condition     = !local.is_ampls_mode || var.private_endpoint_subnet_id != null
      error_message = "ampls_private_link requires private_endpoint_subnet_id."
    }

    precondition {
      condition     = local.is_ampls_mode || local.firewall_inputs_present
      error_message = "firewall_fqdn_allowlist requires firewall_policy_id and foundry_delegated_subnet_cidr."
    }

    precondition {
      condition     = (var.firewall_policy_id == null) == (var.foundry_delegated_subnet_cidr == null)
      error_message = "Supply both firewall_policy_id and foundry_delegated_subnet_cidr, or neither."
    }

    precondition {
      condition = local.is_ampls_mode || (
        var.private_endpoint_subnet_id == null && var.data_collection_endpoint_resource_id == null &&
        !var.create_monitor_private_dns_zones && length(var.existing_monitor_private_dns_zone_ids) == 0 &&
        length(var.linked_virtual_network_ids) == 0 &&
        var.ampls_query_access_mode == "Open" && var.ampls_ingestion_access_mode == "Open"
      )
      error_message = "Leave AMPLS-specific subnet, scoped service, DNS, and access mode inputs at their defaults in firewall_fqdn_allowlist mode."
    }

    precondition {
      condition = alltrue([
        for key, id in var.existing_monitor_private_dns_zone_ids :
        contains(keys(local.monitor_dns_zones), key) && try(endswith(lower(id), "/${local.monitor_dns_zones[key]}"), false)
      ])
      error_message = "Each existing DNS zone key must match its standard Azure Monitor zone name."
    }

    precondition {
      condition = (
        (length(var.existing_monitor_private_dns_zone_ids) == 0 && length(var.linked_virtual_network_ids) == 0) ||
        var.create_monitor_private_dns_zones ||
        length(local.existing_monitor_dns_zones) == length(local.monitor_dns_zones)
      )
      error_message = "Supply all five existing Monitor DNS zones, enable creation of missing zones, or leave both DNS maps empty for external DNS ownership."
    }

    precondition {
      condition = length(var.linked_virtual_network_ids) == 0 || alltrue([
        for zone in values(local.existing_monitor_dns_zones) : zone.subscription_id == lower(var.subscription_id)
      ])
      error_message = "This root can create VNet links only for DNS zones in subscription_id. Leave linked_virtual_network_ids empty when a separate subscription owns the zone links."
    }
  }
}
