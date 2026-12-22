#Requires -Version 7.0
[CmdletBinding(DefaultParameterSetName = 'Output')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Output')] [string] $OutputPath,
    [Parameter(Mandatory, ParameterSetName = 'Target')] [string] $TargetPath,
    [Parameter(Mandatory, ParameterSetName = 'Check')] [switch] $Check,
    [Parameter(ParameterSetName = 'Check')] [string] $ArchivePath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$starter = Split-Path -Parent $PSScriptRoot
$manifest = Get-Content -LiteralPath (Join-Path $starter 'templates/apn-runners/manifest.json') -Raw | ConvertFrom-Json -AsHashtable
$repo = $manifest.targetRepository
$utf8 = [Text.UTF8Encoding]::new($false)

function Assert-RelativePath([string] $Path) {
    foreach ($segment in $Path.Split('/')) {
        if ($segment -notmatch '^[a-z0-9._-]+$' -or $segment.EndsWith('.') -or $segment -eq '.git') {
            throw "Unsafe manifest path: $Path"
        }
    }
}

function ConvertTo-Lf([string] $Text) { $Text.Replace("`r`n", "`n").Replace("`r", "`n") }

function Read-Tree([string] $Directory, [string] $Prefix) {
    foreach ($item in Get-ChildItem -LiteralPath $Directory -Force) {
        if (-not $Prefix -and $item.Name -eq '.git') { continue }
        if ($item.Name -eq '.git' -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Refusing to sync a nested repository or link: $($item.FullName)"
        }
        $relative = "$Prefix$($item.Name)"
        if ($item.PSIsContainer) {
            $directories.Add($item.FullName)
            Read-Tree $item.FullName "$relative/"
        } else {
            $actual.Add($relative, $item.FullName)
        }
    }
}

function Read-Archive([string] $Path) {
    $prefix = "$(($repo -split '/')[-1])-main/"
    $zip = [IO.Compression.ZipFile]::OpenRead($Path)
    try {
        foreach ($entry in $zip.Entries) {
            if (-not $entry.FullName.StartsWith($prefix, [StringComparison]::Ordinal)) {
                throw "Expected a GitHub main ZIP rooted at $prefix"
            }
            if (-not $entry.Name) { continue }
            $relative = $entry.FullName.Substring($prefix.Length)
            # Compare names directly. Never extract archive entries to disk.
            $reader = [IO.StreamReader]::new($entry.Open(), $utf8, $false)
            try { $actual.Add($relative, (ConvertTo-Lf ($reader.ReadToEnd()))) }
            finally { $reader.Dispose() }
        }
    } finally { $zip.Dispose() }
}

function Write-TemplateFile([string] $Path, [string] $Text) {
    $parent = Split-Path -Parent $Path
    $null = [IO.Directory]::CreateDirectory($parent)
    $temp = Join-Path $parent ([IO.Path]::GetRandomFileName())
    try {
        [IO.File]::WriteAllText($temp, $Text, $utf8)
        # Replace the directory entry instead of truncating a possible hard link.
        [IO.File]::Move($temp, $Path, $true)
    } finally { [IO.File]::Delete($temp) }
}

# Validate all sources and transformations before writing or deleting anything.
$expected = [hashtable]::new([StringComparer]::Ordinal)
$destinations = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($file in $manifest.files) {
    Assert-RelativePath $file.source
    Assert-RelativePath $file.destination
    if (-not $destinations.Add($file.destination)) { throw "Duplicate destination: $($file.destination)" }
    $source = Join-Path $starter $file.source
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "Missing source: $($file.source)" }
    $text = ConvertTo-Lf ($utf8.GetString([IO.File]::ReadAllBytes($source)))
    foreach ($rule in $manifest.rewrites) {
        if (-not $rule['destination'] -or $rule.destination -ceq $file.destination) {
            $text = [regex]::Replace($text, $rule.pattern, $rule.replacement)
        }
    }
    if ($text -match 'examples/bicep-' -or $file.destination -match 'examples/bicep-') {
        throw "Leftover examples/bicep- reference: $($file.destination)"
    }
    $expected.Add($file.destination, $text)
}
if (-not $expected.Count) { throw 'The template manifest is empty.' }
foreach ($relative in $expected.Keys) {
    for ($parent = $relative; $parent.Contains('/');) {
        $parent = $parent.Substring(0, $parent.LastIndexOf('/'))
        if ($destinations.Contains($parent)) { throw "Destination is both a file and directory: $parent" }
    }
}

