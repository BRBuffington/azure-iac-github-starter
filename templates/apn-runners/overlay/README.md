# GitHub-hosted runners with Azure Private Networking

A minimal template for GitHub-hosted larger runners with Azure Private Networking
and Azure sign-in via OIDC. Create a private repository from it or download the ZIP:

```sh
gh repo create <org>/<repo> --private --template BRBuffington/apn-runners --clone
```

Use **PowerShell 7** to run the [runner bootstrap wizard](stacks/github-runners/README.md).
If you downloaded the ZIP, put the files in a private GitHub repository and clone
it before using guarded apply or dispatching workflows. Windows blocks scripts
from a downloaded ZIP until you unblock them:

```powershell
Get-ChildItem -Recurse -Filter *.ps1 | Unblock-File
```

Bicep CD offers only `stacks/github-runners`.

The included `runner-smoke.yml` uses the `dev` Plan environment. Run the wizard's
GitHub sync with OIDC bootstrap enabled and `targetEnvironment` set to `dev`.
Include both `bicep-cd.yml` and `runner-smoke.yml` in your private repository's
pinned workflow allowlist: the wizard only sets `RUNNER_LABELS_DEV` when Bicep CD
is allowlisted. For `SmokeVerify`, set `smokeRepository` to your new repository
and `smokeWorkflowFile` to `runner-smoke.yml`. The smoke check never falls back
to a public runner. For another tier, change both the environment and
runner-label variable in your copy of the smoke workflow.

## Source and updates

This template is generated from
[azure-iac-github-starter](https://github.com/BRBuffington/azure-iac-github-starter),
which also has additional stack examples and the Bash entrypoint. Maintainers
publish updates here; repositories created from this template do not receive
updates automatically. Review and copy the upstream changes you want.
