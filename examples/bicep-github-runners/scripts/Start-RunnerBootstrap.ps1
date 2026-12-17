#Requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Interactive', 'All', 'ResolveOrg', 'AzureStack', 'GitHubSync', 'SmokeVerify')]
    [string] $Phase = 'Interactive',
    [string] $ConfigPath = '',
    [switch] $NonInteractive, [switch] $AutoApprove, [switch] $PreviewOnly, [switch] $BootstrapRepositories, [switch] $BootstrapOidc,
    [scriptblock] $DeployStackInvoker,
    [scriptblock] $SyncRunnerInvoker = { param($Options) (& (Join-Path $PSScriptRoot 'Sync-GitHubPrivateRunner.ps1') @Options | Out-String) | ConvertFrom-Json },
    [scriptblock] $CliInvoker, [scriptblock] $PromptReader, [scriptblock] $ConfirmInvoker
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

function Write-StageBanner($Number, $Title) { Write-Host "`nSTAGE $Number/5 — $Title" }
function Read-DefaultPrompt($Name, $Default) {
    $hint = "$Name [$($Default -join ', ')]"
    $reply = if ($PromptReader) { & $PromptReader $hint } else { Read-Host $hint }
    if ([string]::IsNullOrWhiteSpace($reply)) { return ,$Default }
    if ($Default -is [array]) { return ,@(($reply -split ',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    if ($Default -is [bool]) {
        switch ($reply.Trim()) {
            { $_ -in 'true', 'yes', 'y', '1' } { return $true }
            { $_ -in 'false', 'no', 'n', '0' } { return $false }
            default { throw 'Expected y/n or true/false.' }
        }
    }
    return $reply.Trim()
}
function Read-Fields([string[]] $Names) {
    if (-not $NonInteractive) { foreach ($name in $Names) { $cfg[$name] = Read-DefaultPrompt $name $cfg[$name] } }
}
function Confirm-Action($Title, $Message) {
    if ($PreviewOnly) { return $false }
    if ($AutoApprove) { return $true }
    if ($ConfirmInvoker) { return [bool](& $ConfirmInvoker $Title $Message) }
    if ($NonInteractive) { return $false }
    return $Host.UI.PromptForChoice($Title, $Message, @('&Yes', '&No'), 1) -eq 0
}
function Invoke-BootstrapCli {
    param([string] $Tool, [string[]] $Arguments, [string] $Body, [switch] $AllowFailure)
    if ($CliInvoker) { $result = & $CliInvoker $Tool $Arguments $Body }
    elseif ($Tool -eq 'az' -and $Body) {
        $file = [IO.Path]::GetTempFileName()
        try { Set-Content -LiteralPath $file -Value $Body; return Invoke-BootstrapCli az ($Arguments + @('--parameters', $file)) }
        finally { Remove-Item -LiteralPath $file }
    }
    else {
        if (-not (Get-Command $Tool -ErrorAction SilentlyContinue)) { throw "$Tool is required for this phase." }
        $PSNativeCommandUseErrorActionPreference = $false
        $ErrorActionPreference = 'Continue'
        $output = if ($Arguments[0] -eq 'login' -or ($Arguments[0] -eq 'auth' -and $Arguments[1] -eq 'refresh')) { & $Tool @Arguments | Out-Host }
        elseif ($Body) { $Body | & $Tool @Arguments 2>&1 }
        else { & $Tool @Arguments 2>&1 }
        $result = @{ ExitCode = $LASTEXITCODE; Output = ($output -join "`n").Trim() }
    }
    if ($result.ExitCode -ne 0 -and -not $AllowFailure) {
        throw "$Tool $($Arguments[0]) failed (exit $($result.ExitCode)). Check CLI access and permissions."
    }
    return $result
}
function Invoke-SyncRunner($Options) {
    $raw = & $SyncRunnerInvoker $Options; if ($raw -is [string] -or $raw -is [object[]]) { return ($raw -join "`n") | ConvertFrom-Json }; return $raw
}
function Save-Inputs {
    $cfg | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $ConfigPath -Encoding utf8
}
function Assert-Required([string[]] $Names) {
    foreach ($name in $Names) {
        if ($null -eq $cfg[$name] -or ($cfg[$name] -is [array] -and -not $cfg[$name].Length) -or
            ($cfg[$name] -is [string] -and -not $cfg[$name].Trim())) {
            throw "$name is required for $Phase."
        }
    }
}
function Assert-Inputs {
    $patterns = @{
        organization = '^(?!.*--)[a-z0-9](?:[a-z0-9-]{0,37}[a-z0-9])?$'
        subscriptionId = "^$guidPattern$"; existingApplyClientId = "^$guidPattern$"; targetEnvironment = '^(dev|uat|prd)$'
        githubBusinessId = '^[0-9]+$'; scope = '^(sub|rg)$'; runnerMode = '^apnHosted$'
        stackName = '^[a-z0-9][a-z0-9_.-]{0,63}$'; location = '^[a-z][a-z0-9]{0,63}$'
        resourceGroupName = '^[a-z0-9_][a-z0-9_.()-]{0,89}(?<!\.)$'; existingSubnetResourceId = $subnetPattern
        smokeAcrName = '^[a-z0-9]{5,50}$'; smokeWorkflowFile = '^[a-z0-9_.-]+\.ya?ml$'
        gitHubId = '^[a-z0-9_-]+$'; runnerSize = '^[a-z0-9][a-z0-9_-]*$'
        runnerGroupName = '^(?!Default$)[a-z0-9_.-]{1,64}$'; runnerName = '^[a-z0-9_.-]{1,64}$'
        networkConfigurationName = '^[a-z0-9_.-]{1,100}$'
    }
    foreach ($name in 'existingVNetResourceGroupName', 'hubFirewallResourceGroup', 'privateDnsResourceGroup') { $patterns[$name] = $patterns.resourceGroupName }
    foreach ($name in 'existingVNetName', 'existingSubnetName', 'hubFirewallPolicyName', 'privateDnsZoneName') { $patterns[$name] = '^[a-z0-9_][a-z0-9_.-]*$' }
    foreach ($name in @('tenantId', 'oidcApplyClientId', 'hubSubscriptionId') + $oidcIdentityFields) { $patterns[$name] = "^$guidPattern$" }
    foreach ($name in $governanceFields + 'createdBy') { $patterns[$name] = $governancePattern }
    $patterns.networkModeSelected = '^(existing|carve|vnet)$'; $patterns.dateCreated = '\A\d{4}-\d{2}-\d{2}\z'
    if ($azure) { Assert-Required departmentName, costCenter, applicationName, dataClassification }
    foreach ($name in $patterns.Keys) {
        if ($cfg[$name] -and $cfg[$name] -notmatch $patterns[$name]) { throw "Invalid $name." }
    }
    foreach ($name in 'approvedSupernet', 'carveRunnerSubnetPrefix', 'createVNetAddressPrefix', 'createRunnerSubnetPrefix', 'firewallNextHopIpAddress', 'dnsServers') {
        foreach ($value in @($cfg[$name])) {
            if (-not $value -and $name -ne 'dnsServers') { continue }
            $suffix = if ($name -in 'firewallNextHopIpAddress', 'dnsServers') { '' } else { '/(?:[0-9]|[12][0-9]|3[0-2])' }
            if ($value -notmatch "^(?:(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])\.){3}(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])$suffix$") {
                throw "Invalid IPv4 address or prefix in $name."
            }
        }
    }
    foreach ($repo in @($cfg.selectedRepositories) + @($cfg.smokeRepository | Where-Object { $_ })) {
        if ($repo -notmatch '^(?!\.{1,2}$)[a-z0-9_.-]{1,100}$') { throw 'Expected a GitHub repository basename.' }
    }
    foreach ($approver in $cfg.applyApprovers) {
        if ($approver -notmatch '^(?!.*--)[a-z0-9](?:[a-z0-9_-]{0,62}[a-z0-9])?$') { throw 'Invalid GitHub username in applyApprovers.' }
    }
    if ($sync) {
        foreach ($workflow in $cfg.selectedWorkflows) {
            if ($workflow -notmatch "^$([regex]::Escape($cfg.organization))/[a-z0-9_.-]+/\.github/workflows/[a-z0-9_.-]+\.ya?ml@(?:refs/(?:heads|tags)/[^\s]+|[0-9a-f]{40})$") {
                throw 'selectedWorkflows must belong to organization and pin a Git ref or commit.'
            }
        }
    }
    [int] $maximum = 0
    if (-not [int]::TryParse([string]$cfg.maximumRunners, [ref]$maximum) -or $maximum -notin (1..500)) { throw 'maximumRunners must be 1–500.' }
    $cfg.maximumRunners = $maximum
}

function Get-BootstrapTarget {
    $keys = @('subscriptionId', 'resourceGroupName', 'stackName', 'location', 'scope', 'githubBusinessId', 'targetEnvironment') + $governanceFields
    $target = $cfg[$keys] + $cfg.organization + @($cfg.selectedRepositories | Select-Object -First 1) +
        @($cfg.firewallNextHopIpAddress, @($cfg.dnsServers))
    if ($cfg.bootstrapOidc) { $target += @($cfg.existingApplyClientId) + @($cfg.selectedRepositories | Sort-Object) }
    ConvertTo-Json -InputObject $target -Compress
}
function Get-NetworkTarget([string] $Mode = $cfg.networkModeSelected, [switch] $Legacy) {
    $keys = if ($Legacy) { 'subscriptionId', 'resourceGroupName', 'location', 'scope' } else { 'subscriptionId', 'resourceGroupName', 'stackName', 'location', 'scope' }
    if ($Legacy -or $Mode -ne 'vnet') { $keys += 'existingSubnetResourceId', 'existingVNetResourceGroupName', 'existingVNetName', 'existingSubnetName' }
    if ($Legacy -or $Mode -notin 'vnet', 'existing') { $keys += 'carveRunnerSubnetPrefix' }
    if ($Legacy -or $Mode -notin 'carve', 'existing') { $keys += 'createVNetAddressPrefix', 'createRunnerSubnetPrefix' }
    Get-ShortHash ($cfg[$keys] -join '|') 32
}
function Clear-AzureHandoff {
    foreach ($name in @('gitHubId', 'effectiveParametersFile') + $oidcIdentityFields) { $cfg[$name] = '' }
}
function Write-ApplyIdentityChangeWarning([string] $CurrentApplyId) {
    if ($priorUsedApplyId -and $CurrentApplyId -and $priorUsedApplyId -cne $CurrentApplyId) {
        Write-Warning "Apply OIDC identity changed from '$priorUsedApplyId'; revoke federated credentials on the previous Apply identity manually."
    }
}
function Get-ShortHash([string] $Text, [int] $Length) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text))) -replace '-').Substring(0, $Length).ToLowerInvariant() } finally { $sha.Dispose() }
}
function Get-WorkflowOidcBlock {
    $repos = ($cfg.selectedRepositories | Sort-Object | ForEach-Object { "'$_'" }) -join ', '
    $create = (-not $cfg.existingApplyClientId).ToString().ToLowerInvariant()
    "param workflowOidc = { githubOrganization: '$($cfg.organization)', repositories: [$repos], targetEnvironment: '$planEnv', createApplyManagedIdentity: $create }"
}
function Format-BicepString([string] $Value) {
    "'" + $Value.Replace('\', '\\').Replace("'", "\'").Replace('${', '\${') + "'"
}
function Get-BootstrapStem { "bootstrap-$($cfg.stackName)-$(Get-ShortHash "$(Get-BootstrapTarget)|$ConfigPath" 8)" }
function Test-PinnedParameters {
    $file = $cfg.effectiveParametersFile; $base = $file -replace '\.sub\.bicepparam$', '.bicepparam'
    if (-not $file -or ($file -ne $base) -ne ($cfg.scope -eq 'sub') -or -not (Test-Path -LiteralPath $base -PathType Leaf)) { return $false }
    if ($file -ne $base -and (-not (Test-Path -LiteralPath $file -PathType Leaf) -or
        (Get-Content -LiteralPath $file -Raw) -cnotmatch "(?s)^using '\.\./main\.bicep'\r?\nextends '\./$([regex]::Escape((Split-Path -Leaf $base)))'\r?\n(?!.*\bparam\s+workflowOidc\b)")) { return $false }
    if ($file -ne $base -and -not $rgParts) {
        $override = Get-Content -LiteralPath $file | Where-Object { $_ -match '^\s*param\s+resourceGroupName\b' }
        if (($override -join "`n") -cne "param resourceGroupName = $(Format-BicepString $cfg.resourceGroupName)") { return $false }
    }
    $text = Get-Content -LiteralPath $base
    if ($cfg.bootstrapOidc) { return (Get-WorkflowOidcBlock) -cin $text }; return -not ($text -cmatch '\bparam\s+workflowOidc\b')
}
function New-BootstrapParameters($Variant, [string[]] $NetworkParameters) {
    $stem = "$(Get-BootstrapStem)-$Variant"
    $envTag = @{ dev = 'Dev'; uat = 'Uat'; prd = 'Prod' }[$envName]
    $tags = [ordered]@{
        "'Department Name'" = $cfg.departmentName; CostCenter = $cfg.costCenter; ApplicationName = $cfg.applicationName
        Environment = $envTag; Owner = $effectiveOwner; Maintainer = $effectiveOwner; CreatedBy = $effectiveCreatedBy
        DateCreated = $effectiveDateCreated; DataClassification = $cfg.dataClassification; DeployedByRepo = $deployedByRepo
    }
    $tagLines = foreach ($tag in $tags.GetEnumerator()) { "  $($tag.Key): $(Format-BicepString $tag.Value)" }
    $common = @(
        "using '../resources.bicep'", "extends './common.bicepparam'", '',
        "param location = '$($cfg.location)'", "param environmentName = '$envName'",
        "param dateModified = $(Format-BicepString $todayUtc)", "param modifiedBy = $(Format-BicepString $modifiedBy)",
        "param governanceTags = {`n$($tagLines -join "`n")`n}",
        "param runnerMode = 'apnHosted'", "param apnHosted = { githubBusinessId: '$($cfg.githubBusinessId)' }"
    )
    if ($rgParts) {
        $common += "param orgPrefix = '$($rgParts.org)'", "param workloadName = '$($rgParts.workload)'",
            "param locationShortOverride = '$($rgParts.region)'"
    }
    if ($cfg.bootstrapOidc) { $common += Get-WorkflowOidcBlock }
    [IO.File]::WriteAllText((Join-Path $configDirectory "$stem.bicepparam"), (($common + $NetworkParameters) -join "`n") + "`n")
    $sub = "using '../main.bicep'", "extends './$stem.bicepparam'"
    if (-not $rgParts) { $sub += "param resourceGroupName = $(Format-BicepString $cfg.resourceGroupName)" }
    [IO.File]::WriteAllText((Join-Path $configDirectory "$stem.sub.bicepparam"), ($sub -join "`n") + "`n")
    $suffix = if ($cfg.scope -eq 'sub') { '.sub' } else { '' }
    return Join-Path $configDirectory "$stem$suffix.bicepparam"
}
function Get-RepoObject($Path, [switch] $Paginate) {
    $argsList = @('api', '--hostname', 'github.com', $Path)
    if ($Paginate) { $argsList += '--paginate', '--slurp' }
    $response = Invoke-BootstrapCli gh $argsList -AllowFailure
    if ($response.ExitCode -eq 0) { return ConvertFrom-Json -InputObject $response.Output -AsHashtable -NoEnumerate }
    if ($response.Output -match '\(HTTP 404\)') { return $null }
    throw "GitHub could not read '$Path'. Check repository permissions."
}
function Invoke-RepositoryBootstrap {
    $operations = foreach ($repo in ($cfg.selectedRepositories | Sort-Object -Unique)) {
        $path = "repos/$($cfg.organization)/$repo"
        $current = Get-RepoObject $path
        if ($null -eq $current) {
            @{ Method = 'POST'; Path = "orgs/$($cfg.organization)/repos"; Body = @{ name = $repo; private = $true; auto_init = $true } }
        } elseif ($current['visibility'] -ne 'private') { throw "Refusing to bootstrap non-private repository '$repo'." }
        if ($null -eq $current -or $current['delete_branch_on_merge'] -ne $true) {
            @{ Method = 'PATCH'; Path = $path; Body = @{ delete_branch_on_merge = $true } }
        }
        foreach ($environment in $planEnv, $applyEnv) {
            if ($environment -eq $applyEnv -and ($azure -or $sync) -and $cfg.bootstrapOidc) { continue }
            $endpoint = "$path/environments/$environment"
            if ($null -eq $current -or $null -eq (Get-RepoObject $endpoint)) {
                @{ Method = 'PUT'; Path = $endpoint; Body = $(if ($environment -eq $applyEnv) { $applyEnvBody } else { @{} }) }
            }
        }
        $rulesets = if ($null -ne $current) {
            foreach ($page in (Get-RepoObject "$path/rulesets?includes_parents=false&per_page=100" -Paginate)) { $page }
        }
        $existingRuleset = @($rulesets | Where-Object { $_.name -eq 'protect-default-branch' })
        if ($existingRuleset.Count -eq 0) {
            @{ Method = 'POST'; Path = "$path/rulesets"; Body = @{
                name = 'protect-default-branch'; target = 'branch'; enforcement = 'active'
                conditions = @{ ref_name = @{ include = @('~DEFAULT_BRANCH'); exclude = @() } }
                rules = @(@{ type = 'deletion' }, @{ type = 'non_fast_forward' })
            } }
        } elseif (@($existingRuleset | Where-Object { $_.enforcement -ne 'active' }).Count) {
            throw "Existing ruleset 'protect-default-branch' on '$repo' is not active."
        }
    }
    foreach ($op in $operations) { Write-Host "  $($op.Method) $($op.Path) $($op.Body | ConvertTo-Json -Depth 8 -Compress)" }
    if (-not $operations -or -not (Confirm-Action 'Confirm repository guardrails' 'Apply the repository changes listed above?')) {
        $script:pendingRepositories = $operations -and @($operations | Where-Object { $_.Method -eq 'POST' -and $_.Path -like 'orgs/*/repos' }).Count -gt 0
        return $false
    }
    foreach ($op in $operations) {
        $null = Invoke-BootstrapCli gh @('api', '--hostname', 'github.com', '-X', $op.Method, $op.Path, '--input', '-') ($op.Body | ConvertTo-Json -Depth 8 -Compress)
    }
    return $true
}
function Test-DeploymentBranchPolicy($PolicyPath, [string] $Branch) {
    $policies = foreach ($page in (Get-RepoObject $PolicyPath -Paginate)) { $page['branch_policies'] }
    return [bool]($policies | Where-Object { $_ -and $_['name'] -ceq $Branch -and $_['type'] -eq 'branch' })
}
function Set-OidcEnvironments($Environments) {
    foreach ($environment in $Environments) {
        $endpoint = $environment.Path
        $body = if ($endpoint.EndsWith("/$applyEnv")) { $applyEnvBody } else { @{} }
        $null = Invoke-BootstrapCli gh @('api', '--hostname', 'github.com', '-X', 'PUT', $endpoint, '--input', '-') ($body | ConvertTo-Json -Depth 4 -Compress)
        if ($body['deployment_branch_policy']) {
            $policyPath = "$endpoint/deployment-branch-policies"
            $releaseBranch = $environment.ReleaseBranch
            if (-not (Test-DeploymentBranchPolicy $policyPath $releaseBranch)) {
                $branchPolicy = @{ name = $releaseBranch; type = 'branch' } | ConvertTo-Json -Compress
                $null = Invoke-BootstrapCli gh @('api', '--hostname', 'github.com', '-X', 'POST', $policyPath, '--input', '-') $branchPolicy
            }
        }
    }
}
function Invoke-OidcVariableBootstrap {
    if (-not ($cfg.planManagedIdentityClientId -and $cfg.applyManagedIdentityClientId -and $cfg.tenantId -and $cfg.subscriptionId)) { Write-Warning 'OIDC sync requires tenant, subscription, and both client IDs.'; return $false }
    if ($cfg.planManagedIdentityClientId -eq $cfg.applyManagedIdentityClientId) { throw 'Plan and Apply managed identity client IDs must be distinct.' }
    $vars = @{ AZURE_TENANT_ID = $cfg.tenantId; AZURE_SUBSCRIPTION_ID = $cfg.subscriptionId }
    if ($cfg.approvedSupernet) { $vars.BICEP_APPROVED_SUPERNET = $cfg.approvedSupernet }
    $appId = $cfg.existingApplyClientId; $appArgs = @('ad', 'app', 'federated-credential')
    $credentials = if ($appId) { Get-ApplyCredentials } else { ,@() }
    $environments = Test-OidcRepositories
    $trusted = $credentials | Where-Object { $_['issuer'] -ceq $githubIssuer -and $tokenAudience -cin $_['audiences'] } | ForEach-Object { $_['subject'] }
    $subjectFor = { "repo:$($cfg.organization)/${_}:environment:$applyEnv" }
    $desiredSubjects = @($cfg.selectedRepositories | ForEach-Object $subjectFor)
    $new = @($desiredSubjects | Where-Object { $appId -and $_ -cnotin $trusted })
    $removedSubjects = @(if ($appId -and $priorApplyAppId -ceq $appId) {
        $priorApplySubjects | Where-Object { $_ -and $_ -cnotin $desiredSubjects }
    })
    $stale = @($credentials | Where-Object {
        $_['issuer'] -ceq $githubIssuer -and $_['subject'] -cin $removedSubjects -and $_['name'] -ceq "gh-$(Get-ShortHash $_['subject'] 24)"
    })
    if ($appId -and ($credentials.Count - $stale.Count + $new.Count) -gt 20) { throw 'New Entra App credentials would exceed 20.' }
    if (-not (Confirm-Action 'Confirm OIDC' "Sync OIDC for $($cfg.selectedRepositories -join ', '); add $($new.Count), remove $($stale.Count) App credentials?")) { return $false }
    Write-ApplyIdentityChangeWarning $cfg.applyManagedIdentityClientId
    Set-OidcEnvironments $environments
    foreach ($cred in $stale) { $null = Invoke-BootstrapCli az ($appArgs + @('delete', '--id', $appId, '--federated-credential-id', [string]($cred['id'] ?? $cred['name']))) }
    foreach ($subject in $new) {
        $body = @{ name = "gh-$(Get-ShortHash $subject 24)"; issuer = $githubIssuer; subject = $subject; audiences = @($tokenAudience) } | ConvertTo-Json -Compress
        $null = Invoke-BootstrapCli az ($appArgs + @('create', '--id', $appId, '-o', 'none')) $body
    }
    foreach ($repo in $cfg.selectedRepositories) {
        $slug = "$($cfg.organization)/$repo"; $target = @('--repo', "github.com/$slug")
        # Match the GitHub target tier, which can differ from the Azure resource group's tier.
        $tierRunnerVar = "RUNNER_LABELS_$($planEnv.ToUpperInvariant())"
        if ($cfg.runnerName -and @($cfg.selectedWorkflows | Where-Object { $_ -like "$slug/.github/workflows/bicep-cd.yml@*" }).Count) {
            $null = Invoke-BootstrapCli gh (@('variable', 'set', $tierRunnerVar) + $target) (ConvertTo-Json -InputObject @($cfg.runnerName) -Compress)
        } elseif ($null -ne (Get-RepoObject "repos/$slug/actions/variables/$tierRunnerVar")) {
            $null = Invoke-BootstrapCli gh (@('variable', 'delete', $tierRunnerVar) + $target)
        }
        $releaseVar = Get-RepoObject "repos/$slug/actions/variables/RELEASE_BRANCH"
        if ($null -eq $releaseVar) {
            $current = Get-RepoObject "repos/$slug"
            $defaultBranch = [string](($current ?? @{})['default_branch'] ?? 'main')
            if ($defaultBranch -cne 'main') { $null = Invoke-BootstrapCli gh (@('variable', 'set', 'RELEASE_BRANCH', '--body', $defaultBranch) + $target) }
        }
        foreach ($environment in $planEnv, $applyEnv) {
            $envTarget = $target + @('--env', $environment)
            if (-not $cfg.approvedSupernet -and $null -ne (Get-RepoObject "repos/$slug/environments/$environment/variables/BICEP_APPROVED_SUPERNET")) {
                $null = Invoke-BootstrapCli gh (@('variable', 'delete', 'BICEP_APPROVED_SUPERNET') + $envTarget)
            }
            foreach ($name in $vars.Keys) { $null = Invoke-BootstrapCli gh (@('variable', 'set', $name, '--body', $vars[$name]) + $envTarget) }
            $name, $id = if ($environment -eq $planEnv) { 'AZURE_CI_CLIENT_ID', $cfg.planManagedIdentityClientId } else { 'AZURE_CD_CLIENT_ID', $cfg.applyManagedIdentityClientId }
            $null = Invoke-BootstrapCli gh (@('variable', 'set', $name, '--body', $id) + $envTarget)
        }
    }
    $cfg.oidcTrustRecorded = $true
    $cfg.oidcRepositories = @($cfg.selectedRepositories)
    $cfg.oidcApplyClientId = [string]$appId
    $cfg.oidcApplySubjects = if ($appId) { ,$desiredSubjects } else { ,@() }
    Save-Inputs
    return $true
}
function Get-ApplyCredentials {
    if ($cfg.existingApplyClientId) { $probe = Invoke-BootstrapCli az @('ad', 'app', 'federated-credential', 'list', '--id', $cfg.existingApplyClientId, '-o', 'json') }
    else {
        $name = if ($rgParts) { "id-$($rgParts.org)-$($rgParts.workload)-apply-$envName-$($rgParts.region)" } else {
            $region = [regex]::Match((Get-Content (Join-Path $PSScriptRoot '../functions.bicep') -Raw), "(?im)^  $($cfg.location): '([a-z0-9]+)'").Groups[1].Value
            if (-not $region) { $region = $cfg.location }
            "id-coe-runners-apply-$envName-$region"
        }
        $probe = Invoke-BootstrapCli az (@('identity', 'federated-credential', 'list', '-g', $cfg.resourceGroupName, '--identity-name', $name, '-o', 'json') + $subscription) -AllowFailure
        if ($probe.ExitCode -ne 0 -and $probe.Output -match '(?m)^\s*(?:ERROR:\s*)?(?:\(|Code:\s*)?(ResourceNotFound|ParentResourceNotFound|ResourceGroupNotFound|NotFound)\b') { return ,@() }
        if ($probe.ExitCode -ne 0) { throw "Azure Apply identity probe failed: $($probe.Output)" }
    }
    $fic = ConvertFrom-Json -InputObject $probe.Output -AsHashtable -NoEnumerate
    if ($fic -isnot [array]) { throw 'Expected an Apply federated credential list.' }; return ,$fic
}
function Test-OidcRepositories([switch] $RepositoryOnly) {
    foreach ($repo in $cfg.selectedRepositories) {
        $slug = "$($cfg.organization)/$repo"; $current = Get-RepoObject "repos/$slug"
        $endpoint = "repos/$slug/environments/$applyEnv"
        if (-not $current -and $script:pendingRepositories) { continue }
        if (-not $current -or $current['visibility'] -ne 'private' -or ($current['full_name'] -and $current['full_name'] -cne $slug)) { throw "OIDC requires the exact GitHub name of a private repository: '$slug'." }
        if ($RepositoryOnly) { continue }
        $releaseVar = Get-RepoObject "repos/$slug/actions/variables/RELEASE_BRANCH"
        $releaseBranch = if ($releaseVar -and $releaseVar['value']) { [string]$releaseVar['value'] } else { [string]($current['default_branch'] ?? 'main') }
        if ($cfg.applyApprovers.Count) {
            Write-Host "  PUT $endpoint (required reviewers$(if ($planEnv -in 'uat', 'prd') { "; ensure $releaseBranch branch policy" }))"
            @{ Path = $endpoint; ReleaseBranch = $releaseBranch }
        }
        else {
            $apply = (Get-RepoObject $endpoint) ?? @{}; $policy = $apply['deployment_branch_policy'] ?? @{}
            $reviewers = $apply['protection_rules'] | Where-Object { $_ -and $_['type'] -eq 'required_reviewers' -and ($_['reviewers'] ?? @()).Count -gt 0 }
            $branchRef = [uri]::EscapeDataString($releaseBranch)
            $branchPolicy = $planEnv -notin 'uat', 'prd' -or
                ($policy['custom_branch_policies'] -and (Test-DeploymentBranchPolicy "$endpoint/deployment-branch-policies" $releaseBranch)) -or
                ($policy['protected_branches'] -and ($null -ne (Get-RepoObject "repos/$slug/branches/$branchRef/protection") -or
                    ((Get-RepoObject "repos/$slug/rules/branches/$branchRef") ?? @()).Count -gt 0))
            if (-not $reviewers -or -not $branchPolicy) { throw "OIDC requires '$applyEnv' environment protection on '$slug'." }
        }
        if ($null -eq (Get-RepoObject "repos/$slug/environments/$planEnv")) { @{ Path = "repos/$slug/environments/$planEnv" } }
    }
}

if ($env:RUNNER_BOOTSTRAP_IMPORT_ONLY -eq 'true') { return }
$configDirectory = (Resolve-Path (Join-Path $PSScriptRoot '../configs')).Path
$ConfigPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
    $(if ($ConfigPath) { $ConfigPath } else { Join-Path $configDirectory 'runner-bootstrap.inputs.json' }))
$guidPattern = '[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}'
$oidcIdentityFields = @('planManagedIdentityClientId', 'planManagedIdentityPrincipalId', 'applyManagedIdentityClientId', 'applyManagedIdentityPrincipalId')
$githubIssuer = 'https://token.actions.githubusercontent.com'; $tokenAudience = 'api://AzureADTokenExchange'
$subnetPattern = "^/subscriptions/($guidPattern)/resourceGroups/([a-z0-9_.()-]+)/providers/Microsoft\.Network/virtualNetworks/([a-z0-9_.-]+)/subnets/([a-z0-9_.-]+)$"
$governanceFields = 'departmentName', 'costCenter', 'applicationName', 'owner', 'dataClassification'
$governancePattern = '\A(?!\s*\z)[^\p{Cc}]{1,128}\z'
$cfg = @{
    stackName = 'runners-apn-eus-prd'; location = 'eastus'; scope = 'sub'; runnerMode = 'apnHosted'
    privateDnsZoneName = 'privatelink.azurecr.io'; runnerSize = '2-core'; maximumRunners = 10
    bootstrapRepositories = $false; bootstrapOidc = $true; selectedRepositories = @(); selectedWorkflows = @(); dnsServers = @()
    targetEnvironment = 'dev'; existingApplyClientId = ''; carveRunnerSubnetPrefix = ''; oidcRepositories = @(); applyApprovers = @()
    oidcTrustRecorded = $false; oidcApplyClientId = ''; oidcApplySubjects = @()
    networkModeSelected = ''; hubSubscriptionId = ''; appliedNetworkTargetHash = ''
    departmentName = 'Platform Engineering'; costCenter = 'example'; applicationName = 'Private GitHub Runners'
    owner = ''; dataClassification = 'ReviewRequired'; createdBy = ''; dateCreated = ''
}
foreach ($key in ('organization githubBusinessId subscriptionId resourceGroupName approvedSupernet existingVNetResourceGroupName existingVNetName existingSubnetName existingSubnetResourceId createVNetAddressPrefix createRunnerSubnetPrefix firewallNextHopIpAddress hubFirewallResourceGroup hubFirewallPolicyName privateDnsResourceGroup runnerGroupName networkConfigurationName runnerName smokeRepository smokeWorkflowFile smokeAcrName gitHubId effectiveParametersFile runnerVnetResourceId runnerSubnetResourceId runnerGroupId networkConfigurationId hostedRunnerId' -split ' ')) { $cfg[$key] = '' }
foreach ($key in @('tenantId') + $oidcIdentityFields) { $cfg[$key] = '' }

Write-StageBanner 1 'Check Tooling, Sign-In & Bootstrap Configuration'
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'git is required.' }
if ($Phase -eq 'Interactive') {
    if ($NonInteractive) { throw 'Select an explicit -Phase with -NonInteractive.' }
    $phases = @{ '1' = 'All'; '2' = 'ResolveOrg'; '3' = 'AzureStack'; '4' = 'GitHubSync'; '5' = 'SmokeVerify' }
    $choice = Read-DefaultPrompt '1 All | 2 ResolveOrg | 3 AzureStack | 4 GitHubSync | 5 SmokeVerify' '1'
    $Phase = $phases[$choice] ?? $(throw 'Choose a phase from 1 to 5.')
}
$saved = @{}
if (Test-Path -LiteralPath $ConfigPath) {
    $saved = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate
    if ($saved -isnot [System.Collections.IDictionary]) { throw 'Inputs must be a non-secret JSON object.' }
    if (-not $saved.ContainsKey('bootstrapOidc')) { $cfg.bootstrapOidc = $false }
    foreach ($key in $saved.Keys) {
        $value = $saved[$key]
        if (-not $cfg.ContainsKey($key) -or ($cfg[$key] -is [array] -and ($value -isnot [array] -or @($value | Where-Object { $_ -isnot [string] }).Count)) -or
            ($cfg[$key] -is [bool] -and $value -isnot [bool]) -or ($cfg[$key] -isnot [array] -and $cfg[$key] -isnot [bool] -and $null -ne $value -and $value -isnot [string] -and $value -isnot [ValueType])) {
            throw 'Inputs contain an unknown field or an unsupported value type. Use only documented non-secret values.'
        }
        if ($null -ne $value -and $key -in ($governanceFields + 'createdBy' + 'dateCreated')) { $cfg[$key] = [string]$value; continue }
        if ($null -ne $value) { $cfg[$key] = if ($cfg[$key] -is [string]) { ([string]$value).Trim() } elseif ($cfg[$key] -is [array]) { ,$value } else { $value } }
    }
}
if ($null -eq $saved['targetEnvironment'] -and $cfg.resourceGroupName -match '^rg-[a-z0-9-]+-[a-z0-9-]+-(?<env>dev|uat|prd)-[a-z0-9]+$') {
    $cfg.targetEnvironment = $Matches.env.ToLowerInvariant()
}
$hadRecordedOidcIdentity = [bool]($saved['oidcTrustRecorded'] -or $saved['applyManagedIdentityClientId'] -or $saved['planManagedIdentityClientId'] -or
    @($saved['oidcApplySubjects'] ?? @()).Count -or @($saved['oidcRepositories'] ?? @()).Count)
