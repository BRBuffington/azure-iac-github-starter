#Requires -Version 7.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$wizard = Join-Path $PSScriptRoot '../scripts/Start-RunnerBootstrap.ps1'
$configs = (Resolve-Path (Join-Path $PSScriptRoot '../configs')).Path
$stack = "bootstrap-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$inputs = Join-Path $configs "$stack.inputs.json"
$alternateInputs = Join-Path $configs "$stack.alternate.inputs.json"
$calls = [Collections.Generic.List[hashtable]]::new()
$choices = [Collections.Generic.List[string]]::new()
$sub = '00000000-0000-0000-0000-000000000103'
$tenant = '00000000-0000-0000-0000-000000000001'
$oidcIds = @{}
foreach ($tier in 'plan', 'apply') {
    foreach ($suffix in 'ClientId', 'PrincipalId') { $oidcIds["${tier}ManagedIdentity$suffix"] = [guid]::NewGuid().ToString() }
}
$networkRg = 'rg-coe-network-prd-eus'
$subnet = "/subscriptions/$sub/resourceGroups/$networkRg/providers/Microsoft.Network/virtualNetworks/vnet-spoke/subnets/snet-runners"
$fixture = @{
    bootstrapOidc = $false
    organization = 'contoso-org'; subscriptionId = $sub; resourceGroupName = 'rg-coe-runners-prd-eus'
    stackName = $stack; existingSubnetResourceId = $subnet; approvedSupernet = '10.240.0.0/16'
    createVNetAddressPrefix = '10.240.12.0/23'; createRunnerSubnetPrefix = '10.240.12.0/24'
    dnsServers = @('10.240.0.4', '10.240.0.5'); firewallNextHopIpAddress = '10.240.0.6'
    hubFirewallResourceGroup = $networkRg; hubFirewallPolicyName = 'hub-policy'
    privateDnsResourceGroup = $networkRg
    selectedRepositories = @('runner-check'); selectedWorkflows = @('contoso-org/runner-check/.github/workflows/smoke.yml@refs/heads/main')
    runnerGroupName = 'private-runners'; networkConfigurationName = 'private-net'; runnerName = 'private-linux'
    smokeRepository = 'runner-check'; smokeWorkflowFile = 'smoke.yml'; smokeAcrName = 'exampleregistry'
}
function Assert-True($Condition, $Message) { if (-not $Condition) { throw $Message } }
function Assert-Equal($Actual, $Expected, $Message) {
    if ($Actual -cne $Expected) { throw "${Message}: expected '$Expected', got '$Actual'." }
}
function Assert-Throws($Pattern, [scriptblock] $Action) {
    try { $null = & $Action } catch { if ($_.Exception.Message -like $Pattern) { return }; throw }
    throw "Expected error matching $Pattern."
}
function Assert-PromptParsing {
    $PromptReader = { $answer }
    foreach ($answer in 'true', 'Yes', 'y', '1', 'false', 'No', 'n', '0') {
        $expected = $answer -in 'true', 'yes', 'y', '1'
        $parsed = Read-DefaultPrompt 'Boolean' (-not $expected)
        Assert-True ($parsed -is [bool] -and $parsed -eq $expected) "Accepted boolean reply '$answer'"
    }
    $answer = 'maybe'
    Assert-Throws 'Expected y/n or true/false.' { Read-DefaultPrompt 'Boolean' $false }
    $answer = '10.240.0.4, 10.240.0.5,'
    $parsed = Read-DefaultPrompt 'DNS servers' @()
    Assert-True ($parsed -is [array]) 'DNS servers remain an array'
    Assert-Equal ($parsed -join ',') '10.240.0.4,10.240.0.5' 'DNS servers omit empty entries'
}
function Write-Fixture($Overrides = @{}) {
    $values = $fixture.Clone()
    foreach ($key in $Overrides.Keys) { $values[$key] = $Overrides[$key] }
    $values | ConvertTo-Json | Set-Content -LiteralPath $inputs
}
function Read-Fixture { Get-Content -LiteralPath $inputs -Raw | ConvertFrom-Json -AsHashtable }
function Get-Calls($Kind) { $calls | Where-Object Kind -EQ $Kind }

