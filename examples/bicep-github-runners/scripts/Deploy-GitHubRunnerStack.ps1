#Requires -Version 7.0

[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid] $SubscriptionId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ResourceGroupName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $StackName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ParametersFile,
    [string] $FallbackCreateVNetParametersFile = '', [switch] $AllowOwnedVNet,
    [ValidateSet('rg', 'sub')][string] $Scope = 'rg',
    [ValidateSet('apnHosted', 'acaJob')][string] $RunnerMode = 'apnHosted',
    [ValidateNotNullOrEmpty()][string] $Location = 'eastus',
    [string] $ExistingVNetResourceGroupName = '', [string] $ExistingVNetName = '',
    [string] $ExistingSubnetName = '', [string] $ExistingNsgName = '',
    [string] $ApprovedSupernet = '', [string] $ReservedCidrsFile = '',
    [ValidateSet('', 'none', 'denyDelete', 'denyWriteAndDelete')][string] $DenySettingsMode = '',
    [string] $NetworkSettingsName = '', [switch] $Apply, [switch] $SkipBranchGuard
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-AzureCli {
    param([Parameter(ValueFromRemainingArguments)][string[]] $Arguments)
    $result = & az @Arguments --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw "Azure CLI failed with exit code ${LASTEXITCODE}: az $($Arguments -join ' ')" }
    return $result
}
function Invoke-Bicep {
    param([ValidateSet('lint', 'build-params')][string] $Command, [string] $File)
    if (-not [string]::IsNullOrWhiteSpace($env:BICEP_BIN)) {
        if ($Command -eq 'lint') { $null = & $env:BICEP_BIN lint $File }
        else { $result = & $env:BICEP_BIN build-params $File --stdout }
        if ($LASTEXITCODE -ne 0) { throw "Bicep failed with exit code $LASTEXITCODE." }
        if ($Command -eq 'build-params') { return $result }
        return
    }
    if ($Command -eq 'lint') { $null = Invoke-AzureCli bicep lint --file $File }
    else { return Invoke-AzureCli bicep build-params --file $File --stdout }
}
function Get-Prop {
    param([AllowNull()][object] $Object, [string] $Name)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($null -eq $property) { return $null }
    return $property.Value
}
function Assert-Resolved {
    param([AllowNull()][object] $Value, [string] $Description)
    if ([string]::IsNullOrWhiteSpace([string]$Value)) { throw "$Description did not resolve." }
}
function Find-ExistingNetworkId {
    param([string[]] $Arguments)
    $ErrorActionPreference = 'Continue'
    $PSNativeCommandUseErrorActionPreference = $false
    $response = & az network @Arguments --subscription $SubscriptionId --query id --output tsv --only-show-errors 2>&1
    $exitCode = $LASTEXITCODE
    $detail = ($response -join [Environment]::NewLine).Trim()
    if ($exitCode -eq 0) { return $detail }
    if ($detail -match '(?m)^\s*(?:ERROR:\s*)?(?:\(|Code:\s*)(ResourceNotFound|ParentResourceNotFound|ResourceGroupNotFound|NotFound)\b') { return '' }
    throw "Azure CLI network probe failed with exit code ${exitCode}: $detail"
}
function Get-WorkflowIdentityIds {
    param($Changes, $Parameters, $Oidc)
    $scopeId = [regex]::Escape("/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName")
    $ids = @{}
    foreach ($tier in 'plan', 'apply') {
        $explicitName = $Oidc["${tier}ManagedIdentityName"]
        $namePattern = if ($null -ne $explicitName) { [regex]::Escape($explicitName) }
        else {
            # Match the Bicep naming stem but let what-if resolve the actual region suffix.
            $workload = if ($Parameters['workloadName']) { $Parameters['workloadName']['value'] } else { 'runners' }
            $prefix = "id-$($Parameters['orgPrefix']['value'])-$workload-$tier-$($Parameters['environmentName']['value'])-"
            [regex]::Escape($prefix) + '[^/]+'
        }
        $matchesForTier = @(foreach ($change in $Changes) {
            if ($change['changeType'] -in 'Create', 'Modify', 'NoChange' -and
                $change['resourceId'] -match "^$scopeId/providers/Microsoft\.ManagedIdentity/userAssignedIdentities/$namePattern$") {
                $change['resourceId']
            }
        })
        if ($matchesForTier.Count -ne 1) { throw "What-if did not resolve exactly one $tier workflow managed identity in '$ResourceGroupName'." }
        $ids[$tier] = $matchesForTier[0]
    }
    if ($ids.plan -eq $ids.apply) { throw 'What-if must resolve distinct Plan and Apply workflow managed identities.' }
    return $ids
}
function Remove-StaleWorkflowCredentials {
    param([hashtable] $IdentityIds, $Oidc, [switch] $PreStack)
    $ErrorActionPreference = 'Continue'; $PSNativeCommandUseErrorActionPreference = $false
    $environments = @{
        plan = $Oidc['previewEnvironments'] ?? @('dev-pilot', 'dev', 'uat', 'prd')
        apply = $Oidc['applyEnvironments'] ?? @('dev-pilot-apply', 'dev-apply', 'uat-apply', 'prd-apply')
    }
    # Read both identities before deleting anything. Fail closed on unexpected probe errors.
    $stale = foreach ($tier in 'plan', 'apply') {
        $uamiResourceId = $IdentityIds[$tier]
        if ([string]::IsNullOrWhiteSpace($uamiResourceId)) { continue }
        if ($uamiResourceId -notmatch '^/subscriptions/([^/]+)/resourceGroups/([^/]+)/providers/Microsoft\.ManagedIdentity/userAssignedIdentities/([^/]+)$') {
            throw "Invalid $tier managed identity resource ID."
        }
        $identityArgs = @('--subscription', $Matches[1], '--resource-group', $Matches[2], '--identity-name', $Matches[3])
        $expectedSubjects = foreach ($repo in $Oidc['repositories']) {
            foreach ($envName in $environments[$tier]) { "repo:$($Oidc['githubOrganization'])/${repo}:environment:$envName" }
        }
        $existing = & az identity federated-credential list @identityArgs --output json --only-show-errors 2>&1
        $exitCode = $LASTEXITCODE
        $detail = ($existing -join "`n").Trim()
        if ($exitCode -ne 0) {
            if ($PreStack -and $detail -match '(?m)^\s*(?:ERROR:\s*)?(?:\(|Code:\s*)(ResourceNotFound|ParentResourceNotFound|ResourceGroupNotFound)\b') { continue }
            throw "Azure CLI federated credential list for the $tier managed identity failed with exit code ${exitCode}: $detail"
        }
        $credentials = ConvertFrom-Json -InputObject $detail -AsHashtable -NoEnumerate -ErrorAction Stop
        if ($credentials -isnot [array]) { throw "Expected a federated credential list for the $tier managed identity." }
        $presentSubjects = @($credentials | Where-Object { $_['name'] -like 'gh-*' } | ForEach-Object { $_['subject'] })
        $canDeferDelete = ($credentials.Count + @($expectedSubjects | Where-Object { $_ -cnotin $presentSubjects }).Count) -le 20
        foreach ($cred in $credentials) {
            if ($cred['name'] -like 'gh-*' -and $cred['subject'] -cnotin $expectedSubjects) {
                @{ IdentityArgs = $identityArgs; Name = $cred['name']; CanDeferDelete = $canDeferDelete }
            }
        }
    }
    foreach ($cred in $stale) {
        $identityArgs = $cred.IdentityArgs
        $response = & az identity federated-credential delete @identityArgs --name $cred.Name --yes --only-show-errors 2>&1
        if ($LASTEXITCODE -eq 0) { continue }
        $detail = ($response -join "`n").Trim()
        if ($PreStack -and $detail -match '(?m)^\s*(?:ERROR:\s*)?(?:\(|Code:\s*)?DenyAssignmentAuthorizationFailed\b') {
            if ($cred.CanDeferDelete) { continue }
            throw 'Update the stack to exclude Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/delete before rotating credentials that would exceed 20 per identity.'
        }
        throw "Azure CLI federated credential delete failed (exit ${LASTEXITCODE}): $detail"
    }
}