if ($hadRecordedOidcIdentity) { $cfg.oidcTrustRecorded = $true }
$savedOrg = $cfg.organization
$priorApplyAppId = [string]($saved['oidcApplyClientId'] ? $saved['oidcApplyClientId'] : $saved['existingApplyClientId'])
$priorUsedApplyId = [string]($saved['applyManagedIdentityClientId'] ? $saved['applyManagedIdentityClientId'] : $priorApplyAppId)
$priorApplySubjects = if (@($saved['oidcApplySubjects'] ?? @()).Count) { ,@($saved['oidcApplySubjects'] ?? @()) }
elseif ($priorApplyAppId -and @($saved['oidcRepositories'] ?? @()).Count) {
    $priorTier = ([string]($saved['targetEnvironment'] ?? 'dev')).ToLowerInvariant()
    ,@($saved['oidcRepositories'] | ForEach-Object { "repo:$savedOrg/${_}:environment:$priorTier-apply" })
} else { ,@() }
# Persist legacy ownership before edits can change the organization or tier used to reconstruct it.
if ($priorApplyAppId -and $priorApplySubjects.Count) {
    $cfg.oidcApplyClientId = $priorApplyAppId
    $cfg.oidcApplySubjects = $priorApplySubjects
}
$savedTarget = Get-BootstrapTarget
if (-not $saved.ContainsKey('networkModeSelected')) {
    if ($cfg.runnerVnetResourceId) { $cfg.networkModeSelected = 'vnet' }
    elseif ($cfg.effectiveParametersFile -match '-carve(\.sub)?\.bicepparam$') { $cfg.networkModeSelected = 'carve' }
}
$savedMode = $cfg.networkModeSelected
$beforeNetworkTarget = if ($cfg.appliedNetworkTargetHash) { $cfg.appliedNetworkTargetHash } else { Get-NetworkTarget $savedMode }
# Migrate a matching pre-mode hash before prompts can change the saved inputs.
if ($cfg.appliedNetworkTargetHash -and $beforeNetworkTarget -ceq (Get-NetworkTarget -Legacy)) { $beforeNetworkTarget = Get-NetworkTarget $savedMode }
$azure = $Phase -in 'All', 'AzureStack'
$orgPhase = $Phase -in 'All', 'ResolveOrg', 'GitHubSync'
$sync = $Phase -in 'All', 'GitHubSync'
$smoke = $Phase -in 'All', 'SmokeVerify'
if ($BootstrapOidc) { $cfg.bootstrapOidc = $true } elseif ($azure -or $sync) { Read-Fields bootstrapOidc }
if (-not $cfg.bootstrapOidc -and $hadRecordedOidcIdentity) { throw 'Refusing to disable bootstrapOidc while Plan/Apply identities are recorded; revoke existing trust first.' }
if ($orgPhase -or $Phase -eq 'SmokeVerify' -or ($azure -and $cfg.bootstrapOidc)) { Read-Fields organization }
if ($savedOrg -and $cfg.organization -ne $savedOrg) { $cfg.githubBusinessId = ''; Clear-AzureHandoff }
if ($orgPhase) {
    if ($BootstrapRepositories) { $cfg.bootstrapRepositories = $true } else { Read-Fields bootstrapRepositories }
    if ($sync -or $cfg.bootstrapRepositories) { Read-Fields selectedRepositories }
    Assert-Required organization
}
if (($azure -or $sync) -and $cfg.bootstrapOidc) {
    if (-not $orgPhase) { Read-Fields selectedRepositories }
    Read-Fields applyApprovers
    if ($cfg.selectedRepositories.Count -notin 1..4 -or @($cfg.selectedRepositories | Sort-Object -Unique).Count -ne $cfg.selectedRepositories.Count) { throw 'bootstrapOidc requires 1–4 unique repositories.' }
}
if ($azure) {
    Read-Fields subscriptionId, resourceGroupName, stackName, location, scope, approvedSupernet, hubFirewallResourceGroup, hubFirewallPolicyName, privateDnsResourceGroup
    if ($cfg.hubFirewallResourceGroup -or $cfg.privateDnsResourceGroup) { Read-Fields hubSubscriptionId }
    Read-Fields departmentName, costCenter, owner, dataClassification
    if ($Phase -eq 'AzureStack') {
        Read-Fields githubBusinessId
        if (-not $cfg.githubBusinessId) { throw 'githubBusinessId is required. Run -Phase ResolveOrg first.' }
    }
    Assert-Required subscriptionId, resourceGroupName, stackName, location, scope
    if ($cfg.bootstrapOidc) { Assert-Required organization }
}
$rgParts = if ($cfg.resourceGroupName -match '^rg-(?<org>[a-z0-9-]+)-(?<workload>[a-z0-9-]+)-(?<env>dev|uat|prd)-(?<region>[a-z0-9]+)$') { $Matches }
if ($rgParts -and $null -eq $saved['targetEnvironment']) { $cfg.targetEnvironment = $rgParts.env.ToLowerInvariant() }
if ($azure -or $sync) { Read-Fields targetEnvironment; if ($cfg.bootstrapOidc) { Read-Fields existingApplyClientId } }
Assert-Required targetEnvironment
$planEnv = $cfg.targetEnvironment.ToLowerInvariant(); $applyEnv = "$planEnv-apply"; $envName = if ($rgParts) { $rgParts.env.ToLowerInvariant() } else { $planEnv }
if ($hadRecordedOidcIdentity -and $saved['targetEnvironment'] -and $planEnv -ne ([string]$saved['targetEnvironment']).Trim().ToLowerInvariant()) {
    throw 'Refusing to change targetEnvironment while Plan/Apply identities are recorded; use a separate -ConfigPath per tier or revoke existing trust first.'
}
$deferApplyChecks = $Phase -eq 'AzureStack' -and [bool]$cfg.existingApplyClientId
if ($cfg.organization -ne $savedOrg -or $cfg.existingApplyClientId -ne $saved['existingApplyClientId'] -or $planEnv -ne $saved['targetEnvironment']) { $cfg.oidcRepositories = @() }
if ($cfg.existingApplyClientId -and $cfg.existingApplyClientId -eq $cfg.planManagedIdentityClientId) { throw 'Plan and Apply client IDs must be distinct.' }
if ($Phase -eq 'GitHubSync' -and $cfg.bootstrapOidc -and $cfg.effectiveParametersFile -and -not (Test-PinnedParameters)) { throw 'OIDC selection changed; rerun -Phase AzureStack before syncing OIDC variables.' }
if ($azure) {
    $pinned = $savedTarget -ceq (Get-BootstrapTarget) -and $beforeNetworkTarget -ceq (Get-NetworkTarget $savedMode) -and (Test-PinnedParameters)
    if ($pinned -and (Split-Path -Leaf $cfg.effectiveParametersFile) -like 'bootstrap-*') {
        $pinned = (Split-Path -Leaf $cfg.effectiveParametersFile) -like "$(Get-BootstrapStem)-*"
    }
    if ($cfg.privateDnsResourceGroup) { Read-Fields privateDnsZoneName }
    if (-not $pinned) {
        Read-Fields existingSubnetResourceId
        if (-not $cfg.existingSubnetResourceId) { Read-Fields existingVNetName, existingVNetResourceGroupName, existingSubnetName, carveRunnerSubnetPrefix }
        Read-Fields createVNetAddressPrefix; if ($cfg.createVNetAddressPrefix) { Read-Fields createRunnerSubnetPrefix, dnsServers, firewallNextHopIpAddress }
    }
    if ($beforeNetworkTarget -cne (Get-NetworkTarget $savedMode)) {
        $pinned = $false
        foreach ($name in 'networkModeSelected', 'runnerVnetResourceId', 'runnerSubnetResourceId', 'appliedNetworkTargetHash') { $cfg[$name] = '' }
    }
    if (-not $pinned) { Clear-AzureHandoff }
}
if ($sync) {
    Read-Fields runnerGroupName, networkConfigurationName, runnerName, runnerSize, maximumRunners, selectedWorkflows
    if ($Phase -eq 'GitHubSync') { Read-Fields gitHubId; Assert-Required gitHubId }
    if ($Phase -eq 'GitHubSync' -and $cfg.bootstrapOidc) {
        Read-Fields tenantId, subscriptionId, approvedSupernet, planManagedIdentityClientId
        if ($cfg.existingApplyClientId) { $cfg.applyManagedIdentityClientId = $cfg.existingApplyClientId } else { Read-Fields applyManagedIdentityClientId }
        Assert-Required tenantId, subscriptionId, planManagedIdentityClientId, applyManagedIdentityClientId
    }
    Assert-Required runnerGroupName, networkConfigurationName, runnerName, runnerSize, selectedWorkflows
}
if ($smoke) {
    Read-Fields smokeRepository, smokeWorkflowFile, smokeAcrName
    if ($cfg.smokeRepository -or $cfg.smokeWorkflowFile) { Assert-Required organization, smokeRepository, smokeWorkflowFile }
    if ($Phase -eq 'SmokeVerify' -and -not ($cfg.smokeRepository -or $cfg.smokeAcrName)) { throw 'SmokeVerify requires smokeRepository or smokeAcrName.' }
}
if ($sync -or ($orgPhase -and $cfg.bootstrapRepositories)) { Assert-Required selectedRepositories }
Assert-Inputs
if (-not $NonInteractive) {
    Save-Inputs
    Write-Host ".\scripts\Start-RunnerBootstrap.ps1 -Phase $Phase -ConfigPath '$($ConfigPath.Replace("'", "''"))'"
}
$oldGhToken = $env:GH_TOKEN
$oldAzSub = ''
$applied = $false
$script:pendingRepositories = $false
$effective = $cfg.effectiveParametersFile
$applyEnvBody = @{}
try {
    if ($azure -or ($smoke -and $cfg.smokeAcrName) -or ($sync -and $cfg.bootstrapOidc -and $cfg.existingApplyClientId)) {
        $version = (Invoke-BootstrapCli az @('version', '-o', 'json')).Output | ConvertFrom-Json -AsHashtable
        if ($version['azure-cli'] -notmatch '^(\d+\.\d+\.\d+)$' -or [version]$Matches[1] -lt [version]'2.76.0') { throw 'Azure CLI 2.76.0 or newer is required.' }
        if ((Invoke-BootstrapCli az @('account', 'show', '-o', 'none') -AllowFailure).ExitCode -ne 0) {
            if ($NonInteractive) { throw 'Azure CLI sign-in is required.' }
            $tenantId = Read-DefaultPrompt 'Tenant ID' ''
            if ($tenantId -notmatch "^$guidPattern$") { throw 'Invalid Tenant ID GUID.' }
            $null = Invoke-BootstrapCli az @('login', '--use-device-code', '--tenant', $tenantId, '-o', 'none')
        }
        if ($cfg.subscriptionId) {
            $currentSub = (Invoke-BootstrapCli az @('account', 'show', '--query', 'id', '-o', 'tsv') -AllowFailure).Output
            if ($currentSub -match "^$guidPattern$" -and $currentSub -ne $cfg.subscriptionId) { $oldAzSub = $currentSub }
            $null = Invoke-BootstrapCli az @('account', 'set', '--subscription', $cfg.subscriptionId)
        }
    }
    if ($orgPhase -or $smoke -or ($azure -and $cfg.bootstrapOidc)) {
        if ($orgPhase -and $cfg.bootstrapRepositories) {
            $status = Invoke-BootstrapCli gh @('auth', 'status', '--hostname', 'github.com') -AllowFailure
            if ($status.ExitCode -ne 0) {
                Write-Warning 'Repository bootstrap needs GitHub CLI access with admin:org, repo and workflow permissions.'
                if (-not $NonInteractive -and (Confirm-Action 'Refresh GitHub access' 'Request GitHub CLI repository bootstrap scopes?')) {
                    $null = Invoke-BootstrapCli gh @('auth', 'refresh', '-h', 'github.com', '-s', 'admin:org,repo,workflow')
                }
            }
        }
        if (-not $env:GH_TOKEN) {
            $env:GH_TOKEN = if ($env:GITHUB_TOKEN) { $env:GITHUB_TOKEN } else { (Invoke-BootstrapCli gh @('auth', 'token', '--hostname', 'github.com')).Output }
            if (-not $env:GH_TOKEN) { throw 'GitHub CLI did not return credentials. Sign in or set GH_TOKEN.' }
        }
    }
    if (($azure -or $sync) -and $cfg.bootstrapOidc -and $cfg.applyApprovers.Count -and -not $deferApplyChecks) {
        $applyEnvBody.reviewers = @(foreach ($approver in $cfg.applyApprovers) {
            $user = Get-RepoObject "users/$approver"
            if (-not $user -or $user['type'] -cne 'User' -or ($user['id'] -isnot [int] -and $user['id'] -isnot [long]) -or $user['id'] -lt 1) { throw "Apply approver '$approver' is not a GitHub user with a numeric ID." }
            @{ type = 'User'; id = $user['id'] }
        })
        if ($planEnv -in 'uat', 'prd') { $applyEnvBody.deployment_branch_policy = @{ protected_branches = $false; custom_branch_policies = $true } }
    }
    Write-StageBanner 2 'Resolve GitHub Organization ID & Optional Hub Firewall Pre-Check'
    if ($orgPhase -and ($Phase -eq 'ResolveOrg' -or -not $cfg.githubBusinessId)) {
        $oldBusinessId = $cfg.githubBusinessId
        $cfg.githubBusinessId = [string](Invoke-SyncRunner @{ Mode = 'ResolveOrg'; Organization = $cfg.organization }).githubBusinessId
        if ($cfg.githubBusinessId -notmatch '^[0-9]+$') { throw 'GitHub organization ID did not resolve to a numeric value.' }
        if ($oldBusinessId -and $cfg.githubBusinessId -ne $oldBusinessId) { Clear-AzureHandoff; $effective = ''; $pinned = $false }
        Save-Inputs
    }
    $subscription = @(if ($cfg.subscriptionId) { '--subscription', $cfg.subscriptionId })
    $hubSubscription = if ($cfg.hubSubscriptionId) { @('--subscription', $cfg.hubSubscriptionId) } else { $subscription }
    if ($azure -and $cfg.hubFirewallResourceGroup -and $cfg.hubFirewallPolicyName) {
        $rules = Invoke-BootstrapCli az (@('network', 'firewall', 'policy', 'rule-collection-group', 'list', '-g', $cfg.hubFirewallResourceGroup, '--policy-name', $cfg.hubFirewallPolicyName, '--query', "[].ruleCollections[?action.type=='Allow'].rules[]", '-o', 'json') + $hubSubscription) -AllowFailure
        if ($rules.ExitCode -eq 0 -and @($rules.Output | ConvertFrom-Json | Where-Object terminateTls -EQ $false).Count) { Write-Host '[OK] An allow rule has TLS termination disabled; verify its destinations.' }
        else { Write-Host '[WARN] No allow rule with TLS termination disabled was verified.' }
    }
    if ($azure -and $cfg.bootstrapOidc) {
        $cfg.tenantId = (Invoke-BootstrapCli az (@('account', 'show', '--query', 'tenantId', '-o', 'tsv') + $subscription)).Output
        if ($cfg.tenantId -notmatch "^$guidPattern$") { throw 'Invalid Azure subscription tenantId.' }
        if (-not $deferApplyChecks) { $null = Get-ApplyCredentials }
        if ($orgPhase -and $cfg.bootstrapRepositories -and (Invoke-RepositoryBootstrap)) { $applied = $true }
        $oidcEnvironments = Test-OidcRepositories -RepositoryOnly:$deferApplyChecks
    }
    Write-StageBanner 3 'Guarded Azure Runner Stack Preview & Confirmed Apply'
    if ($azure) {
        $principal = Invoke-BootstrapCli az @('account', 'show', '--query', 'user.name', '-o', 'tsv') -AllowFailure
        $signedInUser = if ($principal.ExitCode -eq 0) { ($principal.Output -replace '[\r\n]', '').Trim() }
        if ($signedInUser -notmatch $governancePattern) { $signedInUser = '' }
        $effectiveOwner = if ($cfg.owner) { $cfg.owner } elseif ($signedInUser) { $signedInUser } else { 'platform@example.org' }
        $modifiedBy = if ($signedInUser) { $signedInUser } else { $effectiveOwner }
        $effectiveCreatedBy = if ($cfg.createdBy) { $cfg.createdBy } elseif ($signedInUser) { $signedInUser } else { $effectiveOwner }
        $todayUtc = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd', [Globalization.CultureInfo]::InvariantCulture)
        $effectiveDateCreated = if ($cfg.dateCreated) { $cfg.dateCreated } else { $todayUtc }
        $deployedByRepo = if ($cfg.organization -and $cfg.selectedRepositories.Count) { "$($cfg.organization)/$($cfg.selectedRepositories[0])" } else { 'example-org/platform-infra' }
        $deploy = @{ SubscriptionId = $cfg.subscriptionId; ResourceGroupName = $cfg.resourceGroupName; StackName = $cfg.stackName
            Location = $cfg.location; Scope = $cfg.scope; RunnerMode = $cfg.runnerMode; ApprovedSupernet = $cfg.approvedSupernet }
        $fallback = $carveFile = ''
        if ($pinned) {
            $baseFile = $cfg.effectiveParametersFile -replace '\.sub\.bicepparam$', '.bicepparam'
            $text = Get-Content -LiteralPath $baseFile -Raw
            $refreshed = $text -creplace '(?m)^param dateModified = [^\r\n]*', { "param dateModified = $(Format-BicepString $todayUtc)" }
            $refreshed = $refreshed -creplace '(?m)^param modifiedBy = [^\r\n]*', { "param modifiedBy = $(Format-BicepString $modifiedBy)" }
            if ($refreshed -cne $text) { Set-Content -LiteralPath $baseFile -Value $refreshed -NoNewline -Encoding utf8 }
            $deploy.ParametersFile = $cfg.effectiveParametersFile
            $deploy.AllowOwnedVNet = $cfg.networkModeSelected -eq 'vnet'
        } else {
            $id = $cfg.existingSubnetResourceId
            if ($cfg.networkModeSelected -ne 'vnet' -and ($id -or $cfg.existingVNetName)) {
                $networkRg = $cfg.existingVNetResourceGroupName; $vnet = $cfg.existingVNetName; $subnet = $cfg.existingSubnetName
                if ($id -match $subnetPattern) {
                    if ($Matches[1] -ne $cfg.subscriptionId) { throw 'Existing subnet must be in subscriptionId.' }
                    $networkRg = $Matches[2]; $vnet = $Matches[3]; $subnet = $Matches[4]
                }
                if (-not $networkRg) { $networkRg = $cfg.resourceGroupName }
                if (-not $subnet) { $subnet = "snet-runners-$envName" }
                if (-not $id) { $id = "/subscriptions/$($cfg.subscriptionId)/resourceGroups/$networkRg/providers/Microsoft.Network/virtualNetworks/$vnet/subnets/$subnet" }
                $deploy.ExistingVNetResourceGroupName = $networkRg; $deploy.ExistingVNetName = $vnet
                if ($cfg.networkModeSelected -ne 'carve') {
                    $deploy.ExistingSubnetName = $subnet
                    $deploy.ParametersFile = New-BootstrapParameters existing "param runnerSubnetResourceId = '$id'"
                }
                if ($cfg.carveRunnerSubnetPrefix) {
                    Assert-Required approvedSupernet
                    $carveFile = New-BootstrapParameters carve "param carveRunnerSubnet = { vnetResourceGroupName: '$networkRg', vnetName: '$vnet', runnerSubnetName: '$subnet', runnerSubnetPrefix: '$($cfg.carveRunnerSubnetPrefix)' }"
                    if ($deploy.ContainsKey('ParametersFile')) { $deploy.FallbackCarveSubnetParametersFile = $carveFile }
                    else { $deploy.ParametersFile = $carveFile }
                }
            }
            if ($cfg.networkModeSelected -ne 'carve' -and $cfg.createVNetAddressPrefix) {
                Assert-Required createRunnerSubnetPrefix, approvedSupernet
                $network = @('param createRunnerVnet = {', "  vnetAddressPrefix: '$($cfg.createVNetAddressPrefix)'", "  runnerSubnetPrefix: '$($cfg.createRunnerSubnetPrefix)'")
                if ($cfg.dnsServers.Count) { $network += @('  dnsServers: [') + @($cfg.dnsServers | ForEach-Object { "    '$_'" }) + '  ]' }
                if ($cfg.firewallNextHopIpAddress) { $network += "  firewallNextHopIpAddress: '$($cfg.firewallNextHopIpAddress)'" }
                $fallback = New-BootstrapParameters vnet ($network + '}')
                if ($deploy.ContainsKey('ParametersFile')) { $deploy.FallbackCreateVNetParametersFile = $fallback }
                else { $deploy.ParametersFile = $fallback; $deploy.AllowOwnedVNet = $true }
            }
            if (-not $deploy.ContainsKey('ParametersFile')) { throw 'Provide an existing subnet/VNet or createVNetAddressPrefix.' }
        }
        $invokeStack = $DeployStackInvoker ?? { param($Options) & (Join-Path $PSScriptRoot 'Deploy-GitHubRunnerStack.ps1') @Options }
        $preview = & $invokeStack $deploy
        $effective = $preview.effectiveParametersFile
        Write-Host "effectiveParametersFile=$effective; whatIfGuarded=$($preview.whatIfGuarded)"
        if (-not $preview.whatIfGuarded -or -not $effective) { throw 'Azure what-if did not return a guarded parameter selection.' }
        if ($script:pendingRepositories) { Write-Warning 'Azure apply deferred until pending private repositories are created.' }
        if (-not $script:pendingRepositories -and (Confirm-Action 'Confirm Azure Deployment Stack' "Apply Deployment Stack '$($cfg.stackName)' with denyDelete protection?")) {
            if ($cfg.bootstrapOidc -and $cfg.applyApprovers.Count -and (-not $cfg.existingApplyClientId)) { Set-OidcEnvironments $oidcEnvironments }
            if ($cfg.bootstrapOidc -and -not $cfg.existingApplyClientId) { $deploy.ConfirmApplyEnvironmentProtected = $true }
            if ($fallback -and $deploy.ContainsKey('FallbackCreateVNetParametersFile') -and $effective -eq $fallback) {
                $deploy.AllowOwnedVNet = $true
                foreach ($name in 'ExistingVNetResourceGroupName', 'ExistingVNetName', 'ExistingSubnetName') { $deploy.Remove($name) }
            } elseif ($carveFile -and $effective -eq $carveFile) {
                $deploy.Remove('ExistingSubnetName')
            }
            $deploy.Remove('FallbackCreateVNetParametersFile')
            $deploy.Remove('FallbackCarveSubnetParametersFile')
            $deploy.ParametersFile = $effective; $deploy.Apply = $true; $deploy.DenySettingsMode = 'denyDelete'
            $apply = & $invokeStack $deploy
            foreach ($name in 'gitHubId', 'effectiveParametersFile', 'runnerVnetResourceId', 'runnerSubnetResourceId') { $cfg[$name] = $apply.$name }
            if (-not $pinned -or -not $cfg.networkModeSelected) {
                $cfg.networkModeSelected = if ($deploy['AllowOwnedVNet']) { 'vnet' } elseif ($effective -eq $carveFile) { 'carve' } else { 'existing' }
            }
            $cfg.createdBy = $effectiveCreatedBy; $cfg.dateCreated = $effectiveDateCreated
            $cfg.appliedNetworkTargetHash = Get-NetworkTarget $cfg.networkModeSelected
            if ($cfg.bootstrapOidc) {
                $cfg.oidcTrustRecorded = $true
                foreach ($name in $oidcIdentityFields) { $cfg[$name] = $apply.$name }
                if ($cfg.existingApplyClientId) { $cfg.applyManagedIdentityClientId = $cfg.existingApplyClientId; $cfg.applyManagedIdentityPrincipalId = '' }
                if ($cfg.applyManagedIdentityClientId -and $cfg.applyManagedIdentityClientId -eq $cfg.planManagedIdentityClientId) { throw 'Plan and Apply client IDs must be distinct.' }
                Write-ApplyIdentityChangeWarning $cfg.applyManagedIdentityClientId
                $priorUsedApplyId = $cfg.applyManagedIdentityClientId
            }
            Save-Inputs
            $applied = $true
            if ($cfg.runnerVnetResourceId) { Write-Host "VNet peerings (provisioning states): $((Invoke-BootstrapCli az @('network', 'vnet', 'show', '--ids', $cfg.runnerVnetResourceId, '--query', 'virtualNetworkPeerings[].provisioningState', '-o', 'tsv') -AllowFailure).Output)" }
            if ($cfg.privateDnsResourceGroup -and $cfg.privateDnsZoneName) { Write-Host "Private DNS VNet links: $((Invoke-BootstrapCli az (@('network', 'private-dns', 'link', 'vnet', 'list', '-g', $cfg.privateDnsResourceGroup, '-z', $cfg.privateDnsZoneName, '--query', '[].virtualNetwork.id', '-o', 'tsv') + $hubSubscription) -AllowFailure).Output)" }
        } elseif ($Phase -eq 'All' -and (-not $pinned -or $effective -ne $cfg.effectiveParametersFile)) { Clear-AzureHandoff }
    }
    Write-StageBanner 4 'Optional Repository Guardrails, OIDC Variables & GitHub Runner Group Sync'
    if ($orgPhase -and $cfg.bootstrapRepositories -and -not ($azure -and $cfg.bootstrapOidc) -and (Invoke-RepositoryBootstrap)) { $applied = $true }
    if ($sync -and $cfg.bootstrapOidc -and -not $script:pendingRepositories -and (Invoke-OidcVariableBootstrap)) { $applied = $true }
    if ($sync -and $script:pendingRepositories) { Write-Warning 'Runner sync deferred until pending private repositories are created.' }
    elseif ($sync -and -not $cfg.gitHubId) { Write-Warning 'Runner sync requires gitHubId from an approved Azure deployment; run GitHubSync once available.' }
    elseif ($sync) {
        $options = @{ Mode = 'Ensure'; NetworkSettingsId = $cfg.gitHubId }
        foreach ($name in 'runnerMode', 'organization', 'runnerGroupName', 'selectedRepositories', 'selectedWorkflows', 'networkConfigurationName', 'runnerName', 'runnerSize', 'maximumRunners') { $options[$name] = $cfg[$name] }
        $preview = Invoke-SyncRunner $options
        foreach ($action in $preview.plannedActions) { Write-Host "  $action" }
        if (Confirm-Action 'Confirm runner group sync' 'Apply the GitHub runner changes listed above?') {
            $options.Apply = $true
            $result = Invoke-SyncRunner $options
            foreach ($name in 'runnerGroupId', 'networkConfigurationId', 'hostedRunnerId') { $cfg[$name] = $result.$name }
            Save-Inputs
            $applied = $true
        }
    }
    Write-StageBanner 5 'Optional Private Runner Smoke Check & Closing Summary'
    if ($smoke -and $cfg.smokeAcrName) {
        $access = (Invoke-BootstrapCli az (@('acr', 'show', '--name', $cfg.smokeAcrName, '--query', 'publicNetworkAccess', '-o', 'tsv') + $subscription)).Output
        if ($access -ne 'Disabled') { throw 'Smoke dispatch requires ACR publicNetworkAccess to be Disabled.' }
    }
    if ($smoke -and $cfg.smokeRepository -and $cfg.smokeWorkflowFile -and (Confirm-Action 'Confirm smoke workflow' 'Dispatch the private runner smoke workflow on the default branch?')) {
        $repo = "github.com/$($cfg.organization)/$($cfg.smokeRepository)"
        $null = Invoke-BootstrapCli gh @('workflow', 'run', $cfg.smokeWorkflowFile, '--repo', $repo)
        Write-Host "Dispatched. Find the run with: gh run list --repo $repo --workflow $($cfg.smokeWorkflowFile); then gh run watch <run-id> --repo $repo"
        $applied = $true
    }
    $applyPrincipal = if ($cfg.applyManagedIdentityPrincipalId) { $cfg.applyManagedIdentityPrincipalId } elseif ($cfg.existingApplyClientId) { 'existing-entra-app' } else { '' }
    $summary = [pscustomobject][ordered]@{
        Phase = $Phase; Mode = $(if ($applied) { 'Applied' } else { 'PreviewOnly' })
        Organization = "$($cfg.organization) (githubBusinessId=$($cfg.githubBusinessId))"
        'Azure Stack' = "$($cfg.stackName) ($($cfg.scope), effectiveParametersFile=$effective)"
        'Azure GitHubId Tag' = $(if ($cfg.gitHubId) { $cfg.gitHubId } else { '(pending Azure apply)' })
        'Plan OIDC Identity' = $(if ($cfg.planManagedIdentityClientId) { "clientId=$($cfg.planManagedIdentityClientId) (principalId=$($cfg.planManagedIdentityPrincipalId))" } else { '(pending Azure apply)' })
        'Apply OIDC Identity' = $(if ($cfg.applyManagedIdentityClientId) { "clientId=$($cfg.applyManagedIdentityClientId) (principalId=$applyPrincipal)" } else { '(pending Azure apply)' })
        'Runner VNet / Subnet' = $(if ($cfg.runnerSubnetResourceId) { $cfg.runnerSubnetResourceId } else { '(pending Azure apply)' })
        'GitHub Runner Group' = "$($cfg.runnerGroupName) (groupId=$($cfg.runnerGroupId), networkConfigId=$($cfg.networkConfigurationId), runnerId=$($cfg.hostedRunnerId))"
        'Saved Inputs File' = $ConfigPath
    }
    Write-Host '--- BEGIN PRIVATE RUNNER BOOTSTRAP SUMMARY ---'
    foreach ($field in $summary.PSObject.Properties) { Write-Host ('{0,-21} : {1}' -f $field.Name, $field.Value) }
    Write-Host '--- END PRIVATE RUNNER BOOTSTRAP SUMMARY ---'
    $summary
} finally {
    $env:GH_TOKEN = $oldGhToken
    if ($oldAzSub) { $null = Invoke-BootstrapCli az @('account', 'set', '--subscription', $oldAzSub) -AllowFailure }
}
