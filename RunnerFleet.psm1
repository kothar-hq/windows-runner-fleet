# RunnerFleet: start, scale, drain and test a fleet of self-hosted GitHub Actions runners in Windows containers under
# docker compose, with a free disk space guard. Everything specific to one owner (the GitHub owner and repository,
# names, labels, images, network, cache, docker pipe, paths) comes from a configuration file, environment variables
# and parameters, in that order of precedence (README.md has the schema).
#
# Safety rules, kept whatever the configuration says:
# - nothing here ever prunes;
# - it never starts, scales or stops a compose project or container outside the configured Prefix;
# - it refuses to start runners when Docker's data-root drive is below the minimum free space, unless told to;
# - registration tokens are fetched at run time, held only in the compose call's environment, and never stored.
Set-StrictMode -Version 3.0

$script:ComposeDir = Join-Path $PSScriptRoot 'compose'
# The compose files have runner1 ... runner5.
$script:MaxRunners = 5
# Runner.PerContainer: the runner image's RUNNER_COUNT takes 1 to 16.
$script:MaxPerContainer = 16

# The configuration schemas this version reads. A configuration file names its own with SchemaVersion; a breaking
# change to the schema adds a new number here (and is a new major version of the module, minor while on 0.x).
$script:SupportedSchemaVersions = @(1)

# Bump both together, from the release's docker-compose-windows-x86_64.exe.sha256.
$script:ComposeVersion = 'v5.7.0'
$script:ComposeSha256 = 'f5dc759702aec5c0602e247aa861d14853216e3f481c4eaaf83621a035ecf92f'

# Every Test-FleetCompose project, and so every container, volume and network it creates, starts with this. Its
# cleanup touches nothing else: the live fleet's project and network are named differently and use another subnet.
$script:TestProjectPrefix = 'ci-compose-'

# Environment variables that override a setting, and the setting they override. Parameters override both.
$script:EnvironmentOverrides = [ordered]@{
    FLEET_SCOPE        = 'GitHub.Scope'
    FLEET_OWNER        = 'GitHub.Owner'
    FLEET_REPOSITORY   = 'GitHub.Repository'
    FLEET_PREFIX       = 'Prefix'
    FLEET_PROJECT      = 'Project'
    RUNNER_IMAGE       = 'Runner.Image'
    FLEET_RUNNER_COUNT = 'Runner.Count'
    RUNNER_LABELS      = 'Runner.Labels'
    RUNNER_GROUP       = 'Runner.Group'
    FLEET_NETWORK      = 'Network.Name'
    FLEET_SUBNET       = 'Network.Subnet'
    FLEET_GATEWAY      = 'Network.Gateway'
    FLEET_CACHE        = 'Cache.Enabled'
    CACHE_IMAGE        = 'Cache.Image'
    CACHE_IP           = 'Cache.Ip'
    CACHE_ROOT         = 'Cache.Root'
    DOCKER_PIPE        = 'Docker.Pipe'
    FLEET_MIN_FREE_GB  = 'Disk.MinFreeGB'
    FLEET_WARN_FREE_GB = 'Disk.WarnFreeGB'
    FLEET_PER_CONTAINER = 'Runner.PerContainer'
}

# Settings whose value is a table of the owner's own keys, rather than a section of known settings.
$script:FreeformTables = @('RepoRunners.NamePrefixes')

#region Private helpers

function Get-FleetDefault {
    <#
    .SYNOPSIS
    A fresh copy of the built-in settings, which assume nothing about any one owner.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param()
    @{
        SchemaVersion = $null
        GitHub      = @{ Scope = 'Repo'; Owner = ''; Repository = '' }
        Prefix      = 'runner-fleet'
        Project     = 'runner-fleet'
        Runner      = @{
            Image = ''; Count = 2; NameFormat = '{ComputerName}-runner{N}'; OmitNumberOne = $false; PerContainer = 1
            Labels = @('nanoserver', 'docker'); Group = ''
        }
        Network     = @{ Name = 'runner-fleet'; Subnet = '172.31.250.0/24'; Gateway = '172.31.250.1' }
        Cache       = @{ Enabled = $false; Image = ''; Ip = '172.31.250.10'; Root = 'C:\ProgramData\RunnerFleet\artifact-cache'; BuildContext = '' }
        Docker      = @{ Pipe = '\\.\pipe\docker_engine' }
        Disk        = @{ MinFreeGB = 20; WarnFreeGB = 40 }
        Compose     = @{ Directory = '{LocalAppData}\RunnerFleet\docker-compose' }
        HandStarted = @{ NamePattern = ''; ImagePattern = '' }
        RepoRunners = @{ Count = 2; NamePrefix = '{ComputerName}-{Repository}'; NamePrefixes = @{} }
    }
}

function Merge-FleetSetting {
    <#
    .SYNOPSIS
    Copies settings from a configuration file's table over the defaults, recording unknown keys and misplaced values.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable]$Target,
        [Parameter(Mandatory)][hashtable]$Source,
        [string]$Path = '',
        [Parameter(Mandatory)][AllowEmptyCollection()][Collections.Generic.List[string]]$Problem
    )
    foreach ($key in $Source.Keys) {
        $full = $Path ? "$Path.$key" : "$key"
        if (-not $Target.ContainsKey($key)) {
            $Problem.Add("unknown setting $full")
            continue
        }
        if ($Target[$key] -is [hashtable] -and $full -notin $script:FreeformTables) {
            if ($Source[$key] -isnot [hashtable]) { $Problem.Add("$full must be a table (@{ ... })"); continue }
            Merge-FleetSetting -Target $Target[$key] -Source $Source[$key] -Path $full -Problem $Problem
        }
        else {
            $Target[$key] = $Source[$key]
        }
    }
}

function Find-SecretKey {
    <#
    .SYNOPSIS
    The paths of keys in a configuration table that look like a place for a secret.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([hashtable]$Table, [string]$Path = '')
    foreach ($key in $Table.Keys) {
        $full = $Path ? "$Path.$key" : "$key"
        if ("$key" -match 'token|secret|password|credential|\bpat\b') { $full }
        if ($Table[$key] -is [hashtable]) { Find-SecretKey -Table $Table[$key] -Path $full }
    }
}

function Write-FleetSetting {
    <#
    .SYNOPSIS
    Writes one dotted setting (Runner.Image) into an in-memory settings table.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Setting, [Parameter(Mandatory)][string]$Name, $Value)
    $parts = $Name -split '\.'
    $table = $Setting
    for ($i = 0; $i -lt $parts.Count - 1; $i++) { $table = $table[$parts[$i]] }
    $table[$parts[-1]] = $Value
}

function Test-InSubnet {
    <#
    .SYNOPSIS
    True when an IPv4 address is inside an IPv4 CIDR subnet.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Address, [string]$Subnet)
    $network, $bits = $Subnet -split '/', 2
    $ip = $null
    $net = $null
    $length = 0
    if (-not [Net.IPAddress]::TryParse($Address, [ref]$ip) -or -not [Net.IPAddress]::TryParse($network, [ref]$net) -or
        -not [int]::TryParse("$bits", [ref]$length) -or $length -lt 0 -or $length -gt 32 -or
        $ip.AddressFamily -ne 'InterNetwork' -or $net.AddressFamily -ne 'InterNetwork') { return $false }
    # Big-endian address bytes to a number. PowerShell gives every binary operator the same precedence, so no -shl here.
    $toNumber = { param($a) $b = $a.GetAddressBytes(); [Array]::Reverse($b); [BitConverter]::ToUInt32($b, 0) }
    $mask = [uint64]0
    for ($i = 0; $i -lt $length; $i++) { $mask += [uint64][math]::Pow(2, 31 - $i) }
    ([uint64](& $toNumber $ip) -band $mask) -eq ([uint64](& $toNumber $net) -band $mask)
}

function Expand-FleetToken {
    <#
    .SYNOPSIS
    Replaces {ComputerName}, {LocalAppData}, {Owner} and {Repository} in a setting.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Text, [hashtable]$Token)
    foreach ($name in $Token.Keys) { $Text = $Text.Replace("{$name}", "$($Token[$name])") }
    $Text
}

