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
$networkRg = 'rg-coe-network-prd-eus'
$subnet = "/subscriptions/$sub/resourceGroups/$networkRg/providers/Microsoft.Network/virtualNetworks/vnet-spoke/subnets/snet-runners"
$fixture = @{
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
        'az account show *' { if ($behavior.NeedsLogin) { $exitCode = 1 } }
        'az login *' { }
        'az network firewall policy rule-collection-group list *' { '[{"terminateTls":false}]' }
        'az network vnet show *' { 'Succeeded' }
        'az network private-dns link vnet list *' { 'linked' }
        'az acr show *' { $behavior.AcrAccess }
        'gh auth status *' { if ($behavior.NeedsRefresh) { $exitCode = 1 } }
        'gh auth refresh *' { }
        'gh auth token *' { 'offline-fixture-credential' }
        'gh api * -X *' { break }
        'gh api */rulesets?*' { '[[{"name":"protect-default-branch"}]]'; break }
        'gh api */environments/*' { '{}'; break }
        'gh api * repos/*' {
            if ($behavior.Repo -eq 'missing') { $exitCode = 1; 'gh: Not Found (HTTP 404)' }
            elseif ($behavior.Repo -eq 'forbidden') { $exitCode = 1; 'gh: Forbidden (HTTP 403)' }
            else { "{`"visibility`":`"$($behavior.Repo)`",`"delete_branch_on_merge`":true}" }
        }
        'gh workflow run *' { }
        default { throw "Unmocked invocation: $text" }
    }
    @{ ExitCode = $exitCode; Output = [string]$output }
}
$deploy = {
    param($Options)
    $calls.Add(@{ Kind = 'deploy'; Options = $Options.Clone() })
    if ($Options['Apply']) {
        return [pscustomobject]@{
            gitHubId = 'example-ghid'; effectiveParametersFile = $Options.ParametersFile
            runnerVnetResourceId = 'example-vnet'; runnerSubnetResourceId = 'example-subnet'
        }
    }
    $effective = $behavior.PreviewParametersFile ?? $Options['FallbackCreateVNetParametersFile'] ?? $Options.ParametersFile
    [pscustomobject]@{ effectiveParametersFile = $effective; whatIfGuarded = $behavior.Guarded }
}
$sync = {
    param($Options)
    $calls.Add(@{ Kind = 'sync'; Options = $Options.Clone() })
    Assert-Equal $env:GH_TOKEN $behavior.ExpectedToken 'Token is available only in the wizard session'
    if ($Options.Mode -eq 'ResolveOrg') {
        $id = if ($Options.Organization -eq 'example-replay-org') { '1004' } else { '1003' }
        return [pscustomobject]@{ githubBusinessId = $id }
    }
    if (-not $Options['Apply']) { return [pscustomobject]@{ plannedActions = @('ensure a private runner') } }
    [pscustomobject]@{ runnerGroupId = 42; networkConfigurationId = 'net-42'; hostedRunnerId = 73 }
}
$behavior = @{ Version = '2.100.0'; AcrAccess = 'Disabled'; Repo = 'missing'; Guarded = $true; NeedsLogin = $false; NeedsRefresh = $false }
$behavior.ExpectedToken = 'offline-fixture-credential'
$behavior.PreviewParametersFile = $null
$common = @{ ConfigPath = $inputs; CliInvoker = $cli; DeployStackInvoker = $deploy; SyncRunnerInvoker = $sync }
$oldToken = $env:GH_TOKEN
$oldFallbackToken = $env:GITHUB_TOKEN
$oldImport = $env:RUNNER_BOOTSTRAP_IMPORT_ONLY
$oldBicepPath = $env:AZURE_BICEP_USE_BINARY_FROM_PATH
$env:GH_TOKEN = $null
$env:GITHUB_TOKEN = $null
$tests = 0
try {
    # 1. Import seam does not trigger prompts, auth, or writes; test prompt parsing in isolation.
    $env:RUNNER_BOOTSTRAP_IMPORT_ONLY = 'true'
    . $wizard
    Assert-True (Get-Command Write-StageBanner) 'Import exposes the helper functions'
    Assert-True (-not (Test-Path $inputs)) 'Import performs no work'
    Assert-PromptParsing
    $env:RUNNER_BOOTSTRAP_IMPORT_ONLY = $null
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
    Assert-Equal $repoWrites.Count 6 'Create, patch, three environments, and one ruleset'
    Assert-True (($repoWrites[0].Body | ConvertFrom-Json).private) 'Repo creation is private'
    Assert-Equal (($repoWrites[-1].Body | ConvertFrom-Json).conditions.ref_name.include -join '') '~DEFAULT_BRANCH' 'Ruleset targets default branch'
    Assert-True (@((Get-Calls cli) | Where-Object Text -Like 'gh auth refresh*').Count -eq 1) 'Interactive refresh offered'
    Assert-True (-not $env:GH_TOKEN) 'Restored environment after token use'
    Assert-True ((Get-Content $inputs -Raw) -notmatch 'offline-fixture-credential') 'Token was not persisted'
    $behavior.NeedsRefresh = $false
    $tests++

    # 3. Preview always wins over AutoApprove; compile all generated existing/fallback scope pairs.
    $calls.Clear()
    Write-Fixture @{ resourceGroupName = 'rg-coe-customrunners-dev-eus'; scope = 'sub' }
    $preview = & $wizard @common -Phase All -NonInteractive -PreviewOnly -AutoApprove -BootstrapRepositories
    Assert-Equal $preview.Mode 'PreviewOnly' 'Preview summary'
    Assert-Equal $preview.PSObject.Properties.Name.Count 8 'Summary field count'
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
        if ($file.Name -like '*-existing*') { Assert-Equal $compiled.parameters.runnerSubnetResourceId.value $subnet 'Compiler preserves subnet ID' }
        else { Assert-Equal $compiled.parameters.createRunnerVnet.value.dnsServers.Count 2 'Compiler preserves DNS servers' }
        Write-Output "Compiled $($file.Name)"
    }
    $tests++

    # 4. Approved mock apply reuses the guarded selection, then persists IDs for a pinned replay.
    $calls.Clear()
    $applied = & $wizard @common -Phase All -NonInteractive -AutoApprove
    $deploys = @(Get-Calls deploy)
    $syncs = @(Get-Calls sync)
    $saved = Read-Fixture
    Assert-Equal $applied.Mode 'Applied' 'Applied summary'
    Assert-Equal $deploys.Count 2 'Preview then apply'
    Assert-Equal $deploys[1].Options.ParametersFile $deploys[0].Options.FallbackCreateVNetParametersFile 'Apply cannot reselect fallback'
    Assert-True ($deploys[1].Options.AllowOwnedVNet -and -not $deploys[1].Options.ContainsKey('ExistingVNetName')) 'Fallback removes attach probe and enables ownership'
    Assert-Equal $deploys[1].Options.DenySettingsMode 'denyDelete' 'Apply deny mode'
    Assert-Equal $syncs[0].Options.NetworkSettingsId 'example-ghid' 'Sync preview takes direct Azure handoff'
    Assert-True $syncs[1].Options.Apply 'Sync application follows preview'
    Assert-Equal $saved.hostedRunnerId 73 'Sync IDs persisted'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'gh workflow run *--ref main').Count 1 'Dispatch requests main'
    $calls.Clear()
    $null = & $wizard @common -Phase AzureStack -NonInteractive
    Assert-Equal (Get-Calls deploy).Options.ParametersFile $saved.effectiveParametersFile 'Replay pinned to applied path'
    Assert-True ((Get-Calls deploy).Options.AllowOwnedVNet) 'Replay preserves owned-VNet opt-in'
    Assert-True (-not (Get-Calls deploy).Options.ContainsKey('FallbackCreateVNetParametersFile')) 'Replay does not probe fallback'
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

    # 6. A declined apply only permits All to preview sync when the preview matched the saved pin.
    $calls.Clear()
    $null = & $wizard @common -Phase All -NonInteractive -PreviewOnly
    Assert-Equal (Get-Calls sync).Options.NetworkSettingsId $saved.gitHubId 'Matching pin allows a runner sync preview'
    Assert-True (-not (Get-Calls sync).Options['Apply']) 'PreviewOnly prevents runner sync writes'
    $calls.Clear()
    $behavior.PreviewParametersFile = $saved.effectiveParametersFile -replace '-vnet\.', '-existing.'
    $declined = & $wizard @common -Phase All -NonInteractive -ConfirmInvoker { $false }
    Assert-Equal @(Get-Calls deploy).Count 1 'Mismatched preview was not applied'
    Assert-Equal @(Get-Calls sync).Count 0 'Mismatched preview cannot pass the saved ID to sync'
    Assert-Equal $declined.'Azure GitHubId Tag' '(pending Azure apply)' 'Declined preview does not report the stale ID'
    $behavior.PreviewParametersFile = $null
    $tests++

    # 7. Azure sign-in validates the version, requires a GUID for device login and permits RG scope.
    Write-Fixture @{ scope = 'rg'; githubBusinessId = '1003'; existingSubnetResourceId = ''; existingVNetName = 'vnet-spoke' }
    $behavior.Version = '2.75.9'
    Assert-Throws '*2.76.0*' { & $wizard @common -Phase AzureStack -NonInteractive }
    $behavior.Version = '2.76.0'
    $behavior.NeedsLogin = $true
    Assert-Throws '*sign-in*' { & $wizard @common -Phase AzureStack -NonInteractive }
    $calls.Clear()
    $null = & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader {
        param($Label)
        if ($Label -like 'Tenant ID*') { '00000000-0000-0000-0000-000000000001' } else { '' }
    }
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'az login --use-device-code --tenant *').Count 1 'Device-code sign-in'
    Assert-True ((Get-Calls deploy).Options.ParametersFile -like '*-existing.bicepparam') 'RG preview selects RG parameter file'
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
    Write-Fixture @{ githubBusinessId = '9999'; bootstrapRepositories = $true }
    $behavior.Repo = 'private'
    $calls.Clear()
    $null = & $wizard @common -Phase ResolveOrg -NonInteractive -AutoApprove
    Assert-Equal (Read-Fixture).githubBusinessId '1003' 'ResolveOrg refreshes the ID for an unchanged organization'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like '* -X *').Count 0 'Do not write existing guardrails'
    $behavior.Repo = 'public'
    Assert-Throws '*non-private repository*' { & $wizard @common -Phase ResolveOrg -NonInteractive -AutoApprove }
    $behavior.Repo = 'forbidden'
    Assert-Throws '*could not read*' { & $wizard @common -Phase ResolveOrg -NonInteractive -AutoApprove }
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like '* -X *').Count 0 'Public/forbidden lookup causes no writes'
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

    # 11. A GitHub-only admin can apply the sync without Azure tooling or smoke dispatch.
    Write-Fixture @{ githubBusinessId = '1003'; gitHubId = 'example-ghid' }
    $calls.Clear()
    $null = & $wizard @common -Phase GitHubSync -NonInteractive -AutoApprove
    Assert-Equal (Read-Fixture).hostedRunnerId 73 'Standalone GitHub sync applied with saved smoke settings'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'az *').Count 0 'GitHubSync must not invoke Azure CLI'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'gh workflow run *').Count 0 'GitHubSync must not dispatch smoke'
    $tests++

    # 12. Changing the organization invalidates an applied pin and regenerates parameters for the new ID.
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
    Assert-Equal $syncs.Count 1 'Replay resolves the organization without syncing a stale Azure ID'
    Assert-Equal $syncs[0].Options.Mode 'ResolveOrg' 'Replay resolves the new organization'
    Assert-Equal $syncs[0].Options.Organization 'example-replay-org' 'Resolver receives the edited organization'
    $updated = Read-Fixture
    Assert-Equal $updated.githubBusinessId '1004' 'Replay persists the new organization ID'
    Assert-Equal $updated.gitHubId '' 'Organization change clears the saved Azure ID'
    Assert-Equal $updated.effectiveParametersFile '' 'Organization change clears the saved pin'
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
} finally {
    $env:RUNNER_BOOTSTRAP_IMPORT_ONLY = $oldImport
    $env:GH_TOKEN = $oldToken
    $env:GITHUB_TOKEN = $oldFallbackToken
    $env:AZURE_BICEP_USE_BINARY_FROM_PATH = $oldBicepPath
    if (Test-Path -LiteralPath $inputs) { Remove-Item -LiteralPath $inputs }
    if (Test-Path -LiteralPath $alternateInputs) { Remove-Item -LiteralPath $alternateInputs }
    Get-ChildItem -LiteralPath $configs -Filter "bootstrap-$stack-*.bicepparam" | Remove-Item
}
Write-Output "All $tests Start-RunnerBootstrap.ps1 cases passed (4 Bicep parameter compiles)."