if (-not (Test-Path -LiteralPath $ParametersFile -PathType Leaf)) { throw "ParametersFile '$ParametersFile' does not exist." }
if ($Apply -and [string]::IsNullOrWhiteSpace($DenySettingsMode)) { throw '-DenySettingsMode is required with -Apply.' }
if ($ExistingSubnetName -and -not $ExistingVNetName) { throw '-ExistingVNetName is required with -ExistingSubnetName.' }
if ($FallbackCreateVNetParametersFile) {
    if (-not $ExistingVNetName) { throw '-ExistingVNetName is required with -FallbackCreateVNetParametersFile.' }
    if (-not (Test-Path -LiteralPath $FallbackCreateVNetParametersFile -PathType Leaf)) {
        throw "FallbackCreateVNetParametersFile '$FallbackCreateVNetParametersFile' does not exist."
    }
}

$effectiveParametersFile = $ParametersFile
$usingFallback = $false
Invoke-AzureCli account set --subscription $SubscriptionId
$networkRg = if ($ExistingVNetResourceGroupName) { $ExistingVNetResourceGroupName } else { $ResourceGroupName }
$vnetArgs = @('vnet', 'show', '--resource-group', $networkRg, '--name', $ExistingVNetName)
$subnetArgs = @('vnet', 'subnet', 'show', '--resource-group', $networkRg, '--vnet-name', $ExistingVNetName, '--name', $ExistingSubnetName)
if ($FallbackCreateVNetParametersFile) {
    $usingFallback = -not (Find-ExistingNetworkId $vnetArgs) -or ($ExistingSubnetName -and -not (Find-ExistingNetworkId $subnetArgs))
    if ($usingFallback) {
        if ($Scope -eq 'rg' -and [string](Invoke-AzureCli group exists --subscription $SubscriptionId --name $ResourceGroupName --output tsv) -ne 'true') {
            throw "Runner resource group '$ResourceGroupName' does not exist. Use -Scope sub with a subscription-scoped fallback parameter file."
        }
        $effectiveParametersFile = $FallbackCreateVNetParametersFile
        $AllowOwnedVNet = $true
    }
}
else {
    if ($ExistingVNetName) {
        Assert-Resolved (Invoke-AzureCli network @vnetArgs --query id --output tsv) 'Existing VNet'
    }
    if ($ExistingSubnetName) {
        Assert-Resolved (Invoke-AzureCli network @subnetArgs --query id --output tsv) 'Existing subnet'
    }
}
if ($ExistingNsgName -and -not $usingFallback) {
    Assert-Resolved (Invoke-AzureCli network nsg show --resource-group $networkRg --name $ExistingNsgName --query id --output tsv) 'Existing NSG'
}

