#Requires -Version 7.0
Describe 'APN runner template' {
    BeforeAll {
        $ErrorActionPreference = 'Stop'
        $starter = Split-Path -Parent $PSScriptRoot
        $publisher = Join-Path $starter 'scripts/Publish-RunnerTemplate.ps1'
        $manifestPath = 'templates/apn-runners/manifest.json'
        $manifest = Get-Content -LiteralPath (Join-Path $starter $manifestPath) -Raw | ConvertFrom-Json
        $output = Join-Path $TestDrive 'assembled'
        & $publisher -OutputPath $output
        $stack = Join-Path $output 'stacks/github-runners'
        $files = @(Get-ChildItem -LiteralPath $output -Recurse -Force -File)

        function Assert-True($Condition, $Message) { if (-not $Condition) { throw $Message } }
        function Assert-Exists($Base, $Relative) {
            Assert-True (Test-Path -LiteralPath (Join-Path $Base $Relative)) "Missing '$Relative' under '$Base'."
        }
        function New-FixtureArchive($Path, [switch] $Drift) {
            $zip = [IO.Compression.ZipFile]::Open($Path, 'Create')
            try {
                $archiveFiles = @{}
                foreach ($file in $files) {
                    $relative = [IO.Path]::GetRelativePath($output, $file.FullName).Replace('\', '/')
                    $archiveFiles[$relative] = (Get-Content -LiteralPath $file.FullName -Raw).Replace("`n", "`r`n")
                }
                if ($Drift) {
                    $archiveFiles.Remove('README.md')
                    $archiveFiles['.gitignore'] += 'new-entry'
                    $archiveFiles['obsolete.txt'] = 'obsolete'
                }
                foreach ($relative in $archiveFiles.Keys) {
                    $writer = [IO.StreamWriter]::new($zip.CreateEntry("apn-runners-main/$relative").Open())
                    try { $writer.Write($archiveFiles[$relative]) } finally { $writer.Dispose() }
                }
            } finally { $zip.Dispose() }
        }
    }

    It 'lists existing sources, unique destinations, and matching drift triggers' {
        $paths = $manifest.files.destination
        Assert-True ($paths.Count -eq @($paths | Sort-Object -Unique).Count) 'Duplicate destination.'
        Assert-True ($paths.Count -eq $files.Count) 'Output count differs from the manifest.'
        $workflow = Get-Content -LiteralPath (Join-Path $starter '.github/workflows/apn-template-drift.yml') -Raw
        foreach ($source in $manifest.files.source) {
            Assert-Exists $starter $source
            if ($source.StartsWith('templates/apn-runners/')) {
                Assert-True ($workflow.Contains('templates/apn-runners/**')) "No drift trigger covers $source."
            } else {
                Assert-True ($workflow -match "(?m)^\s+- $([regex]::Escape($source))\r?$") "No drift trigger covers $source."
            }
        }
        foreach ($destination in $paths) { Assert-Exists $output $destination }
    }

    It 'emits LF text without starter paths or customer identifiers' {
        foreach ($file in $files) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            Assert-True ($text -notmatch "`r|examples/bicep-|medstar|\bmi2\b|mi2-|hartford|ynhh|\byale\b") "Unexpected text in $($file.Name)."
        }
        $ignore = Get-Content -LiteralPath (Join-Path $output '.gitignore') -Raw
        Assert-True ($ignore.Contains('stacks/github-runners/configs/*.inputs.json')) 'Wizard inputs are not ignored.'
        Assert-True ($ignore.Contains('stacks/github-runners/configs/bootstrap-*.bicepparam')) 'Generated parameters are not ignored.'
    }

    It 'resolves stack documentation, local Bicep imports and modules, and PowerShell paths' {
        foreach ($file in Get-ChildItem -LiteralPath $stack -Recurse -File) {
            $text = Get-Content -LiteralPath $file.FullName -Raw
            $patterns = switch ($file.Extension) {
                '.md' { '\]\((?<path>(?!https?://)[^)\s#]+)(?:#[^)]*)?\)'; '(?<path>\.[\\/]scripts[\\/][\w.-]+\.ps1)' }
                { $_ -in '.bicep', '.bicepparam' } { "'(?<path>\.{1,2}/[^']+\.(?:bicep|bicepparam))'" }
                '.ps1' { 'Join-Path \$PSScriptRoot ''(?<path>[^'']+)'''; "'(?<path>\.\./[\w.-]+\.bicep)'" }
            }
            foreach ($pattern in $patterns) {
                foreach ($match in [regex]::Matches($text, $pattern)) {
                    Assert-Exists $file.DirectoryName $match.Groups['path'].Value
                }
            }
        }
        $scripts = Join-Path $stack 'scripts'
        $deploy = Get-Content -LiteralPath (Join-Path $scripts 'Deploy-GitHubRunnerStack.ps1') -Raw
        $repoRoot = [regex]::Match($deploy, 'Join-Path \$PSScriptRoot ''(?<path>[^'']+)''(?=\)\)\.Path\r?\n\s+\$branchGuard)').Groups['path'].Value
        $guard = [regex]::Match($deploy, 'Join-Path \$repositoryRoot ''(?<path>[^'']+)''').Groups['path'].Value
        Assert-True ($repoRoot -and $guard) 'Could not locate the deploy script branch guard reference.'
        Assert-Exists (Join-Path $scripts $repoRoot) $guard
        $wizard = Get-Content -LiteralPath (Join-Path $scripts 'Start-RunnerBootstrap.ps1') -Raw
        foreach ($match in [regex]::Matches($wizard, "(?:using|extends) '(?<path>\.{1,2}/[\w./-]+\.bicep(?:param)?)'")) {
            Assert-Exists (Join-Path $stack 'configs') $match.Groups['path'].Value
        }
    }

    It 'offers only the shipped stack in Bicep CD dispatch and input validation' {
        $workflow = Get-Content -LiteralPath (Join-Path $output '.github/workflows/bicep-cd.yml') -Raw
        $choices = [regex]::Match($workflow,
            '(?m)^ {6}stack_root:\n(?:^ {8}\S[^\n]*\n)*?^ {8}options:\n(?<items>(?:^ {10}[^\n]+\n)+)').Groups['items'].Value.Trim()
        $roots = [regex]::Match($workflow,
            '(?ms)^ {10}roots = \{\n(?<items>.*?)^ {10}\}').Groups['items'].Value.Trim()
        Assert-True ($choices -ceq '- stacks/github-runners' -and $roots -ceq '"stacks/github-runners",') `
            "Expected only stacks/github-runners; dispatch options: '$choices'; validation roots: '$roots'."
    }

    It 'binds the dispatchable smoke workflow to the dev Plan identity and runner label' {
        $workflow = Get-Content -LiteralPath (Join-Path $output '.github/workflows/runner-smoke.yml') -Raw
        foreach ($contract in @('workflow_dispatch:', 'environment: dev', 'fromJSON(vars.RUNNER_LABELS_DEV)',
                'vars.AZURE_CI_CLIENT_ID', 'vars.AZURE_TENANT_ID', 'vars.AZURE_SUBSCRIPTION_ID')) {
            Assert-True ($workflow.Contains($contract)) "Missing smoke workflow contract: $contract."
        }
        Assert-True ($workflow -notmatch 'ubuntu-latest') 'An APN smoke check may not fall back to a public runner.'
    }

    It 'parses the publisher and all shipped PowerShell scripts' {
        foreach ($path in @($publisher) + @($files | Where-Object Extension -eq '.ps1' | ForEach-Object FullName)) {
            $tokens = $errors = $null
            $null = [Management.Automation.Language.Parser]::ParseFile($path, [ref]$tokens, [ref]$errors)
            Assert-True (-not $errors) "${path}: $errors"
        }
    }

    It 'builds the assembled subscription template when Bicep is installed' -Skip:(-not (
            (Get-Command bicep -ErrorAction SilentlyContinue) -or (Test-Path "$HOME/.azure/bin/bicep.exe"))) {
        $bicep = Get-Command bicep -ErrorAction SilentlyContinue
        if (-not $bicep) { $bicep = "$HOME/.azure/bin/bicep.exe" }
        & $bicep build (Join-Path $stack 'main.bicep') --no-restore --outfile (Join-Path $TestDrive 'main.json')
        Assert-True ($LASTEXITCODE -eq 0) "Bicep build failed (exit $LASTEXITCODE)."
    }

    It 'ignores CRLF drift and lists missing, changed, and extra paths in local ZIP fixtures' {
        $same = Join-Path $TestDrive 'same.zip'
        $different = Join-Path $TestDrive 'different.zip'
        New-FixtureArchive $same
        New-FixtureArchive $different -Drift
        $result = & pwsh -NoProfile -File $publisher -Check -ArchivePath $same
        Assert-True ($LASTEXITCODE -eq 0 -and $result -match 'Template matches') "Matched archive failed: $result"
        $result = & pwsh -NoProfile -File $publisher -Check -ArchivePath $different
        Assert-True ($LASTEXITCODE -eq 1) "Expected drift exit 1: $result"
        foreach ($line in 'A README.md', 'M .gitignore', 'D obsolete.txt') {
            Assert-True ($line -cin $result) "Drift output omitted '$line': $result"
        }
        Assert-True ($result -match '-TargetPath ../apn-runners') 'Drift output omitted the fix command.'
    }

    It 'syncs a local template clone without touching its .git metadata' {
        $target = Join-Path $TestDrive 'clone'
        $null = git init --quiet $target
        Assert-True ($LASTEXITCODE -eq 0) 'Could not create local Git fixture.'
        git -C $target config --local remote.origin.url https://github.com/BRBuffington/apn-runners.git
        Assert-True ($LASTEXITCODE -eq 0) 'Could not configure local Git fixture.'
        $metadata = Join-Path $target '.git/config'
        $before = (Get-FileHash -LiteralPath $metadata).Hash
        Set-Content -LiteralPath (Join-Path $target 'README.md') -Value 'old'
        Set-Content -LiteralPath (Join-Path $target 'stale.txt') -Value 'old'
        $result = & pwsh -NoProfile -File $publisher -TargetPath $target
        Assert-True ($LASTEXITCODE -eq 0) "Template sync failed: $result"
        Assert-True ('D stale.txt' -cin $result -and 'M README.md' -cin $result -and 'A .gitignore' -cin $result) "Wrong sync report: $result"
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $target 'stale.txt'))) 'Stale content survived.'
        Assert-True ((Get-FileHash -LiteralPath $metadata).Hash -ceq $before) '.git/config changed.'
        $result = & pwsh -NoProfile -File $publisher -TargetPath $target
        Assert-True ($LASTEXITCODE -eq 0 -and $result -eq 'No template changes.') "Template sync is not idempotent: $result"
    }

    It 'syncs and reports exactly one modified or deleted path' {
        $target = Join-Path $TestDrive 'single-change-clone'
        $null = git init --quiet $target
        Assert-True ($LASTEXITCODE -eq 0) 'Could not create local Git fixture.'
        git -C $target config --local remote.origin.url https://github.com/BRBuffington/apn-runners.git
        Assert-True ($LASTEXITCODE -eq 0) 'Could not configure local Git fixture.'
        $null = & pwsh -NoProfile -File $publisher -TargetPath $target
        Assert-True ($LASTEXITCODE -eq 0) 'Could not populate local Git fixture.'

        $readme = Join-Path $target 'README.md'
        $expected = Get-Content -LiteralPath $readme -Raw
        Set-Content -LiteralPath $readme -Value 'old'
        $result = @(& pwsh -NoProfile -File $publisher -TargetPath $target)
        Assert-True ($LASTEXITCODE -eq 0 -and $result.Count -eq 1 -and $result[0] -ceq 'M README.md') "Wrong modification report: $result"
        Assert-True ((Get-Content -LiteralPath $readme -Raw) -ceq $expected) 'README.md was not restored.'

        $extra = Join-Path $target 'stale.txt'
        Set-Content -LiteralPath $extra -Value 'old'
        $result = @(& pwsh -NoProfile -File $publisher -TargetPath $target)
        Assert-True ($LASTEXITCODE -eq 0 -and $result.Count -eq 1 -and $result[0] -ceq 'D stale.txt') "Wrong deletion report: $result"
        Assert-True (-not (Test-Path -LiteralPath $extra)) 'Stale content survived.'
    }

    It 'fails before writing on missing sources, duplicate destinations, and leftover paths' {
        $fixture = Join-Path $TestDrive 'starter'
        foreach ($relative in @($manifest.files.source) + @($manifestPath, 'scripts/Publish-RunnerTemplate.ps1')) {
            $destination = Join-Path $fixture $relative
            $null = [IO.Directory]::CreateDirectory((Split-Path -Parent $destination))
            Copy-Item -LiteralPath (Join-Path $starter $relative) -Destination $destination -Force
        }
        $script = Join-Path $fixture 'scripts/Publish-RunnerTemplate.ps1'
        $badOutput = Join-Path $TestDrive 'bad'
        foreach ($failure in 'Missing source', 'Duplicate destination', 'Leftover examples/bicep- reference') {
            $inputs = Get-Content -LiteralPath (Join-Path $starter $manifestPath) -Raw | ConvertFrom-Json
            switch -Wildcard ($failure) {
                'Missing*' { $inputs.files[0].source = 'missing.txt' }
                'Duplicate*' { $inputs.files[1].destination = $inputs.files[0].destination.ToUpperInvariant() }
                'Leftover*' { Add-Content -LiteralPath (Join-Path $fixture $inputs.files[0].source) -Value '# examples/bicep-other' }
            }
            $inputs | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $fixture $manifestPath)
            $message = try { & $script -OutputPath $badOutput } catch { $_.Exception.Message }
            Assert-True ($message -like "$failure*") "Expected '$failure'; got '$message'."
            Assert-True (-not (Test-Path -LiteralPath $badOutput)) 'Invalid input produced partial output.'
        }
    }
}
