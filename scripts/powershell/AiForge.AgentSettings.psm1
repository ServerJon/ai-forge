#Requires -Version 5.1

<#
.SYNOPSIS
    Per-project agent settings: renders model / effort / tools per tool.

.DESCRIPTION
    Port of section 1d of install.sh; keep the two in lockstep.

    The agent files in .agents/agents/ stay generic. A project can add
    <project>/.agents/agent-settings.ini to decide model, effort and tool
    permissions per tool; this module then renders one file per agent into that
    tool's own folder (e.g. .claude/agents/<name>.md) with the keys injected into
    the frontmatter. Every tool gets its own file, so their vocabularies never
    collide.

    Output is byte-identical to install.sh: UTF-8 without BOM, LF line endings,
    a trailing newline. The CI parity job diffs the two.
#>

Set-StrictMode -Version Latest

Import-Module (Join-Path $PSScriptRoot 'AiForge.Console.psm1') -DisableNameChecking
Import-Module (Join-Path $PSScriptRoot 'AiForge.Catalog.psm1') -DisableNameChecking

# Targets the settings file may declare, and the keys it may never set.
$script:SupportedTargets = @('claude')
$script:ReservedKeys = @('name', 'description')

function Get-AiForgeAgentSettingsPath {
    <#
    .SYNOPSIS
        Path of the project's agent settings file.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $ProjectPath)

    Join-Path $ProjectPath '.agents/agent-settings.ini'
}

function Get-AiForgeAgentTargetDirectory {
    <#
    .SYNOPSIS
        Folder (relative to the project) a target's rendered files go to, or
        $null for an unsupported target.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string] $Target)

    switch ($Target) {
        'claude' { '.claude/agents' }
        default { $null }
    }
}

function ConvertFrom-AiForgeSettingsLine {
    <#
    .SYNOPSIS
        Classifies one settings line as skip | section | pair | bad.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([AllowEmptyString()][Parameter(Mandatory)][string] $Line)

    $result = [pscustomobject]@{ Kind = 'skip'; Target = ''; Agent = ''; Key = ''; Value = '' }
    $text = $Line.TrimEnd("`r").Trim(" ", "`t")

    if ($text -eq '' -or $text -cmatch '^[#;]') { return $result }

    if ($text -cmatch '^\[.*\]$') {
        $inner = $text.Substring(1, $text.Length - 2).Trim(" ", "`t")
        $colon = $inner.IndexOf(':')
        if ($colon -ge 0) {
            $result.Target = $inner.Substring(0, $colon).Trim(" ", "`t")
            $result.Agent = $inner.Substring($colon + 1).Trim(" ", "`t")
        } else {
            $result.Target = $inner
        }
        $valid = $result.Target -cmatch '^[A-Za-z0-9_-]+$'
        if ($valid -and $colon -ge 0) { $valid = $result.Agent -cmatch '^[A-Za-z0-9._-]+$' }
        $result.Kind = if ($valid) { 'section' } else { 'bad' }
        return $result
    }

    $equals = $text.IndexOf('=')
    if ($equals -lt 0) { $result.Kind = 'bad'; return $result }

    $result.Key = $text.Substring(0, $equals).Trim(" ", "`t")
    $result.Value = $text.Substring($equals + 1).Trim(" ", "`t")
    if ($result.Key -cmatch '^[A-Za-z][A-Za-z0-9_-]*$' -and $result.Value -ne '') {
        $result.Kind = 'pair'
    } else {
        $result.Kind = 'bad'
    }
    $result
}