function Resolve-FleetConfig {
    <#
    .SYNOPSIS
    Builds the effective configuration from the defaults, a file, the environment and overrides, and lists every
    problem with it instead of stopping at the first.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string]$Path, [hashtable]$Override = @{}, [string]$ComputerName)
    $problems = [Collections.Generic.List[string]]::new()
    $setting = Get-FleetDefault
    $configDir = (Get-Location).Path

    if (-not $Path) { $Path = $env:RUNNER_FLEET_CONFIG }
    if ($Path) {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
            $problems.Add("the configuration file $Path doesn't exist")
        }
        else {
            $Path = (Resolve-Path -LiteralPath $Path).Path
            $configDir = Split-Path -Parent $Path
            try { $file = Import-PowerShellDataFile -LiteralPath $Path }
            catch { $file = $null; $problems.Add("the configuration file $Path isn't a PowerShell data file: $($_.Exception.Message)") }
            if ($file) {
                foreach ($secret in @(Find-SecretKey -Table $file)) {
                    $problems.Add("$secret looks like a secret. Never store a token in the configuration: the module gets one at run time")
                }
                Merge-FleetSetting -Target $setting -Source $file -Problem $problems
                if (-not $file.ContainsKey('SchemaVersion')) {
                    $problems.Add("SchemaVersion is required: add SchemaVersion = $($script:SupportedSchemaVersions[-1]) to the file, for the schema in README.md")
                }
                elseif ("$($file.SchemaVersion)" -notin @($script:SupportedSchemaVersions | ForEach-Object { "$_" })) {
                    $problems.Add("SchemaVersion $($file.SchemaVersion) isn't one this RunnerFleet reads ($($script:SupportedSchemaVersions -join ', ')): use a release that reads it, or update the file")
                }
            }
        }
    }
    foreach ($variable in $script:EnvironmentOverrides.Keys) {
        $value = [Environment]::GetEnvironmentVariable($variable)
        if (-not [string]::IsNullOrEmpty($value)) { Write-FleetSetting -Setting $setting -Name $script:EnvironmentOverrides[$variable] -Value $value }
    }
    foreach ($name in $Override.Keys) {
        if ($null -ne $Override[$name]) { Write-FleetSetting -Setting $setting -Name $name -Value $Override[$name] }
    }

    # Types: environment variables and parameters arrive as strings.
    $gh = $setting.GitHub
    $runner = $setting.Runner
    $count = 0
    if (-not [int]::TryParse("$($runner.Count)", [ref]$count) -or $count -lt 1 -or $count -gt $script:MaxRunners) {
        $problems.Add("Runner.Count is '$($runner.Count)'; it must be 1 to $script:MaxRunners")
    }
    $repoCount = 0
    if (-not [int]::TryParse("$($setting.RepoRunners.Count)", [ref]$repoCount) -or $repoCount -lt 1 -or $repoCount -gt $script:MaxRunners) {
        $problems.Add("RepoRunners.Count is '$($setting.RepoRunners.Count)'; it must be 1 to $script:MaxRunners")
    }
    $labels = @(if ($runner.Labels -is [string]) { $runner.Labels -split ',' } else { $runner.Labels }) |
        ForEach-Object { "$_".Trim() } | Where-Object { $_ }
    $cacheEnabled = $setting.Cache.Enabled
    if ($cacheEnabled -is [string]) { $cacheEnabled = $cacheEnabled -in 'true', '1', 'yes', '$true' }
    $omitOne = $runner.OmitNumberOne
    if ($omitOne -is [string]) { $omitOne = $omitOne -in 'true', '1', 'yes', '$true' }
    $minFree = 0.0
    try { $minFree = ConvertTo-MinFreeGB "$($setting.Disk.MinFreeGB)" } catch { $problems.Add("Disk.MinFreeGB: $($_.Exception.Message)") }
    $warnFree = 0.0
    try { $warnFree = ConvertTo-WarnFreeGB "$($setting.Disk.WarnFreeGB)" } catch { $problems.Add("Disk.WarnFreeGB: $($_.Exception.Message)") }
    $perContainer = 0
    if (-not [int]::TryParse("$($runner.PerContainer)", [ref]$perContainer) -or $perContainer -lt 1 -or $perContainer -gt $script:MaxPerContainer) {
        $problems.Add("Runner.PerContainer is '$($runner.PerContainer)'; it must be 1 to $script:MaxPerContainer")
    }

    # Values
    if ($gh.Scope -notin 'Repo', 'Org') { $problems.Add("GitHub.Scope is '$($gh.Scope)'; it must be Repo or Org") }
    if ($gh.Owner -notmatch '^[A-Za-z0-9][A-Za-z0-9-]{0,38}$') { $problems.Add("GitHub.Owner '$($gh.Owner)' isn't a GitHub user or organization name") }
    if ($gh.Scope -eq 'Repo' -and $gh.Repository -notmatch '^[\w.-]+$') { $problems.Add("GitHub.Repository '$($gh.Repository)' is required for Repo scope, and must be a repository name") }
    if ($gh.Scope -eq 'Org' -and $gh.Repository) { $problems.Add('GitHub.Repository must be empty for Org scope: organization runners serve every repository the runner group allows') }
    if ($runner.Group -and $gh.Scope -ne 'Org') { $problems.Add('Runner.Group needs Org scope: runner groups belong to organizations') }
    if ($setting.Prefix -notmatch '^[a-z0-9][a-z0-9_.-]*$') { $problems.Add("Prefix '$($setting.Prefix)' must be lower case letters, digits, '.', '_' or '-'") }
    if ($setting.Project -notmatch '^[a-z0-9][a-z0-9_-]*$') { $problems.Add("Project '$($setting.Project)' must be lower case letters, digits, '_' or '-'") }
    elseif (-not $setting.Project.StartsWith($setting.Prefix)) { $problems.Add("Project '$($setting.Project)' must start with Prefix '$($setting.Prefix)'") }
    if (-not $runner.Image) { $problems.Add('Runner.Image is required: the runner image, built or pulled on this host') }
    if ($runner.NameFormat -notmatch '\{N\}') { $problems.Add("Runner.NameFormat '$($runner.NameFormat)' must contain {N}, the runner's number") }
    if (-not $labels) { $problems.Add('Runner.Labels needs at least one label') }
    foreach ($label in $labels) { if ($label -notmatch '^[\w.-]+$') { $problems.Add("Runner.Labels: '$label' isn't a valid label") } }
    if ($setting.Network.Name -notmatch '^[\w.-]+$') { $problems.Add("Network.Name '$($setting.Network.Name)' isn't a valid network name") }
    if ($setting.Network.Subnet -notmatch '^\d{1,3}(\.\d{1,3}){3}/(\d|[12]\d|3[0-2])$' -or -not (Test-InSubnet ($setting.Network.Subnet -split '/')[0] $setting.Network.Subnet)) {
        $problems.Add("Network.Subnet '$($setting.Network.Subnet)' must be an IPv4 CIDR subnet, for example 172.31.250.0/24")
    }
    else {
        if (-not (Test-InSubnet $setting.Network.Gateway $setting.Network.Subnet)) { $problems.Add("Network.Gateway '$($setting.Network.Gateway)' must be inside $($setting.Network.Subnet)") }
        if (-not (Test-InSubnet $setting.Cache.Ip $setting.Network.Subnet)) { $problems.Add("Cache.Ip '$($setting.Cache.Ip)' must be inside $($setting.Network.Subnet)") }
    }
    if ($cacheEnabled) {
        if (-not $setting.Cache.Image) { $problems.Add('Cache.Image is required when Cache.Enabled is $true') }
        if (-not [IO.Path]::IsPathRooted("$($setting.Cache.Root)")) { $problems.Add("Cache.Root '$($setting.Cache.Root)' must be a full path on the host") }
    }
    if ($setting.Docker.Pipe -notmatch '^\\\\\.\\pipe\\[\w.-]+$') { $problems.Add("Docker.Pipe '$($setting.Docker.Pipe)' must be a named pipe such as \\.\pipe\docker_engine") }
    if (-not $setting.Compose.Directory) { $problems.Add('Compose.Directory is required') }
    if ($setting.RepoRunners.NamePrefixes -isnot [hashtable]) { $problems.Add('RepoRunners.NamePrefixes must be a table of repository name = name prefix') }

    $computer = $ComputerName ? $ComputerName : ($env:COMPUTERNAME ? $env:COMPUTERNAME : [Environment]::MachineName)
    $token = @{
        ComputerName = $computer
        LocalAppData = $env:LOCALAPPDATA
        Owner        = $gh.Owner
        Repository   = $gh.Repository
    }
    $names = @(foreach ($n in 1..$script:MaxRunners) {
            $number = if ($n -eq 1 -and $omitOne) { '' } else { "$n" }
            (Expand-FleetToken $runner.NameFormat $token).Replace('{N}', $number)
        })
    # With several runners in a container, the extra ones are named <name>-2 ... <name>-<PerContainer>
    $suffixLength = $perContainer -gt 1 ? "-$perContainer".Length : 0
    foreach ($name in $names) {
        if ($name.Length -le 64 -and $name.Length + $suffixLength -gt 64) {
            $problems.Add("runner name '$name' from Runner.NameFormat is too long for Runner.PerContainer ${perContainer}: the extra runners add -2 to -$perContainer, and a name is 64 characters at most")
        }
        if ($name -notmatch '^[\w.-]{1,64}$') { $problems.Add("runner name '$name' from Runner.NameFormat must be 1 to 64 letters, digits, '.', '_' or '-'") }
    }
    if (@($names | Sort-Object -Unique).Count -ne $names.Count) { $problems.Add("Runner.NameFormat '$($runner.NameFormat)' gives duplicate names: $($names -join ', ')") }

    $target = if ($gh.Scope -eq 'Org') { $gh.Owner } else { "$($gh.Owner)/$($gh.Repository)" }
    $buildContext = if ($setting.Cache.BuildContext) {
        [IO.Path]::GetFullPath((Join-Path $configDir $setting.Cache.BuildContext))
    }
    $prefixes = @{}
    if ($setting.RepoRunners.NamePrefixes -is [hashtable]) {
        foreach ($key in $setting.RepoRunners.NamePrefixes.Keys) { $prefixes["$key"] = Expand-FleetToken "$($setting.RepoRunners.NamePrefixes[$key])" $token }
    }
    @{
        Problem = $problems
        Config  = [pscustomobject]@{
            ConfigPath             = $Path
            SchemaVersion          = $setting.SchemaVersion
            Scope                  = $gh.Scope
            Owner                  = $gh.Owner
            Repository             = $gh.Repository
            Target                 = $target
            Url                    = "https://github.com/$target"
            Prefix                 = $setting.Prefix
            Project                = $setting.Project
            RunnerImage            = $runner.Image
            RunnerCount            = $count
            PerContainer           = $perContainer
            RunnerNames            = $names
            RunnerLabels           = $labels -join ','
            RunnerGroup            = "$($runner.Group)"
            NetworkName            = $setting.Network.Name
            Subnet                 = $setting.Network.Subnet
            Gateway                = $setting.Network.Gateway
            CacheEnabled           = [bool]$cacheEnabled
            CacheImage             = $setting.Cache.Image
            CacheIp                = $setting.Cache.Ip
            CacheRoot              = $setting.Cache.Root
            CacheBuildContext      = $buildContext
            DockerPipe             = $setting.Docker.Pipe
            MinFreeGB              = $minFree
            WarnFreeGB             = $warnFree
            ComposeDirectory       = Expand-FleetToken $setting.Compose.Directory $token
            HandStartedNamePattern = Expand-FleetToken $setting.HandStarted.NamePattern $token
            HandStartedImagePattern = $setting.HandStarted.ImagePattern
            RepoRunnerCount        = $repoCount
            RepoRunnerNamePrefix   = $setting.RepoRunners.NamePrefix
            RepoRunnerNamePrefixes = $prefixes
            ComputerName           = $computer
        }
    }
}

function ConvertTo-MinFreeGB {
    <#
    .SYNOPSIS
    Parses a minimum free space in GB: empty means 20, anything that isn't a number of 0 or more throws.
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param([AllowEmptyString()][AllowNull()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 20.0 }
    $parsed = 0.0
    $ok = [double]::TryParse($Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)
    if (-not $ok -or $parsed -lt 0 -or [double]::IsNaN($parsed) -or [double]::IsInfinity($parsed)) {
        throw "the minimum free space '$Value' (-MinFreeGB or FLEET_MIN_FREE_GB) must be a number of GB, 0 or more"
    }
    $parsed
}

function ConvertTo-WarnFreeGB {
    <#
    .SYNOPSIS
    Parses the free space, in GB, below which a job gets a warning: empty means 40, anything that isn't a number of 0 or more throws.
    .DESCRIPTION
    0 turns the warning off. A value at or below the minimum is valid and leaves no warning band: the runner image's
    hook then reports only the error.
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param([AllowEmptyString()][AllowNull()][string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return 40.0 }
    $parsed = 0.0
    $ok = [double]::TryParse($Value, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed)
    if (-not $ok -or $parsed -lt 0 -or [double]::IsNaN($parsed) -or [double]::IsInfinity($parsed)) {
        throw "the warning level '$Value' (FLEET_WARN_FREE_GB) must be a number of GB, 0 or more (0 turns the warning off)"
    }
    $parsed
}

function Get-RunnerRegistrationName {
    <#
    .SYNOPSIS
    The names one runner container registers: the name, then name-2 ... name-<Count>, as the image's start.ps1 does.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Name, [ValidateRange(1, 16)][int]$Count = 1)
    $Name
    for ($number = 2; $number -le $Count; $number++) { "$Name-$number" }
}

function Assert-FleetDiskSpace {
    <#
    .SYNOPSIS
    Throws when Docker's data-root drive is below the minimum, unless -SkipDiskCheck; returns the minimum it used.
    #>
    [CmdletBinding()]
    [OutputType([double])]
    param([string]$MinFreeGB, [switch]$SkipDiskCheck, [string]$Action = 'Starting runners')
    $disk = Test-FleetDiskSpace -MinFreeGB $MinFreeGB
    if ($disk.Enough) { "Disk: $($disk.Message)" | Out-Host }
    elseif ($SkipDiskCheck) { Write-Warning "Disk: $($disk.Message). $Action anyway (-SkipDiskCheck)." }
    else { throw "Disk: $($disk.Message). $Action refused. Free space on the host first (never docker prune a shared host), or pass -SkipDiskCheck." }
    $disk.MinFreeGB
}

function Get-RegistrationToken {
    <#
    .SYNOPSIS
    A short-lived runner registration token for a repository (owner/name) or an organization, from -Token or gh.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Target, [securestring]$Token)
    if ($Token) { return (ConvertFrom-SecureString -SecureString $Token -AsPlainText) }
    $endpoint = if ($Target.Contains('/')) { "repos/$Target" } else { "orgs/$Target" }
    $value = gh api -X POST "$endpoint/actions/runners/registration-token" --jq .token
    if (-not $value) { throw "could not get a registration token for $Target with gh (it needs admin rights there)" }
    $value
}

function Push-FleetEnvironment {
    <#
    .SYNOPSIS
    Sets some environment variables for this process, and returns what they were for Pop-FleetEnvironment.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)][hashtable]$Environment)
    $saved = @{}
    foreach ($name in $Environment.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        # [NullString]::Value, not $null: PowerShell turns $null into an empty string, which sets the variable to empty
        # instead of removing it, and a compose variable that is unset is not the same as one that is empty.
        [Environment]::SetEnvironmentVariable($name, $(if ($null -eq $Environment[$name]) { [NullString]::Value } else { "$($Environment[$name])" }))
    }
    $saved
}

function Pop-FleetEnvironment {
    <#
    .SYNOPSIS
    Puts back the environment variables Push-FleetEnvironment changed, removing those that weren't set.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable]$Saved)
    foreach ($name in $Saved.Keys) { [Environment]::SetEnvironmentVariable($name, $(if ($null -eq $Saved[$name]) { [NullString]::Value } else { $Saved[$name] })) }
}

function Get-FleetComposeEnvironment {
    <#
    .SYNOPSIS
    The variables compose.yaml reads, from a resolved configuration.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([Parameter(Mandatory)]$Config)
    $environment = @{
        FLEET_PROJECT     = $Config.Project
        FLEET_NETWORK     = $Config.NetworkName
        FLEET_SUBNET      = $Config.Subnet
        FLEET_GATEWAY     = $Config.Gateway
        CACHE_IP          = $Config.CacheIp
        CACHE_IMAGE       = $Config.CacheEnabled ? $Config.CacheImage : $null
        CACHE_ROOT        = $Config.CacheRoot
        RUNNER_IMAGE      = $Config.RunnerImage
        RUNNER_REPO       = $Config.Target
        RUNNER_LABELS     = $Config.RunnerLabels
        RUNNER_GROUP      = $Config.RunnerGroup
        DOCKER_PIPE       = $Config.DockerPipe
        FLEET_MIN_FREE_GB = "$($Config.MinFreeGB)"
        FLEET_WARN_FREE_GB = "$($Config.WarnFreeGB)"
        # Only above 1: with one runner per container, the container's environment stays as it was before PerContainer.
        RUNNER_COUNT      = $Config.PerContainer -gt 1 ? "$($Config.PerContainer)" : $null
    }
    for ($n = 1; $n -le $script:MaxRunners; $n++) { $environment["RUNNER_NAME_$n"] = $Config.RunnerNames[$n - 1] }
    $environment
}

function Get-ComposeArgument {
    <#
    .SYNOPSIS
    The -f arguments for the fleet's compose files: compose.yaml, plus compose.nocache.yaml without the cache.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([Parameter(Mandatory)]$Config)
    $files = @('-f', (Join-Path $script:ComposeDir 'compose.yaml'))
    if (-not $Config.CacheEnabled) { $files += '-f', (Join-Path $script:ComposeDir 'compose.nocache.yaml') }
    $files
}

function Invoke-ComposeUp {
    <#
    .SYNOPSIS
    Runs compose up --wait for some services with the compose variables and a registration token set for that call only.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ComposeExe,
        [Parameter(Mandatory)][string[]]$ComposeArgument,
        [Parameter(Mandatory)][string[]]$Service,
        [Parameter(Mandatory)][hashtable]$Environment,
        [Parameter(Mandatory)][string]$Target,
        [securestring]$Token
    )
    $Environment = $Environment.Clone()
    $Environment.RUNNER_TOKEN = Get-RegistrationToken -Target $Target -Token $Token
    $saved = Push-FleetEnvironment -Environment $Environment
    try {
        & $ComposeExe @ComposeArgument up -d --wait @Service | Out-Host
        if ($LASTEXITCODE) { throw "compose up failed: $LASTEXITCODE" }
        & $ComposeExe @ComposeArgument ps | Out-Host
    }
    finally {
        Pop-FleetEnvironment -Saved $saved
    }
}

function Assert-ImagePresent {
    <#
    .SYNOPSIS
    Throws unless every image is already on this host.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string[]]$Image)
    foreach ($name in $Image) {
        docker image inspect $name *> $null
        if ($LASTEXITCODE) { throw "image $name is not on this host; build it or pull it first" }
    }
}

