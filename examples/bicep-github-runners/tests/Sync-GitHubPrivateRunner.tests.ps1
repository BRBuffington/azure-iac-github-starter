Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$env:SYNC_GH_RUNNER_IMPORT_ONLY = "true"
$scriptPath = if (Test-Path "$PSScriptRoot/scripts/Sync-GitHubPrivateRunner.ps1") {
    "$PSScriptRoot/scripts/Sync-GitHubPrivateRunner.ps1"
} else {
    "$PSScriptRoot/../scripts/Sync-GitHubPrivateRunner.ps1"
}
. $scriptPath

function Assert-Eq {
    param([AllowNull()][object] $Actual, [AllowNull()][object] $Expected, [Parameter(Mandatory)][string] $Message)
    $a = $Actual | ConvertTo-Json -Depth 10 -Compress
    $e = $Expected | ConvertTo-Json -Depth 10 -Compress
    if ($a -cne $e) { throw "$Message. Expected $e, got $a" }
}

function Assert-ThrowsLike {
    param([Parameter(Mandatory)][scriptblock] $Action, [Parameter(Mandatory)][string] $Pattern, [Parameter(Mandatory)][string] $Message)
    $matched = $false
    try { & $Action } catch { $matched = $_.Exception.Message -like $Pattern }
    if (-not $matched) { throw "$Message (did not throw matching '$Pattern')" }
}

# 1. ResolveOrg returns numeric githubBusinessId
$resolveOut = Invoke-RunnerControlPlaneSync -Mode ResolveOrg -Organization "example-org" -ApiInvoker {
    param($M, $P, $B, $A)
    Assert-Eq -Actual "$M $P" -Expected "GET /orgs/example-org" -Message "ResolveOrg endpoint"
    return [pscustomobject]@{ id = 123456789; login = "example-org" }
}
Assert-Eq -Actual $resolveOut.githubBusinessId -Expected "123456789" -Message "ResolveOrg id"

# 2. Dry-run Ensure performs zero mutating calls
$dryCalls = [System.Collections.Generic.List[string]]::new()
$dryRes = Invoke-RunnerControlPlaneSync -Mode Ensure -RunnerMode apnHosted -Organization "example-org" `
    -RunnerGroupName "ghrg-coe-eus-prd" -SelectedRepositories @("ai-infra") `
    -SelectedWorkflows @("example-org/ai-infra/.github/workflows/deploy.yml@refs/heads/main") `
    -NetworkConfigurationName "ghnet-coe-eus-prd" -NetworkSettingsId "azure-ghid-001" `
    -RunnerName "ghr-coe-eus-prd" -Apply:$false -ApiInvoker {
    param($M, $P, $B, $A)
    $dryCalls.Add("$M $P")
    switch -Wildcard ("$M $P") {
        "GET /orgs/example-org/actions/runner-groups?*" { return [pscustomobject]@{ runner_groups = @() } }
        "GET /repos/example-org/ai-infra" { return [pscustomobject]@{ id = 101 } }
        "GET /orgs/example-org/settings/network-configurations?*" { return [pscustomobject]@{ network_configurations = @() } }
        "GET /orgs/example-org/actions/hosted-runners?*" { return [pscustomobject]@{ runners = @() } }
        default { throw "Unexpected dry-run call: $M $P" }
    }
}
Assert-Eq -Actual $dryRes.dryRun -Expected $true -Message "Dry-run flag"
Assert-Eq -Actual $dryRes.plannedActions.Count -Expected 3 -Message "Dry-run planned actions"

