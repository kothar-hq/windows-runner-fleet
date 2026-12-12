<#
.SYNOPSIS
Runs the Pester suite with code coverage, as CI does, and fails below the coverage floor.
.DESCRIPTION
Measures RunnerFleet.psm1 and scripts/*.ps1, except this script. Writes coverage.xml (Cobertura) and
test-results.xml (JUnit) to -OutputDirectory, which ci.yml uploads to Codecov. Throws when a test fails, a test file
fails to load, or coverage, by Pester's count of commands, is below -MinimumCoverage.

The floor is a ratchet against losing tests, not a target: raise it as coverage grows. Codecov's checks report on
top of it (codecov.yml).
.PARAMETER OutputDirectory
Where to write coverage.xml and test-results.xml. Defaults to the repository root.
.PARAMETER MinimumCoverage
The lowest overall coverage, in percent, that passes. Defaults to 80.
.PARAMETER Verbosity
Pester's output verbosity. Defaults to Normal; CI uses Detailed.
.EXAMPLE
./scripts/Invoke-Tests.ps1
.EXAMPLE
./scripts/Invoke-Tests.ps1 -Verbosity Detailed -OutputDirectory ./out
#>
[CmdletBinding()]
param(
    [string]$OutputDirectory = (Split-Path $PSScriptRoot -Parent),
    [ValidateRange(0, 100)][double]$MinimumCoverage = 80,
    [ValidateSet('None', 'Normal', 'Detailed', 'Diagnostic')][string]$Verbosity = 'Normal'
)
$ErrorActionPreference = 'Stop'

$root = Split-Path $PSScriptRoot -Parent
New-Item -ItemType Directory -Path $OutputDirectory -Force | Out-Null

$configuration = New-PesterConfiguration
$configuration.Run.Path = Join-Path $root 'tests'
$configuration.Run.PassThru = $true
$configuration.Output.Verbosity = $Verbosity
$configuration.TestResult.Enabled = $true
$configuration.TestResult.OutputFormat = 'JUnitXml'
$configuration.TestResult.OutputPath = Join-Path $OutputDirectory 'test-results.xml'
$configuration.CodeCoverage.Enabled = $true
# This script is left out: it can't measure its own run
$measured = @(Join-Path $root 'RunnerFleet.psm1') +
    @(Get-ChildItem -LiteralPath (Join-Path $root 'scripts') -Filter '*.ps1' | Where-Object Name -NE (Split-Path $PSCommandPath -Leaf) | ForEach-Object FullName)
$configuration.CodeCoverage.Path = $measured
$configuration.CodeCoverage.OutputFormat = 'Cobertura'
$configuration.CodeCoverage.OutputPath = Join-Path $OutputDirectory 'coverage.xml'

# Cobertura paths are relative to the current directory, and Codecov matches them against the repository
Push-Location $root
try { $result = Invoke-Pester -Configuration $configuration }
finally { Pop-Location }

$coverage = $result.CodeCoverage
$summary = 'Coverage: {0:N1}% ({1} of {2} commands), floor {3}%' -f $coverage.CoveragePercent, $coverage.CommandsExecutedCount, $coverage.CommandsAnalyzedCount, $MinimumCoverage
Write-Information $summary -InformationAction Continue
if ($env:GITHUB_STEP_SUMMARY) { "**$summary**" | Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY }

if ($result.FailedCount -or $result.Result -ne 'Passed') {
    throw "Pester: $($result.FailedCount) failed of $($result.TotalCount)"
}
if ($coverage.CoveragePercent -lt $MinimumCoverage) {
    throw ('Coverage {0:N1}% is below the {1}% floor' -f $coverage.CoveragePercent, $MinimumCoverage)
}
