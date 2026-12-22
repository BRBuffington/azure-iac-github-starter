#Requires -Version 7.0

[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid] $SubscriptionId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ResourceGroupName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $StackName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ParametersFile,
    [string] $FallbackCarveSubnetParametersFile = '',
    [string] $FallbackCreateVNetParametersFile = '', [switch] $AllowOwnedVNet,
    [ValidateSet('rg', 'sub')][string] $Scope = 'rg',
    [ValidateSet('apnHosted', 'acaJob')][string] $RunnerMode = 'apnHosted',
    [ValidateNotNullOrEmpty()][string] $Location = 'eastus',
    [string] $ExistingVNetResourceGroupName = '', [string] $ExistingVNetName = '',
    [string] $ExistingSubnetName = '', [string] $ExistingNsgName = '',
    [string] $ApprovedSupernet = '', [string] $ReservedCidrsFile = '',
    [ValidateSet('', 'none', 'denyDelete', 'denyWriteAndDelete')][string] $DenySettingsMode = '',
    [string] $NetworkSettingsName = '', [switch] $Apply, [switch] $SkipBranchGuard, [switch] $ConfirmApplyEnvironmentProtected,
    [switch] $RefuseExistingSubnet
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
function Remove-StaleWorkflowCredentials($Outputs, $Oidc, [string] $TargetEnv) {
    foreach ($tier in 'plan', 'apply') {
        $id = Get-Prop $Outputs "${tier}ManagedIdentityResourceId"
        if (-not $id -or ($tier -eq 'apply' -and $Oidc['createApplyManagedIdentity'] -eq $false)) { continue }
        if ($id -notmatch '^/subscriptions/([^/]+)/resourceGroups/([^/]+)/providers/Microsoft\.ManagedIdentity/userAssignedIdentities/([^/]+)$') { throw "Invalid $tier identity resource ID." }
        $identityArgs = @('--subscription', $Matches[1], '--resource-group', $Matches[2], '--identity-name', $Matches[3])
        $envName = if ($tier -eq 'plan') { $TargetEnv } else { "$TargetEnv-apply" }
        $expectedSubjects = $Oidc['repositories'] | ForEach-Object { "repo:$($Oidc['githubOrganization'])/${_}:environment:$envName" }
        $credentials = ConvertFrom-Json -InputObject ((Invoke-AzureCli identity federated-credential list @identityArgs --output json) -join "`n") -AsHashtable -NoEnumerate
        if ($credentials -isnot [array]) { throw "Expected a federated credential list for the $tier managed identity." }
        foreach ($cred in $credentials | Where-Object { $_['name'] -cmatch '^gh-[a-z0-9]{13}$' -and $_['subject'] -cnotin $expectedSubjects }) {
            $null = Invoke-AzureCli identity federated-credential delete @identityArgs --name $cred['name'] --yes
        }
    }
}

if (-not (Test-Path -LiteralPath $ParametersFile -PathType Leaf)) { throw "ParametersFile '$ParametersFile' does not exist." }
if ($Apply -and [string]::IsNullOrWhiteSpace($DenySettingsMode)) { throw '-DenySettingsMode is required with -Apply.' }
if ($RefuseExistingSubnet -and [string]::IsNullOrWhiteSpace($ExistingSubnetName)) { throw '-ExistingSubnetName is required with -RefuseExistingSubnet.' }
if ($ExistingSubnetName -and -not $ExistingVNetName) { throw '-ExistingVNetName is required with -ExistingSubnetName.' }
if ($FallbackCarveSubnetParametersFile -and -not $ExistingSubnetName) { throw '-ExistingSubnetName is required with -FallbackCarveSubnetParametersFile.' }
foreach ($name in 'FallbackCarveSubnetParametersFile', 'FallbackCreateVNetParametersFile') {
    $file = $PSBoundParameters[$name]
    if (-not $file) { continue }
    if (-not $ExistingVNetName) { throw "-ExistingVNetName is required with -$name." }
    if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { throw "$name '$file' does not exist." }
}

