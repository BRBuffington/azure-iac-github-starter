variable "subscription_id" {
  description = "Subscription ID for the resources created by this root."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("(?i)^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$", var.subscription_id))
    error_message = "subscription_id must be a GUID."
  }
}

variable "tenant_id" {
  description = "Microsoft Entra tenant ID for the deployment identity."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("(?i)^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$", var.tenant_id))
    error_message = "tenant_id must be a GUID."
  }
}

variable "scope" {
  description = "Short workload name used in resource names."
  type        = string
  default     = "aieval"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{0,15}(-[a-z0-9]+)*$", var.scope)) && length(var.scope) <= 16
    error_message = "scope must be at most 16 lowercase letters, digits, or hyphens, starting with a letter and without trailing or consecutive hyphens."
  }
}

variable "region_alias" {
  description = "Short region alias used in resource names."
  type        = string
  default     = "eus2"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,7}$", var.region_alias))
    error_message = "region_alias must be 2–8 lowercase alphanumeric characters starting with a letter."
  }
}

variable "environment" {
  description = "Lifecycle suffix used in resource names and the state key."
  type        = string
  default     = "prd"
  nullable    = false

  validation {
    condition     = contains(["dev", "tst", "si", "qa", "uat", "prd", "dr"], var.environment)
    error_message = "environment must be dev, tst, si, qa, uat, prd, or dr."
  }
}

variable "location" {
  description = "Azure region of the existing private endpoint subnet."
  type        = string
  default     = "eastus2"
  nullable    = false

  validation {
    condition     = can(regex("^[a-z][a-z0-9]+$", var.location))
    error_message = "location must use an Azure region name such as eastus2."
  }
}

variable "resource_group_name" {
  description = "Existing resource group for the Monitor scope, endpoint, and any new DNS zones."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("^[a-zA-Z0-9_().-]{1,90}$", var.resource_group_name)) && !endswith(var.resource_group_name, ".")
    error_message = "resource_group_name must be 1–90 valid resource group characters and cannot end in a period."
  }
}

variable "application_insights_resource_id" {
  description = "ARM resource ID of the Application Insights component connected to the Foundry project."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("(?i)^/subscriptions/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/resourceGroups/[^/\\s]+/providers/Microsoft\\.Insights/components/[^/\\s]+$", var.application_insights_resource_id))
    error_message = "application_insights_resource_id must be a Microsoft.Insights/components ARM resource ID."
  }
}

variable "log_analytics_workspace_resource_id" {
  description = "ARM resource ID of the existing workspace linked to the Application Insights component."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("(?i)^/subscriptions/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/resourceGroups/[^/\\s]+/providers/Microsoft\\.OperationalInsights/workspaces/[^/\\s]+$", var.log_analytics_workspace_resource_id))
    error_message = "log_analytics_workspace_resource_id must be a Microsoft.OperationalInsights/workspaces ARM resource ID."
  }
}

variable "data_collection_endpoint_resource_id" {
  description = "Optional ARM resource ID of an existing Azure Monitor data collection endpoint to add to AMPLS."
  type        = string
  default     = null

  validation {
    condition     = var.data_collection_endpoint_resource_id == null || can(regex("(?i)^/subscriptions/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/resourceGroups/[^/\\s]+/providers/Microsoft\\.Insights/dataCollectionEndpoints/[^/\\s]+$", var.data_collection_endpoint_resource_id))
    error_message = "data_collection_endpoint_resource_id must be null or a Microsoft.Insights/dataCollectionEndpoints ARM resource ID."
  }
}

variable "foundry_project_principal_id" {
  description = "Entra object (principal) ID of the Foundry project managed identity, not its client ID or ARM ID."
  type        = string
  nullable    = false

  validation {
    condition     = can(regex("(?i)^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$", var.foundry_project_principal_id))
    error_message = "foundry_project_principal_id must be an Entra object ID in GUID format."
  }
}

variable "enable_protected_tables_reader" {
  description = "Opt in to privileged reads of protected trace tables for the project identity."
  type        = bool
  default     = false
  nullable    = false
}

variable "workspace_access_mode" {
  description = "Current workspace authorization mode; selects role assignments without changing the workspace."
  type        = string
  default     = "ResourceContext"
  nullable    = false

  validation {
    condition     = contains(["ResourceContext", "RequireWorkspacePermissions", "DataActionsOnly"], var.workspace_access_mode)
    error_message = "workspace_access_mode must be ResourceContext, RequireWorkspacePermissions, or DataActionsOnly."
  }
}

variable "network_remediation_mode" {
  description = "Choose private Azure Monitor connectivity or a narrow HTTPS rule for public query endpoints."
  type        = string
  default     = "ampls_private_link"
  nullable    = false

  validation {
    condition     = contains(["ampls_private_link", "firewall_fqdn_allowlist"], var.network_remediation_mode)
    error_message = "network_remediation_mode must be ampls_private_link or firewall_fqdn_allowlist."
  }
}

variable "ampls_query_access_mode" {
  description = "AMPLS query policy. Open preserves access to out-of-scope resources that allow public queries."
  type        = string
  default     = "Open"
  nullable    = false

  validation {
    condition     = contains(["Open", "PrivateOnly"], var.ampls_query_access_mode)
    error_message = "ampls_query_access_mode must be Open or PrivateOnly."
  }
}

