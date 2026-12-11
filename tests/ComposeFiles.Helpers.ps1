<#
.SYNOPSIS
Helpers for ComposeFiles.Tests.ps1: reading the compose files and the module's source without docker.
.DESCRIPTION
Dot-source this file. It defines functions that read YAML (with the powershell-yaml module, which must be installed:
Install-PSResource powershell-yaml -Version 0.4.12 -TrustRepository), resolve YAML merge keys (`<<:`), which the
module doesn't, take Compose's `${VAR:-default}` and `${VAR:?}` apart, cut one function's source out of
RunnerFleet.psm1, and do the IPv4 arithmetic that PowerShell lacks. They are the PowerShell versions of the helpers in
the old tests/test_compose_files.py.
.EXAMPLE
. ./tests/ComposeFiles.Helpers.ps1
$fleet = Read-ComposeFile -Path ./compose/compose.yaml
#>
[CmdletBinding()]
param()

if (-not (Get-Module -Name powershell-yaml)) {
    if (-not (Get-Module -ListAvailable -Name powershell-yaml)) {
        throw 'The compose tests read YAML with the powershell-yaml module. Install it: Install-PSResource powershell-yaml -Version 0.4.12 -TrustRepository'
    }
    Import-Module powershell-yaml -ErrorAction Stop
}

# A file's text with Windows line endings turned into LF, as Python's text mode did.
function Read-RepoText {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Path)
    (Get-Content -LiteralPath $Path -Raw -Encoding utf8).Replace("`r`n", "`n")
}

# Resolves YAML merge keys. An explicit key wins over a merged one, and of several merged mappings the first wins.
function Resolve-YamlMerge {
    [CmdletBinding()]
    [OutputType([object])]
    param([AllowNull()][object]$Node)
    if ($Node -is [System.Collections.IDictionary]) {
        $result = [ordered]@{}
        foreach ($key in $Node.Keys) {
            if ($key -ceq '<<') { continue }
            $result[$key] = Resolve-YamlMerge -Node $Node[$key]
        }
        if ($Node.Contains('<<')) {
            $sources = if ($Node['<<'] -is [System.Collections.IDictionary]) { , $Node['<<'] } else { @($Node['<<']) }
            foreach ($source in $sources) {
                $merged = Resolve-YamlMerge -Node $source
                foreach ($key in $merged.Keys) {
                    if (-not $result.Contains($key)) { $result[$key] = $merged[$key] }
                }
            }
        }
        return $result
    }
    if ($Node -is [System.Collections.IList]) {
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($item in $Node) { $list.Add((Resolve-YamlMerge -Node $item)) }
        return , $list
    }
    $Node
}

# A YAML file as nested ordered dictionaries and lists, with merge keys resolved.
function Read-YamlFile {
    [CmdletBinding()]
    [OutputType([System.Collections.Specialized.OrderedDictionary])]
    param([Parameter(Mandatory)][string]$Path)
    Resolve-YamlMerge -Node (ConvertFrom-Yaml -Ordered -Yaml (Read-RepoText -Path $Path))
}

# The value Compose uses when the variable is unset: ${VAR:-default} -> default.
function Get-ComposeDefault {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Value)
    [regex]::Replace($Value, '\$\{\w+:-([^}]*)\}', '$1')
}

# The start of a Compose reference that fails when the variable is unset.
function Get-ComposeRequired {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Variable)
    '${' + $Variable + ':?'
}

# The source of one function in the RunnerFleet module's text.
function Get-ModuleFunction {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Name
    )
    $match = [regex]::Match($Source, "(?ms)^function $([regex]::Escape($Name)) \{.*?(?=^function |^Export-ModuleMember)")
    if (-not $match.Success) { throw "RunnerFleet.psm1 has no function $Name" }
    $match.Value
}

# The default of a function's `[string]$Name = 'value'` parameter.
function Get-ModuleFunctionDefault {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)][string]$Source,
        [Parameter(Mandatory)][string]$Function,
        [Parameter(Mandatory)][string]$Name
    )
    $body = Get-ModuleFunction -Source $Source -Name $Function
    $match = [regex]::Match($body, "\[string\]\`$$Name\s*=\s*'([^']+)'")
    if (-not $match.Success) { throw "$Function has no default for -$Name" }
    $match.Groups[1].Value
}

# PowerShell without its comment lines, and without the advice never to prune.
function Get-PowerShellCode {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Text)
    $lines = $Text -split "`n" | Where-Object { -not $_.TrimStart().StartsWith('#') }
    ($lines -join "`n").Replace('never docker prune', '')
}

function ConvertTo-IPv4UInt32 {
    [CmdletBinding()]
    [OutputType([uint32])]
    param([Parameter(Mandatory)][string]$Address)
    $ip = [ipaddress]::Parse($Address)
    if ($ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { throw "$Address is not an IPv4 address" }
    $bytes = $ip.GetAddressBytes()
    [uint32](([uint32]$bytes[0] -shl 24) -bor ([uint32]$bytes[1] -shl 16) -bor ([uint32]$bytes[2] -shl 8) -bor [uint32]$bytes[3])
}

# An IPv4 network in CIDR notation as its first address and its mask.
function ConvertTo-IPv4Network {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string]$Cidr)
    $address, $length = $Cidr -split '/'
    $bits = [int]$length
    if ($bits -lt 0 -or $bits -gt 32) { throw "$Cidr is not a network" }
    $mask = if ($bits -eq 0) { [uint32]0 } else { [uint32](([uint64]4294967295 -shl (32 - $bits)) -band [uint64]4294967295) }
    [pscustomobject]@{ Base = [uint32]((ConvertTo-IPv4UInt32 -Address $address) -band $mask); Mask = $mask; Bits = $bits }
}

function Test-IPv4InNetwork {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Address,
        [Parameter(Mandatory)][string]$Cidr
    )
    $network = ConvertTo-IPv4Network -Cidr $Cidr
    ((ConvertTo-IPv4UInt32 -Address $Address) -band $network.Mask) -eq $network.Base
}

function Test-IPv4NetworkOverlap {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Cidr,
        [Parameter(Mandatory)][string]$Other
    )
    $first = ConvertTo-IPv4Network -Cidr $Cidr
    $second = ConvertTo-IPv4Network -Cidr $Other
    # Two networks overlap when they agree on the shorter prefix
    $mask = if ($first.Bits -le $second.Bits) { $first.Mask } else { $second.Mask }
    ($first.Base -band $mask) -eq ($second.Base -band $mask)
}

# Whether two IPv4 addresses are the same address.
function Test-IPv4Equal {
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)][string]$Address,
        [Parameter(Mandatory)][string]$Other
    )
    (ConvertTo-IPv4UInt32 -Address $Address) -eq (ConvertTo-IPv4UInt32 -Address $Other)
}

# OP-0002: the runner image's job-started hook reads the host's free space through a named volume, mounted read-only.
function Test-DiskProbeVolume {
    [CmdletBinding()]
    [OutputType([bool])]
    param([AllowNull()][object]$Volume)
    if ($Volume -isnot [System.Collections.IDictionary] -or $Volume.Count -ne 4) { return $false }
    ($Volume['type'] -ceq 'volume') -and ($Volume['source'] -ceq 'disk-probe') -and
    ($Volume['target'] -ceq 'C:\fleet-disk-probe') -and ($Volume['read_only'] -is [bool]) -and $Volume['read_only']
}
