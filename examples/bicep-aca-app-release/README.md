# Container Apps release stamp (Plane 2)

This stamp owns one `Microsoft.App/containerApps` resource and promotes an
immutable image digest from the bound private registry. `resources.bicep` targets
an existing resource group; `main.bicep` is a subscription-scoped wrapper that
references, but does not manage, that group. Use distinct `roleSuffix` values
for release and pilot so the lanes never point at the same app.

## Platform prerequisites

- Plane 1 supplies the Container Apps environment, registry, workload
  user-assigned managed identity, Key Vault and dedicated **server-side**
  Application Insights component. Plane 2 does not create these or grant roles.
- Before promotion, grant the identity ACR pull, **Monitoring Metrics
  Publisher** on the server Application Insights component, and (if using
  `secretBindings`) Key Vault Secrets User. Ensure network reachability and
  allow RBAC to propagate. The release identity needs read access to the
  Application Insights component for ARM's `ConnectionString` lookup.
- Provision that server component with `DisableLocalAuth: true`. The app
  receives its connection string from ARM, plus the Entra authentication
  string and workload identity client ID. Configure the app's OpenTelemetry
  SDK to use the managed identity credential (SDK support varies). Browser
  telemetry stays on a separate client-facing sink. GenAI message capture
  is fixed to `'false'`; plain and secret-backed variables cannot override
  any stamp-owned variable.
- Add Key Vault bindings after the secrets are seeded. Each binding maps an
  `appSecretName` and `envVarName` to a `keyVaultSecretName` via a versionless
  URI; never put a secret value in `envVars`.

## Validate and promote

Use Bicep **v0.49.2**. The DEV parameter files contain offline placeholders;
replace them with your platform bindings and a published image digest in the
reviewed release job. The pilot is DEV-only and demonstrates the opt-in
secondary exporter. `bicep-aca-app-release` enforces `activeRevisionsMode: 'Single'`
so Container Apps automatically deactivates superseded revisions after cutover.
Any future `Multiple`-mode blue-green workflow must explicitly deactivate
superseded 0%-weight revisions after promotion so they do not keep `minReplicas`
running. Setting `targetPort` enables internal HTTP ingress and startup, readiness
and liveness probes (default `/healthz`); omitting it disables ingress and omits
the HTTP probes.

From the repository root:

```bash
python3 .github/scripts/test_bicep_aca_app_release.py
bash .github/scripts/snapshot.sh --check examples/bicep-aca-app-release
```

`bash scripts/deploy-stack.sh --input whatif.json` (or piped JSON) checks an
existing what-if result. Pass `--subscription ID --resource-group RG
--parameters FILE` instead to run a group what-if and check it in one step.
The helper never applies changes. Use reviewed release CI/CD for apply and gate
it on a fresh `FullResourcePayloads` what-if. The guard blocks failed what-if
results, deletes, `Deploy`, `Unsupported`, and changes to any other resource type.
The group what-if path also blocks changes to Container Apps outside the target
resource group. When checking saved JSON directly with `guard_whatif.py`, use
`--owned-rg-id` to enforce the same scope. `--fail-on-drift`
additionally blocks all material app changes for drift-only checks.

Snapshots validate the planned app offline. They cannot resolve the existing
component's connection string or prove runtime image pull, network, RBAC, or
telemetry delivery.