$effectiveParametersFile = $ParametersFile
$usingFallback = $false
Invoke-AzureCli account set --subscription $SubscriptionId
$networkRg = if ($ExistingVNetResourceGroupName) { $ExistingVNetResourceGroupName } else { $ResourceGroupName }
$vnetArgs = @('vnet', 'show', '--resource-group', $networkRg, '--name', $ExistingVNetName)
$subnetArgs = @('vnet', 'subnet', 'show', '--resource-group', $networkRg, '--vnet-name', $ExistingVNetName, '--name', $ExistingSubnetName)
if ($FallbackCarveSubnetParametersFile -or $FallbackCreateVNetParametersFile) {
    $vnetId = Find-ExistingNetworkId $vnetArgs
    $subnetResolved = $vnetId -and (-not $ExistingSubnetName -or [bool](Find-ExistingNetworkId $subnetArgs))
    if ($vnetId -and -not $subnetResolved -and $FallbackCarveSubnetParametersFile) {
        $effectiveParametersFile = $FallbackCarveSubnetParametersFile
        $AllowOwnedVNet = $false
    } elseif (-not $subnetResolved) {
        if (-not $FallbackCreateVNetParametersFile) { throw 'Existing VNet did not resolve.' }
        if ($Scope -eq 'rg' -and [string](Invoke-AzureCli group exists --subscription $SubscriptionId --name $ResourceGroupName --output tsv) -ne 'true') {
            throw "Runner resource group '$ResourceGroupName' does not exist. Use -Scope sub with a subscription-scoped fallback parameter file."
        }
        $effectiveParametersFile = $FallbackCreateVNetParametersFile
        $AllowOwnedVNet = $true
        $usingFallback = $true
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
if ($RefuseExistingSubnet -and $effectiveParametersFile -eq $ParametersFile) {
    throw "Existing subnet '$ExistingSubnetName' resolved, but outbound access to GitHub was not confirmed. Set existingSubnetEgressConfirmed to true after verifying egress, or use another subnet name."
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

Invoke-Bicep lint $templateFile
$compiled = Invoke-Bicep build-params $effectiveParametersFile
if ($Apply) {
    $compiled = ($compiled -join "`n") | ConvertFrom-Json -AsHashtable
    if ($compiled['parametersJson']) { $compiled = $compiled['parametersJson'] | ConvertFrom-Json -AsHashtable }
    $workflowOidc = ($compiled['parameters']['workflowOidc'] ?? @{})['value']
    if ($null -ne $workflowOidc -and $workflowOidc['createApplyManagedIdentity'] -ne $false -and -not $ConfirmApplyEnvironmentProtected) {
        throw 'Standalone Apply UAMI federation requires -ConfirmApplyEnvironmentProtected after verifying GitHub <tier>-apply required reviewers.'
    }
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

$gitHubId = ''; $runnerVnetResourceId = ''; $runnerSubnetResourceId = ''
$runnerOutput = $null
if ($Apply) {
    $createArgs = @('stack', $cliScope, 'create', '--name', $StackName, '--subscription', $SubscriptionId) + $scopeArgs + @('--template-file', $templateFile, '--parameters', $effectiveParametersFile,
        '--action-on-unmanage', 'detachAll', '--deny-settings-mode', $DenySettingsMode)
    if ($DenySettingsMode -ne 'none') {
        $createArgs += '--deny-settings-apply-to-child-scopes'
        if ($null -ne $workflowOidc) { $createArgs += '--deny-settings-excluded-actions', 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/delete' }
    }
    $createArgs += @('--yes', '--output', 'json')
    $stackRaw = @(Invoke-AzureCli @createArgs)
    $stack = if ($stackRaw.Count -eq 1 -and $stackRaw[0] -isnot [string]) { $stackRaw[0] } else { ($stackRaw -join [Environment]::NewLine) | ConvertFrom-Json }
    $runnerStamp = Get-Prop (Get-Prop $stack 'outputs') 'runnerStamp'
    $runnerValue = Get-Prop $runnerStamp 'value'
    $runnerOutput = if ($runnerValue) { $runnerValue } else { $runnerStamp }
    if ($null -ne $workflowOidc) { Remove-StaleWorkflowCredentials $runnerOutput $workflowOidc ($workflowOidc['targetEnvironment'] ?? $compiled['parameters']['environmentName']['value']) }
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

$result = [ordered]@{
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
}
foreach ($tier in 'plan', 'apply') { foreach ($suffix in 'ResourceId', 'ClientId', 'PrincipalId') { $key = "${tier}ManagedIdentity$suffix"; $result[$key] = [string](Get-Prop $runnerOutput $key) } }
[pscustomobject]$result