function Get-RunnerContainer {
    <#
    .SYNOPSIS
    The running runner containers Stop-ActionRunner selects, with each one's registration name and GitHub target.
    .DESCRIPTION
    A container with RUNNER_COUNT above 1 runs several runners: RunnerNames has every name it registers (name, name-2 ...),
    and a container is busy while any of them is. The count comes from the container's own environment, so it is right
    for containers started by hand and for those a configuration with another Runner.PerContainer started earlier.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$NamePattern, [string]$ImagePattern, [bool]$IncludeFleet, [string[]]$Container, [string]$DefaultTarget,
        [string]$Prefix)
    $lines = docker ps --format '{{.Names}}|{{.Image}}|{{.Label "com.docker.compose.project"}}'
    if ($LASTEXITCODE) { throw "docker ps failed: $LASTEXITCODE" }
    foreach ($line in $lines) {
        $name, $image, $project = $line -split '\|', 3
        if ($Container) {
            if ($Container -notcontains $name) { continue }
        }
        elseif (-not (($ImagePattern -and $image -like $ImagePattern) -or ($NamePattern -and $name -like $NamePattern)) -or ($project -and -not $IncludeFleet)) {
            continue
        }
        # Compose containers are the module's only if their project has the configured prefix.
        if ($project -and -not $project.StartsWith($Prefix)) {
            Write-Warning "skipping ${name}: its compose project $project doesn't start with the configured prefix $Prefix"
            continue
        }
        if (-not $project -and $Container -and -not ($NamePattern -and $name -like $NamePattern)) {
            Write-Warning "skipping ${name}: it isn't a compose container with the prefix $Prefix, nor matches HandStarted.NamePattern"
            continue
        }
        $envVars = docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' $name
        $runnerName = ($envVars | Where-Object { $_ -like 'RUNNER_NAME=*' } | Select-Object -First 1) -replace '^RUNNER_NAME=', ''
        $url = ($envVars | Where-Object { $_ -like 'RUNNER_URL=*' } | Select-Object -First 1) -replace '^RUNNER_URL=', ''
        $runnerTarget = if ($url -match '^https://github\.com/([^/]+(?:/[^/]+?)?)/?$') { $Matches[1] } else { $DefaultTarget }
        # An unreadable RUNNER_COUNT counts as 1: the image refuses to start with one, so there is only the one name to ask about.
        $countText = ($envVars | Where-Object { $_ -like 'RUNNER_COUNT=*' } | Select-Object -First 1) -replace '^RUNNER_COUNT=', ''
        $runnerCount = 0
        if (-not [int]::TryParse("$countText", [ref]$runnerCount) -or $runnerCount -lt 1 -or $runnerCount -gt $script:MaxPerContainer) { $runnerCount = 1 }
        $registered = $runnerName ? $runnerName : $name
        [pscustomobject]@{
            Container   = $name
            Image       = $image
            RunnerName  = $registered
            RunnerCount = $runnerCount
            RunnerNames = @(Get-RunnerRegistrationName -Name $registered -Count $runnerCount)
            Repo        = $runnerTarget
        }
    }
}

function Get-RunnerBusyMap {
    <#
    .SYNOPSIS
    "target/registration name" -> busy, for every runner GitHub knows in those repositories or organizations.
    #>
    [CmdletBinding()]
    [OutputType([hashtable])]
    param([string[]]$Repo)
    $map = @{}
    foreach ($one in $Repo) {
        $endpoint = if ($one.Contains('/')) { "repos/$one" } else { "orgs/$one" }
        $json = gh api "$endpoint/actions/runners" --paginate --jq '.runners[] | {name, busy}'
        if ($LASTEXITCODE) { throw "listing the runners of $one failed: $LASTEXITCODE" }
        foreach ($line in $json) { $r = $line | ConvertFrom-Json; $map["$one/$($r.name)"] = [bool]$r.busy }
    }
    $map
}

function Test-RunnerContainerBusy {
    <#
    .SYNOPSIS
    Whether GitHub reports any runner of a container busy: its own name, or (with RUNNER_COUNT above 1) name-2 and on.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)]$Runner, [Parameter(Mandatory)][hashtable]$Busy)
    foreach ($name in $Runner.RunnerNames) { if ($Busy["$($Runner.Repo)/$name"]) { return $true } }
    $false
}

function Get-OnlineRunnerName {
    <#
    .SYNOPSIS
    The registration names of the runners GitHub reports online in a repository (owner/name) or an organization.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Target)
    $endpoint = if ($Target.Contains('/')) { "repos/$Target" } else { "orgs/$Target" }
    $names = gh api "$endpoint/actions/runners" --paginate --jq '.runners[] | select(.status == "online") | .name'
    if ($LASTEXITCODE) { throw "listing the runners of $Target failed: $LASTEXITCODE" }
    @($names | Where-Object { $_ })
}

function Assert-RunnerRegistration {
    <#
    .SYNOPSIS
    Waits until every runner a container is expected to register is online in GitHub, or throws naming the image.
    .DESCRIPTION
    With Runner.PerContainer above 1, each container should register PerContainer runners. An image that predates
    RUNNER_COUNT ignores it and registers one, so the fleet would be a fraction of the size the configuration says. The
    check counts the expected names (name, name-2 ...) that are online, and fails when fewer than PerContainer times
    the number of containers appear within the timeout (PLT-0003). It never stops or removes the containers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string[]]$Name,
        [Parameter(Mandatory)][string]$Image,
        [Parameter(Mandatory)][int]$PerContainer,
        [int]$TimeoutSeconds = 180,
        [int]$PollSeconds = 5
    )
    $expected = @($Name | ForEach-Object { Get-RunnerRegistrationName -Name $_ -Count $PerContainer })
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while ($true) {
        $online = @(Get-OnlineRunnerName -Target $Target)
        $found = @($expected | Where-Object { $online -contains $_ })
        if ($found.Count -ge $expected.Count) {
            "Registered $($found.Count) runner(s) in $Target ($PerContainer per container)." | Out-Host
            return
        }
        if ((Get-Date) -ge $deadline) {
            $missing = @($expected | Where-Object { $online -notcontains $_ })
            throw ("image $Image registered only $($found.Count) of the $($expected.Count) runners expected in $Target " +
                "($PerContainer per container, $(@($Name).Count) container(s)) within $TimeoutSeconds seconds; not online: $($missing -join ', '). " +
                "An image too old for RUNNER_COUNT registers one runner per container: use a newer image, or set Runner.PerContainer to 1. " +
                'The containers are left running.')
        }
        Start-Sleep -Seconds $PollSeconds
    }
}

function Get-BusyFleetRunner {
    <#
    .SYNOPSIS
    The running runner containers (the fleet's, per-repository ones and hand-started ones) that GitHub reports busy.
    .DESCRIPTION
    Runner containers are those with the configured prefix running the configured runner image, plus any that match
    HandStarted. A runner GitHub doesn't know counts as idle, as in Stop-ActionRunner. If GitHub can't be asked, it
    throws, so a failed check is never read as "idle".
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][pscustomobject]$Config)
    $found = [Collections.Generic.Dictionary[string, object]]::new()
    $imagePatterns = @(@($Config.RunnerImage, $Config.HandStartedImagePattern) | Where-Object { $_ } | Select-Object -Unique)
    # Get-RunnerContainer takes one image pattern, so ask once for each.
    $passes = @($imagePatterns.Count ? $imagePatterns : '')
    foreach ($pass in $passes) {
        $containers = Get-RunnerContainer -NamePattern $Config.HandStartedNamePattern -ImagePattern $pass -IncludeFleet $true `
            -DefaultTarget $Config.Target -Prefix $Config.Prefix
        foreach ($container in $containers) { $found[$container.Container] = $container }
    }
    $runners = @($found.Values)
    if (-not $runners) { return }
    $busy = Get-RunnerBusyMap -Repo @($runners.Repo | Sort-Object -Unique)
    $runners | Where-Object { Test-RunnerContainerBusy -Runner $_ -Busy $busy }
}

function Test-FleetElevated {
    <#
    .SYNOPSIS
    Whether this process runs as an administrator (Windows only).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    if (-not $IsWindows) { return $false }
    $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
    $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function ConvertFrom-DockerCreatedAt {
    <#
    .SYNOPSIS
    Parses docker's CreatedAt ("2026-12-01 10:22:33 +0000 UTC"); returns $null when it isn't in that form.
    #>
    [CmdletBinding()]
    [OutputType([DateTimeOffset])]
    param([string]$Value)
    if ($Value -notmatch '^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) ([+-])(\d{2})(\d{2})') { return $null }
    $local = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    $offset = [timespan]::new([int]$Matches[3], [int]$Matches[4], 0)
    if ($Matches[2] -eq '-') { $offset = $offset.Negate() }
    [DateTimeOffset]::new($local, $offset)
}

function Get-FleetImage {
    <#
    .SYNOPSIS
    Every image on the host, one object per tag (or one for an untagged image): Id, Reference, Dangling and Created.
    .DESCRIPTION
    The dangling images are Docker's own set, docker image ls --filter dangling=true: the images Docker's own image
    cleanup command would remove. A plain docker image ls shows only some of them as <none>:<none>. On a Windows host on 2026-12-12 it showed
    1, while the filter returned 236 (issue #17), so the filter's IDs are added as dangling images too.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param()
    $format = '{{.ID}}|{{.Repository}}|{{.Tag}}|{{.CreatedAt}}'
    $lines = docker image ls --no-trunc --format $format
    if ($LASTEXITCODE) { throw "docker image ls failed: $LASTEXITCODE" }
    $danglingLines = docker image ls --no-trunc --filter dangling=true --format $format
    if ($LASTEXITCODE) { throw "docker image ls --filter dangling=true failed: $LASTEXITCODE" }
    $danglingIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($line in $danglingLines) { if (-not [string]::IsNullOrWhiteSpace($line)) { [void]$danglingIds.Add(($line -split '\|', 2)[0]) } }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($line in @($lines) + @($danglingLines)) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $id, $repository, $tag, $created = $line -split '\|', 4
        $tagged = $repository -ne '<none>' -and $tag -ne '<none>'
        # One object per tag; an untagged image once, whichever listing showed it
        if (-not $tagged -and -not $seen.Add($id)) { continue }
        if ($tagged -and -not $seen.Add("$id|${repository}:$tag")) { continue }
        [pscustomobject]@{
            Id         = $id
            Repository = $repository
            Tag        = $tag
            Reference  = $tagged ? "${repository}:$tag" : $null
            Dangling   = -not $tagged -and ($danglingIds.Contains($id) -or ($repository -eq '<none>' -and $tag -eq '<none>'))
            Created    = ConvertFrom-DockerCreatedAt $created
        }
    }
}

function Get-ContainerImageId {
    <#
    .SYNOPSIS
    The IDs of the images that any container, running or stopped, was created from.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $containers = @(docker ps -a -q --no-trunc)
    if ($LASTEXITCODE) { throw "docker ps failed: $LASTEXITCODE" }
    if (-not $containers) { return }
    $ids = @(docker inspect --format '{{.Image}}' @containers 2>$null)
    if ($LASTEXITCODE) {
        # One container removed after docker ps (CI jobs create and remove them all the time) fails the whole call.
        # Ask again one at a time, and skip only those docker says no longer exist: a container that's gone no longer
        # holds its image. Any other error still throws, so a failed check is never read as "not in use".
        $ids = foreach ($container in $containers) {
            $output = @(docker inspect --format '{{.Image}}' $container 2>&1)
            if (-not $LASTEXITCODE) { $output | Where-Object { $_ -is [string] }; continue }
            $message = ($output | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) -join ' '
            if ($message -match 'No such (container|object)') { Write-Verbose "skipping container $container, removed since docker ps"; continue }
            throw "docker inspect $container failed: $LASTEXITCODE $message"
        }
    }
    @($ids) | Where-Object { $_ } | Select-Object -Unique
}

function Get-FleetProtectedImageId {
    <#
    .SYNOPSIS
    The IDs of the fleet's own images: the runner image, the cache image and anything matching HandStarted.ImagePattern.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][pscustomobject]$Config, [Parameter(Mandatory)][AllowEmptyCollection()][object[]]$Image)
    $ids = [Collections.Generic.HashSet[string]]::new()
    $references = @(@($Config.RunnerImage, $Config.CacheImage) | Where-Object { $_ })
    foreach ($reference in $references) {
        $id = docker image inspect --format '{{.Id}}' $reference 2>$null
        if (-not $LASTEXITCODE -and $id) { [void]$ids.Add("$id".Trim()) }
    }
    if ($Config.HandStartedImagePattern) {
        $matching = @($Image | Where-Object { $_.Reference -and $_.Reference -like $Config.HandStartedImagePattern })
        foreach ($one in $matching) { [void]$ids.Add($one.Id) }
    }
    $ids
}

function Get-FleetOrphanLayer {
    <#
    .SYNOPSIS
    Finds layer folders under <data-root>\windowsfilter that no image or container references. Read only.
    .DESCRIPTION
    An image layer is referenced by image\windowsfilter\layerdb\sha256\<id>\cache-id. A container's writable layer is
    referenced by layerdb\mounts\<id>\mount-id, and its init layer by init-id. Every folder not named by one of those
    is an orphan. Folders written within -RecentHours are marked Recent: a pull or build may be writing them.
    It reports folder counts, never sizes: Windows layers share files through hard links, so summed folder sizes
    over-count what removing them would free. It throws when the layout isn't as described or no reference is found,
    rather than call every folder an orphan.
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)][string]$DockerRootDir,
        [Parameter(Mandatory)][DateTimeOffset]$Now,
        [ValidateRange(0, 168)][int]$RecentHours = 3
    )
    $filterDir = [IO.Path]::Combine($DockerRootDir, 'windowsfilter')
    $layerDb = [IO.Path]::Combine($DockerRootDir, 'image', 'windowsfilter', 'layerdb')
    $imageDir = Join-Path -Path $layerDb -ChildPath 'sha256'
    $mountDir = Join-Path -Path $layerDb -ChildPath 'mounts'
    foreach ($required in $filterDir, $imageDir, $mountDir) {
        if (-not (Test-Path -LiteralPath $required -PathType Container)) { throw "$required not found: is $DockerRootDir a Windows Docker data root?" }
    }
    $readId = {
        param([string]$Folder, [string]$File)
        $path = Join-Path -Path $Folder -ChildPath $File
        if (Test-Path -LiteralPath $path -PathType Leaf) { (Get-Content -LiteralPath $path -Raw).Trim() }
    }
    $byImage = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $byContainer = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($layer in Get-ChildItem -LiteralPath $imageDir -Directory) {
        $id = & $readId $layer.FullName 'cache-id'
        if ($id) { [void]$byImage.Add($id) }
    }
    foreach ($mount in Get-ChildItem -LiteralPath $mountDir -Directory) {
        foreach ($file in 'mount-id', 'init-id') {
            $id = & $readId $mount.FullName $file
            if ($id) { [void]$byContainer.Add($id) }
        }
    }
    $folders = @(Get-ChildItem -LiteralPath $filterDir -Directory -Force)
    if ($folders.Count -and -not ($byImage.Count + $byContainer.Count)) {
        throw "found $($folders.Count) folder(s) in $filterDir but no cache-id, mount-id or init-id under $layerDb, so the layout isn't what this report expects. Not calling every folder an orphan."
    }
    $recentSince = $Now.AddHours(-$RecentHours)
    $orphans = @(foreach ($folder in $folders) {
            if ($byImage.Contains($folder.Name) -or $byContainer.Contains($folder.Name)) { continue }
            [pscustomobject]@{
                Name          = $folder.Name
                Path          = $folder.FullName
                LastWriteTime = $folder.LastWriteTimeUtc
                Recent        = [DateTimeOffset]$folder.LastWriteTimeUtc -gt $recentSince
            }
        })
    [pscustomobject]@{
        Status                 = 'Reported'
        FolderCount            = $folders.Count
        ReferencedByImages     = @($folders | Where-Object { $byImage.Contains($_.Name) }).Count
        ReferencedByContainers = @($folders | Where-Object { $byContainer.Contains($_.Name) }).Count
        OrphanCount            = $orphans.Count
        RecentCount            = @($orphans | Where-Object Recent).Count
        RecentHours            = $RecentHours
        Orphans                = $orphans
        Note                   = 'Report only: nothing was deleted. Folder sizes are not summed on purpose, because Windows layers share files through hard links and a sum over-counts what removing them would free. Recent folders may belong to a pull or build in progress.'
    }
}

#endregion

function Get-FleetConfig {
    <#
    .SYNOPSIS
    Reads, merges and validates the fleet's configuration, and returns the effective settings.
    .DESCRIPTION
    Settings come from, lowest precedence first: the module's built-in defaults; the configuration file (-Path, else
    $env:RUNNER_FLEET_CONFIG); environment variables such as RUNNER_IMAGE or FLEET_SUBNET; then -Override. Every
    problem is reported at once, and any problem throws. A key that looks like a secret (Token, Password ...) is a
    problem: tokens are only ever fetched at run time. README.md in the module's folder documents the schema.
    .PARAMETER Path
    The configuration file, a PowerShell data file (.psd1).
    .PARAMETER Override
    Settings that win over everything else, by dotted name: @{ 'Runner.Count' = 2 }.
    .PARAMETER ComputerName
    The value of {ComputerName} in names and patterns. Defaults to this computer's name.
    .EXAMPLE
    Get-FleetConfig -Path ./fleet.psd1
    .EXAMPLE
    Get-FleetConfig -Path ./fleet.psd1 -Override @{ 'Runner.Count' = 1 } | Select-Object RunnerNames
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$Path, [hashtable]$Override = @{}, [string]$ComputerName)
    $resolved = Resolve-FleetConfig -Path $Path -Override $Override -ComputerName $ComputerName
    if ($resolved.Problem.Count) {
        throw "the fleet configuration$(if ($resolved.Config.ConfigPath) { " in $($resolved.Config.ConfigPath)" }) has $($resolved.Problem.Count) problem(s):`n- $($resolved.Problem -join "`n- ")"
    }
    $resolved.Config
}

