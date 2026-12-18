#Requires -Version 5.1

<#
.SYNOPSIS
    Pester suite for the ai-forge PowerShell installer.

.DESCRIPTION
    Covers the pure logic of the port -- configuration parsing, catalog
    building, menu selection, dependency resolution and the MCP merge. The
    interactive key loop is not covered here; the CI parity job exercises the
    end-to-end install instead.

.EXAMPLE
    Invoke-Pester ./tests/powershell -Output Detailed
#>

# Evaluated during discovery, so -Skip: can use it. $IsWindows does not exist
# in Windows PowerShell 5.1, which is one of the hosts this suite runs on.
$script:OnWindows = [System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT

BeforeAll {
    $script:RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
    $script:ModuleRoot = Join-Path $script:RepoRoot 'scripts/powershell'

    foreach ($name in @('Console', 'Config', 'Catalog', 'Menu', 'Dependencies', 'AgentSettings', 'Install', 'Manifest', 'Summary')) {
        Import-Module (Join-Path $script:ModuleRoot "AiForge.$name.psm1") -Force -DisableNameChecking
    }
    Initialize-AiForgeConsole -NoColor

    # Scratch directory for fixtures; removed in AfterAll.
    $script:Scratch = Join-Path ([System.IO.Path]::GetTempPath()) ("aiforge-tests-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $script:Scratch -Force | Out-Null
}

AfterAll {
    if ($script:Scratch -and (Test-Path -LiteralPath $script:Scratch)) {
        Remove-Item -LiteralPath $script:Scratch -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Describe 'AiForge.Config' {
    Context 'Split-AiForgeList' {
        It 'returns an empty array for empty input' {
            (Split-AiForgeList '').Count | Should -Be 0
        }

        It 'splits on any run of whitespace' {
            (Split-AiForgeList 'a  b   c') | Should -Be @('a', 'b', 'c')
        }
    }

    Context 'ConvertTo-AiForgeNativePath' {
        It 'expands a bare tilde' {
            ConvertTo-AiForgeNativePath '~' | Should -Be $HOME
        }

        It 'expands a tilde-prefixed path' {
            ConvertTo-AiForgeNativePath '~/projects' | Should -Be (Join-Path $HOME 'projects')
        }

        It 'rewrites Git Bash and WSL drive paths on Windows' -Skip:(-not $script:OnWindows) {
            ConvertTo-AiForgeNativePath '/c/src/app' | Should -Be 'C:\src\app'
            ConvertTo-AiForgeNativePath '/mnt/d/src/app' | Should -Be 'D:\src\app'
        }
    }

    Context 'ConvertFrom-AiForgeEnvFile' {
        BeforeAll {
            $script:EnvFile = Join-Path $script:Scratch 'layer.env'
            @(
                '# a comment'
                'export AIFORGE_EXTRA_LABEL=" (extra)"'
                "AIFORGE_HIDE_SKILLS='gh glab'"
                'AIFORGE_AGENTS_TEMPLATE=${AIFORGE_EXTRA_ROOT}/tpl.md'
                'this line is not an assignment'
            ) | Set-Content -LiteralPath $script:EnvFile
            $script:Parsed = ConvertFrom-AiForgeEnvFile -Path $script:EnvFile `
                -Seed @{ AIFORGE_EXTRA_ROOT = '/opt/layer' } -WarningAction SilentlyContinue
        }

        It 'strips the export prefix and double quotes' {
            $script:Parsed['AIFORGE_EXTRA_LABEL'] | Should -Be ' (extra)'
        }

        It 'keeps single-quoted values literal' {
            $script:Parsed['AIFORGE_HIDE_SKILLS'] | Should -Be 'gh glab'
        }

        It 'expands ${VAR} references against the seed' {
            $script:Parsed['AIFORGE_AGENTS_TEMPLATE'] | Should -Be '/opt/layer/tpl.md'
        }

        It 'ignores unsupported lines instead of guessing' {
            $script:Parsed.Keys | Should -Not -Contain 'this line is not an assignment'
        }
    }

    Context 'Resolve-AiForgeDirectory' {
        It 'throws for a path that does not exist' {
            { Resolve-AiForgeDirectory -Path (Join-Path $script:Scratch 'nope') -Description 'Project path' } |
                Should -Throw '*does not exist*'
        }
    }
}

Describe 'AiForge.Catalog' {
    BeforeAll {
        $script:Target = Join-Path $script:Scratch 'target'
        New-Item -ItemType Directory -Path $script:Target -Force | Out-Null
        $script:Config = New-AiForgeConfig -ScriptRoot $script:RepoRoot
        $script:Items = New-AiForgeCatalog -Config $script:Config -ProjectPath $script:Target
    }

    It 'starts with the two category rows' {
        @($script:Items | Where-Object { $_.Type -eq 'cat' }).Count | Should -Be 2
    }

    It 'finds skills and agents in the repository' {
        @($script:Items | Where-Object { $_.Type -eq 'skill' }).Count | Should -BeGreaterThan 0
        @($script:Items | Where-Object { $_.Type -eq 'agent' }).Count | Should -BeGreaterThan 0
    }

    It 'assigns a unique install name to every skill' {
        $duplicates = @(
            $script:Items |
                Where-Object { $_.Type -eq 'skill' } |
                Group-Object -Property Name |
                Where-Object { $_.Count -gt 1 }
        )
        $duplicates | Should -BeNullOrEmpty
    }

    It 'marks auto-skills as disabled rather than hiding it' {
        $row = $script:Items | Where-Object { $_.Name -eq 'auto-skills' }
        $row | Should -Not -BeNullOrEmpty
        $row.Disabled | Should -BeTrue
    }

    It 'points every leaf at an existing source' {
        foreach ($item in ($script:Items | Where-Object { $_.Type -in @('skill', 'agent', 'readme') })) {
            Test-Path -LiteralPath $item.Source | Should -BeTrue -Because "$($item.Name) must exist"
        }
    }

    It 'hides an ai-forge skill that a downstream layer supersedes' {
        Test-AiForgeHidden -Name 'gh' -IsSelf $true -HiddenNames @('gh') | Should -BeTrue
    }

    It 'never hides items coming from an extra root' {
        Test-AiForgeHidden -Name 'gh' -IsSelf $false -HiddenNames @('gh') | Should -BeFalse
    }

    It 'detects an already-installed skill' {
        $installed = Join-Path $script:Target '.agents/skills/demo'
        New-Item -ItemType Directory -Path $installed -Force | Out-Null
        'demo' | Set-Content -LiteralPath (Join-Path $installed 'SKILL.md')
        Test-AiForgeSkillInstalled -ProjectPath $script:Target -Name 'demo' | Should -BeTrue
        Test-AiForgeSkillInstalled -ProjectPath $script:Target -Name 'absent' | Should -BeFalse
    }
}

Describe 'AiForge.Menu' {
    BeforeEach {
        $script:MenuTarget = Join-Path $script:Scratch 'menu-target'
        New-Item -ItemType Directory -Path $script:MenuTarget -Force | Out-Null
        $script:MenuConfig = New-AiForgeConfig -ScriptRoot $script:RepoRoot
        $script:MenuItems = New-AiForgeCatalog -Config $script:MenuConfig -ProjectPath $script:MenuTarget
        $script:SkillsCategory = 0
        for ($i = 0; $i -lt $script:MenuItems.Count; $i++) {
            if ($script:MenuItems[$i].Label -eq 'Skills') { $script:SkillsCategory = $i; break }
        }
    }

    It 'checks the whole subtree when a category is toggled' {
        Set-AiForgeSubtreeChecked -Items $script:MenuItems -Index $script:SkillsCategory -Value $true -Confirm:$false
        $checked = @($script:MenuItems | Where-Object { $_.Type -eq 'skill' -and $_.Checked }).Count
        $selectable = @($script:MenuItems | Where-Object { $_.Type -eq 'skill' -and -not $_.Installed }).Count
        $checked | Should -Be $selectable
    }

    It 'aggregates the parent checkbox from its children' {
        Set-AiForgeSubtreeChecked -Items $script:MenuItems -Index $script:SkillsCategory -Value $true -Confirm:$false
        Update-AiForgeParentCheck -Items $script:MenuItems
        $script:MenuItems[$script:SkillsCategory].Checked | Should -BeTrue
    }

    It 'never selects disabled helper commands with -ListAll' {
        Select-AiForgeAllItem -Items $script:MenuItems | Out-Null
        $selection = Get-AiForgeSelection -Items $script:MenuItems
        $selection.Commands.Count | Should -Be 0
    }

    It 'never selects remote installers with -ListAll' {
        Select-AiForgeAllItem -Items $script:MenuItems | Out-Null
        $selection = Get-AiForgeSelection -Items $script:MenuItems
        $selection.Remote.Count | Should -Be 0
    }
}

Describe 'AiForge.Dependencies' {
    It 'renders interchangeable alternatives as "a or b"' {
        $token = Resolve-AiForgeDependencyToken -Token 'aiforge-missing-a|aiforge-missing-b'
        $token.Requirement | Should -Be 'aiforge-missing-a or aiforge-missing-b'
        $token.Available | Should -BeFalse
    }

    It 'reports an available command with the binary that satisfied it' {
        $token = Resolve-AiForgeDependencyToken -Token 'pwsh|powershell'
        $token.Available | Should -BeTrue
        $token.Found | Should -Not -BeNullOrEmpty
    }

    It 'knows the documented command dependencies' {
        Get-AiForgeCommandDependency -Key 'common/create-mr-pr' | Should -Be @('git', 'gh|glab')
        Get-AiForgeCommandDependency -Key 'hexagonal-architecture/hexagonal-architecture-testing' |
            Should -Be @('python3|python', 'pytest', 'poetry|uv')
        Get-AiForgeCommandDependency -Key 'does/not-exist' | Should -BeNullOrEmpty
    }

    It 'parses the (fallback) marker on MCP tokens' {
        Get-AiForgeMcpDependency -Key 'common/context7-cli' | Should -Be @('context7(fallback)')
    }

    It 'exposes curated install recipes for known CLIs' {
        Get-AiForgeCommandInstallRecipe -Command 'ctx7' | Should -Be 'node-global|ctx7'
        Get-AiForgeCommandInstallRecipe -Command 'playwright-cli' | Should -Be 'node-global|@playwright/cli'
        Get-AiForgeCommandInstallRecipe -Command 'pytest' | Should -Be 'python-pip|pytest'
        Get-AiForgeCommandInstallRecipe -Command 'unknown-tool' | Should -Be ''
    }

    It 'detects the Node package manager from lockfiles' {
        $dir = Join-Path $script:Scratch 'pm-pnpm'
        New-Item -ItemType Directory -Path $dir | Out-Null
        Set-Content -LiteralPath (Join-Path $dir 'pnpm-lock.yaml') -Value 'lockfileVersion: 9'
        Get-AiForgeNodePackageManager -ProjectPath $dir | Should -Be 'pnpm'
    }

    It 'builds global install argv for pnpm and npm' {
        Get-AiForgeNodeGlobalInstallArgument -Package 'ctx7' -PackageManager 'pnpm' |
            Should -Be @('pnpm', 'add', '-g', 'ctx7')
        Get-AiForgeNodeGlobalInstallArgument -Package 'ctx7' -PackageManager 'npm' |
            Should -Be @('npm', 'install', '-g', 'ctx7')
    }
}

Describe 'AiForge.Install' {
    Context 'Get-AiForgeCodeBlock' {
        BeforeAll {
            $script:Readme = Join-Path $script:Scratch 'README.md'
            @('# Title', '', '```bash', 'npx skills add demo', '```', '', '```markdown', 'prompt line', '```') |
                Set-Content -LiteralPath $script:Readme
        }

        It 'extracts the first block of the requested language' {
            Get-AiForgeCodeBlock -Path $script:Readme -Language 'bash' | Should -Be 'npx skills add demo'
            Get-AiForgeCodeBlock -Path $script:Readme -Language 'markdown' | Should -Be 'prompt line'
        }

        It 'returns an empty string for a missing file' {
            Get-AiForgeCodeBlock -Path (Join-Path $script:Scratch 'absent.md') -Language 'bash' | Should -Be ''
        }
    }

    Context 'Get-AiForgeInstallArgument' {
        BeforeAll {
            $script:ArgsFile = Join-Path $script:Scratch 'install.args'
            @(
                '# reviewed command'
                'tool'
                '  argument with spaces  '
                '$(must-not-execute)'
                ''
            ) | Set-Content -LiteralPath $script:ArgsFile
            $script:InstallArguments = @(Get-AiForgeInstallArgument -Path $script:ArgsFile)
        }

        It 'returns one argument per non-comment line' {
            $script:InstallArguments | Should -Be @('tool', 'argument with spaces', '$(must-not-execute)')
        }

        It 'treats shell metacharacters as literal argument content' {
            $script:InstallArguments[2] | Should -Be '$(must-not-execute)'
        }

        It 'returns no arguments for a missing file' {
            @(Get-AiForgeInstallArgument -Path (Join-Path $script:Scratch 'absent.args')).Count | Should -Be 0
        }
    }

    Context 'Merge-AiForgeJsonObject' {
        BeforeAll {
            $base = '{"a":{"command":"x"},"shared":{"command":"base","env":{"K":"base","B":"only"}}}' | ConvertFrom-Json
            $overlay = '{"b":{"command":"y"},"shared":{"command":"over","env":{"K":"over"}}}' | ConvertFrom-Json
            $script:Merged = Merge-AiForgeJsonObject -Base $base -Overlay $overlay
        }

        It 'keeps entries that only the base declares' {
            $script:Merged.Contains('a') | Should -BeTrue
        }

        It 'adds entries that only the overlay declares' {
            $script:Merged.Contains('b') | Should -BeTrue
        }

        It 'lets the overlay win on a clash, matching the jq * operator' {
            $script:Merged['shared'].command | Should -Be 'over'
        }

        It 'deep-merges nested objects instead of replacing them' {
            $script:Merged['shared'].env.K | Should -Be 'over'
            $script:Merged['shared'].env.B | Should -Be 'only'
        }

        It 'folds a list of sources starting from $null' {
            $sources = @(
                ('{"a":{"command":"x"}}' | ConvertFrom-Json)
                ('{"b":{"command":"y"}}' | ConvertFrom-Json)
            )
            $accumulator = $null
            foreach ($source in $sources) {
                $accumulator = Merge-AiForgeJsonObject -Base $accumulator -Overlay $source
            }
            @($accumulator.Keys) | Should -Be @('a', 'b')
        }

        It 'does not leak dictionary members when re-merging its own output' {
            $first = Merge-AiForgeJsonObject -Base $null -Overlay ('{"a":{"command":"x"}}' | ConvertFrom-Json)
            $second = Merge-AiForgeJsonObject -Base $first -Overlay ('{"b":{"command":"y"}}' | ConvertFrom-Json)
            $second.Contains('Count') | Should -BeFalse
            $second.Contains('Keys') | Should -BeFalse
            $second.Count | Should -Be 2
        }
    }
}

Describe 'AiForge.Manifest' {
    BeforeAll {
        $script:ManifestTarget = Join-Path $script:Scratch 'manifest-target'
        New-Item -ItemType Directory -Path $script:ManifestTarget -Force | Out-Null
        $script:ManifestConfig = New-AiForgeConfig -ScriptRoot $script:RepoRoot
        $selection = [pscustomobject]@{
            Skills   = @([pscustomobject]@{ Name = 'demo'; Source = (Join-Path $script:RepoRoot 'skills/common/demo'); Sub = 'common' })
            Agents   = @()
            Remote   = @()
            Commands = @()
            Total    = 1
        }
        $context = New-AiForgeInstallContext -ProjectPath $script:ManifestTarget -Config $script:ManifestConfig `
            -Selection $selection -DryRun $true
        $script:Manifest = New-AiForgeManifest -Context $context
    }

    It 'uses the shared schema identifier' {
        $script:Manifest['schema'] | Should -Be 'ai-forge/install-manifest@1'
    }

    It 'labels items that come from this repository' {
        $script:Manifest['skills'][0]['source'] | Should -Be 'ai-forge'
    }

    It 'records the install path of every skill' {
        $script:Manifest['skills'][0]['path'] | Should -Be '.agents/skills/demo'
    }

    It 'records only remote installs that completed successfully' {
        $remote = [pscustomobject]@{
            Name   = 'remote-demo'
            Source = (Join-Path $script:RepoRoot 'skills/angular')
            Sub    = 'angular'
        }
        $selection = [pscustomobject]@{
            Skills   = @()
            Agents   = @()
            Remote   = @($remote)
            Commands = @()
            Total    = 1
        }
        $context = New-AiForgeInstallContext -ProjectPath $script:ManifestTarget -Config $script:ManifestConfig `
            -Selection $selection -DryRun $true

        (New-AiForgeManifest -Context $context)['remoteSkills'].Count | Should -Be 0
        $context.InstalledRemote.Add($remote)
        (New-AiForgeManifest -Context $context)['remoteSkills'][0]['name'] | Should -Be 'remote-demo'
    }

    It 'stamps an ISO-8601 UTC timestamp' {
        $script:Manifest['generatedAt'] | Should -Match '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$'
    }
}

Describe 'AiForge.AgentSettings' {
    BeforeAll {
        $script:AsProject = Join-Path $script:Scratch 'agent-settings-project'
        $agentsDir = Join-Path $script:AsProject '.agents/agents'
        New-Item -ItemType Directory -Path $agentsDir -Force | Out-Null

        $script:ReviewerSource = "---`nname: reviewer`ndescription: `"Reviews`"`nmodel: haiku`ntools:`n  - Read`nmcpServers: keep`n---`n# Body`n"
        $script:DebugSource = "---`nname: debug`ndescription: d`n---`nbody`n"
        [System.IO.File]::WriteAllText((Join-Path $agentsDir 'reviewer.md'), $script:ReviewerSource)
        [System.IO.File]::WriteAllText((Join-Path $agentsDir 'debug.md'), $script:DebugSource)

        $script:SettingsFile = Join-Path $script:AsProject '.agents/agent-settings.ini'
        [System.IO.File]::WriteAllText($script:SettingsFile, ((@(
            '[claude]', 'model = sonnet', 'effort = medium', 'name = hacked', ''
            '[claude:reviewer]', 'model = opus', 'tools = Read, Grep'
            '[cursor]', 'model = x', 'stray'
        )) -join "`n") + "`n")

        $script:Settings = Read-AiForgeAgentSettings -Path $script:SettingsFile
        $script:Marker = '<!-- marker -->'
    }

    Context 'ConvertFrom-AiForgeSettingsLine' {
        It 'classifies comments, sections, pairs and garbage' {
            (ConvertFrom-AiForgeSettingsLine -Line '# note').Kind | Should -Be 'skip'
            (ConvertFrom-AiForgeSettingsLine -Line '   ').Kind | Should -Be 'skip'
            (ConvertFrom-AiForgeSettingsLine -Line '[claude]').Kind | Should -Be 'section'
            (ConvertFrom-AiForgeSettingsLine -Line 'model = opus').Kind | Should -Be 'pair'
            (ConvertFrom-AiForgeSettingsLine -Line 'no equals sign').Kind | Should -Be 'bad'
            (ConvertFrom-AiForgeSettingsLine -Line 'model =').Kind | Should -Be 'bad'
            (ConvertFrom-AiForgeSettingsLine -Line '[claude:]').Kind | Should -Be 'bad'
        }

        It 'splits a [target:agent] section' {
            $line = ConvertFrom-AiForgeSettingsLine -Line '[claude:mr-pr-reviewer]'
            $line.Target | Should -Be 'claude'
            $line.Agent | Should -Be 'mr-pr-reviewer'
        }

        It 'keeps everything after the first equals sign in the value' {
            (ConvertFrom-AiForgeSettingsLine -Line 'tools = a=b, c').Value | Should -Be 'a=b, c'
        }
    }

    Context 'Read-AiForgeAgentSettings' {
        It 'warns about reserved keys, unknown targets and unparsable lines' {
            $script:Settings.Warnings.Count | Should -Be 3
            ($script:Settings.Warnings -join "`n") | Should -Match 'name'
            ($script:Settings.Warnings -join "`n") | Should -Match 'unknown target "cursor"'
            ($script:Settings.Warnings -join "`n") | Should -Match 'cannot parse'
        }

        It 'drops the sections of unsupported targets' {
            @($script:Settings.Sections | Where-Object { $_.Target -ceq 'cursor' }).Count | Should -Be 0
        }
    }

    Context 'Get-AiForgeAgentSettingsFor' {
        It 'overrides the target defaults key by key' {
            $lines = @(Get-AiForgeAgentSettingsFor -Settings $script:Settings -Target 'claude' -Agent 'reviewer')
            $lines | Should -Be @('model: opus', 'effort: medium', 'tools: Read, Grep')
        }

        It 'falls back to the defaults for an agent without a section' {
            $lines = @(Get-AiForgeAgentSettingsFor -Settings $script:Settings -Target 'claude' -Agent 'debug')
            $lines | Should -Be @('model: sonnet', 'effort: medium')
        }

        It 'returns nothing for a target the file does not declare' {
            @(Get-AiForgeAgentSettingsFor -Settings $script:Settings -Target 'other' -Agent 'debug').Count | Should -Be 0
        }
    }

    Context 'ConvertTo-AiForgeAgentFile' {
        It 'replaces existing keys with their continuation lines and injects the new ones' {
            $expected = "---`nname: reviewer`ndescription: `"Reviews`"`nmcpServers: keep`nmodel: opus`ntools: Read, Grep`n---`n<!-- marker -->`n# Body`n"
            ConvertTo-AiForgeAgentFile -Text $script:ReviewerSource -KeyValue @('model: opus', 'tools: Read, Grep') -Marker $script:Marker |
                Should -Be $expected
        }

        It 'normalises CRLF input to LF and always ends with a newline' {
            $result = ConvertTo-AiForgeAgentFile -Text "---`r`nname: a`r`n---`r`nbody" -KeyValue @('model: x') -Marker $script:Marker
            $result | Should -Be "---`nname: a`nmodel: x`n---`n<!-- marker -->`nbody`n"
        }

        It 'returns $null when there is no frontmatter' {
            ConvertTo-AiForgeAgentFile -Text "# just a body`n" -KeyValue @('model: x') -Marker $script:Marker | Should -BeNullOrEmpty
        }
    }

    Context 'Test-AiForgeAgentTargetSafe' {
        It 'accepts a missing or real folder' {
            Test-AiForgeAgentTargetSafe -ProjectPath $script:AsProject -Relative '.claude/agents' -WarningAction SilentlyContinue |
                Should -BeTrue
        }

        It 'rejects a symlinked folder' -Skip:$script:OnWindows {
            $linked = Join-Path $script:Scratch 'agent-settings-linked'
            New-Item -ItemType Directory -Path (Join-Path $linked '.claude') -Force | Out-Null
            New-Item -ItemType SymbolicLink -Path (Join-Path $linked '.claude/agents') -Target (Join-Path $script:AsProject '.agents/agents') | Out-Null
            Test-AiForgeAgentTargetSafe -ProjectPath $linked -Relative '.claude/agents' 3>$null | Should -BeFalse
        }
    }

    Context 'Invoke-AiForgeAgentSettings' {
        It 'previews without writing anything in dry-run' {
            Invoke-AiForgeAgentSettings -ProjectPath $script:AsProject -DryRun $true 3>$null | Should -Be 0
            Test-Path -LiteralPath (Join-Path $script:AsProject '.claude') | Should -BeFalse
        }

        It 'renders one file per agent and leaves the generic sources untouched' {
            Invoke-AiForgeAgentSettings -ProjectPath $script:AsProject 3>$null | Should -Be 2

            $reviewer = [System.IO.File]::ReadAllText((Join-Path $script:AsProject '.claude/agents/reviewer.md'))
            $reviewer | Should -Match '(?m)^model: opus$'
            $reviewer | Should -Match '(?m)^tools: Read, Grep$'
            $reviewer | Should -Not -Match 'haiku'
            $reviewer | Should -Match 'Generated by ai-forge'

            [System.IO.File]::ReadAllText((Join-Path $script:AsProject '.agents/agents/reviewer.md')) | Should -Be $script:ReviewerSource
        }

        It 'writes UTF-8 without BOM and LF line endings' {
            $bytes = [System.IO.File]::ReadAllBytes((Join-Path $script:AsProject '.claude/agents/debug.md'))
            $bytes[0] | Should -Be ([byte][char]'-')
            [System.Text.Encoding]::UTF8.GetString($bytes) | Should -Not -Match "`r"
        }

        It 'does nothing without a settings file' {
            $bare = Join-Path $script:Scratch 'agent-settings-bare'
            New-Item -ItemType Directory -Path (Join-Path $bare '.agents/agents') -Force | Out-Null
            Invoke-AiForgeAgentSettings -ProjectPath $bare | Should -Be 0
        }
    }
}
