# Implementation notes

- Bicep treats tracked-resource tags as deployment-start values (`BCP120`).
  The runner entrypoint reads APN `GitHubId` via `@nullIfNotFound()` and passes
  `existingGitHubId` into `modules/apn-network-settings.bicep` in the runner RG.
  `modules/spoke-subnets.bicep` stays single-purpose and targets only the spoke RG;
  when carving an `acaJob` environment subnet without a supplied NSG, `runnerNsg`
  adds `AllowAzureLoadBalancerProbeInBound` (`30000-32767`) ahead of `DenyAllInBound`.
- KEDA uses `githubApiURL` and `noDefaultLabels: 'true'` and takes the GitHub App
  key through `appKey` auth; a missing secret URL defers the job rather than
  creating an unauthenticated event scaler.
- Snapshot validation covers both modes and exercises the subscription wrapper
  in a temporary copy. Runtime fields such as an identity principal ID or the
  APN provider tag are not asserted as live values.
- Slice 2 adds the `what-if`-guarded Deployment Stack runner and PowerShell 7
  GitHub REST control-plane synchronization (`Sync-GitHubPrivateRunner.ps1`).