function Test-FleetConfig {
    <#
    .SYNOPSIS
    Checks a fleet configuration and returns whether it is valid, with every problem found.
    .DESCRIPTION
    The same checks as Get-FleetConfig, without throwing: Valid is $true or $false, and Problems lists what to fix.
    .PARAMETER Path
    The configuration file, a PowerShell data file (.psd1).
    .PARAMETER Override
    Settings that win over everything else, by dotted name.
    .EXAMPLE
    Test-FleetConfig -Path ./fleet.psd1
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([string]$Path, [hashtable]$Override = @{})
    $resolved = Resolve-FleetConfig -Path $Path -Override $Override
    [pscustomobject]@{ Valid = -not $resolved.Problem.Count; Problems = @($resolved.Problem); Config = $resolved.Config }
}

function Install-Compose {
    <#
    .SYNOPSIS
    Downloads the pinned standalone docker compose binary, checks its SHA-256, and returns its path.
    .DESCRIPTION
    Windows hosts often have no Compose plugin. This fetches docker-compose-windows-x86_64.exe for the pinned
    version into -Destination\<version>\, verifies it against the pinned SHA-256, and reuses it on later runs. A file
    that fails the check is deleted.
    .PARAMETER Destination
    The folder to keep downloaded versions in. Defaults to Compose.Directory from -ConfigPath, else
    %LOCALAPPDATA%\RunnerFleet\docker-compose.
    .PARAMETER ConfigPath
    The fleet's configuration file.
    .EXAMPLE
    $compose = Install-Compose
    & $compose version
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$Destination, [string]$ConfigPath)
    if (-not $Destination) {
        $Destination = if ($ConfigPath -or $env:RUNNER_FLEET_CONFIG) { (Get-FleetConfig -Path $ConfigPath).ComposeDirectory }
        else { Join-Path $env:LOCALAPPDATA 'RunnerFleet\docker-compose' }
    }
    $dir = Join-Path $Destination $script:ComposeVersion
    $exe = Join-Path $dir 'docker-compose.exe'
    $pinned = { param([string]$File) (Test-Path $File) -and (Get-FileHash $File -Algorithm SHA256).Hash -eq $script:ComposeSha256 }
    if (-not (& $pinned $exe)) {
        New-Item -ItemType Directory -Force $dir | Out-Null
        $partial = "$exe.download"
        $url = "https://github.com/docker/compose/releases/download/$script:ComposeVersion/docker-compose-windows-x86_64.exe"
        curl.exe -fsSL --retry 3 -o $partial $url
        if ($LASTEXITCODE) { throw "downloading $url failed: $LASTEXITCODE" }
        if (-not (& $pinned $partial)) {
            Remove-Item -Force $partial
            throw "docker compose $script:ComposeVersion failed its SHA-256 check"
        }
        Move-Item -Force $partial $exe
    }
    $exe
}

function Test-FleetDiskSpace {
    <#
    .SYNOPSIS
    Measures the free space on the drive that holds Docker's data root, and says whether it meets the fleet's minimum.
    .DESCRIPTION
    Runs on the host. It asks docker info for DockerRootDir (C:\ProgramData\docker by default), and reads the free
    space of that drive, where images, build cache, containers and volumes all live.

    Returns one object: DockerRootDir, Drive, FreeGB, MinFreeGB, Enough and Message. Free space equal to the minimum
    is enough. A minimum of 0 turns the check off. It throws when docker isn't reachable or the minimum isn't a
    number, so a broken setup is never read as "enough". It only reads: it never prunes or deletes anything.
    .PARAMETER MinFreeGB
    The least free space in GB. Defaults to $env:FLEET_MIN_FREE_GB, else 20.
    .PARAMETER DockerRootDir
    Measure this folder's drive instead of asking docker info.
    .EXAMPLE
    Test-FleetDiskSpace -MinFreeGB 40
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$MinFreeGB = $env:FLEET_MIN_FREE_GB,
        [string]$DockerRootDir
    )
    $min = ConvertTo-MinFreeGB $MinFreeGB
    if (-not $DockerRootDir) {
        $DockerRootDir = (docker info --format '{{.DockerRootDir}}' 2>$null | Out-String).Trim()
        if ($LASTEXITCODE -or -not $DockerRootDir) {
            throw "docker info failed ($LASTEXITCODE), so the free space on Docker's data-root drive is unknown. Is the docker engine running?"
        }
    }
    $drive = (Split-Path -Qualifier $DockerRootDir).TrimEnd(':')
    $freeGB = [math]::Round((Get-PSDrive -Name $drive -PSProvider FileSystem).Free / 1GB, 2)
    $enough = $min -eq 0 -or $freeGB -ge $min
    $message = if ($min -eq 0) {
        "$freeGB GB free on ${drive}: (Docker data root $DockerRootDir); disk check off"
    }
    elseif ($enough) {
        "$freeGB GB free on ${drive}: (Docker data root $DockerRootDir), minimum $min GB"
    }
    else {
        "only $freeGB GB free on ${drive}: (Docker data root $DockerRootDir), below the minimum of $min GB"
    }
    [pscustomobject]@{
        DockerRootDir = $DockerRootDir
        Drive         = $drive
        FreeGB        = $freeGB
        MinFreeGB     = $min
        Enough        = $enough
        Message       = $message
    }
}

function Start-RunnerFleet {
    <#
    .SYNOPSIS
    Starts the runner fleet: the self-hosted runners, and the artifact cache if configured, under docker compose.
    .DESCRIPTION
    Reads the configuration (Get-FleetConfig), installs the pinned docker compose binary, refuses to start while
    hand-started containers with the same registration names are running (stop them with Stop-ActionRunner),
    refuses to start when Docker's data-root drive has less than the minimum free space (unless -SkipDiskCheck),
    creates the cache's host folders, gets a registration token at run time, and runs compose up --wait. The runners
    register with --replace, so they take over the names of the runners they replace, and get the minimum as
    FLEET_MIN_FREE_GB and FLEET_WARN_FREE_GB for their job-started hook. The token is set for the compose call only, and
    never stored.

    With Runner.PerContainer above 1, each container runs that many runners (RUNNER_COUNT, named <name>, <name>-2 ...).
    After compose up it waits for them all to register, and throws, naming the image, if fewer appear within
    -RegistrationTimeoutSeconds: an image too old for RUNNER_COUNT registers one runner per container (PLT-0003).
    Lowering PerContainer recreates the containers but leaves the extra runners registered in GitHub: remove them
    under Settings, Actions, Runners.
    .PARAMETER ConfigPath
    The fleet's configuration file. Defaults to $env:RUNNER_FLEET_CONFIG.
    .PARAMETER Repo
    Overrides the configuration's repository (owner/name), for repository runners.
    .PARAMETER Count
    Overrides Runner.Count: how many runners to start, runner1 up.
    .PARAMETER NamePrefix
    The value of {ComputerName} in Runner.NameFormat. Defaults to this computer's name.
    .PARAMETER RunnerImage
    Overrides Runner.Image.
    .PARAMETER CacheImage
    Overrides Cache.Image.
    .PARAMETER CacheRoot
    Overrides Cache.Root.
    .PARAMETER ComposeExe
    A docker compose binary. Defaults to Install-Compose's.
    .PARAMETER MinFreeGB
    Overrides Disk.MinFreeGB: the least free GB on Docker's data-root drive.
    .PARAMETER PerContainer
    Overrides Runner.PerContainer: how many runners each container runs, 1 to 16.
    .PARAMETER RegistrationTimeoutSeconds
    How long to wait, after compose up, for every runner of a PerContainer above 1 to register. 0 checks once.
    .PARAMETER SkipDiskCheck
    Start even when the drive is below the minimum. The runners' job hook still checks before each job.
    .PARAMETER RegistrationToken
    A registration token to use instead of asking gh for one. Never written anywhere.
    .EXAMPLE
    Start-RunnerFleet -ConfigPath ./fleet.psd1
    .EXAMPLE
    Start-RunnerFleet -ConfigPath ./fleet.psd1 -Count 2 -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidatePattern('^[\w.-]+/[\w.-]+$')][string]$Repo,
        [ValidateRange(1, 5)][int]$Count,
        [ValidateRange(1, 16)][int]$PerContainer,
        [ValidateRange(0, 3600)][int]$RegistrationTimeoutSeconds = 180,
        [string]$NamePrefix,
        [string]$RunnerImage,
        [string]$CacheImage,
        [string]$CacheRoot,
        [string]$ComposeExe,
        [string]$MinFreeGB,
        [switch]$SkipDiskCheck,
        [securestring]$RegistrationToken,
        [string]$ConfigPath
    )
    $override = @{
        'Runner.Image'   = $RunnerImage ? $RunnerImage : $null
        'Runner.Count'   = $Count ? $Count : $null
        'Runner.PerContainer' = $PerContainer ? $PerContainer : $null
        'Cache.Image'    = $CacheImage ? $CacheImage : $null
        'Cache.Root'     = $CacheRoot ? $CacheRoot : $null
        'Disk.MinFreeGB' = $MinFreeGB ? $MinFreeGB : $null
    }
    if ($Repo) {
        $override['GitHub.Scope'] = 'Repo'
        $override['GitHub.Owner'], $override['GitHub.Repository'] = $Repo -split '/', 2
    }
    $config = Get-FleetConfig -Path $ConfigPath -Override $override -ComputerName $NamePrefix
    if (-not $ComposeExe) { $ComposeExe = Install-Compose -Destination $config.ComposeDirectory }
    $composeArgs = Get-ComposeArgument $config
    $runners = 1..$config.RunnerCount | ForEach-Object { "runner$_" }
    $services = @(if ($config.CacheEnabled) { 'artifact-cache' }) + $runners

    # Two runners with one registration name would take each other's jobs and registration.
    $running = docker ps --format '{{.Names}}|{{.Label "com.docker.compose.project"}}' | ForEach-Object {
        $name, $project = $_ -split '\|', 2
        if (-not $project -and $config.RunnerNames -contains $name) { $name }
    }
    if ($running) { throw "old runner containers are still running: $($running -join ', '). Stop them first with Stop-ActionRunner." }

    Assert-ImagePresent -Image (@($config.RunnerImage) + @(if ($config.CacheEnabled) { $config.CacheImage }))
    $null = Assert-FleetDiskSpace -MinFreeGB "$($config.MinFreeGB)" -SkipDiskCheck:$SkipDiskCheck -Action 'Starting the fleet'

    $names = $config.RunnerNames[0..($config.RunnerCount - 1)]
    if (-not $PSCmdlet.ShouldProcess("$($services -join ', ') of $($config.Project) as $($names -join ', ') for $($config.Url)", 'compose up')) { return }

    if ($config.CacheEnabled) {
        New-Item -ItemType Directory -Force (Join-Path $config.CacheRoot 'cache'), (Join-Path $config.CacheRoot 'caddy-data') | Out-Null
    }
    Invoke-ComposeUp -ComposeExe $ComposeExe -ComposeArgument $composeArgs -Service $services `
        -Environment (Get-FleetComposeEnvironment $config) -Target $config.Target -Token $RegistrationToken
    if ($config.PerContainer -gt 1) {
        Assert-RunnerRegistration -Target $config.Target -Name $names -Image $config.RunnerImage -PerContainer $config.PerContainer `
            -TimeoutSeconds $RegistrationTimeoutSeconds
    }
}

