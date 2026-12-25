# Promote one Azure Container Apps image from dev to production

This example tests a tiny Python app, builds and pushes it **once** to Azure
Container Registry (ACR), and blocks promotion on HIGH or CRITICAL image
vulnerabilities. The build uses `GITHUB_RUN_NUMBER` as the numeric tag and passes
one `registry/repository:<run_number>@sha256:…` reference to both deployments.
Only a successful dev deployment unlocks `prd`, where an independent reviewer
must approve. Both release workflows are manual in this starter.

Forward promotion compares the numeric tags of the candidate and the revision
serving 100% of ingress traffic before changing anything. Older runs and images
without a comparable tag and digest are refused; equal versions allow retries.
Run numbers restart at 1 if the workflow is renamed or recreated, so plan the
tag scheme before doing either.
Each deployment pins live traffic to the current revision, creates a candidate
with **0% of app-hostname traffic**, and checks `/ready` and `/version` on the
candidate's revision FQDN. It switches to 100%, then checks that the **app**
FQDN serves the expected revision. On a failed cutover check it restores the
previous route and verifies it. Before deactivating either revision, the script
re-reads ingress to verify the intended revision has 100% and the deactivation
target has 0%, then checks that the target becomes inactive. If ingress drifted,
it stops without deactivating the target. ACA retains five inactive revisions.

This is a public-HTTPS, synthetic-data example: 0% traffic does **not** make a
revision URL private. ACR requires Entra authentication, but its endpoint is
public so GitHub-hosted runners can reach it. For private workloads, use a
private registry and internal ACA ingress with trusted, network-connected
ephemeral runners and private DNS; review isolation, availability, scale, and
telemetry requirements before using this in production.

## 1. Configure GitHub Environments

Run these Bash commands as a repository administrator **in your own repository**.
Use a fresh environment configuration; for existing environments, inspect and
remove any additional branch/tag rules before use. `REVIEWER_TEAM_ID` is the
numeric GitHub team ID for independent production reviewers (up to six teams
or users can be configured; one approval is required). To use an individual
reviewer instead, use their numeric user ID and change `type:"Team"` to `type:"User"`.

```bash
REPO='example-owner/example-repo'
REVIEWER_TEAM_ID='<numeric-team-id>'

for env in build dev; do
  printf '%s\n' '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}' |
    gh api --method PUT "repos/$REPO/environments/$env" --input -
done

jq -n --argjson id "$REVIEWER_TEAM_ID" '{
  reviewers: [{type:"Team", id:$id}],
  prevent_self_review: true,
  deployment_branch_policy: {protected_branches:false, custom_branch_policies:true}
}' | gh api --method PUT "repos/$REPO/environments/prd" --input -

for env in build dev prd; do
  gh api --method POST "repos/$REPO/environments/$env/deployment-branch-policies" \
    -f name=main -f type=branch
  gh api "repos/$REPO/environments/$env/deployment-branch-policies"
done
gh api "repos/$REPO/environments/prd" --jq '.protection_rules'
```

