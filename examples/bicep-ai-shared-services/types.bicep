// types.bicep — Exported User-Defined Types for Shared AI Platform Foundation (RG #2)
// Enforces compile-time schema and field validation (@sealed()) across all
// `configs/*.bicepparam` environment parameter files and aligns outputs directly
// with `examples/bicep-ai-workload-stamp` (`SharedPlatformRefs`).

@export()
@sealed()
@description('CAF + enterprise root-MG governance tag contract stamped uniformly across every taggable resource.')
type GovernanceTags = {
  // [WORKAROUND #4 — ROOT-MG SPACE-KEY TAG POLICY ON ACA MANAGED RGs]
  // Enterprise root Management Groups commonly enforce a Deny policy requiring
  // exact space-delimited keys such as `'Department Name'`. Azure Container Apps
  // copies environment tags onto its platform-managed `ME_*` resource group;
  // omitting this exact key blocks internal load-balancer creation.
  @description('Required root-MG policy tag (quoted because of the space).')
  'Department Name': string

  @description('Chargeback cost center code.')
  CostCenter: string

  @description('Canonical platform/repository identifier.')
  ApplicationName: string

  @description('Lifecycle tier.')
  Environment: ('Dev' | 'Uat' | 'Prod')

  @description('Accountable business owner email (use email, never display name).')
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

  @description('Optional Network Security Group resource ID to preserve or attach on the subnet.')
  networkSecurityGroupResourceId: string?

  @description('Optional Route Table (UDR) resource ID to preserve or attach on the subnet.')
  routeTableResourceId: string?
}

@export()
@sealed()
@description('Single-writer child subnet configuration when the shared platform stack carves subnets inside an existing central-IT spoke VNet.')
type CarveSharedSubnetsSpec = {
  @description('Resource Group hosting the existing spoke VNet.')
  vnetResourceGroupName: string

  @description('Name of the existing central-IT spoke VNet (never created or deleted by platform IaC).')
  vnetName: string

  @description('CIDR for the shared Private Endpoint subnet (privateEndpointNetworkPolicies=Disabled).')
  privateEndpointSubnetPrefix: string

  @description('Optional CIDR for a shared ACA Environment subnet (delegated to Microsoft.App/environments) when sharedAcaEnvironment is enabled.')
  acaSubnetPrefix: string?

  @description('Optional CIDR for the dedicated APIM subnet. V2 SKUs require an NSG and a hub firewall route table.')
  apimSubnetPrefix: string?

  @description('Optional Network Security Group resource ID attached to carved platform subnets.')
  networkSecurityGroupResourceId: string?

  @description('Optional Route Table (UDR) resource ID attached to carved platform subnets.')
  routeTableResourceId: string?
}

@export()
@sealed()
@description('Network & Private Link DNS resource IDs owned by Platform Connectivity (RG #1 / Central Hub).')
type SharedNetworkFoundationRefs = {
  @description('Pre-provisioned Private Endpoint subnet resource ID in RG #1 (leave empty when carveSubnetsEscapeHatch is configured).')
  privateEndpointSubnetResourceId: string

  @description('Private DNS Zone ID for privatelink.horizondb.azure.com (required when horizonDb is set).')
  horizonDbPrivateDnsZoneResourceId: string?

  @description('Optional pre-provisioned Microsoft.App/environments subnet ID when deploying an optional shared ACA Environment without subnet carving.')
  acaInfrastructureSubnetResourceId: string?

  @description('Optional dedicated APIM subnet ID: outbound integration for StandardV2 or injection for Internal SKUs.')
  apimSubnetResourceId: string?

  @description('Private DNS zone ID for privatelink.azure-api.net; required for StandardV2 inbound Private Link.')
  apimPrivateDnsZoneResourceId: string?

  // [WORKAROUND #3 — HUB vs. SPOKE PRIVATE DNS ZONE PARAMETERIZATION]
  // Normal CAF: all `privatelink.*` zones live once in the Connectivity Hub
  // subscription. Parameterizing each zone ID independently allows hub-hosted
  // zones and temporary spoke-hosted zones to coexist during phased migrations.
  @description('Private DNS Zone ID for privatelink.azurecr.io.')
  containerRegistryPrivateDnsZoneResourceId: string

  @description('Private DNS Zone ID for privatelink.blob.core.windows.net.')
  blobPrivateDnsZoneResourceId: string

  @description('Optional Private DNS Zone ID for privatelink.dfs.core.windows.net (required when telemetryExport.enableHierarchicalNamespace == true).')
  dfsPrivateDnsZoneResourceId: string?

  @description('Single-writer child subnet carving inside an existing spoke VNet (@batchSize(1)).')
  carveSubnetsEscapeHatch: CarveSharedSubnetsSpec?
}

