# Functional Foundry Hub Implementation Notes

## Deployment Stack safety workflow

The stamp includes a dry-run-first Deployment Stack runner for Resource Group and subscription scopes. It requires explicit scope and deny controls, compiles the selected Bicep entrypoint and parameter file, and pipes ARM what-if JSON into a standard-library-only guard before stack creation. Application of the stack requires `--apply`; destructive unmanaged actions additionally require `--allow-delete`.

The recommended policy is `denyDelete` with `deleteResources` for DEV, and `denyWriteAndDelete` with `detachAll` for UAT and PRD. Excluded principals are limited to five Microsoft Entra security-group object IDs, and excluded actions are forwarded explicitly to Deployment Stack deny settings.

The what-if guard rejects malformed or failed envelopes, parent-VNet lifecycle changes, Resource Group deletes, and parent network property modifications outside child subnet and cosmetic `etag` deltas. Guard output always includes `unsupported_count` for unexpanded ARM entries.

## Exclusive Foundry Agent subnet

For `agentHub`, the network contract optionally accepts the shared runtime infrastructure subnet resource ID. Parameter expansion fails closed when the Foundry Agent subnet equals either the Private Endpoint subnet or the configured Container Apps Environment subnet. The comparison is case-insensitive, while an omitted runtime subnet reference remains optional for deployments that do not provide that cross-stamp value.