$templateName = if ($Scope -eq 'rg') { '../resources.bicep' } else { '../main.bicep' }
$templateFile = (Resolve-Path (Join-Path $PSScriptRoot $templateName)).Path
$python = if ($env:PYTHON_BIN) { $env:PYTHON_BIN } elseif (Get-Command python3 -ErrorAction SilentlyContinue) { 'python3' } else { 'python' }
if ($Apply -and -not $SkipBranchGuard) {
    $repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
    $branchGuard = Join-Path $repositoryRoot '.github/scripts/_guard_branch.py'
    $null = & $python $branchGuard --entrypoint $templateFile --parameters $effectiveParametersFile --apply
    if ($LASTEXITCODE -ne 0) { throw "_guard_branch.py failed with exit code $LASTEXITCODE." }
}

if ($RunnerMode -eq 'apnHosted') {
    $state = ([string](Invoke-AzureCli provider show --namespace GitHub.Network --query registrationState --output tsv)).Trim()
    if ($state -ne 'Registered') {
        if (-not $Apply) {
            Write-Warning "GitHub.Network registration state is '$state'; register it or re-run with -Apply to register it before deployment."
        }
        else {
            Invoke-AzureCli provider register --namespace GitHub.Network --wait --output none
        }
    }
}

Invoke-Bicep lint $templateFile
$compiled = Invoke-Bicep build-params $effectiveParametersFile
$workflowOidc = $null
if ($Apply) {
    $compiled = ConvertFrom-Json -InputObject ($compiled -join "`n") -AsHashtable
    if ($compiled['parametersJson']) { $compiled = ConvertFrom-Json -InputObject $compiled['parametersJson'] -AsHashtable }
    $oidcParameter = $compiled['parameters']['workflowOidc']
    if ($oidcParameter) { $workflowOidc = $oidcParameter['value'] }
}
$scopeArgs = if ($Scope -eq 'rg') { @('--resource-group', $ResourceGroupName) } else { @('--location', $Location) }
$cliScope = if ($Scope -eq 'rg') { 'group' } else { 'sub' }
$validationLevel = if ($Apply) { 'Provider' } else { 'ProviderNoRbac' }
$deploymentArgs = @($cliScope, 'what-if', '--name', $StackName, '--subscription', $SubscriptionId) + $scopeArgs + @('--template-file', $templateFile, '--parameters', $effectiveParametersFile,
    '--validation-level', $validationLevel, '--result-format', 'FullResourcePayloads', '--no-pretty-print', '--output', 'json')
