output "network_remediation_mode" {
  description = "Selected networking pattern."
  value       = var.network_remediation_mode
}

output "monitor_private_link_scope_id" {
  description = "Monitor private link scope ID, or null in FQDN allowlist mode."
  value       = one([for scope in azurerm_monitor_private_link_scope.monitor : scope.id])
}

output "monitor_private_endpoint_id" {
  description = "Monitor private endpoint ID, or null in FQDN allowlist mode."
  value       = one([for endpoint in azurerm_private_endpoint.monitor : endpoint.id])
}

output "monitor_private_dns_zone_ids" {
  description = "Monitor DNS zone IDs by standard zone alias; empty for DNS managed outside this root."
  value       = local.monitor_private_dns_zone_ids
}

output "firewall_rule_collection_group_id" {
  description = "Firewall rule collection group ID, or null if no firewall rule was requested."
  value       = one([for group in azurerm_firewall_policy_rule_collection_group.monitor : group.id])
}

output "role_assignment_ids" {
  description = "Role assignment IDs by scope and stable role key."
  value = {
    application_insights = { for key, role in azurerm_role_assignment.application_insights : key => role.id }
    workspace            = { for key, role in azurerm_role_assignment.workspace : key => role.id }
  }
}