function Start-RepoRunner {
    <#
    .SYNOPSIS
    Starts self-hosted runners for another repository, on the runner fleet's network and artifact cache.
    .DESCRIPTION
    A runner registered to a repository serves only that repository. This starts a separate compose project from
    compose.runners.yaml, one per repository, whose runners join the fleet's network (Start-RunnerFleet must have
    started it) and get the cache's address. The project is named after the repository, with the configured Prefix
    added if it doesn't already start with it. It gets a registration token at run time and runs compose up --wait.
    The runners register with --replace. Like Start-RunnerFleet, it refuses to start below the minimum free space on
    Docker's data-root drive, unless -SkipDiskCheck. With Runner.PerContainer above 1 it runs that many runners per
    container and waits for them to register, as Start-RunnerFleet does (PLT-0003).
    .PARAMETER Repo
    The repository, owner/name.
    .PARAMETER ConfigPath
    The fleet's configuration file. Defaults to $env:RUNNER_FLEET_CONFIG.
    .PARAMETER Count
    How many runners, 1 to 5. Defaults to RepoRunners.Count.
    .PARAMETER Project
    The compose project. Defaults to the repository's name, with the configured Prefix.
    .PARAMETER NamePrefix
    Registration names are this plus 1, 2 ... Defaults to RepoRunners.NamePrefixes[<repository>], else
    RepoRunners.NamePrefix.
    .PARAMETER RunnerImage
    Overrides Runner.Image.
    .PARAMETER Network
    Overrides Network.Name: the fleet's network.
    .PARAMETER CacheIp
    Overrides Cache.Ip: the artifact cache's fixed address.
    .PARAMETER ComposeExe
    A docker compose binary. Defaults to Install-Compose's.
    .PARAMETER MinFreeGB
    Overrides Disk.MinFreeGB.
    .PARAMETER PerContainer
    Overrides Runner.PerContainer: how many runners each container runs, 1 to 16.
    .PARAMETER RegistrationTimeoutSeconds
    How long to wait, after compose up, for every runner of a PerContainer above 1 to register. 0 checks once.
    .PARAMETER SkipDiskCheck
    Start even when the drive is below the minimum.
    .PARAMETER RegistrationToken
    A registration token for -Repo to use instead of asking gh for one. Never written anywhere.
    .EXAMPLE
    Start-RepoRunner -ConfigPath ./fleet.psd1 -Repo octo-org/octo-repo
    .EXAMPLE
    Start-RepoRunner -ConfigPath ./fleet.psd1 -Repo octo-org/octo-repo -Count 3 -WhatIf
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [Alias('Start-RepoRunners')]
    param(
        [Parameter(Mandatory)][ValidatePattern('^[\w.-]+/[\w.-]+$')][string]$Repo,
        [ValidateRange(1, 5)][int]$Count,
        [ValidateRange(1, 16)][int]$PerContainer,
        [ValidateRange(0, 3600)][int]$RegistrationTimeoutSeconds = 180,
        [string]$Project,
        [string]$NamePrefix,
        [string]$RunnerImage,
        [string]$Network,
        [string]$CacheIp,
        [string]$ComposeExe,
        [string]$MinFreeGB,
        [switch]$SkipDiskCheck,
        [securestring]$RegistrationToken,
        [string]$ConfigPath
    )
    $config = Get-FleetConfig -Path $ConfigPath -Override @{
        'Runner.Image'   = $RunnerImage ? $RunnerImage : $null
        'Runner.PerContainer' = $PerContainer ? $PerContainer : $null
        'Network.Name'   = $Network ? $Network : $null
        'Cache.Ip'       = $CacheIp ? $CacheIp : $null
        'Disk.MinFreeGB' = $MinFreeGB ? $MinFreeGB : $null
    }
    if ($config.Scope -eq 'Repo' -and $Repo -eq $config.Target) { throw "$Repo has the fleet itself: use Start-RunnerFleet" }
    $repoName = ($Repo -split '/')[1]
    if (-not $Project) {
        $lower = $repoName.ToLowerInvariant()
        $Project = $lower.StartsWith($config.Prefix) ? $lower : "$($config.Prefix)$lower"
    }
    if ($Project -eq $config.Project) { throw "$Project is the fleet's project; pick another -Project" }
    if ($Project -notmatch '^[a-z0-9][a-z0-9_-]*$' -or -not $Project.StartsWith($config.Prefix)) {
        throw "project $Project must be lower case letters, digits, '_' or '-', and start with the configured prefix $($config.Prefix)"
    }
    if (-not $NamePrefix) {
        $NamePrefix = if ($config.RepoRunnerNamePrefixes.ContainsKey($repoName)) { $config.RepoRunnerNamePrefixes[$repoName] }
        else { Expand-FleetToken $config.RepoRunnerNamePrefix @{ ComputerName = $config.ComputerName; Owner = ($Repo -split '/')[0]; Repository = $repoName } }
    }
    if (-not $Count) { $Count = $config.RepoRunnerCount }
    if (-not $ComposeExe) { $ComposeExe = Install-Compose -Destination $config.ComposeDirectory }
    $composeArgs = @('-f', (Join-Path $script:ComposeDir 'compose.runners.yaml'))
    $services = 1..$Count | ForEach-Object { "runner$_" }

    docker network inspect $config.NetworkName *> $null
    if ($LASTEXITCODE) { throw "network $($config.NetworkName) doesn't exist: start the fleet first with Start-RunnerFleet" }
    Assert-ImagePresent -Image $config.RunnerImage
    $min = Assert-FleetDiskSpace -MinFreeGB "$($config.MinFreeGB)" -SkipDiskCheck:$SkipDiskCheck -Action "Starting $Repo's runners"

    $names = $services | ForEach-Object { "$NamePrefix$($_ -replace '^runner')" }
    if (-not $PSCmdlet.ShouldProcess("$($names -join ', ') for $Repo (project $Project)", 'compose up')) { return }
    $environment = @{
        FLEET_PROJECT      = $Project
        FLEET_NETWORK      = $config.NetworkName
        CACHE_IP           = $config.CacheIp
        RUNNER_REPO        = $Repo
        RUNNER_NAME_PREFIX = $NamePrefix
        RUNNER_IMAGE       = $config.RunnerImage
        RUNNER_LABELS      = $config.RunnerLabels
        RUNNER_GROUP       = ''
        DOCKER_PIPE        = $config.DockerPipe
        FLEET_MIN_FREE_GB  = "$min"
        FLEET_WARN_FREE_GB = "$($config.WarnFreeGB)"
        RUNNER_COUNT       = $config.PerContainer -gt 1 ? "$($config.PerContainer)" : $null
    }
    Invoke-ComposeUp -ComposeExe $ComposeExe -ComposeArgument $composeArgs -Service $services -Environment $environment `
        -Target $Repo -Token $RegistrationToken
    if ($config.PerContainer -gt 1) {
        Assert-RunnerRegistration -Target $Repo -Name $names -Image $config.RunnerImage -PerContainer $config.PerContainer `
            -TimeoutSeconds $RegistrationTimeoutSeconds
    }
}

function Stop-ActionRunner {
    <#
    .SYNOPSIS
    Drains and stops the GitHub Actions runner containers running on this host.
    .DESCRIPTION
    Selects running containers whose image matches -ImagePattern, or whose name matches -NamePattern (both default to
    HandStarted in the configuration). Compose containers are skipped unless -IncludeFleet. -Container instead
    selects exactly the named containers. Either way, a compose container whose project doesn't start with the
    configured Prefix is never touched.

    For each one it reads the runner's registration name (RUNNER_NAME, or the container name) and its repository or
    organization (RUNNER_URL, or -Repo), and stops the container with docker stop once GitHub reports that runner
    idle, so no job is cut off. A container that runs several runners (RUNNER_COUNT above 1, named <name>, <name>-2 ...)
    counts as busy while any one of them is, since stopping it ends every runner's job. Runners GitHub doesn't know count as idle. Runners still busy after -DrainMinutes are
    left running, and it throws, unless -Force, which stops them anyway.

    Containers are only stopped, not removed, so a rollback can inspect them. -Remove deletes them as well.
    Run it on the host, never from a workflow job: a job would stop its own runner.
    .PARAMETER ConfigPath
    The fleet's configuration file. Defaults to $env:RUNNER_FLEET_CONFIG.
    .PARAMETER Repo
    The repository (owner/name) or organization of runners whose RUNNER_URL doesn't say. Defaults to the configuration's.
    .PARAMETER NamePattern
    Container names to select. Defaults to HandStarted.NamePattern.
    .PARAMETER ImagePattern
    Images to select. Defaults to HandStarted.ImagePattern.
    .PARAMETER Container
    Exactly these containers, instead of selecting by -NamePattern and -ImagePattern.
    .PARAMETER DrainMinutes
    How long to wait for busy runners.
    .PARAMETER PollSeconds
    How often to ask GitHub.
    .PARAMETER StopTimeoutSeconds
    docker stop's timeout.
    .PARAMETER IncludeFleet
    Also select compose containers (only those with the configured prefix).
    .PARAMETER Force
    Stop runners still busy after -DrainMinutes.
    .PARAMETER Remove
    Remove the containers after stopping them.
    .EXAMPLE
    Stop-ActionRunner -ConfigPath ./fleet.psd1 -WhatIf
    .EXAMPLE
    Stop-ActionRunner -ConfigPath ./fleet.psd1 -Container runner-fleet-runner5-1
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [Alias('Stop-ActionRunners')]
    param(
        [string]$Repo,
        [string]$NamePattern,
        [string]$ImagePattern,
        [string[]]$Container,
        [ValidateRange(0, 720)][int]$DrainMinutes = 60,
        [ValidateRange(1, 300)][int]$PollSeconds = 15,
        [ValidateRange(1, 600)][int]$StopTimeoutSeconds = 60,
        [switch]$IncludeFleet,
        [switch]$Force,
        [switch]$Remove,
        [string]$ConfigPath
    )
    $config = Get-FleetConfig -Path $ConfigPath
    if (-not $Repo) { $Repo = $config.Target }
    if (-not $PSBoundParameters.ContainsKey('NamePattern')) { $NamePattern = $config.HandStartedNamePattern }
    if (-not $PSBoundParameters.ContainsKey('ImagePattern')) { $ImagePattern = $config.HandStartedImagePattern }

    # A script block, not a nested function, so ShouldProcess is this function's own (-WhatIf, -Confirm).
    $stopOne = {
        param($Target, [string]$Note, [int]$Timeout, [bool]$AlsoRemove)
        $result = 'WhatIf'
        if ($PSCmdlet.ShouldProcess("$($Target.Container) (runner $($Target.RunnerName))", 'docker stop')) {
            docker stop -t $Timeout $Target.Container | Out-Host
            if ($LASTEXITCODE) { throw "docker stop $($Target.Container) failed: $LASTEXITCODE" }
            $result = 'Stopped'
            if ($AlsoRemove) {
                docker container rm $Target.Container | Out-Host
                if ($LASTEXITCODE) { throw "removing $($Target.Container) failed: $LASTEXITCODE" }
                $result = 'Removed'
            }
        }
        [pscustomobject]@{ Container = $Target.Container; RunnerName = $Target.RunnerName; Result = "$result$Note" }
    }

    $selected = Get-RunnerContainer -NamePattern $NamePattern -ImagePattern $ImagePattern -IncludeFleet $IncludeFleet.IsPresent `
        -Container $Container -DefaultTarget $Repo -Prefix $config.Prefix
    $pending = [Collections.Generic.List[object]]@($selected)
    if (-not $pending.Count) {
        'No runner containers are running.' | Out-Host
        return
    }
    $notRunning = $Container | Where-Object { $pending.Container -notcontains $_ }
    if ($notRunning) { "Not stopped, as not running or not the module's: $($notRunning -join ', ')" | Out-Host }
    "Runner containers to stop: $($pending.Container -join ', ')" | Out-Host

    $deadline = (Get-Date).AddMinutes($DrainMinutes)
    $results = [Collections.Generic.List[object]]::new()
    while ($pending.Count) {
        $busy = Get-RunnerBusyMap -Repo @($pending.Repo | Sort-Object -Unique)
        foreach ($target in @($pending)) {
            # A container with several runners is busy while any of them is: stopping it ends every runner's job.
            if (Test-RunnerContainerBusy -Runner $target -Busy $busy) { continue }
            $results.Add((& $stopOne $target '' $StopTimeoutSeconds $Remove.IsPresent))
            [void]$pending.Remove($target)
        }
        if (-not $pending.Count) { break }
        if ((Get-Date) -ge $deadline) {
            if (-not $Force) {
                $results | Format-Table -AutoSize | Out-Host
                throw "still busy after $DrainMinutes minutes, left running: $($pending.RunnerName -join ', '). Rerun later, or with -Force."
            }
            foreach ($target in @($pending)) { $results.Add((& $stopOne $target ' (forced while busy)' $StopTimeoutSeconds $Remove.IsPresent)) }
            break
        }
        "Waiting for busy runners to finish their jobs: $($pending.RunnerName -join ', ')" | Out-Host
        Start-Sleep -Seconds $PollSeconds
    }
    $results
}

function Set-RunnerCount {
    <#
    .SYNOPSIS
    Scales the compose runner projects up or down, for example to one runner each while the host is needed.
    .DESCRIPTION
    For each project with the configured Prefix (the fleet, and the per-repository projects Start-RepoRunner
    starts), keeps runner1 to runner<Count> running and stops the rest:

    - Runners above -Count are stopped with Stop-ActionRunner -Container, which waits until GitHub reports each one
      idle, so no job is cut off (-DrainMinutes, -Force). With Runner.PerContainer above 1, a container is idle only
      when every runner in it is.
    - Stopped runners at or below -Count are started again with docker start. They are still registered with
      GitHub, so no token is needed. Starting is refused when Docker's data-root drive has less than the minimum
      free space, unless -SkipDiskCheck. Stopping never checks.

    A runner the project never created can't be started here, because registering it needs a token: it names the
    start function to run instead. The artifact cache, and every project without the prefix, is never touched.
    .PARAMETER Count
    How many runners each project keeps running.
    .PARAMETER ConfigPath
    The fleet's configuration file. Defaults to $env:RUNNER_FLEET_CONFIG.
    .PARAMETER Project
    Compose projects to scale. Defaults to every project on this host with the prefix and runner services.
    .PARAMETER DrainMinutes
    How long to wait for busy runners before stopping them.
    .PARAMETER Force
    Stop runners still busy after -DrainMinutes.
    .PARAMETER MinFreeGB
    Overrides Disk.MinFreeGB for starting runners.
    .PARAMETER SkipDiskCheck
    Start runners even when the drive is below the minimum.
    .EXAMPLE
    Set-RunnerCount -ConfigPath ./fleet.psd1 -Count 1 -WhatIf
    .EXAMPLE
    Set-RunnerCount -ConfigPath ./fleet.psd1 -Count 2 -Project runner-fleet
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)][ValidateRange(0, 5)][int]$Count,
        [string[]]$Project,
        [ValidateRange(0, 720)][int]$DrainMinutes = 60,
        [switch]$Force,
        [string]$MinFreeGB,
        [switch]$SkipDiskCheck,
        [string]$ConfigPath
    )
    $config = Get-FleetConfig -Path $ConfigPath -Override @{ 'Disk.MinFreeGB' = $MinFreeGB ? $MinFreeGB : $null }
    $outside = @($Project | Where-Object { $_ -and -not $_.StartsWith($config.Prefix) })
    if ($outside) { throw "$($outside -join ', ') don't start with the configured prefix $($config.Prefix), so they aren't this fleet's" }

    # Every compose runner container with the prefix, running or stopped: project, service (runner<N>), name and state.
    $lines = docker ps -a --filter 'label=com.docker.compose.service' `
        --format '{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.service"}}|{{.Names}}|{{.State}}'
    if ($LASTEXITCODE) { throw "docker ps failed: $LASTEXITCODE" }
    $runners = @(foreach ($line in $lines) {
            $proj, $service, $name, $state = $line -split '\|', 4
            if ($service -match '^runner(\d+)$' -and $proj.StartsWith($config.Prefix)) {
                [pscustomobject]@{ Project = $proj; Number = [int]$Matches[1]; Container = $name; State = $state }
            }
        })
    # Not ForEach-Object Project: under -WhatIf it asks ShouldProcess for the property, and returns nothing.
    if (-not $Project) { $Project = @($runners | Select-Object -ExpandProperty Project | Sort-Object -Unique) }
    if (-not $Project) { throw "no compose runner containers with the prefix $($config.Prefix) on this host: start them with Start-RunnerFleet" }

    $toStop = [Collections.Generic.List[string]]::new()
    $toStart = [Collections.Generic.List[string]]::new()
    foreach ($proj in $Project) {
        $mine = @($runners | Where-Object Project -EQ $proj | Sort-Object Number)
        if (-not $mine) { Write-Warning "project $proj has no runner containers"; continue }
        foreach ($runner in $mine) {
            if ($runner.Number -gt $Count -and $runner.State -eq 'running') { $toStop.Add($runner.Container) }
            if ($runner.Number -le $Count -and $runner.State -ne 'running') { $toStart.Add($runner.Container) }
        }
        $missing = 1..$Count | Where-Object { $mine.Number -notcontains $_ }
        if ($Count -and $missing) {
            $start = if ($proj -eq $config.Project) { 'Start-RunnerFleet -Count' } else { 'Start-RepoRunner -Count' }
            Write-Warning "$proj has no runner$($missing -join ', runner'); create them with $start $Count"
        }
    }

    if ($toStart.Count) {
        $null = Assert-FleetDiskSpace -MinFreeGB "$($config.MinFreeGB)" -SkipDiskCheck:$SkipDiskCheck -Action "Starting $($toStart -join ', ')"
        if ($PSCmdlet.ShouldProcess($toStart -join ', ', 'docker start')) {
            docker start @toStart | Out-Host
            if ($LASTEXITCODE) { throw "docker start failed: $LASTEXITCODE" }
        }
    }
    if ($toStop.Count) {
        # Stop-ActionRunner does its own -WhatIf and -Confirm for each container.
        Stop-ActionRunner -ConfigPath $config.ConfigPath -Container $toStop -DrainMinutes $DrainMinutes -Force:$Force -WhatIf:$WhatIfPreference
    }
    if (-not ($toStart.Count -or $toStop.Count)) { "Already $Count runner(s) running in: $($Project -join ', ')" | Out-Host }
}

