#Requires -Version 7.0

[CmdletBinding()]
param(
    [ValidateSet("ResolveOrg", "Ensure", "Remove")]
    [string] $Mode = "Ensure",

    [ValidateSet("apnHosted", "acaJob")]
    [string] $RunnerMode = "apnHosted",

    [string] $Organization = "",
    [string] $RunnerGroupName = "",
    [string[]] $SelectedRepositories = @(),
    [string[]] $SelectedWorkflows = @(),
    [string] $NetworkConfigurationName = "",
    [string] $NetworkSettingsId = "",
    [string] $RunnerName = "",
    [string] $RunnerImageId = "2306",

    [ValidateSet("github", "partner", "custom")]
    [string] $RunnerImageSource = "github",

    [string] $RunnerSize = "2-core",

    [ValidateRange(1, 500)]
    [int] $MaximumRunners = 10,

    [switch] $Apply,
    [scriptblock] $ApiInvoker
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
$ProgressPreference = "SilentlyContinue"

function Get-PropValue {
    param([AllowNull()][object] $Obj, [Parameter(Mandatory)][string] $Name)
    if ($null -eq $Obj) { return $null }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
}

function Get-RequiredProp {
    param([AllowNull()][object] $Obj, [Parameter(Mandatory)][string] $Name)
    if ($null -eq $Obj) { throw "GitHub API response omitted required property '$Name'." }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop -or $null -eq $prop.Value) {
        throw "GitHub API response omitted required property '$Name'."
    }
    return $prop.Value
}

function Invoke-GitHubRestApi {
    param(
        [Parameter(Mandatory)][ValidateSet("GET", "POST", "PATCH", "PUT", "DELETE")][string] $Method,
        [Parameter(Mandatory)][string] $Path,
        [AllowNull()][object] $Body,
        [bool] $AllowNotFound = $false
    )
    $token = if (-not [string]::IsNullOrWhiteSpace($env:GH_TOKEN)) { $env:GH_TOKEN.Trim() }
    elseif (-not [string]::IsNullOrWhiteSpace($env:GITHUB_TOKEN)) { $env:GITHUB_TOKEN.Trim() }
    else { throw "GH_TOKEN or GITHUB_TOKEN must be set." }

    $req = @{
        Headers = @{
            Accept                 = "application/vnd.github+json"
            Authorization          = "Bearer $token"
            "X-GitHub-Api-Version" = "2026-03-10"
            "User-Agent"           = "azure-iac-github-starter-bicep-runners"
        }
        Method     = $Method
        TimeoutSec = 30
        Uri        = "https://api.github.com$Path"
    }
    if ($null -ne $Body) {
        $req.Body = $Body | ConvertTo-Json -Depth 10 -Compress
        $req.ContentType = "application/json"
    }
    try {
        return Invoke-RestMethod @req
    }
    catch {
        $code = if ($null -ne $_.Exception.Response) { [int]$_.Exception.Response.StatusCode } else { 0 }
        if ($AllowNotFound -and $code -eq 404) { return $null }
        throw
    }
}

function Get-PaginatedList {
    param(
        [Parameter(Mandatory)][scriptblock] $Invoker,
        [Parameter(Mandatory)][string] $BasePath,
        [Parameter(Mandatory)][string] $PropertyName
    )
    $items = @()
    $page = 1
    do {
        $sep = if ($BasePath.Contains("?")) { "&" } else { "?" }
        $resp = & $Invoker "GET" "$BasePath${sep}per_page=100&page=$page" $null $false
        $batch = @(Get-RequiredProp -Obj $resp -Name $PropertyName)
        $items += $batch
        $page++
    } while ($batch.Count -eq 100)
    return $items
}

