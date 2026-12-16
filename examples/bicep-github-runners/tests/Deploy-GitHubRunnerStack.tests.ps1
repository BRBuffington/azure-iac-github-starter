Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptPath = Join-Path $PSScriptRoot '../scripts/Deploy-GitHubRunnerStack.ps1'
$parametersFile = Join-Path $PSScriptRoot '../configs/runners-apn-eus-prd.bicepparam'
$createdParametersFile = Join-Path $PSScriptRoot '../configs/runners-apn-vnet-eus-prd.bicepparam'
$subscriptionId = '11111111-1111-1111-1111-111111111111'
$base = @{
    SubscriptionId = $subscriptionId
    ResourceGroupName = 'rg-runners-eus'
    StackName = 'stack-runners-eus'
    ParametersFile = $parametersFile
}
$global:azCalls = [Collections.Generic.List[string[]]]::new()
$global:bicepCalls = [Collections.Generic.List[string[]]]::new()
$global:guardArgs = $null
$global:branchGuardArgs = $null
$global:guardInput = ''
$global:guardExitCode = 0
$global:stackJson = '{"outputs":{"runnerStamp":{"value":{"githubNetworkSettingsId":"github-id-123"}}}}'
$global:resourceGitHubId = 'github-id-from-resource'
$global:providerRegistrationState = 'Registered'
$global:blankNetworkCommand = ''
$global:networkProbeError = ''
$global:resourceGroupExists = 'true'
$oldPythonBin = $env:PYTHON_BIN
$oldBicepBin = $env:BICEP_BIN
$env:PYTHON_BIN = 'python'
$env:BICEP_BIN = 'bicep'