function Invoke-FleetMaintenance {
    <#
    .SYNOPSIS
    Frees disk space on an idle host by removing dangling images, and optionally stale CI images, one at a time.
    .DESCRIPTION
    Run it on the host, as an administrator for -IncludeOrphanReport, between jobs. In order, it:

    1. loads the fleet's configuration and reports free space on Docker's data-root drive;
    2. checks that no runner is busy (every runner container with the configured prefix or matching HandStarted, asked
       of GitHub as Stop-ActionRunner does). If any is, it reports which and stops with Status Busy, unless -Wait gives
       a time to poll for them to go idle. It never stops or recreates runners or the artifact cache, and if GitHub
       can't be asked it throws instead of assuming idle;
    3. removes each dangling image (<none>:<none>) with docker rmi <id>. It never prunes: the daemon is
       shared. docker rmi is never forced, so an image it refuses (in use) is kept and counted;
    4. with -StaleCiOlderThan, also removes tagged images that match -StaleCiPattern and were created longer ago than
       that, with docker rmi <repository:tag>, which only untags when the image has other tags;
    5. reports free space before and after, what was removed, what was kept and why, and docker system df;
    6. with -IncludeOrphanReport, lists layer folders no image or container references (see below).

    Never removed: an image any container, running or stopped, was created from; the fleet's runner image
    (Runner.Image), cache image (Cache.Image) or anything matching HandStarted.ImagePattern; an image whose creation
    time can't be read, when selecting by age. Free space can lag after docker rmi, as Windows frees layers
    asynchronously, so the "after" figure may undercount.

    A job could start between the check and the removals, so the runners are checked again just before the first
    removal. Run it when you expect the host to be quiet.

    -WhatIf lists what would be removed and changes nothing. The orphan report and docker system df only read, so they
    run under -WhatIf too.

    -IncludeOrphanReport needs an elevated session to read the Docker data root. Without one, it says so and skips the
    report. It lists folders under <data-root>\windowsfilter that no image\windowsfilter\layerdb\sha256\*\cache-id
    and no layerdb\mounts\*\mount-id or init-id names. Folders written in the last 3 hours are marked Recent, as a
    pull or build may be writing them. It reports folder counts and never deletes anything. It doesn't sum sizes:
    Windows layers share files through hard links, so a sum of folder sizes over-counts what removing them would free.

    Returns one object: Status (Completed, Busy), DockerRootDir, FreeGBBefore, FreeGBAfter, BusyRunners, Removed,
    WouldRemove, Kept (each with Category and Reason), RemovedCount, WouldRemoveCount, KeptCount, RefusedCount,
    SystemDf and OrphanReport. A busy host is a Status, not an error, so a script decides what to do.
    .PARAMETER ConfigPath
    The fleet's configuration file. Defaults to $env:RUNNER_FLEET_CONFIG.
    .PARAMETER Wait
    How long to poll for busy runners to go idle before giving up. Defaults to not waiting.
    .PARAMETER PollSeconds
    How often to ask GitHub while waiting.
    .PARAMETER StaleCiOlderThan
    Also remove images matching -StaleCiPattern that were created more than this long ago. Off by default.
    .PARAMETER StaleCiPattern
    -like patterns for repository:tag of CI images. Each needs a character that isn't a wildcard. Defaults to *:ci-*.
    .PARAMETER IncludeOrphanReport
    Also list layer folders nothing references. Needs elevation. Report only.
    .EXAMPLE
    Invoke-FleetMaintenance -ConfigPath C:\fleet\fleet.psd1 -WhatIf
    .EXAMPLE
    Invoke-FleetMaintenance -ConfigPath C:\fleet\fleet.psd1 -Wait 02:00:00 -StaleCiOlderThan 7.00:00:00 -IncludeOrphanReport
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [string]$ConfigPath,
        [ValidateScript({ if ($_ -lt [timespan]::Zero) { throw '-Wait must not be negative' } $true })][timespan]$Wait = [timespan]::Zero,
        [ValidateRange(1, 300)][int]$PollSeconds = 15,
        [ValidateScript({ if ($_ -le [timespan]::Zero) { throw '-StaleCiOlderThan must be longer than zero' } $true })][timespan]$StaleCiOlderThan,
        [ValidateNotNullOrEmpty()]
        [ValidateScript({ if ($_ -notmatch '[^*?\[\]\s]') { throw "the pattern '$_' is only wildcards, so it would match every image" } $true })]
        [string[]]$StaleCiPattern = @('*:ci-*'),
        [switch]$IncludeOrphanReport
    )
    # A caller's $PSNativeCommandUseErrorActionPreference must not turn a refused docker rmi into a terminating error.
    $PSNativeCommandUseErrorActionPreference = $false
    $config = Get-FleetConfig -Path $ConfigPath
    $selectStale = $PSBoundParameters.ContainsKey('StaleCiOlderThan')

    $before = Test-FleetDiskSpace -MinFreeGB '0'
    "Free disk before: $($before.FreeGB) GB on $($before.Drive): (Docker data root $($before.DockerRootDir))" | Out-Host

    $result = [ordered]@{
        Status           = 'Completed'
        DockerRootDir    = $before.DockerRootDir
        FreeGBBefore     = $before.FreeGB
        FreeGBAfter      = $before.FreeGB
        BusyRunners      = @()
        Removed          = @()
        WouldRemove      = @()
        Kept             = @()
        RemovedCount     = 0
        WouldRemoveCount = 0
        KeptCount        = 0
        RefusedCount     = 0
        SystemDf         = @()
        OrphanReport     = $null
    }

    $deadline = (Get-Date) + $Wait
    $busy = @(Get-BusyFleetRunner -Config $config)
    while ($busy.Count -and (Get-Date) -lt $deadline) {
        "Waiting for busy runners: $($busy.RunnerName -join ', ')" | Out-Host
        Start-Sleep -Seconds $PollSeconds
        $busy = @(Get-BusyFleetRunner -Config $config)
    }
    if ($busy.Count) {
        $result.Status = 'Busy'
        $result.BusyRunners = $busy
        Write-Warning "Not cleaning up: runner(s) busy$(if ($Wait -gt [timespan]::Zero) { " after waiting $Wait" }): $($busy.RunnerName -join ', ')"
        return [pscustomobject]$result
    }

    $images = @(Get-FleetImage)
    $usedIds = [Collections.Generic.HashSet[string]]::new([string[]]@(Get-ContainerImageId))
    $protectedIds = [Collections.Generic.HashSet[string]]::new([string[]]@(Get-FleetProtectedImageId -Config $config -Image $images))
    $now = [DateTimeOffset](Get-Date)

    $candidates = @(foreach ($image in $images) {
            if ($image.Dangling) { [pscustomobject]@{ Image = $image; Kind = 'Dangling' }; continue }
            if ($selectStale -and $image.Reference) {
                foreach ($pattern in $StaleCiPattern) {
                    if ($image.Reference -like $pattern) { [pscustomobject]@{ Image = $image; Kind = 'StaleCi' }; break }
                }
            }
        })
    $kept = [Collections.Generic.List[object]]::new()
    $toRemove = [Collections.Generic.List[object]]::new()
    $label = { param($Image) if ($Image.Reference) { "$($Image.Reference) ($($Image.Id.Substring(0, [math]::Min(19, $Image.Id.Length))))" } else { "dangling $($Image.Id.Substring(0, [math]::Min(19, $Image.Id.Length)))" } }
    foreach ($candidate in $candidates) {
        $image = $candidate.Image
        $keep = $null
        if ($protectedIds.Contains($image.Id)) { $keep = @('Protected', "the fleet's own runner or cache image") }
        elseif ($usedIds.Contains($image.Id)) { $keep = @('InUse', 'a container was created from it') }
        elseif ($candidate.Kind -eq 'StaleCi') {
            if (-not $image.Created) { $keep = @('AgeUnknown', "its creation time couldn't be read") }
            else {
                $age = $now - $image.Created
                if ($age -le $StaleCiOlderThan) { $keep = @('TooNew', "created $([math]::Round($age.TotalHours, 1)) h ago, not older than $StaleCiOlderThan") }
            }
        }
        if ($keep) {
            $kept.Add([pscustomobject]@{ Image = (& $label $image); Id = $image.Id; Kind = $candidate.Kind; Category = $keep[0]; Reason = $keep[1] })
        }
        else { $toRemove.Add($candidate) }
    }

    $removed = [Collections.Generic.List[object]]::new()
    $wouldRemove = [Collections.Generic.List[object]]::new()
    if ($toRemove.Count) {
        # Runners were idle when checked; a job may have started since. Check again, just before deleting.
        $busy = @(Get-BusyFleetRunner -Config $config)
        if ($busy.Count) {
            $result.Status = 'Busy'
            $result.BusyRunners = $busy
            Write-Warning "Not cleaning up: runner(s) became busy: $($busy.RunnerName -join ', ')"
            return [pscustomobject]$result
        }
    }
    foreach ($candidate in $toRemove) {
        $image = $candidate.Image
        $name = & $label $image
        $target = $candidate.Kind -eq 'Dangling' ? $image.Id : $image.Reference
        if (-not $PSCmdlet.ShouldProcess($name, 'docker rmi')) {
            $wouldRemove.Add([pscustomobject]@{ Image = $name; Id = $image.Id; Kind = $candidate.Kind })
            continue
        }
        $output = @(docker rmi $target 2>&1 | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
        if ($LASTEXITCODE) {
            $reason = "docker rmi refused: $($output | Select-Object -First 1)"
            $kept.Add([pscustomobject]@{ Image = $name; Id = $image.Id; Kind = $candidate.Kind; Category = 'Refused'; Reason = $reason })
        }
        else { $removed.Add([pscustomobject]@{ Image = $name; Id = $image.Id; Kind = $candidate.Kind }) }
    }

    $df = @(docker system df 2>&1 | ForEach-Object { "$_" })
    if ($LASTEXITCODE) { Write-Warning "docker system df failed: $LASTEXITCODE"; $df = @() }
    $after = Test-FleetDiskSpace -MinFreeGB '0' -DockerRootDir $before.DockerRootDir

    $result.FreeGBAfter = $after.FreeGB
    $result.Removed = $removed.ToArray()
    $result.WouldRemove = $wouldRemove.ToArray()
    $result.Kept = $kept.ToArray()
    $result.RemovedCount = $removed.Count
    $result.WouldRemoveCount = $wouldRemove.Count
    $result.KeptCount = $kept.Count
    $result.RefusedCount = @($kept | Where-Object Category -EQ 'Refused').Count
    $result.SystemDf = $df

    $lines = @(
        "Free disk after: $($after.FreeGB) GB (before: $($before.FreeGB) GB; Windows may free layers a little later)"
        "Images removed: $($removed.Count)$(if ($wouldRemove.Count) { "; would remove (-WhatIf): $($wouldRemove.Count)" })"
        "Images kept: $($kept.Count) ($($result.RefusedCount) refused by docker rmi)"
    )
    $lines | Out-Host
    foreach ($item in $kept) { "  kept $($item.Image): $($item.Reason)" | Out-Host }
    foreach ($item in $wouldRemove) { "  would remove $($item.Image)" | Out-Host }
    if ($df) { 'docker system df:' | Out-Host; $df | ForEach-Object { "  $_" } | Out-Host }

    if ($IncludeOrphanReport) {
        if (-not (Test-FleetElevated)) {
            Write-Warning 'Orphan report skipped: it reads the Docker data root, which needs an elevated session. Rerun as an administrator.'
            $result.OrphanReport = [pscustomobject]@{ Status = 'SkippedNotElevated' }
        }
        else {
            try {
                $report = Get-FleetOrphanLayer -DockerRootDir $before.DockerRootDir -Now $now
                $result.OrphanReport = $report
                "Layer folders under $($before.DockerRootDir)\windowsfilter: $($report.FolderCount); referenced by images: $($report.ReferencedByImages); by containers: $($report.ReferencedByContainers); orphans: $($report.OrphanCount) ($($report.RecentCount) written in the last $($report.RecentHours) h, marked Recent)" | Out-Host
                $report.Note | Out-Host
            }
            catch {
                Write-Warning "Orphan report failed: $($_.Exception.Message)"
                $result.OrphanReport = [pscustomobject]@{ Status = 'Failed'; Error = $_.Exception.Message }
            }
        }
    }
    [pscustomobject]$result
}