# 3. Apply Ensure (apnHosted create path) enforces private runner invariants
$createCalls = [System.Collections.Generic.List[object]]::new()
$createRes = Invoke-RunnerControlPlaneSync -Mode Ensure -RunnerMode apnHosted -Organization "example-org" `
    -RunnerGroupName "ghrg-coe-eus-prd" -SelectedRepositories @("ai-infra") `
    -SelectedWorkflows @("example-org/ai-infra/.github/workflows/deploy.yml@refs/heads/main") `
    -NetworkConfigurationName "ghnet-coe-eus-prd" -NetworkSettingsId "azure-ghid-001" `
    -RunnerName "ghr-coe-eus-prd" -Apply:$true -ApiInvoker {
    param($M, $P, $B, $A)
    $createCalls.Add([pscustomobject]@{ Method = $M; Path = $P; Body = $B })
    switch -Wildcard ("$M $P") {
        "GET /orgs/example-org/actions/runner-groups?*" { return [pscustomobject]@{ runner_groups = @() } }
        "GET /repos/example-org/ai-infra" { return [pscustomobject]@{ id = 101 } }
        "GET /orgs/example-org/settings/network-configurations?*" { return [pscustomobject]@{ network_configurations = @() } }
        "POST /orgs/example-org/settings/network-configurations" { return [pscustomobject]@{ id = "netcfg-99"; name = $B.name } }
        "POST /orgs/example-org/actions/runner-groups" { return [pscustomobject]@{ id = 42; name = $B.name } }
        "GET /orgs/example-org/actions/hosted-runners?*" { return [pscustomobject]@{ runners = @() } }
        "POST /orgs/example-org/actions/hosted-runners" { return [pscustomobject]@{ id = 77; name = $B.name; public_ip_enabled = $false } }
        default { throw "Unexpected create call: $M $P" }
    }
}
Assert-Eq -Actual $createRes.runnerGroupId -Expected ([int64]42) -Message "Created runner group id"
Assert-Eq -Actual $createRes.networkConfigurationId -Expected "netcfg-99" -Message "Created network config id"
Assert-Eq -Actual $createRes.hostedRunnerId -Expected ([int64]77) -Message "Created hosted runner id"
$groupPost = ($createCalls | Where-Object { $_.Method -eq "POST" -and $_.Path -like "*/runner-groups" }).Body
Assert-Eq -Actual $groupPost.allows_public_repositories -Expected $false -Message "No public repos"
Assert-Eq -Actual $groupPost.restricted_to_workflows -Expected $true -Message "Workflow restriction"
$runnerPost = ($createCalls | Where-Object { $_.Method -eq "POST" -and $_.Path -like "*/hosted-runners" }).Body
Assert-Eq -Actual $runnerPost.enable_static_ip -Expected $false -Message "Static public IP disabled"
Assert-Eq -Actual $runnerPost.image.id -Expected "2306" -Message "POST nested image.id"

# 4. Apply Ensure (apnHosted update path) uses flat image_id/image_source on PATCH
$patchCalls = [System.Collections.Generic.List[object]]::new()
$null = Invoke-RunnerControlPlaneSync -Mode Ensure -RunnerMode apnHosted -Organization "example-org" `
    -RunnerGroupName "ghrg-coe-eus-prd" -SelectedRepositories @("ai-infra") `
    -SelectedWorkflows @("example-org/ai-infra/.github/workflows/deploy.yml@0123456789abcdef0123456789abcdef01234567") `
    -NetworkConfigurationName "ghnet-coe-eus-prd" -NetworkSettingsId "azure-ghid-001" `
    -RunnerName "ghr-coe-eus-prd" -Apply:$true -ApiInvoker {
    param($M, $P, $B, $A)
    $patchCalls.Add([pscustomobject]@{ Method = $M; Path = $P; Body = $B })
    switch -Wildcard ("$M $P") {
        "GET /orgs/example-org/actions/runner-groups?*" {
            return [pscustomobject]@{ runner_groups = @([pscustomobject]@{ id = 42; name = "ghrg-coe-eus-prd"; default = $false; inherited = $false; network_configuration_id = "netcfg-99" }) }
        }
        "GET /repos/example-org/ai-infra" { return [pscustomobject]@{ id = 101 } }
        "GET /orgs/example-org/settings/network-configurations?*" {
            return [pscustomobject]@{ network_configurations = @([pscustomobject]@{ id = "netcfg-99"; name = "ghnet-coe-eus-prd"; compute_service = "actions"; network_settings_ids = @("azure-ghid-001") }) }
        }
        "PATCH /orgs/example-org/actions/runner-groups/42" { return [pscustomobject]@{ id = 42 } }
        "PUT /orgs/example-org/actions/runner-groups/42/repositories" { return $null }
        "GET /orgs/example-org/actions/hosted-runners?*" {
            return [pscustomobject]@{ runners = @([pscustomobject]@{ id = 77; name = "ghr-coe-eus-prd"; runner_group_id = 42; public_ip_enabled = $false }) }
        }
        "PATCH /orgs/example-org/actions/hosted-runners/77" { return [pscustomobject]@{ id = 77 } }
        default { throw "Unexpected update call: $M $P" }
    }
}
$runnerPatch = ($patchCalls | Where-Object { $_.Method -eq "PATCH" -and $_.Path -like "*/hosted-runners/77" }).Body
Assert-Eq -Actual $runnerPatch.image_id -Expected "2306" -Message "PATCH flat image_id"
Assert-Eq -Actual $runnerPatch.image_source -Expected "github" -Message "PATCH flat image_source"