function Read-AiForgeAgentSettingFile {
    <#
    .SYNOPSIS
        Parses the settings file into ordered sections plus a list of warnings.

    .OUTPUTS
        An object with Sections (Target, Agent, Pairs) and Warnings (strings
        worded like the ones install.sh prints).
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string] $Path)

    $sections = [System.Collections.Generic.List[object]]::new()
    $warnings = [System.Collections.Generic.List[string]]::new()
    $shown = $script:SupportedTargets -join ' '

    $current = $null   # the section receiving pairs; $null when ignored
    $seen = $false
    $number = 0

    # ReadAllLines drops a leading UTF-8 BOM, as install.sh does.
    foreach ($raw in [System.IO.File]::ReadAllLines($Path)) {
        $number++
        $line = ConvertFrom-AiForgeSettingsLine -Line $raw
        switch ($line.Kind) {
            'skip' { }
            'section' {
                $seen = $true
                if ($script:SupportedTargets -contains $line.Target) {
                    $current = [pscustomobject]@{
                        Target = $line.Target
                        Agent  = $line.Agent
                        Pairs  = [System.Collections.Generic.List[object]]::new()
                    }
                    $sections.Add($current)
                } else {
                    $current = $null
                    $warnings.Add(('line {0}: unknown target "{1}" (supported: {2}); section ignored' -f $number, $line.Target, $shown))
                }
            }
            'pair' {
                if (-not $seen) {
                    $warnings.Add(('line {0}: "{1}" is outside any [section]; ignored' -f $number, $line.Key))
                } elseif ($null -ne $current) {
                    if ($script:ReservedKeys -contains $line.Key.ToLowerInvariant()) {
                        $warnings.Add(('line {0}: "{1}" belongs to the agent file and cannot be set here; ignored' -f $number, $line.Key))
                    } else {
                        $current.Pairs.Add([pscustomobject]@{ Key = $line.Key; Value = $line.Value })
                    }
                }
            }
            'bad' {
                if ($raw.TrimStart(" ", "`t").StartsWith('[')) { $current = $null }
                $warnings.Add(('line {0}: cannot parse (expected [target], [target:agent] or key = value); ignored' -f $number))
            }
        }
    }

    [pscustomobject]@{ Sections = $sections; Warnings = $warnings }
}

function Get-AiForgeAgentSettingsFor {
    <#
    .SYNOPSIS
        Merged `key: value` lines for one target + agent: the [target] defaults,
        overridden key by key by [target:agent]. Later duplicates win.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)][pscustomobject] $Settings,
        [Parameter(Mandatory)][string] $Target,
        [Parameter(Mandatory)][string] $Agent
    )

    $defaults = [ordered]@{}
    $overrides = [ordered]@{}

    foreach ($section in $Settings.Sections) {
        if ($section.Target -cne $Target) { continue }
        if ($section.Agent -ceq '') {
            foreach ($pair in $section.Pairs) { $defaults[$pair.Key] = $pair.Value }
        } elseif ($section.Agent -ceq $Agent) {
            foreach ($pair in $section.Pairs) { $overrides[$pair.Key] = $pair.Value }
        }
    }

    $lines = [System.Collections.Generic.List[string]]::new()
    foreach ($key in $defaults.Keys) {
        $value = if ($overrides.Contains($key)) { $overrides[$key] } else { $defaults[$key] }
        $lines.Add("${key}: $value")
    }
    foreach ($key in $overrides.Keys) {
        if (-not $defaults.Contains($key)) { $lines.Add("${key}: $($overrides[$key])") }
    }
    $lines.ToArray()
}

function ConvertTo-AiForgeAgentFile {
    <#
    .SYNOPSIS
        Injects `key: value` lines before the closing frontmatter delimiter.

    .DESCRIPTION
        A key that already exists in the frontmatter is replaced together with
        its indented / "- " continuation lines. Returns $null when the text has
        no frontmatter.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [AllowEmptyString()][Parameter(Mandatory)][string] $Text,
        [AllowEmptyCollection()][Parameter(Mandatory)][string[]] $KeyValue,
        [Parameter(Mandatory)][string] $Marker
    )

    $drop = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
    foreach ($entry in $KeyValue) { [void]$drop.Add($entry.Substring(0, $entry.IndexOf(':'))) }

    $source = [System.Collections.Generic.List[string]]::new([string[]]($Text -split "`r?`n"))
    if ($source.Count -gt 0 -and $source[$source.Count - 1] -eq '') { $source.RemoveAt($source.Count - 1) }

    $output = [System.Collections.Generic.List[string]]::new()
    $state = 0
    $skipping = $false

    foreach ($line in $source) {
        if ($state -eq 0) {
            if ($line -cne '---') { return $null }
            $state = 1
            $output.Add('---')
            continue
        }
        if ($state -eq 1) {
            if ($line -ceq '---') {
                foreach ($entry in $KeyValue) { $output.Add($entry) }
                $output.Add('---')
                $output.Add($Marker)
                $state = 2
                continue
            }
            if ($skipping -and $line -cmatch '^([ \t]|- )') { continue }
            $skipping = $false
            if ($line -cmatch '^[A-Za-z][A-Za-z0-9_-]*:') {
                $key = $Matches[0].Substring(0, $Matches[0].Length - 1)
                if ($drop.Contains($key)) { $skipping = $true; continue }
            }
        }
        $output.Add($line)
    }

    if ($state -ne 2) { return $null }
    ($output -join "`n") + "`n"
}