function Assert-True { param([object] $Condition, [string] $Message) if (-not ([bool]$Condition)) { throw $Message } }
function Assert-Equal { param($Actual, $Expected, [string] $Message) if ($Actual -cne $Expected) { throw "$Message. Expected '$Expected', got '$Actual'." } }
function Assert-ContainsPair { param([string[]] $Call, [string] $Name, [string] $Value, [string] $Message) $i=[Array]::IndexOf($Call, $Name); Assert-True ($i -ge 0 -and $Call[$i + 1] -ceq $Value) $Message }
function Assert-Throws { param([scriptblock] $Action, [string] $Pattern) $hit=$false; $actual=""; try { & $Action } catch { $actual=$_.Exception.Message; $hit=$actual -like $Pattern }; Assert-True $hit "Expected throw matching '$Pattern'; actual: $actual" }
function Get-Call { param([string] $Pattern) $found = @($azCalls | Where-Object { ($_ -join ' ') -match $Pattern }); if ($found.Count) { return ,$found[0] } }
function Get-CallIndex {
    param([string] $Pattern)
    for ($i = 0; $i -lt $azCalls.Count; $i++) { if (($azCalls[$i] -join ' ') -match $Pattern) { return $i } }
    return -1
}
function Reset-Mocks {
    $global:azCalls.Clear(); $global:bicepCalls.Clear(); $global:guardArgs=$null; $global:branchGuardArgs=$null; $global:guardInput=''; $global:guardExitCode=0
    $global:stackJson='{"outputs":{"runnerStamp":{"value":{"githubNetworkSettingsId":"github-id-123","githubNetworkSettingsResourceId":"/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups/rg-runners-eus/providers/GitHub.Network/networkSettings/network-settings"}}}}'
    $global:resourceGitHubId='github-id-from-resource'; $global:providerRegistrationState='Registered'; $global:blankNetworkCommand=''; $env:BICEP_BIN='bicep'
    $global:networkProbeError=''; $global:resourceGroupExists='true'
    $global:compiledParams='{"parameters":{}}'; $global:credentials=@{}
    $global:whatIfJson='{"changes":[]}'; $global:credentialProbeErrors=@{}; $global:postStackCredentials=@{}
}
function az {
    $arguments = [string[]]$args
    $global:azCalls.Add($arguments)
    $global:LASTEXITCODE = 0
    $command = $arguments -join ' '
    switch -Regex ($command) {
        '^account set ' { return }
        '^bicep lint ' { return }
        '^bicep build-params ' { return $global:compiledParams }
        '^provider show ' { return $global:providerRegistrationState }
        '^provider register ' { return }
        '^group exists ' { return $global:resourceGroupExists }
        '^network (vnet show|vnet subnet show|nsg show) ' {
            if ($blankNetworkCommand -and $command.StartsWith($blankNetworkCommand)) {
                if ($networkProbeError) {
                    $global:LASTEXITCODE = 3
                    Write-Error "ERROR: ($networkProbeError) Azure network probe error" -ErrorAction Continue
                }
                return ''
            }
            if ($command -match '^network vnet show ') { return 'vnet-id' }
            if ($command -match 'nsg show') { return 'nsg-id' }
            return 'subnet-id'
        }
        '^deployment (group|sub) what-if ' { return $global:whatIfJson }
        '^stack (group|sub) create ' {
            $global:credentialProbeErrors.Clear()
            foreach ($id in $global:postStackCredentials.Keys) { $global:credentials[$id] += $global:postStackCredentials[$id] }
            return $stackJson
        }
        '^identity federated-credential list ' {
            $id = $arguments[[Array]::IndexOf($arguments, '--identity-name') + 1]
            if ($global:credentialProbeErrors[$id]) {
                $global:LASTEXITCODE = 3
                Write-Error "ERROR: ($($global:credentialProbeErrors[$id])) Azure federated credential list error" -ErrorAction Continue
                return
            }
            return (ConvertTo-Json -InputObject ($global:credentials[$id] ?? @()) -Compress)
        }
        '^identity federated-credential delete ' {
            $id = $arguments[[Array]::IndexOf($arguments, '--identity-name') + 1]
            $name = $arguments[[Array]::IndexOf($arguments, '--name') + 1]
            if ($name -eq 'gh-removed-apply' -and -not (Get-Call '^stack .* create ')) { $global:LASTEXITCODE = 3; Write-Error 'ERROR: (DenyAssignmentAuthorizationFailed) credential delete denied' -ErrorAction Continue; return }
            $global:credentials[$id] = @($global:credentials[$id] | Where-Object { $_.name -cne $name })
            return
        }
        '^resource show ' { return $resourceGitHubId }
        default { throw "Unexpected Azure CLI command: $command" }
    }
}
function bicep { $global:bicepCalls.Add([string[]]$args); $global:LASTEXITCODE=0; if ($args[0] -eq 'build-params') { return $global:compiledParams } }
function python {
    $invocation = [string[]]$args
    if ($invocation[0] -like '*_guard_branch.py') {
        $global:branchGuardArgs = $invocation
        $global:LASTEXITCODE = 0
        return
    }
    $global:guardArgs = $invocation
    $i = [Array]::IndexOf($global:guardArgs, '--input')
    $global:guardInput = $global:guardArgs[$i + 1]
    Assert-True (Test-Path -LiteralPath $global:guardInput) 'guard_whatif.py input must exist during invocation'
    $global:LASTEXITCODE = $global:guardExitCode
}