# 5. Ownership drift and policy violations fail closed
Assert-ThrowsLike -Message "Reject Default group" -Pattern "*Default*" -Action {
    Invoke-RunnerControlPlaneSync -Mode Ensure -Organization "example-org" -RunnerGroupName "Default" `
        -SelectedRepositories @("r") -SelectedWorkflows @("example-org/r/.github/workflows/w.yml@refs/heads/main") `
        -NetworkConfigurationName "n" -NetworkSettingsId "s" -RunnerName "rn" -ApiInvoker { throw "Unreachable" }
}
Assert-ThrowsLike -Message "Reject unpinned workflow ref" -Pattern "*must belong to 'example-org/'*" -Action {
    Invoke-RunnerControlPlaneSync -Mode Ensure -RunnerMode acaJob -Organization "example-org" -RunnerGroupName "ghrg-aca" `
        -SelectedRepositories @("r") -SelectedWorkflows @("example-org/r/.github/workflows/w.yml@main") -ApiInvoker {
        return [pscustomobject]@{ runner_groups = @() }
    }
}
Assert-ThrowsLike -Message "Reject foreign NetworkSettingsId" -Pattern "*Refusing to adopt network configuration*" -Action {
    Invoke-RunnerControlPlaneSync -Mode Ensure -RunnerMode apnHosted -Organization "example-org" -RunnerGroupName "ghrg-apn" `
        -SelectedRepositories @("r") -SelectedWorkflows @("example-org/r/.github/workflows/w.yml@refs/heads/main") `
        -NetworkConfigurationName "ghnet-apn" -NetworkSettingsId "expected-id" -RunnerName "ghr-apn" -ApiInvoker {
        param($M, $P, $B, $A)
        switch -Wildcard ("$M $P") {
            "GET */runner-groups?*" { return [pscustomobject]@{ runner_groups = @() } }
            "GET /repos/*" { return [pscustomobject]@{ id = 1 } }
            "GET */network-configurations?*" {
                return [pscustomobject]@{ network_configurations = @([pscustomobject]@{ id = "c1"; name = "ghnet-apn"; compute_service = "actions"; network_settings_ids = @("foreign-id") }) }
            }
        }
    }
}

# 6. acaJob mode manages only the restricted runner group
$acaCalls = [System.Collections.Generic.List[string]]::new()
$acaRes = Invoke-RunnerControlPlaneSync -Mode Ensure -RunnerMode acaJob -Organization "example-org" `
    -RunnerGroupName "ghrg-coe-aca-dev" -SelectedRepositories @("ai-infra") `
    -SelectedWorkflows @("example-org/ai-infra/.github/workflows/deploy.yml@refs/heads/main") `
    -Apply:$true -ApiInvoker {
    param($M, $P, $B, $A)
    $acaCalls.Add("$M $P")
    switch -Wildcard ("$M $P") {
        "GET /orgs/example-org/actions/runner-groups?*" { return [pscustomobject]@{ runner_groups = @() } }
        "GET /repos/example-org/ai-infra" { return [pscustomobject]@{ id = 101 } }
        "POST /orgs/example-org/actions/runner-groups" {
            if ($B.ContainsKey("network_configuration_id")) { throw "acaJob must not set network_configuration_id" }
            return [pscustomobject]@{ id = 55; name = $B.name }
        }
        default { throw "Unexpected acaJob call: $M $P" }
    }
}
Assert-Eq -Actual $acaRes.runnerGroupId -Expected ([int64]55) -Message "acaJob runner group id"

# 7. Remove mode tears down hosted runner -> unbind -> network config -> runner group
$removeOrder = [System.Collections.Generic.List[string]]::new()
$null = Invoke-RunnerControlPlaneSync -Mode Remove -RunnerMode apnHosted -Organization "example-org" `
    -RunnerGroupName "ghrg-coe-eus-prd" -NetworkConfigurationName "ghnet-coe-eus-prd" `
    -NetworkSettingsId "azure-ghid-001" -RunnerName "ghr-coe-eus-prd" -Apply:$true -ApiInvoker {
    param($M, $P, $B, $A)
    if ($M -ne "GET") { $removeOrder.Add("$M $P") }
    switch -Wildcard ("$M $P") {
        "GET */runner-groups?*" {
            return [pscustomobject]@{ runner_groups = @([pscustomobject]@{ id = 42; name = "ghrg-coe-eus-prd"; default = $false; inherited = $false; network_configuration_id = "netcfg-99" }) }
        }
        "GET */hosted-runners?*" {
            return [pscustomobject]@{ runners = @([pscustomobject]@{ id = 77; name = "ghr-coe-eus-prd"; runner_group_id = 42 }) }
        }
        "GET */network-configurations?*" {
            return [pscustomobject]@{ network_configurations = @([pscustomobject]@{ id = "netcfg-99"; name = "ghnet-coe-eus-prd"; compute_service = "actions"; network_settings_ids = @("azure-ghid-001") }) }
        }
        default { return $null }
    }
}
Assert-Eq -Actual @($removeOrder) -Expected @(
    "DELETE /orgs/example-org/actions/hosted-runners/77",
    "PATCH /orgs/example-org/actions/runner-groups/42",
    "DELETE /orgs/example-org/settings/network-configurations/netcfg-99",
    "DELETE /orgs/example-org/actions/runner-groups/42"
) -Message "Teardown order"

# 8. Remove refuses deletion when the target group is missing and ownership cannot be verified
Assert-ThrowsLike -Message "Reject hosted runner deletion without group ownership" -Pattern "*runner group 'ghrg-missing' was not found to verify ownership*" -Action {
    Invoke-RunnerControlPlaneSync -Mode Remove -RunnerMode apnHosted -Organization "example-org" `
        -RunnerGroupName "ghrg-missing" -NetworkConfigurationName "ghnet-coe-eus-prd" `
        -NetworkSettingsId "azure-ghid-001" -RunnerName "ghr-orphaned" -Apply:$true -ApiInvoker {
        param($M, $P, $B, $A)
        switch -Wildcard ("$M $P") {
            "GET */runner-groups?*" { return [pscustomobject]@{ runner_groups = @() } }
            "GET */hosted-runners?*" {
                return [pscustomobject]@{ runners = @([pscustomobject]@{ id = 88; name = "ghr-orphaned"; runner_group_id = 42 }) }
            }
            default { throw "Unexpected orphan removal call: $M $P" }
        }
    }
}

Write-Output "All Sync-GitHubPrivateRunner.ps1 unit tests passed."
