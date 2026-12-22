#Requires -Version 7.1
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$wizard = Join-Path $PSScriptRoot '../scripts/Start-RunnerBootstrap.ps1'
$configs = (Resolve-Path (Join-Path $PSScriptRoot '../configs')).Path
$stack = "bootstrap-test-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$inputs = Join-Path $configs "$stack.inputs.json"
$alternateInputs = Join-Path $configs "$stack.alternate.inputs.json"
$calls = [Collections.Generic.List[hashtable]]::new()
$choices = [Collections.Generic.List[string]]::new()
$sub = '00000000-0000-0000-0000-000000000103'
$tenant = [guid]::NewGuid().ToString(); $planId = [guid]::NewGuid().ToString()
$networkRg = 'rg-coe-network-prd-eus'
$subnet = "/subscriptions/$sub/resourceGroups/$networkRg/providers/Microsoft.Network/virtualNetworks/vnet-spoke/subnets/snet-runners"
$fixture = @{
    organization = 'contoso-org'; subscriptionId = $sub; resourceGroupName = 'rg-coe-runners-prd-eus'
    stackName = $stack; existingSubnetResourceId = $subnet; existingSubnetEgressConfirmed = $true; approvedSupernet = '10.240.0.0/16'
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
function Get-CliCalls($Pattern) { Get-Calls cli | Where-Object Text -Like $Pattern }
function Get-AppCalls($Action = '') { Get-CliCalls "az ad app federated-credential $Action*" }
$cli = {
    param($Tool, $Arguments, $Body)
    $text = "$Tool $($Arguments -join ' ')"
    $calls.Add(@{ Kind = 'cli'; Text = $text; Body = $Body })
    if ($text -like 'gh variable set *' -and $text -notlike 'gh variable set RUNNER_LABELS_*') {
        Assert-True ($Arguments[3] -ceq '--body' -and $Arguments[4] -and -not $Body) 'Variable writes use --body without stdin'
    }
    $exitCode = 0
    $output = switch -Wildcard ($text) {
        'az version *' { "{`"azure-cli`":`"$($behavior.Version)`"}" }
        'az account show --query tenantId *' { $tenant; break }
        'az account show --query id *' { $behavior['CurrentSubscription']; break }
        'az account show --query user.name *' { $behavior['SignedInUser'] ?? 'deployer@example.org'; break }
        'az account show *' { if ($behavior.NeedsLogin) { $exitCode = 1 } }
        'az account set *' { }
        'az login *' { }
        'az ad app federated-credential list *' { $behavior['AppCredentials'] ?? '[]' }
        'az ad app federated-credential *' { }
        'az identity federated-credential list *' { '[]' }
        'az network firewall policy rule-collection-group list *' { '[{"terminateTls":false}]' }
        'az network firewall list *' {
            $exitCode = $behavior['HubFirewallsExit'] ?? 0
            $behavior['HubFirewalls'] ?? '[]'
        }
        'az network route-table list *' {
            $exitCode = $behavior['SpokeNextHopsExit'] ?? 0
            $behavior['SpokeNextHops'] ?? '[]'
        }
        'az network route-table show *' { $behavior['RouteTableRegion'] ?? 'eastus' }
        'az network vnet show *' { 'Succeeded' }
        'az network private-dns link vnet list *' { 'linked' }
        'az acr show *' { $behavior.AcrAccess }
        'gh auth status *' { if ($behavior.NeedsRefresh) { $exitCode = 1 } }
        'gh auth refresh *' { }
        'gh auth token *' { 'offline-fixture-credential' }
        'gh api * -X *' { break }
        'gh api * users/release-reviewer' { '{"id":42,"type":"User"}'; break }
        'gh api */rulesets?*' { "[[{`"name`":`"protect-default-branch`",`"enforcement`":`"$($behavior.RulesetEnforcement)`"}]]"; break }
        'gh api */deployment-branch-policies*' { if ($text -like '*--slurp') { $behavior['BranchPolicyPages'] ?? '[{"branch_policies":[]}]' } else { '{"branch_policies":[]}' }; break }
        'gh api */branches/*/protection' { $exitCode = 1; 'gh: Not Found (HTTP 404)'; break }
        'gh api */rules/branches/*' { '[]'; break }
        'gh api */environments/*/variables/BICEP_APPROVED_SUPERNET' {
            if ($behavior['HasSupernet']) { '{"name":"BICEP_APPROVED_SUPERNET","value":"10.240.0.0/16"}' }
            else { $exitCode = 1; 'gh: Not Found (HTTP 404)' }
            break
        }
        'gh api */environments/*' { $behavior['Environment'] ?? '{}'; break }
        'gh api */actions/variables/RUNNER_LABELS_*' {
            if ($behavior['HasTierRunnerLabels']) { '{"name":"RUNNER_LABELS_DEV","value":"[\"stale\"]"}' }
            else { $exitCode = 1; 'gh: Not Found (HTTP 404)' }
            break
        }
        'gh api */actions/variables/RELEASE_BRANCH' {
            if ($behavior['ReleaseBranch']) { @{ name = 'RELEASE_BRANCH'; value = $behavior.ReleaseBranch } | ConvertTo-Json }
            else { $exitCode = 1; 'gh: Not Found (HTTP 404)' }
            break
        }
        'gh api * repos/*' {
            if ($behavior.Repo -eq 'missing') { $exitCode = 1; 'gh: Not Found (HTTP 404)' }
            elseif ($behavior.Repo -eq 'forbidden') { $exitCode = 1; 'gh: Forbidden (HTTP 403)' }
            else { @{ visibility = $behavior.Repo; full_name = $behavior['RepoFullName'] ?? ($Arguments[-1] -replace '^repos/'); delete_branch_on_merge = $true; default_branch = 'trunk' } | ConvertTo-Json }
        }
        'gh workflow run *' { }
        'gh variable set *' { }
        'gh variable delete BICEP_APPROVED_SUPERNET *' { }
        'gh variable delete RUNNER_LABELS_*' { }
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
            planManagedIdentityClientId = $planId; planManagedIdentityPrincipalId = ''
            applyManagedIdentityClientId = ''; applyManagedIdentityPrincipalId = ''
        }
    }
    $effective = $behavior.PreviewParametersFile ?? $(switch ($behavior['NetworkSelection']) {
        'existing' { $Options.ParametersFile }
        'vnet' { $Options['FallbackCreateVNetParametersFile'] ?? $Options.ParametersFile }
        default { $Options['FallbackCarveSubnetParametersFile'] ?? $Options['FallbackCreateVNetParametersFile'] ?? $Options.ParametersFile }
    })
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
    Assert-Equal $repoWrites.Count 5 'Create, patch, two environments, and one ruleset'
    Assert-True (($repoWrites[0].Body | ConvertFrom-Json).private) 'Repo creation is private'
    Assert-Equal (($repoWrites[-1].Body | ConvertFrom-Json).conditions.ref_name.include -join '') '~DEFAULT_BRANCH' 'Ruleset targets default branch'
    Assert-True (@((Get-Calls cli) | Where-Object Text -Like 'gh auth refresh*').Count -eq 1) 'Interactive refresh offered'
    Assert-True (-not $env:GH_TOKEN) 'Restored environment after token use'
    Assert-True ((Get-Content $inputs -Raw) -notmatch 'offline-fixture-credential') 'Token was not persisted'
    $behavior.NeedsRefresh = $false
    $tests++

    # Apply approvers accept EMU handles without loosening organization validation.
    Write-Fixture @{ applyApprovers = @('approver_emu', ('a' + '_' * 62 + 'z')) }
    $resolved = & $wizard @common -Phase ResolveOrg -NonInteractive
    Assert-Equal $resolved.Phase 'ResolveOrg' 'Accept EMU and 64-character approver handles'
    foreach ($invalid in 'reviewer--emu', 'reviewer_', ('a' + '_' * 63 + 'z')) {
        Write-Fixture @{ applyApprovers = @($invalid) }
        Assert-Throws 'Invalid GitHub username in applyApprovers.' { & $wizard @common -Phase ResolveOrg -NonInteractive }
    }
    Write-Fixture @{ organization = 'contoso_org' }
    Assert-Throws 'Invalid organization.' { & $wizard @common -Phase ResolveOrg -NonInteractive }
    $tests++

    # Smoke verification restores the previous CLI subscription on success and failure.
    Write-Fixture
    $previousSub = '00000000-0000-0000-0000-000000000104'
    $behavior.CurrentSubscription = $previousSub
    foreach ($access in 'Disabled', 'Enabled') {
        $calls.Clear()
        $behavior.AcrAccess = $access
        if ($access -eq 'Enabled') {
            Assert-Throws 'Smoke dispatch requires ACR publicNetworkAccess to be Disabled.' {
                & $wizard @common -Phase SmokeVerify -NonInteractive -PreviewOnly
            }
        } else { $null = & $wizard @common -Phase SmokeVerify -NonInteractive -PreviewOnly }
        Assert-Equal ((Get-CliCalls 'az account set --subscription *').Text -join '|') "az account set --subscription $sub|az account set --subscription $previousSub" "Switch then restore subscription with ACR access $access"
        Assert-Equal $calls[-1].Text "az account set --subscription $previousSub" 'Restore in final CLI call'
    }
    $behavior.Remove('CurrentSubscription')
    $behavior.AcrAccess = 'Disabled'
    $tests++

    # 3. Preview always wins over AutoApprove; compile all generated existing/fallback scope pairs.
    $calls.Clear()
    Write-Fixture @{ resourceGroupName = 'rg-coe-customrunners-dev-eus'; scope = 'sub' }
    $preview = & $wizard @common -Phase All -NonInteractive -PreviewOnly -AutoApprove -BootstrapRepositories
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
        if ($file.Name -like '*-existing*') { Assert-Equal $compiled.parameters.runnerSubnetResourceId.value $subnet 'Compiler preserves subnet ID' }
        else {
            Assert-Equal $compiled.parameters.createRunnerVnet.value.dnsServers.Count 2 'Compiler preserves DNS servers'
            Assert-Equal $compiled.parameters.createRunnerVnet.value.firewallNextHopIpAddress $fixture.firewallNextHopIpAddress 'Legacy saved IP infers choice 1'
        }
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
    Assert-Equal $saved.runnerEgressChoice '1' 'Persist the inferred legacy choice with the Azure handoff'
    Assert-Equal $deploys.Count 2 'Preview then apply'
    Assert-Equal $deploys[1].Options.ParametersFile $deploys[0].Options.FallbackCreateVNetParametersFile 'Apply cannot reselect fallback'
    Assert-True ($deploys[1].Options.AllowOwnedVNet -and -not $deploys[1].Options.ContainsKey('ExistingVNetName')) 'Fallback owns the VNet'
    Assert-Equal $deploys[1].Options.DenySettingsMode 'denyDelete' 'Apply deny mode'
    Assert-Equal $syncs[0].Options.NetworkSettingsId 'example-ghid' 'Sync receives Azure ID'
    Assert-True $syncs[1].Options.Apply 'Sync applies after preview'
    Assert-Equal $saved.hostedRunnerId 73 'Sync IDs persisted'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Match '^gh workflow run (?!.*--ref)').Count 1 'Dispatch uses the default branch'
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
        elseif ($Label -like 'Confirm outbound access to GitHub*') { 'yes' }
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
    Write-Fixture @{ smokeAcrName = '' }
    $calls.Clear()
    $null = & $wizard @common -Phase SmokeVerify -NonInteractive -ConfirmInvoker { $true }
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'az *').Count 0 'ACR-free Day-0 smoke skips Azure CLI'
    Assert-Equal @((Get-Calls cli) | Where-Object Text -Like 'gh workflow run *').Count 1 'ACR-free Day-0 smoke dispatches workflow'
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
    Assert-Equal $updated.githubBusinessId '1004' 'New organization ID saved'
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
    Assert-Equal "$($updated.effectiveParametersFile)|$($updated.gitHubId)" '|' 'Business ID change clears pin and Azure ID'
    Assert-True ($choices -match '^existingSubnetResourceId ') 'Business ID change re-prompts for networking'
    $base = (Get-Calls deploy).Options.ParametersFile -replace '\.sub\.bicepparam$', '.bicepparam'
    Assert-True ((Get-Content -LiteralPath $base -Raw) -match "githubBusinessId: '1005'") 'Regenerated parameters use the new business ID'
    $tests++
    Write-Fixture @{ scope = 'rg'; githubBusinessId = '1003'; resourceGroupName = 'rg-coe-shared-prd-eus'; gitHubId = 'example-ghid'; effectiveParametersFile = $firstFile }
    $replay = & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader { '' }
    Assert-Equal "$((Read-Fixture).targetEnvironment)|$($replay.'Azure GitHubId Tag')" 'prd|example-ghid' 'Legacy replay keeps the handoff'
    $calls.Clear(); $behavior.Repo = 'private'; $app = [guid]::NewGuid()
    $approve = @{ NonInteractive = $true; AutoApprove = $true }
    $unprotected = "*requires 'dev-apply' environment protection*"
    Write-Fixture @{ targetEnvironment = 'dev'; githubBusinessId = '1003' }
    Assert-Throws $unprotected { & $wizard @common @approve -Phase AzureStack -BootstrapOidc }
    $appFixture = @{ scope = 'rg'; resourceGroupName = 'rg-runners'; bootstrapOidc = $true; existingApplyClientId = $app
        existingSubnetResourceId = ''; existingVNetName = 'vnet-spoke'; existingVNetResourceGroupName = $networkRg
        carveRunnerSubnetPrefix = $fixture.createRunnerSubnetPrefix }
    Write-Fixture $appFixture
    Assert-Throws $unprotected { & $wizard @common @approve -Phase All }
    Assert-True (-not (Get-AppCalls create) -and -not (Get-Calls deploy)) 'No trust without protection'

    $subCarve = $appFixture.Clone()
    $subCarve.scope = 'sub'
    $subCarve.githubBusinessId = '1003'
    $subCarve.subscriptionId = '00000000-0000-0000-0000-000000000101'
    $subCarve.resourceGroupName = 'az-eastus-dev-example-network-rg'
    $subCarve.existingVNetResourceGroupName = 'rg-spoke-network'
    $subCarve.carveRunnerSubnetPrefix = '10.240.25.0/24'
    $subCarve.departmentName = 'Platform\Build''s ${literal}'
    $subCarve.costCenter = 'example-ops'
    Write-Fixture $subCarve
    $calls.Clear()
    $null = & $wizard @common @approve -Phase AzureStack -PreviewOnly
    $subPreview = (Get-Calls deploy).Options
    Assert-Equal $subPreview.Scope 'sub' 'Carve uses subscription scope'
    Assert-True ($subPreview.FallbackCarveSubnetParametersFile -like '*-carve.sub.bicepparam') 'Carve fallback uses the subscription parameter file'
    $built = az bicep build-params --file $subPreview.FallbackCarveSubnetParametersFile --stdout --only-show-errors | ConvertFrom-Json
    Assert-Equal $LASTEXITCODE 0 'Compile subscription-scope carve parameters'
    $params = ($built.parametersJson | ConvertFrom-Json).parameters
    $carve = $params.carveRunnerSubnet.value
    $tags = $params.governanceTags.value
    Assert-Equal $params.resourceGroupName.value $subCarve.resourceGroupName 'Compile exact custom subscription RG'
    Assert-Equal $tags.'Department Name' $subCarve.departmentName 'Bicep preserves quoted and escaped tag values'
    Assert-Equal "$($tags.CostCenter)|$($tags.Owner)|$($tags.DeployedByRepo)" 'example-ops|deployer@example.org|contoso-org/runner-check' 'Compile governance tags'
    Assert-Equal "$($carve.vnetResourceGroupName)/$($carve.vnetName)/$($carve.runnerSubnetName)|$($carve.runnerSubnetPrefix)" `
        'rg-spoke-network/vnet-spoke/snet-runners-dev|10.240.25.0/24' 'Compiled carve targets the separate spoke'
    Assert-Equal $carve.firewallNextHopIpAddress $fixture.firewallNextHopIpAddress 'Compiled carve keeps the firewall IP'
    $rgRoot = "/subscriptions/$($subPreview.SubscriptionId)/resourceGroups"
    $ownedRgId = "$rgRoot/$($subPreview.ResourceGroupName)"
    $spokeSubnetId = "$rgRoot/$($carve.vnetResourceGroupName)/providers/Microsoft.Network/virtualNetworks/$($carve.vnetName)/subnets/$($carve.runnerSubnetName)"
    $snapshotFile = $subPreview.FallbackCarveSubnetParametersFile -replace '\.bicepparam$', '.snapshot.json'
    try {
        az bicep snapshot --file $subPreview.FallbackCarveSubnetParametersFile --mode Overwrite --location eastus `
            --subscription-id $subPreview.SubscriptionId --tenant-id $tenant --deployment-name carve-firewall --only-show-errors
        Assert-Equal $LASTEXITCODE 0 'Expand carve firewall route offline'
        $snapshot = Get-Content -LiteralPath $snapshotFile -Raw | ConvertFrom-Json
        Assert-Equal $snapshot.diagnostics.Count 0 'Carve snapshot has no diagnostics'
        $table = $snapshot.predictedResources | Where-Object type -eq 'Microsoft.Network/routeTables'
        $runnerSubnet = $snapshot.predictedResources | Where-Object id -eq $spokeSubnetId
        $route = $table.properties.routes[0].properties
        Assert-True ($table.id.StartsWith("$ownedRgId/") -and $runnerSubnet.properties.routeTable.id -eq $table.id) 'Associate the runner RG route table to the cross-RG carved subnet'
        Assert-Equal "$($route.addressPrefix)|$($route.nextHopType)|$($route.nextHopIpAddress)" "0.0.0.0/0|VirtualAppliance|$($fixture.firewallNextHopIpAddress)" 'Carved default route targets the firewall'
        Assert-Equal $runnerSubnet.properties.defaultOutboundAccess $false 'Carve stays private'
        Assert-True (-not ($snapshot.predictedResources | Where-Object type -eq 'Microsoft.Network/virtualNetworks')) 'Carve does not manage the parent VNet'
    } finally {
        if (Test-Path -LiteralPath $snapshotFile) { Remove-Item -LiteralPath $snapshotFile }
    }
    $whatIf = @{ status = 'Succeeded'; changes = @(
        @{ resourceId = $ownedRgId; changeType = 'Create' }
        @{ resourceId = $table.id; changeType = 'Create'; after = $table }
        @{ resourceId = $spokeSubnetId; changeType = 'Create'; after = @{ properties = @{ addressPrefix = $carve.runnerSubnetPrefix } } }
    ) } | ConvertTo-Json -Depth 6
    $python = (Get-Command python -CommandType Application | Select-Object -First 1).Source
    $guard = Join-Path $PSScriptRoot '../scripts/guard_whatif.py'
    $guardResult = $whatIf | & $python $guard --owned-rg-id $ownedRgId --approved-supernet $subPreview.ApprovedSupernet
    Assert-Equal $LASTEXITCODE 0 'The real what-if guard accepts the owned RG and cross-RG subnet'
    Assert-Equal ($guardResult | ConvertFrom-Json).ok $true 'Guard reports ok'

    Write-Fixture ($appFixture + @{ applyApprovers = @('release-reviewer') })
    $calls.Clear()
    $null = & $wizard @common @approve -Phase All -PreviewOnly
    Assert-True (-not (Get-CliCalls '* -X *') -and @(Get-Calls deploy).Count -eq 1) 'Preview makes no writes'
    $calls.Clear()
    $null = & $wizard @common -NonInteractive -Phase All -ConfirmInvoker {
        param($Title)
        $calls.Add(@{ Kind = 'confirm'; Title = $Title })
        $true
    }
    $built = az bicep build-params --file (Read-Fixture).effectiveParametersFile --stdout --only-show-errors | ConvertFrom-Json
    Assert-Equal $LASTEXITCODE 0 'Compile carve parameters'
    $params = ($built.parametersJson | ConvertFrom-Json).parameters
    Assert-Equal $params.carveRunnerSubnet.value.runnerSubnetPrefix $fixture.createRunnerSubnetPrefix 'Compiled carve prefix'
    Assert-Equal $params.workflowOidc.value.createApplyManagedIdentity $false 'Compiled Plan-only identity'
    $preview, $apply = Get-Calls deploy
    Assert-True ($preview.Options['ExistingSubnetName'] -and -not $apply.Options['ExistingSubnetName'] -and -not $apply.Options['ConfirmApplyEnvironmentProtected']) 'Plan-only carve drops the subnet probe on apply'
    $create = Get-AppCalls create
    $confirmOidc = Get-Calls confirm | Where-Object Title -EQ 'Confirm OIDC'
    $put = Get-CliCalls '* -X PUT */environments/dev-apply *' | Select-Object -First 1
    Assert-True ($confirmOidc -and $put -and $create -and $calls.IndexOf($apply) -lt $calls.IndexOf($confirmOidc) -and
        $calls.IndexOf($confirmOidc) -lt $calls.IndexOf($put) -and $calls.IndexOf($put) -lt $calls.IndexOf($create)) 'Protect after OIDC confirmation and before App trust'
    Assert-Equal ($put.Body | ConvertFrom-Json).reviewers[0].id 42 'Numeric reviewer ID'
    $created = $create.Body | ConvertFrom-Json
    Assert-Equal $created.subject 'repo:contoso-org/runner-check:environment:dev-apply' 'Federate exact Apply subject'
    foreach ($name in 'AZURE_TENANT_ID', 'AZURE_SUBSCRIPTION_ID', 'BICEP_APPROVED_SUPERNET') {
        Assert-Equal (((Get-CliCalls "gh variable set $name *").Text -replace '^.*--env ') -join ',') 'dev,dev-apply' "$name scope"
    }
    $devFixture = Read-Fixture
    $devFixture.selectedWorkflows = @($devFixture.selectedWorkflows) + @('contoso-org/runner-check/.github/workflows/bicep-cd.yml@refs/heads/main')
    Write-Fixture $devFixture
    $calls.Clear(); $null = & $wizard @common @approve -Phase GitHubSync
    $labels = Get-CliCalls 'gh variable set RUNNER_LABELS*'
    Assert-Equal "$($labels.Text)|$($labels.Body)" 'gh variable set RUNNER_LABELS_DEV --repo github.com/contoso-org/runner-check|["private-linux"]' 'DEV runner labels via stdin'
    $tests++

    # Recorded trust blocks a tier edit, including on a legacy handoff and in preview.
    $legacy = Read-Fixture
    foreach ($key in 'oidcTrustRecorded', 'oidcApplyClientId', 'oidcApplySubjects') { $null = $legacy.Remove($key) }
    Write-Fixture $legacy
    $calls.Clear()
    Assert-Throws 'Refusing to change targetEnvironment while Plan/Apply identities are recorded*' {
        & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader {
            param($Label)
            if ($Label -like 'targetEnvironment *') { 'uat' } else { '' }
        }
    }
    Assert-Equal $calls.Count 0 'Tier change stops before CLI, preview, or sync'
    Assert-Equal (Read-Fixture).targetEnvironment 'dev' 'Rejected tier edit is not saved'
    $tests++

    # An organization edit clears the Azure handoff but retains ownership for pruning on the same App.
    $created | Add-Member -NotePropertyName id -NotePropertyValue 'd42b9930-309c-4a14-9e03-a4de7098d70a'
    $behavior.AppCredentials = ConvertTo-Json -InputObject @($created,
        @{ name = 'manual-trust'; subject = $created.subject; issuer = $created.issuer })
    $null = & $wizard @common -Phase All -PreviewOnly -PromptReader {
        param($Label)
        if ($Label -like 'organization *') { 'contoso-next' }
        elseif ($Label -like 'selectedWorkflows *') { 'contoso-next/runner-check/.github/workflows/smoke.yml@refs/heads/main' }
        else { '' }
    }
    $edited = Read-Fixture
    Assert-Equal "$($edited.organization)|$($edited.targetEnvironment)|$($edited.effectiveParametersFile)|$($edited.applyManagedIdentityClientId)" 'contoso-next|dev||' 'Save the new organization and drop the stale handoff'
    Assert-True $edited.oidcTrustRecorded 'OIDC trust remains recorded after clearing the handoff'
    Assert-Equal "$($edited.oidcApplyClientId)|$($edited.oidcApplySubjects -join ',')" "$app|$($created.subject)" 'Legacy ownership is carried forward before saving the edit'
    Assert-True (-not (Get-AppCalls delete) -and -not (Get-AppCalls create)) 'Preview leaves credentials alone'
    $edited.bootstrapOidc = $false
    Write-Fixture $edited
    Assert-Throws 'Refusing to disable bootstrapOidc*' { & $wizard @common -Phase AzureStack -NonInteractive }
    $edited.bootstrapOidc = $true
    Write-Fixture $edited
    $calls.Clear(); $null = & $wizard @common @approve -Phase All
    $deletes = @(Get-AppCalls delete)
    Assert-Equal $deletes.Count 1 'Delete only the owned dev-apply credential'
    Assert-True ($deletes[0].Text.EndsWith(" --id $app --federated-credential-id $($created.id)")) 'Delete the old credential by GUID from the same App'
    $rotated = (Get-AppCalls create).Body | ConvertFrom-Json
    $newOrgSubject = 'repo:contoso-next/runner-check:environment:dev-apply'
    Assert-Equal $rotated.subject $newOrgSubject 'Create the new organization subject on the same tier'
    $rotatedInputs = Read-Fixture
    Assert-True ($rotatedInputs.oidcApplySubjects -is [array]) 'A single owned subject stays a JSON array'
    Assert-Equal ($rotatedInputs.oidcApplySubjects -join ',') $rotated.subject 'Record the new subject'
    Assert-Equal "$($rotatedInputs.organization)|$($rotatedInputs.existingApplyClientId)" "contoso-next|$app" 'Persist the organization edit on the same App'
    $tests++

    # A different App requires manual revocation; even matching old subjects on the new App are not ours to delete.
    $appSwitch = Read-Fixture
    $appSwitch.effectiveParametersFile = ''
    $newApp = '00000000-0000-0000-0000-000000000105'
    $appSwitch.existingApplyClientId = $newApp
    $appSwitch.selectedRepositories = @('runner-next')
    $behavior.AppCredentials = ConvertTo-Json -InputObject @(
        @{ name = "gh-$(Get-ShortHash $newOrgSubject 24)"; subject = $newOrgSubject; issuer = $created.issuer })
    Write-Fixture $appSwitch
    $calls.Clear()
    $null = & $wizard @common @approve -Phase GitHubSync -WarningVariable appWarnings 3>$null
    Assert-Equal (@($appWarnings) -join '|') "Apply OIDC identity changed from '$app'; revoke federated credentials on the previous Apply identity manually." 'Warn once on App switch'
    Assert-True (-not (Get-AppCalls delete) -and -not (Get-AppCalls | Where-Object Text -Like "* --id $app *")) 'Do not delete or operate on previous App trust'
    Assert-Equal (Read-Fixture).oidcApplyClientId $newApp 'Record the new App'
    $tests++

    $removedSubject = 'repo:contoso-org/removed:environment:uat-apply'
    $ownedName = "gh-$(Get-ShortHash $removedSubject 24)"
    $behavior.AppCredentials = ConvertTo-Json (@($created,
        @{ name = $ownedName; subject = $removedSubject; issuer = $created.issuer },
        @{ name = 'gh-stale'; subject = 'repo:contoso-org/unowned:environment:uat-apply'; issuer = $created.issuer }) + @(1..17 | ForEach-Object { @{ name = "other-$_" } }))
    $oidc = @{ bootstrapOidc = $true; gitHubId = 'example-ghid'; planManagedIdentityClientId = $planId; tenantId = $tenant }
    $appFixture = $oidc + @{
        targetEnvironment = 'uat'; existingApplyClientId = "$app"; oidcRepositories = @('removed', 'unowned'); runnerName = 'private-linux-uat'
        selectedWorkflows = @('contoso-org/runner-check/.github/workflows/bicep-cd.yml@refs/heads/trunk')
    }
    Write-Fixture $appFixture; $approve.Phase = 'GitHubSync'
    $reviewed = '{"protection_rules":[{"type":"required_reviewers","reviewers":[{"type":"User","id":42}]}]}'
    foreach ($policy in 'custom_branch_policies', 'protected_branches') {
        $behavior.Environment = $reviewed -replace '}$', ",`"deployment_branch_policy`":{`"${policy}`":true}}"
        Assert-Throws "*requires 'uat-apply' environment protection*" { & $wizard @common @approve }
    }
    Assert-True (Get-CliCalls 'gh api */branches/trunk/protection') 'Probe default-branch protection'
    Write-Fixture ($appFixture + @{ applyApprovers = @('release-reviewer') })
    $calls.Clear(); $null = & $wizard @common @approve
    $selectSub = Get-CliCalls "az account set --subscription $sub"; $firstAppCall = @(Get-AppCalls)[0]
    Assert-True ($selectSub -and $calls.IndexOf($selectSub) -lt $calls.IndexOf($firstAppCall)) 'Select subscription before App calls'
    $policy = ((Get-CliCalls '* -X PUT */environments/uat-apply *').Body | ConvertFrom-Json).deployment_branch_policy
    $branch = Get-CliCalls '* -X POST */environments/uat-apply/deployment-branch-policies *'
    Assert-True ($policy.protected_branches -eq $false -and $policy.custom_branch_policies -and ($branch.Body | ConvertFrom-Json).name -ceq 'trunk') 'UAT pins the default branch'
    $release = Get-CliCalls 'gh variable set RELEASE_BRANCH *'
    Assert-Equal $release.Text 'gh variable set RELEASE_BRANCH --body trunk --repo github.com/contoso-org/runner-check' 'Seed release branch'
    $labels = Get-CliCalls 'gh variable set RUNNER_LABELS*'
    Assert-Equal "$($labels.Text)|$($labels.Body)" 'gh variable set RUNNER_LABELS_UAT --repo github.com/contoso-org/runner-check|["private-linux-uat"]' 'UAT runner labels via stdin'
    $deletes = @(Get-AppCalls delete)
    Assert-True ($deletes.Count -eq 1 -and $deletes[0].Text -like "* $ownedName" -and
        $calls.IndexOf($deletes[0]) -lt $calls.IndexOf((Get-AppCalls create))) 'Delete owned trust before rotation at capacity'
    Assert-Equal ((Read-Fixture).oidcRepositories -join ',') 'runner-check' 'Persist ownership after OIDC sync'
    $tests++

    $behavior.ReleaseBranch = 'release'
    $uatFixture = $oidc + @{
        targetEnvironment = 'uat'; applyManagedIdentityClientId = "$app"; approvedSupernet = ''; runnerName = 'private-linux-uat'
        selectedWorkflows = @('contoso-org/runner-check/.github/workflows/smoke.yml@refs/heads/trunk')
    }
    $behavior.HasSupernet = $true
    Write-Fixture ($uatFixture + @{ applyApprovers = @('release-reviewer') })
    $calls.Clear(); $null = & $wizard @common @approve
    $branch = Get-CliCalls '* -X POST */environments/uat-apply/deployment-branch-policies *'
    Assert-Equal ($branch.Body | ConvertFrom-Json).name 'release' 'UAT pins the explicit release branch'
    Assert-True (-not (Get-CliCalls 'gh variable set RELEASE_BRANCH *')) 'Preserve the existing release branch variable'
    $deletes = @(Get-CliCalls 'gh variable delete BICEP_APPROVED_SUPERNET *')
    Assert-Equal (($deletes.Text -replace '^.*--env ') -join ',') 'uat,uat-apply' 'Clear stale supernet from both environments'
    Assert-True (-not (Get-CliCalls 'gh variable set BICEP_APPROVED_SUPERNET *')) 'Never set a cleared supernet'
    Assert-True (-not (Get-CliCalls 'gh variable set RUNNER_LABELS_*')) 'Smoke-only allowlist does not set tier runner labels'
    Assert-True (-not (Get-CliCalls 'gh variable delete RUNNER_LABELS_*')) 'Missing tier runner labels require no delete'
    $null = $behavior.Remove('HasSupernet')
    $behavior.Environment = $reviewed -replace '}$', ',"deployment_branch_policy":{"custom_branch_policies":true}}'
    $behavior.BranchPolicyPages = '[{"branch_policies":[{"name":"release","type":"branch"}]}]'
    $behavior.HasTierRunnerLabels = $true
    Write-Fixture $uatFixture
    $calls.Clear(); $null = & $wizard @common @approve
    Assert-True (Get-CliCalls 'gh variable set AZURE_CD_CLIENT_ID *--env uat-apply') 'Existing UAT release branch policy passes preflight'
    Assert-True (-not (Get-CliCalls 'gh variable set RELEASE_BRANCH *')) 'Do not overwrite the release branch on replay'
    Assert-True (-not (Get-CliCalls 'gh variable delete BICEP_APPROVED_SUPERNET *')) 'Missing supernet variables require no deletes'
    Assert-True (-not (Get-CliCalls 'gh variable set RUNNER_LABELS_*')) 'Smoke-only allowlist does not overwrite stale tier runner labels'
    Assert-Equal ((Get-CliCalls 'gh variable delete RUNNER_LABELS_*').Text -join ',') 'gh variable delete RUNNER_LABELS_UAT --repo github.com/contoso-org/runner-check' 'Delete only the stale UAT runner labels'
    $null = $behavior.Remove('HasTierRunnerLabels')
    $null = $behavior.Remove('BranchPolicyPages'); $null = $behavior.Remove('ReleaseBranch')
    $tests++

    $behavior.Environment = '{}'
    Write-Fixture ($oidc + @{ targetEnvironment = 'dev'; applyManagedIdentityClientId = "$app" })
    $calls.Clear()
    Assert-Throws $unprotected { & $wizard @common @approve }
    Assert-True (-not (Get-CliCalls 'gh variable set AZURE_CD_CLIENT_ID *')) 'No Apply ID without protection'
    $behavior.Environment = $reviewed
    $null = & $wizard @common @approve
    Assert-Equal @(Get-CliCalls 'az *').Count 0 'Standalone UAMI sync skips Azure CLI'
    Assert-True (Get-CliCalls 'gh variable set AZURE_CD_CLIENT_ID *--env dev-apply') 'Reviewers allow UAMI sync'
    Write-Fixture @{ bootstrapOidc = $true; githubBusinessId = '1003'; targetEnvironment = 'dev' }
    $approve.Phase = 'AzureStack'; $null = & $wizard @common @approve
    $preview, $apply = Get-Calls deploy
    Assert-True (-not $preview.Options['ConfirmApplyEnvironmentProtected'] -and $apply.Options['ConfirmApplyEnvironmentProtected']) 'Confirm only UAMI apply'
    $tests++

    Write-Fixture @{ bootstrapOidc = $true; githubBusinessId = '1003'; targetEnvironment = 'dev'
        applyManagedIdentityClientId = "$app"; applyApprovers = @('release-reviewer'); existingApplyClientId = $newApp }
    $behavior.AppCredentials = '[]'
    $calls.Clear()
    $behavior.Repo = 'public'
    Assert-Throws '*exact GitHub name of a private repository*' { & $wizard @common @approve }
    $behavior.Repo = 'private'; $behavior.RepoFullName = 'Contoso-Org/runner-check'
    Assert-Throws '*exact GitHub name of a private repository*' { & $wizard @common @approve }
    Assert-True (-not (Get-Calls deploy)) 'Standalone AzureStack still rejects public and noncanonical repositories before deployment'
    $null = $behavior.Remove('RepoFullName')
    $calls.Clear()
    $stackResult = & $wizard @common @approve -WarningVariable stackWarnings 3>$null
    Assert-Equal $stackResult.Mode 'Applied' 'Standalone AzureStack succeeds with an existing Apply App and approvers'
    Assert-True (-not (Get-AppCalls)) 'Standalone AzureStack skips all Apply App credential calls'
    Assert-True (-not (Get-CliCalls 'gh api * users/*') -and -not (Get-CliCalls 'gh api */environments/dev-apply*')) 'Standalone AzureStack skips reviewer lookup and Apply environment reads and writes'
    Assert-True (Get-CliCalls 'gh api * repos/contoso-org/runner-check') 'Standalone AzureStack verifies the repository for Plan trust'
    Assert-Equal (@($stackWarnings) -join '|') "Apply OIDC identity changed from '$app'; revoke federated credentials on the previous Apply identity manually." 'Warn on UAMI-to-App switch during AzureStack'
    Assert-True (Read-Fixture).oidcTrustRecorded 'Stage 3 records OIDC trust before GitHub sync'
    $tests++

    # Without recorded trust, an interactive preview can save a corrected tier.
    Write-Fixture @{ bootstrapOidc = $true; githubBusinessId = '1003'; targetEnvironment = 'dev'; existingApplyClientId = "$app" }
    $null = & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader { '' }
    Assert-True (-not (Read-Fixture).oidcTrustRecorded) 'A preview does not record OIDC trust'
    $null = & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader {
        param($Label)
        if ($Label -like 'targetEnvironment *') { 'uat' } else { '' }
    }
    $edited = Read-Fixture
    Assert-Equal "$($edited.targetEnvironment)|$($edited.effectiveParametersFile)|$($edited.planManagedIdentityClientId)" 'uat||' 'Untrusted preview can persist a tier edit without recording a handoff'
    $tests++

    # Day 0 can select either fallback; a Day-2 OIDC repo edit cannot detach it.
    $hubSub = [guid]::NewGuid().ToString()
    foreach ($mode in 'existing', 'carve', 'vnet') {
        Write-Fixture @{ githubBusinessId = '1003'; carveRunnerSubnetPrefix = '10.240.25.0/24'; bootstrapOidc = $true
            existingApplyClientId = $app; hubSubscriptionId = $hubSub }
        $behavior.NetworkSelection = $mode
        $calls.Clear(); $null = & $wizard @common @approve
        $record = Read-Fixture
        Assert-Equal $record.networkModeSelected $mode 'Persist the selected mode'
        if ($mode -eq 'existing') { continue }
        if ($mode -eq 'carve') {
            $record.createVNetAddressPrefix = if ($record.createVNetAddressPrefix -eq '10.240.32.0/20') { '10.240.48.0/20' } else { '10.240.32.0/20' }
            Write-Fixture $record
            $behavior.NetworkSelection = 'existing'
            $calls.Clear(); $null = & $wizard @common @approve
            $preview, $apply = Get-Calls deploy
            $record = Read-Fixture
            Assert-Equal $record.networkModeSelected 'carve' 'Unused VNet fallback edit preserves carve mode'
            Assert-True ($preview.Options.ParametersFile -like '*-carve.sub.bicepparam' -and $apply.Options.ParametersFile -eq $preview.Options.ParametersFile) 'Preview and apply keep the carve parameters'
            $record.Remove('networkModeSelected'); $record.runnerVnetResourceId = ''
            $legacyKeys = 'subscriptionId', 'resourceGroupName', 'location', 'scope', 'existingSubnetResourceId', 'existingVNetResourceGroupName',
                'existingVNetName', 'existingSubnetName', 'carveRunnerSubnetPrefix', 'createVNetAddressPrefix', 'createRunnerSubnetPrefix'
            $record.appliedNetworkTargetHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($record[$legacyKeys] -join '|'))).Substring(0, 32).ToLowerInvariant()
        }
        $record.selectedRepositories = @('runner-next')
        Write-Fixture $record
        $behavior.NetworkSelection = 'existing'
        $calls.Clear(); $null = & $wizard @common @approve
        $options = (Get-Calls deploy)[0].Options
        Assert-True ($options.ParametersFile -like "*-$mode.sub.bicepparam" -and $options.ParametersFile -ne $record.effectiveParametersFile) "Regenerate $mode"
        Assert-True (-not $options['ExistingSubnetName']) 'Do not re-probe the stack-owned subnet'
    }
    foreach ($probe in 'firewall policy rule-collection-group list', 'private-dns link vnet list') {
        Assert-True (Get-CliCalls "az network $probe *--subscription $hubSub") "Use hub subscription for $probe"
    }
    Assert-Equal (Read-Fixture).createdBy 'deployer@example.org' 'Apply records the original creator'
    $tests++

    Write-Fixture @{ githubBusinessId = '1003'; owner = 'platform-team@example.org' }
    $behavior.SignedInUser = 'operator@example.org'; $behavior.NetworkSelection = 'vnet'
    $null = & $wizard @common @approve
    $pin = (Read-Fixture).effectiveParametersFile
    $base = $pin -replace '\.sub\.bicepparam$', '.bicepparam'
    $original = Get-Content -LiteralPath $base -Raw
    Assert-True ($original.Contains("  Owner: 'platform-team@example.org'") -and $original.Contains("  CreatedBy: 'operator@example.org'")) 'Team owner and operator creator'
    $original -replace '(?m)^param dateModified = [^\r\n]*', "param dateModified = '2000-01-01'" | Set-Content -LiteralPath $base -NoNewline
    $behavior.Remove('SignedInUser'); $behavior.NetworkSelection = 'existing'
    $null = & $wizard @common @approve
    Assert-Equal (Read-Fixture).effectiveParametersFile $pin 'Keep the VNet pin on replay'
    Assert-Equal (Get-Content -LiteralPath $base -Raw) ($original.Replace("param modifiedBy = 'operator@example.org'", "param modifiedBy = 'deployer@example.org'")) 'Refresh modification provenance only'
    $tests++

    foreach ($field in 'dnsServers', 'firewallNextHopIpAddress') {
        $record = Read-Fixture
        $record[$field] = if ($field -eq 'dnsServers') { ,@('10.240.0.7') } else { '10.240.0.8' }
        Write-Fixture $record
        $null = & $wizard @common @approve
        $updated = Read-Fixture
        $file = $updated.effectiveParametersFile
        Assert-True ($file -ne $record.effectiveParametersFile -and $file -like '*-vnet.sub.bicepparam') "$field regenerates VNet parameters"
        Assert-Equal $updated.networkModeSelected 'vnet' 'Keep the VNet selection'
        $base = $file -replace '\.sub\.bicepparam$', '.bicepparam'
        Assert-True ((Get-Content -LiteralPath $base -Raw).Contains("'$(@($record[$field])[0])'")) "VNet parameters include the new $field"
    }
    $tests++

    # Stage-1 tier defaults follow the RG and a later tier edit, but not an explicit name.
    foreach ($case in @(
        @{ RG = 'az-eastus-dev-example-rg'; Before = 'dev'; After = 'uat'; Name = $null; Entered = ''; Expected = 'runners-apn-eus-uat' }
        @{ RG = 'rg-example-runners-uat-eus'; Before = 'uat'; After = 'prd'; Name = $null; Entered = ''; Expected = 'runners-apn-eus-prd' }
        @{ RG = 'az_eastus_UAT2_example_rg'; Before = 'uat'; After = 'prd'; Name = $null; Entered = ''; Expected = 'runners-apn-eus-prd' }
        @{ RG = 'az-eastus-dev-example-rg'; Before = 'dev'; After = 'uat'; Name = 'runners-apn-eus-dev'; Entered = ''; Expected = 'runners-apn-eus-dev' }
        @{ RG = 'az-eastus-dev-example-rg'; Before = 'dev'; After = 'uat'; Name = $null; Entered = 'runners-apn-eus-dev'; Expected = 'runners-apn-eus-dev' }
    )) {
        Write-Fixture @{ stackName = $case.Name; resourceGroupName = $case.RG; githubBusinessId = '1003' }
        Assert-Throws 'Stop after tier prompt' {
            & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader {
                param($Label)
                switch -Wildcard ($Label) {
                    'stackName *' { Assert-Equal $Label "stackName [runners-apn-eus-$($case.Before)]" 'Tier-aware displayed default'; $case.Entered }
                    'targetEnvironment *' { Assert-Equal $Label "targetEnvironment [$($case.Before)]" 'RG tier inference'; $case.After }
                    'privateDnsZoneName *' { throw 'Stop after tier prompt' }
                }
            }
        }
        Assert-Equal (Read-Fixture).stackName $case.Expected 'Save the derived tier or retain the explicit stack name'
    }
    Assert-Throws 'Stop after tier prompt' {
        & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader {
            param($Label)
            if ($Label -like 'targetEnvironment *') { 'prd' }
            elseif ($Label -like 'privateDnsZoneName *') { throw 'Stop after tier prompt' }
        }
    }
    Assert-Equal (Read-Fixture).stackName 'runners-apn-eus-dev' 'An explicitly typed default-shaped name survives replay'
    $tests++

    # Back works across logical groups, including a boolean prompt; interrupt before any stage executes.
    Remove-Item -LiteralPath $inputs
    $calls.Clear()
    $choices.Clear()
    $replies = [Collections.Generic.Queue[string]]::new()
    foreach ($reply in '<', 'example-first', 'BaCk', 'example-revised') { $replies.Enqueue($reply) }
    Assert-Throws 'Simulated interruption' {
        & $wizard @common -Phase ResolveOrg -PreviewOnly -PromptReader {
            param($Label)
            $choices.Add(($Label -split ' ')[0])
            if ($replies.Count) {
                if ($choices.Count -eq 3) { Assert-Equal (Read-Fixture).organization 'example-first' 'First answer already on disk' }
                $replies.Dequeue()
            } else { throw 'Simulated interruption' }
        }
    }
    Assert-Equal ($choices -join ',') 'organization,organization,bootstrapRepositories,organization,bootstrapRepositories' 'Back navigation and first prompt boundary'
    Assert-Equal (Read-Fixture).organization 'example-revised' 'Retain the revised answer after interruption'
    Assert-Equal $calls.Count 0 'No CLI, deploy, or sync before finishing prompts'
    $tests++

    # Only an unambiguous readable hub firewall can supply policy and next-hop defaults.
    $discoveryFixture = @{
        githubBusinessId = '1003'; hubSubscriptionId = $hubSub
        hubFirewallResourceGroup = ''; hubFirewallPolicyName = ''; firewallNextHopIpAddress = ''; runnerEgressChoice = '1'
    }
    $discoveryIp = '10.240.0.22'
    $firewall = @{
        firewallPolicy = @{ id = "/subscriptions/$hubSub/resourceGroups/rg-example-hub/providers/Microsoft.Network/firewallPolicies/example-policy" }
        ipConfigurations = @(@{ privateIPAddress = $discoveryIp })
    }
    $behavior.HubFirewalls = ConvertTo-Json -InputObject @($firewall) -Depth 4 -Compress
    Write-Fixture $discoveryFixture
    $calls.Clear()
    $null = & $wizard @common -Phase AzureStack -AutoApprove -PromptReader { '' }
    Assert-Equal ((Get-CliCalls 'az network firewall list *') | Select-Object -First 1).Text "az network firewall list --subscription $hubSub -o json" 'Discover in the hub subscription'
    Assert-True (Get-CliCalls "az network firewall policy rule-collection-group list -g rg-example-hub --policy-name example-policy *--subscription $hubSub") 'Check the discovered policy'
    $discovered = Read-Fixture
    Assert-Equal "$($discovered.hubFirewallResourceGroup)|$($discovered.hubFirewallPolicyName)|$($discovered.firewallNextHopIpAddress)" "rg-example-hub|example-policy|$discoveryIp" 'Record hub defaults'
    foreach ($case in @(
        @{ Exit = 1; Output = 'AuthorizationFailed' }
        @{ Exit = 0; Output = '[]' }
        @{ Exit = 0; Output = (ConvertTo-Json -InputObject @($firewall, $firewall) -Depth 4 -Compress) }
        @{ Exit = 0; Output = '[{"firewallPolicy":null}]' }
    )) {
        $policyFixture = $discoveryFixture.Clone()
        $policyFixture.runnerEgressChoice = '3'
        Write-Fixture $policyFixture
        $behavior.HubFirewallsExit = $case.Exit
        $behavior.HubFirewalls = $case.Output
        $calls.Clear()
        $output = & $wizard @common -Phase AzureStack -NonInteractive -PreviewOnly 3>&1 6>&1
        Assert-True (-not ($output -match 'AuthorizationFailed|No allow rule')) 'Skip unsuccessful or ambiguous discovery silently'
        Assert-True (-not (Get-CliCalls 'az network firewall policy rule-collection-group list *')) 'Do not check a guessed policy'
        Assert-Equal @(Get-Calls deploy).Count 1 'Continue to guarded preview'
    }
    $behavior.Remove('HubFirewalls')
    $behavior.Remove('HubFirewallsExit')
    $tests++

    # Duplicate routes with the same IPv4 are a usable default; invalid or conflicting routes are not.
    foreach ($case in @(
        @{ Exit = 0; Output = '["10.240.0.22","10.240.0.22"]'; Expected = $discoveryIp }
        @{ Exit = 0; Output = '["10.240.0.22","10.240.0.23"]'; Expected = '' }
        @{ Exit = 0; Output = '["10.240.0.22","fd00::1"]'; Expected = '' }
        @{ Exit = 1; Output = 'AuthorizationFailed'; Expected = '' }
    )) {
        $behavior.SpokeNextHopsExit = $case.Exit
        $behavior.SpokeNextHops = $case.Output
        Write-Fixture @{ githubBusinessId = '1003'; firewallNextHopIpAddress = ''; runnerEgressChoice = '1' }
        $choices.Clear()
        $calls.Clear()
        $reader = {
            param($Label)
            $choices.Add($Label)
            if ($Label -like 'firewallNextHopIpAddress *' -and -not $case.Expected) { '10.240.0.25' } else { '' }
        }
        $null = & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader $reader
        Assert-Equal ($choices -like 'firewallNextHopIpAddress *' | Select-Object -First 1) "firewallNextHopIpAddress [$($case.Expected)]" 'Show the safe route default'
        Assert-Equal (Read-Fixture).firewallNextHopIpAddress ($case.Expected ? $case.Expected : '10.240.0.25') 'Save the accepted route default or manual IP'
        Assert-Equal (Get-CliCalls 'az network route-table list *').Text `
            "az network route-table list --subscription $sub --query [].routes[?addressPrefix=='0.0.0.0/0' && nextHopType=='VirtualAppliance'].nextHopIpAddress | [] -o json" 'Query only spoke default appliance routes'
        Assert-True ($choices.IndexOf('hubSubscriptionId []') -lt ($choices.FindIndex({ param($label) $label -like 'hubFirewallResourceGroup *' }))) 'Prompt for the hub subscription before the policy fields'
    }
    $tests++

    $egressFixture = @{ githubBusinessId = '1003'; firewallNextHopIpAddress = ''; existingSubnetEgressConfirmed = $false
        existingSubnetResourceId = ''; existingVNetName = ''; networkModeSelected = 'vnet'; scope = 'rg' }
    foreach ($reply in '', '4') {
        Write-Fixture $egressFixture
        $calls.Clear()
        Assert-Throws '*Created subnets have no default outbound access*' {
            & $wizard @common -Phase All -PreviewOnly -AutoApprove -BootstrapRepositories -PromptReader {
                param($Label)
                if ($Label -like 'How will runners reach GitHub*') { $reply } else { '' }
            }
        }
        Assert-Equal $calls.Count 0 'Missing or invalid choice stops before CLI, deploy, or sync'
    }
    foreach ($flags in @(@{ NonInteractive = $true }, @{ NonInteractive = $true; PreviewOnly = $true })) {
        Write-Fixture $egressFixture
        Assert-Throws '*Created subnets have no default outbound access*' { & $wizard @common -Phase AzureStack @flags }
    }
    Write-Fixture ($egressFixture + @{ runnerEgressChoice = '1' })
    Assert-Throws '*private IPv4 address*Created subnets have no default outbound access*' {
        & $wizard @common -Phase AzureStack -NonInteractive -PreviewOnly
    }
    Assert-Equal $calls.Count 0 'Missing next hop also stops before calling CLI, deploy, or sync'
    $tests++

    $routeId = "/subscriptions/$sub/resourceGroups/$networkRg/providers/Microsoft.Network/routeTables/rt-shared"
    foreach ($mode in 'vnet', 'carve') {
        foreach ($choice in '1', '2', '3') {
            $record = $egressFixture.Clone()
            $record.networkModeSelected = $mode
            if ($mode -eq 'carve') {
                $record.existingVNetName = 'vnet-spoke'
                $record.existingVNetResourceGroupName = $networkRg
                $record.carveRunnerSubnetPrefix = '10.240.25.0/24'
            }
            if ($choice -eq '3') {
                $record.firewallNextHopIpAddress = $fixture.firewallNextHopIpAddress
                $record.routeTableResourceId = $routeId
            }
            Write-Fixture $record
            $calls.Clear()
            $null = & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader {
                param($Label)
                switch -Wildcard ($Label) {
                    'How will runners reach GitHub*' { $choice }
                    'firewallNextHopIpAddress *' { $fixture.firewallNextHopIpAddress }
                    'routeTableResourceId *' { $routeId }
                    default { '' }
                }
            }
            $file = (Get-Calls deploy).Options.ParametersFile
            Assert-True ($file -like "*-$mode.bicepparam") "Only the $mode parameters are selected"
            $text = Get-Content -LiteralPath $file -Raw
            $expected = switch ($choice) {
                '1' { "firewallNextHopIpAddress: '$($fixture.firewallNextHopIpAddress)'" }
                '2' { "routeTableResourceId: '$routeId'" }
                '3' { '' }
            }
            $routeLines = ($text -split '\r?\n' | ForEach-Object Trim | Where-Object { $_ -match '^(firewallNextHopIpAddress|routeTableResourceId):' }) -join "`n"
            Assert-Equal $routeLines $expected "Choice $choice route input in $mode"
            Assert-Equal (Read-Fixture).runnerEgressChoice $choice 'Persist the selected choice'
        }
    }
    $tests++

    foreach ($badId in 'not-a-resource-id', ($routeId.Replace($sub, $previousSub))) {
        Write-Fixture ($egressFixture + @{ runnerEgressChoice = '2'; routeTableResourceId = $badId })
        $calls.Clear()
        $message = if ($badId.StartsWith('/')) { '*same subscription and region*' } else { '*full Azure route table resource ID*' }
        Assert-Throws $message { & $wizard @common -Phase All -NonInteractive -AutoApprove -BootstrapRepositories }
        Assert-Equal $calls.Count 0 'Malformed or cross-subscription route table stops before CLI, deploy, or sync'
    }
    Write-Fixture ($egressFixture + @{ runnerEgressChoice = '2'; routeTableResourceId = $routeId })
    $behavior.RouteTableRegion = 'westus'
    Assert-Throws "*route table region 'westus' must match the runner subnet region 'eastus'*" {
        & $wizard @common -Phase All -NonInteractive -AutoApprove -BootstrapRepositories
    }
    Assert-True (-not (Get-CliCalls 'gh *') -and -not (Get-Calls deploy) -and -not (Get-Calls sync)) 'Wrong region stops before GitHub or deployment'
    $behavior.Remove('RouteTableRegion')
    $tests++

    $firstCarve = @{ githubBusinessId = '1003'; scope = 'rg'; networkModeSelected = ''; existingSubnetEgressConfirmed = $false
        existingSubnetResourceId = ''; existingVNetName = 'vnet-spoke'; existingVNetResourceGroupName = $networkRg
        existingSubnetName = 'snet-new'; carveRunnerSubnetPrefix = '10.240.25.0/24'; createVNetAddressPrefix = ''; runnerEgressChoice = '1' }
    foreach ($reply in 'n', 'y') {
        Write-Fixture $firstCarve
        $calls.Clear(); $choices.Clear()
        $result = & $wizard @common -Phase AzureStack -PreviewOnly -PromptReader {
            param($Label)
            $choices.Add($Label)
            if ($Label -like 'If snet-new already exists,*') { $reply } else { '' }
        }
        Assert-True ($choices -contains 'If snet-new already exists, does it already have outbound access to GitHub? (y/n; answer n if it does not exist yet) [False]') 'Prompt allows no for a subnet that may not exist'
        Assert-Equal $result.Mode 'PreviewOnly' 'First-run carve reaches preview even without confirmation'
        $options = (Get-Calls deploy).Options
        Assert-True ($options.FallbackCarveSubnetParametersFile -like '*-carve.bicepparam') 'Pass the carve fallback'
        Assert-Equal $options.ContainsKey('RefuseExistingSubnet') ($reply -eq 'n') 'Only unconfirmed reuse passes the refusal switch'
        Assert-Equal (Read-Fixture).existingSubnetEgressConfirmed ($reply -eq 'y') 'Save the explicit egress answer'
    }
    Write-Fixture $firstCarve
    $calls.Clear()
    $behavior.NetworkSelection = 'carve'
    $null = & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove
    $behavior.NetworkSelection = 'existing'
    $preview, $apply = (Get-Calls deploy).Options
    Assert-True ($preview['RefuseExistingSubnet'] -and $apply['Apply']) 'Unconfirmed reuse is guarded before the apply handoff'
    Assert-Equal $apply.ParametersFile $preview.FallbackCarveSubnetParametersFile 'Apply only the previewed carve parameters'
    Assert-True (-not $apply.ContainsKey('RefuseExistingSubnet')) 'Carve apply does not select an existing subnet'
    $tests++

    foreach ($case in @(
        @{ Id = ''; Vnet = 'vnet-spoke'; Carve = '10.240.25.0/24'; VnetPrefix = ''; Name = 'snet-runners-prd'; Fallback = 'FallbackCarveSubnetParametersFile' },
        @{ Id = $subnet; Vnet = ''; Carve = ''; VnetPrefix = $fixture.createVNetAddressPrefix; Name = 'snet-runners'; Fallback = 'FallbackCreateVNetParametersFile' }
    )) {
        Write-Fixture @{ githubBusinessId = '1003'; scope = 'rg'; networkModeSelected = ''; existingSubnetName = ''
            existingSubnetResourceId = $case.Id; existingVNetName = $case.Vnet; carveRunnerSubnetPrefix = $case.Carve
            createVNetAddressPrefix = $case.VnetPrefix; runnerEgressChoice = '1'; existingSubnetEgressConfirmed = $false }
        $calls.Clear()
        $null = & $wizard @common -Phase AzureStack -NonInteractive -PreviewOnly
        $options = (Get-Calls deploy).Options
        Assert-Equal $options.ExistingSubnetName $case.Name 'Pass the resolved subnet name even if the input name is blank'
        Assert-True ($options['RefuseExistingSubnet'] -and $options[$case.Fallback]) 'Blank name and resource-ID-only inputs do not bypass the guard'
    }
    $tests++

    Write-Fixture @{ githubBusinessId = '1003'; createVNetAddressPrefix = ''; firewallNextHopIpAddress = ''; existingSubnetEgressConfirmed = $false }
    $calls.Clear()
    Assert-Throws '*Explicitly confirm that outbound access to GitHub is already in place*' {
        & $wizard @common -Phase AzureStack -NonInteractive -AutoApprove
    }
    Assert-Throws '*Explicitly confirm that outbound access to GitHub is already in place*' {
        & $wizard @common -Phase AzureStack -PromptReader {
            param($Label)
            if ($Label -like 'Confirm outbound access to GitHub*') { 'n' } else { '' }
        }
    }
    Assert-Equal $calls.Count 0 'AutoApprove is not existing-subnet egress confirmation'
    $null = & $wizard @common -Phase AzureStack -PromptReader {
        param($Label)
        if ($Label -like 'Confirm outbound access to GitHub*') { 'yes' } else { '' }
    } -AutoApprove
    $record = Read-Fixture
    Assert-True $record.existingSubnetEgressConfirmed 'Explicit confirmation is saved'
    $pin = $record.effectiveParametersFile
    $record.Remove('existingSubnetEgressConfirmed')
    $record.Remove('runnerEgressChoice')
    $record | ConvertTo-Json | Set-Content -LiteralPath $inputs
    $calls.Clear()
    $null = & $wizard @common -Phase AzureStack -NonInteractive -PreviewOnly
    Assert-Equal (Get-Calls deploy).Options.ParametersFile $pin 'Legacy pin replays without egress fields or a firewall IP'
    Assert-True (-not (Get-Calls deploy).Options.ContainsKey('RefuseExistingSubnet')) 'Pinned replay does not add the first-run guard'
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
Write-Output "All $tests Start-RunnerBootstrap.ps1 cases passed (6 Bicep parameter compiles and 1 carve snapshot)."
