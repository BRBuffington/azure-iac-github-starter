# Bicep AI Shared Services Implementation Notes

- The shared internal Container Apps Environment is enabled by default via non-nullable `SharedAcaEnvironmentSpec` (`enabled: true`, `zoneRedundant: (environmentName == 'prd')`). Callers set `enabled: false` only when workload stamps deploy isolated environments.
- The subscription budget start date is derived in the entrypoint with the current UTC month, producing the first day of that month in ISO-8601 form. Configuration files inherit this dynamic default instead of pinning a deployment to a fixed month.