@export()
@sealed()
@description('Governed Log Analytics -> Storage telemetry sink for downstream analytics readers (such as Azure Databricks Auto Loader).')
type TelemetryExportSinkSpec = {
  @description('Deploy the Microsoft.OperationalInsights/workspaces/dataExports rule once destination policy and source tables are verified.')
  enableExportRule: bool

  @description('Approved Log Analytics tables exported to `am-*` append-blob containers (1..10 tables).')
  @minLength(1)
  @maxLength(10)
  tableNames: string[]

  @description('Enable ADLS Gen2 Hierarchical Namespace. Defaults to false (Standard GPv2 Blob storage documented for Workspace Data Export `am-*` append blobs); set true only after qualifying HNS append-blob export in target subscription.')
  enableHierarchicalNamespace: bool?

  @description('Downstream analytics Managed Identity / service principal object IDs granted Storage Blob Data Reader over Private Link.')
  readerPrincipalIds: string[]?
}

@export()
@sealed()
@description('Optional Dedicated compute profile added alongside the default Consumption profile inside the shared Container Apps Environment (used when a use case requires isolated Dedicated VM nodes under Envelope 4 Performance).')
type DedicatedWorkloadProfileSpec = {
  @description('Unique workload profile name inside the environment (e.g. `dedicated-d4`).')
  name: string
  @description('Dedicated workload profile SKU (e.g. `D4`, `D8`, `E4`, `E8`).')
  workloadProfileType: string
  @description('Minimum node count.')
  @minValue(1)
  @maxValue(50)
  minimumCount: int
  @description('Maximum node count.')
  @minValue(1)
  @maxValue(50)
  maximumCount: int
}

@export()
@sealed()
@description('Shared Container Apps Environment hosting thin use-case slices across functional hubs (avoiding per-use-case delegated subnet and managed-environment sprawl).')
type SharedAcaEnvironmentSpec = {
  @description('Deploy the shared internal Container Apps Environment (defaults to true; set false only when product stamps isolate their own environments).')
  enabled: bool?

  @description('Optional explicit infrastructure resource group name for the internal ACA Environment (defaults to deterministic ME_<env-name> when omitted; must be set at initial environment creation).')
  infrastructureResourceGroupName: string?

  @description('Enable availability-zone redundancy (defaults to true in prd).')
  zoneRedundant: bool?

  @description('Optional Dedicated workload profiles appended after the default Consumption profile.')
  dedicatedProfiles: DedicatedWorkloadProfileSpec[]?
}

@sealed()
type AcrRepositoryBinding = {
  @description('Managed identity or service principal object ID (not its client ID).')
  @minLength(36)
  @maxLength(36)
  principalId: string
  access: 'pull' | 'push'
  @minLength(1)
  repositories: string[]
}

@sealed()
type AcrOidcPublisher = {
  @minLength(1)
  githubOrganization: string
  @minLength(1)
  githubRepository: string
}

@export()
@sealed()
type ContainerRegistryGovernanceSpec = {
  @description('Keep LegacyRegistryPermissions until workload and ACR Task identities are migrated.')
  roleAssignmentMode: ('LegacyRegistryPermissions' | 'AbacRepositoryPermissions')?
  @description('One entry per principal/access pair. List all exact repository names for that grant.')
  repositoryBindings: AcrRepositoryBinding[]?
  @description('One publisher UAMI per ACR repository map key, federated only to the GitHub acr-publish environment.')
  oidcPublishers: { *: AcrOidcPublisher }?
}

