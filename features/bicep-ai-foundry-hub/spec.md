# Bicep AI Foundry Hub Stamp (`examples/bicep-ai-foundry-hub`)

## Objective

Provide an idiomatic, client-agnostic Azure Bicep (`v0.49+`) reference implementation for the **Functional Foundry Hub tier** (`agentHub` and `gatewayHub`) that sits between `examples/bicep-ai-shared-services` (Shared Regional Platform) and `examples/bicep-ai-workload-stamp` (Thin Use-Case Slices), emitting a sealed `FoundryHubOutputs` contract.

## Scope & Guardrails

1. **Dual Hub Operating Modes (`agentHub` vs. `gatewayHub`):**
   - `agentHub` (default): Provisions a BYO-VNet Foundry `AIServices` account (`networkInjections.scenario = 'agent'`) on an exclusive `Microsoft.App/environments` subnet alongside shared Hub Foundry IQ (`avm/res/search/search-service:0.13.1`), Agent Cosmos DB (`avm/res/document-db/database-account:0.21.2`), and Agent Blob Storage (`avm/res/storage/storage-account:0.33.3`).
   - `gatewayHub`: Provisions a model-only Foundry `AIServices` account (`networkInjections: null`) with `DataZoneStandard` deployments and zero agent subnet or agent backing stores, enabling horizontal TPM scaling across subscriptions/regions behind Shared APIM.
2. **Zero Local Auth & Split-RG Private Endpoints:**
   - Enforces `publicNetworkAccess: 'Disabled'` and Entra-only data-plane authentication (`disableLocalAuth: true`, `allowSharedKeyAccess: false`, `disableLocalAuthentication: true`) across Foundry, Search, Cosmos DB, and Storage, with `resourceGroupResourceId: resourceGroup().id` on all Private Endpoints.
3. **Sealed Output Contract (`FoundryHubOutputs`):**
   - Exports `foundryHubRefs` (`hubMode`, `foundryAccountResourceId`, `foundryAccountName`, `foundryEndpoint`, `aiSearchResourceId`, `cosmosDbResourceId`, `agentStorageResourceId`, `agentStorageBlobEndpoint`) so thin use-case slices bind deterministically without duplicating Hub stores.