# A string as a PowerShell single-quoted literal.
function ConvertTo-FleetQuoted([string]$Text) { "'" + $Text.Replace("'", "''") + "'" }

function Get-FleetMaintenanceTaskCommand {
    <#
    .SYNOPSIS
    The PowerShell the maintenance task runs: Invoke-FleetMaintenance under a transcript, with an exit code from the result.
    .DESCRIPTION
    Exit codes: 0 Completed, 1 Busy (still busy after -Wait), 2 an error. Uses only single quotes, so it fits inside the
    double-quoted -Command argument of the task's action.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$ManifestPath,
        [Parameter(Mandatory)][string]$ConfigPath,
        [Parameter(Mandatory)][string]$LogDirectory,
        [Parameter(Mandatory)][timespan]$Wait,
        [timespan]$StaleCiOlderThan,
        [switch]$IncludeOrphanReport
    )
    $invoke = "Invoke-FleetMaintenance -ConfigPath $(ConvertTo-FleetQuoted $ConfigPath) -Wait $(ConvertTo-FleetQuoted $Wait.ToString('c'))"
    if ($PSBoundParameters.ContainsKey('StaleCiOlderThan')) { $invoke += " -StaleCiOlderThan $(ConvertTo-FleetQuoted $StaleCiOlderThan.ToString('c'))" }
    if ($IncludeOrphanReport) { $invoke += ' -IncludeOrphanReport' }
    $logs = ConvertTo-FleetQuoted $LogDirectory
    # try, catch and finally are one statement, so they're joined by a space, not a semicolon.
    $try = @(
        "try { Import-Module $(ConvertTo-FleetQuoted $ManifestPath) -ErrorAction Stop; `$r = $invoke -ErrorAction Stop; `$r | Format-List Status, FreeGBBefore, FreeGBAfter, RemovedCount, KeptCount, RefusedCount, BusyRunners | Out-Host; `$code = if (`$r.Status -eq 'Completed') { 0 } else { 1 } }"
        "catch { Write-Warning (`$_ | Out-String) }"
        'finally { Stop-Transcript | Out-Null }'
    ) -join ' '
    @(
        "`$code = 2"
        "New-Item -ItemType Directory -Force -Path $logs | Out-Null"
        "Start-Transcript -LiteralPath (Join-Path $logs ('maintenance-' + (Get-Date -Format 'yyyyMMdd-HHmmss') + '.log')) | Out-Null"
        $try
        "exit `$code"
    ) -join '; '
}

function Get-FleetPwshPath {
    <#
    .SYNOPSIS
    The pwsh.exe a scheduled task should run: this session's, or for a Microsoft Store install, its stable alias.
    .DESCRIPTION
    A Store install runs from C:\Program Files\WindowsApps\Microsoft.PowerShell_<version>_..., a folder that goes
    away when the Store updates PowerShell. Its app execution alias in <LocalAppData>\Microsoft\WindowsApps doesn't.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$Path = (Get-Process -Id $PID).Path,
        [string]$LocalAppData = $env:LOCALAPPDATA
    )
    if ($Path -match '\\WindowsApps\\Microsoft\.PowerShell(Preview)?_[^\\]+\\(pwsh(-preview)?\.exe)$') {
        $alias = Join-Path $LocalAppData "Microsoft\WindowsApps\$($Matches[2])"
        if (Test-Path -LiteralPath $alias) { return $alias }
        Write-Warning "pwsh runs from the Microsoft Store folder $Path, which changes on every update, and its alias $alias is missing. Register the task again after PowerShell updates, or install PowerShell from its MSI."
    }
    $Path
}

function Test-FleetDockerReachable {
    <#
    .SYNOPSIS
    Whether this process can reach the Docker engine (its server answers docker version).
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param()
    $PSNativeCommandUseErrorActionPreference = $false
    $os = docker version --format '{{.Server.Os}}' 2>$null
    -not $LASTEXITCODE -and [bool]"$os".Trim()
}

function Register-FleetMaintenanceTask {
    <#
    .SYNOPSIS
    Registers a weekly scheduled task on this host that runs Invoke-FleetMaintenance, as the current user.
    .DESCRIPTION
    Run it once on the host. The task runs Invoke-FleetMaintenance with the same safety rules as running it by hand
    (OP-0004): it waits up to -Wait for the runners to go idle, removes dangling images (and, with -StaleCiOlderThan,
    stale CI images) one by one with docker rmi, and never prunes. OP-0005 records why the module now registers the
    task.

    The task:
    - runs as the current user, only while that user is logged on (logon type Interactive). Invoke-FleetMaintenance
      asks GitHub through gh, and gh keeps its login in the user's credential store, which a task that runs while the
      user is logged off can't read;
    - runs without elevation, unless -IncludeOrphanReport, which needs it. Without elevation the user must be able to
      reach the Docker pipe, for example as a member of the group named by "group" in the engine's daemon.json. When
      this session isn't elevated and can't reach Docker, registering fails; when it is elevated, it warns, because
      elevation hides the problem;
    - runs pwsh from this session (the same executable; for a Microsoft Store install, its alias in
      <LocalAppData>\Microsoft\WindowsApps, which survives updates) with -NoProfile, imports this copy of the module by
      its manifest's full path, and writes a transcript per run to -LogDirectory;
    - exits 0 when maintenance completed, 1 when runners were still busy after -Wait, and 2 on an error, so the last
      run result in Task Scheduler shows which;
    - starts as soon as possible after a missed run, ignores a new run while one is running, and is stopped after
      -Wait plus two hours.

    It refuses to replace an existing task with the same name and path unless -Force. Remove it with
    Unregister-ScheduledTask -TaskName <name> -TaskPath <path>. -WhatIf shows the task's command and changes nothing.

    Returns the task's name, path, user, run level, schedule, the command it runs, and the log directory.
    .PARAMETER ConfigPath
    The fleet's configuration file. It is checked now, and the task uses its full path. Defaults to
    $env:RUNNER_FLEET_CONFIG.
    .PARAMETER TaskName
    The scheduled task's name. Defaults to 'RunnerFleet maintenance'.
    .PARAMETER TaskPath
    The Task Scheduler folder. Defaults to \RunnerFleet\.
    .PARAMETER DaysOfWeek
    The days the task runs. Defaults to Sunday.
    .PARAMETER At
    The time of day the task runs. Defaults to 03:00.
    .PARAMETER Wait
    How long each run waits for busy runners to go idle (Invoke-FleetMaintenance -Wait). Defaults to two hours.
    .PARAMETER StaleCiOlderThan
    Also remove stale CI images older than this (Invoke-FleetMaintenance -StaleCiOlderThan). Off by default.
    .PARAMETER IncludeOrphanReport
    Also report orphaned layer folders. Makes the task run elevated, so it must be registered from an elevated session.
    .PARAMETER LogDirectory
    Where each run's transcript is written. Defaults to RunnerFleet\maintenance under the user's local application
    data folder.
    .PARAMETER Force
    Replace an existing task with the same name and path.
    .EXAMPLE
    Register-FleetMaintenanceTask -ConfigPath C:\fleet\fleet.psd1 -WhatIf
    .EXAMPLE
    Register-FleetMaintenanceTask -ConfigPath C:\fleet\fleet.psd1 -DaysOfWeek Sunday, Wednesday -At 02:30 -StaleCiOlderThan 7.00:00:00
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([pscustomobject])]
    param(
        [string]$ConfigPath,
        [ValidateNotNullOrEmpty()][string]$TaskName = 'RunnerFleet maintenance',
        [ValidatePattern('^\\(.+\\)?$')][string]$TaskPath = '\RunnerFleet\',
        [ValidateNotNullOrEmpty()][DayOfWeek[]]$DaysOfWeek = @([DayOfWeek]::Sunday),
        [datetime]$At = [datetime]::Today.AddHours(3),
        [ValidateScript({ if ($_ -lt [timespan]::Zero) { throw '-Wait must not be negative' } $true })][timespan]$Wait = [timespan]::FromHours(2),
        [ValidateScript({ if ($_ -le [timespan]::Zero) { throw '-StaleCiOlderThan must be longer than zero' } $true })][timespan]$StaleCiOlderThan,
        [switch]$IncludeOrphanReport,
        [string]$LogDirectory,
        [switch]$Force
    )
    if (-not $IsWindows) { throw 'Register-FleetMaintenanceTask needs Windows: it registers a Task Scheduler task.' }
    if (-not $ConfigPath) { $ConfigPath = $env:RUNNER_FLEET_CONFIG }
    if (-not $ConfigPath) { throw 'Name the fleet configuration with -ConfigPath or $env:RUNNER_FLEET_CONFIG: the task needs a file to read.' }
    $ConfigPath = (Resolve-Path -LiteralPath $ConfigPath -ErrorAction Stop).Path
    $null = Get-FleetConfig -Path $ConfigPath
    if (-not $LogDirectory) { $LogDirectory = Join-Path $env:LOCALAPPDATA 'RunnerFleet\maintenance' }
    $LogDirectory = [IO.Path]::GetFullPath($LogDirectory)
    $manifest = Join-Path $MyInvocation.MyCommand.Module.ModuleBase 'RunnerFleet.psd1'

    $elevated = Test-FleetElevated
    $runLevel = $IncludeOrphanReport ? 'Highest' : 'Limited'
    if ($IncludeOrphanReport -and -not $elevated) {
        throw '-IncludeOrphanReport makes the task run elevated, and only an elevated session can register that. Rerun as an administrator, or leave out -IncludeOrphanReport.'
    }
    if ($runLevel -eq 'Limited') {
        if (-not $elevated -and -not (Test-FleetDockerReachable)) {
            throw "This session can't reach the Docker engine without elevation, so neither could the task. Give this user access to the Docker pipe (for example the group named by 'group' in the engine's daemon.json), then register again."
        }
        if ($elevated) {
            Write-Warning "The task runs without elevation. This session is elevated, so it can't tell whether $([Environment]::UserName) can reach the Docker pipe without it. Check from a non-elevated session with: docker version"
        }
    }

    $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
    $existing = Get-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -ErrorAction SilentlyContinue
    if ($existing -and -not $Force) { throw "A task named '$TaskName' already exists in $TaskPath. Pass -Force to replace it." }

    $commandArgs = @{ ManifestPath = $manifest; ConfigPath = $ConfigPath; LogDirectory = $LogDirectory; Wait = $Wait; IncludeOrphanReport = $IncludeOrphanReport }
    if ($PSBoundParameters.ContainsKey('StaleCiOlderThan')) { $commandArgs.StaleCiOlderThan = $StaleCiOlderThan }
    $command = Get-FleetMaintenanceTaskCommand @commandArgs
    $pwsh = Get-FleetPwshPath
    $argument = "-NoProfile -NonInteractive -Command `"$command`""
    $schedule = "Weekly on $($DaysOfWeek -join ', ') at $($At.ToString('HH:mm'))"
    $result = [pscustomobject]@{
        TaskName     = $TaskName
        TaskPath     = $TaskPath
        User         = $user
        RunLevel     = $runLevel
        Schedule     = $schedule
        Execute      = $pwsh
        Argument     = $argument
        LogDirectory = $LogDirectory
        Registered   = $false
    }
    if (-not $PSCmdlet.ShouldProcess("$TaskPath$TaskName", "register a scheduled task as $user, $schedule, running: $command")) {
        return $result
    }

    $action = New-ScheduledTaskAction -Execute $pwsh -Argument $argument
    $trigger = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $DaysOfWeek -At $At
    $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel $runLevel
    $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -MultipleInstances IgnoreNew -ExecutionTimeLimit ($Wait + [timespan]::FromHours(2))
    $description = "Invoke-FleetMaintenance for $ConfigPath (RunnerFleet). Exit 0 completed, 1 runners busy, 2 error. Logs: $LogDirectory"
    $null = Register-ScheduledTask -TaskName $TaskName -TaskPath $TaskPath -Action $action -Trigger $trigger -Principal $principal `
        -Settings $settings -Description $description -Force:$Force
    $result.Registered = $true
    $result
}