@sealed()
type RegulatedMcpApiSpec = {
  @description('Audience of the gateway Entra application in the deployment tenant; requires the Mcp.Invoke app role.')
  @minLength(1)
  callerAudience: string
  @description('HTTPS base URL of the upstream MCP endpoint (no query or fragment).')
  backendApiUrl: string
  @description('Separate HTTPS OAuth token endpoint (no query or fragment).')
  oauthTokenUrl: string
  @description('Versionless Key Vault secret URI for the base64-encoded OAuth Basic client credentials.')
  oauthBasicCredentialSecretUri: string
}

@export()
@sealed()
@description('Optional shared API Management gateway fronting model-only Gateway Hubs (`explicitSharedAiGatewayUrl`) or multi-consumer non-agent REST APIs (Foundry Agent runtimes connect directly to regional Agent Hubs and never traverse APIM).')
type SharedNonAgentApimSpec = {
  @description('Publisher notification email address.')
  publisherEmail: string

  @description('Publisher organization display name.')
  publisherName: string

  @description('StandardV2 (default) combines Private Link ingress and outbound integration. PremiumV2 uses private VNet injection.')
  sku: ('Developer' | 'StandardV2' | 'Premium' | 'PremiumV2')?

  @description('Scale unit capacity (default 1).')
  @minValue(1)
  @maxValue(10)
  skuCapacity: int?

  @description('StandardV2 defaults to None unless bootstrapping Private Link or publishing regulated MCP (External). PremiumV2 defaults to Internal; classic SKUs default to None.')
  virtualNetworkType: ('None' | 'External' | 'Internal')?

  @description('StandardV2 first deployment only: create the gateway and private endpoint without publishing regulated APIs. Set false after endpoint approval.')
  bootstrapPrivateEndpoint: bool?

  @description('Optional name of an existing managed-identity Application Insights logger on this service; applies the same no-content diagnostic settings.')
  applicationInsightsLoggerName: string?

  @description('Optional regulated MCP APIs keyed by a unique lower-case API ID/path. Configure only after private networking and Key Vault access are ready.')
  regulatedMcpApis: { *: RegulatedMcpApiSpec }?
}

@export()
@sealed()
@description('Output contract matching `SharedPlatformRefs` in `examples/bicep-ai-workload-stamp`.')
type SharedPlatformOutputs = {
  @description('Shared environment Log Analytics workspace ARM resource ID.')
  logAnalyticsWorkspaceResourceId: string

  @description('Shared Azure Container Registry login server FQDN.')
  containerRegistryLoginServer: string

  @description('Shared Azure Container Registry ARM resource ID.')
  containerRegistryResourceId: string

  @description('Optional Shared Container Apps Environment ARM resource ID (empty when product stamps isolate their own ACA Environments).')
  sharedContainerAppsEnvironmentResourceId: string

  @description('Optional explicit AI Gateway base URL (always empty unless explicitly supplied; non-agent APIM is never auto-wired as an AI model gateway).')
  sharedAiGatewayUrl: string
}

@export()
@sealed()
@description('Private Link-only Azure HorizonDB cluster and default compute pool with Microsoft Entra authentication.')
type HorizonDbSpec = {
  @description('Entra administrator object GUID in the deployment tenant.')
  @minLength(36)
  @maxLength(36)
  principalObjectId: string
  @minLength(1)
  @maxLength(256)
  principalName: string
  principalType: 'User' | 'Group' | 'ServicePrincipal'
  @description('Defaults to PostgreSQL 17; PostgreSQL 18 is preview.')
  postgreSqlVersion: ('17' | '18')?
  geoRedundancy: ('Disabled' | 'Enabled')?
  @minValue(7)
  @maxValue(35)
  backupRetentionDays: int?
  aiModelManagement: ('Disabled' | 'Enabled')?
  computeProcessor: ('Intel' | 'AMD')?
  @minValue(2)
  @maxValue(192)
  vCores: int?
  highAvailabilityMode: ('Disabled' | 'AnyZone' | 'ZoneRedundant')?
  @minValue(1)
  @maxValue(16)
  nodeCount: int?
  @description('Deploy a pool read-only endpoint even for a single-node pool; always deployed with two or more nodes.')
  enableReadOnlyPrivateEndpoint: bool?
}