variable "ampls_ingestion_access_mode" {
  description = "AMPLS ingestion policy; independent of public ingestion flags on the monitored resources."
  type        = string
  default     = "Open"
  nullable    = false

  validation {
    condition     = contains(["Open", "PrivateOnly"], var.ampls_ingestion_access_mode)
    error_message = "ampls_ingestion_access_mode must be Open or PrivateOnly."
  }
}

variable "private_endpoint_subnet_id" {
  description = "ARM ID of a non-delegated subnet for the Monitor private endpoint; required in AMPLS mode."
  type        = string
  default     = null

  validation {
    condition     = var.private_endpoint_subnet_id == null || can(regex("(?i)^/subscriptions/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/resourceGroups/[^/\\s]+/providers/Microsoft\\.Network/virtualNetworks/[^/\\s]+/subnets/[^/\\s]+$", var.private_endpoint_subnet_id))
    error_message = "private_endpoint_subnet_id must be null or a Microsoft.Network/virtualNetworks/subnets ARM resource ID."
  }
}

variable "create_monitor_private_dns_zones" {
  description = "Create the standard Monitor zones not supplied in existing_monitor_private_dns_zone_ids."
  type        = bool
  default     = false
  nullable    = false
}

variable "existing_monitor_private_dns_zone_ids" {
  description = "Existing private DNS zone ARM IDs keyed by monitor, oms, ods, agentsvc, or blob."
  type        = map(string)
  default     = {}
  nullable    = false

  validation {
    condition = alltrue([
      for id in values(var.existing_monitor_private_dns_zone_ids) :
      can(regex("(?i)^/subscriptions/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/resourceGroups/[^/\\s]+/providers/Microsoft\\.Network/privateDnsZones/[^/\\s]+$", id))
    ])
    error_message = "All existing_monitor_private_dns_zone_ids values must be Microsoft.Network/privateDnsZones ARM resource IDs."
  }
}

variable "linked_virtual_network_ids" {
  description = "Existing VNet ARM IDs, keyed by short alias, for DNS links this root should own. Omit centrally managed links."
  type        = map(string)
  default     = {}
  nullable    = false

  validation {
    condition = alltrue([
      for alias, id in var.linked_virtual_network_ids :
      can(regex("^[a-z][a-z0-9-]{0,23}$", alias)) &&
      can(regex("(?i)^/subscriptions/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/resourceGroups/[^/\\s]+/providers/Microsoft\\.Network/virtualNetworks/[^/\\s]+$", id))
    ]) && length(distinct([for id in values(var.linked_virtual_network_ids) : try(lower(id), "")])) == length(var.linked_virtual_network_ids)
    error_message = "Provide unique VNet ARM IDs keyed by aliases of at most 24 lowercase letters, digits, or hyphens that start with a letter."
  }
}

variable "firewall_policy_id" {
  description = "Existing Azure Firewall Policy ARM ID; required in FQDN mode and optional with the delegated subnet CIDR in AMPLS mode."
  type        = string
  default     = null

  validation {
    condition     = var.firewall_policy_id == null || can(regex("(?i)^/subscriptions/[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/resourceGroups/[^/\\s]+/providers/Microsoft\\.Network/firewallPolicies/[^/\\s]+$", var.firewall_policy_id))
    error_message = "firewall_policy_id must be null or a Microsoft.Network/firewallPolicies ARM resource ID."
  }
}

variable "foundry_delegated_subnet_cidr" {
  description = "IPv4 CIDR of the existing Foundry delegated subnet used as the firewall rule source."
  type        = string
  default     = null

  validation {
    condition     = var.foundry_delegated_subnet_cidr == null || try(can(cidrnetmask(var.foundry_delegated_subnet_cidr)) && tonumber(split("/", var.foundry_delegated_subnet_cidr)[1]) > 0, false)
    error_message = "foundry_delegated_subnet_cidr must be null or an IPv4 subnet CIDR narrower than /0."
  }
}

variable "firewall_rule_collection_group_priority" {
  description = "Available rule collection group priority on the existing firewall policy."
  type        = number
  default     = 1100
  nullable    = false

  validation {
    condition     = var.firewall_rule_collection_group_priority >= 100 && var.firewall_rule_collection_group_priority <= 65000 && floor(var.firewall_rule_collection_group_priority) == var.firewall_rule_collection_group_priority
    error_message = "firewall_rule_collection_group_priority must be a whole number between 100 and 65000."
  }
}

variable "deployed_by_repo" {
  description = "Source repository for deployment provenance."
  type        = string
  default     = "BRBuffington/azure-iac-github-starter"
  nullable    = false

  validation {
    condition     = can(regex("^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$", var.deployed_by_repo)) && length(var.deployed_by_repo) <= 256
    error_message = "deployed_by_repo must be an owner/repository identifier of at most 256 characters."
  }
}

variable "tags" {
  description = "Additional tags for taggable resources. Reserved provenance tags are managed by this root and CI."
  type        = map(string)
  default     = {}
  nullable    = false

  validation {
    condition = length(var.tags) <= 48 && alltrue([
      for key, value in var.tags :
      length(key) > 0 && length(key) <= 512 && try(length(value) <= 256, false) &&
      !contains(["deployedbyrepo", "lastapplied"], lower(key))
    ])
    error_message = "Supply at most 48 Azure tags, excluding the reserved DeployedByRepo and LastApplied keys."
  }
}
