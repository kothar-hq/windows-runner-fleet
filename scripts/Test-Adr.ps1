<#
.SYNOPSIS
Validates ADR structure, status, and main-branch immutability.
.DESCRIPTION
A PowerShell port of the template's validate-adrs.py, with the same rules, messages and exit codes. It checks the ADRs
under docs/adr: the file name matches docs/adr/<category>/<PREFIX>-NNNN-kebab-title.md, the prefix belongs to the
category, `**Date:** YYYY-MM-DD` and `**Status:**` are present, and the status is Accepted or Superseded on a branch
named main and in a pull request into main (-TargetBranch). An ADR that already exists at HEAD may only change its
Status (to Superseded) and Superseded by lines.

When ADR files are staged, only the staged content is checked. Otherwise every ADR in the working tree is checked.
Files under docs/adr whose names don't match the pattern (the index, the templates) are ignored.

Needs git. Output is a report on the output stream: "ADR validation passed", or "ADR validation failed:" and one
"- <path>: <problem>" line per problem. The exit code is 0 when the ADRs pass and 1 when they don't.
.PARAMETER RepositoryRoot
The git repository to check. Defaults to the parent of this script's folder.
.PARAMETER TargetBranch
The branch a pull request merges into. When it is main, a Proposed ADR fails before the merge, not after it. Defaults to
$env:GITHUB_BASE_REF, which GitHub Actions sets for pull requests only.
.EXAMPLE
./scripts/Test-Adr.ps1
.EXAMPLE
./scripts/Test-Adr.ps1 -RepositoryRoot C:\src\other-repo
.EXAMPLE
./scripts/Test-Adr.ps1 -TargetBranch main
Checks a feature branch as its pull request into main will be checked.
#>
#Requires -Version 7.4
[CmdletBinding()]
param(
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string]$RepositoryRoot = (Split-Path -Parent $PSScriptRoot),
    [AllowEmptyString()][string]$TargetBranch = $env:GITHUB_BASE_REF
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$categories = @{
    'operational'     = 'OP'
    'business'        = 'BIZ'
    'product'         = 'PRD'
    'security'        = 'SEC'
    'platform'        = 'PLT'
    'data-governance' = 'DAT'
}
$allowedOnMain = @('accepted', 'superseded')
$adrPattern = '^docs/adr/(operational|business|product|security|platform|data-governance)/(?<prefix>OP|BIZ|PRD|SEC|PLT|DAT)-(?<num>\d{4})-[a-z0-9-]+\.md$'
$statusPattern = '(?im)^\*\*Status:\*\*\s*(.+)$'
$datePattern = '(?im)^\*\*Date:\*\*\s*\d{4}-\d{2}-\d{2}\s*$'
$supersededPattern = '(?im)^\*\*Superseded by:\*\*\s*(.+)$'

# Runs git in the repository and returns its exit code and standard output, decoded as UTF-8 and trimmed.
function Invoke-Git {
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param([Parameter(Mandatory)][string[]]$Argument)
    $info = [Diagnostics.ProcessStartInfo]::new('git')
    $info.WorkingDirectory = $RepositoryRoot
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $info.StandardErrorEncoding = [Text.UTF8Encoding]::new($false)
    foreach ($item in $Argument) { $info.ArgumentList.Add($item) }
    $process = [Diagnostics.Process]::Start($info)
    try {
        $errorTask = $process.StandardError.ReadToEndAsync()
        $output = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        $null = $errorTask.GetAwaiter().GetResult()
        [pscustomobject]@{ ExitCode = $process.ExitCode; Output = $output.Trim() }
    }
    finally {
        $process.Dispose()
    }
}

function Get-GitBranch {
    [CmdletBinding()]
    [OutputType([string])]
    param()
    $result = Invoke-Git -Argument 'rev-parse', '--abbrev-ref', 'HEAD'
    if ($result.ExitCode -eq 0) { $result.Output } else { '' }
}

# The content of a git object, or $null when git has none (a new file).
function Get-GitContent {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][string]$Reference)
    $result = Invoke-Git -Argument 'show', $Reference
    if ($result.ExitCode -eq 0) { $result.Output }
}