$whatIfPath = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetRandomFileName())
try {
    $whatIf = Invoke-AzureCli deployment @deploymentArgs
    Set-Content -LiteralPath $whatIfPath -Value $whatIf -Encoding utf8
    $guardArgs = @((Join-Path $PSScriptRoot 'guard_whatif.py'), '--input', $whatIfPath)
    if ($Scope -eq 'sub' -or $AllowOwnedVNet) { $guardArgs += @('--owned-rg-id', "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName") }
    if ($AllowOwnedVNet) { $guardArgs += '--allow-owned-vnet' }
    if ($ApprovedSupernet) { $guardArgs += @('--approved-supernet', $ApprovedSupernet) }
    if ($ReservedCidrsFile) { $guardArgs += @('--reserved-cidrs-file', $ReservedCidrsFile) }
    $null = & $python @guardArgs
    if ($LASTEXITCODE -ne 0) { throw "guard_whatif.py failed with exit code $LASTEXITCODE." }
}
finally {
    if (Test-Path -LiteralPath $whatIfPath) { Remove-Item -LiteralPath $whatIfPath }
}

$gitHubId = ''
$runnerVnetResourceId = ''
$runnerSubnetResourceId = ''
$runnerOutput = $null
if ($Apply) {
    if ($null -ne $workflowOidc) {
        # Free capacity for replacement credentials before the stack writes any new ones.
        $preview = ConvertFrom-Json -InputObject ($whatIf -join "`n") -AsHashtable
        $identityIds = Get-WorkflowIdentityIds $preview['changes'] $compiled['parameters'] $workflowOidc
        Remove-StaleWorkflowCredentials $identityIds $workflowOidc -PreStack
    }
    $createArgs = @('stack', $cliScope, 'create', '--name', $StackName, '--subscription', $SubscriptionId) + $scopeArgs + @('--template-file', $templateFile, '--parameters', $effectiveParametersFile,
        '--action-on-unmanage', 'detachAll', '--deny-settings-mode', $DenySettingsMode)
    if ($DenySettingsMode -ne 'none') {
        $createArgs += '--deny-settings-apply-to-child-scopes'
        if ($null -ne $workflowOidc) {
            # The managed UAMI's deny assignment would otherwise cover detached credentials too.
            $createArgs += '--deny-settings-excluded-actions', 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/delete'
        }
    }
    $createArgs += @('--yes', '--output', 'json')
    $stackRaw = @(Invoke-AzureCli @createArgs)
    $stack = if ($stackRaw.Count -eq 1 -and $stackRaw[0] -isnot [string]) { $stackRaw[0] } else { ($stackRaw -join [Environment]::NewLine) | ConvertFrom-Json }
    $runnerStamp = Get-Prop (Get-Prop $stack 'outputs') 'runnerStamp'
    $runnerValue = Get-Prop $runnerStamp 'value'
    $runnerOutput = if ($runnerValue) { $runnerValue } else { $runnerStamp }
    if ($null -ne $workflowOidc) {
        # Check again against the identities returned by the stack.
        Remove-StaleWorkflowCredentials @{
            plan = [string](Get-Prop $runnerOutput 'planManagedIdentityResourceId')
            apply = [string](Get-Prop $runnerOutput 'applyManagedIdentityResourceId')
        } $workflowOidc
    }
    $runnerVnetResourceId = [string](Get-Prop $runnerOutput 'runnerVnetResourceId')
    $runnerSubnetResourceId = [string](Get-Prop $runnerOutput 'runnerSubnetResourceId')
    if ($RunnerMode -eq 'apnHosted') {
        $networkSettingsResourceId = [string](Get-Prop $runnerOutput 'githubNetworkSettingsResourceId')
        if (-not [string]::IsNullOrWhiteSpace($networkSettingsResourceId)) {
            $gitHubId = [string](Invoke-AzureCli resource show --ids $networkSettingsResourceId.Trim() `
                --api-version 2024-04-02 --query tags.GitHubId --output tsv)
        }
        elseif (-not [string]::IsNullOrWhiteSpace($NetworkSettingsName)) {
            $gitHubId = [string](Invoke-AzureCli resource show --subscription $SubscriptionId --resource-group $ResourceGroupName `
                --name $NetworkSettingsName --resource-type GitHub.Network/networkSettings --api-version 2024-04-02 `
                --query tags.GitHubId --output tsv)
        }
        else {
            throw 'apnHosted apply requires githubNetworkSettingsResourceId output or -NetworkSettingsName to verify live tags.GitHubId.'
        }
        $gitHubId = $gitHubId.Trim()
        if ([string]::IsNullOrWhiteSpace($gitHubId)) {
            throw 'Live GitHub.Network/networkSettings resource did not return a non-empty tags.GitHubId.'
        }
    }
}

[pscustomobject]@{
    stackName = $StackName
    scope = $Scope
    runnerMode = $RunnerMode
    dryRun = (-not $Apply)
    whatIfGuarded = $true
    applied = [bool]$Apply
    gitHubId = $gitHubId
    effectiveParametersFile = $effectiveParametersFile
    runnerVnetResourceId = $runnerVnetResourceId
    runnerSubnetResourceId = $runnerSubnetResourceId
    planManagedIdentityResourceId = [string](Get-Prop $runnerOutput 'planManagedIdentityResourceId')
    planManagedIdentityClientId = [string](Get-Prop $runnerOutput 'planManagedIdentityClientId')
    planManagedIdentityPrincipalId = [string](Get-Prop $runnerOutput 'planManagedIdentityPrincipalId')
    applyManagedIdentityResourceId = [string](Get-Prop $runnerOutput 'applyManagedIdentityResourceId')
    applyManagedIdentityClientId = [string](Get-Prop $runnerOutput 'applyManagedIdentityClientId')
    applyManagedIdentityPrincipalId = [string](Get-Prop $runnerOutput 'applyManagedIdentityPrincipalId')
}
