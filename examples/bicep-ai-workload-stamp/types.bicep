// types.bicep — Exported User-Defined Types
// Enforces compile-time schema and field validation (@sealed()) across all
// `configs/*.bicepparam` environment parameter files.

@export()
@sealed()
@description('CAF + enterprise root-MG governance tag contract stamped uniformly across every taggable resource.')
type GovernanceTags = {
  // [WORKAROUND #4 — ROOT-MG SPACE-KEY TAG POLICY ON ACA MANAGED RGs]
  // Many healthcare/enterprise root Management Groups enforce a Deny policy
  // requiring exact space-delimited keys such as `'Department Name'`. Azure
  // Container Apps copies environment tags onto its platform-managed `ME_*`
  // resource group; omitting this exact key blocks internal load-balancer creation.
  @description('Required root-MG policy tag (quoted because of the space).')
  'Department Name': string

  @description('Chargeback cost center code.')
  CostCenter: string

  @description('Canonical workload/repository identifier.')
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
@description('Child subnet configuration when the workload stack carves delegated subnets inside a central-IT spoke VNet.')
type CarveSubnetsSpec = {
  @description('Resource Group hosting the existing spoke VNet.')
  vnetResourceGroupName: string

  @description('Name of the existing central-IT spoke VNet (never created or deleted by workload IaC).')
  vnetName: string

  @description('CIDR for the Private Endpoint subnet (privateEndpointNetworkPolicies=Disabled).')
  privateEndpointSubnetPrefix: string

  @description('Optional CIDR for a workload-dedicated ACA subnet (delegated to Microsoft.App/environments; /27 minimum with Workload Profiles).')
  acaSubnetPrefix: string?

  @description('Optional CIDR for a Foundry Standard/Hosted Agent subnet (delegated to Microsoft.App/environments; /27 minimum, /24 recommended in production; cannot share the ACA subnet; avoid 172.30.0.0/16, 172.31.0.0/16, and 192.168.0.0/24).')
  agentSubnetPrefix: string?

  @description('Optional CIDR for a PostgreSQL Flexible Server subnet (delegated to Microsoft.DBforPostgreSQL/flexibleServers).')
  postgresSubnetPrefix: string?

  @description('Optional Network Security Group resource ID attached to carved workload subnets.')
  networkSecurityGroupResourceId: string?

  @description('Optional Route Table (UDR) resource ID attached to carved workload subnets.')
  routeTableResourceId: string?
}

@export()
@sealed()
@description('Network & Private Link DNS resource IDs owned by Platform Connectivity (RG #1 / Central Hub).')
type NetworkFoundationRefs = {
  @description('Private Endpoint subnet resource ID in RG #1. Required for PostgreSQL privateEndpoint mode; otherwise may be empty if the PE subnet is carved by the stamp.')
  privateEndpointSubnetResourceId: string

  @description('Private DNS Zone ID for privatelink.horizondb.azure.com (required when horizonDb is set).')
  horizonDbPrivateDnsZoneResourceId: string?

  @description('Optional pre-provisioned Microsoft.App/environments subnet ID when deploying a workload-scoped ACA Environment without subnet carving.')
  acaInfrastructureSubnetResourceId: string?

  @description('Optional pre-provisioned Microsoft.App/environments subnet ID for Foundry Standard/Hosted Agents when central IT withholds subnets/write.')
  agentDelegatedSubnetResourceId: string?

  @description('Pre-provisioned subnet ID for delegated PostgreSQL. Must be omitted in privateEndpoint mode.')
  postgresDelegatedSubnetResourceId: string?

  // [WORKAROUND #3 — SPLIT-HORIZON / HUB vs. SPOKE PRIVATE DNS ZONES]
  // Normal CAF: all `privatelink.*` zones live once in the Connectivity Hub sub
  // and register via Azure Policy DeployIfNotExists (or cross-sub zone IDs).
  // Real-world workaround: when central IT has not linked every zone (e.g.
  // `privatelink.vaultcore.azure.net`) to the hub DNS resolver yet, each zone ID
  // is parameterized independently so hub-hosted zones (blob/postgres/foundry)
  // and temporary spoke-hosted zones can coexist without creating duplicate zones.
  @description('Private DNS Zone ID for privatelink.vaultcore.azure.net.')
  keyVaultPrivateDnsZoneResourceId: string

  @description('Private DNS Zone ID for privatelink.blob.core.windows.net.')
  blobPrivateDnsZoneResourceId: string

  @description('Optional Private DNS Zone ID for privatelink.cognitiveservices.azure.com (required when foundryHub == null).')
  cognitiveServicesPrivateDnsZoneResourceId: string?

  @description('Optional Private DNS Zone ID for privatelink.openai.azure.com (required when foundryHub == null).')
  openAiPrivateDnsZoneResourceId: string?

  @description('Optional Private DNS Zone ID for privatelink.services.ai.azure.com (required when foundryHub == null).')
  aiServicesPrivateDnsZoneResourceId: string?

  @description('PostgreSQL DNS zone ID. Required for delegatedSubnet; for privateEndpoint, use privatelink.postgres.database.azure.com or omit for centrally managed DNS.')
  postgresPrivateDnsZoneResourceId: string?

  @description('Optional Private DNS Zone ID for privatelink.search.windows.net (required when hostedAgents != null).')
  searchPrivateDnsZoneResourceId: string?

  @description('Optional Private DNS Zone ID for privatelink.documents.azure.com (required when hostedAgents != null).')
  cosmosPrivateDnsZoneResourceId: string?

  @description('Workload-managed child subnet carving inside an existing spoke VNet (@batchSize(1)); keeps workload delegations atomic when subnets/write is scoped to the spoke VNet.')
  carveSubnetsEscapeHatch: CarveSubnetsSpec?
}

@export()
@sealed()
@description('Multi-consumer platform services owned by Shared AI Platform (RG #2).')
type SharedPlatformRefs = {
  @description('Shared environment Log Analytics workspace resource ID.')
  logAnalyticsWorkspaceResourceId: string

  @description('Shared Azure Container Registry login server (e.g. crplatformeus2.azurecr.io), pulled via UAMI AcrPull.')
  containerRegistryLoginServer: string

  @description('Optional ARM resource ID of the shared Azure Container Registry in RG #2 (`/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.ContainerRegistry/registries/<name>`). When set, the stamp grants `AcrPull` to the workload identity before deploying Container Apps.')
  containerRegistryResourceId: string?

  @description('Set true only when `AcrPull` on the shared registry is managed externally (e.g., platform Entra group or ABAC) and the workload deployment identity lacks `roleAssignments/write` on RG #2.')
  acrPullManagedExternally: bool?

  @description('Optional Shared Container Apps Environment resource ID in RG #2. When null/empty, the stamp creates a workload ACA Environment.')
  sharedContainerAppsEnvironmentResourceId: string?

  @description('Optional Shared APIM AI Gateway base URL in RG #2 (passed as a plain config env var, never a hardcoded key).')
  sharedAiGatewayUrl: string?
}

@export()
@sealed()
@description('Shared Functional Foundry Hub references (`examples/bicep-ai-foundry-hub`). When supplied, the workload deploys as a thin use-case slice inside the existing Hub rather than creating a dedicated Foundry account, AI Search, or Cosmos DB.')
type FoundryHubRefs = {
  @description('Hub Foundry AIServices account ARM resource ID (`/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.CognitiveServices/accounts/<name>`).')
  foundryAccountResourceId: string

  @description('Hub Foundry endpoint URL.')
  foundryEndpoint: string

  @description('Optional Shared Hub AI Search ARM resource ID (required when `hostedAgents != null` on a shared Agent Hub).')
  aiSearchResourceId: string?

  @description('Optional Shared Hub Agent Cosmos DB ARM resource ID (required when `hostedAgents != null` on a shared Agent Hub).')
  cosmosDbResourceId: string?

  @description('Optional Shared Hub Agent Blob Storage ARM resource ID (required when `hostedAgents != null` on a shared Agent Hub).')
  agentStorageResourceId: string?

  @description('Optional Shared Hub Agent Blob Storage primary endpoint URL.')
  agentStorageBlobEndpoint: string?

  @description('Opt in to Blob ABAC on these exact, pre-provisioned project container names; omit for legacy shared-store compatibility.')
  @minLength(1)
  @maxLength(16)
  allowedBlobContainerNames: string[]?

  @description('Opt in to Cosmos DB native data-plane RBAC scoped to this project database or its named containers.')
  cosmosIsolationScope: CosmosIsolationScope?

  @description('Opt in to sharing project connections beyond the project. Defaults to false; does not change RBAC on shared Hub stores.')
  shareConnectionsToAll: bool?

  @description('Opt in to account-wide Cognitive Services OpenAI User for direct account endpoint access. Defaults to false.')
  grantAccountOpenAiUser: bool?

  @description('Opt in to Cognitive Services Speech User on the Hub account for Speech workloads. Defaults to false.')
  grantSpeechUser: bool?
}

@export()
@sealed()
type CosmosIsolationScope = {
  @description('Cosmos DB database name; must be project-exclusive if containerNames is omitted.')
  databaseName: string

  @description('Exact container names within the database. Omit only for a project-exclusive database.')
  @minLength(1)
  @maxLength(16)
  containerNames: string[]?
}

@export()
@sealed()
@description('Model deployment on the workload Foundry AIServices account.')
type FoundryModelDeploymentSpec = {
  @description('Deployment name.')
  name: string

  @description('Model name (e.g. gpt-4.1, gpt-4.1-mini, text-embedding-3-small).')
  modelName: string

  @description('Model version.')
  modelVersion: string

  @description('Model format (default OpenAI).')
  modelFormat: string?

  @description('Deployment SKU — default DataZoneStandard so regulated/PHI traffic stays inside US Data Zone boundaries.')
  skuName: ('DataZoneStandard' | 'GlobalStandard' | 'ProvisionedManaged')

  @description('Optional name of an existing Responsible AI content policy on the Foundry account.')
  @minLength(1)
  raiPolicyName: string?

  @description('Additional string tags on shared Hub slice deployments. Governance tags take precedence.')
  tags: { *: string }?

  @description('Quota capacity (TPM in thousands).')
  capacity: int
}

@export()
@sealed()
@description('Maps a Key Vault secret name (populated out-of-band) to a Container App secretRef + env var.')
type KeyVaultSecretBinding = {
  @description('Container App internal secret identifier (kebab-case).')
  appSecretName: string

  @description('Key Vault secret name inside the workload Key Vault (secret values are never stored in Git or Bicep parameters).')
  keyVaultSecretName: string

  @description('Environment variable name injected into the container.')
  envVarName: string
}

@export()
@sealed()
@description('Plain non-secret environment variable injected into a Container App.')
type PlainEnvVar = {
  name: string
  value: string
}

@export()
@sealed()
@description('Declarative Container App specification keyed by logical service name.')
type ContainerWorkloadSpec = {
  @description('Short lowercase alphanumeric/hyphen role suffix -> ca-<workload>-<role>-<env>-<region> (e.g. api, mcp, worker).')
  @minLength(1)
  @maxLength(16)
  roleSuffix: string

  @description('Initial bootstrap image used ONLY on first creation; live CI/CD tags are preserved on redeploy.')
  bootstrapImage: string

  @description('CPU cores string (e.g. 0.5, 1.0).')
  cpu: string

  @description('Memory string (e.g. 1Gi, 2Gi).')
  memory: string

  @description('Minimum replicas.')
  @minValue(0)
  @maxValue(30)
  minReplicas: int

  @description('Maximum replicas.')
  @minValue(1)
  @maxValue(30)
  maxReplicas: int

  @description('Target container HTTP port when ingress is enabled; omit/null for background workers.')
  targetPort: int?

  @description('Optional Container Apps workload profile name (e.g. `Consumption` or a Dedicated `D4`/`E4` profile configured on the Shared ACA Environment).')
  workloadProfileName: string?

  @description('Additional non-secret environment variables.')
  envVars: PlainEnvVar[]?

  @description('Key Vault secret bindings resolved via the workload User-Assigned Managed Identity.')
  secretBindings: KeyVaultSecretBinding[]?
}

@export()
@sealed()
@description('Optional workload-owned PostgreSQL 18 Flexible Server (Entra-only auth + Private Link/delegated subnet).')
type PostgresWorkloadSpec = {
  @description('Networking mode. Defaults to delegatedSubnet for existing configurations. Use privateEndpoint only for a new server.')
  networkingMode: ('delegatedSubnet' | 'privateEndpoint')?

  @description('Compute SKU name (e.g. Standard_B2ms for Dev/Uat, Standard_D4ds_v5 for Prod).')
  skuName: string

  @description('Compute tier.')
  tier: ('Burstable' | 'GeneralPurpose' | 'MemoryOptimized')

  @description('Storage size in GiB.')
  storageSizeGB: int

  @description('Availability zone (-1 for no preference, or 1/2/3).')
  availabilityZone: int

  @description('Zone-redundant HA mode (Disabled in Dev/Uat, ZoneRedundant in Prod).')
  highAvailability: ('Disabled' | 'SameZone' | 'ZoneRedundant')

  @description('Entra admin principal object ID (Entra auth enabled, password auth disabled).')
  entraAdminObjectId: string

  @description('Entra admin principal display/UPN name.')
  entraAdminPrincipalName: string

  @description('Entra admin principal type.')
  entraAdminPrincipalType: ('Group' | 'ServicePrincipal' | 'User')
}

@export()
@sealed()
@description('Optional BYO-VNet Foundry Standard / Hosted Agent runtime dependencies (dedicated AI Search, Cosmos DB thread store, AAD project connections, and project capabilityHost).')
type HostedAgentWorkloadSpec = {
  @description('Azure AI Search SKU (basic for Dev, standard or higher for Uat/Prod).')
  searchSku: ('basic' | 'standard' | 'standard2' | 'standard3')?

  @description('Azure AI Search replica count (1 in Dev/Uat; >=2 recommended for Prod availability SLA).')
  @minValue(1)
  @maxValue(12)
  searchReplicaCount: int?

  @description('Azure AI Search semantic ranker tier (default standard).')
  semanticSearch: ('disabled' | 'free' | 'standard')?

  @description('Project capability host name (default caphostproj; account capability host is auto-created by networkInjections.scenario=agent).')
  capabilityHostName: string?

  @description('Dedicated Foundry only: opt in to sharing project connections beyond the project. Defaults to false.')
  shareConnectionsToAll: bool?

  @description('Dedicated Foundry only: opt in to account-wide Cognitive Services OpenAI User. Defaults to false.')
  grantAccountOpenAiUser: bool?

  @description('Dedicated Foundry only: opt in to Cognitive Services Speech User. Defaults to false.')
  grantSpeechUser: bool?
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