# Removes one Test-FleetCompose project's containers, volumes and network by name, without its compose environment.
function Remove-FleetTestProject {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Name)
    if (-not $Name.StartsWith($script:TestProjectPrefix)) { throw "refusing to remove ${Name}: not a test project" }
    if (-not $PSCmdlet.ShouldProcess($Name, 'remove test project')) { return }
    foreach ($id in @(docker ps -aq --filter "label=com.docker.compose.project=$Name")) {
        if ($id) { docker rm -f $id 2>&1 | Out-Host }
    }
    foreach ($volume in @(docker volume ls -q --filter "label=com.docker.compose.project=$Name")) {
        if ($volume) { docker volume remove $volume 2>&1 | Out-Host }
    }
    docker network inspect $Name *> $null
    if (-not $LASTEXITCODE) { docker network remove $Name 2>&1 | Out-Host }
}

# Removes earlier test projects whose network holds $Subnet. A cancelled run never reaches Test-FleetCompose's own
# cleanup, and its network keeps the fixed subnet, so every later run fails with HNS 0x1392 ("The object already
# exists"). Only one test runs at a time (the workflow's concurrency group), so any other test network on the subnet
# was left behind.
function Remove-StaleFleetTestProject {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)][string]$Subnet, [string]$Keep)
    foreach ($name in @(docker network ls --filter "name=$script:TestProjectPrefix" --format '{{.Name}}')) {
        if (-not $name -or -not $name.StartsWith($script:TestProjectPrefix) -or $name -eq $Keep) { continue }
        $subnets = @(docker network inspect $name --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' 2>$null) -join ' '
        if ($LASTEXITCODE -or ($subnets -split '\s+') -notcontains $Subnet) { continue }
        if (-not $PSCmdlet.ShouldProcess($name, 'remove stale test project')) { continue }
        "removing stale test project $name, which still holds $Subnet" | Out-Host
        Remove-FleetTestProject $name -Confirm:$false
    }
}

function Test-FleetCompose {
    <#
    .SYNOPSIS
    Tests the fleet's Compose files end to end, without registering any runner.
    .DESCRIPTION
    Validates compose.yaml alone, with compose.ci.yaml and with compose.nocache.yaml, and compose.runners.yaml. Then,
    under a throwaway project on its own subnet, which must not overlap the fleet's:
    - builds the artifact cache image from Cache.BuildContext (unless -CacheImage is given) and starts it with
      throwaway volumes;
    - downloads an artifact through it twice from a nanoserver client, by its fixed address (MISS, then HIT);
    - restarts it, and checks that the address is unchanged and the artifact is still a HIT;
    - runs runner1 with compose.ci.yaml's connectivity check: docker pipe, cache, GitHub and the disk probe.
    Everything is removed at the end, including volumes and the network, and the cache image if it built it.
    A cancelled run never reaches that cleanup, so before starting it also removes any earlier test project (named
    ci-compose-*) whose network still holds the subnet. It never prunes, and never touches another name.
    .PARAMETER ComposeExe
    The docker compose binary.
    .PARAMETER ConfigPath
    The fleet's configuration file. Defaults to $env:RUNNER_FLEET_CONFIG.
    .PARAMETER Project
    The throwaway compose project, which is also the network and the name prefix. It must start with ci-compose-.
    .PARAMETER CacheImage
    Use this cache image instead of building one.
    .PARAMETER RunnerImage
    The runner image for the connectivity check. Defaults to Runner.Image.
    .PARAMETER ClientImage
    The image the download client runs in.
    .PARAMETER Subnet
    The test network's subnet: never the fleet's.
    .PARAMETER Gateway
    The test network's gateway.
    .PARAMETER CacheIp
    The cache's address on the test network.
    .PARAMETER CleanupOnly
    Only remove -Project and any stale test project on the subnet, then return. Run it from a CI step that runs even
    when the job is cancelled (if: always()).
    .EXAMPLE
    Test-FleetCompose -ConfigPath ./fleet.psd1 -ComposeExe (Install-Compose)
    .EXAMPLE
    Test-FleetCompose -ConfigPath ./fleet.psd1 -ComposeExe $compose -Project ci-compose-123-1 -CleanupOnly
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ComposeExe,
        [ValidatePattern('^ci-compose-')]
        [string]$Project = 'ci-compose-' + [guid]::NewGuid().ToString('n').Substring(0, 8),
        [string]$CacheImage,
        [string]$RunnerImage,
        [string]$ClientImage = 'mcr.microsoft.com/windows/nanoserver:ltsc2025-amd64',
        [string]$Subnet = '172.31.251.0/24',
        [string]$Gateway = '172.31.251.1',
        [string]$CacheIp = '172.31.251.10',
        [switch]$CleanupOnly,
        [string]$ConfigPath
    )
    $config = Get-FleetConfig -Path $ConfigPath -Override @{ 'Runner.Image' = $RunnerImage ? $RunnerImage : $null }
    if ((Test-InSubnet ($Subnet -split '/')[0] $config.Subnet) -or (Test-InSubnet ($config.Subnet -split '/')[0] $Subnet)) {
        throw "the test subnet $Subnet overlaps the fleet's $($config.Subnet): a test must never collide with the running fleet"
    }
    $composeFile = Join-Path $script:ComposeDir 'compose.yaml'
    $ciFile = Join-Path $script:ComposeDir 'compose.ci.yaml'
    $builtImage = $null
    if (-not $CacheImage) {
        if (-not ($config.CacheBuildContext -or $CleanupOnly)) { throw 'no -CacheImage, and no Cache.BuildContext to build one from' }
        $CacheImage = "$($config.Prefix)artifact-cache:$Project"
        $builtImage = $CacheImage
    }
    $environment = Get-FleetComposeEnvironment $config
    $environment.FLEET_PROJECT = $Project
    $environment.FLEET_NETWORK = $Project
    $environment.FLEET_SUBNET = $Subnet
    $environment.FLEET_GATEWAY = $Gateway
    $environment.CACHE_IP = $CacheIp
    $environment.CACHE_IMAGE = $CacheImage
    $environment.RUNNER_TOKEN = $null
    for ($n = 1; $n -le $script:MaxRunners; $n++) { $environment["RUNNER_NAME_$n"] = "$Project-$n" }
    $artifact = 'https://www.7-zip.org/a/7zr.exe'

    function Invoke-TestCompose([string[]]$Arguments) {
        & $ComposeExe -f $composeFile -f $ciFile @Arguments | Out-Host
        if ($LASTEXITCODE) { throw "compose $($Arguments -join ' ') failed: $LASTEXITCODE" }
    }

    # Downloads the artifact through the cache's fixed address and returns the cache status of the final response.
    # The CA goes under %TEMP%: current Nano Server images run as ContainerUser, who can't write to C:\.
    function Get-CachedDownload([string]$Label, [string]$Client) {
        $uri = [uri]$artifact
        $script = "curl.exe -fsS -o %TEMP%\root.crt http://${CacheIp}:8080/root.crt && curl.exe -fsSL --resolve $($uri.Host):443:$CacheIp --cacert %TEMP%\root.crt --ssl-revoke-best-effort -o NUL -D - $artifact"
        $headers = docker run --rm --name "$Project-$Label" --network $Project $Client cmd /S /C $script | Out-String
        if ($LASTEXITCODE) { throw "client download $Label failed: $LASTEXITCODE" }
        $last = @($headers -split '(?m)^(?=HTTP/)' | Where-Object { $_.Trim() })[-1]
        $status = [regex]::Match($last, '(?im)^Cache-Status:\s*(.+?)\s*$').Groups[1].Value
        if ($status -match ';\s*hit') { 'HIT' } elseif ($status -match 'fwd=') { 'MISS' } else { "UNKNOWN ($status)" }
    }

    function Assert-Same($Expected, $Actual, [string]$What) {
        if ($Expected -ne $Actual) { throw "$What should be $Expected, was $Actual" }
        "$What -> $Actual" | Out-Host
    }

    $saved = Push-FleetEnvironment -Environment $environment
    if ($CleanupOnly) {
        try {
            & $ComposeExe -f $composeFile -f $ciFile down -v --remove-orphans 2>&1 | Out-Host
            Remove-FleetTestProject $Project -Confirm:$false
            if ($builtImage) { docker image remove $builtImage 2>$null | Out-Null }
            Remove-StaleFleetTestProject -Subnet $Subnet -Confirm:$false
        }
        finally {
            Pop-FleetEnvironment -Saved $saved
        }
        return
    }

    Remove-StaleFleetTestProject -Subnet $Subnet -Keep $Project -Confirm:$false
    try {
        # Each file the module uses must validate: compose.yaml alone and without the cache, and the repo runners.
        & $ComposeExe -f $composeFile config --quiet
        if ($LASTEXITCODE) { throw "compose.yaml is not valid: $LASTEXITCODE" }
        & $ComposeExe -f $composeFile -f (Join-Path $script:ComposeDir 'compose.nocache.yaml') config --quiet
        if ($LASTEXITCODE) { throw "compose.yaml with compose.nocache.yaml is not valid: $LASTEXITCODE" }
        Invoke-TestCompose config, --quiet
        $repoSaved = Push-FleetEnvironment -Environment @{ RUNNER_NAME_PREFIX = "$Project-repo"; RUNNER_REPO = 'octo-org/octo-repo' }
        try {
            & $ComposeExe -f (Join-Path $script:ComposeDir 'compose.runners.yaml') config --quiet
            if ($LASTEXITCODE) { throw "compose.runners.yaml is not valid: $LASTEXITCODE" }
        }
        finally {
            Pop-FleetEnvironment -Saved $repoSaved
        }
        'compose.yaml (alone, with compose.nocache.yaml and with compose.ci.yaml) and compose.runners.yaml are valid' | Out-Host

        if ($builtImage) {
            docker build --memory 4g -t $builtImage $config.CacheBuildContext | Out-Host
            if ($LASTEXITCODE) { throw "building $builtImage failed: $LASTEXITCODE" }
        }

        Invoke-TestCompose up, -d, --wait, artifact-cache
        $cache = (& $ComposeExe -f $composeFile -f $ciFile ps -q artifact-cache | Out-String).Trim()
        if (-not $cache) { throw 'the artifact-cache service has no container' }
        $ip = (docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $cache).Trim()
        Assert-Same $CacheIp $ip 'cache address'
        Assert-Same 'MISS' (Get-CachedDownload 'first' $ClientImage) 'first download'
        Assert-Same 'HIT' (Get-CachedDownload 'second' $ClientImage) 'second download'

        Invoke-TestCompose restart, artifact-cache
        Invoke-TestCompose up, -d, --wait, artifact-cache
        $ip = (docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $cache).Trim()
        Assert-Same $CacheIp $ip 'cache address after restart'
        Assert-Same 'HIT' (Get-CachedDownload 'third' $ClientImage) 'download after restart'

        Invoke-TestCompose up, -d, runner1
        $runner = (& $ComposeExe -f $composeFile -f $ciFile ps -a -q runner1 | Out-String).Trim()
        $exit = (docker wait $runner | Out-String).Trim()
        docker logs $runner 2>&1 | Out-Host
        Assert-Same '0' $exit 'runner1 connectivity check exit code'
        'compose test passed' | Out-Host
    }
    finally {
        & $ComposeExe -f $composeFile -f $ciFile down -v --remove-orphans 2>&1 | Out-Host
        if ($builtImage) { docker rmi $builtImage 2>$null | Out-Null }
        Pop-FleetEnvironment -Saved $saved
    }
}

Export-ModuleMember -Function Get-FleetConfig, Test-FleetConfig, Install-Compose, Test-FleetDiskSpace, Start-RunnerFleet,
    Start-RepoRunner, Stop-ActionRunner, Set-RunnerCount, Invoke-FleetMaintenance, Register-FleetMaintenanceTask, Test-FleetCompose -Alias Start-RepoRunners, Stop-ActionRunners