try {
    # 1. Apply fails before any Azure call without deny settings.
    Reset-Mocks
    Assert-Throws -Pattern '*-DenySettingsMode is required with -Apply.*' -Action { & $scriptPath @base -Apply }
    Assert-Equal $azCalls.Count 0 'Reject apply without deny settings before Azure calls'

    # 2. RG dry-run validates, guards, cleans up, and never creates a stack.
    Reset-Mocks
    $result = & $scriptPath @base -RunnerMode apnHosted
    Assert-Equal $result.dryRun $true 'Dry-run summary'
    Assert-Equal $result.whatIfGuarded $true 'Guarded summary'
    Assert-Equal $result.applied $false 'Not applied'
    Assert-Equal $result.effectiveParametersFile $parametersFile 'Summary returns the original parameters'
    Assert-Equal $result.runnerVnetResourceId '' 'Dry-run does not return a VNet ID'
    Assert-Equal $result.runnerSubnetResourceId '' 'Dry-run does not return a subnet ID'
    Assert-True ((Get-Call '^account set ') -ne $null) 'Select subscription'
    Assert-True ((Get-Call '^provider show --namespace GitHub\.Network ') -ne $null) 'Check provider in dry-run'
    $whatIf = Get-Call '^deployment group what-if '
    Assert-True ($whatIf -contains '--validation-level' -and $whatIf -contains 'ProviderNoRbac') 'Use ProviderNoRbac dry-run'
    Assert-ContainsPair $whatIf '--template-file' ((Resolve-Path (Join-Path $PSScriptRoot '../resources.bicep')).Path) 'RG what-if uses resource-group template'
    Assert-ContainsPair $whatIf '--subscription' $subscriptionId 'RG what-if explicitly selects subscription'
    Assert-True ($guardArgs -contains '--input') 'Invoke guard with temp file'
    Assert-True (-not ($guardArgs -contains '--owned-rg-id')) 'RG mode does not opt in to VNet ownership by default'
    Assert-True (-not (Test-Path -LiteralPath $guardInput)) 'Clean temp file after guard'
    Assert-True (-not (Get-Call '^stack .* create ')) 'Never create stack during dry-run'
    Assert-Equal $bicepCalls.Count 2 'Lint and build params'

    # 3. az bicep fallback uses file flags and stdout.
    Reset-Mocks
    $env:BICEP_BIN = ''
    & $scriptPath @base | Out-Null
    $fallbackLint = Get-Call '^bicep lint '
    $fallbackParams = Get-Call '^bicep build-params '
    Assert-True ($fallbackLint -ne $null) 'Fallback runs az bicep lint'
    Assert-ContainsPair $fallbackLint '--file' ((Resolve-Path (Join-Path $PSScriptRoot '../resources.bicep')).Path) 'Fallback lint passes --file'
    Assert-True ($fallbackParams -contains '--stdout') 'Fallback build-params passes --stdout'
    Assert-ContainsPair $fallbackParams '--file' $parametersFile 'Fallback build-params passes --file'

    # 4. A failed guard is fail-closed and still cleans up.
    Reset-Mocks
    $global:guardExitCode = 9
    Assert-Throws -Pattern '*guard_whatif.py failed with exit code 9.*' -Action { & $scriptPath @base -Apply -DenySettingsMode denyDelete }
    Assert-True (-not (Test-Path -LiteralPath $guardInput)) 'Clean temp file after guard failure'
    Assert-True (-not (Get-Call '^provider register ')) 'Never register provider after guard failure'
    Assert-True (-not (Get-Call '^stack .* create ')) 'Do not apply after guard failure'

    # 5. Case A: an already Registered provider is never registered again during apply.
    Reset-Mocks
    $global:providerRegistrationState = 'Registered'
    $stack = $global:stackJson | ConvertFrom-Json -AsHashtable
    $oidcNames = foreach ($tier in 'plan', 'apply') { foreach ($suffix in 'ResourceId', 'ClientId', 'PrincipalId') { "${tier}ManagedIdentity$suffix" } }
    foreach ($name in $oidcNames) { $stack.outputs.runnerStamp.value[$name] = "example-$name" }
    $global:stackJson = $stack | ConvertTo-Json -Depth 6
    $applied = & $scriptPath @base -Apply -DenySettingsMode denyDelete
    foreach ($name in $oidcNames) { Assert-Equal $applied.$name "example-$name" "Propagates $name from stack outputs" }
    Assert-Equal $applied.applied $true 'Applied summary'
    Assert-Equal $applied.gitHubId $resourceGitHubId 'Return live resource GitHubId'
    Assert-True ($branchGuardArgs -contains '--apply') 'Apply invokes the stale-checkout guard'
    Assert-True ($branchGuardArgs -contains '--entrypoint') 'Branch guard receives the selected template'
    Assert-True ((Get-Call '^provider show --namespace GitHub\.Network ') -ne $null) 'Check provider before apply what-if'
    Assert-True (-not (Get-Call '^provider register ')) 'Never register an already Registered provider'
    $liveShow = Get-Call '^resource show '
    Assert-True ((Get-CallIndex '^resource show ') -gt (Get-CallIndex '^stack group create ')) 'Read live provider tag after stack create'
    Assert-True ($liveShow -contains '--ids') 'Use stack output resource ID for live verification'
    $applyWhatIf = Get-Call '^deployment group what-if '
    Assert-True ($applyWhatIf -contains 'Provider') 'Use Provider validation on apply'
    $create = Get-Call '^stack group create '
    Assert-ContainsPair $create '--template-file' ((Resolve-Path (Join-Path $PSScriptRoot '../resources.bicep')).Path) 'RG stack create uses resource-group template'
    Assert-ContainsPair $create '--subscription' $subscriptionId 'RG stack create explicitly selects subscription'
    foreach ($expected in @('--action-on-unmanage','detachAll','--deny-settings-mode','denyDelete','--deny-settings-apply-to-child-scopes','--yes')) {
        Assert-True ($create -contains $expected) "Stack create must include $expected"
    }
    Assert-True (-not (Get-Call '^identity ')) 'No credential reconciliation without workflowOidc'
    $env:BICEP_BIN = ''
    $global:compiledParams = @{
        parametersJson = '{"parameters":{"orgPrefix":{"value":"example"},"environmentName":{"value":"prd"},"workflowOidc":{"value":{"githubOrganization":"example-org","repositories":["current"],"applyEnvironments":["prod-apply"],"applyManagedIdentityName":"id-custom-apply"}}}}'
    } | ConvertTo-Json
    $names = @{ plan = 'id-example-runners-plan-prd-eus'; apply = 'id-custom-apply' }
    $identityScope = "/subscriptions/$subscriptionId/resourceGroups/rg-runners-eus/providers/Microsoft.ManagedIdentity/userAssignedIdentities"
    foreach ($tier in 'plan', 'apply') {
        $stack.outputs.runnerStamp.value["${tier}ManagedIdentityResourceId"] = "$identityScope/$($names[$tier])"
        $environment = if ($tier -eq 'plan') { 'uat' } else { 'prod-apply' }
        $global:credentials[$names[$tier]] = @(
            @{ name = "gh-current-$tier"; subject = "repo:example-org/current:environment:$environment" }
            @{ name = "gh-removed-$tier"; subject = "repo:example-org/removed:environment:$environment" }
            @{ name = "other-$tier"; subject = "repo:example-org/removed:environment:$environment" }
        )
    }
    $global:credentials[$names.plan] += @{ name = 'gh-wrong-case'; subject = 'repo:Example-Org/current:environment:uat' }
    $global:postStackCredentials[$names.apply] = @{ name = 'gh-detached'; subject = 'repo:example-org/removed:environment:prod-apply' }
    $changes = @(
        @{ changeType = 'NoChange'; resourceId = "$identityScope/$($names.plan)" }
        @{ changeType = 'Modify'; resourceId = "$identityScope/$($names.apply)" }
        @{ changeType = 'Ignore'; resourceId = "$identityScope/id-example-runners-plan-prd-wus" }
        @{ changeType = 'NoChange'; resourceId = "$identityScope/id-example-runners-prd-eus" }
    )
    $global:whatIfJson = @{ changes = $changes } | ConvertTo-Json -Depth 4
    $global:stackJson = $stack | ConvertTo-Json -Depth 6
    $azCalls.Clear()
    & $scriptPath @base | Out-Null
    Assert-True (-not (Get-Call '^identity ')) 'Preview never reconciles credentials'
    $global:guardExitCode = 9
    Assert-Throws -Pattern '*guard_whatif.py failed*' -Action { & $scriptPath @base -Apply -DenySettingsMode denyDelete }
    Assert-True (-not (Get-Call '^identity ')) 'A rejected what-if prevents credential reconciliation'
    $global:guardExitCode = 0
    $global:credentialProbeErrors[$names.apply] = 'AuthorizationFailed'
    Assert-Throws -Pattern '*AuthorizationFailed*' -Action { & $scriptPath @base -Apply -DenySettingsMode denyDelete }
    Assert-True (-not (Get-Call '^identity federated-credential delete ')) 'An unexpected list failure prevents pruning either identity'
    Assert-True (-not (Get-Call '^stack .* create ')) 'An unexpected list failure blocks deployment'
    $global:credentialProbeErrors.Clear()
    $azCalls.Clear()
    & $scriptPath @base -Apply -DenySettingsMode denyDelete | Out-Null
    Assert-ContainsPair (Get-Call '^stack group create ') '--deny-settings-excluded-actions' `
        'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials/delete' 'Permit only FIC delete through the inherited stack deny'
    $deletes = @($azCalls | Where-Object { ($_ -join ' ') -match '^identity federated-credential delete ' })
    Assert-Equal $deletes.Count 5 'Only stale GitHub credentials are deleted, with one retry for the old deny assignment'
    $stackIndex = Get-CallIndex '^stack group create '
    $whatIfIndex = Get-CallIndex '^deployment group what-if '
    foreach ($tier in 'plan', 'apply') {
        $deleteIndex = Get-CallIndex "^identity federated-credential delete .*--identity-name $($names[$tier]) --name gh-removed-$tier --yes"
        Assert-True ($deleteIndex -gt $whatIfIndex -and $deleteIndex -lt $stackIndex) "Prune stale credentials on $tier before the stack update"
        Assert-Equal (($global:credentials[$names[$tier]].name | Sort-Object) -join ',') "gh-current-$tier,other-$tier" "Preserve current and non-gh credentials on $tier"
    }
    Assert-True ((Get-CallIndex '^identity federated-credential delete .*--name gh-detached ') -gt $stackIndex) 'Reconcile stale credentials after the stack update too'
    Assert-True ($azCalls | Select-Object -Skip ($stackIndex + 1) | Where-Object { $_ -contains 'gh-removed-apply' }) 'Retry the denied Apply credential during post-stack reconciliation'

    $azCalls.Clear()
    $global:credentials.Clear()
    $global:postStackCredentials.Clear()
    $global:credentialProbeErrors = @{ $names.plan = 'ResourceNotFound'; $names.apply = 'ParentResourceNotFound' }
    $global:whatIfJson = @{ changes = @($changes[0..1] | ForEach-Object { @{ changeType = 'Create'; resourceId = $_.resourceId } }) } | ConvertTo-Json -Depth 4
    & $scriptPath @base -Scope sub -Apply -DenySettingsMode denyDelete | Out-Null
    $stackIndex = Get-CallIndex '^stack sub create '
    foreach ($tier in 'plan', 'apply') {
        $listIndex = Get-CallIndex "^identity federated-credential list .*--identity-name $($names[$tier]) "
        Assert-True ($listIndex -ge 0 -and $listIndex -lt $stackIndex) "Day-0 missing $tier identity does not prevent stack creation"
    }
    Assert-True (-not (Get-Call '^identity federated-credential delete ')) 'Day-0 has nothing to prune'
    Reset-Mocks
    $global:stackJson = '{"outputs":{"runnerStamp":{"value":{"githubNetworkSettingsId":"github-id-123"}}}}'
    $resourceApplied = & $scriptPath @base -Apply -DenySettingsMode denyDelete -NetworkSettingsName 'network-settings'
    Assert-Equal $resourceApplied.gitHubId $resourceGitHubId 'Resolve GitHubId from named resource fallback'
    $resourceShow = Get-Call '^resource show '
    Assert-ContainsPair $resourceShow '--subscription' $subscriptionId 'Resource show explicitly selects subscription'

    Reset-Mocks
    $global:resourceGitHubId = ''
    Assert-Throws -Pattern '*non-empty tags.GitHubId*' -Action { & $scriptPath @base -Apply -DenySettingsMode denyDelete }
    Assert-True ((Get-CallIndex '^resource show ') -gt (Get-CallIndex '^stack group create ')) 'Blank live tag is checked after stack create'

    Reset-Mocks
    $global:stackJson = '{"outputs":{"runnerStamp":{"value":{"githubNetworkSettingsId":"github-id-123"}}}}'
    Assert-Throws -Pattern '*requires githubNetworkSettingsResourceId output or -NetworkSettingsName*' -Action {
        & $scriptPath @base -Apply -DenySettingsMode denyDelete
    }

    Reset-Mocks
    & $scriptPath @base -Apply -DenySettingsMode denyDelete -SkipBranchGuard -RunnerMode acaJob | Out-Null
    Assert-True ($branchGuardArgs -eq $null) 'SkipBranchGuard is an explicit apply-only break glass'

    # 6. Case B: apply registers a NotRegistered provider before Provider-level what-if.
    Reset-Mocks
    $global:providerRegistrationState = 'NotRegistered'
    & $scriptPath @base -Apply -DenySettingsMode denyDelete | Out-Null
    $registerIndex = Get-CallIndex '^provider register --namespace GitHub\.Network --wait --output none'
    Assert-True ($registerIndex -ge 0) 'Register a NotRegistered provider during apply'
    Assert-True ($registerIndex -lt (Get-CallIndex '^deployment group what-if ')) 'Register provider before Provider-level what-if'
    $applyWhatIf = Get-Call '^deployment group what-if '
    Assert-True ($applyWhatIf -contains '--validation-level' -and $applyWhatIf -contains 'Provider') 'Apply uses Provider-level what-if'

    # 7. Case C: dry-run warns for a NotRegistered provider and never mutates subscriptions.
    Reset-Mocks
    $global:providerRegistrationState = 'NotRegistered'
    $registrationWarnings = @()
    & $scriptPath @base -RunnerMode apnHosted -WarningVariable registrationWarnings 3>$null | Out-Null
    Assert-True (-not (Get-Call '^provider register ')) 'Dry-run never registers the provider'
    Assert-Equal ([string]$registrationWarnings[0]) "GitHub.Network registration state is 'NotRegistered'; register it or re-run with -Apply to register it before deployment." 'Warn with registration guidance'

    # 8. Subscription scope owns the RG boundary and 'none' omits child deny flag.
    Reset-Mocks
    & $scriptPath @base -Scope sub -Apply -DenySettingsMode none -RunnerMode acaJob | Out-Null
    Assert-True ($guardArgs -contains '--owned-rg-id') 'Pass owned RG to guard'
    Assert-Equal $guardArgs[[Array]::IndexOf($guardArgs, '--owned-rg-id') + 1] "/subscriptions/$subscriptionId/resourceGroups/rg-runners-eus" 'Owned RG value'
    $subWhatIf = Get-Call '^deployment sub what-if '
    $subCreate = Get-Call '^stack sub create '
    Assert-ContainsPair $subWhatIf '--template-file' ((Resolve-Path (Join-Path $PSScriptRoot '../main.bicep')).Path) 'Subscription what-if uses subscription template'
    Assert-ContainsPair $subWhatIf '--subscription' $subscriptionId 'Subscription what-if explicitly selects subscription'
    Assert-ContainsPair $subCreate '--template-file' ((Resolve-Path (Join-Path $PSScriptRoot '../main.bicep')).Path) 'Subscription stack create uses subscription template'
    Assert-ContainsPair $subCreate '--subscription' $subscriptionId 'Subscription stack create explicitly selects subscription'
    Assert-True (-not ($subCreate -contains '--deny-settings-apply-to-child-scopes')) 'Omit child deny flag for none'

    # 9. Existing VNet/subnet/NSG preflights all fail closed on blank results.
    foreach ($case in @(
        @{ Blank='network vnet show '; Args=@{ ExistingVNetName='vnet-existing' } },
        @{ Blank='network vnet subnet show '; Args=@{ ExistingVNetName='vnet-existing'; ExistingSubnetName='snet-existing' } },
        @{ Blank='network nsg show '; Args=@{ ExistingNsgName='nsg-existing' } }
    )) {
        Reset-Mocks
        $global:blankNetworkCommand = $case.Blank
        $extra = $case.Args
        Assert-Throws -Pattern '*did not resolve*' -Action { & $scriptPath @base @extra }
    }

    # 10. Explicit owned-VNet mode forwards the guard flags in subscription scope.
    Reset-Mocks
    $subBase = $base.Clone()
    $subBase.ParametersFile = Join-Path $PSScriptRoot '../configs/runners-apn-vnet-eus-prd.sub.bicepparam'
    $direct = & $scriptPath @subBase -Scope sub -AllowOwnedVNet -ApprovedSupernet '10.240.16.0/20'
    Assert-Equal $direct.effectiveParametersFile $subBase.ParametersFile 'Direct create uses the selected subscription config'
    Assert-True ($guardArgs -contains '--allow-owned-vnet') 'Forward explicit VNet ownership'
    $ownedRg = "/subscriptions/$subscriptionId/resourceGroups/rg-runners-eus"
    Assert-ContainsPair $guardArgs '--owned-rg-id' $ownedRg 'Forward owned RG to guard'
    Assert-ContainsPair $guardArgs '--approved-supernet' '10.240.16.0/20' 'Forward approved CIDR'

    # 11. Probe the subnet only if the VNet exists; healthy existing networks use the original config.
    $fallback = @{
        ExistingVNetName = 'vnet-existing'
        ExistingSubnetName = 'snet-existing'
        FallbackCreateVNetParametersFile = $createdParametersFile
    }
    Reset-Mocks
    $existing = & $scriptPath @base @fallback
    Assert-Equal $existing.effectiveParametersFile $parametersFile 'Existing VNet and subnet use original config'
    Assert-True ((Get-CallIndex '^network vnet subnet show ') -ge 0) 'Probe a specified subnet'
    Assert-True (-not ($guardArgs -contains '--allow-owned-vnet')) 'Existing path does not automatically allow VNet changes'
    Assert-True (-not (Get-Call '^group exists ')) 'Check runner RG only on RG fallback'
    foreach ($missing in 'network vnet show ', 'network vnet subnet show ') {
        Reset-Mocks
        $global:blankNetworkCommand = $missing
        $global:networkProbeError = 'ResourceNotFound'
        $global:stackJson = '{"outputs":{"runnerStamp":{"value":{"runnerVnetResourceId":"vnet-id","runnerSubnetResourceId":"subnet-id","githubNetworkSettingsResourceId":"settings-id"}}}}'
        $created = & $scriptPath @base @fallback -Apply -DenySettingsMode none
        Assert-Equal $created.effectiveParametersFile $createdParametersFile 'Missing network selects fallback config'
        Assert-Equal $created.runnerVnetResourceId 'vnet-id' 'Return applied VNet output'
        Assert-Equal $created.runnerSubnetResourceId 'subnet-id' 'Return applied subnet output'
        Assert-Equal $bicepCalls[1][1] $createdParametersFile 'Compile the fallback config'
        Assert-ContainsPair $branchGuardArgs '--parameters' $createdParametersFile 'Branch-guard the fallback config'
        Assert-ContainsPair (Get-Call '^deployment group what-if ') '--parameters' $createdParametersFile 'Preview the fallback config'
        Assert-ContainsPair (Get-Call '^stack group create ') '--parameters' $createdParametersFile 'Apply the previewed config'
        Assert-ContainsPair $guardArgs '--owned-rg-id' $ownedRg 'Set owned RG on fallback'
        Assert-True ($guardArgs -contains '--allow-owned-vnet') 'Enable VNet ownership on fallback'
        Assert-True ((Get-Call '^group exists ') -ne $null) 'Check that the fallback target RG exists'
    }

    # 12. Do not select fallback on permission errors or preview against a missing RG.
    Reset-Mocks
    $global:blankNetworkCommand = 'network vnet show '
    $global:networkProbeError = 'AuthorizationFailed'
    Assert-Throws -Pattern '*network probe failed*AuthorizationFailed*' -Action { & $scriptPath @base @fallback }
    Assert-True (-not (Get-Call '^deployment ')) 'Do not preview on authorization failure'
    Reset-Mocks
    $global:blankNetworkCommand = 'network vnet show '
    $global:resourceGroupExists = 'false'
    Assert-Throws -Pattern '*Use -Scope sub*' -Action { & $scriptPath @base @fallback }
    Assert-True (-not (Get-Call '^deployment ')) 'Require subscription scope before a missing RG can be created'
}
finally {
    $env:PYTHON_BIN = $oldPythonBin
    $env:BICEP_BIN = $oldBicepBin
}
Write-Output 'All Deploy-GitHubRunnerStack.ps1 unit tests passed.'
