#Requires -Version 7.0
[CmdletBinding()]
param(
    [ValidateSet('Interactive', 'All', 'ResolveOrg', 'AzureStack', 'GitHubSync', 'SmokeVerify')]
    [string] $Phase = 'Interactive',
    [string] $ConfigPath = '',
    [switch] $NonInteractive, [switch] $AutoApprove, [switch] $PreviewOnly, [switch] $BootstrapRepositories,
    [switch] $BootstrapOidc,
    [scriptblock] $DeployStackInvoker,
    [scriptblock] $SyncRunnerInvoker = { param($Options) (& (Join-Path $PSScriptRoot 'Sync-GitHubPrivateRunner.ps1') @Options | Out-String) | ConvertFrom-Json },
    [scriptblock] $CliInvoker, [scriptblock] $PromptReader, [scriptblock] $ConfirmInvoker
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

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
    # A failed or preview-only replay must not erase the last applied trust scope.
    if ($script:azureHandoffCleared -and $hadRecordedOidcIdentity) { return }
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
        subscriptionId = "^$guidPattern$"; githubBusinessId = '^[0-9]+$'; scope = '^(sub|rg)$'; runnerMode = '^apnHosted$'
        stackName = '^[a-z0-9][a-z0-9_.-]{0,63}$'; location = '^[a-z][a-z0-9]{0,63}$'
        resourceGroupName = '^[a-z0-9_][a-z0-9_.()-]{0,89}(?<!\.)$'; existingSubnetResourceId = $subnetPattern
        smokeAcrName = '^[a-z0-9]{5,50}$'; smokeWorkflowFile = '^[a-z0-9_.-]+\.ya?ml$'
        gitHubId = '^[a-z0-9_-]+$'; runnerSize = '^[a-z0-9][a-z0-9_-]*$'
        runnerGroupName = '^(?!Default$)[a-z0-9_.-]{1,64}$'; runnerName = '^[a-z0-9_.-]{1,64}$'
        networkConfigurationName = '^[a-z0-9_.-]{1,100}$'
    }
    foreach ($name in 'existingVNetResourceGroupName', 'hubFirewallResourceGroup', 'privateDnsResourceGroup') { $patterns[$name] = $patterns.resourceGroupName }
    foreach ($name in 'existingVNetName', 'existingSubnetName', 'hubFirewallPolicyName', 'privateDnsZoneName') { $patterns[$name] = '^[a-z0-9_][a-z0-9_.-]*$' }
    foreach ($name in @('tenantId') + $oidcIdentityFields) { $patterns[$name] = "^$guidPattern$" }
    foreach ($name in $patterns.Keys) {
        if ($cfg[$name] -and $cfg[$name] -notmatch $patterns[$name]) { throw "Invalid $name." }
    }
    foreach ($name in 'approvedSupernet', 'createVNetAddressPrefix', 'createRunnerSubnetPrefix', 'firewallNextHopIpAddress', 'dnsServers') {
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
    $oidcScope = if ($cfg.bootstrapOidc) { "$($cfg.organization)|$(Get-OidcRepositoryKey $cfg.selectedRepositories)" }
    return "$($cfg.subscriptionId)|$($cfg.resourceGroupName)|$($cfg.stackName)|$($cfg.location)|$($cfg.scope)|$($cfg.githubBusinessId)|$($cfg.bootstrapOidc)|$oidcScope"
}
function Clear-AzureHandoff {
    foreach ($name in @('gitHubId', 'effectiveParametersFile') + $oidcIdentityFields) { $cfg[$name] = '' }
    $cfg.oidcRepositories = @()
    $script:azureHandoffCleared = $true
}
function Get-OidcRepositoryKey($Repositories) {
    return ($Repositories | Sort-Object -Unique) -join ','
}
function Get-WorkflowOidcBlock {
    $repos = @($cfg.selectedRepositories | Sort-Object -Unique | ForEach-Object { "    '$_'" })
    return (@('param workflowOidc = {', "  githubOrganization: '$($cfg.organization)'", '  repositories: [') + $repos + '  ]' + '}') -join "`n"
}
function Test-PinnedParameters {
    $file = $cfg.effectiveParametersFile
    if (-not $file -or $file -notlike '*.bicepparam' -or
        ($file -like '*.sub.bicepparam') -ne ($cfg.scope -eq 'sub') -or -not (Test-Path -LiteralPath $file -PathType Leaf)) { return $false }
    $base = $file -replace '\.sub\.bicepparam$', '.bicepparam'
    if (-not (Test-Path -LiteralPath $base -PathType Leaf)) { return $false }
    if ($file -ne $base) {
        $wrapper = Get-Content -LiteralPath $file -Raw
        $baseName = [regex]::Escape((Split-Path -Leaf $base))
        if ($wrapper -cnotmatch "(?m)^extends '\./$baseName'\r?$" -or $wrapper -cmatch '\bparam\s+workflowOidc\b') { return $false }
    }
    $text = (Get-Content -LiteralPath $base -Raw) -replace "`r`n", "`n"
    if (-not $cfg.bootstrapOidc) { return $text -cnotmatch '\bparam\s+workflowOidc\b' }
    return ((Get-OidcRepositoryKey $cfg.oidcRepositories) -ceq (Get-OidcRepositoryKey $cfg.selectedRepositories)) -and
        ($text -cmatch "(?m)^$([regex]::Escape((Get-WorkflowOidcBlock)))$")
}
function New-BootstrapParameters($Variant, [string[]] $NetworkParameters) {
    $sha = [Security.Cryptography.SHA256]::Create()
    $oidcTarget = if ($cfg.bootstrapOidc) { "$($cfg.organization)|$(Get-OidcRepositoryKey $cfg.selectedRepositories)" }
    try { $targetHash = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$($cfg.subscriptionId.ToLowerInvariant())|$($cfg.resourceGroupName.ToLowerInvariant())|$ConfigPath|$oidcTarget"))).Replace('-', '').Substring(0, 8).ToLowerInvariant() } finally { $sha.Dispose() }
    $stem = "bootstrap-$($cfg.stackName)-$targetHash-$Variant"
    $envName = if ($rgParts) { $rgParts.env } else { 'prd' }
    $envTag = @{ dev = 'Dev'; uat = 'Uat'; prd = 'Prod' }[$envName]
    $common = @(
        "using '../resources.bicep'", "extends './common.bicepparam'", '',
        "import { exampleGovernanceTags } from '../functions.bicep'",
        "param location = '$($cfg.location)'", "param environmentName = '$envName'",
        "param governanceTags = union(exampleGovernanceTags, { Environment: '$envTag' })",
        "param runnerMode = 'apnHosted'", "param apnHosted = { githubBusinessId: '$($cfg.githubBusinessId)' }"
    )
    if ($rgParts) {
        $common += "param orgPrefix = '$($rgParts.org)'", "param workloadName = '$($rgParts.workload)'",
            "param locationShortOverride = '$($rgParts.region)'"
    }
    if ($cfg.bootstrapOidc) { $common += Get-WorkflowOidcBlock }
    [IO.File]::WriteAllText((Join-Path $configDirectory "$stem.bicepparam"), (($common + $NetworkParameters) -join "`n") + "`n")
    $sub = "using '../main.bicep'", "extends './$stem.bicepparam'", '',
        '#disable-next-line no-unused-imports', "import { exampleGovernanceTags } from '../functions.bicep'"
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
        } elseif ($current['visibility'] -ne 'private') {
            if ($azure -and $cfg.bootstrapOidc) { throw "OIDC bootstrap requires private repository '$repo'." }
            throw "Refusing to bootstrap non-private repository '$repo'."
        }
        if ($null -eq $current -or $current['delete_branch_on_merge'] -ne $true) {
            @{ Method = 'PATCH'; Path = $path; Body = @{ delete_branch_on_merge = $true } }
        }
        foreach ($environment in $previewEnvironments + $applyEnvironments) {
            $endpoint = "$path/environments/$environment"
            if ($null -eq $current -or $null -eq (Get-RepoObject $endpoint)) {
                @{ Method = 'PUT'; Path = $endpoint; Body = @{} }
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
function Invoke-OidcVariableBootstrap {
    if (-not ($cfg.planManagedIdentityClientId -and $cfg.applyManagedIdentityClientId -and $cfg.tenantId -and $cfg.subscriptionId)) {
        Write-Warning 'OIDC variable sync requires tenantId, subscriptionId, and Plan/Apply client IDs from an approved Azure deployment.'
        return $false
    }
    if ($cfg.planManagedIdentityClientId -eq $cfg.applyManagedIdentityClientId) { throw 'Plan and Apply managed identity client IDs must be distinct.' }
    $vars = @{ AZURE_TENANT_ID = $cfg.tenantId; AZURE_SUBSCRIPTION_ID = $cfg.subscriptionId
        RUNNER_LABELS = (ConvertTo-Json -InputObject @($cfg.runnerName) -Compress) }
    if ($cfg.approvedSupernet) { $vars.BICEP_APPROVED_SUPERNET = $cfg.approvedSupernet }
    $operations = foreach ($repo in ($cfg.selectedRepositories | Sort-Object -Unique)) {
        $path = "repos/$($cfg.organization)/$repo"
        $current = Get-RepoObject $path
        if ($null -eq $current -or $current['visibility'] -ne 'private') { throw "OIDC bootstrap requires an existing private repository: '$repo'." }
        $target = @('--repo', "github.com/$($cfg.organization)/$repo")
        foreach ($name in ($vars.Keys | Sort-Object)) { @{ Args = @('variable', 'set', $name) + $target; Value = $vars[$name] } }
        foreach ($environment in $previewEnvironments + $applyEnvironments) {
            $endpoint = "$path/environments/$environment"
            if ($null -eq (Get-RepoObject $endpoint)) {
                @{ Args = @('api', '--hostname', 'github.com', '-X', 'PUT', $endpoint, '--input', '-'); Value = '{}' }
            }
            $name, $id = if ($environment -in $previewEnvironments) { 'AZURE_CI_CLIENT_ID', $cfg.planManagedIdentityClientId }
            else { 'AZURE_CD_CLIENT_ID', $cfg.applyManagedIdentityClientId }
            @{ Args = @('variable', 'set', $name) + $target + @('--env', $environment); Value = $id }
        }
    }
    foreach ($op in $operations) { Write-Host "  gh $($op.Args -join ' ')" }
    if (-not (Confirm-Action 'Confirm GitHub OIDC environments & variables' 'Create missing deployment environments and set non-secret OIDC variables?')) { return $false }
    foreach ($op in $operations) { $null = Invoke-BootstrapCli gh $op.Args $op.Value }
    return $true
}

if ($env:RUNNER_BOOTSTRAP_IMPORT_ONLY -eq 'true') { return }
$configDirectory = (Resolve-Path (Join-Path $PSScriptRoot '../configs')).Path
$ConfigPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
    $(if ($ConfigPath) { $ConfigPath } else { Join-Path $configDirectory 'runner-bootstrap.inputs.json' }))
$guidPattern = '[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}'
$oidcIdentityFields = @('planManagedIdentityClientId', 'planManagedIdentityPrincipalId', 'applyManagedIdentityClientId', 'applyManagedIdentityPrincipalId')
$previewEnvironments = @('dev-pilot', 'dev', 'uat', 'prd')
$applyEnvironments = @('dev-pilot-apply', 'dev-apply', 'uat-apply', 'prd-apply')
$subnetPattern = "^/subscriptions/($guidPattern)/resourceGroups/([a-z0-9_.()-]+)/providers/Microsoft\.Network/virtualNetworks/([a-z0-9_.-]+)/subnets/([a-z0-9_.-]+)$"
$cfg = @{
    stackName = 'runners-apn-eus-prd'; location = 'eastus'; scope = 'sub'; runnerMode = 'apnHosted'
    privateDnsZoneName = 'privatelink.azurecr.io'; runnerSize = '2-core'; maximumRunners = 10
    bootstrapRepositories = $false; bootstrapOidc = $true; selectedRepositories = @(); oidcRepositories = @(); selectedWorkflows = @(); dnsServers = @()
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
$script:azureHandoffCleared = $false
if (Test-Path -LiteralPath $ConfigPath) {
    $saved = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json -AsHashtable -NoEnumerate
    if ($saved -isnot [System.Collections.IDictionary]) { throw 'Inputs must be a non-secret JSON object.' }
    foreach ($key in $saved.Keys) {
        $value = $saved[$key]
        if (-not $cfg.ContainsKey($key) -or ($cfg[$key] -is [array] -and ($value -isnot [array] -or @($value | Where-Object { $_ -isnot [string] }).Count)) -or
            ($cfg[$key] -is [bool] -and $value -isnot [bool]) -or ($cfg[$key] -isnot [array] -and $cfg[$key] -isnot [bool] -and $null -ne $value -and $value -isnot [string] -and $value -isnot [ValueType])) {
            throw 'Inputs contain an unknown field or an unsupported value type. Use only documented non-secret values.'
        }
        if ($null -ne $value) { $cfg[$key] = if ($cfg[$key] -is [string]) { ([string]$value).Trim() } elseif ($cfg[$key] -is [array]) { ,$value } else { $value } }
    }
}
$hadLiveApplyIdentity = [bool]$saved['applyManagedIdentityClientId']
$hadRecordedOidcIdentity = $hadLiveApplyIdentity -or [bool]$saved['planManagedIdentityClientId']
$priorOidcRepos = @($saved['oidcRepositories'] ?? @())
$savedOrg = $cfg.organization
$savedTarget = Get-BootstrapTarget
$azure = $Phase -in 'All', 'AzureStack'
$orgPhase = $Phase -in 'All', 'ResolveOrg', 'GitHubSync'
$sync = $Phase -in 'All', 'GitHubSync'
$smoke = $Phase -in 'All', 'SmokeVerify'
if ($azure -or $sync) {
    if ($BootstrapOidc) { $cfg.bootstrapOidc = $true } else { Read-Fields bootstrapOidc }
}
if (-not $cfg.bootstrapOidc -and $hadRecordedOidcIdentity) {
    throw 'Refusing to disable bootstrapOidc while Plan/Apply identities are recorded; revoke their gh-* federated credentials first.'
}
if ($orgPhase -or $Phase -eq 'SmokeVerify' -or ($azure -and $cfg.bootstrapOidc)) { Read-Fields organization }
if ($savedOrg -and $cfg.organization -ne $savedOrg) {
    $cfg.githubBusinessId = ''
    Clear-AzureHandoff
}
if ($orgPhase) {
    if ($BootstrapRepositories) { $cfg.bootstrapRepositories = $true } else { Read-Fields bootstrapRepositories }
    Assert-Required organization
}
if ($sync -or ($orgPhase -and $cfg.bootstrapRepositories) -or ($azure -and $cfg.bootstrapOidc)) { Read-Fields selectedRepositories }
if ($Phase -eq 'GitHubSync' -and $cfg.bootstrapOidc) {
    $boundRepos = if ($priorOidcRepos.Count) { $priorOidcRepos } elseif ($hadRecordedOidcIdentity) { $saved['selectedRepositories'] }
    if ($boundRepos -and ($cfg.organization -cne $savedOrg -or
        (Get-OidcRepositoryKey $boundRepos) -cne (Get-OidcRepositoryKey $cfg.selectedRepositories))) {
        throw 'selectedRepositories changed since AzureStack; rerun -Phase AzureStack to update federated credentials before syncing OIDC variables.'
    }
}
if (($azure -or $sync) -and $cfg.bootstrapOidc) {
    Assert-Required organization
    if ($cfg.selectedRepositories.Count -notin 1..4) { throw 'bootstrapOidc supports 1–4 selectedRepositories.' }
    if (@($cfg.selectedRepositories | Sort-Object -Unique).Count -ne $cfg.selectedRepositories.Count) { throw 'bootstrapOidc requires unique selectedRepositories.' }
}
if ($azure) {
    Read-Fields subscriptionId, resourceGroupName, stackName, location, scope, approvedSupernet, hubFirewallResourceGroup, hubFirewallPolicyName, privateDnsResourceGroup
    if ($Phase -eq 'AzureStack') {
        Read-Fields githubBusinessId
        if (-not $cfg.githubBusinessId) { throw 'githubBusinessId is required. Run -Phase ResolveOrg first.' }
    }
    if ($savedTarget -cne (Get-BootstrapTarget)) { Clear-AzureHandoff }
    $pinned = Test-PinnedParameters
    if (-not $pinned -and $cfg.effectiveParametersFile) { Clear-AzureHandoff }
    if ($cfg.privateDnsResourceGroup) { Read-Fields privateDnsZoneName }
    if (-not $pinned) {
        Read-Fields existingSubnetResourceId, createVNetAddressPrefix
        if (-not $cfg.existingSubnetResourceId) { Read-Fields existingVNetName, existingVNetResourceGroupName, existingSubnetName }
        if ($cfg.createVNetAddressPrefix) { Read-Fields createRunnerSubnetPrefix, dnsServers, firewallNextHopIpAddress }
    }
    Assert-Required subscriptionId, resourceGroupName, stackName, location, scope
}
if ($sync) {
    Read-Fields runnerGroupName, networkConfigurationName, runnerName, runnerSize, maximumRunners, selectedWorkflows
    if ($Phase -eq 'GitHubSync') {
        Read-Fields gitHubId; Assert-Required gitHubId
        if ($cfg.bootstrapOidc) {
            Read-Fields tenantId, subscriptionId, approvedSupernet, planManagedIdentityClientId, applyManagedIdentityClientId
            Assert-Required tenantId, subscriptionId, planManagedIdentityClientId, applyManagedIdentityClientId
            if ($cfg.planManagedIdentityClientId -eq $cfg.applyManagedIdentityClientId) { throw 'Plan and Apply managed identity client IDs must be distinct.' }
        }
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
if ($azure -or ($smoke -and $cfg.smokeAcrName)) {
    $version = (Invoke-BootstrapCli az @('version', '-o', 'json')).Output | ConvertFrom-Json -AsHashtable
    if ($version['azure-cli'] -notmatch '^(\d+\.\d+\.\d+)$' -or [version]$Matches[1] -lt [version]'2.76.0') { throw 'Azure CLI 2.76.0 or newer is required.' }
    if ((Invoke-BootstrapCli az @('account', 'show', '-o', 'none') -AllowFailure).ExitCode -ne 0) {
        if ($NonInteractive) { throw 'Azure CLI sign-in is required.' }
        $tenantId = Read-DefaultPrompt 'Tenant ID' ''
        if ($tenantId -notmatch "^$guidPattern$") { throw 'Invalid Tenant ID GUID.' }
        $null = Invoke-BootstrapCli az @('login', '--use-device-code', '--tenant', $tenantId, '-o', 'none')
    }
    if ($azure) {
        $cfg.tenantId = (Invoke-BootstrapCli az @('account', 'show', '--subscription', $cfg.subscriptionId, '--query', 'tenantId', '-o', 'tsv')).Output
        if ($cfg.tenantId -notmatch "^$guidPattern$") { throw 'Azure subscription did not return a valid tenantId.' }
        Save-Inputs
    }
}
$oldGhToken = $env:GH_TOKEN
$applied = $false
$script:pendingRepositories = $false
$effective = $cfg.effectiveParametersFile
try {
    if ($orgPhase -or ($smoke -and $cfg.smokeRepository) -or ($azure -and $cfg.bootstrapOidc)) {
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
    Write-StageBanner 2 'Resolve GitHub Organization ID & Optional Hub Firewall Pre-Check'
    if ($orgPhase -and ($Phase -eq 'ResolveOrg' -or -not $cfg.githubBusinessId)) {
        $oldBusinessId = $cfg.githubBusinessId
        $cfg.githubBusinessId = [string](Invoke-SyncRunner @{ Mode = 'ResolveOrg'; Organization = $cfg.organization }).githubBusinessId
        if ($cfg.githubBusinessId -notmatch '^[0-9]+$') { throw 'GitHub organization ID did not resolve to a numeric value.' }
        if ($oldBusinessId -and $cfg.githubBusinessId -ne $oldBusinessId) {
            Clear-AzureHandoff
            $effective = ''; $pinned = $false
        }
        Save-Inputs
    }
    $subscription = @(if ($cfg.subscriptionId) { '--subscription', $cfg.subscriptionId })
    $rgParts = if ($azure -and $cfg.resourceGroupName.ToLowerInvariant() -match '^rg-(?<org>[a-z0-9-]+)-(?<workload>[a-z0-9-]+)-(?<env>dev|uat|prd)-(?<region>[a-z0-9]+)$') { $Matches }
    if ($azure -and $cfg.hubFirewallResourceGroup -and $cfg.hubFirewallPolicyName) {
        $rules = Invoke-BootstrapCli az (@('network', 'firewall', 'policy', 'rule-collection-group', 'list', '-g', $cfg.hubFirewallResourceGroup, '--policy-name', $cfg.hubFirewallPolicyName, '--query', "[].ruleCollections[?action.type=='Allow'].rules[]", '-o', 'json') + $subscription) -AllowFailure
        if ($rules.ExitCode -eq 0 -and @($rules.Output | ConvertFrom-Json | Where-Object terminateTls -EQ $false).Count) { Write-Host '[OK] An allow rule has TLS termination disabled; verify its destinations.' }
        else { Write-Host '[WARN] No allow rule with TLS termination disabled was verified.' }
    }
    if ($azure -and $cfg.bootstrapOidc) {
        if (-not $hadLiveApplyIdentity) {
            $applyName = if ($rgParts) { "id-$($rgParts.org)-$($rgParts.workload)-apply-$($rgParts.env)-$($rgParts.region)" } else { 'id-coe-runners-apply-prd-eus' }
            $probe = Invoke-BootstrapCli az (@('identity', 'federated-credential', 'list', '-g', $cfg.resourceGroupName, '--identity-name', $applyName, '-o', 'json') + $subscription) -AllowFailure
            if ($probe.ExitCode -eq 0) {
                $credentials = ConvertFrom-Json -InputObject $probe.Output -AsHashtable -NoEnumerate
                if ($credentials -isnot [array]) { throw "Expected a federated credential list for '$applyName'." }
                $liveScopes = @(foreach ($cred in $credentials) { if ($cred['name'] -like 'gh-*' -and $cred['subject'] -cmatch '^repo:([^/]+)/([^:]+):environment:') { $Matches } })
                $priorOidcRepos = @(if (-not ($liveScopes | Where-Object { $_[1] -cne $cfg.organization })) { $liveScopes | ForEach-Object { $_[2] } })
                $hadLiveApplyIdentity = $true; $savedOrg = $cfg.organization
            } elseif ($probe.Output -notmatch '(?m)^\s*(?:ERROR:\s*)?(?:\(|Code:\s*)?(ResourceNotFound|ParentResourceNotFound|ResourceGroupNotFound|NotFound)\b') { throw "Azure Apply identity probe failed (exit $($probe.ExitCode)): $($probe.Output)" }
        }
        if ($orgPhase -and $cfg.bootstrapRepositories -and (Invoke-RepositoryBootstrap)) { $applied = $true }
        $inputOrganization = $cfg.organization
        $inputTarget = Get-BootstrapTarget
        for ($i = 0; $i -lt $cfg.selectedRepositories.Count; $i++) {
            $repo = $cfg.selectedRepositories[$i]
            $path = "repos/$($cfg.organization)/$repo"
            $current = Get-RepoObject $path
            if ($null -eq $current -and ($script:pendingRepositories -or ($PreviewOnly -and $cfg.bootstrapRepositories))) {
                $script:pendingRepositories = $true
                continue
            }
            if ($null -eq $current -or $current['visibility'] -ne 'private') { throw "OIDC bootstrap requires private repository '$repo'." }
            # GitHub's lookup ignores case, but Entra matches the OIDC subject exactly.
            if ($current['owner'] -and $current['owner']['login']) {
                if ($current['owner']['login'] -ine $inputOrganization) { throw "Repository '$repo' no longer belongs to '$inputOrganization'." }
                $cfg.organization = [string]$current['owner']['login']
            }
            if ($current['name']) {
                $canonicalRepo = [string]$current['name']
                if ($canonicalRepo -cne $repo) {
                    $prefix = [regex]::Escape("$inputOrganization/$repo/")
                    $cfg.selectedWorkflows = @($cfg.selectedWorkflows -ireplace "^$prefix", "$inputOrganization/$canonicalRepo/")
                    $cfg.selectedRepositories[$i] = $canonicalRepo
                    $repo = $canonicalRepo
                }
            }
            $path = "repos/$($cfg.organization)/$repo"
            if ($hadLiveApplyIdentity -and ($cfg.organization -cne $savedOrg -or $repo -cnotin $priorOidcRepos)) {
                foreach ($applyEnv in $applyEnvironments) {
                    $envObj = Get-RepoObject "$path/environments/$applyEnv"
                    if ($null -eq $envObj -or -not (@($envObj['protection_rules'] ?? @()) | Where-Object {
                            $_['type'] -eq 'required_reviewers' -and @($_['reviewers'] ?? @()).Count -gt 0
                        }) -or
                        ($applyEnv -in 'uat-apply', 'prd-apply' -and $null -eq $envObj['deployment_branch_policy'])) {
                        throw "Day-2 OIDC expansion to '$repo' requires '$applyEnv' environment protection with required reviewers (and branch policy on uat-apply/prd-apply) before extending Apply identity trust."
                    }
                }
            }
            if ($cfg.organization -cne $inputOrganization) {
                $prefix = [regex]::Escape("$inputOrganization/")
                $cfg.selectedWorkflows = @($cfg.selectedWorkflows -ireplace "^$prefix", "$($cfg.organization)/")
            }
            if ((Get-BootstrapTarget) -cne $inputTarget) {
                if (@($cfg.selectedRepositories | Sort-Object -Unique).Count -ne $cfg.selectedRepositories.Count) { throw 'bootstrapOidc requires unique selectedRepositories.' }
                Clear-AzureHandoff
                $effective = ''; $pinned = $false
                Save-Inputs
            }
        }
    }
    Write-StageBanner 3 'Guarded Azure Runner Stack Preview & Confirmed Apply'
    if ($azure) {
        $deploy = @{ SubscriptionId = $cfg.subscriptionId; ResourceGroupName = $cfg.resourceGroupName; StackName = $cfg.stackName
            Location = $cfg.location; Scope = $cfg.scope; RunnerMode = $cfg.runnerMode; ApprovedSupernet = $cfg.approvedSupernet }
        $fallback = ''
        if ($pinned) {
            $deploy.ParametersFile = $cfg.effectiveParametersFile
            $deploy.AllowOwnedVNet = [bool]$cfg.runnerVnetResourceId
        } else {
            if ($cfg.scope -eq 'sub' -and -not $rgParts) { throw 'Subscription scope requires rg-<prefix>-<workload>-<dev|uat|prd>-<region>.' }
            if ($cfg.createVNetAddressPrefix) { Assert-Required createRunnerSubnetPrefix, approvedSupernet }
            $id = $cfg.existingSubnetResourceId
            if ($id -or $cfg.existingVNetName) {
                $networkRg = $cfg.existingVNetResourceGroupName; $vnet = $cfg.existingVNetName; $subnet = $cfg.existingSubnetName
                if ($id -match $subnetPattern) {
                    if ($Matches[1] -ne $cfg.subscriptionId) { throw 'Existing subnet must be in subscriptionId.' }
                    $networkRg = $Matches[2]; $vnet = $Matches[3]; $subnet = $Matches[4]
                }
                if (-not $networkRg) { $networkRg = $cfg.resourceGroupName }
                if (-not $subnet) { $subnet = 'snet-runners-prd' }
                if (-not $id) { $id = "/subscriptions/$($cfg.subscriptionId)/resourceGroups/$networkRg/providers/Microsoft.Network/virtualNetworks/$vnet/subnets/$subnet" }
                $deploy.ExistingVNetResourceGroupName = $networkRg; $deploy.ExistingVNetName = $vnet; $deploy.ExistingSubnetName = $subnet
                $deploy.ParametersFile = New-BootstrapParameters existing "param runnerSubnetResourceId = '$id'"
            }
            if ($cfg.createVNetAddressPrefix) {
                $network = @('param createRunnerVnet = {', "  vnetAddressPrefix: '$($cfg.createVNetAddressPrefix)'", "  runnerSubnetPrefix: '$($cfg.createRunnerSubnetPrefix)'")
                if ($cfg.dnsServers.Count) { $network += @('  dnsServers: [') + @($cfg.dnsServers | ForEach-Object { "    '$_'" }) + '  ]' }
                if ($cfg.firewallNextHopIpAddress) { $network += "  firewallNextHopIpAddress: '$($cfg.firewallNextHopIpAddress)'" }
                $fallback = New-BootstrapParameters vnet ($network + '}')
                if ($deploy.ContainsKey('ParametersFile')) { $deploy.FallbackCreateVNetParametersFile = $fallback }
                else { $deploy.ParametersFile = $fallback; $deploy.AllowOwnedVNet = $true }
            }
            if (-not $deploy.ContainsKey('ParametersFile')) { throw 'Provide an existing subnet or createVNetAddressPrefix.' }
        }
        $invokeStack = $DeployStackInvoker ?? { param($Options) & (Join-Path $PSScriptRoot 'Deploy-GitHubRunnerStack.ps1') @Options }
        $preview = & $invokeStack $deploy
        $effective = $preview.effectiveParametersFile
        Write-Host "effectiveParametersFile=$effective; whatIfGuarded=$($preview.whatIfGuarded)"
        if (-not $preview.whatIfGuarded -or -not $effective) { throw 'Azure what-if did not return a guarded parameter selection.' }
        if ($script:pendingRepositories) { Write-Warning 'Azure apply deferred until pending private repositories are created.' }
        if (-not $script:pendingRepositories -and (Confirm-Action 'Confirm Azure Deployment Stack' "Apply Deployment Stack '$($cfg.stackName)' with denyDelete protection?")) {
            if ($fallback -and $deploy.ContainsKey('FallbackCreateVNetParametersFile') -and $effective -eq $fallback) {
                $deploy.AllowOwnedVNet = $true
                foreach ($name in 'ExistingVNetResourceGroupName', 'ExistingVNetName', 'ExistingSubnetName') { $deploy.Remove($name) }
            }
            $deploy.Remove('FallbackCreateVNetParametersFile')
            $deploy.ParametersFile = $effective; $deploy.Apply = $true; $deploy.DenySettingsMode = 'denyDelete'
            $apply = & $invokeStack $deploy
            foreach ($name in @('gitHubId', 'effectiveParametersFile', 'runnerVnetResourceId', 'runnerSubnetResourceId') + $oidcIdentityFields) { $cfg[$name] = $apply.$name }
            $cfg.oidcRepositories = @(if ($cfg.bootstrapOidc) { $cfg.selectedRepositories | Sort-Object -Unique })
            $script:azureHandoffCleared = $false
            Save-Inputs
            $applied = $true
            if ($cfg.runnerVnetResourceId) { Write-Host "VNet peerings (provisioning states): $((Invoke-BootstrapCli az @('network', 'vnet', 'show', '--ids', $cfg.runnerVnetResourceId, '--query', 'virtualNetworkPeerings[].provisioningState', '-o', 'tsv') -AllowFailure).Output)" }
            if ($cfg.privateDnsResourceGroup -and $cfg.privateDnsZoneName) { Write-Host "Private DNS VNet links: $((Invoke-BootstrapCli az (@('network', 'private-dns', 'link', 'vnet', 'list', '-g', $cfg.privateDnsResourceGroup, '-z', $cfg.privateDnsZoneName, '--query', '[].virtualNetwork.id', '-o', 'tsv') + $subscription) -AllowFailure).Output)" }
        } elseif ($Phase -eq 'All' -and (-not $pinned -or $effective -ne $cfg.effectiveParametersFile)) {
            $cfg.gitHubId = ''
            foreach ($name in $oidcIdentityFields) { $cfg[$name] = '' }
        }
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
    if ($smoke -and $cfg.smokeRepository -and $cfg.smokeWorkflowFile -and (Confirm-Action 'Confirm smoke workflow' 'Dispatch the private runner smoke workflow on main?')) {
        $repo = "github.com/$($cfg.organization)/$($cfg.smokeRepository)"
        $null = Invoke-BootstrapCli gh @('workflow', 'run', $cfg.smokeWorkflowFile, '--repo', $repo, '--ref', 'main')
        Write-Host "Dispatched. Find the run with: gh run list --repo $repo --workflow $($cfg.smokeWorkflowFile) --branch main; then gh run watch <run-id> --repo $repo"
        $applied = $true
    }
    $summary = [pscustomobject][ordered]@{
        Phase = $Phase; Mode = $(if ($applied) { 'Applied' } else { 'PreviewOnly' })
        Organization = "$($cfg.organization) (githubBusinessId=$($cfg.githubBusinessId))"
        'Azure Stack' = "$($cfg.stackName) ($($cfg.scope), effectiveParametersFile=$effective)"
        'Azure GitHubId Tag' = $(if ($cfg.gitHubId) { $cfg.gitHubId } else { '(pending Azure apply)' })
        'Plan OIDC Identity' = $(if ($cfg.planManagedIdentityClientId) { "clientId=$($cfg.planManagedIdentityClientId) (principalId=$($cfg.planManagedIdentityPrincipalId))" } else { '(pending Azure apply)' })
        'Apply OIDC Identity' = $(if ($cfg.applyManagedIdentityClientId) { "clientId=$($cfg.applyManagedIdentityClientId) (principalId=$($cfg.applyManagedIdentityPrincipalId))" } else { '(pending Azure apply)' })
        'Runner VNet / Subnet' = $(if ($cfg.runnerSubnetResourceId) { $cfg.runnerSubnetResourceId } else { '(pending Azure apply)' })
        'GitHub Runner Group' = "$($cfg.runnerGroupName) (groupId=$($cfg.runnerGroupId), networkConfigId=$($cfg.networkConfigurationId), runnerId=$($cfg.hostedRunnerId))"
        'Saved Inputs File' = $ConfigPath
    }
    Write-Host '--- BEGIN PRIVATE RUNNER BOOTSTRAP SUMMARY ---'
    foreach ($field in $summary.PSObject.Properties) { Write-Host ('{0,-21} : {1}' -f $field.Name, $field.Value) }
    Write-Host '--- END PRIVATE RUNNER BOOTSTRAP SUMMARY ---'
    $summary
} finally { $env:GH_TOKEN = $oldGhToken }