$cli = {
    param($Tool, $Arguments, $Body)
    $text = "$Tool $($Arguments -join ' ')"
    $calls.Add(@{ Kind = 'cli'; Text = $text; Body = $Body })
    $exitCode = 0
    $output = switch -Wildcard ($text) {
        'az version *' { "{`"azure-cli`":`"$($behavior.Version)`"}" }
        'az account show --subscription *--query tenantId -o tsv' { $tenant; break }
        'az account show *' { if ($behavior.NeedsLogin) { $exitCode = 1 } }
        'az login *' { }
        'az identity federated-credential list *' { if ($behavior['LiveApply'] -and $text -like '*--identity-name id-coe-runners-apply-prd-eus *') { $behavior.LiveApply } else { $exitCode = 1; 'ERROR: (ResourceNotFound) not found' } }
        'az network firewall policy rule-collection-group list *' { '[{"terminateTls":false}]' }
        'az network vnet show *' { 'Succeeded' }
        'az network private-dns link vnet list *' { 'linked' }
        'az acr show *' { $behavior.AcrAccess }
        'gh auth status *' { if ($behavior.NeedsRefresh) { $exitCode = 1 } }
        'gh auth refresh *' { }
        'gh auth token *' { 'offline-fixture-credential' }
        'gh api * -X *' { if ($text -like '* -X POST orgs/*/repos *') { $behavior.Repo = 'private' }; break }
        'gh api */rulesets?*' { "[[{`"name`":`"protect-default-branch`",`"enforcement`":`"$($behavior.RulesetEnforcement)`"}]]"; break }
        'gh api */environments/*' { $behavior.Environment; break }
        'gh api * repos/*' {
            if ($behavior.Repo -eq 'missing') { $exitCode = 1; 'gh: Not Found (HTTP 404)' }
            elseif ($behavior.Repo -eq 'forbidden') { $exitCode = 1; 'gh: Forbidden (HTTP 403)' }
            else {
                @{ visibility = $behavior.Repo; delete_branch_on_merge = $true } + $behavior.RepoMetadata |
                    ConvertTo-Json -Compress
            }
        }
        'gh workflow run *' { }
        'gh variable set *' { }
        default { throw "Unmocked invocation: $text" }
    }
    @{ ExitCode = $exitCode; Output = [string]$output }
}
$deploy = {
    param($Options)
    $calls.Add(@{ Kind = 'deploy'; Options = $Options.Clone() })
    if ($Options['Apply']) {
        return [pscustomobject]($oidcIds + @{
            gitHubId = 'example-ghid'; effectiveParametersFile = $Options.ParametersFile
            runnerVnetResourceId = 'example-vnet'; runnerSubnetResourceId = 'example-subnet'
        })
    }
    $effective = $behavior.PreviewParametersFile ?? $Options['FallbackCreateVNetParametersFile'] ?? $Options.ParametersFile
    [pscustomobject]@{ effectiveParametersFile = $effective; whatIfGuarded = $behavior.Guarded }
}
$sync = {
    param($Options)
    $calls.Add(@{ Kind = 'sync'; Options = $Options.Clone() })
    Assert-Equal $env:GH_TOKEN $behavior.ExpectedToken 'Token is available only in the wizard session'
    $result = if ($Options.Mode -eq 'ResolveOrg') {
        $id = if ($Options.Organization -eq 'example-replay-org') { '1004' } else { '1003' }
        @{ githubBusinessId = $id }
    } elseif (-not $Options['Apply']) { @{ plannedActions = @('ensure a private runner') } }
    else { @{ runnerGroupId = 42; networkConfigurationId = 'net-42'; hostedRunnerId = 73 } }
    $result | ConvertTo-Json -Depth 10
}
$behavior = @{ Version = '2.100.0'; AcrAccess = 'Disabled'; Repo = 'missing'; Guarded = $true; NeedsLogin = $false; NeedsRefresh = $false }
$behavior.RulesetEnforcement = 'active'
$behavior.RepoMetadata = @{}
$behavior.Environment = '{}'
$behavior.ExpectedToken = 'offline-fixture-credential'
$behavior.PreviewParametersFile = $null
$common = @{ ConfigPath = $inputs; CliInvoker = $cli; DeployStackInvoker = $deploy; SyncRunnerInvoker = $sync }
$oldToken = $env:GH_TOKEN
$oldFallbackToken = $env:GITHUB_TOKEN
$oldImport = $env:RUNNER_BOOTSTRAP_IMPORT_ONLY
$oldSyncImport = $env:SYNC_GH_RUNNER_IMPORT_ONLY
$oldBicepPath = $env:AZURE_BICEP_USE_BINARY_FROM_PATH
$env:GH_TOKEN = $null
$env:GITHUB_TOKEN = $null
$env:SYNC_GH_RUNNER_IMPORT_ONLY = $null
$tests = 0
try {
    # 1. Import without side effects; exercise parsers.
    $env:RUNNER_BOOTSTRAP_IMPORT_ONLY = 'true'
    . $wizard
    Assert-True (Get-Command Write-StageBanner) 'Helpers imported'
    Assert-True (-not (Test-Path $inputs)) 'Import does not write inputs'
    Assert-PromptParsing
    $env:RUNNER_BOOTSTRAP_IMPORT_ONLY = $null
    $org = & { $PSScriptRoot = Split-Path $wizard; & $SyncRunnerInvoker @{ Mode = 'ResolveOrg'; Organization = 'org'; ApiInvoker = { [pscustomobject]@{ id = 1003 } } } }
    Assert-Equal $org.githubBusinessId '1003' 'Default parses JSON'
    $tests++

    # 2. Interactive ResolveOrg only prompts for fields it uses; refresh and credentials stay separate.
    Write-Fixture
    $behavior.NeedsRefresh = $true
    $resolved = & $wizard @common -PromptReader {
        param($Label)
        $choices.Add($Label)
        if ($Label -like '1 All*') { '2' } elseif ($Label -like 'bootstrapRepositories*') { 'true' } else { '' }
    } -AutoApprove
    Assert-Equal $resolved.Phase 'ResolveOrg' 'Interactive phase selection'
    Assert-Equal (Read-Fixture).githubBusinessId '1003' 'Resolved ID persisted'
    Assert-True (Read-Fixture).bootstrapRepositories 'Repository bootstrap opt-in persisted'
    Assert-True (-not ($choices -match '^subscriptionId')) 'No Azure inputs in ResolveOrg'
    $repoWrites = @((Get-Calls cli) | Where-Object Text -Like '* -X *')
    Assert-Equal $repoWrites.Count 11 'Create, patch, eight environments, and one ruleset'
    Assert-True (($repoWrites[0].Body | ConvertFrom-Json).private) 'Repo creation is private'
    Assert-Equal (($repoWrites[-1].Body | ConvertFrom-Json).conditions.ref_name.include -join '') '~DEFAULT_BRANCH' 'Ruleset targets default branch'
    Assert-True (@((Get-Calls cli) | Where-Object Text -Like 'gh auth refresh*').Count -eq 1) 'Interactive refresh offered'
    Assert-True (-not $env:GH_TOKEN) 'Restored environment after token use'
    Assert-True ((Get-Content $inputs -Raw) -notmatch 'offline-fixture-credential') 'Token was not persisted'
    $behavior.NeedsRefresh = $false
    $tests++

    # 3. Preview always wins over AutoApprove; compile all generated existing/fallback scope pairs.
    $calls.Clear()
    $behavior.Repo = 'private'
    Write-Fixture @{ resourceGroupName = 'rg-coe-customrunners-dev-eus'; scope = 'sub' }
    $preview = & $wizard @common -Phase All -NonInteractive -PreviewOnly -AutoApprove -BootstrapRepositories -BootstrapOidc
    Assert-Equal $preview.Mode 'PreviewOnly' 'Preview summary'
    Assert-Equal $preview.PSObject.Properties.Name.Count 10 'Summary field count'
    Assert-Equal @(Get-Calls deploy).Count 1 'Only one guarded Azure preview'
    Assert-True ((Get-Calls deploy).Options.FallbackCreateVNetParametersFile -like '*.sub.bicepparam') 'Fallback matches sub scope'
    Assert-Equal (Get-Calls deploy).Options.ExistingVNetResourceGroupName $networkRg 'Explicit subnet ID supplies parent probe scope'
    Assert-Equal @(Get-Calls sync).Count 1 'Only ResolveOrg while GitHubId is pending'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Match ' -X |^gh workflow run').Count 0 'Preview performs no writes'
    $params = @(Get-ChildItem -LiteralPath $configs -Filter "bootstrap-$stack-*.bicepparam")
    Assert-Equal $params.Count 4 'Generated both modes at both scopes'
    $env:AZURE_BICEP_USE_BINARY_FROM_PATH = 'false'
    foreach ($file in $params) {
        $built = az bicep build-params --file $file.FullName --stdout --only-show-errors
        Assert-Equal $LASTEXITCODE 0 "az bicep build-params $($file.Name)"
        $compiled = $built | ConvertFrom-Json -AsHashtable
        if ($compiled.ContainsKey('parametersJson')) { $compiled = $compiled.parametersJson | ConvertFrom-Json -AsHashtable }
        Assert-Equal $compiled.parameters.workloadName.value 'customrunners' 'Compiler preserves workload name'
        Assert-Equal $compiled.parameters.environmentName.value 'dev' 'Compiler preserves environment name'
        Assert-Equal $compiled.parameters.governanceTags.value.Environment 'Dev' 'Governance tag matches the environment'
        Assert-Equal $compiled.parameters.apnHosted.value.githubBusinessId '1003' 'Compiler preserves business ID'
        Assert-Equal ($compiled.parameters.workflowOidc.value.repositories -join ',') 'runner-check' 'OIDC repository scope compiles'
        if ($file.Name -like '*-existing*') { Assert-Equal $compiled.parameters.runnerSubnetResourceId.value $subnet 'Compiler preserves subnet ID' }
        else { Assert-Equal $compiled.parameters.createRunnerVnet.value.dnsServers.Count 2 'Compiler preserves DNS servers' }
        Write-Output "Compiled $($file.Name)"
    }
    $tests++

    # 4. Apply the guarded selection and replay the pin.
    $calls.Clear()
    $applied = & $wizard @common -Phase All -NonInteractive -AutoApprove
    $deploys = @(Get-Calls deploy)
    $syncs = @(Get-Calls sync)
    $saved = Read-Fixture
    Assert-Equal $applied.Mode 'Applied' 'Applied summary'
    Assert-Equal $deploys.Count 2 'Preview then apply'
    Assert-Equal $deploys[1].Options.ParametersFile $deploys[0].Options.FallbackCreateVNetParametersFile 'Apply cannot reselect fallback'
    Assert-True ($deploys[1].Options.AllowOwnedVNet -and -not $deploys[1].Options.ContainsKey('ExistingVNetName')) 'Fallback owns the VNet'
    Assert-Equal $deploys[1].Options.DenySettingsMode 'denyDelete' 'Apply deny mode'
    Assert-Equal $syncs[0].Options.NetworkSettingsId 'example-ghid' 'Sync receives Azure ID'
    Assert-True $syncs[1].Options.Apply 'Sync applies after preview'
    Assert-Equal $saved.hostedRunnerId 73 'Sync IDs persisted'
    Assert-Equal $saved.tenantId $tenant 'Subscription tenant persisted'
    Assert-Equal ($saved.oidcRepositories -join ',') 'runner-check' 'Applied OIDC scope persisted'
    foreach ($name in $oidcIds.Keys) { Assert-Equal $saved[$name] $oidcIds[$name] "Persists $name" }
    $vars = @((Get-Calls cli) | Where-Object Text -Like 'gh variable set *')
    Assert-Equal $vars.Count 12 'Repo and environment variables'
    Assert-Equal ($vars | Where-Object Text -Like '* RUNNER_LABELS *').Body '["private-linux"]' 'Runner labels are JSON'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'gh workflow run *--ref main').Count 1 'Dispatch requests main'
    $calls.Clear()
    $null = & $wizard @common -Phase AzureStack -NonInteractive
    Assert-Equal (Get-Calls deploy).Options.ParametersFile $saved.effectiveParametersFile 'Replay uses pin'
    Assert-True ((Get-Calls deploy).Options.AllowOwnedVNet) 'Replay keeps VNet ownership'
    Assert-True (-not (Get-Calls deploy).Options.ContainsKey('FallbackCreateVNetParametersFile')) 'Replay skips fallback'
    $tests++

    # 5. Declining a confirmation, or a failed guard, blocks Azure action.
    $calls.Clear()
    $declined = & $wizard @common -Phase AzureStack -NonInteractive -ConfirmInvoker { $false }
    Assert-Equal $declined.Mode 'PreviewOnly' 'Declining an apply never claims Applied'
    $behavior.Guarded = $false
    Assert-Throws '*did not return a guarded*' { & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove }
    Assert-True (-not ((Get-Calls deploy).Options | Where-Object { $_['Apply'] })) 'Blocked Azure applies'
    $behavior.Guarded = $true
    $tests++

    # 6. Only a matching pin permits sync after declining Azure apply.
    $behavior.Repo = 'private'
    $calls.Clear()
    $null = & $wizard @common -Phase All -NonInteractive -PreviewOnly
    Assert-Equal (Get-Calls sync).Options.NetworkSettingsId $saved.gitHubId 'Matching pin allows sync preview'
    Assert-True (-not (Get-Calls sync).Options['Apply']) 'Preview does not apply sync'
    $calls.Clear()
    $behavior.PreviewParametersFile = $saved.effectiveParametersFile -replace '-vnet\.', '-existing.'
    $declined = & $wizard @common -Phase All -NonInteractive -ConfirmInvoker { $false }
    Assert-Equal @(Get-Calls deploy).Count 1 'Preview only'
    Assert-Equal @(Get-Calls sync).Count 0 'Mismatched pin blocks sync'
    Assert-Equal $declined.'Azure GitHubId Tag' '(pending Azure apply)' 'No stale ID in summary'
    $behavior.PreviewParametersFile = $null
    $tests++

    # 7. Azure sign-in and RG replay to a new subscription.
    Write-Fixture @{ scope = 'rg'; githubBusinessId = '1003'; existingSubnetResourceId = ''; existingVNetName = 'vnet-spoke'
        gitHubId = $saved.gitHubId; effectiveParametersFile = $saved.effectiveParametersFile -replace '\.sub\.', '.' }
    $behavior.Version = '2.75.9'
    Assert-Throws '*2.76.0*' { & $wizard @common -Phase AzureStack -NonInteractive }
    $behavior.Version = '2.76.0'
    $behavior.NeedsLogin = $true
    Assert-Throws '*sign-in*' { & $wizard @common -Phase AzureStack -NonInteractive }
    $calls.Clear()
    $newSub = $sub -replace '103$', '104'
    $null = & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader {
        param($Label)
        if ($Label -like 'Tenant ID*') { '00000000-0000-0000-0000-000000000001' }
        elseif ($Label -like 'subscriptionId *') { $newSub }
    }
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'az login --use-device-code --tenant *').Count 1 'Device-code sign-in'
    $target = Read-Fixture
    Assert-Equal "$($target.effectiveParametersFile)|$($target.gitHubId)" '|' 'Target change clears pin and ID'
    $file = (Get-Calls deploy).Options.ParametersFile
    Assert-True ($file -like '*-existing.bicepparam' -and (Get-Content -LiteralPath $file -Raw).Contains("/subscriptions/$newSub/")) 'New subscription in RG parameters'
    $behavior.NeedsLogin = $false
    $tests++

    # 8. Missing handoff, malformed inputs, and unsupported JSON fields fail closed.
    Write-Fixture
    Assert-Throws '*ResolveOrg first*' { & $wizard @common -Phase AzureStack -NonInteractive }
    Assert-Throws '*gitHubId is required*' { & $wizard @common -Phase GitHubSync -NonInteractive }
    Write-Fixture @{ githubBusinessId = '1003'; approvedSupernet = '10.240.300.0/16' }
    Assert-Throws '*Invalid IPv4*' { & $wizard @common -Phase AzureStack -NonInteractive }
    Write-Fixture @{ githubBusinessId = '1003'; subscriptionId = "prefix-$sub-suffix" }
    Assert-Throws 'Invalid subscriptionId*' { & $wizard @common -Phase AzureStack -NonInteractive }
    Write-Fixture @{ unknownField = 'not-an-input' }
    Assert-Throws '*unknown field*' { & $wizard @common -Phase ResolveOrg -NonInteractive }
    $tests++

    # 9. ResolveOrg refreshes a saved ID; existing guardrails are not rewritten.
    Write-Fixture @{ githubBusinessId = '9999'; bootstrapRepositories = $true; gitHubId = 'stale-ghid'; effectiveParametersFile = 'stale.bicepparam' }
    $behavior.Repo = 'private'
    $calls.Clear()
    $null = & $wizard @common -Phase ResolveOrg -NonInteractive -AutoApprove
    $resolved = Read-Fixture
    Assert-Equal $resolved.githubBusinessId '1003' 'ResolveOrg refreshes the ID for an unchanged organization'
    Assert-True ($resolved.gitHubId -ceq '' -and $resolved.effectiveParametersFile -ceq '') 'ResolveOrg clears the stale Azure ID and pin'
    Assert-True ($resolved.bootstrapRepositories -is [bool]) 'Repository bootstrap setting stays a JSON boolean'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like '* -X *').Count 0 'Do not write existing guardrails'
    $behavior.RulesetEnforcement = 'disabled'
    Assert-Throws '*not active*' { & $wizard @common -Phase ResolveOrg -NonInteractive -AutoApprove }
    $behavior.RulesetEnforcement = 'active'
    $behavior.Repo = 'public'
    Assert-Throws '*non-private repository*' { & $wizard @common -Phase ResolveOrg -NonInteractive -AutoApprove }
    $behavior.Repo = 'forbidden'
    Assert-Throws '*could not read*' { & $wizard @common -Phase ResolveOrg -NonInteractive -AutoApprove }
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like '* -X *').Count 0 'Guardrail failures cause no writes'
    $tests++

    # 10. A public ACR cannot trigger a smoke run; confirm controls dispatch.
    Write-Fixture
    $behavior.AcrAccess = 'Enabled'
    $calls.Clear()
    Assert-Throws '*publicNetworkAccess*' { & $wizard @common -Phase SmokeVerify -NonInteractive -AutoApprove }
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'gh workflow run *').Count 0 'Public ACR blocks dispatch'
    $behavior.AcrAccess = 'Disabled'
    $null = & $wizard @common -Phase SmokeVerify -NonInteractive -ConfirmInvoker { $true }
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'gh workflow run *').Count 1 'Confirmed smoke dispatch'
    Assert-True ((Get-Content -LiteralPath $wizard -Raw) -notmatch 'Local Azure apply is disabled') 'Native Day-0 confirmed apply path remains wired to Deploy-GitHubRunnerStack.ps1'
    $tests++

    # 11. GitHub-only preview and apply.
    Write-Fixture @{ githubBusinessId = '1003'; gitHubId = 'example-ghid' }
    $calls.Clear()
    $behavior.Repo = 'missing'
    $preview = & $wizard @common -Phase GitHubSync -NonInteractive -PreviewOnly -BootstrapRepositories
    Assert-Equal $preview.Mode 'PreviewOnly' 'Missing repository preview'
    Assert-Equal @(Get-Calls sync).Count 0 'No Ensure for missing repositories'
    $null = & $wizard @common -Phase GitHubSync -NonInteractive -AutoApprove
    Assert-Equal (Read-Fixture).hostedRunnerId 73 'Standalone sync applied'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'az *').Count 0 'No Azure CLI'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'gh workflow run *').Count 0 'No smoke dispatch'
    $tests++

    # 12. Changing the organization invalidates the pin.
    Write-Fixture @{
        resourceGroupName = $saved.resourceGroupName; scope = $saved.scope; createVNetAddressPrefix = ''
        githubBusinessId = $saved.githubBusinessId; gitHubId = $saved.gitHubId; effectiveParametersFile = $saved.effectiveParametersFile
    }
    $calls.Clear()
    $null = & $wizard @common -Phase All -PreviewOnly -PromptReader {
        param($Label)
        if ($Label -like 'organization *') { 'example-replay-org' }
        elseif ($Label -like 'selectedWorkflows *') { 'example-replay-org/runner-check/.github/workflows/smoke.yml@refs/heads/main' }
        else { '' }
    }
    $syncs = @(Get-Calls sync)
    Assert-Equal $syncs.Count 1 'No sync with a stale Azure ID'
    Assert-Equal $syncs[0].Options.Mode 'ResolveOrg' 'Resolve only'
    Assert-Equal $syncs[0].Options.Organization 'example-replay-org' 'Resolve the new org'
    $updated = Read-Fixture
    Assert-Equal $updated.githubBusinessId '1004' 'New org ID saved'
    Assert-Equal $updated.gitHubId '' 'Org change clears Azure ID'
    Assert-Equal $updated.effectiveParametersFile '' 'Org change clears pin'
    $generated = (Get-Calls deploy).Options.ParametersFile
    Assert-True ($generated -ne $saved.effectiveParametersFile) 'Replay does not reuse the old pin'
    $base = $generated -replace '\.sub\.bicepparam$', '.bicepparam'
    Assert-True ((Get-Content -LiteralPath $base -Raw) -match "githubBusinessId: '1004'") 'Regenerated parameters use the new organization ID'
    $tests++

    # 13. GITHUB_TOKEN alone is forwarded to the sync invoker and is not retained as GH_TOKEN.
    Write-Fixture @{ githubBusinessId = '1003'; gitHubId = 'example-ghid' }
    $calls.Clear()
    $env:GH_TOKEN = $null
    $env:GITHUB_TOKEN = 'env-github-token'
    $behavior.ExpectedToken = 'env-github-token'
    $null = & $wizard @common -Phase GitHubSync -NonInteractive -PreviewOnly
    Assert-Equal @(Get-Calls sync).Count 1 'Sync invoker observed the forwarded token'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'gh auth token *').Count 0 'No CLI token lookup if GITHUB_TOKEN is set'
    Assert-True ($null -eq $env:GH_TOKEN) 'Restored absent GH_TOKEN after forwarding'
    $env:GITHUB_TOKEN = $null
    $behavior.ExpectedToken = 'offline-fixture-credential'
    $tests++

    # 14. Separate input files with an otherwise identical target do not overwrite each other's parameters.
    Write-Fixture @{ scope = 'rg'; githubBusinessId = '1003'; resourceGroupName = 'rg-coe-shared-prd-eus'; createVNetAddressPrefix = '' }
    Copy-Item -LiteralPath $inputs -Destination $alternateInputs
    $alternate = $common.Clone()
    $alternate.ConfigPath = $alternateInputs
    $calls.Clear()
    $null = & $wizard @common -Phase AzureStack -NonInteractive -PreviewOnly
    $null = & $wizard @alternate -Phase AzureStack -NonInteractive -PreviewOnly
    $deploys = @(Get-Calls deploy)
    $firstFile = $deploys[0].Options.ParametersFile
    $secondFile = $deploys[1].Options.ParametersFile
    $pattern = "^bootstrap-$([regex]::Escape($stack))-[0-9a-f]{8}-existing\.bicepparam$"
    foreach ($path in $firstFile, $secondFile) {
        Assert-True ((Split-Path -Leaf $path) -cmatch $pattern) 'Filename includes an eight-hex target hash'
        Assert-True (Test-Path -LiteralPath $path -PathType Leaf) 'Generated parameter file exists'
    }
    Assert-True ($firstFile -ne $secondFile) 'Different input file paths produce different parameter filenames'
    $tests++

    # 15. Standalone ResolveOrg leaves old workflow selections for GitHubSync to update.
    $saved | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $inputs
    $resolved = & $wizard @common -Phase ResolveOrg -PreviewOnly -PromptReader {
        param($Label)
        if ($Label -like 'organization *') { 'example-replay-org' } else { '' }
    }
    $updated = Read-Fixture
    Assert-Equal $resolved.Phase 'ResolveOrg' 'Standalone resolution succeeds with old workflows'
    Assert-Equal $updated.githubBusinessId $saved.githubBusinessId 'Org preview preserves the live OIDC receipt'
    Assert-Equal ($updated.selectedWorkflows -join ',') ($saved.selectedWorkflows -join ',') 'Old workflow selections remain'
    $tests++

    # 16. Changing only the business ID on a pinned AzureStack replay clears the handoff.
    $saved | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $inputs
    Assert-True (Test-Path -LiteralPath $saved.effectiveParametersFile -PathType Leaf) 'Replay starts with an existing pin'
    $calls.Clear()
    $choices.Clear()
    $null = & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader {
        param($Label)
        $choices.Add($Label)
        if ($Label -like 'githubBusinessId *') { '1005' } else { '' }
    }
    $updated = Read-Fixture
    Assert-Equal ($updated.oidcRepositories -join ',') 'runner-check' 'Retarget preview preserves the live OIDC receipt'
    Assert-True ($choices -match '^existingSubnetResourceId ') 'Business ID change re-prompts for networking'
    $base = (Get-Calls deploy).Options.ParametersFile -replace '\.sub\.bicepparam$', '.bicepparam'
    Assert-True ((Get-Content -LiteralPath $base -Raw) -match "githubBusinessId: '1005'") 'Regenerated parameters use the new business ID'
    $tests++

    # 17. SmokeVerify can dispatch without Azure CLI.
    Write-Fixture @{ smokeAcrName = '' }
    $calls.Clear()
    $null = & $wizard @common -Phase SmokeVerify -NonInteractive -AutoApprove
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'az *').Count 0 'ACR-free smoke needs no Azure CLI'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'gh workflow run *--ref main').Count 1 'ACR-free smoke dispatched'
    $tests++

    $live = $saved.Clone()
    $live.selectedRepositories = @('runner-check', 'new-app')
    $calls.Clear()
    $behavior.Repo = 'private'; $behavior.LiveApply = ('[{"name":"gh-current","subject":"repo:' + $fixture.organization + '/runner-check:environment:dev-pilot-apply"}]')
    Write-Fixture @{ bootstrapOidc = $true; githubBusinessId = '1003'; selectedRepositories = $live.selectedRepositories }
    Assert-Throws "*expansion to 'new-app' requires 'dev-pilot-apply' environment protection*" { & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove }
    $behavior.Remove('LiveApply')
    $live | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $inputs
    Assert-Throws '*rerun -Phase AzureStack*' { & $wizard @common -Phase GitHubSync -NonInteractive -AutoApprove }
    $behavior.Repo = 'public'
    Assert-Throws "OIDC bootstrap requires private repository '*" { & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove }
    $behavior.Repo = 'private'
    Assert-Throws "*requires 'dev-pilot-apply' environment protection*" { & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove }
    $behavior.Environment = '{"protection_rules":[{"type":"wait_timer","wait_timer":5}],"deployment_branch_policy":{}}'
    Assert-Throws "*requires 'dev-pilot-apply' environment protection*" { & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove }
    $behavior.Environment = '{"protection_rules":[{"type":"required_reviewers","reviewers":[]}],"deployment_branch_policy":{}}'
    Assert-Throws "*requires 'dev-pilot-apply' environment protection*" { & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove }
    $behavior.Environment = '{"protection_rules":[{"type":"required_reviewers","reviewers":[{"type":"User","reviewer":{"id":1}}]}]}'
    Assert-Throws "*requires 'uat-apply' environment protection*" { & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove }
    Assert-Equal @(Get-Calls deploy).Count 0 'Blocked expansion never reaches Azure preview'
    Assert-Equal ((Read-Fixture).oidcRepositories -join ',') 'runner-check' 'Failure preserves last applied scope'
    $behavior.Environment = $behavior.Environment | ConvertFrom-Json -AsHashtable
    $behavior.Environment['deployment_branch_policy'] = @{}
    $behavior.Environment = $behavior.Environment | ConvertTo-Json -Depth 6 -Compress
    $null = & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove
    Assert-Equal ((Read-Fixture).oidcRepositories -join ',') 'new-app,runner-check' 'Protected expansion binds the sorted repo set'
    $live.bootstrapOidc = $false
    $live | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $inputs
    Assert-Throws 'Refusing to disable bootstrapOidc*' { & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove }
    $tests++

    $calls.Clear()
    $behavior.Repo = 'missing'
    Write-Fixture @{ bootstrapOidc = $true }
    $null = & $wizard @common -Phase All -NonInteractive -BootstrapRepositories -ConfirmInvoker { param($Title) $Title -ne 'Confirm repository guardrails' }
    Assert-Equal @(Get-Calls deploy).Count 1 'Declined repo creation only previews Azure'
    Assert-True (-not (Get-Calls deploy).Options['Apply']) 'Pending repo cannot be federated'
    $calls.Clear()
    $null = & $wizard @common -Phase All -NonInteractive -BootstrapRepositories -AutoApprove
    $repoCreates = @(Get-Calls cli | Where-Object Text -Like 'gh api * -X POST orgs/*/repos *')
    Assert-Equal $repoCreates.Count 1 'Create the repo once'
    Assert-True ($calls.IndexOf($repoCreates[0]) -lt $calls.IndexOf(@(Get-Calls deploy)[0])) 'Repo creation precedes Azure preview'
    $tests++

    $pin = (Read-Fixture).effectiveParametersFile
    $base = $pin -replace '\.sub\.bicepparam$', '.bicepparam'
    (Get-Content -LiteralPath $base -Raw) -replace "(?m)^param workflowOidc = \{[\s\S]*?^}\r?\n", '' |
        Set-Content -LiteralPath $base
    $calls.Clear()
    $null = & $wizard @common -Phase AzureStack -NonInteractive -PreviewOnly
    Assert-True ((Get-Calls deploy).Options.ContainsKey('FallbackCreateVNetParametersFile')) 'A pre-OIDC pin is not reused'
    $tests++

    # GitHub's canonical casing must replace a differently cased OIDC parameter pin.
    Write-Fixture @{ bootstrapOidc = $true; githubBusinessId = '1003' }
    $null = & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove
    $lowercasePin = (Read-Fixture).effectiveParametersFile
    $behavior.RepoMetadata = @{ owner = @{ login = 'Contoso-Org' }; name = 'Runner-Check' }
    $calls.Clear()
    $null = & $wizard @common -Phase AzureStack -NonInteractive -PreviewOnly
    $canonicalPin = (Get-Calls deploy).Options.ParametersFile
    Assert-True ($canonicalPin -cne $lowercasePin) 'A case-only change invalidates the old pin'
    Assert-Equal ((Read-Fixture).oidcRepositories -join ',') 'runner-check' 'Preview keeps the last applied trust scope'

    $built = az bicep build-params --file $canonicalPin --stdout --only-show-errors
    Assert-Equal $LASTEXITCODE 0 'Compile canonical OIDC parameters'
    $compiled = $built | ConvertFrom-Json -AsHashtable
    if ($compiled.ContainsKey('parametersJson')) { $compiled = $compiled.parametersJson | ConvertFrom-Json -AsHashtable }
    Assert-Equal $compiled.parameters.workflowOidc.value.githubOrganization 'Contoso-Org' 'OIDC uses the exact GitHub owner login'
    Assert-Equal ($compiled.parameters.workflowOidc.value.repositories -join ',') 'Runner-Check' 'OIDC uses the exact GitHub repository name'

    $calls.Clear()
    $null = & $wizard @common -Phase All -NonInteractive -AutoApprove
    $canonical = Read-Fixture
    Assert-Equal $canonical.organization 'Contoso-Org' 'Save canonical organization'
    Assert-Equal ($canonical.selectedRepositories -join ',') 'Runner-Check' 'Save canonical repository selection'
    Assert-Equal ($canonical.oidcRepositories -join ',') 'Runner-Check' 'Save canonical applied OIDC scope'
    $workflow = 'Contoso-Org/Runner-Check/.github/workflows/smoke.yml@refs/heads/main'
    Assert-Equal ($canonical.selectedWorkflows -join ',') $workflow 'Save canonical workflow prefix without changing the ref'
    Assert-Equal (@(Get-Calls sync)[0].Options.selectedWorkflows -join ',') $workflow 'Sync receives the canonical workflow prefix'
    $calls.Clear()
    $null = & $wizard @common -Phase AzureStack -NonInteractive -PreviewOnly
    Assert-Equal (Get-Calls deploy).Options.ParametersFile $canonical.effectiveParametersFile 'Replay uses the canonical pin'
    $tests++
} finally {
    $env:RUNNER_BOOTSTRAP_IMPORT_ONLY = $oldImport
    $env:SYNC_GH_RUNNER_IMPORT_ONLY = $oldSyncImport
    $env:GH_TOKEN = $oldToken
    $env:GITHUB_TOKEN = $oldFallbackToken
    $env:AZURE_BICEP_USE_BINARY_FROM_PATH = $oldBicepPath
    if (Test-Path -LiteralPath $inputs) { Remove-Item -LiteralPath $inputs }
    if (Test-Path -LiteralPath $alternateInputs) { Remove-Item -LiteralPath $alternateInputs }
    Get-ChildItem -LiteralPath $configs -Filter "bootstrap-$stack-*.bicepparam" | Remove-Item
}
Write-Output "All $tests Start-RunnerBootstrap.ps1 cases passed (5 Bicep parameter compiles)."
