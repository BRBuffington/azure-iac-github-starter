// types.bicep — Exported User-Defined Types for Functional Foundry Hub Stamp
// Enforces compile-time schema validation (@sealed()) across `agentHub`
// (shared BYO-VNet Agent Service + shared Foundry IQ, Cosmos DB, and Agent Blob
// stores) and `gatewayHub` (model-only Foundry account behind Shared APIM).

@export()
@sealed()
@description('CAF + enterprise root-MG governance tag contract stamped uniformly across every taggable resource.')
type GovernanceTags = {
  @description('Required root-MG policy tag (quoted because of the space).')
  'Department Name': string
  @description('Chargeback cost center code.')
  CostCenter: string
  @description('Canonical hub/repository identifier.')
  ApplicationName: string
  @description('Lifecycle tier.')
  Environment: ('Dev' | 'Uat' | 'Prod')
  @description('Accountable hub owner email (use email, never display name).')
  Owner: string
  @description('Technical maintainer email.')
  Maintainer: string
  @description('Initial provisioning operator or pipeline identity email (immutable after creation).')
  CreatedBy: string
  @description('ISO-8601 creation date YYYY-MM-DD (immutable after first deploy).')
  DateCreated: string
  @description('Data sensitivity classification placeholder; replace only after governance sign-off.')
  DataClassification: string
  @description('Source repository provenance tag.')
  DeployedByRepo: string
}

@export()
@sealed()
@description('Single child subnet definition for `modules/spoke-subnets.bicep`.')
type CarvedSubnetItem = {
  @description('Child subnet name.')
  name: string
  @description('IPv4 CIDR block.')
  prefix: string
  @description('Optional ARM delegation service name (empty string for non-delegated subnets).')
  delegation: string
  @description('Optional Network Security Group resource ID to attach on the subnet (pass existing ID on re-apply to retain attachment).')
  networkSecurityGroupResourceId: string?
  @description('Optional Route Table (UDR) resource ID to attach on the subnet (pass existing ID on re-apply to retain attachment).')
  routeTableResourceId: string?
}

@export()
@sealed()
@description('Single-writer child subnet configuration when the hub stack carves subnets inside an existing central-IT spoke VNet.')
type CarveHubSubnetsSpec = {
  @description('Resource Group hosting the existing spoke VNet.')
  vnetResourceGroupName: string
  @description('Name of the existing central-IT spoke VNet (never created or deleted by hub IaC).')
  vnetName: string
  @description('Optional CIDR for a hub-scoped Private Endpoint subnet (leave empty when reusing a shared snet-pe).')
  privateEndpointSubnetPrefix: string?
  @description('Optional CIDR for the Foundry Agent subnet (delegated to Microsoft.App/environments; /27 minimum, /24 recommended in production; exclusive per Foundry account; avoid 172.30.0.0/16, 172.31.0.0/16, and 192.168.0.0/24).')
  agentSubnetPrefix: string?
  @description('Optional Network Security Group resource ID attached to carved hub subnets.')
  networkSecurityGroupResourceId: string?
  @description('Optional Route Table (UDR) resource ID attached to carved hub subnets.')
  routeTableResourceId: string?
}

@export()
@sealed()
@description('Network & Private Link DNS resource IDs owned by Platform Connectivity (RG #1 / Central Hub).')
type HubNetworkFoundationRefs = {
  @description('Pre-provisioned Private Endpoint subnet resource ID (leave empty when carveSubnetsEscapeHatch.privateEndpointSubnetPrefix is set).')
  privateEndpointSubnetResourceId: string
  @description('Optional pre-provisioned Microsoft.App/environments subnet ID for Foundry Agent injection (required for agentHub when carveSubnetsEscapeHatch.agentSubnetPrefix is omitted).')
  agentDelegatedSubnetResourceId: string?
  @description('Optional Shared Container Apps Environment subnet ID passed to verify the Foundry Agent subnet does not collide with the ACA runtime subnet.')
  acaInfrastructureSubnetResourceId: string?
  @description('Private DNS Zone ID for privatelink.cognitiveservices.azure.com.')
  cognitiveServicesPrivateDnsZoneResourceId: string
  @description('Private DNS Zone ID for privatelink.openai.azure.com.')
  openAiPrivateDnsZoneResourceId: string
  @description('Private DNS Zone ID for privatelink.services.ai.azure.com.')
  aiServicesPrivateDnsZoneResourceId: string
  @description('Optional Private DNS Zone ID for privatelink.blob.core.windows.net (required when hubMode == agentHub).')
  blobPrivateDnsZoneResourceId: string?
  @description('Optional Private DNS Zone ID for privatelink.search.windows.net (required when hubMode == agentHub).')
  searchPrivateDnsZoneResourceId: string?
  @description('Optional Private DNS Zone ID for privatelink.documents.azure.com (required when hubMode == agentHub).')
  cosmosPrivateDnsZoneResourceId: string?
  @description('Single-writer child subnet carving inside an existing spoke VNet (@batchSize(1)).')
  carveSubnetsEscapeHatch: CarveHubSubnetsSpec?
}