Also protect `main`, require review of changes to workflow and app code, and
disable administrator bypass of the `prd` protection rules in **Settings →
Environments → prd**. **Required reviewers on private repositories need GitHub
Enterprise.** Don't use this production flow if you can't enforce approval and
prevent self-review. See [GitHub's deployment protection rules][environments].

## 2. Bootstrap Azure in reviewed infrastructure CI/CD

Use a separate, approved bootstrap identity allowed to create resource groups,
resources, custom roles and role assignments. The Microsoft.App,
Microsoft.ContainerRegistry, Microsoft.ManagedIdentity, Microsoft.OperationalInsights
and Microsoft.Insights providers must be registered. Use Azure CLI with Bicep
v0.49.2 or later. Edit `infra/main.bicepparam` with your location, unique
workload prefix and exact, case-sensitive `owner/repo`; set matching, distinct
app names in `infra/app-{dev,prd}.bicepparam`.

For repositories using [immutable GitHub OIDC subjects][oidc] (including new
GitHub.com repositories), also set `githubSubjectRepository` in
`infra/main.bicepparam` to `owner@OWNER_ID/repo@REPO_ID`. Look up the numeric IDs
with `gh api "repos/$REPO" --jq '{owner_id: .owner.id, repo_id: .id}'`. Omit it
for the legacy `owner/repo` subject. The example expects GitHub's standard
environment-based subject, not a custom subject template.

Run from `examples/bicep-aca-promotion/` in that approved pipeline (not in the
app release workflow). Inspect what-if before the corresponding deployment.

```bash
LOCATION='eastus2'
PREFIX='example-promotion'
az deployment sub what-if --location "$LOCATION" --parameters infra/main.bicepparam
az deployment sub create --name aca-promotion-bootstrap --location "$LOCATION" \
  --parameters infra/main.bicepparam --query properties.outputs
```

`main.bicep` creates the shared ACR and a distinct resource group for each
environment. The build identity can read and push only at this registry. Each
deploy identity can manage revisions and routing only in its own resource
group, with Managed Identity Operator scoped to that app's pull identity.
Neither deploy identity can push, grant roles, or delete an app. Each app
pulls using its own identity with ACR-scoped `AcrPull`; those identities have
no GitHub federation. Give the grants time to propagate before continuing.

### Required GitHub variables

Set these as **environment variables in GitHub Settings** (Actions configuration
variables, not secrets). For example:
`gh variable set AZURE_CD_CLIENT_ID --env prd --repo "$REPO" --body '<prd-client-id>'`.
Keep the IDs out of committed parameter files.

| Environment | Variables |
| --- | --- |
| `build`, `dev`, `prd` | `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`, and a **different** `AZURE_CD_CLIENT_ID` in each environment, from `buildClientId`, `devClientId`, or `prdClientId` respectively |
| `build` | `ACR_NAME` and `ACR_LOGIN_SERVER` from `acrName` and `acrLoginServer`, plus `ACR_RESOURCE_GROUP` (`rg-<prefix>-shared`) |
| `dev`, `prd` | `ACA_RESOURCE_GROUP` (`rg-<prefix>-dev` or `rg-<prefix>-prd`) and `ACA_APP_NAME` matching that tier's Bicep parameters |

Optional repo variable `RUNNER_LABELS` is a JSON array for trusted, ephemeral
Linux runners. The fallback is `ubuntu-latest`. Runners need Bash, Python 3,
Azure CLI with `az containerapp` commands, Docker with Buildx, and `jq`.

### Create the initial app revision

Dispatch **ACA promotion** on `main` with `build_only=true`. Copy the **scanned
image** reference from the successful build summary into `ACA_BOOTSTRAP_IMAGE`
for the approved infrastructure run. Keep both the numeric tag and the digest:

```bash
export ACA_BOOTSTRAP_IMAGE='<acr-login-server>/aca-promotion:<run_number>@sha256:<scanned-digest>'
TIER='dev' # Repeat with prd in a separate approved stage after dev passes.
az deployment group what-if --resource-group "rg-$PREFIX-$TIER" \
  --parameters "infra/app-$TIER.bicepparam"
# In the approved apply stage, after review:
az deployment group create --resource-group "rg-$PREFIX-$TIER" \
  --parameters "infra/app-$TIER.bicepparam"
unset ACA_BOOTSTRAP_IMAGE
```

Set up and smoke-test dev before approving the production bootstrap. Wait for
the initial revision to be ready before dispatching a promotion. On later
infrastructure-only deployments, leave `ACA_BOOTSTRAP_IMAGE` unset and use
incremental mode (the CLI default), **not** complete mode or a deployment
stack that deletes unmanaged resources. This skips the app module and leaves
the live image and traffic alone. Review app configuration changes separately
and do not run competing writers against revision or traffic configuration.

## 3. Release and roll back

1. Dispatch **ACA promotion** from `main` without `build_only`. Review the
   scan, digest and dev result before approving the `prd` job.
2. For a manual rollback, find the serving and retained revision names and
   numeric run-number tags on the `Serving: … Retained for rollback: …` line
   in the latest successful production release summary or log. Verify the
   current route and revision image tags in Azure if the release record is stale
   or unavailable. Dispatch **ACA production rollback** from `main` with:
   - `revision` and `target_version`: the full retained revision name and its numeric tag.
   - `confirm_live` and `live_version`: the full revision name serving 100% of
     ingress traffic and its numeric tag.
   - `lost_features`: what users will lose by reverting (enter `none` if nothing).
   - `reason`: why the rollback is needed.

   The `prd` reviewer opens the run's **Summary** and reviews the exact live and
   target revisions and versions, lost features, and reason before approving
   that run. The request summary shows operator-supplied values; after approval
   the workflow checks them against Azure and stops before any changes if the
   serving revision or either version differs. Submit a new request if needed.
   The workflow then activates the target if inactive, smoke-tests it, switches
   traffic, and verifies that it serves. Keep the retained digests pullable.
   **Rollback does not undo database changes.** Plan backward-compatible
   migrations and recovery separately.
3. If a run is interrupted or automatic recovery fails, inspect the serving
   revision and traffic in Azure before dispatching the reviewed rollback. A
   workflow cannot restore traffic if the runner is lost or Azure rejects the
   restore. A failed pre-switch smoke leaves traffic on the old revision; the
   failed candidate remains available for diagnostics until cleaned up.

Promotion and rollback share a concurrency group, with no cancellation of
the running job. GitHub may replace a pending run, so check the queue after
dispatching. To automate delivery in a client repository, add `push` for
protected `main` to `aca-promotion.yml` after setup, keeping the same dev and
production approval gates; leave rollback manual. Don't use privileged
`pull_request_target` builds of untrusted code.

[environments]: https://docs.github.com/en/actions/reference/workflows-and-actions/deployments-and-environments
[oidc]: https://docs.github.com/en/actions/reference/security/oidc#immutable-subject-claims