function Test-AiForgeAgentTargetSafe {
    <#
    .SYNOPSIS
        $false when the target folder (or .claude itself) is a symlink, so the
        generic .agents/agents files can never be overwritten through it.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string] $ProjectPath,
        [Parameter(Mandatory)][string] $Relative
    )

    $top = $Relative.Split('/')[0]
    foreach ($candidate in @($top, $Relative)) {
        $path = Join-Path $ProjectPath $candidate
        if (-not (Test-Path -LiteralPath $path)) { continue }
        $item = Get-Item -LiteralPath $path -Force
        if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            Write-AiForgeWarning "$Relative is a symlink (probably to .agents/agents); rendering through it would overwrite the generic agent files."
            Write-AiForgeWarning "Remove the symlink (e.g. rm $Relative) and re-run with -ApplyAgentSettings."
            return $false
        }
    }
    $true
}

function Invoke-AiForgeAgentRender {
    <#
    .SYNOPSIS
        Renders every agent in .agents/agents/ for each target the project's
        settings file declares. Does nothing when there is no settings file.

    .OUTPUTS
        The number of files rendered.
    #>
    [CmdletBinding()]
    [OutputType([int])]
    param(
        [Parameter(Mandatory)][string] $ProjectPath,
        [bool] $DryRun = $false
    )

    $settingsPath = Get-AiForgeAgentSettingsPath -ProjectPath $ProjectPath
    $agentsDir = Get-AiForgeAgentsDestination $ProjectPath
    if (-not (Test-Path -LiteralPath $settingsPath -PathType Leaf)) { return 0 }
    if (-not (Test-Path -LiteralPath $agentsDir -PathType Container)) { return 0 }

    $settings = Read-AiForgeAgentSettingFile -Path $settingsPath
    foreach ($message in $settings.Warnings) {
        Write-AiForgeWarning "$([System.IO.Path]::GetFileName($settingsPath)): $message"
    }

    $encoding = [System.Text.UTF8Encoding]::new($false)   # UTF-8 without BOM
    $rendered = 0

    foreach ($target in $script:SupportedTargets) {
        if (-not ($settings.Sections | Where-Object { $_.Target -ceq $target })) { continue }
        $relative = Get-AiForgeAgentTargetDirectory -Target $target
        if (-not (Test-AiForgeAgentTargetSafe -ProjectPath $ProjectPath -Relative $relative)) { continue }

        $files = Get-ChildItem -LiteralPath $agentsDir -Filter '*.md' -File | Sort-Object -Property Name
        foreach ($file in $files) {
            $name = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
            $keyValue = @(Get-AiForgeAgentSettingsFor -Settings $settings -Target $target -Agent $name)
            $keys = if ($keyValue.Count -gt 0) {
                ($keyValue | ForEach-Object { $_.Substring(0, $_.IndexOf(':')) }) -join ', '
            } else {
                'no overrides'
            }

            if ($DryRun) {
                Write-AiForgeDry "Would render agent: $name -> $relative/$name.md ($keys)"
                continue
            }

            $marker = "<!-- Generated by ai-forge from .agents/agents/$name.md and .agents/agent-settings.ini. Edit those, not this file. -->"
            $text = $encoding.GetString([System.IO.File]::ReadAllBytes($file.FullName))
            $content = ConvertTo-AiForgeAgentFile -Text $text -KeyValue $keyValue -Marker $marker
            if ($null -eq $content) {
                Write-AiForgeWarning "Skipped ${name}: no frontmatter found in $($file.FullName)"
                continue
            }

            $destinationDir = Join-Path $ProjectPath $relative
            New-Item -ItemType Directory -Path $destinationDir -Force | Out-Null
            $destination = Join-Path $destinationDir "$name.md"
            $temporary = "$destination.tmp.$PID"
            [System.IO.File]::WriteAllText($temporary, $content, $encoding)
            Move-Item -LiteralPath $temporary -Destination $destination -Force
            Write-AiForgeOk "Rendered agent: $name -> $relative/$name.md ($keys)"
            $rendered++
        }
    }
    $rendered
}

Export-ModuleMember -Function @(
    'Get-AiForgeAgentSettingsPath'
    'Get-AiForgeAgentTargetDirectory'
    'ConvertFrom-AiForgeSettingsLine'
    'Read-AiForgeAgentSettingFile'
    'Get-AiForgeAgentSettingsFor'
    'ConvertTo-AiForgeAgentFile'
    'Test-AiForgeAgentTargetSafe'
    'Invoke-AiForgeAgentRender'
)
