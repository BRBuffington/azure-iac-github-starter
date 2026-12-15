# Use the explicit project principal and exact component/workspace scopes. The
# general role assignment AVM would introduce an Entra provider dependency
# without adding controls to these direct, fixed-scope assignments.
resource "azurerm_role_assignment" "application_insights" {
  for_each = local.app_insights_roles

  scope                = var.application_insights_resource_id
  role_definition_name = each.value
  principal_id         = var.foundry_project_principal_id
  principal_type       = "ServicePrincipal"

  depends_on = [terraform_data.configuration_guard]
}

resource "azurerm_role_assignment" "workspace" {
  for_each = local.workspace_roles

  scope                = var.log_analytics_workspace_resource_id
  role_definition_name = each.value
  principal_id         = var.foundry_project_principal_id
  principal_type       = "ServicePrincipal"

  depends_on = [terraform_data.configuration_guard]
}