@export()
@sealed()
@description('Multi-consumer observability reference from Shared AI Platform (RG #2).')
type SharedObservabilityRefs = {
  @description('Shared environment Log Analytics workspace resource ID.')
  logAnalyticsWorkspaceResourceId: string
}

@export()
@sealed()
@description('Model deployment provisioned directly on the Hub Foundry account (used by gatewayHub or shared baseline models).')
type HubModelDeploymentSpec = {
  @description('Deployment name.')
  name: string

  @description('Model name (e.g. gpt-4.1, gpt-4.1-mini, text-embedding-3-small).')
  modelName: string

  @description('Model version.')
  modelVersion: string

  @description('Model format (default OpenAI).')
  modelFormat: string?

  @description('Deployment SKU — default DataZoneStandard so regulated traffic stays inside US Data Zone boundaries.')
  skuName: ('DataZoneStandard' | 'GlobalStandard' | 'ProvisionedManaged')

  @description('Optional name of an existing Responsible AI content policy on the Foundry account.')
  @minLength(1)
  raiPolicyName: string?

  @description('Quota capacity (TPM in thousands, or PTU units for ProvisionedManaged).')
  capacity: int
}

@export()
@sealed()
@description('Shared BYO-VNet Agent Service backing stores provisioned once per Agent Hub and shared across child use-case projects via per-project containers/indexes.')
type SharedAgentStoresSpec = {
  @description('Foundry IQ / Azure AI Search SKU (`basic` for Dev, `standard` S1+ for Uat/Prod private agentic retrieval; avoid S3 HD).')
  searchSku: ('basic' | 'standard' | 'standard2' | 'standard3')?

  @description('Azure AI Search replica count (1 in Dev/Uat; >=2 recommended for Prod availability SLA).')
  @minValue(1)
  @maxValue(12)
  searchReplicaCount: int?

  @description('Azure AI Search semantic ranker tier (default standard).')
  semanticSearch: ('disabled' | 'free' | 'standard')?

  @description('Optional Cosmos DB account total throughput limit in RU/s (-1 for uncapped; size >= 5000 RU/s per Responses-API project when capped).')
  cosmosTotalThroughputLimit: int?
}

@export()
@sealed()
@description('Output contract consumed by `examples/bicep-ai-workload-stamp` (`FoundryHubRefs`) for thin use-case slices.')
type FoundryHubOutputs = {
  @description('Hub operating mode (`agentHub` with BYO-VNet Agent subnet + shared stores, or `gatewayHub` model-only behind Shared APIM).')
  hubMode: ('agentHub' | 'gatewayHub')

  @description('Hub Foundry AIServices account ARM resource ID.')
  foundryAccountResourceId: string

  @description('Hub Foundry AIServices account name.')
  foundryAccountName: string

  @description('Hub Foundry endpoint URL.')
  foundryEndpoint: string

  @description('Shared Hub AI Search ARM resource ID (empty when hubMode == gatewayHub).')
  aiSearchResourceId: string

  @description('Shared Hub Agent Cosmos DB ARM resource ID (empty when hubMode == gatewayHub).')
  cosmosDbResourceId: string

  @description('Shared Hub Agent Blob Storage ARM resource ID (empty when hubMode == gatewayHub).')
  agentStorageResourceId: string

  @description('Shared Hub Agent Blob primary endpoint URL (empty when hubMode == gatewayHub).')
  agentStorageBlobEndpoint: string
}
