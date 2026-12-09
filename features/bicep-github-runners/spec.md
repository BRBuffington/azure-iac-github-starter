# Private GitHub Actions runner infrastructure — Phase 1

Provide a client-agnostic Bicep runner stamp with scoped Azure Deployment Stack
entrypoints. `apnHosted` provisions the Azure side of GitHub-hosted larger runner
networking. `acaJob` provisions an internal or reused Container Apps environment
for single-replica ephemeral runner jobs and a pinned-repository GitHub App scaler.

- Validate mutually exclusive mode and subnet inputs; preserve the APN provider tag.
- Treat an existing VNet as read-only; carve an approved child subnet only when requested.
- Bootstrap without loading a GitHub App private key into deployment inputs.
- Validate both resource shapes offline via checked-in Bicep snapshots (guarded stack wrapper and PowerShell GitHub control-plane sync follow in Slice 2).

GitHub org configuration, image production, production rollout, and live
network/role validation are outside this phase.