function Get-StagedAdr {
    [CmdletBinding()]
    [OutputType([string[]])]
    param()
    $result = Invoke-Git -Argument 'diff', '--cached', '--name-only', '--diff-filter=ACMR'
    if ($result.ExitCode -ne 0) { return @() }
    @($result.Output -split '\r?\n' | Where-Object { $_ -cmatch $adrPattern })
}

# The text without its Status and Superseded by lines and with runs of blank lines collapsed: the part that may not change.
function ConvertTo-AdrBody {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $Text = $Text.Replace("`r`n", "`n")
    $Text = [regex]::Replace($Text, $statusPattern, '')
    $Text = [regex]::Replace($Text, $supersededPattern, '')
    [regex]::Replace($Text, '\n{3,}', "`n`n").Trim()
}

function Get-AdrStatus {
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Text)
    $match = [regex]::Match($Text, $statusPattern)
    if ($match.Success) { $match.Groups[1].Value.Trim() }
}

# Appends the problems found in one ADR to $Errors.
function Test-AdrFile {
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Content,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Branch,
        [Parameter(Mandatory)][AllowEmptyString()][string]$TargetBranch,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[string]]$Errors
    )
    $match = [regex]::Match($Path, $adrPattern)
    if (-not $match.Success) { return }
    $category = $Path.Split('/')[2]
    $expected = $categories[$category]
    if ($match.Groups['prefix'].Value -cne $expected) {
        $Errors.Add("${Path}: prefix $($match.Groups['prefix'].Value) does not match category $category/$expected")
    }
    if (-not [regex]::IsMatch($Content, $datePattern)) {
        $Errors.Add("${Path}: missing '**Date:** YYYY-MM-DD'")
    }
    $status = Get-AdrStatus -Text $Content
    if (-not $status) {
        $Errors.Add("${Path}: missing '**Status:**'")
        return
    }
    if ($status.ToLowerInvariant() -notin $allowedOnMain) {
        if ($Branch -ceq 'main') {
            $Errors.Add("${Path}: on main status must be Accepted or Superseded (got '$status')")
        }
        elseif ($TargetBranch -ceq 'main') {
            $Errors.Add("${Path}: status must be Accepted or Superseded before merging into main (got '$status')")
        }
    }

    $old = Get-GitContent -Reference "HEAD:$Path"
    if ($null -eq $old) { return }
    if ((ConvertTo-AdrBody -Text $old) -cne (ConvertTo-AdrBody -Text $Content)) {
        $Errors.Add("${Path}: ADR body is immutable on main/history; only Status/Superseded by may change")
    }
    $oldStatus = ([string](Get-AdrStatus -Text $old)).ToLowerInvariant()
    $newStatus = $status.ToLowerInvariant()
    if ($oldStatus -cne $newStatus -and $newStatus -cne 'superseded') {
        $Errors.Add("${Path}: existing ADR status may only change to Superseded")
    }
}

$errors = [System.Collections.Generic.List[string]]::new()
$branch = Get-GitBranch
$files = @(Get-StagedAdr)
if ($files.Count) {
    foreach ($path in $files) {
        $content = Get-GitContent -Reference ":$path"
        if ($null -ne $content) { Test-AdrFile -Path $path -Content $content -Branch $branch -TargetBranch $TargetBranch -Errors $errors }
    }
}
else {
    $adrRoot = Join-Path $RepositoryRoot 'docs/adr'
    if (Test-Path -LiteralPath $adrRoot -PathType Container) {
        $rootFull = (Resolve-Path -LiteralPath $RepositoryRoot).ProviderPath
        $adrFiles = Get-ChildItem -LiteralPath $adrRoot -Recurse -File -Filter '*.md' |
            ForEach-Object { [IO.Path]::GetRelativePath($rootFull, $_.FullName) -replace '\\', '/' } |
            Sort-Object -Culture ([cultureinfo]::InvariantCulture.Name)
        foreach ($path in $adrFiles) {
            if ($path -cnotmatch $adrPattern) { continue }
            $content = [IO.File]::ReadAllText((Join-Path $rootFull $path), [Text.UTF8Encoding]::new($false))
            Test-AdrFile -Path $path -Content $content -Branch $branch -TargetBranch $TargetBranch -Errors $errors
        }
    }
}

if ($errors.Count) {
    Write-Output 'ADR validation failed:'
    foreach ($problem in $errors) { Write-Output "- $problem" }
    exit 1
}
Write-Output 'ADR validation passed'
exit 0
