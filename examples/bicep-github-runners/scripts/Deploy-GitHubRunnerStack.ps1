#Requires -Version 7.0

[CmdletBinding()]
param(
    [Parameter(Mandatory)][guid] $SubscriptionId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ResourceGroupName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $StackName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()][string] $ParametersFile,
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
        else { $null = & $env:BICEP_BIN build-params $File --stdout }
        if ($LASTEXITCODE -ne 0) { throw "Bicep failed with exit code $LASTEXITCODE." }
        return
    }
    if ($Command -eq 'lint') { $null = Invoke-AzureCli bicep lint --file $File }
    else { $null = Invoke-AzureCli bicep build-params --file $File --stdout }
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

if (-not (Test-Path -LiteralPath $ParametersFile -PathType Leaf)) { throw "ParametersFile '$ParametersFile' does not exist." }
if ($Apply -and [string]::IsNullOrWhiteSpace($DenySettingsMode)) { throw '-DenySettingsMode is required with -Apply.' }
if ($ExistingSubnetName -and -not $ExistingVNetName) { throw '-ExistingVNetName is required with -ExistingSubnetName.' }

$templateName = if ($Scope -eq 'rg') { '../resources.bicep' } else { '../main.bicep' }
$templateFile = (Resolve-Path (Join-Path $PSScriptRoot $templateName)).Path
$python = if ($env:PYTHON_BIN) { $env:PYTHON_BIN } elseif (Get-Command python3 -ErrorAction SilentlyContinue) { 'python3' } else { 'python' }
if ($Apply -and -not $SkipBranchGuard) {
    $repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path
    $branchGuard = Join-Path $repositoryRoot '.github/scripts/_guard_branch.py'
    $null = & $python $branchGuard --entrypoint $templateFile --parameters $ParametersFile --apply
    if ($LASTEXITCODE -ne 0) { throw "_guard_branch.py failed with exit code $LASTEXITCODE." }
}

Invoke-AzureCli account set --subscription $SubscriptionId
$networkRg = if ($ExistingVNetResourceGroupName) { $ExistingVNetResourceGroupName } else { $ResourceGroupName }
if ($ExistingVNetName) {
    Assert-Resolved (Invoke-AzureCli network vnet show --resource-group $networkRg --name $ExistingVNetName --query id --output tsv) 'Existing VNet'
}
if ($ExistingSubnetName) {
    Assert-Resolved (Invoke-AzureCli network vnet subnet show --resource-group $networkRg --vnet-name $ExistingVNetName --name $ExistingSubnetName --query id --output tsv) 'Existing subnet'
}
if ($ExistingNsgName) {
    Assert-Resolved (Invoke-AzureCli network nsg show --resource-group $networkRg --name $ExistingNsgName --query id --output tsv) 'Existing NSG'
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
Invoke-Bicep build-params $ParametersFile
$scopeArgs = if ($Scope -eq 'rg') { @('--resource-group', $ResourceGroupName) } else { @('--location', $Location) }
$cliScope = if ($Scope -eq 'rg') { 'group' } else { 'sub' }
$validationLevel = if ($Apply) { 'Provider' } else { 'ProviderNoRbac' }
$deploymentArgs = @($cliScope, 'what-if', '--name', $StackName, '--subscription', $SubscriptionId) + $scopeArgs + @('--template-file', $templateFile, '--parameters', $ParametersFile,
    '--validation-level', $validationLevel, '--result-format', 'FullResourcePayloads', '--no-pretty-print', '--output', 'json')
$whatIfPath = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetRandomFileName())
try {
    $whatIf = Invoke-AzureCli deployment @deploymentArgs
    Set-Content -LiteralPath $whatIfPath -Value $whatIf -Encoding utf8
    $guardArgs = @((Join-Path $PSScriptRoot 'guard_whatif.py'), '--input', $whatIfPath)
    if ($Scope -eq 'sub') { $guardArgs += @('--owned-rg-id', "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName") }
    if ($ApprovedSupernet) { $guardArgs += @('--approved-supernet', $ApprovedSupernet) }
    if ($ReservedCidrsFile) { $guardArgs += @('--reserved-cidrs-file', $ReservedCidrsFile) }
    $null = & $python @guardArgs
    if ($LASTEXITCODE -ne 0) { throw "guard_whatif.py failed with exit code $LASTEXITCODE." }
}
finally {
    if (Test-Path -LiteralPath $whatIfPath) { Remove-Item -LiteralPath $whatIfPath }
}

$gitHubId = ''
if ($Apply) {
    $createArgs = @('stack', $cliScope, 'create', '--name', $StackName, '--subscription', $SubscriptionId) + $scopeArgs + @('--template-file', $templateFile, '--parameters', $ParametersFile,
        '--action-on-unmanage', 'detachAll', '--deny-settings-mode', $DenySettingsMode)
    if ($DenySettingsMode -ne 'none') { $createArgs += '--deny-settings-apply-to-child-scopes' }
    $createArgs += @('--yes', '--output', 'json')
    $stackRaw = @(Invoke-AzureCli @createArgs)
    $stack = if ($stackRaw.Count -eq 1 -and $stackRaw[0] -isnot [string]) { $stackRaw[0] } else { ($stackRaw -join [Environment]::NewLine) | ConvertFrom-Json }
    $runnerStamp = Get-Prop (Get-Prop $stack 'outputs') 'runnerStamp'
    $runnerValue = Get-Prop $runnerStamp 'value'
    if ($RunnerMode -eq 'apnHosted') {
        $runnerOutput = if ($runnerValue) { $runnerValue } else { $runnerStamp }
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
}