function Invoke-RunnerControlPlaneSync {
    param(
        [Parameter(Mandatory)][ValidateSet("ResolveOrg", "Ensure", "Remove")][string] $Mode,
        [ValidateSet("apnHosted", "acaJob")][string] $RunnerMode = "apnHosted",
        [Parameter(Mandatory)][string] $Organization,
        [string] $RunnerGroupName = "",
        [string[]] $SelectedRepositories = @(),
        [string[]] $SelectedWorkflows = @(),
        [string] $NetworkConfigurationName = "",
        [string] $NetworkSettingsId = "",
        [string] $RunnerName = "",
        [string] $RunnerImageId = "2306",
        [ValidateSet("github", "partner", "custom")][string] $RunnerImageSource = "github",
        [string] $RunnerSize = "2-core",
        [ValidateRange(1, 500)][int] $MaximumRunners = 10,
        [bool] $Apply = $false,
        [scriptblock] $ApiInvoker
    )

    if ($Organization -notmatch "^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$") {
        throw "Organization '$Organization' is not a valid GitHub organization login."
    }
    if ($null -eq $ApiInvoker) {
        $ApiInvoker = { param($M, $P, $B, $A) Invoke-GitHubRestApi -Method $M -Path $P -Body $B -AllowNotFound $A }
    }
    $orgEsc = [Uri]::EscapeDataString($Organization)

    if ($Mode -eq "ResolveOrg") {
        $orgObj = & $ApiInvoker "GET" "/orgs/$orgEsc" $null $false
        $orgId = [string](Get-RequiredProp -Obj $orgObj -Name "id")
        if ($orgId -notmatch "^[0-9]+$") { throw "Organization id '$orgId' is not numeric." }
        return [pscustomobject]@{
            mode             = "ResolveOrg"
            organization     = $Organization
            githubBusinessId = $orgId
        }
    }

    if ($RunnerGroupName.Length -lt 1 -or $RunnerGroupName.Length -gt 64 -or $RunnerGroupName -notmatch "^[A-Za-z0-9._-]+$") {
        throw "RunnerGroupName must be 1-64 letters, numbers, periods, underscores, or hyphens."
    }
    if ($RunnerGroupName -ieq "Default") {
        throw "Refusing to manage the built-in 'Default' runner group."
    }
    if ($RunnerMode -eq "apnHosted") {
        if ($NetworkConfigurationName.Length -lt 1 -or $NetworkConfigurationName.Length -gt 100 -or $NetworkConfigurationName -notmatch "^[A-Za-z0-9._-]+$") {
            throw "NetworkConfigurationName must be 1-100 letters, numbers, periods, underscores, or hyphens."
        }
        if ([string]::IsNullOrWhiteSpace($NetworkSettingsId)) {
            throw "NetworkSettingsId (the Azure GitHub.Network GitHubId tag) is required for apnHosted."
        }
        $NetworkSettingsId = $NetworkSettingsId.Trim()
        if ($RunnerName.Length -lt 1 -or $RunnerName.Length -gt 64 -or $RunnerName -notmatch "^[A-Za-z0-9._-]+$") {
            throw "RunnerName must be 1-64 letters, numbers, periods, underscores, or hyphens."
        }
    }

    $actions = [System.Collections.Generic.List[string]]::new()
    $groups = @(Get-PaginatedList -Invoker $ApiInvoker -BasePath "/orgs/$orgEsc/actions/runner-groups" -PropertyName "runner_groups")
    $matchedGroups = @($groups | Where-Object { (Get-RequiredProp -Obj $_ -Name "name") -ceq $RunnerGroupName })
    if ($matchedGroups.Count -gt 1) { throw "Multiple runner groups match '$RunnerGroupName'." }
    $group = if ($matchedGroups.Count -eq 1) { $matchedGroups[0] } else { $null }
    if ($null -ne $group -and ((Get-PropValue -Obj $group -Name "default") -eq $true -or (Get-PropValue -Obj $group -Name "inherited") -eq $true)) {
        throw "Refusing to adopt default or enterprise-inherited runner group '$RunnerGroupName'."
    }

    if ($Mode -eq "Ensure") {
        if ($SelectedRepositories.Count -lt 1) { throw "SelectedRepositories must contain at least one repository basename." }
        if ($SelectedWorkflows.Count -lt 1) { throw "SelectedWorkflows must contain at least one pinned workflow reference." }
        $wfRegex = "^$([Regex]::Escape($Organization))/[A-Za-z0-9_.-]+/\.github/workflows/[^@\s]+@(?:refs/(?:heads|tags)/[^\s]+|[0-9a-fA-F]{40})$"
        foreach ($wf in $SelectedWorkflows) {
            if ($wf -notmatch $wfRegex) {
                throw "Workflow '$wf' must belong to '$Organization/' and pin '@refs/heads/...', '@refs/tags/...', or a 40-char commit SHA."
            }
        }
        $sortedWorkflows = @($SelectedWorkflows | Sort-Object -Unique)
        $repoIds = [System.Collections.Generic.List[int64]]::new()
        foreach ($repo in ($SelectedRepositories | Sort-Object -Unique)) {
            if ($repo -notmatch "^[A-Za-z0-9._-]+$") { throw "Repository '$repo' must be a basename without '/'." }
            $repoObj = & $ApiInvoker "GET" "/repos/$orgEsc/$([Uri]::EscapeDataString($repo))" $null $false
            $repoIds.Add([int64](Get-RequiredProp -Obj $repoObj -Name "id"))
        }

        $configId = $null
        if ($RunnerMode -eq "apnHosted") {
            $configs = @(Get-PaginatedList -Invoker $ApiInvoker -BasePath "/orgs/$orgEsc/settings/network-configurations" -PropertyName "network_configurations")
            $matchedConfigs = @($configs | Where-Object { (Get-RequiredProp -Obj $_ -Name "name") -ceq $NetworkConfigurationName })
            if ($matchedConfigs.Count -gt 1) { throw "Multiple network configurations match '$NetworkConfigurationName'." }
            $config = if ($matchedConfigs.Count -eq 1) { $matchedConfigs[0] } else { $null }
            if ($null -eq $config) {
                $actions.Add("POST /orgs/$orgEsc/settings/network-configurations ($NetworkConfigurationName)")
                if ($Apply) {
                    $config = & $ApiInvoker "POST" "/orgs/$orgEsc/settings/network-configurations" @{
                        name                 = $NetworkConfigurationName
                        compute_service      = "actions"
                        network_settings_ids = @($NetworkSettingsId)
                    } $false
                    $configId = [string](Get-RequiredProp -Obj $config -Name "id")
                }
            }
            else {
                $svc = Get-PropValue -Obj $config -Name "compute_service"
                $ids = @(Get-PropValue -Obj $config -Name "network_settings_ids")
                if ($svc -ne "actions" -or $ids.Count -ne 1 -or [string]$ids[0] -ne $NetworkSettingsId) {
                    throw "Refusing to adopt network configuration '$NetworkConfigurationName' due to ownership drift."
                }
                $configId = [string](Get-RequiredProp -Obj $config -Name "id")
            }
        }

        $groupId = $null
        if ($null -eq $group) {
            $actions.Add("POST /orgs/$orgEsc/actions/runner-groups ($RunnerGroupName)")
            if ($Apply) {
                $groupBody = @{
                    name                       = $RunnerGroupName
                    visibility                 = "selected"
                    selected_repository_ids    = @($repoIds)
                    allows_public_repositories = $false
                    restricted_to_workflows    = $true
                    selected_workflows         = @($sortedWorkflows)
                }
                if ($RunnerMode -eq "apnHosted") { $groupBody.network_configuration_id = $configId }
                $group = & $ApiInvoker "POST" "/orgs/$orgEsc/actions/runner-groups" $groupBody $false
                $groupId = [int64](Get-RequiredProp -Obj $group -Name "id")
            }
        }
        else {
            $groupId = [int64](Get-RequiredProp -Obj $group -Name "id")
            $existingNetId = Get-PropValue -Obj $group -Name "network_configuration_id"
            if ($RunnerMode -eq "apnHosted" -and -not [string]::IsNullOrWhiteSpace([string]$existingNetId) -and $null -ne $configId -and [string]$existingNetId -ne $configId) {
                throw "Refusing to adopt runner group '$RunnerGroupName' because it is bound to another network configuration."
            }
            $actions.Add("PATCH /orgs/$orgEsc/actions/runner-groups/$groupId")
            $actions.Add("PUT /orgs/$orgEsc/actions/runner-groups/$groupId/repositories")
            if ($Apply) {
                $patchBody = @{
                    name                       = $RunnerGroupName
                    visibility                 = "selected"
                    allows_public_repositories = $false
                    restricted_to_workflows    = $true
                    selected_workflows         = @($sortedWorkflows)
                }
                if ($RunnerMode -eq "apnHosted") { $patchBody.network_configuration_id = $configId }
                $null = & $ApiInvoker "PATCH" "/orgs/$orgEsc/actions/runner-groups/$groupId" $patchBody $false
                $null = & $ApiInvoker "PUT" "/orgs/$orgEsc/actions/runner-groups/$groupId/repositories" @{ selected_repository_ids = @($repoIds) } $false
            }
        }

        $hostedRunnerId = $null
        if ($RunnerMode -eq "apnHosted") {
            $runners = @(Get-PaginatedList -Invoker $ApiInvoker -BasePath "/orgs/$orgEsc/actions/hosted-runners" -PropertyName "runners")
            $matchedRunners = @($runners | Where-Object { (Get-RequiredProp -Obj $_ -Name "name") -ceq $RunnerName })
            if ($matchedRunners.Count -gt 1) { throw "Multiple hosted runners match '$RunnerName'." }
            $runner = if ($matchedRunners.Count -eq 1) { $matchedRunners[0] } else { $null }
            if ($null -eq $runner) {
                $actions.Add("POST /orgs/$orgEsc/actions/hosted-runners ($RunnerName)")
                if ($Apply) {
                    $created = & $ApiInvoker "POST" "/orgs/$orgEsc/actions/hosted-runners" @{
                        name             = $RunnerName
                        image            = @{ id = $RunnerImageId; source = $RunnerImageSource }
                        size             = $RunnerSize
                        runner_group_id  = $groupId
                        maximum_runners  = $MaximumRunners
                        enable_static_ip = $false
                    } $false
                    if ((Get-PropValue -Obj $created -Name "public_ip_enabled") -eq $true) {
                        throw "Created hosted runner '$RunnerName' unexpectedly enabled public IPs."
                    }
                    $hostedRunnerId = [int64](Get-RequiredProp -Obj $created -Name "id")
                }
            }
            else {
                $hostedRunnerId = [int64](Get-RequiredProp -Obj $runner -Name "id")
                $ownerGroup = Get-PropValue -Obj $runner -Name "runner_group_id"
                if ($null -ne $groupId -and $null -ne $ownerGroup -and [int64]$ownerGroup -ne $groupId) {
                    throw "Refusing to adopt hosted runner '$RunnerName' because it belongs to runner group '$ownerGroup'."
                }
                if ((Get-PropValue -Obj $runner -Name "public_ip_enabled") -eq $true) {
                    throw "Refusing to adopt hosted runner '$RunnerName' because public_ip_enabled is true."
                }
                $actions.Add("PATCH /orgs/$orgEsc/actions/hosted-runners/$hostedRunnerId")
                if ($Apply) {
                    $null = & $ApiInvoker "PATCH" "/orgs/$orgEsc/actions/hosted-runners/$hostedRunnerId" @{
                        name             = $RunnerName
                        runner_group_id  = $groupId
                        size             = $RunnerSize
                        maximum_runners  = $MaximumRunners
                        image_id         = $RunnerImageId
                        image_source     = $RunnerImageSource
                        enable_static_ip = $false
                    } $false
                }
            }
        }

        return [pscustomobject]@{
            mode                   = "Ensure"
            runnerMode             = $RunnerMode
            dryRun                 = (-not $Apply)
            runnerGroupId          = $groupId
            networkConfigurationId = $configId
            hostedRunnerId         = $hostedRunnerId
            plannedActions         = @($actions)
        }
    }

    if ($RunnerMode -eq "apnHosted") {
        $runners = @(Get-PaginatedList -Invoker $ApiInvoker -BasePath "/orgs/$orgEsc/actions/hosted-runners" -PropertyName "runners")
        $matchedRunners = @($runners | Where-Object { (Get-RequiredProp -Obj $_ -Name "name") -ceq $RunnerName })
        if ($matchedRunners.Count -gt 1) { throw "Multiple hosted runners match '$RunnerName'." }
        if ($matchedRunners.Count -eq 1) {
            $runner = $matchedRunners[0]
            $rId = [int64](Get-RequiredProp -Obj $runner -Name "id")
            $ownerGroup = Get-PropValue -Obj $runner -Name "runner_group_id"
            if ($null -eq $group) {
                throw "Refusing to delete hosted runner '$RunnerName' because runner group '$RunnerGroupName' was not found to verify ownership."
            }
            if ($null -ne $group -and $null -ne $ownerGroup -and [int64]$ownerGroup -ne [int64](Get-RequiredProp -Obj $group -Name "id")) {
                throw "Refusing to delete hosted runner '$RunnerName' because it belongs to another runner group."
            }
            $actions.Add("DELETE /orgs/$orgEsc/actions/hosted-runners/$rId")
            if ($Apply) { $null = & $ApiInvoker "DELETE" "/orgs/$orgEsc/actions/hosted-runners/$rId" $null $true }
        }

        $configs = @(Get-PaginatedList -Invoker $ApiInvoker -BasePath "/orgs/$orgEsc/settings/network-configurations" -PropertyName "network_configurations")
        $matchedConfigs = @($configs | Where-Object { (Get-RequiredProp -Obj $_ -Name "name") -ceq $NetworkConfigurationName })
        if ($matchedConfigs.Count -gt 1) { throw "Multiple network configurations match '$NetworkConfigurationName'." }
        if ($matchedConfigs.Count -eq 1) {
            $cfg = $matchedConfigs[0]
            $svc = Get-PropValue -Obj $cfg -Name "compute_service"
            $ids = @(Get-PropValue -Obj $cfg -Name "network_settings_ids")
            if ($svc -ne "actions" -or $ids.Count -ne 1 -or [string]$ids[0] -ne $NetworkSettingsId) {
                throw "Refusing to remove network configuration '$NetworkConfigurationName' due to ownership drift."
            }
            $cfgId = [string](Get-RequiredProp -Obj $cfg -Name "id")
            if ($null -ne $group -and [string](Get-PropValue -Obj $group -Name "network_configuration_id") -eq $cfgId) {
                $gId = [int64](Get-RequiredProp -Obj $group -Name "id")
                $actions.Add("PATCH /orgs/$orgEsc/actions/runner-groups/$gId (unbind network)")
                if ($Apply) {
                    $null = & $ApiInvoker "PATCH" "/orgs/$orgEsc/actions/runner-groups/$gId" @{
                        name                     = $RunnerGroupName
                        network_configuration_id = $null
                    } $false
                }
            }
            $actions.Add("DELETE /orgs/$orgEsc/settings/network-configurations/$cfgId")
            if ($Apply) { $null = & $ApiInvoker "DELETE" "/orgs/$orgEsc/settings/network-configurations/$cfgId" $null $true }
        }
    }

    if ($null -ne $group) {
        $gId = [int64](Get-RequiredProp -Obj $group -Name "id")
        $actions.Add("DELETE /orgs/$orgEsc/actions/runner-groups/$gId")
        if ($Apply) { $null = & $ApiInvoker "DELETE" "/orgs/$orgEsc/actions/runner-groups/$gId" $null $true }
    }

    return [pscustomobject]@{
        mode           = "Remove"
        runnerMode     = $RunnerMode
        dryRun         = (-not $Apply)
        plannedActions = @($actions)
    }
}

if ($env:SYNC_GH_RUNNER_IMPORT_ONLY -ne "true" -and $MyInvocation.InvocationName -ne ".") {
    $result = Invoke-RunnerControlPlaneSync `
        -Mode $Mode `
        -RunnerMode $RunnerMode `
        -Organization $Organization `
        -RunnerGroupName $RunnerGroupName `
        -SelectedRepositories $SelectedRepositories `
        -SelectedWorkflows $SelectedWorkflows `
        -NetworkConfigurationName $NetworkConfigurationName `
        -NetworkSettingsId $NetworkSettingsId `
        -RunnerName $RunnerName `
        -RunnerImageId $RunnerImageId `
        -RunnerImageSource $RunnerImageSource `
        -RunnerSize $RunnerSize `
        -MaximumRunners $MaximumRunners `
        -Apply:$Apply.IsPresent `
        -ApiInvoker $ApiInvoker
    $result | ConvertTo-Json -Depth 10
}