$actual = [hashtable]::new([StringComparer]::Ordinal)
$directories = [Collections.Generic.List[string]]::new()
if ($Check) {
    if ($ArchivePath) {
        Read-Archive (Convert-Path -LiteralPath $ArchivePath)
    } else {
        $zipPath = [IO.Path]::GetTempFileName()
        try {
            Invoke-WebRequest "https://github.com/$repo/archive/refs/heads/main.zip" -OutFile $zipPath -TimeoutSec 60
            Read-Archive $zipPath
        } finally { Remove-Item -LiteralPath $zipPath }
    }
} else {
    $path = if ($TargetPath) { $TargetPath } else { $OutputPath }
    $root = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
    if (($root -split '[/\\]') -contains '.git') { throw 'The output cannot be inside .git.' }
    if (Test-Path -LiteralPath $root) {
        $item = Get-Item -LiteralPath $root -Force
        if (-not $item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "Expected a regular directory: $root"
        }
    }
    if ($TargetPath) {
        if (-not (Test-Path -LiteralPath (Join-Path $root '.git'))) { throw 'TargetPath must be the clone root.' }
        $origin = git -C $root config --local --get remote.origin.url
        $repoPattern = [regex]::Escape($repo)
        if ($LASTEXITCODE -ne 0 -or $origin -notmatch "^(https://github\.com/|git@github\.com:|ssh://git@github\.com/)$repoPattern(?:\.git)?/?$") {
            throw "TargetPath must have a GitHub origin for $repo."
        }
        Read-Tree $root ''
    } elseif (Test-Path -LiteralPath $root) {
        if (Get-ChildItem -LiteralPath $root -Force | Select-Object -First 1) {
            throw 'OutputPath must be new or empty. Use TargetPath to replace the template clone.'
        }
    }
}

$extra = @($actual.Keys | Where-Object { -not $expected.ContainsKey($_) })
$changes = @(foreach ($relative in @($expected.Keys) + $extra | Sort-Object -CaseSensitive) {
    if (-not $expected.ContainsKey($relative)) { "D $relative"; continue }
    if (-not $actual.ContainsKey($relative)) { "A $relative"; continue }
    $current = if ($Check) { $actual[$relative] } else { $utf8.GetString([IO.File]::ReadAllBytes($actual[$relative])) }
    if (-not [string]::Equals($current, $expected[$relative], [StringComparison]::Ordinal)) { "M $relative" }
})
if ($Check) {
    if ($changes) {
        Write-Host "Template drift for $repo (relative to the published main branch):"
        $changes | Write-Host
        Write-Host 'Fix from the starter root: pwsh -File ./scripts/Publish-RunnerTemplate.ps1 -TargetPath ../apn-runners'
        Write-Host 'Review, commit, and push the changes in the template clone.'
        exit 1
    }
    Write-Host "Template matches $repo main."
    return
}

# Remove obsolete files and empty directories before writing (file/dir moves).
foreach ($change in $changes | Where-Object { $_.StartsWith('D ') }) {
    Remove-Item -LiteralPath $actual[$change.Substring(2)] -Force
}
for ($i = $directories.Count - 1; $i -ge 0; $i--) {
    if (-not (Get-ChildItem -LiteralPath $directories[$i] -Force | Select-Object -First 1)) {
        [IO.Directory]::Delete($directories[$i])
    }
}
foreach ($change in $changes | Where-Object { -not $_.StartsWith('D ') }) {
    $relative = $change.Substring(2)
    Write-TemplateFile (Join-Path $root $relative) $expected[$relative]
}
if ($changes) { $changes | Write-Host } else { Write-Host 'No template changes.' }
