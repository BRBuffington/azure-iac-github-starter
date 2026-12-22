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

function Write-StageBanner($Number, $Title) { Write-Host "`nSTAGE $Number/5 $([char]0x2014) $Title" }
function Read-DefaultPrompt($Name, $Default, [hashtable] $InputState) {
    $hint = "$Name [$($Default -join ', ')]"
    $reply = if ($PromptReader) { & $PromptReader $hint } else { Read-Host $hint }
    $useDefault = [string]::IsNullOrWhiteSpace($reply)
    if ($InputState) {
        $InputState.UsedDefault = $useDefault
        $InputState.Back = -not $useDefault -and $reply.Trim() -in '<', 'back'
        if ($InputState.Back) { return }
    }
    if ($useDefault) { return ,$Default }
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
function Read-Fields([string[]] $Names, [hashtable] $Conditions) {
    if ($NonInteractive) { return }
    Write-Host 'Tip: press Enter to accept [default], or type < to go back.'
    $history = [Collections.Generic.List[int]]::new()
    $inputState = @{ Back = $false; UsedDefault = $false }
    $inferTier = $null -eq $saved['targetEnvironment']
    $parent = Split-Path -Parent $ConfigPath
    for ($index = 0; $index -lt $Names.Count;) {
        $name = $Names[$index]
        if ($Conditions.ContainsKey($name) -and -not (& $Conditions[$name])) { $index++; continue }
        $default = $cfg[$name]
        $label = $name
        if ($name -eq 'runnerEgressChoice') {
            Write-Host @'
  1. Create a route table to the hub firewall (enter the firewall's private IP)
  2. Use an existing route table (enter its resource ID)
  3. Already handled (for example, Virtual WAN)
Created subnets have no default outbound access. Choices 1 and 2 require the runner VNet to be peered to the hub and a firewall that allows GitHub domains without TLS inspection. The wizard does not create peering.
An existing route table must be in the same subscription and region as the runner subnet.
'@
            $label = 'How will runners reach GitHub?'
        }
        if ($name -eq 'existingSubnetEgressConfirmed') {
            $label = if (Test-NewSubnetCandidate) {
                "If $(Get-RunnerSubnetName) already exists, does it already have outbound access to GitHub? (y/n; answer n if it does not exist yet)"
            } else { 'Confirm outbound access to GitHub is already in place on the existing subnet (y/n; the wizard does not change it)' }
        }
        if ($name -eq 'firewallNextHopIpAddress' -and -not $default) {
            $nextHop = Find-SpokeNextHop
            if (-not $nextHop -and $cfg.hubSubscriptionId -match "\A$guidPattern\z") {
                $nextHop = Get-HubFirewallDefault -NextHop
            }
            if ($nextHop) { $default = $nextHop }
        }
        $answer = Read-DefaultPrompt $label $default $inputState
        if ($inputState.Back) {
            if ($history.Count) {
                $index = $history[$history.Count - 1]
                $history.RemoveAt($history.Count - 1)
            } else { Write-Host 'Already at the first prompt.' }
            continue
        }
        if ($name -eq 'targetEnvironment') {
            Assert-TargetTier $answer
            if (-not $inputState.UsedDefault) { $inferTier = $false }
        }
        if ($name -eq 'bootstrapOidc' -and -not $answer -and $hadRecordedOidcIdentity) {
            throw 'Refusing to disable bootstrapOidc while Plan/Apply identities are recorded; revoke existing trust first.'
        }
        if ($name -eq 'organization' -and $cfg.organization -and $cfg.organization -ne $answer) {
            $cfg.githubBusinessId = ''
            Clear-AzureHandoff
        }
        if ($name -eq 'runnerEgressChoice' -and $answer -notin '1', '2', '3') { throw $egressChoiceError }
        if ($name -eq 'existingSubnetEgressConfirmed' -and -not $answer -and -not (Test-NewSubnetCandidate)) { throw $existingEgressError }
        if ($name -in 'subscriptionId', 'resourceGroupName', 'location', 'existingSubnetResourceId', 'existingVNetName',
            'existingVNetResourceGroupName', 'existingSubnetName' -and $cfg[$name] -ne $answer) { $cfg.existingSubnetEgressConfirmed = $false }
        $cfg[$name] = $answer
        if ($name -eq 'stackName' -and -not $inputState.UsedDefault) { $cfg.autoStackName = '' }
        if ($name -eq 'resourceGroupName' -and $inferTier) { $cfg.targetEnvironment = Get-InferredTier }
        if ($name -in 'resourceGroupName', 'targetEnvironment') { Update-StackNameDefault }
        # A resumed wizard must not treat a handoff for the old target as current.
        if ($azure) {
            if (Reset-ChangedNetworkTarget) { Clear-AzureHandoff }
            if ($savedTarget -cne (Get-BootstrapTarget)) { Clear-AzureHandoff }
        }
        if (Test-Path -LiteralPath $parent -PathType Container) { Save-Inputs }
        $history.Add($index)
        $index++
    }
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
function Get-DiscoveryList([string[]] $Arguments) {
    $probe = Invoke-BootstrapCli az $Arguments -AllowFailure
    if ($probe.ExitCode -ne 0) { return }
    try { $items = ConvertFrom-Json -InputObject $probe.Output -AsHashtable -NoEnumerate }
    catch { return }
    if ($items -is [array]) { return ,$items }
}
function Find-SpokeNextHop {
    if ($cfg.subscriptionId -notmatch "^$guidPattern$" -or (-not $CliInvoker -and -not (Get-Command az -ErrorAction SilentlyContinue))) { return }
    if ((Invoke-BootstrapCli az @('account', 'show', '-o', 'none') -AllowFailure).ExitCode -ne 0) { return }
    $ips = Get-DiscoveryList @('network', 'route-table', 'list', '--subscription', $cfg.subscriptionId,
        '--query', "[].routes[?addressPrefix=='0.0.0.0/0' && nextHopType=='VirtualAppliance'].nextHopIpAddress | []", '-o', 'json')
    if (-not $ips) { return }
    $candidate = $ips[0]
    if ($candidate -isnot [string] -or $candidate -notmatch "\A$ipv4Pattern\z") { return }
    foreach ($ip in $ips) { if ($ip -isnot [string] -or $ip -cne $candidate) { return } }
    return $candidate
}
function Get-HubFirewallDefault([switch] $NextHop) {
    if ($NextHop -and (-not $CliInvoker -and -not (Get-Command az -ErrorAction SilentlyContinue))) { return }
    $firewalls = Get-DiscoveryList @('network', 'firewall', 'list', '--subscription', $cfg.hubSubscriptionId, '-o', 'json')
    if (-not $firewalls -or $firewalls.Count -ne 1 -or $firewalls[0] -isnot [System.Collections.IDictionary]) { return }
    $firewall = $firewalls[0]
    $policy = $firewall['firewallPolicy']
    if ($policy -isnot [System.Collections.IDictionary] -or $policy['id'] -isnot [string] -or
        $policy['id'] -notmatch "/resourceGroups/($resourceGroupPattern)/providers/Microsoft\.Network/firewallPolicies/($networkNamePattern)\z") { return }
    if ($NextHop) {
        $configs = $firewall['ipConfigurations']
        if ($configs -is [array] -and $configs.Count -gt 0 -and $configs[0] -is [System.Collections.IDictionary]) {
            $ip = $configs[0]['privateIPAddress']
            if ($ip -is [string] -and $ip -match "\A$ipv4Pattern\z") { return $ip }
        }
    } else {
        if (-not $cfg.hubFirewallResourceGroup) { $cfg.hubFirewallResourceGroup = $Matches[1] }
        if (-not $cfg.hubFirewallPolicyName) { $cfg.hubFirewallPolicyName = $Matches[2] }
    }
}
function Test-NetworkCandidate([string] $Mode) {
    $hasExistingNetwork = $cfg.existingSubnetResourceId -or $cfg.existingVNetName
    switch ($Mode) {
        'existing' { $cfg.networkModeSelected -notin 'carve', 'vnet' -and $hasExistingNetwork }
        'carve' { $cfg.networkModeSelected -ne 'vnet' -and $hasExistingNetwork -and [bool]$cfg.carveRunnerSubnetPrefix }
        'vnet' { $cfg.networkModeSelected -ne 'carve' -and [bool]$cfg.createVNetAddressPrefix }
    }
}
function Test-NewSubnetCandidate { (Test-NetworkCandidate carve) -or (Test-NetworkCandidate vnet) }
function Get-RunnerSubnetName {
    if ($cfg.existingSubnetResourceId -match $subnetPattern) { return $Matches[4] }
    if ($cfg.existingSubnetName) { return $cfg.existingSubnetName }
    $parts = Get-ResourceGroupParts
    $tier = if ($parts) { $parts.env } else { $cfg.targetEnvironment }
    return "snet-runners-$($tier.ToLowerInvariant())"
}
function Assert-RunnerEgress {
    if (Test-NewSubnetCandidate) {
        switch ($cfg.runnerEgressChoice) {
            '1' {
                if ($cfg.firewallNextHopIpAddress -notmatch "\A$ipv4Pattern\z") {
                    throw "Enter the hub firewall's private IPv4 address. $egressChoiceError"
                }
            }
            '2' {
                if ($cfg.routeTableResourceId -notmatch $routeTablePattern) { throw "Enter a full Azure route table resource ID. $egressChoiceError" }
                if ($Matches[1] -ne $cfg.subscriptionId) { throw "The route table must be in the same subscription and region as the runner subnet (subscriptionId: $($cfg.subscriptionId))." }
            }
            '3' {}
            default { throw $egressChoiceError }
        }
    } elseif ((Test-NetworkCandidate existing) -and -not $cfg.existingSubnetEgressConfirmed) { throw $existingEgressError }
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
        resourceGroupName = "^$resourceGroupPattern$"; existingSubnetResourceId = $subnetPattern
        smokeAcrName = '^[a-z0-9]{5,50}$'; smokeWorkflowFile = '^[a-z0-9_.-]+\.ya?ml$'
        gitHubId = '^[a-z0-9_-]+$'; runnerSize = '^[a-z0-9][a-z0-9_-]*$'
        runnerGroupName = '^(?!Default$)[a-z0-9_.-]{1,64}$'; runnerName = '^[a-z0-9_.-]{1,64}$'
        networkConfigurationName = '^[a-z0-9_.-]{1,100}$'
    }
    foreach ($name in 'existingVNetResourceGroupName', 'hubFirewallResourceGroup', 'privateDnsResourceGroup') { $patterns[$name] = $patterns.resourceGroupName }
    foreach ($name in 'existingVNetName', 'existingSubnetName', 'hubFirewallPolicyName', 'privateDnsZoneName') { $patterns[$name] = "^$networkNamePattern$" }
    foreach ($name in @('tenantId', 'oidcApplyClientId', 'hubSubscriptionId') + $oidcIdentityFields) { $patterns[$name] = "^$guidPattern$" }
    foreach ($name in $governanceFields + 'createdBy') { $patterns[$name] = $governancePattern }
    $patterns.networkModeSelected = '^(existing|carve|vnet)$'; $patterns.dateCreated = '\A\d{4}-\d{2}-\d{2}\z'
    if ($azure) { Assert-Required departmentName, costCenter, applicationName, dataClassification }
    foreach ($name in $patterns.Keys) {
        if ($cfg[$name] -and $cfg[$name] -notmatch $patterns[$name]) { throw "Invalid $name." }
    }
    foreach ($name in 'approvedSupernet', 'carveRunnerSubnetPrefix', 'createVNetAddressPrefix', 'createRunnerSubnetPrefix', 'dnsServers') {
        foreach ($value in @($cfg[$name])) {
            if (-not $value -and $name -ne 'dnsServers') { continue }
            $suffix = if ($name -eq 'dnsServers') { '' } else { '/(?:[0-9]|[12][0-9]|3[0-2])' }
            if ($value -notmatch "\A$ipv4Pattern$suffix\z") {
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
    # Keep the original target signature for the legacy implicit firewall route.
    if ($cfg.runnerEgressChoice -in '2', '3') {
        $target += $cfg.runnerEgressChoice
        if ($cfg.runnerEgressChoice -eq '2') { $target += $cfg.routeTableResourceId }
    }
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
function Get-InferredTier {
    if ($cfg.resourceGroupName -match '(?i)(?:^|[-_])(dev|uat|prd)(?:[0-9]*[-_]|$)') { return $Matches[1].ToLowerInvariant() }
    return 'dev'
}
function Update-StackNameDefault {
    # Keep provenance so saved or typed names that look like defaults are not renamed.
    if ((-not $cfg.stackName -or $cfg.stackName -ceq $cfg.autoStackName) -and $cfg.targetEnvironment -match '^(dev|uat|prd)$') {
        $cfg.stackName = "runners-apn-eus-$($cfg.targetEnvironment.ToLowerInvariant())"
        $cfg.autoStackName = $cfg.stackName
    }
}
function Assert-TargetTier([string] $Tier) {
    if ($hadRecordedOidcIdentity -and $saved['targetEnvironment'] -and $Tier -ne ([string]$saved['targetEnvironment']).Trim()) {
        throw 'Refusing to change targetEnvironment while Plan/Apply identities are recorded; use a separate -ConfigPath per tier or revoke existing trust first.'
    }
}
function Get-ResourceGroupParts {
    if ($cfg.resourceGroupName -match '^rg-(?<org>[a-z0-9-]+)-(?<workload>[a-z0-9-]+)-(?<env>dev|uat|prd)-(?<region>[a-z0-9]+)$') { return $Matches }
}
function Reset-ChangedNetworkTarget {
    if ($beforeNetworkTarget -ceq (Get-NetworkTarget $savedMode)) { return $false }
    foreach ($name in 'networkModeSelected', 'runnerVnetResourceId', 'runnerSubnetResourceId', 'appliedNetworkTargetHash') { $cfg[$name] = '' }
    return $true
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
    $rgParts = Get-ResourceGroupParts
    $planEnv = $cfg.targetEnvironment.ToLowerInvariant()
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
function Test-BootstrapPin {
    if (-not $cfg.effectiveParametersFile -or $savedTarget -cne (Get-BootstrapTarget) -or
        $beforeNetworkTarget -cne (Get-NetworkTarget $savedMode) -or -not (Test-PinnedParameters)) { return $false }
    $leaf = Split-Path -Leaf $cfg.effectiveParametersFile
    return $leaf -notlike 'bootstrap-*' -or $leaf -like "$(Get-BootstrapStem)-*"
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
    foreach ($cred in $stale) {
        $credentialId = if ($null -ne $cred['id']) { $cred['id'] } else { $cred['name'] }
        $null = Invoke-BootstrapCli az ($appArgs + @('delete', '--id', $appId, '--federated-credential-id', [string]$credentialId))
    }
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
            $defaultBranch = if ($current -and $null -ne $current['default_branch']) { [string]$current['default_branch'] } else { 'main' }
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
        $releaseBranch = if ($releaseVar -and $releaseVar['value']) { [string]$releaseVar['value'] }
        elseif ($null -ne $current['default_branch']) { [string]$current['default_branch'] } else { 'main' }
        if ($cfg.applyApprovers.Count) {
            Write-Host "  PUT $endpoint (required reviewers$(if ($planEnv -in 'uat', 'prd') { "; ensure $releaseBranch branch policy" }))"
            @{ Path = $endpoint; ReleaseBranch = $releaseBranch }
        }
        else {
            $apply = Get-RepoObject $endpoint
            if ($null -eq $apply) { $apply = @{} }
            $policy = $apply['deployment_branch_policy']
            if ($null -eq $policy) { $policy = @{} }
            $reviewers = $apply['protection_rules'] | Where-Object {
                $_ -and $_['type'] -eq 'required_reviewers' -and $null -ne $_['reviewers'] -and $_['reviewers'].Count -gt 0
            }
            $branchRef = [uri]::EscapeDataString($releaseBranch)
            $branchPolicy = $planEnv -notin 'uat', 'prd' -or
                ($policy['custom_branch_policies'] -and (Test-DeploymentBranchPolicy "$endpoint/deployment-branch-policies" $releaseBranch)) -or
                ($policy['protected_branches'] -and ($null -ne (Get-RepoObject "repos/$slug/branches/$branchRef/protection") -or $(
                    $branchRules = Get-RepoObject "repos/$slug/rules/branches/$branchRef"
                    $null -ne $branchRules -and $branchRules.Count -gt 0
                )))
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
$resourceGroupPattern = '[a-z0-9_][a-z0-9_.()-]{0,89}(?<!\.)'
$networkNamePattern = '[a-z0-9_][a-z0-9_.-]*'
$octet = '(?:25[0-5]|2[0-4][0-9]|1[0-9]{2}|[1-9]?[0-9])'
$ipv4Pattern = "(?:$octet\.){3}$octet"
$oidcIdentityFields = @('planManagedIdentityClientId', 'planManagedIdentityPrincipalId', 'applyManagedIdentityClientId', 'applyManagedIdentityPrincipalId')
$githubIssuer = 'https://token.actions.githubusercontent.com'; $tokenAudience = 'api://AzureADTokenExchange'
$subnetPattern = "^/subscriptions/($guidPattern)/resourceGroups/([a-z0-9_.()-]+)/providers/Microsoft\.Network/virtualNetworks/([a-z0-9_.-]+)/subnets/([a-z0-9_.-]+)$"
$routeTablePattern = "\A/subscriptions/($guidPattern)/resourceGroups/$resourceGroupPattern/providers/Microsoft\.Network/routeTables/$networkNamePattern\z"
$egressChoiceError = 'Created subnets have no default outbound access. Set runnerEgressChoice to 1, 2, or 3 (How will runners reach GitHub?).'
$existingEgressError = 'The wizard does not change an existing subnet. Explicitly confirm that outbound access to GitHub is already in place (existingSubnetEgressConfirmed: true).'
$governanceFields = 'departmentName', 'costCenter', 'applicationName', 'owner', 'dataClassification'
$governancePattern = '\A(?!\s*\z)[^\p{Cc}]{1,128}\z'
$cfg = @{
    stackName = ''; autoStackName = ''; location = 'eastus'; scope = 'sub'; runnerMode = 'apnHosted'
    privateDnsZoneName = 'privatelink.azurecr.io'; runnerSize = '2-core'; maximumRunners = 10
    bootstrapRepositories = $false; bootstrapOidc = $true; selectedRepositories = @(); selectedWorkflows = @(); dnsServers = @()
    targetEnvironment = 'dev'; existingApplyClientId = ''; carveRunnerSubnetPrefix = ''; oidcRepositories = @(); applyApprovers = @()
    oidcTrustRecorded = $false; oidcApplyClientId = ''; oidcApplySubjects = @()
    networkModeSelected = ''; hubSubscriptionId = ''; appliedNetworkTargetHash = ''
    runnerEgressChoice = ''; routeTableResourceId = ''; existingSubnetEgressConfirmed = $false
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
    $Phase = $phases[$choice]
    if (-not $Phase) { throw 'Choose a phase from 1 to 5.' }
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
if (-not $saved.ContainsKey('runnerEgressChoice') -and $cfg.firewallNextHopIpAddress) { $cfg.runnerEgressChoice = '1' }
if ($null -eq $saved['targetEnvironment']) { $cfg.targetEnvironment = Get-InferredTier }
$hadRecordedOidcIdentity = [bool]($saved['oidcTrustRecorded'] -or $saved['applyManagedIdentityClientId'] -or $saved['planManagedIdentityClientId'] -or
    $cfg.oidcApplySubjects.Count -or $cfg.oidcRepositories.Count)
if ($hadRecordedOidcIdentity) { $cfg.oidcTrustRecorded = $true }
$savedOrg = $cfg.organization
$priorApplyAppId = if ($saved['oidcApplyClientId']) { [string]$saved['oidcApplyClientId'] } else { [string]$saved['existingApplyClientId'] }
$priorUsedApplyId = if ($saved['applyManagedIdentityClientId']) { [string]$saved['applyManagedIdentityClientId'] } else { $priorApplyAppId }
$priorApplySubjects = if ($cfg.oidcApplySubjects.Count) { ,$cfg.oidcApplySubjects }
elseif ($priorApplyAppId -and $cfg.oidcRepositories.Count) {
    $priorTier = if ($null -ne $saved['targetEnvironment']) { ([string]$saved['targetEnvironment']).ToLowerInvariant() } else { 'dev' }
    ,@($cfg.oidcRepositories | ForEach-Object { "repo:$savedOrg/${_}:environment:$priorTier-apply" })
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
Update-StackNameDefault
$azure = $Phase -in 'All', 'AzureStack'
$orgPhase = $Phase -in 'All', 'ResolveOrg', 'GitHubSync'
$sync = $Phase -in 'All', 'GitHubSync'
$smoke = $Phase -in 'All', 'SmokeVerify'
$fields = @()
if ($BootstrapOidc) { $cfg.bootstrapOidc = $true } elseif ($azure -or $sync) { $fields += 'bootstrapOidc' }
if ($orgPhase -or $smoke -or $azure) { $fields += 'organization' }
if ($orgPhase) {
    if ($BootstrapRepositories) { $cfg.bootstrapRepositories = $true } else { $fields += 'bootstrapRepositories' }
}
if ($orgPhase -or $azure) { $fields += 'selectedRepositories' }
if ($azure -or $sync) { $fields += 'applyApprovers' }
if ($azure) {
    $fields += 'subscriptionId', 'resourceGroupName', 'stackName', 'location', 'scope', 'approvedSupernet', 'hubSubscriptionId',
        'hubFirewallResourceGroup', 'hubFirewallPolicyName', 'privateDnsResourceGroup', 'departmentName', 'costCenter', 'owner', 'dataClassification'
    if ($Phase -eq 'AzureStack') { $fields += 'githubBusinessId' }
}
if ($azure -or $sync) { $fields += 'targetEnvironment', 'existingApplyClientId' }
if ($azure) {
    $fields += 'privateDnsZoneName', 'existingSubnetResourceId', 'existingVNetName', 'existingVNetResourceGroupName', 'existingSubnetName',
        'carveRunnerSubnetPrefix', 'createVNetAddressPrefix', 'createRunnerSubnetPrefix', 'dnsServers',
        'runnerEgressChoice', 'firewallNextHopIpAddress', 'routeTableResourceId', 'existingSubnetEgressConfirmed'
}
if ($sync) {
    $fields += 'runnerGroupName', 'networkConfigurationName', 'runnerName', 'runnerSize', 'maximumRunners', 'selectedWorkflows'
    if ($Phase -eq 'GitHubSync') { $fields += 'gitHubId', 'tenantId', 'subscriptionId', 'approvedSupernet', 'planManagedIdentityClientId', 'applyManagedIdentityClientId' }
}
if ($smoke) { $fields += 'smokeRepository', 'smokeWorkflowFile', 'smokeAcrName' }
# Evaluate optional fields while navigating so a revised answer can open or skip a branch.
$needsNetwork = { -not (Test-BootstrapPin) }
$needsVnetDetails = { (Test-NetworkCandidate vnet) -and -not (Test-BootstrapPin) }
$needsExistingVnetDetails = { -not $cfg.existingSubnetResourceId -and -not (Test-BootstrapPin) }
$needsEgressChoice = { (Test-NewSubnetCandidate) -and -not (Test-BootstrapPin) }
$conditions = @{
    organization = { $orgPhase -or $smoke -or $cfg.bootstrapOidc }
    selectedRepositories = { $sync -or ($orgPhase -and $cfg.bootstrapRepositories) -or ($azure -and $cfg.bootstrapOidc) }
    applyApprovers = { $cfg.bootstrapOidc }
    existingApplyClientId = { $cfg.bootstrapOidc }
    privateDnsZoneName = { $cfg.privateDnsResourceGroup }
    existingSubnetResourceId = $needsNetwork; createVNetAddressPrefix = $needsNetwork
    existingVNetName = $needsExistingVnetDetails; existingVNetResourceGroupName = $needsExistingVnetDetails
    existingSubnetName = $needsExistingVnetDetails; carveRunnerSubnetPrefix = $needsExistingVnetDetails
    createRunnerSubnetPrefix = $needsVnetDetails; dnsServers = $needsVnetDetails
    runnerEgressChoice = $needsEgressChoice
    firewallNextHopIpAddress = { $cfg.runnerEgressChoice -eq '1' -and (& $needsEgressChoice) }
    routeTableResourceId = { $cfg.runnerEgressChoice -eq '2' -and (& $needsEgressChoice) }
    existingSubnetEgressConfirmed = { (Test-NetworkCandidate existing) -and -not (Test-BootstrapPin) }
    tenantId = { $cfg.bootstrapOidc }; planManagedIdentityClientId = { $cfg.bootstrapOidc }
    subscriptionId = { $azure -or $cfg.bootstrapOidc }; approvedSupernet = { $azure -or $cfg.bootstrapOidc }
    applyManagedIdentityClientId = { $cfg.bootstrapOidc -and -not $cfg.existingApplyClientId }
}
Read-Fields $fields $conditions
if (-not $cfg.bootstrapOidc -and $hadRecordedOidcIdentity) { throw 'Refusing to disable bootstrapOidc while Plan/Apply identities are recorded; revoke existing trust first.' }
if ($orgPhase) { Assert-Required organization }
if (($azure -or $sync) -and $cfg.bootstrapOidc) {
    if ($cfg.selectedRepositories.Count -notin 1..4 -or @($cfg.selectedRepositories | Sort-Object -Unique).Count -ne $cfg.selectedRepositories.Count) { throw 'bootstrapOidc requires 1–4 unique repositories.' }
}
if ($azure) {
    if ($Phase -eq 'AzureStack' -and -not $cfg.githubBusinessId) { throw 'githubBusinessId is required. Run -Phase ResolveOrg first.' }
    Assert-Required subscriptionId, resourceGroupName, stackName, location, scope
    if ($cfg.bootstrapOidc) { Assert-Required organization }
}
$rgParts = Get-ResourceGroupParts
Assert-Required targetEnvironment
$planEnv = $cfg.targetEnvironment.ToLowerInvariant(); $applyEnv = "$planEnv-apply"; $envName = if ($rgParts) { $rgParts.env.ToLowerInvariant() } else { $planEnv }
Assert-TargetTier $planEnv
$deferApplyChecks = $Phase -eq 'AzureStack' -and [bool]$cfg.existingApplyClientId
if ($cfg.organization -ne $savedOrg -or $cfg.existingApplyClientId -ne $saved['existingApplyClientId'] -or $planEnv -ne $saved['targetEnvironment']) { $cfg.oidcRepositories = @() }
if ($cfg.existingApplyClientId -and $cfg.existingApplyClientId -eq $cfg.planManagedIdentityClientId) { throw 'Plan and Apply client IDs must be distinct.' }
if ($Phase -eq 'GitHubSync' -and $cfg.bootstrapOidc -and $cfg.effectiveParametersFile -and -not (Test-PinnedParameters)) { throw 'OIDC selection changed; rerun -Phase AzureStack before syncing OIDC variables.' }
if ($azure) {
    $pinned = Test-BootstrapPin
    if (Reset-ChangedNetworkTarget) { $pinned = $false }
    if (-not $pinned) { Clear-AzureHandoff; Assert-RunnerEgress }
}
if ($sync) {
    if ($Phase -eq 'GitHubSync') { Assert-Required gitHubId }
    if ($Phase -eq 'GitHubSync' -and $cfg.bootstrapOidc) {
        if ($cfg.existingApplyClientId) { $cfg.applyManagedIdentityClientId = $cfg.existingApplyClientId }
        Assert-Required tenantId, subscriptionId, planManagedIdentityClientId, applyManagedIdentityClientId
    }
    Assert-Required runnerGroupName, networkConfigurationName, runnerName, runnerSize, selectedWorkflows
}
if ($smoke) {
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
    if ($azure -and -not $pinned -and $cfg.runnerEgressChoice -eq '2' -and (Test-NewSubnetCandidate)) {
        $table = Invoke-BootstrapCli az @('network', 'route-table', 'show', '--ids', $cfg.routeTableResourceId, '--query', 'location', '-o', 'tsv') -AllowFailure
        if ($table.ExitCode -ne 0 -or -not $table.Output.Trim()) { throw 'Cannot read the existing route table region. Verify the resource ID and Azure read access.' }
        if ($table.Output.Trim() -ne $cfg.location) { throw "The route table region '$($table.Output.Trim())' must match the runner subnet region '$($cfg.location)'." }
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
    # Stage 1's Azure CLI sign-in gate has already completed.
    if ($azure -and $cfg.hubSubscriptionId -and -not ($cfg.hubFirewallResourceGroup -and $cfg.hubFirewallPolicyName)) { Get-HubFirewallDefault }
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
            $egressParameters = @(switch ($cfg.runnerEgressChoice) {
                '1' { "  firewallNextHopIpAddress: '$($cfg.firewallNextHopIpAddress)'" }
                '2' { "  routeTableResourceId: '$($cfg.routeTableResourceId)'" }
            })
            $id = $cfg.existingSubnetResourceId
            if ($cfg.networkModeSelected -ne 'vnet' -and ($id -or $cfg.existingVNetName)) {
                $networkRg = $cfg.existingVNetResourceGroupName; $vnet = $cfg.existingVNetName; $subnet = Get-RunnerSubnetName
                if ($id -match $subnetPattern) {
                    if ($Matches[1] -ne $cfg.subscriptionId) { throw 'Existing subnet must be in subscriptionId.' }
                    $networkRg = $Matches[2]; $vnet = $Matches[3]
                }
                if (-not $networkRg) { $networkRg = $cfg.resourceGroupName }
                if (-not $id) { $id = "/subscriptions/$($cfg.subscriptionId)/resourceGroups/$networkRg/providers/Microsoft.Network/virtualNetworks/$vnet/subnets/$subnet" }
                $deploy.ExistingVNetResourceGroupName = $networkRg; $deploy.ExistingVNetName = $vnet
                if (Test-NetworkCandidate existing) {
                    $deploy.ExistingSubnetName = $subnet
                    $deploy.ParametersFile = New-BootstrapParameters existing "param runnerSubnetResourceId = '$id'"
                }
                if (Test-NetworkCandidate carve) {
                    Assert-Required approvedSupernet
                    $network = @('param carveRunnerSubnet = {', "  vnetResourceGroupName: '$networkRg'", "  vnetName: '$vnet'",
                        "  runnerSubnetName: '$subnet'", "  runnerSubnetPrefix: '$($cfg.carveRunnerSubnetPrefix)'")
                    $carveFile = New-BootstrapParameters carve ($network + $egressParameters + '}')
                    if ($deploy.ContainsKey('ParametersFile')) { $deploy.FallbackCarveSubnetParametersFile = $carveFile }
                    else { $deploy.ParametersFile = $carveFile }
                }
            }
            if (Test-NetworkCandidate vnet) {
                Assert-Required createRunnerSubnetPrefix, approvedSupernet
                $network = @('param createRunnerVnet = {', "  vnetAddressPrefix: '$($cfg.createVNetAddressPrefix)'", "  runnerSubnetPrefix: '$($cfg.createRunnerSubnetPrefix)'")
                if ($cfg.dnsServers.Count) { $network += @('  dnsServers: [') + @($cfg.dnsServers | ForEach-Object { "    '$_'" }) + '  ]' }
                $fallback = New-BootstrapParameters vnet ($network + $egressParameters + '}')
                if ($deploy.ContainsKey('ParametersFile')) { $deploy.FallbackCreateVNetParametersFile = $fallback }
                else { $deploy.ParametersFile = $fallback; $deploy.AllowOwnedVNet = $true }
            }
            if (-not $deploy.ContainsKey('ParametersFile')) { throw 'Provide an existing subnet/VNet or createVNetAddressPrefix.' }
            if ($deploy.ContainsKey('ExistingSubnetName') -and -not $cfg.existingSubnetEgressConfirmed -and
                ($deploy.ContainsKey('FallbackCarveSubnetParametersFile') -or $deploy.ContainsKey('FallbackCreateVNetParametersFile'))) {
                $deploy.RefuseExistingSubnet = $true
            }
        }
        $invokeStack = if ($null -ne $DeployStackInvoker) { $DeployStackInvoker } else {
            { param($Options) & (Join-Path $PSScriptRoot 'Deploy-GitHubRunnerStack.ps1') @Options }
        }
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
            $deploy.Remove('RefuseExistingSubnet')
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
